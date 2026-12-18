import Testing
@testable import SwiftStateTurns

// #546 B3-1c 0a: a committed step's owed commands reach the host's `runOwed` once per entry, at
// the entry's end, in commit order (plan `Notes/plans/2026-12-17-owed-commands-runowed.md`).

@Suite("Owed commands (0a)", .timeLimit(.minutes(2)))
struct OwedCommandsTests {
    @Test("R1: a send's entry hands its commands off once, after its outputs are flushed (R10 direct)")
    func sendHandsOffOnceAfterFlush() async {
        let actor = OwedActor()
        await actor.send(.script([.owe("a"), .note("n"), .owe("b")]))
        #expect(await actor.handOffs == [["a", "b"]])
        #expect(await actor.trace == ["flush n", "owed [\"a\", \"b\"]"])
    }

    /// R14: a machine that keeps `Owed == Never` has no hand-off at all: the core's `owes` is a
    /// constant false, so every entry's `endEntryIfOpen` returns at its first line. The existing
    /// suites run on such machines unchanged; the allocation half is SwiftStateTreeAllocationTests
    /// (release, Linux).
    @Test("R14: a Never core owes nothing: its hand-off folds away")
    func neverCoreHasNoHandOff() async {
        #expect(!TurnCore<DemoMachine>.owes)
        #expect(TurnCore<OwedMachine>.owes)
        let actor = DemoActor()
        await actor.send(.echo(1))
        #expect(await actor.snapshot().stats.owedRefused == 0)
    }

    @Test("R1: an entry that owes nothing still hands off once, with []")
    func emptyEntryHandsOffEmpty() async {
        let actor = OwedActor()
        await actor.send(.script([.note("n")]))
        #expect(await actor.handOffs == [[]])
    }

    @Test("R1: a query's entry hands off once; a query from a flush (inside the segment) joins that entry's hand-off")
    func queryHandsOff() async {
        let actor = OwedActor()
        _ = await actor.query([.owe("q")])
        #expect(await actor.handOffs == [["q"]])
    }

    @Test("R1: a completion's entry hands off its own commands")
    func completionHandsOff() async {
        let actor = OwedActor()
        await actor.send(.script([.run("w"), .owe("s")]))
        #expect(await actor.fixture.reach("owed done w"))
        #expect(await actor.handOffs == [["s"], ["done w"]])
    }

    @Test("R1: a mailbox wake hands off the mail step's commands")
    func mailWakeHandsOff() async {
        let actor = OwedActor()
        #expect(actor.post("m"))
        #expect(await actor.fixture.reach("owed mail m"))
        #expect(await actor.handOffs == [["mail m"]])
    }

    @Test("R5: a send refused .closed is an entry: one hand-off, with []")
    func refusedSendHandsOffEmpty() async {
        let actor = OwedActor()
        await actor.send(.script([.close, .owe("c")]))
        await actor.send(.script([.owe("refused")]))
        #expect(await actor.handOffs == [["c"], []])
    }

    @Test("R2: a command reading the owed list in its hook sees it empty")
    func secondTakeIsEmpty() async {
        let actor = OwedActor()
        await actor.setHookAction(.recordOwedList)
        await actor.send(.script([.owe("a")]))
        #expect(await actor.seenInHook == [[]])
    }

    @Test("R17: a command posts mail to its own core: no trap; the mail steps at the next entry, before its own work")
    func commandPostsOwnCore() async {
        let actor = OwedActor()
        await actor.setHookAction(.postOnce(after: ["a"], mail: "from command"))
        await actor.send(.script([.owe("a")]))
        await actor.send(.script([.owe("b")]))
        #expect(await actor.fixture.reach("owed mail from command"))
        #expect(await actor.fixture.reach("owed b"))
        let handed = await actor.handOffs.flatMap { $0 }
        #expect(handed.firstIndex(of: "mail from command")! < handed.firstIndex(of: "b") ?? Int.max)
    }

    @Test("The test machine's own pin: its timer op arms under a live key (Turn.timer ignores a key that isn't live)")
    func testMachineArmsItsTimer() async {
        let actor = OwedActor()
        await actor.send(.script([.timer("t1", seconds: 5)]))
        #expect(await actor.timerArmed("t"))
    }

    @Test("R16: a timer's entry hands off its commands once")
    func timerHandsOff() async {
        let actor = OwedActor()
        await actor.send(.script([.timer("t1", seconds: 5)]))
        actor.clock.advance(to: 5)
        #expect(await actor.fixture.reach("owed timer t1"))
        #expect(await actor.handOffs == [[], ["timer t1"]])
    }

    /// R16 (plan row 181): mail stepped by `timerWoke`'s take closes the head it was taken for.
    /// The take's entry hands off once, before the next deadline's own entry begins.
    @Test("R16: mail taken at a timer wake closes its head: the take hands off once, before the next deadline's entry")
    func timerTakeClosesItsHead() async {
        let actor = OwedActor()
        await actor.send(.script([.timer("t1", seconds: 5), .timer("u1", seconds: 5, key: "u")]))
        await actor.postEndTimerAtNextWake()
        actor.clock.advance(to: 5)
        #expect(await actor.fixture.reach("owed timer u1"))
        #expect(Array(await actor.handOffs.prefix(3)) == [[], ["mail endTimer"], ["timer u1"]])
    }
}
