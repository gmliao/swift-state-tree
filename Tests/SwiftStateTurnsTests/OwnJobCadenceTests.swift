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
        guard await settled(run) else {
            Issue.record("the chain's start was refused or never answered")
            return
        }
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
        // Opened on every exit, so a failing run leaves no wake parked at the gate.
        defer { a.fixture.open("remainder go") }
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
        guard await settled(run) else {
            Issue.record("\(via): the chain's start was refused or never answered")
            return
        }
        #expect(await chain.steps == expected.workers)
        var starts = OwnJobStarts()
        switch via {
        case .effect: starts.workers = expected.workers
        case .followUp: starts.gates = expected.workers
        }
        #expect(await chain.ownJobStarts == starts)
        #expect(await chain.ownJobYields == expected.yields)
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

    /// The same with a sleeper hop for the 64th charge, so the shared counter takes the hop's
    /// charge too.
    @Test("The budget is shared with the sleeper's hops: 63 edge wakes and 1 hop give 1 yield; 62 and 1 give 0",
          arguments: [(wakes: 63, yields: 1), (wakes: 62, yields: 0)])
    func hopsShareTheBudget(expected: (wakes: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        guard await Self.postOneAtATime(a, expected.wakes) else { return }
        a.clock.release(through: 1)
        await a.send(.script([.start(1), .timer("t", key: 1, seconds: 1)]))
        guard await a.fixture.reach("timer wake #1") else { return }
        _ = await a.log
        var starts = OwnJobStarts()
        starts.edgeWakes = expected.wakes
        starts.timerHops = 1
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
    }

    /// The sleeper's hops alone (plan §4, r5 MF-2): one sleeper lifetime, each timer's step arms
    /// the next at the same instant, which the released clock returns at once. An entry armed
    /// during a wake isn't due in it, so each hop fires one timer, and no other own job runs.
    /// The charge is taken on the actor, in `timerWokeJob`: the charge and the yield moved into
    /// the detached sleeper together count none here (killed). The yield moved there alone, with
    /// the charge kept on the actor, counts the same as the real one: no count sees it, only a
    /// one-CPU stop run does.
    @Test("The sleeper's hop is charged on the actor: 127 hops give 1 yield, 128 give 2",
          arguments: [(hops: 127, yields: 1), (hops: 128, yields: 2)])
    func hopsYieldPerBudget(expected: (hops: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        a.clock.release(through: 1)
        await a.send(.script([.start(1), .timerChain("h", key: 1, seconds: 1, from: 1, through: expected.hops)]))
        guard await a.fixture.reach("flushed end h") else { return }
        _ = await a.log
        #expect(await a.log.filter { $0.hasPrefix("ran h") }.count == expected.hops)
        #expect(await a.sleeperStarts == 1)
        var starts = OwnJobStarts()
        starts.timerHops = expected.hops
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
    }

    /// MF-2's pin (plan §4): an actor chain that replaces the sleeper every step. The seed's step
    /// (a send, not an own job) arms a timer and an `.afterBatch` follow-up; each of the `n`
    /// continuations arms an earlier timer, which cancels the sleeper and starts another, and,
    /// before the last, the next follow-up. Every sleep's return is held by its target, which
    /// cancellation doesn't release, so no hop runs until the test opens it. The starts take no
    /// charge: `n` continuations give 1 and 2 yields before the release (a charge at the
    /// sleeper's start gives 3 and 4). Releasing the `n` replaced sleepers makes `n` superseded
    /// hops, each charged: 2n charges, 3 and 4 yields (a hop without its charge stays at 1 and 2).
    @Test("A chain that replaces the sleeper every step: its starts take no charge, its superseded hops do",
          arguments: [(steps: 127, before: 1, after: 3), (steps: 128, before: 2, after: 4)])
    func replacedSleepersChargeOnlyTheirHops(expected: (steps: Int, before: Int, after: Int)) async {
        let a = await MailboxActor.started()
        a.clock.holdEveryReturn()
        let n = expected.steps
        // Targets are 100_000 - k for the k-th arm (the seed's is k = 0); the current sleeper's
        // is the smallest. Its hold is opened at teardown, after the asserts.
        defer { for k in 0...n { a.fixture.open("return deadline \(100_000 - k)") } }
        await a.send(.script([.start(1), .restartChain("r", key: 1, from: 0, through: n)]))
        guard await a.fixture.reach("flushed end r") else { return }
        _ = await a.log
        #expect(await a.sleeperStarts == n + 1)
        var starts = OwnJobStarts()
        starts.continuations = n
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.before)
        for k in 0..<n { a.fixture.open("return deadline \(100_000 - k)") }
        guard await a.fixture.reach("superseded #\(n)") else { return }
        _ = await a.log
        #expect(await a.supersededWakes == n)
        #expect(a.fixture.count(of: "timer wake") == 0)
        starts.timerHops = n
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.after)
    }

    /// A superseded hop that takes charge 64 (plan §4, r5 MF-1): 63 continuations, then one
    /// replaced sleeper's held hop is released. It yields, fires nothing (the generation check
    /// drops it), and leaves the current sleeper as it was.
    @Test("A superseded hop on charge 64 yields once, fires nothing and leaves the current sleeper")
    func supersededHopOnTheBudgetsCharge() async {
        let a = await MailboxActor.started()
        a.clock.holdEveryReturn()
        defer { for k in 0...63 { a.fixture.open("return deadline \(100_000 - k)") } }
        await a.send(.script([.start(1), .restartChain("r", key: 1, from: 0, through: 63)]))
        guard await a.fixture.reach("flushed end r") else { return }
        _ = await a.log
        #expect(await a.ownJobYields == 0)
        let sleepers = await a.sleeperStarts
        // The last sleeper registers its sleep in its own detached task: wait for it before
        // the snapshot, or the snapshot can miss it.
        guard await a.fixture.reach("sleeping deadline \(100_000 - 63) #1") else { return }
        let sleeping = a.clock.sleepingUntil
        #expect(sleeping.contains(.seconds(100_000 - 63)))
        a.fixture.open("return deadline 100000")
        guard await a.fixture.reach("superseded #1") else { return }
        _ = await a.log
        var starts = OwnJobStarts()
        starts.continuations = 63
        starts.timerHops = 1
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == 1)
        #expect(a.fixture.count(of: "timer wake") == 0)
        #expect(await a.log.filter { $0.hasPrefix("timer r") }.isEmpty)
        #expect(await a.sleeperStarts == sleepers)
        #expect(a.clock.sleepingUntil == sleeping)
    }

    /// Hops and continuations mixed: each timer's step arms an `.afterBatch` follow-up, whose step
    /// arms the next timer. `r` rounds run `r` hops and `r - 1` continuations, on one counter:
    /// 64 rounds are 127 charges (1 yield), 65 are 129 (2).
    @Test("Hops and continuations share one budget: 64 rounds give 1 yield, 65 give 2",
          arguments: [(rounds: 64, yields: 1), (rounds: 65, yields: 2)])
    func hopsAndContinuationsMixed(expected: (rounds: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        a.clock.release(through: 1)
        await a.send(.script([.start(1), .mixedChain("m", key: 1, seconds: 1, from: 1, through: expected.rounds)]))
        guard await a.fixture.reach("flushed end m") else { return }
        _ = await a.log
        var starts = OwnJobStarts()
        starts.timerHops = expected.rounds
        starts.continuations = expected.rounds - 1
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
        // One sleeper per round: each hop's entry arms the next timer after the sleeper ended.
        #expect(await a.sleeperStarts == expected.rounds)
    }

    /// Workers and gates share the budget with the other sites: 63 edge wakes, then one worker
    /// (`launch`) or one follow-up gate (`launchGate`) takes the 64th charge. A budget of their
    /// own for workers or for gates would give no yield here.
    @Test("Workers and gates share the budget: 63 edge wakes and 1 worker or gate give 1 yield; 62 and 1 give 0",
          arguments: [true, false], [(wakes: 63, yields: 1), (wakes: 62, yields: 0)])
    func workersShareTheBudget(gate: Bool, expected: (wakes: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        defer { a.fixture.open("gate w") }
        guard await Self.postOneAtATime(a, expected.wakes) else { return }
        await a.send(.script([.start(1), gate ? .arm("f", key: 1, gate: "w") : .request(gate: "w", key: 1)]))
        // The worker is in `perform`: its charge, and any yield, came first.
        guard await a.fixture.reach("at w") else { return }
        _ = await a.log
        var starts = OwnJobStarts()
        starts.edgeWakes = expected.wakes
        if gate { starts.gates = 1 } else { starts.workers = 1 }
        #expect(await a.ownJobStarts == starts)
        #expect(await a.ownJobYields == expected.yields)
    }

    /// The four stop paths' chains, counted instead of timed (plan S-3, D11): each runs to its
    /// cap of 200 steps with no stopper, and its own-job starts show which site carried it. The
    /// wall-clock stop tests (`CoreFairnessTests`) run only with `WALL_CLOCK_TESTS`; this runs in
    /// the parallel suite.
    /// - `afterBatch` (B1): one continuation per step after the first, 199; 3 yields.
    /// - `selfQueue` (B2): the queued successors release 16 per batch (`maxReleasesPerBatch`).
    ///   The start's segment releases the first 16, and each continuation the next 16 of the
    ///   183 left: 12 continuations, under the budget.
    /// - `dueTimer` (C): one sleeper hop per step after the first, 199; 3 yields.
    /// - `selfMail` (D): its wakes (199 edge wakes in the probe runs, #1093's redundant ones)
    ///   can still be queued when the cap's reply returns, so only their sites are pinned.
    @Test("Each stop path's chain reaches its own site: afterBatch and selfQueue continuations, dueTimer hops, selfMail wakes",
          arguments: [SelfChainMachine.Via.afterBatch, .selfQueue, .dueTimer, .selfMail])
    func stopPathsReachTheirSites(via: SelfChainMachine.Via) async {
        let chain = SelfChainActor()
        let cap = 200
        let run = Task { (try? await chain.sendAndWait(.start(cap: cap, via: via), cancellation: .cancelsCall)) != nil }
        guard await settled(run) else {
            Issue.record("\(via): the chain's start was refused or never answered")
            return
        }
        #expect(await chain.steps == cap)
        let starts = await chain.ownJobStarts
        let yields = await chain.ownJobYields
        var expected = OwnJobStarts()
        switch via {
        case .afterBatch:
            expected.continuations = cap - 1
            #expect(yields == 3)
        case .selfQueue:
            expected.continuations = 12
            #expect(yields == 0)
        case .dueTimer:
            expected.timerHops = cap - 1
            #expect(yields == 3)
        case .selfMail:
            // The chain's redundant edge wakes (#1093) may still be queued when the cap's reply
            // returns, so only the sites are pinned: wakes ran, and nothing else did.
            #expect(starts.edgeWakes + starts.remainderWakes > 0, "\(via): \(starts)")
            expected.edgeWakes = starts.edgeWakes
            expected.remainderWakes = starts.remainderWakes
        }
        #expect(starts == expected, "\(via)")
    }

    /// The unit is a job's start, not a return (plan §3.1): 128 workers held in `perform` cost
    /// 128 charges at their starts, and their 128 returns, which step inert results (no mail, no
    /// timers, no follow-ups), cost none. A burst is bounded by the workers in flight, not by the
    /// budget.
    @Test("A burst of 128 worker returns takes no charge: the starts' 2 yields stay 2")
    func returnsAreNotCharged() async {
        let a = await MailboxActor.started()
        let labels = (1...128).map { "b\($0)" }
        // Opened on every exit, so a failing run leaves no worker parked in `perform`.
        defer { for label in labels { a.fixture.open("gate \(label)") } }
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
