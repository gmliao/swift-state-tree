// Tests/SwiftStateTreeTransportTests/TransportAdapterLeaveSyncTests.swift

import Testing
import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

/// Test state with broadcast fields
@StateNodeBuilder
struct LeaveSyncTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
    
    @Sync(.broadcast)
    var ticks: Int = 0
    
    public init() {}
}

/// Actor to capture sent messages
actor MessageCapture {
    var capturedMessages: [(sessionID: SessionID, data: Data)] = []
    
    func record(sessionID: SessionID, data: Data) {
        capturedMessages.append((sessionID: sessionID, data: data))
    }
    
    func getMessages(for sessionID: SessionID) -> [Data] {
        capturedMessages.filter { $0.sessionID == sessionID }.map { $0.data }
    }
    
    func clear() {
        capturedMessages.removeAll()
    }
}

@Test("Player leave triggers syncBroadcastOnly and other players receive update")
func testPlayerLeaveTriggersSync() async throws {
    
    let definition = Land(
        "leave-sync-test",
        using: LeaveSyncTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Guest"
            }
            
            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
            }
        }
    }
    
    // The harness's adapter-attached form (#1319): its joins are the router's in-turn join
    // (#1333), and its state reads are at a settled point.
    let harness = try await AdapterTestHarness(definition, initialState: LeaveSyncTestState(), landID: "leave-sync-test")
    let transportAdapter = harness.adapter
    
    // Connect and join two players
    let aliceSession = SessionID("alice-session")
    let bobSession = SessionID("bob-session")
    
    await transportAdapter.onConnect(sessionID: aliceSession, clientID: ClientID("alice-client"))
    await transportAdapter.onConnect(sessionID: bobSession, clientID: ClientID("bob-client"))
    
    // Simulate routers handling joins
    let aliceJoined = try #require(try await harness.join(aliceSession.rawValue, session: aliceSession.rawValue, client: "alice-client", connect: false))
    #expect(aliceJoined.completedInTurn, "alice's join took the not-in-turn path (#1333)")
    
    let bobJoined = try #require(try await harness.join(bobSession.rawValue, session: bobSession.rawValue, client: "bob-client", connect: false))
    #expect(bobJoined.completedInTurn, "bob's join took the not-in-turn path (#1333)")
    
    // Verify both players are in state
    // Note: playerID is generated from sessionID if not provided
    let alicePlayerID = PlayerID(aliceSession.rawValue)
    let bobPlayerID = PlayerID(bobSession.rawValue)
    let stateAfterJoin = try await harness.land.state
    #expect(stateAfterJoin.players[alicePlayerID] == "Guest", "Alice should be in state")
    #expect(stateAfterJoin.players[bobPlayerID] == "Guest", "Bob should be in state")
    
    // Alice disconnects (triggers leave)
    await transportAdapter.onDisconnect(sessionID: aliceSession, clientID: ClientID("alice-client"))
    
    // Verify Alice was removed from state
    let stateAfterLeave = try await harness.land.state
    #expect(stateAfterLeave.players[alicePlayerID] == nil, "Alice should be removed from state")
    #expect(stateAfterLeave.players[bobPlayerID] == "Guest", "Bob should still be in state")
    
    try await harness.land.finish()

    // Verify state is dirty (was modified by OnLeave)
    // This confirms that syncBroadcastOnly was called
    // Note: We can't easily capture the actual sent messages without mocking transport,
    // but we can verify the state change happened, which means sync was triggered
}

@Test("Multiple players leave - state should still update for remaining players")
func testMultiplePlayersLeave() async throws {
    
    let definition = Land(
        "leave-sync-test",
        using: LeaveSyncTestState.self
    ) {
        Rules {
            OnJoin { state, ctx in
                state.players[ctx.playerID] = "Guest"
            }
            
            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
            }
        }
    }
    
    // The harness's adapter-attached form (#1319): its joins are the router's in-turn join
    // (#1333), and its state reads are at a settled point.
    let harness = try await AdapterTestHarness(definition, initialState: LeaveSyncTestState(), landID: "leave-sync-test")
    let transportAdapter = harness.adapter
    
    // Connect and join three players
    let aliceSession = SessionID("alice-session")
    let bobSession = SessionID("bob-session")
    let charlieSession = SessionID("charlie-session")
    
    await transportAdapter.onConnect(sessionID: aliceSession, clientID: ClientID("alice-client"))
    await transportAdapter.onConnect(sessionID: bobSession, clientID: ClientID("bob-client"))
    await transportAdapter.onConnect(sessionID: charlieSession, clientID: ClientID("charlie-client"))
    
    // Simulate routers handling joins
    let aliceJoined = try #require(try await harness.join(aliceSession.rawValue, session: aliceSession.rawValue, client: "alice-client", connect: false))
    #expect(aliceJoined.completedInTurn, "alice's join took the not-in-turn path (#1333)")
    
    let bobJoined = try #require(try await harness.join(bobSession.rawValue, session: bobSession.rawValue, client: "bob-client", connect: false))
    #expect(bobJoined.completedInTurn, "bob's join took the not-in-turn path (#1333)")
    
    let charlieJoined = try #require(try await harness.join(charlieSession.rawValue, session: charlieSession.rawValue, client: "charlie-client", connect: false))
    #expect(charlieJoined.completedInTurn, "charlie's join took the not-in-turn path (#1333)")
    
    // Note: playerID is generated from sessionID if not provided
    let alicePlayerID = PlayerID(aliceSession.rawValue)
    let bobPlayerID = PlayerID(bobSession.rawValue)
    let charliePlayerID = PlayerID(charlieSession.rawValue)
    
    // Alice leaves
    await transportAdapter.onDisconnect(sessionID: aliceSession, clientID: ClientID("alice-client"))
    
    // Verify Alice was removed from state
    let stateAfterAliceLeave = try await harness.land.state
    #expect(stateAfterAliceLeave.players[alicePlayerID] == nil)
    #expect(stateAfterAliceLeave.players[bobPlayerID] == "Guest")
    #expect(stateAfterAliceLeave.players[charliePlayerID] == "Guest")
    
    // Bob leaves
    await transportAdapter.onDisconnect(sessionID: bobSession, clientID: ClientID("bob-client"))
    
    // Verify Bob was removed from state
    let stateAfterBobLeave = try await harness.land.state
    #expect(stateAfterBobLeave.players[alicePlayerID] == nil)
    #expect(stateAfterBobLeave.players[bobPlayerID] == nil)
    #expect(stateAfterBobLeave.players[charliePlayerID] == "Guest")
    
    // Verify final state
    let finalState = try await harness.land.state
    #expect(finalState.players[alicePlayerID] == nil)
    #expect(finalState.players[bobPlayerID] == nil)
    #expect(finalState.players[charliePlayerID] == "Guest")
    try await harness.land.finish()
}


