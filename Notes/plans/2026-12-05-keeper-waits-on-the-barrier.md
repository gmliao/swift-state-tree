# The keeper's waits on the turn core's barrier (#953, the finish)

**Status:** plan only, for review. Code starts after K2-3 (#700) merges, from its merge commit.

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

`KeeperCoreBarrierWaits` (M:81–118) holds the core's own waits as plain arrays, outside the barrier. Its `isEmpty` (M:116–119) lists the fields by hand, and `waitCountParked` isn't in it. Three waits already use the barrier's keys (`KeeperBarrierKey`, M:23): `leaveEnd`, `requestedSyncWork` and `waitCount`.

| Field | Parked by | Production? | Released by, answer | Other exits | Per-caller data |
|---|---|---|---|---|---|
| `freeze` `[UInt64: [InputID]]` | `.freeze(generation:timeout:)` → `freezeStep` (M:1335); `LandKeeper.debugFreeze` is public | yes (debug API) | `answerCoreFreezeWaits` (M:1593) at `debugInFlightWork == 0`, from `endOfStep` (M:1276) and `endTick` (M:2268): `.drained` for the active generation, `.released` for older ones, through `drainOutcome` (closed first) | a timer per caller, on its own key `.freezeWait(caller)` (M:19, M:1339–1340) → `.freezeTimedOut` (M:902–912): `.timedOut`, or `.released` if a newer generation replaced it; the resume (`answerAllCoreFreezeWaits(.released)`, M:1381/1399); the stop (`endDebugFreezeForShutdown`, M:1389, M:2299); `endCore` (M:1468–1475). A zero budget answers `.timedOut` without parking (M:1331) | the generation (the dictionary's key) |
| `initialized` | `.awaitInitialized` (M:966–980), sent by `ensureInitialized` (O:115) before every facade entry | yes | `answerInitializationWaits` (M:1805) from `.initializeDone` (M:960) or a phase's `.done` (M:1764): `.done` or the initialization's failure | `endCore` (M:1476–1479): the initialization's answer, or `TurnError.closed` if it never ended. A late caller after the end gets `closed` (M:976) | none |
| `drained` | stop callers through `admitStop` (M:1847); a `.shutdown` after the end while `stopKeepsCallersAfterTheEnd` (M:1185); `forceShutdown` is public | yes | `answerStopCallers` (M:2428), skipped while the stop waits for its tick, its shutdown turn or its record; from `.drainFinished` (M:1157), `startDrainIfIdle` (M:2383, M:2394) and `stopStartsDrain` | `endCore` answers them only when `!stopKeepsCallersAfterTheEnd` (M:1486–1489); otherwise they **outlive the core's end** until the record is taken | none |
| `drainEnded` | `.awaitDrained` (M:1077, public `waitUntilDrained`); `.destroyTimerFired` when its firing drains (M:821) | yes | `.drainFinished`'s step (M:1158–1160): `.done` | `endCore` (M:1485); late callers answered at once (M:803, M:1074) | none |
| `stopsAwaitingInitialization` | `.shutdown` before `didInitialize` (M:1191) | yes | `beginStopAfterInitialization` (M:1826–1832): each caller goes through `admitStop`, so it **moves to `drained`**, not answered | `endCore` (M:1485, M:1491): `.done` | none |
| `actionJobs` | `.awaitActionJobs` (M:1058–1068): `waitForActionJobs` (package, K:2995; `DeterminismCheck.swift:292`), the FIFO barrier of `runLoopSyncForTesting`/`driveSyncDueForTesting` (L:374, L:382) | package and testing library | `answerActionJobWaits` (M:1580) from `endOfStep` (M:1277), once every job it arrived with left the table: `.done`, in arrival order | `endCore` (M:1496) | `jobs: [Int64]`, the table's keys at arrival |
| `ticks` | `.tickDue` with a caller: tick land M:2233, tickless M:2508; the loop's `loopTick` (L:332) every tick, `stepTickOnce` (public, O:361; `ReevaluationEngine.swift:393`) | yes, **every tick** | `answerTickWaits(through:)` (M:2245): the tick's `.tickRecordTaken(tickId)` (M:1176), or a tickless drain's end (M:2531, `through: nil`) | `endCore` (M:1503) | `tickId: Int64?` (nil: a tickless drain) |
| `inFlightWork` | `.awaitInFlightWork` (M:1039–1046), `waitForInFlightWorkForTesting` | tests only | `endOfStep` (M:1282–1285) at `debugInFlightWork == 0` | `endCore` (M:1498) | none |
| `inputDrainIdle` | `.awaitInputDrainIdle` (M:1047–1054), `waitForInputDrainIdleForTesting` | tests only | `endOfStep` (M:1286–1289) at `!inputDrainScheduled` | `endCore` (M:1500) | none |
| `waitCountParked` (an `Int`) | raised when a `.waitCount` barrier wait registers (M:1027) | tests only ("always 0 in production", M:111) | recounted by `answerWaitCountWaits` (M:1562–1576) | `endCore` zeroes it (M:1510) | n/a; not in `isEmpty` |

**Cancellation.** Every sender that parks in one of these arrays uses `.ignoresCancel` (O:116, :352, :366, :375, :381, :390, :487, :533). No array reads a cancellation. Only the two test waits already on the barrier use `.cancelsCall` (`.awaitRequestedSyncWork` O:637, `.awaitWaitCount` O:408).

**Who reads emptiness.** `isEmpty` is read once, in `actionTableViolations` (K:6122), behind `!coreReplies.onCore`: an audit of the actor path. `coreWaitsLeft` (S:142–147), the arrays' sum without `waitCountParked`, is read by `KeeperCoreDifferentialTests` only. K2-3 deletes both readers (the actor path, and decision B's differential suites). No production decision reads either.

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
| action jobs | `.actionJobs(through: Int64)` | `.plain` | at `endOfStep`: release each key whose `through` is below every job left in the table (decision W3) |
| tick callers | `.tick(Int64?)` | `.plain` | `answerTickWaits(through:)`: release `.tick(id)` for the taken record's `tickId`, or `.tick(nil)` at a tickless drain's end |

The payload `.syncWorkWait`, shared today by the two test waits, becomes `.plain` too (W5). The freeze's timer moves onto the barrier: `wait(…, timeout: budget)` replaces `turn.start(.freezeWait(caller))` and the `.freezeTimedOut` input. `handleWaitEnded(.timedOut)` with a `.freeze(generation)` payload answers as `.freezeTimedOut` does today: `.timedOut` while that generation is active, `.released` once a newer one replaced it, through `drainOutcome`. A budget under one nanosecond comes back `.expired`, answered `.timedOut` at once, as M:1331 does. The keeper's key `.freezeWait` and the input `.freezeTimedOut` go.

## 3. The core's end (decision W1)

`Turn.endAll()` ends every barrier wait with `.ended` (B:181–184). Four of today's per-field answers at `endCore` aren't the default `TurnError.closed`: the freeze's outcome, the initialization's answer, `.done` for the rest, and the stop callers that **outlive the end** while `stopKeepsCallersAfterTheEnd` (M:1486–1489).

`endCore` keeps doing what it does for `.requestedSyncWork` and `.waitCount` today (M:1507, M:1509): it releases every keeper key **before** `endAll`, in today's order, with today's answers. The exception is the stop callers kept past the end: they leave the barrier into one plain array, `stopCallersAfterEnd: [InputID]`, which `answerStopCallers` answers once the record is taken. Its doc says why it is an array: a barrier wait can't outlive `endAll`. `handleWaitEnded(.ended)` answers per payload, with the same answers, as a backstop for a wait that slipped past `endCore`. A wait refused `.ended` (a caller arriving after the end) keeps today's late-arrival answers, which are checked before the wait (M:976, M:803, M:1074).

Rejected: (a) every field answered by `handleWaitEnded(.ended)` alone. It would answer after `endAll`, in the hook's own steps, so the order of answers in `endCore` changes, and the kept stop callers still need a place. (b) Keeping the stop callers parked through a request's `reply(after:)`: the record's handoff isn't a request the stop owns.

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

- Every one is a barrier wait, `.cancelsCall`, so a test's bound cancels it and the core withdraws it. That fixes `waitCountParked`'s stale count after a cancel (M:108–112): the gate becomes `waiterCount` over the namespace's keys, kept by the core. `waitCountParked` goes.
- `answerTestWaits(&turn)`, one call in `endOfStep`, releases the satisfied ones. Its gate is one model counter, `testWaitsParked`, raised at each registration and recounted from the barrier at each release, the scheme `waitCountParked` uses now, for the four kinds together. Production never parks one, so production pays one integer compare per step, as today.
- `.countLeaveEndWaiters` stays: it's a query (`waiterCount(on:)`), not a wait.
- `.endCoreForTesting`, `.failLandForTesting` and `.markDrainingForTesting` stay. They drive the machine; they don't wait. Moving them is not this issue.
- `initializationArrivals` and `freezeArrivals` stay on the side store's test hooks (they are already outside the model). Once the freeze's waits are on the barrier, the freeze count could read `TurnStats.barrierWaits` by key instead, but the stats count all keys together. Not worth a SwiftStateTurns change here.
- `KeeperModel.requestedSyncWork` stays if P5 finds a production reader after K2-3; otherwise it moves to the side store's test hooks with its two writers.

Rejected: a debug observer outside the core, which test code installs to watch each step's end. It removes the inputs too, but a test then has to check the current state and register in one step, which is a new control input anyway, and a cancelled observer has no core to withdraw it.

## 5. Decisions

**W1: the core's end releases before `endAll`; the kept stop callers move to one array.** §3.

**W2: the stop that arrived before the initialization waits again on `.drained`.** Today `beginStopAfterInitialization` moves the callers between arrays. On the barrier the step releases `.stopAfterInitialization` and `admitStop` waits each one on `.drained`, in the same step, like `wakeCancelledLeaveWaits` (M:1428–1456). The order of callers is kept: `release(where:)` returns them oldest first by `InputID`, which is their arrival order.

**W3: the action-job wait is keyed by the newest job at arrival.** Today the caller holds the table's keys at arrival and is answered once none is left. Keyed `.actionJobs(through: max)`, it is answered once no job at or below `max` is left. The two agree if a job inserted after the caller arrived always has a larger sequence. P4 checks that the live core's sequences only grow; if they don't, the fallback is one key `.actionJobs` with the job list as payload, released and re-waited per step (dearer: a re-wait per pending caller per step).

**W4: the test waits are one namespace of keys and one input.** §4.

**W5: `.plain` payload.** Waits that carry nothing share one payload case, instead of each test wait reusing `.syncWorkWait`.

**W6: releases stay where they are.** Each release moves to `release(where:)` at its current call site. Making the releases level-triggered in `endOfStep`, as the leave wait's are (§4.1 of the barrier plan), is a different change with its own risk, and the census shows four edge-triggered releases (`initialized`, `drainEnded`, `ticks`, the stop) whose conditions are events, not levels.

## 6. Order

One pull request after K2-3 merges, one commit per step ("batch small steps, no stacks"):

0. **Re-read at K2-3's merge.** The census's pointers, P4, P5, and which suites still pin each wait now that decision B removed the differential suites. The PR body carries the re-read table.
1. **The test namespace** (§4): `KeeperTestWait`, `.awaitTest`, `answerTestWaits`; delete `inFlightWork`, `inputDrainIdle`, `waitCountParked` and the four inputs. First because it's test-only and proves the namespace.
2. **`initialized`, `drainEnded`, `ticks`:** no timer, no move between waits.
3. **`drained` and `stopsAwaitingInitialization`:** W2, and W1's `stopCallersAfterEnd`.
4. **`actionJobs`:** W3.
5. **`freeze`:** the barrier's timeout replaces `.freezeWait` and `.freezeTimedOut`. The held intakes (`heldWhileFrozen`) stay as they are: they are inputs re-run at the resume, not callers.
6. **Delete `KeeperCoreBarrierWaits`**, `isEmpty` and `coreWaitsLeft` if step 0 found no reader left; otherwise this step says who reads them.

**Tests,** per step: the suites that pin the wait rerun unchanged (named in step 0); one new case per exit the move touches:
- the release;
- `endCore`'s answer;
- a late caller after the end;
- for the freeze, the timeout, the expired budget, a newer generation replacing an older one before its timer, the resume and the stop;
- for W2, the stop's callers answered once, after the drain;
- for W3, a job added after the caller arrived doesn't hold it.

Tests count registrations (`TurnStats.barrierWaits`, the park hooks), never the current waiters. Each step's cases also run under `taskset -c 0` on the Linux cloud worker (D12).

**Mutants** (run in the cloud, listed in the PR body):
- `endCore` skips the `.initialized` release (a caller hangs until the test's bound);
- the freeze's `.timedOut` answer ignores the generation (the replaced-generation case fails);
- W3 keys by the oldest job instead of the newest (the added-job case fails);
- W1 answers the kept stop callers at the end (the record-before-answer case fails);
- `answerTestWaits` drops its gate recount (a cancelled test wait leaves the gate high; caught by the case that counts gate work after a cancel).

## 7. #954's checklist (D1–D17, issuecomment-7429672558)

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
| D13 | **Handled; this is its foundation.** After this plan every keeper wait is a keyed barrier wait except W1's `stopCallersAfterEnd`, so #954's `Wait` builds on the barrier with no hand-rolled list left behind. |
| D14 | Not applicable here: replay keepers don't run on the core until #612, whose plan adopts these keys. Of the replay owner's 11 entries, `stepTickOnce` and `awaitInitialization` reach the `ticks` and `initialized` waits on the core today only through live keepers. |
| D15 | **Partly.** The freeze's core waits move onto the barrier. The CLAUDE.md exception for the freeze drain (#129) names the actor's `debugFreeze` re-check, which K2-3 deletes; updating that line is K2-3's. |
| D16 | **Handled.** Nothing reschedules itself: W2's re-wait happens once per caller in the releasing step, and no release queues an input. |
| D17 | Not applicable: the releases read model state (`debugInFlightWork`, the job table, the initialization), not a port condition. |

## 8. Risks

1. **Per-step cost on a tick land.** `loopTick` parks a tick caller every tick, so the barrier is rarely empty there, and `release(where:)` filters the whole waiter table. The gates stay O(1) by key (`waiterCount(on: .freeze) > 0`, `waiterCount(on: .tick(id)) > 0`, the test counter); W3's release has no single key and is gated by "an action-job wait is parked" (a model count, or the table of `through` values). Check: `ServerLoadTest` A/B in one container from the pinned image, base and change, before the PR leaves draft.
2. **The order of answers inside a step changes** where a step answered several arrays: today `endCore` answers in a fixed field order, and the barrier returns by `InputID` across keys. W1 keeps `endCore`'s field order by releasing one key at a time. A test that asserts the order of answers across kinds would show a difference; none is known.
3. **W3's assumption** (P4).
4. **K2-3 moves code this plan names.** Step 0 re-reads every pointer; a wait K2-3 deleted drops out of the plan.

## Probes

Environment: reading at 3c728337 (`git show`/`grep` on `origin/main`, macOS); K2-3's plan read at `origin/plan/700-k2-3` (c41aaf88). No build.

- **P1 (verified, read): the census.** §1's table, each line read at the pointer it names. `KeeperCoreBarrierWaits` M:81–118, `isEmpty` M:116–119 (`freeze.isEmpty && initialized.isEmpty && drained.isEmpty && drainEnded.isEmpty && stopsAwaitingInitialization.isEmpty && actionJobs.isEmpty && ticks.isEmpty && inFlightWork.isEmpty && inputDrainIdle.isEmpty`); `KeeperBarrierKey` M:23–36 (`leaveEnd`, `requestedSyncWork`, `waitCount`).
- **P2 (verified, read): no array sender reads a cancellation.** O:116 `callNoted(.awaitInitialized, cancellation: .ignoresCancel)`; O:352 `.awaitDrained`, O:366 `.tickDue`, O:375 `.awaitActionJobs`, O:381 `.awaitInFlightWork`, O:390 `.awaitInputDrainIdle`, O:487 `.freeze`, O:533 `.shutdown`, all `.ignoresCancel`; O:408 `.awaitWaitCount` and O:637 `.awaitRequestedSyncWork` are `.cancelsCall`. So moving the production waits onto the barrier changes no cancellation behaviour.
- **P3 (verified, read): a barrier wait can't outlive the core's end.** B:181–184: a wait ends at its release, its timeout, its withdraw, a published reply, "or `endAll()` ends the core"; B:199 `if core.rt.ended { return .refused(payload, .ended) }`. And `endCore` keeps stop callers past the end: M:1486–1489 (`if !stopKeepsCallersAfterTheEnd { done = coreBarrierWaits.drained + done … }`). Hence W1's one array.
- **P4 (assumption, read in part): live action-job sequences only grow.** The job table is keyed by `item.sequence` (K:6170, K:6185). The one place that sets a sequence back, `restoreSequenceWatermark`, returns unless the keeper is `.reevaluation` (K:4077–4078), which doesn't run on the core. Not yet traced: the allocator of `item.sequence` on the core. Step 0 checks it with the LSP (`findReferences` on the allocator); W3's fallback is in §5.
- **P5 (pending, at K2-3's merge): readers of `KeeperModel.requestedSyncWork`, `isEmpty` and `coreWaitsLeft`.** At 3c728337: `isEmpty` only at K:6122 (actor-path audit), `coreWaitsLeft` only in `KeeperCoreDifferentialTests`; K2-3 deletes both (its plan: the actor path; decision B, step 4). `requestedSyncWork`'s readers were found by grep of the bare name only. LSP `findReferences` at the merge decides step 6 and §4's last bullet.
- **P6 (verified, read): the existing pattern.** The join's leave wait: `turn.wait(caller, on: .leaveEnd(made.playerID, generation: leavingGeneration), holding: payload)` with no timeout (M:2620–2639), `.refused` arms per refusal, `release(where:)` in `releaseEndedLeaveWaits` (M:2876–2908), re-wait in `wakeCancelledLeaveWaits` (M:1428–1456), and `handleWaitEnded` per payload (M:2913–2938). `endCore` releases `.requestedSyncWork` and `.waitCount` before `endAll` and answers them `.done` (M:1507, M:1509): W1's rule, already in use.

## Questions

- **Q1 (maintainer):** W4's test namespace keeps the test waits in the production `KeeperBarrierKey` type, though out of the model's fields. Is that "out of the production model" enough, or should they leave the type too (the rejected observer, §4)? Recommended: the namespace.
