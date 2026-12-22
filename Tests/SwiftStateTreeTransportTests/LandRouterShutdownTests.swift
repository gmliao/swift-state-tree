// Tests/SwiftStateTreeTransportTests/LandRouterShutdownTests.swift
//
// The router's part in a server shutdown (#351): `stopAccepting` fences joins (to existing
// lands too) and new connections, and `closeSessionsForShutdown` closes every session with 1001,
// each joined one after its leave ran. Joins are held at the router's hold points, never timed.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct RouterShutdownState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [String] = []
    @Sync(.broadcast)
    var leaves: [String] = []
}

/// Records each frame and the close code.
private actor RouterShutdownConnection: WebSocketConnection {
    private(set) var frames: [Data] = []
    private(set) var closeCode: UInt16?
    private(set) var closeGrace: Duration?
    private var frameWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        frames.append(data)
        let ready = frameWaiters.filter { $0.count <= frames.count }
        frameWaiters.removeAll { $0.count <= frames.count }
        for waiter in ready { waiter.continuation.resume() }
    }

    /// Returns once `count` frames have been sent to this connection. The transport hands a
    /// frame to the session's send queue and returns; its drain task sends it later, so a
    /// returned join doesn't mean its error frame has arrived here.
    func waitForFrames(_ count: Int) async {
        if frames.count >= count { return }
        await withCheckedContinuation { frameWaiters.append((count, $0)) }
    }
    func close() async throws { closeCode = 1000 }
    func close(with close: SessionClose) async throws { closeCode = close.code; closeGrace = close.closeGrace }

    var errorCodes: [String] {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
            .compactMap { if case .error(let payload) = $0.payload { return payload.code } else { return nil } }
    }
}

/// A connection that reports its close only when `closedGate` opens: a close grace in flight.
private actor GraceConnection: ClosedAwaitingConnection {
    let closedGate: TestGate
    private(set) var closeCode: UInt16?

    init(closedGate: TestGate) { self.closedGate = closedGate }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws { closeCode = 1000 }
    func close(with close: SessionClose) async throws { closeCode = close.code }
    func closed() async { await closedGate.arrive() }
}

/// A router, its transport and one existing land.
private struct RouterShutdownHarness {
    let transport: WebSocketTransport
    let router: LandRouter<RouterShutdownState>
    let manager: LandManager<RouterShutdownState>
    let container: LandContainer<RouterShutdownState>

    var keeper: LandKeeper<RouterShutdownState> { container.keeper }

    static func make() async throws -> RouterShutdownHarness {
        let definition = Land("router-shutdown", using: RouterShutdownState.self) {
            Rules {
                CanJoin { _, session, _ in
                    .allow
                }
                OnJoin { state, ctx in
                    state.players.append(ctx.playerID.rawValue)
                }
                OnLeave { state, ctx in
                    state.players.removeAll { $0 == ctx.playerID.rawValue }
                    state.leaves.append(ctx.playerID.rawValue)
                }
            }
        }
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, _ in definition },
            initialStateFactory: { _, _ in RouterShutdownState() }
        )
        let manager = LandManager<RouterShutdownState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in RouterShutdownState() },
            transport: transport
        )
        let router = LandRouter<RouterShutdownState>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true
        )
        await transport.setDelegate(router)
        let landID = LandID(landType: "router-shutdown", instanceId: "one")
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RouterShutdownState(), metadata: [:])
        return RouterShutdownHarness(transport: transport, router: router, manager: manager, container: container)
    }

    func connect(_ session: SessionID) async -> RouterShutdownConnection {
        let connection = RouterShutdownConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        return connection
    }

    func startJoin(_ session: SessionID, player: String) throws -> Task<Void, Never> {
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-\(player)", landType: "router-shutdown", landInstanceId: "one",
            playerID: player, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        let router = self.router
        return Task { await router.onMessage(frame, from: session) }
    }

    func join(_ player: String) async throws -> RouterShutdownConnection {
        let session = SessionID("s-\(player)")
        let connection = await connect(session)
        // The router's join has returned: the player was admitted, and an in-turn join's flip
        // wait is counted; it ends once the flip has run.
        try await startJoin(session, player: player).value
        let router = self.router
        #expect(await withinHangBound { await router.waitForNoPendingFlipForTesting() }, "\(player)'s flip wait never ended")
        #expect(await keeper.currentState().players.contains(player), "\(player) joined")
        return connection
    }
}

@Suite("LandRouter shutdown (#351)", .timeLimit(.minutes(2)))
struct LandRouterShutdownTests {
    @Test("the sessions step waits for each connection to close: the close grace runs inside it")
    func closeGraceAwaited() async throws {
        let h = try await RouterShutdownHarness.make()
        let closedGate = TestGate()
        let connection = GraceConnection(closedGate: closedGate)
        await h.transport.handleConnection(sessionID: SessionID("s-grace"), connection: connection, authInfo: nil)
        let progress = ShutdownLeaveProgress()
        let router = h.router
        let step = Task { await router.closeSessionsForShutdown(progress: progress) }
        #expect(await closedGate.waitForArrivals(1), "the step awaits the connection's close")
        #expect(await connection.closeCode == 1001)
        #expect(progress.snapshot.sessionsClosed == 0, "the step is still in the close grace")
        closedGate.open()
        await step.value
        #expect(progress.snapshot.sessionsClosed == 1)
    }

    @Test("a join to an existing land that is past its lookup when accepting stops is refused, with no binding")
    func joinToExistingLandFenced() async throws {
        let h = try await RouterShutdownHarness.make()
        let session = SessionID("s-late")
        let connection = await h.connect(session)
        let gate = TestGate()
        let registry = HoldRegistry<LandRouterHoldPoint>().on(.afterLand, arrival: 1) { await gate.arrive() }
        await h.router.installHolds(registry.hook)
        let join = try h.startJoin(session, player: "late")
        #expect(await gate.waitForArrivals(1), "the join found the existing land and is held before binding")

        await h.router.stopAccepting()
        gate.open()
        await join.value
        // The error frame goes through the session's send queue; wait for it to arrive.
        await connection.waitForFrames(1)

        #expect(await connection.errorCodes == [ErrorCode.joinDenied.rawValue])
        #expect(await h.keeper.currentState().players.isEmpty)
        // Not bound: a shutdown's session step has no leave to run for it.
        let progress = ShutdownLeaveProgress()
        await h.router.closeSessionsForShutdown(progress: progress)
        #expect(progress.snapshot.leaves == 0)
        #expect(progress.snapshot.sessionsClosed == 1)
        #expect(await connection.closeCode == 1001)
    }

    @Test("a connection that arrives after accepting stopped is closed at once with 1001")
    func connectionAfterStopClosed() async throws {
        let h = try await RouterShutdownHarness.make()
        await h.router.stopAccepting()
        let connection = await h.connect(SessionID("s-new"))
        #expect(await connection.closeCode == 1001)
        let progress = ShutdownLeaveProgress()
        await h.router.closeSessionsForShutdown(progress: progress)
        #expect(progress.snapshot.sessions == 0, "nothing was recorded for it")
    }

    @Test("closeSessionsForShutdown returns after each joined session's leave ran, and closes joined and unjoined sessions with 1001")
    func closeSessionsAwaitsLeaves() async throws {
        let h = try await RouterShutdownHarness.make()
        let c1 = try await h.join("p1")
        let c2 = try await h.join("p2")
        let unjoined = await h.connect(SessionID("s-idle"))
        await h.router.stopAccepting()

        let progress = ShutdownLeaveProgress()
        await h.router.closeSessionsForShutdown(progress: progress)

        // Returned: the leaves already ran, OnLeave included.
        let state = await h.keeper.currentState()
        #expect(Set(state.leaves) == ["p1", "p2"])
        #expect(state.players.isEmpty)
        #expect(progress.snapshot == {
            var expected = ShutdownLeaveProgress.Snapshot()
            expected.leaves = 2
            expected.leavesFinished = 2
            expected.sessions = 3
            expected.sessionsClosed = 3
            return expected
        }())
        #expect(await c1.closeCode == 1001)
        #expect(await c2.closeCode == 1001)
        #expect(await unjoined.closeCode == 1001)
        // The shutdown's close carries the short close grace (C2a).
        #expect(await c1.closeGrace == .milliseconds(500))
    }

    @Test("after stopCreations a creation is rejected with landShuttingDown and nothing is stored")
    func creationsStopped() async throws {
        let h = try await RouterShutdownHarness.make()
        await h.manager.stopCreations()
        let definition = await h.container.keeper.definition
        let error = await #expect(throws: JoinError.self) {
            _ = try await h.manager.getOrCreateLand(
                landID: LandID(landType: "router-shutdown", instanceId: "two"),
                definition: definition, initialState: RouterShutdownState(), metadata: [:]
            )
        }
        guard case .landShuttingDown = error else {
            Issue.record("expected landShuttingDown, got \(String(describing: error))")
            return
        }
        #expect(await h.manager.listLands() == [h.container.landID])
    }

    @Test("a disconnect forwarded just before the shutdown: closeSessionsForShutdown waits for its leave")
    func forwardedDisconnectAwaited() async throws {
        let h = try await RouterShutdownHarness.make()
        _ = try await h.join("p1")
        // The forwarded leave is held at the keeper's leave entry.
        let gate = TestGate()
        let registry = HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await gate.arrive() }
        await h.keeper.installHolds(registry.hook)
        await h.transport.handleDisconnection(sessionID: SessionID("s-p1"))
        #expect(await gate.waitForArrivals(1), "the disconnect's leave was forwarded and is held")

        await h.router.stopAccepting()
        let waiting = TestGate()
        let routerHolds = HoldRegistry<LandRouterHoldPoint>().on(.waitingForDisconnectForwards, arrival: 1) { await waiting.arrive() }
        await h.router.installHolds(routerHolds.hook)
        let progress = ShutdownLeaveProgress()
        let close = Task { await h.router.closeSessionsForShutdown(progress: progress) }
        #expect(await waiting.waitForArrivals(1), "the shutdown waits for the forwarded leave")
        waiting.open()
        #expect(await h.keeper.currentState().leaves.isEmpty)
        gate.open()
        await close.value
        #expect(await h.keeper.currentState().leaves == ["p1"], "OnLeave ran before the step returned")
    }

    /// #546 B3-1c PR 4 plan D18d: a forwarded disconnect held at the keeper's leave, the
    /// router's shutdown held while it waits for that forward, and the keeper forced to shut
    /// down meanwhile. The land's permanent end answers the forwarded caller `.ended`, so the
    /// forward reaches `.disconnectForwarded` with both holds still closed; the router's group
    /// then finishes while the old leave stays held. No timeout drives any of it. Mutants: skip
    /// the delivery; answer the caller success instead of `.ended`.
    @Test("D18d: a forced keeper shutdown answers a held forwarded disconnect, and the router's shutdown finishes before the old leave")
    func forwardedDisconnectAtForcedShutdown() async throws {
        let h = try await RouterShutdownHarness.make()
        _ = try await h.join("p1")
        let leave = TestGate(), waiting = TestGate(), forwarded = TestGate()
        defer { leave.open(); waiting.open() }
        forwarded.open()
        await h.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.disconnectForwarded) { await forwarded.arrive() }
            .on(.waitingForDisconnectForwards, arrival: 1) { await waiting.arrive() }.hook)
        await h.transport.handleDisconnection(sessionID: SessionID("s-p1"))
        try #require(await leave.waitForArrivals(1), "control: the forwarded leave never held")

        await h.router.stopAccepting()
        let progress = ShutdownLeaveProgress()
        let close = Task { await h.router.closeSessionsForShutdown(progress: progress) }
        try #require(await waiting.waitForArrivals(1), "control: the shutdown never waited for the forward")

        let port = AdapterTestPort(adapter: h.container.transportAdapter)
        let forwardedCaller = await port.outstandingDisconnectSlots()
        #expect(await port.answers(of: forwardedCaller) == ["pending"], "control: the forwarded caller isn't waiting")
        #expect(forwarded.arrivalCount == 0, "control: the forward returned before the shutdown")
        let keeper = h.keeper
        let shutdown = Task { await keeper.forceShutdown() }
        // Both holds closed: only the permanent end can answer the forwarded caller.
        #expect(await forwarded.waitForArrivals(1), "the forwarded caller wasn't answered at the permanent end")
        #expect(leave.arrivalCount == 1 && waiting.arrivalCount == 1)
        #expect(await port.disconnectsEndedDelivered == 1)
        #expect(await port.answers(of: forwardedCaller) == ["ended"], "the permanent end answered the forwarded caller something else")

        waiting.open()
        #expect(await withinHangBound { await close.value }, "the router's shutdown didn't finish while the old leave was held")
        #expect(await h.keeper.currentState().leaves.isEmpty, "the old leave ran before its release")

        leave.open()
        #expect(await withinHangBound { await shutdown.value }, "the forced shutdown never finished")
    }
}
