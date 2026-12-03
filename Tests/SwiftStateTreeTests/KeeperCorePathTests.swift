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

/// A transport whose in-turn witness re-enters its keeper (`syncTurnTicket(via:)`), as a port
/// that binds itself while it is asked would. The keeper's refusal answers nil; it records what
/// the re-entry got.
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

extension LiveLandTurns where State == RoutingPinState {
    /// The core's state log (tests).
    func logForTesting() -> [String] { core.read { $0.state.log } }
    func lastCommittedTickIdForTesting() -> Int64 { core.read { $0.lastCommittedTickId } }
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

/// The path a case builds its keeper on.
enum CorePathCase: String, CaseIterable, Sendable {
    case actor, core
    var path: LandKeeperPath { self == .actor ? .actor : .core }
}

@Suite("A live keeper on the core path (#700 K2-2 4d-5 step 3a)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperCorePathTests {
    @Test("By default a live keeper builds no core: the actor path, until the switch")
    func defaultIsActorPath() {
        let keeper = LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: false), initialState: RoutingPinState(), autoStartLoops: false)
        #expect(keeper.liveTurns == nil)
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
        #expect(await keeper.debugDrain(generation: 1, timeout: .seconds(10)) == .drained)
        await keeper.debugResume(generation: 1)
        #expect(await keeper.isDebugFrozen() == false)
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
        let result = await keeper.syncTurnNow(via: transport, reason: .syncNow)
        #expect(result != InTurnSyncResult.unsupported, "the core ran the sync turn for its attached port")
        await keeper.forceShutdown()
    }

    /// Runs on the cloud worker (an exit test). The child has no task-local of the parent, so
    /// it sets the path itself.
    @Test("Until 4e, a core-path keeper of a land with a tick loop refuses autoStartLoops: true")
    func coreRefusesAutoStartLoops() async {
        await #expect(processExitsWith: .failure) {
            _ = LandKeeperTesting.$path.withValue(.core) {
                LandKeeper<RoutingPinState>(definition: makeRoutingPinLand(tick: true), initialState: RoutingPinState())
            }
        }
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
        #expect(keeper.liveTurns != nil)
        let playerID = PlayerID("p1"), clientID = ClientID("c1")
        try await keeper.join(playerID: playerID, clientID: clientID, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: playerID, clientID: clientID)
        let timer = try #require(await keeper.destroyTimerForTesting(), "the last leave arms the timer")
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the timer never ended")
        }
        // The firing's step started the drain (the drain flag is shared with the keeper).
        #expect(keeper.isDraining, "the timer's firing drains the land")
        await keeper.waitUntilDrained()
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
        // The timer's task ends once the core stepped its firing (an awaited call).
        await stale.value
        try #require(!keeper.isDraining, "the stale timer drained the land")

        // Control: the current timer drains.
        #expect(await holds.later.waitForArrivals(1))
        holds.later.open()
        await current.value
        #expect(keeper.isDraining)
        await keeper.waitUntilDrained()
    }
}
