import Testing
import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct TestState: StateNodeProtocol {
    @Sync(.broadcast)
    var count: Int = 0

    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]
}

@Payload
struct TestIncrementEvent: ClientEventPayload {
    public init() {}
}

@Payload
struct TestChatEvent: ClientEventPayload {
    let message: String
    public init(message: String) {
        self.message = message
    }
}

@Payload
struct TestPongEvent: ServerEventPayload {
    public init() {}
}

@Payload
struct TestMessageEvent: ServerEventPayload {
    let message: String
    public init(message: String) {
        self.message = message
    }
}

// MARK: - TransportAdapter Tests

// MARK: - TransportAdapter Tests

// The rows below join through the router (#1333 PR C, D1: the adapter's own join frame is gone).
// "TransportAdapter handles connection and disconnection" retired: LandRouterTests' "Disconnect
// after join cleans up both LandRouter and TransportAdapter state" covers it.

@Test("TransportAdapter forwards events to LandKeeper")
func testTransportAdapterForwardsEvents() async throws {
    // Arrange
    let definition = Land(
        "test-land",
        using: TestState.self
    ) {
        ClientEvents {
            Register(TestIncrementEvent.self)
            Register(TestChatEvent.self)
        }
        ServerEvents {
            Register(TestPongEvent.self)
            Register(TestMessageEvent.self)
        }
        Rules {
            // Registered for the schema only; a registered client event needs a handler (#771).
            HandleEvent(TestChatEvent.self) { _, _, _ in }
            HandleEvent(TestIncrementEvent.self) { state, event, _ in
                    state.count += 1
            }
        }
    }
    let h = try await RouterJoinHarness.make(definition, initialState: { TestState() })
    let sessionID = SessionID("sess-1")
    await h.connect(sessionID)
    try await h.join(sessionID)
    // The router's handler returns at the admission; an event before the flip is deferred and
    // applied after it (#1487 review). Settle, so the event follows a completed join.
    await h.settle()
    #expect(await h.adapter.isJoined(sessionID: sessionID))

    // Act: Send event, through the router as a client's frame goes after its join.
    let incrementEvent = AnyClientEvent(TestIncrementEvent())
    let transportMsg = TransportMessage.event(event: .fromClient(event: incrementEvent))
    let data = try JSONEncoder().encode(transportMsg)
    await h.router.onMessage(data, from: sessionID)

    // Assert: the event handler ran inside `onMessage` (a tickless land).
    let state = await h.keeper.currentState()
    #expect(state.count == 1)
}

@Test("TransportAdapter syncs state")
func testTransportAdapterSyncNow() async throws {
    let definition = Land(
        "test-land",
        using: TestState.self
    ) {
        Rules { }
    }
    let h = try await RouterJoinHarness.make(definition, initialState: { TestState() })
    let sessionID = SessionID("sess-1")
    let connection = await h.connect(sessionID)
    try await h.join(sessionID)
    #expect(await h.adapter.isJoined(sessionID: sessionID))

    // A sync after the join's flip runs without error and leaves the session joined.
    await h.settle()
    await h.adapter.syncNow()
    await h.settle()
    #expect(await h.adapter.isJoined(sessionID: sessionID))
    #expect(await connection.messages.contains { $0.kind == .joinResponse }, "no JoinResponse was sent")
}
