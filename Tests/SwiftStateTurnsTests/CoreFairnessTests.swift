import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

/// #1076's tests (plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md`, § Order): the
/// paths B1 to D give the thread back, and each job site yields on its cadence. The loops inside
/// one entry (E, E2, E3) are #1088's.
@Suite("Turn core: loops that reschedule themselves without a worker give the thread back (#1076)", .timeLimit(.minutes(1)))
struct CoreFairnessTests {
    /// Ends a chain that the stop never reached, so a starved run ends in bounded time instead of
    /// holding its thread for good. Small enough for a debug build to reach well inside the limit.
    static let cap = 150_000

    /// Meaningful on a pool of one thread (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS,
    /// `taskset -c 0` on Linux, where one CPU can still time-slice a second worker; plan § Probes,
    /// run 2), as `LaunchYieldTests.timerRunsBesideTheChain` is. The stop comes from a timer
    /// that a task starts once the chain has stepped, as in the probe: without a yield on the
    /// path, the chain holds the only thread, the timer's task never runs, and the chain ends at
    /// its cap. A stopper that sent at once was green on one CPU before the fix (plan § Order,
    /// step 1), so the timer is the shape under test. It can't be red on a wider pool: there the
    /// timer's task has a thread of its own, and the actor serves the stop between the chain's
    /// jobs.
    @Test("A timer started beside a self-rescheduling chain stops it before the chain's cap",
          arguments: [SelfChainMachine.Via.afterBatch, .selfQueue, .dueTimer, .selfMail])
    func stopStepsBesideTheChain(via: SelfChainMachine.Via) async {
        let chain = SelfChainActor()
        let run = Task { (try? await chain.sendAndWait(.start(cap: Self.cap, via: via), cancellation: .cancelsCall)) != nil }
        let timer = Task.detached {
            guard await chain.started.wait() else { return }
            // wall-clock: the timer is the task under test; it only has to fire while the chain runs
            do { try await safeTaskSleep(for: .milliseconds(20)) } catch { return }
            await chain.send(SelfChainMachine.Input.stop)
        }
        // The timer ends on every exit: a failing run doesn't leave it parked or sending.
        defer { timer.cancel() }
        guard await settled(run) else {
            Issue.record("\(via): the chain's start was refused or never answered")
            return
        }
        let steps = await chain.steps
        #expect(await chain.stopped == .stop, "\(via): the chain ran \(steps) steps to its cap; the timer never ran beside it")
        #expect(steps > 0)
    }

    /// The continuation's cadence (plan §3.1), on B1's chain: each step arms an `.afterBatch`
    /// follow-up, so a chain of `cap` steps runs `cap - 1` continuation jobs and no other charged
    /// job. 127 charges give one yield and 128 give two. Literal counts, as `LaunchYieldTests`.
    @Test("One in every 64 continuations yields: 127 give 1 yield, 128 give 2",
          arguments: [(cap: 128, yields: 1), (cap: 129, yields: 2)])
    func continuationsYieldPerBudget(expected: (cap: Int, yields: Int)) async {
        let chain = SelfChainActor()
        guard await bounded({ (try? await chain.sendAndWait(.start(cap: expected.cap, via: .afterBatch), cancellation: .cancelsCall)) != nil }) else {
            Issue.record("the chain never ended"); return
        }
        #expect(await chain.steps == expected.cap)
        // The site behind the chain (S-3): its steps arrived through `continueBatch`.
        #expect(await chain.continuationJobs == expected.cap - 1)
        #expect(await chain.selfHopYields == expected.yields)
    }

    /// The sleeper's cadence (plan §3.2), on C's chain: each step arms a timer at `turn.now`, so a
    /// chain of `cap` steps makes `cap - 1` wakes, none of which sleeps. 127 wakes give one yield
    /// and 128 give two. The sleeper's start is charged to the shared counter once, which yields
    /// nothing.
    @Test("One in every 64 sleeper wakes yields, slept or not: 127 give 1 yield, 128 give 2",
          arguments: [(cap: 128, yields: 1), (cap: 129, yields: 2)])
    func sleeperWakesYieldPerBudget(expected: (cap: Int, yields: Int)) async {
        let chain = SelfChainActor()
        guard await bounded({ (try? await chain.sendAndWait(.start(cap: expected.cap, via: .dueTimer), cancellation: .cancelsCall)) != nil }) else {
            Issue.record("the chain never ended"); return
        }
        #expect(await chain.steps == expected.cap)
        #expect(await chain.sleeperYields == expected.yields)
        #expect(await chain.selfHopYields == 0)
    }
}
