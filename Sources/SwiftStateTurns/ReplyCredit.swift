import Foundation

// Conversations' reply credits (#1736 §5.1, §5.3, §5.4; plan
// `Notes/plans/2026-12-21-adapter-keeper-conversations.md`): a conversation's issuer reserves a
// credit on its own mailbox, typed by the contract's reply. The replier holds it and posts the
// reply through it; the issuer's mail wraps the reply (`RepliesTo.init(reply:)`), converted at
// the post. No closure converts or posts, and nothing erases the reply type.

/// Why a replier ended a conversation without deciding: the reply a credit's backstop posts.
public enum ConversationEnd: Sendable, Equatable {
    /// The replier's flow finished without replying (§5.4 tier 1, the engine's exit).
    case unanswered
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
    /// The mail a reply becomes in the issuer's mailbox.
    init(reply: Reply)
}

/// One reply, owed to the issuer that reserved it (`TurnActor.reserveReply()`). The replier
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
    init() {}

    /// The replier's step took the request: the issuer's settle stops counting the credit
    /// until its reply is posted. Idempotent; no effect after the post.
    public func accept() { fatalError("ReplyCredit: abstract") }

    /// Posts `reply` into the issuer's mailbox, as the issuer Mail's `init(reply:)`. A second
    /// call is a precondition failure.
    public func post(_ reply: Reply) { fatalError("ReplyCredit: abstract") }
}

/// The credit on a concrete issuer mailbox: the conversion's type is fixed here, at the
/// reservation, so the replier needs only the reply type.
final class MailboxReplyCredit<Mail: RepliesTo>: ReplyCredit<Mail.Reply>, @unchecked Sendable {
    let mailbox: TurnMailbox<Mail>
    /// Guarded by the mailbox's lock: the edge wake, taken at the spend.
    var wakeLocked: (@Sendable () -> Void)?
    /// Guarded by the mailbox's lock.
    var spentLocked = false
    /// Guarded by the mailbox's lock: accepted by the replier's step.
    var acceptedLocked = false

    init(mailbox: TurnMailbox<Mail>, wake: @escaping @Sendable () -> Void) {
        self.mailbox = mailbox
        self.wakeLocked = wake
    }

    override func accept() { mailbox.acceptReply(self) }

    override func post(_ reply: Mail.Reply) {
        let spent = mailbox.spendReply(Mail(reply: reply), by: self)
        if spent.owns { spent.wake?() }
    }

    deinit {
        let backstop = mailbox.releaseReply(self)
        if backstop.owns { backstop.wake?() }
    }
}

/// The replier host's credits, by the request's plain token (#1736 §5.2): the model and the
/// record hold only the token. The issuer's host registers a credit here, by a synchronous call,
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
        /// A live table's reply with no credit before its teardown: a bug.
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

    /// The issuer's host, before it posts the request. A token already registered is a
    /// precondition failure. After the teardown the credit is answered at once, as tier 2.
    public func register(_ token: UInt64, _ credit: ReplyCredit<Reply>) {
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
    public func teardown() {
        let left: [ReplyCredit<Reply>] = lock.withLock {
            tornDown = true
            let left = credits.sorted { $0.key < $1.key }.map(\.value)
            credits.removeAll()
            return left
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
