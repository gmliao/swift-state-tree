// Tests/SwiftStateTreeTests/LandKeeperActionQueueTests.swift

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

// MARK: - Test State and Actions

@StateNodeBuilder
struct QueueTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var counter: Int = 0
}

@Payload
struct QueueIncrementResponse: ResponsePayload {}

@Payload
struct QueueIncrementAction: ActionPayload {
    typealias Response = QueueIncrementResponse
    
    func apply(to state: inout QueueTestState, ctx: LandContext) {
        state.counter += 1
    }
}

// MARK: - Tests

private func queueTestLand(tick interval: Duration) -> LandDefinition<QueueTestState> {
    Land("queue-test", using: QueueTestState.self) {
        Rules {
            HandleAction(QueueIncrementAction.self) { state, action, ctx in
                action.apply(to: &state, ctx: ctx)
                return QueueIncrementResponse()
            }
        }
        Lifetime {
            Tick(every: interval) { _, _ in }
        }
    }
}

private func sendIncrement(to keeper: LandKeeper<QueueTestState>, as player: PlayerID) async throws {
    let envelope = ActionEnvelope(typeIdentifier: "QueueIncrementAction", payload: AnyCodable(QueueIncrementAction()))
    _ = try await keeper.handleActionEnvelope(envelope, playerID: player, clientID: ClientID("c1"), sessionID: SessionID("s1"))
}

@Test("Action is queued and executed in tick")
func testActionQueuing() async throws {
    // An hourly tick, stepped by hand: no real tick can run between the action and the "still
    // queued" check, which a short real interval allowed (#184).
    let keeper = LandKeeper(definition: queueTestLand(tick: .seconds(3600)), initialState: QueueTestState(), enableLoopPhaseOffset: false)
    let alice = PlayerID("alice")
    // A tick land's join completes at its next tick (#954 5c).
    try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: alice, clientID: ClientID("c1"), sessionID: SessionID("s1")) }

    try await sendIncrement(to: keeper, as: alice)
    #expect(await keeper.currentState().counter == 0, "Counter should be 0 immediately after handleAction (should be queued)")
    #expect(await keeper.pendingItemSequencesForTesting().count == 1)

    await keeper.stepTickOnce()
    #expect(await keeper.currentState().counter == 1, "Counter should be 1 after tick execution")
    #expect(await keeper.pendingItemSequencesForTesting().isEmpty)
}

@Test("Real tick loop: a queued action is applied by the running loop's next tick")
func testActionQueuingRealTick() async throws {
    // The loops run on the core's timer for real; only the keeper's clock is stepped. A 50 ms loop
    // and a 2 s wait for the counter missed the deadline beside CPU-heavy tests, while the order
    // held (#447).
    let clock = ManualTickClock()
    let keeper = KeeperTurnClock.$forNewKeepers.withValue(clock) {
        LandKeeper(definition: queueTestLand(tick: .milliseconds(50)), initialState: QueueTestState(), enableLoopPhaseOffset: false)
    }
    let alice = PlayerID("alice")
    // A tick land's join completes at its next tick (#954 5c): the loop's first tick, released here.
    // The join must have arrived before that tick: released earlier, tick 0 runs without it, the
    // join waits for tick 1, and nothing releases that tick's sleep (#614, Linux).
    let join = Task { try await keeper.join(playerID: alice, clientID: ClientID("c1"), sessionID: SessionID("s1")) }
    #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the join never waited for the tick")
    let first = try #require(await clock.nextSleep(), "the loops' first sleep")
    clock.advance(to: first)
    try #require(try await withinDeadline("the join's answer", deadline: .seconds(60)) { try await join.value } != nil)

    try await sendIncrement(to: keeper, as: alice)
    let second = try #require(await clock.nextSleep(), "the loops' sleep after the join's tick")
    #expect(await keeper.currentState().counter == 0, "queued until the loop ticks")

    clock.advance(to: second)
    // The core's next sleep starts after the tick it ran has ended.
    _ = try #require(await clock.nextSleep(), "the loops' next sleep")
    #expect(await keeper.currentState().counter == 1, "applied by the loop's tick")
    #expect(await keeper.pendingItemSequencesForTesting().isEmpty)
}
