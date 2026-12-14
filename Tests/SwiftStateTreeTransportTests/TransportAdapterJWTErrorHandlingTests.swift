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

// "JWT payload cleared on disconnect (error handling)" retired with the adapter's join frame
// (#1333 PR C, D1): through the router, an unjoined connect never reaches the adapter, so the
// row no longer reached the adapter's cache. JoinPlayerIdentityTests' "Adapter: a connect with no
// authentication, on an ID an authenticated connection used, doesn't get that connection's
// player" (the adapter's cache) and "Router: a connection with no authentication, on an ID a
// token's connection used, joins as the player it names" (the router's) cover it.

// "Join request with mismatched landID is rejected (JWT suite)" retired with the adapter's join frame (#1333 PR C, D1):
// the adapter's land-ID check ran on that frame only. A router join names a land type, and the
// router has no refusal of a land type it doesn't serve yet: its registry only asserts that the
// factory's definition matches (LandTypeRegistry.getLandDefinition). That gap is the router's,
// tracked on its own; no row here pins it.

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
    let connection = await h.connect(sessionID, clientID: clientID, authInfo: nil)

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
    // The first join completes (its flip) before the duplicate: a joined session's duplicate.
    await h.settle()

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
    await h.settle()
    #expect(await connection.errorCodes == [ErrorCode.joinAlreadyJoined.rawValue], "the duplicate's answer")

    // Assert: Should only have one player (first join succeeded, second rejected)
    let state = await keeper.currentState()
    #expect(state.players.count == 1, "Should only have one player after duplicate join requests")
}
