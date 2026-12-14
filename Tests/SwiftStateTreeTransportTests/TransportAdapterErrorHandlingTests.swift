// Tests/SwiftStateTreeTransportTests/TransportAdapterErrorHandlingTests.swift
//
// Tests for error handling and rollback mechanisms

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

// MARK: - Test State

@StateNodeBuilder
struct ErrorHandlingTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]

    @Sync(.broadcast)
    var maxPlayers: Int = 2
}

// MARK: - Mock Transport that can fail (not used in current tests, but kept for future use)

// MARK: - Tests

@Test("Join failure rolls back sessionToPlayer", .joinBudgetOff)
func testJoinFailureRollback() async throws {
    // Arrange: Create a Land that denies join after first player
    let definition = Land(
        "error-handling-test",
        using: ErrorHandlingTestState.self
    ) {
        Rules {
            CanJoin { state, session, ctx in
                if state.players.count >= state.maxPlayers {
                    return .deny(reason: "Room is full")
                }
                return .allow
            }

            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { ErrorHandlingTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let session1 = SessionID("sess-1")
    let session2 = SessionID("sess-2")
    let client1 = ClientID("cli-1")
    let client2 = ClientID("cli-2")

    // Act: Join first player (should succeed)
    await h.connect(session1, clientID: client1)
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: session1)

    // Act: Join second player (should succeed)
    await h.connect(session2, clientID: client2)
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    await h.send(joinData2, from: session2)

    // Act: Try to join third player (should be denied)
    let session3 = SessionID("sess-3")
    let client3 = ClientID("cli-3")
    await h.connect(session3, clientID: client3)
    let joinRequest3 = TransportMessage.join(
        requestID: "join-3",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData3 = try JSONEncoder().encode(joinRequest3)
    await h.send(joinData3, from: session3)

    // Assert: Third session should not be joined
    let joined3 = await adapter.isJoined(sessionID: session3)
    #expect(!joined3, "Session 3 should not be joined after denial")

    // Assert: First two sessions should still be joined
    let joined1 = await adapter.isJoined(sessionID: session1)
    let joined2 = await adapter.isJoined(sessionID: session2)
    #expect(joined1, "Session 1 should still be joined")
    #expect(joined2, "Session 2 should still be joined")

    // Assert: State should only have 2 players
    let state = await keeper.currentState()
    #expect(state.players.count == 2, "State should have exactly 2 players")
}

@Test("Duplicate join request is handled correctly")
func testDuplicateJoinRequest() async throws {
    // Arrange
    let definition = Land(
        "error-handling-test",
        using: ErrorHandlingTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { ErrorHandlingTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let session1 = SessionID("sess-1")
    let client1 = ClientID("cli-1")

    // Act: Connect and join
    let connection1 = await h.connect(session1, clientID: client1)
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: session1)
    // The first join completes (its flip) before the duplicate: a joined session's duplicate.
    await h.settle()

    // Act: Try to join again (duplicate)
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    await h.send(joinData2, from: session1)
    await h.settle()
    #expect(await connection1.errorCodes == [ErrorCode.joinAlreadyJoined.rawValue], "the duplicate's answer")

    // Assert: Should still be joined (only once)
    let joined1 = await adapter.isJoined(sessionID: session1)
    #expect(joined1, "Session 1 should still be joined")

    // Assert: State should only have 1 player
    let state = await keeper.currentState()
    #expect(state.players.count == 1, "State should have exactly 1 player")
}

@Test("Join after disconnect maintains state consistency")
func testJoinAfterDisconnect() async throws {
    // Arrange
    let definition = Land(
        "error-handling-test",
        using: ErrorHandlingTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }

            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
            }
        }
    }

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone). The
    // rejoin is a new session ID (the transport refuses an ID in use, #1159), so the guest's
    // player is the client's: the rejoin is the same guest, and an entry the leave left behind
    // would refuse it (the land doesn't take over by name).
    let h = try await RouterJoinHarness.make(
        definition,
        initialState: { ErrorHandlingTestState() },
        createGuestSession: { _, clientID in PlayerSession(playerID: "guest-\(clientID.rawValue)") }
    )
    let keeper = h.keeper, adapter = h.adapter

    let session1 = SessionID("sess-1")
    let client1 = ClientID("cli-1")
    let guest = PlayerID("guest-cli-1")

    // Act: Connect, join, disconnect
    await h.connect(session1, clientID: client1)
    let joinRequest1 = TransportMessage.join(
        requestID: "join-1",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData1 = try JSONEncoder().encode(joinRequest1)
    await h.send(joinData1, from: session1)
    // The disconnect's subject is a completed join: its flip, JoinResponse and firstSync.
    await h.settle()

    // Verify joined
    let joined1Before = await adapter.isJoined(sessionID: session1)
    #expect(joined1Before, "Session 1 should be joined")
    #expect(await adapter.getPlayerID(for: session1) == guest, "Session 1 should join as the client's guest")

    // Disconnect: waits for the router's forward and the adapter's leave.
    await h.disconnect(session1)

    // Verify not joined
    let joined1After = await adapter.isJoined(sessionID: session1)
    #expect(!joined1After, "Session 1 should not be joined after disconnect")

    // Act: Reconnect and rejoin, as the same guest
    let session1Rejoin = SessionID("sess-1-rejoin")
    let rejoinConnection = await h.connect(session1Rejoin, clientID: client1)
    let joinRequest2 = TransportMessage.join(
        requestID: "join-2",
        landType: "error-handling-test",
            landInstanceId: nil,
        playerID: nil,
        deviceID: nil,
        metadata: nil
    )
    let joinData2 = try JSONEncoder().encode(joinRequest2)
    await h.send(joinData2, from: session1Rejoin)
    await h.settle()

    // Assert: Should be joined again, as the same guest, with no error answered
    #expect(await rejoinConnection.errorCodes.isEmpty, "The rejoin was answered with an error")
    let joined1Rejoin = await adapter.isJoined(sessionID: session1Rejoin)
    #expect(joined1Rejoin, "Session 1 should be joined after rejoin")
    #expect(await adapter.getPlayerID(for: session1Rejoin) == guest, "The rejoin should be the same guest")
    #expect(await adapter.getSessions(for: guest) == [session1Rejoin], "The guest's sessions after rejoin")

    // Assert: State should have the player, once
    let state = await keeper.currentState()
    #expect(state.players == [guest: "Joined"], "Player should be in state after rejoin, alone")
}

// "Join request with mismatched landID is rejected" retired with the adapter's join frame (#1333 PR C, D1):
// the adapter's land-ID check ran on that frame only. A router join names a land type, and the
// router has no refusal of a land type it doesn't serve yet: its registry only asserts that the
// factory's definition matches (LandTypeRegistry.getLandDefinition). That gap is the router's,
// tracked on its own; no row here pins it.

