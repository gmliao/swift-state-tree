// Conversations' reply credits on the issuer's mailbox (#1736 §5.1, §5.3, §5.4 tier 3): a credit
// typed by the contract's reply, converted by the issuer Mail's `init(reply:)` at its post, with
// its own limit, its transfer states for the settle, and a terminal reply when dropped unspent.

import Foundation
import SwiftStateTurns
import Testing

private let noWake: @Sendable () -> Void = {}

/// A contract's reply, as a SwiftStateTree type would declare it.
private enum LeaveReply: ConversationReply, Equatable {
    case done(UInt64)
    case ended(UInt64?, ConversationEnd)

    static func replierEnded(_ end: ConversationEnd) -> LeaveReply { .ended(nil, end) }
}

/// The issuer's mail: its own kinds, and the replies it wraps.
private enum IssuerMail: RepliesTo, Equatable {
    case note(String)
    case reply(LeaveReply)

    init(reply: LeaveReply) { self = .reply(reply) }
}

@Suite("#1736: reply credits on the issuer's mailbox", .timeLimit(.minutes(2)))
struct ReplyCreditTests {
    @Test("rc1: reply credits have their own limit, apart from the standing credits")
    func separateLimit() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, creditLimit: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        let standing = try #require(mailbox.reserve(wake: noWake))
        let a = mailbox.reserveReply(wake: noWake)
        let b = mailbox.reserveReply(wake: noWake)
        #expect(a != nil && b != nil)
        #expect(mailbox.reserveReply(wake: noWake) == nil, "a third reply credit past its limit")
        #expect(mailbox.reserve(wake: noWake) == nil, "control: the standing limit is its own")
        _ = (standing, a, b)
    }

    @Test("rc2: a reply posts as the issuer Mail's wrap, in post order with other mail")
    func postConvertsAndKeepsOrder() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 2, replyCreditLimit: 1)
        let credit = try #require(mailbox.reserveReply(wake: noWake))
        _ = mailbox.append(.note("a"))
        credit.post(.done(7))
        _ = mailbox.append(.note("b"))
        #expect(mailbox.removeAll() == [.note("a"), .reply(.done(7)), .note("b")])
    }

    @Test("rc3 (r4a): the issuer's settle count: busy in transit, exempt once accepted, busy from the post until the take")
    func transferStates() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        #expect(mailbox.outstandingReplies == 0)
        let credit = try #require(mailbox.reserveReply(wake: noWake))
        #expect(mailbox.outstandingReplies == 1, "in transit")
        credit.accept()
        #expect(mailbox.outstandingReplies == 0, "accepted: the replier's settle covers it")
        credit.accept()
        #expect(mailbox.outstandingReplies == 0, "a second accept changes nothing")
        credit.post(.done(1))
        #expect(mailbox.outstandingReplies == 1, "replied, not taken")
        #expect(mailbox.reserveReply(wake: noWake) == nil, "the slot is held until the take")
        #expect(mailbox.removeHead(atOrBelow: mailbox.watermark) == .reply(.done(1)))
        _ = mailbox.closeCheck()
        #expect(mailbox.outstandingReplies == 0, "taken")
        #expect(mailbox.reserveReply(wake: noWake) != nil, "the slot came back at the take")
    }

    @Test("rc3b: a reply posted without an accept still counts once, from the post until the take")
    func postFromTransit() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        try #require(mailbox.reserveReply(wake: noWake)).post(.done(2))
        #expect(mailbox.outstandingReplies == 1)
        _ = mailbox.removeAll()
        #expect(mailbox.outstandingReplies == 0)
    }

    @Test("rc4 (r4c): standing credits never count as outstanding replies")
    func standingCreditsDontCount() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, creditLimit: 2, replyCreditLimit: 1)
        let standing = try #require(mailbox.reserve(wake: noWake))
        #expect(mailbox.outstandingReplies == 0)
        standing.post(.note("standing"))
        #expect(mailbox.outstandingReplies == 0)
        _ = mailbox.removeAll()
    }

    @Test("rc5 (tier 3): a reply credit dropped unspent posts the terminal reply, counted as a backstop")
    func droppedCreditPostsTerminal() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        var credit = mailbox.reserveReply(wake: noWake)
        #expect(credit != nil)
        credit?.accept()
        credit = nil
        #expect(mailbox.replyBackstopsForTesting == 1)
        #expect(mailbox.outstandingReplies == 1, "the terminal reply is replied mail until taken")
        #expect(mailbox.removeAll() == [.reply(.ended(nil, .released))])
        #expect(mailbox.outstandingReplies == 0)
    }

    @Test("rc6: a spent credit's drop posts nothing more")
    func spentCreditDropsSilently() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        var credit = mailbox.reserveReply(wake: noWake)
        credit?.post(.done(3))
        credit = nil
        #expect(mailbox.replyBackstopsForTesting == 0)
        #expect(mailbox.removeAll() == [.reply(.done(3))])
    }

    @Test("rc7: the credit's post owns the wake as an ordinary post would")
    func postOwnsTheWake() throws {
        let woke = WakeCount()
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let wake: @Sendable () -> Void = { woke.add() }
        let credit = try #require(mailbox.reserveReply(wake: wake))
        credit.post(.done(4))
        #expect(woke.value == 1)
    }
}

private final class WakeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@Suite("#1736: the replier's credit table", .timeLimit(.minutes(2)))
struct ReplyCreditTableTests {
    @Test("rt1: registered before the post, accepted by the replier's step, replied once by token")
    func registerAcceptReply() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let table = ReplyCreditTable<LeaveReply>()
        table.register(9, try #require(mailbox.reserveReply(wake: noWake)))
        #expect(mailbox.outstandingReplies == 1)
        table.accept(9)
        #expect(mailbox.outstandingReplies == 0)
        #expect(table.reply(9, .done(9)))
        #expect(table.countsForTesting == ReplyCreditTable<LeaveReply>.Counts())
        #expect(mailbox.removeAll() == [.reply(.done(9))])
    }

    @Test("rt2: a live table's second reply for a token finds no credit: nothing posted, counted as a bug")
    func secondReplyPostsNothing() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let table = ReplyCreditTable<LeaveReply>()
        table.register(1, try #require(mailbox.reserveReply(wake: noWake)))
        #expect(table.reply(1, .done(1)))
        #expect(!table.reply(1, .done(1)))
        #expect(table.countsForTesting.withoutCredit == 1)
        #expect(mailbox.removeAll() == [.reply(.done(1))])
    }

    @Test("rt3 (tier 2): the teardown answers every credit left, and a registration after it")
    func teardownAnswersTheRest() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 3, assertsOnReplyBackstop: true)
        let table = ReplyCreditTable<LeaveReply>()
        table.register(2, try #require(mailbox.reserveReply(wake: noWake)))
        table.register(1, try #require(mailbox.reserveReply(wake: noWake)))
        table.accept(1)
        table.teardown()
        table.register(3, try #require(mailbox.reserveReply(wake: noWake)))
        #expect(mailbox.replyBackstopsForTesting == 0, "a tier-2 answer reached the backstop")
        #expect(mailbox.removeAll() == [.reply(.ended(nil, .teardown)), .reply(.ended(nil, .teardown)), .reply(.ended(nil, .teardown))])
        #expect(!table.reply(1, .done(1)), "an owed reply run after the teardown answered its credit")
        #expect(table.countsForTesting == ReplyCreditTable<LeaveReply>.Counts(afterTeardown: 1))
    }

    @Test("rt4: an issuerless table's reply (a reevaluation keeper's) posts nothing, counted apart")
    func replayReplyPostsNothing() {
        let table = ReplyCreditTable<LeaveReply>(issuerless: true)
        #expect(!table.reply(5, .done(5)))
        #expect(table.countsForTesting == ReplyCreditTable<LeaveReply>.Counts(issuerless: 1))
    }
}
