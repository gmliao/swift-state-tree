import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

@Suite("Turn core: a chain of effects that never suspend gives its thread back (#1074)", .timeLimit(.minutes(1)))
struct LaunchYieldTests {
    /// The cap ends a chain that the timer never got to stop, so a starved run fails in bounded
    /// time instead of holding its thread for good.
    static let cap = 2_000_000

    @Test("Every launchYieldBudget-th launched worker yields before its effect")
    func workersYieldPerBudget() async {
        let chain = LaunchChainActor()
        let budget = TurnCore<LaunchChainMachine>.launchYieldBudget
        #expect(await bounded { await Self.run(chain, cap: budget * 4 + 1) })
        // One launch per step, the start's included: budget * 4 + 1 launches.
        #expect(await chain.steps == budget * 4 + 1)
        #expect(await chain.launchYields == 4)
    }

    /// Meaningful on a pool of one thread (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS,
    /// `taskset -c 0` on Linux): without the yield, the chain holds the only thread, the timer
    /// never fires, and the chain ends at its cap. On a wider pool the timer has a thread of its
    /// own and the check holds either way.
    @Test("A timer started beside a never-suspending chain fires and stops it before its cap")
    func timerRunsBesideTheChain() async {
        let chain = LaunchChainActor()
        let run = Task { await Self.run(chain, cap: Self.cap) }
        // wall-clock: the timer is the task under test; it only has to fire while the chain runs
        let timer = Task.detached {
            try? await safeTaskSleep(for: .milliseconds(20))
            await chain.send(LaunchChainMachine.Input.stop)
        }
        #expect(await settled(run))
        _ = await timer.value
        let steps = await chain.steps
        #expect(await chain.stopped == .stop, "the chain ran \(steps) steps to its cap: the timer never ran beside it")
        #expect(steps > 0, "the timer's stop stepped before the chain started: nothing ran beside it")
    }

    /// Starts the chain and waits for its end (its `.start` caller's answer).
    private static func run(_ chain: LaunchChainActor, cap: Int) async -> Bool {
        (try? await chain.sendAndWait(.start(cap: cap), cancellation: .cancelsCall)) != nil
    }
}
