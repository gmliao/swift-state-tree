import Foundation
import Synchronization
import Testing
@testable import SwiftStateTurns

// #1743: a settle waiter is checked after the same entry's owed hand-off, not before it.
//
// The settle check used to run at the segment's end (`finishWaiters`) and at a clean step's end
// (`TurnCore.leaveStep`), before the entry's `runOwed`. A command that begins host work then left
// the caller with "settled, host work at rest" while that work was open. Now `checkSettleWaiters`
// itself returns while owed commands are staged and while its core hands a non-empty list off
// (a per-core mark), and `handOffOwed` re-checks after the last command (its three callers: an
// entry's end, a preempting entry's begin, a deferred batch's rerun). The quiescence check keeps
// its place: a command can't change what it counts (0a C5).
//
// Mutants: drop the staged-owed return (red: the host-work rows, `handOffWithAWaiter`,
// `cleanStepAfterOwingStep`); drop the hand-off mark (red: the two-command rows); use the
// domain's shared `runningOwed` as the mark (red: `siblingCommandEndsWork`, at its hang bound);
// drop the re-check in `handOffOwed` (red: every row whose waiter is answered only after a
// hand-off hangs to its bound). `handOffOwed` asserts the core is clean at every non-empty
// hand-off (no mutant: a stated invariant). The batch-rerun and preempted rows pin the order on
// paths where other code already gives it; they guard nothing of this fix.

@Suite("#1743: a settle and the same entry's owed hand-off", .timeLimit(.minutes(2)), .serialized)
struct SettleAfterHandoffTests {
    // MARK: Red first (before the fix: settledWhileWorkOpen=true on both)

    @Test("unbound: a hand-off that begins host work keeps a settle that waits for host work at rest")
    func unboundHostWork() async throws {
        let a = OwedActor()
        await a.openOnSettleRegistration()
        await a.armHostWorkInRunOwed()
        let settled = Task { await a.settle { $0.machine.steps >= 1 && $0.hostWork.isAtRest ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.send(.script([.owe("x")]))
        #expect(await a.handOffHostWorkOpen, "the hand-off didn't begin its host work")
        #expect(await a.waitersAtHandOff == ["settle=1 quiescence=0"], "the settle was answered before the hand-off")
        await a.endHandOffHostWork()
        #expect(await raceHangBound(settled) == .success("settled"), "the settle wasn't answered once the host work ended")
    }

    @Test("bound: a hand-off that begins host work keeps a settle that waits for host work at rest")
    func boundHostWork() async throws {
        let a = OwedMember(TurnDomain())
        await a.openOnSettleRegistration()
        await a.armHostWorkInRunOwed()
        let settled = Task { await a.settle { $0.machine.steps >= 1 && $0.hostWork.isAtRest ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.send(.script([.owe("x")]))
        #expect(await a.handOffHostWorkOpen, "the hand-off didn't begin its host work")
        #expect(await a.waitersAtHandOff == ["settle=1 quiescence=0"], "the settle was answered before the hand-off")
        await a.endHandOffHostWork()
        #expect(await raceHangBound(settled) == .success("settled"), "the settle wasn't answered once the host work ended")
    }

    // MARK: No check in the middle of a hand-off

    @Test("unbound: two owed commands, the first begins A's work and the second B's: a settle that waits for B at rest isn't answered between them")
    func twoCommandsUnbound() async throws {
        let a = OwedActor()
        await a.openOnSettleRegistration()
        let b = await a.category("B")
        let settled = Task { await a.settle { $0.machine.steps >= 1 && $0.hostWork[b].busy == 0 ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.send(.script([.owe("begin:A"), .owe("begin:B")]))
        #expect(await a.settleWaiterCount == 1, "the settle was answered between the two commands")
        await a.endWork("B")
        #expect(await raceHangBound(settled) == .success("settled"), "the settle wasn't answered once B's work ended")
        await a.endWork("A")
    }

    @Test("bound: two owed commands, the first begins A's work and the second B's: a settle that waits for B at rest isn't answered between them")
    func twoCommandsBound() async throws {
        let a = OwedMember(TurnDomain())
        await a.openOnSettleRegistration()
        let b = await a.category("B")
        let settled = Task { await a.settle { $0.machine.steps >= 1 && $0.hostWork[b].busy == 0 ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.send(.script([.owe("begin:A"), .owe("begin:B")]))
        #expect(await a.settleWaiterCount == 1, "the settle was answered between the two commands")
        await a.endWork("B")
        #expect(await raceHangBound(settled) == .success("settled"), "the settle wasn't answered once B's work ended")
        await a.endWork("A")
    }

    /// The mark is set only for a non-empty list: an empty hand-off has no re-check of its own,
    /// so a host work change inside it must check the waiters itself.
    @Test("an empty hand-off that begins host work answers a settle that waits for that work")
    func emptyHandOffBeginsWork() async throws {
        let a = OwedActor()
        await a.openOnSettleRegistration()
        let work = await a.category("A")
        let settled = Task { await a.settle { $0.hostWork[work].busy == 1 ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.beginOnNextEmptyHandOff("A")
        await a.send(.script([]))
        #expect(await raceHangBound(settled) == .success("settled"), "the empty hand-off's host work change checked no waiter")
        await a.endWork("A")
    }

    /// The "handing off" mark is per core (Review): the domain's shared `runningOwed` would skip
    /// X's check while Y hands off, with nothing to re-check X afterwards.
    @Test("two cores in one domain: Y's owed command ends X's host work, and X's settle waiter is answered")
    func siblingCommandEndsWork() async throws {
        let domain = TurnDomain()
        let x = OwedMember(domain), y = OwedMember(domain)
        await y.setWorkPeer(x)
        await x.send(.script([.owe("begin:W")]))
        let w = await x.category("W")
        await x.openOnSettleRegistration()
        let settled = Task { await x.settle { $0.hostWork[w].busy == 0 ? "settled" : nil } }
        guard await x.fixture.reach("registered") else { return }
        #expect(await x.settleWaiterCount == 1, "control: X's waiter was answered with W open")
        await y.send(.script([.owe("endPeer:W")]))
        #expect(await raceHangBound(settled) == .success("settled"), "X's waiter wasn't answered after Y's command ended its work")
    }

    // MARK: The order, on each path that hands off

    @Test("a hand-off with a waiter registered: the check runs after the commands, and its caller resumes after them")
    func handOffWithAWaiter() async throws {
        let a = OwedActor()
        await a.openOnSettleRegistration()
        let fixture = a.fixture
        let answeredBefore = Mutex<Bool?>(nil)
        let settled = Task {
            await a.settle { view in
                guard view.machine.steps >= 1 else { return nil }
                answeredBefore.withLock { $0 = !fixture.isOpen("owed x") }
                return "settled"
            }
        }
        guard await fixture.reach("registered") else { return }
        // No hold: the settle's check and the hand-off both run on this actor, so their order is
        // the core's, and the check reads it. A blocking hold in `runOwed` only parked a pool
        // thread (#1721); on the code before #1755 this row is red without it.
        await a.send(.script([.owe("x")]))
        #expect(await raceHangBound(settled) == .success("settled"))
        #expect(answeredBefore.withLock { $0 } == false, "the settle's check ran before the hand-off")
    }

    @Test("a hand-off that begins nothing still answers the waiter: no lost wake")
    func plainHandOffAnswers() async throws {
        let a = OwedActor()
        await a.openOnSettleRegistration()
        let settled = Task { await a.settle { $0.machine.steps >= 1 ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.send(.script([.owe("x")]))
        #expect(await raceHangBound(settled) == .success("settled"), "no check ran after the hand-off")
        #expect(await a.waitersAtHandOff == ["settle=1 quiescence=0"], "the waiter was answered before the hand-off")
    }

    @Test("a clean step after a step of the same entry that owed: its leaveStep check waits for the hand-off")
    func cleanStepAfterOwingStep() async throws {
        let a = OwedMember(TurnDomain())
        // The timer step owes "timer…" unless its label is "clean"; the take before it steps a
        // mail that owes "mail early", so the clean step leaves with that command staged.
        await a.send(.script([.timer("clean", seconds: 5)]))
        await a.openOnSettleRegistration()
        await a.armHostWorkInRunOwed()
        let settled = Task { await a.settle { $0.machine.steps >= 3 && $0.hostWork.isAtRest ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.postAtNextWake("early")
        a.clock.advance(to: 5)
        guard await a.fixture.reach("owed mail early") else { return }
        #expect(await a.handOffHostWorkOpen, "the hand-off didn't begin its host work")
        #expect(await a.waitersAtHandOff == ["settle=1 quiescence=0"], "the clean step's check answered before the hand-off")
        await a.endHandOffHostWork()
        #expect(await raceHangBound(settled) == .success("settled"))
    }

    /// Pins the order only, not the fix: green without it too. The binding defers both the
    /// rerun segment's `finishWaiters` and the re-check into the delivery, which runs after the
    /// rerun's hand-off, so other code already gives the order here.
    @Test("a deferred batch's rerun: its hand-off re-checks the waiter")
    func batchRerunHandOff() async throws {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await b.openOnSettleRegistration()
        await b.armHostWorkInRunOwed()
        let settled = Task { await b.settle { $0.machine.steps >= 2 && $0.hostWork.isAtRest ? "settled" : nil } }
        guard await b.fixture.reach("registered") else { return }
        // b's nested query publishes "resend" in the domain's batch, whose flush sends to b; the
        // batch closure reruns b's segment, whose step owes "rerun", handed off there.
        await a.outer { b.enter { member in _ = member.query([.note("resend")]) } }
        guard await b.fixture.reach("owed rerun") else { return }
        #expect(await b.handOffHostWorkOpen, "the rerun's hand-off didn't begin its host work")
        #expect(await b.waitersAtHandOff == ["settle=1 quiescence=0"], "the rerun's segment answered before its hand-off")
        await b.endHandOffHostWork()
        #expect(await raceHangBound(settled) == .success("settled"))
    }

    /// Pins the order only, not the fix: green without it too. The inner entry hands the outer
    /// list off inside `leaveStep`'s `binding.finish()`, before that step's own settle line, so
    /// other code already gives the order here.
    @Test("a preempted entry: the hand-off at the inner entry's begin re-checks the waiter")
    func preemptedEntryHandOff() async throws {
        let a = OwedMember(TurnDomain())
        // H-A's timer form: the take steps "mail early" (owes), then the clean timer step's
        // domain callback sends to the same core, an inner entry that hands the outer list off.
        OwedTimerHook.hook = { a.enter { $0.afterDelivery { $0.send(.script([.owe("inner")])) } } }
        defer { OwedTimerHook.hook = nil }
        await a.send(.script([.timer("clean", seconds: 5)]))
        await a.openOnSettleRegistration()
        await a.armHostWorkInRunOwed()
        let settled = Task { await a.settle { $0.machine.steps >= 4 && $0.hostWork.isAtRest ? "settled" : nil } }
        guard await a.fixture.reach("registered") else { return }
        await a.postAtNextWake("early")
        a.clock.advance(to: 5)
        guard await a.fixture.reach("owed inner") else { return }
        #expect(await a.handOffHostWorkOpen, "the preempting hand-off didn't begin its host work")
        await a.endHandOffHostWork()
        #expect(await raceHangBound(settled) == .success("settled"))
    }

    // MARK: The pin: quiescence keeps its place

    @Test("a quiescence waiter still answers at the segment's end when the entry owes")
    func quiescenceKeepsItsPlace() async throws {
        let a = OwedActor()
        await a.send(.script([.timer("t1", seconds: 60)]))
        await a.openOnSettleRegistration()
        let quiet = Task { await a.waitForQuiescence(.timers) }
        guard await a.fixture.reach("registered") else { return }
        // The mail step ends the timer's key and owes "mail endTimer".
        _ = a.post("endTimer")
        guard await a.fixture.reach("owed mail endTimer") else { return }
        #expect(await raceHangBound(quiet) == .success(true))
        #expect(await a.waitersAtHandOff == ["settle=0 quiescence=0"], "the quiescence waiter waited for the hand-off")
    }
}
