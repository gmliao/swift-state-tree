// Tests/SwiftStateTreeTransportTests/ReservedSystemIDJoinTests.swift
//
// #1062: `_system` is the framework's own player, client and session ID
// (`LandContext.systemPlayerID`, `systemClientID`, `systemSessionID`): server inputs and the
// keeper's own context carry it, and the keeper's input intake exempts it from the membership
// check. No join may take it. Each case joins under one reserved ID on a land without
// authentication and checks that the join is refused with `JOIN_DENIED` and that nothing joined;
// one more joins with a token for the reserved player.
// Over WebSocket only the player ID is the client's to choose (the server mints the session ID
// and the transport the client ID); a host or a custom transport can pass any of the three, so
// all three are covered on both join paths, and on `registerSession`.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

private let reserved = "_system"

/// Which ID of the join is the reserved one.
enum ReservedSlot: String, Sendable, CaseIterable {
    case playerID, sessionID, clientID
}

private struct JoinIDs {
    let playerID: String
    let sessionID: SessionID
    let clientID: ClientID

    init(_ slot: ReservedSlot, tag: String) {
        playerID = slot == .playerID ? reserved : "p-\(tag)"
        sessionID = SessionID(slot == .sessionID ? reserved : "s-\(tag)")
        clientID = ClientID(slot == .clientID ? reserved : "c-\(tag)")
    }
}

/// The reply's error code, or the kind of message it is when it isn't an error.
private func replyCode(_ data: Data) -> String {
    guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data) else {
        return "undecodable"
    }
    if case .error(let payload) = message.payload { return payload.code }
    return "not an error: \(message.kind)"
}

private func routerJoin(playerID: String) -> Data {
    try! JSONEncoder().encode(TransportMessage.join(
        requestID: "join-1",
        landType: "basic-test",
        landInstanceId: "reserved",
        playerID: playerID,
        deviceID: nil,
        metadata: StateUpdateFeature.joinMetadata
    ))
}

private func routerJoinWithoutPlayerID() -> Data {
    try! JSONEncoder().encode(TransportMessage.join(
        requestID: "join-1",
        landType: "basic-test",
        landInstanceId: "reserved",
        playerID: nil,
        deviceID: nil,
        metadata: StateUpdateFeature.joinMetadata
    ))
}

private func legacyJoin(playerID: String) -> Data {
    try! JSONEncoder().encode(TransportMessage.join(
        requestID: "join-1", landID: "reserved-legacy", playerID: playerID, deviceID: nil,
        metadata: StateUpdateFeature.joinMetadata
    ))
}

private func legacyAdapter() async -> (TransportAdapter, LandKeeper<RouterTestState>, WebSocketTransport) {
    let definition = Land("reserved-legacy", using: RouterTestState.self) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }
    let transport = WebSocketTransport()
    let keeper = LandKeeper<RouterTestState>(definition: definition, initialState: RouterTestState())
    let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "reserved-legacy", enableLegacyJoin: true)
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)
    return (adapter, keeper, transport)
}

@Suite("A join under the reserved _system IDs is refused on a land without authentication (#1062)", .timeLimit(.minutes(1)))
struct ReservedSystemIDJoinTests {
    @Test("Router join: a reserved player, session or client ID is refused, and no land binds the session", arguments: ReservedSlot.allCases)
    func routerRefuses(_ slot: ReservedSlot) async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let ids = JoinIDs(slot, tag: "router")
        let clientID = ids.clientID
        await transport.setClientIDSupplierForTesting { _ in clientID }
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: ids.sessionID, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: ids.sessionID, data: routerJoin(playerID: ids.playerID))

        let code = replyCode(await connection.firstMessage())
        #expect(code == ErrorCode.joinDenied.rawValue, "\(slot): the join's reply is \(code)")
        #expect(await router.getBoundLandID(for: ids.sessionID) == nil, "\(slot): the session is bound to a land")
        #expect(await manager.listLands().isEmpty, "\(slot): refused before any land is created")
    }

    @Test("Router join: a token for the reserved player is refused too")
    func routerRefusesReservedToken() async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let session = SessionID("s-token")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: AuthenticatedInfo(playerID: reserved))
        await transport.handleIncomingMessage(sessionID: session, data: routerJoinWithoutPlayerID())

        let code = replyCode(await connection.firstMessage())
        #expect(code == ErrorCode.joinDenied.rawValue, "the join's reply is \(code)")
        #expect(await router.getBoundLandID(for: session) == nil)
        #expect(await manager.listLands().isEmpty, "refused before any land is created")
    }

    @Test("Legacy join: a reserved player, session or client ID is refused, and nothing joins", arguments: ReservedSlot.allCases)
    func legacyRefuses(_ slot: ReservedSlot) async throws {
        let (adapter, keeper, transport) = await legacyAdapter()
        let ids = JoinIDs(slot, tag: "legacy")
        let clientID = ids.clientID
        await transport.setClientIDSupplierForTesting { _ in clientID }
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: ids.sessionID, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: ids.sessionID, data: legacyJoin(playerID: ids.playerID))

        let code = replyCode(await connection.firstMessage())
        #expect(code == ErrorCode.joinDenied.rawValue, "\(slot): the join's reply is \(code)")
        #expect(await adapter.isJoined(sessionID: ids.sessionID) == false, "\(slot): the session joined")
        #expect(await keeper.currentState().players.isEmpty, "\(slot): a player joined")
    }

    @Test("registerSession: a reserved player, session or client ID isn't registered", arguments: ReservedSlot.allCases)
    func registerSessionRefuses(_ slot: ReservedSlot) async throws {
        let (adapter, _, transport) = await legacyAdapter()
        let ids = JoinIDs(slot, tag: "register")
        let clientID = ids.clientID
        await transport.setClientIDSupplierForTesting { _ in clientID }
        await transport.handleConnection(sessionID: ids.sessionID, connection: PathIndexReplyConnection(), authInfo: nil)
        await adapter.registerSession(sessionID: ids.sessionID, clientID: ids.clientID, playerID: PlayerID(ids.playerID), authInfo: nil)

        #expect(await adapter.isJoined(sessionID: ids.sessionID) == false, "\(slot): the session was registered")
        #expect(await adapter.getSessions(for: PlayerID(ids.playerID)).isEmpty, "\(slot): the player has a session")
    }
}
