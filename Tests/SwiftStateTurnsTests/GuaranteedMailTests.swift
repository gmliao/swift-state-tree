// Guaranteed mail (#546 cut 1, `Notes/plans/2026-12-22-authority-map-cut1.md` §6.1): a designated
// post is never refused, keeps the one queue's order, and has a reply credit outside the reply
// limit; ordinary mail keeps its capacity. Rows gm1 to gm8; gm9 is the must-not-compile set's.

import Foundation
@testable import SwiftStateTurns
import Synchronization
import Testing

private let noWake: @Sendable () -> Void = {}

private enum MixedReply: ConversationReply, Equatable {
    case done(Int)
    case ended(ConversationEnd)

    static func replierEnded(_ end: ConversationEnd) -> MixedReply { .ended(end) }
}

/// A mail of every class: its own kinds, two designated messages, and the replies it wraps.
private enum MixedMail: RepliesTo, TakesGuaranteedMail, Equatable {
    /// Two messages in one designation: nothing in the core counts on there being one.
    enum Designated: Equatable { case asked(Int), ended(Int) }

    case note(Int)
    case designated(Designated)
    case reply(MixedReply)

    init(reply: MixedReply, for _: UInt64) { self = .reply(reply) }
    init(guaranteed: Designated) { self = .designated(guaranteed) }
}

extension MailNote: TakesGuaranteedMail {
    init(guaranteed: MailNote) { self = guaranteed }
}

private extension MailboxActor {
    /// Posts all of `notes` in one segment, so no step runs between them.
    func postGuaranteed(_ notes: [MailNote]) {
        for note in notes { post(guaranteed: note) }
    }

    /// Posts `notes` guaranteed and then `last` as ordinary mail, in one segment; returns whether
    /// `last` was stored.
    func postGuaranteed(_ notes: [MailNote], thenOrdinary last: MailNote) -> Bool {
        postGuaranteed(notes)
        return post(last)
    }

    /// Returns once the mailbox holds no mail, answered at a segment's end.
    func drained() async { _ = await waitForSettle { $0.hasMail ? nil : true } }
}

/// A fixed sequence of numbers for a seed (SplitMix64).
private struct Numbers {
    var state: UInt64
    mutating func below(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(bound))
    }
}

@Suite("#546: guaranteed mail", .timeLimit(.minutes(2)))
struct GuaranteedMailTests {
    /// The gate (`count` 100; 200 and 1,000 for information): a burst with the core held in one
    /// segment. Ordinary mail behind the burst arrives after it. Mutant: append it as ordinary mail.
    @Test("gm1: a burst from one segment loses nothing and steps in post order, and ordinary mail behind it still arrives", arguments: [100, 200, 1000])
    func burstFromOneSegment(count: Int) async throws {
        let a = await MailboxActor.started()
        let mailbox = try #require(a.mailbox)
        let stored = await a.postGuaranteed((1 ... count).map { MailNote("g\($0)") }, thenOrdinary: MailNote("ordinary"))
        #expect(stored, "guaranteed mail took the ordinary mail's capacity")
        await a.drained()
        #expect(await a.log == (1 ... count).map { "mail g\($0)" } + ["mail ordinary"])
        #expect(mailbox.refusedCount == 0)
        #expect(mailbox.highestQueued == count + 1, "the most mail held at once")
    }

    @Test("gm1: a burst from many tasks loses nothing and keeps each sender's order", arguments: [100, 1000])
    func burstFromManyTasks(senders: Int) async throws {
        let a = await MailboxActor.started()
        let mailbox = try #require(a.mailbox)
        await withTaskGroup(of: Void.self) { group in
            for sender in 0 ..< senders {
                group.addTask {
                    a.post(guaranteed: MailNote("\(sender) asked"))
                    a.post(guaranteed: MailNote("\(sender) ended"))
                }
            }
        }
        await a.drained()
        let log = await a.log
        #expect(log.count == 2 * senders, "\(2 * senders - log.count) lost")
        #expect(Set(log).count == log.count, "a mail stepped twice")
        let places = Dictionary(log.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let overtaken = (0 ..< senders).filter { places["mail \($0) asked", default: .max] >= places["mail \($0) ended", default: -1] }
        #expect(overtaken.isEmpty, "senders whose end overtook: \(overtaken)")
        #expect(mailbox.refusedCount == 0)
    }

    /// Mutant: count guaranteed mail as ordinary.
    @Test("gm2: ordinary mail is refused at its capacity, and only there, while guaranteed mail fills the queue")
    func ordinaryCapacityStays() {
        let mailbox = TurnMailbox<MixedMail>(capacity: 2)
        for n in 1 ... 5 { _ = mailbox.appendGuaranteed(.init(guaranteed: .ended(n))) }
        #expect(mailbox.append(.note(1)) != nil)
        #expect(mailbox.append(.note(2)) != nil)
        #expect(mailbox.append(.note(3)) == nil, "ordinary mail past its capacity was stored")
        #expect(mailbox.refusedCount == 1)
        #expect(mailbox.removeAll() == (1 ... 5).map { .designated(.ended($0)) } + [.note(1), .note(2)])
        #expect(mailbox.append(.note(4)) != nil, "the capacity came back at the take")
    }

    /// What the mailbox should do, kept apart from it: a plain array, and the three limits.
    private struct Model {
        enum Class { case ordinary, credited, reply, unlimited }
        static let limits: [Class: Int] = [.ordinary: 3, .credited: 2, .reply: 2]
        var stored: [(mail: MixedMail, kind: Class)] = []
        var mails: [MixedMail] { stored.map(\.mail) }
        /// Whether a post of `kind` is stored now; it is appended when it is.
        mutating func post(_ mail: MixedMail, _ kind: Class) -> Bool {
            if let limit = Self.limits[kind], stored.count(where: { $0.kind == kind }) >= limit { return false }
            stored.append((mail, kind))
            return true
        }
    }

    /// Every class posted and taken at random. The model predicts each refusal from its own
    /// counts, never from the mailbox's answer; a credit is spent at once, so its limit is on what
    /// is queued. Mutant: serve guaranteed mail from a queue of its own.
    @Test("gm3: posts of every class come out in post order, and only the limited ones are refused, at their limits", arguments: 0 ..< 200)
    func everyClassKeepsPostOrder(seed: Int) {
        var numbers = Numbers(state: UInt64(seed))
        let mailbox = TurnMailbox<MixedMail>(capacity: 3, creditLimit: 2, replyCreditLimit: 2, assertsOnReplyBackstop: false)
        var model = Model()
        var highest = 0
        for n in 0 ..< 300 {
            var agrees = true
            switch numbers.below(8) {
            case 0, 1:
                agrees = (mailbox.append(.note(n)) != nil) == model.post(.note(n), .ordinary)
            case 2:
                let credit = mailbox.reserve(wake: noWake)
                agrees = (credit != nil) == model.post(.note(n), .credited)
                credit?.post(.note(n))
            case 3:
                let credit = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
                agrees = (credit != nil) == model.post(.reply(.done(n)), .reply)
                credit?.post(.done(n))
            case 4:
                mailbox.reserveGuaranteedReply(for: nextTestReplyToken(), wake: noWake).post(.done(n))
                _ = model.post(.reply(.done(n)), .unlimited)
            case 5:
                _ = mailbox.appendGuaranteed(.init(guaranteed: .asked(n)))
                _ = model.post(.designated(.asked(n)), .unlimited)
            case 6:
                for _ in 0 ..< numbers.below(6) {
                    let expected = model.stored.isEmpty ? nil : model.stored.removeFirst().mail
                    agrees = agrees && mailbox.removeHead(atOrBelow: mailbox.watermark) == expected
                }
                _ = mailbox.closeCheck()
            default:
                guard numbers.below(6) == 0 else { continue }
                agrees = mailbox.removeAll() == model.mails
                model.stored = []
            }
            guard agrees else { Issue.record("seed \(seed): the mailbox and the model part at op \(n)"); return }
            highest = max(highest, model.stored.count)
        }
        #expect(mailbox.removeAll() == model.mails)
        #expect(mailbox.highestQueued == highest)
        #expect(mailbox.outstandingReplies == 0)
    }

    /// The path a step uses in a burst: its entry steps `capacity` mail, and its own take returns
    /// all the rest at once.
    @Test("gm3: a step's own take returns everything stored past the entry's budget, in post order")
    func inStepTakeInABurst() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 2)
        let mailbox = try #require(a.mailbox)
        // Stored without a wake, so the next entry finds all of it.
        for n in 1 ... 20 { _ = mailbox.appendGuaranteed(MailNote("g\(n)")) }
        await a.send(.script([.log("entry"), .take]))
        #expect(await a.log == ["mail g1", "mail g2", "entry", "took " + (3 ... 20).map { "g\($0)" }.joined(separator: " ")])
        #expect(mailbox.isEmpty)
    }

    /// The ring is full of guaranteed mail when each other class posts. Mutant: grow the ring in
    /// the guaranteed post only (the next post of another class overwrites a stored mail).
    @Test("gm4: with the queue full of guaranteed mail, a post of any class overwrites nothing", arguments: 0 ..< 5)
    func everyClassGrowsTheQueue(kind: Int) throws {
        // One slot of each limited class: three slots in all.
        let mailbox = TurnMailbox<MixedMail>(capacity: 1, creditLimit: 1, replyCreditLimit: 1)
        // Reserved before the queue fills, as a standing credit is.
        let standing = mailbox.reserve(wake: noWake)
        let reply = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        let guaranteedReply = mailbox.reserveGuaranteedReply(for: nextTestReplyToken(), wake: noWake)
        defer { reply?.cancel(); guaranteedReply.cancel() }
        var expected: [MixedMail] = []
        // To the exact size of the storage, whatever it is by then.
        repeat {
            expected.append(.designated(.ended(expected.count)))
            _ = mailbox.appendGuaranteed(expected[expected.count - 1])
        } while expected.count < mailbox.slotCountForTesting
        switch kind {
        case 0: _ = mailbox.append(.note(1)); expected.append(.note(1))
        case 1: try #require(standing).post(.note(2)); expected.append(.note(2))
        case 2: try #require(reply).post(.done(3)); expected.append(.reply(.done(3)))
        case 3: guaranteedReply.post(.done(4)); expected.append(.reply(.done(4)))
        default: _ = mailbox.appendGuaranteed(.designated(.asked(5))); expected.append(.designated(.asked(5)))
        }
        #expect(mailbox.removeAll() == expected)
        #expect(mailbox.heldMailForTesting == 0)
    }

    /// The growth moves the slots while the head is past the ring's start. Mutant: keep the old
    /// head after a growth.
    @Test("gm5: a check's watermark still stops at the mail posted after it, across a growth")
    func watermarkAcrossAGrowth() {
        let mailbox = TurnMailbox<MixedMail>(capacity: 3)
        for n in 1 ... 2 {
            _ = mailbox.append(.note(n))
            _ = mailbox.removeHead(atOrBelow: mailbox.watermark)
        }
        for n in 3 ... 4 { _ = mailbox.append(.note(n)) }
        let watermark = mailbox.watermark
        for n in 5 ... 20 { _ = mailbox.appendGuaranteed(.designated(.ended(n))) }
        #expect(mailbox.removeHead(atOrBelow: watermark) == .note(3))
        #expect(mailbox.removeHead(atOrBelow: watermark) == .note(4))
        #expect(mailbox.removeHead(atOrBelow: watermark) == nil, "the check took a mail posted after it")
        #expect(mailbox.removeAll() == (5 ... 20).map { .designated(.ended($0)) })
    }

    /// Mutant: count guaranteed replies against `replyCreditLimit`.
    @Test("gm6: guaranteed replies are outside the reply limit, and in the settle's count until taken")
    func guaranteedRepliesPastTheLimit() {
        let mailbox = TurnMailbox<MixedMail>(capacity: 1, replyCreditLimit: 1)
        let credits = (0 ..< 20).map { _ in mailbox.reserveGuaranteedReply(for: nextTestReplyToken(), wake: noWake) }
        #expect(mailbox.outstandingReplies == 20, "in transit")
        let limited = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(limited != nil, "guaranteed credits used up the reply limit")
        #expect(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake) == nil, "the reply limit is gone")
        for (n, credit) in credits.enumerated() { credit.accept(); credit.post(.done(n)) }
        #expect(mailbox.outstandingReplies == 21, "20 replied and not taken, 1 in transit")
        #expect(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake) == nil, "a stored guaranteed reply gave the limit a slot")
        #expect(mailbox.removeAll() == (0 ..< 20).map { .reply(.done($0)) })
        #expect(mailbox.outstandingReplies == 1)
        limited?.cancel()
        #expect(mailbox.outstandingReplies == 0)
    }

    /// Each end of a guaranteed credit returns its own count, with one limited credit held
    /// throughout. Mutant: a cancel gives its slot back to the limited class.
    @Test("gm6: accepting, cancelling or dropping a guaranteed reply credit leaves the reply limit alone")
    func guaranteedCreditsOtherEnds() {
        let mailbox = TurnMailbox<MixedMail>(capacity: 1, replyCreditLimit: 1, assertsOnReplyBackstop: false)
        let limited = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(limited != nil)
        func limitHolds(_ when: String) { #expect(mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake) == nil, "\(when): the limit has a free slot") }

        let accepted = mailbox.reserveGuaranteedReply(for: nextTestReplyToken(), wake: noWake)
        accepted.accept()
        #expect(mailbox.outstandingReplies == 1, "accepted: the replier's settle covers it")
        limitHolds("accepted")
        accepted.cancel()
        limitHolds("cancelled after its accept")
        let inTransit = mailbox.reserveGuaranteedReply(for: nextTestReplyToken(), wake: noWake)
        #expect(mailbox.outstandingReplies == 2)
        inTransit.cancel()
        #expect(mailbox.outstandingReplies == 1)
        limitHolds("cancelled in transit")
        #expect(mailbox.replyCancelCount == 2)

        var dropped: ReplyCredit<MixedReply>? = mailbox.reserveGuaranteedReply(for: nextTestReplyToken(), wake: noWake)
        #expect(dropped != nil)
        dropped = nil
        #expect(mailbox.replyBackstopCount == 1)
        #expect(mailbox.outstandingReplies == 2, "the backstop's reply isn't counted until its take")
        limitHolds("dropped unspent")
        #expect(mailbox.removeAll() == [.reply(.ended(.released))])
        #expect(mailbox.outstandingReplies == 1)
        limitHolds("the backstop's reply taken")
        limited?.cancel()
        let again = mailbox.reserveReply(for: nextTestReplyToken(), wake: noWake)
        #expect(again != nil, "control: the limited credit's slot came back")
        again?.cancel()
        #expect(mailbox.outstandingReplies == 0)
    }

    /// Mutant: decide the wake without the span's closing check.
    @Test("gm7: a guaranteed post owns the wake on the ordinary post's predicate")
    func wakePredicate() {
        let mailbox = TurnMailbox<MixedMail>(capacity: 2)
        func posts(_ n: Int) -> Bool { mailbox.appendGuaranteed(.designated(.ended(n))) }
        #expect(posts(1), "empty, no span checking: this post owns the wake")
        #expect(!posts(2), "not empty")
        _ = mailbox.removeHead(atOrBelow: mailbox.watermark)
        _ = mailbox.removeHead(atOrBelow: mailbox.watermark)
        #expect(!posts(3), "a span removed mail and owes its closing check")
        #expect(mailbox.closeCheck(), "the closing check sees the post it owes")
        _ = mailbox.removeAll()
        #expect(posts(4), "empty again after the close")
    }

    /// Cut 1 answers a session's end from this step when the land has ended. Mutant: drop a
    /// guaranteed post to an ended core.
    @Test("gm10: guaranteed mail posted after the core ended is stepped, once")
    func postAfterTheEnd() async throws {
        let a = await MailboxActor.started()
        let mailbox = try #require(a.mailbox)
        await a.send(.control([.endAll]))
        a.post(guaranteed: MailNote("ended"))
        await a.drained()
        #expect(await a.log == ["mail ended"])
        #expect(mailbox.isEmpty)
    }

    /// A control, with no mutant: the record's key doesn't know a mail's class.
    @Test("gm8: a recorded run with guaranteed mail replays")
    func replays() async {
        let run = await MailReplayTests.liveThenReplay(mailboxCapacity: 2) { a, on in
            if on, let mailbox = a.mailbox {
                for n in 1 ... 6 { _ = mailbox.appendGuaranteed(MailNote("g\(n)")) }
            }
            await a.send(.script([.log("e1"), .take]))
        }
        #expect(run.live == ["mail g1", "mail g2", "e1", "took g3 g4 g5 g6"])
        #expect(run.replayed == run.live)
        #expect(run.diverged.isEmpty, "\(run.diverged)")
    }
}
