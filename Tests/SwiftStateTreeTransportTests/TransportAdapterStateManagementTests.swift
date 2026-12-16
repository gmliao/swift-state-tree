// Tests/SwiftStateTreeTransportTests/TransportAdapterStateManagementTests.swift
//
// Tests for state management consistency - verifying computed properties and state synchronization

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

// MARK: - Test State

@StateNodeBuilder
struct StateManagementTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0

    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
}

// MARK: - Tests

@Test("Connected sessions computed property correctly reflects connected but not joined sessions")
func testConnectedSessionsComputedProperty() async throws {
    // Arrange
    let definition = Land(
        "state-management-test",
        using: StateManagementTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    let transport = WebSocketTransport()
    let keeper = LandKeeper<StateManagementTestState>(
        definition: definition,
        initialState: StateManagementTestState()
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "state-management-test"
    )
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)

    let session1 = SessionID("sess-1")
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")

    // Act: Connect two sessions
    await adapter.onConnect(sessionID: session1, clientID: client1)
    await adapter.onConnect(sessionID: session2, clientID: client2)

    // Assert: Both should be connected but not joined
    let connected1 = await adapter.isConnected(sessionID: session1)
    let connected2 = await adapter.isConnected(sessionID: session2)
    let joined1 = await adapter.isJoined(sessionID: session1)
    let joined2 = await adapter.isJoined(sessionID: session2)

    #expect(connected1, "Session 1 should be connected")
    #expect(connected2, "Session 2 should be connected")
    #expect(!joined1, "Session 1 should not be joined")
    #expect(!joined2, "Session 2 should not be joined")
}

@Test("Joined sessions computed property correctly reflects joined sessions", .joinBudgetOff)
func testJoinedSessionsComputedProperty() async throws {
    // Arrange
    let definition = Land(
        "state-management-test",
        using: StateManagementTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { StateManagementTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let session1 = SessionID("sess-1")
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")

    // Act: Connect and join both sessions
    await h.connect(session1, clientID: client1)
    await h.connect(session2, clientID: client2)

    // Join session 1
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landType: "state-management-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: session1)

    // Join session 2
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landType: "state-management-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    await h.send(joinData2, from: session2)

    // Assert: Both should be joined
    #expect(await adapter.isJoined(sessionID: session1), "Session 1 should be joined")
    #expect(await adapter.isJoined(sessionID: session2), "Session 2 should be joined")
    #expect(await adapter.isConnected(sessionID: session1), "Session 1 should still be connected")
    #expect(await adapter.isConnected(sessionID: session2), "Session 2 should still be connected")
}

@Test("Session to player mapping syncs with keeper players")
func testSessionToPlayerSyncWithKeeperPlayers() async throws {
    // Arrange
    let definition = Land(
        "state-management-test",
        using: StateManagementTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { StateManagementTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let session1 = SessionID("sess-1")
    let client1 = ClientID("cli-1")

    // Act: Connect and join
    await h.connect(session1, clientID: client1)

    let joinRequest = TransportMessage.join(
        requestID: "join-1",
        landType: "state-management-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData = try JSONEncoder().encode(joinRequest)
    await h.send(joinData, from: session1)

    // Assert: Player should be in both adapter and keeper
    let playerID = await adapter.getPlayerID(for: session1)
    #expect(playerID != nil, "PlayerID should be set for session")

    let state = await keeper.currentState()
    if let pid = playerID {
        #expect(state.players[pid] == "Joined", "Player should be in keeper state")
    }
}

@Test("State query methods return correct values")
func testStateQueryMethods() async throws {
    // Arrange
    let definition = Land(
        "state-management-test",
        using: StateManagementTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { StateManagementTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let session1 = SessionID("sess-1")
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")

    // Act: Connect both, join only session1
    await h.connect(session1, clientID: client1)
    await h.connect(session2, clientID: client2)

    let joinRequest = TransportMessage.join(
        requestID: "join-1",
        landType: "state-management-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData = try JSONEncoder().encode(joinRequest)
    await h.send(joinData, from: session1)

    // Assert: Query methods should return correct values
    let connected1 = await adapter.isConnected(sessionID: session1)
    let connected2 = await adapter.isConnected(sessionID: session2)
    let joined1 = await adapter.isJoined(sessionID: session1)
    let joined2 = await adapter.isJoined(sessionID: session2)

    #expect(connected1, "Session 1 should be connected")
    // Behind the router, an unjoined connection is the router's alone: the land's adapter
    // learns of a session at its join.
    #expect(!connected2, "Session 2 isn't the land's before it joins")
    #expect(joined1, "Session 1 should be joined")
    #expect(!joined2, "Session 2 should not be joined")

    let playerID1 = await adapter.getPlayerID(for: session1)
    let playerID2 = await adapter.getPlayerID(for: session2)
    #expect(playerID1 != nil, "Session 1 should have a playerID")
    #expect(playerID2 == nil, "Session 2 should not have a playerID")

    if let pid1 = playerID1 {
        let sessions = await adapter.getSessions(for: pid1)
        #expect(sessions.contains(session1), "PlayerID should map to session1")
        #expect(sessions.count == 1, "PlayerID should map to exactly one session")
    }
}

/// The adapter's side of the mixed state the router row above can't reach: behind the router an
/// unjoined connection is the router's alone. Here the adapter heard both connects, and one
/// session joins with the router's in-turn join (a JoinResponse builder): the other stays
/// connected and unjoined beside it.
@Test("State query methods return correct values for a connected, unjoined session beside a joined one, at the adapter")
func testStateQueryMethodsMixedAtTheAdapter() async throws {
    let definition = Land(
        "state-management-test",
        using: StateManagementTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    let transport = WebSocketTransport()
    let keeper = LandKeeper<StateManagementTestState>( // keeper-entry: allow the adapter hears both connects itself, which the router never forwards (#1495 O5)
        definition: definition,
        initialState: StateManagementTestState()
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "state-management-test"
    )
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)

    let session1 = SessionID("sess-1")
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")
    let player1 = PlayerID("p1")

    await adapter.onConnect(sessionID: session1, clientID: client1)
    await adapter.onConnect(sessionID: session2, clientID: client2)
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: session1, clientID: client1, playerID: player1)

    #expect(await adapter.isConnected(sessionID: session1), "Session 1 should be connected")
    #expect(await adapter.isConnected(sessionID: session2), "Session 2 should stay connected beside the join")
    #expect(await adapter.isJoined(sessionID: session1), "Session 1 should be joined")
    #expect(!(await adapter.isJoined(sessionID: session2)), "Session 2 should not be joined")
    #expect(await adapter.getPlayerID(for: session1) == player1, "Session 1 should map to its player")
    #expect(await adapter.getPlayerID(for: session2) == nil, "Session 2 should not have a playerID")
    #expect(await adapter.getSessions(for: player1) == [session1], "The player should map to session 1 alone")
    #expect(await keeper.currentState().players == [player1: "Joined"], "The keeper's players")
    await keeper.forceShutdown()
}

@Test("State query methods remain consistent across disconnect and reconnect")
func testStateQueryMethodsAcrossReconnectLifecycle() async throws {
    let definition = Land(
        "state-management-test",
        using: StateManagementTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    let transport = WebSocketTransport()
    let keeper = LandKeeper<StateManagementTestState>(
        definition: definition,
        initialState: StateManagementTestState()
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "state-management-test"
    )
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)

    let session = SessionID("sess-reconnect")
    let firstClient = ClientID("cli-first")
    let secondClient = ClientID("cli-second")
    let player = PlayerID("p-reconnect")

    await adapter.onConnect(sessionID: session, clientID: firstClient)
    try await simulateRouterJoin(
        adapter: adapter,
        keeper: keeper,
        sessionID: session,
        clientID: firstClient,
        playerID: player
    )

    #expect(await adapter.isConnected(sessionID: session), "Session should be connected after first connect")
    #expect(await adapter.isJoined(sessionID: session), "Session should be joined after first join")
    #expect(await adapter.getPlayerID(for: session) == player, "Session should map to player after first join")
    #expect(await adapter.getSessions(for: player) == [session], "Player should map to one active session after first join")

    await adapter.onDisconnect(sessionID: session, clientID: firstClient)

    #expect(!(await adapter.isConnected(sessionID: session)), "Session should not be connected after disconnect")
    #expect(!(await adapter.isJoined(sessionID: session)), "Session should not be joined after disconnect")
    #expect(await adapter.getPlayerID(for: session) == nil, "Disconnected session should not map to player")
    #expect(await adapter.getSessions(for: player).isEmpty, "Player should not have active sessions after disconnect")

    let reconnected = SessionID("sess-reconnect-new")
    await adapter.onConnect(sessionID: reconnected, clientID: secondClient)

    #expect(await adapter.isConnected(sessionID: reconnected), "Session should be connected after reconnect")
    #expect(!(await adapter.isJoined(sessionID: reconnected)), "Reconnected session should not be joined yet")
    #expect(await adapter.getPlayerID(for: reconnected) == nil, "Reconnected session should not map to player before join")
    #expect(await adapter.getSessions(for: player).isEmpty, "Player should have no mapped sessions before rejoin")

    try await simulateRouterJoin(
        adapter: adapter,
        keeper: keeper,
        sessionID: reconnected,
        clientID: secondClient,
        playerID: player
    )

    #expect(await adapter.isConnected(sessionID: reconnected), "Session should remain connected after rejoin")
    #expect(await adapter.isJoined(sessionID: reconnected), "Session should be joined after rejoin")
    #expect(await adapter.getPlayerID(for: reconnected) == player, "Session should remap to player after rejoin")
    #expect(await adapter.getSessions(for: player) == [reconnected], "Player should map to rejoined session")
}
