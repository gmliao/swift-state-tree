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

/// Waits (bounded) until `released()` is true: for an object held only by an untracked task that
/// ends on its own. Returns at the bound; the case's expectation then reports it.
private func waitUntilReleased(_ released: () -> Bool) async {
    let end = ContinuousClock.now + .seconds(30)
    while !released(), ContinuousClock.now < end { // wall-clock: no event marks an untracked teardown task's end (actor path only)
        await Task.yield() // wall-clock: as above
    }
}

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
            // The drain finished; its task may not have returned yet (it holds the keeper).
            await keeper.waitForDrainTaskForTesting()
            weakKeeper = keeper
            weakTransport = transport
        }
        // The actor path starts its failed initialization's teardown in an untracked task
        // (`tearDownAfterFailedInitialization`), which holds the keeper until it returns, after
        // the drain it ran: a delayed release, not a leak. No event marks that task's end.
        if path == .actor { await waitUntilReleased { weakKeeper == nil } }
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
