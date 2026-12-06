import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

@Suite("Turn core: a chain of effect workers that never suspend gives its thread back (#1074)", .timeLimit(.minutes(1)))
struct LaunchYieldTests {
    /// The cap ends a chain that the timer never got to stop, so a starved run ends in bounded
    /// time instead of holding its thread for good. Small enough for a debug build to reach well
    /// inside the hang bound.
    static let cap = 150_000

    /// The cadence at its boundary, on effect workers (`launch`) and on follow-up gates
    /// (`launchGate`): 127 launches give one yield and 128 give two. Literal counts, not derived
    /// from the budget, so a changed budget, a `>` for `>=`, a missing reset or a reset to 1 each
    /// change a count (Review r5 on #1074).
    @Test("One in every 64 launched workers yields: 127 launches give 1 yield, 128 give 2, on effects and on follow-up gates",
          arguments: [LaunchChainMachine.Via.effect, .followUp], [(launches: 127, yields: 1), (launches: 128, yields: 2)])
    func workersYieldPerBudget(via: LaunchChainMachine.Via, expected: (launches: Int, yields: Int)) async {
        let chain = LaunchChainActor()
        // `cap` steps launch `cap` workers: the start's, then one per step before the last.
        guard await bounded({ await Self.run(chain, cap: expected.launches, via: via) }) else {
            Issue.record("the chain never ended"); return
        }
        #expect(await chain.steps == expected.launches)
        #expect(await chain.ownJobYields == expected.yields)
    }

    /// Meaningful on a pool of one thread: without the yield, the chain holds the only thread,
    /// the timer never runs, and the chain ends at its cap. One thread:
    /// `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS. On Linux, a run of this test alone
    /// (`--filter`) under `taskset -c 0` is a one-thread witness; in the full suite it isn't
    /// (corelibs' workqueue monitor adds workers only for blocked threads, so another test's
    /// block widens the pool, #1077). The stopper waits for the chain's first committed step,
    /// then sleeps until the deadline that step published, and the verdict is #1076's oracle
    /// (`ChainOracle`): stopped passes, a cap past the deadline and its grace is starved,
    /// anything closer is inconclusive.
    ///
    /// A wall-clock test: it runs only with `WALL_CLOCK_TESTS=1`, in a process of its own (CI's
    /// wall-clock step), because beside the parallel suite CPU-heavy neighbours can starve it:
    ///
    ///     WALL_CLOCK_TESTS=1 swift test --no-parallel --filter LaunchYieldTests/timerRunsBesideTheChain
    @Test("A timer armed by a running chain of never-suspending workers fires and stops it before its cap",
          .enabled(
              if: ProcessInfo.processInfo.environment["WALL_CLOCK_TESTS"] == "1",
              "WALL_CLOCK_TESTS=1 runs it, in a process of its own"
          ),
          arguments: [LaunchChainMachine.Via.effect, .followUp])
    func timerRunsBesideTheChain(via: LaunchChainMachine.Via) async {
        let chain = LaunchChainActor(window: CoreFairnessTests.window)
        let run = Task { await Self.run(chain, cap: Self.cap, via: via) }
        let stopper = Task.detached {
            guard await chain.started.wait(), let deadline = chain.oracle.snapshot.deadline else { return }
            // wall-clock: an absolute deadline, so a stopper descheduled before its sleep still
            // wakes at the recorded instant, not later.
            do { try await safeTaskSleep(until: deadline) } catch { return }
            chain.oracle.noteStopSent()
            await chain.send(LaunchChainMachine.Input.stop)
        }
        // The stopper is cancelled on every exit, so a failing run doesn't leave it parked in its
        // sleep. A stopper already past its sleep can still send; that send arrives after the
        // terminal step and changes nothing.
        defer { stopper.cancel() }
        guard await settled(run) else {
            Issue.record("the chain's start was refused or never answered")
            return
        }
        let steps = await chain.steps
        #expect(steps > 0)
        chain.oracle.verdict("\(via)", stopped: await chain.stopped == .stop, steps: steps, grace: CoreFairnessTests.grace)
    }

    /// Starts the chain and waits for its end (its `.start` caller's answer).
    private static func run(_ chain: LaunchChainActor, cap: Int, via: LaunchChainMachine.Via) async -> Bool {
        (try? await chain.sendAndWait(.start(cap: cap, via: via), cancellation: .cancelsCall)) != nil
    }
}
