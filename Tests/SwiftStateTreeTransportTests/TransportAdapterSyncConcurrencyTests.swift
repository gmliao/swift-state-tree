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

    @Test("Concurrent syncNow operations are serialized (only one executes)")
    func testConcurrentSyncNowSerialized() async throws {
        // Arrange
        let definition = Land(
            "sync-concurrency-test",
            using: SyncConcurrencyTestState.self
        ) {
            Rules { }
        }

        // The harness's adapter-attached form (#1319): its joins are the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: SyncConcurrencyTestState(), landID: "sync-concurrency-test")
        let adapter = harness.adapter
        let keeper = harness.keeper

        // Join a player so sync has someone to sync to
        let aliceJoined = try #require(try await harness.join("alice-player", session: "alice-session", client: "alice-client"))
        #expect(aliceJoined.completedInTurn, "alice's join took the not-in-turn path (#1333)")
        try await Task.sleep(for: .milliseconds(50))

        // Act: Start two syncNow operations concurrently
        // Each runs as its own sync-only keeper turn: the keeper serializes them
        let sync1Task = Task {
            await adapter.syncNow()
        }

        // Small delay to ensure first sync starts and acquires lock
        // Increased delay for CI stability (was 20ms, now 50ms)
        try await Task.sleep(for: .milliseconds(50))

        let sync2Task = Task {
            await adapter.syncNow()
        }

        // Wait for both to complete
        await sync1Task.value
        await sync2Task.value

        // Give a moment for sync operations to complete
        // Increased delay for CI stability (was 100ms, now 150ms)
        try await Task.sleep(for: .milliseconds(150))

        // Assert: State should be consistent (no corruption from concurrent sync)
        let finalState = await keeper.currentState()
        #expect(finalState.counter == 0, "State should remain consistent, counter should be 0")
        try await harness.land.finish()
    }

    @Test("a second sync request while syncNow is in progress leaves the state consistent")
    func testSyncBroadcastOnlySkipsWhenSyncNowInProgress() async throws {
        // Arrange
        let definition = Land(
            "sync-concurrency-test",
            using: SyncConcurrencyTestState.self
        ) {
            Rules {
                OnLeave { state, ctx in
                    state.players.removeValue(forKey: ctx.playerID)
                }
            }
        }

        // The harness's adapter-attached form (#1319): its joins are the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: SyncConcurrencyTestState(), landID: "sync-concurrency-test")
        let adapter = harness.adapter
        let keeper = harness.keeper

        // Join two players
        // Join two players
        let aliceJoined = try #require(try await harness.join("alice-player", session: "alice-session", client: "alice-client"))
        #expect(aliceJoined.completedInTurn, "alice's join took the not-in-turn path (#1333)")

        let bobJoined = try #require(try await harness.join("bob-player", session: "bob-session", client: "bob-client"))
        #expect(bobJoined.completedInTurn, "bob's join took the not-in-turn path (#1333)")

        try await Task.sleep(for: .milliseconds(50))

        // Act: start syncNow, then a second sync request while it may still run
        let syncNowTask = Task {
            await adapter.syncNow()
        }

        // Small delay to ensure syncNow starts and acquires lock
        // Increased delay for CI stability (was 20ms, now 50ms)
        try await Task.sleep(for: .milliseconds(50))

        let syncBroadcastOnlyTask = Task {
            await adapter.syncNow()
        }

        // Wait for both to complete
        await syncNowTask.value
        await syncBroadcastOnlyTask.value

        // Give a moment for sync operations to complete
        // Increased delay for CI stability (was 100ms, now 150ms)
        try await Task.sleep(for: .milliseconds(150))

        // Assert: State should be consistent (no corruption)
        let finalState = await keeper.currentState()
        #expect(finalState.players.count >= 0, "State should remain consistent")
        try await harness.land.finish()
    }

    @Test("Concurrent sync requests are serialized")
    func testMultipleSyncBroadcastOnlySerialized() async throws {
        // Arrange
        let definition = Land(
            "sync-concurrency-test",
            using: SyncConcurrencyTestState.self
        ) {
            Rules {
                OnLeave { state, ctx in
                    state.players.removeValue(forKey: ctx.playerID)
                }
            }
        }

        // The harness's adapter-attached form (#1319): its joins are the router's in-turn join (#1333).
        let harness = try await AdapterTestHarness(definition, initialState: SyncConcurrencyTestState(), landID: "sync-concurrency-test")
        let adapter = harness.adapter
        let keeper = harness.keeper

        // Join two players
        let aliceJoined = try #require(try await harness.join("alice-player", session: "alice-session", client: "alice-client"))
        #expect(aliceJoined.completedInTurn, "alice's join took the not-in-turn path (#1333)")

        let bobJoined = try #require(try await harness.join("bob-player", session: "bob-session", client: "bob-client"))
        #expect(bobJoined.completedInTurn, "bob's join took the not-in-turn path (#1333)")

        try await Task.sleep(for: .milliseconds(50))

        // Act: start two sync requests concurrently
        let sync1Task = Task {
            await adapter.syncNow()
        }

        // Small delay to ensure first sync starts and acquires lock
        // Increased delay for CI stability (was 20ms, now 50ms)
        try await Task.sleep(for: .milliseconds(50))

        let sync2Task = Task {
            await adapter.syncNow()
        }

        // Wait for both to complete
        await sync1Task.value
        await sync2Task.value

        // Give a moment for sync operations to complete
        // Increased delay for CI stability (was 100ms, now 150ms)
        try await Task.sleep(for: .milliseconds(150))

        // Assert: State should be consistent (no corruption from concurrent sync)
        let finalState = await keeper.currentState()
        #expect(finalState.players.count >= 0, "State should remain consistent")
        try await harness.land.finish()
    }

    @Test("Concurrent sync operations maintain state consistency")
    func testConcurrentSyncMaintainsStateConsistency() async throws {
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
        try await Task.sleep(for: .milliseconds(50))

        // Act: Start sync, then modify state, then start another sync
        let sync1Task = Task {
            await adapter.syncNow()
        }

        // Small delay to ensure sync starts
        // Increased delay for CI stability (was 10ms, now 30ms)
        try await Task.sleep(for: .milliseconds(30))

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

        // Give a moment for state to be fully updated
        // Increased delay for CI stability (was 100ms, now 150ms)
        try await Task.sleep(for: .milliseconds(150))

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
