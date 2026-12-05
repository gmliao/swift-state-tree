# TransportAdapter on the turn core: B1 and B2 against today's main (#546)

**Status:** rev 14.2 of #546's B1 and B2, plan only, for review. It replaces B1 and B2 of `2026-11-19-adapter-turn-core-rewrite.md` (rev 13: §3.2 "B1" and "B2", §3.3 as it applies to B2, §3.4). That plan stays the record of B0, E, L1 and the B3–B6 outlines; L2 has its own plan (`2026-11-20-remove-adapter-off-mode.md`, done). Code waits for K2-3 (#700) to merge (§7).

**Rev 14.2 (2026-12-05)** answers Review r2 (cfb9b04f: 6 must-fix, 5 should, 2 nit), with a code-first spike's results (P10: `spike/1083-mf-bce` at 0bf3f292, run on the cloud, 9 of 9 green):
- **MF-A:** the guard's failure route is the keeper's reentry sentinel, so `callOut` ends the land in the same turn at all three nested sites. The refused query doesn't run, and each site's neutral return is named (§4.2).
- **MF-B:** the supersede's adapter-core part is one nested query, run before its loop. Every write of the supersede is listed with its owner and line (§4.3).
- **MF-C:** §4.2.1 is rewritten per route, from P10's measured core states. The witness is at the keeper's entries, on the submission. `currentStateLocated` and `syncTurnNow`/`syncNow` get rows. §4.2.1 is the seam's one statement; #1084 and #1086 cite it.
- **MF-D:** `SyncLagPolicy` and `SyncStreamRecordingDetail` become `@PlainData` (P11). `.lagClose` carries `closeGrace`. The timer's interval is snapshotted at each start (§4.1, §4.5).
- **MF-E:** every act re-checks its key's generation at the act, on the actor, with no await between the check and the keeper call. P10 ran it: unfenced, the stale act reached the keeper; fenced, it was refused. In-flight acts retire at the worker's real end, not in `handleAbandoned`. The nil-ticket paths keep today's delay and hold. The quiescence helper cancels at its deadline (§4.5, §4.6, N8).
- **MF-F:** the per-emit overflow transition is the one route, with one actor counterpart. Main's freeze-before-backlog order is kept over rev 13's (§4.2.3, N9).
- **Shoulds:**
  - S1: `markFlipped` from an answer is a named exception (§4.2.2, N5).
  - S2: the lint counts are pinned: unchanged, 3 and 7 (§2).
  - S3: the A/B budget is per phase, with a window and measured frame counts (§2).
  - S4: the D-rows are fixed (§6).
  - S5: the adapter takes a `TurnClock` at `init` (§3).
- **Nits:** `query`; three requests and a timer; the README row.

**Rev 14.1 (2026-12-05)** answered Review's NOT GO on rev 14 (a0dadf25: 6 must-fix, 6 should, 1 nit):
- **MF1:** the nested query's precondition (the adapter core is idle) is stated, checked at the three nested call sites by a guard that counts and ends the land, and tested on its `inSegment` branch (§4.2, N1). B1 adds the public read the guard needs (§3).
- **MF2:** a table of every cross-core call on B2's paths, with where it may run and what it makes visible when (§4.2.1). The rule: no keeper call from an answer or a `flush`; keeper calls run in actor code after the query returns, or in a `perform` (N6). Order witnesses besides the sentinel.
- **MF3:** the flip is marked in the answer, through the attempt's own object, before the frames are enqueued, as today (§4.2.2, N5). Witness: #867's test plus a counter at the enqueue.
- **MF4:** D15 names the two exceptions on B2's paths and what B2 does with each (§6).
- **MF5:** the lag policy and the timer's interval are machine state with setter queries, not `Behavior` (§4.1, N3).
- **MF6:** the lag sync and the repair are split into one external act per request, each after a validating step (§4.5, N7); the natural stop and the explicit stop are defined; the test wait leaves out the lag timer (§4.6).
- **Shoulds:** the machine is generic over `State`, backed by compile probe P8 (§3); the settle keeps fresh reads at publish and release (§4.4); §4.1 assigns every var Review listed; §2 lists the gate lints that change; D8, D10 and D17 reworded (§6); the A/B cells and thresholds stated (§2).
- **Nit:** the adapter's executor is TA:127–131.
- **D18**, added to #954's checklist for this review, is answered in §6.

**Issue:** #546.

**Base:** `main` at 3c728337 (#1074, K2-2 4d-5 PR C). Pointers are at that commit:
- "TA" is `Sources/SwiftStateTreeTransport/TransportAdapter.swift`;
- "LKT" is `Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift`;
- "LK" is `Sources/SwiftStateTree/Runtime/LandKeeper.swift`;
- "KD" is `Sources/SwiftStateTree/Runtime/KeeperModel+Drivers.swift`;
- "KO" is `Sources/SwiftStateTree/Runtime/KeeperOwner.swift`;
- "TC" is `Sources/SwiftStateTurns/TurnCore.swift`, "TAc" is `Sources/SwiftStateTurns/TurnActor.swift`.

**Decided inputs:**
- #555's golden harness stays as the gate, moved onto the core path by K2-3 (the maintainer, 2026-12-05: keep the harness, on the core). Every step here is gated by the golden compare, as in rev 13.
- B2 code waits for K2-3's merge, and B1 too (Main, 2026-12-05).
- Rev 13's D4 (a) and the machine's representation rule (B0, #666) hold unchanged.

## 1. Why a new revision

Rev 13 wrote B1 and B2 at base 25dbdbe8, before three changes:
- **L2 is done** (#695, #712, #718, #726, #739, #746). The adapter has no sync cycle: no `withSyncState`, no `beginSync`/`endSync`, no backlog retry (TA has none of `backlogDeferredSyncNow`, `backlogRetryScheduled`, `beginSyncRequests`; P5). Every sync on a live land is a keeper turn that calls `runSyncPhaseInTurn` back (LKT:91–106). Rev 13 itself marked the legacy cycle, `.syncCycle`, the backlog retry and decisions 1 and 4 superseded, and said B2's detail "is rewritten against the one sync path after L2's plan is GO". This is that rewrite.
- **The freeze settle is a keeper sync-only turn** (L2d-1, #726). It calls `runSettlePhaseInTurn` (LKT:104–118) from inside the keeper's turn, like the ordinary phase. Rev 13's decision 2 (the settle as an actor loop over `beginSync`/`endSync`, its commit a query in the segment where `beginSync` returned) has nothing left to stand on.
- **The keeper runs on a turn core** (K2, #1074): `LiveLandTurns<State>: TurnActor` (`LiveLandTurns.swift:149`) with `TurnCore<KeeperModel<State>>`, on an executor the land's actors borrow (`LandExecutorHost`, :65, :160–165). The keeper's turn body calls the adapter's phase from inside the keeper core's step, through `callOut` (KD:160–162, LK:8036; `callOut` LK:7707–7728). So once the adapter is a `TurnActor`, B2's commit query runs inside another core's step (§4.2, P1–P3). Rev 13 had the keeper's turn as actor code.

## 2. The gate

Each step's gate is rev 13's §3 gate in its one-mode form (L1 removed the switch), with the harness on the core path:
- the golden harness (#555), every cell compared, green or listed (`ExpectedDifferences.swift`, `RetiredRows.swift`);
- `swift test`, and with `USE_SYNC_TABLES=false` together with `TYPED_LEAF_VALUES=false`;
- the wall-clock cadence suite as CI runs it (`WALL_CLOCK_TESTS=1`);
- E2E for each `TRANSPORT_ENCODING`;
- the wall-clock baseline lowered for the files the step touched;
- `scripts/pre-push-checks.sh origin/main`.

**Lints that change in the same step as the code they pin** (each step's PR names the new counts):
- `scripts/gate-close-census.sh` allows `outputGate.close(` only in `closeAndNoteOutsideTurn`, `runSyncPhaseInTurnResult` and `closeOutputs`. B2 moves `runSyncPhaseInTurnResult`'s in-turn close into the commit answer; the census's allowed list changes to the answer's function in that step.
- `scripts/lint-turns.sh` (`isolated`, :80–81) and `TurnRulesLintTests.isolatedBoundaries` (`Tests/SwiftStateTurnsMacrosTests/TurnRulesLintTests.swift:74–75`) count `assumeIsolated` per file (S2):
  - TA is listed at 3: TA:4013 (`recordsSyncStream`), TA:4041 and TA:4179 (`submitSyncStream`). B2 moves each within TA: the read into the view's builder, and the two submits into actor code after the query returns (§4.2.1). Each is still one `keeper.assumeIsolated` call, so the count stays **3 before and after**. The listed reason gains "and reads whether it records".
  - LKT is listed at 7. B2's nested queries run inside LKT's existing `assumeIsolated` bodies (LKT:44, :104, :116), so it stays **7**.
  - §4.2's guard adds none: its keeper call is a `nonisolated` keeper method that goes through `forwardSync`, as P10's witness read did.
  - The PR that changes a count names the before and after.
- The turn rules lint applies to `AdapterMachine`'s file from B1 on (it's a `TurnMachine`).

**B2's host A/B**, rev 13 §5's builds, order and judgement, with these cells and thresholds:
- the cells: #554's five EncodingBenchmark cells (`rows-mp`, `rows-json`, `router-mp`, `rows-mp-100`, `json-control`, `ENCODING_BENCHMARK_PERF_WINDOW=iteration`) plus `nonsync`;
- per cell: mean `instructions:u` above base by more than max(0.5 %, 3 × base's spread) is a regression;
- the per-phase cost (S3): rev 13's +100-instruction budget was for one `core.read` per message. B2 adds one query per phase (an ordinal, a segment, the view's build), so its budget is **+400 instructions per phase**, measured in the `iteration` window, where one iteration is one phase. Per-frame figures are reported from each cell's measured frame count (frames ÷ phases, read from the benchmark's own counters), not assumed. `nonsync` is a named cell with its own line. Above +400 per phase in any cell, B2 stops for the maintainer;
- ACKs gain a query each (`.ack`), and the acks sit outside the timed window (`RouterJoin.swift:285–295`). `router-mp`'s timed span doesn't see them, so B2 adds one untimed count: instructions per ack, measured as the difference of two runs with and without acks in a test harness, reported and not judged;
- ServerLoadTest's zero-disconnect bar for both sides; encoded bytes and the patch and event counts equal base's.

B1 gets no A/B: it adds a core that no per-message path reads (P4, P8 for the shape); a Mac check of identical EncodingBenchmark outputs stands in, as for E.

## 3. B1: the adapter conforms to `TurnActor`, with an empty machine

- `TransportAdapter` conforms to `TurnActor` directly, as `LiveLandTurns` does (a generic actor with a borrowed executor, P4). It stores `let core: TurnCore<AdapterMachine<State>>`, built in `init` with the production clock (`SystemTurnClock`, as the keeper's, `LiveLandTurns.swift:183`), and no mailbox (`Mail = Never`); its limits are the keeper core's.
- **`AdapterMachine<State>` is generic** (`@PlainData struct`, in its own file in `SwiftStateTreeTransport`), as the keeper's `KeeperModel<State>` is. B2's queries carry `State`-typed values (the state, `SyncTableBroadcastDiff<State>`, the typed tables), and a generic machine carries them with no type erasure or box. Rev 13 §2.2's reason for a non-generic machine (its stored state holds no `State`-typed value) still holds for the stored part and doesn't decide the type. P8 compiles the shape: a generic `@PlainData` machine with a `Query` carrying `State`, `SyncTableBroadcastDiff<State>?` and a non-`Sendable` tools class, on a `package` generic actor with a borrowed executor (pending: the cloud runs it before B1).
- Its `Input`, `Effect`, `Output`, `Key` and `Query` are empty in B1 except `Key.land`, which the machine's first step starts (B2's first query) and B5 ends.
- `perform` and `flush` are empty. No call site changes.
- **SwiftStateTurns, additive:** a `package` read of whether a core is inside a segment, `TurnCore.isInSegment` (today `inSegment` is `@usableFromInline` internal, TC:146), with a core test. `isStepping` is `package` already (TC:142). §4.2's guard needs both from another module of the package, so neither is public.
- **The clock** (S5): `TransportAdapter.init` takes a `clock: any TurnClock` parameter, defaulted to `SystemTurnClock`, `package`, and builds its core with it. It replaces `setSyncLagClockForTesting` (TA:3425): lag reads `Turn.now` (§4.1), so a test passes its clock at `init`.
- **Access:** the conformance is on a `package` actor (E, #673), so the machine and its witnesses stay `package`: every `TurnMachine`/`TurnActor` requirement and every type they mention (P8). No public API change (the reads and the clock parameter are `package`).
- **Gate:** §2; the goldens pass unchanged. A test pins that the core exists and is idle after a join, a sync and a leave (`pendingWork([.followUps, .requests, .timers]) == 0`; `TurnWork`'s options, `Values.swift:125–129`).

## 4. B2: sync and lag move to the machine

### 4.1 What the machine owns

From the inventory at 3c728337 (P5; each line checked against TA). "Machine" is stored in `AdapterMachine`; "actor" stays on `TransportAdapter` in B2; "view" is read by actor code and passed in the query's `MembershipView`.

| State | TA | Owner | Notes |
|---|---|---|---|
| `syncSkips` | :205 | machine | |
| `lastSyncSeq` | :378 | machine | |
| `syncLag` | :389 | machine | `SyncLagSession` stores `TurnInstant` since B0's plan (rev 13 §2.2); lag reads `Turn.now` |
| lag counters (`syncLagResyncs` … `syncLagDroppedEvents`, `syncLagTimerSyncRequests`) | :393–410 | machine | |
| `syncLagTimerEpoch`, `syncLagTimerSyncRequestedEpoch` | :406, :408 | machine | the `.lagTimer` key's generation and one field (§4.5) |
| `syncLagPolicy` | :387 | machine | set after init by `LandManager` (`LandManager.swift:654–656` → `setSyncLagPolicy`, TA:835–836): a setter query `.setLagPolicy` (N3). `SyncLagPolicy` (SyncLag.swift:7) isn't `@PlainData` today; B2 annotates it in place, and gives `decisionsOff` (SyncLag.swift:27) its type, `package private(set) var decisionsOff: Bool = false`: the macro checks only a stored property with a type annotation (P11, run). Its stored fields are `Duration`s, `Int`s and a `Bool`, each `PlainData` (`Duration`: PlainData.swift:94). Adding a conformance to a public type is additive, and the annotation changes nothing a caller sees (P11, MF-D) |
| `syncLagTimerInterval` | :411 | machine | a test setter (`setSyncLagTimerIntervalForTesting`, TA:3435): a setter query. Today the timer reads it **once per start** (`let interval = syncLagTimerInterval`, TA:3527) and its loop reuses that value, so a change applies to the next start. B2 keeps that: the start stores the interval with its generation (`lagTimerIntervalAtStart`), and each re-arm reads that, not the setting (MF-D) |
| `syncEngine` (value part) | :413 | machine | the layout table travels in `CommitTools` (rev 13 §2.1–2.2); the commit calls only the `staged:` overloads (e.g. TA:4580–4585), so planning writes no engine storage (P5) |
| `syncPhaseCommits` | :685 | machine | the commit epoch; the standalone initial sync's behind-commit check moves into `.initialSyncCommit`'s answer |
| `syncFailedPlans` | :820 | machine | counted where a plan throws (TA:3955) |
| `syncStreamDetail` | :860 | machine | has a setter (`setSyncStreamDetail`, TA:231–233): a setter query. `SyncStreamRecordingDetail` (ReevaluationSyncStream.swift:339) is an `OptionSet` over one `Int`; B2 annotates it `@PlainData` (P11, MF-D) |
| `keyScopeResetPending`, `broadcastKeysMayBeDefined` | :765, :771 | machine | not in rev 13's list |
| `carriedDirtyFields` | :776 | machine | |
| the sync-stream sets | :784–797 | machine | |
| `lastSyncFailureLog` | :823 | machine | an instant; reads `Turn.now` |
| `pendingEventManager` | :872 | machine | the settle's publish and release read it with `core.read` (§4.4) |
| `initialSyncsDroppedBehindCommit` | :674 | machine | counted in `.initialSyncCommit`'s answer, with the check above |
| `initialSyncsDroppedStale`, `initialSyncsDroppedLandFailed` | :670, :678 | actor | counted by the actor's re-checks before the query (TA:5453–5470) |
| `inTurnJoinFlips`, `eventsHeldForJoiningSessions` | :661, :687 | actor | counted per flip by `.flipped`'s `flush` (they count actor-owned joins) |
| `framesDroppedLandFailed` | :681 | actor | counted by the outbound enqueue (`TransportAdapter+Outbound.swift:39`), which stays the actor's |
| `heldEventOverflows` | :690 | **removed** | the answer decides each emit's overflow in `PhaseScratch` and emits `.joinFailed(session, .eventOverflow, dropped:)` before the next emit; that output's `flush` is the one actor counterpart (§4.2.3, MF-F). `failHeldEventOverflows` (TA:4299) goes |
| `sessionTickets` | :499 | actor | membership (B3); the stamps the commit reads go in the view |
| `joinFlipBudgetForTesting` | :700 | actor | read by `readyInTurnJoins`, which builds the view's joiners |
| `capturesJoinCommits` | :3562 | actor | the test capture in `.flipped`'s `flush` |
| `tracksSyncLag` | :375 | `Behavior` | a `let` set in `init` |

**Query-local, not stored:** `planSyncSeq`, `planResyncPlayers`, `syncOutputRead` and `inTurnSyncStreamDrafts` (TA:382–383, :780, :4009) live only while one plan runs (`runSyncPhase`'s `defer`, TA:3946–3947; the drafts are taken at the phase's end, TA:3039). They become locals of the commit answer.

**Removed:** `backgroundSyncTasks` and `nextBackgroundSyncTaskID` (TA:208–209), `syncLagTimer` (:405), `syncLagTimerSyncsInFlight` and its test waiters (:3710–3713). The core's requests and timers replace them (§4.5), and the test waits move to §4.6.

**Stays on the actor in B2** (membership is B3's; the freeze's control is B5's): `joiningSessions`, `joinWaiters`, `inboundAfterFlip`, held events, `endedSessions`, `inboundClosedSessions`, `initialSyncingPlayers`, `connectionGenerations`, `debugFreezeState`, and the rows marked "actor" above. The commit reads them through a `MembershipView` (rev 13 §3.2) and changes them only through outputs (§4.3).

**The view** (built by actor code right before each query): the joiners, each with its `JoinAttemptEnd` (§4.2.2); the membership stamps (`currentMembershipStamp`) the event queueing and the plan read; `recordsSyncStream` (today `keeper.assumeIsolated { $0.recordsSyncStream }`, TA:4013); `endedSessions` and the writer's `isFinished` for the lag pass; whether the land holds events for joining sessions (`holdsEvents`).

**Tools** (rev 13 §2.1, unchanged): `CommitTools` (the encoders, `perPlayerTables`, the broadcast tables, the layout table, the writer, the output gate) travels in the query's value and is never stored. **`Behavior`** holds only what is fixed at `init`: `tracksSyncLag`, the keeper's `hasPeriodicSync` (a `nonisolated` fixed read, LK:1844), and `syncFailedPlanFollowUpDelay` (a constant, TA:802).

### 4.2 The in-turn commit: a query from inside the keeper's step

The keeper's sync-only turn and its tick turn call `runSyncPhaseInTurn` synchronously inside the keeper core's step, through `callOut` (KD:160–162, LK:8036), on the shared executor (`TransportAdapter.unownedExecutor` is the keeper's, TA:127–131; `assumeIsolated`, LKT:104). In B2 `runSyncPhaseInTurnIsolated` builds the `MembershipView` and calls `nestedQuery(.syncPhase(read, events, view, tools))`, which calls the actor's `query`; the answer runs rev 13's decision 5 (the event prepass with `PhaseScratch`, then the commit's steps 0–7) and returns the `InTurnSyncOutput` the keeper reads today, `keepsEvents` included.

**What that means for the two cores** (decision N1):
- **No trap.** Each core's step guards count its own borrows (TC:536, :639–640, :703–705), so a query on the adapter's core from inside the keeper core's step isn't refused by either (P2 by reading; P3 ran it).
- **The precondition: the adapter core is idle.** `TurnActor.query` runs the answer's segment before it returns only when the core isn't inside a segment (TAc:105–121): "Called from inside a batch …, it leaves when that batch drains, after the return." A write borrow traps instead. So the keeper sees the phase's flips, held events and closes in the same turn only if no adapter segment is running when the keeper's `callOut` queries. That is true when nothing runs the keeper synchronously from an adapter segment, which §4.2.1's table makes a rule.
- **The guard.** The three nested queries go through one helper, `nestedQuery(_:)`: the sync phase here, the settle (§4.4), and the supersede inside the keeper's in-step join (§4.3). It checks `core.isInSegment || core.isStepping` (B1's reads) before it queries. P10 measured both states on a keeper step: from inside the adapter's `flush`, `adapterInSegment=true`; from inside an adapter answer, `adapterStepping=true` (a query there traps, TC:703).
- **Its failure route is the keeper's reentry sentinel** (MF-A). A violation is counted on the adapter (`nestedQueryRefusals`) and calls one `nonisolated` keeper method, `LandKeeper.refuseNestedQuery(through:)`, through `forwardSync`. Like `refusesDuringStep` (KO:44–49) and `noteReentry` (LK:4613–4617), it:
  - notes the refusal (`sentinel.noteRefusal`), which raises `reentryViolations`;
  - notes the failure in the set-once mailbox;
  - closes the output gate.

  Every nested site runs inside the keeper's `callOut` (KD:160–162 and LK:8036 for the phase, LK:9512 for the settle, M:1867 for the in-step join). `callOut` compares `reentryViolations` after the call and returns `.refused`, so the keeper ends the land **in the same turn**, before it reads the call's answer (LK:7720–7725). A `LandFailure` sent through `submitLandFailure` would not: it is a `sendNoted` (KO:604–606) and queues behind the running step.
- **The refused query doesn't run.** The site returns a neutral value that `callOut` discards:
  - the phase returns `InTurnSyncOutput` with `.landFailed(reported)`;
  - the settle returns `.failed(reported)` (`InTurnSettleCommit`, LandKeeperTransport.swift:314–326);
  - the in-step join returns `InStepJoinAdmission(.notAdmitted)`, with no drafts.

  So the land's last turn commits nothing, flips nothing and enqueues nothing.
- **Its test.** A B2 test runs the keeper's sync turn synchronously from an adapter `flush` (a test seam) and checks five things: one counted refusal (`nestedQueryRefusals == 1`); `keeperCallsFromAdapterStep == 0`, since the refusal is exempt from that witness (§4.2.1); the land ended in that turn; **zero** commits, flips and enqueued frames; and `reentryViolations` up by one. The mutant that drops the guard fails it: the query then answers with its outputs still queued (TAc:105–121), and the flip shows up in the batch's drain after the return. P3 covered the idle branch, and P10 the core states at each route.
- **Effects and timers the answer files** start from inside the keeper's step. They act only after the keeper's step yields the executor (a `perform` runs in its own task; a timer's sleeper wakes later), and the answer installs no hold that suspends anything. P3 (c) and (d): a request and a timer filed by a nested answer run, and their inputs come back to the inner core after the outer step. P3's timer ran on the test clock; B2's lag-timer test is the first to arm a real sleeper this way.

Rejected: answering a value and applying the outputs after the keeper's turn. Rev 13 §3.2 ("Bridges") says why: the keeper reads the phase's effects (flips, `keepsEvents`, `hasJoinsAwaitingSync`) in the same turn.

#### 4.2.1 Cross-core calls on B2's paths: the seam (decision N6)

This section is the one statement of the cross-core seam between the adapter's core and the keeper's. #954's D18 row, #1084 (#953) and #1086 (#1076) cite it.

**The four routes, measured.** P10 ran a keeper and an adapter stand-in, two `TurnActor`s on one executor, and read both cores' states at each place B2's code can make a keeper call:

| Route | `adapterStepping` | `adapterInSegment` | `keeperStepping` | What that means |
|---|---|---|---|---|
| from an answer of a nested query | true | false | true | `query` on an idle core steps the answer before any segment (TAc:116–121), so `isInSegment` can't see it |
| actor code right after a nested query returns | false | false | **true** | still on the keeper's `callOut` stack: the keeper's step is running |
| from the adapter's `flush` | false | true | true | when the keeper was run from that flush |
| actor code outside any step (an adapter entry, a `Task`) | false | false | false | nothing steps |

Two consequences, each a rule:
- **"After the query returns" is outside the keeper's step only on outside routes.** On the three nested sites (the phase, the settle, the supersede), the code after the query still runs inside the keeper's step. There, `submitSyncStream` is refused (`refusesDuringStep`, KO:612–617), and `submitLandFailure` silently queues behind the step (KO:604–606).
- **No keeper call from an answer or a `flush`, on any route.**

**The rule, per route:**
- **Nested phase and nested settle:** keeper work goes back in the return value. Drafts go in `InTurnSyncOutput`'s drafts, and failures in `.landFailed` / `.failed`. The keeper records them in its turn, as today.
- **Nested supersede (the in-step join):** clears go to the in-step join's sink (`SyncStreamClearSink`, TA:4183–4188), returned as `InStepJoinAdmission.syncStreamDrafts`, as today. Nothing is submitted.
- **Outside routes only:** actor code submits right after the query returns, in the same segment.

| Call | Today | Route in B2 | Where it may run in B2 | Visible to the keeper | Witness |
|---|---|---|---|---|---|
| `recordsSyncStream` read (`keeper.assumeIsolated`, TA:4013) | in the commit | any | actor code, into the view, before the query | now (fixed during the land's life) | lint count (§2) |
| `submitSyncStream`, a standalone initial sync's `.legacyCycle` drafts (TA:4041) | in the commit's `defer`: steps an idle keeper at once | outside (`_syncStateForNewPlayer`, an adapter entry) | `.initialSyncCommit`'s answer returns the drafts; the actor submits them right after the query returns, in the same segment | at that submit, before any other adapter segment: commit order stays stream order | a standalone firstSync followed by an in-turn phase: the recorded stream lists the firstSync's entries first |
| `submitSyncStream`, a disconnect's clear (TA:4179) | in the clear: steps an idle keeper | outside (the disconnect, after `keeper.leave`) | `.playerCleared(outsideTurn: true)`'s answer returns the draft; the actor submits it after the query returns | at that submit | the disconnect-clear stream test |
| a supersede's clear | to the sink (TA:4183) | nested (the in-step join) | the supersede's query returns the draft; actor code appends it to the sink (§4.3) | in the keeper's step, with the admission | the supersede stream test, P10's `clearsToSink=true` |
| `notePendingFailure` and `submitNotedFailure`, through `failOutsideTurn` (TA:5879–5890) | after an out-of-phase event loses its frame (TA:2934) and after a firstSync fails (TA:5508) | outside | the answers of `.mergedEvent` and `.initialSyncCommit` return the failure; the actor runs `closeAndNoteOutsideTurn` right after the query, then awaits the submit, as today | the note at once (the keeper's next step ends the land first); the wake at the submit | `ClosedGatePendingFailureTests`' event and firstSync cases unchanged; the gate-close census (§2) |
| an in-turn phase's or settle's failure | `.landFailed` (TA:3058–3066, :3113–3121) / `.failed` | nested | returned in the output, unchanged | in the same keeper turn | the in-turn failure tests unchanged |
| `refuseNestedQuery` (§4.2's guard) | none | nested, on a violation | in `nestedQuery`, before the refused query | `callOut` ends the land in that turn | §4.2's guard test |
| `currentStateLocated` (TA:5444) | the initial sync's read, before its query | outside | unchanged: actor code before the query | now | the initial sync tests |
| `syncTurnNow` / `syncNow` (TA:3322, :3375) | `syncNow`'s request of a sync-only turn | outside (the caller's task) | unchanged | as a keeper entry | the `syncNow` tests |
| `syncTurnTicket`, `syncTurnNow` (the repair, the lag sync, TA:3391–3395, :3701–3706) | in background `Task`s | a worker's act | each in its own `perform`, which hops to the actor for the fenced act (§4.5, N8) | as a keeper entry, after the adapter's step | §4.5's fence tests |
| `hasPeriodicSync` | `keeper.hasPeriodicSync` reads | any | `Behavior` | fixed | none needed |
| the lag close (TA:3916–3924), the inbound drains, the join waiters' resume | from the commit or its `flush`: a `Task`, a continuation | any | `flush` (each starts a task or resumes a continuation; none calls the keeper synchronously) | after the step, in their own tasks | the submission witness |

**The submission witness** (MF-C). The witness sits at the keeper's entries the adapter calls: `submitSyncStream`, `submitLandFailure`, `syncTurnTicket` and `syncTurnNow`. `refuseNestedQuery` is exempt: it is the guard's own route, made only during an adapter step and only on a violation, and it is counted by the guard (`nestedQueryRefusals`), so the guard test expects the witness at zero and the refusal count at one. In debug builds, each entry reads the attached adapter's core state through a test hook and counts a call that arrives while that core `isStepping` or `isInSegment` (`keeperCallsFromAdapterStep`). B2's suites assert it stays zero across tests that exercise every row. It is at the submission, not at the keeper's step entry, because a queued send (`sendNoted`) steps later, outside the adapter's step, and an entry-side count would miss it. Mutants:
- a submit moved into `flush`: the witness counts one;
- **a failure sent from an answer** (`submitLandFailure` inside `.mergedEvent`'s answer): the witness counts one, and the failure arrives after the step.

With the sentinel, this covers both directions: an adapter call into a keeper body (the sentinel) and a keeper call from inside an adapter step (this witness).

#### 4.2.2 The flip is marked before publication (decision N5)

Today the commit marks each flipped attempt (`joining.inTurn?.attemptEnd?.markFlipped()`, TA:4447–4449) before it enqueues the frames (TA:4482): "once the client holds it, the router must already answer a second join as joined (#867)". In B2 the commit, and its enqueue, run in the answer, and the joins stay the actor's. So the view carries each flipping joiner's `JoinAttemptEnd` (a lock-backed `@unchecked Sendable` class, `JoinTimeout.swift:131`, :143), and the answer calls `markFlipped()` on it before it enqueues, in today's order. The rest of the flip (the join waiter's resume, `inTurnJoinFlips`, the held-events count, the test capture) stays `.flipped`'s `flush`, which runs before the query returns. Nothing outside the adapter observes those before the writer's consumer does.

**A named exception to the turn rules** (S1). `markFlipped()` from inside an answer is a write the router sees: `JoinAttemptEnd` is a lock-backed class, and `LandRouter.swift:880` reads `isFlipped`. Neither the machine-file lint nor `@PlainData` sees a call made through an object in a query's payload. So B2 records it in `docs/turns/README.md` and its `.zh-TW.md` (the bilingual rule), next to the other exceptions, with:
- the call: one per flipping joiner, in the answer, before that joiner's frames are enqueued;
- why it is there: the router must answer a second join as joined once the client can hold the response (#867);
- its witness: `joinResponsesBeforeFlip` below.

Witnesses: #867's test, `joinAfterResponseBeforeRouterFlip` (`HandshakeFrameLimitTests.swift:703`), unchanged; and a counter at the enqueue, `joinResponsesBeforeFlip`, which counts JoinResponse frames enqueued for an attempt not yet marked flipped. B2's join tests assert it stays zero; a mutant that marks in `flush` makes it non-zero deterministically (the timing test alone could pass by luck).

Rejected: an ordered publication product, an output `.publish(attempt, frames)` whose `flush` marks and enqueues in one shell operation. It keeps the order and removes the exception, but it moves the enqueue, and the output gate's check before it, out of the answer, where rev 13's decision 5 places the commit's gate check and enqueue together. (Rev 14.1 gave the gate-close census as the reason. That was wrong: the census counts `outputGate.close(` only, not the enqueue.) If the maintainer prefers no exception, this is the alternative, and only the enqueue's position changes.

#### 4.2.3 Held events and the freeze in the answer (decision N9, MF-F)

**One route for a held event's overflow.** Today an event held for a joining session that goes over the bound is recorded in `heldEventOverflows` (`holdOrDropEvent`, TA:4276–4287). Its join fails once that emit returns, before join selection (`failHeldEventOverflows`, TA:4299, from `enqueueEventSynchronously`'s `defer`, TA:2948–2952: "fails its join once the emit is done, never inside the target resolution (#69)"). Rev 14.1 had two routes, and B2 keeps one: **the per-emit transition is authoritative.**
- The answer's prepass tracks each joiner's held count and bytes in `PhaseScratch`, seeded from the view.
- At each emit it decides hold, drop or overflow, and on an overflow emits `.joinFailed(session, .eventOverflow, dropped:)` before it handles the next emit, so join selection sees the failure.
- That output's `flush` is the one actor counterpart: it holds or discards the frames and fails the join, as `failInTurnJoin` does.
- `heldEventOverflows` and `failHeldEventOverflows` go (§4.1).

**The freeze before the backlog.** Main checks the freeze first, then the writer's backlog (TA:3077–3080: "a frozen phase always leaves its sync to the resume, also while the writer still holds the settle's frames"). Rev 13's decision 5 put the freeze's deferral after the backlog check. B2 **overrides rev 13** and keeps main's order: a frozen phase returns `.skipped` with `.syncDeferredByFreeze`, and counts no backlog skip.

Pinned:
- a multi-emit overflow: two joiners, three emits, where the second emit overflows joiner A. A's `.joinFailed` is flushed before the third emit, and join selection leaves A out;
- a frozen phase with a busy writer: `.skipped`, the deferral output, and `syncSkips.outboundBacklog` unchanged.

### 4.3 Bridges

Rev 13 §3.2's two bridge lists hold, minus the legacy cycle:
- **Outputs, machine to actor:** `.flipped(session, attempt)`, `.drainsStarted(sessions)`, `.initialSyncCommitted(session)`, `.initialSyncFollowUp`, `.eventHeld`, `.joiningEventsDropped`, `.joinFailed(session, .eventOverflow, dropped:)`, `.ceilingDropped`, `.syncDeferredByFreeze`, `.lagClose(session, generation, code, closeGrace)`, plus `.lagViewNeeded` (§4.5). Emission and flush order as rev 13's decision 5. No output's `flush` calls the keeper (§4.2.1).
- **Queries, actor to machine,** each at today's call site in the same segment: `.sessionEnded(session)` (disconnect, TA:1356, before any await), `.ticketRenewed(session)` (rebind, TA:1691), `.playerCleared(player, outsideTurn:)` (disconnect after `keeper.leave`, TA:1401–1403), `.supersede(…)` (nested, below), `.teardown` (TA:1730), `.ack(session, seq)` (`onSyncAck`, TA:3508), `.mergedEvent(…)` (`sendEvent` out of phase, TA:2926), `.immediateEvent(sessions)` (rev 13's out-of-phase immediate send), and the setters `.setLagPolicy`, `.setLagTimerInterval`, `.setSyncStreamDetail` (§4.1). An answer that carries keeper work back (drafts, a failure) hands it to the actor code that made the query (§4.2.1).

**The supersede** (MF-B) runs inside the keeper's in-step join: `admitJoiningSessionInStep` (LKT:43) → `admitJoining` → `supersedeSessions` (TA:1837, :2037). P10 ran it through `performJoin` and read `keeperStepping=true` at its start, with `clearsToSink=true`, `superseded=[s1]` and `reentryViolations=0`. Its writes at 3c728337 (TA:2037–2070), by owner in B2:

| Write | TA | Owner in B2 |
|---|---|---|
| the queued targeted events counted with the held ones (`failInTurnJoin` → `discardHeldEvents(includingQueued: true)` reads `pendingEventManager`) | :2046, :1939, discardHeldEvents | **machine** (the count) + actor (the held events) |
| `failInTurnJoin`: held events, deferred inbound, `joiningSessions`, the waiter | :2046 | actor |
| `inboundAfterFlip` drain, `inboundDroppedForJoiningSessions` | :2047–2049 | actor |
| membership invalidate and unregister, `sessionTickets.end` | :2050–2052 | actor (B3) |
| `syncLag.removeValue` | :2053 | **machine** |
| `connectionGenerations`, `endedSessions`, `memberJoinAttempts`, `supersededSessionCount` | :2054–2057 | actor |
| the close behind queued frames | :2064 | actor (the writer) |
| `syncEngine.clearCacheForDisconnectedPlayer` | :2066 | **machine** |
| `perPlayerTables?.clear` | :2067 | tools (passed in the query) |
| `recordSyncStreamClear`: the stream sets, the clear draft into the sink | :2068, :4170–4180 | **machine** (sets, draft) + actor (the sink) |
| `initialSyncingPlayers` | :2069 | actor |

**The whole machine part is one nested query**, `nestedQuery(.supersede(player, superseded, recordsSyncStream, tools))`, made once, after the guard at TA:2039 and before the loop. Its answer does these, in today's relative order:
- counts each superseded session's queued targeted events, while their membership is still there, as today's per-session count does before that session's invalidation;
- removes each one's `syncLag`;
- clears the engine's cache and the per-player tables;
- updates the stream sets;
- returns the counts and the clear draft.

The actor's loop then runs as today, with the counts in hand, and appends the draft to the sink. Moving the machine's writes before the loop changes no observable order:
- the machine's state and the actor's are disjoint (§4.1);
- no actor write in the loop reads `syncLag`, the engine's cache, the tables or the stream sets;
- nothing between them leaves the segment.

Rejected: one nested query per machine write, at its current line. Four nested queries in one step for one supersede, each with the guard, for no ordering benefit.

P10's fixture populated only `perPlayerTables`, so it showed where the supersede runs, not each write. The table above is from reading TA:2037–2070. B2's supersede test populates every row (a held event, a queued targeted event, a deferred inbound frame, a lag session, a generation, an ended-session mark, a join attempt, an initial-sync mark) and checks each one's value after the supersede.

The disconnect's clear (`.playerCleared(outsideTurn: true)`) is a query from actor code outside any step. The other queries in the list above are also made from actor code outside any adapter step.

### 4.4 The settle, the initial sync and `syncNow`

- **The settle** (decision N2): `runSettlePhaseInTurnIsolated` (TA:6591) calls `nestedQuery(.settleCommit(read, settle, view, tools))`, the same nested shape and guard as §4.2. The empty-land copy and the generation fence (`InTurnSettle.generation`) move into the answer in today's order. `debugFreezeKeepsEventsUnsent` (TA:6643–6645) isn't read in the settle's phase today: it is read at the publish (TA:6555) and at the release (TA:6665), after suspensions, so whichever runs sees the events still queued. B2 keeps both reads where they are, fresh, each as `core.read { $0.pendingEventManager.hasAnyEvents } && !hasPeriodicSync`; no value captured by the settle stands in for them. The freeze's control (count, generation, `deferredSyncNow`, the resumes) stays on the actor until B5; `.syncDeferredByFreeze` is its only bridge from the commit. Rev 13's decision 2 is superseded.
- **The standalone initial sync** (`_syncStateForNewPlayer`, TA:5425) keeps rev 13's `.initialSyncCommit` query, called from actor code outside any step after its awaits and the actor's re-checks (the ticket and membership, TA:5448–5459; the closed gate, TA:5462–5470). The behind-commit check (TA:5480–5490) moves into the answer, which reads `syncPhaseCommits` there. The answer returns the drafts and any failure to the actor (§4.2.1). Its behind-commit follow-up is §4.5's repair.
- **`syncNow`** (TA+Sync.swift:6 → TA:3320) and `syncNowReportingOutcome` stay as they are: they request a keeper sync-only turn and await it (`keeper.syncTurnNow`), and that turn's phase is §4.2's query. No machine input. (`syncBroadcastOnly` has no public entry left; its witness goes with K2-3's step 5, P6.)

### 4.5 Follow-ups and the lag timer: one external act per request, fenced at the act (decisions N7, N8)

Today both are adapter `Task`s (P5): `startBackgroundSync` (TA:3326) for the repair and the lag sync, and a looping `Task` with `safeTaskSleep` for the lag timer (TA:3527–3537). On the core, every act on the keeper after an await is its own request, filed by a step that re-validated what the act depends on, and its completion comes back as an input (Elm's `Cmd`/`Msg`, gen_server). A worker never does two acts with an await between them.

**The fence is at the act, not at the filing** (N8, MF-E). Ending a key abandons its requests, but a core worker's cancellation is cooperative (TAc:1103–1110): the worker still runs to its act. P10 ran that:
- **Unfenced.** A request filed under generation 1, then the key restarted (generation 2) while its worker was held before its act: the worker still called the keeper (`keeper=[1]`), with `Task.isCancelled` true at the act.
- **Fenced.** Same sequence; the act was refused (`keeper=[]`, `staleActsRefused=1`).
- **Fenced, current generation.** The act went through, and its completion stepped.

So a filing step's check doesn't stop a stale act. Today's lag sync fences in one actor segment, with no hop between the second epoch check and the call (TA:3704–3706). B2 keeps that shape. Every request's `perform` makes its keeper call through one actor method, `act(_:ifCurrent:)`. It runs on the actor, on the shared executor. It reads the key's generation (`core.read`) and, in the same segment with no `await` between them, either calls the keeper or counts a refused stale act (`staleActsRefused`). The request carries the generation it was filed under. This applies to all six acts: the repair's ticket, hold and sync; the lag's ticket, hold and sync. A hold isn't a keeper call, but its key check costs nothing and keeps one shape. This is #954's D20.

**Retirement at the worker's real end** (MF-E). `handleAbandoned` steps when a request closes, while its worker may still be held or have a keeper call in flight. P10: `workerEndsAtAbandon=0`, and the worker's end arrived afterwards as a late result. So `lagSyncsInFlight[generation]` is lowered in two places, each running once per request:
- the request's completion step;
- for an abandoned request, its late completion, `handleLateResult`.

Never in `handleAbandoned`. That keeps today's meaning: the count drops when the callback returns (TA:3693–3696's `defer`), which `TransportAdapterSyncLagTests.swift:484` waits for.

**The repair** (`startDelayedFollowUpSync`, TA:3387–3396: ticket, sleep 100 ms, hold `.failedPlanFollowUp`, then `syncTurnNow(.behindCommitRepair, ticket:)` if the ticket isn't nil):
1. The answer's `.initialSyncFollowUp` starts key `.followUp(n)` and files `.repairTicket` under it (`turn.request(_:for:)`). `perform`: `act(.ticket, ifCurrent:)`.
2. Its completion's step arms `turn.timer(at: turn.now + syncFailedPlanFollowUpDelay, for: .followUp(n), .repairDelayed(ticket))`, **with a nil ticket too**: today a nil ticket still sleeps and holds, then returns (TA:3392–3394), so B2 keeps that, and no hold test changes. The ticket is taken before the delay, as today (TA:3389–3391, N4).
3. The timer's step files `.repairHold(ticket)`. `perform`: the hold `.failedPlanFollowUp` only.
4. Its completion's step ends the key on a nil ticket. Otherwise it files `.repairSync(ticket)`; `perform`: `act(.sync(ticket), ifCurrent:)`. That request's completion ends the key.

**The lag timer** (TA:3518–3537, 3644–3684). The `.lagTimer` key's generation is today's `syncLagTimerEpoch`:
- **Start** (`startSyncLagTimerIfNeeded`): a commit that starts tracking with no timer armed, and the policy's decisions on, starts `.lagTimer` (a new generation, as today's `epoch += 1`). It stores `lagTimerIntervalAtStart`, the interval read now, as TA:3527 does, and arms `turn.timer(at: turn.now + lagTimerIntervalAtStart, for: .lagTimer, .lagWake)`.
- **A wake** emits `.lagViewNeeded`. The actor's `flush` builds the view (`endedSessions`, the writer's `isFinished`) and calls `query(.lagTick(view))`. A query from `flush` between steps is allowed (TAc:105–115) and answers in place. The answer decides closes (`.lagClose`, carrying the policy's `closeGrace`, which the close's `Task` reads today at TA:3917) and whether to sync. Then it re-arms with `lagTimerIntervalAtStart`, unless `syncLag` is empty or the writer finished. The query from `flush` is one per wake, and its answer emits no `.lagViewNeeded`, so it can't loop (#1086's E2).
- **The natural stop** (TA:3655–3658: `syncLag` empty or the writer finished) arms no timer and leaves the key live, as today it clears `syncLagTimer` and leaves the epoch. A lag sync in flight stays current. The next start begins a new generation and snapshots the interval again.
- **The explicit stop** (`stopSyncLagTimer`, TA:3644–3648, called at teardown, LKT:143) ends the key, as today's epoch bump does. Every request in flight under it is abandoned; its worker's act is refused by the fence, and its late completion retires it.

**The lag sync** (`runSyncLagTimerSync`, TA:3692–3707: epoch check, ticket, hold, epoch check, then `syncTurnNow` if the ticket isn't nil):
1. `.lagTick`'s answer files `.lagTicket` under `.lagTimer` (`perform`: `act(.ticket, ifCurrent: generation)`) when three things hold: it wants a sync, the land has no periodic sync, and `lagSyncRequestedGeneration != generation`. It sets that field and raises `lagSyncsInFlight[generation]`. Today's first fence, "a stale callback takes no ticket, so it can't bind a requester on a keeper never attached", is the act's fence. P10's unfenced case is exactly that binding.
2. Its completion's step (the key still at that generation, else the completion is dropped and retired as late) files `.lagHold(ticket)` **with a nil ticket too**: today a nil ticket still holds (TA:3702–3705). `perform`: the hold `.syncLagTimerSync`, through `act(.hold, ifCurrent:)`.
3. Its completion's step is today's second fence ("the timer restarted meanwhile"), in the step and again at the act. A nil ticket ends here. Otherwise it files `.lagSync(ticket)`; `perform`: `act(.sync(ticket), ifCurrent:)`.
4. Each completion, or late completion, that ends the chain clears `lagSyncRequestedGeneration` if it still names this generation, and lowers `lagSyncsInFlight[generation]`.

"One in flight per generation, another after it retires" is today's rule: `syncLagTimerSyncRequestedEpoch` is set at the request and cleared when the callback ends (TA:3693–3696), and a pass of a newer epoch requests even while an older one runs. B2 keeps it, with the field above and the retirement rule.

| Today | B2 | D7 scheduling | Exits (D1) |
|---|---|---|---|
| Behind-commit repair | three requests and a timer on `.followUp(n)` | `turn.timer(at: now + 100 ms, …)`, today's delay | nil ticket: delay and hold, then the key ends, no turn; land end: `.land`'s `endAll` abandons it, and the fence refuses its act; a stale ticket is the keeper's to refuse |
| Lag timer | a timer on `.lagTimer`, re-armed per wake with the start's interval | `turn.timer(at: now + interval, …)` | natural stop: no re-arm, key stays; explicit stop: key ends; land end: `endAll` |
| Lag sync | three requests under `.lagTimer`, one act each, each fenced | `turn.request(_:for:)`, filed in the step | a new generation or the explicit stop: abandoned, act refused, retired at the late completion; nil ticket: hold, then no turn |

Tests for the fence, for both acts that call the keeper (ticket and sync), on the test clock with a hold before the act:
- a restart between filing and acting: the act is refused, `staleActsRefused` +1, and the keeper saw no call;
- a teardown (the explicit stop) between filing and acting: the same;
- the current generation: the act goes through.

The retirement test: a restart while a lag sync's worker is held; `lagSyncsInFlight[old]` stays 1 until the worker's late completion, then 0. Today's `waitForSyncLagTimerSyncsForTesting(epoch:)` case (`TransportAdapterSyncLagTests.swift:484`) passes unchanged. The mutant that retires in `handleAbandoned` fails it.

### 4.6 Holds and test waits

Rev 13 §3.2's hold list, minus the legacy driver's: `failedPlanFollowUp` and `syncLagTimerSync` become their own requests' `perform`s (§4.5); `syncLagClose` and `syncLagClosed` stay on the close `Task` (TA:3920–3924); `initialSync` and `initialSyncAfterRead` stay on the actor's path. A timer test steps the test clock (the adapter's `init` clock, §3) and waits for the timer step's apply milestone.

**The quiescence wait.** `waitForQuiescence([.followUps, .requests, .timers])` would count the lag timer, which re-arms while any session is tracked, so on a tracked land it never returns. Today's wait (`waitForSyncQuiescenceForTesting`, `TransportAdapter+Outbound.swift:215–232`, and `waitForBackgroundSyncsForTesting`, TA:3342) waits for `backgroundSyncTasks`, never for the timer. B2's wait is a barrier wait on the adapter's core (#953's pattern), `.backgroundIdle`, released by the first step that leaves no `.followUp` key live and no lag sync in flight (`lagSyncsInFlight` empty, retired as §4.5 says). The per-generation milestone (`waitForSyncLagTimerSyncsForTesting(epoch:)`, TA:3730) becomes the key `.lagSyncRetired(generation)`, released when that generation's count reaches zero. Both are test waits in the machine's barrier, `.cancelsCall`.

**The bound must cancel** (MF-E). Today's helper `completes(by:)` (`TransportAdapter+Outbound.swift:237–250`) resumes `false` at its deadline but leaves the operation's `Task` running. A `.cancelsCall` barrier wait inside it is never withdrawn, and stays parked, counted by `waiterCount`. B2's helper keeps the operation's `Task` and cancels it at the deadline, so the core withdraws the waiter. A test pins it: a wait that times out leaves `waiterCount(on: .backgroundIdle) == 0` after the helper returns. The keeper's requested-turn wait follows, as today (TA:3348–3349).

## 5. Decisions

**N1: the commit query runs nested in the keeper's step, with its precondition guarded.** §4.2. P3 verified the idle branch (no trap, the flush before the return, the request and timer), and P10 the core states at each route. The precondition, that the adapter core is neither in a segment nor stepping at the query, is checked by `nestedQuery`'s guard at all three nested sites. A violation goes through the keeper's reentry sentinel, so `callOut` ends the land in that turn and the refused query doesn't run. It is tested on its violating branch. *Recommended.* The alternative (a deferred apply) loses the in-turn reads.

**N2: the settle's commit is a nested query too.** §4.4. *Recommended.* Keeping it actor code until B5 would leave the commit's state written from two places in B2.

**N3 (revised): configuration that changes after `init` is machine state with setter queries; only what is fixed goes in `Behavior`.** §4.1. Rev 14's "fixed configuration in `Behavior`" was wrong: `TurnCore.behavior` is a `let`, and `LandManager` sets the lag policy after the adapter's `init` (`LandManager.swift:654–656`). *Recommended:* setter queries, so `LandManager`'s order doesn't change. The alternative, passing the policy to `init` and reordering `LandManager`, moves a call site outside B2's files. Tools stay in the query value: `perPlayerTables` and the broadcast tables are non-`Sendable` classes.

**N4: the repair keeps "ticket before delay".** §4.5. *Recommended:* the ticket's request completes before the timer is armed, so a repair armed under an older binding still retires without a turn, as the comment at TA:3389 requires.

**N5: the flip is marked in the answer, before the enqueue, as a named exception to the turn rules.** §4.2.2. *Recommended:* today's order with the attempt's own object, recorded in `docs/turns/README.md` with its witness; the rest of the flip stays a `flush` output. The alternative, an ordered publication output, is stated there.

**N6: no keeper call from an answer or a `flush`; per route, where keeper work goes.** §4.2.1. *Recommended:* on the nested routes, keeper work goes back in the return value the keeper reads in its turn (the output, the sink); on outside routes, actor code submits right after the query returns. P10 showed why the route matters: code after a nested query still runs inside the keeper's step. A witness at the keeper's entries counts a call that arrives while the adapter core steps.

**N7: one external act per request.** §4.5. *Recommended:* ticket, hold and turn are separate requests, each filed by a step that re-validated the key's generation.

**N8: each act re-checks its key's generation at the act; in-flight counts retire at the worker's end.** §4.5. *Recommended:* the `perform` makes its keeper call through an actor method that reads the generation and calls in one segment, as today's TA:3704–3706. P10: without it a stale act reached the keeper; with it, refused. The count drops at the completion or the late completion, never in `handleAbandoned`.

**N9: one route for a held event's overflow; the freeze before the backlog.** §4.2.3. *Recommended:* the answer's per-emit transition emits `.joinFailed`, whose `flush` is the one actor counterpart; main's freeze-first order overrides rev 13's.

## 6. #954's design inputs (D1–D21)

| ID | B1/B2's answer |
|---|---|
| D1 | **Handled, §4.5:** each async link (repair ticket, repair hold, repair sync, lag ticket, lag hold, lag sync) is a request under a key with the core's generation, its act fenced at the act (N8). Every exit is listed in §4.5's table; an abandoned request's act is refused and it retires at its late completion. |
| D2 | **Not applicable:** B2 adds no long flow; the repair and the lag sync are steps on one key each, with no phase beyond the key's generation. |
| D3, D4 | **Not applicable:** the machine uses the core's plain API, not #954's flow syntax. |
| D5, D6 | **Not a new join path, but two join steps move, and the contracts stay.** B2 moves the flip's mark into the commit's answer (§4.2.2) and the supersede's machine part into a nested query inside the in-step join (§4.3). B3 moves membership. D5: the join-interleaving suites stay green unchanged at every B2 step, and B2's PR lists them with their results: #943's, #940's and #860's cases, and T6, Tk and T8. D6: the join's cancel contract is untouched. No cancel, re-check or ticket of the join moves, the in-step join's refusal (`refusesResolvedJoin`) and `failInTurnJoin` stay actor code, and the supersede's query runs after the join's admission decided, as today's `supersedeSessions` does. |
| D7 | **Handled, §4.5:** `turn.timer(at: turn.now + 100 ms, for: .followUp(n), _)` for the repair's delay, `turn.timer(at: turn.now + interval, for: .lagTimer, _)` for the lag timer, `turn.request(_:for:)` filed in the step for every act (Turn.swift:160, :217); no polling re-check. |
| D8 | **Handled, §4.2 and §4.5:** a nested answer's segment arms timers and launches workers synchronously inside the keeper's step. The core's sleeper is a detached task, so it can start, and even sleep, while the keeper still steps; its wake hops to the adapter actor, which shares the keeper's executor, so the timer's step runs only after the keeper's step yields it. A worker's act hops to the actor too (N8). The answer installs no hold that suspends. B2 adds no `continueBatch`, `.afterBatch`, due-now timer or self-fed mail, and doesn't rely on the launch budget (#1074). |
| D9 | **Not applicable:** no budget policy changes. |
| D10 | **Handled as a test:** (a) a ready joiner left out of `plan.flips` by the flip budget (`joinFlipBudgetForTesting`) is a legitimate leftover: `hasJoinsAwaitingSync` (TA:2010, actor-owned in B2) asks for another join-sync turn, and those turns stop once every leftover has flipped. B2 tests both: budget leftovers re-arm until they flip, then the turns stop; and a join that isn't eligible (not consumed, not registered, or not current) doesn't re-arm. (b) On main, `keepsEvents` is always false after a committed phase (P7, run and read), so the keeper's kept-events turn is unreachable from this adapter. B2 computes `keepsEvents` the same way in the answer and keeps the port condition, with a test that pins it false after a committed merged phase for every target shape. Removing the port condition and the keeper's `.keptEvents` turn is a separate change, filed as an issue once this plan is GO: it changes the keeper and its fakes, not the adapter. |
| D11 | **Handled:** the machine's steps are tested by name against a built state with the test clock (the adapter's `init` clock, §3). Each query and each output gets its witness row from rev 13's decision 5 list. Three pieces are test support designed with the API: §4.2's guard (with its sentinel route), §4.2.1's submission witness and §4.5's fence counter. |
| D12 | **Handled:** B2's new tests run on one CPU (the strict pool) as well as CI's default (#1077's method). |
| D13 | **Handled, §4.6:** B2's test waits are barrier waits on the adapter's core, not hand-rolled waiter tables, and their bound cancels, so a timed-out wait is withdrawn. Their release reads the in-flight count that §4.5 retires at the worker's end. |
| D14 | **Not applicable:** replay doesn't reach the adapter (it runs headless keepers, no transport). |
| D15 | **Handled, two exceptions named.** (1) #732's `LandFailureMailbox` stands in for the core's mailbox: B2's out-of-phase failures (an event that loses its frame, a firstSync that fails) keep it, through `closeAndNoteOutsideTurn` and `submitNotedFailure`, called by actor code right after the query returns (§4.2.1); in-turn failures stay on the returned `.landFailed`. It goes when #700's K4 gives the keeper's core a mailbox (K4 is the mailbox's replacement step). (2) The freeze drain (#129): the settle's commit moves into the answer (N2), while the freeze's control (`debugFreezeState`, the generation re-checks after its awaits) stays on the actor until B5 moves it. The join/leave resolvers' exception and #387 aren't on B2's paths. |
| D16 | **Handled, §4.5:** the lag timer re-arms through a timer wake, which suspends in the sleeper, though the sleeper can start while the keeper steps (D8); the lag sync's requests are filed one per step, each after a completion; the wake's query from `flush` is one per wake. |
| D17 | **Handled:** the port conditions the keeper reads after the phase are `keepsEvents` (always false after a commit, D10 (b)) and `hasJoinsAwaitingSync` (cleared by the flip or the join's end). The fakes: `JoinsAwaitingTransport` (`KeeperCorePathTests.swift:81`) clears its wait at the next committed phase and counts the phases that cleared it (`clearingPhases`), as the adapter clears by flipping. `KeepsEventsTransport` (`KeeperCorePathTests.swift:2243`) is a bounded progress witness: it answers `keepsEvents` true for `phaseBound` (10 000) phases and **false at the bound** (`let keeps = phases < Self.phaseBound`), so the keeper's chain for a port that keeps ends, and the fake reports whether it reached the bound. |
| D18 | **Handled, §4.2 and §4.2.1** (the seam's one statement). The three nested sites state the precondition and assert it: `nestedQuery`'s guard, routed through the keeper's sentinel so the land ends in that turn, and tested on the violating branch. Every cross-core call, including queued sends (`submitSyncStream`, `submitLandFailure`), is in §4.2.1's table, which says by route where it may run and when it is visible. P10 measured the core states per route. The submission witness counts a keeper call that arrives while the adapter core steps. |
| D19 | **Handled:** one own-core query from `flush`, the lag wake's `.lagViewNeeded` → `query(.lagTick(view))` (§4.5), one per wake, whose answer emits no `.lagViewNeeded`, so it can't loop (#1086's E2). No `flush` sends to its own core. |
| D20 | **Handled, §4.5 (N8):** every request whose `perform` calls the keeper re-checks its key's generation at the act, on the actor, in the same segment as the call (P10). The in-flight count retires at the worker's real end. |
| D21 | **Not applicable:** B2 parks no input-turn or slot wait. |

## 7. Order and overlap

- **K2-3 (#700) first.** It collapses the path rows in the adapter's sync test files B2 rewrites, deletes the `.transportAndSink` witnesses in LKT (`syncNowFromTransport`, `syncBroadcastOnlyFromTransport`, step 5), and moves the golden harness onto the core (the maintainer, 2026-12-05). B1 lands after K2-3 too (decided 2026-12-05): it touches the same adapter files, its gate needs the harness on the core, and the flow keeps no stacked chains.
- **#953's finish** (the keeper's waits on the barrier, its own plan) touches the keeper's model, not the adapter. §4.6's test waits use the barrier as it is today.
- **#1040** (keyed state re-read after an await) is B3's: its sites are membership, join and inbound. No overlap with B1/B2 (comment on #1040, 2026-12-05).
- **#387** (server-originated inputs) isn't needed: the adapter's results come back as its own core's inputs.
- **Rev 13's B3–B6 outlines** read B2 as written there. B3's plan is checked against this one (the repair's key, the lag view, the nested-query rule and N6 for membership queries).

## 8. Risks

- **A nested case P3 and P10 didn't cover isn't clean.** P10 ran the supersede's nesting, so what is left is several answer kinds in one step and a real sleeper timer. `nestedQuery`'s guard turns a violation into a land failure in that turn. If one is found, N1 changes: the commit's outputs go to an adapter field the keeper's turn reads after `callOut`, and the actor applies them in its own next segment. Stop and revise before code.
- **A keeper call hidden in a flush path or an answer.** The sentinel catches an adapter call into a keeper body. The submission witness (§4.2.1) catches a keeper call made while the adapter core steps, a queued send included.
- **A stale act.** The fence (N8) refuses it at the act. If a keeper entry turns out to suspend before it admits the call, the check and the call aren't in one segment any more. Each act's keeper entry is checked for that in B2's step 0, and today's TA:3704–3706 has the same shape.
- **The splits change timing.** The repair and the lag sync now take an extra hop per act. The wall-clock cadence suite and the lag tests on the test clock show it; a test that relied on the ticket and the turn landing in one task is listed in B2's PR.
- **The A/B** (§2): above +400 instructions per phase, B2 stops for the maintainer.

## Probes

Environment: reading at 3c728337 (`git show`/`grep` on `origin/main`, macOS). P3, P7 and P8 ran on the Linux cloud worker (Swift 6.4.3), each probe file copied into its test target on a throwaway branch: P3 at bd42da8f, P7 at ea54964f, P8 at cfb9b04f.

- **P1 (verified, read):** the keeper's turn calls the adapter's phase inside its core step. `KD:160–162`: `m.callOut(behavior, &side, &outputs, { m, side in transport.runSyncPhaseInTurn(state: m.state, events: [], includeSync: true, recording: recording) })`; LK:8036 the same for the tick turn; LKT:104 `assumeIsolated { adapter in adapter.runSyncPhaseInTurnIsolated(…) }`; TA:127–131 `public nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }`.
- **P2 (verified, read):** the core's re-entry guards are per core. TC:703–705: `if borrows < 0 { fatalError("TurnCore: query was called from inside a step") }`, where `borrows` is the queried core's own field; TC:639–640 for a step. Nothing global or task-local records "inside some core's step": a grep of `Sources/SwiftStateTurns` for `@TaskLocal` finds nothing, and its `static var`s are computed constants (TC:90, :93, :477–494; `Barrier.swift:273`). And `inSegment` is `@usableFromInline var inSegment = false` (TC:146), not public: B1's read (§3).
- **P3 (verified, run):** `Notes/plans/2026-12-05-adapter-b1-b2-nested-core-probe.swift`: two `TurnActor`s on one executor; the outer machine's step calls the inner actor's `query` through `assumeIsolated`; the answer emits, files a request and arms a timer. It needed four one-line fixes to compile (explicit `Int` on the two `@PlainData` fields, `.normal(waitsFor: nil, belongsTo: nil)` in both input policies), applied to the file here. Passed 3 runs of 3, and once under `taskset -c 0`; no trap, no hang. The trace, the same in every run:
  ```
  ["inner flush committed 1", "outer flush outer saw answer=10 innerFlushed=1", "inner perform 1", "inner flush done 1", "inner flush tick 1"]
  ```
  So, with the inner core idle: (a) no trap across the two cores, (b) the inner core's outputs are flushed before `query` returns, (c) the answer's request ran and its completion came back as an inner input, after the outer step, (d) the answer's timer fired, on the test clock. **What P3 doesn't cover**, each a B2 test: the `inSegment` branch (§4.2's guard test); the cross-core calls (§4.2.1; the probe has no `callOut`; P10 measured the routes); answers of more than one kind in one step; a real sleeper `Task` for the timer. The supersede's nesting is P10's.
- **P4 (verified, existing code):** a generic actor with a borrowed executor conforms to `TurnActor` with a `@concurrent nonisolated perform`: `LiveLandTurns<State: StateNodeProtocol>: TurnActor` (`LiveLandTurns.swift:149`, :165), with a generic `@PlainData` machine, `KeeperModel<State>`, compiled and tested on main.
- **P5 (verified, read):** the sync and lag state inventory in §4.1 and the timers in §4.5, read at 3c728337: TA:205 `var syncSkips = SyncSkipCounts()`, :208 `var backgroundSyncTasks: [UInt64: Task<Void, Never>] = [:]`, :387 `private var syncLagPolicy: SyncLagPolicy = .fromEnvironment()`, :389 `private var syncLag: [SessionID: SyncLagSession] = [:]`, :411 `package var syncLagTimerInterval: Duration = .milliseconds(250)`, :413 `private var syncEngine = SyncEngine(for: State.self)`, :685 `private var syncPhaseCommits: UInt64 = 0`, :820 `private(set) var syncFailedPlans = 0`, :860 `private var syncStreamDetail = SyncStreamRecordingDetail.fromEnvironment()`, :3532–3537 the lag timer's `while !Task.isCancelled { try? await safeTaskSleep(for: interval) … }`, :3389–3395 the repair's ticket before its sleep. The plan's engine calls are the `staged:` overloads (TA:4580–4585, :4637, :4658), so planning stages into the plan and writes no engine storage (Review r1, settled by reading).
- **P6 (verified, read):** `syncBroadcastOnly` has no public entry; `_syncBroadcastOnlyImpl` (TA:5330) is reached only from `syncBroadcastOnlyFromTransport` (LKT:24), which LKT:14–25 says no keeper calls on this adapter.
- **P7 (verified, run and read):** D10 (b): `Notes/plans/2026-12-05-adapter-b1-b2-kept-events-probe.swift`, compiled unchanged. With the real adapter on a tickless land, five shapes of out-of-phase event (to the joined player, to all, to an absent player, to a connected session that never joined, and with a state change in the same sync) × three encodings (`json`, `opcode`, `messagepack`): one `syncNowReportingOutcome()`, then whether the keeper's requested turns settle within the hang bound and how many `.keptEvents` turns the sync asked for. All 15 cells, in 3 runs and once under `taskset -c 0`: `outcome=committed(clearDirtyFlags: true) settled=true keptEventsTurns=0`. Zero, not one, in every cell, so no shape reached the kept-events state. Why, by reading at 3c728337 (Review r1 checked it):
  - Only the merged mode queues. `sendEvent` queues an event only when `eventsMerge` (TA:2955), which is the `opcodeMessagePack` state-update encoding with the MessagePack message encoder (TA:899–901): `.messagepack`. `json` and `opcode` send each event at once, so their 10 cells can't keep one by construction.
  - A committed merged phase consumes every event queued before its plan. The merged broadcast frame takes every broadcast event (TA:4866), and a phase with no recipient takes every event of both kinds (TA:4855–4858). The recipients' per-player frames take every targeted event (TA:4987–4989), whichever session it names: one with no recipient in the plan (absent, not joined, joining) is dropped and counted, not kept.
  - Nothing queues between the plan and the read. `runSyncPhaseInTurnResult` queues the turn's events first (TA:3054–3056), plans and commits, and `keepsEvents` reads the queue right after (TA:3043), all in one synchronous call inside the keeper's step.
  So `keepsEvents` is always false after a committed phase on main. A phase that isn't committed (`.skipped`, `.deferredBackPressure`) leaves the queue as it is and sets no `keepsEvents`.
- **P8 (verified, cloud, Swift 6.4.3 on Linux, job 1083-p8 at cfb9b04f):** the machine's type shape, `Notes/plans/2026-12-05-adapter-b1-b2-type-shape-probe.swift`. Shapes exercised:
  - a generic `@PlainData` `ProbeAdapterMachine<State>` with a `Query` carrying `State`, `SyncTableBroadcastDiff<State>?` and a non-`Sendable` tools class, which drew no `Sendable` requirement;
  - a lag policy set after init by a query (N3's shape), read back as 500;
  - a `package` generic actor on a borrowed executor, whose method queries in place, and the tools stayed in the segment.

  Output line: `P8 answer=1 stamp=Optional(7) flushedNow=1 tools=["commit 1"] policy=500`. The fixes before it ran were access levels in the probe only. They give B1 a rule: when the actor is `package`, every `TurnMachine`/`TurnActor` requirement (`Input`, `Effect`, `Key`, `Query`, `Answer`, `Output`, `Reply`, `handle`, `answer`, `inputPolicy`, `core`, `perform`, `flush`) and every type they mention (the tools class, the lag policy) is `package` too (§3, Access). Not exercised: a non-nil diff value, nesting, and `isInSegment`, which B1 adds. It is an idle-query type-shape probe (Review r2).
- **P9 (verified, read): the cross-core calls of §4.2.1.** The keeper calls on B2's paths at 3c728337, by `grep -n 'keeper[.?]'` over TA:2900–5560 and the failure helpers: TA:3322 and :3375 (`syncTurnNow`, `syncNow`'s path, unchanged), :3391/:3395 and :3701/:3706 (the workers' `syncTurnTicket`/`syncTurnNow`), :3675 and :5488 (`hasPeriodicSync`), :4013, :4041, :4179 (the three `assumeIsolated`), :5444 (`currentStateLocated`, the initial sync's read, actor code before the query; a row in §4.2.1 since rev 14.2), and `closeAndNoteOutsideTurn`'s `keeper.notePendingFailure` (TA:5890) under `failOutsideTurn` (TA:5879–5882), reached from TA:2934 and :5508. `submitSyncStream` steps now when nothing runs (KO:610–617: "the `.syncStreamDraft` input, which steps now when no step or batch runs").

- **P10 (verified, cloud, spike run): the routes' core states, the supersede's position, and the act's fence.** The spike is branch `spike/1083-mf-bce` at 0bf3f292, off 3c728337 (throwaway, not for merge). It adds a `package` read of the keeper core's `isStepping` (`LandKeeper.coreIsSteppingForTesting`, through `forwardSync`) and a supersede witness hook on the adapter. Its three probe files are in `Notes/plans/`:
  - `2026-12-05-adapter-b1-b2-spike-mfe.swift`: a lag-sync stand-in on a real turn core;
  - `2026-12-05-adapter-b1-b2-spike-mfc.swift`: two `TurnActor`s on one executor, reading both cores at four routes;
  - `2026-12-05-adapter-b1-b2-spike-mfb.swift`: a real adapter, a second join that supersedes the first through `performJoin`.

  Job 1083-spike on the Linux cloud worker: Swift 6.4.3, x86_64, debug, default pool. `swift build --build-tests` passed with no change to the probes. Each suite ran 3 times, each run in its own process group with a 300 s kill (none fired). 9 of 9 runs green, and the lines were identical across runs, apart from print order:
  ```
  P1083-E fenced keeper=[] staleActsRefused=1 cancelledAtAct=[true]
  P1083-E unfenced keeper=[1] abandoned=1 workerEndsAtAbandon=0 lateResults=1 completions=0 trace=["filed 1", "restarted 2", "abandoned", "cancelled at act: true", "worker ended 1", "late result"]
  P1083-C route=afterQuery submissions=[afterQuery: adapterStepping=false adapterInSegment=false keeperStepping=true] reads=[afterQuery: adapterStepping=false adapterInSegment=false keeperStepping=true, answer: adapterStepping=true adapterInSegment=false keeperStepping=true, flush: adapterStepping=false adapterInSegment=true keeperStepping=true]
  P1083-C route=fromAnswer submissions=[fromAnswer: adapterStepping=true adapterInSegment=false keeperStepping=true] reads=[…same…]
  P1083-C route=fromFlush submissions=[fromFlush: adapterStepping=false adapterInSegment=true keeperStepping=true] reads=[…same…]
  P1083-C route=outside submissions=[outside: adapterStepping=false adapterInSegment=false keeperStepping=false]
  P1083-B keeperStepping=true clearsToSink=true superseded=[s1] present=[(key: "connectionGenerations", value: false), (key: "endedSessions (already)", value: false), (key: "inboundAfterFlip", value: false), (key: "initialSyncingPlayers", value: false), (key: "joiningSessions (failInTurnJoin)", value: false), (key: "memberJoinAttempts", value: false), (key: "perPlayerTables", value: true), (key: "syncLag", value: false)]
  P1083-B superseded=1 reentryViolations=0
  ```
  A third MF-E case, fenced with the current generation, passed: its act went through and its completion stepped.

  What it settles:
  - **MF-E:** cancellation is cooperative, so an abandoned worker still acts. `handleAbandoned` comes before the worker's end, which arrives as a late result. The act-time fence refuses the stale act (§4.5).
  - **MF-C:** the four routes' states in §4.2.1's first table. An answer's state can be seen only through `isStepping`, and code after a nested query is still inside the keeper's step.
  - **MF-B:** the supersede runs inside the keeper's step, and its clear goes to the sink.

  What it doesn't: the fixture had only `perPlayerTables` populated (`present` above), so the writes to the other seven fields are from reading TA:2037–2070, and B2's supersede test populates them (§4.3).
- **P11 (verified, run on the cloud; Linux, Swift 6.4.3): `@PlainData` on the two configuration types.** `Notes/plans/2026-12-05-adapter-b1-b2-plain-config-probe.swift`, run in `Tests/SwiftStateTreeTransportTests/` with `--filter AdapterPlainConfigProbe`. It copies `SyncLagPolicy` and `SyncStreamRecordingDetail` member for member, under new names: the `package private(set)` flag with its default, the static lets, the closure-built `off`, and the `OptionSet` over `let rawValue`. It annotates each copy `@PlainData` and stores both in a generic `@PlainData` configuration over `State`, with the setter and the interval snapshot of §4.5.
  - **Run 1 (job 1083-p11, at 2ffcfeb2): refused, one error.** At the copy of SyncLag.swift:27, `package private(set) var decisionsOff = false` in `P11SyncLagPolicy`: `stored property 'decisionsOff' needs a type annotation for @PlainData to check it (from macro 'PlainData')`. Nothing else was reported; the test didn't run.
  - **Run 2 (job 1083-p11b, at 2ffcfeb2 with only that line changed to `decisionsOff: Bool = false`): passes.** The build completes. `P11SyncLagPolicy`, `P11SyncStreamRecordingDetail` (the `OptionSet`) and the generic `P11AdapterConfig<State>` all take `@PlainData`. The line printed matches the expected one exactly, `P11 policy=closeGrace:2.0 seconds,resyncAfter:3.0 seconds,decisionsOff:false off=true detail=3 snapshot=0.25 seconds`, and all 4 `#expect`s pass.
  - **So B2:** `@PlainData` on both types in place, plus the type annotation at SyncLag.swift:27, a one-line Sources change. No plain representation is needed.

## Questions

None open. (B1's order was asked in the first draft and is decided in §7.)
