// Conversations' reply credits on the issuer's mailbox (#1736 §5.1, §5.3, §5.4 tier 3): a credit
// typed by the contract's reply, converted by the issuer Mail's `init(reply:for:)` at its post, with
// its own limit, its transfer states for the settle, and a terminal reply when dropped unspent.

import Foundation
import Synchronization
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

    init(reply: LeaveReply, for _: UInt64) { self = .reply(reply) }
}

@Suite("#1736: reply credits on the issuer's mailbox", .timeLimit(.minutes(2)))
struct ReplyCreditTests {
    @Test("rc1: reply credits have their own limit, apart from the standing credits")
    func separateLimit() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, creditLimit: 1, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        let standing = try #require(mailbox.reserve(wake: noWake))
        let a = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        let b = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(a != nil && b != nil)
        #expect(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake) == nil, "a third reply credit past its limit")
        #expect(mailbox.reserve(wake: noWake) == nil, "control: the standing limit is its own")
        _ = (standing, a, b)
    }

    @Test("rc2: a reply posts as the issuer Mail's wrap, in post order with other mail")
    func postConvertsAndKeepsOrder() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 2, replyCreditLimit: 1)
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        _ = mailbox.append(.note("a"))
        credit.post(.done(7))
        _ = mailbox.append(.note("b"))
        #expect(mailbox.removeAll() == [.note("a"), .reply(.done(7)), .note("b")])
    }

    @Test("rc3 (r4a): the issuer's settle count: busy in transit, exempt once accepted, busy from the post until the take")
    func transferStates() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        #expect(mailbox.outstandingReplies == 0)
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        #expect(mailbox.outstandingReplies == 1, "in transit")
        credit.accept()
        #expect(mailbox.outstandingReplies == 0, "accepted: the replier's settle covers it")
        credit.accept()
        #expect(mailbox.outstandingReplies == 0, "a second accept changes nothing")
        credit.post(.done(1))
        #expect(mailbox.outstandingReplies == 1, "replied, not taken")
        #expect(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake) == nil, "the slot is held until the take")
        #expect(mailbox.removeHead(atOrBelow: mailbox.watermark) == .reply(.done(1)))
        _ = mailbox.closeCheck()
        #expect(mailbox.outstandingReplies == 0, "taken")
        #expect(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake) != nil, "the slot came back at the take")
    }

    @Test("rc3b: a reply posted without an accept still counts once, from the post until the take")
    func postFromTransit() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)).post(.done(2))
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
        var credit = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(credit != nil)
        credit?.accept()
        credit = nil
        #expect(mailbox.replyBackstopCount == 1)
        #expect(mailbox.outstandingReplies == 1, "the terminal reply is replied mail until taken")
        #expect(mailbox.removeAll() == [.reply(.ended(nil, .released))])
        #expect(mailbox.outstandingReplies == 0)
    }

    @Test("rc6: a spent credit's drop posts nothing more")
    func spentCreditDropsSilently() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        var credit = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        credit?.post(.done(3))
        credit = nil
        #expect(mailbox.replyBackstopCount == 0)
        #expect(mailbox.removeAll() == [.reply(.done(3))])
    }

    @Test("rc7: the credit's post owns the wake as an ordinary post would")
    func postOwnsTheWake() throws {
        let woke = WakeCount()
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let wake: @Sendable () -> Void = { woke.add() }
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: wake))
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
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        table.register(credit)
        #expect(mailbox.outstandingReplies == 1)
        table.accept(credit.token)
        #expect(mailbox.outstandingReplies == 0)
        #expect(table.reply(credit.token, .done(9)))
        #expect(table.counts == ReplyCreditTable<LeaveReply>.Counts())
        #expect(mailbox.removeAll() == [.reply(.done(9))])
    }

    @Test("rt2: a live table's second reply for a token finds no credit: nothing posted, counted as a bug")
    func secondReplyPostsNothing() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let table = ReplyCreditTable<LeaveReply>()
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        table.register(credit)
        #expect(table.reply(credit.token, .done(1)))
        #expect(!table.reply(credit.token, .done(1)))
        #expect(table.counts.withoutCredit == 1)
        #expect(mailbox.removeAll() == [.reply(.done(1))])
    }

    @Test("rt3 (tier 2): the teardown answers every credit left, and a registration after it")
    func teardownAnswersTheRest() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 3, assertsOnReplyBackstop: true)
        let table = ReplyCreditTable<LeaveReply>()
        let second = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        let first = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        table.register(second)
        table.register(first)
        table.accept(first.token)
        table.teardown()
        table.register(try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)))
        #expect(mailbox.replyBackstopCount == 0, "a tier-2 answer reached the backstop")
        #expect(mailbox.removeAll() == [.reply(.ended(nil, .teardown)), .reply(.ended(nil, .teardown)), .reply(.ended(nil, .teardown))])
        #expect(!table.reply(first.token, .done(1)), "an owed reply run after the teardown answered its credit")
        #expect(table.counts == ReplyCreditTable<LeaveReply>.Counts(afterTeardown: 1))
    }

    @Test("rt4: an issuerless table's reply (a reevaluation keeper's) posts nothing, counted apart")
    func replayReplyPostsNothing() {
        let table = ReplyCreditTable<LeaveReply>(issuerless: true)
        #expect(!table.reply(5, .done(5)))
        #expect(table.counts == ReplyCreditTable<LeaveReply>.Counts(issuerless: 1))
    }
}

/// MF4 (#1741 r0): an adopter's plain-data reply carries `ConversationEnd`.
@PlainData
enum PlainLeaveReply: ConversationReply, Equatable {
    case done(UInt64)
    case ended(ConversationEnd)

    static func replierEnded(_ end: ConversationEnd) -> PlainLeaveReply { .ended(end) }
}

@Suite("#1741 r0: withdrawing a reply credit, and a plain-data reply", .timeLimit(.minutes(2)))
struct ReplyCreditWithdrawTests {
    @Test("MF3: a cancelled credit gives its slot back with no post, no backstop, counted apart")
    func cancelPostsNothing() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        var credit = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(mailbox.outstandingReplies == 1)
        credit?.cancel()
        #expect(mailbox.outstandingReplies == 0)
        // Held, then cancelled: a credit dropped unspent would reach the backstop and assert.
        let second = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(second != nil, "the cancelled credit's slot wasn't given back")
        second?.cancel()
        credit?.post(.done(1))
        credit = nil
        #expect(mailbox.removeAll() == [], "a cancelled credit posted")
        #expect(mailbox.replyCancelCount == 2)
        #expect(mailbox.replyBackstopCount == 0, "a cancelled credit reached the backstop")
    }

    @Test("MF3: a cancel after the post changes nothing")
    func cancelAfterPostIsANoOp() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        credit.post(.done(2))
        credit.cancel()
        #expect(mailbox.replyCancelCount == 0)
        #expect(mailbox.removeAll() == [.reply(.done(2))])
    }

    @Test("r2: an accept after a cancel changes no count and notifies no one")
    func acceptAfterCancelIsANoOp() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 1)
        let calls = Mutex(0)
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        credit.cancel()
        mailbox.observeReplySettleChanges { calls.withLock { $0 += 1 } }
        credit.accept()
        #expect(mailbox.outstandingReplies == 0, "an accept after a cancel lowered the transit count again")
        #expect(mailbox.replyCancelCount == 1)
        #expect(calls.withLock { $0 } == 0, "an accept after a cancel notified the settle observer")
        let again = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(again != nil, "the cancelled credit's slot wasn't free")
        again?.cancel()
    }

    @Test("MF3: the table's withdraw cancels and removes the token's credit; an accepted one too")
    func tableWithdraw() throws {
        let mailbox = TurnMailbox<IssuerMail>(capacity: 1, replyCreditLimit: 2)
        let table = ReplyCreditTable<LeaveReply>()
        let one = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        let two = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        table.register(one)
        table.register(two)
        table.accept(two.token)
        #expect(table.withdraw(one.token))
        #expect(table.withdraw(two.token))
        #expect(!table.withdraw(one.token), "a withdrawn token is gone")
        #expect(table.counts == ReplyCreditTable<LeaveReply>.Counts())
        // Token 2 was accepted, so its withdraw was the issuer's misuse: the replier's late
        // reply finds no credit and counts as the bug it is.
        #expect(!table.reply(two.token, .done(2)), "a withdrawn credit's late reply posted")
        #expect(table.counts == ReplyCreditTable<LeaveReply>.Counts(withoutCredit: 1))
        #expect(mailbox.outstandingReplies == 0)
        #expect(mailbox.replyCancelCount == 2)
        table.teardown()
        #expect(mailbox.removeAll() == [], "the teardown answered a withdrawn credit")
    }

    @Test("MF4: a @PlainData reply enum carries ConversationEnd and posts through a credit")
    func plainDataReply() throws {
        let mailbox = TurnMailbox<PlainIssuerMail>(capacity: 1, replyCreditLimit: 1)
        let credit = try #require(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake))
        credit.post(.replierEnded(.teardown))
        #expect(mailbox.removeAll() == [PlainIssuerMail(reply: .ended(.teardown), for: credit.token)])
    }
}

private struct PlainIssuerMail: RepliesTo, Equatable {
    let reply: PlainLeaveReply
    init(reply: PlainLeaveReply, for _: UInt64) { self.reply = reply }
}
