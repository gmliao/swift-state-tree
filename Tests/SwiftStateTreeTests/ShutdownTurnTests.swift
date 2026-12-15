// Tests/SwiftStateTreeTests/ShutdownTurnTests.swift
//
// `forceShutdown` as a keeper turn (#382): the shutdown turn clears the players (no OnLeave),
// drops the inputs still queued and sets the drain flag in one synchronous segment, recorded
// as the lifecycle event "shutdown"; replay stops at it.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct ShutdownTurnState: StateNodeProtocol {
    @Sync(.broadcast)
    var total: Int = 0

    /// What ran, in order: "join:<player>", "leave:<player>", "tick", "add", "finalize".
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@Payload
struct ShutdownAdd: ActionPayload {
    typealias Response = ShutdownAck
    let amount: Int
}

@Payload
struct ShutdownAck: ResponsePayload {
    let ok: Bool
}

/// The keeper a test runs. Every live keeper applies its inputs in turns (#546 L2d-2); the
/// tickless arms differ only in whether a port receives the outputs.
enum ShutdownPath: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// Tickless, with a port that runs the sync phase in turn.
    case inTurn
    /// Tickless, with no port: the same input turns, outputs recorded and not delivered.
    case portless
    /// A tick land with no port: the shutdown turn between ticks.
    case tick

    var testDescription: String { rawValue }
}

private func makeShutdownDefinition(tick: Bool, destroyWhenEmpty: Bool = false) -> LandDefinition<ShutdownTurnState> {
    if tick, destroyWhenEmpty {
        return Land("shutdown-turn", using: ShutdownTurnState.self) {
            Rules {
                OnJoin { state, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue)")
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in
                    state.log.append("tick")
                }
                DestroyWhenEmpty(after: .seconds(3600)) { _, _ in }
            }
        }
    }
    if tick {
        return Land("shutdown-turn", using: ShutdownTurnState.self) {
            Rules {
                OnJoin { state, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue)")
                }
                OnLeave { state, ctx in
                    state.log.append("leave:\(ctx.playerID.rawValue)")
                }
                HandleAction(ShutdownAdd.self) {
                    state, action, _ in
                    state.total += action.amount
                    state.log.append("add")
                    return ShutdownAck(ok: true)
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in
                    state.log.append("tick")
                }
                OnFinalize { state, _ in
                    state.log.append("finalize")
                }
            }
        }
    }
    if destroyWhenEmpty {
        return Land("shutdown-turn", using: ShutdownTurnState.self) {
            Rules {
                OnJoin { state, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue)")
                }
                OnLeave { state, ctx in
                    state.log.append("leave:\(ctx.playerID.rawValue)")
                }
            }
            Lifetime {
                // Fired by the test (`destroyTimerFired` with the armed ticket), not by the clock.
                DestroyWhenEmpty(after: .seconds(3600)) { _, _ in }
                OnFinalize { state, _ in
                    state.log.append("finalize")
                }
            }
        }
    }
    return Land("shutdown-turn", using: ShutdownTurnState.self) {
        Rules {
            OnJoin { state, ctx in
                state.log.append("join:\(ctx.playerID.rawValue)")
            }
            OnLeave { state, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue)")
            }
            HandleAction(ShutdownAdd.self) {
                state, action, _ in
                state.total += action.amount
                state.log.append("add")
                return ShutdownAck(ok: true)
            }
        }
        Lifetime {
            OnFinalize { state, _ in
                state.log.append("finalize")
            }
        }
    }
}

/// In-turn sync for every keeper; counts what would reach a client: sync phases that include
/// the sync, and server events. Not an actor: its synchronous calls need no isolation.
private final class ShutdownInTurnTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var syncs = 0
    private var events = 0

    /// Sync phases run with the sync included, plus server events handed over.
    var outputs: Int { lock.withLock { syncs + events } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {
        lock.withLock { events += 1 }
    }
    func onLandDestroyed() async {}
    private var failures = 0
    /// How many times the land told this transport it failed.
    var failureNotices: Int { lock.withLock { failures } }
    func landDidFail(_ failure: LandFailure) async { lock.withLock { failures += 1 } }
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
        lock.withLock {
            if includeSync { syncs += 1 }
            self.events += events.count
        }
        return includeSync ? .committed(clearDirtyFlags: true) : .notRequested
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// Counts arrivals at a hold point, so a test holds only the first.
private actor ArrivalCount {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private let p1 = PlayerID("p1"), c1 = ClientID("c1"), s1 = SessionID("s1")
private let p2 = PlayerID("p2"), c2 = ClientID("c2"), s2 = SessionID("s2")

private func add(_ amount: Int) -> ActionEnvelope {
    ActionEnvelope(typeIdentifier: String(describing: ShutdownAdd.self), payload: AnyCodable(ShutdownAdd(amount: amount)))
}

private func makeKeeper(
    _ path: ShutdownPath,
    destroyWhenEmpty: Bool = false,
    recording: Bool = false,
    transport: (any LandKeeperTransport)? = nil
) async throws -> LandKeeper<ShutdownTurnState> {
    let definition = makeShutdownDefinition(tick: path == .tick, destroyWhenEmpty: destroyWhenEmpty)
    // One land ID per keeper: parallel tests must not share a recorder spool.
    let landID = "\(definition.id):\(UUID().uuidString)"
    let keeper = LandKeeper<ShutdownTurnState>(
        definition: definition,
        initialState: ShutdownTurnState(),
        enableLiveStateHashRecording: recording,
        autoStartLoops: false,
        landID: landID,
        transport: transport ?? (path == .inTurn ? ShutdownInTurnTransport() : nil)
    )
    if recording {
        let recorder = try #require(await keeper.getReevaluationRecorder())
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: landID,
            landType: definition.id,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            metadata: [:],
            landDefinitionID: definition.id,
            rngSeed: DeterministicSeed.fromLandID(landID),
            version: ReevaluationRecordVersion.current
        ))
    }
    if transport == nil {
        #expect(await keeper.isUsingInTurnSync() == (path == .inTurn))
    }
    return keeper
}

/// Joins `players`; a tick land applies each join, and its OnJoin, in a tick (#954 5c), stepped
/// here.
private func join(_ keeper: LandKeeper<ShutdownTurnState>, _ path: ShutdownPath, _ players: [(PlayerID, ClientID, SessionID)]) async throws {
    for (player, client, session) in players {
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: player, clientID: client, sessionID: session) }
    }
}

private func saveRecord(_ keeper: LandKeeper<ShutdownTurnState>, name: String) async throws -> String {
    await keeper.waitForRecorderSubmissionsForTesting()
    let recorder = try #require(await keeper.getReevaluationRecorder())
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString).sstr").path
    try await recorder.save(to: path)
    return path
}

private func replayKeeper(tick: Bool, destroyWhenEmpty: Bool = false, frames: [ReevaluationTickFrame]) async -> LandKeeper<ShutdownTurnState> {
    let metadata = ReevaluationRecordMetadata(
        landID: "shutdown-turn:replay",
        landType: "shutdown-turn",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        metadata: [:],
        landDefinitionID: "shutdown-turn",
        version: ReevaluationRecordVersion.current
    )
    let keeper = LandKeeper<ShutdownTurnState>(
        reevaluating: makeShutdownDefinition(tick: tick, destroyWhenEmpty: destroyWhenEmpty),
        initialState: ShutdownTurnState(),
        source: JSONReevaluationSource(metadata: metadata, frames: frames),
        landID: "shutdown-turn:replay"
    )
    return keeper
}

private func recordedLifecycle(_ kind: String, sequence: Int64, tickId: Int64, player: String? = nil) -> ReevaluationRecordedLifecycleEvent {
    ReevaluationRecordedLifecycleEvent(
        kind: kind,
        sequence: sequence,
        tickId: tickId,
        playerID: player,
        clientID: player.map { "c-\($0)" },
        sessionID: player.map { "s-\($0)" },
        deviceID: nil,
        isGuest: nil,
        metadata: [:],
        resolverOutputs: [:],
        resolvedAtTick: tickId - 1
    )
}

private func recordedAdd(_ amount: Int, sequence: Int64, tickId: Int64, player: String) -> ReevaluationRecordedAction {
    ReevaluationRecordedAction(
        kind: "action",
        sequence: sequence,
        typeIdentifier: String(describing: ShutdownAdd.self),
        payload: try! RecordPayloadEncoding.canonicalJSON(ShutdownAdd(amount: amount)),
        payloadEncoding: .json,
        playerID: player,
        clientID: "c-\(player)",
        sessionID: "s-\(player)",
        resolverOutputs: [:],
        resolvedAtTick: tickId - 1
    )
}

@Suite("Forced shutdown as a turn (#382)", .timeLimit(.minutes(2)))
struct ShutdownTurnTests {

    @Test("A frozen land's forceShutdown ends the freeze and returns; the intake it held is rejected", arguments: ShutdownPath.allCases)
    func frozenLand(path: ShutdownPath) async throws {
        let keeper = try await makeKeeper(path)
        try await join(keeper, path, [(p1, c1, s1)])
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(5)))
        let signals = KeeperProbeSignals()
        await keeper.setInTurnProbeForTesting(signals.probe)

        // Tickless intake waits while frozen; a tick land only queues the action.
        let held = Task {
            try await keeper.handleActionEnvelope(add(7), playerID: p1, clientID: c1, sessionID: s1)
        }
        guard await signals.wait(for: path == .tick ? "action-queued" : "input-held-frozen") else { return }

        guard try await withinDeadline("forceShutdown returns on a frozen land", { await keeper.forceShutdown() }) != nil else {
            return
        }
        #expect(await !keeper.isDebugFrozen())
        let result = try #require(try await withinDeadline("the held action returns", { await held.result }))
        if path == .tick {
            // The queue ACK, then dropped by the shutdown turn.
            #expect((try? result.get()) != nil)
        } else {
            #expect(result.failureRejection == .landClosed)
        }
        #expect(await keeper.currentState().total == 0)
        #expect(await keeper.currentState().log.last == "finalize")
    }

    /// The core's version (K2-3, replacing `tickStopGate`): on a recording tick land the core's
    /// `.awaitTickRecord` takes `.turnRecord`, so the tick in flight is held there. The stop
    /// commits at its stop gate while the tick is in flight; a tick asked for then doesn't start,
    /// and no drain begins until the held tick's record is taken.
    @Test("Tick land on the core: no tick starts between the wait for the tick in flight and the shutdown turn")
    func tickStopGateOnTheCore() async throws {
        let keeper = try await makeKeeper(.tick, recording: true, transport: ShutdownInTurnTransport())
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")
        try await join(keeper, .tick, [(p1, c1, s1)])
        let ticksBefore = await keeper.currentState().log.filter { $0 == "tick" }.count

        let gate = WatermarkGate()
        let arrivals = ArrivalCount()
        await keeper.installHolds { point in
            if point == .turnRecord, await arrivals.next() == 1 { await gate.enterAndWait() }
        }
        let signals = KeeperProbeSignals()
        await keeper.setInTurnProbeForTesting(signals.probe)
        let tickInFlight = Task { await keeper.stepTickOnce() }
        guard await gate.waitUntilEntered("the tick holds at its record") else { return }

        let shutdown = Task { await keeper.forceShutdown() }
        guard await signals.wait(for: "shutdown-stop-gate") else { return }
        // A tick asked for now doesn't start, and the call doesn't park.
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.stepTickOnce() }) else {
            Issue.record("a tick asked for after the stop gate parked"); return
        }
        #expect(await keeper.currentState().log.filter { $0 == "tick" }.count == ticksBefore + 1)
        #expect(!keeper.isDraining)

        gate.release()
        await tickInFlight.value
        guard case .finished = await raceDeadline(.seconds(10), { await shutdown.value }) else {
            Issue.record("the stop never returned after the tick's record"); return
        }
        #expect(await keeper.currentState().log.filter { $0 == "tick" }.count == ticksBefore + 1)
        #expect(await keeper.currentState().log.last == "finalize")
    }

    @Test("Tickless: a leave queued before the shutdown runs its OnLeave; a join after it is rejected", arguments: [ShutdownPath.inTurn, .portless])
    func arrivalOrder(path: ShutdownPath) async throws {
        let keeper = try await makeKeeper(path)
        try await join(keeper, path, [(p1, c1, s1), (p2, c2, s2)])
        try await keeper.leave(playerID: p2, clientID: c2, sessionID: s2)
        await keeper.forceShutdown()

        await #expect(throws: JoinError.self) {
            try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("late"), clientID: ClientID("cl"), sessionID: SessionID("sl")) }
        }
        #expect(await keeper.currentState().log == ["join:p1", "join:p2", "leave:p2", "finalize"])
    }

    @Test("Tick land: a join after the shutdown turn gets landShuttingDown")
    func tickJoinAfterShutdown() async throws {
        let keeper = try await makeKeeper(.tick)
        try await join(keeper, .tick, [(p1, c1, s1)])
        await keeper.forceShutdown()
        do {
            // Not through the stepper: the land ends, it doesn't settle, and the join is refused.
            try await keeper.join(playerID: p2, clientID: c2, sessionID: s2)
            Issue.record("Expected landShuttingDown")
        } catch let error as JoinError {
            guard case .landShuttingDown = error else {
                Issue.record("Unexpected join error: \(error)")
                return
            }
        }
    }

    /// The core's version (K2-3, replacing `shutdownTurnSendsNoFrame`): the core has no
    /// `.shutdownTurnApplied` hold, so the test holds the drain's start (`.drainStart`), which
    /// comes right after the shutdown turn on a tickless land: the turn has applied (its item
    /// left the queue) and no destroy handler has run. Nothing was sent by then.
    @Test("The shutdown turn on the core sends nothing: no sync phase with the sync, no server event")
    func shutdownTurnSendsNoFrameOnTheCore() async throws {
        let transport = ShutdownInTurnTransport()
        let keeper = try await makeKeeper(.inTurn, transport: transport)
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")
        try await join(keeper, .inTurn, [(p1, c1, s1)])
        await keeper.waitForInFlightWorkForTesting()

        let gate = WatermarkGate()
        await keeper.installHolds(holdsDrainStart: true) { point in
            if point == .drainStart { await gate.enterAndWait() }
        }
        let before = transport.outputs
        let shutdown = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("the drain after the shutdown turn starts") else { return }
        #expect(await keeper.pendingItemSequencesForTesting().isEmpty, "control: the shutdown turn applied its item")
        #expect(!(await keeper.currentState().log.contains("finalize")), "control: no destroy handler ran yet")
        #expect(transport.outputs == before)
        gate.release()
        guard case .finished = await raceDeadline(.seconds(10), { await shutdown.value }) else {
            Issue.record("the stop never returned"); return
        }
        #expect(await keeper.currentState().log.last == "finalize")
    }

    /// On the core (#1090; the actor drove its drain body under its `.inputDrain` hold). The stop
    /// queues its shutdown input; at the end of the stop's step the empty-room timer's firing is
    /// posted, so it steps before the queued input drain and starts the drain first. That drain
    /// drops the shutdown input, which never applies, and the stop joins it: it stays parked
    /// while the drain is held at its start and returns once the destruction completes. The cause
    /// stays the empty-room timeout.
    /// The #1411 audit's item 1: a land failure posted as mail (`notePendingFailure`) and not yet
    /// taken when the empty-room timer fires. The timer's step reads the land's failure before it
    /// claims the drain, so the failure's teardown is the drain: the cause is `.failed` and the
    /// transport hears the failure once.
    @Test("Tickless: an empty-room firing after a land failure was posted as mail ends the land as failed, with one failure notice")
    func emptyRoomFiringAfterPostedFailure() async throws {
        let transport = ShutdownInTurnTransport()
        let keeper = try await makeKeeper(.inTurn, destroyWhenEmpty: true, transport: transport)
        try await join(keeper, .inTurn, [(p1, c1, s1)])
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1) // keeper-entry: allow the last leave arms the empty-room timer, as emptyRoomDrainBeforeTheTurn
        let core = try #require(keeper.liveTurns)
        try #require(await core.destroyTimerArmedForTesting(), "the last leave arms the timer")
        let failure = LandFailure(kind: .syncPlan, detail: "posted before the firing", position: LandFailurePosition(stage: .syncPhase))
        await postFailureThenFireTimer(core, keeper, failure)
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrainStartedForTesting() }) {
            Issue.record("no drain started"); return
        }
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) {
            Issue.record("the drain never ended"); return
        }
        #expect(keeper.destructionCause == .failed, "cause \(String(describing: keeper.destructionCause))")
        #expect(transport.failureNotices == 1, "failure notices: \(transport.failureNotices)")
    }

    @Test("Tickless: an empty-room drain that starts before the shutdown turn drops its input; forceShutdown waits for that drain")
    func emptyRoomDrainBeforeTheTurn() async throws {
        let keeper = try await makeKeeper(.inTurn, destroyWhenEmpty: true)
        let signals = KeeperProbeSignals()
        await keeper.setInTurnProbeForTesting(signals.probe)
        try await join(keeper, .inTurn, [(p1, c1, s1)])
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await keeper.playerCount() == 0)
        let core = try #require(keeper.liveTurns)
        try #require(await core.destroyTimerArmedForTesting(), "the last leave arms the timer")
        await fireTimerAfterTheStopStep(core)
        let drainStart = WatermarkGate()
        defer { drainStart.release() }
        await keeper.installHolds(holdsDrainStart: true) { point in
            if point == .drainStart { await drainStart.enterAndWait() }
        }

        let stopReturned = EventLog()
        let shutdown = Task { await keeper.forceShutdown(); stopReturned.append("stop returned") }
        guard await drainStart.waitUntilEntered("the timer's drain starts") else { return }
        // The sent fire found the key live: it stands for the key's own fire (#1446).
        #expect(signals.count("destroy-timer-fire-armed") == 1, "the fire after the stop's step found no armed key")
        #expect(signals.count("shutdown-queued") == 1, "the stop never queued its shutdown input")
        #expect(await core.shutdownTurnAppliedForTesting() == false, "the shutdown input applied before the drain")
        // Read on the core (Review r2 on #1092): the stop is parked, still waiting for its turn,
        // with its caller among the drain's waiters; an empty log alone would also fit a stop
        // answered early whose task hasn't run yet.
        let parked = await core.parkedStopForTesting()
        #expect(parked.awaitingItsTurn && parked.drainWaiters == 1, "the stop isn't parked: \(parked)")
        #expect(stopReturned.events.isEmpty, "the stop returned before the destruction completed")
        drainStart.release()
        guard await stopReturned.waitFor("stop returned") else { Issue.record("the stop never returned"); return }
        await shutdown.value
        #expect(keeper.destructionCause == .emptyTimeout)
        #expect(await core.shutdownTurnAppliedForTesting() == false, "the dropped shutdown input applied")
        #expect(await keeper.currentState().log == ["join:p1", "leave:p1", "finalize"])
    }

    /// The core's version (K2-3): the core takes no `.inputDrain` hold, so the failure is posted
    /// from the hook after the leave's own step (`onInputSteppedForTesting`, step "leave"). It
    /// is stepped before the leave's queued `.inputDrainDue`, which would apply its OnLeave.
    @Test("Tickless: a leave whose OnLeave input the land's failure drops before its turn throws landClosed and arms no destroy timer; applied, the same leave arms it (#897)", arguments: [ShutdownPath.inTurn, .portless], [true, false])
    func droppedLeaveArmsNoDestroyTimer(path: ShutdownPath, dropped: Bool) async throws {
        let keeper = try await makeKeeper(path, destroyWhenEmpty: true)
        let signals = KeeperProbeSignals()
        await keeper.setInTurnProbeForTesting(signals.probe)
        try await join(keeper, path, [(p1, c1, s1)])
        guard await signals.waitForInputDrainIdle(keeper) else { return }
        #expect(await keeper.destroyDeadlineForTesting() == nil, "a timer was armed before the leave")
        // The drain cancels a timer armed before it starts (`drainBegin`), so the arm itself is
        // counted, not only the timer left at the end.
        let armedBefore = signals.count("destroy-timer-installed")
        let core = try #require(keeper.liveTurns)
        if dropped {
            // A failure found in a segment (as the output gate's) drops the pending inputs at
            // once. forceShutdown can't drop this one on a tickless land: its shutdown input
            // queues behind the OnLeave, which its drain applies first.
            await failAfterTheLeaveStep(core, LandFailure(kind: .syncPlan, detail: "#897", position: LandFailurePosition(stage: .syncPhase)))
        }
        let leave = Task { () -> (any Error)? in
            do { try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1); return nil } catch { return error }
        }
        // `withinDeadline` answers `Error??`: nil when it timed out (recorded), `.some(nil)` for
        // a leave that returned.
        guard let ended = try await withinDeadline("the leave returns", { await leave.value }) else { return }
        #expect(await keeper.playerCount() == 0)
        if dropped {
            #expect(ended as? LandInputRejection == .landClosed, "the leave \(String(describing: ended))")
            #expect(signals.count("destroy-timer-installed") == armedBefore, "a closing land armed the destroy timer")
            #expect(await keeper.destroyDeadlineForTesting() == nil, "a destroy timer is left on a closing land")
            // The OnLeave never applied (the failure's teardown may have run OnFinalize).
            let log = await keeper.currentState().log
            #expect(!log.contains("leave:p1"), "log \(log)")
        } else {
            #expect(ended == nil, "the leave threw \(String(describing: ended))")
            #expect(signals.count("destroy-timer-installed") == armedBefore + 1, "the applied leave armed no timer")
            #expect(await keeper.destroyDeadlineForTesting() != nil, "the applied leave left no timer")
            let log = await keeper.currentState().log
            #expect(log == ["join:p1", "leave:p1"], "log \(log)")
        }
        await keeper.forceShutdown()
    }

    // MARK: - Record and replay

    @Test("Record, shut down, replay: 0 mismatches, and the record holds one shutdown event", arguments: ShutdownPath.allCases)
    func recordAndReplay(path: ShutdownPath) async throws {
        let keeper = try await makeKeeper(path, recording: true)
        try await join(keeper, path, [(p1, c1, s1), (p2, c2, s2)])
        _ = try await keeper.handleActionEnvelope(add(3), playerID: p1, clientID: c1, sessionID: s1)
        if path == .tick {
            await keeper.stepTickOnce()
            // Queued for a tick that never comes: the shutdown turn drops it.
            _ = try await keeper.handleActionEnvelope(add(100), playerID: p2, clientID: c2, sessionID: s2)
        }
        await keeper.forceShutdown()

        let file = try await saveRecord(keeper, name: "shutdown-turn-\(path.rawValue)")
        defer { try? FileManager.default.removeItem(atPath: file) }

        // The public reader decodes the event's kind as its string.
        let source = try ReevaluationRecordFile.openSource(filePath: file)
        #expect(try await source.getMetadata().version == "3.8")
        let maxTickId = try await source.getMaxTickId()
        var shutdownEvents: [(tickId: Int64, event: ReevaluationRecordedLifecycleEvent)] = []
        for tickId in 0...max(maxTickId, 0) {
            for event in try await source.getLifecycleEvents(for: tickId) where event.kind == "shutdown" {
                shutdownEvents.append((tickId, event))
            }
        }
        #expect(shutdownEvents.count == 1)
        #expect(shutdownEvents.first?.event.playerID == nil)
        #expect(try await source.getActions(for: maxTickId).allSatisfy { $0.sequence < (shutdownEvents.first?.event.sequence ?? 0) })

        let result = try await ReevaluationEngine.run(
            definition: makeShutdownDefinition(tick: path == .tick),
            initialState: ShutdownTurnState(),
            recordFilePath: file
        )
        #expect(result.recordedPassMismatches.isEmpty)
        // A tick land records a hash per tick; a tickless one records none per tick.
        if path == .tick { #expect(!result.recordedStateHashes.isEmpty) }
        #expect(result.tickHashes.filter { result.recordedStateHashes[$0.key] != nil } == result.recordedStateHashes)
        if path == .tick {
            // The shutdown's own frame, after the last tick: the same state, so the same hash.
            let frameTick = try #require(shutdownEvents.first?.tickId)
            #expect(frameTick == maxTickId)
            let shutdownHash = try #require(result.recordedStateHashes[frameTick])
            #expect(result.recordedStateHashes[frameTick - 1] == shutdownHash)
        }
    }

    @Test("Replay: inputs recorded after the shutdown event are not applied, the shutdown frame runs no tick handler, and the replay keeper doesn't drain")
    func replayStopsAtShutdown() async throws {
        let keeper = await replayKeeper(tick: true, frames: [
            ReevaluationTickFrame(
                tickId: 0,
                actions: [],
                clientEvents: [],
                lifecycleEvents: [recordedLifecycle("join", sequence: 1, tickId: 0, player: "p1")]
            ),
            ReevaluationTickFrame(
                tickId: 1,
                actions: [recordedAdd(5, sequence: 3, tickId: 1, player: "p1")],
                clientEvents: [],
                lifecycleEvents: [recordedLifecycle("shutdown", sequence: 2, tickId: 1)]
            ),
            ReevaluationTickFrame(
                tickId: 2,
                actions: [recordedAdd(7, sequence: 4, tickId: 2, player: "p1")],
                clientEvents: [],
                lifecycleEvents: []
            ),
        ])
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        await keeper.stepTickOnce()
        #expect(await keeper.takeRecordedPassMismatch(for: 1) == nil)
        #expect(await keeper.currentState().log == ["join:p1", "tick"])
        #expect(await keeper.currentState().total == 0)
        #expect(await keeper.playerCount() == 0)
        // The shutdown ends the replay only: the replay keeper doesn't drain.
        #expect(!keeper.isDraining, "the replay land stays open")
    }

    @Test("Replay: a lifecycle kind this build doesn't know fails the tick, instead of being replayed as initialize")
    func unknownLifecycleKindFails() async throws {
        let keeper = await replayKeeper(tick: true, frames: [
            ReevaluationTickFrame(
                tickId: 0,
                actions: [],
                clientEvents: [],
                lifecycleEvents: [recordedLifecycle("someFutureKind", sequence: 1, tickId: 0, player: "p1")]
            ),
        ])
        await keeper.stepTickOnce()
        let mismatch = try #require(await keeper.takeRecordedPassMismatch(for: 0))
        #expect(mismatch.contains("someFutureKind"))
    }
}

private extension Result where Failure == any Error {
    var failureRejection: LandInputRejection? {
        if case .failure(let error) = self { return error as? LandInputRejection }
        return nil
    }
}

/// Posts `failure` to the core right after the first "leave" step, from the core's post-step
/// hook: it is stepped before the leave's queued `.inputDrainDue` (K2-3, droppedLeaveArmsNoDestroyTimer).
private func failAfterTheLeaveStep(_ core: isolated LiveLandTurns, _ failure: LandFailure) {
    let fired = LeaveStepOnce()
    core.store.withSide { side in
        side.onInputSteppedForTesting = { [unowned core] name in
            guard name == "leave", fired.take() else { return }
            core.assumeIsolated { $0.sendNoted(.failLandForTesting(failure)) } // lint-allow: turns-isolated: the post-step hook runs on the core inside the leave's step; it posts the failure as the next input
        }
    }
}

/// At the end of the stop's step (`onInputSteppedForTesting`, step "shutdown"), posts the empty
/// room timer's firing as the core's next input: it steps before the input drain the
/// stop queued behind it.
/// Posts the failure mail and the timer's firing in one segment on the core: no step runs
/// between them, so the firing's step is the first that can see the mail.
private func postFailureThenFireTimer(_ core: isolated LiveLandTurns, _ keeper: LandKeeper<ShutdownTurnState>, _ failure: LandFailure) {
    keeper.notePendingFailure(failure)
    #expect(core.store.withSide { $0.destroyTimerArmedOnCore }, "the key wasn't armed at the fire's send")
    core.sendNoted(.destroyTimerFired)
}

private func fireTimerAfterTheStopStep(_ core: isolated LiveLandTurns) {
    let fired = LeaveStepOnce()
    core.store.withSide { side in
        side.onInputSteppedForTesting = { [unowned core] name in
            guard name == "shutdown", fired.take() else { return }
            // The side is borrowed by the stop's step here: the key's arm is read by the row, before.
            core.assumeIsolated { $0.sendNoted(.destroyTimerFired) } // lint-allow: turns-isolated: the post-step hook runs on the core inside the stop's step; it posts the timer's firing as the next input
        }
    }
}

extension LiveLandTurns {
    /// Whether the tickless shutdown input applied (`completeShutdownTurn`).
    fileprivate func shutdownTurnAppliedForTesting() -> Bool { core.read { $0.shutdownTurnApplied } }

    /// Whether the stop still waits for its shutdown turn, and how many callers wait for the
    /// drain (the core's barrier, key `.drained`, #953).
    fileprivate func parkedStopForTesting() -> (awaitingItsTurn: Bool, drainWaiters: Int) {
        (core.read { $0.stopPhase == .awaitingShutdownTurn }, core.barrierKeysForTesting.filter { $0 == .drained }.count)
    }
}

/// True on its first `take` only.
private final class LeaveStepOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

// The keeper's own leave-end barrier (`KeyedBarrierWaits`) was deleted as unreachable: a join
// parks on a leave only when the player's leave marker is set, only a live keeper's
// `leaveBegin` sets it, and every live keeper joins on its core. A re-evaluation keeper takes no
// join at all (#828). These two cases pin both halves.

/// A re-evaluation keeper (no core) refuses a join before any handler runs (#828): its replay
/// applies the recorded joins on its own path. The refusal is typed, not a trap, so a test or a
/// misrouted call gets an answer, and the land is unchanged.
@Test("A re-evaluation keeper refuses a join, typed, and inserts nobody (#828)", arguments: [false, true])
private func reevaluationKeeperRefusesAJoin(withSource: Bool) async throws {
    let keeper = withSource
        ? await replayKeeper(tick: true, frames: [])
        : LandKeeper(reevaluating: makeShutdownDefinition(tick: true), initialState: ShutdownTurnState(), source: nil)
    #expect(keeper.liveTurns == nil)
    await #expect(throws: KeeperJoinRefusal.reevaluationKeeper) {
        try await keeper.join(playerID: PlayerID("viewer"), clientID: ClientID("first"), sessionID: SessionID("first"))
    }
    #expect(await keeper.playerCount() == 0)
    #expect(await keeper.currentState().log.isEmpty, "a handler ran for the refused join")
}

/// Every live keeper initializer assigns the core before the keeper can take a join, even with
/// its initialization deferred, so a live join always parks in the core's barrier.
@Test("Every live keeper initializer assigns the turn core")
private func everyLiveKeeperInitializerAssignsTheCore() async throws {
    let definition = makeShutdownDefinition(tick: false)
    let typed = Land("typed", using: ShutdownTurnState.self, services: TypedLandTestServices.self) {
        Rules { OnLeave { state, _ in state.log.append("leave") } }
    }
    let keepers = LandKeeperTesting.$defersInitialization.withValue(true) {
        [
            LandKeeper(definition: definition, initialState: ShutdownTurnState(), autoStartLoops: false),
            LandKeeper(land: typed, resolverServices: TypedLandTestServices(tag: "probe"),
                       initialState: ShutdownTurnState(), autoStartLoops: false),
            LandKeeper(definition: definition, resolverServices: nil, initialState: ShutdownTurnState(), autoStartLoops: false),
            LandKeeper(withoutEagerInitialization: definition, optOut: KeeperEagerInitializationOptOut(),
                       initialState: ShutdownTurnState())
        ]
    }
    for (name, keeper) in zip(["public definition", "public typed", "package factory", "test harness"], keepers) {
        #expect(keeper.liveTurns != nil, "\(name)")
        guard let core = keeper.liveTurns else { continue }
        let player = PlayerID("live")
        let client = ClientID("client")
        try await keeper.join(playerID: player, clientID: client, sessionID: SessionID("session"))
        try await keeper.leave(playerID: player, clientID: client)
        #expect(await keeper.playerCount() == 0)
        #expect(keeper.liveTurns === core)
    }
}

/// A re-evaluation keeper's teardown runs no destroy handler (#826, `drainAfterTicks`' mode
/// gate): its record holds no finalize event to verify one against, and their resolvers and
/// AfterFinalize could reach outside services. Pinned before the drain moves onto a flow (F5a).
@Test("A re-evaluation keeper's teardown runs no destroy handler (#826)")
private func reevaluationTeardownRunsNoDestroyHandler() async throws {
    let keeper = await replayKeeper(tick: true, frames: [
        ReevaluationTickFrame(
            tickId: 0,
            actions: [],
            clientEvents: [],
            lifecycleEvents: [recordedLifecycle("join", sequence: 1, tickId: 0, player: "p1")]
        ),
    ])
    await keeper.stepTickOnce() // keeper-entry: allow a re-evaluation keeper replays its recorded tick before the teardown
    #expect(await keeper.currentState().log == ["join:p1", "tick"])
    await keeper.forceShutdown()
    #expect(keeper.isDraining)
    #expect(await keeper.currentState().log == ["join:p1", "tick"], "a destroy handler ran on a re-evaluation keeper")
}

/// F6c-2 (Review r1 MF1 on #1441): a re-evaluation keeper never calls `initializeApply`, so the
/// live flow's stored half stays false; `initializationApplied` is derived and says applied from
/// the replay's own phases. A mutant that drops the phase half makes this row red.
@Test("A re-evaluation keeper's finished initialization reads as applied (F6c-2: the flag stays derived on replay)")
private func reevaluationInitializationReadsAsApplied() async throws {
    let keeper = await replayKeeper(tick: true, frames: [
        ReevaluationTickFrame(tickId: 0, actions: [], clientEvents: [], lifecycleEvents: []),
    ])
    await keeper.stepTickOnce() // keeper-entry: allow a re-evaluation keeper initializes before its recorded tick
    let flags = await keeper.lifecycleFlagsForTesting()
    #expect(flags.didInitialize && flags.initializationApplied, "\(flags)")
}
