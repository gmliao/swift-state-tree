import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

/// #1076's stop tests (plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md`, §4 step 1):
/// a chain that reschedules itself through a job on the actor (B1 to D) gives the thread back, so
/// a timer started beside it stops it before its cap. The loops inside one entry (E, E2, E3) are
/// #1088's.
///
/// Wall-clock tests: they run only with `WALL_CLOCK_TESTS=1`, in a process of their own (CI's
/// wall-clock step), because beside the parallel suite CPU-heavy neighbours can starve them:
///
///     WALL_CLOCK_TESTS=1 swift test --no-parallel --filter CoreFairnessTests/stopStepsBesideTheChain
@Suite(
    "Turn core: a chain that reschedules itself without a worker gives the thread back (#1076)",
    .timeLimit(.minutes(1)),
    .enabled(
        if: ProcessInfo.processInfo.environment["WALL_CLOCK_TESTS"] == "1",
        "WALL_CLOCK_TESTS=1 runs it, in a process of its own"
    )
)
struct CoreFairnessTests {
    /// Ends a chain that the stop never reached, so a starved run ends in bounded time instead of
    /// holding its thread for good. Small enough for a debug build to reach well inside the limit.
    static let cap = 150_000
    /// The stopper's window, from the chain's first committed step.
    static let window: Duration = .milliseconds(20)
    /// The stop's own latency (the stopper's wake, its hop to the actor and its step): a cap this
    /// close after the deadline is inconclusive, not starved. Never the window itself.
    static let grace: Duration = .milliseconds(5)

    /// The stop comes from a task that waits for the chain's first committed step, then sleeps
    /// until the deadline that step published, as in the probe. Without a yield on the path, on a
    /// pool of one thread (`taskset -c 0` on Linux, `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on
    /// macOS) the chain holds the only thread and ends at its cap; on the default pool B2 and D
    /// were red too (plan §4, `1076-red2`). With the per-core budget, D (`selfMail`) still fails
    /// on macOS's strict pool: the stop waits behind the redundant edge wakes the chain's own
    /// posts schedule, which #1093 owns. CI runs these tests on the default pool, where all four
    /// pass.
    @Test("A timer started beside a self-rescheduling chain stops it before the chain's cap",
          arguments: [SelfChainMachine.Via.afterBatch, .selfQueue, .dueTimer, .selfMail])
    func stopStepsBesideTheChain(via: SelfChainMachine.Via) async {
        let chain = SelfChainActor(window: Self.window)
        let run = Task { (try? await chain.sendAndWait(.start(cap: Self.cap, via: via), cancellation: .cancelsCall)) != nil }
        let stopper = Task.detached {
            guard await chain.started.wait(), let deadline = chain.oracle.snapshot.deadline else { return }
            // wall-clock: an absolute deadline, so a stopper descheduled before its sleep still
            // wakes at the recorded instant, not later.
            do { try await safeTaskSleep(until: deadline) } catch { return }
            chain.oracle.noteStopSent()
            await chain.send(SelfChainMachine.Input.stop)
        }
        // The stopper is cancelled and awaited on every exit (a `defer` can't await), so a failing
        // run doesn't leave it parked in its sleep and no task outlives the test. A stopper
        // already past its sleep can still send; that send arrives after the terminal step and
        // changes nothing, and awaiting it keeps it from arriving after the test returned.
        guard await settled(run) else {
            Issue.record("\(via): the chain's start was refused or never answered")
            stopper.cancel()
            _ = await stopper.value
            return
        }
        let steps = await chain.steps
        #expect(steps > 0)
        Self.expectSite(via, await chain.ownJobStarts)
        chain.oracle.verdict("\(via)", stopped: await chain.stopped == .stop, steps: steps, grace: Self.grace)
        stopper.cancel()
        _ = await stopper.value
    }

    /// The run used no site but its path's (plan S-3, D11): the stop is a send, not an own job,
    /// so every own job the core started belongs to the chain. It doesn't require the path's
    /// site to have run: on a loaded runner the stopper can reach the actor before the chain's
    /// first own job starts, and the chain then stops correctly with none.
    /// `OwnJobCadenceTests.stopPathsReachTheirSites` shows each path reaches its site, without a
    /// clock.
    static func expectSite(_ via: SelfChainMachine.Via, _ starts: OwnJobStarts) {
        var others = starts
        switch via {
        case .afterBatch, .selfQueue:
            others.continuations = 0
        case .dueTimer:
            others.timerHops = 0
        case .selfMail:
            others.edgeWakes = 0
            others.remainderWakes = 0
        }
        #expect(others == OwnJobStarts(), "\(via): only its own site: \(starts)")
    }
}
