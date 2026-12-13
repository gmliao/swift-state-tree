// #546 D0 (plan `Notes/plans/2026-12-13-d0-credited-mail.md`): credited mail. A credit reserves
// a slot past the mailbox's ordinary capacity, so its post can't be refused; the credited mail
// is FIFO with ordinary mail by post order, counted apart, and released when dropped unspent.

import Foundation
import SwiftStateTurns
import Testing

private let noWake: @Sendable () -> Void = {}

@Suite("#546 D0: credited mail in the mailbox", .timeLimit(.minutes(1)))
struct MailCreditTests {
    @Test("d1: past creditLimit a reservation answers nil; a dropped credit gives its slot back")
    func reservationIsBounded() {
        let mailbox = TurnMailbox<Int>(capacity: 2, creditLimit: 2)
        var a = mailbox.reserve(wake: noWake)
        let b = mailbox.reserve(wake: noWake)
        #expect(a != nil && b != nil)
        #expect(mailbox.reserve(wake: noWake) == nil, "a third credit past the limit")
        a = nil
        #expect(mailbox.reserve(wake: noWake) != nil, "the dropped credit's slot wasn't given back")
        _ = b
    }

    @Test("d2: with the ordinary slots full, a credit still posts; an ordinary post still refuses")
    func creditPostsPastAFullMailbox() throws {
        let mailbox = TurnMailbox<Int>(capacity: 2, creditLimit: 1)
        _ = mailbox.append(1)
        _ = mailbox.append(2)
        #expect(mailbox.append(3) == nil, "control: the ordinary slots are full")
        let credit = try #require(mailbox.reserve(wake: noWake))
        credit.post(10)
        #expect(mailbox.append(4) == nil, "a credited mail freed an ordinary slot")
        #expect(mailbox.creditCountsForTesting == (2, 0, 1))
        #expect(mailbox.removeAll() == [1, 2, 10])
        #expect(mailbox.creditCountsForTesting == (0, 0, 0))
    }

    @Test("d3: credited mail is FIFO with ordinary mail by its post, not its reservation")
    func creditedMailKeepsPostOrder() throws {
        let mailbox = TurnMailbox<String>(capacity: 4, creditLimit: 1)
        let x = try #require(mailbox.reserve(wake: noWake))
        _ = mailbox.append("A")
        x.post("X")
        _ = mailbox.append("C")
        var taken: [String] = []
        while let mail = mailbox.removeHead(atOrBelow: mailbox.watermark) { taken.append(mail) }
        _ = mailbox.closeCheck()
        #expect(taken == ["A", "X", "C"])
        #expect(mailbox.watermark == 3, "three consecutive sequence numbers")
    }

    @Test("d9: a credit dropped unspent, as by a task cancelled before its post, releases its reservation")
    func droppedCreditReleases() async throws {
        let mailbox = TurnMailbox<Int>(capacity: 1, creditLimit: 1)
        let credit = try #require(mailbox.reserve(wake: noWake))
        let task = Task { [credit] in
            try await Task.sleep(for: .seconds(3600)) // wall-clock: cancelled before it starts; the row waits on the task's end, not on time
            credit.post(1)
        }
        task.cancel()
        _ = await task.result
        #expect(mailbox.creditCountsForTesting.reservedUnspent == 1, "control: this test still holds it")
        _ = consume credit
        #expect(mailbox.creditCountsForTesting == (0, 0, 0))
        #expect(mailbox.reserve(wake: noWake) != nil)
    }

    @Test("d10: a spent credit counts against the limit until its mail is taken")
    func spentCreditCountsUntilTaken() throws {
        let mailbox = TurnMailbox<Int>(capacity: 1, creditLimit: 1)
        try #require(mailbox.reserve(wake: noWake)).post(1)
        #expect(mailbox.reserve(wake: noWake) == nil, "the limit was released at the spend")
        #expect(mailbox.removeHead(atOrBelow: mailbox.watermark) == 1)
        _ = mailbox.closeCheck()
        #expect(mailbox.reserve(wake: noWake) != nil)
    }

    @Test("d11: the ring wraps on its physical slot count with mixed classes (C=2, K=1)", arguments: [false, true])
    func wrappedMixedRing(takeAll: Bool) throws {
        let mailbox = TurnMailbox<String>(capacity: 2, creditLimit: 1)
        #expect(mailbox.slotCountForTesting == 3)
        _ = mailbox.append("A")
        _ = mailbox.append("B")
        #expect(mailbox.removeHead(atOrBelow: mailbox.watermark) == "A")
        try #require(mailbox.reserve(wake: noWake)).post("X")
        _ = mailbox.append("C")
        if takeAll {
            #expect(mailbox.removeAll() == ["B", "X", "C"])
        } else {
            var taken: [String] = []
            while let mail = mailbox.removeHead(atOrBelow: mailbox.watermark) { taken.append(mail) }
            #expect(taken == ["B", "X", "C"])
        }
        _ = mailbox.closeCheck()
        #expect(mailbox.creditCountsForTesting == (0, 0, 0))
        #expect(mailbox.heldMailForTesting == 0)
    }

    @Test("d12: two credits, one spent and one dropped concurrently, leave the counts at zero")
    func concurrentSpendAndDrop() throws {
        let mailbox = TurnMailbox<Int>(capacity: 1, creditLimit: 2)
        for round in 0 ..< 2_000 {
            let spender = CreditBox(try #require(mailbox.reserve(wake: noWake)))
            let dropped = CreditBox(try #require(mailbox.reserve(wake: noWake)))
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                if i == 0 { spender.take()?.post(round) } else { _ = dropped.take() }
            }
            #expect(mailbox.creditCountsForTesting == (0, 0, 1), "round \(round)")
            #expect(mailbox.removeAll() == [round])
            #expect(mailbox.creditCountsForTesting == (0, 0, 0), "round \(round)")
        }
    }

    @Test("d2/d4: the core steps credited mail in post order; past the entry's budget it waits for the next entry")
    func coreStepsCreditedMailAtTheNextEntry() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 2, mailCreditLimit: 1)
        let mailbox = try #require(a.mailbox)
        // Filled without a wake: the ordinary slots are full when the credit posts.
        _ = mailbox.append(MailNote("o1"))
        _ = mailbox.append(MailNote("o2"))
        try #require(a.reserveMail()).post(MailNote("X", then: [.note("X stepped")]))
        // The entry takes its budget, two mails; X steps at the remainder wake.
        await a.send(.script([.log("entry")]))
        await a.fixture.reach("flushed X stepped")
        #expect(await a.log == ["mail o1", "mail o2", "entry", "mail X"])
    }

    @Test("d5: a credited mail stored while the ordinary slots were full records and replays without divergence")
    func creditedMailReplays() async throws {
        let run = await MailReplayTests.liveThenReplay(mailboxCapacity: 2, mailCreditLimit: 1) { a, on in
            if on, let mailbox = a.mailbox {
                _ = mailbox.append(MailNote("o1"))
                _ = mailbox.append(MailNote("o2"))
                a.reserveMail()?.post(MailNote("X", then: [.note("X stepped")]))
            }
            await a.send(.script([.log("entry"), .take]))
            await a.send(.script([.log("second"), .take]))
        }
        #expect(run.live.contains("mail X") || run.live.contains("took X"), "\(run.live)")
        #expect(run.replayed == run.live, "live \(run.live), replayed \(run.replayed)")
        #expect(run.diverged.isEmpty, "\(run.diverged)")
    }

    @Test("d4b: an in-step take consumes credited mail past the entry's budget")
    func inStepTakeConsumesCreditedMail() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 2, mailCreditLimit: 1)
        let mailbox = try #require(a.mailbox)
        _ = mailbox.append(MailNote("o1"))
        _ = mailbox.append(MailNote("o2"))
        try #require(a.reserveMail()).post(MailNote("X"))
        await a.send(.script([.log("entry"), .take]))
        #expect(await a.log == ["mail o1", "mail o2", "entry", "took X"])
        #expect(mailbox.creditCountsForTesting == (0, 0, 0))
    }

    @Test("e: a credited post owns the wake on the ordinary post's predicate")
    func creditedPostWakePredicate() throws {
        let wakes = WakeCount()
        let mailbox = TurnMailbox<Int>(capacity: 2, creditLimit: 4)
        // Empty, no span checking: this post owns the wake.
        try #require(mailbox.reserve(wake: wakes.closure)).post(1)
        #expect(wakes.count == 1)
        // Not empty: no wake.
        try #require(mailbox.reserve(wake: wakes.closure)).post(2)
        #expect(wakes.count == 1)
        // A span removed mail and owes its closing check: no wake.
        _ = mailbox.removeHead(atOrBelow: mailbox.watermark)
        _ = mailbox.removeHead(atOrBelow: mailbox.watermark)
        try #require(mailbox.reserve(wake: wakes.closure)).post(3)
        #expect(wakes.count == 1)
        #expect(mailbox.closeCheck(), "the closing check sees the post it owes")
        _ = mailbox.removeAll()
        // After the close, empty again: the post owns the wake.
        try #require(mailbox.reserve(wake: wakes.closure)).post(4)
        #expect(wakes.count == 2)
    }

    @Test("d13: a credit keeps its actor alive while unspent; its post is stepped after the actor's owner let go")
    func outstandingCreditKeepsTheActor() async throws {
        var actor: MailboxActor? = await MailboxActor.started(mailboxCapacity: 1, mailCreditLimit: 1)
        let fixture = try #require(actor?.fixture)
        let credit = try #require(actor?.reserveMail())
        weak let held = actor
        actor = nil
        #expect(held != nil, "the outstanding credit didn't keep the actor")
        credit.post(MailNote("late", then: [.note("late stepped")]))
        await fixture.reach("flushed late stepped")
    }

    @Test("d13b: an unspent credit dropped after the actor's owner let go reclaims its slot and frees the actor")
    func droppedCreditFreesTheActor() async throws {
        var actor: MailboxActor? = await MailboxActor.started(mailboxCapacity: 1, mailCreditLimit: 1)
        let mailbox = try #require(actor?.mailbox)
        var credit = actor?.reserveMail()
        weak let held = actor
        _ = await actor?.log
        actor = nil
        #expect(held != nil, "control: the credit holds the actor")
        credit = nil
        _ = credit
        #expect(held == nil, "the dropped credit kept the actor")
        #expect(mailbox.creditCountsForTesting == (0, 0, 0))
    }

    @Test("Two actors: each credit posts to the mailbox it was reserved from")
    func creditsStayWithTheirMailbox() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 1, mailCreditLimit: 1)
        let b = await MailboxActor.started(mailboxCapacity: 1, mailCreditLimit: 1)
        let fromA = try #require(a.reserveMail())
        #expect(b.mailbox.map { $0.creditCountsForTesting == (0, 0, 0) } == true)
        fromA.post(MailNote("A's", then: [.note("A's stepped")]))
        await a.fixture.reach("flushed A's stepped")
        #expect(await b.log.isEmpty)
        #expect(b.reserveMail() != nil, "A's credit took B's slot")
    }

    @Test("f: during replay a credited post is stored, not stepped, and stays counted (a replay core never goes live)")
    func creditedPostDuringReplayIsStored() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 1, mailCreditLimit: 1, replay: [])
        let mailbox = try #require(a.mailbox)
        try #require(a.reserveMail()).post(MailNote("X"))
        await a.send(.script([.log("replayed")]))
        await a.finishReplay()
        #expect(await a.log == ["replayed"], "a replay stepped physical mail")
        #expect(mailbox.creditCountsForTesting == (0, 0, 1))
        #expect(a.reserveMail() == nil, "the stored credited mail stopped counting")
    }

    #if DEBUG
    /// d8: on the cloud only (an exit test; the dev Mac runs no trap probes).
    @Test("d8: a second post of one credit stops the process")
    func secondPostTraps() async {
        await #expect(processExitsWith: .failure) {
            let mailbox = TurnMailbox<Int>(capacity: 1, creditLimit: 1)
            let credit = mailbox.reserve(wake: {})!
            credit.post(1)
            credit.post(2)
        }
    }
    #endif
}

private final class WakeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
    var closure: @Sendable () -> Void { { [self] in bump() } }
}

/// Hands one credit to whichever thread takes it first.
private final class CreditBox: @unchecked Sendable {
    private let lock = NSLock()
    private var credit: MailCredit<Int>?
    init(_ credit: MailCredit<Int>) { self.credit = credit }
    func take() -> MailCredit<Int>? { lock.withLock { defer { credit = nil }; return credit } }
}
