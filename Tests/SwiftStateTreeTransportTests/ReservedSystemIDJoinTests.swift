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

// MARK: - The identity the join is admitted under (#1247 review M1)

/// A land whose CanJoin maps a name the client sends to the player it admits: "alias" maps to
/// the reserved player.
private func remappingLand(_ id: String) -> LandDefinition<RouterTestState> {
    Land(id, using: RouterTestState.self) {
        Rules {
            CanJoin { _, session, _ in
                .allow(playerID: PlayerID(session.playerID == "alias" ? reserved : session.playerID))
            }
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }
}

private func remappingLegacyAdapter(
    createGuestSession: (@Sendable (SessionID, ClientID) -> PlayerSession)? = nil
) async -> (TransportAdapter, LandKeeper<RouterTestState>, WebSocketTransport) {
    let transport = WebSocketTransport()
    let keeper = LandKeeper<RouterTestState>(definition: remappingLand("reserved-legacy"), initialState: RouterTestState())
    let adapter = TransportAdapter(
        keeper: keeper, transport: transport, landID: "reserved-legacy",
        createGuestSession: createGuestSession, enableLegacyJoin: true
    )
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)
    return (adapter, keeper, transport)
}

private func remappingRouter() async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandManager<RouterTestState>) {
    let transport = WebSocketTransport()
    let definition = remappingLand("basic-test")
    let registry = try LandTypeRegistry<RouterTestState>(
        landFactory: { _, _ in definition },
        initialStateFactory: { _, _ in RouterTestState() }
    )
    let manager = LandManager<RouterTestState>(
        landFactory: { _ in definition },
        initialStateFactory: { _ in RouterTestState() },
        transport: transport
    )
    let router = LandRouter<RouterTestState>(
        landManager: manager,
        landTypeRegistry: registry,
        transport: transport,
        allowAutoCreateOnJoin: true
    )
    await transport.setDelegate(router)
    return (transport, router, manager)
}

/// The reply's error message.
private func replyMessage(_ data: Data) -> String? {
    guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data),
          case .error(let payload) = message.payload else { return nil }
    return payload.message
}

private let reservedPlayerMessage = "playerID \"_system\" is reserved for the server"

@Suite("A join admitted under the reserved player is refused, wherever the player comes from (#1062, #1247 review)", .timeLimit(.minutes(1)))
struct ReservedSystemIDAdmissionTests {
    @Test("Legacy join: CanJoin mapping the client's name to _system is refused with JOIN_DENIED, and nothing joins")
    func legacyCanJoinRemap() async throws {
        let (adapter, keeper, transport) = await remappingLegacyAdapter()
        let session = SessionID("s-remap")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: session, data: legacyJoin(playerID: "alias"))

        let reply = await connection.firstMessage()
        #expect(replyCode(reply) == ErrorCode.joinDenied.rawValue, "the join's reply is \(replyCode(reply))")
        #expect(replyMessage(reply) == reservedPlayerMessage)
        #expect(await adapter.isJoined(sessionID: session) == false)
        let players = await keeper.currentState().players
        #expect(players.isEmpty, "players: \(players)")
        #expect(await adapter.getSessions(for: LandContext.systemPlayerID).isEmpty)
    }

    @Test("Router join: CanJoin mapping the client's name to _system is refused with JOIN_DENIED, and nothing joins")
    func routerCanJoinRemap() async throws {
        let (transport, router, manager) = try await remappingRouter()
        let session = SessionID("s-remap-router")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: session, data: routerJoin(playerID: "alias"))

        let reply = await connection.firstMessage()
        #expect(replyCode(reply) == ErrorCode.joinDenied.rawValue, "the join's reply is \(replyCode(reply))")
        #expect(replyMessage(reply) == reservedPlayerMessage)
        #expect(await router.getBoundLandID(for: session) == nil)
        for landID in await manager.listLands() {
            let container = try #require(await manager.getLand(landID: landID))
            #expect(await container.keeper.currentState().players.isEmpty, "a player joined \(landID)")
        }
    }

    @Test("Legacy join: a host guest factory that names _system is refused with JOIN_DENIED, and nothing joins")
    func guestFactory() async throws {
        let (adapter, keeper, transport) = await remappingLegacyAdapter(createGuestSession: { _, clientID in
            PlayerSession(playerID: reserved, deviceID: clientID.rawValue, isGuest: true)
        })
        let session = SessionID("s-guest")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: session, data: try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-1", landID: "reserved-legacy", playerID: nil, deviceID: nil,
            metadata: StateUpdateFeature.joinMetadata
        )))

        let reply = await connection.firstMessage()
        #expect(replyCode(reply) == ErrorCode.joinDenied.rawValue, "the join's reply is \(replyCode(reply))")
        #expect(await adapter.isJoined(sessionID: session) == false)
        let players = await keeper.currentState().players
        #expect(players.isEmpty, "players: \(players)")
    }

    @Test("performJoin with a prebuilt _system session throws JOIN_DENIED's error, and nothing joins")
    func prebuiltSession() async throws {
        let (adapter, keeper, transport) = await remappingLegacyAdapter()
        let session = SessionID("s-prebuilt")
        let client = ClientID("c-prebuilt")
        await transport.setClientIDSupplierForTesting { _ in client }
        await transport.handleConnection(sessionID: session, connection: PathIndexReplyConnection(), authInfo: nil)
        do {
            _ = try await adapter.performJoin(
                playerSession: PlayerSession(playerID: reserved), clientID: client, sessionID: session, authInfo: nil
            )
            Issue.record("the join wasn't refused")
        } catch let error as JoinError {
            guard case .custom(let message) = error else {
                Issue.record("refused with \(error), not a JOIN_DENIED custom error")
                return
            }
            #expect(message == reservedPlayerMessage)
        }
        #expect(await adapter.isJoined(sessionID: session) == false)
        let players = await keeper.currentState().players
        #expect(players.isEmpty, "players: \(players)")
    }
}

// MARK: - A refusal for an older connection leaves the live one alone (#1247 review S1)

@Suite("A registration refused for an older connection doesn't end the session's live connection (#1247 review)", .timeLimit(.minutes(1)))
struct RegistrationRefusalGenerationTests {
    /// A session joined as p1 on its first connection (generation 1).
    private func joinedSession() async throws -> (TransportAdapter, SessionID, ClientID) {
        let (adapter, _, transport) = await legacyAdapter()
        let session = SessionID("s-live")
        let client = ClientID("c-live")
        await transport.setClientIDSupplierForTesting { _ in client }
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: session, data: legacyJoin(playerID: "p1"))
        #expect(replyCode(await connection.firstMessage()) == "not an error: joinResponse")
        #expect(await adapter.isJoined(sessionID: session))
        return (adapter, session, client)
    }

    @Test("A reserved-ID registration with an older connection's generation doesn't mark the live session ended")
    func reservedRefusal() async throws {
        let (adapter, session, client) = try await joinedSession()
        await adapter.registerSession(sessionID: session, clientID: client, playerID: LandContext.systemPlayerID, authInfo: nil, connectionGeneration: 0)
        #expect(await adapter.joinEndStateForTesting(session).ended == false, "the live connection's outbound was ended")
        #expect(await adapter.isJoined(sessionID: session))
    }

    @Test("A stale registration (another client than the keeper's entry) with an older connection's generation doesn't mark the live session ended")
    func staleRefusal() async throws {
        let (adapter, session, _) = try await joinedSession()
        await adapter.registerSession(sessionID: session, clientID: ClientID("c-other"), playerID: PlayerID("p1"), authInfo: nil, connectionGeneration: 0)
        #expect(await adapter.joinEndStateForTesting(session).ended == false, "the live connection's outbound was ended")
        #expect(await adapter.isJoined(sessionID: session))
    }
}
