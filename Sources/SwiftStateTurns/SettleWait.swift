// Sources/SwiftStateTurns/SettleWait.swift
//
// A test harness's settle, computed in the core (#1154, `Notes/plans/2026-12-11-core-settle.md`
// D1, D2): a settle wait whose check decides the whole answer in one read, and workers parked on
// a test gate by identity. Kept apart from `waitForQuiescence`, whose public semantics don't
// change: its waiters get no parked credit and no new wake.

/// What a worker parked on a test gate is: a tracked request's worker, named by the machine's
/// own identity for it (a flow's filing, `FlowSeam.filing`), or an untracked effect's run.
@usableFromInline package enum TurnParkKey: Hashable, Sendable {
    case filing(UInt64)
    case untracked(UInt64)
}

/// What a settle check reads, in the segment that checks: the machine, the core's live keys,
/// the untracked effects in flight, and the workers parked on a test gate.
@usableFromInline package struct TurnSettleView<M: TurnMachine> {
    @usableFromInline let core: TurnCore<M>

    @usableFromInline init(core: TurnCore<M>) { self.core = core }

    /// The machine as it stands. A copy: the check reads it, never writes it.
    package var machine: M { core.machine }
    package func isLive(_ key: M.Key) -> Bool { core.rt.live[key] != nil }
    /// Untracked effects (`Turn.run`) in flight, parked ones included.
    package var untrackedEffects: Int { core.rt.untrackedEffects }
    /// Of those, the ones parked on a test gate.
    package var parkedUntracked: Int { core.parkedUntracked }
    package func isParked(_ key: TurnParkKey) -> Bool { core.parked[key] != nil }
}

/// A settle caller. `tryAnswer` runs the caller's check and, when it has an answer, resumes the
/// caller with it and returns true; the answer is computed and resumed in one segment.
@usableFromInline
struct SettleWaiter<M: TurnMachine> {
    @usableFromInline let tryAnswer: (TurnSettleView<M>) -> Bool
    @usableFromInline let cancel: () -> Void
}

/// A parked worker: its gate's owner, and its continuation.
@usableFromInline
struct ParkedWorker {
    @usableFromInline let owner: UInt64
    @usableFromInline let continuation: CheckedContinuation<Void, Never>
}

extension TurnCore {
    /// Re-checks every settle waiter, in the order they registered. Called where the state a
    /// check reads can have changed: each segment's end, an untracked worker's nil return, a
    /// step that left no products (`leaveStep`), and each park and release.
    @usableFromInline func checkSettleWaiters() {
        // STUB (red first): no re-check.
    }
}

extension TurnActor {
    /// Tests: waits until `check` has an answer, and returns it; nil when the calling task is
    /// cancelled first. `check` decides the whole answer in one read of the view (a terminal
    /// outcome first, then the counts), and nil keeps waiting. It runs at once, then at each
    /// re-check (`checkSettleWaiters`), on the actor, and the caller is resumed in the segment
    /// whose check answered.
    package func waitForSettle<O: Sendable>(_ check: @escaping (TurnSettleView<M>) -> O?) async -> O? {
        // STUB (red first): one check, no wait.
        check(TurnSettleView(core: core))
    }

    /// Tests: parks the calling worker on a test gate until `releaseParked(key)` or
    /// `releaseOwner(owner)`. The park, the settle waiters' re-check and the continuation are
    /// one entry. A park whose release came first, or whose owner was released, returns at once.
    package func parkWorker(_ key: TurnParkKey, owner: UInt64) async {
        // STUB (red first): returns at once, parks nothing.
    }

    /// Tests: lets `key`'s worker go. Its park is retired, then the worker resumed, in one entry,
    /// so no settle check reads a released worker as parked. A key not parked yet is kept, and
    /// its park returns at once.
    package func releaseParked(_ key: TurnParkKey) {
        // STUB (red first).
    }

    /// Tests: lets every worker `owner` parked go, and every one it parks from now on (a gate
    /// owner that is gone, such as a dropped harness, can't release a late park).
    package func releaseOwner(_ owner: UInt64) {
        // STUB (red first).
    }

    /// Tests: the workers parked now, and the settle waiters registered now.
    package var parkedWorkersForTesting: Int { core.parked.count }
    package var settleWaitersForTesting: Int { core.settleWaiters.count }
}
