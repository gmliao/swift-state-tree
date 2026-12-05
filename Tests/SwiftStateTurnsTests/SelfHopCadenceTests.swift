import SwiftStateTurns
import Testing

/// The shared own-job budget's cadence at the sites a chain of B1 and C can't reach in isolation
/// (#1076, plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md` §3.1, §4 Tests): the
/// mailbox's edge wake and remainder wake, each in its own test (S-1), a sleeper replaced every
/// round (S-2), and one counter across sites. Literal counts, as `LaunchYieldTests`: 127 charges
/// give one yield and 128 give two, so a changed budget, a `>` for `>=`, a missing reset, a
/// missing charge or a per-site counter each change a count. Every interleaving is ordered by a
/// gate or an awaited hop, never by time.
@Suite("Turn core: every job the core schedules for itself is charged to one budget (#1076)", .timeLimit(.minutes(1)))
struct SelfHopCadenceTests {
    /// Posts `count` mails one at a time, each to an empty mailbox, so each schedules one edge
    /// wake; the next post waits until that wake's job has taken its mail. No other charged job
    /// runs: one mail per entry never spends the entry's mail budget, so no remainder wake.
    static func postOneAtATime(_ a: MailboxActor, _ count: Int) async -> Bool {
        for n in 1...count {
            _ = a.post(MailNote("M\(n)"))
            guard await a.fixture.reach("wake #\(n)") else { return false }
            // The hook fires at the wake's start; hop onto the actor after the wake's job, so the
            // mail is taken and the next post finds the mailbox empty again.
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
        #expect(a.fixture.count(of: "wake") == expected.wakes)
        #expect(await a.stats.emptyMailboxWakes == 0)
        #expect(await a.selfHopYields == expected.yields)
    }

    /// Two chains of self-posted mail, interleaved so the mailbox never empties when a mail
    /// posts: one edge wake in all (the seed's), and every other wake is a remainder wake, made
    /// when an entry spends its mail budget (8) with mail left. The send's entry takes 8, the
    /// seed's edge wake takes 8 while the first remainder wake is held (the flag keeps it from
    /// making a second), and each remainder wake takes 8: `2n` mails make `(2n - 16) / 8`
    /// remainder wakes. Charges: the edge wake plus the remainder wakes.
    @Test("The remainder wake is charged at creation: 1 edge + 126 remainder wakes give 1 yield, 1 + 127 give 2",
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
        #expect(a.fixture.count(of: "wake") == 1 + expected.remainders)
        #expect(await a.selfHopYields == expected.yields)
    }

    /// One step arms `count` timers, each earlier than the last: each re-arm cancels the sleeper
    /// and starts another, and each start is charged (S-2). The sleepers never wake on the test
    /// clock, so their per-wake count plays no part.
    @Test("A sleeper replaced every round is charged at each start: 127 starts give 1 yield, 128 give 2",
          arguments: [(starts: 127, yields: 1), (starts: 128, yields: 2)])
    func replacedSleepersYieldPerBudget(expected: (starts: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        await a.send(.script(Self.earlierAndEarlierTimers(expected.starts, firstKey: 1)))
        #expect(await a.sleeperStarts == expected.starts)
        #expect(await a.selfHopYields == expected.yields)
    }

    /// One counter across sites, not one per site: 63 edge wakes and then one sleeper start reach
    /// the budget together (Q1, plan §3.1). A per-site counter would give no yield here.
    @Test("The budget is shared across sites: 63 edge wakes and 1 sleeper start give 1 yield; 62 and 1 give 0",
          arguments: [(wakes: 63, yields: 1), (wakes: 62, yields: 0)])
    func sitesShareOneBudget(expected: (wakes: Int, yields: Int)) async {
        let a = await MailboxActor.started()
        guard await Self.postOneAtATime(a, expected.wakes) else { return }
        await a.send(.script(Self.earlierAndEarlierTimers(1, firstKey: 1)))
        #expect(await a.sleeperStarts == 1)
        #expect(await a.selfHopYields == expected.yields)
    }

    /// A chain of `length` mails named `name`1…: each mail's step posts the next, and the last
    /// emits the note "end `name`".
    static func chain(_ name: String, _ length: Int) -> MailOp {
        var then: [MailOp] = [.note("end \(name)")]
        for i in stride(from: length, to: 1, by: -1) { then = [.post("\(name)\(i)", then: then)] }
        return .post("\(name)1", then: then)
    }

    /// Starts `count` keys and arms one timer on each, every one a second earlier than the last,
    /// far past the test clock.
    static func earlierAndEarlierTimers(_ count: Int, firstKey: Int) -> [MailOp] {
        (0..<count).flatMap { i -> [MailOp] in
            let key = firstKey + i
            return [.start(key), .timer("t\(key)", key: key, seconds: 100_000 - Int64(i))]
        }
    }
}
