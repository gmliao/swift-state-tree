// Tests/SwiftStateTreeTransportTests/LandRouterUnservedLandTypeTests.swift
//
// A router join for a land type the server doesn't serve is refused before any land is created
// (#1490). The registry's factory here is shaped as NIOLandServer's: it ignores the land type
// and returns the one definition it serves.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
private struct UnservedTypeState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
}

/// A connection that records the frames it is sent.
private actor UnservedTypeConnection: WebSocketConnection {
    private(set) var frames: [Data] = []
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { frames.append(data) }
    func close() async throws {}
    func close(with close: SessionClose) async throws {}
    /// The frames sent so far, decoded as JSON transport messages.
    var messages: [TransportMessage] {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
    }
}

/// A router with auto-create on over a registry that serves the land type "served".
private struct UnservedTypeRouter {
    let transport: WebSocketTransport
    let router: LandRouter<UnservedTypeState>
    let manager: LandManager<UnservedTypeState>

    static func make() throws -> UnservedTypeRouter {
        let transport = WebSocketTransport()
        let served = Land("served", using: UnservedTypeState.self) {
            Rules {
                OnJoin { state, ctx in state.players[ctx.playerID] = "Joined" }
            }
        }
        // As NIOLandServer builds its registry: the factory ignores the land type.
        let registry = try LandTypeRegistry<UnservedTypeState>(
            landFactory: { (_: String, _: LandID) in served },
            initialStateFactory: { _, _ in UnservedTypeState() }
        )
        let manager = LandManager<UnservedTypeState>(
            landFactory: { landID in registry.getLandDefinition(landType: landID.landType, landID: landID) },
            initialStateFactory: { landID in registry.initialStateFactory(landID.landType, landID) },
            transport: transport
        )
        let router = LandRouter<UnservedTypeState>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true
        )
        return UnservedTypeRouter(transport: transport, router: router, manager: manager)
    }

    func connect(_ session: SessionID) async -> UnservedTypeConnection {
        await transport.setDelegate(router)
        let connection = UnservedTypeConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        return connection
    }

    /// Sends a join frame for `landType` and waits until its answer reached the connection.
    func join(_ session: SessionID, landType: String, instance: String?, requestID: String) async throws {
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: requestID, landType: landType, landInstanceId: instance,
            playerID: "p1", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await router.onMessage(frame, from: session)
        await router.waitForNoPendingFlipForTesting()
        await transport.flushSessionQueues()
    }
}

private func errorCode(_ message: TransportMessage?) -> String? {
    guard case .error(let payload)? = message?.payload else { return nil }
    return payload.code
}

@Suite("A join for a land type the server doesn't serve is refused before any land is created (#1490)", .joinBudgetOff, .timeLimit(.minutes(2)))
struct LandRouterUnservedLandTypeTests {
    @Test("Auto-create on: an unserved land type gets JOIN_LAND_TYPE_NOT_FOUND and creates no land; a retry with the served type joins", arguments: [nil, "x"] as [String?])
    func unservedLandTypeIsRefused(instance: String?) async throws {
        let h = try UnservedTypeRouter.make()
        let session = SessionID("s-unserved")
        let connection = await h.connect(session)

        try await h.join(session, landType: "unknown-type", instance: instance, requestID: "join-1")
        let refusal = await connection.messages.last
        #expect(errorCode(refusal) == ErrorCode.joinLandTypeNotFound.rawValue, "the answer: \(String(describing: refusal))")
        #expect(await h.manager.listLands().isEmpty, "a land was created for an unserved land type")
        #expect(await h.router.getBoundLandID(for: session) == nil)

        // The connection stays usable: a join for the served type goes through.
        try await h.join(session, landType: "served", instance: instance, requestID: "join-2")
        let bound = await h.router.getBoundLandID(for: session)
        #expect(bound?.landType == "served", "the retry with the served type didn't bind: \(String(describing: bound))")
        #expect(await connection.messages.contains { $0.kind == .joinResponse }, "the retry got no JoinResponse")
    }

    @Test("Auto-create on: the served land type's replay alias is still accepted")
    func replayAliasIsAccepted() async throws {
        let h = try UnservedTypeRouter.make()
        let session = SessionID("s-replay")
        let connection = await h.connect(session)

        try await h.join(session, landType: "served-replay", instance: nil, requestID: "join-1")
        #expect(await h.router.getBoundLandID(for: session)?.landType == "served-replay")
        #expect(await connection.messages.contains { $0.kind == .joinResponse }, "the replay alias's join got no JoinResponse")
    }
}
