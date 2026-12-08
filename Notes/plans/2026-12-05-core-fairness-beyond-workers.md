# Turn core fairness beyond effect workers (#1076)

**Status:** rev 5.4, plan only, for review. Review checks the MF delta only; further oracle questions are settled in the draft pull request's code and mutants (Main, 2026-12-05). Code starts after K2-3 (#700) merges: `TurnCore` and `TurnActor` are shared with it.

**Rev 5.4** answers Review r7 (rev 5.3 @ 5154e1f5: 1 must-fix, 4 should, 1 nit), each point read at 3c728337:
- **MF-1:** the restart pin keys each hold by the sleeper's target, not by the order sleeps reach the clock (`startSleeper` is `Task.detached`). It releases every hold except the current sleeper's, which has the smallest target. The current sleeper's teardown hop is named as a charge after the asserts (§4, Tests).
- **Shoulds:**
  - S-1: the deadline is published from the chain's first committed step, the timestamps freeze at the first terminal transition, and "starved" needs `capped − deadline` above a stated grace. The verdict splits "no send before the cap" from "sent, not stepped".
  - S-2: the 2 × `budget` bound states its serial-chain premise. The burst test has inert return handlers and asserts the baseline 2 attempts before and after.
  - S-3: the nightly's sync-tables-off leg also loses #1074's case. Linux's shared step collects each invocation's status and gives each a summary row.
  - S-4: "the yield consumes no ordinal", with the overtaking submit named.
  - S-5: D22's check is dispatch at the release call sites, in optimized SIL or disassembly, with a mailbox adopter for `ownJob`'s mail arms. `nm` is dropped.
- **Nit:** the table no longer breaks before the sleeper row.

**Rev 5.3** answers Review r6 (pullrequestreview on f3ba7d09: 2 must-fix, 5 should, 1 nit). The design is unchanged. Two oracles could fail with correct code, and each point was read at 3c728337:
- **MF-1:** the restart pin holds every sleep with a hold that cancellation doesn't release. It releases only the N replaced sleepers, keeping the current one held. It awaits `supersededWakesForTesting == N` on the actor's side, then asserts hops and yields together: 254 and 256 charges give 3 and 4 attempts (§4, Tests).
- **MF-2:** the stopper sleeps until one absolute deadline, published before it starts. `stopSent` is taken right before the hop to the actor. `capped` and `stopStepped` are taken in the terminal step. The same applies to #1074's moved case (step 1).
- **Shoulds:**
  - S-1: §3.1's 2 × `budget` bound is stated for a self-sustaining chain. A burst is bounded by the workers in flight. The burst test observes all 128 in `perform` and the attempt count before it opens the gate.
  - S-2: the hop-only fixture kills the yield-relocation mutant, and the continuation mutant's site is `ownJob(.continuation)`.
  - S-3: the CI wiring is spelled out. It covers the step's `env:` and shell, Linux's existing smoke and summary, the artifact lists, and #1074's case in the release job (and so the nightly).
  - S-4: the live scheduling change is described apart from replay's ordinals, and D14 keeps its two gaps.
  - S-5: D22 is scoped to "no added closure, existential or witness dispatch", with a specialization probe and the per-site counters in the cost.
- **Nit:** the job-kind paragraph moves after the table.

**Rev 5.2** answers Review r5 (pullrequestreview-6201660323: 3 must-fix, 6 should, 5 nits). The counter's design stands; the fixes are in the test oracles, the CI step and the unit's wording. Each point was read at 3c728337:
- **MF-1:** MF-2's pin gates every sleep's return, the cancelled ones included, until its snapshot, because a replaced sleeper still hops once (both clocks return on cancellation, and the loop doesn't check it, TAc:666–671). A second case puts a superseded hop on charge 64 (§4, Tests).
- **MF-2:** the sleeper's cadence fixture is hop-only. It is one sleeper lifetime whose timer step arms the next timer, with no continuation. A mixed fixture keeps hops plus continuations (§4, Tests).
- **MF-3:**
  - The wall-clock step runs two invocations, one log each, with their case counts checked (4 and 2), in the Linux variants job, the macOS job and the Windows workflow. So #1074's moved case keeps its three OSes.
  - The `armed` flag gives way to a deadline-against-cap oracle, which applies to both tests.
  - Step 1's "counts, not wall clock" line is corrected.
- **Shoulds:**
  - S-a: the unit is own-job **starts**. A worker's return is a resumption, not a start, so it is uncharged, and actor entries between yields are at most 2 × `budget`. A gated burst pins this.
  - S-b: overtaking at the yield is allowed. The pending flags stay set across it. `ownJob` takes a job kind, not a closure. `quiescenceWaiterCancelled` is caller-driven.
  - S-c: replay's claim is narrowed.
  - S-d: start counts are kept per site; the remainder fixture's ring stays non-empty; `launch` and `launchGate` each get a mutant.
  - S-e: B2's admission order.
  - S-f: the historical probe's real bound.
- **Nits:** all five are folded. The new D22 row says the hot-path entries are generic-free and `@inlinable` (Main's note from #1087's profile).

**Rev 5.1** folds Review r4's follow-up (issuecomment on 04a0ec2d: 1 must-fix, 3 should, 3 nits), each point read at 3c728337:
- **MF-2: count and yield per execution context** (§3.1, §3.2, decision F1 revised).
  - Rev 5's shared counter was charged at creation, and the `budget`-th charge could land on the detached sleeper (`startSleeper`, TAc:658–668), whose yield doesn't hand back the actor's thread. An actor chain that restarts the sleeper once per step could then have a period that never yields on the actor.
  - Rev 5.1 has **one counter per actor, charged at each own job's start, on the actor, by the job that runs, which yields there before reading anything** (Tokio's coop: the task that spends the budget is the one that yields). The sleeper's wake is charged at its hop's start on the actor (`timerWoke`'s new async entry), not in the detached task.
  - The sleeper's start is no longer a charge, and its per-lifetime count goes. So S-b's 2,016-wake bound is gone too: every wake is an actor job on the one counter.
  - A worker's charge moves from `launch`'s creation to its task's first statement. That task is created inside an actor method and inherits the actor's isolation (TAc:1101–1105), so it is already an actor job.
  - The pin is an actor chain that restarts the sleeper every step: it still yields once per `budget` actor jobs.
  - The draft fix (`wip/1076-fix`) is re-cut after GO, and the cadence tests' literal counts move (§4).
- **S-h:** the input-cap row names the `record.passes` coupling (LK:9416–9420), not `makeTurnRecord`.
- **S-i:** the remainder wake's charge isn't a second one: every wake is charged once, at its start (§3.1).
- **S-j:** the priority argument is dropped, and §2's summary says that B2 and D delayed an outside `.stop` on a 4-CPU pool before the fix.
- **Nits:** run 2's tense; D11 counts yields; D14 cites #756.

**Rev 5** answers Review r4 (pullrequestreview-6201504700: 1 must-fix, 7 should, 1 nit), each point read at 3c728337:
- **MF-1:** the four 20 ms stop tests leave the parallel suite. They run in CI's existing wall-clock step, in a process of their own (`WALL_CLOCK_TESTS=1`, `--no-parallel`), as the wall-clock cadence smoke does. A run whose stopper never armed its timer while the chain ran is recorded as an issue, distinct from a starved run. The count and cadence tests stay the parallel suite's gate. §4's step 1 and its Tests list now say the same thing.
- **Shoulds:**
  - S-a: the bound is worded per charge, with charges kept apart from executed yields;
  - S-b: the sleeper's two cadences and the start paths its tests take;
  - S-c: the stopper variant named per run, and the probe header marked as history;
  - S-d: the default-pool cause left open, with the delays the code supports;
  - S-e: the yield's boundaries;
  - S-f: the input cap's exact predicate;
  - S-g: mutant units, and D12.
- **Nit:** rev 3's bullets point at #1088.

**Rev 4** narrows the plan to paths A to D, by the maintainer's decision (2026-12-05), and folds the red run on the failing-first tests (`1076-red`):
- **Path E moves to #1088** (before release): the synchronous loops E, E2 and E3, the per-entry step tripwire, its action (rev 3's Q2) and the halt path (rev 3's §3.3.1). §3.3 now only points there. Rev 3's design for them is this file at 6f194d6f. Their red test (`CoreFairnessTests.loopInsideOneEntryStopsAtTheBudget`, red 3 of 3 on both pools) is on `feat/1076-core-fairness-tests` at cb2221a6, which #1088 cites.
- **The bystander test takes the probe's shape** (§4, step 1): its stop comes from a 20 ms timer. A stopper that sent at once was green on one CPU on main.
- **The input-cap row is checked against the green result** (§4, Tests). The rule holds on main, so no fix is needed, and the test moves to K2-3.

**Rev 3** answers Review r2 (pullrequestreview-6200396152, 4 must-fix, 3 should, 1 nit, and a trade-off now in Q2). History: its tripwire, teardown, halt path and exit tests (§3.3, §3.3.1, the exit tests) moved to #1088 at rev 4, and the sections these bullets cite are no longer in this file:
- **The tripwire's action is one switch** (§3.3). It either ends that core as a terminal failure (Q2 a1) or stops the process (a2). §3.3.1 spells out a1's teardown and its cost, so either answer fits.
- **MF-1:** the count's lifetime. It is reset where each entry begins, before the mailbox prelude, and carried through the prelude, the segment and nested queries. The check comes before the over-budget step, and the initiating dispatch counts (§3.3).
- **MF-2:** a replaying core is exempt, with the reason, and the guarantee is narrowed to live entries. D14 keeps #745 open (§3.3, §5).
- **MF-3:** the probe harness in this PR now carries rev 2's oracle, plus fixtures for E2 and E3. The code PR's tests gate on exact counts and site-isolated mutants, not wall clock, and its exit tests check the budget ±1 (§4, Probes).
- **MF-4:** D21 added; D10 traces the two re-arms separately (§5).
- **Shoulds:** S-1, the mail wakes (§3.1, §6); S-2, the sleeper (§3.2, §4); S-3, D11, D12, D16 and D20.
- **Nit:** the diagnostic names a fixed dispatch kind.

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

**So:** paths B1, B2 (self-fed), C, D and E can starve a pool with any adopter whose machine feeds them. E stalls its own actor on any pool. B2 and D also delayed an outside `.stop` on a 4-CPU default pool before the fix (`1076-red2`: `selfQueue` red 2 of 3, `selfMail` 3 of 3, §4), so a wide pool doesn't make them harmless (S-j). This plan fixes A to D; E, E2 and E3 are #1088's (§3.3). No production adopter at 3c728337 feeds any of them; the production uses are each edge-triggered or a positive delay, as cited. The risk this plan closes is a future machine or port (#954's flows, B2 of #546, a test fake) that does, which is how #1074's starvation came: three test fakes, not production code.

**Why B2 needs no budget of its own.** B2 reaches the executor through one door: the release cap's continuation, `scheduleContinuation` (TAc:885–893), the same site as B1. Fed from outside, it is finite: on one thread the producers can't run while the continuation chain holds it, so the chain ends when the parked set does; on a wider pool more parked inputs are load, which the release cap already spreads over jobs. Fed by itself (a step that `turn.queue`s its successor), it is a chain of continuation jobs, `maxReleasesPerBatch` releases each, and §3.1's counter at `scheduleContinuation` bounds it with no B2-specific code. P2 checks that claim twice: red before the fix, green with only §3.1.

## 3. The design

The core keeps the mechanism, because only it can tell a job it scheduled for itself from outside work. The budget stays a count of self-scheduled hops, not a measure of whether a hop suspended: the same rule as #1074's, one yield attempt per N.

### 3.1 One budget per actor, spent where the job runs: A, B1, B2, C, D (decision F1, revised in rev 5.1)

The paths A, B1, B2, C and D each reschedule through a job that runs **on the core's actor**:
- a worker's or gate's task (`launch`, `launchGate`), whose body starts on the actor;
- a continuation (`scheduleContinuation` → `continueBatch`);
- a mailbox wake, at the edge or for the remainder (`mailboxWoke`);
- a sleeper's hop (`timerWoke`).

**One per-core counter**, `ownJobsSinceYield` (renaming `launchesSinceYield`), is charged **once per such job, at the job's start, on the actor, by the job itself**. Every `budget`-th charge makes that same job run `await Task.yield()` there, before it reads anything (MF-2). This is Tokio's cooperative budget: the budget is spent by the task that runs, and the yield happens where the work runs, not where it was scheduled.

Rev 5 charged at creation and yielded in the selected job. Its `budget`-th charge could land on the detached sleeper's start, a task off the actor whose yield doesn't hand back the actor's thread. An actor chain that restarted the sleeper once per step (an earlier deadline each step, `armDeadline`'s cancel-and-start, TAc:646–648, then a continuation) could then have a period in which every selected charge fell on the sleeper side, and the actor chain never yielded.

| Job | Created | Charged and yields | Entry |
|---|---|---|---|
| effect worker (`launch`, TAc:1095) | on the actor | at the task's first statement. The task is created inside an actor method and inherits its isolation, so that statement runs on the actor (today's `if yields { await Task.yield() }`, TAc:1102, moves from creation to here) | the task's body, before `perform` |
| gate worker (`launchGate`, TAc:1118) | on the actor | the same | the task's body, before `perform` |
| continuation (`scheduleContinuation`, TAc:712) | on the actor | at its start: the task calls a new async actor entry, `ownJob(.continuation)`, which charges and, when due, yields before `continueBatch` | `ownJob(.continuation)` |
| remainder wake (TAc:931–938) | on the actor | at its start, through `ownJob` | `ownJob(.remainderWake)` → `mailboxWoke(remainder: true)` |
| edge wake (`post`, `postForTesting`, TAc:161–184) | off the actor (`post` is `nonisolated`) | at its start on the actor, through `ownJob` | `ownJob(.edgeWake)` → `mailboxWoke()` |
| sleeper's hop (`startSleeper`'s loop, TAc:658–674) | the detached sleeper, off the actor | at the hop's start on the actor. The sleeper awaits a new async actor entry, `timerWokeJob`, which charges and, when due, yields **on the actor** before the synchronous `timerWoke` (TAc:475) | `timerWokeJob` |

`ownJob` takes a **job kind**, not a closure (r5 S-b). A closure made in `post`, which is `nonisolated`, can't call the actor's synchronous entries unless it takes an `isolated Self` parameter. A kind is a plain enum that `ownJob` switches on after its charge, so no closure crosses to the actor.

What that settles:
- **The charge and the yield are in the same job** (S-a, MF-2). So the bound reads: **between two executed yield attempts on the actor, at most `budget` of its own jobs start**, for any mix of sites, the sleeper's hops included.
- **The unit is a job's start, not a resumption** (r5 S-a). A worker's task enters the actor twice: at its start (charged), and when `perform` returns and `complete` / `gateReturned` step (TAc:413, :742), which is the same task resuming, not a new job, and isn't charged. **For a serial self-sustaining chain** (each job's step schedules exactly the next one, with one job in flight and at most one worker carried in from an earlier window), each return needs a charged start to continue, so between two yields at most `budget` starts and at most `budget` + 1 returns run: **about 2 × `budget` actor entries** (r6 S-1, r7 S-2). The premise matters. A chain can branch: `complete` can step a result and schedule a continuation, and `gateReturned` can step a result and a ready follow-up, each of which can arm another worker. A branching chain's entries per window aren't bounded by 2 × `budget`. What holds for every chain is D16's bound on **starts**: at most `budget` between two attempts. **A burst isn't bounded by the budget.** TurnCore has no worker cap, so workers started across many windows can all return in one window, and their returns run with no attempt between them. A return can also be more than one step: `complete` can step a result inline, and `gateReturned` can step a result and its ready follow-up. A burst is bounded by the workers in flight, which the sources that start them decide. This plan doesn't cap them. Rejected: charging the returns too. It would change #1074's literal counts (every worker would cost two charges) for a burst that the starts already bound. The test that pins the unit holds 128 workers in `perform`, observes all 128 inside `perform` and reads the attempt count before it opens the gate, then releases them: exactly 128 returns step, and the attempt count is the one read before the gate opened. Charges are counted in the order the jobs run on the actor, not the order they were created, so a segment that creates more than 64 jobs doesn't move the bound.
- **No job is charged twice** (S-i). The remainder wake is charged at its start, like the edge wake. Rev 5's row 4 charged it at creation and row 5 charged `mailboxWoke` at its start, which needed a "when `!remainder`" carve-out. Every wake is now charged once, when it runs, whichever path created it.
- **The sleeper's start isn't a charge any more**, and its per-lifetime count (rev 5's §3.2) goes. A sleeper is a detached task that never runs the actor's work itself: each of its wakes is an actor job, charged at `timerWokeJob`. Lifetimes don't matter, so S-b's bound of about 2,016 wakes is gone.
- **What stays off the actor** doesn't loop by itself. A worker's `perform` runs once per job. The sleeper's `sleep` runs between two hops, and each hop is charged. Nothing off the actor feeds the next step without passing through a charged actor job. So no off-actor counter is needed. The cancellation hops (`callerCancelled`, TAc:99–102, and `quiescenceWaiterCancelled`, TAc:811, :834) are created from a caller's task, aren't self-scheduled jobs, and aren't charged.
- **Replay** (r5 S-c). A replaying core's jobs are charged the same way, and a yield takes no ordinal. But the live run and the replay don't charge the same jobs. A physical replay wake returns before `beginEntry` and takes no ordinal, yet it is a job start and can take charge 64. So which later dispatch yields can differ between the two runs. **For replay**, the claim is narrow: **the yield consumes no ordinal** (r7 S-4). It doesn't claim that ordinals stay put. A submit that overtakes a timer's hop or a completion during a yield can take an earlier ordinal than it would have, which changes the boundary a mail record keys to. That is one of the live scheduling changes below. The two gaps it touches are #745's (continuation placement) and #756's (timer grouping), in D14.

  **The live scheduling change is wider than those two** (r6 S-4), and it is stated here as a change, not as covered. A charge moved to a job's start can delay that job against other entries:
  - a worker's `perform`, and so its completion boundary;
  - a submit that takes mail before a pending edge or remainder wake runs;
  - a timer's hop against a continuation.

  These are new live orderings. No recorded ordinal comes from a yield. A mail-replaying adopter could still see different interleavings of unrecorded jobs (continuations, workers' starts) between the live run and replay. That is the same class #745 leaves open, wider in which jobs it touches. The plan doesn't claim replay reproduces these orderings.

**The yield's boundaries** (S-e, r5 S-b). **Overtaking at the yield is allowed:** while an own job is suspended at its yield, other submits run. They can add follow-ups before `continueBatch` captures its due list, or drain the ring before an edge wake checks it. That is the same as a job that hasn't started yet. Each pending flag stays set across the yield and is cleared only by its owner: `continuationScheduled` by `continueBatch` (TAc:684), `mailboxWakeScheduled` by the remainder wake (`mailboxWoke(remainder: true)`, TAc:191). So no second continuation or remainder wake is scheduled meanwhile.
- **Edge and remainder wake:** the yield is `ownJob`'s first statement, before `mailboxWoke` reads the ring or clears its pending flags. The charge applies even when another entry emptied the ring meanwhile: that wake still ran as a job (`emptyMailboxWakes`, TAc:192).
- **Continuation, workers:** the yield is the job's first statement on the actor.
- **Sleeper:** the yield is `timerWokeJob`'s first statement. The sleeper's weak owner lookup (`guard let actor = self`, TAc:670) stays where it is, before the hop: a sleeper whose actor is gone returns without a hop and without a charge. The sleeper's generation and incarnation are checked by `timerWoke` after the yield, as today (TAc:666–674), so a wake that became superseded during the yield is dropped. Its charge counts: the job ran.

The yield is placed before the job reads anything, so, as Review r5 on #1074 found for workers, only immutable values cross it, and the job reads the core's current state when it runs. **No new core state:** a pending continuation or wake exists today between its creation and its run, and other jobs on the actor can run in that window. The yield widens the window; it doesn't create one. In particular, `core.queued` is still empty between segments, so `submit`'s fast path, `query`'s "an idle core flushes before return" (TAc:105–121) and the cross-core seams (#1083's §4.2.1, D18) hold as today (MF4).

Why one counter per actor, not one per path: a chain can alternate paths (a worker's completion arms an `.afterBatch` follow-up whose step launches a worker, or restarts the sleeper). Per-path counters bound each path but let an alternating chain take up to (number of paths) × N jobs between yields. One counter per actor bounds every mix at N. The cost on a path that never chains is the same as today's launches: one increment per job.

### 3.2 The sleeper (decision F2, revised in rev 5.1)

The sleeper's wakes are actor jobs, charged in §3.1's table at `timerWokeJob`. Nothing is counted in the detached task. That replaces rev 5's per-wake count in the sleeper, its `yielded:` argument and its two cadences.
- **Every wake counts**, slept or not. Rev 1's "unslept round" test stays dropped: reading the clock before and after can't see a target that became due between the read and `SystemTurnClock.sleep`'s own read, and a custom `TurnClock` may advance and return synchronously.
- **A sleeper that is replaced or restarted** (an earlier deadline cancels it and starts another, TAc:646–648; or a fresh start after its heap emptied, TAc:644–645) costs no charge. Only its hops do. An actor chain that restarts the sleeper every step is bounded by its own actor jobs: MF-2's pin (§4).
- Request, gate and barrier deadlines share the heap and the sleeper (`armDeadline`), so this covers them too.
- **What changes for a sleeper that slept** (S-2). A periodic timer's hop now yields on the actor once per `budget` own jobs, even when it slept. Other actor work can run between the wake and its dispatch, and that work can cancel or replace a timer, or win a barrier timeout race. A superseded wake is already fenced by the sleeper's generation and incarnation (TAc:666–674), and a release that steps first wins, as it can today when another job lands first. The real-sleep cell measures wake-to-dispatch tail latency (p50, p99, max) against base.
- `hopBudget` and its opt-out (§3.4, step 2) are the one setting.

### 3.3 Path E and the synchronous loops: #1088

E, E2 and E3 (§2) loop inside **one** segment, so no yield can help. The maintainer moved them out of this plan into #1088, before release. That covers the per-entry step tripwire, its action (rev 3's Q2: halt the core, or stop the process), the halt path, and the rejected one-queue spill. Rev 3 of this plan designed them (this file at 6f194d6f, §3.3 and §3.3.1). Their red test and the E2 and E3 fixtures are on `feat/1076-core-fairness-tests` at cb2221a6. This plan's yields don't touch those loops: A to D's jobs run between entries, and a loop inside one entry never reaches them.

### 3.4 The policy, the opt-out and the executor

The maintainer's direction: the core fixes the loop, the host sets the policy.
- **Step 1 (this plan's code):** the mechanism with fixed defaults, `package` constants as `launchYieldBudget` is today: the one hop budget, 64.
- **Step 2 (a follow-up in this issue):** a public `TurnCore.Fairness` value (`hopBudget`; `nil` for "unconstrained", Tokio's `task::unconstrained`) passed to `TurnCore`'s initializer with the default above, and a host setting on `NIOLandHostConfiguration` that reaches the keeper's core and the adapter's (#546 B1). Its Public API section in the PR names the initializer's new defaulted parameter (source-compatible).
- **A custom `SerialExecutor` that owns the drain policy** (Akka's dispatcher `throughput`): rejected here. An executor sees jobs, not which of them the core scheduled for itself, so it can't tell a self-feeding chain from a busy actor; `LandExecutorHost` stays as it is.

### 3.5 The source-side choice (D7)

#1076's last comment asks every follow-up to say when it runs (`.now`, `.nextTick`, `.after(delay)`), with deferral as the default for re-checks. That belongs to #954's chain API (D7). This plan is the backstop that holds when a source gets it wrong.

### 3.6 Implementation notes

- **The two async entries** (`ownJob(_:)`, `timerWokeJob`) are actor-isolated and `@inlinable`, and each wraps existing synchronous entries. They are the only new suspension points, and each is a job's first statement. The yields are counted on the actor (`ownJobYieldsForTesting`, renaming `launchYieldsForTesting`). Beside them is a per-site count of **job starts**, taken at the start, not at scheduling (r5 S-d: `continuationJobs` counts at scheduling).
- **The hot path adds no dispatch** (D22, r6 S-5). #1087's profile puts the cutover's cost on unspecialized SwiftStateTurns generics. The per-job hooks this plan adds are `@inlinable` actor methods on the generic actor, like `launch` and `takesLaunchYield` today. The job kind is a non-generic enum, and the hooks add no closure, existential or protocol witness. `@inlinable` exposes the bodies; it doesn't prove they specialize, and `core` is still a protocol requirement and the test hold a closure, as today. So the claim is scoped to **no added dispatch**, and two checks back it:
  - **a dispatch check at the call sites** (r7 S-5): in a release build, the optimized SIL (`-emit-sil -O`) or the disassembly at each new hook's call site shows a direct call or inlined body, not a witness-table or closure call. A symbol in `nm` isn't evidence: present, it doesn't show which body the hot call site uses; absent, the call may be inlined, removed or left generic. Two adopters: GameServer's keeper for `timerWokeJob`, the continuation and the workers, and a mailbox-using fixture core (`Mail != Never`) for `ownJob`'s edge-wake and remainder-wake arms, which GameServer's keeper (`Mail == Never`) can't reach;
  - **the instruction A/B** (§4).

  The per-site start counts (§3.6's first bullet) are diagnostics. If they stay in release builds, they are one more increment per job start, and the cost line counts them.

## 4. Order

After K2-3 merges, one pull request, one commit each:
1. The failing-first tests move into `Tests/SwiftStateTurnsTests` as real tests, red at this commit, each with the plan's link in its doc. They are four of the seven fixtures of `2026-12-05-core-fairness-probes.swift`, as shipped in this plan's PR: B1, B2, C and D. The other three (E, E2, E3) stay in the probe file for #1088. In CI these four are wall-clock tests and run in the wall-clock step, outside the parallel suite (below); the parallel suite's new tests assert counts.
   - **B1, B2, C and D stop through a timer, in the probe's shape.** A task that waits for the chain's first step sleeps 20 ms, then sends `.stop`, as `LaunchYieldTests.timerRunsBesideTheChain` does. The test expects the chain to end stopped, not at its cap.
     - A stopper that sends `.stop` the moment it runs (1076-red's harness, the table in Probes) was green on main under `taskset -c 0` (12 of 12 case runs), while the 20 ms timer ended at the cap 12 of 12 (1076-red2).
     - Likely reason (not verified): the immediate stopper is woken by the chain's first flush, so it is queued while the chain is still between its first job and its next. A timer fires 20 ms in, once the chain's jobs follow each other on the thread it already holds.
   - **On the default pool they are red too, for B2 and D** (`1076-red2` at 8189b075, cloud, 4 CPUs, 3 runs). Under `taskset -c 0` all four are red in all 3 runs, at `chain.stopped == .stop`. On the default pool `afterBatch` and `dueTimer` are green 3 of 3, while `selfQueue` is red 2 of 3 and `selfMail` 3 of 3. In run 2's probe, also with a 20 ms stopper but with a bystander and a ready latch, those two stopped fair on the default pool (`selfQueue` at 3.7 to 4k steps, `selfMail` at 8.3 to 9k). Rev 4's claim that the shape can't be red on the default pool was wrong.
     - **With the fix, all four are green on both pools** (`1076-fix-run` at c976770e, cloud): `CoreFairnessTests`, `SelfHopCadenceTests` and `LaunchYieldTests` (9 tests) passed 3 runs of 3 on the default pool and 3 of 3 under `taskset -c 0`. `SwiftStateTurnsTests` passed 297 tests, and the full run exited 0 (1671 tests, 6 known issues). So the yield also turns the default-pool reds green.
     - **Why they were red on the default pool: open** (S-d). A spare thread runs the timer's task, so a held thread doesn't explain it. The code supports several delays between the stopper's send and `.stop`'s step:
       - the stopper must enter the chain's actor, behind the chain's jobs;
       - B2: `.stop` has `waitsFor: nil`, so it bypasses the held-key branch, and once admitted it steps ahead of the parked successors (r5 S-e). What it still waits for is its entry onto the actor, behind the chain's queued jobs, and any mailbox prelude;
       - D's `beginEntry` can take up to eight mails before it admits `.stop`.

       Job priority is still a candidate: an actor runs its highest-priority job first, and the chain's jobs could outrank the detached stopper. The green fix-run shows the yield's effect in those cells. It doesn't rule priority out as a cause, and it doesn't explain why `afterBatch` stayed green while `selfQueue` and `selfMail` didn't. The plan needs neither answer.
   - **Where these four tests run** (MF-1). They gate CI, but **outside the parallel suite**:
     - Each is `.enabled(if: WALL_CLOCK_TESTS == "1")`, so plain `swift test` skips them.
     - **Two invocations, one log each** (r5 MF-3): `WALL_CLOCK_TESTS=1 swift test --skip-build --no-parallel --filter CoreFairnessTests/stopStepsBesideTheChain`, and the same with `--filter LaunchYieldTests/timerRunsBesideTheChain`. Each runs in a process of its own. Each log goes through `scripts/check-test-run.sh`, and each is checked for its parameterized count with `grep -qF` on the log file, as `build-and-test.yml:382` does: `Test "<name>" with 4 test cases passed` for the four paths, and `with 2 test cases passed` for #1074's (`.effect`, `.followUp`). A bare `grep -q` for the name would pass on a partial run.
     - **Where it runs.** Today the wall-clock step (`build-and-test.yml:285–297`) is only in the Linux variants job (`build`, ubuntu-22.04), and #1074's case runs in the parallel suite on Linux, macOS (`build-and-test.yml:896`, `macos-26`) and Windows (`build-and-test-windows.yml`). So the two invocations go into all three, as a step after each job's test step. #1074's case loses no OS. That step exists because "beside the parallel suite, CPU-heavy neighbours can starve it", which is this test's risk too.
     - **The wiring** (r6 S-3), read at 3c728337:
       - Each new step is `shell: bash` with `set -o pipefail`. `WALL_CLOCK_TESTS: "1"` goes in the step's `env:`, not as a prefix the Windows shell would misread. There are two logs, and per invocation both the exit status and `scripts/check-test-run.sh` are checked, plus the case-count `grep -qF`.
       - **Linux:** the existing `Run wall-clock tests` step (`build-and-test.yml:285–297`) already runs `WallClockCadenceSmokeTests` into `wall-clock.log`, and the job's summary has a row keyed to that log (:325). The two new invocations go into that step, with logs `wall-clock-fairness.log` and `wall-clock-launch-yield.log`. The smoke keeps its own invocation. Each of the three invocations records its own status (`|| status_x=$?`), so a failed one doesn't stop the later logs from being written. The step fails after all three ran, if any failed. The summary gets one row per invocation, keyed to its log with its own status, not the step's one outcome (r7 S-3).
       - **macOS and Windows:** a new step after each job's test step. The macOS job uploads only `tests.log` (`build-and-test.yml:937–938`) and the Windows workflow only its listed logs (`build-and-test-windows.yml:302–305`), so both upload lists gain the two new logs.
       - **Release and nightly** (#1074's case). `LaunchYieldTests` is in `SwiftStateTurnsTests`, which the `turns-release` job runs in release (`build-and-test.yml:355–361`), and so does the nightly, which calls this workflow with `full_matrix`. The flag would drop it from both. So `turns-release` gains the same two invocations in release (`swift test -c release --skip-build --no-parallel`, flag in `env:`) after its test step, and the nightly inherits them. Two runs do lose the case, which is intended:
         - the exclusivity-checked release run (:398), which checks exclusivity, not timing;
         - the nightly's unfiltered sync-tables-off leg (r7 S-3), which checks the sync tables, not timing.

         The case keeps its debug run on three OSes and its release run.
     - **Precedent:** `LaunchYieldTests.timerRunsBesideTheChain` (#1074) has the same shape and runs in the parallel suite. Its CI record is short: #1074's heads that carry it (debd8ea9 among them) and main's 3c728337, each green on Linux (ubuntu-22.04), macOS (arm64, 3 CPUs) and Windows. #1074's one failed run, at 5edba908, failed on other wall-clock tests (`LandKeeperLoopPhaseOffsetTests`' real-clock smoke, `ActionJobTests`), not this one. That record is too short to show its load behaviour on the 3-CPU macOS runner, so the same commit moves it into the wall-clock step too, under the same flag.
   - **The oracle: the deadline against the cap** (MF-1, r5 MF-3). Rev 5's `armed` flag showed that the stopper reached the line before `sleep`, not that 20 ms passed while the chain ran. A stopper descheduled before its sleep, or a chain that caps before the deadline, would make healthy code fail as "starved". So the test records, each with a `ContinuousClock` instant under one lock:
     - `deadline`: **one absolute instant**, published **by the chain's first committed step** (r7 S-1), so it can't expire before the chain starts. The stopper waits for it, then sleeps `until:` that instant (`safeTaskSleep(until:)`), so a stopper descheduled before its sleep still wakes at the recorded deadline, not later (r6 MF-2);
     - `capped`: recorded **in the chain's terminal step** (or its synchronous flush) when that step reaches the cap; nil if the chain stopped;
     - `stopSent`: recorded **immediately before** the stopper's hop to the actor (`chain.send(.stop)`), not after the awaited send returns. So it means "send attempted", and `stopStepped` means "admitted and stepped";
     - `stopStepped`: recorded in `.stop`'s step itself.

     All four **freeze at the first terminal transition** (the cap or the stop's step), so a later event can't rewrite them.

     The verdict, with a stated **grace** `G` for the stop's own latency (the stopper's wake, its hop to the actor and its step; on the order of a few milliseconds, set in the test beside the 20 ms, and never the 20 ms itself):
     - **pass:** the chain ended at `.stop`;
     - **red, "starved":** it ended at the cap with `capped − deadline > G`. The deadline and the grace passed during the chain, and the stop didn't step. The message says which (r7 S-1):
       - "deadline elapsed, no send before the cap" (`stopSent` nil): the stopper wasn't scheduled after its sleep;
       - "sent before the cap, not stepped" (`stopSent` set): the stop reached the actor and wasn't admitted.
     - **inconclusive**, `Issue.record` with its own message: it ended at the cap with `capped − deadline ≤ G`, the chain finishing before the window, or inside the grace. It fails the run, and it isn't counted as starved.

     The same oracle replaces `timerRunsBesideTheChain`'s check when it moves. The shipped probe's ready latch opened before the stopper waited for the chain's first step, so it showed that the stopper ran, nothing more.
2. §3.1: the per-actor counter, charged at each own job's start on the actor, through `ownJob`, `timerWokeJob` and the workers' task bodies, as its table says.
3. §3.2: the sleeper's hop through `timerWokeJob`, with no count in the detached task.
4. The solutions entry `2026-12-05-never-suspending-effect-chains-hold-a-pool-thread.md` gains the paths beyond workers. The entry for the synchronous loops is #1088's.

Step 2 of §3.4 is a later pull request in this issue.

**Tests** (MF-3, MF-1): the **parallel suite gates on exact counts and site-isolated mutants, not wall clock**. The four 20 ms stop tests of step 1, and #1074's `timerRunsBesideTheChain`, gate in CI's wall-clock step, in a process of their own, with "inconclusive" recorded as an issue (step 1). A probe's bystander and stop timing are diagnostics, reported on the cloud, never a CI pass or fail. A probe run whose observation window was missed (the stopper not ready) is "inconclusive", never green.
- **Cadence, per job site, with literal counts** (127 charges give one yield, 128 give two), as `LaunchYieldTests` does: continuation, edge wake, remainder wake, worker, sleeper hop. The edge wake and the remainder wake are separate tests (S-1). **Each fixture asserts that it reached its site** (S-g):
  - each counts its site's **job starts** (§3.6), not `continuationJobs`, which counts at scheduling (r5 S-d);
  - the edge case counts the wakes, with `emptyMailboxWakes == 0` and no remainder;
  - the remainder case counts remainder wakes, plus exactly one edge wake (the seed's). Its chain keeps the ring non-empty after the seed's edge wake (each step posts its successor before the batch takes the last mail), because a self-post that finds the ring empty makes another edge wake even while the remainder chain runs (r5 S-d);
  - the sleeper cases count the hops (`timerWokeJob` entries) and `sleeperStartsForTesting`;
  - the worker cases run `launch` and `launchGate` each on its own (r5 S-d).
- **One counter across sites** (S-g): 63 edge wakes plus 1 sleeper hop give one yield, and 62 plus 1 give none. Every site stays under 64 while the total crosses it, so a per-site counter gives no yield there.
- **MF-2's pin, an actor chain that restarts the sleeper every step.** Each step arms a deadline earlier than the sleeper's target, so `armDeadline` cancels the sleeper and starts another (TAc:646–648). Each step also arms an `.afterBatch` follow-up, so the chain runs on continuations.
  - **Every sleep's return is held** (r5 MF-1, r6 MF-1). A cancelled sleeper still hops once, because both `SystemTurnClock.sleep` and the test clock return on cancellation, and the loop doesn't check `Task.isCancelled` before the hop (TAc:666–671). That hop is a job start and is charged. So the test clock holds every sleep's return, cancelled ones included, with a hold that **cancellation doesn't release** (the `Fixture.wait` shape), one hold per sleeper, **keyed by the sleeper's target** (r7 MF-1). Not by the order sleeps reach the clock: `startSleeper` runs each sleeper in `Task.detached` (TAc:666), so a replaced sleeper can be cancelled before it reaches the clock, and the current one can reach it before an older one. Each step arms an earlier deadline, so the targets are distinct and strictly decreasing, and the current sleeper's is the smallest. The existing `holdAfterWake` (Fixture.swift:168, :262) won't do: it holds only successful wakes, and its hold is cancellable.
  - **Before the release:** at the snapshot after the chain, it asserts that starts equal the steps, the continuations give 127 → one attempt and 128 → two, and there are **zero hops**.
  - **The release:** it releases every hold **except the one at the current sleeper's target** (the smallest), whenever each sleep arrives. That covers the **N replaced sleepers**: N is the chain's steps, 127 or 128. One uncharged seed arms a timer and the first continuation, then N continuation starts each replace the sleeper, so there are N + 1 creations. A replaced sleeper that reaches the clock after the release finds its target's hold already open. The current sleeper's hold stays closed, so it adds no hop before the asserts. The test then awaits `supersededWakesForTesting == N` on the actor's side: each superseded hop ran `timerWokeJob` and was dropped at `timerWoke`'s generation check. A clock-return event or a quiescence check alone wouldn't show that.
  - **The second snapshot** asserts hops and attempts together. The charges are 2N: 254 and 256, giving **3 and 4 attempts**, with N hops. A design missing the hop charge stays at 1 and 2.
  - **Then teardown:** the current sleeper's hold is released at teardown, after the asserts. Its hop, live or superseded by `endAll`, is one more charge (2N + 1). No assert counts it.
  - **What this pin kills** (r6 S-2): a charge put back at sleeper creation (rev 5's design). With the seed's order, creations take the odd charges and continuations the even ones, so that mutant gives 3 and 4 **before** the release, against 1 and 2. A yield moved into the detached sleeper isn't this pin's to kill: with every hop held, the continuations alone still give 1 and 2. The hop-only fixture kills it (below).
- **A superseded hop on charge 64** (r5 MF-1). 63 continuation starts, then one replaced sleeper's gated hop is released. It takes charge 64: one yield attempt, zero fires (the generation check drops it), and the replacement sleeper is unchanged (same generation, same target).
- **The literal counts move from the draft fix** (`wip/1076-fix` at c976770e, local and unbuilt). The replaced-sleeper test expected one yield per 64 starts; now starts cost nothing, and it becomes MF-2's pin. The cross-site test's sleeper start becomes a sleeper hop. The draft is re-cut once this plan is GO.
- **The site behind each probe** (S-3): P1's and P2's chains each assert that their steps arrived through `continueBatch` (a per-site count), so that both really reach the continuation site.
- **The sleeper, hop-only** (r5 MF-2). Rev 5.1's fixture re-armed from an `.afterBatch` follow-up, which is itself a charged continuation: 128 hops cost about 255 charges, so it couldn't tell the timer site's mutant apart at 127 and 128.
  - The fixture is now **one sleeper lifetime with no other charged job**. Each timer's step arms the next timer at `turn.now`. While the sleeper is awake an arm only pushes (`armDeadline`, TAc:638–647). An entry armed during a wake isn't due in that wake, because the due list is taken first (`timerWoke`). So each hop fires one timer, and the next hop fires the next.
  - On a test clock that returns at once, 127 hops give one yield attempt and 128 give two. `sleeperStartsForTesting` is 1, and the continuation starts are 0. The attempts are counted at the actor-side call site (`timerWokeJob`'s charge), so a yield moved into the detached sleeper gives none here: **this fixture kills the yield-relocation mutant** (r6 S-2).
- **Mixed, hops and continuations:** the old shape (each round re-arms from an `.afterBatch` follow-up) is kept for lifetimes. It asserts hops plus continuation starts, summed against the yields.
- **A completion burst** (r5 S-a, r6 S-1, r7 S-2): 128 workers held in `perform`, with **inert return handlers**: no mail, no timers, no follow-ups, and nothing a return schedules. Before the gate opens, the test observes all 128 inside `perform` (a count the held workers raise) and asserts the **baseline attempts: 2** for the 128 starts. It then opens the gate: exactly 128 actor-side completions (`complete` entries) step, and the attempts are **still 2**. This pins the unit (§3.1) and shows that a burst is bounded by the workers in flight, not by the budget.
- **The input cap yields to other inputs between batches: holds on main, no fix here** (from K2-3: the actor test `LandKeeperInputTurnTests.otherJobsRunBetweenInputTurns`, at LandKeeperInputTurnTests.swift:366, deleted with the actor path; recorded on #1076). Input turn batches stop at `inputTurnBatchLimit`. On the actor, other actor jobs ran between two batches. On the core, a job that a batch's step starts reaches the core only after that step, so it depends on how the next batch is reached:
  - **The exact predicate** (S-f) is `!outcome.record.isEmpty` in the tickless core drain (KM:2545). A batch refused or skipped before `appliedOrder` (a late re-entry outside the frame, KM:2541, which `continue`s) has an empty record and drains the next batch inline, in the same step.
  - **A batch that applied or rejected an input** has a non-empty record whether or not the land records, **because of one coupling** (S-h). On a non-recording land `makeTurnRecord` returns an empty record for actions and client events (LK:8300, :8354, :8718: their entries are built only `if behavior.recordsInputs`). The record turns non-empty only because `inputTurnBody` then sets `record.passes` whenever `appliedOrder` isn't empty (LK:9416–9420), and that assignment isn't guarded by `recordsInputs`. So the batch ends its step at `.awaitRecordTaken`, a worker, and the next batch runs after `.recordTaken`, in a later job. That worker is one of §3.1's charged jobs. **A future change that skips `passes` when nothing records would remove this hop**, and with it the yield between batches. K2-3's test (below) is the guard: it fails if that happens.
  - The batches with an empty record are the ones where nothing reached `appliedOrder`: skipped items, and decode or encode refusals before it.
  - **A batch whose record is empty** (nothing applied or rejected) loops to the next batch in the same step (`inputDrainStep`'s `while true`). Each pass removes its batch from the queue, so the loop ends with the queue. It is a long finite step, not a self-feeding loop, and no yield inside one step could help (§3.3, #1088).

  The failing-first test (`LandKeeperInputTurnTests.otherJobsRunBetweenInputTurnsOnTheCore`, written on `feat/1076-core-fairness-tests`) holds 74 inputs behind a freeze. The resume queues them in one step, and one drain takes them as a batch of 64 and a batch of 10. The first batch's step starts a job that reads the queue when it runs: 10 inputs left means it ran between the batches. **It is green on main** (`1076-red`, cloud1, Linux, 3 runs each: batches [64, 10], the job saw 10, on the default pool and under `taskset -c 0`), through the record hop above. That run doesn't make it exact: `.awaitRecordTaken`'s completion can step before an unrelated actor job, and then the job would see 0 left. So the K2-3 test that needs exactly 10 left holds at the record hand-off (`LiveLandTurnsHoldPoint.recordHandOff`, LLT:40–45, held at LLT:525) and lets the job run there. So this plan adds no fix, and the worker hop folded at a0531001 (`.continueInputDrain`) is withdrawn. The test moves to K2-3 (#700) as a plain core test.
  - **Recording land: a note, not a test.** There the record hop waits for the recorder's take. Whether the job or `.recordTaken` steps first is then a race between two hops, so a test would be flaky, not a check.
- **The probes** (§Probes), on the cloud: one CPU on Linux (`taskset -c 0`), the strict one-thread pool on a macOS cloud or CI host, and the default pool, each run under `timeout 120`, with the worker width printed. They are evidence for the plan, not CI gates.
- `swift test` and the turn core's benches unchanged in output.

**Mutants** (cloud), each isolated to one site, and the test that kills it:
- the charge removed at `ownJob(.continuation)`: the continuation cadence test;
- at the remainder wake: the remainder-wake test (the edge-wake test passes);
- at the edge wake's `ownJob`: the edge-wake test. In the remainder-wake test (S-g, units), the case with **127 remainder wakes** fails too: with the seed's edge wake that is 128 charges, so 2 yields, and the mutant gives 1. The case with **126 remainder wakes** (127 charges) gives one yield attempt either way, so it can't see this mutant;
- at `timerWokeJob`: the hop-only sleeper test (127 hops give one attempt instead of the mutant's none, 128 give two instead of none);
- at `launch` and at `launchGate`, each on its own: that site's worker cadence test (r5 S-d);
- a charge put back at `startSleeper` (rev 5's design): MF-2's pin, before its release (3 and 4 attempts against 1 and 2);
- the yield moved into the detached sleeper (the shape MF-2 rejects): the hop-only sleeper fixture, whose attempts are counted on the actor (r6 S-2). MF-2's pin can't see it;
- the shared counter split per site: the cross-site test;
- not a mutant: a worker charged at creation (today's `launch`) instead of at its task's start. Both are on the actor, so no count tells them apart. The move keeps every charge in the order the jobs run, which the bound in §3.1 is stated in;

**Performance** (S2): `TurnsBench` and `TurnsMailboxBench` A/B in instructions, base and change in one container from the pinned image, each cell against the A/A floor. Cells:
- today's;
- an active mailbox with wakes;
- due-now timers and real-sleep timers, with the wake-to-dispatch tail latency (p50, p99, max) in the real-sleep cell (S-2).

The added cost is one increment and one compare per own job's start, the sleeper's hops included, plus one increment per start for the per-site counts if they stay in release (§3.6). A regression above max(0.5 %, 3 × the A/A spread) stops for the maintainer.

## 5. #954's checklist

| Row | This plan |
|---|---|
| D1–D6 | Not applicable: no flow, no join path. |
| D7 | Related, not handled here: the scheduling choice at the source is #954's chain API (§3.5); this is the backstop. |
| D8 | **Handled:** `continueBatch`, `.afterBatch`, the mailbox's two wakes and the sleeper's hops are covered by §3.1 and §3.2, not only `launch`/`launchGate`. A sleeper's start isn't a job on the actor and isn't charged. |
| D9 | **Handled in two steps:** fixed defaults now; the host policy and the opt-out in §3.4's step 2. The custom executor is rejected with its reason. |
| D10 | **Covered by path A, two re-arms traced separately** (MF-4). Both are production worker chains that end in `turn.request(.syncFollowUp…)` (KM:1911) → `launch`, run by `LiveLandTurns.perform`'s `.syncFollowUp` (LLT:502), so #1074's budget bounds both and §3.1 keeps that charge. (1) **Leftover joins:** ready joiners left over a commit's flip budget → `scheduleJoinSyncTurn(after: .zero)` (LandKeeper.swift:7876) → a `.joinSync` follow-up. It re-arms while the port reports joins awaiting sync, and the stock adapter clears that by flipping them (#1083 D10 (a)). (2) **Retained events:** `keepsEvents` → `requestSyncTurnAfterThisTurn(reason: .keptEvents)` (LandKeeper.swift:7882) → an `.afterTurn` follow-up. With the stock adapter it is unreachable: `keepsEvents` is false after every committed phase (#1083's P7). A custom transport can still reach it, and `KeepsEventsTransport` pins that chain to a bound. |
| D11 | **Handled:** each path has a failing-first test and a cadence test with literal counts, the site behind P1 and P2 is asserted (S-3), and the charges stay test-visible (`launchYieldsForTesting` becomes `ownJobYieldsForTesting`, a count of executed yield attempts, with a per-site count of job starts beside it). |
| D12 | **Partly handled** (S-g). Each probe ran on one CPU on Linux (`taskset -c 0`) and on the default pool. **The strict one-thread macOS cell is still pending**: no macOS host has been free. The Linux width fields report CPU availability (`activeProcessorCount`, `Cpus_allowed_list`), not the number of worker threads, so a one-CPU Linux run isn't a one-thread run. The parallel suite's tests assert counts, so they don't depend on the pool; the wall-clock step's tests run on CI's default pools. |
| D13 | Not applicable: no waits. |
| D14 | **Answered, with #745 kept open.** This plan splits no segment. A yield, though, can move a continuation or a timer's wake relative to another live entry, and the mail ledger doesn't place continuations: that is #745's open limit (`MailReplayTests.swift:169`). Timer wakes grouped in replay are #756's (TAc:507), which the yields touch the same way. The yields add live orderings that fall in that gap for an adopter that records mail and also runs continuations. The plan's other live scheduling changes (a worker's `perform` delayed, a submit taking mail before a pending wake) are stated in §3.1 as changes, not as covered by these two issues (r6 S-4). The keeper's core has no mailbox yet. #745 stays open, and this plan doesn't close it. |
| D15 | Not applicable. |
| D16 | **Handled, as measured:** between two executed yield attempts on an actor, at most `budget` of its own jobs start, for any mix of A, B1, B2, C (the sleeper's hops) and D. The charge and the yield are in the same job, on the actor (§3.1, MF-2). The loops inside one entry (E, E2, E3) are #1088's. A yield attempt is a scheduling opportunity, not a hand-off. |
| D17 | Not applicable: no port condition. |
| D18 | **Unchanged and stated:** no new cross-core call. The yields create no pending state (§3.1), so `query`'s "an idle core flushes before return" and `submitSyncStream`'s "steps an idle keeper at once" (KeeperOwner.swift:614) hold as today. The seam's contract is written once, in #1083's §4.2.1, and cited here. |
| D19 | **Moved to #1088** (§3.3): the per-entry tripwire and its action. Bounded fairness inside a segment (the one-queue spill) stays with #954's chain API, with the contract rev 3 listed. |
| D20 | Not applicable: this plan adds no **new** cross-actor request; the yields are in the core's own jobs. The existing writer-drain follow-up is out of scope here (#1084's D20 row). |
| D21 | Not applicable here: the input-turn and slot waits that #953 excludes belong to #954's flow `Wait` (#1084's D21). This plan parks no wait. |
| D22 | **Handled, scoped** (§3.6, r6 S-5): the per-job hooks add no closure, existential or witness dispatch. They are `@inlinable` methods on the generic actor with a non-generic job kind. `@inlinable` isn't proof of specialization, so a dispatch check at the release call sites (optimized SIL or disassembly; GameServer, plus a mailbox adopter for the mail arms; r7 S-5) and the instruction A/B check it. #1087 owns the cutover's own specialization. |

## 6. Risks

- **A yield isn't a hand-off.** The probes measure a bystander's progress; the claim stays "offers the thread back".
- **The empty-to-non-empty wake is charged at its start.** Several such wakes can be pending, one per time the ring went from empty to non-empty (S-1), and each is charged when it runs. Nothing outside the actor writes the counter.

## Probes

Environment: reading at 3c728337 (`git show`/`grep`, the LSP's `documentSymbol` on TAc, macOS). Rev 2's reads are at 3c728337 by grep: another session held the build slot, so no LSP. P1–P5 run 1 ran on the Linux cloud worker (job 1076-p1p5 at 244ba6ed), and run 2 too (job 1076-run2 at 4629cb5e).

**Stopper variant per run** (S-c). The tables below are history: each is valid for its own harness.

| Run | Harness | Stopper |
|---|---|---|
| 1076-p1p5 (run 1, 244ba6ed) | the probe | `.stop` 20 ms after the chain's first step |
| 1076-run2 (run 2, 4629cb5e) | the probe, rev 2's oracle | a ready latch, then `.stop` 20 ms after the chain's first step |
| 1076-red (cb2221a6) | `CoreFairnessTests` | `.stop` sent the moment the stopper ran, after the chain's first step (no sleep) |
| 1076-red2 (8189b075) | `CoreFairnessTests` | `.stop` 20 ms after the chain's first step |
| 1076-fix-run (c976770e) | `CoreFairnessTests` and the cadence tests | as 1076-red2 |

Run 2's default-pool `fair` and 1076-red2's default-pool reds (`selfQueue`, `selfMail`) both used a 20 ms stopper. What differs is the harness: the probe has a bystander pinging every 1 ms and a ready latch, and the tests don't. Rev 4 put the difference down to an immediate stopper, which was wrong.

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
  - E loops on **any** pool. The default pool's `cap` matches "the actor's job never ends", so the case for #1088 doesn't depend on the pool's width.
  - B1, B2, C and D hold one CPU to the cap and stop within ~21 ms (D: ~0.2 s) on the default pool.

  What it doesn't show: run 1 predates rev 2's oracle. It has no ready latch, no bystander, no worker width and no stopper-start evidence, so a one-CPU `cap` couldn't be told apart from "the stopper never got scheduled". That is the starvation itself on one thread, but not proven so on one CPU. Run 2 used the oracle below, on Linux under `taskset -c 0` and on the default pool; the strict-pool macOS cell wasn't run (no macOS host was free).
- **P1–P5, run 2 (done, cloud; results below): failing-first, one per path, rev 2's oracle, shipped in this PR at rev 3** (MF-3: rev 2 changed only the plan; the file still had rev 1's oracle). `Notes/plans/2026-12-05-core-fairness-probes.swift`, self-contained (nothing from the test target's `Support/`). A chain on a turn core reschedules itself through one path:
  - P1: B1 (`.afterBatch`);
  - P2: B2 (`turn.queue` behind its own unheld key);
  - P3: C (a timer at `turn.now`);
  - P4: D (mail its `flush` posts to its own core);
  - P5: E (a send its `flush` makes to its own core), with two more fixtures: E2 (`selfQuery`, an answer whose output makes `flush` query again) and E3 (`abandonLoop`, an abandonment that restarts the key, arms an `.afterWork` follow-up and ends the key). E2 and E3 were expected by reading, and run 2 was their first run.

  The oracle (rev 2, in the file since rev 3):
  - **A ready latch.** The stopper task signals that it is running before the chain starts. A run whose stopper never started is reported as "no evidence", not as starved.
  - **An independent bystander.** A second actor pings itself every 1 ms. Its ping count while the chain runs is the measure, not `.stop` alone.
  - **Counts.** Steps, and the bystander's pings during the chain. The per-site yield counts exist only after the fix, in the code PR's tests.
  - **A verdict per run:** `fair` (stopped), `starved` (capped, zero pings), `capped-with-bystander`, or `inconclusive` (the stopper wasn't ready within 1 s). That 1 s isn't the real bound (r5 S-f): `SelfChainStarted.wait()` ignores cancellation, so the task group's timer child can't end the latch child, and the group waits for it. The process timeout below is the backstop.
  - **The worker width.** `ProcessInfo.activeProcessorCount`, the CPUs allowed (`Cpus_allowed_list` from `/proc/self/status` on Linux) and `LIBDISPATCH_COOPERATIVE_POOL_STRICT`, printed beside the result. Under `taskset -c 0` that is one CPU, not one thread: the Linux pool can time-slice more workers on it. `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` is the one-thread run, and it needs a macOS host: a macOS CI runner or cloud host, not the Linux cloud worker and not the Mac build slot (nit).
  - **An out-of-process hang bound** (`timeout 120 swift test …`): the start call is `.ignoresCancel`, so `.timeLimit` can't end a stalled chain. The chain's 150,000-step cap stays as the in-process bound.
  - Rev 1's rule "a path that ends `.stop` on one thread before the fix is not a starvation path, and the plan drops its fix" is withdrawn: under one CPU, `.stop` can come from time-slicing. The decision reads the bystander's pings and the per-site counters.

  E, E2 and E3 end at their cap on every pool. They are #1088's (§3.3), and no change in this plan ends them.

  **Run 2's results** (job 1076-run2 at 4629cb5e; cloud, x86_64 Linux, Swift 6.4.3, debug; 7 paths × 2 pools × 3 runs = 42 runs; the full table is the cloud report `reports/1076-run2`):
  - **Every run is conclusive:** `stopperReady=true` and `answered=true` in all 42, and none hit the 120 s bound. The strict one-thread pool wasn't run: no macOS host was free.
  - **B1, B2, C, D** (`afterBatch`, `selfQueue`, `dueTimer`, `selfMail`): on one CPU (`taskset -c 0`) the chain runs to its 150,000-step cap; on the default pool every run is `fair` (3/3). On one CPU, 11 of 12 runs read `starved` (0 pings). The exception is `afterBatch`'s run 1, `capped-with-bystander` with 1 ping: one time slice reached the bystander once, which is the time-slicing that `taskset -c 0` allows (one CPU, not one thread). Runs 2 and 3 of that path are `starved`.
  - **E, E2, E3** (`selfSend`, `selfQuery`, `abandonLoop`): capped on both pools. On one CPU, `starved` with 0 pings; on the default pool, `capped-with-bystander`, with 143 to 1,331 pings (the bystander ran on another worker, while the chain still never yielded).
  - **E2 and E3**, first runs: both fixtures compiled unchanged and loop as §2 reads them.
  - **The "other way" check:** none. No path ended `fair` on one CPU, and none was `starved` on the default pool where it was expected to be fair.
  - **So:** every path in §2 is a starvation path on one CPU before the fix, and E, E2 and E3 never end by themselves on any pool. That is the failing-first evidence step 1 turns into tests, for B1 to D here and for E, E2 and E3 in #1088.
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

- **P10 (verified, read; rev 5.3, r6): the CI wiring and the fixture's holds.** At 3c728337:
  - `build-and-test.yml:285–297`: the Linux `Run wall-clock tests` step, `shell: bash`, `set -o pipefail`, one invocation (`WallClockCadenceSmokeTests`) into `wall-clock.log`, and the summary row at :325;
  - `build-and-test.yml:355–361`: `turns-release` runs `SwiftStateTurnsTests` in release, and `LaunchYieldTests` is in that target (`Tests/SwiftStateTurnsTests/LaunchYieldTests.swift:7`); `:398`: the exclusivity-checked release run;
  - the macOS upload lists `tests.log` only (:937–938), and the Windows workflow's upload is at `build-and-test-windows.yml:302–305`;
  - `Fixture.swift:262`, `holdAfterWake(_:skipping:)`, holds wakes, not cancelled returns. `Fixture.swift:26`'s `wait(_:)` is the shape a cancellation-insensitive hold takes. `safeTaskSleep(until:)` is `package` (`SafeTaskSleep.swift:77`), beside the `safeTaskSleep(for:)` that `LaunchYieldTests` uses (:42).

- **P11 (verified, read; rev 5.4, r7): the sleeper's task and the restart pin's keys.** `startSleeper` runs each sleeper in `Task.detached` (TAc:666), so sleeps reach the clock in no fixed order against their creation. Each chain step arms an earlier deadline than the last (`armDeadline`'s cancel-and-start, TAc:646–648), so the sleepers' targets are distinct and strictly decreasing: a hold keyed by target finds the current sleeper as the smallest.

## Questions

- **Q1 (maintainer):** one hop budget per actor for A, B1, B2, C and D (recommended, §3.1), or one per path in `maxFiresPerWake`'s shape?
- **Q2:** moved to #1088 with path E (maintainer, 2026-12-05).
