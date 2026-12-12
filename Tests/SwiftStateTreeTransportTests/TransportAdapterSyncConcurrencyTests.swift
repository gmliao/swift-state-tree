// Tests/SwiftStateTreeTransportTests/TransportAdapterSyncConcurrencyTests.swift
//
// Tests for concurrent sync operations in TransportAdapter
// Verifies that concurrent sync requests each run as a sync-only keeper turn, one at a time

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

// MARK: - Test State

@StateNodeBuilder
struct SyncConcurrencyTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var counter: Int = 0

    @Sync(.broadcast)
    var lastModifiedBy: String = ""

    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]

    public init() {}
}

// MARK: - Tests

@Suite("TransportAdapter Sync Concurrency Tests")
struct TransportAdapterSyncConcurrencyTests {

    @Test("an action between two syncs applies exactly once")
    func anActionBetweenTwoSyncsAppliesExactlyOnce() async throws {
        // Arrange
        let definition = Land(
            "sync-concurrency-test",
            using: SyncConcurrencyTestState.self
        ) {
            Rules {
                HandleAction(IncrementCounterAction.self) { state, action, ctx in
                    state.counter += action.amount
                    state.lastModifiedBy = action.modifier
                    return IncrementCounterResponse(success: true, newValue: state.counter)
                }
            }
        }

        // The harness's adapter-attached form (#1319): its joins are the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: SyncConcurrencyTestState(), landID: "sync-concurrency-test")
        let adapter = harness.adapter
        let keeper = harness.keeper

        // Join a player
        let aliceJoined = try #require(try await harness.join("alice-player", session: "alice-session", client: "alice-client"))
        #expect(aliceJoined.completedInTurn, "alice's join took the not-in-turn path (#1333)")

        // Act: Start sync, then modify state, then start another sync
        let sync1Task = Task {
            await adapter.syncNow()
        }


        // Modify state while sync is in progress
        let actionPayload = IncrementCounterAction(amount: 10, modifier: "test")
        let actionEnvelope = ActionEnvelope(
            typeIdentifier: "IncrementCounterAction",
            payload: AnyCodable(actionPayload)
        )
        let actionRequest = TransportMessage.action(
            requestID: "action-1",
            action: actionEnvelope
        )
        let actionData = try JSONEncoder().encode(actionRequest)
        await adapter.onMessage(actionData, from: SessionID("alice-session"))

        // Start second sync (should be skipped if first is still in progress)
        let sync2Task = Task {
            await adapter.syncNow()
        }

        // Wait for both syncs to complete
        await sync1Task.value
        await sync2Task.value


        // Assert: State should be consistent
        let finalState = await keeper.currentState()
        #expect(finalState.counter == 10, "Counter should be 10, got \(finalState.counter)")
        #expect(finalState.lastModifiedBy == "test", "lastModifiedBy should be 'test'")
        try await harness.land.finish()
    }
}

// MARK: - Helper Types

@Payload
struct IncrementCounterAction: ActionPayload {
    typealias Response = IncrementCounterResponse

    let amount: Int
    let modifier: String
}

@Payload
struct IncrementCounterResponse: ResponsePayload {
    let success: Bool
    let newValue: Int
}
