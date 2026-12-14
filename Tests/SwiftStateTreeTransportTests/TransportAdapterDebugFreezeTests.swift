// Tests/SwiftStateTreeTransportTests/TransportAdapterDebugFreezeTests.swift
//
// TransportAdapter.debugFreeze(): settle cycle, projection from the settle copy, reference
// counting, auto-resume, and syncs deferred while frozen (#79).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

// MARK: - Test land

@StateNodeBuilder
struct DebugFreezeAdapterState: StateNodeProtocol {
    @Sync(.broadcast)
    var headline: String = ""

    @Sync(.broadcast)
    var members: [PlayerID: Bool] = [:]

    @Sync(.perPlayerSlice())
    var scores: [PlayerID: Int] = [:]

    public init() {}
}

@Payload
struct DebugFreezeUpdateAction: ActionPayload {
    typealias Response = DebugFreezeUpdateAck
    let headline: String
    let score: Int
}

@Payload
struct DebugFreezeUpdateAck: ResponsePayload {
    let ok: Bool
}

/// A server event the settle tests queue (#730): with MessagePack messages it waits in the
/// adapter's event queue for the next merged frame.
@Payload
struct DebugFreezeNoticeEvent: ServerEventPayload {
    let note: String
}

@Payload
struct DebugFreezeStuckAction: ActionPayload {
    typealias Response = DebugFreezeUpdateAck
    let headline: String
}

/// Gate the stuck resolver waits on; only `stuckResolverTimesOut` uses it.
actor DebugFreezeStuckGate {
    static let shared = DebugFreezeStuckGate()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// One arrival per resolver that reached the gate; open, so an arrival doesn't block.
    nonisolated let arrivals: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()

    func pass() async {
        guard !isOpen else { return }
        await arrivals.arrive()
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

@PlainData
struct DebugFreezeStuckResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = DebugFreezeStuckOutput

    func resolve(_ deps: NoServices) async throws -> DebugFreezeStuckOutput {
        await DebugFreezeStuckGate.shared.pass()
        return DebugFreezeStuckOutput(ok: true)
    }
}

@PlainData
struct DebugFreezeStuckOutput: ResolverOutput {
    let ok: Bool
}

/// Tickless land; leaving removes the player from a broadcast map, which requests a
/// broadcast-only sync.
private func makeDefinition() -> LandDefinition<DebugFreezeAdapterState> {
    Land("debug-freeze-adapter", using: DebugFreezeAdapterState.self) {
        ServerEvents { Register(DebugFreezeNoticeEvent.self) }
        Rules {
            OnJoin { state, ctx in
                state.members[ctx.playerID] = true
            }
            OnLeave { state, ctx in
                state.members.removeValue(forKey: ctx.playerID)
            }
            HandleAction(DebugFreezeStuckAction.self).prepare { _, _, _ in DebugFreezeStuckResolver() } apply: {
                state, action, _, _ in
                state.headline = action.headline
                return DebugFreezeUpdateAck(ok: true)
            }
            HandleAction(DebugFreezeUpdateAction.self) {
                state, action, ctx in
                state.headline = action.headline
                state.scores[ctx.playerID] = action.score
                return DebugFreezeUpdateAck(ok: true)
            }
        }
    }
}

// MARK: - Fixture

private actor DebugFreezeRecordingTransport: Transport {
    var delegate: TransportDelegate?
    private var sent: [(target: SwiftStateTreeTransport.EventTarget, data: Data)] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        sent.append((target, message))
    }

    /// Frames that reach `sessionID` (addressed to it, its player, or everyone).
    func frames(for sessionID: SessionID, playerID: PlayerID) -> [Data] {
        sent.compactMap { entry in
            switch entry.target {
            case .session(let id) where id == sessionID: return entry.data
            case .player(let id) where id == playerID: return entry.data
            case .broadcast: return entry.data
            case .broadcastExcept(let excluded) where excluded != sessionID: return entry.data
            default: return nil
            }
        }
    }

    func clear() { sent.removeAll() }
}

private struct Fixture {
    let transport = DebugFreezeRecordingTransport()
    let keeper: LandKeeper<DebugFreezeAdapterState>
    let adapter: TransportAdapter
    let alice = (session: SessionID("s-alice"), client: ClientID("c-alice"), player: PlayerID("alice"))
    let bob = (session: SessionID("s-bob"), client: ClientID("c-bob"), player: PlayerID("bob"))
    /// The attached land's harness (#1333), held so the keeper lives as long as the fixture.
    /// Nil with `attach: false`, which the harness can't build (it always attaches).
    let harness: AdapterTestHarness<DebugFreezeAdapterState>?

    /// `attach: false` builds the adapter for the keeper but never calls `setTransport`; the
    /// attached fixture goes through the adapter harness and its in-turn join (#1333).
    /// `encodingConfig` nil keeps the adapter's default (JSON, events sent at once).
    init(attach: Bool = true, encodingConfig: TransportEncodingConfig? = nil) async throws {
        let envConfig = TransportEnvConfig(
            enableDirtyTracking: true,
            useSnapshotForSync: true,
            syncStrategy: .delta,
            profilingConfig: nil
        )
        if attach {
            // Tests hold work while frozen: no deadline may fire inside the hold. A test of a
            // deadline sets its own short one (#928).
            let harness = try await AdapterTestHarness(
                makeDefinition(), initialState: DebugFreezeAdapterState(), transport: transport,
                landID: "debug-freeze-adapter", transportEnvConfig: envConfig,
                adapterOptions: AdapterTestOptions(encodingConfig: encodingConfig)
            ) { adapter in
                await adapter.setDebugFreezeSettleDeadline(freezeWithoutDeadline)
                await adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
            }
            for member in [alice, bob] {
                let joined = try #require(try await harness.join(
                    member.player.rawValue, session: member.session.rawValue, client: member.client.rawValue))
                #expect(joined.completedInTurn, "the join took the not-in-turn path (#1333)")
            }
            self.harness = harness
            keeper = harness.land.keeper
            adapter = harness.adapter
            await adapter.syncNow()
            await adapter.waitForOutboundIdleForTesting()
            await transport.clear()
            return
        }
        harness = nil
        keeper = LandKeeper<DebugFreezeAdapterState>(
            definition: makeDefinition(),
            initialState: DebugFreezeAdapterState()
        )
        adapter = TransportAdapter(
            keeper: keeper,
            transport: transport,
            landID: "debug-freeze-adapter",
            transportEnvConfig: envConfig,
            encodingConfig: encodingConfig
        )
        await transport.setDelegate(adapter)
        // Tests hold work while frozen: no deadline may fire inside the hold. A test of a
        // deadline sets its own short one (#928).
        await adapter.setDebugFreezeSettleDeadline(freezeWithoutDeadline)
        await adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        // A keeper with members that was never bound exists only on the not-in-turn join: the
        // in-turn join binds the keeper's transport. This branch goes with that path (#1333 PR C).
        for member in [alice, bob] {
            await adapter.onConnect(sessionID: member.session, clientID: member.client)
            try await simulateRouterJoinNotInTurn(
                adapter: adapter, keeper: keeper,
                sessionID: member.session, clientID: member.client, playerID: member.player
            )
        }
        await adapter.syncNow()
        await adapter.waitForOutboundIdleForTesting()
        await transport.clear()
    }

    /// Apply an action for alice; the tickless land applies it before returning.
    func update(headline: String, score: Int) async throws {
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(
                typeIdentifier: String(describing: DebugFreezeUpdateAction.self),
                payload: AnyCodable(DebugFreezeUpdateAction(headline: headline, score: score))
            ),
            playerID: alice.player, clientID: alice.client, sessionID: alice.session
        )
    }

    func aliceFrames() async -> [Data] {
        await transport.frames(for: alice.session, playerID: alice.player)
    }

    /// Makes the state dirty with no sync after it, so a settle that commits clears the flag
    /// and one that planned nothing leaves it set (the per-player extraction counter can't tell:
    /// with the sync tables on it never moves).
    func makeDirty() async throws {
        try await update(headline: "unsettled", score: 7)
        try #require(await isStillDirty(), "the update left no dirty flag to observe")
    }

    /// Whether `makeDirty`'s change is still dirty: no settle committed it.
    func isStillDirty() async -> Bool {
        await keeper.currentState().getDirtyFields().contains("headline")
    }
}

/// UTF-8 strings appear verbatim in JSON frames.
private func frames(_ frames: [Data], contain marker: String) -> Bool {
    let needle = Data(marker.utf8)
    return frames.contains { $0.range(of: needle) != nil }
}

/// Patches carried by the state updates among `frames` (event frames are skipped).
private func patchCount(_ frames: [Data]) -> Int {
    decodeStateUpdates(frames).reduce(0) { total, update in
        switch update {
        case .noChange: return total
        case .firstSync(let patches), .diff(let patches): return total + patches.count
        }
    }
}

// MARK: - Tests

// Two minutes: a hang guard waits up to `testHangBound` (60 s), so a state that never comes fails at its
// named step, before the suite's limit.
@Suite("TransportAdapter debug freeze (#79)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct TransportAdapterDebugFreezeTests {

    @Test("Freeze sends a settle cycle with pending changes; projection equals the snapshot of that state")
    func settleAndProjection() async throws {
        let f = try await Fixture()
        try await f.update(headline: "settle-marker-41c2", score: 7)

        let freeze = try await f.adapter.debugFreeze()
        #expect(freeze.freezeCount == 1)
        #expect(freeze.reused == false)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(frames(await f.aliceFrames(), contain: "settle-marker-41c2"), "settle cycle did not send the pending change")

        let state = await f.keeper.currentState()
        let projection = try await f.adapter.debugProjection(playerID: f.alice.player)
        #expect(projection.freezeToken == freeze.freezeToken)
        #expect(projection.playerID == "alice")
        #expect(projection.membershipChanged == false)
        #expect(projection.state == (try SyncEngine(for: type(of: state)).snapshot(for: f.alice.player, from: state, mode: .all)).values)
        #expect(projection.state["headline"] == .string("settle-marker-41c2"))
        #expect(projection.state["scores"] != nil, "per-player field missing from player projection")

        let broadcast = try await f.adapter.debugProjection(playerID: nil)
        #expect(broadcast.playerID == nil)
        #expect(broadcast.state == (try SyncEngine(for: type(of: state)).extractBroadcastSnapshot(from: state, mode: .all)).values)
        #expect(broadcast.state["scores"] == nil, "per-player field in broadcast-only projection")

        // The projection leaves the diff caches alone: after resume nothing is left to send.
        await f.transport.clear()
        let resume = await f.adapter.debugResume(freezeToken: freeze.freezeToken)
        #expect(resume == DebugResumeResponse(freezeCount: 0, resumed: true))
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(patchCount(await f.aliceFrames()) == 0)
    }

    @Test("Freeze is reference counted; a second freeze reuses the token without a new settle")
    func refCountedFreeze() async throws {
        let f = try await Fixture()
        let first = try await f.adapter.debugFreeze()
        await f.adapter.waitForOutboundIdleForTesting()
        await f.transport.clear()

        let second = try await f.adapter.debugFreeze()
        #expect(second.freezeToken == first.freezeToken)
        #expect(second.reused)
        #expect(second.freezeCount == 2)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.aliceFrames().isEmpty, "second freeze sent frames")

        let token = first.freezeToken
        #expect(await f.adapter.debugResume(freezeToken: "unknown") == DebugResumeResponse(freezeCount: 2, resumed: false))
        #expect(await f.adapter.debugResume(freezeToken: token) == DebugResumeResponse(freezeCount: 1, resumed: false))
        #expect(await f.adapter.isDebugFrozen())
        #expect(await f.keeper.isDebugFrozen())
        #expect(await f.adapter.debugResume(freezeToken: token) == DebugResumeResponse(freezeCount: 0, resumed: true))
        #expect(await f.adapter.isDebugFrozen() == false)
        #expect(await f.keeper.isDebugFrozen() == false)
        #expect(await f.adapter.debugResume(freezeToken: token) == DebugResumeResponse(freezeCount: 0, resumed: false))
    }

    @Test("Projection without a freeze throws notFrozen")
    func projectionRequiresFreeze() async throws {
        let f = try await Fixture()
        await #expect(throws: DebugFreezeError.notFrozen) {
            try await f.adapter.debugProjection(playerID: f.alice.player)
        }
    }

    @Test("While frozen, syncNow and a leave's sync send nothing; they run on resume")
    func syncsDeferredWhileFrozen() async throws {
        let f = try await Fixture()
        let token = try await f.adapter.debugFreeze().freezeToken
        await f.adapter.waitForOutboundIdleForTesting()
        await f.transport.clear()

        // Bob leaves: OnLeave removes him from a broadcast map and requests a broadcast-only sync.
        await f.adapter.onDisconnect(sessionID: f.bob.session, clientID: f.bob.client)
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(patchCount(await f.aliceFrames()) == 0, "a sync ran while frozen")

        let projection = try await f.adapter.debugProjection(playerID: f.alice.player)
        #expect(projection.membershipChanged, "leave during freeze not flagged")

        _ = await f.adapter.debugResume(freezeToken: token)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(patchCount(await f.aliceFrames()) > 0, "deferred sync did not run on resume")
    }

    @Test("A join during freeze sets membershipChanged; its flip waits for the resume")
    func joinFlagsMembershipChange() async throws {
        let f = try await Fixture()
        let token = try await f.adapter.debugFreeze().freezeToken
        let carol = (session: SessionID("s-carol"), client: ClientID("c-carol"), player: PlayerID("carol"))
        await f.adapter.onConnect(sessionID: carol.session, clientID: carol.client)
        // The in-turn join flips in a sync phase, which the freeze defers (#1333: the builder-less
        // join returned at its admission). Admitted and registered, it is flagged while frozen.
        let registered = TestGate()
        registered.open()
        await f.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await registered.arrive() })
        let adapter = f.adapter, keeper = f.keeper
        let join = Task {
            try await simulateRouterJoin(
                adapter: adapter, keeper: keeper,
                sessionID: carol.session, clientID: carol.client, playerID: carol.player
            )
        }
        defer { join.cancel() }
        try #require(await registered.waitForArrivals(1, within: testHangBound), "carol's join never registered")
        #expect(try await f.adapter.debugProjection(playerID: f.alice.player).membershipChanged)
        #expect(await f.adapter.isJoining(carol.session), "flipped while frozen")
        _ = await f.adapter.debugResume(freezeToken: token)
        try await join.value
        #expect(await !f.adapter.isJoining(carol.session), "the resume flipped the join")
    }

    @Test("Auto-resume after the timeout; each freeze call restarts the timer")
    func autoResumeTimeoutResetsOnFreeze() async throws {
        let f = try await Fixture()
        // Each timer fires at once and is held where it fired, so the test decides when each one
        // acts instead of racing its timeout against sleeps (#502).
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        let first = TestGate(), second = TestGate(), stale = TestGate()
        stale.open()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
            .on(.debugFreezeAutoResumeFired, arrival: 1) { await first.arrive() }
            .on(.debugFreezeAutoResumeFired, arrival: 2) { await second.arrive() }
            .on(.debugFreezeAutoResumeStale) { await stale.arrive() }
        await f.adapter.installHolds(holds.hook)

        _ = try await f.adapter.debugFreeze()
        #expect(await first.waitForArrivals(1), "the first timer did not fire")
        // The second freeze call restarts the timer: the first one is replaced.
        _ = try await f.adapter.debugFreeze()
        #expect(await second.waitForArrivals(1), "the restarted timer did not fire")

        first.open()
        #expect(await stale.waitForArrivals(1), "the replaced timer did not stand down")
        // Only the restarted timer, still held, could have resumed.
        #expect(await f.adapter.isDebugFrozen())

        // The restarted timer's task, taken before it runs: its resume clears the field.
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        second.open()
        await timer.value
        #expect(await f.adapter.isDebugFrozen() == false, "freeze did not auto-resume")
        #expect(await f.keeper.isDebugFrozen() == false)
        #expect(holds.arrivalCount(at: .debugFreezeAutoResumeStale) == 1)
        await f.adapter.installHolds(nil)
    }

    @Test("Auto-resume timeout reads DEBUG_FREEZE_TIMEOUT_SECONDS")
    func autoResumeTimeoutFromEnvironment() {
        #expect(DebugFreezeDefaults.autoResumeTimeout(environment: [:]) == .seconds(30))
        #expect(DebugFreezeDefaults.autoResumeTimeout(environment: [EnvKeys.Debug.freezeTimeoutSeconds: "2.5"]) == .milliseconds(2500))
    }

    @Test("A stale token after auto-resume does not release a newer freeze")
    func staleTokenAfterAutoResume() async throws {
        let f = try await Fixture()
        // The timer fires at once and is held where it fired, so the test decides when it acts.
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        let fired = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
            .on(.debugFreezeAutoResumeFired) { await fired.arrive() }
        await f.adapter.installHolds(holds.hook)
        let clientA = try await f.adapter.debugFreeze()
        #expect(await fired.waitForArrivals(1), "the auto-resume timer did not fire")
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        fired.open()
        await timer.value
        await f.adapter.installHolds(nil)
        #expect(await f.adapter.isDebugFrozen() == false, "auto-resume did not fire")

        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        let clientB = try await f.adapter.debugFreeze()
        #expect(clientB.freezeToken != clientA.freezeToken)
        #expect(clientB.reused == false)

        // Client A's `finally` resume arrives late.
        #expect(await f.adapter.debugResume(freezeToken: clientA.freezeToken) == DebugResumeResponse(freezeCount: 1, resumed: false))
        #expect(await f.adapter.isDebugFrozen(), "a stale token released the newer freeze")
        #expect(await f.keeper.isDebugFrozen())
        _ = try await f.adapter.debugProjection(playerID: f.alice.player)

        #expect(await f.adapter.debugResume(freezeToken: clientB.freezeToken) == DebugResumeResponse(freezeCount: 0, resumed: true))
    }

    @Test("Drain has a deadline: a stuck resolver makes freeze fail and leaves the land running")
    func stuckResolverTimesOut() async throws {
        let f = try await Fixture()
        await f.adapter.setDebugFreezeSettleDeadline(.milliseconds(150))
        let gate = DebugFreezeStuckGate.shared
        let arrivedBefore = gate.arrivals.arrivalCount
        let stuck = Task {
            _ = try await f.keeper.handleActionEnvelope(
                ActionEnvelope(
                    typeIdentifier: String(describing: DebugFreezeStuckAction.self),
                    payload: AnyCodable(DebugFreezeStuckAction(headline: "stuck-marker"))
                ),
                playerID: f.alice.player, clientID: f.alice.client, sessionID: f.alice.session
            )
        }
        #expect(await gate.arrivals.waitForArrivals(arrivedBefore + 1), "the resolver did not reach its gate")

        // The resolver stays held until after the freeze, so only the 150 ms deadline can end it.
        // Bounded on the freeze's end event, not on elapsed time (#978): a stalled runner can take
        // seconds, and a freeze that ignored its deadline never ends, which the hang bound reports.
        let ended = EventLog()
        let freeze = Task {
            defer { ended.append("ended") }
            return try await f.adapter.debugFreeze()
        }
        let freezeEnded = await ended.waitFor("ended")
        if !freezeEnded { await gate.open() }
        try #require(freezeEnded, "freeze ignored its deadline: it waited on the held resolver")
        await #expect(throws: DebugFreezeError.settleTimedOut) {
            _ = try await freeze.value
        }
        #expect(await f.adapter.isDebugFrozen() == false)
        #expect(await f.keeper.isDebugFrozen() == false, "the keeper stayed frozen after the failed freeze")

        // Inputs are not held any more, and the late drain does not re-freeze.
        try await f.update(headline: "after-timeout", score: 1)
        #expect(await f.keeper.currentState().headline == "after-timeout")
        await gate.open()
        _ = try await stuck.value
        #expect(await f.keeper.isDebugFrozen() == false)
    }

    @Test("A freeze released before its settle commits reports released, not a token, and plans nothing")
    func releasedBeforeSettleFinished() async throws {
        let f = try await Fixture()
        // The auto-resume fires at once; the settle is held between its writer wait and its
        // keeper job, so the release lands there (#546 L2b).
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        let settle = TestGate(), fired = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit) { await settle.arrive() }
            .on(.debugFreezeAutoResumeFired) { await fired.arrive() }
        await f.adapter.installHolds(holds.hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        #expect(await fired.waitForArrivals(1), "the auto-resume didn't fire")
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        fired.open()
        await timer.value
        #expect(await f.keeper.isDebugFrozen() == false, "the auto-resume released the keeper")
        settle.open()

        await #expect(throws: DebugFreezeError.released) {
            try await freeze.value
        }
        #expect(await f.isStillDirty(), "the job's fence planned nothing")
        #expect(await f.adapter.isDebugFrozen() == false)
        #expect(await f.keeper.isDebugFrozen() == false)
        await f.adapter.installHolds(nil)
    }

    @Test("A keeper-side release before the settle's keeper job is caught by the job's fence")
    func keeperReleaseBeforeSettleCommit() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        // Only the keeper's freeze ends: the adapter's generation is still current, so only the
        // keeper's own check can refuse.
        await f.keeper.debugResume(generation: await f.adapter.debugFreezeState.generation)
        settle.open()

        await #expect(throws: DebugFreezeError.released) {
            try await freeze.value
        }
        #expect(await f.isStillDirty(), "the job's fence planned nothing")
        await f.adapter.installHolds(nil)
    }

    @Test("A settle whose deadline passed before its keeper job times out and plans nothing")
    func settleDeadlineCheckedInTheJob() async throws {
        let f = try await Fixture()
        // Nothing is in flight and the writer is idle, so the drain and the writer wait pass
        // at once; the job's fence then finds the zero deadline passed (#546 L2b).
        await f.adapter.setDebugFreezeSettleDeadline(.zero)
        try await f.makeDirty()
        await #expect(throws: DebugFreezeError.settleTimedOut) {
            try await f.adapter.debugFreeze()
        }
        #expect(await f.isStillDirty(), "the job's fence planned nothing")
        #expect(await f.adapter.isDebugFrozen() == false)
        #expect(await f.keeper.isDebugFrozen() == false)
    }

    @Test("A land that fails before the settle's keeper turn ends the freeze with that failure and plans nothing")
    func settleOfAFailedLandPlansNothing() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        settle.open()

        // The turn's fence names the cause (#546 L2d-1), not `released`.
        await expectLandFailure(.syncEncode) { try await freeze.value }
        #expect(await f.isStillDirty(), "the turn's fence planned nothing")
        await f.adapter.installHolds(nil)
    }

    @Test("A freeze released and frozen again before the first settle's keeper job: the old settle reports released, the new one settles")
    func refreezeBeforeSettleCommit() async throws {
        let f = try await Fixture()
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        // One gate per settle, so each job's outcome is checked on its own.
        let firstSettle = TestGate(), secondSettle = TestGate(), fired = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit, arrival: 1) { await firstSettle.arrive() }
            .on(.settleBeforeCommit, arrival: 2) { await secondSettle.arrive() }
            .on(.debugFreezeAutoResumeFired) { await fired.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await firstSettle.waitForArrivals(1), "the first settle didn't reach its commit")
        #expect(await fired.waitForArrivals(1), "the auto-resume didn't fire")
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        fired.open()
        await timer.value
        #expect(await f.keeper.isDebugFrozen() == false, "the auto-resume released the first freeze")

        // The second freeze, a new generation, reaches the same point and waits there.
        let second = Task { try await adapter.debugFreeze() }
        try #require(await secondSettle.waitForArrivals(1), "the second settle didn't reach its commit")

        // The first job alone: its fence refuses the old generation and plans nothing.
        firstSettle.open()
        await #expect(throws: DebugFreezeError.released) {
            try await first.value
        }
        #expect(await f.isStillDirty(), "the first settle planned nothing")

        // Then the second job settles the new freeze.
        secondSettle.open()
        let response = try await second.value
        #expect(response.reused == false)
        #expect(await f.adapter.isDebugFrozen())
        #expect(await f.keeper.isDebugFrozen())
        #expect(await !f.isStillDirty(), "the second settle committed")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: response.freezeToken)
    }

    @Test("A land shut down before the settle's keeper turn ends the freeze as closed and plans nothing")
    func settleOfAShutDownLandPlansNothing() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        let keeper = f.keeper
        let shutdown = Task { await keeper.forceShutdown() }
        // The drain flag is set in the shutdown turn, before the drain task is installed.
        try #require(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the shutdown didn't start draining")
        try #require(f.keeper.isDraining)
        settle.open()

        // A draining land is closed (#546 L2d-1), not released.
        await #expect(throws: LandInputRejection.landClosed) {
            try await freeze.value
        }
        #expect(await f.isStillDirty(), "the job's fence planned nothing")
        await f.adapter.installHolds(nil)
        await shutdown.value
    }

    @Test("A shutdown while the settle's drain waits for in-flight work ends the freeze as closed, not timed out (#730)")
    func shutdownDuringTheDrainAnswersClosed() async throws {
        let f = try await Fixture()
        // The action's turn waits at its record, so its work stays in flight and the drain waits.
        let record = TestGate()
        defer { record.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.turnRecord) { await record.arrive() })
        let update = Task { try await f.update(headline: "held", score: 1) }
        try #require(await record.waitForArrivals(1), "the action's record wasn't held")

        let adapter = f.adapter
        let ended = EventLog()
        let freeze = Task { defer { ended.append("ended") }; return try await adapter.debugFreeze() }
        try #require(await f.keeper.waitUntilFreezeRegistrationsForTesting(1), "the settle's drain didn't wait")
        // The settle has no deadline here (the fixture's), so a timeout can't be the cause.
        let keeper = f.keeper
        let shutdown = Task { await keeper.forceShutdown() }
        let freezeEnded = await ended.waitFor("ended")
        if !freezeEnded { record.open() }
        try #require(freezeEnded, "the shutdown didn't end the settle's drain")
        await #expect(throws: LandInputRejection.landClosed) { _ = try await freeze.value }

        record.open()
        _ = try? await update.value
        await shutdown.value
        await f.keeper.installHolds(nil)
    }

    @Test("A land failure while the settle's drain waits for in-flight work ends the freeze with that failure, not landClosed or a timeout, once the work ends (#730, Review on #987)")
    func failureDuringTheDrainThrowsIt() async throws {
        let f = try await Fixture()
        // The action's turn waits at its record, so its work stays in flight and the drain waits.
        let record = TestGate()
        defer { record.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>.at(.turnRecord) { await record.arrive() })
        let update = Task { try await f.update(headline: "held", score: 1) }
        try #require(await record.waitForArrivals(1), "the action's record wasn't held")

        let adapter = f.adapter
        let ended = EventLog()
        let freeze = Task { defer { ended.append("ended") }; return try await adapter.debugFreeze() }
        try #require(await f.keeper.waitUntilFreezeRegistrationsForTesting(1), "the settle's drain didn't wait")
        let failure = LandFailure(kind: .syncPlan, detail: "the drain's failure", position: LandFailurePosition(stage: .syncPhase))
        await f.keeper.failLandForTesting(failure)
        // The failure wakes no parked drain: the work's end answers it.
        record.open()
        let freezeEnded = await ended.waitFor("ended")
        try #require(freezeEnded, "the settle's drain wasn't answered after the work ended")
        await #expect(throws: failure) { _ = try await freeze.value }

        _ = try? await update.value
        await f.keeper.installHolds(nil)
    }

    @Test("A land that fails at the settle's publish ends the freeze with that failure and publishes nothing (#730)")
    func publishOfAFailedLand() async throws {
        let f = try await Fixture()
        let publish = TestGate()
        defer { publish.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforePublish) { await publish.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await publish.waitForArrivals(1), "the settle didn't reach its publish")
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        publish.open()

        // The publish names the cause, not a success for a land that has ended.
        await expectLandFailure(.syncEncode) { try await freeze.value }
        #expect(await f.adapter.debugFreezeState.settled == nil, "the settle of a failed land was published")
        #expect(await f.adapter.isDebugFrozen() == false)
        await f.adapter.installHolds(nil)
    }

    @Test("A land shut down at the settle's publish ends the freeze as closed and publishes nothing (#730)")
    func publishOfAShutDownLand() async throws {
        let f = try await Fixture()
        let publish = TestGate()
        defer { publish.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforePublish) { await publish.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await publish.waitForArrivals(1), "the settle didn't reach its publish")
        let keeper = f.keeper
        let shutdown = Task { await keeper.forceShutdown() }
        try #require(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the shutdown didn't start draining")
        try #require(f.keeper.isDraining)
        publish.open()

        await #expect(throws: LandInputRejection.landClosed) {
            try await freeze.value
        }
        #expect(await f.adapter.debugFreezeState.settled == nil, "the settle of a closed land was published")
        await f.adapter.installHolds(nil)
        await shutdown.value
    }

    @Test("An auto-resume between the settle's turn and its publish still delivers the events the freeze kept, on a land without periodic sync (#730)")
    func autoResumeBeforePublishDeliversKeptEvents() async throws {
        // MessagePack messages: an event waits in the queue for the next merged frame.
        let f = try await Fixture(encodingConfig: TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack))
        #expect(f.keeper.hasPeriodicSync == false)
        // The auto-resume fires at once and waits at its hold; the settle waits at its publish.
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        let publish = TestGate(), fired = TestGate()
        defer { publish.open(); fired.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforePublish) { await publish.arrive() }
            .on(.debugFreezeAutoResumeFired) { await fired.arrive() }
            .hook)

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await publish.waitForArrivals(1), "the settle didn't reach its publish")
        #expect(await fired.waitForArrivals(1), "the auto-resume didn't fire")
        // Queued while frozen: nothing sends it before the resume.
        await f.adapter.sendEvent(AnyServerEvent(DebugFreezeNoticeEvent(note: "kept-notice")), to: .all)
        #expect(frames(await f.aliceFrames(), contain: "kept-notice") == false, "the event left while frozen")

        // The release runs before the publish, which then finds its ticket ended.
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        fired.open()
        await timer.value
        #expect(await f.adapter.isDebugFrozen() == false, "the auto-resume released the freeze")
        // The release awaited the resume's sync; the writer then sends what it queued.
        let writer = await f.adapter.outboundWriter
        #expect(await withinHangBound { await writer.waitForIdle() }, "outbound writer did not drain")
        #expect(frames(await f.aliceFrames(), contain: "kept-notice"), "the resume left the kept event unsent")

        publish.open()
        await #expect(throws: DebugFreezeError.released) {
            try await freeze.value
        }
        await f.adapter.installHolds(nil)
    }

    @Test("Freezing an empty land keeps its dirty flags for the next real sync")
    func emptyLandKeepsDirtyFlags() async throws {
        let f = try await Fixture()
        for member in [f.alice, f.bob] {
            await f.adapter.onDisconnect(sessionID: member.session, clientID: member.client)
        }
        try await f.update(headline: "dirty-while-empty", score: 4)
        #expect(await f.keeper.currentState().getDirtyFields().contains("headline"))

        let freeze = try await f.adapter.debugFreeze()
        #expect(await f.keeper.currentState().getDirtyFields().contains("headline"), "settle cleared dirty flags without a diff")
        #expect(try await f.adapter.debugProjection(playerID: nil).state["headline"] == .string("dirty-while-empty"))
        _ = await f.adapter.debugResume(freezeToken: freeze.freezeToken)
    }

    // MARK: The settle turn (#546 L2d-1)

    @Test("While a settle is held before its keeper turn, an ordinary sync phase still defers to the resume and plans nothing")
    func ordinaryPhaseKeepsTheFrozenDefer() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()
        await f.transport.clear()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its keeper turn")
        // The settle's context rides only in its own phase call: the ordinary phase keeps the
        // frozen defer, so it skips, leaves its sync to the resume and plans nothing.
        let result = await f.keeper.syncTurnNow(via: f.adapter, reason: .syncNow)
        #expect(result == .skipped)
        #expect(await f.adapter.debugFreezeState.deferredSyncNow, "the skipped phase left its sync to the resume")
        #expect(await f.isStillDirty(), "the ordinary phase planned nothing")
        #expect(patchCount(await f.aliceFrames()) == 0, "nothing was sent while the settle was held")
        settle.open()

        let response = try await freeze.value
        #expect(await !f.isStillDirty(), "the settle committed")
        #expect(patchCount(await f.aliceFrames()) > 0, "the settle sent its frames")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: response.freezeToken)
    }

    @Test("A released and refrozen freeze, the old settle held before its keeper turn: it is refused and publishes nothing over the new one's result")
    func oldSettleWritesNothingAfterRefreeze() async throws {
        let f = try await Fixture()
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        let firstSettle = TestGate(), fired = TestGate()
        defer { firstSettle.open(); fired.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit, arrival: 1) { await firstSettle.arrive() }
            .on(.debugFreezeAutoResumeFired) { await fired.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await firstSettle.waitForArrivals(1), "the first settle didn't reach its keeper turn")
        #expect(await fired.waitForArrivals(1), "the auto-resume didn't fire")
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        fired.open()
        await timer.value

        // The second freeze settles while the first is still held.
        try await f.update(headline: "second-freeze", score: 9)
        let second = try await f.adapter.debugFreeze()
        let published = try #require(await f.adapter.debugFreezeState.settled)
        #expect((published.state as? DebugFreezeAdapterState)?.headline == "second-freeze")

        firstSettle.open()
        await #expect(throws: DebugFreezeError.released) {
            try await first.value
        }
        let after = try #require(await f.adapter.debugFreezeState.settled, "the old settle cleared the new result")
        #expect((after.state as? DebugFreezeAdapterState)?.headline == "second-freeze", "the old settle wrote over the new result")
        #expect(try await f.adapter.debugProjection(playerID: nil).state["headline"] == .string("second-freeze"))
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: second.freezeToken)
    }

    @Test("A released and refrozen freeze, the old settle held before its publish: it committed, and its publish ticket keeps it off the new one's result")
    func oldSettleHeldAtPublishWritesNothingAfterRefreeze() async throws {
        let f = try await Fixture()
        await f.adapter.setDebugFreezeAutoResumeTimeout(.zero)
        let firstPublish = TestGate(), fired = TestGate()
        defer { firstPublish.open(); fired.open() }
        // The auto-resume is held where it fired, so the release lands only after the first
        // settle's keeper turn committed and the settle waits at its publish.
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforePublish, arrival: 1) { await firstPublish.arrive() }
            .on(.debugFreezeAutoResumeFired) { await fired.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await firstPublish.waitForArrivals(1), "the first settle didn't reach its publish")
        #expect(await !f.isStillDirty(), "the first settle's keeper turn committed")
        #expect(await fired.waitForArrivals(1), "the auto-resume didn't fire")
        let timer = try #require(await f.adapter.debugFreezeState.autoResumeTask)
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        fired.open()
        await timer.value
        #expect(await f.adapter.isDebugFrozen() == false, "the auto-resume released the first freeze")

        // The second freeze settles while the first waits at its publish.
        try await f.update(headline: "second-freeze", score: 9)
        let second = try await f.adapter.debugFreeze()
        let published = try #require(await f.adapter.debugFreezeState.settled)
        #expect((published.state as? DebugFreezeAdapterState)?.headline == "second-freeze")

        // Only the publish's ticket check keeps the first settle's copy out.
        firstPublish.open()
        await #expect(throws: DebugFreezeError.released) {
            try await first.value
        }
        let after = try #require(await f.adapter.debugFreezeState.settled, "the old settle cleared the new result")
        #expect((after.state as? DebugFreezeAdapterState)?.headline == "second-freeze", "the old settle wrote over the new result")
        #expect(try await f.adapter.debugProjection(playerID: nil).state["headline"] == .string("second-freeze"))
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: second.freezeToken)
    }

    @Test("A settle whose transport output closed before its keeper turn throws the closing failure and plans nothing")
    func closedOutputSurfacesItsCause() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its keeper turn")
        // Only the adapter's gate closes (as a standalone firstSync's failure does before the
        // keeper applies it): the keeper hasn't failed, so only the settle phase can refuse.
        f.adapter.outputGate.close(LandFailure(
            kind: .syncEncode, detail: "closed by the test", position: LandFailurePosition(stage: .syncPhase)
        ))
        settle.open()

        await expectLandFailure(.syncEncode) { try await freeze.value }
        #expect(await f.isStillDirty(), "the refused settle planned nothing")
        await f.adapter.installHolds(nil)
    }

    @Test("A settle through a transport the keeper no longer has attached is refused as released and plans nothing")
    func detachedTransportIsRefused() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its keeper turn")
        await f.keeper.setTransport(nil)
        settle.open()

        await #expect(throws: DebugFreezeError.released) {
            try await freeze.value
        }
        #expect(await f.isStillDirty(), "the refused settle planned nothing")
        await f.adapter.installHolds(nil)
    }

    /// A keeper never attached syncs through the first adapter that asks (`bindSyncRequester`;
    /// here the fixture's `syncNow()` bound it); its settle takes the same rule as the requested
    /// turns, so it settles instead of being refused for having no attached transport (#546 L2d).
    /// The settle's own binding, and that a refused settle binds nothing: SettleFenceBindingTests.
    @Test("A keeper never attached settles through the adapter it syncs with")
    func neverAttachedKeeperSettles() async throws {
        let f = try await Fixture(attach: false)
        #expect(await f.keeper.transportForTesting == nil, "the fixture never attached")
        try await f.makeDirty()

        let freeze = try await f.adapter.debugFreeze()
        #expect(await !f.isStillDirty(), "the settle committed")
        #expect((try #require(await f.adapter.debugFreezeState.settled).state as? DebugFreezeAdapterState)?.headline == "unsettled")
        _ = await f.adapter.debugResume(freezeToken: freeze.freezeToken)
    }

    @Test("The fence checks a failed land before the freeze generation: a failed and released land names its failure")
    func fenceChecksClosedBeforeReleased() async throws {
        let f = try await Fixture()
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its keeper turn")
        await f.keeper.debugResume(generation: await f.adapter.debugFreezeState.generation)
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        settle.open()

        await expectLandFailure(.syncEncode) { try await freeze.value }
        #expect(await f.isStillDirty(), "the turn's fence planned nothing")
        await f.adapter.installHolds(nil)
    }

    @Test("The fence checks the deadline before the freeze generation: an expired and released settle times out")
    func fenceChecksDeadlineBeforeReleased() async throws {
        let f = try await Fixture()
        // Nothing is in flight and the writer is idle, so the drain and the writer wait pass at
        // once; the turn's fence then finds the zero deadline passed.
        await f.adapter.setDebugFreezeSettleDeadline(.zero)
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its keeper turn")
        await f.keeper.debugResume(generation: await f.adapter.debugFreezeState.generation)
        settle.open()

        await #expect(throws: DebugFreezeError.settleTimedOut) {
            try await freeze.value
        }
        #expect(await f.isStillDirty(), "the turn's fence planned nothing")
        await f.adapter.installHolds(nil)
    }
}

/// Expects `body` to throw a `LandFailure` of `kind`.
private func expectLandFailure(
    _ kind: LandFailure.Kind,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () async throws -> some Any
) async {
    do {
        _ = try await body()
        Issue.record("expected a land failure of kind \(kind)", sourceLocation: sourceLocation)
    } catch let failure as LandFailure {
        #expect(failure.kind == kind, sourceLocation: sourceLocation)
    } catch {
        Issue.record("expected a land failure of kind \(kind), got \(error)", sourceLocation: sourceLocation)
    }
}

@Test func probe1565M1() async throws {
    let fixture = try await Fixture()
    defer { withExtendedLifetime(fixture) {} }
    let k = fixture.keeper
    let gate = TestGate()
    defer { gate.open() }
    let old = Task {
        await gate.arrive()
        return await k.debugDrain(generation: 1, timeout: freezeWithoutDeadline)
    }
    try #require(await gate.waitForArrivals(1))
    old.cancel()
    let newer = await k.debugDrain(generation: 2, timeout: freezeWithoutDeadline)
    print("M1 newer", newer, await k.probe1565Active() as Any, await k.isDebugFrozen())
    gate.open()
    print("M1 stale", await old.value, await k.probe1565Active() as Any, await k.isDebugFrozen())
    #expect(await k.probe1565Active() == 2)
    await k.debugResume(generation: 1)
    print("M1 resume1", await k.probe1565Active() as Any, await k.isDebugFrozen())
    #expect(await k.probe1565Active() == 2)
    #expect(await k.isDebugFrozen())
    await k.debugResume(generation: 2)
}

@Test func probe1565M2() async throws {
    let f = try await Fixture()
    let a = f.adapter
    let token = try await a.debugFreeze().freezeToken
    let before = TestGate(), after = TestGate(), returned = TestGate()
    returned.open()
    defer { before.open(); after.open() }
    await a.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
        .on(.probe1565BeforeKeeperResume) { await before.arrive() }
        .on(.resumeAfterSync) { await after.arrive() }.hook)
    let call = Task {
        let result = await a.debugResume(freezeToken: token)
        await returned.arrive()
        return result
    }
    try #require(await before.waitForArrivals(1))
    #expect(await a.isDebugFrozen() == false)
    #expect(await f.keeper.isDebugFrozen())
    #expect(returned.arrivalCount == 1, "Hypothesis: adapter release already returned")
    before.open()
    try #require(await after.waitForArrivals(1))
    #expect(await f.keeper.isDebugFrozen() == false)
    #expect(returned.arrivalCount == 0)
    after.open()
    #expect(await call.value.resumed)
    #expect(returned.arrivalCount == 1)
    await a.installHolds(nil)
}

@Test func probe1565M3() async throws {
    let f = try await Fixture()
    let a = f.adapter
    for path in ["settle", "ordinary", "repair", "lag"] {
        await a.probe1565Reset()
        switch path {
        case "settle": _ = try await a.debugFreeze()
        case "ordinary": await a.syncNow()
        case "repair": await a.beginBackgroundSyncForTesting()
        default: await a.probe1565Lag()
        }
        await a.waitForBackgroundIdleForTesting()
        let reads = await a.probe1565Reads
        print("M3", path, reads)
        try #require(!reads.isEmpty)
        for flags in reads {
            #expect(flags[0] || flags[1], "Query refusal hypothesis for \(path)")
        }
    }
    let token = await a.debugFreezeState.token
    _ = await a.debugResume(freezeToken: token)
}

@Test func probe1565M4() async throws {
    let f = try await Fixture(encodingConfig: TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack))
    let a = f.adapter
    let publish = TestGate()
    defer { publish.open() }
    await a.installHolds(HoldRegistry.at(.settleBeforePublish) { await publish.arrive() })
    let freeze = Task { try await a.debugFreeze() }
    try #require(await publish.waitForArrivals(1))
    await a.sendEvent(AnyServerEvent(DebugFreezeNoticeEvent(note: "probe1565")), to: .all)
    publish.open()
    let token = try await freeze.value.freezeToken
    #expect(await a.debugFreezeState.deferredSyncNow)
    #expect(await a.pendingEventCounts().broadcast == 1)
    _ = try await a.debugFreeze()
    await a.syncNow()
    await a.beginBackgroundSyncForTesting()
    await a.probe1565Lag()
    await a.waitForBackgroundIdleForTesting()
    _ = await a.debugResume(freezeToken: token)
    #expect(await a.pendingEventCounts().broadcast == 1)
    let release = TestGate()
    defer { release.open() }
    await a.installHolds(HoldRegistry.at(.probe1565BeforeKeeperResume) { await release.arrive() })
    let resume = Task { await a.debugResume(freezeToken: token) }
    try #require(await release.waitForArrivals(1))
    #expect(await a.pendingEventCounts().broadcast == 1)
    release.open()
    #expect(await resume.value.resumed)
    await a.waitForOutboundIdleForTesting()
    #expect(await a.pendingEventCounts().broadcast == 0)
    #expect(frames(await f.aliceFrames(), contain: "probe1565"))
    await a.installHolds(nil)
}
