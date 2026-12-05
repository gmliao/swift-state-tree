import SwiftStateTurns
import Testing

/// The core's own-job budget, per site and across sites (#1076, plan
/// `Notes/plans/2026-12-05-core-fairness-beyond-workers.md` §3.1, §4 Tests): every job the core
/// schedules for itself is charged once, at its start on the actor, to one counter per core.
/// Literal counts, as `LaunchYieldTests`: 127 charges give one yield and 128 give two, so a
/// changed budget, a `>` for `>=`, a missing reset, a missing charge or a per-site counter each
/// change a count. Each test also counts its site's job starts, so it shows it reached its site.
/// Every interleaving is ordered by a gate or an awaited hop, never by time.
@Suite("Turn core: every job the core schedules for itself is charged to one budget (#1076)", .timeLimit(.minutes(1)))
struct OwnJobCadenceTests {
    /// B1's chain: each step arms an `.afterBatch` follow-up, so a chain of `cap` steps runs
    /// `cap - 1` continuation jobs and no other own job.
    @Test("A continuation is charged when it runs: 127 continuations give 1 yield, 128 give 2",
          arguments: [(continuations: 127, yields: 1), (continuations: 128, yields: 2)])
    func continuationsYieldPerBudget(expected: (continuations: Int, yields: Int)) async {
        let chain = SelfChainActor()
        let cap = expected.continuations + 1
        let run = Task { (try? await chain.sendAndWait(.start(cap: cap, via: .afterBatch), cancellation: .cancelsCall)) != nil }
        guard await settled(run) else { return }
        #expect(await chain.steps == cap)
        var starts = OwnJobStarts()
        starts.continuations = expected.continuations
        #expect(await chain.ownJobStarts == starts)
        #expect(await chain.ownJobYields == expected.yields)
    }

    /// Posts `count` mails one at a time, each to an empty mailbox, so each schedules one edge
    /// wake; the next post waits until that wake's job has taken its mail. No other own job
    /// runs: one mail per entry never spends the entry's mail budget, so no remainder wake.
    static func postOneAtATime(_ a: MailboxActor, _ count: Int) async -> Bool {
        for n in 1...count {
            _ = a.post(MailNote("M\(n)"))
            guard await a.fixture.reach("wake #\(n)") else { return false }
            // The hook fires inside the wake's job; a hop onto the actor lands after that job, so
            // the mail is taken and the next post finds the mailbox empty again.
            _ = await a.log
        }
        return true
    }

    @Test("The mailbox's edge wake is charged when it runs: 127 wakes give 1 yield, 128 give 2",
          arguments: [(wakes: 127, yields: 1), (wakes: 128, yields: 2)])
    func edgeWakesYieldPerBudget(expected: (wakes: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        guard await Self.postOneAtATime(a, expected.wakes) else { return }
        // One wake per post, each finding its mail.
        #expect(await a.log.filter { $0.hasPrefix("mail ") }.count == expected.wakes)
        #expect(await a.stats.emptyMailboxWakes == 0)
        var starts = OwnJobStarts()
        starts.edgeWakes = expected.wakes
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
    }

    /// Two chains of self-posted mail, interleaved so the mailbox never empties when a mail
    /// posts: one edge wake in all (the seed's), and every other wake is a remainder wake, made
    /// when an entry spends its mail budget (8) with mail left. The send's entry takes 8, the
    /// seed's edge wake takes 8 while the first remainder wake is held (the flag keeps it from
    /// making a second), and each remainder wake takes 8: `2n` mails make `(2n - 16) / 8`
    /// remainder wakes. Charges: the edge wake plus the remainder wakes, so 127 remainder wakes
    /// also show the edge wake's charge (128 charges, 2 yields), which 126 can't.
    @Test("The remainder wake is charged when it runs: 1 edge + 126 remainder wakes give 1 yield, 1 + 127 give 2",
          arguments: [(perChain: 512, remainders: 126, yields: 1), (perChain: 516, remainders: 127, yields: 2)])
    func remainderWakesYieldPerBudget(expected: (perChain: Int, remainders: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        await a.holdRemainderWakes()
        await a.send(.script([Self.chain("A", expected.perChain), Self.chain("B", expected.perChain)]))
        // The seed's edge wake runs while the first remainder wake is held at its gate.
        guard await a.fixture.reach("wake #1"), await a.fixture.reach("remainder #1") else { return }
        _ = await a.log
        a.fixture.open("remainder go")
        guard await a.fixture.reach("flushed end A"), await a.fixture.reach("flushed end B") else { return }
        _ = await a.log
        #expect(await a.log.filter { $0.hasPrefix("mail ") }.count == 2 * expected.perChain)
        #expect(a.fixture.count(of: "remainder") == expected.remainders)
        var starts = OwnJobStarts()
        starts.edgeWakes = 1
        starts.remainderWakes = expected.remainders
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
    }

    /// Effect workers (`launch`) and follow-up gates (`launchGate`), each on its own: a chain of
    /// `n` steps launches `n` workers, each charged at its task's first statement on the actor.
    @Test("A worker is charged when its task starts: 127 give 1 yield, 128 give 2, on effects and on gates",
          arguments: [LaunchChainMachine.Via.effect, .followUp], [(workers: 127, yields: 1), (workers: 128, yields: 2)])
    func workersYieldPerBudget(via: LaunchChainMachine.Via, expected: (workers: Int, yields: Int)) async {
        let chain = LaunchChainActor()
        let run = Task { (try? await chain.sendAndWait(.start(cap: expected.workers, via: via), cancellation: .cancelsCall)) != nil }
        guard await settled(run) else { return }
        #expect(await chain.steps == expected.workers)
        var starts = OwnJobStarts()
        switch via {
        case .effect: starts.workers = expected.workers
        case .followUp: starts.gates = expected.workers
        }
        #expect(await chain.ownJobStarts == starts)
        #expect(await chain.launchYields == expected.yields)
    }

    /// One counter across sites, not one per site: 63 edge wakes and then one continuation reach
    /// the budget together (plan §3.1). Every site stays under 64, so a per-site counter would
    /// give no yield here.
    @Test("The budget is shared across sites: 63 edge wakes and 1 continuation give 1 yield; 62 and 1 give 0",
          arguments: [(wakes: 63, yields: 1), (wakes: 62, yields: 0)])
    func sitesShareOneBudget(expected: (wakes: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        guard await Self.postOneAtATime(a, expected.wakes) else { return }
        await a.send(.script([.start(1), .armAfterBatch("c", key: 1)]))
        guard await a.fixture.reach("job #1") else { return }
        _ = await a.log
        var starts = OwnJobStarts()
        starts.edgeWakes = expected.wakes
        starts.continuations = 1
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
    }

    /// The unit is a job's start, not a return (plan §3.1): 128 workers held in `perform` cost
    /// 128 charges at their starts, and their 128 returns, which step inert results (no mail, no
    /// timers, no follow-ups), cost none. A burst is bounded by the workers in flight, not by the
    /// budget.
    @Test("A burst of 128 worker returns takes no charge: the starts' 2 yields stay 2")
    func returnsAreNotCharged() async {
        let a = await MailboxActor.started()
        let labels = (1...128).map { "b\($0)" }
        await a.send(.script(labels.map { .request(gate: $0, key: 0) }))
        // Every worker is inside `perform` before the gates open.
        for label in labels { guard await a.fixture.reach("at \(label)") else { return } }
        var starts = OwnJobStarts()
        starts.workers = 128
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == 2)
        for label in labels { a.fixture.open("gate \(label)") }
        #expect(await bounded { await a.waitForQuiescence(.requests) })
        #expect(await a.log.filter { $0.hasPrefix("result b") }.count == 128)
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == 2)
    }

    /// A chain of `length` mails named `name`1…: each mail's step posts the next, and the last
    /// emits the note "end `name`".
    static func chain(_ name: String, _ length: Int) -> MailOp {
        .postChain(name, from: 1, through: length)
    }
}
