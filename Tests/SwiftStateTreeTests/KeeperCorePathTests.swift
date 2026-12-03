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
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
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
            let keeper = LandKeeperTesting.$path.withValue(path.path) {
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
