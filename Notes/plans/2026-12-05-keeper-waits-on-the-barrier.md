# The keeper's waits on the turn core's barrier (#953, the finish)

**Status:** rev 2.2, plan only, for review. Code starts after K2-3 (#700) merges, from its merge commit; on the main line #953 comes right after K2-3, before #546.

**Rev 2.2** answers Review's re-check at 896206e8 (pullrequestreview-6200947877, NOT GO):
- **MF-1:** the floor's test lists its preconditions: one generation, work held in flight, and the clock's order (§2.1).
- **MF-2:** the counter's zero check moves to a boundary where `waitsEnded` is empty, and the registration outcome is `.waiting` (§4).
- **Shoulds:** S-a, the timeout's effects bucket (§2.1); S-b, `coreWaitsLeft`'s terms and readers (§1, step 6); S-c, `admitStop(nil)` under W2; S-d, W3's counter; S-e, one release over every eligible key; S-f, the freeze's sort; S-g, the A/B runs after the merge.
- **Nits:** these are folded in.

**Rev 2.1** answers Review r2 (pullrequestreview-6200356692): MF-a (the 1 ns floor stated as a change, with a test that tells), MF-b (the counter's contract), MF-c (D15, D18, D19, D21), the seven shoulds and the nit. Rev 2's LandKeeper citations were read from a branch 8 lines ahead past K:4648; they are re-read at 3c728337.

**Rev 2** answers Review r1 (pullrequestreview-6200265886, 6 must-fix, 5 should, 1 nit):
- **MF1:** the census adds the core's input-turn waits, its slot waits and the held intakes, each with its owner, its exits and a disposition (§1.1).
- **MF2:** `endCore` releases a named list of keys, and `.leaveEnd` stays on its hook. `handleWaitEnded` dispatches by key (§3).
- **MF3:** a late `.shutdown` after the end, and `stopCallersAfterEnd` as one unit with its terminal paths (§3.1).
- **MF4:** the freeze's timeout runs the step epilogue that `handle` runs, and a positive budget under 1 ns still parks (W7, §2.1).
- **MF5:** `handleAbandoned` keeps its own release. The test-wait gate is an exact count (§4).
- **MF6:** D14, D15 and D18–D20 (§7).
- **Shoulds:** S1 the order within a key (§3); S2 the order inside steps (§6); S3 P4 verified and P5's readers listed; S4 the mutants; S5 the cost check.
- **Nit:** §1's entries.

**Issue:** #953. Steps 1–3 landed with #959 (241eef12): the design (`2026-11-27-turn-core-barrier-wait.md`), its review, and the barrier in SwiftStateTurns (`Turn.wait`, `release(where:)`, `waiterCount(on:)`, `TurnMachine.handleWaitEnded`). #983 moved the first adopter onto it, the join's wait for a leave in flight. This plan is the finish the maintainer scoped on 2026-12-04 (issuecomment-7405730625):
1. a census of every hand-listed wait and test-only field in `KeeperMachine` and `LiveLandTurns`;
2. the move of the remaining per-kind arrays onto the barrier's keyed waits, so emptiness is the barrier's own and a cancelled caller is withdrawn by the core;
3. the move of test-only waits and counters out of the production model.

Out of scope: PR C (#1074) keeps its one-to-one shape, and K2-3 removes the actor path. The keeper actor's own waiters (`awaitInputTurn`, `awaitLeaveEnd` and `leaveEnds`, `debugDrain`'s waiter, `ensureInitialized`'s initialization waits, `waitForTickInFlight`) are on that path. K2-3 deletes the live ones and moves the ones replay reaches to `LandKeeper+ReplayLegacy.swift` (K2-3 plan, Appendix A (b) and (c)), which #612 owns. The adapter's `joinWaiters` are #546 B3's.

**Base:** `main` at 3c728337 (#1074). Pointers are at that commit and are re-read at K2-3's merge (§6, step 0):
- "M" is `Sources/SwiftStateTree/Runtime/KeeperMachine.swift`;
- "O" is `Sources/SwiftStateTree/Runtime/KeeperOwner.swift`;
- "S" is `Sources/SwiftStateTree/Runtime/KeeperSideStore.swift`;
- "L" is `Sources/SwiftStateTree/Runtime/LiveLandTurns.swift`;
- "K" is `Sources/SwiftStateTree/Runtime/LandKeeper.swift`;
- "B" is `Sources/SwiftStateTurns/Barrier.swift`.

Solutions consulted: `2026-11-27-a-waiter-entry-leaves-when-its-waiter-does.md` (every leftover has an owner on every exit; a wait takes a budget), `2026-11-26-a-barrier-that-looks-up-live-state-skips-what-is-being-torn-down.md`, `2026-11-11-a-drain-wait-returns-at-once-before-the-destruction-starts.md`.

## 1. The census (step 1)

`KeeperCoreBarrierWaits` (M:81–118) holds the model's own waits as plain arrays, outside the barrier. Its `isEmpty` (M:116–119) lists the fields by hand, and `waitCountParked` isn't in it. Three waits already use the barrier's keys (`KeeperBarrierKey`, M:23): `leaveEnd`, `requestedSyncWork` and `waitCount`.

| Field | Parked by | Production? | Released by, answer | Other exits | Per-caller data |
|---|---|---|---|---|---|
| `freeze` `[UInt64: [InputID]]` | `.freeze(generation:timeout:)` → `freezeStep` (M:1335); `LandKeeper.debugFreeze` is public | yes (debug API) | `answerCoreFreezeWaits` (M:1593) at `debugInFlightWork == 0`, from `endOfStep` (M:1276) and `endTick` (M:2268): `.drained` for the active generation, `.released` for older ones, through `drainOutcome` (closed first) | a timer per caller, on its own key `.freezeWait(caller)` (M:19, M:1339–1340) → `.freezeTimedOut` (M:902–912): `.timedOut`, or `.released` if a newer generation replaced it; the resume (`answerAllCoreFreezeWaits(.released)`, M:1381/1399); the stop (`endDebugFreezeForShutdown`, M:1389, M:2299); `endCore` (M:1468–1475). A zero budget answers `.timedOut` without parking (M:1331) | the generation (the dictionary's key) |
| `initialized` | `.awaitInitialized` (M:966–980), sent by `ensureInitialized` (O:115) before the facade's entries, except the debug and drain-wait entries (L:430, O:351) | yes | `answerInitializationWaits` (M:1805) from `.initializeDone` (M:960) or a phase's `.done` (M:1764): `.done` or the initialization's failure | `endCore` (M:1476–1479): the initialization's answer, or `TurnError.closed` if it never ended. A late caller has two outcomes, `didInitialize` checked first (M:972–976): the initialization's answer if it ended, else `closed` | none |
| `drained` | stop callers through `admitStop` (M:1847); a `.shutdown` after the end while `stopKeepsCallersAfterTheEnd` (M:1185); `forceShutdown` is public | yes | `answerStopCallers` (M:2428), skipped while the stop waits for its tick, its shutdown turn or its record; from `.drainFinished` (M:1157), `startDrainIfIdle` (M:2383, M:2394) and `stopStartsDrain` | `endCore` answers them only when `!stopKeepsCallersAfterTheEnd` (M:1486–1489); otherwise they **outlive the core's end** until the record is taken | none |
| `drainEnded` | `.awaitDrained` (M:1077, public `waitUntilDrained`); `.destroyTimerFired` when its firing drains (M:821) | yes | `.drainFinished`'s step (M:1158–1160): `.done` | `endCore` (M:1485); late callers answered at once (M:803, M:1074) | none |
| `stopsAwaitingInitialization` | `.shutdown` before `didInitialize` (M:1191) | yes | `beginStopAfterInitialization` (M:1826–1832): each caller goes through `admitStop`, so it **moves to `drained`**, not answered | `endCore` (M:1485, M:1491): `.done` | none |
| `actionJobs` | `.awaitActionJobs` (M:1058–1068): `waitForActionJobs` (package, K:2995; `DeterminismCheck.swift:292`), the FIFO barrier of `runLoopSyncForTesting`/`driveSyncDueForTesting` (L:374, L:382) | package and testing library | `answerActionJobWaits` (M:1580) from `endOfStep` (M:1277), once every job it arrived with left the table: `.done`, in arrival order | `endCore` (M:1496) | `jobs: [Int64]`, the table's keys at arrival |
| `ticks` | `.tickDue` with a caller: tick land M:2233, tickless M:2508; the loop's `loopTick` (L:332) every tick, `stepTickOnce` (public, O:361; `ReevaluationEngine.swift:393`) | yes, **every tick** | `answerTickWaits(through:)` (M:2245): the tick's `.tickRecordTaken(tickId)` (M:1176), or a tickless drain's end (M:2531, `through: nil`) | `endCore` (M:1503) | `tickId: Int64?` (nil: a tickless drain) |
| `inFlightWork` | `.awaitInFlightWork` (M:1039–1046), `waitForInFlightWorkForTesting` | tests only | `endOfStep` (M:1282–1285) at `debugInFlightWork == 0` | `endCore` (M:1498) | none |
| `inputDrainIdle` | `.awaitInputDrainIdle` (M:1047–1054), `waitForInputDrainIdleForTesting` | tests only | `endOfStep` (M:1286–1289) at `!inputDrainScheduled` | `endCore` (M:1500) | none |
| `waitCountParked` (an `Int`) | raised when a `.waitCount` barrier wait registers (M:1027) | tests only ("always 0 in production", M:111) | recounted by `answerWaitCountWaits` (M:1562–1576) | `endCore` zeroes it (M:1510) | n/a; not in `isEmpty` |

**Cancellation.** Every sender that parks in one of these arrays uses `.ignoresCancel` (O:116, :352, :366, :375, :381, :390, :487, :533). No array reads a cancellation. Only the two test waits already on the barrier use `.cancelsCall` (`.awaitRequestedSyncWork` O:637, `.awaitWaitCount` O:408).

**Who reads emptiness.** `isEmpty` is read once, in `actionTableViolations` (K:6122), behind `!coreReplies.onCore`: an audit of the actor path. `coreWaitsLeft` (S:142–148) sums several tables:
- the side's tables of §1.1;
- all nine of the model's wait collections;
- both sync-follow-up collections.

It is read only by `KeeperCoreDifferentialTests` (KCDT:1341, :2418, :3619, :4805). K2-3 deletes the actor-path audit, and decision B turns the differential suites into core-only tests, which still call it (step 0 re-reads them). Four other readers check `model.coreBarrierWaits` directly, not `coreWaitsLeft`:
- `KeeperCorePathTests.swift:216`, `:259` and `:1605`;
- `KeeperCensusTests.swift:199`.

Each step that removes a field updates both its `coreWaitsLeft` term and those accessors (step 6). No production decision reads either.

### 1.1 The side's waits: excluded, each with its reason (MF1)

Three tables on the core's side (`KeeperCoreInputReplies`, M:505–530) also hold callers. None moves onto the barrier in this plan. The first two share one reason: each can **outlive the core's end**, because its answer arrives as data in an input that still steps after `endAll` (completions and control inputs do, Turn.swift:110–113), and a barrier wait can't outlive `endAll` (P3).

| Table | Parked by | Released by, answer | Other exits | At `endCore` | Disposition |
|---|---|---|---|---|---|
| `waits` `[Int64: KeeperCoreInputWait]` (M:466–481, M:509): a deferred join (J4), leave (L2), tickless action or client event, the server-input kick | `awaitCoreInputTurn` (M:3012–3026; answered at once, `.none`, when the sequence is neither pending, in flight nor recorded, M:3021–3023); the kick at M:916, :1956, :1976 | the record of its input turn: `.recordTaken` → `resumeInputTurnWaiters` (KeeperModel+Drivers.swift:85) → `answerCoreInputWaits`, with that turn's result | a drop of the pending inputs (`dropPendingInputs`, K:7666–7668) moves it to `dropped`, answered `landClosed` at that step's end (`answerDroppedCoreInputWaits`, M:1268, M:3073–3088) | not answered: a record in flight still steps after the end and answers it | **Excluded.** These are flow continuations keyed by input sequence, and their payload is the rest of the flow (`KeeperContinuation`), not a condition. Proposed owner: #954, D13's flow `Wait`. |
| `slots.waits` `[Int64: InputID?]` (M:498–501): `awaitActionResult` readers by sequence | `awaitActionResultBody` (K:6848–6873) | the slot's fill (`fillActionSlot`, K:6797–6800) → `slots.ready`, replied by `runCoreJobEffects` at the step's end (M:1274) | none of its own: the caller's cancel cancels the job's box (K:6845–6847), whose end fills the slot | a reader whose slot has no record in flight fails `ActionResultUnavailable` (M:1514–1522); one with a record in flight **keeps waiting** past the end | **Excluded**, same reason: data by sequence, and it outlives the end. Proposed owner: #954 with the table above. |
| `heldWhileFrozen` `[KeeperHeldIntake]` (M:527): tickless intakes, each with its caller | `holdAtFreezeBarrier` (M:2690–2698), while frozen and not draining | `releaseCoreHeldIntakes` at every step's end (M:1259, M:2703–2717): each intake steps again (`actionStep`/`clientEventStep`), and its own step answers the caller | the drain releases them the same way (`side.isDraining`) | not answered. An end while frozen and not draining would strand them; the production end follows a drain (assumption, checked at step 0: `.endCoreForTesting` is the one path) | **Excluded, for its own reason:** these are intakes held for a re-run, not waits, so the shared reason above doesn't apply. Their move belongs to the freeze's control (#129). |

So D13 (§7) narrows to the keeper's **condition** waits.

**Test-only items in the production model:**
- the fields `inFlightWork`, `inputDrainIdle`, `waitCountParked`;
- `KeeperWaitCount` (M:40–49) and the keys `.waitCount`, `.requestedSyncWork`;
- the inputs documented "Tests": `.awaitInFlightWork`, `.awaitInputDrainIdle`, `.awaitWaitCount`, `.awaitRequestedSyncWork` (also the adapter's `waitForBackgroundSyncsForTesting`), `.countLeaveEndWaiters`, `.endCoreForTesting`, `.failLandForTesting`, `.markDrainingForTesting`;
- `KeeperModel.requestedSyncWork` (KeeperModel.swift:163), kept current by production code, read only by the test wait, its hook and the audit (assumption: P5);
- on the side store, not the model: `initializationArrivals` and `freezeArrivals` (S:185–186), the park hooks (S:180–199) and `closesIntakeForTesting` (M:542).

## 2. The keys

`KeeperBarrierKey` gains one case per production wait. `KeeperBarrierPayload` gains the cases whose release has to know something per caller. One key per wait kind, not per caller, so `waiterCount(on:)` answers "is anyone waiting" in O(1), and the hot path skips the release the way the arrays' `isEmpty` checks skip it today (§5, risk 1).

| Wait | Key | Payload | Release (where it is today, unchanged) |
|---|---|---|---|
| freeze | `.freeze` | `.freeze(generation: UInt64)` | at work 0: `release(where: .freeze)`; the active generation's callers get `.drained`, older ones `.released` (the payload's generation decides, as the dictionary's key does today); the resume and the stop release the same key with `.released` |
| initialization | `.initialized` | `.plain` | `answerInitializationWaits`: release, answer `initializationAnswer` |
| stop callers | `.drained` | `.plain` | `answerStopCallers`, with today's phase gate |
| drain end | `.drainEnded` | `.plain` | `.drainFinished`'s step |
| stops before the initialization | `.stopAfterInitialization` | `.plain` | `beginStopAfterInitialization`: release, then `admitStop` for each, which waits it again on `.drained` (decision W2) |
| action jobs | `.actionJobs(through: Int64)` | `.plain` | at `endOfStep`: **one** `release(where:)` whose predicate takes every eligible key, so callers come back in `InputID` order across keys, as `endCore`'s release does now. A key is eligible when its `through` is below every job left in the table (decision W3). |
| tick callers | `.tick(Int64?)` | `.plain` | `answerTickWaits(through:)`: release `.tick(id)` for the taken record's `tickId`, or `.tick(nil)` at a tickless drain's end |

The payload `.syncWorkWait`, shared today by the two test waits, becomes `.plain` too (W5).

### 2.1 The freeze's timeout (decision W7, MF4)

The freeze's timer moves onto the barrier: `wait(…, timeout: budget)` replaces `turn.start(.freezeWait(caller))` and the `.freezeTimedOut` input. The keeper's key `.freezeWait` and the input go. Three things today's input gets that the barrier's hook doesn't, each kept:

- **The step's epilogue.** `.freezeTimedOut` steps through `KeeperModel.handle` (M:902–912), which runs the following:
  - `coreRefusal` first;
  - `endOfStep` (M:1212), which answers the freeze's and the other waits, stages the follow-ups and runs the job effects;
  - the debug mirror in `handle`'s `defer` (M:755–758);
  - `onInputSteppedForTesting` (M:1213).

  The barrier's timeout reaches `handleWaitEnded` through `stepWaitEnded` (TurnActor.swift:619) with none of that. So `handle`'s tail becomes one function, `stepEpilogue(behavior, store, &turn, since: baseline, route:)`, with the mirror's update included, in today's order: `endOfStep`, then `onInputSteppedForTesting`, then the mirror (S-5). `handleWaitEnded(.timedOut)` on a `.freeze` key captures the baseline on entry, as `handle` does, and calls it after its answer with the route name `freezeTimedOut`. The stepped-input hook sees that name. `coreRefusal` isn't needed there, because a timeout isn't a routed input.

  **One effect bucket changes (S-a).** `effectsByInput` lives on `TurnCore` (TurnCore.swift:402, :561), not on the keeper's mirror (`KeeperDebugMirror`, KeeperSideStore.swift:207–213). It charges a step's effects to the input that `stepCase` entered with, and `stepWaitEnded` enters with `nil`. So the timeout's effects move from the `freezeTimedOut` bucket to `"(none)"`, and `route` can't change that, because only the mirror sees it. No test reads `effectsByInput` for the freeze (grep at 3c728337). Keeping the bucket would take a core change, a label for a wait's hook, which isn't worth it for a debug count. The stepped-input hook does see `freezeTimedOut`, because it reads the route.
- **The answer.** `.timedOut` while the payload's generation is active, `.released` once a newer one replaced it, through `drainOutcome` (closed first), as M:906–910.
- **A positive budget under 1 ns.**
  - Today it parks and arms a timer at `now + timeout` (M:1340), due at once. A release stepping before the timer's wake still wins, and the event wins at the same instant.
  - The barrier returns `.expired` at once for a budget under 1 ns (Barrier.swift:217).
  - W7 passes `max(timeout, .nanoseconds(1))` for a positive budget, so the wait parks. **That is a change** (MF-a): today's deadline is `now + timeout`, truncated to whole nanoseconds (`TurnInstant.+`, Values.swift:182–186), so a 0.5 ns budget is due at `T`; the floored wait is due at `T + 1 ns`. A release that steps first still wins under both. What moves is eligibility at `T` and the order against another deadline in that nanosecond: a 1 ns freeze armed before a 0.5 ns one, from one clock sample, is due second today and first-armed-first after (both at `T + 1`).
  - Kept anyway: the barrier has no absolute-deadline wait, and adding one to SwiftStateTurns for a sub-nanosecond budget isn't worth it. No production caller passes one (the admin route takes milliseconds).
  - A zero or negative budget keeps today's immediate `.timedOut` (M:1331), before any wait.

Pinned on an injected clock. The keeper's core takes one (`LiveLandTurns.init(clock:)`, L:183), but the facade builds it without (K:1461); step 5 adds a package test seam that passes a `TurnClock` through that construction. Cases:
- a release against the timeout at the same instant, release first;
- a superseded generation (`.released`);
- close precedence (`drainOutcome` on a destroyed land gives `.closed`);
- a budget of 0.5 ns parks, and a release before the wake answers `.drained` (passes before and after: it pins the parking, not the deadline);
- **The change itself, which only the floor passes (MF-1).** Each precondition is stated, or the case passes vacuously or answers something else:
  1. **Work held in flight.** One action's work is held (its record gate), so `debugInFlightWork > 0`. Without it, `freezeStep` answers `.drained` at once (M:1303) and nothing parks.
  2. **One generation.** Both freezes use the active generation `G`. If the second used a newer one, the first one's timeout would answer `.released` (M:906–910), not `.timedOut`.
  3. **A wake at `T` must really happen**, or "still parked" passes vacuously. So a first freeze is armed at `T − 1 ns` with a 1 ns budget, due at `T`.
  4. **The clock's order.** The 0.5 ns freeze has to read `now == T` before the wake at `T` takes its due list. A clock whose advance also wakes the sleeper, like `CoreDiffClock.advance`, fires the wake first. So step 5's seam is a clock whose `now` and whose wake are separate controls. The test:
     - sets `now` to `T` while the sleeper is held;
     - sends the second freeze (`G`, 0.5 ns);
     - waits for `freezeArrivals == 2` (the side's hook);
     - only then releases the wake.
  5. **What it observes.**
     - After the wake, the first freeze is answered `.timedOut`.
     - The second freeze is still parked, read on the core through a query.
     - Then `now` moves to `T + 1 ns` and the wake is released again, and the second freeze is answered `.timedOut`.
     - Today both answer `.timedOut` in the wake at `T`.
     - Each result wait is bounded.
     - The held work is released at the end.

Rejected: keeping the keyed timer and the input, with the wait on the barrier without a timeout. The timer's step would then release one caller out of `.freeze`, which needs a per-caller key, and that loses the O(1) gate (`waiterCount(on: .freeze)`).

## 3. The core's end (decision W1, MF2)

`Turn.endAll()` ends every barrier wait with `.ended` (B:181–184). Four of today's per-field answers at `endCore` aren't the default `TurnError.closed`:
- the freeze's outcome;
- the initialization's answer;
- `.done` for the rest;
- the stop callers that **outlive the end** while `stopKeepsCallersAfterTheEnd` (M:1486–1489).

`endCore` keeps doing what it does for `.requestedSyncWork` and `.waitCount` today (M:1507, M:1509). Before `endAll`, it releases these keys in today's order, with today's answers, **one predicate `release(where:)` per kind** (S-1): a kind's keys are released together, so its callers come back in `InputID` order, which is today's arrival order within its one array:
1. `.freeze`: callers sorted by generation, then arrival, and each one answered by `drainOutcome` (M:1468–1475). This is S1.
   - `InputID` isn't `Comparable`, and its `raw` is internal to SwiftStateTurns (Values.swift:8–11). So the sort runs over `released.enumerated()`, keyed by `(generation, offset)` (S-f).
   - It relies on `release(where:)` returning callers in `InputID` order, which is admission order.
   - Today's order is the generation, then arrival within it, so the sort keeps it. **The same sort at every bulk exit** (S-2): the work-zero answer (`answerCoreFreezeWaits`, M:1593), the resume and the shutdown (`answerAllCoreFreezeWaits`, M:1399) sort by generation today too; all three use one helper. Pinned: an older generation whose caller holds the later `InputID` (a caller that joined an old freeze late) is answered first.
2. `.initialized`: `initializationAnswer`, or `TurnError.closed` if the initialization never ended (M:1476–1479).
3. `.drained`, when `!stopKeepsCallersAfterTheEnd`: `.done`. Otherwise its callers move to `stopCallersAfterEnd` (§3.1).
4. `.drainEnded`, then `.stopAfterInitialization`: `.done` (M:1484–1491).
5. `.actionJobs(…)`, one release over every `through`: `.done` (M:1496).
6. `.test(.inFlightWorkIdle)`, then `.test(.inputDrainIdle)`: `.done` (M:1498–1501).
7. `.tick(…)`, one release over every id: `.done` (M:1503).
8. `.test(.requestedSyncWork)`, then `.test(.waitCount)`: `.done` (M:1507–1509).

That is today's reply order exactly: the freeze, the initialization, then one loop in the order `drained`, `drainEnded`, `stopsAwaitingInitialization`, `actionJobs`, `inFlightWork`, `inputDrainIdle`, `ticks`, `requestedSyncWork`, `waitCount` (M:1484–1511). The namespace is released kind by kind, not at once, to keep it.

**Not released: `.leaveEnd`.** A join parked on a leave ends through `endAll`, and its hook `handleWaitEnded(.ended)` (M:2929–2934) answers `JoinError.landShuttingDown` and ends the join's reservation and arrival token (`finishJoin`). A blanket release would skip that cleanup, so `.leaveEnd` is left to `endAll`, as today.

**`handleWaitEnded` dispatches by key, not by payload** (`ReleasedWait.key`, Barrier.swift:9). `.plain` can't tell an initialization's caller from a `.done` one. On `.ended`, the backstop for a wait that slipped past `endCore` answers what `endCore` would have:

| Key | Answer |
|---|---|
| `.freeze` | `drainOutcome` |
| `.initialized` | the initialization's answer, or `closed` |
| `.drained` | appended to `stopCallersAfterEnd` while `stopKeepsCallersAfterTheEnd`, else `.done` |
| every other key | `.done` |
| `.leaveEnd` | `finishJoin`, as today |

On `.withdrawn` only `.test` keys and `.leaveEnd` are reachable: every production sender is `.ignoresCancel` (P2). On `.timedOut` only `.freeze` is reachable (W7).

**A wait refused `.ended`** (a caller arriving after the end) keeps today's late-arrival answers, checked before the wait:
- `.awaitInitialized`: M:972–976;
- `.destroyTimerFired`: M:803;
- `.awaitDrained`: M:1074;
- `.awaitActionJobs`: its "answered at once" branch;
- `.shutdown`: §3.1.

Rejected: (a) every field answered by `handleWaitEnded(.ended)` alone. It would answer after `endAll`, in the hook's own steps, so the order of answers in `endCore` changes, and the kept stop callers still need a place. (b) Keeping the stop callers parked through a request's `reply(after:)`: the record's handoff isn't a request the stop owns.

### 3.1 The stop callers kept past the end (MF3)

`stopCallersAfterEnd: [InputID]` is one plain array on the model. Its doc says why: a barrier wait can't outlive `endAll` (P3).

- **When it fills.** Only while `stopKeepsCallersAfterTheEnd`: the stop waits for its tick, its shutdown turn or its record (`stopPhase` in `.waitingForTick`, `.awaitingShutdownTurn`, `.recording`), and the drain finished (M:2421–2425).
- **Two ways in.**
  - At `endCore`, the `.drained` waiters move in, released in `InputID` order, which is their arrival order.
  - A **late `.shutdown`** after the end appends its caller directly (today's M:1183–1186 appends it to `drained`). On the barrier its `wait` would be refused `.ended`, so the step appends without waiting. Without that flag, the late caller is answered `.done` at once, as today.
- **Its answer.** `answerStopCallers` (M:2428–2437) answers the array with `.drained`'s release, `.done`, in arrival order. It is reached by the step that moves the stop on, each an input that still steps after `endAll`:
  - `.tickRecordTaken` → `stopAfterTicks`;
  - `resumeStopAfterShutdownTurn` at a step's end (M:1266);
  - `.shutdownRecorded` → `stopStartsDrain` (M:1201–1204), which joins the finished drain and answers (M:2383, M:2394).
- **A third way in, defensive:** the `.ended` backstop for a `.drained` wait that slipped past `endCore` appends it while `stopKeepsCallersAfterTheEnd` (§3's table). `endCore`'s release makes it unreachable; it is documented so that the array's ways in are all named (S-7).
- **What `endCore` keeps doing:** `stopAwaitsInitialization = false` (M:1492), as today. `admitStop(caller: nil)` isn't `endCore`'s. It runs in `beginStopAfterInitialization` (M:1832), for a stop that was sent with no caller, and it stays there under W2 (S-c). Moved into `endCore`, it would start a stop on a core that is ending.
- **The early end.** Before a finished drain (`.endCoreForTesting`, a teardown), nothing would answer later, so `endCore` answers `.drained` at once (M:1486–1489, Review r8 on #1004). Its test adds a second `.shutdown` that arrives before the drain finishes, and checks that both callers are answered (S-7).
- **The handoff must return.** The kept callers return only when the record's handoff steps. A handoff that never returns leaves them parked, and no deinit can answer them, because no core step runs. This is today's contract (the keeper returns after the record and the drain), stated here so that a change to the record path keeps it.
- **Tests.** The two cases that pin this live in `KeeperCoreDifferentialTests`, which K2-3 deletes (decision B):
  - `drainFinishesWhileTheStopRecords` (KCDT:3526, the late stop after the end at :3546);
  - `coreEndedBeforeTheDrainAnswersTheRecordingStop` (KCDT:3557).

  Step 3 ports both into a surviving suite (`KeeperCorePathTests`) before it moves the wait, unless step 0 finds K2-3 already did.

## 4. Test-only waits out of the production model (step 3, decision W4)

One test namespace in the key, `KeeperBarrierKey.test(KeeperTestWait)`, and one input, `.awaitTest(KeeperTestWait)`, replace the four test wait inputs and the two test fields:

```swift
enum KeeperTestWait: Hashable, Sendable {
    case inFlightWorkIdle               // was .awaitInFlightWork / coreBarrierWaits.inFlightWork
    case inputDrainIdle                 // was .awaitInputDrainIdle / coreBarrierWaits.inputDrainIdle
    case requestedSyncWork(atMost: Int) // was .awaitRequestedSyncWork
    case waitCount(KeeperWaitCount, atLeast: Int) // was .awaitWaitCount
}
```

- Every one is a barrier wait, `.cancelsCall`, so a test's bound cancels it and the core withdraws it.
- **The gate is a counter, not the core's** (MF5). `waiterCount(on:)` answers one exact key, not a namespace, so the gate stays a model counter, `testWaitsParked`. It is only ever incremented or decremented, never assigned (MF-b):
  - +1 when `wait` returns `.waiting` (Barrier.swift:64);
  - −n when a `release` returns n `.test` waits;
  - −1 in `handleWaitEnded` for a `.test` key, **whatever the `WaitEnd`**:
    - `.withdrawn`: a cancel steps the hook (Barrier.swift:28–30), so a cancel never leaves the count high;
    - `.ended`: the backstop for a test wait that `endCore`'s releases missed;
    - `.answered`: a published reply that claims a parked entry. No test wait is answered that way (each is answered only through `release`), but the hook counts it, so the count can't drift if one ever is;
    - `.timedOut` is unreachable, because test waits carry no timeout.
  - **When it is exact.** The driver removes a wait's entry before it runs that wait's queued hook. Between the two, other steps can run: `runSegment` steps abandonments before the queued `waitsEnded` hooks, and with two hooks queued, the first hook is itself a step before the second (TurnActor.swift:868–879). So between a removal and its hook the counter can be **high, never low**. It is exact only where `core.rt.waitsEnded` is empty. A high count only costs one more scan in `answerTestWaits`.
  - **Where it is checked (MF-2).**
    - At each debit, a debug assertion checks `>= 0`.
    - Exactness is checked only at a boundary where `waitsEnded` is empty: at `KeeperModel.handle`'s entry, for an input admitted from the queue (`admit`). `runSegment` admits a queued input only after `abandoned` and `waitsEnded` are both empty (TurnActor.swift:868–879). A mail step doesn't qualify: the segment's prelude takes mail before it looks at `abandoned` and `waitsEnded`, so a mail step can see `waitsEnded` non-empty (Review r4's nit).
    - The tests read the counter through a query, which is such a step.
    - The end: once `endCore`'s releases and the `.ended` hooks they leave have settled, the next queued step reads 0. The check is an invariant, not a write, so a missed key can't underflow it. It is not checked "at the next step", which can be one of those hooks.

  `waitCountParked`'s problem today (M:108–112, stale after a cancel) is that it's raised at registration but only recounted at a release, so a cancel leaves it high. The hook's −1 fixes that. `waitCountParked` goes.
- **Released where today's releases are** (MF5, S-3). One counter, two positions, as today:
  - `.requestedSyncWork` waits are answered right after the follow-ups are staged and before `runCoreJobEffects` (M:1269), where `answerSyncWorkWaits` runs today;
  - the other three kinds later, where `endOfStep` answers them now, in today's order inside the shared helper (S-e): `.waitCount` first, then in-flight work, then input-drain idle. The order is by kind, not by `InputID` across kinds;
  - `handleAbandoned` answers **only** `.requestedSyncWork` waits, replacing its `answerSyncWorkWaits` call (M:1237).

  So `answerTestWaits(&turn, kinds:)` takes the kinds it may release. No `endOfStep` follows an abandonment, so a rebind that abandons the last writer-drain request has no later input to wake the waiter. Production never parks a test wait, so production pays one integer compare per step, as today.
- Pinned:
  - the last test waiter cancelled: the count returns to 0, and a witness of `answerTestWaits`' release calls stops counting;
  - an abandonment with no later input: a `.requestedSyncWork(atMost: 0)` waiter is answered by the abandonment's own step.
- `.countLeaveEndWaiters` stays: it's a query (`waiterCount(on:)`), not a wait.
- `.endCoreForTesting`, `.failLandForTesting` and `.markDrainingForTesting` stay. They drive the machine; they don't wait. Moving them is not this issue.
- `initializationArrivals` and `freezeArrivals` stay on the side store's test hooks (they are already outside the model). Once the freeze's waits are on the barrier, the freeze count could read `TurnStats.barrierWaits` by key instead, but the stats count all keys together. Not worth a SwiftStateTurns change here.
- `KeeperModel.requestedSyncWork` stays if P5 finds a production reader after K2-3; otherwise it moves to the side store's test hooks with its two writers.

Rejected: a debug observer outside the core, which test code installs to watch each step's end. It removes the inputs too, but a test then has to check the current state and register in one step, which is a new control input anyway, and a cancelled observer has no core to withdraw it.

## 5. Decisions

**W1: the core's end releases a named list of keys before `endAll`, `.leaveEnd` excepted; the kept stop callers move to one array.** §3, §3.1.

**W2: the stop that arrived before the initialization waits again on `.drained`.** Today `beginStopAfterInitialization` moves the callers between arrays. On the barrier the step releases `.stopAfterInitialization` and `admitStop` waits each one on `.drained`, in the same step, like `wakeCancelledLeaveWaits` (M:1428–1456). The order of callers is kept: `release(where:)` returns them oldest first by `InputID`, which is their arrival order. The re-wait sits in the step that completes the initialization (`beginStopAfterInitialization`, M:1826–1832), so a drain that already finished is joined there and answered by `answerStopCallers` in that same step (S2).

**W3: the action-job wait is keyed by the newest job at arrival.** Today the caller holds the table's keys at arrival and is answered once none is left. Keyed `.actionJobs(through: max)`, it is answered once no job at or below `max` is left. The two agree if a job inserted after the caller arrived always has a larger sequence, which P4 now verifies (live sequences only grow, and a job is inserted in the segment that takes its sequence). Step 0 re-checks P4 at K2-3's merge, as a gate. If it no longer holds, the fallback is one key `.actionJobs` with the job list as payload, released and re-waited per step. The release's gate is a model count of parked action-job waits, with no table of past `through` values (S5). It follows MF-b's rule: it is only ever incremented or decremented, never assigned (S-d):
- +1 when the wait returns `.waiting`;
- −n when a release returns n;
- −1 in `handleWaitEnded` for an `.actionJobs` key.

It is checked as zero after settlement, at the boundary §4 names, never set to zero at the end.

**W4: the test waits are one namespace of keys and one input.** §4.

**W5: `.plain` payload.** Waits that carry nothing share one payload case, instead of each test wait reusing `.syncWorkWait`.

**W7: the freeze's timeout is the barrier's, with `handle`'s epilogue and a 1 ns floor.** §2.1.

**W6: releases stay where they are.** Each release moves to `release(where:)` at its current call site. Making the releases level-triggered in `endOfStep`, as the leave wait's are (§4.1 of the barrier plan), is a different change with its own risk, and the census shows four edge-triggered releases (`initialized`, `drainEnded`, `ticks`, the stop) whose conditions are events, not levels.

## 6. Order

One pull request after K2-3 merges, one commit per step ("batch small steps, no stacks"):

0. **Re-read at K2-3's merge.** The census's pointers, P4, P5, and which suites still pin each wait now that decision B removed the differential suites. The PR body carries the re-read table.
1. **The test namespace** (§4): `KeeperTestWait`, `.awaitTest`, `answerTestWaits`; delete `inFlightWork`, `inputDrainIdle`, `waitCountParked` and the four inputs. First because it's test-only and proves the namespace.
2. **`initialized`, `drainEnded`, `ticks`:** no timer, no move between waits. The tickless tick's caller waits on `.tick(nil)` **before** `inputDrainStep` runs, which can release it in the same step (M:2508–2509, S2).
3. **`drained` and `stopsAwaitingInitialization`:** W2, and §3.1's `stopCallersAfterEnd` with the late `.shutdown`. The two kept-stop cases move first, from `KeeperCoreDifferentialTests` to `KeeperCorePathTests` (§3.1).
4. **`actionJobs`:** W3.
5. **`freeze`:** W7. The barrier's timeout replaces `.freezeWait` and `.freezeTimedOut`, `handle`'s tail becomes `stepEpilogue`, and the test seam for the core's clock comes in (§2.1). The held intakes stay as they are (§1.1).
6. **Delete `KeeperCoreBarrierWaits` and its `isEmpty`** if step 0 found no reader left; otherwise this step says who reads them. `coreWaitsLeft` (KeeperSideStore.swift:142–148) sums §1.1's side tables, the model's nine wait collections and both sync-follow-up collections. Each step that removes a collection removes its term (S-4). Its surviving readers outside the differential suites, `KeeperCorePathTests.swift:216`, `:259`, `:1605` and `KeeperCensusTests.swift:199`, are re-read in the step that removes a term, and their expectation updated there.

**Tests,** per step: the suites that pin the wait rerun unchanged (named in step 0); one new case per exit the move touches:
- the release;
- `endCore`'s answer;
- a late caller after the end;
- for the freeze, the timeout, the expired budget, a newer generation replacing an older one before its timer, the resume and the stop;
- for W2, the stop's callers answered once, after the drain, including a drain that finished before the initialization did;
- for W3, a job added after the caller arrived doesn't hold it;
- S2's two orders: a tickless tick whose drain ends in the same step answers its caller in that step; a stop parked before the initialization joins a drain that already finished.

Tests read a **per-kind witness**: a park count and an exit count per key kind, in the side's test hooks (the park hooks there now, plus one exit hook per kind). They never read the current waiters, and never `TurnStats.barrierWaits`, which counts every registration across all keys, W2's re-wait included (S4). Each step's cases also run under `taskset -c 0` on the Linux cloud worker (D12).

**Mutants** (run in the cloud, listed in the PR body), each with the case that kills it:
- `endCore` skips the `.initialized` release. The `.ended` backstop still answers, so a hang check can't kill it. Both normal completions (success and failure) answer their waiters before `endCore` can run, so the reachable case is an **initialization held** (its hold point) with a waiter parked, then the core ended: the waiter is answered `TurnError.closed`, and the per-kind exit witness counts a release at `endCore`, not a backstop answer (S4, S-6). Success and failure through normal completion are pinned separately, each answered with its value. The tickless `tickWaitParked` hook keeps firing only for a wait that survives its step (S-6).
- The freeze's `.timedOut` answer ignores the generation: the superseded-generation case fails.
- W3 keys by the oldest job instead of the newest. The case captures two jobs, a caller arriving after both, and the older job finishing first: the mutant answers early (S4).
- W1 answers the kept stop callers at the end: the record-before-answer case fails.
- The late `.shutdown` after the end is answered at once instead of appended: the ported late-stop case fails (§3.1).
- `handleWaitEnded` drops the −1 for a withdrawn `.test` wait: the cancelled-last-waiter case sees the gate stay high.
- `handleAbandoned` drops its `answerTestWaits`: the abandonment-with-no-later-input case hangs to its bound.
- W7's floor removed: the 0.5 ns case answers `.timedOut` instead of `.drained`.
- `stepEpilogue` not called from the freeze's timeout: the stepped-input hook misses `freezeTimedOut`, and a wait the epilogue answers stays parked.

## 7. #954's checklist (D1–D21)

| Row | This plan |
|---|---|
| D1 | **Handled.** §1's table lists every exit of every wait (release, timeout, resume, stop, the core's end, a late caller), and §3 keeps each one's answer. The barrier adds the exits these waits don't have today (withdraw) without using them: every production sender stays `.ignoresCancel`. |
| D2 | Not applicable: no long flow is added. The stop's phases stay `stopPhase`'s. |
| D3 | Not applicable: no flow syntax; waits are plain `Turn.wait` calls in steps. |
| D4 | Not applicable: no new steps; each release stays in its named step (W6). |
| D5 | Not applicable: the join's waits aren't touched (`leaveEnd` is on the barrier already). |
| D6 | Not applicable: the join's cancel contract is untouched; no sender changes its cancellation policy. |
| D7 | Not applicable: no follow-up is scheduled; releases run in the step that meets the condition. |
| D8 | Not applicable: no chain; the only re-wait (W2) is in the same step, once per caller. |
| D9 | Not applicable: no budget policy. |
| D10 | Not applicable: no port re-arm is read. |
| D11 | **Handled.** §4 designs the test waits with the barrier: one namespace, withdraw on the test's bound, registrations counted, never current waiters. |
| D12 | **Handled.** Each step's cases run under `taskset -c 0` on the cloud worker (§6). |
| D13 | **Handled for condition waits.** After this plan every keeper **condition** wait is a keyed barrier wait, with four named exceptions: §3.1's `stopCallersAfterEnd` (it outlives `endAll`); the input-turn waits and the slot waits (§1.1: flow continuations answered by data, which outlive the end; proposed owner #954's flow `Wait`); and the held intakes (§1.1: inputs, not waits; #129). #954's `Wait` builds on the barrier for the first kind and owns the second. |
| D14 | **Deferred to #612.** Replay keepers don't run on the core until #612, which owns these keys on a replaying core, including how `Turn.wait` behaves there: today a replaying core stops the process on a barrier wait (`fatalError("TurnCore: a replaying core doesn't take barrier waits")`, Barrier.swift:196–198), and the mailbox ledger records mail, not barrier registrations (#745, #756). Of the replay owner's 11 entries, `stepTickOnce` and `awaitInitialization` reach the `ticks` and `initialized` waits on the core today only through live keepers. |
| D15 | **No exception removed or added; owners named** (the list follows the table). This plan moves the freeze's core waits but leaves CLAUDE.md's reentrancy exceptions as they are. §1.1's held intakes stay with #129. |
| D16 | **Handled.** Nothing reschedules itself: W2's re-wait happens once per caller in the releasing step, and no release queues an input. |
| D17 | Not applicable: the releases read model state (`debugInFlightWork`, the job table, the initialization), not a port condition. |
| D18 | **Unchanged: no new cross-core call.** Every release and answer is in the keeper's own step. One existing seam is reached through a released wait: a leave's `.leaveEnd` release drives the parked join (`joinDrive`, M:2897) into `admitJoiningSessionInStep` through `callOut` (M:1867), the nested core seam. This plan moves no part of it. Its contract is written in #1083's §4.2.1. |
| D19 | **Not applicable: this plan adds no own-core send.** One exists today: the keeper's `flush` turns `.drainStarting` into `sendNoted(.drainStart)` to its own core (LiveLandTurns.swift:666–685), stepped in the same segment when it is unheld (the test detours' branches send later), once per land (`drainRequested` is never cleared). This plan leaves it as it is. W2's re-wait is a `Turn.wait` in the releasing step, not a send. |
| D20 | **Local bookkeeping: not applicable.** Registering, releasing and answering a wait run in steps, with no `perform`. **The writer-drain follow-up**, an existing request whose `perform` acts on the port (`makeStagedSyncFollowUps`, M:1269), is unchanged here. Whether it re-checks its generation at the act is D20's question for its owner, the sync follow-ups of K2-2 (#700); this plan only keeps its `handleAbandoned` release (§4). |
| D21 | **The owner of §1.1's input-turn and slot waits** (Main, 2026-12-05: #954's flow `Wait`). They are excluded here because their answer arrives in an input that still steps after `endAll`, and `wait` refuses `.ended` (Barrier.swift:199). Two more properties the flow `Wait` must keep: (a) the server-input kick's input-turn continuation has **no waiting `InputID`** and owes `debugEndWork` at its completion (`.serverInputKick`, M:480; M:3057), so it is bookkeeping, not a caller; (b) a slot has **one reader** (K:6854 refuses a second), and a reader's cancel reaches the job through its box without abandoning the result read (K:6845–6847, KeeperOwner.swift:261). `heldWhileFrozen` isn't in D21: it holds intakes, not waits (§1.1), and stays with #129. |

D15's owners, one per remaining exception:
- the join/leave resolvers and the freeze drain's `debugFreeze` re-check (#129): the actor-path re-check goes with K2-3 (#700), which updates the line;
- re-evaluation keepers' non-turn replay: #612;
- the reevaluation monitor's tick read: #387;
- `LandFailureMailbox` standing in for the core's mailbox: #700 (it goes once the keeper is on the core's mailbox);
- the action frame's keeper bookkeeping (`debugEndWork`, `awaitInputTurn`): the actor path, which K2-3 deletes.

## 8. Risks

1. **Per-step cost on a tick land, and with test observers.** `loopTick` parks a tick caller every tick, so the barrier is rarely empty there, and `release(where:)` filters the whole waiter table. The gates stay O(1) by key (`waiterCount(on: .freeze) > 0`, `waiterCount(on: .tick(id)) > 0`, the test counter); W3's release has no single key and is gated by "an action-job wait is parked" (a model count, or the table of `through` values). Check: a `ServerLoadTest` A/B in one container from the pinned image, base and change. As the standing rule says, it never gates the merge: it runs after the merge, on the merged SHA. Two more cells, each against base (S5): overlapping manual ticks (`stepTickOnce` while `loopTick`'s caller is parked, so two `.tick` keys are live), and an action-job observer parked through a burst of jobs (W3's release on every step).
2. **The order of answers inside a step changes** where a step answered several arrays: today `endCore` answers in a fixed field order, and the barrier returns by `InputID` across keys. W1 keeps `endCore`'s field order by releasing one kind at a time, each kind with one predicate over all its keys (S-e), so callers within a kind come back in `InputID` order. A test that asserts the order of answers across kinds would show a difference; none is known.
3. **W3's assumption** (P4, verified; re-checked at step 0 as a gate).
4. **K2-3 moves code this plan names.** Step 0 re-reads every pointer; a wait K2-3 deleted drops out of the plan.

## Probes

Environment: reading at 3c728337 (`git show`/`grep` on `origin/main`, macOS); K2-3's plan read at `origin/plan/700-k2-3` (c41aaf88). No build. Rev 2's reads are at 3c728337 too, by grep: another session held the build slot, so no LSP. Rev 2.1 re-read every LandKeeper citation with `git show 3c728337:…`, because rev 2 had read that file from a working tree 8 lines ahead past K:4648; KeeperMachine, KeeperSideStore and KeeperOwner are unchanged there (`git diff --quiet 3c728337`).

- **P1 (verified, read): the census.** §1's table, each line read at the pointer it names. `KeeperCoreBarrierWaits` M:81–118, `isEmpty` M:116–119 (`freeze.isEmpty && initialized.isEmpty && drained.isEmpty && drainEnded.isEmpty && stopsAwaitingInitialization.isEmpty && actionJobs.isEmpty && ticks.isEmpty && inFlightWork.isEmpty && inputDrainIdle.isEmpty`); `KeeperBarrierKey` M:23–36 (`leaveEnd`, `requestedSyncWork`, `waitCount`).
- **P2 (verified, read): no array sender reads a cancellation.** O:116 `callNoted(.awaitInitialized, cancellation: .ignoresCancel)`; O:352 `.awaitDrained`, O:366 `.tickDue`, O:375 `.awaitActionJobs`, O:381 `.awaitInFlightWork`, O:390 `.awaitInputDrainIdle`, O:487 `.freeze`, O:533 `.shutdown`, all `.ignoresCancel`; O:408 `.awaitWaitCount` and O:637 `.awaitRequestedSyncWork` are `.cancelsCall`. So moving the production waits onto the barrier changes no cancellation behaviour.
- **P3 (verified, read): a barrier wait can't outlive the core's end.** B:181–184: a wait ends at its release, its timeout, its withdraw, a published reply, "or `endAll()` ends the core"; B:199 `if core.rt.ended { return .refused(payload, .ended) }`. And `endCore` keeps stop callers past the end: M:1486–1489 (`if !stopKeepsCallersAfterTheEnd { done = coreBarrierWaits.drained + done … }`). Hence W1's one array.
- **P4 (verified, read): a live action job's sequence is larger than every job inserted before it.**
  - The intake takes the sequence and starts the job in one body, with no await: `let sequence = sequence.take()` (K:6382), then `startActionJob(…)` (K:6397), which inserts `actionJobs[sequence]` (K:6185).
  - `KeeperSequenceCounter.take()` only grows the counter: `next += 1` on the live path (KeeperModel.swift:538–542).
  - The one place that sets it, `restoreSequenceWatermark`, returns unless the keeper is `.reevaluation` and only moves forward (`if model.sequence.next <= watermark { model.sequence.next = watermark }`, K:4077–4080).

  - Replay's initialization also assigns `record.sequence` (K:1645, `.reevaluation` only). So P4 covers live job insertion only. Replay keepers aren't on the core until #612 (D14).

  Step 0 re-checks this at K2-3's merge, as a gate for W3.
- **P5 (verified at 3c728337, read; re-checked at K2-3's merge): the readers of `KeeperModel.requestedSyncWork`, `isEmpty` and `coreWaitsLeft`.**
  - `requestedSyncWork`:
    - core writers M:1942 (`-= 1`) and K:7810 (`+= 1`);
    - readers: the test wait (M:990, M:1244–1246), the audit K:6138 (under `coreReplies.onCore`, K:6133–6140: a core-side invariant, so it survives K2-3 and moves with the counter), and `hasRequestedSyncWorkForTesting` (O:642).
    - The actor's own reads (K:4976–5028) are the actor path, which K2-3 deletes.
    - So no production decision reads it. The audit does, so if the counter moves to the side store's test hooks, the audit reads it there.
  - `coreBarrierWaits.isEmpty`: K:6122, under `!coreReplies.onCore`, the actor-path audit.
  - `coreWaitsLeft`: `KeeperCoreDifferentialTests` (KCDT:1341, :2418, :3619, :4805), `KeeperCorePathTests.swift:216`, `:259`, `:1605` and `KeeperCensusTests.swift:199` (S-4). It sums the model's wait collections as well as the side tables (KeeperSideStore.swift:142–148).
  - Found by grep at 3c728337. The Mac slot was held, so no LSP; LSP `findReferences` at the merge decides step 6 and §4's last bullet.
- **P7 (verified, read): the side tables and the freeze's step (rev 2).**
  - §1.1's cites, each read at 3c728337: `KeeperCoreInputWait` M:466; `KeeperCoreSlotReplies` M:498; `KeeperCoreInputReplies` M:505; `awaitCoreInputTurn` M:3012; `answerDroppedCoreInputWaits` M:3073; `holdAtFreezeBarrier` M:2690; `releaseCoreHeldIntakes` M:2703; `awaitActionResultBody` K:6848–6873; `fillActionSlot`'s core branch K:6797–6800; the drop K:7666–7668; `endCore`'s stranded slot readers M:1514–1522.
  - `endAll`'s doc (Turn.swift:101–113): "`run`, `query`, control inputs and the completions of work in flight still step", which is why those tables outlive the end.
  - `handle`'s tail: `endOfStep` M:1212, `onInputSteppedForTesting` M:1213, the mirror's `defer` M:755–758.
  - The barrier's expiry: `if timeout < .nanoseconds(1) { return .expired(payload) }` (Barrier.swift:217).
  - Its timeout path: `core.stepWaitEnded(caller, waiting, .timedOut)` (TurnActor.swift:619).
  - The late `.shutdown`: `if stopKeepsCallersAfterTheEnd { coreBarrierWaits.drained.append(caller) } else { turn.reply(to: caller, .success(.done)) }` (M:1185).
- **P6 (verified, read): the existing pattern.** The join's leave wait: `turn.wait(caller, on: .leaveEnd(made.playerID, generation: leavingGeneration), holding: payload)` with no timeout (M:2620–2639), `.refused` arms per refusal, `release(where:)` in `releaseEndedLeaveWaits` (M:2876–2908), re-wait in `wakeCancelledLeaveWaits` (M:1428–1456), and `handleWaitEnded` per payload (M:2913–2938). `endCore` releases `.requestedSyncWork` and `.waitCount` before `endAll` and answers them `.done` (M:1507, M:1509): W1's rule, already in use.
- **537f7b4d (the counter's check site, named at `KeeperModel.handle`'s entry):** no new probe. It renames where rev 2.2's check runs; the reading it relies on is the same as rev 2.2's: `runSegment` admits a queued input only after `abandoned` and `waitsEnded` are both empty (TurnActor.swift:868–879 at 3c728337). Step 4's counter test checks it in code.

## Questions

- **Q1 (maintainer):** W4's test namespace keeps the test waits in the production `KeeperBarrierKey` type, though out of the model's fields. Is that "out of the production model" enough, or should they leave the type too (the rejected observer, §4)? Recommended: the namespace.
- **Q2 (Main or maintainer):** §1.1 proposes #954 (D13's flow `Wait`) as the owner of the input-turn waits and the slot waits, which can't be barrier waits because they outlive the core's end. Confirm, or name another issue.
