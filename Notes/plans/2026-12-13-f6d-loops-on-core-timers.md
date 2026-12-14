# F6d: the tick and sync loops on core timers (#762), and #1428's choice for the loops

Rev 1.1, plan only (rev 1 GO with a test-only nit: a restart while a loop tick is in flight, D5; rev 0 NOT GO, Review on #1440: MF1, S1–S5, two nits; answered in §6). Base: main at ffa1f7a0. F6d lands after F6c-1 (#1438): both edit the harness's loop-start gate (`startLoopsGate`), F6c-1 first.
Claims are marked (V) verified, by a probe or the cited line read at ffa1f7a0, or (A) assumption, with its first check.
Input: the F6d premise inventory (a worker, 2026-12-13; its corrections and its 14 open questions are answered below by number, Q1–Q14), plan `2026-11-22-keeper-on-turncore.md` §3.9 and §3.10, plan `2026-12-12-f6-initialization-onto-the-flow.md` (the F6d row), plan `2026-11-21-turns-shared-deadline-timer.md`, and #1428 (host resources, a design input for #546 B3).

## 1. Today

A live keeper runs two `Task`s on its core object (`LiveLandTurns.swift:372-445`):
- **The tick loop.** It sleeps on `TickLoopClock` (a TaskLocal over `ContinuousClock`). At each deadline it sends `.tickDue(fold:foldStart:epoch:)` and awaits it, which parks until the tick's record is taken. It then advances its deadline by one interval, skipping every deadline already past: fixed rate with skip; a missed tick is dropped, never run late.
- **The sync loop.** It sleeps on raw `ContinuousClock` and sends `.syncDue(now: nil, tickDeadline:, foldPending:, epoch:)` without waiting. It follows the same fixed rate with skip.
- **Where their state lives.** Their state is on the core object, outside the model: `nextTickDeadline`, `pendingFold`, `loopGeneration`, the offsets and `tickLoopConfiguredAt`.
- **What stops them.** A loop stops through three flush arms: `.drainStarting`, `.failureTeardown`, and the restart in `startLoopTasks`. Stale inputs are dropped by `loopEpoch`, which every input carries, and a stale loop's late write by `loopGeneration`.

The start is one owner output after F6c-1, `.startFlowLoops(KeeperFlowLoopStart)`. The initialization flow owes it in its `end` link, and the flush runs it through the owner's closure.

`Turn.timer(at:for:_:)` arms one timer per key. A new arm replaces the old one; ending or superseding the key drops it, also when its fire is already on its way. A timer whose key isn't live is never armed (`Turn.swift:242-257`). Entries due at the same instant step in (instant, arm order), each as its own entry (`TurnActor.timerWoke`). The keeper's `.land` key arms no timer today (no `turn.timer` call under `Sources/SwiftStateTree`).

## 2. Decisions

### D1 The clock: the core's `TurnClock` (Q1)

Every loop instant becomes a `TurnInstant` read from the core's clock (`turn.now`), the clock the timer fires on.
- **`TickLoopClock` is removed.** Its role, a manual clock bound around a keeper's creation, moves to a TaskLocal `TurnClock` for new keepers. `LandKeeper` passes it to `LiveLandTurns(clock:)`, which takes a clock today and defaults to `SystemTurnClock()` (`LiveLandTurns.swift:265`).
- **The tests that bind it.** The three binder files move to `HeldTurnClock`, which already exists in `SwiftStateTreeTestSupport`. A bound clock drives the keeper's other core timers too (flow deadlines); the binder rows bind it only around keepers they step by hand.
- **The sync step and the fold diagnostics.** `syncDueStep` reads `turn.now`, not `ContinuousClock.now`. Its `now` and `tickDeadline` arguments become `TurnInstant?`. The fold's diagnostics (`foldStart`, overdue) become differences of `TurnInstant`s.
- **The coincident-sync window.** It compares `TurnInstant - TurnInstant` (a `Duration`, `Values.swift:268`) with `coincidentSyncWindow`, unchanged.

Why one clock: today the tick loop and the sync loop run on different clocks (`TickLoopClock` and raw `ContinuousClock`), so a manual-clock test drives the tick and not the sync (`LandLoopPhase.swift:49-50`). One clock is also the condition for D4's same-instant contract to mean anything.

### D2 One key, `.loops`, with one timer (Q7, Q11)

`KeeperKey` gains `case loops`. Its one timer is armed at the earlier of the next sync and the next tick. Its input is `.loopsDue(at: TurnInstant)`.

**Why not two keys.** With two keys (`.tickLoop`, `.syncLoop`), a tick and a sync due at the same instant would step in arm order (P1), and arm order is the order of the latest re-arms. A tick re-arms in its end step and a sync in its own step, so which runs first would depend on history. The coincident-sync rule gives different results in the two orders:
- sync first: it folds into the tick;
- tick first: the sync sees the next tick and runs a sync-only turn.

One key makes the order the handler's, fixed by D4.

### D3 Model state (Q3, Q4)

`KeeperModel` gains `loops: LoopSchedule?`, nil when no loop runs:
```swift
struct LoopSchedule: Sendable {  // Equatable by hand (a tuple field)
    let tickInterval: Duration?     // LandOps.tickLoopInterval
    let syncInterval: Duration?     // LandOps.syncLoopInterval
    var nextTick: TurnInstant?      // nil while a loop tick is in flight
    var nextSync: TurnInstant?
    var tickInFlight: (tickId: Int64?, scheduled: TurnInstant)?  // the in-flight loop tick; its id once tickStart gave one
}
```
- **`pendingFold` moves into the model.** A sync's fold must reach the next tick's fire, and that fire's handler is the machine's. Today the fold crosses through the flush only (P4: the `.fold`/`.dropFold` arms and `loopTick`'s take are its only writers), which a machine step can't read.
- **`nextTickDeadline` is `loops.nextTick`.** `syncDueStep`'s `tickDeadline` argument is read from it in the handler.
- **The census and the differential.** `loops` and `pendingFold` get census rows (`.model`, `KeeperCensusTests.swift:247` holds `model.loopEpoch` today), and entries in the differential's exempt list (`KeeperCoreDifferentialTests.swift:1276`, where `loopEpoch` is exempt as "the keeper's loops are its own Tasks"; #1430 r2 missed this list for a new field). (V: both lists read.)
- **ModelHoldsLint.** `TurnInstant` and `Duration` are values with no port or reference in them, so the lint's holds rules don't apply to these fields. (A: first check, `ModelHoldsLintTests` run in the model-fields commit.)
- **The offsets and `tickLoopConfiguredAt`.** They stay readable for `LandManagerTests` and `LandKeeperLoopPhaseOffsetTests`: computed from the land ID and the schedule, or kept on the core object as write-once values set by the start.

### D4 The fire, and the same-instant contract (Q2, Q5, Q6, Q11)

`.loopsDue(at: T)` is a control input. In its entry:
1. **The owner check (Q9).** If the keeper's owner is released (`ownerBox.isReleased`; `ownerBox` is a `nonisolated let`, `LiveLandTurns.swift:233`, read through a behavior closure), end `.loops` and step nothing. This is today's check at the loop's wake.
2. **The sync, if `nextSync <= T`.** `syncDueStep(now: turn.now, tickDeadline: nextTick)`. A fold goes to `pendingFold` in the model. Then `nextSync = skip(nextSync + interval)`.
3. **The tick, if `nextTick <= T` and no loop tick is in flight.** `tickInFlight = nextTick; nextTick = nil`, then the tick steps as its own input, queued behind `.loops`: `turn.queue(.tickDue(fold: <taken from the model>, …, loop: tickInFlight), behind: .loops)`, where `loop` is the instant it was scheduled for (nil on a manual tick). It is the same entry shape as today: the sync's step, then the tick's own entry. It is dropped if `.loops` ends before it steps (§6.1, exit 8).
4. **The re-arm.** `armLoops`: the timer goes at `min(nextSync, nextTick)`, with nil instants left out; no arm when both are nil.

`skip(x)` is today's rule: while `x <= turn.now`, `x += interval` (`LiveLandTurns.swift:393-394`). A missed tick or sync is dropped, never run late (Q5: no counter; none exists today, and adding one is not F6d's).

**The determinism contract.** A tick and a sync due at the same instant run sync first, in one entry, so the sync folds into the tick when the coincident rule says so. That depends on the handler's order alone: not on arm order, wake grouping or the per-wake caps. It is written in `.loopsDue`'s doc comment, and F6d's PR adds a dated note to `2026-11-22-keeper-on-turncore.md` §3.10, where #612 and #756 read the keeper's replay boundary (Review S5).

**The tick's end re-arms (Q6, L2).** One function, `finishLoopTick`, does the following when `tickInFlight` is set:
- `nextTick = skip(tickInFlight + interval)`, `tickInFlight = nil`, then `armLoops`.
- It runs on every exit of a loop tick, not only in `endTick`: `tickDueStep` returns `TickDueEnd` (`.ended` or `.awaitingRecord(tickId)`), a non-optional enum, so every `return` in it names how the tick ended. The route calls `finishLoopTick` on `.ended`; the `.tickRecordTaken` step's `endTick` calls it for `.awaitingRecord`. §6.1 lists every exit (P5).
- A re-arm at an instant already past fires at the next wake, at the clock's current instant (P6). So a sync whose fire was due in the wake where the tick's record was taken, and which `armLoops` replaced (P2), runs at the next wake: late by that wake, never lost (row n6).
- A tick whose record handoff runs past later deadlines starts no other tick, because no tick fires while one is in flight; the skip then drops the missed ones. That is today's L2 behavior (`KeeperCorePathTests.swift:2287`).
- So while a loop tick is still in flight (its record not yet taken), a sync due at the next instant runs alone and that tick is skipped. The loops before F6d did the same: the tick loop cleared its deadline before awaiting its record. Row n1b pins it, with the record held at `.turnRecord` (#1445, CI on macOS).
- A manual tick (`stepTickOnce`, which sends no epoch) leaves `tickInFlight` nil and touches no schedule.

**A failed or draining land.** A tick that fails the land ends `.loops` in the failure's step (D5), so `endTick`'s re-arm finds the key not live and arms nothing (`Turn.timer` does nothing on a key that isn't live).

### D5 Start and stop (Q8, Q14)

**Start.** `initializationFlowAfterEntry`'s committed step, where `.startFlowLoops` is emitted today (`KeeperMachine.swift:2027-2034`), does the following, under the same `!isDraining` and `.land`-live guard:
- `turn.start(.loops)`;
- `loops = LoopSchedule(...)`, with the first instants `turn.now + offset + interval` for each loop, as today: the phase offset, then one interval;
- `armLoops`.

Deleted: the `.startFlowLoops` output, `KeeperFlowLoopStart`, the owner closure `startFlowLoops`, `startLoopTasks`, `cancelLoops`, `loopTick`, `loopSync`, `noteNextTickDeadline` and `loopGeneration`. The flow's `.startLoops` request stays as the flow's step; it no longer bumps an epoch for loop Tasks (below).

**Stop.**
- **Drain start, land failure.** One helper, `endLoops(&turn)`: `turn.end(.loops)`, `loops = nil`, `pendingFold = nil`. It has two callers. The step that starts the drain (`.drainStart`). And `startFailureTeardownIfNeeded`: after #1430 every step that leaves the land failed reaches it, the teardown's one request point, so no `failLand` caller needs its own (Review S2). Ending the key drops a fire already on its way (P2), which subsumes `loopGeneration`. The `.drainStarting` and `.failureTeardown` flush arms lose their `cancelLoops()`.
- **Restart** (`restartLoopsForTesting`) is a supersede: `turn.start(.loops)` with a fresh schedule.
- **A restart while a loop tick is in flight.** The old tick's end is a no-op on the new schedule. `tickInFlight` holds the in-flight tick's id with its instant (`tickDueStep` returns the id it started), and `finishLoopTick(tickId:)` acts only when the ending tick's id is the schedule's `tickInFlight` id. A fresh schedule starts with none, and ticks can overlap (two records in flight can be taken out of order, `KeeperMachine.swift:2643-2646`), so an instant alone wouldn't tell the old tick from the new one. Row (n9): a restart during a held record handoff; the old tick's record taken afterwards leaves the new schedule's next tick and timer as they were. (Review on rev 1, #1440.)

**`loopEpoch`.** The epoch exists to drop a loop input already sent. A timer's fire is dropped by the key, so no loop input carries an epoch after F6d. `.tickDue`/`.syncDue` keep `epoch: nil` for the manual and test sends, which never carried one. `loopEpoch` and the inputs' `epoch` field are removed in F6d's last commit once nothing reads them. If a reader remains, it stays and the PR says which.

### D6 The empty-room destroy timer stays (Q7)

#762 names the loops. The destroy timer is a `Task` + `safeTaskSleep` + ticket that hops to `.destroyTimerFired(ticket)` (`LandKeeper.swift:7828-7860`). It stays as it is in F6d, and its rows stay (`KeeperCorePathTests.swift:2054`).

Its #1428 choice is the same as the loops' (a core timer on a key of its own, §4), as a follow-up issue filed with this plan's PR. Moving it changes the empty-room rows and the reentrancy notes on its ticket, which F6d's rows don't cover.

### D7 Holds and test seams (Q10)

**`.tickLoopWake` is removed.** A test holds a fire by not advancing the manual clock: a timer fires only when the clock reaches it.
- **L8's intent** ("a fire held past a drain start adds no tick"): the drain's step ends `.loops`, and a fire due before it is dropped (P2).
- **4e's rows on the loop Tasks** become rows on the schedule and the timer table: no timer armed (`liveDeadlinesForTesting`), no tick.

`driveSyncDueForTesting` stays: one `.syncDue` with fixed readings, its arguments now `TurnInstant?`. `runLoopSyncForTesting` becomes a manual-clock advance to `nextSync`.

### D8 Re-evaluation and replay (Q11, Q12, Q13)

- **No loops to replay.** A keeper that isn't live runs no loops (P3): it has no transport and `autoStartLoops == false` by precondition (`LandKeeper.swift:908`), and its `initializeFinish` answers `.done` without `.startLoops`.
- **The actor keeper's loop code is unreachable** (`configureLoops` and the `.startLoops` arm in `LandKeeper+ReplayLegacy.swift:208-216`). F6d leaves it for #612 to delete; it doesn't edit `LandKeeper+ReplayLegacy.swift`.
- **The keeper's recorder records the tick** (`tickId`, its inputs), not the core's wake. A tick's record doesn't depend on which wake fired it, and #756 isn't needed (plan §3.10).
- **The per-wake cap** (64 live fires, `TurnCore.swift:502`) is per core, and the `.loops` key holds one timer, so a land's loops take at most one fire per wake.
- **Cost.** Each land's two sleeping `Task`s become one entry in the core's deadline heap, served by the core's one sleeper. A cloud run counts release allocations per tick step before and after (`-c release`; not a gate). The A/B (release, `ServerLoadTest`) runs after merge on the merged SHA, per the standing rule; a regression is an issue, not a gate.

## 3. Test rows that change (from the inventory §3)

| Row | File:line at ffa1f7a0 | After F6d |
|---|---|---|
| 4e: the drain ends the core's loops | KeeperCorePathTests.swift:2155 | the drain's step ends `.loops`: no timer armed, no tick after it |
| 4e S2: a second start cancels the old loops | :2172 | a restart supersedes `.loops`; one tick per deadline stays |
| 4e S2: an old tick loop doesn't overwrite the new deadline | :2197 | a superseded key's fire is dropped (P2); `loopGeneration` gone |
| 4e: a released keeper's core runs no tick at the next wake | :2230 | the fire's owner check ends `.loops` and steps nothing |
| 4e L2: a held record handoff starts no other tick; skip | :2287 | intent unchanged; the in-flight tick holds the schedule, `endTick` skips |
| 4e L8: a loop held after its wake adds no tick to the drain | :2338 | the manual clock reaches the tick instant after the drain's step: no fire |
| 4e L10: a land failure ends both loops before its teardown | :2386 | the failure's step ends `.loops` |
| 4e S2: a dropped keeper releases its core while the loops sleep | :2408 | the core is released; its sleeper is cancelled in deinit |
| Manual clock: offset, then one interval; later ticks one apart | LandKeeperLoopPhaseOffsetTests.swift:222 | on `HeldTurnClock` |
| `FirstTickSleepSignal` binders | FirstTickSleepSignal.swift:11-19; TransportAdapterInTurnSyncTests.swift:694; TransportAdapterJoinFlipTests.swift:191 | bind the keeper `TurnClock` |
| `hasTickLoopForTesting` / `hasSyncLoopForTesting` | LandDSLTests.swift:1234-1235, :1276-1279; BenchmarkDiagnosticsTests.swift:49-50, :69-70 | read the schedule (`loops?.tickInterval != nil`) |
| KCD start-vs-drain races on the owner closure | KeeperCoreDifferentialTests.swift:4486, :4523, :4539-4540 | the start and the drain are steps; the race is "the start's step vs a drain request in the same entry" |
| InitAndDrainSegmentTests T11 | InitAndDrainSegmentTests.swift:561, :579 | `tickLoopConfiguredAt` as D3 keeps it |
| `driveSyncDueForTesting` / `runLoopSyncForTesting` rows | TransportAdapterInTurnSyncTests.swift:595-669; InTurnSyncFoldReportTests.swift:591-744; others | `TurnInstant` readings; the loop's own sync by clock advance |

**New rows.**
- **(n1)** A tick and a sync due at the same instant: the sync folds into the tick, in both arm histories (the sync re-armed last, and the tick re-armed last).
- **(n2)** A fire after the owner is released steps nothing, and `.loops` ends.
- **(n3)** `stepTickOnce` between loop ticks changes no schedule.
- **(n4)** A tick that fails the land arms nothing at its end.
- **(n5)** `autoStartLoops: false` starts no `.loops` key.
- **(n6)** A sync due in the wake where the tick's record is taken runs at the next wake, once (P2, P6).
- **(n7)** A loop tick refused (a frozen keeper, `tickAdmit`) re-arms the next tick; so does one that finds no tick start (`tickStart` nil while a stop waits).
- **(n8)** A loop tick queued and then withdrawn by the drain's `endLoops` steps no tick and arms nothing.

Unchanged: the 318 `autoStartLoops:` uses (the start gate stays where it is, `KeeperModel.swift:352`, `KeeperInitializationFlow.swift:92-94`), and `stepTickOnce` and `stepTicks`.

## 4. #1428: the choice per resource kind

| Kind | Today | Choice | Where |
|---|---|---|---|
| tick and sync loops | two owner `Task`s, started by an owner output, cancelled by three flush arms | **a core timer**: #1428 option 2, provided by the core's timer table. The model declares it (`turn.start(.loops)`, `turn.timer`), and the core owns the cancel (`turn.end`). No `wanted` field and no `HostResources` | F6d |
| empty-room destroy timer | `Task` + ticket, hops to `.destroyTimerFired` | the same: a core timer on its own key | follow-up issue (D6) |
| failure teardown | a `Task` the `.failureTeardown` flush starts (`LiveLandTurns.swift:806-827`) | a host resource; option 1 as it stands (one output, emitted by the failing step) | unchanged |
| owner closures (`startFlowLoops`) | the flush calls them | deleted with the loops | F6d |
| `nextTickDeadline`, `pendingFold` | core-object data the loop Tasks and flush arms write | model data (B3), not a resource | F6d |

So, for #1428: when a resource is a timer, the core's key and timer already are option 2. When it is a host `Task` with no core equivalent (the failure teardown), it stays option 1.

## 5. Open items

The maintainer has no new decision to take: F6d keeps today's loop behavior (fixed rate with skip, offset then one interval) and moves its mechanism.

Review decides D2 (one key) against two keys with a handler-side tie rule. D2's argument is P1.

## 6. Review on rev 0 (#1440)

### 6.1 MF1: every exit of a loop tick (P5)

| # | Exit today (at ffa1f7a0) | For a loop tick | What clears `tickInFlight` |
|---|---|---|---|
| 1 | the route's stale epoch (`KeeperMachine.swift:788`) | unreachable: a loop tick carries no epoch | — |
| 2 | a tickless land's route (`:793`) | unreachable: a tickless land has no tick loop (`tickLoopInterval` is nil without a tick handler, `KeeperInitializationFlow.swift:92`) | — |
| 3 | no tick handler, `preconditionFailure` (`:2605`) | unreachable, as 2 | — |
| 4 | `tickAdmit` refused: a frozen keeper (`:2609`, `KeeperModel+Drivers.swift:27`) | reachable | `.ended` → `finishLoopTick` |
| 5 | `tickStart` nil: draining, or a stop waiting for the tick in flight (`:2613`) | reachable | `.ended` → `finishLoopTick`; on a draining land `.loops` has ended, so the re-arm arms nothing |
| 6 | no record submission: `endTick` in the step (`:2638`) | reachable | `.ended` → `finishLoopTick` |
| 7 | a record submitted: `.awaitTickRecord`, then `.tickRecordTaken`'s `endTick` (`:2636`, `:1156`) | reachable | `endTick` → `finishLoopTick` |
| 8 | the queued loop tick withdrawn before it steps (`endLoops` ends `.loops`) | new | `endLoops` sets `loops = nil` |
| 9 | the record's take never comes because the core ended | as today's loop, which waits the same | the core's `endAll` drops `.loops`; nothing re-arms |

(V: exits 1–7 by P5; 8 and 9 by `Turn.end` and `endAll`'s docs, `Turn.swift:84-96`.) Today's loop advances its deadline whatever the answer, so rows n7 and n8 pin that the timer version does too.

### 6.2 The other points

- **S1:** P6, D4's re-arm bullet, row n6.
- **S2:** D5's `endLoops` with its two callers.
- **S3:** P7 lists every consumer of every removed or moved symbol, files with counts. Among them: the `TickLoopClock` binders in `LandKeeperActionQueueTests` and `InTurnSyncFoldReportTests`, the KCD loop hooks, and the census row `:247`. F6d's PR re-runs P7 at its base after #1438 and ports each file it lists.
- **S4:** D3's census, differential and lint bullets.
- **S5:** D4's contract paragraph and D8's cost bullet.
- **Nit 1: rows that bind a manual clock.** A bound `TurnClock` also drives the keeper's other core timers: flow deadlines and barrier timeouts. A row that binds it and relies on one of those passing in real time must advance the clock past it. (A: first check, in the clock commit; each binder file in P7's `TickLoopClock` list is read for a flow deadline or a timed wait, and the PR names the ones it changed.)
- **Nit 2:** claims are marked (V) or (A).

## Probes

Probes: none — rev 1.1's restart line is a design rule pinned by row n9; the overlap fact is the cited doc comment.

Probes: none — the in-flight skip line (D4) states what row n1b pins with a hold at `.turnRecord`; its red is the n1 failure on macOS CI at c1cbbd96, 50/50 when run alone.
- `Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P5-tick-due-exits.sh` — `.tickDue`'s exits at ffa1f7a0: the route's stale-epoch and tickless branches, then `tickDueStep`'s precondition, `tickAdmit` refused (frozen only), `tickStart` nil, the no-submission `endTick`, and a submitted record ending in `.tickRecordTaken`'s `endTick` (§6.1).
- `Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P6-past-instant-arm.md` — A timer armed at an instant already past fires at the next wake at the clock's current instant (`tick 2 at 6` for an arm at 5 with the clock at 6), also when the arm comes from a fire's own step (`tick 4 at 6`) (D4, S1).
- `Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P7-removed-symbol-consumers.sh` — For each removed or moved symbol, the files under `Sources/` and `Tests/` that name it, with counts (S3).
- `Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P1-P2-equal-instant-timers.md` — P1: two keys' timers due at one instant fire in the order of their latest arms (`4, 3, then 4 again` fires 3 then 4), so two loop keys would give a history-dependent tick/sync order (D2). P2: a step that re-arms a key whose timer is due in the same wake drops the due fire; it fires at its new instant only (D5's stop and D7's L8 row).
- `Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P3-actor-loops-unreachable.sh` — The actor keeper's loop code runs only from the legacy `.startLoops` arm (`LandKeeper+ReplayLegacy.swift:210`). A keeper that isn't live has no loops by precondition (`LandKeeper.swift:908`), and with `autoStartLoops` false `initializeFinish` answers `.done` (`:7275`). The only writers of `tickTask`/`syncTask` are `configureTickLoop`/`configureSyncLoop` and the legacy file's nil-outs.
- `Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P4-fold-reaches-the-tick-at-flush.sh` — `pendingFold` is written only by the `.fold`/`.dropFold` flush arms and `loopTick`'s take (`LiveLandTurns.swift:423`, `:800-801`). A machine step can't hand a fold to the next tick's fire, so it moves into the model (D3).

## Pull requests

- **PR 1 (F6d), after #1438.** #762, D1–D5 and D7, in commits:
  1. the keeper `TurnClock` TaskLocal replaces `TickLoopClock`, and the sync step reads `turn.now` (no behavior change; the binder rows move);
  2. red rows n1–n8 and the changed rows (P7 re-run at the base after #1438 names each file);
  3. `loops` and `pendingFold` in the model, with census rows;
  4. the `.loops` key, `.loopsDue` and `armLoops`; the end's re-arm; start and stop in their steps;
  5. the loop Tasks, the owner closure, `.startFlowLoops`, `loopGeneration` and the `cancelLoops` arms deleted;
  6. `loopEpoch` removed if no reader is left, with its census and differential rows;
  7. the dated contract note in `2026-11-22-keeper-on-turncore.md` §3.10.

  One PR: every commit touches `LiveLandTurns`/`KeeperMachine`'s loop code and the same rows.
- **The destroy timer.** A follow-up issue with its own plan (D6), not in this PR.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
