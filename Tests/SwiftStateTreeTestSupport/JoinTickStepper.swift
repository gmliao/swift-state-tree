// Tests/SwiftStateTreeTestSupport/JoinTickStepper.swift
//
// Tick driving for a join that waits for a leave (#1097 step 6, §4.7.1): a join of a player
// whose leave is in flight is held until that leave's input is applied, and on a tick land a
// tick applies it. A test that steps its own ticks (loops off) steps one for such a join.
// The steps are taken at settled points (the keeper's test port), never on a guess: a tick is
// stepped only when nothing else can run without it.

import SwiftStateTree

/// Why a `JoinTickStepper` gave up; thrown, so the test fails where it stepped.
package struct JoinTickStepperFailure: Error, CustomStringConvertible {
    package let description: String
}

/// Steps a keeper's ticks until joins are answered. Create it before the joins it waits for
/// begin, or just before the test releases what they wait behind; resolver gates the test
/// holds must be open before `step`, since a held resolver is work in flight.
package struct JoinTickStepper<State: StateNodeProtocol>: Sendable {
    private let keeper: LandKeeper<State>
    private let arrivedBefore: Int
    private let finishedBefore: Int

    package init(_ keeper: LandKeeper<State>) async {
        self.keeper = keeper
        let standing = await keeper.testPort.standing()
        arrivedBefore = standing.joinsArrived
        finishedBefore = standing.joinsFinished
    }

    /// Settles, then steps one tick, until `answered` joins were answered since `init`.
    /// `begun`: how many joins the test began since `init` (they must arrive before a tick is
    /// stepped for them); 0 when they began before it. Throws when the land doesn't settle, or
    /// past `maxTicks`. Returns the ticks stepped.
    @discardableResult
    package func step(untilAnswered answered: Int = 1, begun: Int = 0, maxTicks: Int = 8) async throws -> Int {
        var ticks = 0
        while true {
            let outcome = await keeper.testPort.settle(joinsBegun: arrivedBefore + begun, within: testHangBound)
            guard outcome == .settled else {
                throw JoinTickStepperFailure(description: "JoinTickStepper: the land answered \(outcome) instead of settling; \(await keeper.testPort.standing())")
            }
            let now = await keeper.testPort.standing().joinsFinished - finishedBefore
            if now >= answered { return ticks }
            guard ticks < maxTicks else {
                throw JoinTickStepperFailure(description: "JoinTickStepper: \(now) of \(answered) join(s) answered after \(ticks) tick(s); \(await keeper.testPort.standing())")
            }
            await keeper.stepTickOnce()
            ticks += 1
        }
    }
}

/// Runs `join` on a keeper whose ticks the test steps, stepping a tick at each settled point
/// until the keeper answered it. For a join that may wait for a leave's apply.
package func joinSteppingTicks<State: StateNodeProtocol, T: Sendable>(
    _ keeper: LandKeeper<State>, maxTicks: Int = 8,
    _ join: @escaping @Sendable () async throws -> T
) async throws -> T {
    let stepper = await JoinTickStepper(keeper)
    let task = Task { try await join() }
    do {
        try await stepper.step(untilAnswered: 1, begun: 1, maxTicks: maxTicks)
    } catch {
        task.cancel()
        throw error
    }
    return try await task.value
}

/// Runs `join`; on a tick land, where a join completes at the next tick (#954 5c), steps ticks
/// at settled points until the keeper answered it.
package func joinSteppingTicksOnTickLand<State: StateNodeProtocol, T: Sendable>(
    _ keeper: LandKeeper<State>, maxTicks: Int = 8,
    _ join: @escaping @Sendable () async throws -> T
) async throws -> T {
    keeper.testPort.joinWaitsForTick ? try await joinSteppingTicks(keeper, maxTicks: maxTicks, join) : try await join()
}

/// True at a land's first tick (tick 0) on the join flow, where a fixture's joins complete
/// (#954 5c). A fixture tick body that only emits or fails for its test returns there, so the
/// test's own first tick is the first that acts, as when a join was answered without a tick. A
/// tick body that is the behavior under test keeps running and its test's expectations count the
/// join's tick. False on the old drive path (`KEEPER_JOIN_PATH=drive`, until F2), whose tick 0 is
/// the test's own.
package func isJoinTick(_ ctx: LandContext) -> Bool { ctx.tickId == 0 && KeeperJoinPath.current == .flow }
