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
/// the untracked effects in flight, the workers parked on a test gate, and whether mail waits.
@usableFromInline package struct TurnSettleView<M: TurnMachine> {
    @usableFromInline let core: TurnCore<M>

    /// Includes receiver ownership and live gate eligibility in one observation.
    package let hostWork: HostWorkSnapshot

    @usableFromInline init(core: TurnCore<M>) {
        self.core = core
        self.hostWork = core.hostWorkRegistry.observe()
    }

    /// The machine as it stands. A copy: the check reads it, never writes it.
    package var machine: M { core.machine }
    package func isLive(_ key: M.Key) -> Bool { core.rt.live[key] != nil }
    /// Whether any live key meets `predicate`: a check that ignores some keys (a key that never
    /// ends while its machine lives) asks for the rest.
    package func hasLiveKey(where predicate: (M.Key) -> Bool) -> Bool {
        core.rt.live.keys.contains(where: predicate) // unordered: count-contains
    }
    /// Untracked effects (`Turn.run`) in flight, parked ones included.
    package var untrackedEffects: Int { core.rt.untrackedEffects }
    /// Of those, the ones parked on a test gate.
    package var parkedUntracked: Int { core.parkedUntracked }
    package func isParked(_ key: TurnParkKey) -> Bool { core.parked[key] != nil }
    /// Mail stored in the core's mailbox and not yet taken (a locked read; a reserved credit
    /// isn't mail). In live execution stored mail always has a wake scheduled, and that wake is
    /// an entry whose epilogue re-checks the settle waiters, so a check that waits on it is
    /// answered in the segment that took the mail (#1105). Not under a replay: its wake returns
    /// before `beginEntry`, so physical mail can stay stored, and a check that waits on it there
    /// waits until the caller's timeout: `waitForSettle` has no bound of its own, and the caller
    /// (`KeeperTestPort.settle(within:)`) ends the wait by cancelling it.
    package var hasMail: Bool { core.mailbox.map { !$0.isEmpty } ?? false }
    /// Whether an input whose key was released still waits to step (#546 1b-2): a batch steps at
    /// most `maxReleasesPerBatch` of them, and a later batch the rest. True between two batches,
    /// and inside one, where a step that changes nothing re-checks the settle waiters too. Each
    /// batch's end re-checks them, so a check that waits on it is answered.
    package var hasReleasedInput: Bool {
        core.rt.releasable.contains { core.rt.held[$0] == nil && core.rt.parked[$0]?.isEmpty == false }
    }
    /// Conversations' reply credits this core issued that its settle counts (#1736 §5.3): in
    /// transit, and replies posted and not yet taken. A credit the replier's step accepted is
    /// the replier's to settle (its live key, or its exemption for a request held for a tick).
    /// An ended issuer counts none (§5.3, #1741 MF2): its credits leave its settle with it. The
    /// mailbox keeps its own count, so a late reply is still disposed of as mail.
    package var outstandingReplies: Int { core.rt.ended ? 0 : core.mailbox?.outstandingReplies ?? 0 }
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
    ///
    /// #1743: no check while this core has owed commands staged or is handing a non-empty list
    /// off. Those commands can begin or end host work, so a view taken before or between them
    /// misses it. `handOffOwed` re-checks after the last one has run. The mark is this core's
    /// (`handingOff`), not the domain's `runningOwed`: a sibling's hand-off has no re-check here.
    @usableFromInline func checkSettleWaiters() {
        if settleWaiters.isEmpty || !owed.isEmpty || handingOff { return }
        for id in settleWaiters.keys.sorted() {
            if let waiter = settleWaiters[id], waiter.tryAnswer(TurnSettleView(core: self)) { settleWaiters.removeValue(forKey: id) }
        }
        if settleWaiters.isEmpty { observeSettleTransfers(nil) }
    }

    /// Sets or clears what re-checks the settle waiters on a change made off the actor: a host
    /// work's transfer, a reply credit's accept by its replier (#1741 MF1), and its withdraw
    /// while in transit (#1741 r2).
    func observeSettleTransfers(_ notify: (@Sendable () -> Void)?) {
        hostWorkRegistry.observeTransfers(notify)
        mailbox?.observeReplySettleChanges(notify)
    }
}

extension TurnActor {
    /// Register before launching the host task. Only its real exit ends the item.
    package func beginHostWork(category: HostWorkCategory) -> HostWork {
        let work = core.hostWorkRegistry.begin(category)
        hostWorkChanged()
        return work
    }

    @discardableResult package func endHostWork(_ work: HostWork) -> Bool {
        guard core.hostWorkRegistry.end(work) else { return false }
        hostWorkChanged()
        return true
    }

    /// The gate owns the worker's continuation. Its predicate must stay false
    /// after release, even when cleanup on this actor is delayed.
    package func parkHostWork(
        _ work: HostWork, owner: UInt64, while isHeld: @escaping @Sendable () -> Bool
    ) -> HostWorkPark? {
        guard !core.releasedOwners.contains(owner),
              let token = core.hostWorkRegistry.park(work, owner: owner, while: isHeld) else { return nil }
        hostWorkChanged()
        return token
    }

    @discardableResult package func releaseHostWorkPark(_ token: HostWorkPark) -> Bool {
        guard core.hostWorkRegistry.release(token) else { return false }
        hostWorkChanged()
        return true
    }

    package var hostWork: HostWorkSnapshot { core.hostWorkRegistry.observe() }

    /// A flush still owes its segment's final check. Otherwise this may be
    /// the last event on the actor, including a receipt on a sibling core.
    private func hostWorkChanged() {
        guard !core.settleWaiters.isEmpty, !core.inSegment, !core.isStepping else { return }
        afterDelivery { actor in actor.core.checkSettleWaiters() }
    }

    /// Tests: waits until `check` has an answer, and returns it; nil when the calling task is
    /// cancelled first. `check` decides the whole answer in one read of the view (a terminal
    /// outcome first, then the counts), and nil keeps waiting. It runs at once, then at each
    /// re-check (`checkSettleWaiters`), on the actor, and the caller is resumed in the segment
    /// whose check answered.
    package func waitForSettle<O: Sendable>(_ check: @escaping (TurnSettleView<M>) -> O?) async -> O? {
        let core = self.core
        if let answer = check(TurnSettleView(core: core)) { return answer }
        core.nextQuiescenceWaiter &+= 1
        let id = core.nextQuiescenceWaiter
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<O?, Never>) in
                self.registerSettle(id, check, continuation)
            }
        } onCancel: {
            Task { await self.settleCancelled(id) }
        }
    }

    /// Registers a settle waiter, unless the caller is cancelled already or the check answers
    /// now (the state may have moved since `waitForSettle`'s first check).
    func registerSettle<O: Sendable>(_ id: UInt64, _ check: @escaping (TurnSettleView<M>) -> O?, _ continuation: CheckedContinuation<O?, Never>) {
        let core = self.core
        if Task.isCancelled { continuation.resume(returning: nil); return }
        // Subscribe before the final read: a transfer either appears in that
        // read or schedules a wake behind this registration.
        if core.settleWaiters.isEmpty {
            core.observeSettleTransfers { [weak self] in
                Task { [weak self] in await self?.hostWorkChanged() }
            }
        }
        if let answer = check(TurnSettleView(core: core)) {
            if core.settleWaiters.isEmpty { core.observeSettleTransfers(nil) }
            continuation.resume(returning: answer)
            return
        }
        core.hooks.onQuiescenceRegistrationForTesting?()
        core.settleWaiters[id] = SettleWaiter(
            tryAnswer: { view in
                guard let answer = check(view) else { return false }
                continuation.resume(returning: answer)
                return true
            },
            cancel: { continuation.resume(returning: nil) })
    }

    func settleCancelled(_ id: UInt64) {
        core.settleWaiters.removeValue(forKey: id)?.cancel()
        if core.settleWaiters.isEmpty { core.observeSettleTransfers(nil) }
    }

    /// Tests: parks the calling worker on a test gate until `releaseParked(key)` or
    /// `releaseOwner(owner)`. The park, the settle waiters' re-check and the continuation are
    /// one entry. A park whose release came first, or whose owner was released, returns at once.
    package func parkWorker(_ key: TurnParkKey, owner: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.registerPark(key, owner: owner, continuation)
        }
    }

    func registerPark(_ key: TurnParkKey, owner: UInt64, _ continuation: CheckedContinuation<Void, Never>) {
        let core = self.core
        // Both reads, no short-circuit: an early release of this key is consumed even when its
        // owner was released too, so the key can't let a later park of the same key through.
        let releasedEarly = core.releasedBeforePark.remove(key) != nil
        if core.releasedOwners.contains(owner) || releasedEarly {
            continuation.resume()
            return
        }
        precondition(core.parked[key] == nil, "\(key) is parked twice")
        core.parked[key] = ParkedWorker(owner: owner, continuation: continuation)
        if case .untracked = key { core.parkedUntracked += 1 }
        core.checkSettleWaiters()
    }

    /// Tests: lets `key`'s worker go. Its park is retired, then the worker resumed, in one entry,
    /// so no settle check reads a released worker as parked. A key not parked yet is kept, and
    /// its park returns at once.
    package func releaseParked(_ key: TurnParkKey) {
        let core = self.core
        guard let worker = core.parked.removeValue(forKey: key) else {
            core.releasedBeforePark.insert(key)
            return
        }
        if case .untracked = key { core.parkedUntracked -= 1 }
        worker.continuation.resume()
        core.checkSettleWaiters()
    }

    /// Tests: lets every worker `owner` parked go, and every one it parks from now on (a gate
    /// owner that is gone, such as a dropped harness, can't release a late park).
    package func releaseOwner(_ owner: UInt64) {
        let core = self.core
        core.releasedOwners.insert(owner)
        if core.hostWorkRegistry.releaseOwner(owner) { hostWorkChanged() }
        let keys = core.parked.compactMap { $0.value.owner == owner ? $0.key : nil }
        for key in keys { releaseParked(key) }
    }

    /// Tests: the workers parked now, and the settle waiters registered now.
    package var parkedWorkersForTesting: Int { core.parked.count }
    package var settleWaitersForTesting: Int { core.settleWaiters.count }
}
