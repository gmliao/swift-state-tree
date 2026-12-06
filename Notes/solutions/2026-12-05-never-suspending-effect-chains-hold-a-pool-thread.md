---
title: "A chain of effect workers that never suspends holds a pool thread; a fake that never clears makes one"
module: SwiftStateTurns
date: 2026-12-05
problem_type: bug_class
component: turn-core-effect-launch
symptoms:
  - "many hold-based tests time out together at about 20 s on a 3-CPU runner"
  - "passes on main at 2 CPUs, fails on the branch at 2 CPUs"
  - "a deadline timer never fires while a land is busy"
  - "hangs under LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 or taskset -c 0"
root_cause: effect_result_relaunches_without_suspension_on_one_actor
resolution_type: code_fix
severity: high
tags:
  - concurrency
  - cooperative-pool
  - turn-core
  - test-fakes
  - starvation
related:
  - "#1074"
  - "#1076"
  - "Notes/solutions/2026-11-11-cpu-bound-tests-starve-the-cooperative-pool.md"
---

**Problem.** After the switch to the turn core (#1074), the `macos (6.4.3)` job (3 CPUs) failed: about 25 tests that wait on a hold timed out together. On the cloud, main passed at 2 CPUs and the branch failed 43 tests at 2 CPUs.

**Root cause.** Three test transports reported a condition that never cleared: joins waiting for a sync, or events kept after every phase. The core staged a sync follow-up at each step's end, and its effect returned at once. Its result stepped the core, and the step launched the next effect. Nothing in that chain suspends, so the actor's executor runs it job after job and never gives its thread back. A probe on a one-thread pool (Apple Swift 6.4.2) showed that an unrelated actor and a 200 ms timer never ran beside such a chain. Hopping through a second actor at each step didn't change that: an actor hop is not a suspension that frees the thread. `await Task.yield()` in the chain did free it. Each live chain held one cooperative thread, and the parallel tests' chains held them all.

**Fix.**
- The fakes now behave like the real adapter: a joins wait clears on the next committed phase, and a chain that is meant to be endless has a bound that the test reports.
- The core yields on worker chains: one in every `TurnCore.launchYieldBudget` (64) workers launched through `launch` or `launchGate` yields before its effect. That is the shape of Tokio's coop budget and Erlang's reductions. `Task.yield` only offers the thread back: it is a scheduling opportunity, and the evidence that it works is a strict-pool probe. Three other core loops can reschedule with no worker: `continueBatch`, a due-now timer wake and self-fed mail. Those loops are not covered; they belong to #1076, together with a host setting.

**Prevention.**
- A fake's condition must clear the way the production one does (after the phase, after one read). Never return `true` from a computed property that the core polls after each step.
- Run a suite that spins up lands under a one-thread pool when it fails only on small runners. A hang there points to a chain that doesn't suspend, not to a slow test.
  - macOS: `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`.
  - Linux: a run of the suite alone (`--filter`) under `taskset -c 0` is a one-thread witness. A full-suite run there isn't: corelibs' workqueue monitor adds workers when a thread blocks, so another test's block widens the pool (#1077 saw 4–23 workers on CPU 0).
- Kill the run with its whole process group. A plain `timeout` leaks `swiftpm-testing-helper` processes.
- A test that blocks its thread on a semaphore, or spins actor calls, also needs more than one thread. Such a test is a different finding from a core chain: check it against main.
- To keep such a test off the pool (#1085): run the side that blocks on a Foundation `Thread`, not a `Task.detached`. Outside a task, `$hook.withValue` binds the task-local for that thread, and `Task.cancel()` runs the cancellation handler on the calling thread. Only the blocking that is inherent (a synchronous hook inside the job) stays on the pool, and the test's doc says it needs two threads. Bound the thread's waits (a 10 s semaphore wait, a `defer` that signals) so it can't outlive the test. A loop of actor calls yields between calls (`await Task.yield()`, annotated `// wall-clock:`).
