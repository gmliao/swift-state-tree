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
    @Test("the issuer's mailbox makes each credit's token, and never makes one twice, for both kinds of credit")
    func tokensAreTheIssuers() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        let a = try #require(mailbox.reserveReply(wake: noWake))
        let g = mailbox.reserveGuaranteedReply(wake: noWake)
        a.post(.done(1))
        g.post(.done(2))
        _ = mailbox.removeAll()
        // The slot a's reply held is free again: a reservation after it still gets a new token.
        let b = try #require(mailbox.reserveReply(wake: noWake))
        #expect(Set([a.token, g.token, b.token]).count == 3, "a token was made twice: \(a.token), \(g.token), \(b.token)")
        b.cancel()
    }

    @Test("two requests outstanding, answered in reverse order: each reply names its own token")
    func repliesInReverseOrder() throws {
        let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        let table = ReplyCreditTable<TokenReply>()
        let first = try #require(mailbox.reserveReply(wake: noWake))
        let second = try #require(mailbox.reserveReply(wake: noWake))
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
        let a = try #require(mailbox.reserveReply(wake: noWake))
        let b = try #require(mailbox.reserveReply(wake: noWake))
        table.register(b)
        table.register(a)
        table.teardown()
        let late = try #require(mailbox.reserveReply(wake: noWake))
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
        var a = mailbox.reserveReply(wake: noWake)
        var g: ReplyCredit<TokenReply>? = mailbox.reserveGuaranteedReply(wake: noWake)
        let keptA = try #require(a).token, keptG = try #require(g).token
        a = nil
        g = nil
        #expect(mailbox.replyBackstopCount == 2)
        #expect(Set(mailbox.removeAll()) == [TokenMail(reply: .ended(.released), for: keptA), TokenMail(reply: .ended(.released), for: keptG)])
    }

    #if DEBUG
    /// On the cloud only (an exit test; the dev Mac runs no trap probes). The table's own second
    /// reply for a token finds no credit and posts nothing (`ReplyCreditTableTests` rt2); this is
    /// the credit's guard under it: one credit can't post two replies.
    @Test("a second reply through one credit stops the process")
    func secondReplyTraps() async {
        await #expect(processExitsWith: .failure) {
            let mailbox = TurnMailbox<TokenMail>(capacity: 1, replyCreditLimit: 1)
            let credit = mailbox.reserveReply(wake: {})!
            credit.post(.done(1))
            credit.post(.done(2))
        }
    }
    #endif
}
