---
title: "A chain of the core's own jobs that never suspends holds a pool thread; a fake that never clears makes one"
module: SwiftStateTurns
date: 2026-12-05
problem_type: bug_class
component: turn-core-effect-launch
symptoms:
  - "many hold-based tests time out together at about 20 s on a 3-CPU runner"
  - "passes on main at 2 CPUs, fails on the branch at 2 CPUs"
  - "a deadline timer never fires while a land is busy"
  - "hangs under LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 or taskset -c 0"
  - "a timer started beside a self-rescheduling chain (afterBatch follow-ups, a parked queue, a due-now timer, self-posted mail) never stops it"
root_cause: core_own_job_reschedules_without_suspension_on_one_actor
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
  - "#1093"
  - "Notes/solutions/2026-11-11-cpu-bound-tests-starve-the-cooperative-pool.md"
---

**Problem.** After the switch to the turn core (#1074), the `macos (6.4.3)` job (3 CPUs) failed: about 25 tests that wait on a hold timed out together. On the cloud, main passed at 2 CPUs and the branch failed 43 tests at 2 CPUs.

**Root cause.** Three test transports reported a condition that never cleared: joins waiting for a sync, or events kept after every phase. The core staged a sync follow-up at each step's end, and its effect returned at once. Its result stepped the core, and the step launched the next effect. Nothing in that chain suspends, so the actor's executor runs it job after job and never gives its thread back. A probe on a one-thread pool (Apple Swift 6.4.2) showed that an unrelated actor and a 200 ms timer never ran beside such a chain. Hopping through a second actor at each step didn't change that: an actor hop is not a suspension that frees the thread. `await Task.yield()` in the chain did free it. Each live chain held one cooperative thread, and the parallel tests' chains held them all.

**Fix.**
- The fakes now behave like the real adapter: a joins wait clears on the next committed phase, and a chain that is meant to be endless has a bound that the test reports.
- The core yields on its own jobs (#1074 for workers, #1076 for the rest). Every job the core schedules for itself takes one charge, at its start on the actor, from one counter per core: an effect worker or a follow-up gate (at its task's first statement), a continuation (`continueBatch`), a mailbox wake at the edge or for the remainder, and the sleeper's hop (`timerWokeJob`). Every `TurnCore.ownJobYieldBudget` (64) charges, that job yields there, before it reads anything. That is the shape of Tokio's coop budget and Erlang's reductions. `Task.yield` only offers the thread back: it is a scheduling opportunity. The evidence that it works is the stop tests run on one thread, in two environments: one-CPU Linux (`taskset -c 0`), and macOS's strict one-thread pool (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`). Without the yield they fail in both. With the count kept and the `await` deleted, all four paths capped on one-CPU Linux (#1094's mutant run). On the default pool, B1 and C passed before the fix too, so CI's wall-clock stop tests (`CoreFairnessTests`, `LaunchYieldTests.timerRunsBesideTheChain`) are a regression guard, not that evidence. The counted tests pin where each charge lands and how many yields it takes; a yield whose count is taken but whose `await` is gone passes them.
- **Charge where the job runs, by the job itself.** #1074's first shape charged a worker when it was created; #1076's first draft did the same for every site, and its budget's charge could land on the detached sleeper's start, off the actor, where a yield frees nothing: a chain that restarts the sleeper each step could then never yield on the actor. A charge taken by the job, on the actor, in the order the jobs run, bounds every mix of sites at one budget. A worker's return is the same job resuming and takes no charge, so a burst of returns is bounded by the workers in flight, not by the budget.
- **One counter, not one per site.** A chain can alternate sites (a worker whose result arms an `.afterBatch` follow-up whose step restarts the sleeper), and per-site counters let it run up to (sites × budget) jobs between yields.
- **Not covered: loops inside one entry** (a send, a query or an abandonment that the actor's own flush feeds back, E to E3 of #1076's plan). No yield between jobs reaches them; they are #1088's. **Known limit: self-posted mail on a strict one-thread pool** (#1093). Every self-post made while the entry still checks the mailbox finds it empty and schedules an edge wake, so such a chain floods the global and actor queues with about one wake per step (149,999 wakes, 131,307 empty, in a 150,000-step chain). The yield frees the thread, but a stop sent beside the chain waits behind that backlog, and on macOS's strict one-thread pool it reached the actor only after the chain's cap. On one-CPU Linux (`taskset -c 0`) and on the default pool it stops in time.

**Prevention.**
- A fake's condition must clear the way the production one does (after the phase, after one read). Never return `true` from a computed property that the core polls after each step.
- A new self-scheduled job site (a `Task` the core creates for its own work) goes through `ownJob` or charges at its task's first statement on the actor, and gets a cadence test with literal counts (127 charges → 1 yield, 128 → 2) that also counts its own starts, so the test shows it reached the site.
- Run a suite that spins up lands on one thread when it fails only on small runners. A hang there points to a chain that doesn't suspend, not to a slow test. The two platforms differ: Linux's one CPU still time-slices threads, and macOS's strict pool runs one thread only.
  - macOS: `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`.
  - Linux: a run of the suite alone (`--filter`) under `taskset -c 0` is a one-thread witness. A full-suite run there isn't: corelibs' workqueue monitor adds workers when a thread blocks, so another test's block widens the pool (#1077 saw 4–23 workers on CPU 0).
- Kill the run with its whole process group. A plain `timeout` leaks `swiftpm-testing-helper` processes.
- A test that blocks its thread on a semaphore, or spins actor calls, also needs more than one thread. Such a test is a different finding from a core chain: check it against main.
- To keep such a test off the pool (#1085): run the side that blocks on a Foundation `Thread`, not a `Task.detached`. Outside a task, `$hook.withValue` binds the task-local for that thread, and `Task.cancel()` runs the cancellation handler on the calling thread. Only the blocking that is inherent (a synchronous hook inside the job) stays on the pool, and the test's doc says it needs two threads. Bound the thread's waits (a 10 s semaphore wait, a `defer` that signals) so it can't outlive the test. A loop of actor calls yields between calls (`await Task.yield()`, annotated `// wall-clock:`).
