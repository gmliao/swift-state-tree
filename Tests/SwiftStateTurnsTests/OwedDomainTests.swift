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

    @Test("R9 (e): a command posts mail to another member's mailbox: no trap; it steps at that member's next entry")
    func commandPostsToAnotherMember() async {
        let domain = TurnDomain()
        let a = OwedMember(domain), b = OwedMember(domain)
        await b.crossInto(a, post: true)
        await b.send(.script([.owe("first")]))
        #expect(await a.fixture.reach("owed mail from command"))
        #expect(await b.handOffs == [["first"]])
    }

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

    @Test("R12: an entry that begins with owed commands not handed off stops the process (0a C2)")
    func entryWithStaleListTraps() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let actor = OwedActor()
            await actor.stageOutsideAnyEntry("stale")
            await actor.send(.script([.owe("a")]))
        }
        let stderr = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(stderr.contains("0a C2"), "\(stderr)")
    }
}
