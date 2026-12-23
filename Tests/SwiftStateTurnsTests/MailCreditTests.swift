// #546 D0 (plan `Notes/plans/2026-12-13-d0-credited-mail.md`): credited mail. A credit reserves
// a slot past the mailbox's ordinary capacity, so its post can't be refused; the credited mail
// is FIFO with ordinary mail by post order, counted apart, and released when dropped unspent.

import Foundation
import SwiftStateTurns
import Testing

private let noWake: @Sendable () -> Void = {}

@Suite("#546 D0: credited mail in the mailbox", .timeLimit(.minutes(2)))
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

    @Test("d12s: a spend and an unspent drop of two credits, released together from two threads, 10 000 times")
    func concurrentSpendAndDropStress() throws {
        let mailbox = TurnMailbox<Int>(capacity: 1, creditLimit: 2)
        for round in 0 ..< 10_000 {
            let spender = CreditBox(try #require(mailbox.reserve(wake: noWake)))
            let dropped = CreditBox(try #require(mailbox.reserve(wake: noWake)))
            // Both threads wait at the barrier, so the spend and the drop's release overlap as
            // closely as two threads can make them (the stress M-D0f runs under TSan).
            let barrier = StartBarrier(parties: 2)
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                barrier.arriveAndWait()
                if i == 0 { spender.take()?.post(round) } else { _ = dropped.take() }
            }
            let queued = mailbox.creditCountsForTesting
            let taken = mailbox.removeAll()
            let after = mailbox.creditCountsForTesting
            guard queued == (0, 0, 1), taken == [round], after == (0, 0, 0) else {
                Issue.record("round \(round): queued \(queued), taken \(taken), after \(after)")
                return
            }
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

    @Test("d5: credited and ordinary mail across a wrapped ring, several checks, an empty and a non-empty take, record and replay")
    func creditedMailReplays() async throws {
        let run = await MailReplayTests.liveThenReplay(mailboxCapacity: 2, mailCreditLimit: 2) { a, on in
            guard on, let mailbox = a.mailbox else {
                await a.send(.script([.log("e1")]))
                await a.send(.script([.log("e2"), .take, .hook, .take]))
                return
            }
            // Wrap the ring (4 physical slots): two mails in and out move its head to slot 2,
            // so o2 and o3 fill slots 2 and 3 and X wraps to slot 0.
            for label in ["w1", "w2"] {
                _ = mailbox.append(MailNote(label))
                _ = mailbox.removeHead(atOrBelow: mailbox.watermark)
                _ = mailbox.closeCheck()
            }
            _ = mailbox.append(MailNote("o2"))
            _ = mailbox.append(MailNote("o3"))
            let credit = try? #require(a.reserveMail())
            credit?.post(MailNote("X"))
            // e1's entry takes o2 and o3 (its budget) over its checks before its dispatch.
            await a.send(.script([.log("e1")]))
            // e2's step: an empty take, then Y (credited) posted and taken.
            let late = a.reserveMail()
            let hook: @Sendable () -> Void = { late?.post(MailNote("Y")) }
            await StepHooks.$duringStep.withValue(hook) {
                await a.send(.script([.log("e2"), .take, .hook, .take]))
            }
        }
        #expect(run.live == ["mail o2", "mail o3", "e1", "mail X", "e2", "took", "took Y"])
        // Two checks' hand-outs before e1's dispatch, X at e2's entry, and e2's empty take
        // advancing the take index: Y is take 1, the empty take 0 recorded nothing.
        #expect(run.record.map(\.key) == [.before(step: 2, index: 0), .before(step: 2, index: 1), .before(step: 4, index: 0), .inside(step: 5, take: 1)])
        #expect(run.record.map { $0.mail.map(\.label) } == [["o2"], ["o3"], ["X"], ["Y"]])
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

    @Test("d14: a spend that doesn't own the wake drops the actor's last reference outside the mailbox's lock")
    func spendDropsTheActorOutsideTheLock() async throws {
        var actor: MailboxActor? = await MailboxActor.started(mailboxCapacity: 2, mailCreditLimit: 2)
        let mailbox = try #require(actor?.mailbox)
        let last = try #require(actor?.reserveMail())
        let kept = try #require(actor?.reserveMail())
        // Not empty, so neither post owns the wake: nothing steps, and each spend drops its wake.
        _ = mailbox.append(MailNote("o"))
        kept.post(MailNote("kept"))
        await actor?.keep(kept)
        _ = consume kept
        weak let held = actor
        actor = nil
        #expect(held != nil, "control: only the credit holds the actor")
        // The spend drops the actor's last reference; its deinit drops the spent credit, whose
        // own deinit takes the mailbox's lock. Under the lock that never returns: bound it.
        #expect(postReturns(within: .seconds(5)) { last.post(MailNote("last")) }, "the spend deadlocked on the mailbox's lock")
        #expect(held == nil)
    }

    @Test("d4c: credited mail past the budget waits out a refill of the ordinary slots, FIFO over two remainder wakes")
    func creditedMailAfterARefill() async throws {
        let a = await MailboxActor.started(mailboxCapacity: 2, mailCreditLimit: 1)
        let mailbox = try #require(a.mailbox)
        let credit = try #require(a.reserveMail())
        _ = mailbox.append(MailNote("A"))
        _ = mailbox.append(MailNote("B"))
        // After the entry takes A and B, its step refills the ordinary slots, then X posts.
        let hook: @Sendable () -> Void = {
            #expect(a.post(MailNote("C")) && a.post(MailNote("D")), "the refill was refused")
            credit.post(MailNote("X", then: [.note("X stepped")]))
        }
        await StepHooks.$duringStep.withValue(hook) { await a.send(.script([.hook])) }
        await a.fixture.reach("flushed X stepped")
        #expect(await a.log.filter { $0.hasPrefix("mail") } == ["mail A", "mail B", "mail C", "mail D", "mail X"])
        #expect(mailbox.creditCountsForTesting == (0, 0, 0))
    }

    @Test("d13c: a spent credit kept after its wake ran holds nothing: the actor goes when its owner lets go")
    func spentCreditHoldsNothing() async throws {
        var actor: MailboxActor? = await MailboxActor.started(mailboxCapacity: 1, mailCreditLimit: 1)
        let fixture = try #require(actor?.fixture)
        let credit = try #require(actor?.reserveMail())
        credit.post(MailNote("one", then: [.note("one stepped")]))
        await fixture.reach("flushed one stepped")
        weak let held = actor
        actor = nil
        // The wake's job may still be ending on the actor: bounded by turns, not time.
        var yields = 0
        while held != nil, yields < 10_000 { await Task.yield(); yields += 1 } // wall-clock: an actor's release has no event to wait on; bounded by yields, not time
        #expect(held == nil, "the spent credit, still kept, holds the actor")
        _ = credit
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

/// Runs `body` on its own thread; whether it returned within `bound` (a hang bound: a
/// deadlocked body fails the row instead of hanging the run, and its thread stays blocked).
private func postReturns(within bound: DispatchTimeInterval, _ body: @escaping @Sendable () -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    Thread { body(); done.signal() }.start()
    // blocking-wait: own thread (released by the Thread it starts; bounded)
    return done.wait(timeout: .now() + bound) == .success
}

private final class WakeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
    var closure: @Sendable () -> Void { { [self] in bump() } }
}

/// Releases its parties together: each waits until all have arrived.
private final class StartBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private var arrived = 0
    private let parties: Int
    init(parties: Int) { self.parties = parties }
    func arriveAndWait() {
        condition.lock()
        arrived += 1
        if arrived == parties { condition.broadcast() } else { while arrived < parties { condition.wait() } }
        condition.unlock()
    }
}

/// Hands one credit to whichever thread takes it first.
private final class CreditBox: @unchecked Sendable {
    private let lock = NSLock()
    private var credit: MailCredit<Int>?
    init(_ credit: MailCredit<Int>) { self.credit = credit }
    func take() -> MailCredit<Int>? { lock.withLock { defer { credit = nil }; return credit } }
}
