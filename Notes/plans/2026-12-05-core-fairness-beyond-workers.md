# Turn core fairness beyond effect workers (#1076)

**Status:** plan only, for review. Code starts after K2-3 (#700) merges: `TurnCore` and `TurnActor` are shared with it.

**Issue:** #1076. #1074 (PR C) added a fixed yield budget for chains of effect workers: one in every `TurnCore.launchYieldBudget` (64) workers launched through `TurnActor.launch` and `launchGate` runs `await Task.yield()` before its effect. Review r5 on #1074 named three core loops that reschedule themselves with no worker (issuecomment-7428821892). A read of the driver for this plan found a fourth, inside one segment (§2, path E). The maintainer's direction (issuecomment-7428048747): the core fixes the loop with a safe default, the host sets the policy, and there is an opt-out. #954's checklist carries this as D16 and, for path E, D19.

**Base:** `main` at 3c728337. "TAc" is `Sources/SwiftStateTurns/TurnActor.swift`, "TC" `Sources/SwiftStateTurns/TurnCore.swift`, "KM" `Sources/SwiftStateTree/Runtime/KeeperMachine.swift`, "LLT" `Sources/SwiftStateTree/Runtime/LiveLandTurns.swift`.

Solutions consulted: `2026-12-05-never-suspending-effect-chains-hold-a-pool-thread.md` (#1074's entry, scoped to worker chains).

## 1. The problem

A job that the core schedules onto its own actor's executor, and whose step schedules the next such job, never gives the thread back. #1076's probe (Code-1, strict pool of one thread) measured it: a launch-shaped chain ran 2,063,762 steps in 1 s while an unrelated actor got 0 pings and a 200 ms timer never fired. A hop to a second actor and back didn't help (0 pings). `Task.yield()` every step did (52,398 pings), at about 4× the cost per step, so it has to be amortized by a budget. #1074 measured N = 64 keeping a bystander at about 63 % of the unyielding chain's rate. `Task.yield` is a scheduling opportunity, not a guaranteed hand-off: the claim is what the strict-pool probes show, not a runtime guarantee.

## 2. The paths

The driver's entry points, from the LSP's symbol list of TAc (`documentSymbol`) and a read of each.

| Path | How it reschedules | Can it starve the pool? | Covered today | Production use at 3c728337 |
|---|---|---|---|---|
| **A** effect and gate workers | `launch` / `launchGate` (TAc:1095, :1118): a `Task` on the actor's executor runs `perform`, then `complete` steps, and the step launches the next | yes, if `perform` returns without suspending | **yes**, `launchYieldBudget` 64 (TC:494, `takesLaunchYield` TAc:1086) | the keeper's sync follow-ups (`makeStagedSyncFollowUps`), #1074's chain |
| **B1** `.afterBatch` follow-up | a step arms a follow-up `.afterBatch` (`Turn.followUp`, Turn.swift:245); the segment's end calls `scheduleContinuation` (TAc:712, `Task { self.continueBatch() }`), whose segment steps it; its step arms the next | yes: a chain of continuation jobs on the same executor, the probe's "same actor" row | no | none: no `.afterBatch` in `Sources/SwiftStateTree`, `SwiftStateTreeTransport` or `SwiftStateTreeNIO` (grep) |
| **B2** parked inputs past the release cap | a segment that releases `maxReleasesPerBatch` parked inputs schedules a continuation for the rest (TAc:885–893). Parked inputs come from outside (a `.normal` input behind a held key) or from `turn.queue` (Turn.swift:202), which makes an unheld key releasable at once (Turn.swift:207–209) | only if it feeds itself: a step that `turn.queue`s its own successor. With outside producers only, the set is finite on one thread (the producers can't run while the chain holds it), and on a wide pool it is load, not a loop | no | `turn.queue(.inputDrainDue, behind: .land)` at KM:829, :836, :893, :1376, :2316, each guarded by `!drainWasScheduled` or `scheduleInputDrain()`'s edge: it queues once per drain scheduling, never from the drain's own step |
| **C** due-now timers | the core's one sleeper (`startSleeper`, TAc:658) is a detached task: `await clock.sleep(until:)`, then `await actor.timerWoke`, which steps at most `maxFiresPerWake` (64, TC:477) due entries and returns the next instant. `SystemTurnClock.sleep(until:)` returns without suspending for an instant already past (SystemTurnClock.swift:26–28). A step that arms a timer at `turn.now`, or a periodic timer that skips ahead with `max(instant + period, now)` while behind, makes the loop hop with no sleep | yes: the sleeper hops onto the actor and back each round, the probe's "hop" row | no | the freeze's deadline (KM:1340, `freezeDeadline` = `now + timeout`, KM:1344–1346, armed only for `timeout > .zero`, KM:1331); the keeper's tick and sync loops are `Task`s with `safeTaskSleep`, not core timers (LLT:328–365) |
| **D** self-fed mail | `post` from `flush` to its own core: the post that finds the mailbox empty schedules `Task { await self.mailboxWoke() }` (TAc:161–165); a segment also takes mail posted during it, up to the entry's mail budget, then schedules a remainder wake (TAc:931–938) | yes: a chain of wake jobs | no | none: the keeper's machine has no mailbox (`Mail` is `Never`; #732's `LandFailureMailbox` stands in until #700); `TurnsMailboxBench` is a benchmark |
| **E** own-core sends inside one segment | `send` (or a query) made from `flush` while the core is in a segment is queued (`submit`, TAc:345–350: `if core.borrows < 0 || core.inSegment { core.queued.push(…) }`), and `runSegment`'s loop pops `core.queued` with no cap (TAc:879–885; only parked releases count against `maxReleasesPerBatch`). A `flush` that sends to its own core on every step loops inside **one synchronous segment** | yes, on **any** pool: the actor's job never ends, so nothing else on that actor steps, and its thread is held. No `Task.yield` can help inside a synchronous loop | no | the keeper's `flush` sends `.drainStart` to its own core on `.drainStarting` (LLT:666–683), which is emitted once per land: `drainRequested` is set before the emit and never cleared (KM:2404–2406, KeeperModel.swift:225–228) |

**So:** paths B1, B2 (self-fed), C, D and E can starve a pool with any adopter whose machine feeds them, and E can stall its own actor on any pool. No production adopter at 3c728337 feeds any of them; the production uses are each edge-triggered or a positive delay, as cited. The risk this plan closes is a future machine or port (#954's flows, B2 of #546, a test fake) that does, which is how #1074's starvation came: three test fakes, not production code.

**Why B2 needs no budget of its own.** B2 reaches the executor through one door: the release cap's continuation, `scheduleContinuation` (TAc:885–893), the same site as B1. Fed from outside, it is finite: on one thread the producers can't run while the continuation chain holds it, so the chain ends when the parked set does; on a wider pool more parked inputs are load, which the release cap already spreads over jobs. Fed by itself (a step that `turn.queue`s its successor), it is a chain of continuation jobs, `maxReleasesPerBatch` releases each, and §3.1's counter at `scheduleContinuation` bounds it with no B2-specific code. P2 checks that claim twice: red before the fix, green with only §3.1.

## 3. The design

The core keeps the mechanism, because only it can tell a job it scheduled for itself from outside work. The budget stays a count of self-scheduled hops, not a measure of whether a hop suspended: the same rule as #1074's, one yield per N.

### 3.1 One budget for the core's own jobs: A, B1, B2, D

The four paths A, B1, B2 and D reschedule through the same kind of job: a `Task` the core creates on its actor's executor (`launch`, `launchGate`, `scheduleContinuation`, the mailbox's wake and remainder wake). **One per-core counter**, `selfHopsSinceYield` (renaming `launchesSinceYield`), counts every such job. Every `budget`-th job runs `await Task.yield()` before its work, as `launch` does today:

```swift
// scheduleContinuation, after the existing guard
let yields = takesSelfHopYield()
Task { if yields { await Task.yield() }; self.continueBatch() }
```

Why one counter, not one per path: a chain can alternate paths (a worker's completion arms an `.afterBatch` follow-up whose step launches a worker). Per-path counters bound each path but let an alternating chain take up to (number of paths) × N hops between yields; one counter bounds every mix at N. The cost on a path that never chains is the same as today's launches: one increment per job.

The continuation's `Task.yield` is placed before `continueBatch` reads anything, so, as Review r5 on #1074 found for workers, only immutable values cross it, and `continueBatch` reads the core's current state when it runs. The mailbox wake already tolerates an empty mailbox (`emptyMailboxWakes`).

### 3.2 The sleeper's own budget: C

The sleeper is a detached task, not a job on the actor, so the shared counter doesn't see it. It counts its own rounds that didn't sleep: when `clock.sleep(until:)` returned without the clock moving past the target's wait (the target was already due when the round began), the round counts; a round that slept resets the count. Every `budget`-th unslept round runs `await Task.yield()` before its hop to `timerWoke`. It needs no core state: the count is a local of the sleeper's loop (TAc:667–674). Same constant as §3.1.

### 3.3 A step budget per segment: E (D19)

Inside a segment, `runSegment` pops `core.queued` until it's empty. **A per-segment budget of queued steps**, `maxQueuedStepsPerSegment` (default 256), ends the segment early: past it, the segment schedules a continuation (`scheduleContinuation`) and stops popping. `continueBatch` then pops `core.queued` first, under a fresh budget. Every continuation counts in §3.1's counter, so a flush that sends to its own core on every step becomes a chain of continuation jobs that yields every 64.

Two rules this needs, each with a test:
- **Order.** Today a `send` that arrives when the core isn't in a segment steps at once (`submit`, TAc:351–361), bypassing `core.queued`. Once a capped segment can leave `core.queued` non-empty with no segment running, an outside send would overtake the queued inputs. `submit` must queue behind a non-empty `core.queued` and let the pending continuation step it in order. (P7.)
- **What counts.** Only steps of `core.queued` count: sends made while a segment runs, from `flush`, from a step (`borrows < 0`) or from a collaborator called in `flush`. Parked releases keep `maxReleasesPerBatch`; mail keeps the entry's mail budget; due follow-ups keep their own rule.

Queries made from `flush` answer in place (TAc:105–115) and add no queued step; a query whose answer emits outputs that `flush` answers with another query is a synchronous recursion through `drainProducts`, not a queue. It is the adopter's to avoid; the plan names it and leaves it (§5, Q2).

### 3.4 The policy, the opt-out and the executor

The maintainer's direction: the core fixes the loop, the host sets the policy.
- **Step 1 (this plan's code):** the mechanism with fixed defaults, `package` constants as `launchYieldBudget` is today: the hop budget 64, the sleeper's 64, the segment's 256.
- **Step 2 (a follow-up in this issue):** a public `TurnCore.Fairness` value (`hopBudget`, `segmentStepBudget`; `nil` for "unconstrained", Tokio's `task::unconstrained`) passed to `TurnCore`'s initializer with the defaults above, and a host setting on `NIOLandHostConfiguration` that reaches the keeper's core and the adapter's (#546 B1). Its Public API section in the PR names the initializer's new defaulted parameter (source-compatible).
- **A custom `SerialExecutor` that owns the drain policy** (Akka's dispatcher `throughput`): rejected here. An executor sees jobs, not which of them the core scheduled for itself, so it can't tell a self-feeding chain from a busy actor; `LandExecutorHost` stays as it is. It can come back as a separate design if a host needs per-executor throughput.

### 3.5 The source-side choice (D7)

#1076's last comment asks every follow-up to say when it runs (`.now`, `.nextTick`, `.after(delay)`), with deferral as the default for re-checks. That belongs to #954's chain API (D7). This plan is the backstop that holds when a source gets it wrong.

## 4. Order

After K2-3 merges, one pull request, one commit each:
1. The failing-first tests from P1–P5 move into `Tests/SwiftStateTurnsTests` as real tests (red on one thread at this commit, marked with the plan's link in their doc).
2. §3.1: the shared counter at the four job sites.
3. §3.2: the sleeper's count.
4. §3.3: the segment budget, with the order rule and its test.
5. The solutions entry `2026-12-05-never-suspending-effect-chains-hold-a-pool-thread.md` gains the paths beyond workers (or a new entry for path E: "a send to the actor's own core from flush loops inside one segment").

Step 2 of §3.4 is a later pull request in this issue.

**Tests:**
- the five probes, each alone, on one thread (`taskset -c 0` on Linux, `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS) and on the default pool;
- a cadence test per site with literal counts (127 hops give one yield, 128 give two), as `LaunchYieldTests` does;
- the order test (P7);
- `swift test` and the turn core's benches unchanged in output.

**Mutants** (cloud): the counter not incremented at `scheduleContinuation`; at the mailbox wake; the sleeper's count never reaching the budget; the segment budget `Int.max`; `submit` not queueing behind `core.queued` (the order test fails).

**Performance:** `TurnsBench` and `TurnsMailboxBench` A/B (instructions), base and change in one container from the pinned image. The added cost is one increment per self-scheduled job and one compare per queued step; a regression above max(0.5 %, 3 × base's spread) stops for the maintainer.

## 5. #954's checklist

| Row | This plan |
|---|---|
| D1–D6 | Not applicable: no flow, no join path. |
| D7 | Related, not handled here: the scheduling choice at the source is #954's chain API (§3.5); this is the backstop. |
| D8 | **Handled:** `continueBatch`, `.afterBatch`, due-now timer wakes and self-fed mail are covered by §3.1 and §3.2, not only `launch`/`launchGate`. |
| D9 | **Handled in two steps:** fixed defaults now; the host policy and the opt-out in §3.4's step 2. The custom executor is rejected with its reason. |
| D10 | Not applicable: no port condition changes. (P7 of #546's plan showed `keepsEvents` is always false after a commit on main.) |
| D11 | **Handled:** each path has a failing-first test and a cadence test with literal counts; the yield counters stay test-visible (`launchYieldsForTesting` grows into a per-site count). |
| D12 | **Handled:** every test runs on one thread and on the default pool. |
| D13 | Not applicable: no waits. |
| D14 | **Answered:** replay keeps step order. A yield moves no step: it delays a job whose segment then runs as before. §3.3's capped segment moves the rest of `core.queued` into a continuation, whose entry takes mail first (TAc:212–235), so live mail can step between the two halves; replay serves mail by ordinal (#756), so it follows the live order it recorded. The keeper's core has no mailbox yet. |
| D15 | Not applicable. |
| D16 | **Handled:** every self-rescheduling path in the core suspends or yields within a bound: A and B1, B2, D by the shared hop budget (64), C by the sleeper's (64), E by the segment's step budget (256) and then the hop budget. |
| D17, D18 | Not applicable: no port condition, no nested core. |
| D19 | **Handled, §3.3:** a per-segment budget of queued steps, spilling into a continuation, with `submit` queueing behind a non-empty queue so order holds. |

## 6. Risks

- **The order rule (§3.3) changes `submit`'s fast path.** A send to an idle core with an empty queue still steps at once; only a non-empty queue sends it behind. Tests that assert "steps now when idle" keep passing; a test that relied on an outside send overtaking a capped segment's leftovers can't exist today (nothing caps it).
- **A yield isn't a hand-off.** The probes measure the bystander's progress on one thread; the claim stays "offers the thread back".
- **The sleeper's "didn't sleep" test.** Reading the clock before and after `sleep(until:)` costs two clock reads per round; the round is already a hop to the actor, so it's small. A `TestClock` that returns at once for every target counts every round as unslept: tests that drive many due timers on the test clock see yields, which change no order.

## Probes

Environment: reading at 3c728337 (`git show`/`grep`, the LSP's `documentSymbol` on TAc, macOS). P1–P5 go to the Linux cloud worker with this plan.

- **P1–P5 (pending, cloud): failing-first, one per path.** `Notes/plans/2026-12-05-core-fairness-probes.swift`, self-contained (nothing from the test target's `Support/`). A chain on a turn core reschedules itself through one path: P1 B1 (`.afterBatch`), P2 B2 (`turn.queue` behind its own unheld key), P3 C (a timer at `turn.now`), P4 D (mail its `flush` posts to its own core), P5 E (a send its `flush` makes to its own core). A detached task sends `.stop` 20 ms after the chain's first step. Fair: the chain ends `.stop`. Starved: it ends at its cap of 150,000 steps. **The cap is the hang bound**: a starved thread can't run a timer that would end the test, so the chain ends itself, answers its `.start` caller and the case fails with its step count; the suite's one-minute `.timeLimit` is the second bound. Each path runs alone (`--filter CoreFairnessProbe/<path>`), under `taskset -c 0` and on the default pool, 3 runs each, every run printing one `P1076 via=… stopped=… steps=… elapsed=…` line. Expected before the fix: P1–P4 end `.cap` on one thread; P5 ends `.cap` on every pool. A path that ends `.stop` on one thread before the fix is not a starvation path, and the plan drops its fix. After the fix (step 1 of §4 moves these into the tests), all five end `.stop`; P2 green with §3.1 alone is the evidence for "B2 needs no budget of its own".
- **P6 (verified, read): production uses none of B1, B2 (self-fed), C, D, E as a loop.** §2's last column, each cite read: no `.afterBatch` in the three production modules (grep, no hit); `turn.queue` at KM:829, :836, :893 (`if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }`), :1376 and :2316 (`if scheduleInputDrain() { … }`); the only core timer `turn.timer(at: Self.freezeDeadline(turn.now, timeout), …)` at KM:1340 behind `guard timeout > .zero` (KM:1331); the keeper's loops `loopTick` (LLT:328) and `loopSync` with `safeTaskSleep` (LLT:347, :350); the keeper's `flush` sends `.drainStart` (LLT:666–683) once, after `drainRequested = true` (KM:2404), which nothing clears (KeeperModel.swift:225–228: "never cleared"). The other `TurnActor` adopters in `Sources` are `TurnsBench` and `TurnsMailboxBench`, benchmarks.
- **P7 (verified, read): an outside send steps before queued inputs once a segment can end with a queue.** `submit` (TAc:343–362): `if core.borrows < 0 || core.inSegment { core.queued.push(…); return }`, else `beginEntry(); admit(input, …); if core.rt.dirty { runSegment() }`: it admits at once, ahead of anything still in `core.queued`. Today no segment ends with `core.queued` non-empty (the loop pops it to empty, TAc:879–885), so the bypass is safe; §3.3 makes it unsafe, hence the order rule.
- **P8 (verified, from the issue and #1074): the yield's effect and cost.** #1076's comment 7428048747 (Code-1's strict-pool probe: 2,063,762 steps and 0 pings without a yield, 496,454 steps and 52,398 pings with a yield every step, 0 pings with an actor hop) and `launchYieldBudget`'s doc (TC:486–494: N = 64 kept a bystander at about 63 % of the unyielding rate).

## Questions

- **Q1 (maintainer):** one shared hop budget for A, B1, B2 and D (recommended, §3.1), or one per path in `maxFiresPerWake`'s shape (Review r5's alternative)?
- **Q2:** a query from `flush` whose answer makes `flush` query again is synchronous recursion through `drainProducts`, which no budget can turn into a yield without changing `query`'s "answers in place". Leave it to adopters with a debug depth check (recommended), or make `drainProducts` cap the depth and defer the rest?
