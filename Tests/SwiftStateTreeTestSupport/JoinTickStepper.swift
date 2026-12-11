// Tests/SwiftStateTreeTestSupport/JoinTickStepper.swift
//
// Tick driving for a join on a keeper whose ticks the test steps (#1097 step 6, §4.7.1; #954
// 5c): on a tick land a join commits at a tick, and a join of a player whose leave is in flight
// waits for that leave's tick first. The stepping is the keeper's own counter-free stepper
// (`LandKeeper.stepTicks(until:)`, #1154 Q3): a tick is stepped only while a join waits for one.

import SwiftStateTree

/// Runs `join` on a keeper whose ticks the test steps, stepping a tick each time a join waits
/// for one, until `join` returns. For a join that may wait for a leave's apply. `answerBound`:
/// the stepper's deadline; a join that doesn't return within it throws
/// `ManualTickError.notAnswered`, named, instead of waiting cancel-blind (#614).
package func joinSteppingTicks<State: StateNodeProtocol, T: Sendable>(
    _ keeper: LandKeeper<State>, maxTicks: Int = 8, answerBound: Duration = testHangBound,
    _ join: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await keeper.stepTicks(until: join, maxTicks: maxTicks, within: answerBound)
}

/// The ticks `body` stepped on `keeper`, read from the keeper's last committed tick.
package func ticksStepped<State: StateNodeProtocol, T: Sendable>(
    on keeper: LandKeeper<State>, _ body: () async throws -> T
) async rethrows -> (value: T, ticks: Int) {
    let before = await keeper.debugLastCommittedTickId()
    let value = try await body()
    return (value, Int(await keeper.debugLastCommittedTickId() - before))
}

/// Runs `join`; on a tick land, where a join completes at the next tick (#954 5c), steps ticks
/// while a join waits for one, until `join` returns. On a tickless land `answerBound` bounds the
/// whole call: a join that is never answered throws `ManualTickError.notAnswered(afterTicks: 0)`,
/// named, instead of parking the test (#614).
package func joinSteppingTicksOnTickLand<State: StateNodeProtocol, T: Sendable>(
    _ keeper: LandKeeper<State>, maxTicks: Int = 8, answerBound: Duration = testHangBound,
    _ join: @escaping @Sendable () async throws -> T
) async throws -> T {
    if keeper.testPort.isTickLand {
        return try await joinSteppingTicks(keeper, maxTicks: maxTicks, answerBound: answerBound, join)
    }
    let task = Task { try await join() }
    switch await raceDeadline(answerBound, { try await task.value }) {
    case .finished(let result):
        return try result.get()
    case .timedOut:
        task.cancel()
        throw ManualTickError.notAnswered(afterTicks: 0)
    }
}

/// True at a land's first tick (tick 0), where a fixture's joins complete (#954 5c). A fixture
/// tick body that only emits or fails for its test returns there, so the test's own first tick
/// is the first that acts, as when a join was answered without a tick. A tick body that is the
/// behavior under test keeps running and its test's expectations count the join's tick.
package func isJoinTick(_ ctx: LandContext) -> Bool { ctx.tickId == 0 }
