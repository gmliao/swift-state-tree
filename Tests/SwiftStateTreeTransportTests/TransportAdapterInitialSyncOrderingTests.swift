// Tests/SwiftStateTreeTransportTests/TransportAdapterInitialSyncOrderingTests.swift
//
// Verifies join response and initial sync ordering, including rejoin after UI leave.
//
// The rows join with the shared in-turn builder join on a recording transport (#1333 PR C, D1:
// the adapter's own join frame is gone): their point is the adapter's send order, which the
// recording transport sees as the adapter sends.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct InitialSyncOrderingTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0
}

private func messageOrder(from messages: [Data]) -> [String] {
    var order: [String] = []
    let decoder = JSONDecoder()
    for message in messages {
        if let transportMessage = try? decoder.decode(TransportMessage.self, from: message) {
            switch transportMessage.kind {
            case .joinResponse:
                order.append("joinResponse")
            default:
                order.append("transport:\(transportMessage.kind.rawValue)")
            }
            continue
        }
        if let update = try? decoder.decode(StateUpdate.self, from: message) {
            switch update {
            case .noChange:
                order.append("noChange")
            case .firstSync:
                order.append("firstSync")
            case .diff:
                order.append("diff")
            }
        }
    }
    return order
}

@Test("Join sends joinResponse then firstSync, even if syncNow runs during join")
func testJoinResponseBeforeFirstSyncWhenSyncNowRuns() async throws {
    let definition = Land("ordering-test", using: InitialSyncOrderingTestState.self) {
        Rules {
            OnJoin { state, _ in
                state.ticks += 1
            }
        }
    }
    
    let transport = RecordingTransport()
    let keeper = LandKeeper(definition: definition, initialState: InitialSyncOrderingTestState()) // keeper-entry: allow the adapter under test sends through a recording transport, whose send order is the row's point
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "ordering-test"
    )
    await transport.setDelegate(adapter)
    
    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")
    
    await adapter.onConnect(sessionID: sessionID, clientID: clientID)
    
    await transport.setOnSend { data, _ in
        if let msg = try? JSONDecoder().decode(TransportMessage.self, from: data),
           msg.kind == .joinResponse {
            await adapter.syncNow()
        }
    }
    
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: sessionID, clientID: clientID, playerID: PlayerID("player-1"))
    
    await adapter.waitForOutboundIdleForTesting()
    
    let messages = await transport.recordedMessages()
    let order = messageOrder(from: messages)
    
    #expect(order == ["joinResponse", "firstSync"], "Expected joinResponse before firstSync, got \(order)")
}

@Test("UI leave (disconnect) then rejoin sends a fresh firstSync")
func testUiLeaveHomeRejoinSendsFirstSync() async throws {
    let definition = Land("rejoin-test", using: InitialSyncOrderingTestState.self) {
        Rules {
            OnJoin { state, _ in
                state.ticks += 1
            }
        }
    }
    
    let transport = RecordingTransport()
    let keeper = LandKeeper(definition: definition, initialState: InitialSyncOrderingTestState()) // keeper-entry: allow the adapter under test sends through a recording transport, whose send order is the row's point
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "rejoin-test"
    )
    await transport.setDelegate(adapter)
    
    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")
    
    await adapter.onConnect(sessionID: sessionID, clientID: clientID)
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: sessionID, clientID: clientID, playerID: PlayerID("player-1"))
    
    await adapter.waitForOutboundIdleForTesting()
    _ = await transport.recordedMessages()
    
    await adapter.onDisconnect(sessionID: sessionID, clientID: clientID)
    
    let rejoinSessionID = SessionID("sess-2")
    let rejoinClientID = ClientID("cli-2")
    
    await adapter.onConnect(sessionID: rejoinSessionID, clientID: rejoinClientID)
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: rejoinSessionID, clientID: rejoinClientID, playerID: PlayerID("player-1"))
    
    await adapter.waitForOutboundIdleForTesting()
    
    let messages = await transport.recordedMessages()
    let order = messageOrder(from: messages)
    let lastTwo = Array(order.suffix(2))
    
    #expect(lastTwo == ["joinResponse", "firstSync"], "Expected rejoin to end with joinResponse then firstSync, got \(lastTwo)")
}

@Test("syncNow skips players that are initial syncing (no diff sent during firstSync)")
func testSyncNowSkipsInitialSyncingPlayers() async throws {
    let definition = Land("skip-test", using: InitialSyncOrderingTestState.self) {
        Rules {
            OnJoin { state, _ in
                state.ticks += 1
            }
        }
    }
    
    let transport = RecordingTransport()
    let keeper = LandKeeper(definition: definition, initialState: InitialSyncOrderingTestState()) // keeper-entry: allow the adapter under test sends through a recording transport, whose send order is the row's point
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: transport,
        landID: "skip-test"
    )
    await transport.setDelegate(adapter)
    
    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")
    
    await adapter.onConnect(sessionID: sessionID, clientID: clientID)
    
    // Start join process
    
    // Trigger syncNow during join (simulating concurrent sync)
    // This should be called right after joinResponse is sent, while firstSync is being prepared
    await transport.setOnSend { data, target in
        if let msg = try? JSONDecoder().decode(TransportMessage.self, from: data),
           msg.kind == .joinResponse {
            // Trigger syncNow right after joinResponse, while player is initial syncing
            await adapter.syncNow()
        }
    }
    
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: sessionID, clientID: clientID, playerID: PlayerID("player-1"))
    
    await adapter.waitForOutboundIdleForTesting()
    
    let messages = await transport.recordedMessages()
    let order = messageOrder(from: messages)
    
    // Verify: Should have joinResponse and firstSync
    #expect(order.contains("joinResponse"), "Should have joinResponse")
    #expect(order.contains("firstSync"), "Should have firstSync")
    
    // Verify: firstSync should come after joinResponse, and no diff should appear between them
    // The key assertion: if syncNow runs during initial sync, it should NOT send diff to the new player
    // So we should only see: [joinResponse, firstSync] and no diff before firstSync
    if let joinResponseIndex = order.firstIndex(of: "joinResponse"),
       let firstSyncIndex = order.firstIndex(of: "firstSync") {
        // Check if there's a diff between joinResponse and firstSync
        let messagesBetween = order[(joinResponseIndex + 1)..<firstSyncIndex]
        #expect(!messagesBetween.contains("diff"), "Should NOT have diff between joinResponse and firstSync. Got: \(messagesBetween)")
    }
}
