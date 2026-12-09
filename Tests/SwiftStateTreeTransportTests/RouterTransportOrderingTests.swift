// Tests/SwiftStateTreeTransportTests/RouterTransportOrderingTests.swift
//
// Session state written or cleared around an await (#1215, R8 and R24): the router's connect
// against a removal during its read of the connection's generation, and the transport's stop
// against a connection that arrives during its closes. Each race is forced with a gate.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct OrderingRouterState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0
}

/// A connection whose close, when `closeGate` is given, is held until the gate opens.
private actor OrderingConnection: WebSocketConnection {
    let closeGate: TestGate?
    private(set) var closed = false

    init(closeGate: TestGate? = nil) { self.closeGate = closeGate }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws { await closeHeld() }
    func close(with close: SessionClose) async throws { await closeHeld() }

    private func closeHeld() async {
        closed = true
        await closeGate?.arrive()
    }
}

private func makeRouter(transport: WebSocketTransport) throws -> LandRouter<OrderingRouterState> {
    let definition = Land("ordering", using: OrderingRouterState.self) { Rules {} }
    let registry = try LandTypeRegistry(
        landFactory: { _, _ in definition },
        initialStateFactory: { _, _ in OrderingRouterState() }
    )
    let manager = LandManager<OrderingRouterState>(
        landFactory: { _ in definition },
        initialStateFactory: { _ in OrderingRouterState() },
        transport: transport
    )
    return LandRouter<OrderingRouterState>(
        landManager: manager,
        landTypeRegistry: registry,
        transport: transport,
        allowAutoCreateOnJoin: true
    )
}

@Suite("Router and transport: session state around an await (#1215)", .timeLimit(.minutes(1)))
struct RouterTransportOrderingTests {
    @Test("a session removed while its connect reads the connection generation keeps no generation entry")
    func connectAfterRemovalWritesNothing() async throws {
        let transport = WebSocketTransport()
        let router = try makeRouter(transport: transport)
        await transport.setDelegate(router)
        let gate = TestGate()
        let registry = HoldRegistry<LandRouterHoldPoint>().on(.connectGenerationRead, arrival: 1) { await gate.arrive() }
        await router.installHolds(registry.hook)

        let session = SessionID("s-removed")
        let connect = Task { await transport.handleConnection(sessionID: session, connection: OrderingConnection(), authInfo: nil) }
        #expect(await gate.waitForArrivals(1), "the connect is held before its generation read")

        // A removal of the session while the connect is suspended there.
        await router.onDisconnect(sessionID: session, clientID: ClientID("c"))
        gate.open()
        #expect(await connect.value == .accepted)

        #expect(await router.connectionGenerationForTesting(session) == nil, "the removed session's generation was written back")
    }

    @Test("a connect with no removal keeps its generation")
    func connectKeepsItsGeneration() async throws {
        let transport = WebSocketTransport()
        let router = try makeRouter(transport: transport)
        await transport.setDelegate(router)
        let session = SessionID("s-kept")
        #expect(await transport.handleConnection(sessionID: session, connection: OrderingConnection(), authInfo: nil) == .accepted)
        let generation = await transport.connectionGeneration(for: session)
        #expect(generation != nil)
        #expect(await router.connectionGenerationForTesting(session) == generation)
    }

    @Test("a connection that arrives while the transport's stop closes another is refused and closed")
    func connectionDuringStopIsRefused() async throws {
        let transport = WebSocketTransport()
        let closeGate = TestGate()
        let held = OrderingConnection(closeGate: closeGate)
        #expect(await transport.handleConnection(sessionID: SessionID("s-held"), connection: held, authInfo: nil) == .accepted)

        let stop = Task { await transport.stop(closingWith: .goingAway) }
        #expect(await closeGate.waitForArrivals(1), "the stop is held in the first connection's close")

        let late = OrderingConnection()
        let acceptance = await transport.handleConnection(sessionID: SessionID("s-late"), connection: late, authInfo: nil)
        #expect(acceptance == .rejected(.transportStopped))
        #expect(await late.closed, "the refused connection was closed")

        closeGate.open()
        await stop.value
        #expect(await transport.connectionGeneration(for: SessionID("s-late")) == nil, "nothing is registered for it")
    }
}
