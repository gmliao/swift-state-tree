// Sources/SwiftStateTree/Runtime/KeeperTestPort.swift
//
// The keeper's one port for a test harness (#1136): what the harness in SwiftStateTreeTesting
// needs from a live keeper, and nothing else. A harness doesn't call the keeper's other
// `…ForTesting` hooks.

import Foundation
import SwiftStateTurns

/// A live keeper's port for a test harness: a settle wait, the join counts, and the seams the
/// harness attaches (resolver holds, resolver deadlines off).
package struct KeeperTestPort<State: StateNodeProtocol>: Sendable {
    let keeper: LandKeeper<State>

    /// Attaches (or, with nil, detaches) the harness's seams.
    package func attach(_ seams: KeeperHarnessSeams?) {
        keeper.liveTurns?.keeperHolds.attachHarness(seams)
    }

    /// Waits until the land is settled: the `joinsBegun` joins the harness began have arrived,
    /// no input drain is scheduled, no sync work is requested, and every untracked effect in
    /// flight is a resolver run parked on a harness hold. One wait, answered in the step that
    /// leaves that true. `ended`: the land's core ended. `hung`: `bound` ran out first.
    package func settle(joinsBegun: Int, within bound: Duration) async -> KeeperSettleOutcome {
        guard let core = keeper.liveTurns else { preconditionFailure("KeeperTestPort: a test harness drives a live keeper") }
        let call = Task { await core.settleForHarness(joinsBegun: joinsBegun) }
        let timer = Task { try? await safeTaskSleep(for: bound); call.cancel() }
        defer { timer.cancel() }
        return await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() } ?? .hung
    }

    /// The joins that arrived (taken at intake, or returned without being taken) and the joins
    /// that ended, since the keeper started.
    package func joinCounts() async -> (arrived: Int, finished: Int) {
        guard let core = keeper.liveTurns else { return (0, 0) }
        return await core.harnessJoinCounts()
    }

    /// Tells the keeper, in a step, that resolver runs parked on a harness hold (positive) or
    /// were released from one. False when the core has ended.
    @discardableResult
    package func noteHeldRuns(_ delta: Int) async -> Bool {
        guard let core = keeper.liveTurns else { return false }
        return await core.noteForHarness(.heldRuns(delta))
    }

    /// Calls `hook` in the step that parks a settle wait (tests of the harness itself).
    package func onSettleWaitParked(_ hook: (@Sendable () -> Void)?) async {
        guard let core = keeper.liveTurns else { return }
        await core.setSettleWaitParkedHook(hook)
    }
}

extension LandKeeper {
    /// The keeper's port for a test harness (#1136).
    package nonisolated var testPort: KeeperTestPort<State> { KeeperTestPort(keeper: self) }
}
