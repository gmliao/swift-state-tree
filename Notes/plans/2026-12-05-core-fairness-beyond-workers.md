# Turn core fairness beyond effect workers (#1076)

**Status:** rev 2, plan only, for review. Code starts after K2-3 (#700) merges: `TurnCore` and `TurnActor` are shared with it.

**Rev 2** answers Review r1 (pullrequestreview-6200307373, 8 must-fix, 3 should, 1 nit). The main change: **path E no longer spills** (§3.3, decision F3).
- Rev 1's segment cap left a core between segments with `core.queued` non-empty, a new state. Every entry would have had to redo its contract for it (MF1–MF3), and so would the cross-core seams (MF4) and replay (MF8).
- The one sound shape for a spill is the classic one: one queue, the remainder put back at its head, every entry behind it. That is a redesign of the core's entry contract, for a loop no production adopter makes (P6).
- Rev 2 makes E a **failure with a finite witness** instead: a per-segment step tripwire that counts every step in a segment. It also catches MF5's two synchronous loops, which never leave the segment.
- §3.1 and §3.2 keep their shape. §3.1 says where each job is charged (MF6). §3.2 counts every wake, and the sleeper's start is a charged job (MF7). The probe oracle is redone (MF7). The D-rows are fixed (MF8).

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

Two more entries that create jobs (S1), neither able to feed itself:
- **The cancellation hop.** `sendAndWait`'s `onCancel` schedules `Task { await self.callerCancelled(id) }` (TAc:99–102), one per cancelled caller, from the caller's own task. A step can't cancel a caller's task, so no step creates the next hop.
- **`postForTesting`'s wake** (TAc:171–184), the same empty-to-non-empty wake as `post`, from a test's task. It is path D's site when a test feeds it, and is charged as D's (§3.1).

And two **synchronous** loops inside one segment, with no queued send and no new task (MF5). Like E, no yield can help either:
- **E2, a same-core query loop.** A `flush` that queries its own core answers in place (TAc:105–115); if the answer emits an output that `flush` answers with another query, `drainProducts` flushes it on its next iteration. That loops at constant stack depth, not by recursion.
- **E3, an abandonment loop.** `handleAbandoned` arms an `.afterWork` follow-up, ends its key before the gate launches, and restarts the key. Closing the follow-up queues the next abandonment, which `runSegment` pops (`core.rt.abandoned`, TAc:868–874).

**So:** paths B1, B2 (self-fed), C, D and E can starve a pool with any adopter whose machine feeds them, and E can stall its own actor on any pool. No production adopter at 3c728337 feeds any of them; the production uses are each edge-triggered or a positive delay, as cited. The risk this plan closes is a future machine or port (#954's flows, B2 of #546, a test fake) that does, which is how #1074's starvation came: three test fakes, not production code.

**Why B2 needs no budget of its own.** B2 reaches the executor through one door: the release cap's continuation, `scheduleContinuation` (TAc:885–893), the same site as B1. Fed from outside, it is finite: on one thread the producers can't run while the continuation chain holds it, so the chain ends when the parked set does; on a wider pool more parked inputs are load, which the release cap already spreads over jobs. Fed by itself (a step that `turn.queue`s its successor), it is a chain of continuation jobs, `maxReleasesPerBatch` releases each, and §3.1's counter at `scheduleContinuation` bounds it with no B2-specific code. P2 checks that claim twice: red before the fix, green with only §3.1.

## 3. The design

The core keeps the mechanism, because only it can tell a job it scheduled for itself from outside work. The budget stays a count of self-scheduled hops, not a measure of whether a hop suspended: the same rule as #1074's, one yield attempt per N.

### 3.1 One budget for the core's own jobs: A, B1, B2, D (decision F1)

The four paths A, B1, B2 and D reschedule through the same kind of job: a `Task` the core creates for its actor (`launch`, `launchGate`, `scheduleContinuation`, the mailbox's two wakes), plus the sleeper's start (§3.2). **One per-core counter**, `selfHopsSinceYield` (renaming `launchesSinceYield`), is charged once per such job, and every `budget`-th charge makes that job run `await Task.yield()` before its work. **Where each job is charged** (MF6):

| Job | Created | Charged | Yield placed |
|---|---|---|---|
| effect worker (`launch`) | on the actor | at creation (today's `takesLaunchYield`, TAc:1086) | in the task, before `perform` |
| gate worker (`launchGate`) | on the actor | at creation | in the task, before `perform` |
| continuation (`scheduleContinuation`) | on the actor | at creation | in the task, before `continueBatch` |
| remainder wake (TAc:931–938) | on the actor | at creation | in the task, before `mailboxWoke` |
| empty-to-non-empty wake (`post`, `postForTesting`) | **off the actor** (`post` is `nonisolated`, TAc:161–165) | **at the job's start, on the actor**: `mailboxWoke` charges first, and when due, `await Task.yield()` before taking mail. The counter is actor-owned, so it can't be charged where the task is created without synchronization | at `mailboxWoke`'s start |
| sleeper start (`startSleeper`, TAc:658) | on the actor | at creation | in the detached task, before its first `sleep` |

So the empty-to-non-empty wake is charged when it runs, not when it is created. The bound is on charges, not on tasks in existence. **What the bound says:** between two yield attempts there are at most `budget` charged jobs, for any mix of sites. A yield attempt is a scheduling opportunity, not a guaranteed hand-off.

Why one counter, not one per path: a chain can alternate paths (a worker's completion arms an `.afterBatch` follow-up whose step launches a worker). Per-path counters bound each path but let an alternating chain take up to (number of paths) × N hops between yields; one counter bounds every mix at N. The cost on a path that never chains is the same as today's launches: one increment per job.

The yield is placed before the job reads anything, so, as Review r5 on #1074 found for workers, only immutable values cross it, and the job reads the core's current state when it runs. **No new core state:** a pending continuation or wake exists today between its creation and its run, and other jobs on the actor can run in that window. The yield widens the window; it doesn't create one. In particular, `core.queued` is still empty between segments, so `submit`'s fast path, `query`'s "an idle core flushes before return" (TAc:105–121) and the cross-core seams (#1083's §4.2.1, D18) hold as today (MF4).

### 3.2 The sleeper: every wake counts (decision F2, MF7)

The sleeper is a detached task, not a job on the actor. It counts **every** wake it makes (each `timerWoke` hop, TAc:667–674), slept or not, and every `budget`-th one runs `await Task.yield()` before the hop.
- Rev 1's "unslept round" test is dropped. Reading the clock before and after can't see a target that became due between the read and `SystemTurnClock.sleep`'s own read, and a custom `TurnClock` may advance and return synchronously.
- Counting every wake costs one yield attempt per `budget` timer wakes, whatever the clock.
- A sleeper that is **replaced** (an earlier deadline, `startSleeper` again) starts its count at zero, but its start is itself a charged job (§3.1). So a chain that replaces the sleeper each round is bounded by the shared counter.
- Request, gate and barrier deadlines share the heap and the sleeper (`armDeadline`), so this covers them too.

### 3.3 Path E and the synchronous loops: a tripwire, not a spill (decision F3)

E, E2 and E3 (§2) loop inside **one** segment. A yield can't help there, because the segment is synchronous. Rev 1 capped the segment and spilled the rest into a continuation. Review r1 showed what that costs: a new state (between segments, with `core.queued` non-empty) that every entry has to respect:
- `submit`, `query`, `complete`, `timerWoke`, `mailboxWoke`, `callerCancelled` and the mailbox prelude;
- cancellation of a spilled call;
- what a continuation carries, `Turn.now` and quiescence;
- the synchronous cross-core seams, and replay's ledger.

**F3: a per-segment step tripwire.**
- `runSegment` counts every step it runs (`enterStep` while `inSegment`): queued sends, answers to in-segment queries, abandonments, releases, due follow-ups and mail.
- Past `maxStepsPerSegment` (default 1,048,576), the core stops the process: `fatalError("TurnCore: one segment ran N steps: a flush or answer that feeds its own core on every step (#1076)")`.
- The message names what the last step ran: the input's case (`caseName`, TC:654, which works in release builds) or, for a step with no input, its kind (an abandonment, a wait's end).
- This is the core's existing stance on misuse (`query` from inside a step, TC:703; a step inside a read, TC:705): a programming error stops the process instead of starving it.
- The bound is far above any legitimate segment. A release batch is capped at `maxReleasesPerBatch`, mail at the entry's budget, and a flush's own sends are as many as the adopter writes. Step 0 measures the largest segment in `swift test` and in the GameServer E2E and sets the default at 1,000× that or more.
- It is a witness, not a fairness bound: it makes E, E2 and E3 fail loudly and finitely instead of hanging.

**Rejected for now: the spill, in the classic shape.** Tokio's coop budget (128 polls per task), Akka's dispatcher `throughput` and Erlang's reductions (about 4,000 per slice) bound a turn's work and put the remainder back at the head of **one** queue, so every other entry stays behind it. For the turn core that means:
- every entry (above) either drains `core.queued` first or queues behind it, re-checked after the mailbox prelude;
- `callerCancelled` withdraws from the deferred FIFO too, with its waiter and scope bookkeeping, while control inputs still step;
- a defined boundary for what crosses the split: `Turn.now`, quiescence, timer re-validation, barrier release against timeout, and product order;
- synchronous cross-core calls get a stated precondition when the callee has pending work;
- the mail ledger records the boundary, the open #745 limit.

That is a redesign of the core's entry contract. It belongs with #954's chain API (D19, D7), if an adopter ever needs bounded fairness inside a segment. Until then F3 makes the loop a bug that can't hide.

### 3.4 The policy, the opt-out and the executor

The maintainer's direction: the core fixes the loop, the host sets the policy.
- **Step 1 (this plan's code):** the mechanism with fixed defaults, `package` constants as `launchYieldBudget` is today: the hop budget 64, the sleeper's 64, the segment tripwire 1,048,576 (or step 0's figure).
- **Step 2 (a follow-up in this issue):** a public `TurnCore.Fairness` value (`hopBudget`; `nil` for "unconstrained", Tokio's `task::unconstrained`) passed to `TurnCore`'s initializer with the default above, and a host setting on `NIOLandHostConfiguration` that reaches the keeper's core and the adapter's (#546 B1). Its Public API section in the PR names the initializer's new defaulted parameter (source-compatible). The tripwire has no opt-out: it fires only on a bug.
- **A custom `SerialExecutor` that owns the drain policy** (Akka's dispatcher `throughput`): rejected here. An executor sees jobs, not which of them the core scheduled for itself, so it can't tell a self-feeding chain from a busy actor; `LandExecutorHost` stays as it is.

### 3.5 The source-side choice (D7)

#1076's last comment asks every follow-up to say when it runs (`.now`, `.nextTick`, `.after(delay)`), with deferral as the default for re-checks. That belongs to #954's chain API (D7). This plan is the backstop that holds when a source gets it wrong.

## 4. Order

After K2-3 merges, one pull request, one commit each:
0. **Measure** the largest segment (steps) across `swift test` and the GameServer E2E, with a debug counter, to set F3's default (§3.3).
1. The failing-first tests from P1–P5 move into `Tests/SwiftStateTurnsTests` as real tests (red at this commit, each with the plan's link in its doc), with the oracle of §Probes.
2. §3.1: the shared counter at the six job sites, charged as its table says.
3. §3.2: the sleeper's per-wake count.
4. §3.3: the tripwire.
5. The solutions entry `2026-12-05-never-suspending-effect-chains-hold-a-pool-thread.md` gains the paths beyond workers, and a new entry for the synchronous loops ("a send, query or abandonment that feeds its own core loops inside one segment; no yield helps").

Step 2 of §3.4 is a later pull request in this issue.

**Tests:**
- the five probes under the revised oracle (§Probes), on macOS with `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` (a one-thread cooperative pool), and on Linux under `taskset -c 0` reported as **one CPU**, not one thread, with the measured worker width beside it;
- a cadence test per job site with literal counts (127 charges give one yield, 128 give two), as `LaunchYieldTests` does. The two mailbox wakes are tested separately. A mixed chain (worker → continuation → mail → worker) shows one counter across sites;
- the sleeper: 128 wakes give two yields on a test clock that returns at once, and a sleeper replaced each round is charged at each start;
- F3: an exit test per loop (E, E2, E3) with a small `maxStepsPerSegment` test override. Each must stop the process, and a segment of exactly the budget must not. Exit tests run on the cloud;
- `swift test` and the turn core's benches unchanged in output.

**Mutants** (cloud):
- the charge removed at `scheduleContinuation`;
- at the remainder wake;
- at `mailboxWoke`'s start;
- at `startSleeper`;
- the sleeper's count never reaching the budget;
- the tripwire's budget at `Int.max` (the exit tests hang to the out-of-process bound);
- the tripwire counting only queued sends (E2's and E3's exit tests survive the mutant and fail).

**Performance** (S2): `TurnsBench` and `TurnsMailboxBench` A/B in instructions, base and change in one container from the pinned image, each cell against the A/A floor. Cells:
- today's;
- queued-send bursts of 100 and 10,000 per segment (one compare per step);
- an active mailbox with wakes;
- due-now timers and real-sleep timers.

The added cost is one increment per self-scheduled job, one per sleeper wake and one compare per step. A regression above max(0.5 %, 3 × the A/A spread) stops for the maintainer.

## 5. #954's checklist

| Row | This plan |
|---|---|
| D1–D6 | Not applicable: no flow, no join path. |
| D7 | Related, not handled here: the scheduling choice at the source is #954's chain API (§3.5); this is the backstop. |
| D8 | **Handled:** `continueBatch`, `.afterBatch`, the mailbox's two wakes, the sleeper's wakes and its start are covered by §3.1 and §3.2, not only `launch`/`launchGate`. |
| D9 | **Handled in two steps:** fixed defaults now; the host policy and the opt-out in §3.4's step 2. The custom executor is rejected with its reason. |
| D10 | **Covered by path A.** The in-turn sync re-arm is a production worker chain: ready joiners left over a commit's budget → `requestSyncTurnAfterThisTurn` (`applyInTurnSyncResult`, LandKeeper.swift:7865–7891) → a staged follow-up → `turn.request(.syncFollowUp…)` (KM:1911) → `launch`. #1074's budget bounds it, and §3.1 keeps that charge. (#546's P7: `keepsEvents` is false after every commit on main, so that re-arm is unreachable today.) |
| D11 | **Handled:** each path has a failing-first test and a cadence test with literal counts. The charges stay test-visible (`launchYieldsForTesting` grows into a per-site count). |
| D12 | **Handled:** one-thread pool on macOS, one CPU on Linux, and the default pool, each reported with its measured worker width. |
| D13 | Not applicable: no waits. |
| D14 | **Answered: no step moves.** A yield delays a job whose segment then runs as before. F3 stops the process; it doesn't split a segment. The spill and its ledger boundary (the open #745 limit, `MailReplayTests.swift:169`) are rejected with it (§3.3), so replay's ordinals see the same entries as today. |
| D15 | Not applicable. |
| D16 | **Handled:** every self-rescheduling path in the core yields within a bound (A, B1, B2 and D by the shared hop budget, C by the sleeper's count), and every synchronous loop inside a segment (E, E2, E3) stops at the tripwire. |
| D17 | Not applicable: no port condition. |
| D18 | **Unchanged and stated:** no new cross-core call. The yields create no pending state (§3.1), so `query`'s "an idle core flushes before return" and `submitSyncStream`'s "steps an idle keeper at once" (KeeperOwner.swift:614) hold as today. The seam's contract is written once, in #1083's §4.2.1, and cited here. |
| D19 | **Handled as a failure, §3.3:** the tripwire. Bounded fairness inside a segment (the one-queue spill) is left to #954's chain API, with the contract it needs listed. |
| D20 | Not applicable: no request acts on another actor; the yields are in the core's own jobs. |

## 6. Risks

- **The tripwire stops the process.** A legitimate adopter that runs more than `maxStepsPerSegment` steps in one segment would crash. Step 0's measurement sets the default far above anything observed, and its message names the case. The alternative, a counter with no stop, leaves the loop running and hidden (Q2).
- **A yield isn't a hand-off.** The probes measure a bystander's progress; the claim stays "offers the thread back".
- **The empty-to-non-empty wake is charged at its start,** so a burst of posts from outside creates at most one wake at a time (the mailbox's "was empty" edge), and that wake is charged when it runs. Nothing outside the actor writes the counter.

## Probes

Environment: reading at 3c728337 (`git show`/`grep`, the LSP's `documentSymbol` on TAc, macOS). Rev 2's reads are at 3c728337 by grep: another session held the build slot, so no LSP. P1–P5 run 1 ran on the Linux cloud worker (job 1076-p1p5 at 244ba6ed); run 2 is pending.

- **P1–P5, run 1 (done, cloud, rev 1's oracle): every path behaves as §2 predicts.** Job 1076-p1p5 at 244ba6ed, Swift 6.4.3, x86_64 Linux, debug. The probe compiled unchanged. 30 runs, each `swift test --skip-build --filter "CoreFairnessProbe/<path>"` in its own process group with a 300 s group kill. None reached the kill, and every run answered its start.

  | Path | `taskset -c 0` (one CPU) | Default pool |
  |---|---|---|
  | B1 `afterBatch` | `cap` 3/3, 150,000 steps, 1.56–1.66 s | `stop` 3/3, 1,226–1,866 steps, ~21 ms |
  | B2 `selfQueue` | `cap` 3/3, 0.91–1.07 s | `stop` 3/3, 2,097–3,281 steps, ~21 ms |
  | C `dueTimer` | `cap` 3/3, 1.65–1.78 s | `stop` 3/3, 1,704–1,791 steps, ~21 ms |
  | D `selfMail` | `cap` 3/3, 1.23–1.28 s | `stop` 3/3, 7,833–8,177 steps, 0.18–0.21 s |
  | E `selfSend` | `cap` 3/3, 0.78–0.88 s | **`cap` 3/3**, 0.78–0.81 s |

  Raw lines, one per cell kind (all 30 are in the job's report):
  ```
  P1076 via=afterBatch answered=true stopped=Optional(SwiftStateTurnsTests.SelfChainMachine.StopCause.cap) steps=150000 elapsed=1.555830198 seconds
  P1076 via=afterBatch answered=true stopped=Optional(SwiftStateTurnsTests.SelfChainMachine.StopCause.stop) steps=1226 elapsed=0.021538709 seconds
  P1076 via=selfSend answered=true stopped=Optional(SwiftStateTurnsTests.SelfChainMachine.StopCause.cap) steps=150000 elapsed=0.776739756 seconds
  ```
  What it shows:
  - E loops on **any** pool. The default pool's `cap` matches "the actor's job never ends", so the case for §3.3 doesn't depend on the pool's width.
  - B1, B2, C and D hold one CPU to the cap and stop within ~21 ms (D: ~0.2 s) on the default pool.

  What it doesn't show: run 1 predates rev 2's oracle. It has no ready latch, no bystander, no worker width and no stopper-start evidence, so a one-CPU `cap` can't yet be told apart from "the stopper never got scheduled". That is the starvation itself on one thread, but not proven so on one CPU. Run 2 uses the oracle below, on macOS with the strict pool and on Linux under `taskset -c 0`.
- **P1–P5, run 2 (pending, cloud): failing-first, one per path, rev 2's oracle.** `Notes/plans/2026-12-05-core-fairness-probes.swift`, self-contained (nothing from the test target's `Support/`). A chain on a turn core reschedules itself through one path:
  - P1: B1 (`.afterBatch`);
  - P2: B2 (`turn.queue` behind its own unheld key);
  - P3: C (a timer at `turn.now`);
  - P4: D (mail its `flush` posts to its own core);
  - P5: E (a send its `flush` makes to its own core).

  The oracle, revised in rev 2 (MF7):
  - **A ready latch.** The stopper task signals that it is running before the chain starts. A run whose stopper never started is reported as "no evidence", not as starved.
  - **An independent bystander.** A second actor pings itself every 1 ms. Its ping count while the chain runs is the measure, not `.stop` alone.
  - **Per-site counters.** Steps, and yields at the path's site after the fix.
  - **The worker width.** `ProcessInfo.activeProcessorCount` and the CPUs allowed (`sched_getaffinity` on Linux), printed beside the result. Under `taskset -c 0` that is one CPU, not one thread: the Linux pool can time-slice more workers on it. macOS `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` is the one-thread run.
  - **An out-of-process hang bound** (`timeout 120 swift test …`): the start call is `.ignoresCancel`, so `.timeLimit` can't end a stalled chain. The chain's 150,000-step cap stays as the in-process bound.
  - Rev 1's rule "a path that ends `.stop` on one thread before the fix is not a starvation path, and the plan drops its fix" is withdrawn: under one CPU, `.stop` can come from time-slicing. The decision reads the bystander's pings and the per-site counters.

  P5 (E) ends at its cap on every pool before the fix, and stops the process at the tripwire after it. Its post-fix form is an exit test.
- **P6 (verified, read): production uses none of B1, B2 (self-fed), C, D, E as a loop.** §2's last column, each cite read:
  - no `.afterBatch` in the three production modules (grep, no hit);
  - `turn.queue` at KM:829, :836, :893 (`if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }`), :1376 and :2316 (`if scheduleInputDrain() { … }`);
  - the only core timer is `turn.timer(at: Self.freezeDeadline(turn.now, timeout), …)` at KM:1340, behind `guard timeout > .zero` (KM:1331);
  - the keeper's loops `loopTick` (LLT:328) and `loopSync` use `safeTaskSleep` (LLT:347, :350);
  - the keeper's `flush` sends `.drainStart` (LLT:666–683) once, after `drainRequested = true` (KM:2404), which nothing clears (KeeperModel.swift:225–228: "never cleared").
  - The other `TurnActor` adopters in `Sources` are `TurnsBench` and `TurnsMailboxBench`, benchmarks.
  - E2 and E3: no production `flush` queries its own core (the keeper's `flush`, LLT:630–683, makes no `query`), and the keeper's `handleAbandoned` (KM:1228–1238) arms no follow-up.
- **P7 (verified, read): the yields add no pending state.**
  - `submit` (TAc:343–362) admits at once only when `!core.inSegment && core.borrows >= 0`. `core.queued` is popped to empty inside every segment (TAc:879–885), and §3.1 adds no cap there.
  - A continuation or wake that is created but hasn't run yet exists today: `scheduleContinuation` at the release cap (TAc:885–893), the remainder wake (TAc:931–938).
  - So the window in which other jobs interleave isn't new.
- **P8 (verified, from the issue and #1074): the yield's effect and cost.** #1076's comment 7428048747 (Code-1's strict-pool probe: 2,063,762 steps and 0 pings without a yield, 496,454 steps and 52,398 pings with a yield every step, 0 pings with an actor hop) and `launchYieldBudget`'s doc (TC:486–494: N = 64 kept a bystander at about 63 % of the unyielding rate).
- **P9 (verified, read): `post`'s wake is created off the actor.** `@inlinable public nonisolated func post(_ mail: M.Mail) -> Bool { … if wasEmpty { Task { await self.mailboxWoke() } } … }` (TAc:161–165); `postForTesting` the same (TAc:171–184). The cancellation hop: `onCancel: { flags?.insert(id); Task { await self.callerCancelled(id) } }` (TAc:99–102).

## Questions

- **Q1 (maintainer):** one shared hop budget for A, B1, B2 and D (recommended, §3.1), or one per path in `maxFiresPerWake`'s shape?
- **Q2 (maintainer, re-asked after MF5):** E, E2 and E3 are synchronous loops inside one segment. Options:
  - (a) the tripwire stops the process (recommended, F3);
  - (b) a counter and a diagnostic with no stop, which leaves the loop running;
  - (c) the one-queue spill now, with the full entry contract (§3.3's rejected list).
