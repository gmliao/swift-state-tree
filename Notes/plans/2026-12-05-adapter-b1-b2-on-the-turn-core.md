# TransportAdapter on the turn core: B1 and B2 against today's main (#546)

**Status:** rev 14 of #546's B1 and B2, plan only, for review. It replaces B1 and B2 of `2026-11-19-adapter-turn-core-rewrite.md` (rev 13: §3.2 "B1" and "B2", §3.3 as it applies to B2, §3.4). That plan stays the record of B0, E, L1 and the B3–B6 outlines; L2 has its own plan (`2026-11-20-remove-adapter-off-mode.md`, done). Code waits for K2-3 (#700) to merge (§7).

**Issue:** #546.

**Base:** `main` at 3c728337 (#1074, K2-2 4d-5 PR C). Pointers are at that commit:
- "TA" is `Sources/SwiftStateTreeTransport/TransportAdapter.swift`;
- "LKT" is `Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift`;
- "LK" is `Sources/SwiftStateTree/Runtime/LandKeeper.swift`;
- "KD" is `Sources/SwiftStateTree/Runtime/KeeperModel+Drivers.swift`;
- "TC" is `Sources/SwiftStateTurns/TurnCore.swift`, "TAc" is `Sources/SwiftStateTurns/TurnActor.swift`.

**Decided inputs:**
- #555's golden harness stays as the gate, moved onto the core path by K2-3 (the maintainer, 2026-12-05: keep the harness, on the core). Every step here is gated by the golden compare, as in rev 13.
- B2 code waits for K2-3's merge (Main, 2026-12-05).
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

B2 also gets rev 13's host A/B (§5 there: instruction counts in `rows-mp-100` and `rows-mp`, lag tracking at the default policy). B1 gets no A/B: it adds a core that no per-message path reads (P4 for the shape); a Mac check of identical EncodingBenchmark outputs stands in, as for E.

## 3. B1: the adapter conforms to `TurnActor`, with an empty machine

- `TransportAdapter` conforms to `TurnActor` directly, as `LiveLandTurns` does (a generic actor with a borrowed executor, P4). It stores `let core: TurnCore<AdapterMachine>`, built in `init` with the production clock (`SystemTurnClock`, as the keeper's, `LiveLandTurns.swift:183`), and no mailbox (`Mail = Never`); its limits are the keeper core's.
- `AdapterMachine` is non-generic (`@PlainData struct`, in its own file in `SwiftStateTreeTransport`): B2's state holds no `State`-typed value (rev 13 §2.2: `SyncEngine`'s value part holds `StateSnapshot`). Its `Input`, `Effect`, `Output`, `Key` and `Query` are empty in B1 except `Key.land`, which the machine's first step starts (B2's first query) and B5 ends.
- `perform` and `flush` are empty. No call site changes.
- **Access:** the conformance is on a `package` actor (E, #673), so the machine and its witnesses stay `package`. No public API.
- **Gate:** §2; the goldens pass unchanged. A test pins that the core exists and is idle after a join, a sync and a leave (`pendingWork([.followUps, .requests, .timers]) == 0`; `TurnWork`'s options, `Values.swift:125–129`).

## 4. B2: sync and lag move to the machine

### 4.1 What the machine owns

From the inventory at 3c728337 (P5; each line spot-checked against TA):

| State | TA | Notes |
|---|---|---|
| `syncSkips` | :205 | |
| `lastSyncSeq` | :378 | |
| `syncLag` | :389 | `SyncLagSession` stores `TurnInstant` since B0's plan (rev 13 §2.2); lag reads `Turn.now` |
| lag counters (`syncLagResyncs` … `syncLagDroppedEvents`, `syncLagTimerSyncRequests`) | :393–410 | |
| `syncLagTimerEpoch`, `syncLagTimerSyncRequestedEpoch` | :406, :408 | become the `.lagTimer` key's generation and one machine flag (§4.5) |
| `syncEngine` (value part) | :413 | the layout table travels in `CommitTools` (rev 13 §2.1–2.2) |
| `syncPhaseCommits` | :685 | the commit epoch |
| `keyScopeResetPending`, `broadcastKeysMayBeDefined` | :765, :771 | not in rev 13's list |
| `carriedDirtyFields` | :776 | |
| the sync-stream sets | :784–797 | |
| `lastSyncFailureLog` | :823 | an instant; reads `Turn.now` |
| `pendingEventManager` | :872 | |

**Query-local, not stored:** `planSyncSeq`, `planResyncPlayers`, `syncOutputRead` and `inTurnSyncStreamDrafts` (TA:382–383, :780, :4009) live only while one plan runs (`runSyncPhase`'s `defer`, TA:3946–3947; the drafts are taken at the phase's end, TA:3039). They become locals of the commit answer.

**Removed:** `backgroundSyncTasks` and `nextBackgroundSyncTaskID` (TA:208–209), `syncLagTimer` (:405), `syncLagTimerSyncsInFlight` and its test waiters (:3710–3713). The core's requests and timers replace them (§4.5); test waits use `waitForQuiescence` (TAc:795).

**Stays on the actor in B2** (membership is B3's; the freeze's control is B5's): `joiningSessions`, `joinWaiters`, `inboundAfterFlip`, held events, `endedSessions`, `inboundClosedSessions`, `initialSyncingPlayers`, `connectionGenerations`, `debugFreezeState`. The commit reads them through a `MembershipView` (rev 13 §3.2) and changes them only through outputs (§4.3).

**Tools** (rev 13 §2.1, unchanged): `CommitTools` (the encoders, `perPlayerTables`, the broadcast tables, the layout table, the writer, the output gate) travels in the query's value and is never stored. **Fixed configuration** (`syncLagPolicy`, `syncLagTimerInterval`, `syncFailedPlanFollowUpDelay`, whether the land has periodic sync) goes in the machine's `Behavior` (a `TurnMachine` associated type added since rev 13, #768), so steps read it without a query. Assumption: each is fixed for the adapter's life; B2's code checks every writer (none is expected after `init`).

### 4.2 The in-turn commit: a query from inside the keeper's step

The keeper's sync-only turn and its tick turn call `runSyncPhaseInTurn` synchronously inside the keeper core's step, through `callOut` (KD:160–162, LK:8036), on the shared executor (`TransportAdapter.unownedExecutor` is the keeper's, LKT:127–130; `assumeIsolated`, LKT:104). In B2 `runSyncPhaseInTurnIsolated` builds the `MembershipView` and calls `core.query(.syncPhase(read, events, view, tools))`; the answer runs rev 13's decision 5 (the event prepass with `PhaseScratch`, then the commit's steps 0–7) and returns the `InTurnSyncOutput` the keeper reads today, `keepsEvents` included.

**What that means for the two cores** (decision N1):
- **No trap.** Each core's step guards count its own borrows (TC:536, :639–640, :703–705), so a query on the adapter's core from inside the keeper core's step isn't refused by either (P2, by reading; P3 ran it: no trap, one query at one depth).
- **The adapter's outputs leave before the query returns.** Called outside an adapter batch, `TurnActor.query` runs the adapter core's segment before it returns (TAc:116–121: `if !core.inSegment, core.rt.dirty { runSegment() }`). So `flush` applies `.flipped`, `.eventHeld`, `.lagClose` and the rest inside the keeper's `callOut`, before the keeper reads the phase's result, which is the order rev 13's decision 5 needs and today's order (assumption until P3 shows the trace).
- **Effects and timers the answer files start from inside the keeper's step.** In B2 the commit files none: its follow-up repair and the lag timer's start are §4.5's, and the answer only arms the `.lagTimer` timer (a sleeper `Task`, TC's `startSleeper`). P3 (c) and (d): a request and a timer filed by an answer nested in another core's step run, and their inputs come back to the inner core after the outer step. P3's timer ran on the test clock, not on a real sleeper `Task`; B2's lag-timer test is the first to arm one this way.
- **The flush must not call the keeper.** A call into the keeper during `callOut` is a re-entry: the keeper's sentinel ends the land (LK:7720–7727). Today's commit makes these keeper calls on that path: `keeper.assumeIsolated { $0.recordsSyncStream }` (TA:4013) and `keeper.hasPeriodicSync` (a fixed read, moved to `Behavior`). B2 adds none: every output's `flush` writes adapter fields, resumes a waiter or starts a `Task` (the lag close, TA:3920–3924). Witness: a test runs phases that produce every output kind and asserts the keeper's `reentryViolations` stays zero; a mutant that calls a keeper method from `.flipped`'s flush must end the land.

Rejected: answering a value and applying the outputs after the keeper's turn. Rev 13 §3.2 ("Bridges") says why: the keeper reads the phase's effects (flips, `keepsEvents`, `hasJoinsAwaitingSync`) in the same turn.

### 4.3 Bridges

Rev 13 §3.2's two bridge lists hold, minus the legacy cycle:
- **Outputs, machine to actor:** `.flipped(session, attempt)`, `.drainsStarted(sessions)`, `.initialSyncCommitted(session)`, `.initialSyncFollowUp`, `.eventHeld`, `.joiningEventsDropped`, `.joinFailed(session, .eventOverflow, dropped:)`, `.ceilingDropped`, `.syncDeferredByFreeze`, `.lagClose(session, generation, code)`, plus `.lagViewNeeded` (§4.5). Emission and flush order as rev 13's decision 5.
- **Queries, actor to machine,** each at today's call site in the same segment: `.sessionEnded(session)` (disconnect, TA:1356, before any await), `.ticketRenewed(session)` (rebind, TA:1691), `.playerCleared(player, outsideTurn:)` (disconnect after `keeper.leave`, TA:1401–1403; supersede, TA:2066–2068), `.teardown` (TA:1730), `.ack(session, seq)` (`onSyncAck`, TA:3508), `.mergedEvent(…)` (`sendEvent` out of phase, TA:2926), `.immediateEvent(sessions)` (rev 13's out-of-phase immediate send).

Each of these is a query outside any adapter step. The supersede's runs inside the keeper's in-step join (`admitJoiningSessionInStep`, LKT:43, → `admitJoining` → `supersedeSessions`, TA:1837, :2037), so it is a nested query too, under N1's rules.

### 4.4 The settle, the initial sync and `syncNow`

- **The settle** (decision N2): `runSettlePhaseInTurnIsolated` (TA:6591) calls `core.query(.settleCommit(read, settle, view, tools))`, the same nested shape as §4.2. Its checks keep today's order and live in the answer: the empty-land copy, the generation fence (`InTurnSettle.generation`), the follow-up flag for events kept with no periodic sync (`debugFreezeKeepsEventsUnsent`, TA:6644). The freeze's control (count, generation, `deferredSyncNow`, the resumes) stays on the actor until B5; `.syncDeferredByFreeze` is its only bridge from the commit. Rev 13's decision 2 is superseded.
- **The standalone initial sync** (`_syncStateForNewPlayer`, TA:5425) keeps rev 13's `.initialSyncCommit` query, called from actor code outside any step after its awaits and ticket re-check (TA:5442, :5480). Its behind-commit follow-up is §4.5's `.followUp` request.
- **`syncNow`** (TA+Sync.swift:6 → TA:3320) and `syncNowReportingOutcome` stay as they are: they request a keeper sync-only turn and await it (`keeper.syncTurnNow`), and that turn's phase is §4.2's query. No machine input. (`syncBroadcastOnly` has no public entry left; its witness goes with K2-3's step 5, P6.)

### 4.5 Follow-ups and the lag timer: requests and timers on the adapter's core

Today both are adapter `Task`s (P5): `startBackgroundSync` (TA:3326) for the repair and the lag sync, and a looping `Task` with `safeTaskSleep` for the lag timer (TA:3527–3537).

| Today | B2 | D7 scheduling | Exits (D1) |
|---|---|---|---|
| Behind-commit repair (`startDelayedFollowUpSync`, TA:3387): ticket, sleep 100 ms, hold `.failedPlanFollowUp`, `syncTurnNow(.behindCommitRepair, ticket:)` | The answer's `.initialSyncFollowUp` starts key `.followUp(n)` and files `.repairTicket(n)`; its completion carries the ticket and arms a timer `.after(syncFailedPlanFollowUpDelay)` on that key; the timer's step files `.repairSync(n, ticket)`, whose `perform` holds `.failedPlanFollowUp` and calls `syncTurnNow`; its completion ends the key | `.after(100 ms)`, today's delay; the ticket is taken before the delay, as today (TA:3389–3391) | nil ticket: the key ends, no turn; land end: `.land`'s `endAll` abandons it; a stale ticket is the keeper's to refuse, as today |
| Lag timer (TA:3527–3537): loop, sleep `syncLagTimerInterval`, `syncLagTimerPass(epoch)` | A timer on `.lagTimer`, armed by the commit that starts tracking (`startSyncLagTracking`, TA:3518). Its step emits `.lagViewNeeded`; the actor's `flush` builds the view (`endedSessions`, the writer's `isFinished`) and calls `core.query(.lagTick(view))` (a query from `flush` is allowed between steps, TAc:105–115). The answer decides closes (`.lagClose`) and whether to sync, and re-arms the timer unless `syncLag` is empty or the writer finished (TA:3655–3658) | `.after(syncLagTimerInterval)`, re-armed per wake: the timer suspends between wakes, so the chain is bounded (D16) | stop (`stopSyncLagTimer`, TA:3644): `end(.lagTimer)`; land end: `endAll` |
| Lag sync (`runSyncLagTimerSync`, TA:3692): once per epoch, only without periodic sync: ticket, hold `.syncLagTimerSync`, `syncTurnNow(.lagTimer, ticket:)` | `.lagTick`'s answer files `.lagSync` under `.lagTimer` when it wants a sync and none is in flight for the key's generation (today's `syncLagTimerSyncRequestedEpoch`); `perform` takes the ticket, holds, calls `syncTurnNow` | `.now` (filed in the step) | a restarted timer (new generation) makes the completion stale: the core drops it; nil ticket: no turn |

`waitForBackgroundSyncsForTesting` (TA:3342) becomes `waitForQuiescence([.followUps, .requests, .timers])` on the adapter's core, followed by the keeper's requested-turn wait it does today (TA:3348–3349). The lag tests that set `syncLagNowForTesting` move to the test clock (rev 13 §2.2), each listed in B2's PR.

### 4.6 Holds and test waits

Rev 13 §3.2's hold list, minus the legacy driver's: `failedPlanFollowUp` and `syncLagTimerSync` move into `perform`; `syncLagClose` and `syncLagClosed` stay on the close `Task` (TA:3920–3924); `initialSync` and `initialSyncAfterRead` stay on the actor's path. A timer test steps the test clock and waits for the timer step's apply milestone.

## 5. Decisions

**N1: the commit query runs nested in the keeper's step, outputs flushed before it returns.** §4.2. P3 verified the core mechanics (no trap, the flush before the return, the request and timer); the no-keeper-call rule for `flush` rests on B2's witness, not on P3. *Recommended:* as described, with the no-keeper-call rule for `flush` and its witness. The alternative (a deferred apply) loses the in-turn reads.

**N2: the settle's commit is a nested query too.** §4.4. *Recommended.* Keeping it actor code until B5 would leave the commit's state written from two places in B2.

**N3: fixed configuration in `Behavior`, tools in the query value.** §4.1. *Recommended.* `Behavior` must be `Sendable` and fixed; the table tools (`perPlayerTables`, the broadcast tables) are non-`Sendable` classes and stay in `CommitTools`.

**N4: the repair keeps "ticket before delay".** §4.5. *Recommended:* two requests and a timer on one `.followUp(n)` key, so a repair armed under an older binding still retires without a turn, as the comment at TA:3389 requires.

## 6. #954's design inputs (D1–D17)

| ID | B1/B2's answer |
|---|---|
| D1 | **Handled, §4.5:** each async link (repair ticket, repair sync, lag sync) is a request under a key with the core's generation; every exit is listed in §4.5's table. |
| D2 | **Not applicable:** B2 adds no long flow; the repair is two steps on one key. |
| D3, D4 | **Not applicable:** the machine uses the core's plain API, not #954's flow syntax. |
| D5, D6 | **Not applicable:** no join path moves (B3). |
| D7 | **Handled, §4.5:** `.after(100 ms)` for the repair, `.after(interval)` for the lag timer, `.now` for the lag sync; no polling re-check. |
| D8 | **Handled, §4.5:** every B2 effect suspends (it awaits the keeper); the launch budget (#1074) is not relied on. B2 adds no `continueBatch`, `.afterBatch`, due-now timer or self-fed mail. |
| D9 | **Not applicable:** no budget policy changes. |
| D10 | **Handled as a test:** (a) a ready joiner left out of `plan.flips` (`joinFlipBudgetForTesting`) must not re-arm every phase: `hasJoinsAwaitingSync` (TA:2010) stays actor-owned in B2, and B2 adds a test that the keeper's join-sync turns stop; (b) `keepsEvents` is computed in the answer from the machine's `pendingEventManager`; on main a committed phase leaves no event queued (P7: 0 kept-events turns in all 15 cells; why, by reading, in P7), so the re-arm can't start from the real adapter today. B2 keeps that as a test: a committed merged phase after out-of-phase events to every target shape answers `keepsEvents == false`, on the machine's queue. The keeper's side of an always-keeping port stays pinned by `KeepsEventsTransport` (KeeperCorePathTests.swift:2238). |
| D11 | **Handled:** the machine's steps are tested by name against a built state with the test clock (the turn core's test pattern, `Tests/SwiftStateTurnsTests`); the seams (each query, each output) get their witness rows from rev 13's decision 5 list. |
| D12 | **Handled:** B2's new tests run on one CPU (the strict pool) as well as CI's default (#1077's method). |
| D13 | **Not applicable:** no `Wait`. |
| D14 | **Not applicable:** replay doesn't reach the adapter (it runs headless keepers, no transport). |
| D15 | **Not applicable:** none of CLAUDE.md's reentrancy exceptions is on the adapter's sync path; B2 removes the adapter's background `Task`s that re-checked epochs by hand (TA:3700–3704). |
| D16 | **Handled, §4.5:** the lag timer re-arms through a timer wake, which suspends. |
| D17 | **Handled:** the port conditions the keeper reads after the phase are `keepsEvents` (cleared when a commit consumes the events, `removeConsumed`, TA:4453) and `hasJoinsAwaitingSync` (cleared by the flip or the join's end); the fakes K2-3 keeps already clear the same way (K2-3 plan, D17). |

## 7. Order and overlap

- **K2-3 (#700) first.** It collapses the path rows in the adapter's sync test files B2 rewrites, deletes the `.transportAndSink` witnesses in LKT (`syncNowFromTransport`, `syncBroadcastOnlyFromTransport`, step 5), and moves the golden harness onto the core (the maintainer, 2026-12-05). B1 lands after K2-3 too (decided 2026-12-05): it touches the same adapter files, its gate needs the harness on the core, and the flow keeps no stacked chains.
- **#1040** (keyed state re-read after an await) is B3's: its sites are membership, join and inbound. No overlap with B1/B2 (comment on #1040, 2026-12-05).
- **#387** (server-originated inputs) isn't needed: the adapter's results come back as its own core's inputs.
- **Rev 13's B3–B6 outlines** read B2 as written there. B3's plan is checked against this one (the repair's key, the lag view, the nested-query rule for membership queries).

## 8. Risks

- **A nested case P3 didn't cover isn't clean** (P3 ran one query at one depth cleanly; the supersede's nesting, a query inside an adapter batch, several answer kinds in one step and a real sleeper timer are B2's tests). Then N1 changes: the commit's outputs go to an adapter field the keeper's turn reads after `callOut`, and the actor applies them in its own next segment. Stop and revise before code.
- **A keeper call hidden in a flush path.** The re-entry sentinel turns it into a land failure in tests; the witness in §4.2 makes it visible in B2's suite rather than in production.
- **The A/B.** The query adds a core entry per phase (one ordinal, one segment). Rev 13's budget: about +100 instructions per message; above that, B2 stops for the maintainer.

## Probes

Environment: reading at 3c728337 (`git show`/`grep` on `origin/main`, macOS). P3 and P7 ran on the Linux cloud worker (Swift 6.4.3), each probe file copied into its test target on a throwaway branch: P3 at bd42da8f, P7 at ea54964f.

- **P1 (verified, read):** the keeper's turn calls the adapter's phase inside its core step. `KD:160–162`: `m.callOut(behavior, &side, &outputs, { m, side in transport.runSyncPhaseInTurn(state: m.state, events: [], includeSync: true, recording: recording) })`; LK:8036 the same for the tick turn; LKT:104 `assumeIsolated { adapter in adapter.runSyncPhaseInTurnIsolated(…) }`; LKT:127–130 `public nonisolated var unownedExecutor: UnownedSerialExecutor { keeper.unownedExecutor }`.
- **P2 (verified, read):** the core's re-entry guards are per core. TC:703–705: `if borrows < 0 { fatalError("TurnCore: query was called from inside a step") }`, where `borrows` is the queried core's own field; TC:639–640 for a step. Nothing global or task-local records "inside some core's step": a grep of `Sources/SwiftStateTurns` for `@TaskLocal` finds nothing, and its `static var`s are computed constants (TC:90, :93, :477–494; `Barrier.swift:273`).
- **P3 (verified, run):** `Notes/plans/2026-12-05-adapter-b1-b2-nested-core-probe.swift`: two `TurnActor`s on one executor; the outer machine's step calls the inner actor's `query` through `assumeIsolated`; the answer emits, files a request and arms a timer. It needed four one-line fixes to compile (explicit `Int` on the two `@PlainData` fields, `.normal(waitsFor: nil, belongsTo: nil)` in both input policies), applied to the file here. Passed 3 runs of 3, and once under `taskset -c 0`; no trap, no hang. The trace, the same in every run:
  ```
  ["inner flush committed 1", "outer flush outer saw answer=10 innerFlushed=1", "inner perform 1", "inner flush done 1", "inner flush tick 1"]
  ```
  So (a) no trap across the two cores, (b) the inner core's outputs are flushed before `query` returns (the outer step saw `innerFlushed=1`, and the inner flush is the trace's first line), (c) the answer's request ran and its completion came back as an inner input, after the outer step, (d) the answer's timer fired, on the test clock. **What P3 doesn't cover**, each carried to B2's tests: the keeper's reentry sentinel (the probe has no `callOut`: N1's no-keeper-call rule for `flush` keeps its own witness and mutant, §4.2); the supersede's nesting (`admitJoiningSessionInStep` → `admitJoining`, §4.3); a query made from inside an adapter batch (`core.inSegment`, where `query` doesn't run the segment before it returns); answers of more than one kind in one step; a real sleeper `Task` for the timer.
- **P4 (verified, existing code):** a generic actor with a borrowed executor conforms to `TurnActor` with a `@concurrent nonisolated perform`: `LiveLandTurns<State: StateNodeProtocol>: TurnActor` (`LiveLandTurns.swift:149`, :165), compiled and tested on main.
- **P5 (verified, read):** the sync and lag state inventory in §4.1 and the timers in §4.5, read at 3c728337 and spot-checked: TA:205 `var syncSkips = SyncSkipCounts()`, :208 `var backgroundSyncTasks: [UInt64: Task<Void, Never>] = [:]`, :389 `private var syncLag: [SessionID: SyncLagSession] = [:]`, :413 `private var syncEngine = SyncEngine(for: State.self)`, :685 `private var syncPhaseCommits: UInt64 = 0`, :3532–3537 the lag timer's `while !Task.isCancelled { try? await safeTaskSleep(for: interval) … }`, :3389–3395 the repair's ticket before its sleep. Open from the read: whether the plan-time `mutating` `SyncEngine` calls write engine storage or only stage into the plan (`SyncEngine.swift:786`, :1032, :1119, :1347, :1385); B2's code settles it, and either way they run inside the answer.
- **P6 (verified, read):** `syncBroadcastOnly` has no public entry; `_syncBroadcastOnlyImpl` (TA:5330) is reached only from `syncBroadcastOnlyFromTransport` (LKT:24), which LKT:14–25 says no keeper calls on this adapter.
- **P7 (verified, run and read):** D10 (b): `Notes/plans/2026-12-05-adapter-b1-b2-kept-events-probe.swift`, compiled unchanged. With the real adapter on a tickless land, five shapes of out-of-phase event (to the joined player, to all, to an absent player, to a connected session that never joined, and with a state change in the same sync) × three encodings (`json`, `opcode`, `messagepack`): one `syncNowReportingOutcome()`, then whether the keeper's requested turns settle within the hang bound and how many `.keptEvents` turns the sync asked for. All 15 cells, in 3 runs and once under `taskset -c 0`: `outcome=committed(clearDirtyFlags: true) settled=true keptEventsTurns=0`. Zero, not one, in every cell, so no shape reached the kept-events state. Why, by reading at 3c728337:
  - Only the merged mode queues. `sendEvent` queues an event only when `eventsMerge` (TA:2955), which is the `opcodeMessagePack` state-update encoding with the MessagePack message encoder (TA:899–901): `.messagepack`. `json` and `opcode` send each event at once, so their 10 cells can't keep one by construction.
  - A committed merged phase consumes every event queued before its plan. The merged broadcast frame takes every broadcast event (TA:4866), and a phase with no recipient takes every event of both kinds (TA:4855–4858). The recipients' per-player frames take every targeted event (TA:4987–4989), whichever session it names: one with no recipient in the plan (absent, not joined, joining) is dropped and counted, not kept.
  - Nothing queues between the plan and the read. `runSyncPhaseInTurnResult` queues the turn's events first (TA:3054–3056), plans and commits, and `keepsEvents` reads the queue right after (TA:3043), all in one synchronous call inside the keeper's step.
  So `keepsEvents` is always false after a committed phase on main. A phase that isn't committed (`.skipped`, `.deferredBackPressure`) leaves the queue as it is and sets no `keepsEvents`. D10 (b) is handled as a test that pins this (the D10 row); the probe's five shapes on `.messagepack` are that test's starting point.

## Questions

None open. (B1's order was asked in the first draft and is decided in §7.)
