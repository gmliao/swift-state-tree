// Tests/SwiftStateTreeTests/KeeperCorePathTests.swift
//
// #700 K2-2 4d-5 step 3a (plan `Notes/plans/2026-12-03-k2-2-4d-5-cutover.md`): a live keeper
// owns its state through a turn core it builds in its init, and its entries with a facade twin
// forward to that core. And the transport cycle (Review S1 on #1017): an attached transport
// that holds its keeper, as the adapter does (`TransportAdapter.keeper`), is released with the
// keeper on every exit that drains.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@testable import SwiftStateTurns

/// Holds its keeper strongly, as the adapter does, so keeper → transport → keeper is a cycle
/// until the keeper detaches it. Opts in to the in-turn sync phase and sends nothing.
/// Counts the attach witness's questions (P-B5).
private final class WitnessCountingTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var asked = 0
    var askedCount: Int { lock.withLock { asked } }
    private var closes: [String] = []
    /// The gate closes so far (P-B7).
    var closedFor: [String] { lock.withLock { closes } }
    func closeOutputs(for failure: LandFailure) { lock.withLock { closes.append(failure.detail) } }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { lock.withLock { asked += 1 }; return true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

private final class CycleTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var held: AnyObject?
    func hold(_ keeper: AnyObject) { lock.withLock { held = keeper } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    private var destroyed = 0
    /// How many times the land told this transport it was destroyed.
    var destroyedCount: Int { lock.withLock { destroyed } }
    func onLandDestroyed() async { lock.withLock { destroyed += 1 } }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// A port whose `onLandDestroyed` waits at `gate` (closed until opened), so a drain stays at its
/// notice with the core's intake open (L8).
private final class DestroyGatedTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    let gate = TestGate()
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async { await gate.arrive() }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// An in-turn port whose joins wait for a committed sync phase once armed, as the adapter's
/// ready joins do: the next committed phase flips them and the wait clears. A port that answered
/// true forever would make every sync turn arm another join-sync follow-up, a chain that never
/// suspends and pins a cooperative thread (#1074 on a 3-CPU runner).
private final class JoinsAwaitingTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    /// Reads answered true before the fake gives up: a phase that never clears the wait ends the
    /// chain there instead of at the test's time limit.
    static let readBound = 100
    private let lock = NSLock()
    private var joinsWait = false
    private var readsWhileWaiting = 0
    private var cleared = 0
    /// Joins wait from now until the next committed phase.
    func arm() { lock.withLock { joinsWait = true; readsWhileWaiting = 0 } }
    /// Committed phases that found the wait armed and cleared it.
    var clearingPhases: Int { lock.withLock { cleared } }
    /// Whether joins wait now.
    var joinsWaiting: Bool { lock.withLock { joinsWait } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    var hasJoinsAwaitingSync: Bool {
        lock.withLock {
            guard joinsWait else { return false }
            readsWhileWaiting += 1
            // The backstop against a hang: a phase that never clears the wait ends the chain
            // here, and `clearingPhases` stays 0.
            guard readsWhileWaiting <= Self.readBound else {
                joinsWait = false
                return false
            }
            return true
        }
    }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        guard includeSync else { return InTurnSyncOutput(.notRequested) }
        lock.withLock {
            if joinsWait { cleared += 1 }
            joinsWait = false
        }
        return InTurnSyncOutput(.committed(clearDirtyFlags: true))
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// A settle port, as `SettleFenceBindingTests`' fake.
private final class CoreSettlePort: LandKeeperSettlePort, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func runSettlePhaseInTurn<S: StateNodeProtocol>(
        state: S, settle: InTurnSettle, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(.notRequested, syncStream: [], settle: .empty(membershipEpoch: 0))
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// A transport whose in-turn witness re-enters its keeper (`syncTurnTicket(attachment:)`), as a port
/// that binds itself while it is asked would. The keeper's refusal answers nil; it records what
/// the re-entry got.
/// On the actor path this re-entry recurses (`syncTurnTicket` asks the witness again); the core
/// refuses it. `syncTurnTicket` is package-level and a real witness is an identity check, so
/// only this test double re-enters.
private final class ReenteringWitnessTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var answers: [Bool] = []
    private var armed = false
    /// Re-enters from the next witness call on. The keeper's init asks the witness off its
    /// executor (its refusal check), where a re-entry can't run.
    func arm() { lock.withLock { armed = true } }
    /// One entry per armed witness call: whether the re-entering ticket request got a ticket.
    var reentryGotTicket: [Bool] { lock.withLock { answers } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        if lock.withLock({ armed }), let keeper = keeper as? LandKeeper<RoutingPinState> {
            let ticket = keeper.assumeIsolated { $0.syncTurnTicket(attachment: nil) } // lint-allow: turns-isolated: the case is a witness that re-enters its keeper
            lock.withLock { answers.append(ticket != nil) }
        }
        return true
    }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// `ReenteringWitnessTransport`'s twin for the public state read: its armed witness calls
/// `stateSnapshot()` on its keeper during the step, and records what the read threw.
private final class SnapshotReenteringTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var errors: [(any Error)?] = []
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    /// One entry per armed witness call: what `stateSnapshot()` threw (nil: it answered).
    var readErrors: [(any Error)?] { lock.withLock { errors } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        if lock.withLock({ armed }), let keeper = keeper as? LandKeeper<RoutingPinState> {
            let error = keeper.assumeIsolated { keeper -> (any Error)? in // lint-allow: turns-isolated: the case is a witness that reads its keeper's state during a step
                do { _ = try keeper.stateSnapshot(); return nil } catch { return error }
            }
            lock.withLock { errors.append(error) }
        }
        return true
    }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

extension LiveLandTurns {
    /// Whether the core's side holds an empty keeper reference (tests): the core reaches its
    /// keeper only through the owner box, never through the side's actor-path stagings.
    func keeperReferenceIsEmptyForTesting() -> Bool { store.withSide { $0.keeperReference.keeper == nil } }
    /// Calls `hook` in each step that parks a requested-sync-work caller.
    func onSyncWorkWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.syncWorkWaitParked = hook
    }
    /// A stream that yields once a caller waits on the slot of `sequence` on the core's side
    /// (tests), or at once if one already does: the core-path twin of the keeper's
    /// `watchActionSlotForTesting(_:waiter: true)`, woken by `awaitActionResultBody`.
    func watchSlotWaiterForTesting(_ sequence: Int64) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        store.withSide { side in
            if side.coreInputReplies.slots.waits[sequence] != nil {
                continuation.yield()
                continuation.finish()
            } else {
                side.actions.slotWatchers[KeeperSlotWatchKey(waiter: true, sequence: sequence), default: []]
                    .append((id: UUID(), continuation: continuation))
            }
        }
        return stream
    }
    /// Calls `hook` in each step that parks a waiter-count test wait (`.awaitTest(.waitCount)`).
    func onWaitCountWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.waitCountWaitParked = hook
    }
    /// Calls `hook` in each step that parks a `waitForInFlightWorkForTesting` caller.
    func onInFlightWorkWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.inFlightWorkWaitParked = hook
    }
    /// The parked `.inFlightWorkIdle` and `.inputDrainIdle` test waits, from the per-kind
    /// witness (parks minus exits), read between steps (#953 §6).
    func parkedIdleWaitsForTesting() -> (inFlightWork: Int, inputDrainIdle: Int) {
        let hooks = store.testHooks
        func parked(_ kind: KeeperTestWaitKind) -> Int { hooks.testWaitParks[kind, default: 0] - hooks.testWaitExits[kind, default: 0] }
        return (parked(.inFlightWorkIdle), parked(.inputDrainIdle))
    }
    /// The model's test-wait gate (`testWaitsParked`), read between steps (#953 §4).
    func testWaitsParkedForTesting() -> Int { core.read { $0.testWaitsParked } }
    /// The two gate counters against the barrier, read between steps (#953 §4; Review on #1100):
    /// `testWaitsParked` equals the parked `.test` waits and `actionJobWaitsParked` the parked
    /// `.actionJobs` ones. Nil when both match, else what each side holds.
    func gateCounterMismatchForTesting() -> String? {
        let keys = core.barrierKeysForTesting
        let tests = keys.filter { if case .test = $0 { true } else { false } }.count
        let jobs = keys.filter { if case .actionJobs = $0 { true } else { false } }.count
        let counters = core.read { ($0.testWaitsParked, $0.actionJobWaitsParked) }
        return counters == (tests, jobs) ? nil : "testWaitsParked \(counters.0) vs \(tests) .test waits, actionJobWaitsParked \(counters.1) vs \(jobs) .actionJobs waits"
    }
    /// The per-kind witness: test waits of `kind` parked and ended since the start.
    func testWaitWitnessForTesting(_ kind: KeeperTestWaitKind) -> (parks: Int, exits: Int) {
        (store.testHooks.testWaitParks[kind, default: 0], store.testHooks.testWaitExits[kind, default: 0])
    }
    /// Steps that scanned the barrier for test waits (`answerTestWaits` past its gate).
    func testWaitReleaseScansForTesting() -> Int { store.testHooks.testWaitReleaseScans }
    /// Calls `hook` in each step that parks a `waitForInputDrainIdleForTesting` caller.
    func onInputDrainIdleWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.inputDrainIdleWaitParked = hook
    }
    /// Calls `hook` when `waitForDrainTaskForTesting` is about to await the teardown task.
    func onTeardownWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.teardownWaitParked = hook
    }
    /// Calls `hook` in each step that parks a `waitForActionJobs` caller.
    func onActionJobsWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.actionJobsWaitParked = hook
    }
    /// Calls `hook` in each step that parks a `stepTickOnce` caller in the barrier `ticks`.
    func onTickWaitParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.tickWaitParked = hook
    }
    /// Calls `hook` in the step where the schedule's in-flight loop tick ends (F6d n1).
    func onLoopTickEndForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.loopTickEnded = hook
    }
    /// Calls `hook` in each step that parks a `waitUntilDrained` caller on the drain's end.
    func onAwaitDrainedParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.awaitDrainedParked = hook
    }
    /// Ends the core (`.endCoreForTesting`), as the differential's harness does.
    /// A refusal (the drain flow's live teardown, `KeeperEndDuringTeardownRefusal`) is recorded
    /// as an issue, so a row that ends the core mid-teardown fails loudly (Review on #1362).
    func endCoreForTesting() async {
        do {
            _ = try await callNoted(.endCoreForTesting, cancellation: .ignoresCancel)
        } catch {
            Issue.record("endCoreForTesting was refused: \(error)")
        }
    }
    /// Closes the core's intake at the end of an `.awaitInitialized` step (the test-only close).
    func closeIntakeForTesting() async {
        store.withSide { side in side.coreInputReplies.closesIntakeForTesting = true }
        _ = try? await callNoted(.awaitInitialized, cancellation: .ignoresCancel)
    }
    /// Whether the empty-room timer's `.destroyTimer` key is armed on the core (#1446, tests).
    func destroyTimerArmedForTesting() -> Bool { store.withSide { $0.destroyTimerArmedOnCore } }
    /// The armed empty-room timer's fire, sent as its timer sends it (#1446, tests): a row calls
    /// it only after `destroyTimerArmedForTesting()` held. Awaited: a fire that started a drain
    /// or found one running answers once that drain ends.
    func fireDestroyTimerForTesting() async {
        _ = try? await callNoted(.destroyTimerFired, cancellation: .ignoresCancel)
    }
    /// The callers waiting in the core's barrier (tests).
    func barrierWaitersForTesting() -> Int { core.barrierWaitersForTesting }
    /// The barrier's waiters on exactly `key` (#953).
    func barrierWaitersForTesting(on key: KeeperBarrierKey) -> Int { core.barrierKeysForTesting.filter { $0 == key }.count }
    /// The generations each bulk freeze release answered, in order (#953 S-2).
    func freezeReleaseGenerationsForTesting() -> [UInt64] { store.testHooks.freezeReleaseGenerations ?? [] }
    /// Installs the freeze release history, which production builds never keep (Review on #1100).
    func recordFreezeReleasesForTesting() { store.testHooks.freezeReleaseGenerations = [] }
    /// The plain waits' exit witness for `kind` (`KeeperBarrierKey.witnessKind`): callers answered
    /// by an explicit release, and by the `.ended` backstop, since the start (Review on #1100 MF-2).
    func plainWaitExitsForTesting(_ kind: String) -> (releases: Int, backstops: Int) {
        (store.testHooks.plainWaitReleases[kind, default: 0], store.testHooks.plainWaitBackstops[kind, default: 0])
    }
    /// The freeze callers parked on `generation` (#953 W7; the barrier's payload holds it).
    func freezeWaitsForTesting(generation: UInt64) -> Int {
        core.barrierPayloadsForTesting.filter { if case let .freeze(g)? = $0.host { g == generation } else { false } }.count
    }
    /// The `through` of each parked `.actionJobs` wait (#953 W3), and the model's gate count.
    func actionJobWaitsForTesting() -> (through: [Int64], parked: Int) {
        (core.barrierKeysForTesting.compactMap { if case let .actionJobs(through) = $0 { through } else { nil } },
         core.read { $0.actionJobWaitsParked })
    }
}

extension LiveLandTurns {
    /// The core's state log (tests), on a `RoutingPinState` land.
    func logForTesting() -> [String] { core.read { ($0.state as! RoutingPinState).log } }
    func lastCommittedTickIdForTesting() -> Int64 { core.read { $0.lastCommittedTickId } }
    func joinSyncRequestTurnsForTesting() -> Int { core.read { $0.joinSyncRequestTurnsForTesting } }
    /// The ticks the parked `stepTickOnce` callers wait for (tests).
    func tickWaitsForTesting() -> [Int64?] { core.barrierKeysForTesting.compactMap { if case let .tick(id) = $0 { id } else { nil } } }
}

/// A land whose OnInitialize resolver throws: its initialization fails and it tears itself down.
private func makeFailingInitLand() -> LandDefinition<DeadlineTestState> {
    Land("core-path-init-failure", using: DeadlineTestState.self) {
        Rules {
            OnJoin { (state: inout DeadlineTestState, ctx: LandContext) in state.log.append("join:\(ctx.playerID.rawValue)") }
        }
        Lifetime {
            OnInitialize().prepare { _, ctx in InitFailureResolver(landID: ctx.landID) } apply: { (state: inout DeadlineTestState, _: DeadlineResolverOutput?, _: LandContext) in
                state.log.append("init")
            }
        }
    }
}

private let p1 = PlayerID("p1"), c1 = ClientID("c1"), s1 = SessionID("s1")

/// OnInitialize's validate throws it: a synchronous initialization failure.
private struct SyncInitFailure: Error {}

@Suite("A live keeper on the core path (#700 K2-2 4d-5 step 3a)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct KeeperCorePathTests {
    @Test("A live keeper builds a core")
    func liveKeeperBuildsACore() {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        #expect(keeper.liveTurns != nil)
    }

    @Test("Under .core, a live keeper builds its core, which runs OnInitialize, the join and the leave; the keeper's own model is not touched")
    func coreAnswersTheEntries() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        let core = try #require(keeper.liveTurns)
        #expect(core.ownerKeeper === keeper, "the core's weak owner is filled at the keeper's init")
        #expect(core.domain === keeper.domain, "one executor: the keeper's domain")

        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await core.logForTesting() == ["initialize", "join:p1"])
        #expect(await keeper.isDebugFrozen() == false)
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await core.logForTesting() == ["initialize", "join:p1", "leave:p1"])
        // The keeper's own model stays at its initial state: no keeper body ran.
        #expect((await keeper.differentialReadForTesting().model.state as! RoutingPinState).log.isEmpty)
        #expect(await keeper.differentialReadForTesting().model.didInitialize == false)
    }

    @Test("An entry that doesn't initialize doesn't initialize on the core: a setTransport sends no .initialize")
    func setTransportDoesNotInitialize() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        let transport = CycleTransport()
        await keeper.setTransport(transport)
        #expect(await keeper.isDebugFrozen() == false)
        let core = try #require(keeper.liveTurns)
        #expect(await core.logForTesting().isEmpty, "the setTransport and the read ran no OnInitialize")
        // The first initializing entry initializes, after the transport.
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await keeper.liveTurns?.logForTesting() == ["initialize", "join:p1"])
        await keeper.forceShutdown()
    }

    @Test("Under .core, the init's transport is attached through .setTransport's step: a witness that re-enters the keeper is refused (the land fails as a re-entry), not a nested-borrow trap")
    func initTransportWitnessReentryIsRefused() async throws {
        let transport = ReenteringWitnessTransport()
        // Deferred, so no eager start binds the core before the witness is armed.
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(
                definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                transport: transport
            )
        }
        transport.arm()
        // The step's guard refuses the re-entry and fails the land (`keeperReentry`), as the
        // actor path's `setTransport` guard does; the join then finds it shutting down.
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        #expect(transport.reentryGotTicket == [false], "the re-entry during the step's witness got no ticket")
        await keeper.waitUntilDrained()
    }

    @Test("Under .core, stateSnapshot() read by a witness during a step throws duringStep, never an empty snapshot, and the land fails as a re-entry")
    func stateSnapshotDuringStepIsRefused() async throws {
        let transport = SnapshotReenteringTransport()
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(
                definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                transport: transport
            )
        }
        transport.arm()
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        let errors = transport.readErrors
        #expect(errors.count == 1)
        let thrown = errors.first ?? nil
        #expect((thrown as? LandStateReadRefusal) == .duringStep, "the read threw \(String(describing: thrown))")
        #expect(keeper.failure?.kind == .keeperReentry)
        await keeper.waitUntilDrained()
    }

    /// A land failure (not a failed initialization's drain) goes through the core's
    /// `.failureTeardown` task, which holds the port until it sent `.drainStart`.
    @Test("Under .core, a land failed by a re-entering witness is torn down, and its keeper, core and transport are released")
    func landFailureReleasesTheCore() async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakCore: LiveLandTurns?
        weak var weakTransport: ReenteringWitnessTransport?
        do {
            let transport = ReenteringWitnessTransport()
            let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(
                    definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                    transport: transport
                )
            }
            transport.arm()
            await #expect(throws: JoinError.self) {
                try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            }
            #expect(await keeper.liveTurns?.failureTeardown.task != nil, "the failure went through the teardown task")
            await keeper.waitUntilDrained()
            await keeper.waitForDrainTaskForTesting()
            // The core's side holds an empty keeper reference: a core step's failure stages no
            // actor-path teardown, which would drain the keeper's own model and hold the keeper
            // (Review r3/r4 on #1037, mutant #4).
            let core = try #require(keeper.liveTurns)
            #expect(await core.keeperReferenceIsEmptyForTesting(), "the core's side reaches no keeper")
            weakKeeper = keeper
            weakCore = keeper.liveTurns
            weakTransport = transport
        }
        #expect(weakKeeper == nil, "the keeper is released")
        #expect(weakCore == nil, "the core is released")
        #expect(weakTransport == nil, "the transport is released")
    }

    @Test("A failed initialization tells the transport given at init that the land is destroyed")
    func failedInitializationNotifiesTheInitTransport() async throws {
        let transport = CycleTransport()
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<DeadlineTestState>(
                definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                landID: "init-failure:throw:notify-core", transport: transport
            )
        }
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
        await keeper.waitForDrainTaskForTesting()
        // The actor variant only: the hook reads the actor's teardown task (Review r3 on #1074).
        if keeper.liveTurns == nil { await keeper.waitForFailedInitializationTeardownForTesting() }
        #expect(transport.destroyedCount == 1)
    }

    /// Each forwarded input entry reaches the core: the core's log has its entry, and the
    /// keeper's own model, which would answer if the forward were gone, stays untouched.
    @Test("Under .core, the input entries forward: join(session:), the action entries, the client event and the server input reach the core")
    func inputEntriesForward() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        let core = try #require(keeper.liveTurns)
        _ = try await keeper.join(session: PlayerSession(playerID: p1.rawValue), clientID: c1, sessionID: s1, services: LandServices())
        let action = ActionEnvelope(typeIdentifier: String(describing: RoutingPinAction.self), payload: AnyCodable(RoutingPinAction(tag: "a")))
        _ = try await keeper.handleActionEnvelope(action, playerID: p1, clientID: c1, sessionID: s1)
        let submitted = ActionEnvelope(typeIdentifier: String(describing: RoutingPinAction.self), payload: AnyCodable(RoutingPinAction(tag: "s")))
        guard case .completed = try await keeper.submitAction(submitted, playerID: p1, clientID: c1, sessionID: s1) else {
            Issue.record("a tickless action without resolvers completes in its call")
            return
        }
        try await keeper.handleClientEvent(AnyClientEvent(RoutingPinClientEvent(tag: "e")), playerID: p1, clientID: c1, sessionID: s1)
        _ = await keeper.submitServerInput(RoutingPinInput(tag: "i"))
        #expect(await core.logForTesting() == ["initialize", "join:p1", "action:a", "action:s", "event:e", "input:i"])
        #expect((await keeper.differentialReadForTesting().model.state as! RoutingPinState).log.isEmpty, "no keeper body ran")
        await keeper.forceShutdown()
    }

    @Test("Under .core, the debug entries forward: a freeze is the core's, its drain and resume too")
    func debugEntriesForward() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        let core = try #require(keeper.liveTurns)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(10)))
        #expect(await keeper.isDebugFrozen() == true, "the keeper's own model isn't frozen; the core is")
        await keeper.debugResume(generation: 1)
        #expect(await keeper.isDebugFrozen() == false)
        // After the resume the core answers `.released`; the keeper's idle model would answer
        // `.drained` (Review r2 on #1037).
        #expect(await keeper.debugDrain(generation: 1, timeout: .seconds(10)) == .released)
        // The committed tick id is the core's (on a tickless land, the keeper's model has the
        // same value, so this one doesn't tell a missing forward apart).
        #expect(await keeper.debugLastCommittedTickId() == (await core.lastCommittedTickIdForTesting()))
        await keeper.forceShutdown()
    }

    @Test("Under .core, the sync queries forward: the core's attached port gets a ticket and a sync turn, which the keeper's model, with no port, would refuse")
    func syncQueriesForward() async throws {
        let transport = CycleTransport()
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await keeper.syncTurnTicket(attachment: keeper.attachmentForTesting) != nil)
        // The core runs the phase for the port it holds; the keeper's model, with no port bound,
        // would answer `.skipped`.
        let result = await keeper.syncTurnNow(attachment: keeper.attachmentForTesting, reason: .syncNow)
        #expect(result == .committed(clearDirtyFlags: true), "the core ran the sync turn for its attached port")
        await keeper.forceShutdown()
    }

    @Test("Under .core, settleTurn forwards: a freeze the core holds settles through a settle port; the keeper's own model, never frozen, would refuse it (P-B3)")
    func settleTurnForwards() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        // #1522: the settle runs on the attached port, for the holder of its attachment.
        let port = CoreSettlePort()
        _ = await keeper.attachTransport(port)
        await keeper.awaitInitialization()
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(10)))
        let outcome = await keeper.settleTurn(attachment: keeper.attachmentForTesting, fence: .init(generation: 1, deadline: ContinuousClock.now + .seconds(3600)))
        guard case .settled = outcome else {
            Issue.record("the core's freeze didn't settle: \(outcome)"); return
        }
        await keeper.debugResume(generation: 1)
        await keeper.forceShutdown()
    }

    @Test("Under .core, requestJoinSyncTurn forwards: the core's attached port has joins waiting, so the core runs one join sync turn; the keeper's own model, with no port, runs none (P-B3)")
    func requestJoinSyncTurnForwards() async throws {
        let transport = JoinsAwaitingTransport()
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport)
        let core = try #require(keeper.liveTurns)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await core.joinSyncRequestTurnsForTesting() == 0)
        transport.arm()
        await keeper.requestJoinSyncTurn()
        #expect(await core.joinSyncRequestTurnsForTesting() == 1, "the core ran no join sync turn")
        #expect(transport.clearingPhases == 1, "the join sync turn's phase didn't clear the wait once: \(transport.clearingPhases)")
        #expect(!transport.joinsWaiting, "joins still wait after the join sync turn")
        await keeper.forceShutdown()
    }

    @Test("Under .core, waitUntilDrained forwards: it parks on the core's drain and returns after the transport's held notice; the keeper, with no drain task, would return at once (P-B3)")
    func waitUntilDrainedForwards() async throws {
        let order = OrderLog()
        // The park and an early return both arrive here, so the first one is read at once.
        let gate = TestGate(), first = TestGate(), firsts = OrderLog()
        first.open()
        defer { gate.open() }
        let transport = GatedDestroyTransport(gate: gate, order: order)
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport)
        let core = try #require(keeper.liveTurns)
        await core.onAwaitDrainedParkForTesting { firsts.append("parked"); Task { await first.arrive() } }
        let stopping = Task { await keeper.forceShutdown() }
        guard await gate.waitForArrivals(1) else {
            Issue.record("the drain never reached the transport's notice"); return
        }
        let waiting = Task {
            await keeper.waitUntilDrained()
            order.append("drained")
            firsts.append("returned")
            await first.arrive()
        }
        // The waiter is held on the core's drain, not returned: the park's own step says so.
        guard await first.waitForArrivals(1), firsts.entries.first == "parked" else {
            Issue.record("waitUntilDrained didn't park on the core's drain: \(firsts.entries)"); gate.open(); return
        }
        #expect(order.entries.isEmpty)
        gate.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await waiting.value; await stopping.value }) {
            Issue.record("the drain never ended"); return
        }
        #expect(order.entries == ["notified", "drained"])
    }

    @Test("Under .core, awaitInitialization() initializes the core, not the keeper's own model")
    func awaitInitializationForwards() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        // Bounded: the call ignores cancellation, so a forward that parks it must fail by name.
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.awaitInitialization() }) else {
            Issue.record("awaitInitialization never returned"); return
        }
        #expect(await keeper.liveTurns?.logForTesting() == ["initialize"])
        #expect(await keeper.differentialReadForTesting().model.didInitialize == false, "the keeper's model didn't initialize")
        await keeper.forceShutdown()
    }

    @Test("Under .core, forceShutdown() stops the core: a later join is refused, and the keeper's own model neither initialized nor drained")
    func forceShutdownForwards() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        await keeper.forceShutdown()
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2"))
        }
        let keeperModel = await keeper.differentialReadForTesting().model
        #expect(keeperModel.didInitialize == false, "the keeper's model didn't initialize")
        #expect(!keeperModel.destroyHandlersStarted && !keeperModel.destructionFinished, "the keeper's model didn't drain")
    }

    @Test("Under .core, initialize() is the core's: it runs OnInitialize on the core, and a failed one throws its LandInitializationError")
    func initializeForwards() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        // Bounded, as `awaitInitializationForwards`.
        guard case let .finished(result) = await raceDeadline(.seconds(10), { try await keeper.initialize() }) else {
            Issue.record("initialize() never returned"); return
        }
        try result.get()
        #expect(await keeper.liveTurns?.logForTesting() == ["initialize"])
        #expect(await keeper.differentialReadForTesting().model.didInitialize == false, "the keeper's model didn't initialize")
        await keeper.forceShutdown()

        let failing = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<DeadlineTestState>(
                definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                landID: "init-failure:throw:initialize-forward"
            )
        }
        await #expect(throws: LandInitializationError.self) { try await failing.initialize() }
        await failing.waitUntilDrained()
    }

    /// Review r1 on #1074: the `.leave` hold comes after the initialization wait on both paths,
    /// so a leave on a land whose initialization failed throws without reaching it.
    @Test("A leave on a land whose initialization failed throws before the .leave hold")
    func leaveHoldAfterInitialization() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<DeadlineTestState>(
                definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                landID: "init-failure:throw:leave-hold-core"
            )
        }
        let arrivals = CorePathRunCounter()
        await keeper.installHolds { point in
            if point == .leave { arrivals.increment() }
        }
        // The leave starts the initialization, which fails. Bounded (Review r2 on #1074): a leave
        // held at `.leave` with no release would otherwise hang the case.
        guard case let .finished(.success(result)) = await raceDeadline(.seconds(10), { () async -> Result<Void, any Error> in
            do { return .success(try await keeper.leave(playerID: p1, clientID: c1)) } catch { return .failure(error) }
        }) else {
            Issue.record("the leave never returned"); return
        }
        if case .success = result { Issue.record("the leave succeeded on a land whose initialization failed") }
        #expect(arrivals.value == 0, "the leave reached .leave on a land whose initialization failed")
        await boundedWait("the drain") { await keeper.waitUntilDrained() }
    }

    /// Review r2 on #1074: the control for the case above. A leave on a land whose
    /// initialization succeeded reaches `.leave` once, so removing the hold fails here.
    @Test("A leave on an initialized land reaches the .leave hold once")
    func leaveHoldAfterASuccessfulInitialization() async throws {
        let keeper = LandKeeper<DeadlineTestState>(
            definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
            landID: "init-failure:ok:leave-hold-core"
        )
        guard try await withinDeadline("the join", { try await keeper.join(playerID: p1, clientID: c1, sessionID: s1) }) != nil else { return }
        let arrivals = CorePathRunCounter()
        await keeper.installHolds { point in
            if point == .leave { arrivals.increment() }
        }
        guard try await withinDeadline("the leave", { try await keeper.leave(playerID: p1, clientID: c1) }) != nil else { return }
        #expect(arrivals.value == 1, "the leave reached .leave \(arrivals.value) times")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// Review r1/r2 on #1037, MF1's second half: with no init transport, a first entry that
    /// attaches one must not let a synchronous initialization failure drain first (before
    /// d043fec9 the forward sent `.initialize` ahead of `.setTransport`, so the drain read no
    /// port and the transport never heard of the destruction).
    @Test("A synchronous initialization failure after a first setTransport notifies that transport")
    func syncInitFailureAfterSetTransportNotifies() async throws {
        let definition = Land("core-path-sync-init-failure", using: RoutingPinState.self) {
            Rules {}
            Lifetime {
                OnInitialize().validate { _, _ in Verdict { throw SyncInitFailure() } } apply: { _, _ in }
            }
        }
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(definition: definition, initialState: RoutingPinState(), autoStartLoops: false)
        }
        let transport = CycleTransport()
        await keeper.setTransport(transport)
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
        // The actor path's failed initialization tears down in a task of its own (Review r4).
        // The actor variant only: the hook reads the actor's teardown task (Review r3 on #1074).
        if keeper.liveTurns == nil { await keeper.waitForFailedInitializationTeardownForTesting() }
        #expect(transport.destroyedCount == 1)
    }

    @Test("Under .core, a released keeper leaves its core: the core holds it weakly")
    func coreHoldsTheKeeperWeakly() async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        let core: LiveLandTurns
        do {
            let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            weakKeeper = keeper
            core = try #require(keeper.liveTurns)
            await keeper.awaitInitialization()
        }
        #expect(weakKeeper == nil, "the core doesn't keep its keeper")
        #expect(core.ownerKeeper == nil)
    }

    // The transport cycle (S1): the transport holds its keeper; the drain detaches it.

    @Test("Attached transport that holds its keeper: without a drain the cycle holds (the case can see a leak)")
    func cycleHoldsWithoutADrain() async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakTransport: CycleTransport?
        do {
            let transport = CycleTransport()
            let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            transport.hold(keeper)
            await keeper.setTransport(transport)
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            weakKeeper = keeper
            weakTransport = transport
        }
        #expect(weakKeeper != nil && weakTransport != nil, "kept alive by the cycle")
        // Break it, so the leak ends with the case.
        await weakKeeper?.forceShutdown()
    }

    @Test("Attached transport that holds its keeper: forceShutdown detaches it, and both are released")
    func forceShutdownReleasesTheCycle() async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakTransport: CycleTransport?
        do {
            let transport = CycleTransport()
            // Deferred: the initialization runs in the join, which the case awaits, not in the
            // keeper's eager task, which holds the keeper until it returns.
            let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
            transport.hold(keeper)
            await keeper.setTransport(transport)
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            await keeper.forceShutdown()
            await keeper.waitForDrainTaskForTesting()
            weakKeeper = keeper
            weakTransport = transport
        }
        #expect(weakKeeper == nil, "the keeper is released")
        #expect(weakTransport == nil, "the transport is released")
    }

    @Test("Attached transport that holds its keeper: a failed initialization tears the land down, detaches it, and both are released")
    func failedInitializationReleasesTheCycle() async throws {
        weak var weakKeeper: LandKeeper<DeadlineTestState>?
        weak var weakTransport: CycleTransport?
        do {
            let transport = CycleTransport()
            // Deferred: the initialization runs in the join's call, which the case awaits, not in
            // the keeper's eager task, which holds the keeper until it returns and can outlive the
            // drain (a release flake under load).
            let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<DeadlineTestState>(
                    definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                    landID: "init-failure:throw:core", transport: transport
                )
            }
            transport.hold(keeper)
            await #expect(throws: JoinError.self) {
                try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            }
            await keeper.waitUntilDrained()
            // The drain finished; its task may not have returned yet (it holds the keeper), nor
            // the actor path's failed-initialization teardown task that ran it (it holds the
            // keeper until it returns, after the drain).
            await keeper.waitForDrainTaskForTesting()
            // The actor variant only: the hook reads the actor's teardown task (Review r3 on #1074).
            if keeper.liveTurns == nil { await keeper.waitForFailedInitializationTeardownForTesting() }
            weakKeeper = keeper
            weakTransport = transport
        }
        #expect(weakKeeper == nil, "the keeper is released")
        #expect(weakTransport == nil, "the transport is released")
    }

    // PR B, B1 (#700 K2-2 4d-5 step 3b): reads of the state and the players answer from the
    // land's owner on both paths.

    private func joinedKeeper() async throws -> LandKeeper<RoutingPinState> {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b1")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        return keeper
    }

    @Test("B1: currentState() answers the owner's state")
    func currentStateAnswersFromTheOwner() async throws {
        let keeper = try await joinedKeeper()
        #expect(await keeper.currentState().log == ["initialize", "join:p1"])
    }

    @Test("B1: currentStateLocated() answers the owner's state and its read position")
    func currentStateLocatedAnswersFromTheOwner() async throws {
        let keeper = try await joinedKeeper()
        let located = await keeper.currentStateLocated()
        #expect(located.state.log == ["initialize", "join:p1"])
        #expect(located.position.observedTickId == -1)
        #expect(located.recordsSyncStream == false, "no recorder")
    }

    @Test("B1: playerCount() and entrySession(for:) answer the owner's players")
    func playersAnswerFromTheOwner() async throws {
        let keeper = try await joinedKeeper()
        #expect(await keeper.playerCount() == 1)
        let entry = await keeper.entrySession(for: p1)
        #expect(entry?.clientID == c1 && entry?.sessionID == s1)
        #expect(await keeper.entrySession(for: PlayerID("nobody")) == nil)
    }

    @Test("B1: the seed, the mode and the in-turn sync flag are the same")
    func configReadsMatch() async throws {
        let keeper = try await joinedKeeper()
        #expect(await keeper.getRngSeed() == DeterministicSeed.fromLandID("core-path-b1"))
        #expect(await keeper.getMode() == .live)
        #expect(await keeper.isUsingInTurnSync() == false, "no transport attached")
        await keeper.setTransport(CycleTransport())
        #expect(await keeper.isUsingInTurnSync() == true, "an attached transport that syncs in turn")
    }

    /// Each counter is driven above zero on the owner, so a forward deleted reads the keeper's
    /// own model's zero and fails (Review r1 on #1063: both sides read zero before).
    @Test("B1: the counters answer the owner's model")
    func countersAnswerFromTheOwner() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(), autoStartLoops: false,
                                    landID: "core-path-b1-cap-core")
        await keeper.awaitInitialization()
        await keeper.setServerInputMaxInFlightForTesting(1)
        _ = await keeper.submitServerInput(RoutingPinInput(tag: "1"))
        #expect(await keeper.submitServerInput(RoutingPinInput(tag: "2")) == .refused(.overCap))
        #expect(await keeper.serverInputCapRejections == 1)
        await keeper.forceShutdown()

        let unhashable = LandKeeper<UnhashableTickState>(
            definition: Land("core-path-b1-unhashable", using: UnhashableTickState.self) {
                Rules {}
                Lifetime { Tick(every: .seconds(3600)) { state, _ in state.ticks += 1 } }
            },
            initialState: UnhashableTickState(), enableLiveStateHashRecording: true, autoStartLoops: false,
            landID: "core-path-b1-unhashable-core-\(UUID().uuidString)"
        )
        await unhashable.stepTickOnce()
        #expect(await unhashable.stateHashUnavailableCount >= 1)
        await unhashable.forceShutdown()
    }

    @Test("B4: the nonisolated reads (shared boxes) follow the owner: a failed initialization drains the land, and the keeper's reads show it")
    func nonisolatedReadsFollowTheOwner() async throws {
        let keeper = LandKeeper<DeadlineTestState>(
            definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
            landID: "init-failure:throw:b4-core"
        )
        #expect(keeper.isLive && keeper.definition.id == "core-path-init-failure")
        #expect(!keeper.hasPeriodicSync)
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
        #expect(keeper.isDraining, "the drain flag is set")
        // A failed initialization is not a land failure (`failure` stays nil on both paths);
        // B3's `submitLandFailure` case moves `failure`.
        #expect(keeper.failure == nil, "\(String(describing: keeper.failure))")
        #expect(keeper.destructionCause != nil, "the destruction cause is readable on the keeper")
    }

    @Test("B3: recordsSyncStream answers the owner's binding: a recording land records once a transport that syncs in turn is attached")
    func recordsSyncStreamFollowsTheOwner() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(),
                                    enableLiveStateHashRecording: true, autoStartLoops: false, landID: "core-path-b3")
        await keeper.awaitInitialization()
        #expect(await keeper.recordsSyncStream == false, "no transport")
        let transport = CycleTransport()
        await keeper.setTransport(transport)
        #expect(await keeper.recordsSyncStream == true, "a recorder and a transport that syncs in turn")
        await keeper.forceShutdown()
    }

    @Test("B3: submitLandFailure fails the owner's land (core gap: the core had no input for it), and the keeper's failure read shows it")
    func submitLandFailureFailsTheOwnersLand() async throws {
        let keeper = try await joinedKeeper()
        let failure = LandFailure(kind: .syncPlan, detail: "core-path", position: LandFailurePosition(stage: .syncPhase))
        await keeper.submitLandFailure(failure)
        // The submit posts the core's `landFailureSubmitted` mail (#1335 F5-0): the core steps it,
        // then `.landFailure` and its input turn; the drain wait returns after them.
        // `waitUntilDrained` returns at once when no drain has started, and the failure's mail is
        // taken by a step of its own: wait for the failure first. A resolver-less join leaves no
        // trailing step to take the mail ahead of the wait (#1424), which this row used to rely on.
        // That is `waitUntilDrained`'s documented contract ("Returns at once when no destruction
        // started"), not a lost failure: without this wait the row is red or green with
        // where the post's wake lands against the wait's entries, and the failure applies either
        // way (#1105, from #1431).
        #expect(await keeper.waitForFailureForTesting(), "the submitted failure was never applied")
        await keeper.waitUntilDrained()
        #expect(keeper.isDraining)
        #expect(keeper.failure?.detail == "core-path", "\(String(describing: keeper.failure))")
        // A second failure after the land started ending is dropped: the first cause stays.
        await keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "second", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.failure?.detail == "core-path")
    }

    @Test("B3: getReevaluationRecorder is the same recorder on both paths (the shared behavior)")
    func recorderIsTheBehaviors() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(),
                                    enableLiveStateHashRecording: true, autoStartLoops: false, landID: "core-path-b3-recorder")
        let recorder = try #require(await keeper.getReevaluationRecorder())
        if let core = keeper.liveTurns {
            #expect(core.keeperBehavior.reevaluationRecorder === recorder, "the core's behavior holds the same recorder")
        }
        await keeper.forceShutdown()
    }

    @Test("B3: transport calls after the destruction are counted on the owner's released stand-in")
    func lateCallsCountedOnTheOwner() async throws {
        let keeper = try await joinedKeeper()
        await keeper.setTransport(CycleTransport())
        await keeper.forceShutdown()
        #expect(await keeper.transportCallsAfterDestruction == 0)
        let standIn: (any LandKeeperTransport)?
        if let core = keeper.liveTurns {
            standIn = await core.releasedStandInForTesting()
        } else {
            standIn = await keeper.transportForTesting
        }
        let released = try #require(standIn as? ReleasedLandTransport, "the released stand-in is attached after the drain")
        await released.sendEventToTransport(AnyServerEvent(type: "late", payload: AnyCodable([String: Int]())), to: .all)
        await released.sendEventToTransport(AnyServerEvent(type: "later", payload: AnyCodable([String: Int]())), to: .all)
        #expect(await keeper.transportCallsAfterDestruction == 2, "late calls are counted, not dropped silently")
    }

    @Test("B5: a body's server-input submitter reaches the land's owner: the input is applied on the core path too")
    func bodyServerInputReachesTheOwner() async throws {
        let box = SISubmitterBox()
        let keeper = LandKeeper<RoutingPinState>(definition: makeSubmitterLand(box), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b5")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let submitter = try #require(box.value)
        let outcome = await submitter.submit(RoutingPinInput(tag: "from-body"))
        guard case .accepted = outcome else { Issue.record("refused: \(outcome)"); return }
        // The freeze waits for the in-flight work (the input's turn) on both paths.
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(30)))
        await keeper.debugResume(generation: 1)
        let log = await keeper.currentState().log
        #expect(log.contains("input:from-body"), "\(log)")
    }

    @Test("B2: initialize() runs OnInitialize once, on the land's owner, and throws a failed one's error")
    func initializeRunsOnTheOwner() async throws {
        let counter = CorePathRunCounter()
        // Not deferred: on the core path the core starts its initialization at once, so a keeper
        // that ran its own as well would count two runs.
        let keeper = LandKeeper<RoutingPinState>(definition: makeB2Land(counter), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b2-init")
        try await keeper.initialize()
        try await keeper.initialize()
        // The stop waits for the owner's initialization to end before it drains.
        await keeper.forceShutdown()
        #expect(counter.value == 1, "OnInitialize ran \(counter.value) times")

        let failing = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<DeadlineTestState>(definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false, landID: "init-failure:throw:b2:core")
        }
        await #expect(throws: LandInitializationError.self) { try await failing.initialize() }
        await failing.waitUntilDrained()
    }

    @Test("B2: waitForActionJobs waits for the owner's jobs: it returns after the gated resolver ended and its action applied")
    func waitForActionJobsWaitsOnTheOwner() async throws {
        let gate = try #require(CorePathGatedResolver.gates["core"])
        await gate.close()
        let keeper = LandKeeper<RoutingPinState>(definition: makeB2Land(CorePathRunCounter()), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b2-jobs")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        // The resolver stays held until the wait has parked (the core's park signal), so the
        // forward can't pass by a race
        // (Review r1 on #1063).
        let order = OrderLog(), parked = TestGate()
        parked.open()
        await try #require(keeper.liveTurns).onActionJobsWaitParkForTesting { order.append("parked"); Task { await parked.arrive() } }
        let arrivals = try #require(CorePathGatedResolver.arrivals["core"])
        let arrivedBefore = arrivals.arrivalCount
        let action = Task {
            try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: CorePathGatedAction.self), payload: AnyCodable(CorePathGatedAction(path: "core"))),
                playerID: p1, clientID: c1, sessionID: s1
            )
        }
        guard await arrivals.waitForArrivals(arrivedBefore + 1) else { Issue.record("the resolver never ran"); return }
        let waiter = Task {
            await keeper.waitForActionJobs()
            order.append("returned")
        }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("waitForActionJobs didn't park on the core's jobs: \(order.entries)"); await gate.open(); return
        }
        #expect(!order.entries.contains("returned"), "the wait returned with the job held")
        order.append("released")
        await gate.open()
        guard case .finished = await raceDeadline(.seconds(10), { await waiter.value }) else {
            Issue.record("waitForActionJobs never returned"); return
        }
        #expect(order.entries.suffix(2) == ["released", "returned"], "\(order.entries)")
        // The wait's contract: every job registered when it started has left the owner's table
        // (delivered). A tickless land applies the delivered action in its input drain, which
        // may run after the wait returns, so the log is read after a freeze settles the work.
        if let core = keeper.liveTurns {
            #expect(await core.differentialRead().model.actionJobs.isEmpty, "no job left on the core")
        } else {
            #expect(await keeper.differentialReadForTesting().model.actionJobs.isEmpty, "no job left on the keeper")
        }
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(30)))
        await keeper.debugResume(generation: 1)
        let log = await keeper.currentState().log
        #expect(log.contains("gated:core"), "the action applied: \(log)")
        _ = try await action.value
        await keeper.forceShutdown()
    }

    @Test("#953 W3: waitForActionJobs is keyed by the newest job when it arrived: an older job's end doesn't answer it, a job that starts later doesn't hold it")
    func actionJobWaitIsKeyedByTheNewestJob() async throws {
        let gates = try ["w3-a", "w3-b", "w3-c"].map { try #require(CorePathGatedResolver.gates[$0]) }
        for gate in gates { await gate.close() }
        defer { Task { for gate in gates { await gate.open() } } }
        let keeper = LandKeeper<RoutingPinState>(definition: makeB2Land(CorePathRunCounter()), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-w3-jobs")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        let core = try #require(keeper.liveTurns)
        func start(_ path: String) async throws -> Task<Void, any Error>? {
            let arrivals = try #require(CorePathGatedResolver.arrivals[path])
            let before = arrivals.arrivalCount
            let action = Task {
                _ = try await keeper.handleActionEnvelope(
                    ActionEnvelope(typeIdentifier: String(describing: CorePathGatedAction.self), payload: AnyCodable(CorePathGatedAction(path: path))),
                    playerID: p1, clientID: c1, sessionID: s1
                )
            }
            guard await arrivals.waitForArrivals(before + 1) else { Issue.record("\(path)'s resolver never ran"); return nil }
            return action
        }
        // Two jobs held, A older than B; then the caller, keyed by B.
        guard let actionA = try await start("w3-a"), let actionB = try await start("w3-b") else { return }
        let jobs = await core.differentialRead().model.actionJobs.keys.sorted()
        guard jobs.count == 2 else { Issue.record("two jobs held: \(jobs)"); return }
        let parked = TestGate()
        parked.open()
        await core.onActionJobsWaitParkForTesting { Task { await parked.arrive() } }
        let waiter = Task { await keeper.waitForActionJobs() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("waitForActionJobs didn't park"); return
        }
        #expect(await core.actionJobWaitsForTesting() == (through: [jobs[1]], parked: 1), "keyed by the newest job")
        #expect(await core.gateCounterMismatchForTesting() == nil)
        // A job that starts after the caller arrived (C, held to the end).
        guard let actionC = try await start("w3-c") else { return }
        // A's end: its action returns after the step that removed its job, so that step's
        // release has run. The caller is still parked (keyed by B, not A).
        await gates[0].open()
        guard case .finished(.success) = await raceDeadline(.seconds(10), { try await actionA.value }) else {
            Issue.record("A's action never returned, or threw"); return
        }
        #expect(await core.differentialRead().model.actionJobs[jobs[0]] == nil, "A's job is still in the table")
        #expect(await core.actionJobWaitsForTesting() == (through: [jobs[1]], parked: 1), "the older job's end answered the caller")
        // B's end answers it, C still held.
        await gates[1].open()
        guard case .finished = await raceDeadline(.seconds(10), { await waiter.value }) else {
            Issue.record("waitForActionJobs never returned with only a later job held"); return
        }
        guard case .finished(.success) = await raceDeadline(.seconds(10), { try await actionB.value }) else {
            Issue.record("B's action never returned, or threw"); return
        }
        #expect(await core.differentialRead().model.actionJobs.count == 1, "C is still held")
        #expect(await core.actionJobWaitsForTesting() == (through: [], parked: 0))
        await gates[2].open()
        guard case .finished(.success) = await raceDeadline(.seconds(10), { try await actionC.value }) else {
            Issue.record("C's action never returned, or threw"); return
        }
        await keeper.forceShutdown()
    }

    @Test("3c: the keeper's .actionComplete hold is reached on both paths, after the resolvers end and before the action applies")
    func actionCompleteHoldReached() async throws {
        // Its own (open) gate: the cases of the suite run in parallel.
        let key = "core-3c"
        let keeper = LandKeeper<RoutingPinState>(definition: makeB2Land(CorePathRunCounter()), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-3c-complete")
        let reached = CorePathRunCounter()
        await keeper.installHolds { point in
            if point == .actionComplete { reached.increment() }
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: String(describing: CorePathGatedAction.self), payload: AnyCodable(CorePathGatedAction(path: key))),
            playerID: p1, clientID: c1, sessionID: s1
        )
        #expect(reached.value == 1, "the hold was reached \(reached.value) times")
        await keeper.forceShutdown()
    }

    @Test("B2: stepTickOnce steps the land's owner: the committed tick goes from -1 to 0")
    func stepTickOnceStepsTheOwner() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b2-tick")
        await keeper.awaitInitialization()
        #expect(await keeper.debugLastCommittedTickId() == -1)
        await keeper.stepTickOnce()
        #expect(await keeper.debugLastCommittedTickId() == 0, "the owner stepped its tick")
        await keeper.forceShutdown()
    }

    /// MF1 (Review r1 on #1063): `stepTickOnce` returns after its tick's record was taken, as
    /// `runTick` returns after `submitTurnRecord`, not after the tick's step. The record's handoff
    /// is held at `.turnRecord`; the call returns only after the release. On the core the caller
    /// also parks in the barrier `ticks` (a send never parks, so its mutant fails at once).
    @Test("MF1: stepTickOnce on a recording tick land returns after the record's handoff, not after the step")
    func stepTickOnceReturnsAfterTheRecord() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(),
                                    enableLiveStateHashRecording: true, autoStartLoops: false,
                                    landID: "core-path-mf1-core-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let order = OrderLog()
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        await try #require(keeper.liveTurns).onTickWaitParkForTesting { order.append("parked") }
        let stepper = Task {
            await keeper.stepTickOnce()
            order.append("returned")
        }
        guard await record.waitForArrivals(1) else { Issue.record("the tick's record never reached its handoff"); return }
        #expect(await keeper.debugLastCommittedTickId() == 0, "the tick ran")
        order.append("released")
        record.open()
        let ended = await raceDeadline(.seconds(10)) { await stepper.value }
        guard case .finished = ended else { Issue.record("stepTickOnce never returned"); return }
        #expect(order.entries == ["parked", "released", "returned"])
        await keeper.forceShutdown()
    }

    /// Review r2 on #1063, MF1: two overlapping ticks whose records are taken out of order. Each
    /// tick's `.awaitTickRecord` is its own effect, so tick 1's record can be taken while tick 0's
    /// is still held: that answers tick 1's caller only; tick 0's caller still waits for tick 0.
    @Test("MF1: overlapping ticks' records taken out of order answer each caller at its own tick")
    func outOfOrderRecordsAnswerTheirOwnCaller() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(),
                                    enableLiveStateHashRecording: true, autoStartLoops: false,
                                    landID: "core-path-mf1-order-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let first = TestGate(), second = TestGate(), arrivals = TestGate()
        arrivals.open()
        defer { first.open(); second.open() }
        let counter = SequenceCounter()
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            let n = counter.next()
            await arrivals.arrive()
            await (n == 0 ? first : second).arrive()
        }
        let tick0 = Task { await keeper.stepTickOnce() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await arrivals.waitForArrivals(1) }) else { Issue.record("tick 0's record never reached its handoff"); return }
        let tick1 = Task { await keeper.stepTickOnce() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await arrivals.waitForArrivals(2) }) else { Issue.record("tick 1's record never reached its handoff"); return }
        #expect(await core.tickWaitsForTesting() == [0, 1], "both callers park, each on its tick")
        second.open()
        guard case .finished = await raceDeadline(.seconds(10), { await tick1.value }) else { Issue.record("tick 1's caller never returned"); return }
        // Tick 1's `.tickRecordTaken` step answered its callers; a read after it sees what's left.
        #expect(await core.tickWaitsForTesting() == [0], "tick 1's record answered tick 0's caller too")
        first.open()
        guard case .finished = await raceDeadline(.seconds(10), { await tick0.value }) else { Issue.record("tick 0's caller never returned"); return }
        #expect(await core.tickWaitsForTesting().isEmpty)
        await keeper.forceShutdown()
    }

    /// Review r2 on #1063: the barrier's branches that answer at once. A frozen land admits no
    /// tick; a draining one starts none. Each call returns with no tick and no parked wait.
    @Test("MF1: stepTickOnce on a frozen or draining tick land returns at once, no tick, no parked wait", arguments: ["frozen", "draining"])
    func refusedTickAnswersAtOnce(_ refusal: String) async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(), autoStartLoops: false,
                                    landID: "core-path-mf1-refused-\(refusal)-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let parks = SequenceCounter()
        await core.onTickWaitParkForTesting { _ = parks.next() }
        let drainHold = TestGate()
        defer { drainHold.open() }
        var shutdown: Task<Void, Never>?
        if refusal == "frozen" {
            #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(10)))
        } else {
            await keeper.installHolds(holdsDrainStart: true) { point in
                guard point == .drainStart else { return }
                await drainHold.arrive()
            }
            shutdown = Task { await keeper.forceShutdown() }
            guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await drainHold.waitForArrivals(1) }) else { Issue.record("the drain never started"); return }
        }
        // A forced shutdown's own turn takes a tick id before its drain: compare across the call.
        let before = await keeper.debugLastCommittedTickId()
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.stepTickOnce() }) else { Issue.record("stepTickOnce parked on a \(refusal) land"); return }
        #expect(await keeper.debugLastCommittedTickId() == before, "a \(refusal) land ticked")
        #expect(parks.current == 0, "a refused tick parked its caller")
        #expect(await core.tickWaitsForTesting().isEmpty)
        if refusal == "frozen" {
            await keeper.debugResume(generation: 1)
            await keeper.forceShutdown()
        } else {
            drainHold.open()
            await shutdown?.value
        }
    }

    /// Review r2 on #1063: the tickless branches. With nothing scheduled, the tick's own input
    /// drain runs and ends in its step: the caller is answered there and never parks.
    /// With a drain already scheduled (a server input's, held at its record), the tick schedules
    /// none and answers at once.
    @Test("MF1: a tickless stepTickOnce whose own drain ends in its step, or that finds a drain already scheduled, returns without parking")
    func ticklessTickBranches() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(),
                                    enableLiveStateHashRecording: true, autoStartLoops: false,
                                    landID: "core-path-mf1-tickless-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let order = OrderLog()
        await core.onTickWaitParkForTesting { order.append("parked") }
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.stepTickOnce() }) else { Issue.record("the empty tickless tick never returned"); return }
        order.append("returned")
        #expect(order.entries == ["returned"], "a caller answered in the tick's step was reported parked")
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let input = Task { _ = await keeper.submitServerInput(RoutingPinInput(tag: "held")) }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await record.waitForArrivals(1) }) else { Issue.record("the input's record never reached its handoff"); return }
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.stepTickOnce() }) else { Issue.record("the tick parked behind a scheduled drain"); return }
        #expect(order.entries == ["returned"], "the second tick parked")
        record.open()
        await input.value
        await keeper.forceShutdown()
    }

    /// Review r2 on #1063: a failing land's drain takes `.drainStart` on both paths, after the
    /// teardown told the transport, as the keeper's `runFailureTeardown` drains through
    /// `drainAfterIdleCheck`.
    @Test("A land failure's drain takes the .drainStart hold")
    func failureDrainTakesTheDrainStartHold() async throws {
        let keeper = try await joinedKeeper()
        let drainHold = TestGate()
        defer { drainHold.open() }
        await keeper.installHolds(holdsDrainStart: true) { point in
            guard point == .drainStart else { return }
            await drainHold.arrive()
        }
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "drain-start", position: LandFailurePosition(stage: .syncPhase)))
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await drainHold.waitForArrivals(1) }) else {
            Issue.record("the failure's drain never took .drainStart"); return
        }
        drainHold.open()
        await keeper.waitUntilDrained()
    }

    /// Review r3 on #1063: a cancelled `forceShutdown` caller stops waiting while the shared stop
    /// goes on, as the keeper's `SingleFlight.value` lets it go. The drain is held at its start:
    /// the cancelled second caller returns while the first still waits, and the first returns
    /// once the drain is let go.
    @Test("A cancelled forceShutdown caller returns while the shared stop goes on,")
    func cancelledStopCallerReturns() async throws {
        let keeper = try await joinedKeeper()
        let drainHold = TestGate()
        defer { drainHold.open() }
        await keeper.installHolds(holdsDrainStart: true) { point in
            guard point == .drainStart else { return }
            await drainHold.arrive()
        }
        let first = Task { await keeper.forceShutdown() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await drainHold.waitForArrivals(1) }) else {
            Issue.record("the stop's drain never reached its start"); return
        }
        let second = Task { await keeper.forceShutdown() }
        second.cancel()
        guard case .finished = await raceDeadline(.seconds(10), { await second.value }) else {
            Issue.record("a cancelled stop caller waited for the shared stop"); return
        }
        drainHold.open()
        guard case .finished = await raceDeadline(.seconds(10), { await first.value }) else {
            Issue.record("the first stop never returned"); return
        }
    }

    /// MF1: a cancelled caller steps no tick, as `runTick`'s first check.
    @Test("MF1: stepTickOnce from a cancelled task steps no tick")
    func cancelledStepTickOnceStepsNothing() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(), autoStartLoops: false,
                                    landID: "core-path-mf1-cancel-core")
        await keeper.awaitInitialization()
        let stepper = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await keeper.stepTickOnce()
        }
        await stepper.value
        #expect(await keeper.debugLastCommittedTickId() == -1, "a cancelled caller stepped a tick")
        await keeper.forceShutdown()
    }

    @Test("3c twin: waitForFailureForTesting parked before the failure is resumed by it")
    func failureWaiterResumed() async throws {
        let keeper = try await joinedKeeper()
        let parked = TestGate()
        parked.open()
        keeper.onDrainFlagWaiterParkedForTesting { Task { await parked.arrive() } }
        let waiter = Task { await keeper.waitForFailureForTesting(hangBound: .seconds(3)) }
        let didPark = await raceDeadline(.seconds(10)) { await parked.waitForArrivals(1) }
        guard case .finished(.success(true)) = didPark else {
            Issue.record("the waiter didn't park on the shared flag"); waiter.cancel(); return
        }
        await keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "3c", position: LandFailurePosition(stage: .syncPhase)))
        guard case let .finished(.success(resumed)) = await raceDeadline(.seconds(10), { await waiter.value }) else {
            Issue.record("the failure waiter never returned"); return
        }
        #expect(resumed, "resumed by the failure, not its bound")
        #expect(keeper.drainFlagWaitersForTesting.failure == 0)
        await keeper.waitUntilDrained()
    }

    @Test("3c twin: waitUntilDrainStartedForTesting parked before the drain is resumed by its start")
    func drainStartedWaiterResumed() async throws {
        let keeper = try await joinedKeeper()
        let parkedGate = TestGate()
        parkedGate.open()
        keeper.onDrainFlagWaiterParkedForTesting { Task { await parkedGate.arrive() } }
        let waiter = Task { await keeper.waitUntilDrainStartedForTesting() }
        let parked: Bool
        if case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parkedGate.waitForArrivals(1) }) { parked = true } else { parked = false }
        #expect(parked, "the waiter parks on the shared flag")
        // Without the twin the waiter parks on the keeper, which no core drain resumes.
        if !parked { waiter.cancel() }
        await keeper.forceShutdown()
        if case .timedOut = await raceDeadline(.seconds(10), { await waiter.value }) {
            Issue.record("the drain-start waiter never returned"); return
        }
        #expect(keeper.drainFlagWaitersForTesting.drainStarted == 0)
    }

    @Test("3c twin: failLandForTesting fails the owner's land before it returns,")
    func failLandFailsTheOwner() async throws {
        let keeper = try await joinedKeeper()
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "3c-fail", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.failure?.detail == "3c-fail")
        if let core = keeper.liveTurns {
            #expect(await core.differentialRead().failure?.detail == "3c-fail", "the core's side holds the failure")
        }
        await keeper.waitUntilDrained()
        #expect(keeper.isDraining)
    }

    /// P-B4 (Review r3 on #1037): `waitForDrainTaskForTesting` waits for the core's failure
    /// teardown task, held at `.landFailedTeardown` before the transport hears.
    @Test("P-B4: waitForDrainTaskForTesting returns only after the core's held failure teardown")
    func drainTaskWaitWaitsForTheTeardown() async throws {
        let keeper = try await joinedKeeper()
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "p-b4", position: LandFailurePosition(stage: .syncPhase)))
        guard await teardown.waitForArrivals(1) else { Issue.record("the teardown never reached its hold"); return }
        let core = try #require(keeper.liveTurns)
        let parked = TestGate()
        parked.open()
        await core.onTeardownWaitParkForTesting { Task { await parked.arrive() } }
        let order = OrderLog()
        let waiter = Task {
            await keeper.waitForDrainTaskForTesting()
            order.append("returned")
        }
        // The wait reaches the held task: one that returns without awaiting it never parks.
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait never awaited the held teardown"); return
        }
        order.append("released")
        teardown.open()
        _ = await raceDeadline(.seconds(10)) { await waiter.value }
        #expect(order.entries == ["released", "returned"])
        await keeper.waitUntilDrained()
    }

    /// P-B5 (plan §15's release-while-held case, mutant #12): the keeper's last outside reference
    /// goes while the core's failure teardown is held. The keeper is released at once (the task
    /// holds the core, not the keeper); a `setTransport` through the orphaned core sends nothing
    /// (`ownerKeeper` is nil, so the witness is never asked); after the release the held task
    /// finishes and the core goes too.
    @Test("P-B5: a keeper dropped while its core's failure teardown is held is released; the orphaned core attaches nothing")
    func keeperDroppedWhileTheTeardownIsHeld() async throws {
        let teardown = TestGate()
        defer { teardown.open() }
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakCore: LiveLandTurns?
        var core: LiveLandTurns?
        // A body's escaped submitter (Review r1 on #1063, nit): it holds the core weakly, so it
        // reaches the orphaned core only while the teardown holds it, after the failure.
        let submitterBox = SISubmitterBox()
        do {
            let keeper = LandKeeper<RoutingPinState>(definition: makeSubmitterLand(submitterBox), initialState: RoutingPinState(), autoStartLoops: false,
                                        landID: "core-path-pb5-\(UUID().uuidString)")
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            await keeper.installHolds { point in
                guard point == .landFailedTeardown else { return }
                await teardown.arrive()
            }
            await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "p-b5", position: LandFailurePosition(stage: .syncPhase)))
            guard await teardown.waitForArrivals(1) else { Issue.record("the teardown never reached its hold"); return }
            core = keeper.liveTurns
            weakKeeper = keeper
        }
        #expect(weakKeeper == nil, "the held teardown keeps the keeper")
        let late = WitnessCountingTransport()
        await core?.setTransport(late)
        #expect(late.askedCount == 0, "the orphaned core asked the witness")
        let submitter = try #require(submitterBox.value)
        #expect(await submitter.submit(RoutingPinInput(tag: "orphan")) == .refused(.draining), "the orphaned core admitted an input")
        teardown.open()
        await core?.waitForTeardownTasksForTesting()
        // The teardown sent `.drainStart`: the drain's effects hold the core until it finished.
        await core?.waitUntilDrained()
        weakCore = core
        core = nil
        #expect(weakCore == nil, "the core outlives its finished teardown")
    }

    /// P-B7 (#1004 r1): the failure path closes the attached transport's output gate once, for
    /// that failure, on both paths (`failLand`'s close, `LandKeeper.swift` `closeOutputs`).
    @Test("P-B7: a land failure closes the attached transport's gate once,")
    func landFailureClosesTheGateOnce() async throws {
        let transport = WitnessCountingTransport()
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                                    landID: "core-path-pb7-core", transport: transport)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "p-b7", position: LandFailurePosition(stage: .syncPhase)))
        #expect(transport.closedFor == ["p-b7"], "closes: \(transport.closedFor)")
        await keeper.waitUntilDrained()
        #expect(transport.closedFor == ["p-b7"], "a later close: \(transport.closedFor)")
    }

    /// Review r1 on #1063: after an early end (`endCoreForTesting`), no `.control` input that can
    /// park leaves its caller parked: nothing answers a barrier again. Each call is bounded.
    @Test("An ended core answers awaitInitialized and a stop that arrive before an initialization it never ran")
    func endedCoreAnswersTheInitializationWaits() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        let core = try #require(keeper.liveTurns)
        // Bound, not started: the side is borrowed by the step, the initialization never runs.
        await core.bindOwned()
        await core.endCoreForTesting()
        if case .timedOut = await raceDeadline(.seconds(10), { _ = try? await core.callNoted(.awaitInitialized, cancellation: .ignoresCancel) }) {
            Issue.record("awaitInitialized parked on an ended core")
        }
        if case .timedOut = await raceDeadline(.seconds(10), { await core.forceShutdown() }) {
            Issue.record("a stop parked on an ended core")
        }
    }

    /// #953 plan §6's mutant "`endCore` skips the `.initialized` release" (Review on #1100 MF-2):
    /// the `.ended` backstop gives the same `closed`, so only the exit witness tells the two apart.
    @Test("#953: endCore releases a caller parked on a running initialization: answered closed, by endCore's release, not by the .ended backstop")
    func endCoreReleasesTheInitializationWaiter() async throws {
        let gate = try #require(CorePathGatedResolver.gates["init-held"])
        await gate.close()
        // Every exit opens the gate, a `#require` throw included, so a failed run doesn't leave
        // the initialization's resolver held (#1105).
        defer { Task { await gate.open() } }
        let arrivals = try #require(CorePathGatedResolver.arrivals["init-held"])
        let arrivedBefore = arrivals.arrivalCount
        // Not deferred: the core starts its initialization at once, and the gate holds it.
        let keeper = LandKeeper<RoutingPinState>(definition: makeHeldInitLand(), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-init-held")
        let core = try #require(keeper.liveTurns)
        guard await arrivals.waitForArrivals(arrivedBefore + 1) else {
            Issue.record("the initialization's resolver never ran"); return
        }
        let waiter = Task { try await core.callNoted(.awaitInitialized, cancellation: .ignoresCancel) }
        // Both waits are bounded on the caller's side (#1105): the wait count's call cancels and
        // then awaits its call, and the end's call ignores cancellation, so a lost reply in either
        // would otherwise hang the case.
        guard case .finished = await raceDeadline(.seconds(10), { await core.waitForWaitCountForTesting(.initialization, atLeast: 1, within: .seconds(10)) }) else {
            Issue.record("the wait count's call never returned"); return
        }
        guard await core.barrierWaitersForTesting(on: .initialized) == 1 else {
            Issue.record("the caller didn't park on the running initialization"); return
        }
        guard case .finished = await raceDeadline(.seconds(10), { await core.endCoreForTesting() }) else {
            Issue.record("the core's end never returned"); return
        }
        guard case let .finished(answer) = await raceDeadline(.seconds(10), { try await waiter.value }) else {
            Issue.record("the initialization's waiter parked on an ended core"); return
        }
        if case let .failure(error) = answer {
            #expect(error as? TurnError == .closed, "\(error)")
        } else {
            Issue.record("the waiter got \(answer), not closed")
        }
        let exits = await core.plainWaitExitsForTesting("initialized")
        #expect(exits.releases == 1 && exits.backstops == 0, "endCore's release didn't answer it: \(exits)")
    }

    /// With the drain flow's teardown live (F5a), `.endCoreForTesting` is refused as a
    /// test-only answer, not by the engine's trap, and the drain finishes once the notice returns.
    @Test("With the drain flow, ending the core while its teardown is live is refused, and the drain then finishes")
    func endDuringTheDrainFlowIsRefused() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let transport = GatedDestroyTransport(gate: gate, order: OrderLog())
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport) // keeper-entry: allow the keeper whose drain flow the row ends early
        let core = try #require(keeper.liveTurns)
        let stopping = Task { await keeper.forceShutdown() }
        guard await gate.waitForArrivals(1) else { Issue.record("the drain never reached the transport's notice"); return }
        do {
            _ = try await core.callNoted(.endCoreForTesting, cancellation: .ignoresCancel)
            Issue.record("the end was answered while the teardown is live")
        } catch {
            #expect(error is KeeperEndDuringTeardownRefusal, "\(error)")
        }
        gate.open()
        guard case .finished = await raceDeadline(.seconds(10), { await stopping.value }) else {
            Issue.record("the stop never returned after the notice"); return
        }
        guard case .finished = await raceDeadline(.seconds(10), { await core.waitUntilDrained() }) else {
            Issue.record("the drain never finished"); return
        }
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
    }

    /// MF2 (Review r1 on #1063): on a tick land before its first tick, the hook's failure is
    /// applied before it returns, not queued for the next tick (`autoStartLoops: false` steps none).
    @Test("MF2: failLandForTesting fails a tick land before its first tick,")
    func failLandOnATickLandBeforeItsTick() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(), autoStartLoops: false,
                                    landID: "core-path-mf2-tick-core")
        await keeper.awaitInitialization()
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "mf2-tick", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.failure?.detail == "mf2-tick", "the failure waited for a tick")
        #expect(await keeper.debugLastCommittedTickId() == -1, "no tick ran")
        await keeper.waitUntilDrained()
    }

    /// MF2: on a tickless land whose input drain is held at its record's handoff, the failure is
    /// applied before the hook returns, not queued behind the drain.
    @Test("MF2: failLandForTesting fails a tickless land whose drain is held at its record,")
    func failLandWhileTheDrainIsHeld() async throws {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(),
                                    enableLiveStateHashRecording: true, autoStartLoops: false,
                                    landID: "core-path-mf2-tickless-core-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let submitter = Task { _ = await keeper.submitServerInput(RoutingPinInput(tag: "held")) }
        guard await record.waitForArrivals(1) else { Issue.record("the drain's record never reached its handoff"); return }
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "mf2-tickless", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.failure?.detail == "mf2-tickless", "the failure queued behind the held drain")
        record.open()
        _ = await raceDeadline(.seconds(10)) { await submitter.value }
        await keeper.waitUntilDrained()
    }

    /// A keeper whose writer-drain retry is held at the drain, so one unit of requested sync work
    /// stays open and a `waitForRequestedSyncTurnsForTesting` caller parks (#953 §4's pins).
    private func heldRetryKeeper(_ name: String) async throws -> (LandKeeper<CoreDiffState>, LiveLandTurns, CoreDiffTraceTransport, TestGate) {
        let port = CoreDiffTraceTransport(CoreDiffTrace())
        port.followUp = .deferred
        port.followUpPhasesLeft = 1
        port.drainBlocks = true
        let keeper = LandKeeper<CoreDiffState>(definition: coreDiffDefinition(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false)),
                                               initialState: CoreDiffState(), autoStartLoops: false, landID: "\(name)-\(UUID().uuidString)", transport: port)
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let parked = TestGate()
        parked.open()
        await core.onSyncWorkWaitParkForTesting { Task { await parked.arrive() } }
        _ = await keeper.syncTurnNow(attachment: keeper.attachmentForTesting, reason: .syncNow)
        return (keeper, core, port, parked)
    }

    /// #953 §4: the test-wait gate is only raised and lowered. The last test waiter withdrawn
    /// by its cancel lowers it in the withdrawal's hook, so the gate is 0 and the steps after it
    /// stop scanning the barrier (`waitCountParked`, which this replaces, stayed high).
    @Test("The last test waiter cancelled brings the test-wait gate back to 0, and later steps stop scanning for test waits (#953 §4)")
    func cancelledLastTestWaiterClearsTheGate() async throws {
        let (keeper, core, port, parked) = try await heldRetryKeeper("test-wait-cancel")
        defer { port.releaseDrain() }
        guard await port.drainEntered.waitFor("drain entered") else { Issue.record("the retry never waited"); return }
        let withdrawn = Task { await keeper.waitForRequestedSyncTurnsForTesting() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait didn't park on the core's sync work"); return
        }
        #expect(await core.testWaitsParkedForTesting() == 1)
        #expect(await core.gateCounterMismatchForTesting() == nil)
        withdrawn.cancel()
        guard case .finished = await raceDeadline(.seconds(10), { await withdrawn.value }) else {
            Issue.record("a cancelled wait never returned"); return
        }
        // Two queued steps: the first may still meet the withdrawal's hook; after it the gate is
        // exact, and a step scans only while a test wait is parked.
        await keeper.awaitInitialization()
        let scans = await core.testWaitReleaseScansForTesting()
        await keeper.awaitInitialization()
        await keeper.awaitInitialization()
        #expect(await core.testWaitReleaseScansForTesting() == scans, "a step scanned for test waits with none parked")
        #expect(await core.testWaitsParkedForTesting() == 0)
        let witness = await core.testWaitWitnessForTesting(.requestedSyncWork)
        #expect(witness.parks == 1 && witness.exits == 1, "parks \(witness.parks), exits \(witness.exits)")
        #expect(await core.barrierWaitersForTesting() == 0)
        port.releaseDrain()
        await keeper.forceShutdown()
    }

    /// #953 §4 (Review r2 on #1063, MF2, moved here from the differential suite): a writer-drain
    /// retry abandoned by an attach ends its work in `handleAbandoned`, which no `endOfStep`
    /// follows and no later input wakes. That step answers the parked `.requestedSyncWork` wait.
    @Test("A requested-sync-work test wait parked on a retry that the land's end abandons is answered by the abandonment's own step (#953 §4; #1522 §5.1: an attach no longer abandons it)")
    func abandonmentAnswersTheParkedTestWait() async throws {
        let (keeper, core, port, parked) = try await heldRetryKeeper("test-wait-abandon")
        defer { port.releaseDrain() }
        guard await port.drainEntered.waitFor("drain entered") else { Issue.record("the retry never waited"); return }
        let waiter = Task { await keeper.waitForRequestedSyncTurnsForTesting(atMost: 0) }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await parked.waitForArrivals(1) }) else {
            Issue.record("the wait didn't park on the core's sync work"); return
        }
        // The land's end abandons the retry left waiting on the port; its drain stays held.
        let stop = Task { await keeper.forceShutdown() }
        if case .timedOut = await raceDeadline(.seconds(10), { await waiter.value }) {
            Issue.record("the wait stranded after the retry was abandoned"); return
        }
        let witness = await core.testWaitWitnessForTesting(.requestedSyncWork)
        #expect(witness.parks == 1 && witness.exits == 1, "parks \(witness.parks), exits \(witness.exits)")
        port.releaseDrain()
        await stop.value
    }

    // #953 §3.1: the two kept-stop cases, moved here from the differential suite before the
    // stop's waits move onto the barrier (step 3).
    @Test("A drain that finishes while a tick land's stop waits for its shutdown record leaves the stop's wait to the stop: the core ends (endCore) without answering it, and it is answered .done only once the record is taken (Review r7 on #1004, should 1)")
    func drainFinishesWhileTheStopRecords() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "stop-record-overtaken", records: true)
        // The recorder's queue is a FIFO: a held submission ahead of the shutdown record keeps it
        // from being taken (the shutdown record's effect has no hold point of its own). With no
        // tick in flight, the stop's step stages the record at once.
        let recordHold = WatermarkGate()
        defer { recordHold.release() }
        await pair.harness.recorderSubmissions().submit(label: "held") { await recordHold.enterAndWait() }
        guard await recordHold.waitUntilEntered("the held submission") else { return }
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        let recording = await pair.harness.differentialRead().model
        let recordingStops = await pair.harness.barrierWaitersForTesting(on: .drained)
        #expect(recording.stopPhase == .recording && recordingStops == 1, "stop \(recording.stopPhase), waits \(recordingStops)")
        // A drain that overtakes the record (at 4d-5, the empty-room timer's): the flag, then the
        // owner's `.drainStart`.
        await pair.harness.markDraining(cause: .forceShutdown)
        await pair.harness.drive(.drainStart)
        guard await pair.harness.drainFinishes.waitFor("drain finished") else { Issue.record("the drain never finished: \(await pair.harness.differentialRead().model.drainPhase)"); return }
        let ended = await pair.harness.differentialRead().model
        // A barrier wait can't outlive the end: the kept caller moved to `stopCallersAfterEnd` (#953 §3.1).
        #expect(ended.stopCallersAfterEnd.count == 1, "the core's end answered the recording stop: kept \(ended.stopCallersAfterEnd), stop \(ended.stopPhase)")
        // A late stop after the end joins the kept one and is answered with it (Review r2 on
        // #1063, MF3).
        let late = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 2) else { return }
        #expect(await pair.harness.differentialRead().model.stopCallersAfterEnd.count == 2, "the late stop was answered before the record")
        recordHold.release()
        guard case .success(.done)? = await resultWithinHangBound(stop) else { Issue.record("the stop wasn't answered .done after its record"); return }
        guard case .success(.done)? = await resultWithinHangBound(late) else { Issue.record("the late stop wasn't answered .done after the record"); return }
    }

    @Test("A core ended before its drain finished (.endCoreForTesting; at 4d-5 a teardown) answers a recording tick stop's callers at once: nothing would answer them later (Review r8 on #1004, should 2)")
    func coreEndedBeforeTheDrainAnswersTheRecordingStop() async throws {
        let pair = await CoreDiffPair.make(CoreDiffShape(tick: true, joinResolvers: false, leaveResolver: false), "stop-record-ended", records: true)
        let recordHold = WatermarkGate()
        defer { recordHold.release() }
        await pair.harness.recorderSubmissions().submit(label: "held") { await recordHold.enterAndWait() }
        guard await recordHold.waitUntilEntered("the held submission") else { return }
        let stop = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 1) else { return }
        let recording = await pair.harness.differentialRead().model
        #expect(recording.stopPhase == .recording && recording.drainPhase == .notStarted, "stop \(recording.stopPhase), drain \(recording.drainPhase)")
        // A second stop before the drain finished joins the first (#953 §3.1, S-7): the early end
        // answers both.
        let second = Task { try await pair.harness.call(.shutdown) }
        guard await pair.harness.waitForInputs(named: "shutdown", count: 2) else { return }
        await pair.harness.drive(.endCoreForTesting)
        let answered = await resultWithinHangBound(stop)
        guard case .success(.done)? = answered else { Issue.record("the recording stop wasn't answered when the core ended: \(String(describing: answered))"); return }
        let answeredSecond = await resultWithinHangBound(second)
        guard case .success(.done)? = answeredSecond else { Issue.record("the second stop wasn't answered when the core ended: \(String(describing: answeredSecond))"); return }
    }
}

/// Counts OnInitialize runs (B2): the core path must run it once, on the core.
final class CorePathRunCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func increment() { lock.withLock { stored += 1 } }
    var value: Int { lock.withLock { stored } }
}

@Payload
struct CorePathGatedAction: ActionPayload {
    typealias Response = DebugFreezeAck
    let path: String
}

/// A resolver that waits on its path's gate (B2), so a wait for the action jobs must outlast it.
@PlainData
struct CorePathGatedResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = DebugFreezeGatedResolverOutput
    static let gates: [String: DebugFreezeGate] = [
        "actor": DebugFreezeGate(open: false), "core": DebugFreezeGate(open: false),
        "actor-3c": DebugFreezeGate(open: true), "core-3c": DebugFreezeGate(open: true),
        "w3-a": DebugFreezeGate(open: false), "w3-b": DebugFreezeGate(open: false), "w3-c": DebugFreezeGate(open: false),
        "init-held": DebugFreezeGate(open: false),
    ]
    let path: String

    /// Open gates, so each resolver's arrival is an event a test can wait for.
    static let arrivals: [String: TestGate] = {
        let gates = ["actor": TestGate(), "core": TestGate(), "w3-a": TestGate(), "w3-b": TestGate(), "w3-c": TestGate(), "init-held": TestGate()]
        for gate in gates.values { gate.open() }
        return gates
    }()

    func resolve(_ deps: NoServices) async throws -> DebugFreezeGatedResolverOutput {
        await Self.arrivals[path]?.arrive()
        await Self.gates[path]?.pass()
        return DebugFreezeGatedResolverOutput(ok: true)
    }
}

/// A tickless land with a counted OnInitialize and a gated resolver action (B2).
private func makeB2Land(_ counter: CorePathRunCounter) -> LandDefinition<RoutingPinState> {
    Land("core-path-b2", using: RoutingPinState.self) {
        Rules {
            HandleAction(CorePathGatedAction.self).prepare { _, action, _ in CorePathGatedResolver(path: action.path) } apply: { state, action, _, _ in
                state.log.append("gated:\(action.path)")
                return DebugFreezeAck(ok: true)
            }
        }
        Lifetime {
            OnInitialize { _, _ in counter.increment() }
        }
    }
}

/// A tickless land whose OnInitialize resolver waits on the `init-held` gate, so its
/// initialization stays running until a test opens it (Review on #1100 MF-2).
private func makeHeldInitLand() -> LandDefinition<RoutingPinState> {
    Land("core-path-init-held", using: RoutingPinState.self) {
        Rules {}
        Lifetime {
            OnInitialize().prepare { _, _ in CorePathGatedResolver(path: "init-held") } apply: { (state: inout RoutingPinState, _: DebugFreezeGatedResolverOutput?, _: LandContext) in
                state.log.append("init")
            }
        }
    }
}

/// A tickless land whose OnJoin hands its context's server-input submitter to `box` (B5).
private func makeSubmitterLand(_ box: SISubmitterBox) -> LandDefinition<RoutingPinState> {
    Land("core-path-b5", using: RoutingPinState.self) {
        Rules {
            OnJoin { _, ctx in box.value = ctx.serverInputs }
            HandleServerInput(RoutingPinInput.self) { state, input, _ in state.log.append("input:\(input.tag)") }
        }
    }
}

extension LiveLandTurns {
    /// The core's attached transport after its drain: the released stand-in (tests).
    func releasedStandInForTesting() -> (any LandKeeperTransport)? {
        store.withSide { $0.attachedTransport }
    }
}

/// Holds the core's destroy timers at `.destroyTimerFired`: the first arrival on `first`, every
/// later one on `later` (as LandDSLTests' actor-path case holds them).
private final class CoreDestroyTimerHolds: @unchecked Sendable {
    let first = TestGate()
    let later = TestGate()
    private let lock = NSLock()
    private var arrivals = 0

    func hold() async {
        let index = lock.withLock { () -> Int in
            arrivals += 1
            return arrivals
        }
        await (index == 1 ? first : later).arrive()
    }
}

extension LiveLandTurns {
    /// Whether the core's drain finished (tests).
    func drainFinishedForTesting() -> Bool { core.read { $0.drainPhase == .finished } }
    /// The core's player count (tests); the keeper's `playerCount()` still reads its own model.
    func playerCountForTesting() -> Int { core.read { $0.players.count } }
    /// How many callers wait for the core's drain to end (tests).
    func drainEndedWaitsForTesting() -> Int { core.barrierKeysForTesting.filter { $0 == .drainEnded }.count }
}

/// An ordered log a case writes from several tasks.
/// Numbers its calls from 0, across tasks.
private final class SequenceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
    /// The count so far, without moving it.
    var current: Int { lock.withLock { value } }
}

private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ entry: String) { lock.withLock { stored.append(entry) } }
    var entries: [String] { lock.withLock { stored } }
}

/// A transport whose `onLandDestroyed` waits at a gate, then logs "notified".
private final class GatedDestroyTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    let gate: TestGate
    let order: OrderLog
    init(gate: TestGate, order: OrderLog) { self.gate = gate; self.order = order }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {
        await gate.arrive()
        order.append("notified")
    }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

@Suite("The empty-room timer of a live keeper on the core path (#700 K2-2 4d-5)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct KeeperCoreDestroyTimerTests {
    private func makeKeeper(_ name: String) -> LandKeeper<DemoLandState> {
        let definition = Land(name, using: DemoLandState.self) {
            Lifetime { DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in } }
        }
        return LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
    }

    /// The core side's keeper reference is empty by design, so a timer staged through it would
    /// fire into nil: the core gets the timer's firing as its own input.
    @Test("The last leave arms the timer, and its firing drains the land")
    func timerDrains() async throws {
        let keeper = makeKeeper("core-destroy-timer")
        let core = try #require(keeper.liveTurns)
        // Held before the leave: a 1 ms timer could otherwise fire, and its drain clear the
        // ticket, before the case reads the timer (Review r2 on #1037).
        let holds = CoreDestroyTimerHolds()
        await keeper.installHolds { point in
            guard point == .destroyTimerFired else { return }
            await holds.hold()
        }
        defer { holds.first.open(); holds.later.open() }
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let timer = try #require(await keeper.destroyTimerForTesting(), "the last leave arms the timer")
        #expect(await holds.first.waitForArrivals(1))
        holds.first.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the timer never ended")
        }
        // The timer's task ends after the destruction it started, as on the actor path.
        #expect(await core.drainFinishedForTesting(), "the timer's task ended before its drain did")
        #expect(keeper.isDraining)
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) {
            Issue.record("the drain never ended")
        }
    }

    /// The actor path's timer task ends after the destruction it started (`shutdownIfIdle`
    /// awaits the drain), and `LandDSLTests` reads the finalize effects right after it: the
    /// core's firing must answer only once its drain ended (Review r2 on #1037, MF-a).
    @Test("The timer's task ends after the drain it started: after the transport heard of the destruction")
    func timerEndsAfterItsDrain() async throws {
        let order = OrderLog()
        let gate = TestGate()
        let transport = GatedDestroyTransport(gate: gate, order: order)
        let definition = Land("core-destroy-timer-order", using: DemoLandState.self) {
            Lifetime { DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in } }
        }
        let keeper = LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false, transport: transport)
        let holds = CoreDestroyTimerHolds()
        await keeper.installHolds { point in
            guard point == .destroyTimerFired else { return }
            await holds.hold()
        }
        defer { holds.first.open(); holds.later.open(); gate.open() }
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let timer = try #require(await keeper.destroyTimerForTesting())
        #expect(await holds.first.waitForArrivals(1))
        let ended = Task {
            await timer.value
            order.append("timer-ended")
        }
        holds.first.open()
        // The drain reached the transport's notice, which waits at the gate; the firing's caller
        // is parked on the drain's end meanwhile, which forces the order (Review r4 on #1037).
        #expect(await gate.waitForArrivals(1))
        let core = try #require(keeper.liveTurns)
        #expect(await core.drainEndedWaitsForTesting() == 1, "the firing's caller isn't parked while the drain runs")
        #expect(order.entries.isEmpty)
        gate.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await ended.value }) {
            Issue.record("the timer never ended")
        }
        #expect(order.entries == ["notified", "timer-ended"])
    }

    /// The keeper's deinit cancels its armed timer; on the core path the ticket is on the core's
    /// side, which the core's deinit cancels.
    @Test("A keeper dropped with a long timer armed: the timer's task is cancelled, not left asleep until its deadline")
    func droppedKeeperCancelsTheTimer() async throws {
        let timer: Task<Void, Never>
        do {
            let definition = Land("core-destroy-timer-long", using: DemoLandState.self) {
                Lifetime { DestroyWhenEmpty(after: .seconds(3600)) { _, _ in } }
            }
            let keeper = LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
            let playerID = PlayerID("p1"), clientID = ClientID("c1")
            try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
            try await keeper.leave(playerID: playerID, clientID: clientID)
            timer = try #require(await keeper.destroyTimerForTesting(), "the last leave arms the timer")
        }
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the dropped keeper's timer kept sleeping")
        }
    }

    /// A rejoin cancels the armed timer, not only forgets it: its task ends instead of sleeping
    /// to its deadline (Review r3 on #1037, mutant #22).
    @Test("A rejoin cancels the armed timer: its task ends at once, and nothing drains")
    func rejoinCancelsTheTimer() async throws {
        let definition = Land("core-destroy-timer-rejoin", using: DemoLandState.self) {
            Lifetime { DestroyWhenEmpty(after: .seconds(600)) { _, _ in } }
        }
        let keeper = LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let timer = try #require(await keeper.destroyTimerForTesting(), "the last leave arms the timer")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s2"))
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the rejoin left the timer asleep")
        }
        #expect(!keeper.isDraining)
        let core = try #require(keeper.liveTurns)
        #expect(await core.playerCountForTesting() == 1, "the rejoined player is the core's")
        await keeper.forceShutdown()
    }

    /// The firing ends the land, so a closed intake must still admit it (`.control`); refused,
    /// the facade's `try?` would swallow `.closed` and the room would never be destroyed. Nothing
    /// in production closes the intake before the owner's end, so the case uses the test-only
    /// close (Review r4 on #1037; P-B10).
    @Test("A closed intake still admits the empty-room timer's firing, which drains the room")
    func closedIntakeAdmitsTheFiring() async throws {
        let definition = Land("core-destroy-timer-closed-intake", using: DemoLandState.self) {
            Lifetime { DestroyWhenEmpty(after: .seconds(600)) { _, _ in } }
        }
        let keeper = LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let core = try #require(keeper.liveTurns)
        try #require(await core.destroyTimerArmedForTesting(), "the last leave arms the timer")
        await core.closeIntakeForTesting()
        #expect(!keeper.isDraining)
        if case .timedOut = await raceDeadline(.seconds(10), { await core.fireDestroyTimerForTesting() }) {
            Issue.record("the firing never returned"); return
        }
        #expect(keeper.isDraining, "the closed intake refused the firing")
    }

    /// After the core ended (`.endCoreForTesting`; the owner's end later), an armed timer's
    /// firing answers at once instead of parking in `drainEnded`, which nothing answers again,
    /// and the end cancels the armed ticket's task (Review r4 on #1037; P-B11).
    @Test("A destroy-timer firing after the core ended returns, and the end cancels the armed timer")
    func firingAfterEndCoreReturns() async throws {
        let definition = Land("core-destroy-timer-ended", using: DemoLandState.self) {
            Lifetime { DestroyWhenEmpty(after: .seconds(600)) { _, _ in } }
        }
        let keeper = LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let core = try #require(keeper.liveTurns)
        try #require(await core.destroyTimerArmedForTesting(), "the last leave arms the timer")
        await core.endCoreForTesting()
        #expect(await keeper.destroyDeadlineForTesting() == nil, "the end left the armed timer's key live (#1446)")
        if case .timedOut = await raceDeadline(.seconds(10), { await core.fireDestroyTimerForTesting() }) {
            Issue.record("the firing after the end parked its caller")
        }
    }

    /// A rejoin replaces the ticket after the timer's own check: the core's step checks the
    /// ticket, so the stale timer doesn't drain (the keeper's #896 guard, on the core).
    @Test("A timer whose ticket was replaced after its own check doesn't drain")
    func staleTimerDoesNotDrain() async throws {
        let keeper = makeKeeper("core-stale-destroy-timer")
        let holds = CoreDestroyTimerHolds()
        await keeper.installHolds { point in
            guard point == .destroyTimerFired else { return }
            await holds.hold()
        }
        defer { holds.first.open(); holds.later.open() }
        let playerID = PlayerID("p1"), clientID = ClientID("c1"), sessionID = SessionID("s1")

        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: sessionID)
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let stale = try #require(await keeper.destroyTimerForTesting())
        #expect(await holds.first.waitForArrivals(1), "the first timer is past its own check")

        // A rejoin cancels the first ticket, and a leave arms a second timer.
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: sessionID)
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let current = try #require(await keeper.destroyTimerForTesting())
        #expect(current != stale)

        holds.first.open()
        // A stale ticket answers the firing at once; bounded, so a firing parked on a drain
        // fails by name.
        if case .timedOut = await raceDeadline(.seconds(10), { await stale.value }) {
            Issue.record("the stale timer never ended"); return
        }
        try #require(!keeper.isDraining, "the stale timer drained the land")

        // Control: the current timer drains.
        #expect(await holds.later.waitForArrivals(1))
        holds.later.open()
        // The current timer's task ends after the drain it started (MF-a).
        if case .timedOut = await raceDeadline(.seconds(10), { await current.value }) {
            Issue.record("the current timer never ended"); return
        }
        #expect(keeper.isDraining)
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) {
            Issue.record("the drain never ended")
        }
    }
}
/// A wait bounded at 10 s, recorded as a failure instead of a hang (Review r1 on #1074, nit):
/// a suite's time limit doesn't interrupt a test blocked on a task's value.
private func boundedWait(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: @escaping @Sendable () async -> Void) async {
    if case .timedOut = await raceDeadline(.seconds(10), { await body() }) {
        Issue.record("\(what) never returned", sourceLocation: sourceLocation)
    }
}

/// The loops of a live keeper (#700 K2-2 4d-5 PR C, 4e), on the core's timer since F6d (#762):
/// a tick land with the loops started, on a manual turn clock (`ManualTickClock`, bound as the
/// keeper's `KeeperTurnClock`). The core reports each sleep; the case advances to its instant.
/// The routing-pin land's sync loop runs at the tick's interval (an hour), so one timer serves
/// both, and every fire runs the sync, then the tick.
@Suite("The loops of a live keeper on the core path (#700 K2-2 4d-5 PR C, 4e; F6d)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct KeeperCoreLoopTests {
    private func looping(_ clock: ManualTickClock, _ name: String, autoStartLoops: Bool = true) -> LandKeeper<RoutingPinState> {
        KeeperTurnClock.$forNewKeepers.withValue(clock) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(),
                                        autoStartLoops: autoStartLoops, enableLoopPhaseOffset: false, landID: "core-loops-\(name)")
        }
    }

    /// `looping`, with the live state-hash recording on, so each tick submits a record and its
    /// handoff takes `.turnRecord` on both paths.
    private func loopingRecorded(_ clock: ManualTickClock, _ name: String) -> LandKeeper<RoutingPinState> {
        KeeperTurnClock.$forNewKeepers.withValue(clock) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(),
                                        enableLiveStateHashRecording: true, enableLoopPhaseOffset: false,
                                        landID: "core-loops-\(name)-\(UUID().uuidString)")
        }
    }

    private let interval = Duration.seconds(3600)

    /// Advances through `count` loop instants, each after the core reached its sleep.
    private func tick(_ clock: ManualTickClock, _ count: Int) async throws {
        for k in 0..<count {
            let deadline = try #require(await clock.nextSleep(), "no deadline before tick \(k)")
            clock.advance(to: deadline)
        }
        // The last tick ran once the core reached its next sleep.
        _ = try #require(await clock.nextSleep(), "no deadline after the last tick")
    }

    /// Returns once `condition` holds on the core (it is read between the core's jobs), or
    /// records a failure at the hang bound.
    private func until(_ what: String, _ core: LiveLandTurns, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @escaping @Sendable (borrowing KeeperModel) -> Bool) async {
        let reached = await withinHangBound {
            while !(await core.readModelForTesting(condition)) { await Task.yield() } // wall-clock: reads the core's model between its jobs after the test stepped the clock; no time passes, bounded by the hang bound
        }
        if !reached { Issue.record("\(what) never held", sourceLocation: sourceLocation) }
    }

    @Test("4e: the loops tick on the core's clock: five instants, ticks 0 to 4")
    func loopTicks() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "ticks-core")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        try await tick(clock, 5)
        #expect(await keeper.debugLastCommittedTickId() == 4)
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    @Test("4e: the drain ends the core's loops: no schedule, no timer, and no tick after it")
    func drainEndsTheLoops() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "drain")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        try await tick(clock, 2)
        let core = try #require(keeper.liveTurns)
        let running = await core.loopScheduleForTesting()
        #expect(running?.tickInterval != nil && running?.syncInterval != nil, "both loops run")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
        #expect(await core.loopScheduleForTesting() == nil, "the drain ended the loops")
        let committed = await keeper.debugLastCommittedTickId()
        clock.advance(to: clock.now + .seconds(36_000))
        #expect(await keeper.debugLastCommittedTickId() == committed)
    }

    @Test("4e S2: a restart supersedes the loops: a fresh schedule from now, and one tick per instant")
    func restartCancelsTheOldLoops() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "restart")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        let first = try #require(await clock.nextSleep(), "the loops never slept")
        clock.advance(to: first + .seconds(-1))
        await core.restartLoopsForTesting()
        let restarted = try #require(await core.loopScheduleForTesting())
        #expect(restarted.nextTick == clock.now + interval && restarted.tickInFlight == nil, "\(restarted)")
        // The old instant is dropped with the superseded timer: no tick at it.
        let before = await keeper.debugLastCommittedTickId()
        clock.advance(to: first)
        try await tick(clock, 3)
        #expect(await keeper.debugLastCommittedTickId() == before + 3, "one tick per instant")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n9) Review on rev 1 (#1440): a restart while a loop tick's record is held. The old tick's
    /// record, taken after the restart, leaves the new schedule's next tick and timer as they were.
    @Test("F6d n9: an old loop tick ending after a restart leaves the new schedule as it was")
    func oldLoopKeepsOffTheNewDeadline() async throws {
        let clock = ManualTickClock()
        let keeper = loopingRecorded(clock, "restart-deadline")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        let recordHold = TestGate()
        defer { recordHold.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await recordHold.arrive()
        }
        let first = try #require(await clock.nextSleep(), "no first deadline")
        clock.advance(to: first)
        guard await recordHold.waitForArrivals(1) else {
            Issue.record("tick 0's record never reached its handoff"); return
        }
        clock.advance(to: first + .seconds(1))
        await core.restartLoopsForTesting()
        let restarted = try #require(await core.loopScheduleForTesting())
        #expect(restarted.nextTick == first + .seconds(1) + interval && restarted.tickInFlight == nil, "\(restarted)")
        recordHold.open()
        await until("tick 0's end", core) { $0.ticksInFlight == 0 }
        #expect(await core.loopScheduleForTesting() == restarted, "the old tick's end moved the new schedule")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n2) Review r1 on #1074 (the orphaned core): a worker that holds the core keeps it alive
    /// after its keeper is released. The loops' next fire ends them and steps nothing: no tick
    /// runs on a land nobody owns.
    @Test("F6d n2: a fire after the keeper is released ends the loops and runs no tick")
    func orphanedCoreRunsNoTick() async throws {
        let clock = ManualTickClock()
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        var core: LiveLandTurns?
        do {
            let keeper = looping(clock, "orphan")
            // Weak: the race's task keeps its closure until after it resumes this test, so a strong
            // capture can outlive the scope and fail the release check below (#614, Linux).
            await boundedWait("the initialization") { [weak keeper] in await keeper?.awaitInitialization() }
            core = keeper.liveTurns
            weakKeeper = keeper
        }
        #expect(weakKeeper == nil, "the keeper is released")
        let held = try #require(core)
        let first = try #require(await clock.nextSleep(), "no first deadline")
        clock.advance(to: first)
        await until("the loops' end", held) { $0.loops == nil }
        #expect(await held.differentialRead().model.lastCommittedTickId == -1, "a tick ran on the orphaned core")
        core = nil
    }

    /// Review r3 on #1063: a cancelled stop caller returns while the shutdown turn's record is
    /// held, on both paths: the keeper's second caller leaves its `SingleFlight` wait, and the
    /// first returns once the record is taken. Both paths take `.turnRecord` for that record.
    @Test("A cancelled stop caller returns while the shutdown record is held, and the first returns after it,")
    func cancelledStopWhileTheShutdownRecordIsHeld() async throws {
        let clock = ManualTickClock()
        let keeper = loopingRecorded(clock, "stop-record-core")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let recordHold = TestGate()
        defer { recordHold.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await recordHold.arrive()
        }
        let first = Task { await keeper.forceShutdown() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await recordHold.waitForArrivals(1) }) else {
            Issue.record("the shutdown turn's record never reached .turnRecord"); return
        }
        let second = Task { await keeper.forceShutdown() }
        second.cancel()
        guard case .finished = await raceDeadline(.seconds(10), { await second.value }) else {
            Issue.record("a cancelled stop caller waited for the held record"); return
        }
        recordHold.open()
        guard case .finished = await raceDeadline(.seconds(10), { await first.value }) else {
            Issue.record("the first stop never returned after its record"); return
        }
        #expect(recordHold.arrivalCount == 1, "records held: \(recordHold.arrivalCount)")
    }

    /// L2 (P-C1, decided (a)): a tick whose record's handoff runs past later instants starts no
    /// other tick, and the next tick is the first instant on the grid after the record is taken.
    /// The in-flight tick holds the schedule (`tickInFlight`); its end skips (plan §D4).
    @Test("4e L2: a tick whose record handoff is held across three instants starts no other tick; the schedule skips to the next instant")
    func tickOverrunWithAHeldRecord() async throws {
        let clock = ManualTickClock()
        let keeper = loopingRecorded(clock, "overrun-core")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let recordHold = TestGate()
        defer { recordHold.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await recordHold.arrive()
        }
        let core = try #require(keeper.liveTurns)
        let first = try #require(await clock.nextSleep(), "no first deadline")
        clock.advance(to: first)
        guard await recordHold.waitForArrivals(1) else {
            Issue.record("tick 0's record never reached its handoff"); return
        }
        let held = try #require(await core.loopScheduleForTesting())
        #expect(held.tickInFlight?.scheduled == first && held.tickInFlight?.tickId == 0 && held.nextTick == nil, "\(held)")
        // Three more instants pass while tick 0's record is held.
        let late = first + interval * 3
        clock.advance(to: late)
        recordHold.open()
        await until("tick 0's end", core) { $0.loops?.tickInFlight == nil }
        let settled = try #require(await core.loopScheduleForTesting())
        #expect(settled.nextTick == late + interval, "the schedule didn't settle on the next instant: \(settled)")
        let committed = await keeper.debugLastCommittedTickId()
        #expect(recordHold.arrivalCount == 1 && committed == 0, "a tick started while tick 0's record was held: handoffs \(recordHold.arrivalCount), last tick \(committed)")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// L8 (P-C4): a loop instant reached after the drain's start adds no tick: the drain's step
    /// ended `.loops`, and its timer with it.
    @Test("4e L8: an instant reached after the drain started adds no tick to the drain's own")
    func wokenLoopAfterTheDrainTicksNothing() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "woken-\(UUID().uuidString)")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let port = DestroyGatedTransport()
        defer { port.gate.open() }
        await keeper.setTransport(port)
        let first = try #require(await clock.nextSleep(), "no first deadline")
        let before = await keeper.debugLastCommittedTickId()
        let shutdown = Task { await keeper.forceShutdown() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await port.gate.waitForArrivals(1) }) else { Issue.record("the drain never notified"); return }
        let atNotice = await keeper.debugLastCommittedTickId()
        clock.advance(to: first)
        let afterInstant = await keeper.debugLastCommittedTickId()
        port.gate.open()
        await boundedWait("the shutdown") { await shutdown.value }
        #expect(atNotice == before + 1, "the drain's own final tick: \(before) -> \(atNotice)")
        #expect(afterInstant == atNotice, "the loops ticked after the drain started: \(atNotice) -> \(afterInstant)")
    }

    /// L8's baseline (P-C4): with the loops asleep, the drain itself commits one final tick, the
    /// forced shutdown's turn (`shutdownTurnBetweenTicksBody`).
    @Test("4e L8 baseline: a drain with the loops asleep commits its own final tick, one")
    func drainAloneTicks() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "control-\(UUID().uuidString)")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        _ = try #require(await clock.nextSleep(), "no first deadline")
        let before = await keeper.debugLastCommittedTickId()
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
        let after = await keeper.debugLastCommittedTickId()
        #expect(after == before + 1, "the drain commits its own final tick, one: \(before) -> \(after)")
    }

    /// L10 (P-C5): a failing land emits no `.drainStarting`; the step that asks for its teardown
    /// ends the loops, before the transport hears (held at `.landFailedTeardown`).
    @Test("4e L10: a land failure ends the loops before its teardown's drain starts")
    func landFailureEndsTheLoops() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "failure-\(UUID().uuidString)")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        let core = try #require(keeper.liveTurns)
        #expect(await core.loopScheduleForTesting() != nil, "the loops run")
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "l10", position: LandFailurePosition(stage: .syncPhase)))
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await teardown.waitForArrivals(1) }) else { Issue.record("the teardown never started"); return }
        #expect(await core.loopScheduleForTesting() == nil, "the loops run on after the failure")
        teardown.open()
        await boundedWait("the drain") { await keeper.waitUntilDrained() }
    }

    @Test("4e S2: a keeper dropped without a drain releases its core while the loops sleep")
    func droppedKeeperReleasesTheCore() async throws {
        let clock = ManualTickClock()
        weak var weakCore: LiveLandTurns?
        do {
            let keeper = looping(clock, "dropped")
            await boundedWait("the initialization") { await keeper.awaitInitialization() }
            _ = try #require(await clock.nextSleep(), "the loops never slept")
            weakCore = try #require(keeper.liveTurns)
        }
        #expect(weakCore == nil, "the core is released")
    }

    /// (n1) The determinism contract (plan §D4): a tick and a sync due at one instant run sync
    /// first, so the sync folds into the tick, when the previous loop tick has ended. On a land
    /// whose ticks end in their own step the tick's end re-arms last; with a recorded tick the
    /// record's take does, after the fire's own re-arm. Each instant is stepped only after the
    /// previous tick's end (the core's `loopTickEnded` hook, fired in `finishLoopTick`'s step),
    /// so the record's take can't land after the next instant (n1b pins what happens then).
    @Test("F6d n1: a tick and a sync due at one instant: the sync folds into the tick, whichever re-arm came last", arguments: [false, true])
    func sameInstantFolds(recorded: Bool) async throws {
        let clock = ManualTickClock()
        let keeper = recorded ? loopingRecorded(clock, "same-instant") : looping(clock, "same-instant-\(UUID().uuidString)")
        let ends = LoopTickEnds()
        let core = try #require(keeper.liveTurns)
        await core.onLoopTickEndForTesting { ends.note() }
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let port = DestroyGatedTransport()
        defer { port.gate.open() }
        await keeper.setTransport(port)
        for k in 0..<3 {
            let deadline = try #require(await clock.nextSleep(), "no deadline before tick \(k)")
            clock.advance(to: deadline)
            await boundedWait("tick \(k)'s end") { await ends.wait(for: k + 1) }
        }
        let counters = await keeper.cadenceCountersForTesting()
        #expect(counters.foldedSyncs == 3 && counters.ticksStarted == 3, "\(counters)")
        port.gate.open()
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n1b) A recorded loop tick whose record isn't taken by the next instant (plan §D4): that
    /// instant's sync runs alone, and the tick due there is skipped; the next instant folds again.
    /// The record's take is held at `.turnRecord`, armed only for tick 1's record.
    @Test("F6d n1b: while a loop tick's record is held past the next instant, that instant's sync runs alone and its tick is skipped")
    func heldRecordSkipsTheNextTick() async throws {
        let clock = ManualTickClock()
        let keeper = loopingRecorded(clock, "held-record")
        let ends = LoopTickEnds()
        let core = try #require(keeper.liveTurns)
        await core.onLoopTickEndForTesting { ends.note() }
        let hold = TestGate()
        defer { hold.open() }
        let armed = LoopTickEnds()
        await keeper.installHolds { point in
            guard point == .turnRecord, armed.take() else { return }
            await hold.arrive()
        }
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let port = DestroyGatedTransport()
        defer { port.gate.open() }
        await keeper.setTransport(port)
        // Instant 0: a fold, and tick 0's end.
        clock.advance(to: try #require(await clock.nextSleep(), "no deadline before instant 0"))
        await boundedWait("tick 0's end") { await ends.wait(for: 1) }
        // Instant 1: a fold; tick 1's record is held.
        armed.note()
        clock.advance(to: try #require(await clock.nextSleep(), "no deadline before instant 1"))
        try #require(await hold.waitForArrivals(1), "tick 1's record never reached its hold")
        // Instant 2: tick 1 is still in flight, so the sync runs alone and no tick starts.
        clock.advance(to: try #require(await clock.nextSleep(), "no deadline before instant 2"))
        let three = try #require(await clock.nextSleep(), "no deadline after instant 2")
        let during = await keeper.cadenceCountersForTesting()
        #expect(during.foldedSyncs == 2 && during.ticksStarted == 2, "instant 2's sync folded or a tick started: \(during)")
        // The take places the next tick past instant 2 (the skip), at instant 3, the instant the
        // core already sleeps for; that instant folds.
        hold.open()
        await boundedWait("tick 1's end") { await ends.wait(for: 2) }
        #expect(await core.loopScheduleForTesting()?.nextTick == three, "the take didn't place the next tick at instant 3")
        clock.advance(to: three)
        await boundedWait("tick 3's end") { await ends.wait(for: 3) }
        let after = await keeper.cadenceCountersForTesting()
        #expect(after.foldedSyncs == 3 && after.ticksStarted == 3, "\(after)")
        port.gate.open()
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n4) A loop tick whose handler fails the land: the step that requests the failure's
    /// teardown ends the loops (plan §D5, S2), before the drain's `.drainStart` step, which ends
    /// them too; read with the teardown held at `.landFailedTeardown`, before `.drainStart` is
    /// sent. So the tick's end re-arms nothing (`Turn.timer` on a key that isn't live, §D4).
    @Test("F6d n4: a loop tick that fails the land arms nothing at its end")
    func failingTickArmsNothing() async throws {
        let clock = ManualTickClock()
        let box = LoopTickFailureBox()
        let keeper = KeeperTurnClock.$forNewKeepers.withValue(clock) {
            LandKeeper<RoutingPinState>(definition: loopFailingTickLand(box), initialState: RoutingPinState(), // keeper-entry: allow n4's land, whose loop tick fails it, on the bound manual clock
                                        enableLoopPhaseOffset: false, landID: "core-loops-failing-\(UUID().uuidString)")
        }
        let failure = LandFailure(kind: .syncPlan, detail: "n4", position: LandFailurePosition(stage: .syncPhase))
        box.set { [weak keeper] in keeper?.notePendingFailure(failure) }
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        let first = try #require(await clock.nextSleep(), "no first deadline")
        clock.advance(to: first)
        try #require(await teardown.waitForArrivals(1), "the failure's teardown never reached its hold")
        // Held before `.drainStart` is sent: only the teardown's own step can have ended them.
        #expect(await core.loopScheduleForTesting() == nil, "the loops outlived the teardown's step")
        #expect(await core.liveDeadlinesForTesting == 0, "a timer is armed after the teardown's step")
        teardown.open()
        await boundedWait("the drain") { await keeper.waitUntilDrained() }
        #expect(keeper.failure?.detail == "n4", "\(String(describing: keeper.failure))")
        #expect(box.fired == 1, "the tick handler ran \(box.fired) times")
        #expect(await core.loopScheduleForTesting() == nil, "the loops outlived the failure")
        #expect(await core.liveDeadlinesForTesting == 0, "the failed tick's end armed a timer")
    }

    /// MF1 (Review on #1445): a loop tick with no record ends in its own step, in the batch of
    /// the fire that queued it, whose clock reading predates the handler. The next tick is placed
    /// from a reading after the handler (`.loopTickEnded`, a new entry): fixed rate with skip,
    /// decided against the time after the work. The handler moves the held clock 3.5 intervals.
    @Test("MF1: a slow unrecorded loop tick places the next tick past its handler's end, with no tick at the wake after it")
    func slowUnrecordedTickSkipsFromItsEnd() async throws {
        let clock = ManualTickClock()
        let box = LoopTickFailureBox()
        let keeper = KeeperTurnClock.$forNewKeepers.withValue(clock) {
            LandKeeper<RoutingPinState>(definition: loopFailingTickLand(box, every: .milliseconds(10)), initialState: RoutingPinState(), // keeper-entry: allow MF1's land, whose tick handler moves the bound manual clock
                                        enableLoopPhaseOffset: false, landID: "core-loops-slow-\(UUID().uuidString)")
        }
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        let schedule = try #require(await core.loopScheduleForTesting())
        let first = try #require(schedule.nextTick)
        // The first tick's handler runs 35 ms: the clock moves while it runs.
        box.set { if box.fired == 1 { clock.advance(to: first + .milliseconds(35)) } }
        clock.advance(to: first)
        let expected = first + .milliseconds(40)
        await until("the next tick placed after the handler", core) { $0.loops?.nextTick == expected && $0.loops?.tickInFlight == nil }
        #expect(box.fired == 1, "a tick ran at the wake after the slow one: \(box.fired) ticks")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n8, plan §6.1 exit 8) A loop tick queued by a fire and then superseded before it steps
    /// (a restart; the drain's `endLoops` the same way): a queued input is pinned, so the key's
    /// end doesn't withdraw it, and the tick's route drops it. Stepped by hand, so the restart
    /// comes between the fire's step and the queued tick's.
    @Test("F6d n8: a queued loop tick the loops no longer wait for steps no tick and arms nothing")
    func supersededQueuedTickStepsNothing() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "queued-\(UUID().uuidString)")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        let schedule = try #require(await core.loopScheduleForTesting())
        let first = try #require(schedule.nextTick)
        let (queued, restarted, after) = await fireThenRestartThenRelease(core, at: first)
        #expect(queued?.tickInFlight == LoopTickInFlight(tickId: nil, scheduled: first), "the fire queued no tick: \(String(describing: queued))")
        #expect(restarted?.tickInFlight == nil, "\(String(describing: restarted))")
        #expect(after == restarted, "the stale tick moved the schedule: \(String(describing: after))")
        #expect(await keeper.debugLastCommittedTickId() == -1, "the stale loop tick ran")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n3) A manual tick between loop instants leaves the schedule as it was.
    @Test("F6d n3: stepTickOnce between loop instants changes no schedule")
    func manualTickLeavesTheSchedule() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "manual-\(UUID().uuidString)")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        _ = try #require(await clock.nextSleep(), "no first deadline")
        let before = try #require(await core.loopScheduleForTesting())
        await keeper.stepTickOnce() // keeper-entry: allow n3's manual tick between the loops' instants, beside the running loops
        #expect(await keeper.debugLastCommittedTickId() == 0, "the manual tick ran")
        #expect(await core.loopScheduleForTesting() == before)
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n5) `autoStartLoops: false` starts no loops.
    @Test("F6d n5: autoStartLoops false starts no .loops key and arms no timer")
    func noAutoStartNoLoops() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "no-auto-\(UUID().uuidString)", autoStartLoops: false)
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        #expect(await core.loopScheduleForTesting() == nil)
        #expect(await core.liveDeadlinesForTesting == 0, "a timer armed")
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }

    /// (n7) A loop tick refused by a frozen keeper still re-arms the next tick (plan §6.1, exit 4).
    @Test("F6d n7: a loop tick refused while frozen re-arms the next instant")
    func frozenTickRearms() async throws {
        let clock = ManualTickClock()
        let keeper = looping(clock, "frozen-\(UUID().uuidString)")
        await boundedWait("the initialization") { await keeper.awaitInitialization() }
        let core = try #require(keeper.liveTurns)
        let first = try #require(await clock.nextSleep(), "no first deadline")
        #expect(await keeper.debugDrain(generation: 1, timeout: .seconds(5)) == .drained)
        clock.advance(to: first)
        let next = try #require(await clock.nextSleep(), "the refused tick re-armed nothing")
        #expect(next == first + interval)
        let schedule = try #require(await core.loopScheduleForTesting())
        #expect(schedule.nextTick == first + interval && schedule.tickInFlight == nil, "\(schedule)")
        #expect(await keeper.debugLastCommittedTickId() == -1, "a frozen keeper ticked")
        await keeper.debugResume(generation: 1)
        await boundedWait("the shutdown") { await keeper.forceShutdown() }
    }
}

/// Released when the transport deinits: the core's side is its last holder.
private final class ReleaseSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var releasedAtBound = false
    private var waiter: CheckedContinuation<Void, Never>?
    /// Whether the transport was released after its chain ran to the fake's bound: the chain
    /// ended by itself, not at the owner check (Review r5 on #1074).
    var hitBound: Bool { lock.withLock { releasedAtBound } }
    func fire(hitBound: Bool) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            releasedAtBound = hitBound
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock { () -> Bool in
                if released { return true }
                waiter = continuation
                return false
            }
            if done { continuation.resume() }
        }
    }
}

/// A port whose committed phases keep their events: each sync-only turn then asks for the next
/// one (`requestSyncTurnAfterThisTurn`, `.keptEvents`), a chain with no end of its own, up to
/// `phaseBound` phases. The chain's effects never suspend, so on a one-thread pool it holds the
/// thread and the test never gets to drop the keeper; the bound ends the chain there, and
/// `hitBound` reports it, instead of a hang to the time limit (#1074).
private final class KeepsEventsTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    static let phaseBound = 10_000
    private let signal: ReleaseSignal
    private let lock = NSLock()
    private var phases = 0
    /// Whether the chain ran `phaseBound` phases and was ended by the fake.
    var hitBound: Bool { lock.withLock { phases >= Self.phaseBound } }
    private var phaseWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?
    init(signal: ReleaseSignal) { self.signal = signal }
    // The bound's outcome outlives the transport: a chain that ran to the bound releases it too.
    deinit { signal.fire(hitBound: phases >= Self.phaseBound) }

    /// Waits until `count` phases ran.
    func waitForPhases(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock { () -> Bool in
                if phases >= count { return true }
                phaseWaiter = (count, continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        let (resumed, keeps) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, Bool) in
            phases += 1
            let keeps = phases < Self.phaseBound
            guard let waiter = phaseWaiter, phases >= waiter.count else { return (nil, keeps) }
            phaseWaiter = nil
            return (waiter.continuation, keeps)
        }
        resumed?.resume()
        return InTurnSyncOutput(.committed(clearDirtyFlags: true), syncStream: [], keepsEvents: keeps)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

@Suite("A core whose keeper is gone stops its follow-ups (#700 4d-5 PR C)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct KeeperCoreOwnerGoneTests {
    /// The keeper's staged follow-up Task held the keeper weakly, so a chain of follow-ups ended
    /// with it. The core's follow-up worker holds the core: without a stop, a dropped keeper's
    /// core keeps running sync-only turns, and holds its transport, forever.
    @Test("A keeper dropped while its follow-up chain runs: the core's worker stops, and the core and its transport are released")
    func droppedKeeperStopsTheChain() async throws {
        let signal = ReleaseSignal()
        do {
            let transport = KeepsEventsTransport(signal: signal)
            let keeper = LandKeeper<RoutingPinState>(
                definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                transport: transport
            )
            #expect(keeper.liveTurns != nil)
            // The join's turn runs a phase (OnJoin requests a sync), which keeps its events: the
            // chain starts, and runs on its own.
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
            // The chain runs before the drop (Review r1 on #1074): the join's phase and two
            // follow-ups. Without them the release below would prove nothing.
            guard case .finished = await raceDeadline(.seconds(10), { await transport.waitForPhases(3) }) else {
                Issue.record("the follow-up chain never ran"); return
            }
            // The chain ended itself at the fake's bound before the test ran again: it held the
            // pool's thread, and the drop below would prove nothing.
            guard !transport.hitBound else {
                Issue.record("the follow-up chain ran \(KeepsEventsTransport.phaseBound) phases without yielding to the test"); return
            }
        }
        // The keeper is gone (no drain: the drain would detach the transport and end the chain
        // another way). The core's side is the transport's last holder.
        if case .timedOut = await raceDeadline(.seconds(10), { await signal.wait() }) {
            Issue.record("the dropped keeper's core kept its follow-up chain, and its transport, alive")
            return
        }
        #expect(!signal.hitBound, "the chain ended at the fake's bound after the drop, not at the owner check")
    }
}

/// A tick land whose tick handler runs the box's action (n4).
private final class LoopTickFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    private var count = 0
    func set(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
    func fire() {
        let action = lock.withLock { count += 1; return self.action }
        action?()
    }
    var fired: Int { lock.withLock { count } }
}

private func loopFailingTickLand(_ box: LoopTickFailureBox, every interval: Duration = .seconds(3600)) -> LandDefinition<RoutingPinState> {
    Land("routing-pin-failing-tick", using: RoutingPinState.self) {
        Rules {}
        Lifetime {
            Tick(every: interval) { state, _ in
                state.ticks += 1
                box.fire()
            }
        }
    }
}

/// n8's steps, by hand on the core: the fire at `at` (it queues the loop tick), the restart,
/// then the segment that releases the queued tick. Returns the schedule after each.
private func fireThenRestartThenRelease(_ core: isolated LiveLandTurns, at: TurnInstant) -> (LoopSchedule?, LoopSchedule?, LoopSchedule?) {
    core.core.step(.loopsDue(at: at), caller: nil)
    let queued = core.core.read { $0.loops }
    core.core.step(.restartLoopsForTesting, caller: nil)
    let restarted = core.core.read { $0.loops }
    core.runSegment()
    return (queued, restarted, core.core.read { $0.loops })
}

/// Counts events from a core hook, and lets a test await a count (F6d n1, n1b): no poll. Also a
/// one-shot arm (`note` then `take`) for a hold that should catch one occurrence.
private final class LoopTickEnds: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func note() {
        lock.lock()
        count += 1
        let ready = waiters.filter { $0.0 <= count }
        waiters.removeAll { $0.0 <= count }
        lock.unlock()
        for (_, waiter) in ready { waiter.resume() }
    }

    /// Consumes one noted event; false when none is pending.
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard count > 0 else { return false }
        count -= 1
        return true
    }

    func wait(for target: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if count >= target { lock.unlock(); continuation.resume(); return }
            waiters.append((target, continuation))
            lock.unlock()
        }
    }
}
