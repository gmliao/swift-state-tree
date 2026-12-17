// Tests/SwiftStateTreeTransportTests/JoinPlayerIdentityTests.swift
//
// With authenticated info (a JWT), the token's identity wins (#209): a join that names no playerID,
// or the token's own, joins as the token's player; a join that names another player is rejected
// with JOIN_PLAYER_MISMATCH before any land is looked up or created. Without authenticated info,
// the join's playerID is used as before, except on a land that authenticates players: there a
// session without authenticated info is a guest, and a join that names a playerID is rejected with
// JOIN_PLAYER_MISMATCH (one that names none joins as a guest). Both join paths are covered: the
// router and the legacy adapter join.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// Records what the transport sends to one session.
private actor IdentityReplyConnection: WebSocketConnection {
    private(set) var messages: [Data] = []
    /// Arrives once per frame; open, so a send never waits on it (`waitForMessage`).
    private let sent: TestGate = {
        let gate = TestGate()
        gate.open()
        return gate
    }()

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        messages.append(data)
        await sent.arrive()
    }

    /// Waits for the first frame, on the send itself. `false` after the gate's hang bound.
    func waitForMessage() async -> Bool {
        await sent.waitForArrivals(1)
    }

    func close() async throws {}
}

private func errorCode(_ data: Data) -> String? {
    guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data),
          case .error(let payload) = message.payload else { return nil }
    return payload.code
}

private func routerJoin(playerID: String?) -> Data {
    try! JSONEncoder().encode(TransportMessage.join(
        requestID: "join-1",
        landType: "basic-test",
        landInstanceId: "identity",
        playerID: playerID,
        deviceID: nil,
        metadata: StateUpdateFeature.joinMetadata
    ))
}

private let token = AuthenticatedInfo(playerID: "p1")

@Suite("Join identity with JWT (#209)", .joinBudgetOff)
struct JoinPlayerIdentityTests {
    // MARK: Resolution

    @Test("joinIdentityRejection: a token for another player, or no token on a land that authenticates players")
    func rejectionRule() {
        typealias A = TransportAdapter
        for authenticates in [true, false] {
            #expect(A.joinIdentityRejection(requestedPlayerID: "p2", authInfo: token, authenticatesPlayers: authenticates) == .tokenMismatch(tokenPlayerID: "p1"))
            #expect(A.joinIdentityRejection(requestedPlayerID: "p1", authInfo: token, authenticatesPlayers: authenticates) == nil)
            #expect(A.joinIdentityRejection(requestedPlayerID: nil, authInfo: token, authenticatesPlayers: authenticates) == nil)
            #expect(A.joinIdentityRejection(requestedPlayerID: nil, authInfo: nil, authenticatesPlayers: authenticates) == nil)
        }
        #expect(A.joinIdentityRejection(requestedPlayerID: "p2", authInfo: nil, authenticatesPlayers: true) == .unauthenticated)
        #expect(A.joinIdentityRejection(requestedPlayerID: "p2", authInfo: nil, authenticatesPlayers: false) == nil)
    }

    @Test("preparePlayerSession: the token's playerID wins even if a caller skips the check")
    func tokenWinsInResolution() async throws {
        let (_, router, manager) = try await LandRouterTests().setupRouter()
        _ = router
        let landID = LandID(landType: "basic-test", instanceId: "resolution")
        let definition = Land("basic-test", using: RouterTestState.self) { Rules {} }
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RouterTestState(), metadata: [:])
        let adapter = container.transportAdapter
        let session = SessionID("s-resolution")
        let client = ClientID("c-resolution")

        let withToken = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: "p2", deviceID: nil, metadata: nil, authInfo: token, fallsBackToCachedAuthInfo: true)
        #expect(withToken.playerID == "p1")
        #expect(withToken.isGuest == false)
        let tokenOnly = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: token, fallsBackToCachedAuthInfo: true)
        #expect(tokenOnly.playerID == "p1")
        #expect(tokenOnly.isGuest == false)
        let noToken = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: "p2", deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(noToken.playerID == "p2")
        #expect(noToken.isGuest == false)
    }

    // MARK: Router path

    @Test("Router: a JWT for p1 joining as p2 is rejected with JOIN_PLAYER_MISMATCH, and no land is created")
    func routerRejectsMismatch() async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let session = SessionID("s-mismatch")
        let connection = IdentityReplyConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: token)
        await transport.handleIncomingMessage(sessionID: session, data: routerJoin(playerID: "p2"))

        #expect(await connection.waitForMessage())
        let reply = try #require(await connection.messages.first)
        #expect(errorCode(reply) == ErrorCode.joinPlayerMismatch.rawValue)
        #expect(await router.getBoundLandID(for: session) == nil)
        #expect(await manager.listLands().isEmpty, "rejected before any land is created")
    }

    @Test("Router: a JWT for p1 joins as p1 with playerID p1 or none", arguments: ["p1", nil] as [String?])
    func routerJoinsAsTokenPlayer(requested: String?) async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let session = SessionID("s-token")
        await transport.handleConnection(sessionID: session, connection: IdentityReplyConnection(), authInfo: token)
        await transport.handleIncomingMessage(sessionID: session, data: routerJoin(playerID: requested))

        let landID = try #require(await router.getBoundLandID(for: session))
        let container = try #require(await manager.getLand(landID: landID))
        let players = await container.keeper.currentState().players
        #expect(players == [PlayerID("p1"): "Joined"], "players: \(players)")
        // The adapter's membership: the session joined as the token's player.
        let adapter = container.transportAdapter
        #expect(await adapter.isJoined(sessionID: session))
        #expect(await adapter.getPlayerID(for: session) == PlayerID("p1"))
        #expect(await adapter.getSessions(for: PlayerID("p1")) == [session])
    }

    @Test("Router, land that authenticates players: without a JWT, a join as p2 is rejected; one with no playerID joins as a guest")
    func routerAuthenticatingLandRejectsTokenless() async throws {
        let (transport, router, manager) = try await authenticatingRouter()
        let rejected = SessionID("s-tokenless")
        let connection = IdentityReplyConnection()
        await transport.handleConnection(sessionID: rejected, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: rejected, data: routerJoin(playerID: "p2"))
        #expect(await connection.waitForMessage())
        let reply = try #require(await connection.messages.first)
        #expect(errorCode(reply) == ErrorCode.joinPlayerMismatch.rawValue)
        #expect(await router.getBoundLandID(for: rejected) == nil)
        #expect(await manager.listLands().isEmpty, "rejected before any land is created")

        let guest = SessionID("s-guest")
        await transport.handleConnection(sessionID: guest, connection: IdentityReplyConnection(), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: guest, data: routerJoin(playerID: nil))
        let landID = try #require(await router.getBoundLandID(for: guest))
        let container = try #require(await manager.getLand(landID: landID))
        #expect(await container.keeper.currentState().players == [PlayerID(guest.rawValue): "Joined"], "the default guest session's playerID")
        // The adapter's membership: the guest joined; the refused session never reached it.
        let adapter = container.transportAdapter
        #expect(await adapter.isJoined(sessionID: guest))
        #expect(await adapter.getPlayerID(for: guest) == PlayerID(guest.rawValue))
        #expect(!(await adapter.isJoined(sessionID: rejected)))
        #expect(await adapter.getSessions(for: PlayerID("p2")).isEmpty)
    }

    @Test("Router: without a JWT, a join as p2 joins as p2")
    func routerWithoutTokenUsesRequested() async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let session = SessionID("s-guestless")
        await transport.handleConnection(sessionID: session, connection: IdentityReplyConnection(), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: session, data: routerJoin(playerID: "p2"))

        let landID = try #require(await router.getBoundLandID(for: session))
        let container = try #require(await manager.getLand(landID: landID))
        #expect(await container.keeper.currentState().players == [PlayerID("p2"): "Joined"])
        // The adapter's membership: the session joined as the player it named.
        let adapter = container.transportAdapter
        #expect(await adapter.isJoined(sessionID: session))
        #expect(await adapter.getPlayerID(for: session) == PlayerID("p2"))
        #expect(await adapter.getSessions(for: PlayerID("p2")) == [session])
    }

    // The legacy adapter rows retired with the adapter's join frame (#1333 PR C, D1); the router
    // rows above cover them: the mismatch ("Router: a JWT for p1 joining as p2 is rejected"), the
    // tokenless join on an authenticating land ("Router, land that authenticates players"), and
    // the resolution ("Router: a JWT for p1 joins as p1 with playerID p1 or none", "Router:
    // without a JWT, a join as p2 joins as p2").
}

/// A router like `LandRouterTests.setupRouter`, for a land type that authenticates players.
private func authenticatingRouter() async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandManager<RouterTestState>) {
    let transport = WebSocketTransport()
    let definition = Land("basic-test", using: RouterTestState.self) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }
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
        authenticatesPlayers: true,
        allowAutoCreateOnJoin: true
    )
    await transport.setDelegate(router)
    return (transport, router, manager)
}


private func reply(_ connection: PathIndexReplyConnection) async throws -> TransportMessage {
    try #require(try? JSONDecoder().decode(TransportMessage.self, from: await connection.firstMessage()))
}

/// The rule of #1097 step 6 where a real join gets its flag: `preparePlayerSession` marks a
/// session verified only with authenticated info, and both wire paths carry that to the keeper.
/// The lands here declare no `AccessControl`, so they also pin the default (no takeover by name).
@Suite("A join by name on the wire doesn't push a joined player out (#1097 step 6)", .timeLimit(.minutes(2)), .joinBudgetOff)
struct JoinByNameOnTheWireTests {
    @Test("preparePlayerSession: verified with authenticated info, not with a requested name alone, not for a guest")
    func whoIsVerified() async throws {
        let (_, router, manager) = try await LandRouterTests().setupRouter()
        _ = router
        let landID = LandID(landType: "basic-test", instanceId: "verified")
        let definition = Land("basic-test", using: RouterTestState.self) { Rules {} }
        let adapter = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RouterTestState(), metadata: [:]).transportAdapter
        let session = SessionID("s-verified")
        let client = ClientID("c-verified")

        let withToken = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: "p1", deviceID: nil, metadata: nil, authInfo: token, fallsBackToCachedAuthInfo: true)
        #expect(withToken.isVerified)
        let tokenOnly = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: token, fallsBackToCachedAuthInfo: true)
        #expect(tokenOnly.isVerified)
        let nameOnly = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: "p2", deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(!nameOnly.isVerified)
        let guest = await adapter.preparePlayerSession(sessionID: session, clientID: client, requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(guest.isGuest)
        #expect(!guest.isVerified)
        // The flag is the server's: a client can't claim it in its join's metadata.
        let claimed = await adapter.preparePlayerSession(
            sessionID: session, clientID: client, requestedPlayerID: "p2", deviceID: nil,
            metadata: ["isVerified": AnyCodable("true"), "verified": AnyCodable("true")], authInfo: nil, fallsBackToCachedAuthInfo: true
        )
        #expect(!claimed.isVerified)
    }

    @Test("preparePlayerSession: a guest factory that returns a verified session doesn't make the guest verified")
    func guestFactoryCannotVerify() async throws {
        let definition = Land("identity-guest", using: RouterTestState.self) { Rules {} }
        let transport = WebSocketTransport()
        let keeper = LandKeeper<RouterTestState>(definition: definition, initialState: RouterTestState())
        let adapter = TransportAdapter(
            keeper: keeper, transport: transport, landID: "identity-guest",
            createGuestSession: { sessionID, _ in PlayerSession(playerID: "guest-\(sessionID.rawValue)", isVerified: true) }
        )
        let guest = await adapter.preparePlayerSession(sessionID: SessionID("s-guest"), clientID: ClientID("c-guest"), requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(guest.playerID == "guest-s-guest")
        #expect(guest.isGuest)
        #expect(!guest.isVerified)
        await keeper.forceShutdown()
    }

    @Test("Router, no authentication: a second connection naming a joined player gets JOIN_ALREADY_JOINED, and the first stays joined")
    func routerRefusesAJoinByName() async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let first = SessionID("s-first")
        await transport.handleConnection(sessionID: first, connection: IdentityReplyConnection(), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: first, data: routerJoin(playerID: "p2"))
        let landID = try #require(await router.getBoundLandID(for: first))

        let second = SessionID("s-second")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: second, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: second, data: routerJoin(playerID: "p2"))
        guard case .error(let payload) = try await reply(connection).payload else {
            Issue.record("the join by name wasn't refused")
            return
        }
        #expect(payload.code == ErrorCode.joinAlreadyJoined.rawValue)
        #expect(payload.message == "Already joined: retry after the earlier session ends")
        #expect(await router.getBoundLandID(for: second) == nil)
        #expect(await router.getBoundLandID(for: first) == landID, "the joined session was displaced")
        let container = try #require(await manager.getLand(landID: landID))
        #expect(await container.transportAdapter.isJoined(sessionID: first))
        // The adapter's membership: the refused session isn't joined, and the player's only
        // session is the first.
        #expect(!(await container.transportAdapter.isJoined(sessionID: second)), "the refused session joined the adapter")
        #expect(await container.transportAdapter.getSessions(for: PlayerID("p2")) == [first])
        #expect(await container.keeper.currentState().players == [PlayerID("p2"): "Joined"])
    }

    /// A refused join by name leaves its connection able to join: after the joined session's
    /// leave, the same connection's next join succeeds.
    @Test("Router, no authentication: the refused connection joins on its retry after the joined session left")
    func routerRetryAfterTheLeaveJoins() async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let first = SessionID("s-retry-first")
        await transport.handleConnection(sessionID: first, connection: IdentityReplyConnection(), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: first, data: routerJoin(playerID: "p2"))
        let landID = try #require(await router.getBoundLandID(for: first))

        let second = SessionID("s-retry-second")
        let connection = IdentityReplyConnection()
        await transport.handleConnection(sessionID: second, connection: connection, authInfo: nil)
        await transport.handleIncomingMessage(sessionID: second, data: routerJoin(playerID: "p2"))
        #expect(await router.getBoundLandID(for: second) == nil)

        await transport.handleDisconnection(sessionID: first)
        await router.waitForDisconnectForwardsForTesting()
        await transport.handleIncomingMessage(sessionID: second, data: routerJoin(playerID: "p2"))
        #expect(await router.getBoundLandID(for: second) == landID, "the retry was refused")
        let container = try #require(await manager.getLand(landID: landID))
        #expect(await container.transportAdapter.isJoined(sessionID: second))
        #expect(await container.keeper.currentState().players == [PlayerID("p2"): "Joined"])
    }

    /// `performJoin` takes a prebuilt session and an `AuthenticatedInfo` as two arguments. The
    /// session is the caller's assertion: the authentication isn't read for identity or
    /// eligibility (the plan's §4.7.3).
    @Test("performJoin: the prebuilt session decides who joins and whether it may take over, not the AuthenticatedInfo beside it")
    func prebuiltSessionIsAuthoritative() async throws {
        let (_, router, manager) = try await LandRouterTests().setupRouter()
        _ = router
        let landID = LandID(landType: "basic-test", instanceId: "prebuilt")
        let definition = Land("basic-test", using: RouterTestState.self) {
            Rules { OnJoin { state, ctx in state.players[ctx.playerID] = "Joined" } }
        }
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RouterTestState(), metadata: [:])
        let adapter = container.transportAdapter
        let other = AuthenticatedInfo(playerID: "b")
        func join(_ n: Int, verified: Bool) async throws -> TransportAdapter.JoinResult? {
            await adapter.onConnect(sessionID: SessionID("s\(n)"), clientID: ClientID("c\(n)"))
            return try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "a", isVerified: verified),
                clientID: ClientID("c\(n)"), sessionID: SessionID("s\(n)"), authInfo: other,
                joinResponse: testJoinResponseBuilder(landID: landID.rawValue))
        }
        #expect(try await join(1, verified: false)?.playerID == PlayerID("a"), "the join was the authentication's player, not the session's")
        // Unverified, with an authentication beside it: still a join by name.
        do {
            _ = try await join(2, verified: false)
            Issue.record("an AuthenticatedInfo beside an unverified session let it take over")
        } catch JoinError.alreadyJoined {}
        // The session's own flag is what lets it take over.
        #expect(try await join(3, verified: true)?.playerID == PlayerID("a"))
        #expect(await container.keeper.currentState().players == [PlayerID("a"): "Joined"])
    }

    @Test("Router, authenticated: a second connection with the player's token takes over")
    func routerLetsATokenTakeOver() async throws {
        let (transport, router, manager) = try await LandRouterTests().setupRouter()
        let first = SessionID("s-token-first")
        await transport.handleConnection(sessionID: first, connection: IdentityReplyConnection(), authInfo: token)
        await transport.handleIncomingMessage(sessionID: first, data: routerJoin(playerID: "p1"))
        let landID = try #require(await router.getBoundLandID(for: first))

        let second = SessionID("s-token-second")
        let connection = PathIndexReplyConnection()
        await transport.handleConnection(sessionID: second, connection: connection, authInfo: token)
        await transport.handleIncomingMessage(sessionID: second, data: routerJoin(playerID: "p1"))
        guard case .joinResponse(let payload) = try await reply(connection).payload else {
            Issue.record("the token's join was refused")
            return
        }
        #expect(payload.success)
        #expect(await router.getBoundLandID(for: second) == landID)
        let container = try #require(await manager.getLand(landID: landID))
        #expect(await container.transportAdapter.isJoined(sessionID: second))
        #expect(await container.keeper.currentState().players == [PlayerID("p1"): "Joined"])
    }

    // "Legacy adapter join, no authentication: a second connection naming a joined player gets
    // JOIN_ALREADY_JOINED" retired with the adapter's join frame (#1333 PR C, D1); "Router, no
    // authentication: a second connection naming a joined player gets JOIN_ALREADY_JOINED" covers it.
}

// MARK: - A connect replaces the cached authentication (#1159)

/// The adapter and the router each cache a session's authentication by session ID. A connect
/// writes what it carried, nil included: a connection that reuses an ID (a transport must not,
/// and the stock one refuses it; this is for one that does) never inherits the identity an
/// earlier connection had under that ID. With #1097 step 6 an inherited identity would also be
/// a verified one.
@Suite("A connect replaces the authentication cached for its session ID (#1159)", .timeLimit(.minutes(2)), .joinBudgetOff)
struct ConnectReplacesCachedAuthenticationTests {
    private func makeAdapter() async -> (LandKeeper<RouterTestState>, TransportAdapter) {
        let definition = Land("identity-cache", using: RouterTestState.self) { Rules {} }
        let keeper = LandKeeper<RouterTestState>(definition: definition, initialState: RouterTestState())
        let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "identity-cache")
        // Bound as a host binds it: without the keeper's binding a join with a JoinResponse
        // builder silently takes the not-in-turn path (#1333).
        await keeper.setTransport(adapter)
        return (keeper, adapter)
    }

    @Test("Adapter: a connect with no authentication, on an ID an authenticated connection used, doesn't get that connection's player")
    func adapterConnectWithoutAuthenticationClearsTheCache() async throws {
        let (keeper, adapter) = await makeAdapter()
        let session = SessionID("s-reused")
        await adapter.onConnect(sessionID: session, clientID: ClientID("c-old"), authInfo: AuthenticatedInfo(playerID: "old"))
        await adapter.onConnect(sessionID: session, clientID: ClientID("c-new"), authInfo: nil)

        let named = await adapter.preparePlayerSession(sessionID: session, clientID: ClientID("c-new"), requestedPlayerID: "new", deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(named.playerID == "new", "\(named)")
        #expect(!named.isVerified)
        let guest = await adapter.preparePlayerSession(sessionID: session, clientID: ClientID("c-new"), requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(guest.playerID != "old", "\(guest)")
        #expect(guest.isGuest)
        #expect(!guest.isVerified)
        await keeper.forceShutdown()
    }

    /// The cache across a disconnect: an authenticated connection joins and disconnects, and a
    /// connection with no authentication reuses its ID. The disconnect clears the cache (read
    /// before the next connect, which would replace it anyway), and neither the new connection's
    /// named join nor its guest join gets the first connection's player or is verified. (The
    /// rows above have no disconnect between their two connects.)
    @Test("Adapter: after an authenticated connection joined and disconnected, a connect with no authentication on its ID doesn't get its player")
    func adapterDisconnectThenConnectWithoutAuthentication() async throws {
        let (keeper, adapter) = await makeAdapter()
        let session = SessionID("s-reused-after-leave")
        let oldClient = ClientID("c-old"), newClient = ClientID("c-new")
        await adapter.onConnect(sessionID: session, clientID: oldClient, authInfo: AuthenticatedInfo(playerID: "old"))
        let first = await adapter.preparePlayerSession(sessionID: session, clientID: oldClient, requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(first.playerID == "old" && first.isVerified, "the control: the connection's own authentication, \(first)")
        let joined = try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
            playerSession: first, clientID: oldClient, sessionID: session, authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound)))
        #expect(joined.completedInTurn, "the join took the not-in-turn path")
        #expect(await adapter.getPlayerID(for: session) == PlayerID("old"))
        await adapter.onDisconnect(sessionID: session, clientID: oldClient)
        #expect(!(await adapter.isJoined(sessionID: session)), "the disconnect didn't end the join")
        // The disconnect clears the cache by itself: read before any connect replaces it.
        let afterDisconnect = await adapter.preparePlayerSession(sessionID: session, clientID: newClient, requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(afterDisconnect.playerID != "old", "the disconnect left the authentication cached: \(afterDisconnect)")
        #expect(!afterDisconnect.isVerified)

        await adapter.onConnect(sessionID: session, clientID: newClient, authInfo: nil)
        let named = await adapter.preparePlayerSession(sessionID: session, clientID: newClient, requestedPlayerID: "new", deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(named.playerID == "new", "\(named)")
        #expect(!named.isVerified)
        let guest = await adapter.preparePlayerSession(sessionID: session, clientID: newClient, requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(guest.playerID != "old", "\(guest)")
        #expect(guest.isGuest)
        #expect(!guest.isVerified)
        await keeper.forceShutdown()
    }

    @Test("Adapter: a connect with another player's authentication replaces the cached one")
    func adapterConnectWithOtherAuthenticationReplacesTheCache() async throws {
        let (keeper, adapter) = await makeAdapter()
        let session = SessionID("s-reused")
        await adapter.onConnect(sessionID: session, clientID: ClientID("c-old"), authInfo: AuthenticatedInfo(playerID: "old"))
        await adapter.onConnect(sessionID: session, clientID: ClientID("c-new"), authInfo: AuthenticatedInfo(playerID: "other"))
        let prepared = await adapter.preparePlayerSession(sessionID: session, clientID: ClientID("c-new"), requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(prepared.playerID == "other")
        #expect(prepared.isVerified)
        await keeper.forceShutdown()
    }


    /// The router's cache: the first connection under the ID carried a token and didn't join.
    /// The second carries none and names another player. With the cached token it would be
    /// refused as naming a player other than the token's (`JOIN_PLAYER_MISMATCH`).
    @Test("Router: a connection with no authentication, on an ID a token's connection used, joins as the player it names")
    func routerConnectWithoutAuthenticationClearsTheCache() async throws {
        let (_, router, manager) = try await LandRouterTests().setupRouter()
        let session = SessionID("s-router-reused")
        await router.onConnect(sessionID: session, clientID: ClientID("c-old"), authInfo: AuthenticatedInfo(playerID: "old"))
        // The same ID connects again, as a transport that reuses IDs would report it.
        await router.onConnect(sessionID: session, clientID: ClientID("c-new"), authInfo: nil)
        await router.onMessage(routerJoin(playerID: "new"), from: session)
        let landID = try #require(await router.getBoundLandID(for: session), "the second connection's join was refused")
        let container = try #require(await manager.getLand(landID: landID))
        #expect(await container.keeper.currentState().players == [PlayerID("new"): "Joined"])
        #expect(await container.transportAdapter.membershipSessionIDs(for: PlayerID("new")) == [session])
    }

    /// What this fix doesn't change: while the first connection is still joined under the ID,
    /// the router runs no second join for it ("already joined session"), so the second
    /// connection gets neither the old player nor a new one. Reusing an ID that is still in
    /// use isn't a reconnect (a transport must not do it).
    @Test("Router: while the first connection is still joined under the ID, a second connection's join isn't run")
    func routerRunsNoSecondJoinOnAJoinedID() async throws {
        let (_, router, manager) = try await LandRouterTests().setupRouter()
        let session = SessionID("s-router-joined")
        await router.onConnect(sessionID: session, clientID: ClientID("c-old"), authInfo: AuthenticatedInfo(playerID: "old"))
        await router.onMessage(routerJoin(playerID: nil), from: session)
        let landID = try #require(await router.getBoundLandID(for: session))
        let container = try #require(await manager.getLand(landID: landID))
        await router.onConnect(sessionID: session, clientID: ClientID("c-new"), authInfo: nil)
        await router.onMessage(routerJoin(playerID: "new"), from: session)
        #expect(await container.keeper.currentState().players == [PlayerID("old"): "Joined"])
    }
}

// MARK: - A reused ID while the earlier connection's disconnect is still on its way (#1159)

/// What CanJoin saw, by land: the session's player and whether it was verified.
private enum ReuseAdmissions {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [String]] = [:]

    static func note(_ landID: String, _ session: PlayerSession) {
        lock.withLock { seen[landID, default: []].append("\(session.playerID):\(session.isVerified ? "verified" : "unverified")") }
    }

    static func seen(_ landID: String) -> [String] { lock.withLock { seen[landID] ?? [] } }
}

/// A connection that logs the join replies and closes the server sent it.
private actor ReuseConnection: WebSocketConnection {
    let name: String
    let log: EventLog

    init(_ name: String, _ log: EventLog) {
        self.name = name
        self.log = log
    }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data) else { return }
        switch message.payload {
        case .joinResponse(let payload): log.append("\(name) join \(payload.success ? "ok" : "failed") \(payload.playerID ?? "-")")
        case .error(let payload): log.append("\(name) error \(payload.code)")
        case .actionResponse(let payload): log.append("\(name) action \(payload.requestID)")
        default: break
        }
    }

    func close() async throws { log.append("\(name) close") }

    func close(with close: SessionClose) async throws { log.append("\(name) close \(close.code)") }
}

private func reuseJoin(_ instance: String, playerID: String?) -> Data {
    try! JSONEncoder().encode(TransportMessage.join(
        requestID: "join-\(playerID ?? "none")", landType: "reuse", landInstanceId: instance,
        playerID: playerID, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
    ))
}

private func reuseRouter(authenticating: Bool, withAction: Bool = false) async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandManager<RouterTestState>) {
    let transport = WebSocketTransport()
    let registry = try LandTypeRegistry<RouterTestState>(
        landFactory: { _, _ in
            Land("reuse", using: RouterTestState.self) {
                Rules {
                    // An action whose resolver waits on its key's gate (the #1625 PR C row).
                    HandleAction(HostRemovalPendingAction.self).prepare { _, action, _ in
                        HostRemovalPendingResolver(key: action.key)
                    } apply: { _, _, _, _ in HostRemovalPendingReply(ok: true) }
                    CanJoin { _, session, ctx in
                        ReuseAdmissions.note(ctx.landID, session)
                        return .allow
                    }
                    OnJoin { state, ctx in state.players[ctx.playerID] = ctx.sessionID.rawValue }
                    OnLeave { state, ctx in state.players.removeValue(forKey: ctx.playerID) }
                }
            }
        },
        initialStateFactory: { _, _ in RouterTestState() }
    )
    let manager = LandManager<RouterTestState>(
        landFactory: { registry.getLandDefinition(landType: $0.landType, landID: $0) },
        initialStateFactory: { registry.initialStateFactory($0.landType, $0) },
        transport: transport
    )
    let router = LandRouter<RouterTestState>(landManager: manager, landTypeRegistry: registry, transport: transport, authenticatesPlayers: authenticating, allowAutoCreateOnJoin: true)
    await transport.setDelegate(router)
    return (transport, router, manager)
}

@Suite("A reused session ID never joins as the earlier connection's player (#1159)", .timeLimit(.minutes(2)), .joinBudgetOff)
struct ReusedIDWhileTheOldDisconnectIsInFlightTests {
    /// The router ends a session in its own segment and forwards the adapter's disconnect from
    /// a Task. A transport that reuses the ID can connect and join in between. The forward is
    /// held before it reaches the adapter; the same ID connects with no authentication and
    /// joins. `authenticating`: the land authenticates players, so the join names no player.
    @Test("With the old connection's disconnect still on its way, an unauthenticated join on the same ID isn't admitted, and the old player then leaves cleanly", arguments: [true, false])
    func joinBeforeTheForwardedDisconnect(authenticating: Bool) async throws {
        let (transport, router, manager) = try await reuseRouter(authenticating: authenticating)
        let instance = "held-\(authenticating)-\(UUID().uuidString)"
        let atForward = TestGate(), forwarded = TestGate()
        forwarded.open()
        defer { atForward.open() }
        await router.installHolds { point in
            switch point {
            case .disconnectForwarding: await atForward.arrive()
            case .disconnectForwarded: await forwarded.arrive()
            default: break
            }
        }
        let log = EventLog()
        let s = SessionID("s-\(instance)")
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("first", log), authInfo: AuthenticatedInfo(playerID: "old"))
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: nil))
        try #require(await log.waitFor("first join ok old"), "\(log.events)")
        let landID = try #require(await router.getBoundLandID(for: s))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter

        await transport.handleDisconnection(sessionID: s)
        try #require(await atForward.waitForArrivals(1), "the forward never reached its hold")
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("second", log), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: authenticating ? nil : "new"))
        // The refusal's own reply, so the log is read after the second connection was answered.
        #expect(await log.waitFor { $0.contains { $0.hasPrefix("second error") } }, "the refused join was never answered: \(log.events)")

        // Before the old disconnect ran: the ID is still the old connection's membership in the
        // adapter, the second connection got no join reply, and CanJoin never saw a second
        // session for this land.
        #expect(await adapter.membershipSessionIDs(for: PlayerID("old")) == [s], "control: the old membership stands until its disconnect runs")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("new")).isEmpty)
        #expect(!log.events.contains { $0.hasPrefix("second join ok") }, "\(log.events)")
        #expect(ReuseAdmissions.seen(landID.stringValue) == ["old:verified"], "CanJoin saw \(ReuseAdmissions.seen(landID.stringValue))")
        #expect(await land.keeper.currentState().players == [PlayerID("old"): s.rawValue], "control: the old player's leave hasn't run")

        // The old disconnect runs: it ends the old connection's membership and nothing else.
        atForward.open()
        try #require(await forwarded.waitForArrivals(1), "the forward never finished")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("old")).isEmpty)
        #expect(await land.keeper.playerCount() == 0, "the old player stayed in the land with no session")
        #expect(await land.keeper.currentState().players.isEmpty)
        #expect(await router.getBoundLandID(for: s) == nil, "the router kept the ID bound")
        #expect(await !adapter.isJoined(sessionID: s))
        await land.keeper.forceShutdown()
    }

    /// The router's call for a session takes the router's value as the session's
    /// authentication, nil included. The adapter's own cache for the ID still holds the earlier
    /// connection's token until that connection's disconnect runs there.
    @Test("The router's session preparation doesn't fall back to the adapter's cached authentication")
    func routersPreparationTakesItsOwnValue() async throws {
        let (transport, router, manager) = try await reuseRouter(authenticating: false)
        let instance = "prepare-\(UUID().uuidString)"
        let log = EventLog()
        let s = SessionID("s-\(instance)")
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("first", log), authInfo: AuthenticatedInfo(playerID: "old"))
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: nil))
        try #require(await log.waitFor("first join ok old"))
        let boundID = try #require(await router.getBoundLandID(for: s))
        let land = try #require(await manager.getLand(landID: boundID))
        let adapter = land.transportAdapter
        // Control: the adapter's cache holds the token (written at the join's registration).
        let cached = await adapter.preparePlayerSession(sessionID: s, clientID: ClientID("c"), requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: true)
        #expect(cached.playerID == "old" && cached.isVerified, "control: \(cached)")
        let named = await adapter.preparePlayerSession(sessionID: s, clientID: ClientID("c"), requestedPlayerID: "new", deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: false)
        #expect(named.playerID == "new" && !named.isVerified, "\(named)")
        let unnamed = await adapter.preparePlayerSession(sessionID: s, clientID: ClientID("c"), requestedPlayerID: nil, deviceID: nil, metadata: nil, authInfo: nil, fallsBackToCachedAuthInfo: false)
        #expect(unnamed.playerID != "old" && unnamed.isGuest && !unnamed.isVerified, "\(unnamed)")
        await land.keeper.forceShutdown()
    }

    /// The same window on a transport that reports no connection generation: nothing tells the
    /// two connections apart, but the adapter still has the ID bound to the old player, so the
    /// second connection's join, as another player, is refused at its start (#1469,
    /// `JOIN_ALREADY_JOINED`; the client retries after the old session ends). Before #1469 it was
    /// admitted, and after the old disconnect both players stayed in the keeper with no session
    /// behind either (#1040's limit for this window). Now only the old player is there, and its
    /// disconnect leaves it. This row drives the router directly, so the refusal's reply isn't
    /// on a connection; the answer is pinned by `JoinAsAnotherPlayerRefusalTests`.
    @Test("With no connection generation, a join on the reused ID as another player before the old disconnect ran is refused, and the old player then leaves", arguments: [nil, "new"] as [String?])
    func joinBeforeTheForwardedDisconnectWithoutGenerations(requested: String?) async throws {
        let (_, router, manager) = try await reuseRouter(authenticating: false)
        let instance = "nogen-\(requested ?? "none")-\(UUID().uuidString)"
        let atForward = TestGate()
        defer { atForward.open() }
        await router.installHolds { point in
            if case .disconnectForwarding = point { await atForward.arrive() }
        }
        let s = SessionID("s-\(instance)")
        await router.onConnect(sessionID: s, clientID: ClientID("c-old"), authInfo: AuthenticatedInfo(playerID: "old"))
        await router.onMessage(reuseJoin(instance, playerID: nil), from: s)
        let landID = try #require(await router.getBoundLandID(for: s))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter
        try #require(ReuseAdmissions.seen(landID.stringValue) == ["old:verified"])
        await router.onDisconnect(sessionID: s, clientID: ClientID("c-old"))
        try #require(await atForward.waitForArrivals(1), "the forward never reached its hold")
        await router.onConnect(sessionID: s, clientID: ClientID("c-new"), authInfo: nil)
        await router.onMessage(reuseJoin(instance, playerID: requested), from: s)
        // Refused at the adapter's join start: CanJoin never saw the second session, and the
        // router doesn't bind it.
        #expect(ReuseAdmissions.seen(landID.stringValue) == ["old:verified"], "CanJoin saw \(ReuseAdmissions.seen(landID.stringValue))")
        #expect(await router.getBoundLandID(for: s) == nil, "the router bound the refused join")
        #expect(await land.keeper.currentState().players == [PlayerID("old"): s.rawValue], "control: the old player's leave hasn't run")
        atForward.open()
        await router.waitForDisconnectForwardsForTesting()
        // The old disconnect ends the old player, and nothing is left behind.
        #expect(await land.keeper.playerCount() == 0, "a player stayed in the land with no session")
        #expect(await land.keeper.currentState().players.isEmpty)
        #expect(await adapter.membershipSessionIDs(for: PlayerID("old")).isEmpty)
        #expect(await !adapter.isJoined(sessionID: s))
        await land.keeper.forceShutdown()
    }

    /// The silent form of the router's cache defect: a join that names no player after an
    /// unauthenticated reconnect. On the old code it joined as the token's player, verified,
    /// with no error at all.
    @Test("A connection with no authentication on an ID a token's connection used: a join with no player ID is a guest, unverified; a named one is unverified", arguments: [nil, "new"] as [String?])
    func reconnectWithoutAuthenticationIsUnverified(requested: String?) async throws {
        let (_, router, manager) = try await reuseRouter(authenticating: false)
        let instance = "silent-\(requested ?? "none")-\(UUID().uuidString)"
        let s = SessionID("s-\(instance)")
        await router.onConnect(sessionID: s, clientID: ClientID("c-old"), authInfo: AuthenticatedInfo(playerID: "old"))
        await router.onConnect(sessionID: s, clientID: ClientID("c-new"), authInfo: nil)
        await router.onMessage(reuseJoin(instance, playerID: requested), from: s)
        let landID = try #require(await router.getBoundLandID(for: s), "the join was refused")
        let land = try #require(await manager.getLand(landID: landID))
        let seen = ReuseAdmissions.seen(landID.stringValue)
        #expect(seen.count == 1 && seen.first?.hasSuffix(":unverified") == true, "CanJoin saw \(seen)")
        #expect(seen.first?.hasPrefix("old:") == false, "CanJoin saw \(seen)")
        if let requested { #expect(seen == ["\(requested):unverified"]) }
        #expect(await land.keeper.currentState().players[PlayerID("old")] == nil)
        #expect(await land.keeper.playerCount() == 1)
        await land.keeper.forceShutdown()
    }
}

#if DEBUG
extension ReusedIDWhileTheOldDisconnectIsInFlightTests {
    /// #1625 PR C (Review on P12): after a server end (a host removal's retire:
    /// `endServerClosedSession` unbinds the session and marks it ended, 4018), that connection's
    /// own disconnect ends the session's actions again, by ID (`endSessionOwnState`), from the
    /// router's forward Task. It can't reach a newer session under the ID:
    /// - `evicted == false`: the ended mark stands, and a join on the ID is stale
    ///   (`staleJoinAttempt`: `endedSessions.contains(sessionID)`, TransportAdapter.swift; a
    ///   reconnect takes a fresh ID, #652). Mutant: drop that check; the ID joins.
    /// - `evicted == true` (capacity 1, another session ended): the join is admitted and has an
    ///   action in flight; the old forward carries the old connection's generation, and
    ///   `disconnectDetach`'s #911 check returns before `endSessionOwnState`. The new session and
    ///   its action stay live. Mutant: drop the #911 check; the old disconnect ends them.
    /// (A transport that calls the adapter directly holds the ID until its delegate's disconnect
    /// returns, `WebSocketTransport.isHeld`, so no rejoin can come between there.)
    @Test("An old connection's late disconnect after a server end can't end the same ID's newer session", arguments: [false, true])
    func lateDisconnectAfterAServerEnd(evicted: Bool) async throws {
        let (transport, router, manager) = try await reuseRouter(authenticating: false, withAction: true)
        let instance = "server-end-\(evicted)-\(UUID().uuidString)"
        let atForward = TestGate(), forwarded = TestGate()
        forwarded.open()
        defer { atForward.open() }
        await router.installHolds { point in
            switch point {
            case .disconnectForwarding: await atForward.arrive()
            case .disconnectForwarded: await forwarded.arrive()
            default: break
            }
        }
        let log = EventLog()
        let s = SessionID("s-\(instance)")
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("first", log), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: "old"))
        try #require(await log.waitFor("first join ok old"), "\(log.events)")
        let landID = try #require(await router.getBoundLandID(for: s))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter
        if evicted { await adapter.setEndedSessionCapacityForTesting(1) }

        // The server's end: the host removes the player's entry, the adapter retires the session
        // (`endServerClosedSession`: unbound, 4018), the transport closes it and reports its
        // disconnect, which the router forwards from a Task (held).
        let generation = try #require(await land.keeper.entryGenerationForRetireTests(PlayerID("old")), "control: no keeper entry")
        try await land.keeper.leaveEntry(playerID: PlayerID("old"), generation: generation)
        try #require(await atForward.waitForArrivals(1), "the forward never reached its hold")
        #expect(await adapter.sessionsRemovedByHost == 1, "control: the removal didn't retire the session")
        // The socket's own close callback confirms the server's close: the transport frees the ID.
        await transport.handleDisconnection(sessionID: s)
        if evicted {
            // Another session's end evicts the ID's ended mark.
            await adapter.endAndCloseSessionForTesting(SessionID("another-\(instance)"), code: 4010)
            try #require(await !adapter.endedSessionsContainForRetireTests(s), "control: the ID's ended mark wasn't evicted")
        } else {
            try #require(await adapter.endedSessionsContainForRetireTests(s), "control: the server's end left no ended mark")
        }
        _ = await transport.handleConnection(sessionID: s, connection: ReuseConnection("second", log), authInfo: nil)
        await transport.handleIncomingMessage(sessionID: s, data: reuseJoin(instance, playerID: "new"))
        guard evicted else {
            // The ended mark refuses the ID while the old disconnect is in flight.
            #expect(await log.waitFor { $0.contains { $0.hasPrefix("second error") } }, "the rejoin was never answered: \(log.events)")
            #expect(!log.events.contains { $0.hasPrefix("second join ok") }, "the ID joined while its ended mark stood: \(log.events)")
            atForward.open()
            try #require(await forwarded.waitForArrivals(1), "the forward never finished")
            await land.keeper.forceShutdown()
            return
        }
        try #require(await log.waitFor("second join ok new"), "\(log.events)")
        let key = HostRemovalActionGates.freshKey()
        let resolver = HostRemovalActionGates.gate(key)
        defer { resolver.open() }
        let envelope = ActionEnvelope(typeIdentifier: String(describing: HostRemovalPendingAction.self),
                                      payload: AnyCodable(HostRemovalPendingAction(key: key)))
        await transport.handleIncomingMessage(sessionID: s, data: try JSONEncoder().encode(TransportMessage.action(requestID: "y", action: envelope)))
        try #require(await withinHangBound { await resolver.waitForArrivals(1) }, "control: the new session's action never started")

        // The old disconnect runs, with the old connection's generation.
        atForward.open()
        try #require(await forwarded.waitForArrivals(1), "the forward never finished")
        #expect(await adapter.isJoined(sessionID: s), "the old disconnect ended the new session")
        resolver.open()
        #expect(await log.waitFor("second action y"), "the new session's action wasn't answered: \(log.events)")
        #expect(!log.events.contains { $0.hasPrefix("second close") }, "\(log.events)")
        await land.keeper.forceShutdown()
    }
}
#endif
