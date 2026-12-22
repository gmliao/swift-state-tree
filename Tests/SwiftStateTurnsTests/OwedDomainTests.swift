import Synchronization
import Testing
@testable import SwiftStateTurns

// #546 B3-1c 0a: owed commands on domain members, and the traps that guard the hand-off
// (plan `Notes/plans/2026-12-17-owed-commands-runowed.md`, rows R6, R7, R9, R10 deferred, R12).

@Suite("Owed commands on domain members (0a)", .timeLimit(.minutes(2)))
struct OwedDomainTests {
    @Test("R7 / R10 deferred: a nested query's commands are handed off before the domain publishes its outputs")
    func nestedQueryHandsOffBeforeItsOutputs() async {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await a.outer {
            b.enter { member in _ = member.query([.owe("q"), .note("n")]) }
        }
        #expect(await b.handOffs == [["q"]])
        #expect(await b.trace == ["owed [\"q\"]", "flush n"], "the nested entry's outputs were published before its hand-off")
    }

    /// O1: the deferred batch's rerun is an entry for the hand-off. A nested entry's output is
    /// published by the domain's FIFO; its flush sends to the same member, which queues inside
    /// the batch; the closure reruns the segment, and the rerun's step owes. The closure hands
    /// that off after the batch's publishes and before the rerun's own (deferred) outputs.
    /// Mutant M8 (the rerun keeps the old form) leaves "rerun" in the list.
    @Test("R13: a deferred batch's rerun hands its commands off in the batch closure, before the rerun's outputs")
    func deferredBatchRerunHandsOff() async {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await a.outer {
            b.enter { member in _ = member.query([.note("resend")]) }
        }
        #expect(await b.fixture.reach("owed rerun"))
        let trace = await b.trace
        let resend = trace.firstIndex(of: "flush resend"), rerun = trace.firstIndex(of: "owed [\"rerun\"]"), after = trace.firstIndex(of: "flush after")
        #expect(resend != nil && rerun != nil && after != nil, "\(trace)")
        if let resend, let rerun, let after {
            #expect(resend < rerun && rerun < after, "the rerun's hand-off is out of order: \(trace)")
        }
    }

    @Test("R13 empty: a deferred batch's rerun that owes nothing still hands off once, with []")
    func deferredBatchRerunHandsOffEmpty() async {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await a.outer {
            b.enter { member in _ = member.query([.note("resendEmpty")]) }
        }
        #expect(await b.trace.contains("flush after empty"))
        // The nested query's entry, then the rerun's: one hand-off each.
        #expect(await b.handOffs == [[], []])
    }

    @Test("R9 (e): a command posts mail to another member's mailbox: no trap; it steps at that member's next entry")
    func commandPostsToAnotherMember() async {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await b.crossInto(a, post: true)
        await b.send(.script([.owe("first")]))
        #expect(await a.fixture.reach("owed mail from command"))
        #expect(await b.handOffs == [["first"]])
    }

    #if DEBUG
    @Test("R6: a nested send that owes stops a debug build (0a H3); release drops and counts it")
    func nestedSendThatOwesTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let domain = TurnDomain()
            let a = OwedMember(domain), b = OwedMember(domain)
            await a.outer {
                b.enter { member in member.send(.script([.owe("lost")])) }
            }
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a H3"), "\(stderr)")
    }
    #endif

    #if !DEBUG
    /// R6's release half (0a H3): a release build keeps going. The nested send's commands are
    /// dropped, counted in `owedRefused`, and given to the host's `refusedOwed` once; nothing
    /// reaches `runOwed`. The debug half above is an exit test.
    @Test("R6 release: a nested send that owes is refused: counted, given to refusedOwed once, never run")
    func nestedSendThatOwesRefusedInRelease() async {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await a.outer {
            b.enter { member in member.send(.script([.owe("lost")])) }
        }
        #expect(await b.refused == [["lost"]])
        #expect(await b.owedRefusedCount == 1)
        #expect(await b.handOffs.allSatisfy { !$0.contains("lost") }, "a refused command reached runOwed")
    }
    #endif

    #if DEBUG
    // The C5 rows check a debug assertion: a release build has no check (the flag isn't read).
    @Test("R9 (a): a command that sends to its own core stops a debug build (0a C5)")
    func commandEntersOwnCoreTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let actor = OwedActor()
            await actor.setHookAction(.sendSelf)
            await actor.send(.script([.owe("a")]))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a C5"), "\(stderr)")
    }

    @Test("R9 (c): a command that sends to another member of its domain stops a debug build (0a C5)")
    func commandEntersAnotherMemberTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let domain = TurnDomain()
            let a = OwedMember(domain), b = OwedMember(domain)
            await b.crossInto(a)
            await b.send(.script([.owe("y")]))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a C5"), "\(stderr)")
    }


    @Test("R9 (b): a command that sends to the borrowed outer core of a nested entry stops a debug build (0a C5)")
    func commandEntersBorrowedOuterTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let domain = TurnDomain()
            let a = OwedMember(domain), b = OwedMember(domain)
            // The outer core is mid-step: its `submit` takes the queued path, before any entry.
            await b.onNextCommand { a.enter { $0.send(.script([.owe("into outer")])) } }
            await a.outer { b.enter { member in _ = member.query([.owe("q")]) } }
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a C5"), "\(stderr)")
    }

    @Test("R9 (f): a command that sends to a member whose machine owes nothing stops a debug build (0a C5)")
    func commandEntersNeverOwingMemberTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let domain = TurnDomain()
            let b = OwedMember(domain), never = NeverOwingMember(domain)
            await b.onNextCommand { never.enter { $0.send(.ping) } }
            await b.send(.script([.owe("y")]))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a C5"), "\(stderr)")
    }

    @Test("R9 (g): a command that queries a core in its segment stops a debug build (0a C5)")
    func commandQueriesCoreInSegmentTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let domain = TurnDomain()
            let a = OwedMember(domain), b = OwedMember(domain)
            await a.setPeer(b)
            // a's output is published in its batch closure, with a's segment flag set; its flush
            // enters b, whose command queries a: the query's in-segment path, before any entry.
            await b.onNextCommand { a.enter { _ = $0.query([.note("x")]) } }
            await a.send(.script([.note("enterPeer")]))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a C5"), "\(stderr)")
    }
    #endif

    /// An optimized build drops the precondition's message (#1742), so there the control carries
    /// the reason: the same child without the stale command exits normally. What release can't
    /// tell apart: this precondition from another trap that only a stale command sets off.
    @Test("R12: an entry that begins with owed commands not handed off stops the process (0a C2)")
    func entryWithStaleListTraps() async {
        await #expect(processExitsWith: .success, "control: the entry stopped the process without a stale command") {
            let actor = OwedActor()
            await actor.send(.script([.owe("a")]))
        }
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let actor = OwedActor()
            await actor.stageOutsideAnyEntry("stale")
            await actor.send(.script([.owe("a")]))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #if DEBUG
        // An optimized build's precondition message is dropped; the trap is the same.
        #expect(stderr.contains("0a C2"), "\(stderr)")
        #endif
    }
}

// MARK: - #1694 MF1: a clean root's queue, and R10's observers

extension OwedDomainTests {
    /// A root step that owes and emits nothing, and arranges a domain callback (`afterDelivery`)
    /// that sends to the same core. `Turn.owe` makes the step run a segment, so the callback
    /// runs inside it: its send queues into the segment and its command joins the entry's one
    /// hand-off. Mutant MF1 (`owe` doesn't mark the step) runs the callback from the clean
    /// step's `leaveStep`: its entry hands "root" off first, then its own, `[["root"],
    /// ["callback"], []]` (before H-A's fix it was the C2 trap).
    @Test("MF1: a clean root step that owes hands its commands off before its domain callback's entry")
    func cleanRootThatOwesHandsOffBeforeCallback() async {
        let domain = TurnDomain()
        let a = OwedMember(domain)
        await a.outer(owing: "root") {
            a.enter { $0.afterDelivery { $0.send(.script([.owe("callback")])) } }
        }
        #expect(await a.handOffs == [["root", "callback"]])
    }

    /// The same callback from a clean root step that owes nothing: the step runs no segment, so
    /// its `leaveStep` runs the callback, whose entry begins while the root's is still open.
    /// The root's hand-off (`[]`) runs first, then the callback's entry and its own.
    @Test("MF1: a clean root step that owes nothing: its hand-off runs before its callback's entry")
    func cleanRootThatOwesNothingHandsOffFirst() async {
        let domain = TurnDomain()
        let a = OwedMember(domain)
        await a.outer {
            a.enter { $0.afterDelivery { $0.send(.script([.owe("callback")])) } }
        }
        // The root's entry is re-opened at the callback's end, so its own end hands off once more.
        let handOffs = await a.handOffs
        #expect(handOffs == [[], ["callback"], []], "\(handOffs)")
    }

    /// The entry preempted by an inner one is re-opened at the inner one's end (#1694 round 2).
    /// A completion's entry steps a clean completion (`.done("clean")`) outside a segment, so its
    /// `leaveStep` runs the domain callback, whose send to the same core is an inner entry: it
    /// hands the completion entry's `[]` off and opens its own. The callback then posts "late".
    /// After the step, `complete` runs its segment, which takes "late" and owes "mail late" for
    /// the completion's entry, re-opened at the inner entry's end, so its own end hands it off.
    /// Mutant (no re-open): "mail late" is stranded and the next entry stops at C2.
    @Test("H1: an entry preempted by an inner one is re-opened, and its later step's commands hand off at its end")
    func preemptedEntryReopens() async {
        let domain = TurnDomain()
        let a = OwedMember(domain)
        await a.cleanCompletion {
            a.enter {
                $0.afterDelivery {
                    $0.send(.script([.owe("inner")]))
                    _ = $0.post("late")
                }
            }
        }
        #expect(await a.fixture.reach("owed mail late"))
        // The send's entry, the completion's hand-off at the preemption, the inner entry's, and
        // the completion's own end. The post's wake may add an empty entry after them.
        let handOffs = await a.handOffs
        #expect(Array(handOffs.prefix(4)) == [[], [], ["inner"], ["mail late"]], "\(handOffs)")
        await a.send(.script([.owe("next")]))
        let commands = await a.handOffs.filter { !$0.isEmpty }
        #expect(commands == [["inner"], ["mail late"], ["next"]], "\(commands)")
    }

    /// H-A (#1694, Review): an entry's take steps a mail that owes ("mail early"); a later clean
    /// step of the same entry, outside a segment (the taken deadline), runs its domain's queue in
    /// `leaveStep`, and a callback there sends to the same core. The inner entry begins while the
    /// outer one is open and owes: the outer one's list is handed off first, in commit order.
    /// Before the fix: the C2 trap. An exit test, so the trap reports as this row.
    @Test("H-A: a timer take's owed mail is handed off before an entry from a later clean step's drain")
    func timerTakeOwesThenCleanStepDrainEnters() async {
        // Not observed: the child's stderr (a trap's message) reaches this run's log.
        await #expect(processExitsWith: .success) {
            let domain = TurnDomain()
            let a = OwedMember(domain)
            OwedTimerHook.hook = { a.enter { $0.afterDelivery { $0.send(.script([.owe("inner")])) } } }
            await a.send(.script([.timer("clean", seconds: 5)]))
            await a.postAtNextWake("early")
            a.clock.advance(to: 5)
            await a.fixture.wait("owed inner")
            let handOffs = await a.handOffs
            precondition(Array(handOffs.prefix(4)) == [[], ["mail early"], ["inner"], []], "H-A timer: \(handOffs)")
        }
    }

    /// H5 at a preemption (#1694, Review on round 3): the order class goes with the segment that
    /// produced the products. The timer entry's take steps "earlyNote", which owes and queues a
    /// send that emits "n"; the take's segment publishes "n" directly (the domain's FIFO is empty:
    /// a drain could start only then). The clean taken deadline's drain then begins the inner
    /// entry, so the outer entry's list is handed off inside the drain, after "n": the direct
    /// order, though `defersDelivery` reads true at that hand-off.
    @Test("H5: a preempted entry's earlier products are published before its hand-off, the inner entry's after")
    func preemptedHandOffFollowsItsDirectProducts() async {
        await #expect(processExitsWith: .success) {
            let domain = TurnDomain()
            let a = OwedMember(domain)
            OwedTimerHook.mailHook = { a.enter { $0.send(.script([.note("n")])) } }
            OwedTimerHook.hook = { a.enter { $0.afterDelivery { $0.send(.script([.owe("inner")])) } } }
            await a.send(.script([.timer("clean", seconds: 5)]))
            await a.postAtNextWake("earlyNote")
            a.clock.advance(to: 5)
            await a.fixture.wait("owed inner")
            let trace = await a.trace
            let n = trace.firstIndex(of: "flush n"), early = trace.firstIndex(of: "owed [\"mail earlyNote\"]"), inner = trace.firstIndex(of: "owed [\"inner\"]")
            precondition(n != nil && early != nil && inner != nil && n! < early! && early! < inner!, "H5 preempted: \(trace)")
        }
    }

    #if DEBUG
    /// H-A's completion form (#1694, Codex): the worker posts "early" before it returns, with the
    /// mailbox's wake held, so the completion's entry takes it; the clean completion step's drain
    /// then sends to the same core.
    @Test("H-A: a completion take's owed mail is handed off before an entry from its clean step's drain")
    func completionTakeOwesThenCleanStepDrainEnters() async {
        await #expect(processExitsWith: .success) {
            let domain = TurnDomain()
            let a = OwedMember(domain)
            a.postBeforeCompletion.withLock { $0 = "early" }
            await a.holdMailWakes()
            await a.cleanCompletion { a.enter { $0.afterDelivery { $0.send(.script([.owe("inner")])) } } }
            await a.fixture.wait("owed inner")
            let handOffs = await a.handOffs
            a.fixture.open("release wakes")
            precondition(Array(handOffs.prefix(4)) == [[], ["mail early"], ["inner"], []], "H-A completion: \(handOffs)")
        }
    }
    #endif

    /// R10 (P3's observers, plan rows 171-176): a resumed `sendAndWait` caller's first read sees
    /// the hook's write, from the domain's executor (a caller on another member) and from
    /// outside the domain (this test's task).
    @Test("R10 observers: a resumed caller's first read sees runOwed's write, in the domain and outside it")
    func resumedCallerSeesTheHandOff() async throws {
        let domain = TurnDomain()
        let a = OwedMember(domain), c = OwedMember(domain)
        #expect(await c.waitThenRead(a).last == ["waited"])
        _ = try await a.sendAndWait(.script([.owe("outside"), .reply(2)]), cancellation: .ignoresCancel)
        #expect(await a.handOffs.last == ["outside"])
    }
}
