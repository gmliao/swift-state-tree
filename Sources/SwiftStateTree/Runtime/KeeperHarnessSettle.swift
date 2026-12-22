// Sources/SwiftStateTree/Runtime/KeeperHarnessSettle.swift
//
// A test harness's settle, computed in the keeper's turn core (#1154 PR 2,
// `Notes/plans/2026-12-11-core-settle.md` D1, D2): the keeper's check over the core's settle view,
// and the parks by identity a harness hold uses.

import SwiftStateTurns

extension KeeperModel {
    /// The keeper's settle check (D1), in one read of the core's view, in order: `ended` when the
    /// land's key isn't live; `frozen` in a debug freeze, even with work in flight; `settled` when
    /// no mail waits in the core's mailbox, no released input waits for a later batch, no input drain is scheduled, no sync work is
    /// requested, no untracked effect is in flight unparked, no flow request is in flight
    /// unparked, and no teardown is pending; nil otherwise (keep waiting).
    ///
    /// Stored mail: any mail in the mailbox (a land failure's `landFailureSubmitted` or
    /// `landFailure`, a credited mail, any other) changes nothing the other counts read until a
    /// step takes it, and the settle's own check takes no mail (#1105).
    ///
    /// Released input: more joins released at once than one batch steps (the initialization's gate,
    /// #546 1b-2) leave the rest in the core's queue, where no other count sees them.
    ///
    /// `teardownPending`: a drain was requested and hasn't started. The step that fails the land
    /// hands the teardown to an owner task, which sends `.drainStart` later; nothing else is
    /// non-zero in between, so the hand-off itself is counted, in the step that makes it
    /// (Notes/solutions/2026-12-08-a-settle-predicate-counts-a-hand-off-in-the-step-that-makes-it.md).
    ///
    /// A request closed while its worker is still out (`flows.retiring`: a supersede, an exit, an
    /// abandonment) counts like a request in flight: its worker is at rest only when its own
    /// filing is parked (#1538). The worker's late result is applied in the worker's own return
    /// segment, not as mail, so no other count sees it pending.
    static func harnessSettle(_ view: TurnSettleView<KeeperModel>) -> KeeperSettleOutcome? {
        guard view.isLive(.land) else { return .ended }
        let model = view.machine
        if model.debugFrozen { return .frozen }
        guard !view.hasMail, !view.hasReleasedInput else { return nil }
        guard !model.inputDrainScheduled, model.requestedSyncWork == 0 else { return nil }
        guard !(model.drainRequested && model.drainPhase == .notStarted) else { return nil }
        // An untracked effect is at rest only when it is parked on a test gate.
        guard view.untrackedEffects - view.parkedUntracked == 0 else { return nil }
        // A flow's requests are tracked (the engine owns them), so the core's untracked count
        // misses them; a join flow's resolvers are such a request (#954 5b-2b). Each is at rest
        // only when its own filing is parked (D2: per worker, not a scalar).
        for seam in model.flows.inFlight.values where !view.isParked(.filing(seam.filing)) { return nil }
        for seam in model.flows.retiring.values where !view.isParked(.filing(seam.filing)) { return nil }
        return .settled
    }
}
