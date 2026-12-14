// Tests/SwiftStateTreeTransportTests/TransportAdapterStateTransitionTests.swift
//
// Tests for state transitions - all transition paths

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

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

    // Joins through the router (#1333 PR C, D1: the adapter's own join frame is gone).
    let h = try await RouterJoinHarness.make(definition, initialState: { StateTransitionTestState() })
    let keeper = h.keeper, adapter = h.adapter

    let client1 = ClientID("cli-1")

    // Perform multiple transitions: connect -> join -> disconnect -> connect -> join
    for iteration in 1...2 {
        // Connect
        // A new connection gets a new session ID: the adapter refuses a join on an ID an ended
        // connection used (#1159).
        let session1 = SessionID("sess-1-\(iteration)")
        // Behind the router, the land's adapter learns of the session at its join.
        await h.connect(session1, clientID: client1)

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
        await h.send(joinData, from: session1)

        let joined = await adapter.isJoined(sessionID: session1)
        #expect(joined, "Session should be joined in iteration \(iteration)")
        #expect(await adapter.isConnected(sessionID: session1), "Session should be connected in iteration \(iteration)")

        // Verify state
        let state = await keeper.currentState()
        let playerID = PlayerID(session1.rawValue)
        #expect(state.players[playerID] == "Joined", "Player should be in state in iteration \(iteration)")

        // Disconnect (except on last iteration)
        if iteration < 2 {
            // `disconnect` waits for the router's forward and the adapter's leave.
            await h.disconnect(session1)

            let notJoined = await adapter.isJoined(sessionID: session1)
            #expect(!notJoined, "Session should not be joined after disconnect in iteration \(iteration)")
        }
    }

    // Final state check
    let finalState = await keeper.currentState()
    let playerID = PlayerID("sess-1-2")
    #expect(finalState.players[playerID] == "Joined", "Player should be in final state")
}

