// #1767: a conversation's reply names the request it answers. An issuer with two requests
// outstanding to one replier tells their replies apart by the request's token, for the replies
// the replier writes and for the ones the core makes: the replier table's teardown, a
// registration after the teardown, and the backstop of a credit released unspent.

import Foundation
import SwiftStateTurns
import Testing

private let noWake: @Sendable () -> Void = {}

private enum TokenReply: ConversationReply, Hashable {
    case done(UInt64)
    case ended(ConversationEnd)

    static func replierEnded(_ end: ConversationEnd) -> TokenReply { .ended(end) }
}

/// The issuer's mail: each reply with the token the core says it answers.
private struct TokenMail: RepliesTo, Hashable {
    let reply: TokenReply
    let token: UInt64

    init(reply: TokenReply, for token: UInt64) {
        self.reply = reply
        self.token = token
    }
}

@Suite("#1767: a reply names the request it answers", .timeLimit(.minutes(2)))
struct ReplyCreditTokenTests {
    @Test("a credit carries the token its issuer reserved it for; a token is free again once its credit is spent or cancelled")
    func tokensAreTheIssuers() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        let a = try #require(mailbox.reserveReply(for: 3, wake: noWake))
        // At the limit: nil, and no token is used, so the issuer may reserve for 4 later.
        #expect(mailbox.reserveReply(for: 4, wake: noWake) == nil)
        let g = mailbox.reserveGuaranteedReply(for: 4, wake: noWake)
        #expect(a.token == 3 && g.token == 4)
        a.post(.done(1))
        g.post(.done(2))
        #expect(mailbox.removeAll() == [TokenMail(reply: .done(1), for: 3), TokenMail(reply: .done(2), for: 4)])
        // Out of order is fine (a host's command may reserve after the next step's), and a spent
        // credit's token is no longer outstanding.
        let b = try #require(mailbox.reserveReply(for: 2, wake: noWake))
        b.cancel()
        let c = try #require(mailbox.reserveReply(for: 2, wake: noWake))
        #expect(c.token == 2)
        c.cancel()
    }

    @Test("every way a credit ends frees its token: a reply, a guaranteed reply, the teardown, a late registration, the backstop, a cancel")
    func everyEndFreesItsToken() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 4, assertsOnReplyBackstop: false)
        let table = ReplyCreditTable<TokenReply>()
        let replied = try #require(mailbox.reserveReply(for: 1, wake: noWake))
        table.register(replied)
        #expect(table.reply(1, .done(1)))
        #expect(mailbox.outstandingReplyTokenCount == 0, "a reply's token stayed outstanding")
        mailbox.reserveGuaranteedReply(for: 2, wake: noWake).post(.done(2))
        #expect(mailbox.outstandingReplyTokenCount == 0, "a guaranteed reply's token stayed outstanding")
        table.register(try #require(mailbox.reserveReply(for: 3, wake: noWake)))
        table.teardown()
        #expect(mailbox.outstandingReplyTokenCount == 0, "a torn-down credit's token stayed outstanding")
        table.register(try #require(mailbox.reserveReply(for: 4, wake: noWake)))
        #expect(mailbox.outstandingReplyTokenCount == 0, "a late registration's token stayed outstanding")
        _ = mailbox.removeAll()
        var released = mailbox.reserveReply(for: 5, wake: noWake)
        #expect(released != nil && mailbox.outstandingReplyTokenCount == 1)
        released = nil
        #expect(mailbox.outstandingReplyTokenCount == 0, "a backstop's token stayed outstanding")
        try #require(mailbox.reserveReply(for: 6, wake: noWake)).cancel()
        #expect(mailbox.outstandingReplyTokenCount == 0, "a cancelled credit's token stayed outstanding")
    }

    @Test("two requests outstanding, answered in reverse order: each reply names its own token")
    func repliesInReverseOrder() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        let table = ReplyCreditTable<TokenReply>()
        let first = try #require(mailbox.reserveReply(for: 1, wake: noWake))
        let second = try #require(mailbox.reserveReply(for: 2, wake: noWake))
        table.register(first)
        table.register(second)
        #expect(table.reply(second.token, .done(2)))
        #expect(table.reply(first.token, .done(1)))
        #expect(mailbox.removeAll() == [TokenMail(reply: .done(2), for: second.token), TokenMail(reply: .done(1), for: first.token)])
    }

    @Test("the table's teardown, and a registration after it: each core-made reply names its own token")
    func teardownNamesEachToken() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 3, assertsOnReplyBackstop: false)
        let table = ReplyCreditTable<TokenReply>()
        let a = try #require(mailbox.reserveReply(for: 1, wake: noWake))
        let b = try #require(mailbox.reserveReply(for: 2, wake: noWake))
        table.register(b)
        table.register(a)
        table.teardown()
        let late = try #require(mailbox.reserveReply(for: 3, wake: noWake))
        table.register(late)
        let mails = mailbox.removeAll()
        #expect(Set(mails) == [
            TokenMail(reply: .ended(.teardown), for: a.token),
            TokenMail(reply: .ended(.teardown), for: b.token),
            TokenMail(reply: .ended(.teardown), for: late.token),
        ], "\(mails)")
    }

    @Test("the backstop of a credit released unspent names its own token, a guaranteed credit's too")
    func backstopNamesItsToken() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        var a = mailbox.reserveReply(for: 1, wake: noWake)
        var g: ReplyCredit<TokenReply>? = mailbox.reserveGuaranteedReply(for: 2, wake: noWake)
        let keptA = try #require(a).token, keptG = try #require(g).token
        a = nil
        g = nil
        #expect(mailbox.replyBackstopCount == 2)
        #expect(Set(mailbox.removeAll()) == [TokenMail(reply: .ended(.released), for: keptA), TokenMail(reply: .ended(.released), for: keptG)])
    }

    // The exit rows below run in both builds: their guards (`fatalError`, `precondition`) stop
    // the process in release too, and the rows read no message (a release exit has none, #1757).

    /// On the cloud only (an exit test; the dev Mac runs no trap probes). The table's own second
    /// reply for a token finds no credit and posts nothing (`ReplyCreditTableTests` rt2); this is
    /// the credit's guard under it: one credit can't post two replies.
    @Test("a second reply through one credit stops the process")
    func secondReplyTraps() async {
        await #expect(processExitsWith: .failure) {
            let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 1)
            let credit = mailbox.reserveReply(for: 1, wake: {})!
            credit.post(.done(1))
            credit.post(.done(2))
        }
    }

    /// On the cloud only (an exit test). The issuer's model makes the token, so the mailbox
    /// guards that no two outstanding credits share one, of either kind. Mutant: drop
    /// `useReplyTokenLocked`'s precondition.
    @Test("a reservation for a token already outstanding stops the process")
    func reusedTokenTraps() async {
        await #expect(processExitsWith: .failure) {
            let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
            let first = mailbox.reserveReply(for: 5, wake: {})
            withExtendedLifetime(first) { _ = mailbox.reserveReply(for: 5, wake: {}) }
        }
    }

    @Test("a guaranteed reservation for a token already outstanding stops the process")
    func reusedTokenTrapsGuaranteed() async {
        await #expect(processExitsWith: .failure) {
            let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
            let first = mailbox.reserveReply(for: 5, wake: {})
            withExtendedLifetime(first) { _ = mailbox.reserveGuaranteedReply(for: 5, wake: {}) }
        }
    }

    @Test("a reservation for a token a guaranteed credit holds stops the process")
    func reusedTokenTrapsGuaranteedFirst() async {
        await #expect(processExitsWith: .failure) {
            let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
            let first = mailbox.reserveGuaranteedReply(for: 5, wake: {})
            withExtendedLifetime(first) { _ = mailbox.reserveReply(for: 5, wake: {}) }
        }
    }
}
