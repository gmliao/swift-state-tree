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
        #expect(await chain.launchYields == expected.yields)
    }

    /// Meaningful on a pool of one thread: without the yield, the chain holds the only thread,
    /// the timer never runs, and the chain ends at its cap. On a wider pool the timer has a
    /// thread of its own and the check holds either way, so it can't false-fail. One thread:
    /// `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS. On Linux, a run of this test alone
    /// (`--filter`) under `taskset -c 0` is a one-thread witness; in the full suite it isn't
    /// (corelibs' workqueue monitor adds workers only for blocked threads, so another test's
    /// block widens the pool, #1077). The chain itself arms the timer at its first committed
    /// step, so the timer's stop can't step before the chain runs.
    @Test("A timer armed by a running chain of never-suspending workers fires and stops it before its cap",
          arguments: [LaunchChainMachine.Via.effect, .followUp])
    func timerRunsBesideTheChain(via: LaunchChainMachine.Via) async {
        let chain = LaunchChainActor()
        let run = Task { await Self.run(chain, cap: Self.cap, via: via) }
        let timer = Task.detached {
            guard await chain.started.wait() else { return }
            // wall-clock: the timer is the task under test; it only has to fire while the chain runs
            do { try await safeTaskSleep(for: .milliseconds(20)) } catch { return }
            await chain.send(LaunchChainMachine.Input.stop)
        }
        // The timer ends on every exit: a failing run doesn't leave it parked or sending.
        defer { timer.cancel() }
        guard await settled(run) else {
            Issue.record("the chain's start was refused or never answered")
            return
        }
        let steps = await chain.steps
        #expect(await chain.stopped == .stop, "the chain ran \(steps) steps to its cap: the timer never ran beside it")
        #expect(steps > 0)
    }

    /// Starts the chain and waits for its end (its `.start` caller's answer).
    private static func run(_ chain: LaunchChainActor, cap: Int, via: LaunchChainMachine.Via) async -> Bool {
        (try? await chain.sendAndWait(.start(cap: cap, via: via), cancellation: .cancelsCall)) != nil
    }
}
