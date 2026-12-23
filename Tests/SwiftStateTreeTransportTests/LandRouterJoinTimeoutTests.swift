// Tests/SwiftStateTreeTransportTests/LandRouterJoinTimeoutTests.swift
//
// The end-to-end join budget (#104, `JOIN_TIMEOUT_MS`). Budgets of a few milliseconds, with
// the join held at the router's, the manager's or the budget timer's hold points, so each
// interleaving is forced rather than timed.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct JoinTimeoutState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [String] = []
}

/// Holds the OnJoin resolver of a session registered here (#1329 item 1).
enum JoinTimeoutResolverHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

@PlainData
struct JoinTimeoutHeldOutput: ResolverOutput {}

struct JoinTimeoutHeldResolver: ContextResolver {
    typealias Output = JoinTimeoutHeldOutput

    static func resolve(ctx: ResolverContext) async throws -> JoinTimeoutHeldOutput {
        if let gate = JoinTimeoutResolverHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        return JoinTimeoutHeldOutput()
    }
}

/// Records each frame sent and the close.
private actor TimeoutConnection: WebSocketConnection {
    let session: SessionID
    private(set) var frames: [Data] = []

    init(session: SessionID) {
        self.session = session
    }

    private(set) var closed = false

    private var joinResponseWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiterID = 0

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        frames.append(data)
        if joinResponses > 0 {
            let waiting = joinResponseWaiters
            joinResponseWaiters = [:]
            for (_, continuation) in waiting { continuation.resume(returning: true) }
        }
    }

    /// Waits for the join's JoinResponse; resumed by `send`, not by polling. `false` after
    /// `testHangBound` (a hang guard), when the frame never comes.
    func waitForJoinResponse() async -> Bool {
        if joinResponses > 0 { return true }
        let id = nextWaiterID
        nextWaiterID += 1
        let hangGuard = Task { [weak self] in
            try? await safeTaskSleep(for: testHangBound)
            await self?.expireWaiter(id)
        }
        defer { hangGuard.cancel() }
        return await withCheckedContinuation { joinResponseWaiters[id] = $0 }
    }

    private func expireWaiter(_ id: Int) {
        joinResponseWaiters.removeValue(forKey: id)?.resume(returning: false)
    }

    /// Close codes, in order: 1000 for a plain `close()`.
    private(set) var closeCodes: [UInt16] = []

    func close() async throws { await noteClose(1000) }
    func close(with close: SessionClose) async throws { await noteClose(close.code) }

    private func noteClose(_ code: UInt16) async {
        closed = true
        closeCodes.append(code)
        await closeSignal.arrive()
    }

    /// Arrives once per close; open, so a close never waits on it (`waitUntilClosed`).
    private let closeSignal: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()

    /// Whether the connection was closed, within the gate's hang bound.
    func waitUntilClosed() async -> Bool {
        await closeSignal.waitForArrivals(1)
    }

    var errors: [ErrorPayload] {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
            .compactMap { if case .error(let payload) = $0.payload { return payload } else { return nil } }
    }

    /// Whether the last frame is an error.
    var lastIsError: Bool {
        guard let last = frames.last, let message = try? JSONDecoder().decode(TransportMessage.self, from: last) else { return false }
        if case .error = message.payload { return true }
        return false
    }

    var joinResponses: Int {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
            .filter { $0.kind == .joinResponse }.count
    }
}

private let short = Duration.milliseconds(20)
private let generous = Duration.seconds(30)

/// A router, its transport, its manager and one land ("one").
private struct TimeoutHarness {
    let transport: WebSocketTransport
    let router: LandRouter<JoinTimeoutState>
    let manager: LandManager<JoinTimeoutState>
    let container: LandContainer<JoinTimeoutState>
    let metrics = JoinTimeoutMetrics()

    var adapter: TransportAdapter { container.transportAdapter }

    /// One settle over this harness's keeper, adapter and transport: both cores, the join
    /// answer's owed calls, the outbound writer and the send drains (#1626 b).
    var fixture: FixtureSettle<JoinTimeoutState> {
        FixtureSettle(FixtureCores(keeper: container.keeper, adapter: adapter, webSocket: transport))
    }

    /// `tick`: a one-hour tick the test steps by hand (`container.keeper.stepTickOnce()`).
    /// `heldResolver`: OnJoin has a resolver that a session registered in `JoinTimeoutResolverHold`
    /// holds until the test opens its gate.
    static func make(budget: Duration, tick: Bool = false, heldResolver: Bool = false) async throws -> TimeoutHarness {
        let definition = Land("join-timeout", using: JoinTimeoutState.self) {
            Rules {
                if heldResolver {
                    OnJoin(resolvers: JoinTimeoutHeldResolver.self) { state, _, ctx in
                        state.players.append(ctx.playerID.rawValue)
                    }
                } else {
                    OnJoin { state, ctx in
                        state.players.append(ctx.playerID.rawValue)
                    }
                }
                OnLeave { state, ctx in
                    state.players.removeAll { $0 == ctx.playerID.rawValue }
                }
            }
            if tick {
                Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            }
        }
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, _ in definition },
            initialStateFactory: { _, _ in JoinTimeoutState() }
        )
        let manager = LandManager<JoinTimeoutState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in JoinTimeoutState() },
            transport: transport
        )
        let router = LandRouter<JoinTimeoutState>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true
        )
        await transport.setDelegate(router)
        await transport.recordMissingSessionDropsBySessionForTesting()
        let landID = LandID(landType: "join-timeout", instanceId: "one")
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: JoinTimeoutState(), metadata: [:])
        // The close checks wait for the adapter's detached closes (`awaitPendingClose`).
        await container.transportAdapter.trackDetachedClosesForTesting()
        let harness = TimeoutHarness(transport: transport, router: router, manager: manager, container: container)
        await router.setJoinTimeoutMetricsForTesting(harness.metrics)
        await router.setJoinTimeoutForTesting(budget)
        return harness
    }

    func connect(_ session: SessionID) async -> TimeoutConnection {
        let connection = TimeoutConnection(session: session)
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        return connection
    }

    /// Sends a join from a Task of its own; the task ends when the router's handler returns.
    func startJoin(_ session: SessionID, instance: String = "one", player: String) throws -> Task<Void, Never> {
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-\(player)", landType: "join-timeout", landInstanceId: instance,
            playerID: player, deviceID: nil, metadata: nil
        ))
        let router = self.router
        return Task { await router.onMessage(frame, from: session) }
    }

    var players: [String] {
        get async { await container.keeper.currentState().players }
    }

    /// The session was timed out: one JOIN_DENIED with `message`, then the close.
    func expectTimedOut(_ connection: TimeoutConnection, _ phase: JoinTimeoutPhase) async {
        #expect(await connection.waitUntilClosed(), "the session is closed")
        // Nothing was dropped on the way: the error went out before the close.
        let frameCount = await connection.frames.count
        #expect(await transport.framesDroppedAfterSendFailure == 0, "frames: \(frameCount)")
        #expect(await transport.framesDroppedAfterCloseMarker == 0, "frames: \(frameCount)")
        // This session's own drops: the transport-wide count includes frames for sessions a test
        // ends on purpose while their join or a sync is still on its way to them (#259).
        let drops = await transport.missingSessionDropsBySession
        #expect(drops != nil, "the harness records drops per session")
        #expect(drops?[connection.session] == nil, "frames: \(frameCount)")
        #expect(await transport.framesDroppedStaleGeneration == 0, "frames: \(frameCount)")
        let errors = await connection.errors
        let received = await connection.frames.map { String(decoding: $0, as: UTF8.self) }
        #expect(errors.map(\.code) == [ErrorCode.joinDenied.rawValue], "received: \(received)")
        #expect(errors.first?.message == phase.message)
        #expect(errors.first?.message.hasPrefix("Join timed out") == true)
        #expect(metrics.snapshot[phase] == 1)
    }
}

@Suite("LandRouter: the end-to-end join budget (#104)", .timeLimit(.minutes(2)))
struct LandRouterJoinTimeoutTests {
    /// By mail the budget's end is the join's answer, at once: on a land that waits for its tick, on a
    /// frozen one, and with a resolver held (the maintainer, 2026-12-23, #1329). One JOIN_DENIED and the
    /// close; what the land does `later` brings nothing more, and nothing of the join is left.
    private func expectToldAtOnce(
        _ h: TimeoutHarness, _ connection: TimeoutConnection, _ join: Task<Void, Never>, later: () async throws -> Void
    ) async throws {
        #expect(await withinHangBound { await join.value }, "the client wasn't told when its budget ran out")
        await h.expectTimedOut(connection, .admission)
        let told = await connection.frames
        try await later()
        let settled = await h.fixture.settle()
        #expect(settled.isSettled, "\(settled)")
        let after = await connection.frames
        #expect(after == told, "told again later: \(after.map { String(decoding: $0, as: UTF8.self) })")
        let codes = await connection.closeCodes
        #expect(codes == [1000])
        #expect(await h.players.isEmpty, "the voided join inserted its player")
        let adapter = h.container.transportAdapter
        let left = await adapter.sessionsRead { "attempts \($0.joinAttempts.count), joining \($0.joining.count), records \($0.attempts.records.count)" }
        let tables = await adapter.joinHostTablesForTesting()
        #expect(left == "attempts 0, joining 0, records 0" && tables == "", "left behind: \(left); \(tables)")
    }

    /// Holds the budget's timer before its check, and the join at `point`; returns both gates.
    private func holdTimer(_ h: TimeoutHarness, andRouterAt point: LandRouterHoldPoint) async -> (timer: TestGate, join: TestGate) {
        let timer = TestGate(), join = TestGate()
        let registry = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(point, arrival: 1) { await join.arrive() }
        await h.router.installHolds(registry.hook)
        return (timer, join)
    }

    @Test("Out of budget during the land lookup: JOIN_DENIED naming the phase, then the close; the late creation binds nothing")
    func timedOutDuringLandLookup() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        let creation = TestGate(), timer = TestGate()
        defer { creation.open(); timer.open() }
        await h.manager.installHolds(HoldRegistry.at(.creation) { await creation.arrive() })
        await h.router.installHolds(HoldRegistry.at(.joinBudgetExpired) { await timer.arrive() })
        let session = SessionID("s-lookup")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, instance: "new", player: "p1")
        #expect(await creation.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1))
        #expect(!(await connection.closed), "still connected before the timeout")
        let drain = await h.transport.sendQueueDrainTaskForTesting(session)
        #expect(drain != nil, "the transport still holds the session before the timeout")
        #expect(drain?.isCancelled == false, "its drain isn't cancelled")
        timer.open()
        await h.expectTimedOut(connection, .landLookup)
        #expect(await h.router.lookupTimeoutFramesForTesting == 1, "the error was handed to the transport")
        #expect(drain?.isCancelled == true, "the close cancels the drain")

        creation.open()
        await join.value
        #expect(await h.router.getBoundLandID(for: session) == nil)
        #expect(!(await h.router.isJoining(session)))
    }

    @Test("Out of budget before the admission started: JOIN_DENIED naming the phase, then the close; the admission never happens")
    func timedOutWaitingForAdmission() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        let (timer, gate) = await holdTimer(h, andRouterAt: .beforeAdmit)
        defer { timer.open(); gate.open() }
        let session = SessionID("s-admission")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        #expect(await gate.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1))
        timer.open()
        await h.expectTimedOut(connection, .admission)

        gate.open()
        await join.value
        #expect(await h.players == [], "no keeper join")
        #expect(!(await h.adapter.isJoined(sessionID: session)))
        #expect(!(await h.adapter.isJoining(session)))
    }

    @Test("An admission on its way to the membership queue when the budget runs out is refused: no member, no keeper player")
    func admissionOnItsWayIsRefused() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        let timer = TestGate(), entry = TestGate()
        defer { timer.open(); entry.open() }
        await h.router.installHolds(HoldRegistry.at(.joinBudgetExpired) { await timer.arrive() })
        await h.adapter.installHolds(HoldRegistry.at(.admitJoinEntry) { await entry.arrive() })
        let session = SessionID("s-on-its-way")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        #expect(await entry.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1))
        timer.open()
        await h.expectTimedOut(connection, .admission)

        entry.open()
        await join.value
        #expect(await h.adapter.staleJoinAttemptsRefused == 1, "refused before the keeper's join")
        #expect(await h.players == [])
        #expect(!(await h.adapter.isJoined(sessionID: session)))
        #expect(!(await h.adapter.isJoining(session)))
        #expect(await connection.joinResponses == 0)
        #expect(await connection.lastIsError)
    }

    @Test("A timed-out admission still on its way is refused after its session left the ended set: the player's live session stays (#242)")
    func timedOutAdmissionRefusedAfterEviction() async throws {
        let h = try await TimeoutHarness.make(budget: generous)
        // One entry: the next session to end evicts the timed-out one, as 4096 would.
        await h.adapter.setEndedSessionCapacityForTesting(1)

        // 1. P is connected and joined as A.
        let a = SessionID("s-live"), r = SessionID("s-retry"), b = SessionID("s-other")
        let live = await h.connect(a)
        await (try h.startJoin(a, player: "p1")).value
        #expect(await live.waitForJoinResponse())
        #expect(await h.adapter.isJoined(sessionID: a))

        // P reconnects as R; R's admission is held on its way to the membership queue.
        // R's disconnect (its timeout's close) is held before the router marks the attempt, so
        // only the timeout's own mark, in the adapter, can refuse the admission.
        let timer = TestGate(), entry = TestGate(), disconnect = TestGate()
        defer { timer.open(); entry.open(); disconnect.open() }
        let routerHolds = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired) { await timer.arrive() }
            .on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }
        await h.router.installHolds(routerHolds.hook)
        await h.adapter.installHolds(HoldRegistry.at(.admitJoinEntry) { await entry.arrive() })
        await h.router.setJoinTimeoutForTesting(short)
        let retry = await h.connect(r)
        let join = try h.startJoin(r, player: "p1")
        #expect(await entry.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1))

        // 2. R runs out of budget: ended, and its error sent. Its close reaches the router, and
        // waits there until after step 4.
        timer.open()
        #expect(await disconnect.waitForArrivals(1))
        #expect(await retry.errors.map(\.message) == [JoinTimeoutPhase.admission.message])
        #expect(await h.adapter.isEnded(r))

        // 3. Another session of the land ends, which evicts R from the ended set.
        await h.router.setJoinTimeoutForTesting(generous)
        await h.adapter.installHolds(nil)
        let other = await h.connect(b)
        await (try h.startJoin(b, player: "p2")).value
        #expect(await other.waitForJoinResponse())
        #expect(await h.adapter.isJoined(sessionID: b))
        await h.transport.handleDisconnection(sessionID: b)
        // The router's forward reaches the adapter, whose disconnect awaits the keeper's leave.
        await h.router.waitForDisconnectForwardsForTesting()
        #expect(await h.players == ["p1"])
        #expect(!(await h.adapter.isEnded(r)), "R was evicted")

        // 4. R's admission reaches the queue: refused, so A isn't kicked.
        entry.open()
        await join.value
        #expect(await h.adapter.staleJoinAttemptsRefused == 1, "refused before the keeper's join")
        // 5. P keeps its live session.
        #expect(await h.adapter.isJoined(sessionID: a))
        await h.transport.awaitPendingClose(for: a, adapter: h.adapter) { _ = await live.waitUntilClosed() }
        #expect(!(await live.closed), "the live session isn't kicked")
        #expect(await h.players == ["p1"])
        #expect(!(await h.adapter.isJoined(sessionID: r)))

        // R's close completes.
        disconnect.open()
        await h.expectTimedOut(retry, .admission)
    }

    @Test("A frame for another session ended mid-join doesn't count against the timed-out session (#259)")
    func otherSessionsDropsDontCount() async throws {
        let h = try await TimeoutHarness.make(budget: generous)
        // One entry: the next session to end evicts the timed-out one, as 4096 would.
        await h.adapter.setEndedSessionCapacityForTesting(1)

        // 1. P is connected and joined as A.
        let a = SessionID("s-live"), r = SessionID("s-retry"), b = SessionID("s-other")
        let live = await h.connect(a)
        await (try h.startJoin(a, player: "p1")).value
        #expect(await live.waitForJoinResponse())
        #expect(await h.adapter.isJoined(sessionID: a))

        // P reconnects as R; R's admission is held on its way to the membership queue.
        // R's disconnect (its timeout's close) is held before the router marks the attempt, so
        // only the timeout's own mark, in the adapter, can refuse the admission.
        let timer = TestGate(), entry = TestGate(), disconnect = TestGate()
        defer { timer.open(); entry.open(); disconnect.open() }
        let routerHolds = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired) { await timer.arrive() }
            .on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }
        await h.router.installHolds(routerHolds.hook)
        await h.adapter.installHolds(HoldRegistry.at(.admitJoinEntry) { await entry.arrive() })
        await h.router.setJoinTimeoutForTesting(short)
        let retry = await h.connect(r)
        let join = try h.startJoin(r, player: "p1")
        #expect(await entry.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1))

        // 2. R runs out of budget: ended, and its error sent. Its close reaches the router, and
        // waits there until after step 4.
        timer.open()
        #expect(await disconnect.waitForArrivals(1))
        #expect(await retry.errors.map(\.message) == [JoinTimeoutPhase.admission.message])
        #expect(await h.adapter.isEnded(r))

        // 3. Another session of the land ends, which evicts R from the ended set.
        await h.router.setJoinTimeoutForTesting(generous)
        // B is admitted (`isJoined`) and held after its keeper join returned; its flip already ran
        // in that commit step (#546 B3-3d 1c-2b). B's disconnect reaches the transport, which drops
        // its queue, and is held at the router: #259's window, in which a frame for B finds no queue.
        let flipGate = TestGate(), bDisconnect = TestGate()
        defer { flipGate.open(); bDisconnect.open() }
        await h.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await flipGate.arrive() })
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.disconnectEntry) { await bDisconnect.arrive() }.hook)
        _ = await h.connect(b)
        let bJoin = try h.startJoin(b, player: "p2")
        #expect(await flipGate.waitForArrivals(1))
        #expect(await h.adapter.isJoined(sessionID: b))
        let bGone = Task { await h.transport.handleDisconnection(sessionID: b) }
        #expect(await bDisconnect.waitForArrivals(1))
        #expect(await h.transport.connectionGeneration(for: b) == nil, "B's queue is gone")
        flipGate.open()
        await bJoin.value
        // B flipped in its commit step (#546 B3-3d 1c-2b), before its disconnect, so its flip's
        // frames reached it; its end, meeting the removed connection, answers the flip's success
        // (round 2 on #1564), so the router sends no denial.
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "B's flip answer didn't run")
        #expect(await h.router.joinsDeniedForTesting == 0, "B's flipped join was denied after its JoinResponse")
        // #259's accounting: a frame for B reaches the transport after it dropped B's queue (B's
        // disconnect still held at the router). It is counted against B, not against the
        // timed-out sessions `expectTimedOut` checks. Sent at the transport: the flip's own
        // frames went out before the disconnect (1c-2b), so nothing of the join's is late.
        await h.transport.send(Data("late-frame-for-b".utf8), to: .session(b))
        #expect((await h.transport.missingSessionDropsBySession?[b] ?? 0) > 0, "B's frame after its queue was gone wasn't counted as B's drop")
        bDisconnect.open()
        await bGone.value
        await h.router.waitForDisconnectForwardsForTesting()
        // B's leave by generation is an owed call of its join's answer: read the state once the
        // fixture (its cores, the owed calls, the writer, the send drains) settles (#1596). R's
        // admission is held at the router, which the fixture doesn't read.
        let settled = await h.fixture.settle()
        try #require(settled.isSettled, "the fixture never settled: \(settled)")
        #expect(await h.players == ["p1"])
        #expect(!(await h.adapter.isEnded(r)), "R was evicted")

        // 4. R's admission reaches the queue: refused, so A isn't kicked.
        entry.open()
        await join.value
        #expect(await h.adapter.staleJoinAttemptsRefused == 1, "refused before the keeper's join")
        // 5. P keeps its live session.
        #expect(await h.adapter.isJoined(sessionID: a))
        await h.transport.awaitPendingClose(for: a, adapter: h.adapter) { _ = await live.waitUntilClosed() }
        #expect(!(await live.closed), "the live session isn't kicked")
        #expect(await h.players == ["p1"])
        #expect(!(await h.adapter.isJoined(sessionID: r)))

        // R's close completes.
        disconnect.open()
        await h.expectTimedOut(retry, .admission)
    }

    @Test("A disconnected join's admission still on its way is refused after its session left the ended set: the player's live session stays (#242)")
    func disconnectedAdmissionRefusedAfterEviction() async throws {
        let h = try await TimeoutHarness.make(budget: generous)
        await h.adapter.setEndedSessionCapacityForTesting(1)

        let a = SessionID("s-live"), r = SessionID("s-retry"), b = SessionID("s-other")
        let live = await h.connect(a)
        await (try h.startJoin(a, player: "p1")).value
        #expect(await live.waitForJoinResponse())
        #expect(await h.adapter.isJoined(sessionID: a))

        // P reconnects as R, whose admission is held on its way; R disconnects.
        let entry = TestGate()
        defer { entry.open() }
        await h.adapter.installHolds(HoldRegistry.at(.admitJoinEntry) { await entry.arrive() })
        _ = await h.connect(r)
        let join = try h.startJoin(r, player: "p1")
        #expect(await entry.waitForArrivals(1))
        await h.transport.handleDisconnection(sessionID: r)
        // The router forwards the disconnect from a Task of its own: wait until the adapter
        // ended R, so B's end below is the later one and evicts it.
        await h.router.waitForDisconnectForwardsForTesting()
        #expect(await h.adapter.isEnded(r))

        // Another session of the land ends, which evicts R from the ended set.
        await h.adapter.installHolds(nil)
        let other = await h.connect(b)
        await (try h.startJoin(b, player: "p2")).value
        #expect(await other.waitForJoinResponse())
        #expect(await h.adapter.isJoined(sessionID: b))
        await h.transport.handleDisconnection(sessionID: b)
        // The router's forward reaches the adapter, whose disconnect awaits the keeper's leave.
        await h.router.waitForDisconnectForwardsForTesting()
        #expect(await h.players == ["p1"])
        #expect(!(await h.adapter.isEnded(r)), "R was evicted")

        entry.open()
        await join.value
        #expect(await h.adapter.staleJoinAttemptsRefused == 1, "refused before the keeper's join")
        #expect(await h.adapter.isJoined(sessionID: a))
        await h.transport.awaitPendingClose(for: a, adapter: h.adapter) { _ = await live.waitUntilClosed() }
        #expect(!(await live.closed), "the live session isn't kicked")
        #expect(await h.players == ["p1"])
    }

    /// A direct start holds the same session lane until the routed budget expires.
    private func holdSessionOwner(_ h: TimeoutHarness, _ session: SessionID) async -> (owner: Task<TransportAdapter.JoinResult?, any Error>, gate: TestGate, queued: LanePlaces) {
        let read = TestGate(), queued = LanePlaces(adapter: h.adapter)
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinStartEntry, arrival: 1) { await read.arrive() }.hook)
        let adapter = h.adapter
        let owner = Task {
            try await adapter.performJoin( // keeper-entry: allow direct owner of the routed session's lane
                playerSession: PlayerSession(playerID: "p-owner"),
                clientID: ClientID("c-owner"), sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        #expect(await read.waitForArrivals(1), "the owner's start never reached its lane")
        return (owner, read, queued)
    }

    /// R1-d's two orders: a router join's start queued behind its session's held owner, ended by its
    /// budget's expiry; the admission's nil reaches the router before (`admissionFirst`) or after
    /// the expiry's resume. One JOIN_DENIED either way, and no member.
    private func queuedStartEndedByExpiry(admissionFirst: Bool) async throws {
        let h = try await TimeoutHarness.make(budget: short)
        let timer = TestGate(), answered = TestGate(), admitted = TestGate(), counted = TestGate()
        let disconnect = TestGate(), leftToExpiry = TestGate()
        counted.open()
        leftToExpiry.open()
        // The expiry's close makes the transport report the session's disconnect: held until the
        // end, so the orders below are the two the case names (the handler sees its attempt).
        let registry = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.joinBudgetTimeoutCounted) { await counted.arrive() }
            .on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }
            .on(.admissionLeftToExpiry) { await leftToExpiry.arrive() }
            .on(.joinBudgetAdmissionAnswered, arrival: 1) { await answered.arrive() }
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
        await h.router.installHolds(registry.hook)
        defer { timer.open(); answered.open(); admitted.open(); disconnect.open() }
        let session = SessionID("s-queued")
        let connection = await h.connect(session)
        let (owner, ownerGate, queued) = await holdSessionOwner(h, session)
        defer { ownerGate.open() }
        let join = try h.startJoin(session, player: "p1")
        #expect(await queued.waitForArrivals(2), "the join's start never queued behind the owner")
        #expect(await timer.waitForArrivals(1))
        timer.open()
        // The expiry ended the queued start, so its admission answers nil while the owner holds.
        // Bounded: a regression that leaves the start queued fails here, not at the limit.
        #expect(await answered.waitForArrivals(1, within: .seconds(10)))
        #expect(await admitted.waitForArrivals(1, within: .seconds(10)), "the ended start's admission didn't answer before the owner's release")
        #expect(await h.adapter.joinStartsEndedByExpiry == 1)
        // The ended start left the queues, so the owner goes now: the handler's undo
        // (`onDisconnect`, when it finds its attempt ended, by the expiry or by the transport's
        // disconnect of the closed session, which no hold orders) queues behind it.
        ownerGate.open()
        if admissionFirst {
            admitted.open()
            await join.value
            answered.open()
            // The expiry's last step: the attempt can end earlier (the handler, the transport's
            // disconnect), so the count is what is waited on.
            #expect(await counted.waitForArrivals(1, within: .seconds(10)), "the expiry never counted the timeout")
        } else {
            answered.open()
            // The expiry's last step: the attempt can end earlier (the handler, the transport's
            // disconnect), so the count is what is waited on.
            #expect(await counted.waitForArrivals(1, within: .seconds(10)), "the expiry never counted the timeout")
            admitted.open()
            await join.value
        }
        // Admission first: the handler left its answer to the expiry; expiry first: it found its
        // attempt ended and undid the admission instead.
        #expect(leftToExpiry.arrivalCount == (admissionFirst ? 1 : 0), "the handler took the wrong branch")
        // The transport's close waits for the disconnect's callback: release it. The attempt has
        // ended (its binding removed), so the router forwards nothing to the adapter.
        disconnect.open()
        await h.expectTimedOut(connection, .admission)
        let ownerOutcome = await owner.result
        let p1Sessions = await h.adapter.membershipSessionIDs(for: PlayerID("p1"))
        let ownerSessions = await h.adapter.membershipSessionIDs(for: PlayerID("p-owner"))
        #expect(p1Sessions.isEmpty, "the ended start's player is a member: \(p1Sessions); the owner \(ownerOutcome), its sessions \(ownerSessions)")
        let players = await h.players
        #expect(players.isEmpty, "the ended start joined: \(players)")
        #expect(await h.adapter.membershipLanesForTesting().allFree)
    }

    @Test("#1295 R1-d: a queued start ended by the expiry, the admission's nil first: one JOIN_DENIED")
    func queuedStartEndedAdmissionFirst() async throws {
        try await queuedStartEndedByExpiry(admissionFirst: true)
    }

    @Test("#1295 R1-d: a queued start ended by the expiry, the expiry's resume first: one JOIN_DENIED")
    func queuedStartEndedExpiryFirst() async throws {
        try await queuedStartEndedByExpiry(admissionFirst: false)
    }

    @Test("An admission done before the budget ran out, which the router hasn't seen yet, is left alone: the join completes")
    func admissionDoneIsLeftAlone() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        await h.adapter.setJoinFlipLimitsForTesting(timeout: generous, budget: nil)
        let timer = TestGate(), gate = TestGate(), left = TestGate()
        defer { timer.open(); gate.open(); left.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.afterAdmit, arrival: 1) { await gate.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await left.arrive() }.hook)
        let session = SessionID("s-done")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        #expect(await gate.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1))
        timer.open()
        // The check's end, not its count (#1399): the count goes up where the check begins, and
        // the attempt stays joining while the adapter answers. The adapter answered "admitted",
        // and the check left the attempt to the handler.
        #expect(await left.waitForArrivals(1), "the budget check never left the attempt to the handler")
        left.open()
        #expect(await h.router.joinBudgetChecksForTesting == 1)
        #expect(await h.router.isJoining(session))

        gate.open()
        await join.value
        #expect(await connection.waitForJoinResponse(), "the join completes")
        #expect(await connection.errors.isEmpty)
        await h.transport.awaitPendingClose(for: session, adapter: h.adapter) { _ = await connection.waitUntilClosed() }
        #expect(!(await connection.closed))
        #expect(await h.players == ["p1"])
        #expect(h.metrics.snapshot.values.allSatisfy { $0 == 0 })
    }

    /// r29f (#546 B3-3d 1c; plan "One lifecycle the budget reads", rev 13, Codex M2): the
    /// budget expires after the admission, before the keeper's outcome is published to the
    /// attempt (the completion held between `outcome()` and its return mark). The expiry
    /// neither cancels nor marks, and the real outcome reaches the router. The lifecycle's
    /// stage at the hold is `admitted` (rev 14): red until the admission advances the stage.
    @Test("r29f: a budget that expires after the admission, before the outcome's publication, leaves the join to its handler", .callsOnly("JoinAttemptEnd's .admitted stage, which only calls advances (S8); by mail: MailedBudgetTests › budgetLeavesAnAdmittedJoin"))
    func expiryAfterAdmissionBeforeOutcome() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        await h.adapter.setJoinFlipLimitsForTesting(timeout: generous, budget: nil)
        let timer = TestGate(), completion = TestGate(), left = TestGate()
        defer { timer.open(); completion.open(); left.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await left.arrive() }.hook)
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcomeBeforeReturn, arrival: 1) { await completion.arrive() }.hook)
        let session = SessionID("s-r29f")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        #expect(await completion.waitForArrivals(1), "the keeper's outcome never arrived")
        let stage = await h.adapter.joinAttemptStage(session)
        #expect(stage == .admitted, "the stage at the hold: \(String(describing: stage))")
        #expect(await timer.waitForArrivals(1))
        timer.open()
        #expect(await left.waitForArrivals(1), "the expiry didn't leave the admitted join to its handler")
        left.open()
        #expect(await !h.adapter.isJoinAttemptEnded(session), "the expiry marked an admitted join ended")

        completion.open()
        #expect(await withinHangBound { await join.value }, "the join never ended")
        #expect(await connection.waitForJoinResponse(), "the real outcome reaches the router")
        #expect(h.container.keeper.testPort.joinTaskCancels == 0, "the expiry cancelled an admitted join")
        #expect(await connection.errors.isEmpty)
        #expect(await h.players == ["p1"])
        #expect(h.metrics.snapshot.values.allSatisfy { $0 == 0 }, "no timeout counted")
    }

    @Test("A budget that runs out after the router's admission does nothing: the join completes")
    func admittedInTimeIsLeftAlone() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        let adapter = h.adapter
        await adapter.setJoinFlipLimitsForTesting(timeout: generous, budget: nil)
        // In-turn: no sync phase commits until released, so the join stays admitted, unflipped.
        await adapter.setJoinFlipHeldForTesting(true)
        let timer = TestGate(), admission = TestGate()
        defer { timer.open(); admission.open() }
        let registry = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.beforeAdmit, arrival: 1) { await admission.arrive() }
        await h.router.installHolds(registry.hook)
        let session = SessionID("s-in-time")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        // The budget ran out (the timer is held before its check) while the join waits to be admitted.
        #expect(await timer.waitForArrivals(1))
        #expect(await admission.waitForArrivals(1))
        admission.open()
        await join.value
        #expect(await h.players == ["p1"], "admitted")

        timer.open()
        // wall-clock: the budget check's count has no event; the check runs in the timer's Task once the hold opens
        #expect(await pollUntil { await h.router.joinBudgetChecksForTesting == 1 })
        #expect(await h.router.getBoundLandID(for: session) == h.container.landID, "still bound")
        await h.transport.awaitPendingClose(for: session, adapter: h.adapter) { _ = await connection.waitUntilClosed() }
        #expect(!(await connection.closed))
        #expect(h.metrics.snapshot.values.allSatisfy { $0 == 0 })

        await adapter.setJoinFlipHeldForTesting(false)
        #expect(await connection.waitForJoinResponse(), "the join completes")
        #expect(await connection.errors.isEmpty)
    }

    @Test(
        "An in-turn join admitted after its budget ran out gets no flip wait: JOIN_DENIED naming the flip"
    )
    func flipWaitsForWhatIsLeft() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        let adapter = h.adapter
        // No sync phase commits, so the join can't flip before its flip waiter times out.
        await adapter.setJoinFlipHeldForTesting(true)
        let timer = TestGate(), admission = TestGate()
        defer { timer.open(); admission.open() }
        let registry = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.beforeAdmit, arrival: 1) { await admission.arrive() }
        await h.router.installHolds(registry.hook)
        let session = SessionID("s-flip")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        #expect(await timer.waitForArrivals(1))
        #expect(await admission.waitForArrivals(1))
        // Admitted with the budget spent: the flip waiter's timeout is zero.
        admission.open()
        await join.value
        await h.expectTimedOut(connection, .flip)
        #expect(await adapter.inTurnJoinFailures[.timeout] == 1)
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// #954 5c: on the join flow a tick land's join commits at the land's next tick, and the
    /// budget is the one bound on that wait. Its expiry voids the keeper's join, which sees the
    /// void at its input turn: the client gets JOIN_DENIED at that tick, not before, and no
    /// player is inserted. By mail the client is told at once (`expectToldAtOnce`).
    /// r29c-2 (#546 B3-3d 1c, rev 12.1): the expiry at `keeperStarted` ends the attempt under
    /// its lock and wakes the keeper; it never cancels the join's task (zero cancel handlers).
    @Test(
        "Tick land: a budget that runs out while the join waits for its tick answers JOIN_DENIED at that tick, not before"
    )
    func budgetExpiryWhileWaitingForTheTick() async throws {
        let h = try await TimeoutHarness.make(budget: short, tick: true)
        let keeper = h.container.keeper
        let timer = TestGate(), left = TestGate()
        defer { timer.open(); left.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await left.arrive() }.hook)
        let session = SessionID("s-tick")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        // The join reached the keeper and waits for its tick; the budget ran out meanwhile.
        // The fixture settles (the writer and the send drains too), so a frame sent before the
        // tick is on the connection when the row reads it empty.
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        let beforeExpiry = await h.fixture.settle()
        #expect(beforeExpiry.isSettled, "\(beforeExpiry)")
        #expect(await timer.waitForArrivals(1))
        timer.open()
        // The check has acted once it left the join to its handler (the count only says it began).
        #expect(await left.waitForArrivals(1))
        if h.container.transportAdapter.membershipChannel == .mail {
            try await expectToldAtOnce(h, connection, join) { await keeper.stepTickOnce() } // keeper-entry: allow the router's land manager built this keeper; the row steps its tick
            return
        }
        let afterExpiry = await h.fixture.settle()
        #expect(afterExpiry.isSettled, "\(afterExpiry)")
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the cancel was answered before the tick")
        #expect(await connection.frames.isEmpty, "the client was answered before the tick")
        #expect(!(await connection.closed))

        // The tick's input turn sees the void: the join is void, and the client is answered.
        await keeper.stepTickOnce()
        #expect(await withinHangBound { await join.value }, "the join never ended")
        await h.expectTimedOut(connection, .admission)
        #expect(await h.players.isEmpty, "the voided join inserted its player")
        #expect(keeper.testPort.joinTaskCancels == 0, "the budget requested a cancel of the join")
    }

    /// #1329, item 1 (its comment of 2026-12-12): a debug freeze stops the ticks, and the budget's expiry
    /// is seen by the keeper only when the land next steps. So while the land stays frozen the
    /// client gets nothing and its session stays open; after the resume, the next tick answers
    /// JOIN_DENIED and closes it. No player is inserted. By mail the client is told at once, while the
    /// land is frozen.
    @Test("Tick land, frozen: the budget voids the join, but the client is answered only after the resume and a tick")
    func frozenLandAnswersAfterTheResume() async throws {
        let h = try await TimeoutHarness.make(budget: short, tick: true)
        let keeper = h.container.keeper
        let timer = TestGate(), admission = TestGate(), left = TestGate()
        defer { timer.open(); admission.open(); left.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.beforeAdmit, arrival: 1) { await admission.arrive() }
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await left.arrive() }.hook)
        #expect(await keeper.debugFreeze(generation: 1, timeout: testHangBound))
        let session = SessionID("s-frozen")
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        // The budget's timer waits at its hold. Opening it before the router has bound the session
        // (the land lookup) or before the adapter's attempt has started takes the budget's
        // "admission hadn't started" branch: JOIN_DENIED at once, with no resume (#614). So the
        // router is let through its bind and into the admission first, and the join is known to
        // wait at the frozen keeper before the timer opens.
        #expect(await admission.waitForArrivals(1))
        admission.open()
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the join never reached the frozen keeper")
        #expect(await keeper.testPort.settle(within: testHangBound) == .frozen)
        #expect(await timer.waitForArrivals(1))
        timer.open()
        // The check has acted once it left the join to its handler (the count only says it began).
        #expect(await left.waitForArrivals(1))
        if h.container.transportAdapter.membershipChannel == .mail {
            try await expectToldAtOnce(h, connection, join) {
                await keeper.debugResume(generation: 1)
                await keeper.stepTickOnce() // keeper-entry: allow the router's land manager built this keeper; the row steps its tick
            }
            return
        }
        // A frozen keeper ends a full settle at once (`.frozen`), so the executors and the
        // adapter's core are settled on their own: a frame sent while frozen is on the connection
        // when the row reads it empty.
        let executors = await h.fixture.settleExecutors()
        #expect(executors.isSettled, "\(executors)")
        #expect(await keeper.testPort.settle(within: testHangBound) == .frozen) // order: settleExecutors above waited for what a frame needs
        #expect(await connection.frames.isEmpty, "the client was answered while the land was frozen")
        #expect(!(await connection.closed), "the session was closed while the land was frozen")
        #expect(await keeper.playerCount() == 0, "the voided join inserted its player")

        // The resume, then the next tick: the keeper sees the cancel, and the client is answered.
        await keeper.debugResume(generation: 1)
        await keeper.stepTickOnce() // keeper-entry: allow the router's land manager built this keeper; the row steps its tick
        await join.value
        await h.expectTimedOut(connection, .admission)
        #expect(await h.players.isEmpty, "the voided join committed after the resume")
    }

    /// #1329, item 1 (its comment of 2026-12-12): the budget runs out while the join's OnJoin resolver is
    /// held. The keeper sees the void only when the join's turn runs after the resolver: while it
    /// is held the client gets nothing; after it returns, JOIN_DENIED and the close. By mail the client is
    /// told at once, while the resolver is held.
    @Test("A held OnJoin resolver: the budget voids the join, but the client is answered only after the resolver returns")
    func heldResolverAnswersAfterItReturns() async throws {
        let h = try await TimeoutHarness.make(budget: short, heldResolver: true)
        let timer = TestGate(), left = TestGate()
        defer { timer.open(); left.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await left.arrive() }.hook)
        let session = JoinTimeoutResolverHold.gates.fresh { SessionID("s-resolver-\($0)") }
        let resolver = JoinTimeoutResolverHold.gates.gate(session)
        defer { resolver.open() }
        let connection = await h.connect(session)

        let join = try h.startJoin(session, player: "p1")
        #expect(await resolver.waitForArrivals(1), "the OnJoin resolver didn't run")
        #expect(await timer.waitForArrivals(1))
        timer.open()
        // The check has acted once it left the join to its handler (the count only says it began).
        #expect(await left.waitForArrivals(1))
        if h.container.transportAdapter.membershipChannel == .mail {
            try await expectToldAtOnce(h, connection, join) { resolver.open() }
            return
        }
        #expect(await connection.frames.isEmpty, "the client was answered while the resolver was held")
        #expect(!(await connection.closed), "the session was closed while the resolver was held")

        // The resolver returns: the join's turn sees the void, and the client is answered.
        resolver.open()
        await join.value
        await h.expectTimedOut(connection, .admission)
        #expect(await h.players.isEmpty, "the voided join committed after the resolver")
    }

    @Test("JOIN_TIMEOUT_MS and the deprecated JOIN_FLIP_TIMEOUT_MS")
    func environment() {
        #expect(JoinTimeoutConfig.parseBudget(environment: [:]) == .milliseconds(12_000))
        #expect(JoinTimeoutConfig.parseBudget(environment: ["JOIN_TIMEOUT_MS": "3000"]) == .milliseconds(3_000))
        #expect(JoinTimeoutConfig.parseBudget(environment: ["JOIN_TIMEOUT_MS": "0"]) == nil)
        #expect(JoinTimeoutConfig.parseBudget(environment: ["JOIN_TIMEOUT_MS": "-5"]) == .milliseconds(12_000))
        #expect(JoinTimeoutConfig.parseBudget(environment: ["JOIN_TIMEOUT_MS": "soon"]) == .milliseconds(12_000))
        #expect(JoinTimeoutConfig.parseDeprecatedFlipTimeout(environment: [:]) == nil)
        #expect(JoinTimeoutConfig.parseDeprecatedFlipTimeout(environment: ["JOIN_FLIP_TIMEOUT_MS": "4000"]) == .milliseconds(4_000))
        #expect(JoinTimeoutConfig.parseDeprecatedFlipTimeout(environment: ["JOIN_FLIP_TIMEOUT_MS": "0"]) == .milliseconds(1))

        let now = ContinuousClock.now
        #expect(JoinTimeoutConfig.flipWait(deadline: now + .seconds(3), now: now, cap: nil) == .seconds(3))
        #expect(JoinTimeoutConfig.flipWait(deadline: now - .seconds(1), now: now, cap: nil) == .zero)
        #expect(JoinTimeoutConfig.flipWait(deadline: now + .seconds(3), now: now, cap: .seconds(1)) == .seconds(1))
        #expect(JoinTimeoutConfig.flipWait(deadline: nil, now: now, cap: .seconds(1)) == .seconds(1))
        #expect(JoinTimeoutConfig.flipWait(deadline: nil, now: now, cap: nil) == nil)
        #expect(JoinTimeoutPhase.landLookup.message == "Join timed out during land lookup")
        #expect(TransportProfilingActor.joinTimeoutsKey(.landLookup) == "joinTimeoutsLandLookup")
    }

    /// #1536 control: with no router override, the router's attempt budget is the task-local
    /// `JoinTimeoutConfig.budgetOverrideForTesting`. A 1 ms value on the join's task times the
    /// join out at its admission; a read that went back to the environment's `budget` (12 s by
    /// default) would leave the held join waiting.
    @Test("The router's join budget reads the task-local override (#1536)")
    func routerReadsTheTaskLocalBudget() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        await h.router.setJoinTimeoutForTesting(nil)
        // The read itself: without the variable the environment's budget is 12 s by default, which
        // a held join would also reach, so the timeout below alone doesn't tell the reads apart.
        let budget = await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.milliseconds(1)) { await h.router.joinBudget }
        #expect(budget == .milliseconds(1), "the router's budget isn't the task-local override: \(String(describing: budget))")
        let (timer, gate) = await holdTimer(h, andRouterAt: .beforeAdmit)
        defer { timer.open(); gate.open() }
        let session = SessionID("s-task-local-router")
        let connection = await h.connect(session)

        let join = try JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.milliseconds(1)) {
            try h.startJoin(session, player: "p1")
        }
        #expect(await gate.waitForArrivals(1))
        #expect(await timer.waitForArrivals(1), "the router armed no budget from the task-local")
        timer.open()
        await h.expectTimedOut(connection, .admission)
        gate.open()
        await join.value
        #expect(await h.players == [], "no keeper join")
    }

    /// #1536 control: with the router's budget off (its override `.zero`), the join comes to the
    /// adapter with no deadline, and the flip wait falls back to the task-local override. A 1 ms
    /// value times the held flip out; a fallback that went back to the environment's `budget`
    /// would leave it waiting.
    @Test("The adapter's flip-wait fallback reads the task-local override (#1536)")
    func adapterFallbackReadsTheTaskLocalBudget() async throws {
        let h = try await TimeoutHarness.make(budget: short)
        await h.router.setJoinTimeoutForTesting(.zero)
        // The read itself, as in the router's control: the fallback deadline is 1 ms from now.
        let now = ContinuousClock.now
        let deadline = JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.milliseconds(1)) {
            TransportAdapter.flipDeadline(joinDeadline: nil, now: now)
        }
        #expect(deadline == now + .milliseconds(1), "the flip-wait fallback isn't the task-local override")
        let adapter = h.adapter
        await adapter.setJoinFlipHeldForTesting(true)
        let session = SessionID("s-task-local-flip")
        let connection = await h.connect(session)

        let join = try JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.milliseconds(1)) {
            try h.startJoin(session, player: "p1")
        }
        await join.value
        #expect(await connection.waitUntilClosed(), "the held flip wasn't timed out by the task-local budget")
        #expect(await adapter.inTurnJoinFailures[.timeout] == 1)
        await adapter.setJoinFlipHeldForTesting(false)
    }
}
