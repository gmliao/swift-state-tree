// Tests/SwiftStateTreeTests/TicklessActionJobTests.swift
//
// On a tickless land, an action with resolvers is a job too: `submitAction` returns without
// waiting for them, the completion appends the action, and the input turn that applies it
// produces the handler's response, which waits in the job's slot. Each test runs with an in-turn
// port and portless (`withPort: false`): both route through turns (#546 L2d). The slot is filled only after the turn's record is submitted, so a response never
// leaves before its input is recorded. Replay applies the recorded passes, so a job that
// completes after a later input replays in the live order.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct TicklessJobState: StateNodeProtocol {
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@Payload
struct TicklessJobGatedAction: ActionPayload {
    typealias Response = TicklessJobAck
    /// The key of the action's resolver gate (`TicklessJobGates`).
    let key: Int
    let tag: String
}

@Payload
struct TicklessJobPlainAction: ActionPayload {
    typealias Response = TicklessJobAck
    let tag: String
}

@Payload
struct TicklessJobAck: ResponsePayload {
    let entry: String
    let length: Int
}

@Payload
struct TicklessJobNote: ClientEventPayload {
    let tag: String
}

/// Emitted by every handler with the log after it, so a replay in another order fails.
@Payload
struct TicklessJobLogged: ServerEventPayload {
    let entry: String
    let length: Int
}

@Payload
struct TicklessJobFailingAction: ActionPayload {
    typealias Response = TicklessJobAck
    let key: Int
}

struct TicklessJobResolverFailure: Error {}

@PlainData
struct TicklessJobResolverOutput: ResolverOutput {
    let key: Int
}

/// One gate per key: resolvers are static, and parallel tests must not share a gate. Keys
/// come only from `freshKey()`, never a literal.
enum TicklessJobGates {
    private static let keys = KeyedGates(firstKey: 7_000) { WatermarkGate() }
    static func freshKey() -> Int { keys.freshKey() }
    static func gate(_ key: Int, sourceLocation: SourceLocation = #_sourceLocation) -> WatermarkGate { keys.gate(key, sourceLocation: sourceLocation) }
}

@PlainData
struct TicklessJobGatedResolver: Resolver {
    typealias Dependencies = NoServices
    let key: Int

    typealias Output = TicklessJobResolverOutput

    func resolve(_ deps: NoServices) async throws -> TicklessJobResolverOutput {
        let key = key
        await TicklessJobGates.gate(key).enterAndWait()
        return TicklessJobResolverOutput(key: key)
    }
}

/// Waits at its gate, then fails.
@PlainData
struct TicklessJobFailingResolver: Resolver {
    typealias Dependencies = NoServices
    let key: Int

    typealias Output = TicklessJobResolverOutput

    func resolve(_ deps: NoServices) async throws -> TicklessJobResolverOutput {
        let key = key
        await TicklessJobGates.gate(key).enterAndWait()
        throw TicklessJobResolverFailure()
    }
}

@discardableResult
private func append(_ entry: String, to state: inout TicklessJobState, ctx: LandContext) -> TicklessJobAck {
    state.log.append(entry)
    ctx.emitEvent(TicklessJobLogged(entry: entry, length: state.log.count), to: .all)
    return TicklessJobAck(entry: entry, length: state.log.count)
}

private func makeDefinition() -> LandDefinition<TicklessJobState> {
    Land("tickless-job", using: TicklessJobState.self) {
        ClientEvents { Register(TicklessJobNote.self) }
        ServerEvents { Register(TicklessJobLogged.self) }
        Rules {
            OnJoin { state, ctx in
                append("join:\(ctx.playerID.rawValue)", to: &state, ctx: ctx)
            }
            HandleAction(TicklessJobGatedAction.self, resolvers: { _, action, _ in TicklessJobGatedResolver(key: action.key) }) {
                state, action, _, ctx in
                append(action.tag, to: &state, ctx: ctx)
            }
            HandleAction(TicklessJobFailingAction.self, resolvers: { _, action, _ in TicklessJobFailingResolver(key: action.key) }) {
                state, action, _, ctx in
                append("failing", to: &state, ctx: ctx)
            }
            HandleAction(TicklessJobPlainAction.self) {
                state, action, ctx in
                append(action.tag, to: &state, ctx: ctx)
            }
            HandleEvent(TicklessJobNote.self) { state, event, ctx in
                append(event.tag, to: &state, ctx: ctx)
            }
        }
    }
}

/// Reports in-turn sync for every keeper, so a keeper attached to it takes the input-drain path.
private final class TicklessJobInTurnTransport: LandKeeperTransport, @unchecked Sendable {
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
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

private let p1 = PlayerID("p1"), c1 = ClientID("c1"), s1 = SessionID("s1")
private let p2 = PlayerID("p2"), c2 = ClientID("c2"), s2 = SessionID("s2")

private func makeKeeper(withPort: Bool) async throws -> LandKeeper<TicklessJobState> {
    let definition = makeDefinition()
    // One land ID per keeper: parallel tests must not share a recorder spool.
    let landID = "tickless-job:\(UUID().uuidString)"
    let keeper = LandKeeper<TicklessJobState>(
        definition: definition,
        initialState: TicklessJobState(),
        enableLiveStateHashRecording: true,
        autoStartLoops: false,
        landID: landID,
        transport: withPort ? TicklessJobInTurnTransport() : nil
    )
    let recorder = try #require(await keeper.getReevaluationRecorder())
    await recorder.setMetadata(ReevaluationRecordMetadata(
        landID: landID,
        landType: "tickless-job",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        metadata: [:],
        landDefinitionID: definition.id,
        rngSeed: DeterministicSeed.fromLandID(landID),
        version: ReevaluationRecordVersion.current
    ))
    return keeper
}

private func gated(key: Int, tag: String) -> ActionEnvelope {
    ActionEnvelope(typeIdentifier: String(describing: TicklessJobGatedAction.self), payload: AnyCodable(TicklessJobGatedAction(key: key, tag: tag)))
}

private func plain(_ tag: String) -> ActionEnvelope {
    ActionEnvelope(typeIdentifier: String(describing: TicklessJobPlainAction.self), payload: AnyCodable(TicklessJobPlainAction(tag: tag)))
}

/// Submits a gated action and expects a pending job; returns its sequence.
private func submitPending(
    _ keeper: LandKeeper<TicklessJobState>,
    key: Int,
    tag: String,
    player: PlayerID = p1,
    client: ClientID = c1,
    session: SessionID = s1,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> Int64 {
    let submission = try await keeper.submitAction(gated(key: key, tag: tag), playerID: player, clientID: client, sessionID: session)
    guard case .pending(let sequence) = submission else {
        Issue.record("Expected a pending job, got \(submission)", sourceLocation: sourceLocation)
        return -1
    }
    return sequence
}

/// The handler's response in a slot or a `.completed` submission.
private func ack(_ value: AnyCodable) -> TicklessJobAck? {
    (value.base as? TicklessJobAck) ?? ((value.base as? AnyCodable)?.base as? TicklessJobAck)
}

private func readResult(_ keeper: LandKeeper<TicklessJobState>, _ sequence: Int64, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Result<AnyCodable, any Error>? {
    try await withinDeadline("reading the job's result", sourceLocation: sourceLocation) {
        do { return .success(try await keeper.awaitActionResult(sequence: sequence).boundaryValue) } catch { return .failure(error) }
    }
}

private func saveRecord(_ keeper: LandKeeper<TicklessJobState>, name: String) async throws -> String {
    await keeper.waitForInFlightWorkForTesting()
    let recorder = try #require(await keeper.getReevaluationRecorder())
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString).sstr").path
    try await recorder.save(to: path)
    return path
}

@Suite("Tickless action jobs: resolvers off the session's line", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct TicklessActionJobTests {
    @Test("Under .core, awaitActionResult forwards: the core's slot answers the job; the keeper's own model has no slot and would throw (P-B3)")
    func awaitActionResultForwardsOnCore() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        #expect(keeper.liveTurns != nil)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        let sequence = try await submitPending(keeper, key: key, tag: "A")
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
        await keeper.forceShutdown()
    }

    /// P-B8 (Review r1 on #1063): after the land ended, the keeper's read answers from the slot
    /// the drain filled (`landClosed`) and throws `ActionResultUnavailable` for a sequence with
    /// none. The core's ended intake must give the same, not `TurnError.closed`.
    @Test("P-B8: awaitActionResult after the land ended answers the drain's slot, on both paths", arguments: CorePathCase.allCases)
    func awaitActionResultAfterTheEnd(_ path: CorePathCase) async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(path.path) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let key = TicklessJobGates.freshKey()
        // Every wait below is bounded, and the gate opens on every exit (Review r3 on #1063).
        defer { TicklessJobGates.gate(key).release() }
        let sequence = try await submitPending(keeper, key: key, tag: "held")
        guard await TicklessJobGates.gate(key).waitUntilEntered() else { return }
        // The drain starts while the job is held, so the drain fills its slot (`landClosed`),
        // then the job is let go (Review r2 on #1063: no race between the stop and the release).
        let stop = Task { await keeper.forceShutdown() }
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.waitUntilDrainStartedForTesting() }) else {
            Issue.record("the stop's drain never started"); return
        }
        TicklessJobGates.gate(key).release()
        guard case .finished = await raceDeadline(.seconds(10), { await stop.value }) else { Issue.record("the stop never returned"); return }
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) else { Issue.record("the drain never finished"); return }
        let result = try await readResult(keeper, sequence)
        guard case .failure(let filled)? = result else { Issue.record("the drain's slot answered \(String(describing: result))"); return }
        #expect(filled as? LandInputRejection == .landClosed, "the drain's slot: \(filled)")
        let unknown = try await readResult(keeper, sequence + 1000)
        guard case .failure(let error) = unknown else { Issue.record("an unknown sequence answered"); return }
        #expect(error is ActionResultUnavailable, "unknown sequence: \(error)")
    }

    /// Review r2 on #1063 (`:967`): a tickless action whose record is still handing off when a
    /// failure finishes the destruction. A read after the end parks on the still-empty slot, and
    /// the record's handoff, which still steps after the end, fills the slot and answers it with
    /// the action's response, on both paths. A second read finds the slot taken.
    @Test("A read after the end waits for a slot its record still fills, on both paths", arguments: CorePathCase.allCases)
    func readAfterTheEndWaitsForItsSlot(_ path: CorePathCase) async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(path.path) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        let sequence = try await submitPending(keeper, key: key, tag: "rec")
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await record.waitForArrivals(1) }) else {
            Issue.record("the action's record never reached its handoff"); return
        }
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "slot-after-end", position: LandFailurePosition(stage: .syncPhase)))
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) else {
            Issue.record("the failure's drain never finished"); return
        }
        let parked: AsyncStream<Void>
        if let core = keeper.liveTurns { parked = await core.watchSlotWaiterForTesting(sequence) } else { parked = await keeper.watchActionSlotForTesting(sequence, waiter: true) }
        let read = Task { () -> Result<InputOutcome, any Error> in
            do { return .success(try await keeper.awaitActionResult(sequence: sequence)) } catch { return .failure(error) }
        }
        guard case .finished = await raceDeadline(.seconds(10), { for await _ in parked { break } }) else {
            Issue.record("the read never parked on the slot"); read.cancel(); return
        }
        record.open()
        guard case let .finished(.success(outcome)) = await raceDeadline(.seconds(10), { await read.value }) else {
            Issue.record("the parked read never returned"); return
        }
        guard case let .success(.response(response)) = outcome, let ack = response as? TicklessJobAck else {
            Issue.record("the parked read didn't get the action's response: \(outcome)"); return
        }
        #expect(ack.entry == "rec")
        // Bounded (Review r1 on #1074, nit): a second read that parked would hang the case.
        let second = await raceDeadline(.seconds(10)) { () async -> (any Error)? in
            do { _ = try await keeper.awaitActionResult(sequence: sequence); return nil } catch { return error }
        }
        guard case let .finished(.success(error)) = second else { Issue.record("a second read on the taken slot parked"); return }
        #expect(error is ActionResultUnavailable, "\(String(describing: error))")
    }

    /// Review r1 on #1074, MF2: `waitForInFlightWorkForTesting` waits for the core's work on the
    /// core path, where it read the keeper's idle model and returned at once. A tickless action
    /// whose record is held is work in flight: the wait parks, and returns once it is taken.
    @Test("On the core path, waitForInFlightWorkForTesting waits for the core's work in flight")
    func inFlightWorkWaitFollowsTheCore() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let core = try #require(keeper.liveTurns)
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let parked = TestGate()
        parked.open()
        await core.onInFlightWorkWaitParkForTesting { Task { await parked.arrive() } }
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        let sequence = try await submitPending(keeper, key: key, tag: "work")
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await record.waitForArrivals(1) }) else {
            Issue.record("the action's record never reached its handoff"); return
        }
        let waiter = Task { await keeper.waitForInFlightWorkForTesting() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait didn't park on the core's work"); waiter.cancel(); return
        }
        // Still parked after its step ended (a read between steps): the level check held it
        // while the record is in flight (Review r2 on #1074).
        #expect(await core.parkedIdleWaitsForTesting().inFlightWork == 1, "the wait was answered with the work in flight")
        record.open()
        guard case .finished = await raceDeadline(.seconds(10), { await waiter.value }) else {
            Issue.record("the wait never returned after the record"); return
        }
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "work")
    }

    /// Review r2 on #1074: `endCore`'s exemption. A reader parked on a slot whose record is in
    /// flight keeps waiting through the end: the record's handoff still steps and fills the slot,
    /// so the reader gets the action's result, not `ActionResultUnavailable`.
    @Test("An early end leaves a reader whose record is in flight waiting; the record's handoff fills its slot")
    func readerWithItsRecordInFlightSurvivesTheEnd() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        guard try await withinDeadline("the join", { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }) != nil else { return }
        let core = try #require(keeper.liveTurns)
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        guard let sequence = try await withinDeadline("the submission", { try await submitPending(keeper, key: key, tag: "in-flight") }) else { return }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await record.waitForArrivals(1) }) else {
            Issue.record("the action's record never reached its handoff"); return
        }
        let parked = await keeper.watchActionSlotForTesting(sequence, waiter: true)
        let read = Task { () -> Result<InputOutcome, any Error> in
            do { return .success(try await keeper.awaitActionResult(sequence: sequence)) } catch { return .failure(error) }
        }
        guard case .finished = await raceDeadline(.seconds(10), { for await _ in parked {} }) else {
            Issue.record("the reader never parked on its slot"); read.cancel(); return
        }
        guard try await withinDeadline("the core's end", { await core.endCoreForTesting() }) != nil else { return }
        record.open()
        guard case let .finished(.success(.success(outcome))) = await raceDeadline(.seconds(10), { await read.value }) else {
            Issue.record("a reader whose record was in flight was answered by the end, or stranded"); read.cancel(); return
        }
        #expect(ack(outcome.boundaryValue)?.entry == "in-flight")
    }

    /// Review r2 on #1074, MF: `waitForInputDrainIdleForTesting` waits for the core's input drain
    /// on the core path, where it read the keeper's idle model and returned at once. A tickless
    /// action whose record is held keeps the drain scheduled: the wait parks, and returns once
    /// the record is taken and the drain ends.
    @Test("On the core path, waitForInputDrainIdleForTesting waits for the core's input drain")
    func inputDrainIdleWaitFollowsTheCore() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        guard try await withinDeadline("the join", { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }) != nil else { return }
        let core = try #require(keeper.liveTurns)
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let parked = TestGate()
        parked.open()
        await core.onInputDrainIdleWaitParkForTesting { Task { await parked.arrive() } }
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        guard try await withinDeadline("the submission", { try await submitPending(keeper, key: key, tag: "drain") }) != nil else { return }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await record.waitForArrivals(1) }) else {
            Issue.record("the action's record never reached its handoff"); return
        }
        #expect(await keeper.inputDrainScheduledForTesting(), "the held record keeps the core's drain scheduled")
        let waiter = Task { await keeper.waitForInputDrainIdleForTesting() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait didn't park on the core's drain"); waiter.cancel(); return
        }
        #expect(await core.parkedIdleWaitsForTesting().inputDrainIdle == 1, "the wait was answered with the drain scheduled")
        record.open()
        guard case .finished = await raceDeadline(.seconds(10), { await waiter.value }) else {
            Issue.record("the wait never returned after the drain"); return
        }
        #expect(await keeper.inputDrainScheduledForTesting() == false)
    }

    /// Review r1 on #1074: the waiter-count waits (here the freeze registrations) wait on the
    /// core's own count on the core path. The wait parks before any freeze arrives, and returns
    /// once a freeze caller parks on the work in flight (a held record).
    @Test("On the core path, waitUntilFreezeRegistrationsForTesting waits for a freeze caller the core parks")
    func freezeRegistrationWaitFollowsTheCore() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let core = try #require(keeper.liveTurns)
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let parked = TestGate()
        parked.open()
        await core.onWaitCountWaitParkForTesting { Task { await parked.arrive() } }
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        _ = try await submitPending(keeper, key: key, tag: "work")
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await record.waitForArrivals(1) }) else {
            Issue.record("the action's record never reached its handoff"); return
        }
        let waiter = Task { await keeper.waitUntilFreezeRegistrationsForTesting(1) }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the count wait didn't park before any freeze"); waiter.cancel(); return
        }
        let freeze = Task { await keeper.debugFreeze(generation: 1, timeout: .seconds(30)) }
        guard case let .finished(.success(registered)) = await raceDeadline(.seconds(10), { await waiter.value }) else {
            Issue.record("the count wait never returned after the freeze parked"); freeze.cancel(); return
        }
        #expect(registered)
        record.open()
        #expect(await freeze.value)
    }

    /// Review r1 on #1063: one rule for `waitForActionJobs` on an ended core: a caller arriving
    /// after the end is answered at once, as `endCore` answers a parked one, with the job held.
    @Test("An ended core answers waitForActionJobs at once while a job is held")
    func endedCoreAnswersTheJobWait() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let key = TicklessJobGates.freshKey()
        defer { TicklessJobGates.gate(key).release() }
        _ = try await submitPending(keeper, key: key, tag: "held")
        guard await TicklessJobGates.gate(key).waitUntilEntered() else { return }
        let core = try #require(keeper.liveTurns)
        await core.endCoreForTesting()
        if case .timedOut = await raceDeadline(.seconds(10), { await core.waitForActionJobs() }) {
            Issue.record("waitForActionJobs parked on an ended core")
        }
    }

    /// Review r3 on #1063 (`:967`): an empty slot that nothing will fill after the end throws
    /// at once. An early `endCore` with the job held leaves the slot empty with no record in
    /// flight: the job's result, released after the end, is not applied.
    @Test("An ended core answers a read on an empty slot with no record in flight at once")
    func emptySlotWithNoRecordAnswersAtOnce() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let key = TicklessJobGates.freshKey()
        defer { TicklessJobGates.gate(key).release() }
        let sequence = try await submitPending(keeper, key: key, tag: "held")
        guard await TicklessJobGates.gate(key).waitUntilEntered() else { return }
        let core = try #require(keeper.liveTurns)
        await core.endCoreForTesting()
        let read = Task { () -> Result<InputOutcome, any Error> in
            do { return .success(try await keeper.awaitActionResult(sequence: sequence)) } catch { return .failure(error) }
        }
        guard case let .finished(.success(.failure(error))) = await raceDeadline(.seconds(10), { await read.value }) else {
            Issue.record("a read on a slot nothing fills parked or answered"); read.cancel(); return
        }
        #expect(error is ActionResultUnavailable, "\(error)")
    }

    /// Review r1 on #1074: the same slot, its reader parked before the end. `endCore` settles
    /// it as a read after the end is answered; before, it stranded (the late result is not
    /// applied, so no fill reaches it).
    @Test("An early end answers a reader parked on an empty slot with no record in flight")
    func readerParkedBeforeTheEndIsAnswered() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let key = TicklessJobGates.freshKey()
        defer { TicklessJobGates.gate(key).release() }
        let sequence = try await submitPending(keeper, key: key, tag: "held")
        guard await TicklessJobGates.gate(key).waitUntilEntered() else { return }
        let core = try #require(keeper.liveTurns)
        let parked = await keeper.watchActionSlotForTesting(sequence, waiter: true)
        let read = Task { () -> Result<InputOutcome, any Error> in
            do { return .success(try await keeper.awaitActionResult(sequence: sequence)) } catch { return .failure(error) }
        }
        guard case .finished = await raceDeadline(.seconds(10), { for await _ in parked {} }) else {
            Issue.record("the reader never parked on its slot"); read.cancel(); return
        }
        await core.endCoreForTesting()
        guard case let .finished(.success(.failure(error))) = await raceDeadline(.seconds(10), { await read.value }) else {
            Issue.record("a reader parked before the end stranded or got a result"); read.cancel(); return
        }
        #expect(error is ActionResultUnavailable, "\(error)")
    }

    /// P-B8: a slot filled before an early end (`endCoreForTesting`) still answers its ACK.
    @Test("P-B8: an ended core answers a slot filled before its end")
    func filledSlotAnswersAfterEndCore() async throws {
        let keeper = try await LandKeeperTesting.$path.withValue(.core) { try await makeKeeper(withPort: true) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let key = TicklessJobGates.freshKey()
        TicklessJobGates.gate(key).release()
        let sequence = try await submitPending(keeper, key: key, tag: "A")
        // The slot fills at the record's handoff, after the job left the table: a freeze returns
        // once the core's in-flight work is 0 (`waitForInFlightWorkForTesting` reads only the
        // keeper's own model).
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(30)))
        await keeper.debugResume(generation: 1)
        let core = try #require(keeper.liveTurns)
        await core.endCoreForTesting()
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
    }

    @Test("A held action doesn't block the session's later inputs; it applies on completion, and replay matches", arguments: [true, false])
    func chainNotBlockedAndReplays(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let keyA = TicklessJobGates.freshKey(), keyB = TicklessJobGates.freshKey()
        TicklessJobGates.gate(keyB).release()

        // A's resolver holds; every later input of the same session goes through.
        let a = try await submitPending(keeper, key: keyA, tag: "A")
        guard await TicklessJobGates.gate(keyA).waitUntilEntered() else { return }
        try await keeper.handleClientEvent(AnyClientEvent(TicklessJobNote(tag: "E")), playerID: p1, clientID: c1, sessionID: s1)
        let plainResponse = try await keeper.handleActionEnvelope(plain("plain"), playerID: p1, clientID: c1, sessionID: s1)
        #expect(ack(plainResponse)?.entry == "plain")
        let b = try await submitPending(keeper, key: keyB, tag: "B")
        let bResult = try await readResult(keeper, b)
        #expect(ack(try #require(try bResult?.get()))?.entry == "B")
        // B's answer comes after its turn's record; A still holds (its work is in flight).
        #expect(await keeper.debugInFlightWorkForTesting() == 1)
        #expect(await keeper.currentState().log == ["join:p1", "E", "plain", "B"])

        TicklessJobGates.gate(keyA).release()
        let aResult = try await readResult(keeper, a)
        let aAck = ack(try #require(try aResult?.get()))
        #expect(aAck?.entry == "A")
        #expect(aAck?.length == 5)
        #expect(await keeper.currentState().log == ["join:p1", "E", "plain", "B", "A"])

        // A applied after inputs with higher sequences; replay applies the recorded passes.
        let path = try await saveRecord(keeper, name: "tickless-job-order")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let result = try await ReevaluationEngine.run(
            definition: makeDefinition(),
            initialState: TicklessJobState(),
            recordFilePath: path
        )
        #expect(result.recordedPassMismatches.isEmpty, "\(result.recordedPassMismatches)")
        #expect(result.serverEventVerification == .passed)
    }

    @Test("A lone job on an idle portless land: its completion starts the turn that applies and answers it")
    func loneJobOnAnIdlePortlessLand() async throws {
        let keeper = try await makeKeeper(withPort: false)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }
        // No other input follows: nothing but the completion can start a drain.
        TicklessJobGates.gate(k).release()
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
        #expect(await keeper.currentState().log == ["join:p1", "A"])
        #expect(await keeper.pendingItemSequencesForTesting().isEmpty)
    }

    @Test("Every caller (join, client event, action, leave) of a portless land is answered, under concurrency")
    func portlessCallersAreAnswered() async throws {
        let keeper = try await makeKeeper(withPort: false)
        // Many concurrent callers of all four kinds interleave their input turns.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                let player = PlayerID("lp\(index)"), client = ClientID("lc\(index)"), session = SessionID("ls\(index)")
                group.addTask {
                    try await keeper.join(playerID: player, clientID: client, sessionID: session)
                    try await keeper.handleClientEvent(AnyClientEvent(TicklessJobNote(tag: "e\(index)")), playerID: player, clientID: client, sessionID: session)
                    let response = try await keeper.handleActionEnvelope(plain("a\(index)"), playerID: player, clientID: client, sessionID: session)
                    #expect(ack(response)?.entry == "a\(index)")
                    try await keeper.leave(playerID: player, clientID: client, sessionID: session)
                }
            }
            try await group.waitForAll()
        }
        #expect(await keeper.currentState().log.count == 60)
        #expect(await keeper.pendingItemSequencesForTesting().isEmpty)
    }

    @Test("A slot is filled after its turn's record is submitted, and a late reader gets the handler's response", arguments: [true, false])
    func slotFilledAfterTheRecord(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")

        // Hold the turn that applies A at its record.
        let recordHold = WatermarkGate()
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.turnRecord) { await recordHold.enterAndWait() })
        TicklessJobGates.gate(k).release()
        guard await recordHold.waitUntilEntered() else { return }
        #expect(await keeper.currentState().log == ["join:p1", "A"])
        #expect(await keeper.actionSlotIsFilledForTesting(sequence) == false, "the response left before its input was recorded")
        await keeper.installHolds(nil)
        recordHold.release()

        // Read only after the job's work ended: the outcome waits in the slot.
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.actionSlotIsFilledForTesting(sequence) == true)
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
        #expect(await keeper.actionJobCountsForTesting().slots == 0)
    }

    @Test("Freeze waits for a held tickless job and completes once its response exists", arguments: [true, false])
    func freezeWaitsForTheJob(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }

        let freeze = Task { () -> (frozen: Bool, filled: Bool) in
            let frozen = await keeper.debugFreeze(generation: 1, timeout: freezeWithoutDeadline)
            return (frozen, await keeper.actionSlotIsFilledForTesting(sequence))
        }
        // The freeze is waiting on the job (the keeper reports the work in flight).
        try await withinDeadline("the freeze waits") { await keeper.waitUntilFreezeWaitsForTesting() }
        #expect(await keeper.debugIsFrozenForTesting())
        #expect(await keeper.debugInFlightWorkForTesting() == 1)
        TicklessJobGates.gate(k).release()
        let outcome = await freeze.value
        #expect(outcome.frozen)
        #expect(outcome.filled, "the freeze completed before the job's response existed")
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
        await keeper.debugResume(generation: 1)
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
    }

    @Test("A leave during a tickless job's resolvers rejects it; nothing is applied", arguments: [true, false])
    func leaveRejectsThePendingJob(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        let result = try await readResult(keeper, sequence)
        #expect(throws: LandInputRejection.self) { try result?.get() }
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
        TicklessJobGates.gate(k).release()
        try await withinDeadline("the job settles") { await keeper.waitForActionJobsForTesting() }
        #expect(await keeper.currentState().log == ["join:p1"])
    }

    @Test("A rejoin during a tickless job's resolvers rejects it; the new entry isn't affected", arguments: [true, false])
    func rejoinRejectsThePendingJob(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        TicklessJobGates.gate(k).release()
        let result = try await readResult(keeper, sequence)
        #expect(throws: LandInputRejection.self) { try result?.get() }
        try await withinDeadline("the job settles") { await keeper.waitForActionJobsForTesting() }
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.currentState().log == ["join:p1", "join:p1"])
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }

    @Test("A delivered job is not rejected by a later leave: it applies and answers", arguments: [true, false])
    func deliveredJobSurvivesALeave(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        // A is delivered (appended) and its turn is held at the record; then p1 leaves.
        let recordHold = WatermarkGate()
        let held = TicklessJobFlag()
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.turnRecord) {
            if held.setOnce() { await recordHold.enterAndWait() }
        })
        TicklessJobGates.gate(k).release()
        guard await recordHold.waitUntilEntered() else { return }
        let leave = Task { try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1) }
        recordHold.release()
        try await leave.value
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }

    // `.actorPath`: holds at `.inputDrain`, which the core never takes: its drain runs as `.inputDrainDue` steps
    @Test("A leave between a job's delivery and its apply doesn't reject it: it applies and answers once", .actorPath, arguments: [true, false])
    func leaveBetweenDeliveryAndApply(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }
        // The completion delivers A; the input drain that would apply it is held before it
        // applies anything (#546 L2d: every live keeper's completion starts a drain).
        let applyHold = WatermarkGate()
        let held = TicklessJobFlag()
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.inputDrain) {
            if held.setOnce() { await applyHold.enterAndWait() }
        })
        TicklessJobGates.gate(k).release()
        guard await applyHold.waitUntilEntered() else { return }
        #expect(await keeper.currentState().log == ["join:p1"], "A is delivered, not applied")
        #expect(await !keeper.actionSlotIsFilledForTesting(sequence))
        // p1 leaves in that window.
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await !keeper.actionSlotIsFilledForTesting(sequence), "the leave rejected a delivered job")
        applyHold.release()
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.currentState().log == ["join:p1", "A"], "applied once")
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }

    /// `failLand` drops the pending inputs while it holds the keeper's model (#700 K1b-5a), so
    /// the slot fill for a delivered job runs inside that hold: this path traps if it reaches
    /// `self.model`.
    // `.actorPath`: holds at `.inputDrain`, which the core never takes: its drain runs as `.inputDrainDue` steps
    @Test("A land failure between a job's delivery and its apply answers the job with landClosed", .actorPath, arguments: [true, false])
    func landFailureBetweenDeliveryAndApply(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }
        // The completion delivers A; the input drain that would apply it is held first.
        let applyHold = WatermarkGate()
        let held = TicklessJobFlag()
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.inputDrain) {
            if held.setOnce() { await applyHold.enterAndWait() }
        })
        TicklessJobGates.gate(k).release()
        guard await applyHold.waitUntilEntered() else { return }
        #expect(await !keeper.actionSlotIsFilledForTesting(sequence))
        // The land fails in that window: A is dropped and its slot answered.
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        #expect(await keeper.actionSlotIsFilledForTesting(sequence), "the failure answered the delivered job")
        applyHold.release()
        let result = try await readResult(keeper, sequence)
        #expect(throws: LandInputRejection.landClosed) { try result?.get() }
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.currentState().log == ["join:p1"], "A was never applied")
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }

    /// The core's window between a job's delivery and its apply (K2-3): the core has no
    /// `.inputDrain` hold, but a drain whose earlier batch is held at its record (`.turnRecord`)
    /// stays scheduled, so a job delivered then (`.actionResolved`) queues no drain of its own
    /// and waits in the queue until the record is taken. Holds plain action B's record, then
    /// delivers A; `waitForActionJobsForTesting` returns once A left the job table (delivered).
    /// Returns A's sequence, or nil after recording why. The caller releases `recordHold`.
    private func deliverBehindAHeldRecord(
        _ keeper: LandKeeper<TicklessJobState>, recordHold: WatermarkGate, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> (sequence: Int64, plain: Task<Void, any Error>)? {
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let sequence = try await submitPending(keeper, key: k, tag: "A")
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return nil }
        let held = TicklessJobFlag()
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.turnRecord) {
            if held.setOnce() { await recordHold.enterAndWait() }
        })
        let plainB = Task { _ = try await keeper.handleActionEnvelope(plain("B"), playerID: p1, clientID: c1, sessionID: s1) }
        guard await recordHold.waitUntilEntered("B's record") else { return nil }
        TicklessJobGates.gate(k).release()
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.waitForActionJobsForTesting() }) else {
            Issue.record("A was never delivered", sourceLocation: sourceLocation); return nil
        }
        #expect(await keeper.pendingItemSequencesForTesting().contains(sequence), "A is delivered and queued", sourceLocation: sourceLocation)
        #expect(await keeper.currentState().log == ["join:p1", "B"], "A is delivered, not applied", sourceLocation: sourceLocation)
        #expect(await !keeper.actionSlotIsFilledForTesting(sequence), sourceLocation: sourceLocation)
        return (sequence, plainB)
    }

    /// The core's version (K2-3, replacing `leaveBetweenDeliveryAndApply`): the window is a
    /// drain held at an earlier batch's record (`deliverBehindAHeldRecord`), not the actor's
    /// `.inputDrain` hold.
    @Test("On the core, a leave between a job's delivery and its apply doesn't reject it: it applies and answers once", arguments: [true, false])
    func leaveBetweenDeliveryAndApplyOnTheCore(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")
        let recordHold = WatermarkGate()
        defer { recordHold.release() }
        guard let delivered = try await deliverBehindAHeldRecord(keeper, recordHold: recordHold) else { return }
        let (sequence, plainB) = delivered
        // p1 leaves in that window.
        let leave = Task { try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1) }
        guard case .finished = await raceDeadline(.seconds(10), { try await leave.value }) else {
            Issue.record("the leave never returned in the window"); return
        }
        #expect(await !keeper.actionSlotIsFilledForTesting(sequence), "the leave rejected a delivered job")
        recordHold.release()
        let result = try await readResult(keeper, sequence)
        #expect(ack(try #require(try result?.get()))?.entry == "A")
        _ = await plainB.result
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.currentState().log == ["join:p1", "B", "A"], "applied once")
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }

    /// The core's version (K2-3, replacing `landFailureBetweenDeliveryAndApply`): a land failure
    /// in the same window drops the delivered A and answers its slot with landClosed.
    @Test("On the core, a land failure between a job's delivery and its apply answers the job with landClosed", arguments: [true, false])
    func landFailureBetweenDeliveryAndApplyOnTheCore(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")
        let recordHold = WatermarkGate()
        defer { recordHold.release() }
        guard let delivered = try await deliverBehindAHeldRecord(keeper, recordHold: recordHold) else { return }
        let (sequence, plainB) = delivered
        // The land fails in that window: A is dropped and its slot answered.
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        #expect(await keeper.actionSlotIsFilledForTesting(sequence), "the failure answered the delivered job")
        recordHold.release()
        let result = try await readResult(keeper, sequence)
        #expect(throws: LandInputRejection.landClosed) { try result?.get() }
        _ = await plainB.result
        await keeper.waitForInFlightWorkForTesting()
        #expect(await keeper.currentState().log == ["join:p1", "B"], "A was never applied")
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
    }

    @Test("A resolver failure answers with its error and ends the job's work", arguments: [true, false])
    func resolverFailureEndsTheWork(withPort: Bool) async throws {
        let keeper = try await makeKeeper(withPort: withPort)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let k = TicklessJobGates.freshKey()
        let submission = try await keeper.submitAction(
            ActionEnvelope(typeIdentifier: String(describing: TicklessJobFailingAction.self), payload: AnyCodable(TicklessJobFailingAction(key: k))),
            playerID: p1, clientID: c1, sessionID: s1
        )
        guard case .pending(let sequence) = submission else {
            Issue.record("Expected a pending job, got \(submission)")
            return
        }
        guard await TicklessJobGates.gate(k).waitUntilEntered() else { return }
        #expect(await keeper.debugInFlightWorkForTesting() == 1)
        TicklessJobGates.gate(k).release()
        let result = try await readResult(keeper, sequence)
        #expect(throws: (any Error).self) { try result?.get() }
        try await withinDeadline("the job settles") { await keeper.waitForActionJobsForTesting() }
        #expect(await keeper.debugInFlightWorkForTesting() == 0)
        #expect(await keeper.currentState().log == ["join:p1"])
    }
}

/// Sets once, from any thread.
private final class TicklessJobFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false
    /// True for the first caller only.
    func setOnce() -> Bool {
        lock.withLock {
            defer { set = true }
            return !set
        }
    }
}
