// The barrier wait (#953): a caller whose reply is deferred until a step releases its key, or a
// conversation's flow instance waiting as a waiter the flow engine minted (#1746 §6.2).

import Foundation

/// A waiting caller handed back to the machine: by `Turn.release(where:)`, or by
/// `TurnMachine.handleWaitEnded` when its wait ended another way.
public struct ReleasedWait<M: TurnMachine>: Sendable {
    public let caller: InputID
    public let key: M.BarrierKey
    /// What the caller held when it waited (`Turn.wait`). Every payload comes back exactly once.
    public let payload: M.BarrierPayload
    /// Whether the caller's `.cancelsCall` task had been cancelled when this was read: at the
    /// `release(where:)` call, once for the whole array, or at the hook's step. Always false for
    /// an `.ignoresCancel` caller, whose cancellation is not observed.
    public let cancelled: Bool
    /// The registration's serial (`BarrierRegistrationID`).
    @usableFromInline let serial: BarrierSerial

    @inlinable init(caller: InputID, key: M.BarrierKey, payload: M.BarrierPayload, cancelled: Bool, serial: BarrierSerial) {
        self.caller = caller
        self.key = key
        self.payload = payload
        self.cancelled = cancelled
        self.serial = serial
    }
}

/// One registered barrier wait (#1157): its caller, and a serial that is fresh for every
/// registration. A caller waits once at a time, so the caller finds the entry and the serial
/// tells this registration from a later one of the same caller (a wait filed again): a handle
/// per registration, as a timer's ticket is. Both are the framework's own numbers, so a
/// step can pick registrations where the host's code may run (its key's `==`, a predicate) and
/// take them later by these alone (`Turn.registrations(matching:)`, `Turn.take(_:)`).
@usableFromInline package struct BarrierRegistrationID: Hashable, Sendable {
    @usableFromInline package let caller: InputID
    @usableFromInline package let serial: BarrierSerial

    @inlinable package init(caller: InputID, serial: BarrierSerial) {
        self.caller = caller
        self.serial = serial
    }
}

/// How a registered wait ended without a release. Stepped as `handleWaitEnded`, after the step
/// or entry that ended it, before the caller's answer leaves the core.
public enum WaitEnd: Sendable, Equatable {
    /// The caller's `.cancelsCall` cancellation withdrew it; it is answered `CancellationError`
    /// once the hook's step has run and its outputs are flushed. A reply from the hook is dropped.
    case withdrawn
    /// Its `timeout` passed. The hook answers it (the default: `TurnError.timedOut`).
    case timedOut
    /// A reply to the caller was published while it waited (`Turn.reply`, also one
    /// `reply(after:)` published): that reply is its answer, held until the hook's step has run
    /// and its outputs are flushed; the hook only cleans up, and a reply from it is dropped.
    case answered
    /// `endAll()` ended the core. The hook answers it (the default: `TurnError.closed`).
    case ended

    /// The default hook's answer: `TurnError.timedOut` and `TurnError.closed` for the two ends
    /// whose caller is the hook's to answer, nil for `.withdrawn` and `.answered`, whose caller
    /// has its answer already.
    @inlinable public var error: (any Error)? {
        switch self {
        case .timedOut: TurnError.timedOut
        case .ended: TurnError.closed
        case .withdrawn, .answered: nil
        }
    }
}

/// Why `Turn.wait` didn't register.
public enum WaitRefusal: Sendable, Equatable {
    /// The caller has no waiter: a pre-cancelled `.control` input, or a caller already answered.
    case noWaiter
    /// The caller's `.cancelsCall` task is cancelled.
    case cancelled
    /// `endAll()` has ended the core.
    case ended
}

/// A barrier wait's limit (#954 step 1, package): a budget from the batch's `now`, or an
/// absolute deadline (a wait filed again keeps the one it had).
@usableFromInline package enum WaitLimit: Sendable, Equatable {
    case budget(Duration)
    case until(TurnInstant)
}

/// What `Turn.wait` did. A wait that didn't register hands its payload back here, to the step
/// that tried, which cleans it up and answers the caller.
public enum WaitOutcome<M: TurnMachine>: Sendable {
    /// Registered: the release, the withdraw, the timeout, a published reply or `endAll` ends it,
    /// and the payload comes back through `release(where:)` or `handleWaitEnded`.
    case waiting
    /// Not registered. A cancelled caller that is also expired is `.refused(_, .cancelled)`.
    case refused(M.BarrierPayload, WaitRefusal)
    /// Not registered: the budget was under one nanosecond (zero, negative, or a positive
    /// fraction of a nanosecond).
    case expired(M.BarrierPayload)
}

@usableFromInline
struct BarrierEntry<M: TurnMachine> {
    @usableFromInline var key: M.BarrierKey
    @usableFromInline var payload: M.BarrierPayload
    /// The ticket of its timeout, when it has one: a fresh one per registration.
    @usableFromInline var timer: TimerTicket<InputID>?
    /// Its timeout's heap entry was pushed: only then does its removal leave a stale entry.
    @usableFromInline var armed = false
    /// This registration's serial (`BarrierRegistrationID`).
    @usableFromInline var serial: BarrierSerial

    @inlinable init(key: M.BarrierKey, payload: M.BarrierPayload, timer: TimerTicket<InputID>?, serial: BarrierSerial) {
        self.key = key
        self.payload = payload
        self.timer = timer
        self.serial = serial
    }
}

/// A registered wait that ended without a release, for the driver to step (`handleWaitEnded`).
@usableFromInline
struct WaitEnded<M: TurnMachine> {
    @usableFromInline let caller: InputID
    @usableFromInline let entry: BarrierEntry<M>
    @usableFromInline let why: WaitEnd

    @inlinable init(caller: InputID, entry: BarrierEntry<M>, why: WaitEnd) {
        self.caller = caller
        self.entry = entry
        self.why = why
    }
}

/// A caller whose wait ended and whose hook hasn't stepped yet (`Runtime.settling`). Until it
/// has, the caller counts as claimed: a reply published for it is held, never resumed.
@usableFromInline
struct Settling<M: TurnMachine> {
    /// The caller's answer, once known: the withdraw's `CancellationError`, the reply that claimed
    /// it (`.answered`), or the first reply published for it while its hook was queued. Nil: the
    /// hook answers it (`.timedOut`, `.ended`).
    @usableFromInline var answer: Result<M.Reply, any Error>?

    @inlinable init(answer: Result<M.Reply, any Error>?) { self.answer = answer }
}

/// The `.cancelsCall` callers whose task was cancelled, on a core with barriers. Written by the
/// caller's `onCancel` (any thread, synchronously inside `cancel()`) and removed only by the
/// cancellation's hop to the actor (`callerCancelled`), on every one of its exits: so an ID
/// stays set for the rest of the call's life (across a release and a re-wait), and a cancel
/// that lands after the reply is removed by its own hop. Ordinary replies never touch it.
@usableFromInline
final class CancelledCallers: @unchecked Sendable {
    @usableFromInline let lock = NSLock()
    @usableFromInline var ids: Set<InputID> = []

    @inlinable init() {}

    @inlinable func insert(_ id: InputID) {
        lock.lock()
        defer { lock.unlock() }
        ids.insert(id)
    }

    @inlinable func remove(_ id: InputID) {
        lock.lock()
        defer { lock.unlock() }
        ids.remove(id)
    }

    @inlinable func contains(_ id: InputID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ids.contains(id)
    }

    /// The ones of `candidates` set now, read under one lock: one snapshot for a whole release.
    @inlinable func cancelled(among candidates: [InputID]) -> Set<InputID> {
        lock.lock()
        defer { lock.unlock() }
        return ids.intersection(candidates)
    }

    /// Tests: how many IDs are set now.
    @inlinable var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return ids.count
    }
}

extension Runtime {
    /// Takes `caller`'s entry out of the table, its timer invalidated. `fired`: its timeout's heap
    /// entry is the one firing, already out of the heap. `countsLater`: the key's count is
    /// updated at its next read (`settleBarrierCounts`), so this call runs nothing of the
    /// key type's (#1157).
    @inlinable mutating func removeBarrier(_ caller: InputID, fired: Bool = false, countsLater: Bool = false) -> BarrierEntry<M>? {
        guard let entry = barrierWaiters.removeValue(forKey: caller) else { return nil }
        if countsLater {
            barrierCountChanges.append((entry.key, false))
        } else {
            settleBarrierCounts()
            countBarrier(entry.key, added: false)
        }
        if !watchedBarriers.isEmpty, watchedBarriers.remove(entry.serial) != nil {
            barrierRemovals.append((BarrierRegistrationID(caller: caller, serial: entry.serial), entry.payload))
        }
        if let timer = entry.timer, barrierTimers.cancel(timer) != nil, entry.armed, !fired {
            // Its heap entry is stale now. A staged, unarmed one is filtered out at its arm.
            staleDeadlines &+= 1
        }
        return entry
    }

    @inlinable mutating func countBarrier(_ key: M.BarrierKey, added: Bool) {
        if added {
            barrierCounts[key, default: 0] += 1
        } else if let count = barrierCounts[key], count > 1 {
            barrierCounts[key] = count - 1
        } else {
            barrierCounts.removeValue(forKey: key)
        }
    }

    /// Applies the count changes left for later, in order: before any read or direct update of
    /// `barrierCounts`. It hashes the host's keys, so it never runs in part 3 of a flow engine
    /// step. It runs in a host's own call (`wait`, `release(where:)`, `waiterCount(on:)`), in
    /// part 1 of an engine step that parks, wakes or releases, and in the core's own removals
    /// between steps (a withdraw, a timeout, a reply's claim, the waits the driver ends after
    /// `endAll`), which are no engine step's part 3 and count directly: those still hash the
    /// barrier key after a step's check, and after a recorded failure too (D47's boundary).
    @inlinable mutating func settleBarrierCounts() {
        if barrierCountChanges.isEmpty { return }
        var changes: [(M.BarrierKey, Bool)] = []
        swap(&changes, &barrierCountChanges)
        for (key, added) in changes { countBarrier(key, added: added) }
    }
}

extension Turn {
    /// Defers `caller`'s reply: it waits on `key`, holding `payload`, until a step releases the
    /// key (`release(where:)`), `timeout` passes, its `.cancelsCall` cancellation withdraws it, a
    /// reply to it is published, or `endAll()` ends the core. Every exit but the release steps
    /// `handleWaitEnded` with the payload, in a step of its own.
    ///
    /// `timeout` is a budget from `now` (the batch's clock sample), saturating; it makes the
    /// timeout eligible at that instant, not exact: a release the driver serves first still wins.
    ///
    /// Stops the process (debug and release alike) when `caller` already waits, or has a reply
    /// staged (`reply`, also one held for a request by `reply(after:)`): one caller, one answer.
    /// A replaying core refuses it too: the cancellation flag can't be replayed.
    @inlinable
    public mutating func wait(
        _ caller: InputID, on key: M.BarrierKey, holding payload: M.BarrierPayload, timeout: Duration? = nil
    ) -> WaitOutcome<M> {
        let outcome = registerWait(caller, on: key, holding: payload, limit: timeout.map { .budget($0) })
        if case .waiting = outcome { core.onDiagnostic?(.barrierWait) }
        return outcome
    }

    /// `wait` without its `.barrierWait` diagnostic, and with the limit either a budget from
    /// `now` or an absolute deadline (#954 step 1: a flow's commit files its waits here, runs no
    /// injected code, and reports them after the commit, D27). An absolute deadline at or before
    /// `now` is expired, like a budget under one nanosecond.
    ///
    /// `countsLater`: the key's count is updated at its next read, so a call that registers runs
    /// nothing of the key type's (#1157: a flow's commit files here, after its final check).
    @inlinable
    package mutating func registerWait(
        _ caller: InputID, on key: M.BarrierKey, holding payload: M.BarrierPayload, limit: WaitLimit?,
        countsLater: Bool = false, mintedWaiter: Bool = false
    ) -> WaitOutcome<M> {
        if TurnCore<M>.usesMailbox, core.mailReplay != nil {
            fatalError("TurnCore: a replaying core doesn't take barrier waits")
        }
        #if DEBUG
        if core.rt.flowDeciding { flowDecidingTrap("registering a barrier wait") }
        #endif
        if core.rt.ended { return .refused(payload, .ended) }
        // A settled caller first: it has no waiter, or its answer is fixed (`Settling`), so it
        // can't wait, whatever it left staged.
        // `mintedWaiter` (#1746 §6.2): a conversation's instance waits as a waiter the flow
        // engine minted, with no continuation, no cancel and no staged reply: those checks are a
        // caller's.
        if !mintedWaiter {
            guard core.waiters[caller] != nil, core.rt.settling[caller]?.answer == nil,
                  core.rt.releasing.isEmpty || !core.rt.releasing.contains(caller) else {
                return .refused(payload, .noWaiter)
            }
        }
        if core.rt.barrierWaiters[caller] != nil {
            fatalError("TurnCore: a caller waits on a barrier once at a time")
        }
        if core.rt.replies.contains(where: { $0.0 == caller })
            || core.rt.repliesAfter.values.contains(where: { $0.contains { $0.0 == caller } }) {
            fatalError("TurnCore: a caller with a staged reply can't wait")
        }
        if !mintedWaiter, core.isCancelled(caller) { return .refused(payload, .cancelled) }
        var timer: TimerTicket<InputID>?
        if let limit {
            let instant: Int64
            switch limit {
            case .budget(let timeout):
                // A budget under one nanosecond is expired, never a zero timer.
                if timeout < .nanoseconds(1) { return .expired(payload) }
                instant = TurnCore<M>.saturatingDeadline(core.segmentNow().nanoseconds, timeout)
            case .until(let deadline):
                if deadline <= core.segmentNow() { return .expired(payload) }
                instant = deadline.nanoseconds
            }
            timer = core.rt.barrierTimers.arm(caller, at: TurnInstant(nanoseconds: instant))
            core.rt.dirty = true
        }
        core.rt.barrierWaiters[caller] = BarrierEntry(key: key, payload: payload, timer: timer, serial: core.rt.issueBarrierSerial())
        if countsLater {
            core.rt.barrierCountChanges.append((key, true))
        } else {
            core.rt.settleBarrierCounts()
            core.rt.countBarrier(key, added: true)
        }
        core.counters.barrierWaits += 1
        return .waiting
    }

    /// Takes every caller waiting on a key that `matches` out of the table, oldest first by
    /// `InputID` across the matching keys, each with its timer invalidated and its `cancelled`
    /// read now, once for the whole array. The machine replies to each one, or continues it
    /// with `&turn` (which may `wait` it again), in this step.
    @inlinable
    public mutating func release(where matches: (M.BarrierKey) -> Bool) -> [ReleasedWait<M>] {
        if core.rt.barrierWaiters.isEmpty { return [] }
        let ids = core.rt.barrierWaiters.filter { matches($0.value.key) }.keys.sorted { $0.raw < $1.raw }
        let cancelled = core.cancelledCallers?.cancelled(among: ids) ?? []
        var released: [ReleasedWait<M>] = []
        released.reserveCapacity(ids.count)
        for id in ids {
            guard let entry = core.rt.removeBarrier(id) else { continue }
            released.append(ReleasedWait(caller: id, key: entry.key, payload: entry.payload,
                                     cancelled: cancelled.contains(id), serial: entry.serial))
        }
        return released
    }

    /// `release(where:)` with the caller and the payload in the predicate: takes only the waits
    /// whose caller, key and payload `matches`, and leaves every other waiter registered, a
    /// waiter on the same key included. A flow host releases its own waits with it
    /// (`flowHostRelease`), and leaves the flows' (D36): a wait it would take and then not
    /// answer would never come back. Select and apply in one call: `registrations(matching:)`,
    /// then the removals, which count directly.
    package mutating func release(matching matches: (InputID, M.BarrierKey, M.BarrierPayload) -> Bool) -> [ReleasedWait<M>] {
        // Select, then apply at once: this call's own removals count directly.
        let ids = registrations(matching: matches).map(\.caller)
        if ids.isEmpty { return [] }
        let cancelled = core.cancelledCallers?.cancelled(among: ids) ?? []
        var released: [ReleasedWait<M>] = []
        released.reserveCapacity(ids.count)
        for id in ids {
            guard let entry = core.rt.removeBarrier(id) else { continue }
            released.append(ReleasedWait(caller: id, key: entry.key, payload: entry.payload,
                                     cancelled: cancelled.contains(id), serial: entry.serial))
        }
        return released
    }

    /// The registrations whose caller, key and payload `matches`, oldest first by `InputID`:
    /// the selection half of a release (#1157). It runs the host's code (`matches`, and what it
    /// compares), so a step calls it where that may run, and takes what it picked later with
    /// `take(_:)`, which runs none.
    package func registrations(matching matches: (InputID, M.BarrierKey, M.BarrierPayload) -> Bool) -> [BarrierRegistrationID] {
        if core.rt.barrierWaiters.isEmpty { return [] }
        return core.rt.barrierWaiters.filter { matches($0.key, $0.value.key, $0.value.payload) }
            .map { BarrierRegistrationID(caller: $0.key, serial: $0.value.serial) }
            .sorted { $0.caller.raw < $1.caller.raw }
    }

    /// Takes the registrations `picked` that are still registered out of the table, in the
    /// order given, each with its timer invalidated and its `cancelled` read now, once for the
    /// whole array: the apply half of a release (#1157). A registration that left since it was
    /// picked is skipped, and so is one whose caller waits again: the later registration has
    /// another serial and stays. It compares the framework's own numbers only and runs nothing
    /// of the host's: the keys' counts are updated at their next read.
    package mutating func take(_ picked: [BarrierRegistrationID]) -> [ReleasedWait<M>] {
        if picked.isEmpty || core.rt.barrierWaiters.isEmpty { return [] }
        let live = picked.filter { core.rt.barrierWaiters[$0.caller]?.serial == $0.serial }
        let cancelled = core.cancelledCallers?.cancelled(among: live.map(\.caller)) ?? []
        var released: [ReleasedWait<M>] = []
        released.reserveCapacity(live.count)
        for id in live {
            guard let entry = core.rt.removeBarrier(id.caller, countsLater: true) else { continue }
            released.append(ReleasedWait(caller: id.caller, key: entry.key, payload: entry.payload,
                                     cancelled: cancelled.contains(id.caller), serial: entry.serial))
        }
        return released
    }

    /// The callers waiting on `key` now.
    @inlinable public func waiterCount(on key: M.BarrierKey) -> Int {
        core.rt.settleBarrierCounts()
        return core.rt.barrierCounts[key] ?? 0
    }

    /// Whether `caller` still waits for its answer now: it has its continuation, no answer is
    /// fixed for it (nor being fixed by this batch's release, as `wait` reads it), and its
    /// `.cancelsCall` task isn't cancelled. #954's flows read their caller's
    /// cancel here, at the seam that acts on it, never from a snapshot carried into a later step
    /// (#954 step 1, MF-1).
    @inlinable package func callerWaits(_ caller: InputID) -> Bool { core.callerWaits(caller) }

    #if DEBUG
    /// #954 step 1a (the `flagOnlyCancel` mutation only, debug builds): the core's cancel flag
    /// alone, which its hop clears.
    @inlinable package func callerCancelFlag(_ caller: InputID) -> Bool { core.isCancelled(caller) }
    #endif
}

extension MailTurn {
    /// `Turn.release(where:)`: a mail can finish a waiting caller. It can't make one wait (a mail
    /// has no caller); a continuation that must wait again hands off through an input.
    @inlinable
    public mutating func release(where matches: (M.BarrierKey) -> Bool) -> [ReleasedWait<M>] {
        turn.release(where: matches)
    }

    /// `Turn.waiterCount(on:)`.
    @inlinable public func waiterCount(on key: M.BarrierKey) -> Int { turn.waiterCount(on: key) }
}

extension TurnCore {
    /// The machine has barriers (`BarrierKey` isn't `Never`). A constant once specialized: the
    /// barrier paths fold away for a machine without them.
    @inlinable static var usesBarriers: Bool { M.BarrierKey.self != Never.self }

    /// The core keeps a synchronous flag per cancelled `.cancelsCall` caller
    /// (`CancelledCallers`): with barriers, and on every flow host, whose begin and acts read a
    /// cancel before its hop has landed (#1205: a flow host needs no barrier key). Read at the
    /// core's init and in a cancel's hop only, so it isn't inlined (`FlowHost` is a package
    /// protocol, which inlinable code can't name).
    @usableFromInline static var tracksCancelFlags: Bool { usesBarriers || isFlowHost }
    /// Whether the machine is a flow host: its flows need the core's cancel flags and a step for
    /// a request whose worker returned no input (`Abandonment.noResult`, #1207).
    @usableFromInline static var isFlowHost: Bool { M.self is any FlowHost.Type }

    /// A registered wait that ended without a release, in a step of its own. The caller is
    /// `settling` from the end until this step: a fixed answer is then released, published in
    /// the drain's replies phase after the hook's outputs; with none, the caller is an ordinary
    /// waiter again, and the hook's reply (or a later one) answers it.
    @inlinable func stepWaitEnded(_ caller: InputID, _ entry: BarrierEntry<M>, _ why: WaitEnd) {
        noteDispatch()
        enterStep(nil)
        var turn = Turn<M>(core: self, input: nil)
        let released = ReleasedWait<M>(caller: caller, key: entry.key, payload: entry.payload,
                                   cancelled: isCancelled(caller), serial: entry.serial)
        machine.handleWaitEnded(released, why, &turn)
        leaveStep()
        // The hook has returned: a journaled removal held for it is ready for its reader.
        if !rt.barrierRemovalsHeld.isEmpty, let back = rt.barrierRemovalsHeld.removeValue(forKey: caller) {
            rt.barrierRemovals.append(contentsOf: back)
        }
        if let settled = rt.settling.removeValue(forKey: caller), let answer = settled.answer {
            rt.releasing.insert(caller)
            rt.released.append((caller, answer))
            rt.dirty = true
        }
    }

    /// Tests: the next dispatch ordinal.
    package var nextOrdinalForTesting: UInt64 { nextOrdinal }

    /// `now + budget` for a budget of at least one nanosecond, in whole nanoseconds: `TurnInstant`'s
    /// saturating `+` (#791), so no budget traps or wraps, and one past `Int64`'s range still
    /// lands below `Int64.max` from a negative `now`.
    @inlinable package static func saturatingDeadline(_ now: Int64, _ budget: Duration) -> Int64 {
        (TurnInstant(nanoseconds: now) + budget).nanoseconds
    }

    /// Whether `caller`'s `.cancelsCall` task has been cancelled (cores with `tracksCancelFlags`).
    @inlinable func isCancelled(_ caller: InputID) -> Bool {
        cancelledCallers?.contains(caller) == true
    }

    /// Tests: whether `caller` still has its continuation (it hasn't been resumed).
    package func hasWaiterForTesting(_ caller: InputID) -> Bool { waiters[caller] != nil }
    /// Tests: the stale-entry count that decides compaction.
    package var staleDeadlinesForTesting: Int { rt.staleDeadlines }

    /// Tests: the barrier waiters now, and the cancellation flags set now.
    package var barrierWaitersForTesting: Int { rt.barrierWaiters.count }
    /// Tests: each barrier waiter's key, in admission (`InputID`) order.
    package var barrierKeysForTesting: [M.BarrierKey] {
        rt.barrierWaiters.sorted { $0.key.raw < $1.key.raw }.map(\.value.key)
    }
    /// Tests: each barrier waiter's payload, in admission (`InputID`) order.
    package var barrierPayloadsForTesting: [M.BarrierPayload] {
        rt.barrierWaiters.sorted { $0.key.raw < $1.key.raw }.map(\.value.payload)
    }
    package var cancelledCallersForTesting: Int { cancelledCallers?.count ?? 0 }
    /// Tests: the instant the core's timer sleeps until, if it sleeps.
    package var sleeperTargetForTesting: TurnInstant? { sleeperTarget }
}

extension TurnCore {
    /// `Turn.callerWaits`, read from the core itself: a worker's act reads it between steps,
    /// where there is no `Turn` (#1181).
    @inlinable package func callerWaits(_ caller: InputID) -> Bool {
        waiters[caller] != nil && rt.settling[caller]?.answer == nil
            && (rt.releasing.isEmpty || !rt.releasing.contains(caller)) && !isCancelled(caller)
    }
}
