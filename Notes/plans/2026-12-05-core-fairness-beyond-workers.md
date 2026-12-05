# Turn core fairness beyond effect workers (#1076)

**Status:** rev 3, plan only, for review. Code starts after K2-3 (#700) merges: `TurnCore` and `TurnActor` are shared with it.

**Rev 3** answers Review r2 (pullrequestreview-6200396152, 4 must-fix, 3 should, 1 nit, and a trade-off now in Q2):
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

So the empty-to-non-empty wake is charged when it runs, not when it is created. The bound is on charges, not on tasks in existence. **Several edge wakes can be pending at once** (S-1): a take empties the ring, a `flush` posts again, and that post finds it empty and schedules another wake while the first is still queued. Charges then pile up only as those wakes run, each charged at its start. The edge wake and the remainder wake are tested separately: P4 exercises both, and either alone would mask a mutant at the other. **What the bound says:** between two yield attempts there are at most `budget` charged jobs, for any mix of sites. A yield attempt is a scheduling opportunity, not a guaranteed hand-off.

Why one counter, not one per path: a chain can alternate paths (a worker's completion arms an `.afterBatch` follow-up whose step launches a worker). Per-path counters bound each path but let an alternating chain take up to (number of paths) × N hops between yields; one counter bounds every mix at N. The cost on a path that never chains is the same as today's launches: one increment per job.

The yield is placed before the job reads anything, so, as Review r5 on #1074 found for workers, only immutable values cross it, and the job reads the core's current state when it runs. **No new core state:** a pending continuation or wake exists today between its creation and its run, and other jobs on the actor can run in that window. The yield widens the window; it doesn't create one. In particular, `core.queued` is still empty between segments, so `submit`'s fast path, `query`'s "an idle core flushes before return" (TAc:105–121) and the cross-core seams (#1083's §4.2.1, D18) hold as today (MF4).

### 3.2 The sleeper: every wake counts (decision F2, MF7)

The sleeper is a detached task, not a job on the actor. It counts **every** wake it makes (each `timerWoke` hop, TAc:667–674), slept or not, and every `budget`-th one runs `await Task.yield()` before the hop.
- Rev 1's "unslept round" test is dropped. Reading the clock before and after can't see a target that became due between the read and `SystemTurnClock.sleep`'s own read, and a custom `TurnClock` may advance and return synchronously.
- Counting every wake costs one yield attempt per `budget` timer wakes, whatever the clock.
- A sleeper that is **replaced** (an earlier deadline, `startSleeper` again) starts its count at zero, but its start is itself a charged job (§3.1). So a chain that replaces the sleeper each round is bounded by the shared counter.
- Request, gate and barrier deadlines share the heap and the sleeper (`armDeadline`), so this covers them too.
- **What changes for a sleeper that slept** (S-2). A periodic timer's sleeper now attempts a yield every 64 wakes, even when it slept through all 64. Other actor work can run between the wake and its dispatch. That work can cancel or replace a timer, or win a barrier timeout race. A superseded wake is already fenced by the sleeper's generation and incarnation (TAc:666–674), and a release that steps first wins, as it can today when another job lands first. The real-sleep cell measures wake-to-dispatch tail latency (p50, p99, max) against base.
- `hopBudget` and its opt-out (§3.4, step 2) govern the sleeper's counter too: one setting for both counters.

### 3.3 Path E and the synchronous loops: a tripwire, not a spill (decision F3)

E, E2 and E3 (§2) loop inside **one** segment. A yield can't help there, because the segment is synchronous. Rev 1 capped the segment and spilled the rest into a continuation. Review r1 showed what that costs: a new state (between segments, with `core.queued` non-empty) that every entry has to respect:
- `submit`, `query`, `complete`, `timerWoke`, `mailboxWoke`, `callerCancelled` and the mailbox prelude;
- cancellation of a spilled call;
- what a continuation carries, `Turn.now` and quiescence;
- the synchronous cross-core seams, and replay's ledger.

**F3: a per-entry step tripwire.** It counts every step one actor entry runs, wherever in that entry the step runs, and acts once past the budget.
- **Where the count resets** (MF-1): in `beginEntry` (TAc:130–137), which every entry calls before its mailbox prelude (`takeMailBeforeStep`, TAc:212–231). Step 4 audits the list of entries: `submit`'s idle path, `query` outside a segment, `complete`, the gate's return, `timerWoke`, the deadline, `mailboxWoke`, `callerCancelled` and `continueBatch` (TAc:118, :197, :288, :313, :328, :352, :431, :439, :522, :590, :694, :702, :755). A `query` made inside a segment skips `beginEntry` (TAc:118), so it carries the count; that is E2's path.
- **What it carries through:** the prelude's mail steps (`takeMail`, `takeStaged`, each draining its products inline), the segment that follows the prelude, the entry's own step, `runSegment`'s drain, and every nested query answered in place. An E2 loop reached by mail stays in the prelude, and the count, reset only once per entry, sees it.
- **What counts:** every `enterStep`. That covers the initiating dispatch (an idle `submit`'s admit steps with `inSegment == false` and counts), mail, answers, abandonments, wait ends, releases, due follow-ups and queued sends. A pop that is refused or re-parked runs no machine code and doesn't count. It can't loop by itself, because only a step's products queue more.
- **Where the check sits:** in `enterStep`, before the step: if the entry has already run `maxStepsPerEntry` steps, the step doesn't run and the tripwire acts. So exactly `budget` steps run, and step `budget + 1` trips. A new entry starts again at zero.
- **The budget:** `maxStepsPerEntry`, `package`, default 1,048,576 or step 0's figure (1,000× the largest entry measured in `swift test` and the GameServer E2E). A test override sets it small.
- **The diagnostic** (nit): the tripwire names a fixed dispatch kind (`input`, `query`, `mail`, `abandonment`, `waitEnd`, `release`, `followUp`), passed by each `enterStep` caller. It doesn't call `caseName`: `String(describing:)` can run the adopter's code on the failure path. The text is fixed: `TurnCore: one entry ran <budget> steps; the last was a <kind>: a flush, answer or abandonment that feeds its own core on every step (#1076)`.
- **Replay is exempt** (MF-2). A replaying core (`core.mailReplay != nil`) doesn't count. `takeStaged` ignores the mail budget ("the record fixed where each one steps", TAc:254–262), and a mail step doesn't take an ordinal. So a record of many small mail-only live wakes replays as one long prelude, which could pass a budget no live entry came near. The record is finite, and a live entry that looped tripped live before its record went on, so exempting replay hides no live loop. The guarantee is therefore narrowed: **a live entry runs at most `budget` steps**. The alternative, counting per live wake in replay, needs the ledger to record wakes, which it doesn't (#756).
- **What it is:** a witness, not a fairness bound. It makes E, E2 and E3 fail loudly and finitely instead of hanging.

**The action is one switch** (Q2), `TurnCore.overrunAction`, `package`, chosen by the maintainer's answer to Q2 and fixed at `init` with that default:

```swift
// in enterStep, before the step
if stepsThisEntry == maxStepsPerEntry { overrun(kind); return }
stepsThisEntry += 1

// overrun(_:)
switch overrunAction {
case .haltCore: halt(.overrun(kind))          // Q2 a1, §3.3.1
case .stopProcess: fatalError(overrunMessage(kind))  // Q2 a2
}
```

Under a2, `enterStep` never returns from the over-budget step. Under a1, every `enterStep` caller has to handle "the step didn't run" (§3.3.1).

**Why a2 is on the table.** It is the core's existing stance on misuse: `query` from inside a step (TC:703) and a step inside a read (TC:705) stop the process. **Why a1** (Review r2): the repository's rule for sync errors is to log and close the affected land, not the process. F3 can also fire on finite, valid work:
- a large configured release or mail batch;
- a long finite series of sends from `flush`;
- an `endAll()` that queues one abandonment per open request.

On a shared host, one land's segment would take every land down. The budget is calibrated against tests and the E2E run, which isn't a supported bound.

#### 3.3.1 The halt path (Q2 a1) and its cost

Under a1, an overrun ends **that core** as a terminal failure. What a halt has to do, and where each piece costs:
1. **The over-budget step doesn't run**, and the segment stops popping. That moves the core into a new state, *halted*, which every entry checks first: one branch per entry, the same cost class as `rt.ended`'s checks.
2. **Settle every caller, once** (MF-a1-2). A reply that a step already staged (`rt.replies`, `repliesAfter`) is **published as staged**: its step ran, and its answer is the machine's. Only a caller whose step never ran is answered `TurnError.closed`, in `InputID` order: one queued in `core.queued`, one parked behind a key, or a barrier waiter. It is `endAll`'s settling, but with no hook steps: no `handleWaitEnded(.ended)` and no `handleAbandoned`, because a halted machine runs no more code. A `repliesAfter` entry whose request is abandoned by the halt is published as staged too, without waiting for that request.
3. **Fence late work.** Requests are abandoned without stepping and their workers cancelled. A late completion is dropped at entry: `complete` checks *halted* before `entryBoundary`. Timers and deadlines are dropped, and the sleeper is cancelled. A pending continuation or mailbox wake does nothing on a halted core.
4. **Stop control inputs too.** Unlike `endAll`, after which "control inputs … still step" (Turn.swift:101–113), a halted core steps nothing. This is why halt isn't `endAll` plus a flag.
5. **`query` on a halted core, and a halt inside a query.** `query` returns an `Answer` synchronously and can't be refused. So the machine supplies one: a new requirement `answerWhenHalted(_:) -> Answer`, whose default calls `fatalError` (an adopter that never halts pays nothing). Or `query` traps on a halted core, which keeps a2's behaviour for that one entry. Recommended: the requirement. It serves two cases:
   - a `query` made after the halt;
   - **a halt inside a query** (MF-a1-1): the keeper's `callOut` → the adapter's `nestedQuery` → an E2 loop in its answer trips the tripwire. The query returns `answerWhenHalted(query)` instead of the interrupted answer. For the adapter's nested queries that is the port's failure value: `.landFailed` for the phase, `.failed` for the settle, `.notAdmitted` for the in-step join (#1083 §4.2). The keeper reads it in the same turn and ends the land there.
6. **Tell the host.** `onHalt: (TurnHalt) -> Void`, set at `init`, is called once, outside any step, after the settling. Its mapping depends on which core halted:
   - **The adapter's core** halting is a land failure the keeper can still apply. The route depends on where the halt happened, by #1083's §4.2.1:
     - **outside a keeper step:** the hook closes the output gate and notes the failure in the keeper's mailbox (`closeAndNoteOutsideTurn`, then `submitNotedFailure`), and the keeper ends the land in its own turn, as any adapter failure does today;
     - **inside a nested query** (the keeper's step is running): `submitNotedFailure` is forbidden there (a send that queues behind the step). The hook goes through the keeper's reentry sentinel instead, as `refuseNestedQuery` does: it notes the refusal, notes the failure and closes the gate. With `answerWhenHalted`'s failure value, `callOut` then ends the land in that turn.
   - **The keeper's core** halting can't end the land through a keeper turn, because that core steps nothing any more. Its hook closes the output gate (as the reentry sentinel does), marks the land failed in the host's `LandManager` with a new failure kind, `.coreOverrun` (a public enum case; its Public API section states the switch break), and removes the land outside the core. Removing it the way `LandManager` removes a land whose keeper ended is an assumption that step 4 checks. What a normal end does in keeper turns is then **skipped**: the final record, the leave turns and the destroy hooks. The removal still has to end what the land's other parts hold, outside the keeper's core:
     - the adapter: its sessions are closed with a land-failure close, its lag timer and workers are stopped (its own core's `endAll`), and its outbound writer is finished;
     - the record writer, when the land records: it is closed and the record **marked truncated** (no final entry follows), so a replay reports a truncated record instead of a divergence.

     Each is a step in the removal path, with a test.
7. **Replay.** Exempt, as above.

**Switching later.** `overrunAction` is `package`, as are the halt path's types. Choosing a2 now and a1 later changes no public API and is source-compatible. Only `answerWhenHalted` would be a new `TurnMachine` requirement, with a default, when a1 lands.

**Cost summary for the maintainer.**
- **Code:** a halted state in `TurnCore`, its check at about 13 entries, a settle-without-hooks pass, the `answerWhenHalted` requirement, the `onHalt` hook, and the keeper's and the adapter's mappings.
- **Tests:** one exit-free test per loop (E, E2, E3) and per settle class (queued, parked, barrier, staged reply), a late completion, a control input after the halt, and `query` after the halt.
- **Behaviour lost:** a halted keeper's land loses its final record and its leave and destroy hooks.
- **a2 by comparison:** one `fatalError` line, its exit tests, and no new state.

**Rejected for now: the spill, in the classic shape.** Tokio's coop budget (128 polls per task), Akka's dispatcher `throughput` and Erlang's reductions (about 4,000 per slice) bound a turn's work and put the remainder back at the head of **one** queue, so every other entry stays behind it. For the turn core that means:
- every entry (above) either drains `core.queued` first or queues behind it, re-checked after the mailbox prelude;
- `callerCancelled` withdraws from the deferred FIFO too, with its waiter and scope bookkeeping, while control inputs still step;
- a defined boundary for what crosses the split: `Turn.now`, quiescence, timer re-validation, barrier release against timeout, and product order;
- synchronous cross-core calls get a stated precondition when the callee has pending work;
- the mail ledger records the boundary, the open #745 limit.

That is a redesign of the core's entry contract. It belongs with #954's chain API (D19, D7), if an adopter ever needs bounded fairness inside a segment. Until then F3 makes the loop a bug that can't hide.

### 3.4 The policy, the opt-out and the executor

The maintainer's direction: the core fixes the loop, the host sets the policy.
- **Step 1 (this plan's code):** the mechanism with fixed defaults, `package` constants as `launchYieldBudget` is today: the hop budget 64, the sleeper's 64, the entry tripwire 1,048,576 (or step 0's figure), and the tripwire's action per Q2.
- **Step 2 (a follow-up in this issue):** a public `TurnCore.Fairness` value (`hopBudget`; `nil` for "unconstrained", Tokio's `task::unconstrained`) passed to `TurnCore`'s initializer with the default above, and a host setting on `NIOLandHostConfiguration` that reaches the keeper's core and the adapter's (#546 B1). Its Public API section in the PR names the initializer's new defaulted parameter (source-compatible). The tripwire has no opt-out: it fires only past a budget no measured entry came near.
- **A custom `SerialExecutor` that owns the drain policy** (Akka's dispatcher `throughput`): rejected here. An executor sees jobs, not which of them the core scheduled for itself, so it can't tell a self-feeding chain from a busy actor; `LandExecutorHost` stays as it is.

### 3.5 The source-side choice (D7)

#1076's last comment asks every follow-up to say when it runs (`.now`, `.nextTick`, `.after(delay)`), with deferral as the default for re-checks. That belongs to #954's chain API (D7). This plan is the backstop that holds when a source gets it wrong.

### 3.6 Implementation notes

- **The tripwire's default:** step 0 has no figure yet, so `maxStepsPerEntry` defaults to 1,048,576 until it gives one.
- **The diagnostic's kind:** the template reads "an input" for that kind. Steps outside the seven kinds take the nearest one: a completion, a timer's fire and a stale result count as `input`, and a gate's return as `followUp`.
- **Counting the sleeper's yields:** the detached sleeper can't write core state, so `timerWoke` gains a `yielded:` argument and the yields are counted on the actor.

## 4. Order

After K2-3 merges, one pull request, one commit each:
0. **Measure** the largest entry (steps per entry, §3.3's count) across `swift test` and the GameServer E2E, with a debug counter, to set F3's default.
1. The failing-first tests move into `Tests/SwiftStateTurnsTests` as real tests, red at this commit, each with the plan's link in its doc. They are the seven fixtures of `2026-12-05-core-fairness-probes.swift`, as shipped in this plan's PR: B1, B2, C, D, E, E2, E3. In CI they assert counts, not wall clock (below).
   - **B1, B2, C and D stop through a timer, in the probe's shape.** A task that waits for the chain's first step sleeps 20 ms, then sends `.stop`, as `LaunchYieldTests.timerRunsBesideTheChain` does. The test expects the chain to end stopped, not at its cap.
     - A stopper that sends `.stop` the moment it runs was green on main under `taskset -c 0` (`1076-red`, 12 of 12 case runs), while the probe's 20 ms timer ended at the cap 12 of 12.
     - Likely reason (not verified): the immediate stopper is woken by the chain's first flush, so it is queued while the chain is still between its first job and its next. A timer fires 20 ms in, once the chain's jobs follow each other on the thread it already holds.
   - **They can't be red on the default pool.** The defect is a chain that holds its thread. On a pool with a spare thread, the stop's sender runs there, and the actor serves the stop in order between the chain's jobs (B1 to D each reschedule through a new job). Only a one-thread pool shows the starvation: the strict pool on macOS, or one CPU on Linux, where time-slicing can still let one run through.
2. §3.1: the shared counter at the six job sites, charged as its table says.
3. §3.2: the sleeper's per-wake count.
4. §3.3: the tripwire, its count's resets and its action per Q2's answer; under a1, the halt path of §3.3.1 in its own commit.
5. The solutions entry `2026-12-05-never-suspending-effect-chains-hold-a-pool-thread.md` gains the paths beyond workers, and a new entry for the synchronous loops ("a send, query or abandonment that feeds its own core loops inside one segment; no yield helps").

Step 2 of §3.4 is a later pull request in this issue.

**Tests** (MF-3): CI gates on **exact counts and site-isolated mutants, not wall clock**. A probe's bystander and stop timing are diagnostics, reported on the cloud, never a CI pass or fail. A run whose observation window was missed (the stopper not ready) is "inconclusive", never green.
- **Cadence, per job site, with literal counts** (127 charges give one yield, 128 give two), as `LaunchYieldTests` does: continuation, edge wake, remainder wake, sleeper start, sleeper wake. The edge wake and the remainder wake are separate tests (S-1). A mixed chain (worker → continuation → mail → worker) shows one counter across sites.
- **The site behind each probe** (S-3): P1's and P2's chains each assert that their steps arrived through `continueBatch` (a per-site count), so that both really reach the continuation site.
- **The sleeper:** 128 wakes give two yield attempts on a test clock that returns at once. A sleeper replaced every round is charged at each start: that is the case that kills the missing-start-charge mutant (S-2), which P3 alone can't.
- **The tripwire** (F3), with fixtures for E, E2 and E3, a small override budget, and the fixture's own cap above it:
  - budget − 1 steps and exactly budget steps in one entry don't trip;
  - budget + 1 trips;
  - a fresh entry starts again at zero;
  - E2 reached through the mailbox prelude and E2 reached through the main drain both trip, at the same count;
  - a replaying core of a recording of many small mail wakes, at a small override, completes without tripping (MF-2).

  Under a2 these are **exit tests on Linux, debug and release**: each asserts the exact diagnostic text and the exit, on the cloud. No crash probes run on the Mac. Under a1 they are ordinary tests that read the halt, the settled callers and `onHalt`'s one call.
- **The input cap yields to other inputs between batches: holds on main, no fix here** (from K2-3: the actor test `LandKeeperInputTurnTests.otherJobsRunBetweenInputTurns`, at LandKeeperInputTurnTests.swift:366, deleted with the actor path; recorded on #1076). Input turn batches stop at `inputTurnBatchLimit`. On the actor, other actor jobs ran between two batches. On the core, a job that a batch's step starts reaches the core only after that step, so it depends on how the next batch is reached:
  - **A batch that applied or rejected an input** has a non-empty record whether or not the land records: `inputTurnBody` builds the record (`makeTurnRecord`) on every land, and only the recorder's submission is nil on a land that doesn't record. So the batch ends its step at `.awaitRecordTaken`, a worker, and the next batch runs after `.recordTaken`, in a later job. That worker's `launch` is already one of §3.1's charged sites.
  - **A batch whose record is empty** (nothing applied or rejected) loops to the next batch in the same step (`inputDrainStep`'s `while true`). Each pass removes its batch from the queue, so the loop ends with the queue. It is a long finite step, not a self-feeding loop, and no yield inside one step could help (§3.3).

  The failing-first test (`LandKeeperInputTurnTests.otherJobsRunBetweenInputTurnsOnTheCore`, written on `feat/1076-core-fairness-tests`) holds 74 inputs behind a freeze. The resume queues them in one step, and one drain takes them as a batch of 64 and a batch of 10. The first batch's step starts a job that reads the queue when it runs: 10 inputs left means it ran between the batches. **It is green on main** (`1076-red`, cloud1, Linux, 3 runs each: batches [64, 10], the job saw 10, on the default pool and under `taskset -c 0`), through the record hop above. So this plan adds no fix, and the worker hop folded at a0531001 (`.continueInputDrain`) is withdrawn. The test moves to K2-3 (#700) as a plain core test.
  - **Recording land: a note, not a test.** There the record hop waits for the recorder's take. Whether the job or `.recordTaken` steps first is then a race between two hops, so a test would be flaky, not a check.
- **The probes** (§Probes), on the cloud: one CPU on Linux (`taskset -c 0`), the strict one-thread pool on a macOS cloud or CI host, and the default pool, each run under `timeout 120`, with the worker width printed. They are evidence for the plan, not CI gates.
- `swift test` and the turn core's benches unchanged in output.

**Mutants** (cloud), each isolated to one site, and the test that kills it:
- the charge removed at `scheduleContinuation`: the continuation cadence test;
- at the remainder wake: the remainder-wake test (the edge-wake test passes);
- at `mailboxWoke`'s start: the edge-wake test (the remainder-wake test passes);
- at `startSleeper`: the replaced-sleeper test;
- the sleeper's count never reaching the budget: the sleeper cadence test;
- the tripwire's budget at `Int.max`: every tripwire case, under the out-of-process bound;
- the tripwire counting only queued sends: E2's and E3's cases;
- the count reset in `runSegment` instead of `beginEntry`: the E2-through-the-prelude case;
- the check after the step instead of before: the budget and budget + 1 cases, which see one step too many.

**Performance** (S2): `TurnsBench` and `TurnsMailboxBench` A/B in instructions, base and change in one container from the pinned image, each cell against the A/A floor. Cells:
- today's;
- queued-send bursts of 100 and 10,000 per segment (one compare per step);
- an active mailbox with wakes;
- due-now timers and real-sleep timers, with the wake-to-dispatch tail latency (p50, p99, max) in the real-sleep cell (S-2).

The added cost is one increment per self-scheduled job, one per sleeper wake and one compare per step. A regression above max(0.5 %, 3 × the A/A spread) stops for the maintainer.

## 5. #954's checklist

| Row | This plan |
|---|---|
| D1–D6 | Not applicable: no flow, no join path. |
| D7 | Related, not handled here: the scheduling choice at the source is #954's chain API (§3.5); this is the backstop. |
| D8 | **Handled:** `continueBatch`, `.afterBatch`, the mailbox's two wakes, the sleeper's wakes and its start are covered by §3.1 and §3.2, not only `launch`/`launchGate`. |
| D9 | **Handled in two steps:** fixed defaults now; the host policy and the opt-out in §3.4's step 2. The custom executor is rejected with its reason. |
| D10 | **Covered by path A, two re-arms traced separately** (MF-4). Both are production worker chains that end in `turn.request(.syncFollowUp…)` (KM:1911) → `launch`, run by `LiveLandTurns.perform`'s `.syncFollowUp` (LLT:502), so #1074's budget bounds both and §3.1 keeps that charge. (1) **Leftover joins:** ready joiners left over a commit's flip budget → `scheduleJoinSyncTurn(after: .zero)` (LandKeeper.swift:7876) → a `.joinSync` follow-up. It re-arms while the port reports joins awaiting sync, and the stock adapter clears that by flipping them (#1083 D10 (a)). (2) **Retained events:** `keepsEvents` → `requestSyncTurnAfterThisTurn(reason: .keptEvents)` (LandKeeper.swift:7882) → an `.afterTurn` follow-up. With the stock adapter it is unreachable: `keepsEvents` is false after every committed phase (#1083's P7). A custom transport can still reach it, and `KeepsEventsTransport` pins that chain to a bound. |
| D11 | **Handled:** each path has a failing-first test and a cadence test with literal counts, the site behind P1 and P2 is asserted (S-3), and the charges stay test-visible (`launchYieldsForTesting` grows into a per-site count). |
| D12 | **Handled:** each probe runs on one CPU on Linux, on the strict one-thread pool on a macOS cloud or CI host, and on the default pool, with the measured worker width. The CI tests assert counts, so they don't depend on the pool. |
| D13 | Not applicable: no waits. |
| D14 | **Answered, with #745 kept open.** F3 splits no segment, and a replaying core is exempt from it (§3.3). A yield, though, can move a continuation or a timer's wake relative to another live entry, and the mail ledger doesn't place continuations: that is #745's open limit (`MailReplayTests.swift:169`). The yields add live orderings that fall in that gap for an adopter that records mail and also runs continuations. The keeper's core has no mailbox yet. #745 stays open, and this plan doesn't close it. |
| D15 | Not applicable. |
| D16 | **Handled, as measured:** the self-rescheduling paths make a yield attempt within a counted bound (A, B1, B2 and D by the shared hop count; C by the sleeper's wake count), and the synchronous dispatches of one entry are counted and stop at the tripwire (E, E2, E3). A yield attempt is a scheduling opportunity, not a hand-off. |
| D17 | Not applicable: no port condition. |
| D18 | **Unchanged and stated:** no new cross-core call. The yields create no pending state (§3.1), so `query`'s "an idle core flushes before return" and `submitSyncStream`'s "steps an idle keeper at once" (KeeperOwner.swift:614) hold as today. The seam's contract is written once, in #1083's §4.2.1, and cited here. |
| D19 | **Handled as a failure, §3.3:** the per-entry tripwire, whose action is Q2's (halt the core, or stop the process). Bounded fairness inside a segment (the one-queue spill) is left to #954's chain API, with the contract it needs listed. |
| D20 | Not applicable: this plan adds no **new** cross-actor request; the yields are in the core's own jobs. The existing writer-drain follow-up is out of scope here (#1084's D20 row). |
| D21 | Not applicable here: the input-turn and slot waits that #953 excludes belong to #954's flow `Wait` (#1084's D21). This plan parks no wait. |

## 6. Risks

- **The tripwire can fire on valid work.** Examples: a large configured batch, a long finite run of sends from `flush`, an `endAll` over many open requests. Step 0 sets the default far above anything measured. Under a2 an overrun stops the process; under a1 it ends that core, at §3.3.1's cost. A counter with no action leaves the loop running and hidden (Q2 b).
- **A yield isn't a hand-off.** The probes measure a bystander's progress; the claim stays "offers the thread back".
- **The empty-to-non-empty wake is charged at its start.** Several such wakes can be pending, one per time the ring went from empty to non-empty (S-1), and each is charged when it runs. Nothing outside the actor writes the counter.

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
- **P1–P5, run 2 (done, cloud; results below): failing-first, one per path, rev 2's oracle, shipped in this PR at rev 3** (MF-3: rev 2 changed only the plan; the file still had rev 1's oracle). `Notes/plans/2026-12-05-core-fairness-probes.swift`, self-contained (nothing from the test target's `Support/`). A chain on a turn core reschedules itself through one path:
  - P1: B1 (`.afterBatch`);
  - P2: B2 (`turn.queue` behind its own unheld key);
  - P3: C (a timer at `turn.now`);
  - P4: D (mail its `flush` posts to its own core);
  - P5: E (a send its `flush` makes to its own core), with two more fixtures: E2 (`selfQuery`, an answer whose output makes `flush` query again) and E3 (`abandonLoop`, an abandonment that restarts the key, arms an `.afterWork` follow-up and ends the key). E2 and E3 are expected by reading, and this is their first run.

  The oracle (rev 2, in the file since rev 3):
  - **A ready latch.** The stopper task signals that it is running before the chain starts. A run whose stopper never started is reported as "no evidence", not as starved.
  - **An independent bystander.** A second actor pings itself every 1 ms. Its ping count while the chain runs is the measure, not `.stop` alone.
  - **Counts.** Steps, and the bystander's pings during the chain. The per-site yield counts exist only after the fix, in the code PR's tests.
  - **A verdict per run:** `fair` (stopped), `starved` (capped, zero pings), `capped-with-bystander`, or `inconclusive` (the stopper wasn't ready within 1 s).
  - **The worker width.** `ProcessInfo.activeProcessorCount`, the CPUs allowed (`Cpus_allowed_list` from `/proc/self/status` on Linux) and `LIBDISPATCH_COOPERATIVE_POOL_STRICT`, printed beside the result. Under `taskset -c 0` that is one CPU, not one thread: the Linux pool can time-slice more workers on it. `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` is the one-thread run, and it needs a macOS host: a macOS CI runner or cloud host, not the Linux cloud worker and not the Mac build slot (nit).
  - **An out-of-process hang bound** (`timeout 120 swift test …`): the start call is `.ignoresCancel`, so `.timeLimit` can't end a stalled chain. The chain's 150,000-step cap stays as the in-process bound.
  - Rev 1's rule "a path that ends `.stop` on one thread before the fix is not a starvation path, and the plan drops its fix" is withdrawn: under one CPU, `.stop` can come from time-slicing. The decision reads the bystander's pings and the per-site counters.

  E, E2 and E3 end at their cap on every pool before the fix. After it they meet the tripwire, whose tests (§4) use a small override, because the default budget is far above these fixtures' caps.

  **Run 2's results** (job 1076-run2 at 4629cb5e; cloud, x86_64 Linux, Swift 6.4.3, debug; 7 paths × 2 pools × 3 runs = 42 runs; the full table is the cloud report `reports/1076-run2`):
  - **Every run is conclusive:** `stopperReady=true` and `answered=true` in all 42, and none hit the 120 s bound. The strict one-thread pool wasn't run: no macOS host was free.
  - **B1, B2, C, D** (`afterBatch`, `selfQueue`, `dueTimer`, `selfMail`): on one CPU (`taskset -c 0`) the chain runs to its 150,000-step cap; on the default pool every run is `fair` (3/3). On one CPU, 11 of 12 runs read `starved` (0 pings). The exception is `afterBatch`'s run 1, `capped-with-bystander` with 1 ping: one time slice reached the bystander once, which is the time-slicing that `taskset -c 0` allows (one CPU, not one thread). Runs 2 and 3 of that path are `starved`.
  - **E, E2, E3** (`selfSend`, `selfQuery`, `abandonLoop`): capped on both pools. On one CPU, `starved` with 0 pings; on the default pool, `capped-with-bystander`, with 143 to 1,331 pings (the bystander ran on another worker, while the chain still never yielded).
  - **E2 and E3**, first runs: both fixtures compiled unchanged and loop as §2 reads them.
  - **The "other way" check:** none. No path ended `fair` on one CPU, and none was `starved` on the default pool where it was expected to be fair.
  - **So:** every path in §2 is a starvation path on one CPU before the fix, and E, E2 and E3 never end by themselves on any pool. That is the failing-first evidence step 1 turns into tests.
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
- **Q2 (maintainer; Main relayed Review r2's trade-off):** E, E2 and E3 are synchronous loops inside one entry. The tripwire's action (§3.3, one switch):
  - (a1) end that core as a terminal failure, settling its callers and fencing late work: the halt path, at §3.3.1's cost (Main's recommendation);
  - (a2) stop the process: one line, the core's existing stance on misuse;
  - (b) a counter and a diagnostic with no action, which leaves the loop running;
  - (c) the one-queue spill now, with the full entry contract (§3.3's rejected list).
