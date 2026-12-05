import Foundation
import SwiftStateTree
import SwiftStateTurns
import Testing

/// #1076's failing-first tests (plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md`,
/// § Order step 1). Red at this commit, by design: the core has no yield on these paths yet, and
/// no step tripwire. The fix (§3.1–§3.3) turns them green; it waits for the plan's GO.
@Suite("Turn core: loops that reschedule themselves without a worker give the thread back (#1076)", .timeLimit(.minutes(1)))
struct CoreFairnessTests {
    /// Ends a chain that the stop never reached, so a starved run ends in bounded time instead of
    /// holding its thread for good. Small enough for a debug build to reach well inside the limit.
    static let cap = 150_000

    /// The per-entry step budget the plan sets as F3's default (§3.3, `maxStepsPerEntry`), unless
    /// step 0's measurement raises it. A literal, not the core's constant: the core has none yet.
    static let entryBudget = 1_048_576

    /// A chain cap above the budget: a core without the tripwire runs the loop to it.
    static let pastTheBudget = entryBudget + 51_424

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

    /// E, E2 and E3 loop inside one actor entry: no yield can help, and before the tripwire
    /// nothing ends them but the fixture's own cap. The rule (§3.3): a live entry runs at most
    /// the budget's steps. Red here: the loop runs past the budget to `pastTheBudget`.
    ///
    /// The tripwire's action is Q2's (halt the core, or stop the process), behind one switch.
    /// Under a1 (halt) this test reads the halt as it stands: the chain stops at the budget.
    /// Under a2 (stop the process) it moves to an exit test on Linux, debug and release, with
    /// the diagnostic's text, when the fix lands.
    @Test("A loop inside one entry stops at the per-entry step budget",
          arguments: [SelfChainMachine.Via.selfSend, .selfQuery, .abandonLoop])
    func loopInsideOneEntryStopsAtTheBudget(via: SelfChainMachine.Via) async {
        let chain = SelfChainActor()
        // Answered either way: with the chain's steps, or (a halted core) with an error.
        let run = Task { _ = try? await chain.sendAndWait(.start(cap: Self.pastTheBudget, via: via), cancellation: .cancelsCall); return true }
        guard await settled(run) else { return }
        let steps = await chain.steps
        #expect(steps <= Self.entryBudget, "\(via): one entry ran \(steps) steps, past the budget of \(Self.entryBudget)")
    }
}
