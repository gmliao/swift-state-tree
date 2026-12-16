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

/// The auto-resume timeout of the rows that fire it with a held clock (#1312 M4).
private let autoResumeStepSeconds: Double = 5
private let autoResumeStep: Duration = .seconds(5)

private struct Fixture {
    /// The adapter core's clock, when the fixture holds it (`heldClock`).
    let clock: HeldTurnClock?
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
    /// `heldClock`: the adapter's core runs on a `HeldTurnClock` (`clock`), so the auto-resume
    /// fires when the test advances it (#1312 M4).
    init(attach: Bool = true, heldClock: Bool = false, encodingConfig: TransportEncodingConfig? = nil) async throws {
        let clock: HeldTurnClock? = heldClock ? HeldTurnClock() : nil
        self.clock = clock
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
                adapterOptions: AdapterTestOptions(encodingConfig: encodingConfig, clock: clock ?? SystemTurnClock())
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
        // Only keeper state is needed to exercise an unattached settle.
        for member in [alice, bob] {
            _ = try await keeper.join( // keeper-entry: allow the settle requires an unattached keeper
                session: PlayerSession(playerID: member.player.rawValue, isVerified: true),
                clientID: member.client, sessionID: member.session, services: LandServices()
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
    /// Fires the held span's auto-resume (the clock moves `seconds` on) and returns once its
    /// resume chain ended.
    func fireAutoResume(seconds: Double = autoResumeStepSeconds) async throws {
        let clock = try #require(clock, "fireAutoResume needs Fixture(heldClock: true)")
        let generation = try #require(await adapter.freezeForTesting()?.generation, "no span is held")
        clock.advance(seconds)
        await adapter.waitForFreezeResumeForTesting(generation: generation)
    }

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
@Suite("TransportAdapter debug freeze (#79)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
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
        let f = try await Fixture(heldClock: true)
        let clock = try #require(f.clock)
        // The core's clock decides when each timer fires (#1312 M4): no sleeps, no fire holds.
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let start = clock.now
        _ = try await f.adapter.debugFreeze()
        // Halfway, a second freeze call re-arms the timer: the first deadline is replaced.
        clock.advance(2.5)
        _ = try await f.adapter.debugFreeze()
        // The first deadline passes. The core then sleeps for the second: its wake at the first
        // instant, if any, has been handled.
        clock.advance(2.5)
        #expect(await clock.waitForSleep(until: start + .milliseconds(7500)), "the re-armed timer isn't the one slept for")
        #expect(await f.adapter.isDebugFrozen(), "the replaced timer resumed the freeze")
        try await f.fireAutoResume(seconds: 2.5)
        #expect(await f.adapter.isDebugFrozen() == false, "freeze did not auto-resume")
        #expect(await f.keeper.isDebugFrozen() == false)
    }

    @Test("Auto-resume timeout reads DEBUG_FREEZE_TIMEOUT_SECONDS")
    func autoResumeTimeoutFromEnvironment() {
        #expect(DebugFreezeDefaults.autoResumeTimeout(environment: [:]) == .seconds(30))
        #expect(DebugFreezeDefaults.autoResumeTimeout(environment: [EnvKeys.Debug.freezeTimeoutSeconds: "2.5"]) == .milliseconds(2500))
    }

    @Test("A stale token after auto-resume does not release a newer freeze")
    func staleTokenAfterAutoResume() async throws {
        let f = try await Fixture(heldClock: true)
        // The held clock fires the auto-resume when the test advances it (`fireAutoResume`).
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        await f.adapter.installHolds(holds.hook)
        let clientA = try await f.adapter.debugFreeze()
        try await f.fireAutoResume()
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
        let f = try await Fixture(heldClock: true)
        // The held clock fires the auto-resume while the settle is held between its writer wait
        // and its keeper job, so the release lands there (#546 L2b).
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let settle = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit) { await settle.arrive() }
        await f.adapter.installHolds(holds.hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        try await f.fireAutoResume()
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
        await f.keeper.debugResume(generation: try #require(await f.adapter.freezeForTesting()?.generation))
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
        let f = try await Fixture(heldClock: true)
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        // One gate per settle, so each job's outcome is checked on its own.
        let firstSettle = TestGate(), secondSettle = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit, arrival: 1) { await firstSettle.arrive() }
            .on(.settleBeforeCommit, arrival: 2) { await secondSettle.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await firstSettle.waitForArrivals(1), "the first settle didn't reach its commit")
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        try await f.fireAutoResume()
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
        #expect(await f.adapter.freezeForTesting()?.settled == nil, "the settle of a failed land was published")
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
        #expect(await f.adapter.freezeForTesting()?.settled == nil, "the settle of a closed land was published")
        await f.adapter.installHolds(nil)
        await shutdown.value
    }

    @Test("An auto-resume between the settle's turn and its publish still delivers the events the freeze kept, on a land without periodic sync (#730)")
    func autoResumeBeforePublishDeliversKeptEvents() async throws {
        // MessagePack messages: an event waits in the queue for the next merged frame.
        let f = try await Fixture(heldClock: true, encodingConfig: TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack))
        #expect(f.keeper.hasPeriodicSync == false)
        // The settle waits at its publish; the held clock fires the auto-resume meanwhile.
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let publish = TestGate()
        defer { publish.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforePublish) { await publish.arrive() }
            .hook)

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        #expect(await publish.waitForArrivals(1), "the settle didn't reach its publish")
        // Queued while frozen: nothing sends it before the resume.
        await f.adapter.sendEvent(AnyServerEvent(DebugFreezeNoticeEvent(note: "kept-notice")), to: .all)
        #expect(frames(await f.aliceFrames(), contain: "kept-notice") == false, "the event left while frozen")

        // The release runs before the publish, which then finds its ticket ended.
        try await f.fireAutoResume()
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
        let result = await f.keeper.syncTurnNow(attachment: f.keeper.attachmentForTesting, reason: .syncNow)
        #expect(result == .skipped)
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the skipped phase left its sync to the resume")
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
        let f = try await Fixture(heldClock: true)
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let firstSettle = TestGate()
        defer { firstSettle.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit, arrival: 1) { await firstSettle.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await firstSettle.waitForArrivals(1), "the first settle didn't reach its keeper turn")
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        try await f.fireAutoResume()

        // The second freeze settles while the first is still held.
        try await f.update(headline: "second-freeze", score: 9)
        let second = try await f.adapter.debugFreeze()
        #expect(try await f.adapter.debugProjection(playerID: nil).state["headline"] == .string("second-freeze"))

        firstSettle.open()
        await #expect(throws: DebugFreezeError.released) {
            try await first.value
        }
        // The release answered `first` on its own: wait for the old worker's result to reach the
        // core and be dropped before reading the newer span (Codex S2 on #1567).
        #expect(await boundedTrue { await adapter.waitForLateFreezeSettlesForTesting(1) },
                "the old settle's worker never returned")
        #expect(await f.adapter.freezeForTesting()?.settled?.tickId == second.tickId, "the old settle cleared or replaced the new result")
        #expect(try await f.adapter.debugProjection(playerID: nil).state["headline"] == .string("second-freeze"))
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: second.freezeToken)
    }

    @Test("A released and refrozen freeze, the old settle held before its publish: it committed, and its publish ticket keeps it off the new one's result")
    func oldSettleHeldAtPublishWritesNothingAfterRefreeze() async throws {
        let f = try await Fixture(heldClock: true)
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let firstPublish = TestGate()
        defer { firstPublish.open() }
        // The held clock fires the auto-resume only after the first settle's keeper turn
        // committed and the settle waits at its publish.
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforePublish, arrival: 1) { await firstPublish.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await firstPublish.waitForArrivals(1), "the first settle didn't reach its publish")
        #expect(await !f.isStillDirty(), "the first settle's keeper turn committed")
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        try await f.fireAutoResume()
        #expect(await f.adapter.isDebugFrozen() == false, "the auto-resume released the first freeze")

        // The second freeze settles while the first waits at its publish.
        try await f.update(headline: "second-freeze", score: 9)
        let second = try await f.adapter.debugFreeze()
        #expect(try await f.adapter.debugProjection(playerID: nil).state["headline"] == .string("second-freeze"))

        // Only the publish's ticket check keeps the first settle's copy out.
        firstPublish.open()
        await #expect(throws: DebugFreezeError.released) {
            try await first.value
        }
        // The release answered `first` on its own: wait for the old worker's result to reach the
        // core and be dropped before reading the newer span (Codex S2 on #1567).
        #expect(await boundedTrue { await adapter.waitForLateFreezeSettlesForTesting(1) },
                "the old settle's worker never returned")
        #expect(await f.adapter.freezeForTesting()?.settled?.tickId == second.tickId, "the old settle cleared or replaced the new result")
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

    /// #1522 R9's settle arm: a keeper never attached refuses sync requests, its settle included
    /// (`.refused(.notCurrent)`, which the adapter answers as a released freeze); nothing settles.
    @Test("#1522 R9: a keeper never attached refuses the adapter's settle")
    func neverAttachedKeeperRefusesTheSettle() async throws {
        let f = try await Fixture(attach: false)
        #expect(await f.keeper.transportForTesting == nil, "the fixture never attached")
        try await f.makeDirty()
        await #expect(throws: DebugFreezeError.released) {
            _ = try await f.adapter.debugFreeze()
        }
        #expect(await f.isStillDirty(), "the refused settle planned nothing")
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
        await f.keeper.debugResume(generation: try #require(await f.adapter.freezeForTesting()?.generation))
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
        await f.keeper.debugResume(generation: try #require(await f.adapter.freezeForTesting()?.generation))
        settle.open()

        await #expect(throws: DebugFreezeError.settleTimedOut) {
            try await freeze.value
        }
        #expect(await f.isStillDirty(), "the turn's fence planned nothing")
        await f.adapter.installHolds(nil)
    }

    @Test("f11 (#1312 M4 §2.9): a cancelled older drain doesn't freeze the keeper over a newer generation, and the older resume doesn't thaw it")
    func olderDrainCantFreezeOverANewerOne() async throws {
        let f = try await Fixture()
        let keeper = f.keeper
        let gate = TestGate()
        defer { gate.open() }
        // g1's settle drain, submitted after g2's (its caller was cancelled first, as a released
        // span's worker is: the drain ignores the cancellation).
        let older = Task {
            await gate.arrive()
            return await keeper.debugDrain(generation: 1, timeout: freezeWithoutDeadline)
        }
        try #require(await gate.waitForArrivals(1), "the older drain never reached its hold")
        older.cancel()
        #expect(await keeper.debugDrain(generation: 2, timeout: freezeWithoutDeadline) == .drained)
        gate.open()
        #expect(await older.value == .released, "the older generation froze over the newer one")
        await keeper.debugResume(generation: 1)
        #expect(await keeper.isDebugFrozen(), "the older resume thawed the newer freeze")
        await keeper.debugResume(generation: 2)
        #expect(await keeper.isDebugFrozen() == false)
    }

    // MARK: f0 (#1312 M4 §2.2, Review's must on #1565): the wait entry re-checks before it parks

    @Test("f0: a caller held between its entries after the settle succeeded is answered at once, not parked")
    func f0SettledBetweenEntries() async throws {
        let f = try await Fixture()
        let between = TestGate()
        defer { between.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeBetweenEntries, arrival: 1) { await between.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await between.waitForArrivals(1), "the caller didn't reach its second entry")
        // A second reference waits for the settle: its return is the success's event.
        let reference = try await f.adapter.debugFreeze()
        #expect(reference.reused)
        between.open()
        // A wait that only parked would miss the success: bounded, so a lost wakeup is red.
        let answered = await withinHangBound { _ = try? await freeze.value }
        #expect(answered, "the second entry parked after the success (a lost wakeup)")
        guard answered else { return }
        let response = try await freeze.value
        #expect(response.reused == false)
        #expect(await f.adapter.freezeForTesting()?.awaiting == 0, "the second entry didn't take its count")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: response.freezeToken)
        _ = await f.adapter.debugResume(freezeToken: reference.freezeToken)
    }

    @Test("f0: a caller held between its entries after the settle failed gets the failure after the chain ends, not released")
    func f0FailedBetweenEntries() async throws {
        let f = try await Fixture()
        let between = TestGate(), settle = TestGate()
        defer { between.open(); settle.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeBetweenEntries) { await between.arrive() }
            .on(.settleBeforeCommit) { await settle.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await between.waitForArrivals(1), "the caller didn't reach its second entry")
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        let generation = try #require(await f.adapter.freezeForTesting()?.generation)
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        settle.open()
        // Returns at the failed span's chain end.
        await f.adapter.waitForFreezeResumeForTesting(generation: generation)
        #expect(await adapter.isDebugFrozen() == false, "the failed settle didn't release the span")
        between.open()

        await expectLandFailure(.syncEncode) { try await freeze.value }
        await f.adapter.installHolds(nil)
    }

    @Test("f0: a caller held between its entries while its span was released and a newer one admitted gets released")
    func f0ReleasedAndRefrozenBetweenEntries() async throws {
        let f = try await Fixture(heldClock: true)
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let between = TestGate(), settle = TestGate()
        defer { between.open(); settle.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeBetweenEntries, arrival: 1) { await between.arrive() }
            .on(.settleBeforeCommit, arrival: 1) { await settle.arrive() }
            .hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await between.waitForArrivals(1), "the caller didn't reach its second entry")
        try #require(await settle.waitForArrivals(1), "the first settle didn't reach its commit")
        try await f.fireAutoResume()
        await f.adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
        let second = try await f.adapter.debugFreeze()

        between.open()
        settle.open()
        await #expect(throws: DebugFreezeError.released) { try await first.value }
        #expect(await f.adapter.isDebugFrozen(), "the first caller's answer touched the newer span")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: second.freezeToken)
    }

    @Test("f0 (a): a failed span's caller held between its entries parks until that span's chain ends, also after a newer span was admitted")
    func f0aFailedCallerWaitsForItsChainAcrossARefreeze() async throws {
        let f = try await Fixture()
        let between = TestGate(), keeperResume = TestGate()
        defer { between.open(); keeperResume.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeBetweenEntries, arrival: 1) { await between.arrive() }
            .on(.freezeKeeperResume, arrival: 1) { await keeperResume.arrive() }
            .hook)
        // The first span's settle times out at once (a zero deadline); the land stays up.
        await f.adapter.setDebugFreezeSettleDeadline(.zero)
        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await between.waitForArrivals(1), "the caller didn't reach its second entry")
        try #require(await keeperResume.waitForArrivals(1), "the failed span's chain didn't reach its keeper resume")
        let failed: UInt64 = 1  // a fresh fixture's first span

        await f.adapter.setDebugFreezeSettleDeadline(freezeWithoutDeadline)
        let second = try await f.adapter.debugFreeze()
        #expect(await f.adapter.freezeForTesting()?.generation == failed + 1)

        between.open()
        #expect(await boundedTrue { await adapter.waitForFreezeParkedForTesting(on: .freezeResumed(failed)) },
                "the caller wasn't parked on its own span's chain")
        keeperResume.open()
        await #expect(throws: DebugFreezeError.settleTimedOut) { try await first.value }
        #expect(await f.adapter.isDebugFrozen(), "the older chain's end touched the newer span")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: second.freezeToken)
    }

    @Test("f0 (b): two overlapping chains: a failed newer span's late caller, arriving after the older chain ended, is answered only at its own chain's end")
    func f0bOverlappingChainsAnswerTheirOwnCallers() async throws {
        let f = try await Fixture()
        let olderResume = TestGate(), newerResume = TestGate(), between = TestGate()
        defer { olderResume.open(); newerResume.open(); between.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeKeeperResume, arrival: 1) { await olderResume.arrive() }
            .on(.freezeKeeperResume, arrival: 2) { await newerResume.arrive() }
            .on(.freezeBetweenEntries, arrival: 2) { await between.arrive() }
            .hook)
        let adapter = f.adapter
        let older = try await f.adapter.debugFreeze()
        let olderGeneration = try #require(await f.adapter.freezeForTesting()?.generation)
        let resume = Task { await adapter.debugResume(freezeToken: older.freezeToken) }
        try #require(await olderResume.waitForArrivals(1), "the older chain didn't reach its keeper resume")

        await f.adapter.setDebugFreezeSettleDeadline(.zero)
        let newer = Task { try await adapter.debugFreeze() }
        try #require(await between.waitForArrivals(1), "the newer caller didn't reach its second entry")
        try #require(await newerResume.waitForArrivals(1), "the newer chain didn't reach its keeper resume")
        let newerGeneration = olderGeneration + 1

        // The older chain ends first; the newer caller's second entry comes late, and still
        // parks: the older chain's end left the newer span's chain running.
        olderResume.open()
        let olderEnded = await withinHangBound { _ = await resume.value }
        #expect(olderEnded, "the older chain's caller wasn't answered at its chain's end")
        guard olderEnded else { return }
        #expect(await resume.value == DebugResumeResponse(freezeCount: 0, resumed: true))
        between.open()
        #expect(await boundedTrue { await adapter.waitForFreezeParkedForTesting(on: .freezeResumed(newerGeneration)) },
                "the newer caller was answered before its own chain ended")

        newerResume.open()
        await #expect(throws: DebugFreezeError.settleTimedOut) { try await newer.value }
        await f.adapter.installHolds(nil)
    }

    // MARK: f0b (#1312 M4 §2.2, Codex M2 on #1565): the last resume returns after the chain's end

    @Test("f0b: a last resume held between its entries while a refreeze admits a newer span parks until its own chain ends")
    func f0bResumeCallerAcrossARefreeze() async throws {
        let f = try await Fixture()
        let between = TestGate(), keeperResume = TestGate()
        defer { between.open(); keeperResume.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.resumeBetweenEntries, arrival: 1) { await between.arrive() }
            .on(.freezeKeeperResume, arrival: 1) { await keeperResume.arrive() }
            .hook)
        let adapter = f.adapter
        let older = try await f.adapter.debugFreeze()
        let olderGeneration = try #require(await f.adapter.freezeForTesting()?.generation)
        let resume = Task { await adapter.debugResume(freezeToken: older.freezeToken) }
        try #require(await between.waitForArrivals(1), "the resume didn't reach its second entry")
        try #require(await keeperResume.waitForArrivals(1), "the chain didn't reach its keeper resume")

        let newer = try await f.adapter.debugFreeze()
        between.open()
        #expect(await boundedTrue { await adapter.waitForFreezeParkedForTesting(on: .freezeResumed(olderGeneration)) },
                "the resume's second entry didn't park on its own chain")

        // The chain's keeper resume finds the newer span live: the chain ends there.
        keeperResume.open()
        #expect(await resume.value == DebugResumeResponse(freezeCount: 0, resumed: true))
        #expect(await f.adapter.isDebugFrozen(), "the older chain released the newer span")
        #expect(await f.keeper.isDebugFrozen(), "the older keeper resume thawed the newer freeze (§2.9)")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: newer.freezeToken)
        #expect(await f.keeper.isDebugFrozen() == false)
    }

    @Test("f0b: a resume whose deferred sync fails returns at its chain's end")
    func f0bResumeChainEndsOnAFailedSync() async throws {
        let f = try await Fixture()
        let token = try await f.adapter.debugFreeze().freezeToken
        // Frozen: a requested sync is deferred to the resume, whose plan then fails once. (An
        // action would wait for the resume: the keeper holds inputs while frozen.)
        await f.adapter.syncNow()
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the sync wasn't deferred")
        let fired = EventLog()
        await f.adapter.setSyncPlanFaultForTesting {
            guard !fired.events.contains("fault") else { return }
            fired.append("fault")
            throw DebugFreezePlanFault()
        }
        let adapter = f.adapter
        let resume = Task { await adapter.debugResume(freezeToken: token) }
        let returned = await withinHangBound { _ = await resume.value }
        #expect(returned, "the chain didn't end on the failed sync")
        guard returned else { return }
        #expect(fired.events.contains("fault"), "the resume's sync didn't plan")
        #expect(await resume.value == DebugResumeResponse(freezeCount: 0, resumed: true))
        #expect(await f.keeper.isDebugFrozen() == false)
        await f.adapter.setSyncPlanFaultForTesting(nil)
    }

    @Test("f0b: a resume with a join that became ready while frozen returns once the join flipped")
    func f0bResumeChainEndsAfterTheJoinFlipped() async throws {
        let f = try await Fixture()
        let token = try await f.adapter.debugFreeze().freezeToken
        let carol = (session: SessionID("s-carol"), client: ClientID("c-carol"), player: PlayerID("carol"))
        await f.adapter.onConnect(sessionID: carol.session, clientID: carol.client)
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
        #expect(await f.adapter.isJoining(carol.session), "flipped while frozen")

        #expect(await f.adapter.debugResume(freezeToken: token) == DebugResumeResponse(freezeCount: 0, resumed: true))
        // Read right after the return, before the join's own task is awaited.
        #expect(await !f.adapter.isJoining(carol.session), "debugResume returned before the join flipped")
        try await join.value
        await f.adapter.installHolds(nil)
    }

    @Test("f0b: a resume whose deferred sync meets back-pressure returns at its chain's end, without the join turn")
    func f0bResumeChainEndsOnBackPressure() async throws {
        let f = try await Fixture()
        let token = try await f.adapter.debugFreeze().freezeToken
        // Frozen: a requested sync is deferred to the resume.
        await f.adapter.syncNow()
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the sync wasn't deferred")
        // A join that becomes ready while frozen: the chain's third request would flip it.
        let carol = (session: SessionID("s-carol"), client: ClientID("c-carol"), player: PlayerID("carol"))
        await f.adapter.onConnect(sessionID: carol.session, clientID: carol.client)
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
        #expect(await f.adapter.isJoining(carol.session), "flipped while frozen")
        // Carol's join sync request is an owed call after her answer (#1588): the baselines are
        // read after it, so the resume's chain is the only thing they count.
        try #require(await withinHangBound { await f.adapter.waitForJoinAnswerOwedIdleForTesting() }, "carol's owed calls never ended")

        // The resume's sync meets back-pressure: the writer-drain retry owns the rest.
        await f.adapter.setWriterBackPressureOverrideForTesting { true }
        let backlogBefore = await f.adapter.syncSkipCounts().outboundBacklog
        let joinTurnsBefore = await f.keeper.joinSyncRequestTurnsForTesting
        let resume = Task { await adapter.debugResume(freezeToken: token) }
        let returned = await withinHangBound { _ = await resume.value }
        #expect(returned, "the chain didn't end on back-pressure")
        guard returned else { await f.adapter.setWriterBackPressureOverrideForTesting(nil); return }
        #expect(await resume.value == DebugResumeResponse(freezeCount: 0, resumed: true))
        #expect(await f.keeper.isDebugFrozen() == false)
        #expect(await f.adapter.syncSkipCounts().outboundBacklog == backlogBefore + 1, "the resume's sync didn't meet back-pressure")
        #expect(await f.keeper.joinSyncRequestTurnsForTesting == joinTurnsBefore, "the chain went on to the join turn after back-pressure")
        #expect(await f.adapter.isJoining(carol.session), "carol flipped though the resume's sync deferred")

        // Without the back-pressure, the next phase flips carol.
        await f.adapter.setWriterBackPressureOverrideForTesting(nil)
        await f.adapter.syncNow()
        #expect(await withinHangBound { _ = try? await join.value }, "carol's join never ended")
        #expect(await !f.adapter.isJoining(carol.session), "carol never flipped")
        await f.adapter.installHolds(nil)
    }

    // MARK: f2–f10 (#1312 M4 §4)

    @Test("f2: a resume while the auto-resume is due but not yet woken releases the span once; the fire never steps")
    func f2ResumeBeatsADueFire() async throws {
        let f = try await Fixture(heldClock: true)
        let clock = try #require(f.clock)
        let resumes = TestGate()
        resumes.open()
        let holds = HoldRegistry<TransportAdapterHoldPoint>().on(.freezeKeeperResume) { await resumes.arrive() }
        await f.adapter.installHolds(holds.hook)
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let start = clock.now
        let first = try await f.adapter.debugFreeze()
        #expect(await clock.waitForSleep(until: start + autoResumeStep), "the auto-resume wasn't armed")
        // Due, but the sleeper isn't woken: the fire is on its way when the resume releases.
        clock.move(to: start + autoResumeStep)
        #expect(await f.adapter.debugResume(freezeToken: first.freezeToken) == DebugResumeResponse(freezeCount: 0, resumed: true))
        // A newer span, then the old fire's wake: it steps nothing.
        let second = try await f.adapter.debugFreeze()
        clock.advance(to: start + autoResumeStep)
        let nextArm = clock.now + autoResumeStep
        #expect(await clock.waitForSleep(until: nextArm), "the newer span's timer isn't the one slept for")
        #expect(await f.adapter.isDebugFrozen(), "the old fire released the newer span")
        #expect(holds.arrivalCount(at: .freezeKeeperResume) == 1, "the span was released more than once")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: second.freezeToken)
    }

    @Test("f3: two callers parked on a settle that fails both get the failure once; the span is released and the keeper resumed once")
    func f3FailedSettleAnswersEveryWaiter() async throws {
        let f = try await Fixture()
        let settle = TestGate(), resumes = TestGate()
        defer { settle.open() }
        resumes.open()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit) { await settle.arrive() }
            .on(.freezeKeeperResume) { await resumes.arrive() }
        await f.adapter.installHolds(holds.hook)
        try await f.makeDirty()

        let adapter = f.adapter
        let first = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its commit")
        let second = Task { try await adapter.debugFreeze() }
        let generation = try #require(await f.adapter.freezeForTesting()?.generation)
        #expect(await boundedTrue { await adapter.waitForFreezeParkedForTesting(on: .freezeSettled(generation), count: 2) },
                "both callers didn't park on the settle")
        await f.keeper.submitLandFailure(LandFailure(
            kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase)
        ))
        #expect(await f.keeper.waitForFailureForTesting())
        settle.open()

        await expectLandFailure(.syncEncode) { try await first.value }
        await expectLandFailure(.syncEncode) { try await second.value }
        #expect(await f.adapter.isDebugFrozen() == false)
        #expect(holds.arrivalCount(at: .freezeKeeperResume) == 1, "the failure released the span more than once")
        await f.adapter.installHolds(nil)
    }

    @Test("f5: a refreeze while the release's keeper resume is held carries the deferred sync into the new span")
    func f5RefreezeCarriesTheDeferredSync() async throws {
        let f = try await Fixture()
        let keeperResume = TestGate()
        defer { keeperResume.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeKeeperResume, arrival: 1) { await keeperResume.arrive() }
            .hook)
        let adapter = f.adapter
        let older = try await f.adapter.debugFreeze()
        await f.adapter.syncNow()
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the sync wasn't deferred")
        let resume = Task { await adapter.debugResume(freezeToken: older.freezeToken) }
        try #require(await keeperResume.waitForArrivals(1), "the chain didn't reach its keeper resume")

        let newer = try await f.adapter.debugFreeze()
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == false)
        let resumesBefore = await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0]
        keeperResume.open()
        _ = await resume.value
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the deferred sync wasn't carried into the newer span")
        // The chain ended at its keeper resume: no resume sync was asked of the keeper while
        // the newer span holds it (Codex S1 on #1567).
        #expect(await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0] == resumesBefore,
                "the older chain asked for a resume sync into the newer span")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: newer.freezeToken)
    }

    @Test("f8: the release runs the deferred sync when one was deferred, and none when none was", arguments: [true, false])
    func f8ReleaseRunsTheDeferredSyncOnlyWhenSet(deferred: Bool) async throws {
        let f = try await Fixture()
        let token = try await f.adapter.debugFreeze().freezeToken
        if deferred { await f.adapter.syncNow() }
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == deferred)
        let plans = EventLog()
        await f.adapter.setSyncPlanFaultForTesting { plans.append("plan") }
        #expect(await f.adapter.debugResume(freezeToken: token).resumed)
        #expect(plans.events.isEmpty != deferred, deferred ? "the deferred sync didn't run" : "a sync ran with none deferred")
        await f.adapter.setSyncPlanFaultForTesting(nil)
    }

    @Test("f7: events kept at the release, a held keeper resume and a refreeze: the deferred sync is carried into the new span and delivers them at its release")
    func f7KeptEventsCarryIntoTheRefreeze() async throws {
        // MessagePack messages: an event waits in the queue for the next merged frame.
        let f = try await Fixture(encodingConfig: TransportEncodingConfig(message: .messagepack, stateUpdate: .opcodeMessagePack))
        let keeperResume = TestGate()
        defer { keeperResume.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.freezeKeeperResume, arrival: 1) { await keeperResume.arrive() }
            .hook)
        let adapter = f.adapter
        let older = try await f.adapter.debugFreeze()
        await f.adapter.sendEvent(AnyServerEvent(DebugFreezeNoticeEvent(note: "kept-across-refreeze")), to: .all)
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == false, "nothing deferred a sync: only the kept event asks for one")

        // The release samples the kept event; its chain waits at the keeper resume.
        let resume = Task { await adapter.debugResume(freezeToken: older.freezeToken) }
        try #require(await keeperResume.waitForArrivals(1), "the chain didn't reach its keeper resume")
        let newer = try await f.adapter.debugFreeze()
        keeperResume.open()
        _ = await resume.value
        #expect(await f.adapter.freezeForTesting()?.deferredSyncNow == true, "the kept event's sync wasn't carried into the newer span")

        _ = await f.adapter.debugResume(freezeToken: newer.freezeToken)
        let writer = await f.adapter.outboundWriter
        #expect(await withinHangBound { await writer.waitForIdle() }, "outbound writer did not drain")
        #expect(frames(await f.aliceFrames(), contain: "kept-across-refreeze"), "the newer release left the kept event unsent")
        await f.adapter.installHolds(nil)
    }

    /// With no adapter members the attached settle is empty and the freeze succeeds.
    /// A stale nil attachment would answer released, as in refusedSettleWaitsForTheKeeperResume.
    @Test("f9: a keeper attached after the admission, before the settle's keeper call: the call presents the attachment current at the call")
    func f9AttachBeforeTheSettleCallIsSeen() async throws {
        let f = try await Fixture(attach: false)
        #expect(await f.keeper.transportForTesting == nil, "the fixture never attached")
        let settle = TestGate()
        defer { settle.open() }
        await f.adapter.installHolds(HoldRegistry.at(.settleBeforeCommit) { await settle.arrive() })
        try await f.makeDirty()

        let adapter = f.adapter
        let freeze = Task { try await adapter.debugFreeze() }
        try #require(await settle.waitForArrivals(1), "the settle didn't reach its keeper turn")
        await f.keeper.setTransport(f.adapter)
        #expect(await f.adapter.keeperAttachment != nil)
        settle.open()

        let response = try await freeze.value
        #expect(await f.adapter.freezeForTesting() != nil)
        #expect(await f.isStillDirty(), "an empty settle leaves dirty fields intact")
        await f.adapter.installHolds(nil)
        _ = await f.adapter.debugResume(freezeToken: response.freezeToken)
    }

    @Test("A settle the keeper refuses (detached before its commit) answers its caller released only after the keeper resumed (Codex M1 on #1567)")
    func refusedSettleWaitsForTheKeeperResume() async throws {
        let f = try await Fixture()
        let commit = TestGate(), keeperResume = TestGate()
        defer { commit.open(); keeperResume.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.settleBeforeCommit) { await commit.arrive() }
            .on(.freezeKeeperResume) { await keeperResume.arrive() }
            .hook)
        let adapter = f.adapter
        let caller = Task { try await adapter.debugFreeze() }
        try #require(await commit.waitForArrivals(1), "the settle didn't reach its keeper turn")
        let generation = try #require(await f.adapter.freezeForTesting()?.generation)
        try #require(await boundedTrue { await adapter.waitForFreezeParkedForTesting(on: .freezeSettled(generation)) })
        await f.keeper.setTransport(nil)
        commit.open()
        try #require(await keeperResume.waitForArrivals(1), "the chain didn't reach its keeper resume")
        #expect(await f.keeper.isDebugFrozen())
        #expect(await f.adapter.waiterCountForTesting(.freezeResumed(generation)) == 1,
                "the refused settle answered its caller before the keeper resumed")
        keeperResume.open()
        await #expect(throws: DebugFreezeError.released) { try await caller.value }
        #expect(await f.keeper.isDebugFrozen() == false, "the caller was answered before the keeper resumed")
        await f.adapter.installHolds(nil)
    }

    @Test("f10: a timeout set mid-freeze doesn't re-arm the live timer; the next admission arms with it")
    func f10TimeoutSetMidFreezeArmsTheNextAdmission() async throws {
        let f = try await Fixture(heldClock: true)
        let clock = try #require(f.clock)
        await f.adapter.setDebugFreezeAutoResumeTimeout(autoResumeStep)
        let start = clock.now
        _ = try await f.adapter.debugFreeze()
        #expect(await clock.waitForSleep(until: start + autoResumeStep))
        await f.adapter.setDebugFreezeAutoResumeTimeout(.seconds(100))
        // The live timer keeps its deadline: it fires at the old timeout.
        try await f.fireAutoResume()
        #expect(await f.adapter.isDebugFrozen() == false, "the set re-armed the live timer")
        let again = clock.now
        let next = try await f.adapter.debugFreeze()
        #expect(await clock.waitForSleep(until: again + .seconds(100)), "the next admission didn't arm with the new timeout")
        _ = await f.adapter.debugResume(freezeToken: next.freezeToken)
    }

    @Test("f0b: the last debugResume returns only once the keeper resumed")
    func f0bResumeReturnsAfterTheChain() async throws {
        let f = try await Fixture()
        let keeperResume = TestGate()
        defer { keeperResume.open() }
        await f.adapter.installHolds(HoldRegistry.at(.freezeKeeperResume) { await keeperResume.arrive() })
        let frozen = try await f.adapter.debugFreeze()

        let adapter = f.adapter
        let resume = Task { await adapter.debugResume(freezeToken: frozen.freezeToken) }
        try #require(await keeperResume.waitForArrivals(1), "the chain didn't reach the keeper resume")
        #expect(await f.keeper.isDebugFrozen(), "the keeper resumed before the chain's first request")
        keeperResume.open()
        #expect(await resume.value == DebugResumeResponse(freezeCount: 0, resumed: true))
        #expect(await f.keeper.isDebugFrozen() == false, "debugResume returned before the keeper resumed")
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

/// The fault a failed-sync row's plan throws.
private struct DebugFreezePlanFault: Error {}

/// Runs a test wait that answers a Bool, bounded: true only when it returned within the hang
/// bound and answered true. A refused or expired wait answers false (Codex on #1567).
private func boundedTrue(_ wait: @escaping @Sendable () async -> Bool) async -> Bool {
    let answered = EventLog()
    let finished = await withinHangBound { if await wait() { answered.append("true") } }
    return finished && answered.events.contains("true")
}
