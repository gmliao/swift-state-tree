// Tests/SwiftStateTreeTransportTests/TransportAdapterInitialSyncOrderingTests.swift
//
// Verifies join response and initial sync ordering, including rejoin after UI leave.
//
// The rows join with the shared in-turn builder join on a recording transport (#1333 PR C, D1:
// the adapter's own join frame is gone): their point is the adapter's send order, which the
// recording transport sees as the adapter sends. A sync "during the join" runs while the
// join's flip is held (#1487 review: a send hook gave no ordering).

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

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

@Test("Join sends joinResponse then firstSync, even if syncNow runs during join", .joinBudgetOff)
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
    let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "ordering-test")
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)

    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")
    await adapter.onConnect(sessionID: sessionID, clientID: clientID)

    // "During the join": admitted (OnJoin applied), its flip held, so its JoinResponse and
    // firstSync aren't out yet. A sync runs to its end in that window.
    await adapter.setJoinFlipHeldForTesting(true)
    let admitted = try #require(try await adapter.admitJoin( // keeper-entry: allow the row holds this adapter's join before its flip
        playerSession: PlayerSession(playerID: "player-1", deviceID: "device-1", metadata: [:]),
        clientID: clientID, sessionID: sessionID, authInfo: nil,
        joinResponse: testJoinResponseBuilder(landID: "ordering-test")
    ))
    #expect(admitted.completedInTurn)
    await adapter.syncNow()
    await adapter.waitForOutboundIdleForTesting()

    // The flip, released after the sync ended.
    await adapter.setJoinFlipHeldForTesting(false)
    #expect(await withinHangBound { try? await adapter.awaitJoined(sessionID: sessionID) }, "the join's flip never came")
    await adapter.waitForOutboundIdleForTesting()

    let order = messageOrder(from: await transport.recordedMessages())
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
    await adapter.onDisconnect(sessionID: sessionID, clientID: clientID)
    // Only the rejoin's frames from here (#1487 review: the first join's could satisfy the row).
    await transport.clearMessages()
    
    let rejoinSessionID = SessionID("sess-2")
    let rejoinClientID = ClientID("cli-2")
    
    await adapter.onConnect(sessionID: rejoinSessionID, clientID: rejoinClientID)
    try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: rejoinSessionID, clientID: rejoinClientID, playerID: PlayerID("player-1"))
    
    await adapter.waitForOutboundIdleForTesting()
    
    let messages = await transport.recordedMessages()
    let order = messageOrder(from: messages)
    #expect(order == ["joinResponse", "firstSync"], "Expected the rejoin's joinResponse then firstSync, got \(order)")
}

@Test("syncNow skips players that are initial syncing (no diff sent during firstSync)", .joinBudgetOff)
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
    let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "skip-test")
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)

    let sessionID = SessionID("sess-1")
    let clientID = ClientID("cli-1")
    await adapter.onConnect(sessionID: sessionID, clientID: clientID)

    // "During the join": admitted (OnJoin applied), its flip held, so its JoinResponse and
    // firstSync aren't out yet. A sync runs to its end in that window.
    await adapter.setJoinFlipHeldForTesting(true)
    let admitted = try #require(try await adapter.admitJoin( // keeper-entry: allow the row holds this adapter's join before its flip
        playerSession: PlayerSession(playerID: "player-1", deviceID: "device-1", metadata: [:]),
        clientID: clientID, sessionID: sessionID, authInfo: nil,
        joinResponse: testJoinResponseBuilder(landID: "skip-test")
    ))
    #expect(admitted.completedInTurn)
    await adapter.syncNow()
    await adapter.waitForOutboundIdleForTesting()
    // The sync skipped the joiner: nothing went to it while it was initial syncing.
    let duringJoin = messageOrder(from: await transport.recordedMessages())
    #expect(duringJoin.isEmpty, "the sync sent the joining player \(duringJoin)")

    // The flip, released after the sync ended.
    await adapter.setJoinFlipHeldForTesting(false)
    #expect(await withinHangBound { try? await adapter.awaitJoined(sessionID: sessionID) }, "the join's flip never came")
    await adapter.waitForOutboundIdleForTesting()

    let order = messageOrder(from: await transport.recordedMessages())
    // Its first frames are the JoinResponse and the firstSync, with no diff before them.
    #expect(order == ["joinResponse", "firstSync"], "Expected only joinResponse then firstSync, got \(order)")
}
