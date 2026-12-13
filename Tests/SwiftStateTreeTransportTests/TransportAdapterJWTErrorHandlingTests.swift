// Tests/SwiftStateTreeTransportTests/TransportAdapterJWTErrorHandlingTests.swift
//
// Tests for JWT error handling and edge cases

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

// MARK: - Test State

@StateNodeBuilder
struct JWTErrorTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
}

// MARK: - Tests

@Test("Join request fails when JWT validation is required but authInfo is missing")
func testJoinFailsWithoutAuthInfoWhenRequired() async throws {
    // Arrange
    let definition = Land(
        "jwt-error-test",
        using: JWTErrorTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { JWTErrorTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")

    // Act: Connect without authInfo (simulating guest mode or no JWT)
    await h.connect(sessionID, clientID: clientID, authInfo: nil)

    // Act: Send join request
    let joinRequest = TransportMessage.join(
        requestID: "join-1",
        landID: "jwt-error-test",
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData = try JSONEncoder().encode(joinRequest)
    await h.send(joinData, from: sessionID)


    // Assert: Should use guest session (not fail)
    // Note: With guest mode, this should succeed using createGuestSession
    let joined = await adapter.isJoined(sessionID: sessionID)
    #expect(joined == true, "Join should succeed using guest session when no authInfo")

    let state = await keeper.currentState()
    let guestPlayerID = PlayerID(sessionID.rawValue)
    #expect(state.players[guestPlayerID] == "Joined", "Should have a guest player entry")
}

@Test("JWT payload cleared on disconnect (error handling)")
func testJWTPayloadClearedOnDisconnectWithReconnect() async throws {
    // Arrange
    let definition = Land(
        "jwt-error-test",
        using: JWTErrorTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { JWTErrorTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")

    // Act: Connect with JWT payload
    let authInfo = AuthenticatedInfo(
        playerID: "player-jwt-123",
        deviceID: "device-456",
        metadata: ["username": "alice"]
    )
    await h.connect(sessionID, clientID: clientID, authInfo: authInfo)

    // Act: Disconnect
    await h.disconnect(sessionID)

    // Act: Reconnect without JWT payload
    await h.connect(sessionID, clientID: clientID, authInfo: nil)

    // Act: Send join request
    let joinRequest = TransportMessage.join(
        requestID: "join-1",
        landID: "jwt-error-test",
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData = try JSONEncoder().encode(joinRequest)
    await h.send(joinData, from: sessionID)


    // Assert: Should use guest session (JWT payload was cleared)
    let state = await keeper.currentState()
    let jwtPlayerID = PlayerID("player-jwt-123")
    #expect(state.players[jwtPlayerID] == nil, "JWT player should not be in state after disconnect")

    let guestPlayerID = PlayerID(sessionID.rawValue)
    #expect(state.players[guestPlayerID] != nil, "Should have one guest player after reconnection")
}

// "Join request with mismatched landID is rejected (JWT suite)" retired with the adapter's join frame (#1333 PR C, D1):
// the router routes a join by its land type, so a join naming another land never reaches this
// land's adapter; LandRouterTests' "Join non-existent instance returns error when
// allowAutoCreateOnJoin is false" covers a join the router can't route.

@Test("Multiple join requests from same session are rejected")
func testDuplicateJoinRequests() async throws {
    // Arrange
    let definition = Land(
        "jwt-error-test",
        using: JWTErrorTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { JWTErrorTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")

    // Act: Connect
    await h.connect(sessionID, clientID: clientID, authInfo: nil)

    // Act: Send first join request
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landID: "jwt-error-test",
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: sessionID)


    // Act: Send second join request (duplicate)
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landID: "jwt-error-test",
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    await h.send(joinData2, from: sessionID)


    // Assert: Should only have one player (first join succeeded, second rejected)
    let state = await keeper.currentState()
    #expect(state.players.count == 1, "Should only have one player after duplicate join requests")
}
