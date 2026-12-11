// Tests/SwiftStateTreeTests/ResolverDeliveryTests.swift
//
// An action's resolver result is a turn input: after the resolvers' await, only the delivery
// runs, and it validates the intake's ticket (the sender's entry generation) against the
// current state. A rejected delivery leaves a sequence gap that replay steps over.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct DeliveryTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var total: Int = 0

    @Sync(.broadcast)
    var ticks: Int = 0

    public init() {}
}

@Payload
struct DeliveryGatedAction: ActionPayload {
    typealias Response = DeliveryAck
    /// Also the key of the action's resolver gate (`DeliveryGates`).
    let amount: Int
}

@Payload
struct DeliveryPlainAction: ActionPayload {
    typealias Response = DeliveryAck
    let amount: Int
}

@Payload
struct DeliveryAck: ResponsePayload {
    let ok: Bool
}

@Payload
struct DeliveryEvent: ServerEventPayload {
    let amount: Int
}

@PlainData
struct DeliveryResolverOutput: ResolverOutput {
    let value: Int
}

/// One gate per test, keyed by the gated action's amount: resolvers are static, and a gate
/// shared by parallel tests would let one test release another's resolver. Keys come only
/// from `freshKey()`, never a literal.
enum DeliveryGates {
    private static let keys = KeyedGates(firstKey: 1_000) { WatermarkGate() }
    static func freshKey() -> Int { keys.freshKey() }
    static func gate(_ key: Int, sourceLocation: SourceLocation = #_sourceLocation) -> WatermarkGate { keys.gate(key, sourceLocation: sourceLocation) }
}

@PlainData
struct DeliveryGatedResolver: Resolver {
    typealias Dependencies = NoServices
    let amount: Int

    typealias Output = DeliveryResolverOutput

    func resolve(_ deps: NoServices) async throws -> DeliveryResolverOutput {
        let amount = amount
        await DeliveryGates.gate(amount).enterAndWait()
        return DeliveryResolverOutput(value: amount)
    }
}

private func makeDeliveryDefinition(tick: Bool) -> LandDefinition<DeliveryTestState> {
    if tick {
        return Land("delivery-test", using: DeliveryTestState.self) {
            ServerEvents { Register(DeliveryEvent.self) }
            Rules {
                // OnLeave makes a leave a lifecycle input; on the legacy tick path its tick
                // awaits the broadcast sync before W2.
                OnLeave { _, _ in }
                HandleAction(DeliveryGatedAction.self).prepare { _, action, _ in DeliveryGatedResolver(amount: action.amount) } apply: {
                    state, action, _, ctx in
                    state.total += action.amount
                    ctx.emitEvent(DeliveryEvent(amount: action.amount), to: .all)
                    return DeliveryAck(ok: true)
                }
                HandleAction(DeliveryPlainAction.self) {
                    state, action, ctx in
                    state.total += action.amount
                    ctx.emitEvent(DeliveryEvent(amount: action.amount), to: .all)
                    return DeliveryAck(ok: true)
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in
                    state.ticks += 1
                }
            }
        }
    }
    return Land("delivery-test", using: DeliveryTestState.self) {
        ServerEvents { Register(DeliveryEvent.self) }
        Rules {
            HandleAction(DeliveryGatedAction.self).prepare { _, action, _ in DeliveryGatedResolver(amount: action.amount) } apply: {
                state, action, _, _ in
                state.total += action.amount
                return DeliveryAck(ok: true)
            }
            HandleAction(DeliveryPlainAction.self) {
                state, action, _ in
                state.total += action.amount
                return DeliveryAck(ok: true)
            }
        }
    }
}

private let deliveryLandID = "delivery-test:local"

/// Reports in-turn sync for every keeper and commits each requested sync phase, so a keeper
/// attached to it takes the in-turn path (`syncsInTurn`) whatever the adapter's mode. Not an
/// actor: its synchronous calls need no isolation.
private final class InTurnTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(syncPhaseResult(state: state, events: events, includeSync: includeSync))
    }

    private func syncPhaseResult<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool
    ) -> InTurnSyncResult {
        includeSync ? .committed(clearDirtyFlags: true) : .notRequested
    }
    func waitForWriterDrainForInTurnSync() async {}
}

private func makeDeliveryKeeper(tick: Bool, inTurn: Bool = false) async -> LandKeeper<DeliveryTestState> {
    let keeper = LandKeeper<DeliveryTestState>(
        definition: makeDeliveryDefinition(tick: tick),
        initialState: DeliveryTestState(),
        enableLiveStateHashRecording: tick,
        autoStartLoops: false,
        landID: deliveryLandID,
        transport: inTurn ? InTurnTransport() : nil
    )
    if tick, let recorder = await keeper.getReevaluationRecorder() {
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: deliveryLandID,
            landType: "delivery-test",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            metadata: [:],
            landDefinitionID: "delivery-test",
            rngSeed: DeterministicSeed.fromLandID(deliveryLandID),
            version: ReevaluationRecordVersion.current
        ))
    }
    return keeper
}

private func gated(_ amount: Int) -> ActionEnvelope {
    ActionEnvelope(
        typeIdentifier: String(describing: DeliveryGatedAction.self),
        payload: AnyCodable(DeliveryGatedAction(amount: amount))
    )
}

private func plain(_ amount: Int) -> ActionEnvelope {
    ActionEnvelope(
        typeIdentifier: String(describing: DeliveryPlainAction.self),
        payload: AnyCodable(DeliveryPlainAction(amount: amount))
    )
}

private let p1 = PlayerID("p1"), c1 = ClientID("c1"), s1 = SessionID("s1")
private let p2 = PlayerID("p2"), c2 = ClientID("c2"), s2 = SessionID("s2")

/// Sends a gated action from p1 and returns once its resolver holds (its sequence is taken);
/// `nil` when the resolver never holds (the gate's bound recorded the issue at the caller).
private func sendHeld(
    _ keeper: LandKeeper<DeliveryTestState>,
    amount: Int,
    sourceLocation: SourceLocation = #_sourceLocation
) async -> Task<AnyCodable, Error>? {
    let task = Task {
        try await keeper.handleActionEnvelope(gated(amount), playerID: p1, clientID: c1, sessionID: s1)
    }
    guard await DeliveryGates.gate(amount).waitUntilEntered("the gated resolver holds", sourceLocation: sourceLocation) else { return nil }
    return task
}

/// A join made while `held` action resolvers are parked on this test's gates. On a tick land
/// the join completes at a tick (#954 5c), which the stepper steps at a settled point; the
/// parked resolvers are noted as held so the land can settle, and the note is undone before any
/// gate opens, on the failure path too.
private func joinWhileHeld(
    _ keeper: LandKeeper<DeliveryTestState>, held: Int = 1,
    _ join: @escaping @Sendable () async throws -> Void
) async throws {
    #expect(await keeper.testPort.noteHeldRuns(held))
    do {
        try await joinSteppingTicksOnTickLand(keeper, join)
    } catch {
        await keeper.testPort.noteHeldRuns(-held)
        throw error
    }
    #expect(await keeper.testPort.noteHeldRuns(-held))
}

/// An accepted action's response: a tick land acknowledges at once (the handler runs in a
/// tick); a tickless land returns the handler's response from the input's turn.
private func expectDelivered(_ response: AnyCodable, tick: Bool) {
    if tick {
        #expect(response.base is Void)
    } else {
        let ack = (response.base as? DeliveryAck) ?? ((response.base as? AnyCodable)?.base as? DeliveryAck)
        #expect(ack?.ok == true, "unexpected response: \(response.base)")
    }
}

private func expectSenderSuperseded(_ task: Task<AnyCodable, Error>) async {
    do {
        _ = try await task.value
        Issue.record("Expected the delivery to be rejected")
    } catch let rejection as LandInputRejection {
        #expect(rejection == .senderSuperseded)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

private func recordedSequenceGaps(_ frames: [ReevaluationTickFrame]) -> [Int64] {
    let recorded = Set(frames.flatMap { frame in
        frame.actions.map(\.sequence)
            + frame.clientEvents.map(\.sequence)
            + frame.lifecycleEvents.map(\.sequence)
            + frame.serverEvents.map(\.sequence)
    })
    guard let highest = recorded.max() else { return [] }
    return (0...highest).filter { !recorded.contains($0) }
}

@Suite("Resolver result delivered as a validated input", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct ResolverDeliveryTests {
    @Test("The sender leaves while its action's resolvers run: the delivery is rejected", arguments: [true, false], [false, true])
    func senderLeavesDuringResolvers(tick: Bool, inTurn: Bool) async throws {
        let keeper = await makeDeliveryKeeper(tick: tick, inTurn: inTurn)
        #expect(await keeper.isUsingInTurnSync() == inTurn)
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        let amount = DeliveryGates.freshKey()
        guard let held = await sendHeld(keeper, amount: amount) else { return }

        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        DeliveryGates.gate(amount).release()
        await expectSenderSuperseded(held)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == 0)
    }

    @Test("The sender's entry is replaced by a re-join with the same client and session: the delivery is rejected", arguments: [true, false], [false, true])
    func senderEntryReplacedDuringResolvers(tick: Bool, inTurn: Bool) async throws {
        let keeper = await makeDeliveryKeeper(tick: tick, inTurn: inTurn)
        #expect(await keeper.isUsingInTurnSync() == inTurn)
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        let amount = DeliveryGates.freshKey()
        guard let held = await sendHeld(keeper, amount: amount) else { return }

        // Same player, client and session: only the entry's generation tells them apart.
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        // The re-join waits for the leave's input to apply (#1097 step 6): on a tick land, a
        // tick. Stepped by hand here: the action's resolver is still held, so the land doesn't
        // settle.
        if tick { await keeper.stepTickOnce() }
        try await joinWhileHeld(keeper) { _ = try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        DeliveryGates.gate(amount).release()
        await expectSenderSuperseded(held)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == 0)
    }

    @Test("The sender's entry is unchanged: the action is delivered and applied", arguments: [true, false], [false, true])
    func senderUnchangedIsDelivered(tick: Bool, inTurn: Bool) async throws {
        let keeper = await makeDeliveryKeeper(tick: tick, inTurn: inTurn)
        #expect(await keeper.isUsingInTurnSync() == inTurn)
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        let amount = DeliveryGates.freshKey()
        guard let held = await sendHeld(keeper, amount: amount) else { return }

        // Other players come and go meanwhile.
        try await joinWhileHeld(keeper) { _ = try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        try await keeper.leave(playerID: p2, clientID: c2, sessionID: s2)
        DeliveryGates.gate(amount).release()
        expectDelivered(try await held.value, tick: tick)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == amount)
    }

    @Test("A sender with no entry at intake (a direct caller) is delivered even if a join happens meanwhile", arguments: [true, false], [false, true])
    func noEntryAtIntakeIsDelivered(tick: Bool, inTurn: Bool) async throws {
        let keeper = await makeDeliveryKeeper(tick: tick, inTurn: inTurn)
        #expect(await keeper.isUsingInTurnSync() == inTurn)
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        let amount = DeliveryGates.freshKey()
        guard let held = await sendHeld(keeper, amount: amount) else { return }

        try await joinWhileHeld(keeper) { _ = try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        DeliveryGates.gate(amount).release()
        expectDelivered(try await held.value, tick: tick)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == amount)
    }

    @Test("Tick land: a delivery rejected between ticks leaves one sequence gap; replay matches")
    func rejectedDeliveryReplayMatches() async throws {
        let keeper = await makeDeliveryKeeper(tick: true)
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("delivery-rejected-\(UUID().uuidString).json").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        _ = try await keeper.handleActionEnvelope(plain(1), playerID: p2, clientID: c2, sessionID: s2)
        await keeper.stepTickOnce()

        let heldKey = DeliveryGates.freshKey()
        guard let held = await sendHeld(keeper, amount: heldKey) else { return }
        // Inputs and ticks continue while the resolver holds.
        _ = try await keeper.handleActionEnvelope(plain(2), playerID: p2, clientID: c2, sessionID: s2)
        await keeper.stepTickOnce()
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        await keeper.stepTickOnce()
        DeliveryGates.gate(heldKey).release()
        await expectSenderSuperseded(held)

        _ = try await keeper.handleActionEnvelope(plain(3), playerID: p2, clientID: c2, sessionID: s2)
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == 6)

        let recorder = try #require(await keeper.getReevaluationRecorder())
        #expect(recordedSequenceGaps(await recorder.getAllFrames()).count == 1)
        try await recorder.save(to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeDeliveryDefinition(tick: true),
            initialState: DeliveryTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.tickHashes == result.recordedStateHashes)
    }

    @Test("Tick land: a late delivery and a rejected delivery (after a re-join) in one run; replay matches")
    func rejectedDeliveryAndDeliveredLateResolverReplayMatch() async throws {
        let keeper = await makeDeliveryKeeper(tick: true)
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("delivery-mixed-\(UUID().uuidString).json").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        await keeper.stepTickOnce()

        // Two held actions from p1; the first is delivered after ticks, the second is rejected
        // because p1 re-joins (a new entry generation) before it resolves.
        let deliveredKey = DeliveryGates.freshKey(), rejectedKey = DeliveryGates.freshKey()
        guard let delivered = await sendHeld(keeper, amount: deliveredKey) else { return }
        _ = try await keeper.handleActionEnvelope(plain(5), playerID: p2, clientID: c2, sessionID: s2)
        await keeper.stepTickOnce()
        DeliveryGates.gate(deliveredKey).release()
        _ = try await delivered.value

        guard let rejected = await sendHeld(keeper, amount: rejectedKey) else { return }
        await keeper.stepTickOnce()
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        // The re-join waits for the leave's input to apply (#1097 step 6): a tick, stepped by
        // hand while the action's resolver is held.
        await keeper.stepTickOnce()
        try await joinWhileHeld(keeper) { _ = try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        _ = try await keeper.handleActionEnvelope(plain(7), playerID: p2, clientID: c2, sessionID: s2)
        DeliveryGates.gate(rejectedKey).release()
        await expectSenderSuperseded(rejected)
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == deliveredKey + 5 + 7)

        let recorder = try #require(await keeper.getReevaluationRecorder())
        #expect(recordedSequenceGaps(await recorder.getAllFrames()).count == 1)
        try await recorder.save(to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeDeliveryDefinition(tick: true),
            initialState: DeliveryTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.tickHashes == result.recordedStateHashes)
    }

    @Test("Tick land: a delivery rejected after taking its number while a tick turn was held at its record; replay matches")
    func rejectedDeliveryNumberedMidTickReplayMatches() async throws {
        let keeper = LandKeeper<DeliveryTestState>(
            definition: makeDeliveryDefinition(tick: true),
            initialState: DeliveryTestState(),
            enableLiveStateHashRecording: true,
            autoStartLoops: false,
            landID: deliveryLandID
        )
        let recorder = try #require(await keeper.getReevaluationRecorder())
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: deliveryLandID,
            landType: "delivery-test",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            metadata: [:],
            landDefinitionID: "delivery-test",
            rngSeed: DeterministicSeed.fromLandID(deliveryLandID),
            version: ReevaluationRecordVersion.current
        ))
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("delivery-midtick-\(UUID().uuidString).json").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let heldKey = DeliveryGates.freshKey()

        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: p2, clientID: c2, sessionID: s2) }
        await keeper.stepTickOnce()

        // Tick 1 applies p2's action and is held at its record; p1's gated action takes its
        // number then, between tick 1's watermarks and tick 2's.
        _ = try await keeper.handleActionEnvelope(plain(1), playerID: p2, clientID: c2, sessionID: s2)
        let gate = WatermarkGate()
        await keeper.installHolds { point in
            if point == .turnRecord { await gate.enterAndWait() }
        }
        let suspendedTick = Task { await keeper.stepTickOnce() }
        guard await gate.waitUntilEntered() else { return }
        await keeper.installHolds(nil)
        guard let held = await sendHeld(keeper, amount: heldKey) else { return }
        gate.release()
        await suspendedTick.value

        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        DeliveryGates.gate(heldKey).release()
        await expectSenderSuperseded(held)
        _ = try await keeper.handleActionEnvelope(plain(2), playerID: p2, clientID: c2, sessionID: s2)
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().total == 3)

        let frames = await recorder.getAllFrames()
        let gaps = recordedSequenceGaps(frames)
        #expect(gaps.count == 1)
        // The held tick is the one that applied p2's first action (each join took a tick of its
        // own first, #954 5c), and the next tick follows it.
        let tick1 = try #require(frames.first { $0.actions.contains { $0.playerID == p2.rawValue } }, "the held tick's frame")
        let tick2 = try #require(frames.first { $0.tickId == tick1.tickId + 1 })
        // A watermark is the next number to take; tick 1's handler emits nothing, so the first
        // number taken after its W2 is W2 itself.
        if let gap = gaps.first, let w2 = tick1.sequenceBeforeTickHandler, let w1 = tick2.sequenceBeforeInputs {
            #expect(gap >= w2)
            #expect(gap < w1)
        } else {
            Issue.record("Expected one gap and both watermarks")
        }
        try await recorder.save(to: path)

        let result = try await ReevaluationEngine.run(
            definition: makeDeliveryDefinition(tick: true),
            initialState: DeliveryTestState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty)
        #expect(result.tickHashes == result.recordedStateHashes)
    }
}
