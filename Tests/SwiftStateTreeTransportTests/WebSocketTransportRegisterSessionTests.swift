// Tests for #549: `WebSocketTransport.registerSession` doesn't map a session that isn't connected.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

private struct RegisterTestConnection: WebSocketConnection {
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws {}
}

/// A delegate whose `onDisconnect` waits at a gate: the disconnect cleanup has run (the queue
/// and the player mapping are gone) while the session ID is still held.
private final class HeldDisconnectDelegate: TransportDelegate, @unchecked Sendable {
    let gate = TestGate()
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {}
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async { await gate.arrive() }
    func onMessage(_ message: Data, from sessionID: SessionID) async {}
}

@Suite("WebSocketTransport.registerSession maps only a connected session (#549)", .timeLimit(.minutes(1)))
struct WebSocketTransportRegisterSessionTests {
    private let player = PlayerID("p1")

    @Test("a connected session is mapped and gets its generation")
    func connectedSessionIsMapped() async {
        let transport = WebSocketTransport()
        let session = SessionID("s1")
        _ = await transport.handleConnection(sessionID: session, connection: RegisterTestConnection())
        #expect(await transport.registerSession(session, for: player) != nil)
        #expect(await transport.playerSessionsForTesting(player) == [session])
    }

    @Test("a registration after the disconnect cleanup maps nothing and returns nil")
    func registrationAfterTheCleanupMapsNothing() async {
        let transport = WebSocketTransport()
        let session = SessionID("s1")
        _ = await transport.handleConnection(sessionID: session, connection: RegisterTestConnection())
        await transport.handleDisconnection(sessionID: session)
        #expect(await transport.registerSession(session, for: player) == nil)
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
    }

    @Test("a registration while the disconnect's delegate call is held maps nothing, and nothing is left after it")
    func registrationDuringTheHeldDisconnectMapsNothing() async {
        let transport = WebSocketTransport()
        let delegate = HeldDisconnectDelegate()
        await transport.setDelegate(delegate)
        let session = SessionID("s1")
        _ = await transport.handleConnection(sessionID: session, connection: RegisterTestConnection())
        let disconnect = Task { await transport.handleDisconnection(sessionID: session) }
        // The cleanup ran; the session ID is still held (`closingSessions`) until the call returns.
        #expect(await delegate.gate.waitForArrivals(1))
        #expect(await transport.registerSession(session, for: player) == nil)
        delegate.gate.open()
        await disconnect.value
        #expect(await transport.playerSessionsForTesting(player).isEmpty, "no mapping outlives the session")
    }

    @Test("a session that never connected is not mapped")
    func unknownSessionIsNotMapped() async {
        let transport = WebSocketTransport()
        #expect(await transport.registerSession(SessionID("never"), for: player) == nil)
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
    }
}

/// #546 B3-1, plan §3.0 row e: the generation-aware registration compares the connection the
/// registration was accepted for with the live one before it writes the player mapping.
@Suite("WebSocketTransport.registerSession(_:for:connectionGeneration:) maps only the accepted connection (#546 row e)", .timeLimit(.minutes(1)))
struct WebSocketTransportGenerationRegisterTests {
    private let player = PlayerID("p1")
    private let session = SessionID("s1")

    /// Connects `session` twice, the first connection disconnected in between. A transport
    /// numbers its connections from 1, so the first is generation 1 and the second 2.
    private func reusedID() async -> WebSocketTransport {
        let transport = WebSocketTransport()
        _ = await transport.handleConnection(sessionID: session, connection: RegisterTestConnection())
        await transport.handleDisconnection(sessionID: session)
        _ = await transport.handleConnection(sessionID: session, connection: RegisterTestConnection())
        return transport
    }

    @Test("a registration accepted for an earlier connection of the ID maps nothing and returns nil")
    func earlierConnectionMapsNothing() async {
        let transport = await reusedID()
        #expect(await transport.registerSession(session, for: player, connectionGeneration: 1) == nil)
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
    }

    @Test("a registration accepted for the live connection is mapped and gets its generation")
    func liveConnectionIsMapped() async {
        let transport = await reusedID()
        #expect(await transport.registerSession(session, for: player, connectionGeneration: 2) == 2)
        #expect(await transport.playerSessionsForTesting(player) == [session])
    }

    @Test("without a generation, the live connection is mapped (today's behavior)")
    func noGenerationMapsTheLiveConnection() async {
        let transport = await reusedID()
        #expect(await transport.registerSession(session, for: player, connectionGeneration: nil) == 2)
        #expect(await transport.playerSessionsForTesting(player) == [session])
    }
}
