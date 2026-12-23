// The core's mailbox: mail from any thread, taken before the next step.

import Foundation

/// The mail posted to a core from any thread, in post order, each with the sequence number
/// the mailbox gave it at its post. The core makes it (`TurnCore.mailbox`), and its actor stores the
/// same instance (`TurnActor.mailbox`), so `post` reaches it without the actor's isolation.
///
/// The driver takes the mailbox before every step. A check reads the last sequence number (its
/// watermark) and removes the head one mail at a time while the head is at or below it, so
/// a mail posted during the check waits for the next one, and a step's own
/// `Turn.takeMail()` takes from the same queue, in order.
public final class TurnMailbox<Mail: Sendable>: @unchecked Sendable {
    @usableFromInline let lock = NSLock()
    /// A ring, guarded by `lock`: `capacity + creditLimit + replyCreditLimit` slots, and twice as
    /// many each time a post finds it full. Only guaranteed mail and guaranteed replies can fill it
    /// (every other class is refused at its own limit first), but any class's post can be the one
    /// that finds it full, so every post can grow it. It doesn't shrink. Accepted posts, of every
    /// class, are numbered one after another and removed in order, so the head's
    /// sequence number is `lastSequence - count + 1` and no slot stores one. Each slot keeps
    /// its mail's class, which a removal reads to decrement the right count (#546 D0). A
    /// removal moves its mail out and leaves the slot empty, so the mailbox never holds a mail
    /// it has handed out. Every index is modulo the physical slot count, `slots.count`: the
    /// ordinary quota `capacity` is a count, not the ring's size.
    private var slots: [Slot?]
    private var head = 0
    /// How much mail the mailbox holds, guarded by `lock`: the sum of every class's queued mail.
    /// A plain `Int`, so `isEmpty` and the capacity check touch no generic storage
    /// (unspecialized, each access to it would look up metadata at run time).
    @usableFromInline var count = 0
    /// Ordinary mail in the ring, guarded by `lock`: an ordinary post is refused at `capacity`.
    private var ordinaryQueued = 0
    /// Credits reserved and not yet spent or released, guarded by `lock` (#546 D0).
    private var reservedUnspent = 0
    /// Credited mail in the ring, guarded by `lock`. A credit counts against `creditLimit`
    /// from its reservation until its mail is removed.
    private var creditedQueued = 0
    /// Reply credits (#1736 §5.3), guarded by `lock`: reserved and not yet accepted or posted
    /// (in transit), accepted by the replier's step and not yet posted, and replies in the ring.
    /// A reply credit counts against `replyCreditLimit` from its reservation until its reply is
    /// removed.
    private var replyTransit = 0
    private var replyAccepted = 0
    private var replyQueued = 0
    /// Guaranteed reply credits (`TurnActor.reserveGuaranteedReply(for:)`), guarded by `lock`: apart,
    /// because they don't count against `replyCreditLimit`. An accepted one is counted nowhere:
    /// it has no limit to count against, and the replier's settle covers it.
    private var guaranteedReplyTransit = 0
    private var guaranteedReplyQueued = 0
    /// The most mail the mailbox has held at once, guarded by `lock`.
    private var highest = 0
    /// Reply credits released unspent, whose backstop posted the terminal reply (§5.4 tier 3).
    private var replyBackstops = 0
    /// Reply credits the issuer withdrew with no reply (#1741 MF3).
    private var replyCancels = 0
    /// The tokens of the reply credits outstanding, of either kind, guarded by `lock` (#1767): a
    /// reservation's token must not be one of them. Entered at the reservation, left at the
    /// credit's spend (its reply, the table's teardown, the backstop) or cancel.
    private var outstandingReplyTokens: Set<UInt64> = []
    /// The issuer's settle re-check, set while settle waiters are registered (#1741 MF1): an
    /// accept moves a credit out of the issuer's count from the replier's thread, with no input
    /// that would step the issuer, so it notifies. Guarded by `lock`.
    private var replySettleObserver: (@Sendable () -> Void)?
    private var lastSequence: UInt64 = 0
    /// A span on the actor removed mail and will run its closing check (`closeCheck`) before it
    /// ends, so a post meanwhile needs no wake of its own (#1093). Guarded by `lock` and changed
    /// with `count`: set by `removeHead`, cleared by `closeCheck`.
    private var checking = false
    private var refusals = 0
    #if DEBUG
    /// Tests: how many appends returned true, each an edge wake `post` schedules (#1123
    /// follow-up). Guarded by `lock`; debug builds only.
    private var edgeWakesOwned = 0
    #endif
    /// How much ordinary mail the mailbox holds at once; an ordinary post past it is refused.
    /// Also the budget of mail one entry steps (`TurnCore.init`'s `mailboxCapacity:`).
    public let capacity: Int
    /// How many credits may be outstanding at once (`TurnCore.init`'s `mailCreditLimit:`): a
    /// credit is outstanding from its reservation until its mail is removed, or until it is
    /// released unspent. 0 for a mailbox that takes no credited mail.
    public let creditLimit: Int
    /// How many reply credits may be outstanding at once (#1736 §5.1): a limit of its own, so
    /// conversations can't take the standing credits. 0 for a mailbox that takes no replies.
    public let replyCreditLimit: Int
    /// Whether a reply credit's backstop (released unspent) asserts in DEBUG builds; a test of
    /// the backstop itself turns it off.
    let assertsOnReplyBackstop: Bool

    @usableFromInline package init(capacity: Int, creditLimit: Int = 0, replyCreditLimit: Int = 0, assertsOnReplyBackstop: Bool = true) {
        // `fatalError`, not `precondition`: its message prints in release builds too.
        if capacity < 1 { fatalError("TurnMailbox: capacity must be at least 1") }
        if creditLimit < 0 { fatalError("TurnMailbox: creditLimit must not be negative") }
        if replyCreditLimit < 0 { fatalError("TurnMailbox: replyCreditLimit must not be negative") }
        self.capacity = capacity
        self.creditLimit = creditLimit
        self.replyCreditLimit = replyCreditLimit
        self.assertsOnReplyBackstop = assertsOnReplyBackstop
        slots = Array(repeating: nil, count: capacity + creditLimit + replyCreditLimit)
    }

    /// The class of mail a slot holds, which its removal decrements.
    @usableFromInline enum SlotClass { case ordinary, credited, reply, guaranteed, guaranteedReply }

    /// One ring slot: a mail and its class.
    @usableFromInline struct Slot {
        var mail: Mail
        var mailClass: SlotClass
    }

    /// Appends `mail`, unless the mailbox's ordinary mail is at `capacity`: then it counts a refusal and returns nil.
    /// Otherwise returns whether this post owns a wake: the mailbox was empty and no span on the
    /// actor will check it again (`checking`), both read in the same critical section as the
    /// append. A post that finds a span checking leaves its mail to that span's closing check
    /// (#1093).
    @usableFromInline package func append(_ mail: Mail) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        if ordinaryQueued >= capacity {
            refusals += 1
            return nil
        }
        ordinaryQueued += 1
        return enqueueLocked(mail, as: .ordinary)
    }

    /// Appends guaranteed mail (`TakesGuaranteedMail`): never refused, and not counted against
    /// `capacity`. Returns whether this post owns a wake, by `append`'s rule.
    @usableFromInline package func appendGuaranteed(_ mail: Mail) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enqueueLocked(mail, as: .guaranteed)
    }

    /// Appends under `lock`, held by the caller: the next sequence number, the slot after the
    /// last, and whether this post owns the wake (`append`'s rule).
    private func enqueueLocked(_ mail: Mail, as mailClass: SlotClass) -> Bool {
        if count == slots.count { growLocked() }
        let needsWake = count == 0 && !checking
        lastSequence &+= 1
        slots[(head + count) % slots.count] = Slot(mail: mail, mailClass: mailClass)
        count += 1
        if count > highest { highest = count }
        #if DEBUG
        if needsWake { edgeWakesOwned += 1 }
        #endif
        return needsWake
    }

    /// Doubles the full ring, under `lock`: its mail moves in order, from slot 0. Sequence numbers
    /// come from `lastSequence` and `count`, so none changes, and no mail is copied or released.
    private func growLocked() {
        var grown: [Slot?] = []
        grown.reserveCapacity(slots.count * 2)
        for offset in 0 ..< count { grown.append(slots[(head + offset) % slots.count].take()) }
        grown.append(contentsOf: repeatElement(nil, count: slots.count * 2 - count))
        slots = grown
        head = 0
    }

    // MARK: Credits (#546 D0)

    /// Reserves one slot past the ordinary capacity, or nil when `creditLimit` credits are
    /// outstanding. `wake` runs after the credit's post when that post owns the wake (the
    /// ordinary post's predicate); the credit owns it, and the mailbox never stores it.
    package func reserve(wake: @escaping @Sendable () -> Void) -> MailCredit<Mail>? {
        lock.lock()
        defer { lock.unlock() }
        guard reservedUnspent + creditedQueued < creditLimit else { return nil }
        reservedUnspent += 1
        return MailCredit(mailbox: self, wake: wake)
    }

    /// The credit's spend, under `lock`: its flag set (a second spend traps), the reservation
    /// moved to a queued credited mail, appended with the next sequence number. Never refused:
    /// the reservation holds its slot. The wake predicate is the ordinary post's, read in the
    /// same critical section as the append. Takes the credit's wake either way, so a spent
    /// credit retains nothing, and returns it with whether this post owns the wake. The caller
    /// runs or drops it after the lock is dropped: the wake holds the actor, and its last
    /// reference must not go (running the actor's `deinit`, which may drop a credit of this
    /// mailbox) inside this lock.
    fileprivate func spend(_ mail: Mail, by credit: MailCredit<Mail>) -> (wake: (@Sendable () -> Void)?, owns: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if credit.spentLocked { fatalError("MailCredit: posted twice") }
        credit.spentLocked = true
        let wake = credit.wakeLocked.take()
        reservedUnspent -= 1
        creditedQueued += 1
        return (wake, enqueueLocked(mail, as: .credited))
    }

    /// An unspent credit's release, from its `deinit`, on any thread, under `lock`.
    fileprivate func release(_ credit: MailCredit<Mail>) {
        lock.lock()
        defer { lock.unlock() }
        if !credit.spentLocked { reservedUnspent -= 1 }
    }

    /// Sets or clears the issuer's settle re-check, with the core's host-work transfer observer
    /// (`TurnCore.observeSettleTransfers`). Every path that lowers `outstandingReplies` off the
    /// issuer's steps calls it after the lock: a reply credit's accept (#1741 MF1) and its
    /// withdraw while in transit (#1741 r2). A reply's take lowers it in the issuer's own step.
    package func observeReplySettleChanges(_ notify: (@Sendable () -> Void)?) {
        lock.lock()
        let replaced = replySettleObserver
        replySettleObserver = notify
        lock.unlock()
        // The replaced closure's captures are released here, after the lock.
        withExtendedLifetime(replaced) {}
    }

    /// Tests: the three counts.
    package var creditCountsForTesting: (ordinaryQueued: Int, reservedUnspent: Int, creditedQueued: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (ordinaryQueued, reservedUnspent, creditedQueued)
    }

    /// Takes the slot at `head` under `lock`: its class's count goes down.
    private func takeHeadLocked() -> Mail? {
        let slot = slots[head].take()
        head = (head + 1) % slots.count
        count -= 1
        if let slot {
            switch slot.mailClass {
            case .ordinary: ordinaryQueued -= 1
            case .credited: creditedQueued -= 1
            case .reply: replyQueued -= 1
            case .guaranteed: break
            case .guaranteedReply: guaranteedReplyQueued -= 1
            }
        }
        return slot?.mail
    }

    // MARK: Reply credits (#1736 §5)

    /// The reply credits the issuer's settle counts as outstanding (§5.3): those in transit,
    /// and the replies posted and not yet taken. An accepted credit is the replier's to settle.
    package var outstandingReplies: Int {
        lock.lock()
        defer { lock.unlock() }
        return replyTransit + replyQueued + guaranteedReplyTransit + guaranteedReplyQueued
    }

    /// How many reply credits' tokens are outstanding (#1767): reserved, and not yet spent or
    /// cancelled. Zero once every credit has ended, so the set doesn't grow over a land's life.
    package var outstandingReplyTokenCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return outstandingReplyTokens.count
    }

    /// How many reply credits the issuer withdrew with no reply (#1741 MF3).
    package var replyCancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return replyCancels
    }

    /// How many reply credits were released unspent and posted their backstop (§5.4 tier 3): a
    /// diagnostic, as `refusedCount` is; above 0, a replier's tiers 1 and 2 missed a path.
    package var replyBackstopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return replyBackstops
    }

    /// True when the mailbox holds no mail.
    @inlinable package var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return count == 0
    }

    /// The sequence number of the last mail posted: a check's watermark.
    @usableFromInline package var watermark: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return lastSequence
    }

    /// Removes and returns the head, if its sequence number is at or below `watermark`. The
    /// mail is moved out of its slot, so it is released by the caller, after the lock is
    /// dropped: a mail whose `deinit` posts to this mailbox can't deadlock on it. A removal
    /// hands the wake obligation to the removing span (`checking`), which closes it.
    @usableFromInline package func removeHead(atOrBelow watermark: UInt64) -> Mail? {
        lock.lock()
        defer { lock.unlock() }
        // Modular: the head's sequence number is at or below the watermark across a rollover.
        guard count > 0, Int64(bitPattern: watermark &- (lastSequence &- UInt64(count) &+ 1)) >= 0 else { return nil }
        let mail = takeHeadLocked()
        checking = true
        return mail
    }

    /// The closing check of a span that removed mail (#1093), in one critical section: it clears
    /// `checking` and returns whether mail is left, which a post that saw `checking` scheduled
    /// no wake for. The span then wakes for it. One section matters in one direction only: a
    /// count read before the clear could miss a post made between the two, and lose its wake; a
    /// clear before the read only lets a post between them wake as well (a redundant wake).
    @usableFromInline package func closeCheck() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        checking = false
        return count > 0
    }

    /// Tests and the debug tripwire: whether a span holds the wake obligation now.
    @usableFromInline package var checkingForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return checking
    }

    /// Removes and returns every mail the mailbox holds, from the head; released by the caller,
    /// after the lock is dropped.
    @usableFromInline package func removeAll() -> [Mail] {
        lock.lock()
        defer { lock.unlock() }
        if count == 0 { return [] }
        var taken: [Mail] = []
        taken.reserveCapacity(count)
        while count > 0 {
            if let mail = takeHeadLocked() { taken.append(mail) }
        }
        return taken
    }

    /// The most mail the mailbox has held at once since it was made: a diagnostic. Past
    /// `capacity + creditLimit + replyCreditLimit`, guaranteed mail has grown the ring.
    package var highestQueued: Int {
        lock.lock()
        defer { lock.unlock() }
        return highest
    }

    /// How many posts the mailbox has refused since it was made.
    @usableFromInline package var refusedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return refusals
    }

    #if DEBUG
    /// Tests: the edge wakes posts have scheduled, counted where `append` hands one out rather
    /// than when its job starts, so a test can pin an exact count (#1123 follow-up). Debug builds
    /// only.
    package var edgeWakesOwnedForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return edgeWakesOwned
    }
    #endif

    /// The slots the mailbox's storage holds, stepped or not: `capacity + creditLimit +
    /// replyCreditLimit`, until guaranteed mail grows it.
    package var slotCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return slots.count
    }

    /// Tests: how many queued mails meet `predicate`, read under the lock (#546 cut 1, 1c-3: an
    /// issuer's test hold asks whether a reply waits for its next entry).
    package func queuedCountForTesting(_ predicate: (Mail) -> Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var found = 0
        for offset in 0 ..< count where slots[(head + offset) % slots.count].map({ predicate($0.mail) }) == true { found += 1 }
        return found
    }

    /// The mail the storage still holds: never more than `count`.
    package var heldMailForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return slots.reduce(0) { $0 + ($1 == nil ? 0 : 1) }
    }
}

/// A reservation of one mail slot in a core's mailbox past its ordinary capacity (#546 D0),
/// from `TurnActor.reserveMail()`. Its `post(_:)` stores the mail in that slot, on the mailbox it
/// was reserved from (it holds that mailbox, and no API takes a credit and another mailbox), so
/// the post is never refused. Spent exactly once: a second `post` traps; a credit released
/// without a post (its last reference gone) gives its slot back, from any thread.
///
/// While unspent, the credit holds its actor strongly, through the wake it owns (the edge
/// task's shape, as an ordinary `post`'s), so the mail it promises always has a core to step
/// it: a credit exists so that post can't be lost. The mailbox never stores that closure. A
/// post hands the reference to the edge task and drops it; an unspent drop releases the slot
/// and the reference; a spent or dropped credit retains nothing but its mailbox and its flag.
/// An actor that stores its own unspent credit is a cycle its adopter breaks in teardown.
public final class MailCredit<Mail: Sendable>: @unchecked Sendable {
    private let mailbox: TurnMailbox<Mail>
    /// The edge wake, guarded by the mailbox's lock; taken at the spend.
    fileprivate var wakeLocked: (@Sendable () -> Void)?
    /// Whether the credit was spent, guarded by the mailbox's lock.
    fileprivate var spentLocked = false

    fileprivate init(mailbox: TurnMailbox<Mail>, wake: @escaping @Sendable () -> Void) {
        self.mailbox = mailbox
        self.wakeLocked = wake
    }

    /// Posts `mail` into the slot this credit reserved: never refused. A second call is a
    /// precondition failure. The core takes it as it takes any mail, in post order: an entry's
    /// mail step, or an in-step take with no `handleMail`; during a mail replay it stays queued,
    /// charged against the limit, and isn't stepped. The wake, when this post owns it, runs (and
    /// is dropped otherwise) after the mailbox's lock is dropped.
    public func post(_ mail: Mail) {
        let spent = mailbox.spend(mail, by: self)
        if spent.owns { spent.wake?() }
    }

    /// Released after the last reference: happens-after any spend through it, so the flag it
    /// reads under the lock is final.
    deinit { mailbox.release(self) }
}

// MARK: - Recording and replay

/// Where the core handed out a mail, named by the steps it dispatches, so a replay
/// puts each mail back at the same place. `step` is a dispatched step's ordinal, counted from
/// the core's start over every non-mail step.
/// - `before(step: n, index: i)`: the i-th mail a check stepped before step n's dispatch.
/// - `inside(step: n, take: t)`: what take t of step n's `Turn.takeMail()` returned.
///
/// Keys sort by step, then `before` ahead of `inside`, then index or take: the order a replay
/// consumes them in.
@usableFromInline
package enum MailRecordKey: Hashable, Comparable, Sendable, CustomStringConvertible {
    case before(step: UInt64, index: Int)
    case inside(step: UInt64, take: Int)

    @inlinable @usableFromInline package var step: UInt64 {
        switch self {
        case .before(let step, _), .inside(let step, _): return step
        }
    }

    @inlinable var order: (UInt64, Int, Int) {
        switch self {
        case .before(let step, let index): return (step, 0, index)
        case .inside(let step, let take): return (step, 1, take)
        }
    }

    @inlinable @usableFromInline package static func < (lhs: MailRecordKey, rhs: MailRecordKey) -> Bool {
        lhs.order < rhs.order
    }

    @usableFromInline package var description: String {
        switch self {
        case .before(let step, let index): return "before(\(step), \(index))"
        case .inside(let step, let take): return "inside(\(step), \(take))"
        }
    }
}

/// One recorded hand-out: the mail at `key` and, for a `before` key, the `now` of the check
/// that stepped it, which a replay serves inside that mail's step.
@usableFromInline
package struct MailRecordEntry<Mail: Sendable>: Sendable {
    @usableFromInline package var key: MailRecordKey
    @usableFromInline package var mail: [Mail]
    @usableFromInline package var now: TurnInstant?

    @usableFromInline package init(key: MailRecordKey, mail: [Mail], now: TurnInstant?) {
        self.key = key
        self.mail = mail
        self.now = now
    }
}

/// A replay that doesn't match its record.
@usableFromInline
package enum TurnReplayDivergence: Error, Equatable, Sendable {
    case nestedEntry
    /// Step n dispatched while an entry for an earlier place was still staged: a step took
    /// fewer times than recorded, or a check stepped less mail.
    case unconsumed(MailRecordKey)
    /// An entry still staged after `finishReplay()`.
    case leftover(MailRecordKey)
}

/// A replay's staged hand-outs, consumed in key order.
@usableFromInline
struct MailReplayStage<Mail: Sendable> {
    @usableFromInline var entries: [MailRecordEntry<Mail>]
    @usableFromInline var head = 0

    @inlinable init(_ entries: [MailRecordEntry<Mail>]) {
        self.entries = entries.sorted { $0.key < $1.key }
    }

    @inlinable var first: MailRecordEntry<Mail>? { head < entries.count ? entries[head] : nil }

    @inlinable mutating func removeFirst() { head += 1 }
}

// MARK: - Reply credits (#1736 §5): the issuer's side

extension TurnMailbox where Mail: RepliesTo {
    /// Reserves one reply slot past the ordinary capacity and the standing credits, for the
    /// request `token` names, or nil when `replyCreditLimit` reply credits are outstanding (no token
    /// is used then). `wake` is the post's, as `reserve`'s. `token` must not be outstanding on
    /// this mailbox (`useReplyTokenLocked`).
    package func reserveReply(for token: UInt64, wake: @escaping @Sendable () -> Void) -> ReplyCredit<Mail.Reply>? {
        lock.lock()
        defer { lock.unlock() }
        guard replyTransit + replyAccepted + replyQueued < replyCreditLimit else { return nil }
        useReplyTokenLocked(token)
        replyTransit += 1
        return MailboxReplyCredit(mailbox: self, token: token, wake: wake)
    }

    /// Reserves a reply outside `replyCreditLimit`, so never nil (`TurnActor.reserveGuaranteedReply(for:)`).
    package func reserveGuaranteedReply(for token: UInt64, wake: @escaping @Sendable () -> Void) -> ReplyCredit<Mail.Reply> {
        lock.lock()
        defer { lock.unlock() }
        useReplyTokenLocked(token)
        guaranteedReplyTransit += 1
        return MailboxReplyCredit(mailbox: self, token: token, guaranteed: true, wake: wake)
    }

    /// A reservation's token, under `lock` (#1767): the issuer's model makes it, and no credit
    /// outstanding on this mailbox, of either kind, may have it, so a reply names one request
    /// only. One that does stops the process: two requests would share replies. The check is by
    /// membership, not order: the core runs owed commands in commit order, but a host's command
    /// may reserve later than the next step's (a task it starts), so tokens needn't arrive in order.
    private func useReplyTokenLocked(_ token: UInt64) {
        let (fresh, _) = outstandingReplyTokens.insert(token)
        precondition(fresh, "TurnMailbox: reply token \(token) is already outstanding (#1767)")
    }

    /// A credit left transit or its acceptance, under `lock`: its own class's count goes down.
    private func leaveStateLocked(_ credit: MailboxReplyCredit<Mail>) {
        switch (credit.guaranteed, credit.acceptedLocked) {
        case (false, false): replyTransit -= 1
        case (false, true): replyAccepted -= 1
        case (true, false): guaranteedReplyTransit -= 1
        case (true, true): break
        }
    }

    /// The replier's step took the request (§5.3): in transit → accepted, once.
    func acceptReply(_ credit: MailboxReplyCredit<Mail>) {
        lock.lock()
        guard !credit.spentLocked, !credit.acceptedLocked else {
            lock.unlock()
            return
        }
        leaveStateLocked(credit)
        credit.acceptedLocked = true
        if !credit.guaranteed { replyAccepted += 1 }
        let observer = replySettleObserver
        lock.unlock()
        // After the lock: the observer hops to the issuer's actor to re-check its settle waiters.
        observer?()
    }

    /// A reply credit's spend, under `lock`: as `spend`'s, moving the credit from transit or
    /// accepted to a queued reply. Never refused: the reservation holds its slot.
    func spendReply(_ mail: Mail, by credit: MailboxReplyCredit<Mail>) -> (wake: (@Sendable () -> Void)?, owns: Bool) {
        lock.lock()
        defer { lock.unlock() }
        // Withdrawn by the issuer (#1741 MF3): the post is dropped, not a double post.
        if credit.cancelledLocked { return (nil, false) }
        if credit.spentLocked { fatalError("ReplyCredit: posted twice") }
        return spendReplyLocked(mail, by: credit)
    }

    /// The issuer's withdraw (#1741 MF3): an unspent credit gives its slot back with no post,
    /// counted in `replyCancels`; after a post, nothing. A credit in transit leaves the issuer's
    /// settle count, so the settle observer re-checks its waiters after the lock, as an accept's
    /// does (#1741 r2): a withdraw outside a step has no mail or step after it. Returns the wake
    /// for the caller to drop after the lock (it holds the issuer's actor).
    func cancelReply(_ credit: MailboxReplyCredit<Mail>) -> (@Sendable () -> Void)? {
        lock.lock()
        guard !credit.spentLocked else {
            lock.unlock()
            return nil
        }
        credit.spentLocked = true
        credit.cancelledLocked = true
        let leftTheCount = !credit.acceptedLocked
        leaveStateLocked(credit)
        outstandingReplyTokens.remove(credit.token)
        replyCancels += 1
        let wake = credit.wakeLocked.take()
        let observer = leftTheCount ? replySettleObserver : nil
        lock.unlock()
        // After the lock: the observer hops to the issuer's actor to re-check its settle waiters.
        observer?()
        return wake
    }

    /// A reply credit's release, from its `deinit`: unspent, it posts the terminal reply
    /// (§5.4 tier 3) and counts a backstop; a DEBUG build asserts, since tiers 1 and 2 answer
    /// every path first. The caller runs the returned wake after the lock is dropped.
    func releaseReply(_ credit: MailboxReplyCredit<Mail>) -> (wake: (@Sendable () -> Void)?, owns: Bool) {
        lock.lock()
        let spentAlready = credit.spentLocked
        lock.unlock()
        if spentAlready { return (nil, false) }
        // The issuer's mail is built outside the lock (#1741 S4): `init(reply:for:)` is the adopter's
        // code. The credit is in its `deinit`, its last reference: no post can spend it meanwhile.
        let mail = Mail(reply: Mail.Reply.replierEnded(.released), for: credit.token)
        lock.lock()
        replyBackstops += 1
        let spent = spendReplyLocked(mail, by: credit)
        let asserts = assertsOnReplyBackstop
        lock.unlock()
        #if DEBUG
        if asserts { assertionFailure("ReplyCredit: released unspent; its replier's tiers 1 and 2 owed the reply (#1736 §5.4)") }
        #else
        _ = asserts
        #endif
        return spent
    }

    private func spendReplyLocked(_ mail: Mail, by credit: MailboxReplyCredit<Mail>) -> (wake: (@Sendable () -> Void)?, owns: Bool) {
        credit.spentLocked = true
        let wake = credit.wakeLocked.take()
        leaveStateLocked(credit)
        outstandingReplyTokens.remove(credit.token)
        if credit.guaranteed { guaranteedReplyQueued += 1 } else { replyQueued += 1 }
        return (wake, enqueueLocked(mail, as: credit.guaranteed ? .guaranteedReply : .reply))
    }
}
