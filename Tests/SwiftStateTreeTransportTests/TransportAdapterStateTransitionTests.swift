// Tests/SwiftStateTreeTransportTests/TransportAdapterStateTransitionTests.swift
//
// Tests for state transitions - all transition paths

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

// MARK: - Test State

@StateNodeBuilder
struct StateTransitionTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
}

// MARK: - Tests

// "Connected to joined transition" retired with the adapter's join frame (#1333 PR C, D1);
// LandRouterTests' "Disconnect after join cleans up both LandRouter and TransportAdapter state" covers it.

// "Joined to disconnected transition" retired with the adapter's join frame (#1333 PR C, D1);
// LandRouterTests' "Disconnect after join cleans up both LandRouter and TransportAdapter state" covers it.

@Test("Connected to disconnected without join transition")
func testConnectedToDisconnectedWithoutJoin() async throws {
    // Arrange
    let definition = Land(
        "state-transition-test",
        using: StateTransitionTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Joined"
            }
        }
    }

    let transport = WebSocketTransport()
    let keeper = LandKeeper<StateTransitionTestState>(
        definition: definition,
        initialState: StateTransitionTestState()
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "state-transition-test"
    )
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)

    let session1 = SessionID("sess-1")
    let client1 = ClientID("cli-1")

    // Act: Connect
    await adapter.onConnect(sessionID: session1, clientID: client1)

    // Assert: Should be connected but not joined
    let connected1Before = await adapter.isConnected(sessionID: session1)
    let joined1Before = await adapter.isJoined(sessionID: session1)
    #expect(connected1Before, "Session should be connected")
    #expect(!joined1Before, "Session should not be joined")

    // Act: Disconnect without joining
    await adapter.onDisconnect(sessionID: session1, clientID: client1)

    // Assert: Should not be connected or joined
    let connected1After = await adapter.isConnected(sessionID: session1)
    let joined1After = await adapter.isJoined(sessionID: session1)
    #expect(!connected1After, "Session should not be connected after disconnect")
    #expect(!joined1After, "Session should not be joined after disconnect")

    // Assert: State should be empty
    let state = await keeper.currentState()
    #expect(state.players.isEmpty, "State should be empty")
}

@Test("Multiple state transitions maintain consistency")
func testMultipleStateTransitions() async throws {
    // Arrange
    let definition = Land(
        "state-transition-test",
        using: StateTransitionTestState.self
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

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone). Each
    // reconnect is a new session ID (the transport refuses an ID in use, #1159), so the guest's
    // player is the client's: every iteration joins as the same guest, and an entry the
    // previous leave left behind would refuse the next join (the land doesn't take over by
    // name). "Multiple state transitions on one session ID, at the adapter" reuses the ID.
    let h = try await RouterJoinHarness.make(
        definition,
        initialState: { StateTransitionTestState() },
        createGuestSession: { _, clientID in PlayerSession(playerID: "guest-\(clientID.rawValue)") }
    )
    let keeper = h.keeper, adapter = h.adapter

    let client1 = ClientID("cli-1")
    let guest = PlayerID("guest-cli-1")

    // Perform multiple transitions: connect -> join -> disconnect -> connect -> join
    for iteration in 1...2 {
        // Connect: the router's connected, unjoined session. Behind the router, the land's
        // adapter learns of the session at its join.
        let session1 = SessionID("sess-1-\(iteration)")
        await h.connect(session1, clientID: client1)
        #expect(await h.router.isConnected(sessionID: session1), "Session should be connected in iteration \(iteration)")
        #expect(await h.router.getBoundLandID(for: session1) == nil, "Session shouldn't be bound before its join in iteration \(iteration)")
        #expect(!(await adapter.isJoined(sessionID: session1)), "Session shouldn't be joined before its join in iteration \(iteration)")

        // Join
        let joinRequest = TransportMessage.join(
            requestID: "join-\(iteration)",
            landType: "state-transition-test",
            landInstanceId: nil,
            playerID: nil,
            deviceID: nil,
            metadata: nil
        )
        let joinData = try JSONEncoder().encode(joinRequest)
        // The router's handler returns after the join's admission: the session is joined.
        // Settled, so the disconnect below is a completed join's.
        await h.send(joinData, from: session1)
        await h.settle()

        let joined = await adapter.isJoined(sessionID: session1)
        #expect(joined, "Session should be joined in iteration \(iteration)")
        #expect(await adapter.isConnected(sessionID: session1), "Session should be connected in iteration \(iteration)")
        #expect(await adapter.getPlayerID(for: session1) == guest, "Iteration \(iteration) joined as another player")

        // Verify state
        let state = await keeper.currentState()
        #expect(state.players == [guest: "Joined"], "Player should be in state, alone, in iteration \(iteration)")

        // Disconnect (except on last iteration)
        if iteration < 2 {
            // `disconnect` waits for the router's forward and the adapter's leave.
            await h.disconnect(session1)

            let notJoined = await adapter.isJoined(sessionID: session1)
            #expect(!notJoined, "Session should not be joined after disconnect in iteration \(iteration)")
            #expect(await keeper.currentState().players.isEmpty, "The leave should remove the player in iteration \(iteration)")
        }
    }

    // Final state check
    let finalState = await keeper.currentState()
    #expect(finalState.players == [guest: "Joined"], "Player should be in final state")
}

/// Reusing a disconnected ID violates #652. Even if a host reports another connect,
/// the adapter must refuse the unmapped direct join before it reaches the keeper (#1178).
@Test("Multiple state transitions on one session ID, at the adapter")
func testMultipleStateTransitionsOnOneSessionID() async throws {
    let definition = Land(
        "state-transition-test",
        using: StateTransitionTestState.self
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

    let transport = WebSocketTransport()
    let keeper = LandKeeper<StateTransitionTestState>( // keeper-entry: allow one session ID reused at the adapter, which the stock transport refuses (#1495 O4)
        definition: definition,
        initialState: StateTransitionTestState()
    )
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "state-transition-test"
    )
    await keeper.setTransport(adapter)
    await transport.setDelegate(adapter)

    let session = SessionID("sess-reused")
    let player = PlayerID("p-reused")

    for iteration in 1...2 {
        let client = ClientID("cli-\(iteration)")
        await adapter.onConnect(sessionID: session, clientID: client)
        #expect(await adapter.isConnected(sessionID: session), "Session should be connected in iteration \(iteration)")
        #expect(!(await adapter.isJoined(sessionID: session)), "Session shouldn't be joined before its join in iteration \(iteration)")
        #expect(await adapter.getPlayerID(for: session) == nil, "Session shouldn't map to a player before its join in iteration \(iteration)")

        let unmapped = await adapter.joinStartsUnmapped
        let result = try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: player.rawValue),
            clientID: client, sessionID: session, authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "state-transition-test")
        )
        if iteration == 1 {
            try #require(result != nil)
            #expect(await adapter.isConnected(sessionID: session))
            #expect(await adapter.isJoined(sessionID: session))
            #expect(await adapter.getPlayerID(for: session) == player)
            #expect(await adapter.getSessions(for: player) == [session])
            #expect(await keeper.currentState().players == [player: "Joined"])
        } else {
            #expect(result == nil)
            #expect(await adapter.joinStartsUnmapped == unmapped + 1)
            #expect(await keeper.entrySession(for: player) == nil)
            #expect(await keeper.currentState().players.isEmpty)
            #expect(!(await adapter.isJoined(sessionID: session)))
            #expect(await adapter.getPlayerID(for: session) == nil)
            #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        }

        // `onDisconnect` returns after the leave chain ran in the membership queue.
        await adapter.onDisconnect(sessionID: session, clientID: client)

        #expect(!(await adapter.isConnected(sessionID: session)), "Session should not be connected after disconnect in iteration \(iteration)")
        #expect(!(await adapter.isJoined(sessionID: session)), "Session should not be joined after disconnect in iteration \(iteration)")
        #expect(await adapter.getSessions(for: player).isEmpty, "The player kept a session after disconnect in iteration \(iteration)")
        #expect(await keeper.currentState().players.isEmpty, "The leave should remove the player in iteration \(iteration)")
    }
    await keeper.forceShutdown()
}
