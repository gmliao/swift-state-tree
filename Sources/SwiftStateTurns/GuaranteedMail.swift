// Guaranteed mail (#546 cut 1, `Notes/plans/2026-12-22-authority-map-cut1.md` §6.1): mail a core
// never refuses, by an explicit designation. A mail type names what it takes this way with a type
// of its own, so an ordinary post stays refusable and no caller has a refusal to ignore.

/// A mail type that takes guaranteed mail: mail its core never refuses, however much is stored.
///
/// Designate only mail whose loss leaves the machines disagreeing for good (a session's end, a
/// request someone's state already counts on), and only where the sender bounds how much can be
/// outstanding: the mailbox grows for it without a limit. `Guaranteed` may be an enum, so one mail
/// type can designate several messages.
public protocol TakesGuaranteedMail: Sendable {
    associatedtype Guaranteed: Sendable
    /// The mail a guaranteed message becomes in the core's mailbox.
    init(guaranteed: Guaranteed)
}

extension TurnActor where M.Mail: TakesGuaranteedMail {
    /// Posts `message` to the core's mailbox, from any thread, without awaiting: never refused,
    /// so it returns nothing. It is stored past `mailboxCapacity`, in the same queue and the same
    /// post order as every other mail, and steps as they do (`handleMail`, or a step's own
    /// `Turn.takeMail`): one entry still steps at most `mailboxCapacity` mail, and the rest in later
    /// batches, so mail posted behind a burst waits for it.
    ///
    /// An ended core stores it and steps it too, with no key left alive: the machine answers there.
    /// A replay steps the recorded mail only, so mail posted during one is stored and not stepped,
    /// guaranteed or not.
    ///
    /// Limit: `post(_:)` still takes a whole `Mail`, so `post(Mail(guaranteed: message))` compiles
    /// and is an ordinary post, refused when the mailbox is full. Its `Bool` says so, and the
    /// compiler warns when it is ignored.
    @inlinable public nonisolated func post(guaranteed message: M.Mail.Guaranteed) {
        guard let mailbox else { fatalError("TurnActor: post on an actor whose machine takes no mail") }
        if mailbox.appendGuaranteed(M.Mail(guaranteed: message)) { creditWake() }
    }
}

extension TurnActor where M.Mail: RepliesTo {
    /// Reserves the reply credit of a request posted with `post(guaranteed:)`: never nil, and
    /// outside `replyCreditLimit`, which keeps counting `reserveReply(for:)`'s credits alone. `token`
    /// is the issuer model's, as `reserveReply(for:)`'s (#1767). A request
    /// that can't be refused must not lose its answer to that limit.
    ///
    /// Only for the reply to such a request: what bounds the requests is then the only bound on
    /// these credits, and nothing in the core enforces it. A conversation that can refuse before
    /// its commit uses `reserveReply(for:)`. In every other way the two credits are the same
    /// (`ReplyCredit`): the settle's count, `accept()`, `cancel()`, the backstop.
    public nonisolated func reserveGuaranteedReply(for token: UInt64) -> ReplyCredit<M.Mail.Reply> {
        guard let mailbox else { fatalError("TurnActor: reserveGuaranteedReply on an actor whose machine takes no mail") }
        return mailbox.reserveGuaranteedReply(for: token, wake: creditWake)
    }
}
