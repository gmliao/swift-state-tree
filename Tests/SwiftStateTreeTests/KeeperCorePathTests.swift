// Tests/SwiftStateTreeTests/KeeperCorePathTests.swift
//
// #700 K2-2 4d-5 step 3a (plan `Notes/plans/2026-12-03-k2-2-4d-5-cutover.md`): a live keeper
// built under `LandKeeperTesting.path == .core` owns its state through a turn core it builds in
// its init, and its entries with a facade twin forward to that core. The default stays the
// actor path until the switch. And the transport cycle (Review S1 on #1017): an attached
// transport that holds its keeper, as the adapter does (`TransportAdapter.keeper`), is released
// with the keeper on every exit that drains, on both paths.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

/// Holds its keeper strongly, as the adapter does, so keeper → transport → keeper is a cycle
/// until the keeper detaches it. Opts in to the in-turn sync phase and sends nothing.
private final class CycleTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var held: AnyObject?
    func hold(_ keeper: AnyObject) { lock.withLock { held = keeper } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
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
/// notice with the core's intake open (P-C4).
private final class DestroyGatedTransport: LandKeeperTransport, @unchecked Sendable {
    let gate = TestGate()
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
    func onLandDestroyed() async { await gate.arrive() }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// An in-turn port that always reports joins waiting for a committed sync phase.
private final class JoinsAwaitingTransport: LandKeeperTransport, @unchecked Sendable {
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
    func onLandDestroyed() async {}
    var hasJoinsAwaitingSync: Bool { true }
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

/// A settle port, as `SettleFenceBindingTests`' fake.
private final class CoreSettlePort: LandKeeperSettlePort, @unchecked Sendable {
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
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

/// A transport whose in-turn witness re-enters its keeper (`syncTurnTicket(via:)`), as a port
/// that binds itself while it is asked would. The keeper's refusal answers nil; it records what
/// the re-entry got.
/// On the actor path this re-entry recurses (`syncTurnTicket` asks the witness again); the core
/// refuses it. `syncTurnTicket` is package-level and a real witness is an identity check, so
/// only this test double re-enters.
private final class ReenteringWitnessTransport: LandKeeperTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool] = []
    private var armed = false
    /// Re-enters from the next witness call on. The keeper's init asks the witness off its
    /// executor (its refusal check), where a re-entry can't run.
    func arm() { lock.withLock { armed = true } }
    /// One entry per armed witness call: whether the re-entering ticket request got a ticket.
    var reentryGotTicket: [Bool] { lock.withLock { answers } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        if lock.withLock({ armed }), let keeper = keeper as? LandKeeper<RoutingPinState> {
            let ticket = keeper.assumeIsolated { $0.syncTurnTicket(via: self) } // lint-allow: turns-isolated: the case is a witness that re-enters its keeper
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

extension LiveLandTurns {
    /// Whether the core's side holds an empty keeper reference (tests): the core reaches its
    /// keeper only through the owner box, never through the side's actor-path stagings.
    func keeperReferenceIsEmptyForTesting() -> Bool { store.withSide { $0.keeperReference.keeper == nil } }
    /// Calls `hook` in each step that parks a `waitUntilDrained` caller on the drain's end.
    func onAwaitDrainedParkForTesting(_ hook: @escaping @Sendable () -> Void) {
        store.testHooks.awaitDrainedParked = hook
    }
    /// Ends the core (`.endCoreForTesting`), as the differential's harness does.
    func endCoreForTesting() async {
        _ = try? await callNoted(.endCoreForTesting, cancellation: .ignoresCancel)
    }
    /// Closes the core's intake at the end of an `.awaitInitialized` step (the test-only close).
    func closeIntakeForTesting() async {
        store.withSide { side in side.coreInputReplies.closesIntakeForTesting = true }
        _ = try? await callNoted(.awaitInitialized, cancellation: .ignoresCancel)
    }
    /// The armed empty-room timer's ticket on the core's side (tests).
    func destroyTicketForTesting() -> DestroyTicket? { store.withSide { $0.destroyTicket } }
}

extension LiveLandTurns where State == RoutingPinState {
    /// The core's state log (tests).
    func logForTesting() -> [String] { core.read { $0.state.log } }
    func lastCommittedTickIdForTesting() -> Int64 { core.read { $0.lastCommittedTickId } }
    func joinSyncRequestTurnsForTesting() -> Int { core.read { $0.joinSyncRequestTurnsForTesting } }
}

/// A land whose OnInitialize resolver throws: its initialization fails and it tears itself down.
private func makeFailingInitLand() -> LandDefinition<DeadlineTestState> {
    Land("core-path-init-failure", using: DeadlineTestState.self) {
        Rules {
            OnJoin { (state: inout DeadlineTestState, ctx: LandContext) in state.log.append("join:\(ctx.playerID.rawValue)") }
        }
        Lifetime {
            OnInitialize(resolvers: { _, ctx in InitFailureResolver(landID: ctx.landID) }) { (state: inout DeadlineTestState, _: DeadlineResolverOutput?, _: LandContext) in
                state.log.append("init")
            }
        }
    }
}

private let p1 = PlayerID("p1"), c1 = ClientID("c1"), s1 = SessionID("s1")

/// OnInitialize's validate throws it: a synchronous initialization failure.
private struct SyncInitFailure: Error {}

/// The path a case builds its keeper on.
enum CorePathCase: String, CaseIterable, Sendable {
    case actor, core
    var path: LandKeeperPath { self == .actor ? .actor : .core }
}

@Suite("A live keeper on the core path (#700 K2-2 4d-5 step 3a)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperCorePathTests {
    @Test("By default a live keeper builds a core since the switch (PR C); `.actor` builds the actor path")
    func defaultIsCorePath() {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        #expect(keeper.liveTurns != nil)
        let actorKeeper = LandKeeperTesting.$path.withValue(.actor) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        #expect(actorKeeper.liveTurns == nil)
    }

    @Test("Under .core, a live keeper builds its core, which runs OnInitialize, the join and the leave; the keeper's own model is not touched")
    func coreAnswersTheEntries() async throws {
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        let core = try #require(keeper.liveTurns)
        #expect(core.ownerKeeper === keeper, "the core's weak owner is filled at the keeper's init")
        guard case let .host(host) = core.executorSource else { Issue.record("a host source"); return }
        #expect(host === keeper.executorHost, "one executor: the keeper's host")

        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await core.logForTesting() == ["initialize", "join:p1"])
        #expect(await keeper.isDebugFrozen() == false)
        try await keeper.leave(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await core.logForTesting() == ["initialize", "join:p1", "leave:p1"])
        // The keeper's own model stays at its initial state: no keeper body ran.
        #expect(await keeper.differentialReadForTesting().model.state.log.isEmpty)
        #expect(await keeper.differentialReadForTesting().model.didInitialize == false)
    }

    @Test("An entry that doesn't initialize on the actor path doesn't initialize on the core either: a setTransport sends no .initialize", arguments: CorePathCase.allCases)
    func setTransportDoesNotInitialize(_ path: CorePathCase) async throws {
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
        }
        let transport = CycleTransport()
        await keeper.setTransport(transport)
        #expect(await keeper.isDebugFrozen() == false)
        switch path {
        case .actor:
            #expect(await keeper.differentialReadForTesting().model.didInitialize == false)
        case .core:
            let core = try #require(keeper.liveTurns)
            #expect(await core.logForTesting().isEmpty, "the setTransport and the read ran no OnInitialize")
        }
        // The first initializing entry initializes, after the transport.
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        if case .core = path {
            #expect(await keeper.liveTurns?.logForTesting() == ["initialize", "join:p1"])
        }
        await keeper.forceShutdown()
    }

    @Test("Under .core, the init's transport is attached through .setTransport's step: a witness that re-enters the keeper is refused (the land fails as a re-entry), not a nested-borrow trap")
    func initTransportWitnessReentryIsRefused() async throws {
        let transport = ReenteringWitnessTransport()
        // Deferred, so no eager start binds the core before the witness is armed.
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(
                    definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                    transport: transport
                )
            }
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

    /// A land failure (not a failed initialization's drain) goes through the core's
    /// `.failureTeardown` task, which holds the port until it sent `.drainStart`.
    @Test("Under .core, a land failed by a re-entering witness is torn down, and its keeper, core and transport are released")
    func landFailureReleasesTheCore() async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakCore: LiveLandTurns<RoutingPinState>?
        weak var weakTransport: ReenteringWitnessTransport?
        do {
            let transport = ReenteringWitnessTransport()
            let keeper = LandKeeperTesting.$path.withValue(.core) {
                LandKeeperTesting.$defersInitialization.withValue(true) {
                    LandKeeper<RoutingPinState>(
                        definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                        transport: transport
                    )
                }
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

    @Test("A failed initialization tells the transport given at init that the land is destroyed", arguments: CorePathCase.allCases)
    func failedInitializationNotifiesTheInitTransport(_ path: CorePathCase) async throws {
        let transport = CycleTransport()
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<DeadlineTestState>(
                    definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                    landID: "init-failure:throw:notify-\(path.rawValue)", transport: transport
                )
            }
        }
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
        await keeper.waitForDrainTaskForTesting()
        await keeper.waitForFailedInitializationTeardownForTesting()
        #expect(transport.destroyedCount == 1)
    }

    /// Each forwarded input entry reaches the core: the core's log has its entry, and the
    /// keeper's own model, which would answer if the forward were gone, stays untouched.
    @Test("Under .core, the input entries forward: join(session:), the action entries, the client event and the server input reach the core")
    func inputEntriesForward() async throws {
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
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
        #expect(await keeper.differentialReadForTesting().model.state.log.isEmpty, "no keeper body ran")
        await keeper.forceShutdown()
    }

    @Test("Under .core, the debug entries forward: a freeze is the core's, its drain and resume too")
    func debugEntriesForward() async throws {
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport)
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await keeper.syncTurnTicket(via: transport) != nil)
        // The core runs the phase for the port it holds; the keeper's model, with no port bound,
        // would answer `.skipped`.
        let result = await keeper.syncTurnNow(via: transport, reason: .syncNow)
        #expect(result == .committed(clearDirtyFlags: true), "the core ran the sync turn for its attached port")
        await keeper.forceShutdown()
    }

    @Test("Under .core, settleTurn forwards: a freeze the core holds settles through a settle port; the keeper's own model, never frozen, would refuse it (P-B3)")
    func settleTurnForwards() async throws {
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        }
        await keeper.awaitInitialization()
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(10)))
        let port = CoreSettlePort()
        let outcome = await keeper.settleTurn(via: port, fence: .init(generation: 1, deadline: ContinuousClock.now + .seconds(3600)))
        guard case .settled = outcome else {
            Issue.record("the core's freeze didn't settle: \(outcome)"); return
        }
        await keeper.debugResume(generation: 1)
        await keeper.forceShutdown()
    }

    @Test("Under .core, requestJoinSyncTurn forwards: the core's attached port has joins waiting, so the core runs one join sync turn; the keeper's own model, with no port, runs none (P-B3)")
    func requestJoinSyncTurnForwards() async throws {
        let transport = JoinsAwaitingTransport()
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport)
        }
        let core = try #require(keeper.liveTurns)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        #expect(await core.joinSyncRequestTurnsForTesting() == 0)
        await keeper.requestJoinSyncTurn()
        #expect(await core.joinSyncRequestTurnsForTesting() == 1, "the core ran no join sync turn")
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, transport: transport)
        }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
        }
        // Bounded, as `awaitInitializationForwards`.
        guard case let .finished(result) = await raceDeadline(.seconds(10), { try await keeper.initialize() }) else {
            Issue.record("initialize() never returned"); return
        }
        try result.get()
        #expect(await keeper.liveTurns?.logForTesting() == ["initialize"])
        #expect(await keeper.differentialReadForTesting().model.didInitialize == false, "the keeper's model didn't initialize")
        await keeper.forceShutdown()

        let failing = LandKeeperTesting.$path.withValue(.core) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<DeadlineTestState>(
                    definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                    landID: "init-failure:throw:initialize-forward"
                )
            }
        }
        await #expect(throws: LandInitializationError.self) { try await failing.initialize() }
        await failing.waitUntilDrained()
    }

    /// Review r1/r2 on #1037, MF1's second half: with no init transport, a first entry that
    /// attaches one must not let a synchronous initialization failure drain first (before
    /// d043fec9 the forward sent `.initialize` ahead of `.setTransport`, so the drain read no
    /// port and the transport never heard of the destruction).
    @Test("A synchronous initialization failure after a first setTransport notifies that transport", arguments: CorePathCase.allCases)
    func syncInitFailureAfterSetTransportNotifies(_ path: CorePathCase) async throws {
        let definition = Land("core-path-sync-init-failure", using: RoutingPinState.self) {
            Rules {}
            Lifetime {
                OnInitialize(validate: { _, _ in throw SyncInitFailure() }, apply: { _, _ in })
            }
        }
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<RoutingPinState>(definition: definition, initialState: RoutingPinState(), autoStartLoops: false)
            }
        }
        let transport = CycleTransport()
        await keeper.setTransport(transport)
        await #expect(throws: JoinError.self) {
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        await keeper.waitUntilDrained()
        // The actor path's failed initialization tears down in a task of its own (Review r4).
        await keeper.waitForFailedInitializationTeardownForTesting()
        #expect(transport.destroyedCount == 1)
    }

    @Test("Under .core, a released keeper leaves its core: the core holds it weakly")
    func coreHoldsTheKeeperWeakly() async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        let core: LiveLandTurns<RoutingPinState>
        do {
            let keeper = LandKeeperTesting.$path.withValue(.core) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
            weakKeeper = keeper
            core = try #require(keeper.liveTurns)
            await keeper.awaitInitialization()
        }
        #expect(weakKeeper == nil, "the core doesn't keep its keeper")
        #expect(core.ownerKeeper == nil)
    }

    // The transport cycle (S1): the transport holds its keeper; the drain detaches it.

    @Test("Attached transport that holds its keeper: without a drain the cycle holds (the case can see a leak)", arguments: CorePathCase.allCases)
    func cycleHoldsWithoutADrain(_ path: CorePathCase) async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakTransport: CycleTransport?
        do {
            let transport = CycleTransport()
            let keeper = LandKeeperTesting.$path.withValue(path.path) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
            }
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

    @Test("Attached transport that holds its keeper: forceShutdown detaches it, and both are released", arguments: CorePathCase.allCases)
    func forceShutdownReleasesTheCycle(_ path: CorePathCase) async throws {
        weak var weakKeeper: LandKeeper<RoutingPinState>?
        weak var weakTransport: CycleTransport?
        do {
            let transport = CycleTransport()
            // Deferred: the initialization runs in the join, which the case awaits, not in the
            // keeper's eager task, which holds the keeper until it returns.
            let keeper = LandKeeperTesting.$path.withValue(path.path) {
                LandKeeperTesting.$defersInitialization.withValue(true) {
                    LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
                }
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

    @Test("Attached transport that holds its keeper: a failed initialization tears the land down, detaches it, and both are released", arguments: CorePathCase.allCases)
    func failedInitializationReleasesTheCycle(_ path: CorePathCase) async throws {
        weak var weakKeeper: LandKeeper<DeadlineTestState>?
        weak var weakTransport: CycleTransport?
        do {
            let transport = CycleTransport()
            // Deferred: the initialization runs in the join's call, which the case awaits, not in
            // the keeper's eager task, which holds the keeper until it returns and can outlive the
            // drain (a release flake under load).
            let keeper = LandKeeperTesting.$path.withValue(path.path) {
                LandKeeperTesting.$defersInitialization.withValue(true) {
                    LandKeeper<DeadlineTestState>(
                        definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                        landID: "init-failure:throw:\(path.rawValue)", transport: transport
                    )
                }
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
            await keeper.waitForFailedInitializationTeardownForTesting()
            weakKeeper = keeper
            weakTransport = transport
        }
        #expect(weakKeeper == nil, "the keeper is released")
        #expect(weakTransport == nil, "the transport is released")
    }

    // PR B, B1 (#700 K2-2 4d-5 step 3b): reads of the state and the players answer from the
    // land's owner on both paths.

    private func joinedKeeper(_ path: CorePathCase) async throws -> LandKeeper<RoutingPinState> {
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b1")
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        return keeper
    }

    @Test("B1: currentState() answers the owner's state", arguments: CorePathCase.allCases)
    func currentStateAnswersFromTheOwner(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        #expect(await keeper.currentState().log == ["initialize", "join:p1"])
    }

    @Test("B1: currentStateLocated() answers the owner's state and its read position", arguments: CorePathCase.allCases)
    func currentStateLocatedAnswersFromTheOwner(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        let located = await keeper.currentStateLocated()
        #expect(located.state.log == ["initialize", "join:p1"])
        #expect(located.position.observedTickId == -1)
        #expect(located.recordsSyncStream == false, "no recorder")
    }

    @Test("B1: playerCount() and entrySession(for:) answer the owner's players", arguments: CorePathCase.allCases)
    func playersAnswerFromTheOwner(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        #expect(await keeper.playerCount() == 1)
        let entry = await keeper.entrySession(for: p1)
        #expect(entry?.clientID == c1 && entry?.sessionID == s1)
        #expect(await keeper.entrySession(for: PlayerID("nobody")) == nil)
    }

    @Test("B1: the seed, the mode and the in-turn sync flag are the same on both paths", arguments: CorePathCase.allCases)
    func configReadsMatch(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        #expect(await keeper.getRngSeed() == DeterministicSeed.fromLandID("core-path-b1"))
        #expect(await keeper.getMode() == .live)
        #expect(await keeper.isUsingInTurnSync() == false, "no transport attached")
        await keeper.setTransport(CycleTransport())
        #expect(await keeper.isUsingInTurnSync() == true, "an attached transport that syncs in turn")
    }

    @Test("B1: the counters answer the owner's model", arguments: CorePathCase.allCases)
    func countersAnswerFromTheOwner(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        #expect(await keeper.serverInputCapRejections == 0)
        #expect(await keeper.stateHashUnavailableCount == 0)
    }

    @Test("B4: the nonisolated reads (shared boxes) follow the owner: a failed initialization drains the land, and the keeper's reads show it", arguments: CorePathCase.allCases)
    func nonisolatedReadsFollowTheOwner(_ path: CorePathCase) async throws {
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<DeadlineTestState>(
                definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false,
                landID: "init-failure:throw:b4-\(path.rawValue)"
            )
        }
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

    @Test("B3: recordsSyncStream answers the owner's binding: a recording land records once a transport that syncs in turn is attached", arguments: CorePathCase.allCases)
    func recordsSyncStreamFollowsTheOwner(_ path: CorePathCase) async throws {
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(),
                                        enableLiveStateHashRecording: true, autoStartLoops: false, landID: "core-path-b3")
        }
        await keeper.awaitInitialization()
        #expect(await keeper.recordsSyncStream == false, "no transport")
        let transport = CycleTransport()
        await keeper.setTransport(transport)
        #expect(await keeper.recordsSyncStream == true, "a recorder and a transport that syncs in turn")
        await keeper.forceShutdown()
    }

    @Test("B3: submitLandFailure fails the owner's land (core gap: the core had no input for it), and the keeper's failure read shows it", arguments: CorePathCase.allCases)
    func submitLandFailureFailsTheOwnersLand(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        let failure = LandFailure(kind: .syncPlan, detail: "core-path", position: LandFailurePosition(stage: .syncPhase))
        await keeper.submitLandFailure(failure)
        // The actor path applies it in its kick's turn, after the submit returns: wait for it
        // there. The core path steps `.landFailure` and its input turn before the submit returns.
        if path == .actor { #expect(await keeper.waitForFailureForTesting()) }
        await keeper.waitUntilDrained()
        #expect(keeper.isDraining)
        #expect(keeper.failure?.detail == "core-path", "\(String(describing: keeper.failure))")
        // A second failure after the land started ending is dropped: the first cause stays.
        await keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "second", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.failure?.detail == "core-path")
    }

    @Test("B3: getReevaluationRecorder is the same recorder on both paths (the shared behavior)", arguments: CorePathCase.allCases)
    func recorderIsTheBehaviorsOnBothPaths(_ path: CorePathCase) async throws {
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(),
                                        enableLiveStateHashRecording: true, autoStartLoops: false, landID: "core-path-b3-recorder")
        }
        let recorder = try #require(await keeper.getReevaluationRecorder())
        if let core = keeper.liveTurns {
            #expect(core.keeperBehavior.reevaluationRecorder === recorder, "the core's behavior holds the same recorder")
        }
        await keeper.forceShutdown()
    }

    @Test("B3: transport calls after the destruction are counted on the owner's released stand-in", arguments: CorePathCase.allCases)
    func lateCallsCountedOnTheOwner(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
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
        await released.syncNowFromTransport()
        await released.sendEventToTransport(AnyServerEvent(type: "late", payload: AnyCodable([String: Int]())), to: .all)
        #expect(await keeper.transportCallsAfterDestruction == 2, "late calls are counted, not dropped silently")
    }

    @Test("B5: a body's server-input submitter reaches the land's owner: the input is applied on the core path too", arguments: CorePathCase.allCases)
    func bodyServerInputReachesTheOwner(_ path: CorePathCase) async throws {
        let box = SISubmitterBox()
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeSubmitterLand(box), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b5")
        }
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

    @Test("B2: initialize() runs OnInitialize once, on the land's owner, and throws a failed one's error on both paths", arguments: CorePathCase.allCases)
    func initializeRunsOnTheOwner(_ path: CorePathCase) async throws {
        let counter = CorePathRunCounter()
        // Not deferred: on the core path the core starts its initialization at once, so a keeper
        // that ran its own as well would count two runs.
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeB2Land(counter), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b2-init")
        }
        try await keeper.initialize()
        try await keeper.initialize()
        // The stop waits for the owner's initialization to end before it drains.
        await keeper.forceShutdown()
        #expect(counter.value == 1, "OnInitialize ran \(counter.value) times")

        let failing = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeperTesting.$defersInitialization.withValue(true) {
                LandKeeper<DeadlineTestState>(definition: makeFailingInitLand(), initialState: DeadlineTestState(), autoStartLoops: false, landID: "init-failure:throw:b2:\(path.rawValue)")
            }
        }
        await #expect(throws: LandInitializationError.self) { try await failing.initialize() }
        await failing.waitUntilDrained()
    }

    @Test("B2: waitForActionJobs waits for the owner's jobs: it returns after the gated resolver ended and its action applied", arguments: CorePathCase.allCases)
    func waitForActionJobsWaitsOnTheOwner(_ path: CorePathCase) async throws {
        let gate = try #require(CorePathGatedResolver.gates[path.rawValue])
        await gate.close()
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeB2Land(CorePathRunCounter()), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b2-jobs")
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        // The gate opens at the wait's start (its hold), so the job is still running when the
        // wait reads the job table.
        await keeper.installHolds { point in
            if point == .waitForActionJobs { await gate.open() }
        }
        let action = Task {
            try await keeper.handleActionEnvelope(
                ActionEnvelope(typeIdentifier: String(describing: CorePathGatedAction.self), payload: AnyCodable(CorePathGatedAction(path: path.rawValue))),
                playerID: p1, clientID: c1, sessionID: s1
            )
        }
        while await gate.waitingCount == 0 { await Task.yield() } // wall-clock: the resolver's arrival has no event; bounded by the suite's time limit
        await keeper.waitForActionJobs()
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
        #expect(log.contains("gated:\(path.rawValue)"), "the action applied: \(log)")
        _ = try await action.value
        await keeper.forceShutdown()
    }

    @Test("3c: the keeper's .actionComplete hold is reached on both paths, after the resolvers end and before the action applies", arguments: CorePathCase.allCases)
    func actionCompleteHoldReachedOnBothPaths(_ path: CorePathCase) async throws {
        // Its own (open) gate: the cases of the suite run in parallel.
        let key = "\(path.rawValue)-3c"
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeB2Land(CorePathRunCounter()), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-3c-complete")
        }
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

    @Test("B2: stepTickOnce steps the land's owner: the committed tick goes from -1 to 0", arguments: CorePathCase.allCases)
    func stepTickOnceStepsTheOwner(_ path: CorePathCase) async throws {
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(), autoStartLoops: false, landID: "core-path-b2-tick")
        }
        await keeper.awaitInitialization()
        #expect(await keeper.debugLastCommittedTickId() == -1)
        await keeper.stepTickOnce()
        #expect(await keeper.debugLastCommittedTickId() == 0, "the owner stepped its tick")
        await keeper.forceShutdown()
    }

    /// Yields until `parked()` (bounded by a count, not the clock): a waiter's registration has
    /// no event of its own. Returns whether it parked.
    private func yieldUntilParked(_ parked: () -> Bool) async -> Bool {
        for _ in 0..<100_000 where !parked() { await Task.yield() } // wall-clock: no event marks a waiter's registration; bounded by a count
        return parked()
    }

    @Test("3c twin: waitForFailureForTesting parked before the failure is resumed by it on both paths", arguments: CorePathCase.allCases)
    func failureWaiterResumedOnBothPaths(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        let waiter = Task { await keeper.waitForFailureForTesting(hangBound: .seconds(3)) }
        if path == .core {
            #expect(await yieldUntilParked { keeper.drainFlagWaitersForTesting.failure == 1 }, "the waiter parks on the shared flag")
        }
        await keeper.submitLandFailure(LandFailure(kind: .syncPlan, detail: "3c", position: LandFailurePosition(stage: .syncPhase)))
        #expect(await waiter.value, "resumed by the failure, not its bound")
        #expect(keeper.drainFlagWaitersForTesting.failure == 0)
        await keeper.waitUntilDrained()
    }

    @Test("3c twin: waitUntilDrainStartedForTesting parked before the drain is resumed by its start on both paths", arguments: CorePathCase.allCases)
    func drainStartedWaiterResumedOnBothPaths(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        let waiter = Task { await keeper.waitUntilDrainStartedForTesting() }
        if path == .core {
            let parked = await yieldUntilParked { keeper.drainFlagWaitersForTesting.drainStarted == 1 }
            #expect(parked, "the waiter parks on the shared flag")
            // Without the twin the waiter parks on the keeper, which no core drain resumes.
            if !parked { waiter.cancel() }
        }
        await keeper.forceShutdown()
        await waiter.value
        #expect(keeper.drainFlagWaitersForTesting.drainStarted == 0)
    }

    @Test("3c twin: failLandForTesting fails the owner's land before it returns, on both paths", arguments: CorePathCase.allCases)
    func failLandFailsTheOwner(_ path: CorePathCase) async throws {
        let keeper = try await joinedKeeper(path)
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "3c-fail", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.failure?.detail == "3c-fail")
        if let core = keeper.liveTurns {
            #expect(await core.differentialRead().failure?.detail == "3c-fail", "the core's side holds the failure")
        }
        await keeper.waitUntilDrained()
        #expect(keeper.isDraining)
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
    ]
    let path: String

    func resolve(_ deps: NoServices) async throws -> DebugFreezeGatedResolverOutput {
        await Self.gates[path]?.pass()
        return DebugFreezeGatedResolverOutput(ok: true)
    }
}

/// A tickless land with a counted OnInitialize and a gated resolver action (B2).
private func makeB2Land(_ counter: CorePathRunCounter) -> LandDefinition<RoutingPinState> {
    Land("core-path-b2", using: RoutingPinState.self) {
        Rules {
            HandleAction(CorePathGatedAction.self, resolvers: { _, action, _ in CorePathGatedResolver(path: action.path) }) { state, action, _, _ in
                state.log.append("gated:\(action.path)")
                return DebugFreezeAck(ok: true)
            }
        }
        Lifetime {
            OnInitialize { _, _ in counter.increment() }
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

extension LiveLandTurns where State == DemoLandState {
    /// Whether the core's drain finished (tests).
    func drainFinishedForTesting() -> Bool { core.read { $0.drainPhase == .finished } }
    /// The core's player count (tests); the keeper's `playerCount()` still reads its own model.
    func playerCountForTesting() -> Int { core.read { $0.players.count } }
    /// How many callers wait for the core's drain to end (tests).
    func drainEndedWaitsForTesting() -> Int { core.read { $0.coreBarrierWaits.drainEnded.count } }
}

/// An ordered log a case writes from several tasks.
private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ entry: String) { lock.withLock { stored.append(entry) } }
    var entries: [String] { lock.withLock { stored } }
}

/// A transport whose `onLandDestroyed` waits at a gate, then logs "notified".
private final class GatedDestroyTransport: LandKeeperTransport, @unchecked Sendable {
    let gate: TestGate
    let order: OrderLog
    init(gate: TestGate, order: OrderLog) { self.gate = gate; self.order = order }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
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

@Suite("The empty-room timer of a live keeper on the core path (#700 K2-2 4d-5)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperCoreDestroyTimerTests {
    private func makeKeeper(_ name: String) -> LandKeeper<DemoLandState> {
        let definition = Land(name, using: DemoLandState.self) {
            Lifetime { DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in } }
        }
        return LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false, transport: transport)
        }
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
            let keeper = LandKeeperTesting.$path.withValue(.core) {
                LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
            }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        }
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        }
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let core = try #require(keeper.liveTurns)
        let ticket = try #require(await core.destroyTicketForTesting(), "the last leave arms the timer")
        await core.closeIntakeForTesting()
        #expect(!keeper.isDraining)
        if case .timedOut = await raceDeadline(.seconds(10), { await core.destroyTimerFired(ticket) }) {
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
        let keeper = LandKeeperTesting.$path.withValue(.core) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false)
        }
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let core = try #require(keeper.liveTurns)
        let ticket = try #require(await core.destroyTicketForTesting(), "the last leave arms the timer")
        await core.endCoreForTesting()
        #expect(ticket.installedTask?.isCancelled == true, "the end left the armed timer asleep")
        if case .timedOut = await raceDeadline(.seconds(10), { await core.destroyTimerFired(ticket) }) {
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
/// The loop drivers on the core (#700 K2-2 4d-5 PR C, 4e): a tick land with the loops started,
/// on a manual tick clock (`ManualTickClock`): the loop reports each sleep, the case advances to
/// its deadline. The sync loop sleeps on the continuous clock (the land's hour), as the keeper's.
@Suite("The loops of a live keeper on the core path (#700 K2-2 4d-5 PR C, 4e)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperCoreLoopTests {
    private func looping(_ path: CorePathCase, _ clock: ManualTickClock, _ name: String) -> LandKeeper<RoutingPinState> {
        TickLoopClock.$forNewKeepers.withValue(clock.tickLoopClock) {
            LandKeeperTesting.$path.withValue(path.path) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(),
                                            enableLoopPhaseOffset: false, landID: "core-loops-\(name)")
            }
        }
    }

    /// `looping`, with the live state-hash recording on, so each tick submits a record and its
    /// handoff takes `.turnRecord` on both paths.
    private func loopingRecorded(_ path: CorePathCase, _ clock: ManualTickClock, _ name: String) -> LandKeeper<RoutingPinState> {
        TickLoopClock.$forNewKeepers.withValue(clock.tickLoopClock) {
            LandKeeperTesting.$path.withValue(path.path) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState(),
                                            enableLiveStateHashRecording: true, enableLoopPhaseOffset: false,
                                            landID: "core-loops-\(name)-\(UUID().uuidString)")
            }
        }
    }

    /// Whether `task` ends within the bound: a loop that never ends is a recorded failure, not a
    /// hang (a suite's time limit doesn't interrupt a test blocked on a task's value).
    private func ends(_ task: Task<Void, Never>?) async -> Bool {
        guard let task else { return true }
        if case .finished = await raceDeadline(.seconds(10), { await task.value }) { return true }
        return false
    }

    /// Advances through `count` tick deadlines, each after the loop reached its sleep.
    private func tick(_ clock: ManualTickClock, _ count: Int) async throws {
        for k in 0..<count {
            let deadline = try #require(await clock.nextSleep(), "no deadline before tick \(k)")
            clock.advance(to: deadline)
        }
        // The last tick ran once the loop reached its next sleep.
        _ = try #require(await clock.nextSleep(), "no deadline after the last tick")
    }

    @Test("4e: the owner's tick loop ticks on its clock: five deadlines, ticks 0 to 4", arguments: CorePathCase.allCases)
    func loopTicks(_ path: CorePathCase) async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = looping(path, clock, "ticks-\(path.rawValue)")
        await keeper.awaitInitialization()
        try await tick(clock, 5)
        #expect(await keeper.debugLastCommittedTickId() == 4)
        await keeper.forceShutdown()
    }

    @Test("4e: the drain ends the core's loops: their tasks end, and no tick runs after it")
    func drainEndsTheLoops() async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = looping(.core, clock, "drain")
        await keeper.awaitInitialization()
        try await tick(clock, 2)
        let core = try #require(keeper.liveTurns)
        let (tickLoop, syncLoop) = await core.loopTasksForTesting()
        #expect(tickLoop != nil && syncLoop != nil, "both loops run")
        await keeper.forceShutdown()
        #expect(await ends(tickLoop), "the tick loop ends at the drain")
        #expect(await ends(syncLoop), "the sync loop ends at the drain")
        let committed = await keeper.debugLastCommittedTickId()
        clock.advance(to: clock.now + .seconds(36_000))
        #expect(await keeper.debugLastCommittedTickId() == committed)
    }

    @Test("4e S2: a second start cancels the old loops first: the old tasks end, and one tick runs per deadline")
    func restartCancelsTheOldLoops() async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = looping(.core, clock, "restart")
        await keeper.awaitInitialization()
        let core = try #require(keeper.liveTurns)
        let (oldTick, oldSync) = await core.loopTasksForTesting()
        #expect(oldTick != nil && oldSync != nil, "both loops run")
        // The first loop's first sleep, then the restart's: the same epoch, so only the task differs.
        _ = try #require(await clock.nextSleep(), "the first loop never slept")
        await core.restartLoopsForTesting(epoch: await core.differentialRead().model.loopEpoch)
        #expect(oldTick?.isCancelled == true && oldSync?.isCancelled == true, "the restart cancelled the old loops")
        #expect(await ends(oldTick), "the old tick loop ends")
        #expect(await ends(oldSync), "the old sync loop ends")
        let (newTick, newSync) = await core.loopTasksForTesting()
        #expect(newTick != nil && newSync != nil && newTick != oldTick && newSync != oldSync, "new loops run")
        let before = await keeper.debugLastCommittedTickId()
        try await tick(clock, 3)
        #expect(await keeper.debugLastCommittedTickId() == before + 3, "one tick per deadline")
        await keeper.forceShutdown()
    }

    /// Probe P-C1 (L2): the actor's tick loop awaits `runTick`, its record's handoff included,
    /// before it computes the next deadline, so an overrun skips. The core's loop only sends:
    /// does a second tick start while the first one's record is held? Pins the actor's rule.
    @Test("P-C1: a tick whose record handoff is held across three deadlines starts no other tick; the loop skips to the next deadline", arguments: CorePathCase.allCases)
    func tickOverrunWithAHeldRecord(_ path: CorePathCase) async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = loopingRecorded(path, clock, "overrun-\(path.rawValue)")
        await keeper.awaitInitialization()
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
        // Three more deadlines pass while tick 0's record is held.
        let interval = Duration.seconds(3600)
        let late = first + interval * 3
        clock.advance(to: late)
        recordHold.open()
        // Settled: the loop sleeps toward the first deadline after `late`.
        var deadline: ContinuousClock.Instant?
        repeat {
            deadline = await clock.nextSleep()
        } while deadline != nil && deadline! <= late
        #expect(deadline == late + interval, "the loop didn't settle on the next deadline: \(String(describing: deadline))")
        let committed = await keeper.debugLastCommittedTickId()
        print("P-C1 \(path.rawValue): record handoffs \(recordHold.arrivalCount), last committed tick \(committed)")
        #expect(recordHold.arrivalCount == 1 && committed == 0, "a tick started while tick 0's record was held: handoffs \(recordHold.arrivalCount), last tick \(committed)")
        await keeper.forceShutdown()
    }

    /// Probe P-C4 (L8): the old tick loop, woken before a drain and released while the drain
    /// waits on the transport's notice (the drain's start stepped, its own final tick taken, the
    /// intake still open), adds no tick.
    @Test("P-C4: a tick loop held after its wake, released after the drain started, adds no tick to the drain's own")
    func wokenLoopAfterTheDrainTicksNothing() async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = looping(.core, clock, "woken-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let port = DestroyGatedTransport()
        defer { port.gate.open() }
        await keeper.setTransport(port)
        let wake = TestGate()
        defer { wake.open() }
        await keeper.installHolds { point in
            guard point == .tickLoopWake else { return }
            await wake.arrive()
        }
        let core = try #require(keeper.liveTurns)
        let (tickLoop, _) = await core.loopTasksForTesting()
        let first = try #require(await clock.nextSleep(), "no first deadline")
        clock.advance(to: first)
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await wake.waitForArrivals(1) }) else { Issue.record("the loop never woke"); return }
        let before = await keeper.debugLastCommittedTickId()
        let shutdown = Task { await keeper.forceShutdown() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await port.gate.waitForArrivals(1) }) else { Issue.record("the drain never notified"); return }
        let atNotice = await keeper.debugLastCommittedTickId()
        wake.open()
        #expect(await ends(tickLoop), "the old loop ends")
        let afterRelease = await keeper.debugLastCommittedTickId()
        port.gate.open()
        await shutdown.value
        print("P-C4 woken: before \(before), at the notice \(atNotice), after the release \(afterRelease)")
        #expect(atNotice == before + 1, "the drain's own final tick: \(before) -> \(atNotice)")
        #expect(afterRelease == atNotice, "the old loop's send ticked: \(atNotice) -> \(afterRelease)")
    }

    /// P-C4 control: with the loop asleep, the drain itself commits one final tick, on both paths.
    @Test("P-C4 control: a drain with the loop asleep commits its own final tick, one", arguments: CorePathCase.allCases)
    func drainAloneTicks(_ path: CorePathCase) async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = looping(path, clock, "control-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        _ = try #require(await clock.nextSleep(), "no first deadline")
        let before = await keeper.debugLastCommittedTickId()
        await keeper.forceShutdown()
        let after = await keeper.debugLastCommittedTickId()
        print("P-C4 control \(path.rawValue): before \(before), after \(after)")
        #expect(after == before + 1, "the drain commits its own final tick, one: \(before) -> \(after)")
    }

    /// Probe P-C5 (L10): a failing land emits no `.drainStarting`; its failure teardown ends the
    /// loops in the flush, before the transport hears (held at `.landFailedTeardown`).
    @Test("P-C5: a land failure ends both loops before its teardown's drain starts")
    func landFailureEndsTheLoops() async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        let keeper = looping(.core, clock, "failure-\(UUID().uuidString)")
        await keeper.awaitInitialization()
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        let core = try #require(keeper.liveTurns)
        let (tickLoop, syncLoop) = await core.loopTasksForTesting()
        #expect(tickLoop != nil && syncLoop != nil, "both loops run")
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "p-c5", position: LandFailurePosition(stage: .syncPhase)))
        // On this branch the failure is a sequenced input, applied by the next tick.
        let next = try #require(await clock.nextSleep(), "no deadline")
        clock.advance(to: next)
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await teardown.waitForArrivals(1) }) else { Issue.record("the teardown never started"); return }
        #expect(await ends(tickLoop), "the tick loop runs on after the failure")
        #expect(await ends(syncLoop), "the sync loop runs on after the failure")
        teardown.open()
        await keeper.waitUntilDrained()
    }

    @Test("4e S2: a keeper dropped without a drain releases its core while both loops sleep, and the loops end")
    func droppedKeeperReleasesTheCore() async throws {
        let clock = ManualTickClock(start: ContinuousClock.now)
        weak var weakCore: LiveLandTurns<RoutingPinState>?
        var loops: (tick: Task<Void, Never>?, sync: Task<Void, Never>?) = (nil, nil)
        do {
            let keeper = looping(.core, clock, "dropped")
            await keeper.awaitInitialization()
            _ = try #require(await clock.nextSleep(), "the tick loop never slept")
            let core = try #require(keeper.liveTurns)
            loops = await core.loopTasksForTesting()
            weakCore = core
        }
        #expect(loops.tick != nil && loops.sync != nil, "both loops ran")
        #expect(await ends(loops.tick), "the tick loop ends once the core is released")
        #expect(await ends(loops.sync), "the sync loop ends once the core is released (the deinit's cancel: its sleep is an hour)")
        #expect(weakCore == nil, "the core is released")
    }
}


/// P-C2's count of sync steps (the `StateSync` callback runs once per step).
private final class SyncStepCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Probe P-C2 (L3), a measurement, not a test: the sync loop sleeps on the continuous clock, so
/// its cadence can only be timed. Runs only with `SST_PROBE_PC2=1` (the cloud job).
@Suite("P-C2: the sync loop's cadence on each path (measurement)", .serialized)
struct SyncCadenceProbe {
    @Test("P-C2: sync steps over 1 s at a 10 ms interval, no tick", .enabled(if: ProcessInfo.processInfo.environment["SST_PROBE_PC2"] == "1"), arguments: CorePathCase.allCases)
    func syncCadence(_ path: CorePathCase) async throws {
        let counter = SyncStepCounter()
        let definition = Land("p-c2-sync-\(path.rawValue)", using: RoutingPinState.self) {
            Lifetime {
                StateSync(every: .milliseconds(10)) { _, _ in counter.bump() }
            }
        }
        let keeper = LandKeeperTesting.$path.withValue(path.path) {
            LandKeeper<RoutingPinState>(definition: definition, initialState: RoutingPinState(), enableLoopPhaseOffset: false)
        }
        await keeper.awaitInitialization()
        let start = counter.value
        try await safeTaskSleep(for: .seconds(1)) // wall-clock: a cadence measurement (P-C2), cloud only
        let steps = counter.value - start
        print("P-C2 \(path.rawValue): sync steps in 1 s at 10 ms: \(steps)")
        #expect(steps > 0, "no sync step ran")
        await keeper.forceShutdown()
    }
}

/// Released when the transport deinits: the core's side is its last holder.
private final class ReleaseSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func fire() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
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

/// A port whose every committed phase keeps its events: each sync-only turn then asks for the
/// next one (`requestSyncTurnAfterThisTurn`, `.keptEvents`), a chain with no end of its own.
private final class KeepsEventsTransport: LandKeeperTransport, @unchecked Sendable {
    private let signal: ReleaseSignal
    private let lock = NSLock()
    private var phases = 0
    private var phaseWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?
    init(signal: ReleaseSignal) { self.signal = signal }
    deinit { signal.fire() }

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
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        let resumed = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            phases += 1
            guard let waiter = phaseWaiter, phases >= waiter.count else { return nil }
            phaseWaiter = nil
            return waiter.continuation
        }
        resumed?.resume()
        return InTurnSyncOutput(.committed(clearDirtyFlags: true), syncStream: [], keepsEvents: true)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

@Suite("A core whose keeper is gone stops its follow-ups (#700 4d-5 PR C)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperCoreOwnerGoneTests {
    /// The keeper's staged follow-up Task held the keeper weakly, so a chain of follow-ups ended
    /// with it. The core's follow-up worker holds the core: without a stop, a dropped keeper's
    /// core keeps running sync-only turns, and holds its transport, forever.
    @Test("A keeper dropped while its follow-up chain runs: the core's worker stops, and the core and its transport are released")
    func droppedKeeperStopsTheChain() async throws {
        let signal = ReleaseSignal()
        do {
            let keeper = LandKeeperTesting.$path.withValue(.core) {
                LandKeeper<RoutingPinState>(
                    definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false,
                    transport: KeepsEventsTransport(signal: signal)
                )
            }
            #expect(keeper.liveTurns != nil)
            // The join's turn runs a phase (OnJoin requests a sync), which keeps its events: the
            // chain starts, and runs on its own.
            try await keeper.join(playerID: p1, clientID: c1, sessionID: s1)
        }
        // The keeper is gone (no drain: the drain would detach the transport and end the chain
        // another way). The core's side is the transport's last holder.
        if case .timedOut = await raceDeadline(.seconds(10), { await signal.wait() }) {
            Issue.record("the dropped keeper's core kept its follow-up chain, and its transport, alive")
        }
    }
}
