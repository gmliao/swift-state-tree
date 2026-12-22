import Foundation

// Conversations' reply credits (#1736 §5.1, §5.3, §5.4; plan
// `Notes/plans/2026-12-21-adapter-keeper-conversations.md`): a conversation's issuer reserves a
// credit on its own mailbox, typed by the contract's reply. The replier holds it and posts the
// reply through it; the issuer's mail wraps the reply with the request's token
// (`RepliesTo.init(reply:for:)`), converted at the post. No closure converts or posts, and
// nothing erases the reply type. The token is the issuer's (#1767): its model makes it in the
// step that decides the request, its host reserves the credit for it, the mailbox refuses a token
// outstanding, and every reply through the credit names it, the ones the core makes included (the
// replier table's teardown, a registration after it, the backstop).

/// Why a replier ended a conversation without deciding: the reply a credit's backstop posts.
/// Plain data (#1741 MF4): an adopter's `@PlainData` reply carries it in an owed command.
@PlainData
public enum ConversationEnd: Sendable, Equatable {
    /// The replier's flow was drained (tier 1).
    case drained
    /// The replier's flow failed: a refusal, a worker's failure, `onFailure` (tier 1).
    case failed
    /// The replier's flow was ended otherwise: superseded, cancelled, `flowEnd(where:)`, a
    /// framework exit (tier 1).
    case ended
    /// The replier host's teardown answered for the credit (§5.4 tier 2).
    case teardown
    /// The credit was released unspent (§5.4 tier 3, the backstop): a bug in tiers 1 or 2.
    case released
}

/// A conversation's reply type: the contract both machines see, declared where both import it.
/// One reply type per directed machine pair (§5.1): the issuer's mail wraps one.
public protocol ConversationReply: Sendable {
    /// The reply owed when the replier ends without deciding.
    static func replierEnded(_ end: ConversationEnd) -> Self
}

/// A mail type that wraps a conversation's replies: the issuer's side of the contract.
public protocol RepliesTo: Sendable {
    associatedtype Reply: ConversationReply
    /// The mail a reply becomes in the issuer's mailbox: `reply`, answering the request whose
    /// credit has `token` (`ReplyCredit.token`). The one conversion for every reply, so an issuer
    /// with several requests outstanding tells them apart, whoever made the reply (#1767).
    init(reply: Reply, for token: UInt64)
}

/// One reply, owed to the issuer that reserved it (`TurnActor.reserveReply(for:)`). The replier
/// holds it, marks it accepted in the step that takes the request, and posts the reply once.
/// The post is never refused: the credit holds a slot in the issuer's mailbox, past its
/// ordinary capacity and apart from its standing credits. A second post traps. A credit
/// released unspent posts `Reply.replierEnded(.released)` (the backstop, §5.4 tier 3), which
/// a DEBUG build also asserts against: tiers 1 and 2 answer every path before it.
///
/// For the issuer's settle (§5.3) the credit is busy in transit, exempt once accepted (the
/// replier's own settle covers the request then), and busy again from its post until the
/// issuer takes the reply.
public class ReplyCredit<Reply: ConversationReply>: @unchecked Sendable {
    /// The request's token (#1767): made by the issuer's model in the step that decided the
    /// request, reserved for (`TurnActor.reserveReply(for:)`), and not outstanding on its mailbox at the
    /// reservation. The issuer puts it in its request; the replier's table
    /// keys the credit by it; every reply through the credit names it. The replier can't change
    /// it: `post` takes no token.
    public let token: UInt64

    init(token: UInt64) { self.token = token }

    /// The replier's step took the request: the issuer's settle stops counting the credit
    /// until its reply is posted. Idempotent; no effect after the post.
    public func accept() { fatalError("ReplyCredit: abstract") }

    /// Posts `reply` into the issuer's mailbox, as the issuer Mail's `init(reply:for: token)`. A second
    /// call is a precondition failure. After `cancel()` it posts nothing.
    public func post(_ reply: Reply) { fatalError("ReplyCredit: abstract") }

    /// The issuer withdraws the credit with no reply (#1741 MF3): its decision didn't commit
    /// (a failed final check), or its request's post was refused. The slot goes back, nothing is
    /// posted, no backstop runs, and it is counted apart (`replyCancelCount`). A no-op after a
    /// post; a later post posts nothing.
    public func cancel() { fatalError("ReplyCredit: abstract") }
}

/// The credit on a concrete issuer mailbox: the conversion's type is fixed here, at the
/// reservation, so the replier needs only the reply type.
final class MailboxReplyCredit<Mail: RepliesTo>: ReplyCredit<Mail.Reply>, @unchecked Sendable {
    let mailbox: TurnMailbox<Mail>
    /// Reserved outside `replyCreditLimit` (`reserveGuaranteedReply(for:)`): it counts apart.
    let guaranteed: Bool
    /// Guarded by the mailbox's lock: the edge wake, taken at the spend.
    var wakeLocked: (@Sendable () -> Void)?
    /// Guarded by the mailbox's lock.
    var spentLocked = false
    /// Guarded by the mailbox's lock: accepted by the replier's step.
    var acceptedLocked = false

    init(mailbox: TurnMailbox<Mail>, token: UInt64, guaranteed: Bool = false, wake: @escaping @Sendable () -> Void) {
        self.mailbox = mailbox
        self.guaranteed = guaranteed
        self.wakeLocked = wake
        super.init(token: token)
    }

    override func accept() { mailbox.acceptReply(self) }

    /// Guarded by the mailbox's lock: withdrawn by the issuer.
    var cancelledLocked = false

    override func cancel() {
        // The wake holds the issuer's actor: dropped here, after the mailbox's lock.
        _ = mailbox.cancelReply(self)
    }

    override func post(_ reply: Mail.Reply) {
        let spent = mailbox.spendReply(Mail(reply: reply, for: token), by: self)
        if spent.owns { spent.wake?() }
    }

    deinit {
        let backstop = mailbox.releaseReply(self)
        if backstop.owns { backstop.wake?() }
    }
}

/// The replier host's credits, by the request's plain token (#1736 §5.2): the model and the
/// record hold only the token. The key is the credit's own `token` (#1767), so the table's key
/// and the token every reply names are one number. A table takes the credits of one issuer: its
/// tokens are unique on that issuer's mailbox. A credit's wake holds the issuer strongly (as `reserveMail()`'s
/// does), so two hosts holding each other's tables form a cycle that only a reply or the teardown
/// breaks: a host's teardown must run on its own, never from a `deinit`. The issuer's host
/// registers a credit here, by a synchronous call,
/// **before** it posts the request, so a request the replier takes never lacks its credit. The
/// replier's step accepts it; the owed reply posts through it and removes it; the replier host's
/// teardown answers every credit left (§5.4 tier 2) and refuses later registrations the same
/// way. A reply for a token the table doesn't hold posts nothing, and is counted by why: a
/// replier with no issuer (a reevaluation keeper's table, `issuerless`) is expected to; after
/// the teardown, the teardown already answered it; on a live table before its teardown, it is
/// a bug (a second reply, or a request whose credit was never registered), and a test asserts
/// that count stays 0.
public final class ReplyCreditTable<Reply: ConversationReply>: @unchecked Sendable {
    /// What a reply that found no credit was (`counts`).
    public struct Counts: Sendable, Equatable {
        public var held = 0
        /// A live table's reply with no credit before its teardown: a bug. Either the replier
        /// replied twice, or its issuer withdrew the credit after the replier had taken the
        /// request, which is the issuer's misuse (`withdraw`).
        public var withoutCredit = 0
        /// An issuerless table's replies: expected.
        public var issuerless = 0
        /// Replies after the teardown answered their credits: expected.
        public var afterTeardown = 0

        public init(held: Int = 0, withoutCredit: Int = 0, issuerless: Int = 0, afterTeardown: Int = 0) {
            self.held = held
            self.withoutCredit = withoutCredit
            self.issuerless = issuerless
            self.afterTeardown = afterTeardown
        }
    }

    private let lock = NSLock()
    private var credits: [UInt64: ReplyCredit<Reply>] = [:]
    private var tornDown = false
    private let issuerless: Bool
    private var tally = Counts()

    /// `issuerless`: the replier has no issuer (a reevaluation keeper), so no credit is ever
    /// registered and its replies post nothing by design.
    public init(issuerless: Bool = false) { self.issuerless = issuerless }

    /// The issuer's host, before it posts the request, which carries `credit.token`: the table
    /// keys the credit by it (#1767). A token already registered is a precondition failure. After
    /// the teardown the credit is answered at once, as tier 2.
    public func register(_ credit: ReplyCredit<Reply>) {
        let token = credit.token
        lock.lock()
        if tornDown {
            lock.unlock()
            credit.post(.replierEnded(.teardown))
            return
        }
        if credits[token] != nil {
            lock.unlock()
            fatalError("ReplyCreditTable: token \(token) registered twice")
        }
        credits[token] = credit
        lock.unlock()
    }

    /// The issuer withdraws `token`'s credit (#1741 MF3): its decision didn't commit, or its
    /// request's post was refused after `register`. The credit is cancelled (no reply) and
    /// removed. Only for a request that was never delivered. Withdrawing after the replier took
    /// the request is the issuer's misuse: the replier's reply then finds no credit and counts as
    /// `withoutCredit`, a bug. A cancel after delivery is its own mail to the replier (the plan's
    /// `.joinCancelled`), not a withdraw.
    ///
    /// False when the table doesn't hold the token. The issuer can't tell why. If the replier's
    /// teardown ran first, it has taken the credit, and its `.replierEnded(.teardown)` is on its
    /// way (posted, or about to be), so the issuer gets a reply for a request it withdrew, and
    /// drops it by its ticket. A withdraw that returns false never frees the token for another
    /// request: the issuer's model still never uses it again (#1767).
    @discardableResult public func withdraw(_ token: UInt64) -> Bool {
        let credit = lock.withLock { credits.removeValue(forKey: token) }
        guard let credit else { return false }
        credit.cancel()
        return true
    }

    /// The replier's step took the request: the issuer's settle stops counting it (§5.3).
    public func accept(_ token: UInt64) {
        let credit = lock.withLock { credits[token] }
        credit?.accept()
    }

    /// The owed reply, run by the replier's host after its step's final check: posts through
    /// the token's credit and removes it. False, and counted, when the table doesn't hold it.
    @discardableResult public func reply(_ token: UInt64, _ reply: Reply) -> Bool {
        let credit: ReplyCredit<Reply>? = lock.withLock {
            guard let credit = credits.removeValue(forKey: token) else {
                if issuerless { tally.issuerless += 1 }
                else if tornDown { tally.afterTeardown += 1 }
                else { tally.withoutCredit += 1 }
                return nil
            }
            return credit
        }
        guard let credit else { return false }
        credit.post(reply)
        return true
    }

    /// The replier host's teardown (§5.4 tier 2): every credit left gets
    /// `Reply.replierEnded(.teardown)`, and later registrations are answered the same way.
    public func teardown() { teardown(keeping: []) }

    /// `teardown()`, except for the tokens in `keeping`: the replier still answers those, after
    /// its core's end (a request it applied, whose record is in flight).
    package func teardown(keeping: Set<UInt64>) {
        let left: [ReplyCredit<Reply>] = lock.withLock {
            tornDown = true
            let left = credits.filter { !keeping.contains($0.key) }.sorted { $0.key < $1.key }
            for (token, _) in left { credits[token] = nil }
            return left.map(\.value)
        }
        for credit in left { credit.post(.replierEnded(.teardown)) }
    }

    /// The credits held, and the replies that found no credit, by why: diagnostics, and a test's
    /// check that a live table's `withoutCredit` stays 0.
    public var counts: Counts {
        lock.withLock {
            var counts = tally
            counts.held = credits.count
            return counts
        }
    }
}
