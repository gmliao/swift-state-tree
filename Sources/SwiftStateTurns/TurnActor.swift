// The adopter's side: the actor that owns a core, its entries, and the driver.

/// An actor that runs a machine on a `TurnCore`.
///
/// The core's timer task (one per core, for every deadline and timer) doesn't keep the actor
/// alive: it holds it weakly, so a periodic timer doesn't outlive the actor's last owner. An
/// effect's task does, until its result has been handled, so launched work is never dropped.
/// Released with no effect in flight, the actor and its core go away, and the core cancels its
/// timer task. A `sendAndWait` still waiting then is a bug (a debug
/// assertion), so an adopter ends its keys (`endAll`) and answers its callers first.
///
/// An actor is non-generic. The core's step path is `@inlinable` and is specialized only where
/// the actor's type is concrete: a generic actor declared in one module and instantiated from
/// another runs the generic copy, several times slower per step, with no error. `TurnDiagnostics`
/// reports it in a build made for that.
public protocol TurnActor: Actor {
    /// `PlainData`: only a machine that `@PlainData` checked can be run.
    associatedtype M: TurnMachine & PlainData
    /// A stored `let` (a lint checks it; the core's incarnation covers what a replaced core
    /// could otherwise do).
    var core: TurnCore<M> { get }
    /// The asynchronous work of an effect, off the actor. It doesn't throw: nil means nothing to
    /// mail, and an error is a case of the input. Its result comes back as an input.
    ///
    /// A tracked request's work (`Turn.request`) is cancelled when its request is abandoned (a
    /// `cancel`, its deadline, its key's `end`, `endAll`): structured cancellation, so work a key
    /// owns ends with it. A cancellation asks the work to stop: `perform` checks `Task.isCancelled`
    /// only at safe points, and work that changes something outside settles that change before it
    /// returns (an `.untilWorkerReturns` hold ends when the worker's completion runs). Its late
    /// result goes to `handleLateResult`. Work that ignores the cancellation runs to its end and
    /// keeps the actor until then. Work that must finish goes through `run`, which is never
    /// cancelled. With a mailbox, a replay gets its completions from `perform` again, so the
    /// adopter's contract is that a cancelled `perform` returns nil. That keeps a replay's
    /// completion the same only when the cancel lands before the worker's last safe point: one
    /// past it returns its real input, and a nil that retires an `.untilWorkerReturns` hold still
    /// takes an ordinal.
    @concurrent nonisolated func perform(_ effect: M.Effect) async -> M.Input?
    /// The synchronous sink of a step's outputs, called between steps.
    func flush(_ outputs: consuming [M.Output])
    /// The core's mailbox, for `post`: a stored `nonisolated let` assigned from `core.mailbox` (a lint
    /// checks it). A machine without mail gets nil by default.
    nonisolated var mailbox: TurnMailbox<M.Mail>? { get }
    /// The commands the entry's committed steps owe, in commit order (#546 B3-1c 0a H1/H2):
    /// called once at the end of every entry, `[]` included, before the entry returns. It runs
    /// host code only (0a C5): it decides nothing, never awaits, may enqueue writer elements,
    /// may `post` to its own core or to another member's mailbox, and may launch a task that
    /// submits later; it never enters a core of its domain (`send`, `query`, a member's turn).
    /// A machine that owes nothing (`Owed == Never`) gets a default that is never called.
    func runOwed(_ owed: [M.Owed])
    /// Commands a nested send owed (0a H3): a send into a core whose binding is nested defers
    /// its products to the domain's queue, so its commands can't run in a pinned order. They
    /// are dropped, counted, and given here. The default stops the process, in release builds
    /// too: a host that owes and doesn't override this loses a decision silently otherwise.
    func refusedOwed(_ dropped: [M.Owed])
}

extension TurnActor where M.Mail == Never {
    @inlinable public nonisolated var mailbox: TurnMailbox<Never>? { nil }
}

extension TurnActor where M.Owed == Never {
    @inlinable public func runOwed(_ owed: [Never]) {}
}

extension TurnActor {
    @inlinable public func refusedOwed(_ dropped: [M.Owed]) {
        preconditionFailure("TurnActor: a nested send owed \(dropped.count) command(s); its host must override refusedOwed (#546 B3-1c 0a H3)")
    }
}

/// Only the synchronous continuation of acceptsEntry may use a checked entry.
/// An explicit receive also takes mail when nested under another member.
@usableFromInline
enum TurnEntry {
    case ordinary, checked, explicitReceive
}

extension TurnActor {
    /// Submits `input`. Steps now when the core is idle; queued when a step or batch runs.
    /// Refused (closed, withdrawn, over the queue limit), it is dropped and counted.
    @inlinable public func send(_ input: M.Input) {
        submit(input, caller: nil)
    }

    /// Submits `input` and waits for its reply (`Turn.reply`). Refused, it throws `TurnError`.
    /// `cancellation` says what this call's task cancellation does; see `CallerCancellation`.
    @inlinable public func sendAndWait(_ input: M.Input, cancellation: CallerCancellation) async throws -> M.Reply {
        let core = self.core
        core.nextInput &+= 1
        let id = InputID(raw: core.nextInput)
        switch cancellation {
        case .ignoresCancel:
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<M.Reply, any Error>) in
                core.waiters[id] = continuation
                self.submit(input, caller: id)
            }
        case .cancelsCall:
            // A mail replay can't place a cancellation: its driver can't tell a call cancelled
            // before submission from one whose cancellation entry withdrew it (both throw
            // `CancellationError`), so it can't reproduce the ordinals. A replayed core's calls
            // use `.ignoresCancel` (plan §3.9).
            if TurnCore<M>.usesMailbox, core.mailReplay != nil {
                fatalError("TurnActor: a mail replay doesn't take .cancelsCall calls; use .ignoresCancel")
            }
            // Through `read`, as every access to the machine outside a step: from inside a step
            // (a task started synchronously on the actor) it stops instead of reading mid-write.
            let isControl = core.read { machine in
                if case .control = machine.inputPolicy(for: input) { return true } else { return false }
            }
            if Task.isCancelled {
                // Cancelled before entry: a control input is still submitted and stepped,
                // but its caller doesn't wait. A reply from its step finds no waiter. A normal
                // input isn't submitted. Checked here, before the handler, so no cancellation
                // hop is made for a call that never waits.
                core.counters.cancelledCalls += 1
                if isControl { submit(input, caller: id, readControl: isControl) }
                throw CancellationError()
            }
            // On a core with barriers or a flow host's, the cancellation is also a flag set
            // synchronously here, so a step that runs before the hop (a release, a re-wait, a
            // flow's begin or act) reads it; the hop removes it on every exit (`CancelledCallers`).
            let flags = core.cancelledCallers
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<M.Reply, any Error>) in
                    if Task.isCancelled, !isControl {
                        core.counters.cancelledCalls += 1
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    core.waiters[id] = continuation
                    self.submit(input, caller: id, readControl: isControl)
                }
            } onCancel: {
                flags?.insert(id)
                Task { await self.callerCancelled(id) }
            }
        }
    }

    /// A synchronous collaborator's question, answered as a step. Between steps only: from
    /// inside a step it stops the process.
    ///
    /// Called outside a batch, what the answer's step produced (outputs, replies, effects) has
    /// left the core when this returns. Called from inside a batch (a collaborator the driver
    /// called between two steps), it leaves when that batch drains, after the return.
    ///
    /// The answer can change state, so with a mailbox a query takes a dispatch ordinal, as any
    /// step: a recorded core's queries replay in the same order. A read that must not count
    /// goes through `read`.
    @inlinable public func query(_ query: M.Query) -> M.Answer {
        self.query(query, entry: .ordinary)
    }

    @inlinable func query(_ query: M.Query, entry: TurnEntry) -> M.Answer {
        let core = self.core
        assertNoOwedHandOff()
        // In a segment (a collaborator's query from `flush`) it is no entry: its commands stay
        // in the list for the enclosing entry's hand-off.
        let began = !core.inSegment
        defer { if began { endEntryIfOpen() } }
        if began { beginEntry(entry) }
        let answer = core.stepAnswer(query)
        if !core.inSegment, core.rt.dirty { runSegment() }
        return answer
    }

    /// Crossing into an attached core is checked before touching its mail or ordinal.
    /// The caller maps refusal to its own result rather than fabricating an M.Answer.
    @inlinable package func acceptsEntry(in domain: TurnDomain, diagnoseOnly: Bool = false) -> Bool {
        guard let binding = core.binding, binding.domain === domain else {
            if !diagnoseOnly { assertionFailure("Unbound or foreign turn domain") }
            return false
        }
        domain.preconditionIsolated()
        guard binding.nested, TurnCore<M>.usesMailbox else { return true }
        if core.mailReplay != nil {
            core.onReplayDivergence?(.nestedEntry)
            return false
        }
        if binding.recordingInvalid || core.onMailTaken != nil {
            binding.recordingInvalid = true
            core.onMailTaken = nil
            return false
        }
        return true
    }

    /// A recorded mailbox cannot express a nested entry in the current format.
    package var recordingInvalid: Bool { core.binding?.recordingInvalid == true }

    @inlinable package func checkedQuery(_ request: M.Query, in domain: TurnDomain) -> M.Answer? {
        guard acceptsEntry(in: domain) else { return nil }
        return query(request, entry: .checked)
    }

    @inlinable package func checkedSend(_ input: M.Input, in domain: TurnDomain) -> Bool {
        guard acceptsEntry(in: domain) else { return false }
        submit(input, caller: nil, entry: .checked)
        return true
    }

    /// The mailbox fence is explicit. Its effects still observe domain delivery order.
    @inlinable package func receiveAndQuery(_ request: M.Query, in domain: TurnDomain) -> M.Answer? {
        assertNoOwedHandOff()
        guard acceptsEntry(in: domain), !core.isStepping else { return nil }
        // A same-core callback between steps shares the existing receive span.
        // A sibling cannot open a second span on this already active segment.
        if core.inSegment {
            guard core.binding?.nested != true else {
                assertionFailure("A nested explicit receive cannot enter a running segment")
                return nil
            }
            return query(request)
        }
        defer { endEntryIfOpen() }
        beginEntry(.explicitReceive)
        let answer = core.stepAnswer(request)
        if core.rt.dirty { runSegment() }
        return answer
    }

    /// Keep host cleanup behind the effects of an explicit receive, including
    /// when an earlier drain has handed its tail to a continuation.
    @inlinable package func afterDelivery(_ body: @escaping (isolated Self) -> Void) {
        if let binding = core.binding, binding.defersDelivery {
            binding.delivery.append { body(self) }
        } else { body(self) }
    }

    // MARK: Entries

    /// A new entry from outside: a new batch, so the next `Turn.now` reads the clock. It takes
    /// the mailbox first (`takeMailBeforeStep`), under a fresh mailbox budget, so the entry's own checks
    /// read the state after the mail. Every entry that calls it ends through the segment
    /// epilogue (`if core.rt.dirty { runSegment() }`), its stale returns included.
    @inline(__always)
    @inlinable func beginEntry(_ entry: TurnEntry = .ordinary) {
        let core = self.core
        if TurnCore<M>.owes { noteEntryBegan() }
        core.cachedNow = nil
        if let binding = core.binding {
            // Checked crossings already validated identity and isolation in acceptsEntry.
            if entry == .ordinary { binding.domain.preconditionIsolated() }
            if binding.nested && entry != .explicitReceive { return }
        }
        if TurnCore<M>.usesMailbox, let mailbox = core.mailbox {
            #if DEBUG
            core.entryTakesForTesting &+= 1
            // No span is open between entries, so none owes the mailbox's close (#1093).
            if core.tookMailThisSpan || mailbox.checkingForTesting {
                assertionFailure("TurnActor: an entry began with the mailbox's close owed by an earlier span (#1093)")
            }
            #endif
            core.mailBudget = mailbox.capacity
            takeMailBeforeStep()
        }
    }

    /// An entry's boundary, after its mailbox take and before its own work (a completion, a
    /// deadline, a timer, a gate's return), as an admission is (plan §3.9): it takes an
    /// ordinal, so a mail posted between the take and the work, which steps after the work
    /// live, is keyed after the boundary and replays there too. Every such entry calls it
    /// when it still has state to change after its take; a stale arrival (a nil result or gate
    /// return that changes nothing, a stale deadline, timer or cancellation) takes none, so it
    /// counts the same wherever the scheduler lands it.
    @inlinable func entryBoundary() {
        let core = self.core
        guard TurnCore<M>.usesMailbox else { return }
        core.noteDispatch()
        core.hooks.onEntryBoundaryForTesting?()
    }

    // MARK: Owed commands (#546 B3-1c 0a)

    /// C5 (#1694 MF2): no entry into a core while a command of its domain runs. Debug builds
    /// check it at the top of every entry API, before any fast path (a queued send, an in-segment
    /// query), for every bound core whatever its `Owed`: the flag is the domain's. An unbound
    /// core checks its own.
    @inline(__always)
    @inlinable func assertNoOwedHandOff() {
        #if DEBUG
        if let binding = core.binding {
            assert(!binding.delivery.runningOwed, "TurnActor: a command entered a core of its domain (#546 B3-1c 0a C5)")
        } else if TurnCore<M>.owes {
            assert(!core.runningOwed, "TurnActor: a command entered a core of its domain (#546 B3-1c 0a C5)")
        }
        #endif
    }

    /// An owing core's entry begins: its owed list is empty (C2).
    ///
    /// An entry can begin while another of this core is still open, by one path only (#1694 MF1):
    /// a clean step's `leaveStep` runs its domain's queue (`finish()`) before its entry ends,
    /// and a batch or an `afterDelivery` body there enters this core again. The outer entry may
    /// owe by then: a step that owes is never clean (`Turn.owe` marks the segment dirty), but an
    /// earlier step of the same entry may have owed (a mail its take stepped, before a clean
    /// taken deadline or completion; #1694 H-A). Its list, in commit order, is handed off here,
    /// before the inner entry opens; the inner entry's end re-opens the outer one, so its later
    /// steps (a completion entry's segment after its clean step) hand off at its own end.
    @inlinable func noteEntryBegan() {
        let core = self.core
        if core.entryOpen {
            core.entryOpen = false
            handOffOwed()
            core.preemptedEntries += 1
        }
        precondition(core.owed.isEmpty, "TurnActor: an entry began with \(core.owed.count) owed command(s) not handed off (#546 B3-1c 0a C2)")
        core.entryOpen = true
    }

    /// The end of an entry, run by every entry function's `defer` (H1/H2): when an entry is
    /// open, the owed list goes to `runOwed` once, `[]` included. `refusing`: a nested send's
    /// commands are dropped and given to `refusedOwed` (H3).
    @inline(__always)
    @inlinable func endEntryIfOpen(refusing: Bool = false) {
        guard TurnCore<M>.owes else { return }
        let core = self.core
        guard core.entryOpen else { return }
        core.entryOpen = false
        handOffOwed(refusing: refusing)
        // An inner entry that preempted an open one re-opens it: the outer entry's later steps
        // (a completion entry's segment after its clean step) still hand off at its end.
        if core.preemptedEntries > 0 {
            core.preemptedEntries -= 1
            core.entryOpen = true
        }
    }

    /// Swaps the owed list out and runs it: `runOwed` with the domain's (or the core's)
    /// `runningOwed` set, so a command that enters a core stops in its `beginEntry` (C5).
    @inlinable func handOffOwed(refusing: Bool = false) {
        let core = self.core
        var taken: [M.Owed] = []
        swap(&taken, &core.owed)
        let refused = refusing && !taken.isEmpty
        if refused {
            assertionFailure("TurnActor: a nested send owed \(taken.count) command(s) (#546 B3-1c 0a H3)")
            core.counters.owedRefused += taken.count
        }
        // `refusedOwed` is host code under C5 too: it enters no core of the domain. The flag is
        // saved and restored, not cleared: a forbidden nested hand-off in a release build must
        // not clear an outer one's (#1694 MF2). No row shows it: in a debug build the first
        // forbidden entry traps, and no release-build code reads the flag (C5 is a debug check).
        // The restore keeps the flag right for any later reader.
        let binding = core.binding
        let saved = binding?.delivery.runningOwed ?? core.runningOwed
        if let binding { binding.delivery.runningOwed = true } else { core.runningOwed = true }
        // #1743: set for a non-empty list only, since an empty hand-off has no re-check below.
        let wasHandingOff = core.handingOff
        if !taken.isEmpty { core.handingOff = true }
        if refused { refusedOwed(taken) } else if !refusing || taken.isEmpty { runOwed(taken) }
        core.handingOff = wasHandingOff
        if let binding { binding.delivery.runningOwed = saved } else { core.runningOwed = saved }
        precondition(core.owed.isEmpty, "TurnActor: a command staged an owed command (#546 B3-1c 0a C5)")
        // #1743: the settle check returned while these commands were staged or running
        // (`checkSettleWaiters`), so it runs here, after the last one: a command that begins or
        // ends host work is in the view the check reads.
        // The core is clean at every hand-off (#1743), so the check here sees no segment still to
        // come: an entry's end follows its epilogue's `runSegment`, which clears `dirty`; the
        // preempting hand-off comes only from a clean step's `leaveStep`; the batch's rerun
        // follows its `runSegment`.
        assert(taken.isEmpty || !core.rt.dirty, "TurnActor: owed commands handed off while the core is dirty (#1743)")
        if !taken.isEmpty, !core.settleWaiters.isEmpty {
            if let binding, binding.defersDelivery {
                binding.delivery.append { self.core.checkSettleWaiters() }
            } else { core.checkSettleWaiters() }
        }
    }

    // MARK: The mailbox

    /// Posts `mail` to the core's mailbox, from any thread, without awaiting: the core steps it
    /// (`handleMail`) before the next step after the check that sees it, within an entry's
    /// budget. A mail posted after a check's watermark, or while an entry is admitting its
    /// own input, steps after that step, at the next check. False when the mailbox is
    /// full: the mail isn't stored (the first pending mail wins) and the refusal is counted.
    /// The post that finds the mailbox empty, with no span on the actor checking it, schedules one
    /// wake (`mailboxWoke`), an own job charged when it starts on the actor (`ownJob`). A post
    /// that a running span will take leaves it to that span's closing check (#1093).
    @inlinable public nonisolated func post(_ mail: M.Mail) -> Bool {
        guard let mailbox else { fatalError("TurnActor: post on an actor whose machine takes no mail") }
        guard let needsWake = mailbox.append(mail) else { return false }
        if needsWake { Task { await self.ownJob(.edgeWake) } }
        return true
    }

    /// The edge wake a post that owns one starts, as `post`'s: a credit's, shared by
    /// `reserveMail()`, `reserveReply(for:)` and `reserveGuaranteedReply(for:)` (while the credit is unspent
    /// it holds this actor strongly), and a guaranteed post's.
    @inlinable nonisolated var creditWake: @Sendable () -> Void { { Task { await self.ownJob(.edgeWake) } } }

    /// Reserves one slot in the core's mailbox past its ordinary capacity (#546 D0), so a mail
    /// that must reach the core (an answer someone waits for) can't be refused: the credit's
    /// `post(_:)` stores it there, and the core takes it in post order, as any mail: an entry's
    /// mail step or an in-step take (`Turn.takeMail`), which needs no `handleMail`. A mail replay
    /// stores it, charged against the limit, and never steps it. Nil when the
    /// core's `mailCreditLimit` credits are outstanding (reserved, or posted and not yet taken):
    /// an ordinary answer, before the work that would post. A credit dropped unspent gives its
    /// slot back. While unspent, the credit holds this actor strongly, so its mail always has a
    /// core to step it (`MailCredit`).
    public nonisolated func reserveMail() -> MailCredit<M.Mail>? {
        guard let mailbox else { fatalError("TurnActor: reserveMail on an actor whose machine takes no mail") }
        return mailbox.reserve(wake: creditWake)
    }

    /// Tests: `post`, with `beforeAppend` awaited before the mailbox's critical section (its "was
    /// empty" read and the append) and `afterAppend` between the append and the wake, so a test
    /// can hold a post at either point.
    @inlinable package nonisolated func postForTesting(
        _ mail: M.Mail,
        beforeAppend: @Sendable () async -> Void = {},
        afterAppend: @Sendable () async -> Void = {}
    ) async -> Bool {
        guard let mailbox else { fatalError("TurnActor: post on an actor whose machine takes no mail") }
        await beforeAppend()
        guard let needsWake = mailbox.append(mail) else { return false }
        await afterAppend()
        if needsWake { Task { await self.ownJob(.edgeWake) } }
        return true
    }

    /// One of the core's own jobs, started on the actor (#1076): it takes its charge first
    /// (`takesOwnJobYield`) and, on every `TurnCore.ownJobYieldBudget`-th one, yields here, before
    /// it reads anything, then runs the job's synchronous entry. Other entries can run during
    /// the yield, as they can before a job starts; each pending flag (`continuationScheduled`,
    /// `mailboxWakeScheduled`) stays set across it and is cleared by its owner, so no second job
    /// is scheduled meanwhile.
    @inlinable func ownJob(_ kind: OwnJobKind) async {
        let core = self.core
        switch kind {
        case .continuation: core.ownJobStartsForTesting.continuations &+= 1
        case .edgeWake: core.ownJobStartsForTesting.edgeWakes &+= 1
        case .remainderWake: core.ownJobStartsForTesting.remainderWakes &+= 1
        }
        #if DEBUG
        if case .edgeWake = kind, let hold = core.hooks.onEdgeWakeHoldForTesting?() { await hold() }
        if case .continuation = kind, let hold = core.hooks.onContinuationHoldForTesting?() { await hold() }
        #endif
        if takesOwnJobYield(core) { await Task.yield() }
        switch kind {
        case .continuation: continueBatch()
        case .edgeWake: mailboxWoke()
        case .remainderWake: mailboxWoke(remainder: true)
        }
    }

    /// The mailbox's wake: an ordinary entry. It finds the mailbox empty when an entry took the
    /// mail first (`emptyMailboxWakes`), and ends through the epilogue either way. `remainder`:
    /// the epilogue's wake for mail left (by a spent budget, or found by a closing check), which
    /// owns `mailboxWakeScheduled`; a post's wake leaves the flag alone, so it can't clear it
    /// while a remainder wake is pending.
    @inlinable func mailboxWoke(remainder: Bool = false) {
        let core = self.core
        defer { endEntryIfOpen() }
        core.hooks.onMailboxWakeForTesting?()
        if remainder { core.mailboxWakeScheduled = false }
        if let mailbox = core.mailbox, mailbox.isEmpty { core.counters.emptyMailboxWakes += 1 }
        // A replay's mail comes from its record only, never from a wake: a replayed `flush` that
        // posts physical mail doesn't make a scheduler-placed entry. (Here, after the counter:
        // returning before it costs the function its specialization on mailbox machines.)
        guard core.mailReplay == nil else { return }
        beginEntry()
        if core.rt.dirty { runSegment() }
    }

    /// The entry's mailbox take. It steps the mail posted before it, in the segment's mode
    /// (`inSegment` set, so a send from `flush` queues and a query answers in place), draining
    /// each one's products before the next. When it stepped a mail or left some, the entry
    /// runs a segment now, before its own checks and step (products first, plan §3.4): the
    /// whole loop, so what the mail caused (queued sends, releases, abandonments, due
    /// follow-ups, mail posted meanwhile) steps before the entry's own work, as a wake's
    /// segment would have stepped it before any later entry. That is what replay relies on: it
    /// steps a wake's mail at the next entry's take. Leaving mail (a post after the
    /// watermark) happens only live; running the segment for it too is a live ordering choice,
    /// mail before the entry's work, not a replay need. Inside a segment, the enclosing loop
    /// steps the products instead.
    @inlinable func takeMailBeforeStep() {
        let core = self.core
        // Not from inside a step or a read (a `query` from a collaborator a step calls): that
        // call stops in its own step's borrow check, with its own message.
        guard TurnCore<M>.usesMailbox, core.borrows == 0, let mailbox = core.mailbox else { return }
        let replaying = core.mailReplay != nil
        if !replaying, mailbox.isEmpty { return }
        // An entry's take: never inside a segment, whose served `now` the clear below would drop.
        if core.inSegment { fatalError("TurnActor: an entry's mailbox take inside a segment") }
        core.inSegment = true
        let stepped = replaying ? takeStaged() : takeMail(mailbox)
        core.inSegment = false
        // A replay never drains the physical mailbox (a replayed `flush` may post to it), so
        // there only a staged step runs a segment.
        if stepped || (!replaying && !mailbox.isEmpty) {
            core.rt.dirty = true
            runSegment()
        }
        // The entry's own work reads its own `now`.
        core.productsNow = nil
    }

    /// One check: the mail at or below the mailbox's watermark now, one head at a time, each
    /// stepped and its products drained before the next is removed. Spends the entry's budget.
    /// True when it stepped any.
    @inlinable func takeMail(_ mailbox: TurnMailbox<M.Mail>) -> Bool {
        let core = self.core
        if core.mailBudget == 0 { return false }
        let watermark = mailbox.watermark
        core.hooks.onMailboxCheckForTesting?()
        var stepped = false
        while core.mailBudget > 0, let mail = mailbox.removeHead(atOrBelow: watermark) {
            core.mailBudget -= 1
            let key = MailRecordKey.before(step: core.nextOrdinal, index: core.beforeIndex)
            core.beforeIndex += 1
            if let record = core.onMailTaken { record(key, [mail], core.segmentNow()) }
            core.stepMail(mail)
            drainProducts()
            stepped = true
        }
        // The removals handed this span the wake obligation (`TurnMailbox.checking`): its
        // epilogue closes it.
        if stepped { core.tookMailThisSpan = true }
        return stepped
    }

    /// A replay's check: the staged mail for the next step's `before` keys, in order, each
    /// with its recorded `now`. The budget doesn't apply: the record fixed where each one steps.
    /// The last staged mail's `now` stays served (`productsNow`) for the rest of the replay's
    /// segment, as the live segment that stepped it cached it, until a later staged mail
    /// overwrites it, the entry's own work starts or the segment ends. A check in the entry's
    /// own segment recorded that segment's `now`, so serving it there changes nothing.
    @inlinable func takeStaged() -> Bool {
        let core = self.core
        var stepped = false
        while let head = core.mailReplay?.first,
              head.key == .before(step: core.nextOrdinal, index: core.beforeIndex) {
            core.mailReplay?.removeFirst()
            core.beforeIndex += 1
            core.productsNow = head.now
            for mail in head.mail {
                core.stepMail(mail)
                drainProducts()
            }
            stepped = true
        }
        return stepped
    }

    /// Replay: called once after the record's last input. It steps the mail staged after
    /// the last step (`before` the next ordinal, which no step takes) as a check would, then
    /// reports any entry still staged as `leftover`. Between entries only (not from a step, a
    /// read or a `flush`). The core stays in replay mode afterwards (`replayMail`).
    package func finishReplay() {
        let core = self.core
        defer { endEntryIfOpen() }
        guard TurnCore<M>.usesMailbox, core.mailReplay != nil else { return }
        if core.inSegment || core.borrows != 0 {
            fatalError("TurnActor: finishReplay inside a segment, a step or a read")
        }
        beginEntry()
        if core.rt.dirty { runSegment() }
        while let head = core.mailReplay?.first { core.diverged(.leftover(head.key)) }
    }

    /// A call's cancellation: an entry with state to change, as a deadline's is. With a
    /// mailbox it takes the mail first and then an ordinal, so a mail posted between the two
    /// replays after the withdrawal. Mailbox first, as every entry: the mail pending when the
    /// cancellation enters steps, and its products run, before the waiter is removed, so a
    /// pending `close` answers the call `.closed`, and a mail that frees the call's hold lets
    /// it step and reply, although its caller cancelled. A cancellation that finds no waiter
    /// (the call was answered or refused first, or never submitted), before or after the take,
    /// is stale: no entry and no ordinal. Only live cores take `.cancelsCall` calls: a mail
    /// replay refuses them (`sendAndWait`), because it can't place a cancellation (plan §3.9).
    @inlinable func callerCancelled(_ id: InputID) {
        let core = self.core
        // The hop owns the flag its `onCancel` set: removed on every exit, the stale ones too.
        defer { if TurnCore<M>.tracksCancelFlags { core.cancelledCallers?.remove(id) } }
        // Declared after the flag's, so the hand-off runs first, as the epilogue does today.
        defer { endEntryIfOpen() }
        // A cancellation of a call already answered or refused (or never submitted) changes no
        // state: no entry, no ordinal, as a stale deadline.
        guard core.waiters[id] != nil else {
            core.onDiagnostic?(.staleCancellation)
            return
        }
        if TurnCore<M>.usesMailbox {
            beginEntry()
            // The take's mail can answer or refuse the call first: then the cancellation is stale.
            guard core.waiters[id] != nil, !barrierAnswerFixed(id) else {
                core.onDiagnostic?(.staleCancellation)
                if core.rt.dirty { runSegment() }
                return
            }
            entryBoundary()
        }
        // A waiting caller's entry leaves with it: its payload goes back to the machine first,
        // and its `CancellationError` is published after that step's outputs (`Settling`).
        if TurnCore<M>.usesBarriers, let entry = core.rt.removeBarrier(id) {
            _ = core.rt.withdraw(caller: id)
            core.counters.cancelledCalls += 1
            // A step, so a new batch's `now` (with a mailbox, `beginEntry` ran above).
            if !TurnCore<M>.usesMailbox { beginEntry() }
            core.rt.settling[id] = Settling(answer: .failure(CancellationError()))
            core.stepWaitEnded(id, entry, .withdrawn)
            runSegment()
            return
        }
        guard let waiter = core.waiters.removeValue(forKey: id) else { return }
        _ = core.rt.withdraw(caller: id)
        core.counters.cancelledCalls += 1
        core.hooks.onResumeForTesting?(id)
        waiter.resume(throwing: CancellationError())
    }

    /// `readControl`: what `sendAndWait(.cancelsCall)` read from `inputPolicy(for:)` before it
    /// submitted; debug builds check that the policy still says the same after the mailbox.
    @inlinable func submit(
        _ input: M.Input, caller: InputID?, readControl: Bool? = nil, entry: TurnEntry = .ordinary
    ) {
        let core = self.core
        assertNoOwedHandOff()
        if core.borrows < 0 || core.inSegment {
            core.queued.push((input, caller, core.scopeEndClock))
            // Made from inside a step (the machine borrowed for writing): not a step entry, so no
            // borrow stop. The batch that follows the step picks it up.
            core.rt.dirty = true
            return
        }
        // A send into a core bound nested under another member can't owe (0a H3).
        defer { endEntryIfOpen(refusing: core.binding?.nested == true) }
        beginEntry(entry)
        #if DEBUG
        if TurnCore<M>.usesMailbox, let readControl {
            let isControl: Bool
            if case .control = core.machine.inputPolicy(for: input) { isControl = true } else { isControl = false }
            assert(isControl == readControl, "TurnCore: inputPolicy's control or normal choice changed with the machine's state")
        }
        #endif
        admit(input, caller: caller)
        if core.rt.dirty { runSegment() }
    }

    /// `arrival`: a deferred input's scope-end clock when it arrived; nil when admitted on arrival.
    @inlinable func admit(_ input: M.Input, caller: InputID?, arrival: UInt64? = nil) {
        let core = self.core
        // A boundary, whatever the outcome: a mail keyed after a parked or refused admission
        // can't replay ahead of it (plan §3.9).
        core.noteDispatch()
        // #1266: the stamp is read here, before the branch, so every path keeps the value from
        // the admission: a parked input carries it to its step.
        let admission = core.machine.admissionStamp(for: input, core.behavior)
        switch core.machine.inputPolicy(for: input) {
        case .control:
            core.step(input, caller: caller, admission: admission)
        case .normal(let hold, let scope, let token):
            if core.rt.closed {
                refuse(caller, .closed)
                return
            }
            if let token, token.isWithdrawn {
                refuse(caller, .withdrawn)
                return
            }
            if let arrival, let scope, let ended = core.scopeEndsWhileDeferred[scope], ended > arrival {
                // Its scope ended or was superseded while it was deferred.
                refuse(caller, .withdrawn)
                return
            }
            if let hold, core.rt.isBlocked(hold) {
                if core.rt.parkedCount >= core.queueLimit {
                    refuse(caller, .queueFull)
                    return
                }
                core.rt.park(Parked(input: input, caller: caller, scope: scope, token: token, admission: admission), behind: hold)
                core.rt.parkEvents += 1
                core.onDiagnostic?(.queued(total: core.rt.parkEvents))
                return
            }
            core.step(input, caller: caller, admission: admission)
        }
    }

    @inlinable func refuse(_ caller: InputID?, _ error: TurnError) {
        let core = self.core
        guard let caller else {
            core.counters.droppedSends += 1
            return
        }
        if let waiter = core.waiters.removeValue(forKey: caller) {
            if let binding = core.binding, binding.defersDelivery {
                binding.delivery.append {
                    core.hooks.onResumeForTesting?(caller)
                    waiter.resume(throwing: error)
                }
            } else {
                core.hooks.onResumeForTesting?(caller)
                waiter.resume(throwing: error)
            }
        }
    }

    /// An effect's result. Never gated by `close`: only by its request being open.
    @inlinable func complete(_ id: RequestID?, _ input: M.Input?, incarnation: Incarnation) {
        let core = self.core
        defer { endEntryIfOpen() }
        guard core.incarnation == incarnation else {
            core.counters.foreignCompletions += 1
            core.onDiagnostic?(.foreignCompletion)
            return
        }
        // The worker has returned: its handle leaves, on every path below (a stale result too).
        if let id { core.workers.removeValue(forKey: id) }
        if TurnCore<M>.usesMailbox {
            // A nil result that changes nothing (a `run` with nothing to mail, a closed request's
            // late nil with no hold to retire) is no entry and takes no ordinal, as a stale
            // deadline. The take's mail can make a live one stale (it closes the request, which
            // had no hold to retire), so it is checked again after the take.
            guard completionIsLive(id, input) else {
                // An untracked effect that returned nothing: no entry and no segment follow, so
                // this is the one place the quiescence waiters are checked outside a segment's
                // end (`TurnWork.effects`). A tracked request's late nil comes through here too,
                // with an id (unless a flow engine retires it, #1213): it is no untracked effect,
                // and lowers nothing.
                if id == nil { untrackedEffectReturned() }
                core.onDiagnostic?(.idleCompletion)
                if id == nil, !core.quiescenceWaiters.isEmpty { settleQuiescence() }
                if id == nil, !core.settleWaiters.isEmpty { core.checkSettleWaiters() }
                return
            }
            beginEntry()
            guard completionIsLive(id, input) else {
                core.onDiagnostic?(.idleCompletion)
                if core.rt.dirty { runSegment() }
                return
            }
            entryBoundary()
        } else {
            beginEntry()
        }
        // An untracked effect stays counted until here: after the entry's mailbox take, whose
        // segment's end checks the waiters, and right before its result steps. A step that runs
        // the next effect raises the count again before the waiters are next checked, at this
        // entry's segment's end; with no result that same end checks them.
        if id == nil { untrackedEffectReturned() }
        if let id {
            if let record = core.rt.open[id] {
                // The hold stays owned through the completion step, so a handover (a new request
                // on the same hold in that step) never leaves the key free in between.
                if let hold = record.hold { core.rt.held[hold, default: 0] += 1 }
                core.rt.closeRequest(id, nil)
                if let input {
                    core.step(input, caller: nil)
                } else if TurnCore<M>.isFlowHost {
                    // A flow's worker that returned no input (#1207): its flow steps the
                    // abandonment, in this segment, so it isn't left waiting for a result. Queued
                    // here, not through `closeRequest`'s reason, since the worker has returned:
                    // nothing late is to be retired.
                    core.rt.abandoned.append((id, .noResult))
                }
                if let hold = record.hold { core.rt.releaseHold(hold) }
                // Taken after the step: while it runs, `wait` sees these replies as staged.
                if let waiting = core.rt.repliesAfter.removeValue(forKey: id) { core.rt.replies.append(contentsOf: waiting) }
                core.rt.dirty = true
            } else {
                // The request closed before its worker returned: the worker has returned.
                core.rt.retire(id)
                // The worker returned, so a flow's retiring request leaves the core's set here.
                let flowRetires = TurnCore<M>.isFlowHost && core.rt.flowRetiring.remove(id) != nil
                if let input {
                    core.stepStale(input)
                } else if flowRetires {
                    // A late nil of a request the flow engine retires (#1213): no late result
                    // will take it, so the engine takes it as an abandonment of a closed request.
                    core.rt.abandoned.append((id, .noResult))
                }
            }
        } else if let input {
            core.step(input, caller: nil)
        }
        runSegment()
    }

    /// The sleeper's hop, one of the core's own jobs (#1076): it takes its charge on the actor
    /// first and, on every `TurnCore.ownJobYieldBudget`-th one, yields here, on the actor, before
    /// `timerWoke` reads anything. A hop that a re-arm superseded during the yield is dropped by
    /// `timerWoke`'s generation check; its charge counts, since the job ran.
    @inlinable func timerWokeJob(_ target: TurnInstant, generation: SleeperGeneration, incarnation: Incarnation) async -> TurnInstant? {
        let core = self.core
        core.ownJobStartsForTesting.timerHops &+= 1
        if takesOwnJobYield(core) { await Task.yield() }
        return timerWoke(target, generation: generation, incarnation: incarnation)
    }

    /// The core's timer woke for `target` (#621 item 2, Notes/plans/2026-11-21-turns-shared-
    /// deadline-timer.md §3.4). It steps the entries due at `target`, each as its own entry and
    /// batch, in (instant, arm order), and returns the instant to sleep until next; nil ends the
    /// sleeper (nothing is armed, or the wake is foreign or superseded). The wake itself changes
    /// no machine state: only a live entry begins an entry.
    ///
    /// Its per-entry work is bounded twice: at most `maxFiresPerWake` live entries step, and at
    /// most `maxStalePopsPerWake` stale entries are popped (a compaction is a separate O(n)
    /// rebuild). The rest is due at once, so the next wake follows without a sleep, and other
    /// work queued on the actor can run before it. A compaction check runs before the due list
    /// is taken and after it is stepped, never while a due entry is outside the heap, so the
    /// stale count never under-counts.
    @inlinable func timerWoke(_ target: TurnInstant, generation: SleeperGeneration, incarnation: Incarnation) -> TurnInstant? {
        let core = self.core
        // The take below opens the first due deadline's entry, which `fireDeadline(taken: true)`
        // continues and ends; a take that no due deadline consumes ends here (0a H1/H2).
        defer { endEntryIfOpen() }
        guard core.incarnation == incarnation else {
            core.counters.foreignCompletions += 1
            core.onDiagnostic?(.foreignCompletion)
            return nil
        }
        // A sleeper that a re-arm, `endAll` or the core's deinit replaced: the current one owns
        // every entry.
        guard core.sleeperGeneration == generation else {
            core.supersededWakesForTesting &+= 1
            core.hooks.onTimerWakeForTesting?(true)
            return nil
        }
        core.timerWakesForTesting &+= 1
        core.hooks.onTimerWakeForTesting?(false)
        core.compactDeadlinesIfStale()
        core.sleeperAwake = true
        // The due list is taken first: an entry a step arms during this wake isn't due in it,
        // even at or before `target`. A due entry already stale is popped here, reported, and
        // left out of the count of live entries.
        //
        // With a mailbox, the first live head's entry takes the mail before the list is taken
        // (#738's rule: the mailbox before the entry's state is read). A replay steps that
        // mail at the first check before the entry's ordinal, which can be the trailing check
        // of the previous segment, before this wake; taking it here too makes the list the
        // same in both. The rest of the list is then read from the heap the mail left: an
        // entry it closed pops as stale, and one it armed at or before `target` joins. The
        // take is that entry's, so it takes no ordinal of its own: the first `fireDeadline`
        // takes none when it is the head the take was made for (`takenFor`). A wake whose heads
        // are all stale takes nothing. When the mail closed the head it was taken for, or armed
        // an earlier one, the list's first entry is another one, which takes its own.
        // Replay limit (#756): the record keys mail by ordinal only and doesn't record the wake,
        // so a wake's grouping isn't fixed by it. This take covers mail that arms one entry at
        // or before `target`; a chained arm, the per-wake caps (64 fires, 256 stale pops) and
        // mail at more than one take can still group differently in replay.
        var due: [DeadlineEntry] = []
        var stalePops = 0
        var taken = false
        var takenFor: UInt64 = 0
        while let head = core.deadlines.first, head.instant <= target.nanoseconds {
            if core.deadlineIsLive(head) {
                if due.count == TurnCore<M>.maxFiresPerWake { break }
                if TurnCore<M>.usesMailbox, !taken {
                    taken = true
                    takenFor = head.order
                    // `endAll` by this mail empties the heap: the loop ends, and so does the wake.
                    beginEntry()
                    continue
                }
                due.append(head)
            } else {
                if stalePops == TurnCore<M>.maxStalePopsPerWake { break }
                stalePops &+= 1
                _ = core.deadlines.popFirst()
                if core.rt.staleDeadlines > 0 { core.rt.staleDeadlines -= 1 }
                core.onDiagnostic?(head.kind == .request ? .staleDeadline : .staleTimer)
                continue
            }
            _ = core.deadlines.popFirst()
        }
        for (index, entry) in due.enumerated() {
            // `endAll` in an earlier entry's step stopped the timer: the rest is dropped.
            if core.sleeperGeneration != generation { break }
            let consumesTake = taken && index == 0 && entry.order == takenFor
            // A deadline that begins its own entry: the take's entry, if no deadline consumed it,
            // ends first (0a H1/H2).
            if !consumesTake { endEntryIfOpen() }
            fireDeadline(entry, generation: generation, taken: consumesTake)
        }
        core.sleeperAwake = false
        if core.sleeperGeneration != generation { return nil }
        core.compactDeadlinesIfStale()
        // Stale heads after `target` are dropped silently, as a compaction drops them, within
        // the same budget. A stale head at or before it (armed and closed during this wake, or
        // past the budget) waits for the next wake, which reports it.
        while stalePops < TurnCore<M>.maxStalePopsPerWake, let head = core.deadlines.first,
              head.instant > target.nanoseconds, !core.deadlineIsLive(head) {
            _ = core.deadlines.popFirst()
            stalePops &+= 1
            if core.rt.staleDeadlines > 0 { core.rt.staleDeadlines -= 1 }
        }
        guard let head = core.deadlines.first else {
            core.sleeper = nil
            core.sleeperTarget = nil
            return nil
        }
        // At or before `target` (a capped wake's rest, or an entry armed during it): the sleep
        // returns at once, and other entries queued on the actor can run before the next wake.
        let next = TurnInstant(nanoseconds: head.instant)
        core.sleeperTarget = next
        return next
    }

    /// One due entry of a wake, live when the wake took it (#621 item 2, plan §3.4; the merge
    /// checklist in the plan's implementation notes). Its ticket is checked at its turn:
    /// - **stale before the take** (an earlier entry of this wake closed its request or gate,
    ///   or replaced or dropped its timer): no entry; it reports `.staleDeadline` or
    ///   `.staleTimer` once and takes no ordinal, as a stale arrival (#738);
    /// - with a mailbox, `beginEntry()` takes the pending mail, which can end everything or
    ///   make the entry stale: on `endAll` (the generation moved; nothing else moves it while
    ///   the wake runs) it ends through the epilogue silently, and **stale after the take** it
    ///   reports once and ends through the epilogue, with no ordinal;
    /// - **live**: `entryBoundary()`, then the record is consumed: the request or the
    ///   follow-up closes with `.deadline`, or the timer leaves the runtime's table and its
    ///   input steps as a control input.
    ///
    /// `taken`: the wake took this entry's mail before it read the due list, and nothing has
    /// stepped since, so the entry is live and goes straight to its boundary.
    @inlinable func fireDeadline(_ entry: DeadlineEntry, generation: SleeperGeneration, taken: Bool) {
        let core = self.core
        defer { endEntryIfOpen() }
        if !taken {
            let stale: TurnDiagnostic = entry.kind == .request ? .staleDeadline : .staleTimer
            guard core.deadlineIsLive(entry) else {
                // Out of the heap already: one decrement for the close that counted it.
                if core.rt.staleDeadlines > 0 { core.rt.staleDeadlines -= 1 }
                core.onDiagnostic?(stale)
                return
            }
            beginEntry()
            if TurnCore<M>.usesMailbox {
                // `endAll` by the take's mail: `stopDeadlines()` zeroed the count and emptied
                // the heap, and an entry it drops reports nothing.
                if core.sleeperGeneration != generation {
                    if core.rt.dirty { runSegment() }
                    return
                }
                guard core.deadlineIsLive(entry) else {
                    if core.rt.staleDeadlines > 0 { core.rt.staleDeadlines -= 1 }
                    core.onDiagnostic?(stale)
                    if core.rt.dirty { runSegment() }
                    return
                }
            }
        }
        if TurnCore<M>.usesMailbox { entryBoundary() }
        switch entry.kind {
        case .timer:
            // Live: `keyTimers` holds only current tickets, so both lookups succeed.
            if let key = core.rt.keyTimers.cancel(TimerTicket(raw: entry.ticket)),
               let armed = core.rt.timers.removeValue(forKey: key) {
                core.step(armed.input, caller: nil)
            }
        case .barrier:
            // Live: only the matching ticket is consumed; a re-wait has a fresh one.
            // Its entry has left the heap already, so the removal counts nothing stale.
            if let caller = core.rt.barrierTimers.owner(ofRaw: entry.ticket), let waiting = core.rt.removeBarrier(caller, fired: true) {
                core.rt.settling[caller] = Settling(answer: nil)
                core.stepWaitEnded(caller, waiting, .timedOut)
            }
        case .request:
            let id = RequestID(raw: entry.ticket)
            if core.rt.open[id] != nil {
                core.rt.closeRequest(id, .deadline)
                #if DEBUG
                core.hooks.onDeadlineClosedForTesting?(id)
                #endif
            } else {
                // A follow-up's gate deadline: the follow-up closes unrun.
                core.rt.closeFollowUp(id, .deadline)
            }
            // The close counted this entry stale, but it has left the heap already.
            if core.rt.staleDeadlines > 0 { core.rt.staleDeadlines -= 1 }
        }
        runSegment()
    }

    // The three arms below push a deadline entry on the core's one timer, after the step that
    // made it was flushed. A sleeper is started when there is none, or re-armed when the entry
    // is due before the instant it sleeps until and no wake is being serviced (that wake
    // returns the next target).

    /// A request's deadline, or a follow-up gate's.
    @inlinable func armDeadline(_ instant: TurnInstant, request id: RequestID) {
        pushDeadline(instant, ticket: id.raw, kind: .request)
    }

    /// A machine timer's fire.
    @inlinable func armDeadline(_ instant: TurnInstant, timer ticket: TimerTicket<M.Key>) {
        pushDeadline(instant, ticket: ticket.raw, kind: .timer)
    }

    /// A barrier wait's timeout.
    @inlinable func armDeadline(_ instant: TurnInstant, timeout ticket: TimerTicket<InputID>) {
        pushDeadline(instant, ticket: ticket.raw, kind: .barrier)
    }

    /// The three arms' body. The heap entry carries its ticket raw beside its kind; the arms
    /// above are where a typed ticket and its kind are paired, so call one of them.
    @inlinable func pushDeadline(_ instant: TurnInstant, ticket: UInt64, kind: DeadlineKind) {
        let core = self.core
        // Not during a wake: its due entries are outside the heap and still counted.
        if !core.sleeperAwake { core.compactDeadlinesIfStale() }
        core.nextArm &+= 1
        core.deadlines.push(DeadlineEntry(instant: instant.nanoseconds, order: core.nextArm, ticket: ticket, kind: kind))
        if core.sleeper == nil {
            startSleeper(until: instant)
        } else if !core.sleeperAwake, let target = core.sleeperTarget, instant < target {
            core.sleeper?.cancel()
            startSleeper(until: instant)
        }
    }

    /// Starts the core's one sleeping task. It touches no core state: it sleeps, hops to
    /// `timerWokeJob` and sleeps until the instant that returns. Its start takes no charge, and
    /// nothing is counted in the task: each hop is one of the core's own jobs, charged on the
    /// actor (#1076). Held weakly between hops, so it
    /// doesn't keep a released actor alive. Woken early (cancelled) or on time, it still hops,
    /// and the actor drops a superseded wake by its generation. Detached at `.medium`: it serves
    /// every later deadline and timer, so it takes neither the priority nor the task-locals of
    /// the step that happened to arm the first one.
    @inlinable func startSleeper(until instant: TurnInstant) {
        let core = self.core
        core.sleeperGeneration.advance()
        core.sleeperTarget = instant
        core.sleeperStartsForTesting &+= 1
        let generation = core.sleeperGeneration
        let incarnation = core.incarnation
        let clock = core.clock
        core.sleeper = Task.detached(priority: .medium) { [weak self] in
            var target = instant
            while true {
                await clock.sleep(until: target)
                guard let actor = self else { return }
                guard let next = await actor.timerWokeJob(target, generation: generation, incarnation: incarnation) else { return }
                target = next
            }
        }
    }

    /// The core's one continuation job, a new batch. A segment schedules it when it leaves
    /// parked inputs past the release cap, or `.afterBatch` follow-ups due, or both; at most one is
    /// pending. It takes the follow-ups due at its start, in arm order, and runs a segment, which
    /// releases parked inputs under a fresh budget and steps those follow-ups, each re-checked.
    /// What its own steps arm, and what the cap leaves parked, goes to the next job.
    @inlinable func continueBatch() {
        let core = self.core
        defer { endEntryIfOpen() }
        core.continuationScheduled = false
        core.hooks.onContinuationJobForTesting?()
        if TurnCore<M>.usesMailbox {
            // The follow-ups due at the job's start, captured before the mailbox's take: an
            // `.afterBatch` follow-up a mail arms becomes due after this, so it steps in the
            // next job, in a new batch as `.afterBatch` promises. They are pushed after the take,
            // so the mail's products-first segment steps before them. The swap moves the
            // buffer out and back, so the capture doesn't allocate.
            var due: [RequestID] = []
            if TurnCore<M>.usesFollowUps { swap(&due, &core.rt.dueFollowUps) }
            beginEntry()
            if TurnCore<M>.usesFollowUps {
                for id in due { core.followUpsToStep.push(id) }
                due.removeAll(keepingCapacity: true)
                due.append(contentsOf: core.rt.dueFollowUps)
                core.rt.dueFollowUps = due
            }
        } else {
            beginEntry()
            if TurnCore<M>.usesFollowUps {
                for id in core.rt.dueFollowUps { core.followUpsToStep.push(id) }
                core.rt.dueFollowUps.removeAll(keepingCapacity: true)
            }
        }
        runSegment()
    }

    /// Schedules `continueBatch`, unless one is already pending.
    @inlinable func scheduleContinuation() {
        let core = self.core
        if core.continuationScheduled { return }
        core.continuationScheduled = true
        if let binding = core.binding, binding.defersDelivery {
            binding.delivery.append { self.launchContinuation() }
        } else { launchContinuation() }
    }

    @inlinable func launchContinuation() {
        #if DEBUG
        core.hooks.onContinuationLaunchForTesting?()
        #endif
        core.counters.continuationJobs += 1
        Task { await self.ownJob(.continuation) }
    }

    /// An untracked effect's worker returned, and the actor is about to process it
    /// (`TurnWork.effects`).
    @inlinable func untrackedEffectReturned() {
        let core = self.core
        core.rt.untrackedEffects -= 1
        assert(core.rt.untrackedEffects >= 0, "TurnCore: an untracked effect returned twice")
    }

    /// Whether a completion changes state: it has a result to step, or its request is still open
    /// or keeps a hold its worker's return releases.
    @inlinable func completionIsLive(_ id: RequestID?, _ input: M.Input?) -> Bool {
        if input != nil { return true }
        guard let id else { return false }
        // A flow host steps a closed request's late nil when its flow engine retires that
        // request (#1213); a host's own request's late nil changes nothing, as on any core.
        return core.rt.open[id] != nil || core.rt.retiring[id] != nil
            || (TurnCore<M>.isFlowHost && core.rt.flowRetiring.contains(id))
    }

    /// Whether a gate's return changes state: it has a result to step, or its follow-up is still
    /// waiting for it.
    @inlinable func gateReturnIsLive(_ id: RequestID, _ input: M.Input?) -> Bool {
        if input != nil { return true }
        guard let name = core.rt.followUpIDs[id] else { return false }
        return core.rt.followUps[name]?.waiting == true
    }

    /// A follow-up's gate returned. The follow-up, if this arm's is still pending, becomes due
    /// now. The gate's own result steps first (a control input, as a `run`'s result), and its
    /// products drain as after any step; the follow-up steps after that, from the driver's loop,
    /// which re-checks that this arm is still pending (the result's step may have consumed it,
    /// ended its key or called `endAll`). A gate whose follow-up was already consumed or closed
    /// reports `.staleFollowUp`; its result still steps, and may arm new work.
    @inlinable func gateReturned(_ id: RequestID, _ input: M.Input?, incarnation: Incarnation) {
        let core = self.core
        defer { endEntryIfOpen() }
        guard core.incarnation == incarnation else {
            core.counters.foreignCompletions += 1
            core.onDiagnostic?(.foreignCompletion)
            return
        }
        // With a mailbox, a nil return whose follow-up was consumed or closed changes nothing:
        // no entry and no ordinal, as a stale deadline, before or after the take.
        if TurnCore<M>.usesMailbox, !gateReturnIsLive(id, input) {
            core.onDiagnostic?(.staleFollowUp)
            return
        }
        beginEntry()
        if TurnCore<M>.usesMailbox {
            guard gateReturnIsLive(id, input) else {
                core.onDiagnostic?(.staleFollowUp)
                if core.rt.dirty { runSegment() }
                return
            }
            entryBoundary()
        }
        if let name = core.rt.followUpIDs[id], core.rt.followUps[name]?.waiting == true {
            core.rt.followUps[name]?.waiting = false
            if core.rt.followUps[name]?.hasDeadline == true {
                core.rt.followUps[name]?.hasDeadline = false
                core.rt.staleDeadlines &+= 1
            }
            core.followUpsToStep.push(id)
        } else {
            core.onDiagnostic?(.staleFollowUp)
        }
        if let input { core.step(input, caller: nil) }
        core.rt.dirty = true
        runSegment()
    }

    // MARK: Quiescence

    /// Pending work of `kinds`, of `key` (every key when nil): follow-ups armed and not yet
    /// stepped, consumed or closed; open requests; armed timers.
    @inlinable public func pendingWork(_ kinds: TurnWork = .followUps, of key: M.Key? = nil) -> Int {
        core.rt.pendingCount(kinds, of: key)
    }

    /// Tests: returns true once at most `atMost` of `kinds` are pending (of `key`, or every key),
    /// at once if that holds already. Checked at the end of each of the actor's synchronous
    /// segments, so a step that retires a follow-up and arms its successor never shows a gap.
    /// `endAll` closes every request, follow-up and timer, so a waiter on those kinds never
    /// outlives an ended core's work. The package's `.effects` kind differs on both points: a
    /// worker that returns nothing on a machine with a mailbox runs no segment, so the waiters
    /// are checked where that return is processed; and `endAll` doesn't cancel an untracked
    /// worker, so a waiter on that kind returns when the worker does. A cancelled waiting task
    /// returns false once its cancellation's hop to the actor is serviced, unless a segment met
    /// the condition first (then true); a call already satisfied when made returns true, even
    /// from a cancelled task. The default counts follow-ups only: a periodic timer is never
    /// quiet.
    @inlinable @discardableResult
    public func waitForQuiescence(_ kinds: TurnWork = .followUps, of key: M.Key? = nil, atMost: Int = 0) async -> Bool {
        let core = self.core
        // `fatalError`, not `precondition`: its message prints in release builds too.
        if atMost < 0 { fatalError("TurnCore: waitForQuiescence's atMost must not be negative") }
        if core.rt.pendingCount(kinds, of: key) <= atMost { return true }
        core.nextQuiescenceWaiter &+= 1
        let id = core.nextQuiescenceWaiter
        // Both closures reach the core through `self`: a closure inherits an actor instance's
        // isolation only when it captures that instance, and one that captured only `core` would
        // check and register off the actor, racing the segment that settles the waiters.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                self.registerQuiescenceWaiter(id, QuiescenceWaiter(kinds: kinds, key: key, atMost: atMost, continuation: continuation))
            }
        } onCancel: {
            Task { await self.quiescenceWaiterCancelled(id) }
        }
    }

    /// Registers `waiter`, or resumes it at once: re-checked here, because a cancellation or a
    /// settle may land between the wait's first check and this entry.
    @inlinable func registerQuiescenceWaiter(_ id: UInt64, _ waiter: QuiescenceWaiter<M>) {
        // The check and the entry must share the segment that settles waiters: off the actor,
        // a settle between them loses the wake.
        self.preconditionIsolated("TurnCore: a quiescence wait registered off its actor")
        let core = self.core
        if Task.isCancelled {
            waiter.continuation.resume(returning: false)
            return
        }
        if core.rt.pendingCount(waiter.kinds, of: waiter.key) <= waiter.atMost {
            waiter.continuation.resume(returning: true)
            return
        }
        core.hooks.onQuiescenceRegistrationForTesting?()
        core.quiescenceWaiters[id] = waiter
    }

    @inlinable func quiescenceWaiterCancelled(_ id: UInt64) {
        core.quiescenceWaiters.removeValue(forKey: id)?.continuation.resume(returning: false)
    }

    /// Wakes the waiters whose condition holds, in the order they started waiting.
    @inlinable func settleQuiescence() {
        let core = self.core
        if core.quiescenceWaiters.isEmpty { return }
        let reached = core.quiescenceWaiters.filter { core.rt.pendingCount($0.value.kinds, of: $0.value.key) <= $0.value.atMost }
        for id in reached.keys.sorted() {
            core.quiescenceWaiters.removeValue(forKey: id)?.continuation.resume(returning: true)
        }
    }

    // MARK: The driver

    /// Not recursive. After every step: outputs are flushed, replies published and effects
    /// launched, before the next step. Then one step at a time: an abandoned request, a queued
    /// send, a released queued input (at most `maxReleasesPerBatch` per batch).
    @inlinable func runSegment(skipReceive: Bool = false) {
        let core = self.core
        if core.inSegment { return }
        #if !DEBUG && !TURNS_UNSPECIALIZED_CHECK_OFF
        // The unspecialized-step detector (`TurnDiagnostics`, #1097): in an optimized build each
        // check folds to a constant, so a specialized copy keeps none of it.
        if _isDebugAssertConfiguration(), !core.unspecializedStepReported, !_isConcrete(Self.self) {
            core.unspecializedStepReported = true
            TurnDiagnostics.noteUnspecializedStep(Self.self)
        }
        #endif
        core.inSegment = true
        defer { core.inSegment = false }
        if _isDebugAssertConfiguration() { core.segmentsEnteredForTesting &+= 1 }
        let receives = !skipReceive && core.binding?.nested != true
        var budget = core.maxReleasesPerBatch
        var released = 0
        // Set once a releasable key is left at the cap: releases stop, due follow-ups still step.
        var capped = false
        while true {
            drainProducts()
            // The mailbox before every step, a capped segment's included; a check that stepped a
            // mail comes round again, so a mail its step posted is checked before the next.
            if TurnCore<M>.usesMailbox, receives, let mailbox = core.mailbox,
               core.mailReplay != nil ? takeStaged() : (!mailbox.isEmpty && takeMail(mailbox)) { continue }
            if !core.rt.abandoned.isEmpty {
                let (id, why) = core.rt.abandoned.removeFirst()
                // The request is already closed. Detach before the decision so
                // another query sees abandonment. Cancel before its products.
                if let worker = core.workers.removeValue(forKey: id) {
                    if let binding = core.binding, binding.defersDelivery {
                        binding.delivery.append { worker.cancel() }
                    } else { worker.cancel() }
                }
                core.stepAbandoned(id, why)
                continue
            }
            if TurnCore<M>.usesBarriers, let ended = core.rt.waitsEnded.pop() {
                core.stepWaitEnded(ended.caller, ended.entry, ended.why)
                continue
            }
            if let next = core.queued.pop() {
                admit(next.0, caller: next.1, arrival: next.2)
                if core.queued.isEmpty, !core.scopeEndsWhileDeferred.isEmpty {
                    core.scopeEndsWhileDeferred.removeAll()
                }
                continue
            }
            if !capped, let key = core.rt.nextReleasable() {
                if budget == 0 {
                    // The rest steps in a later batch, as the actor's own job. Until then the
                    // key counts as blocked: a new input for it queues behind the ones still queued.
                    scheduleContinuation()
                    // Follow-ups aren't parked inputs: the cap doesn't apply to them, so the ones
                    // this segment holds still step before it ends.
                    if !TurnCore<M>.usesFollowUps { break }
                    capped = true
                    continue
                }
                budget -= 1
                if let parked = core.rt.popParked(key) {
                    if let token = parked.token, token.isWithdrawn {
                        // A boundary, as a refused admission is: a mail taken at the next check
                        // can't replay ahead of the refusal (plan §3.9).
                        entryBoundary()
                        refuse(parked.caller, .withdrawn)
                    } else {
                        core.step(parked.input, caller: parked.caller, admission: parked.admission)
                        released += 1
                    }
                }
                continue
            }
            if TurnCore<M>.usesFollowUps, let id = core.followUpsToStep.pop() {
                // Skipped when it was consumed or closed after its job took it.
                if let name = core.rt.followUpIDs[id], core.rt.followUps[name]?.waiting == false,
                   let record = core.rt.removeFollowUp(id) {
                    core.step(record.input, caller: nil)
                }
                continue
            }
            break
        }
        if released > 0 { core.onDiagnostic?(.batchEnded(released: released)) }
        if TurnCore<M>.usesFollowUps, !core.rt.dueFollowUps.isEmpty, !core.continuationScheduled {
            scheduleContinuation()
        }
        // Mail left in the mailbox steps in a new batch, with a fresh budget (a remainder wake).
        // A span that removed mail holds the wake obligation (#1093): a post meanwhile scheduled
        // no wake, so its closing check clears the obligation and wakes for any mail left. A
        // span that removed none keeps the spent-budget test: only a spent budget leaves mail
        // with no wake then, and the test keeps the lock off an entry that spent none. A replay
        // never removes physical mail, so it keeps that test too.
        if TurnCore<M>.usesMailbox, receives || core.tookMailThisSpan { closeReceive() }
        if !core.quiescenceWaiters.isEmpty || !core.settleWaiters.isEmpty {
            if let binding = core.binding, binding.defersDelivery {
                binding.delivery.append { self.finishWaiters() }
            } else { finishWaiters() }
        }
        // A replay's served `now` ends with the segment it stands for.
        if TurnCore<M>.usesMailbox { core.productsNow = nil }
        core.rt.dirty = false
    }

    @inlinable func finishWaiters() {
        if !core.quiescenceWaiters.isEmpty { settleQuiescence() }
        // #1743: while owed commands are staged, the settle check returns at once and waits
        // for their hand-off (`checkSettleWaiters`; `handOffOwed` re-checks): a command may
        // begin host work the check must see. The quiescence check keeps its place: a command
        // can change none of the kinds it counts, since it may not enter a core of its domain
        // (0a C5).
        if !core.settleWaiters.isEmpty { core.checkSettleWaiters() }
    }

    @inlinable func closeReceive() {
        let core = self.core
        guard let mailbox = core.mailbox else { return }
        #if DEBUG
        core.hooks.onBeforeCloseCheckForTesting?()
        #endif
        let mailLeft: Bool
        if core.tookMailThisSpan {
            core.tookMailThisSpan = false
            mailLeft = mailbox.closeCheck()
        } else {
            mailLeft = core.mailBudget == 0 && !mailbox.isEmpty
        }
        #if DEBUG
        assert(!mailbox.checkingForTesting, "TurnActor: mailbox close owed (#1093)")
        #endif
        if mailLeft, !core.mailboxWakeScheduled {
            core.mailboxWakeScheduled = true
            if let binding = core.binding, binding.defersDelivery {
                binding.delivery.append { self.launchRemainder() }
            } else { launchRemainder() }
        }
    }

    @inlinable func launchRemainder() {
        let hold = core.hooks.onRemainderWakeForTesting?()
        Task {
            await hold?()
            await self.ownJob(.remainderWake)
        }
    }

    @inlinable func drainProducts() {
        let core = self.core
        let binding = core.binding
        let deferred = binding?.defersDelivery == true
        // Separate the effects from the decisions (claiming a waiter, ending a
        // barrier, detaching a worker). Only a deferred batch allocates storage.
        var batch: [() -> Void] = []
        let ownsDrain = binding?.ownsDrain == true
        let rootPosition = binding?.rootPosition
        binding?.rootPosition = nil
        while true {
            var progressed = false
            if !core.rt.outputs.isEmpty {
                var outputs: [M.Output] = []
                swap(&outputs, &core.rt.outputs)
                #if DEBUG
                if binding?.nested == true { core.hooks.onNestedOutputForTesting?() }
                #endif
                if deferred { batch.append { [outputs] in self.flush(outputs) } }
                else { flush(outputs) }
                progressed = true
            }
            if !core.rt.replies.isEmpty {
                var replies: [(InputID, Result<M.Reply, any Error>)] = []
                swap(&replies, &core.rt.replies)
                for (caller, result) in replies {
                    if TurnCore<M>.usesBarriers, claimForBarrier(caller, result) { continue }
                    if let waiter = core.waiters.removeValue(forKey: caller) {
                        if deferred {
                            batch.append {
                                core.hooks.onResumeForTesting?(caller)
                                waiter.resume(with: result)
                            }
                        } else {
                            core.hooks.onResumeForTesting?(caller)
                            waiter.resume(with: result)
                        }
                    }
                }
                progressed = true
            }
            if TurnCore<M>.usesBarriers, !core.rt.released.isEmpty {
                // Answers fixed for callers whose hook has stepped: after its outputs, as replies.
                var released: [(InputID, Result<M.Reply, any Error>)] = []
                swap(&released, &core.rt.released)
                for (caller, result) in released {
                    core.rt.releasing.remove(caller)
                    if let waiter = core.waiters.removeValue(forKey: caller) {
                        if deferred {
                            batch.append {
                                core.hooks.onResumeForTesting?(caller)
                                waiter.resume(with: result)
                            }
                        } else {
                            core.hooks.onResumeForTesting?(caller)
                            waiter.resume(with: result)
                        }
                    }
                }
                progressed = true
            }
            if TurnCore<M>.usesBarriers, core.rt.endingWaits {
                // `endAll`'s end of the waits, after the replies that claimed theirs.
                core.rt.endingWaits = false
                for id in core.rt.barrierWaiters.keys.sorted(by: { $0.raw < $1.raw }) {
                    if let entry = core.rt.removeBarrier(id) {
                        core.rt.settling[id] = Settling(answer: nil)
                        core.rt.waitsEnded.push(WaitEnded(caller: id, entry: entry, why: .ended))
                    }
                }
                progressed = true
            }
            if !core.rt.withdrawn.isEmpty {
                var withdrawn: [InputID] = []
                swap(&withdrawn, &core.rt.withdrawn)
                for caller in withdrawn {
                    if let waiter = core.waiters.removeValue(forKey: caller) {
                        if deferred { batch.append { waiter.resume(throwing: TurnError.withdrawn) } }
                        else { waiter.resume(throwing: TurnError.withdrawn) }
                    }
                }
                progressed = true
            }
            if core.rt.closing {
                core.rt.closing = false
                for caller in core.rt.dropAllParked() {
                    if let waiter = core.waiters.removeValue(forKey: caller) {
                        if deferred { batch.append { waiter.resume(throwing: TurnError.closed) } }
                        else { waiter.resume(throwing: TurnError.closed) }
                    }
                }
                progressed = true
            }
            if !core.rt.keyTimers.staged.isEmpty {
                // One replaced or dropped in the step that armed it isn't armed.
                for timer in core.rt.keyTimers.takeStaged() where core.rt.keyTimers.owner(ofRaw: timer.ticket.raw) != nil {
                    if deferred {
                        batch.append {
                            if core.rt.keyTimers.owner(ofRaw: timer.ticket.raw) != nil {
                                self.armDeadline(timer.instant, timer: timer.ticket)
                            }
                        }
                    } else { armDeadline(timer.instant, timer: timer.ticket) }
                }
                progressed = true
            }
            if TurnCore<M>.usesBarriers, !core.rt.barrierTimers.staged.isEmpty {
                // One whose wait ended in the step that armed it isn't armed.
                for timer in core.rt.barrierTimers.takeStaged() {
                    guard let caller = core.rt.barrierTimers.owner(ofRaw: timer.ticket.raw) else { continue }
                    if deferred {
                        batch.append {
                            guard core.rt.barrierTimers.owner(ofRaw: timer.ticket.raw) == caller else { return }
                            core.rt.barrierWaiters[caller]?.armed = true
                            self.armDeadline(timer.instant, timeout: timer.ticket)
                        }
                    } else {
                        core.rt.barrierWaiters[caller]?.armed = true
                        armDeadline(timer.instant, timeout: timer.ticket)
                    }
                }
                progressed = true
            }
            if TurnCore<M>.usesFollowUps, !core.rt.followUpGates.isEmpty {
                var gates: [PendingEffect<M>] = []
                swap(&gates, &core.rt.followUpGates)
                // A gate whose follow-up closed in the step that armed it isn't launched.
                for gate in gates {
                    if deferred {
                        batch.append {
                            if let id = gate.request, core.rt.followUpIDs[id] != nil { self.launchGate(gate) }
                        }
                    } else if let id = gate.request, core.rt.followUpIDs[id] != nil { launchGate(gate) }
                }
                progressed = true
            }
            if !core.rt.effects.isEmpty {
                var effects: [PendingEffect<M>] = []
                swap(&effects, &core.rt.effects)
                for effect in effects {
                    if deferred { batch.append { self.launch(effect) } }
                    else { launch(effect) }
                }
                progressed = true
            }
            if !progressed { break }
        }
        if !batch.isEmpty, let binding {
            binding.delivery.append(at: rootPosition) { [batch] in
                let inside = core.inSegment
                core.inSegment = true
                for publish in batch { publish() }
                core.inSegment = inside
                let reruns = !inside && core.rt.dirty
                if reruns { self.runSegment(skipReceive: true) }
                // 0a O1: the batch's rerun is an entry for the hand-off. Its steps can commit
                // commands outside any entry; they go to `runOwed` here, after the batch's
                // publishes and the rerun, before the rerun's own (deferred) products, once per
                // rerun, `[]` included. A batch that runs inside one of this core's entries leaves
                // them to that entry's end.
                if TurnCore<M>.owes, reruns, !core.entryOpen { self.handOffOwed() }
            }
        }
        if ownsDrain, let binding {
            binding.ownsDrain = true
            binding.finish()
        }
    }

    /// Whether `caller`'s answer is fixed and not yet published (a settling caller with an answer,
    /// or one releasing): it is answered already, so a cancellation of it is stale.
    @inlinable func barrierAnswerFixed(_ caller: InputID) -> Bool {
        guard TurnCore<M>.usesBarriers else { return false }
        let core = self.core
        if !core.rt.settling.isEmpty, core.rt.settling[caller]?.answer != nil { return true }
        return !core.rt.releasing.isEmpty && core.rt.releasing.contains(caller)
    }

    /// A published reply for a caller with barrier state. True: it is held, not resumed.
    /// - The caller still waits: the reply claims it. Its entry and timer leave, its payload
    ///   goes back through `handleWaitEnded(.answered)`, and the reply is its answer, published
    ///   after that step's outputs.
    /// - Its hook is queued (`settling`): the first reply is its answer, held the same way; a
    ///   later one is dropped.
    /// - Its answer is fixed and on its way (`releasing`): dropped.
    @inlinable func claimForBarrier(_ caller: InputID, _ result: Result<M.Reply, any Error>) -> Bool {
        let core = self.core
        if !core.rt.barrierWaiters.isEmpty, let entry = core.rt.removeBarrier(caller) {
            core.rt.settling[caller] = Settling(answer: result)
            core.rt.waitsEnded.push(WaitEnded(caller: caller, entry: entry, why: .answered))
            core.rt.dirty = true
            return true
        }
        if !core.rt.settling.isEmpty, let settling = core.rt.settling[caller] {
            if settling.answer == nil { core.rt.settling[caller]?.answer = result }
            return true
        }
        return !core.rt.releasing.isEmpty && core.rt.releasing.contains(caller)
    }

    /// Charges one of the core's own jobs, at its start on the actor, and says whether it yields
    /// there: one in every `TurnCore.ownJobYieldBudget` charges, across every site, so a chain
    /// that reschedules itself through any mix of them offers the actor's thread back (#1074,
    /// #1076). Called by the job itself, as its first statement, so the charges are counted in
    /// the order the jobs run.
    /// The job passes the core it already read, so a job reads `self.core` (a protocol
    /// requirement, a witness call where unspecialized) once for its charge.
    @inlinable func takesOwnJobYield(_ core: TurnCore<M>) -> Bool {
        core.ownJobsSinceYield &+= 1
        guard core.ownJobsSinceYield >= TurnCore<M>.ownJobYieldBudget else { return false }
        core.ownJobsSinceYield = 0
        core.ownJobYieldsForTesting &+= 1
        return true
    }

    @inlinable func launch(_ pending: PendingEffect<M>) {
        let core = self.core
        let incarnation = core.incarnation
        let effect = pending.effect
        let id = pending.request
        // Held strongly: an effect, once launched, runs and its result is handled (a weak
        // capture would drop an effect whose task hadn't started when the actor was released).
        // The task inherits the actor's isolation, so its first statement, the charge, runs on
        // the actor when the job starts (#1076).
        let worker = Task {
            let core = self.core
            core.ownJobStartsForTesting.workers &+= 1
            if self.takesOwnJobYield(core) { await Task.yield() }
            let input = await self.perform(effect)
            self.complete(id, input, incarnation: incarnation)
        }
        // A tracked request's worker is cancelled when the request is abandoned. One already
        // closed (abandoned in the step that made it, before this launch) is cancelled now.
        if let id {
            if core.rt.open[id] != nil { core.workers[id] = worker } else { worker.cancel() }
        }
        if let id, let instant = pending.deadline, core.rt.open[id] != nil {
            armDeadline(instant, request: id)
        }
    }

    @inlinable func launchGate(_ pending: PendingEffect<M>) {
        let core = self.core
        let incarnation = core.incarnation
        let effect = pending.effect
        guard let id = pending.request else { return }
        #if DEBUG
        core.gateLaunchesForTesting &+= 1
        #endif
        // Held strongly, as an effect's task: a launched gate runs and its return is handled. Its
        // charge is its first statement, on the actor, as a worker's.
        Task {
            let core = self.core
            core.ownJobStartsForTesting.gates &+= 1
            if self.takesOwnJobYield(core) { await Task.yield() }
            let input = await self.perform(effect)
            self.gateReturned(id, input, incarnation: incarnation)
        }
        if let instant = pending.deadline {
            armDeadline(instant, request: id)
        }
    }
}

// MARK: - Conversations' reply credits (#1736)

extension TurnActor where M.Mail: RepliesTo {
    /// Reserves one reply credit on this core's mailbox for the request `token` names (#1736
    /// §5.1, #1767): the issuer's side of a conversation. The issuer's model made `token` in the
    /// step that decided the request (one counter for both kinds of credit), so its record and its
    /// owed command hold it. Who guarantees what: the mailbox refuses a token still
    /// outstanding (the process stops); that a token is never used again after its reply is the
    /// issuer model's promise (one counter, only up). The mailbox can't see that one: a reused
    /// token whose old reply still waits in the mailbox would read as the new request's reply. The replier holds the credit and posts the contract's reply
    /// through it; the reply arrives here as `M.Mail(reply:for: token)`, in post order with other
    /// mail. Nil when the core's
    /// `replyCreditLimit` credits are outstanding: the issuer's decision then refuses before its
    /// commit, and never drops a reply later. While unspent, the credit holds this actor
    /// strongly through its wake, as `reserveMail()`'s does.
    public nonisolated func reserveReply(for token: UInt64) -> ReplyCredit<M.Mail.Reply>? {
        guard let mailbox else { fatalError("TurnActor: reserveReply on an actor whose machine takes no mail") }
        return mailbox.reserveReply(for: token, wake: creditWake)
    }
}
