// The keeper's sync bookkeeping as a sub-model (#1382, Notes/design/keeper-submodels.md §3,
// group 5). Its fields change only through the methods below: this file holds nothing else, and
// nothing here is `fileprivate`, so the compiler rejects a write from anywhere else.

import SwiftStateTurns

/// The sync loop's fold counters and the join sync turns: plain data, no framework. Whether a
/// sync folds, defers or commits is the model's decision; it reports each outcome here.
///
/// Invariants (`invariantViolations()`), each tying writers in different steps:
/// - S1: the overdue folds are among the folds.
/// - S2: the late folds are among the folds. A late fold is counted at the tick turn that takes
///   the pending fold, which only a counted fold makes.
/// - S3: the join sync turns that ran were scheduled first. Not "scheduled ≤ requested": a
///   committed phase schedules a turn without a request (a tickless land without periodic sync
///   whose commit leaves joins over budget; probe on #1382).
@PlainData @SubModel
struct KeeperSync {
    /// Syncs the sync loop folded into a coincident tick turn (diagnostics).
    private(set) var foldedSyncs: Int = 0
    /// Of `foldedSyncs`, those whose tick deadline had already passed at the fold. Mostly a race
    /// between the phase-locked tick and sync loops, not tick lateness (#232; diagnostics).
    private(set) var overdueFoldedSyncs: Int = 0
    /// Folded syncs whose tick turn started later than `coincidentSyncWindow` after the deadline
    /// the sync folded on (#232): counted when that turn starts (diagnostics).
    private(set) var lateFoldedSyncs: Int = 0
    /// Turns whose sync phase was deferred by writer back-pressure (diagnostics).
    private(set) var inTurnDeferredTurns: Int = 0
    /// A sync-only turn for waiting joins is scheduled: the binding generation it was scheduled
    /// under (at most one per binding, as the drain retry).
    private(set) var joinSyncTurnBinding: SyncTurnTicket?
    /// Tick turns that ran their sync phase only for ready joins (no sync due by the cadence).
    private(set) var joinSyncTicks: Int = 0
    /// A join-only sync phase was deferred by back-pressure; cleared when a sync phase commits.
    private(set) var joinSyncWaitsForCommit: Bool = false
    /// Requests that passed `requestJoinSyncTurn`'s own guards (counted before the sync-only
    /// turn, whose guards may still skip the phase). Tests read it through the model.
    private(set) var joinSyncRequests: Int = 0
    /// Sync-only turns run for waiting joins. Tests read it through the model.
    private(set) var joinSyncTurnsRun: Int = 0
    /// Join sync turns scheduled after a committed phase (#700 K1b-5a). Tests read it through the
    /// model.
    private(set) var joinSyncTurnsScheduled: Int = 0

    // MARK: Folds

    /// A sync folded into the coming tick turn; `overdue` when its deadline had passed.
    mutating func noteFold(overdue: Bool) {
        foldedSyncs += 1
        if overdue { overdueFoldedSyncs += 1 }
    }

    /// The tick turn that took a pending fold started past the coincident window.
    mutating func noteLateFold() {
        lateFoldedSyncs += 1
    }

    // MARK: The sync phase's outcome

    /// A sync phase committed: no join-only phase waits for a commit any more.
    mutating func noteCommitted() {
        joinSyncWaitsForCommit = false
    }

    /// A sync phase was deferred by back-pressure; a join-only one now waits for a commit.
    mutating func noteDeferred(joinSyncOnly: Bool) {
        inTurnDeferredTurns += 1
        if joinSyncOnly { joinSyncWaitsForCommit = true }
    }

    /// A tick turn ran its sync phase only for ready joins.
    mutating func noteJoinOnlySyncTick() {
        joinSyncTicks += 1
    }

    // MARK: Join sync turns

    /// A join sync turn requested past its guards.
    mutating func noteJoinSyncTurnRequested() {
        joinSyncRequests += 1
    }

    /// Schedules a join sync turn under `binding`: false when one is scheduled under it already.
    mutating func scheduleJoinSyncTurn(binding: SyncTurnTicket) -> Bool {
        guard joinSyncTurnBinding != binding else { return false }
        joinSyncTurnBinding = binding
        joinSyncTurnsScheduled += 1
        return true
    }

    /// The join sync turn scheduled under `binding` ended (it ran, or was abandoned). A turn
    /// scheduled under a later binding stays.
    mutating func endJoinSyncTurn(binding: SyncTurnTicket) {
        if joinSyncTurnBinding == binding { joinSyncTurnBinding = nil }
    }

    /// A scheduled join sync turn ran its sync phase.
    mutating func noteJoinSyncTurnRan() {
        joinSyncTurnsRun += 1
    }

    func invariantViolations() -> [String] {
        var violations: [String] = []
        if overdueFoldedSyncs > foldedSyncs {
            violations.append("S1: \(overdueFoldedSyncs) overdue folds of \(foldedSyncs) folds")
        }
        if lateFoldedSyncs > foldedSyncs {
            violations.append("S2: \(lateFoldedSyncs) late folds of \(foldedSyncs) folds")
        }
        if joinSyncTurnsRun > joinSyncTurnsScheduled {
            violations.append("S3: \(joinSyncTurnsRun) join sync turns ran, \(joinSyncTurnsScheduled) scheduled")
        }
        return violations
    }
}
