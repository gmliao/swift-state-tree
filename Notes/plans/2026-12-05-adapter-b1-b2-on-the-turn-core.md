# TransportAdapter on the turn core: B1 and B2 against today's main (#546)

**Status:** rev 14.1 of #546's B1 and B2, plan only, for review. It replaces B1 and B2 of `2026-11-19-adapter-turn-core-rewrite.md` (rev 13: §3.2 "B1" and "B2", §3.3 as it applies to B2, §3.4). That plan stays the record of B0, E, L1 and the B3–B6 outlines; L2 has its own plan (`2026-11-20-remove-adapter-off-mode.md`, done). Code waits for K2-3 (#700) to merge (§7).

**Rev 14.1 (2026-12-05)** answers Review's NOT GO on rev 14 (a0dadf25: 6 must-fix, 6 should, 1 nit):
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
- `scripts/lint-turns.sh` (`isolated`) and `TurnRulesLintTests.isolatedBoundaries` (`Tests/SwiftStateTurnsMacrosTests/TurnRulesLintTests.swift:75`) pin TA's `assumeIsolated` calls at 3: TA:4013 (`recordsSyncStream`), TA:4041 and TA:4179 (`submitSyncStream`). §4.2.1 moves all three out of the commit paths: the read goes into the view, read in actor code; the two submits run in actor code after the query returns. The listed count and its reason change in that step.
- The turn rules lint applies to `AdapterMachine`'s file from B1 on (it's a `TurnMachine`).

**B2's host A/B**, rev 13 §5's builds, order and judgement, with these cells and thresholds:
- the cells: #554's five EncodingBenchmark cells (`rows-mp`, `rows-json`, `router-mp`, `rows-mp-100`, `json-control`, `ENCODING_BENCHMARK_PERF_WINDOW=iteration`) plus `nonsync`;
- per cell: mean `instructions:u` above base by more than max(0.5 %, 3 × base's spread) is a regression;
- the per-phase cost: rev 13's +100-instruction budget was for one `core.read` per message. B2 adds one query per phase (an ordinal, a segment, the view's build), so its budget is per phase: +400 instructions per phase, which at 5 recipients (`rows-mp`) is under +100 per message. Above it, B2 stops for the maintainer;
- ACKs gain a query each (`.ack`), and the acks sit outside the timed window (`RouterJoin.swift:285–295`). `router-mp`'s timed span doesn't see them, so B2 adds one untimed count: instructions per ack, measured as the difference of two runs with and without acks in a test harness, reported and not judged;
- ServerLoadTest's zero-disconnect bar for both sides; encoded bytes and the patch and event counts equal base's.

B1 gets no A/B: it adds a core that no per-message path reads (P4, P8 for the shape); a Mac check of identical EncodingBenchmark outputs stands in, as for E.

## 3. B1: the adapter conforms to `TurnActor`, with an empty machine

- `TransportAdapter` conforms to `TurnActor` directly, as `LiveLandTurns` does (a generic actor with a borrowed executor, P4). It stores `let core: TurnCore<AdapterMachine<State>>`, built in `init` with the production clock (`SystemTurnClock`, as the keeper's, `LiveLandTurns.swift:183`), and no mailbox (`Mail = Never`); its limits are the keeper core's.
- **`AdapterMachine<State>` is generic** (`@PlainData struct`, in its own file in `SwiftStateTreeTransport`), as the keeper's `KeeperModel<State>` is. B2's queries carry `State`-typed values (the state, `SyncTableBroadcastDiff<State>`, the typed tables), and a generic machine carries them with no type erasure or box. Rev 13 §2.2's reason for a non-generic machine (its stored state holds no `State`-typed value) still holds for the stored part and doesn't decide the type. P8 compiles the shape: a generic `@PlainData` machine with a `Query` carrying `State`, `SyncTableBroadcastDiff<State>?` and a non-`Sendable` tools class, on a `package` generic actor with a borrowed executor (pending: the cloud runs it before B1).
- Its `Input`, `Effect`, `Output`, `Key` and `Query` are empty in B1 except `Key.land`, which the machine's first step starts (B2's first query) and B5 ends.
- `perform` and `flush` are empty. No call site changes.
- **SwiftStateTurns, additive:** a public read of whether a core is inside a segment, `TurnCore.isInSegment` (today `inSegment` is `@usableFromInline` internal, TC:146), with a core test. §4.2's guard needs it from another module.
- **Access:** the conformance is on a `package` actor (E, #673), so the machine and its witnesses stay `package`: every `TurnMachine`/`TurnActor` requirement and every type they mention (P8). No public API besides the read above.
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
| `syncLagPolicy` | :387 | machine | set after init by `LandManager` (`LandManager.swift:654–656` → `setSyncLagPolicy`, TA:835–836): a setter query `.setLagPolicy` (N3) |
| `syncLagTimerInterval` | :411 | machine | a test setter (`setSyncLagTimerIntervalForTesting`, TA:3435): a setter query; read when each timer is armed, so a change applies to the next timer, as today |
| `syncEngine` (value part) | :413 | machine | the layout table travels in `CommitTools` (rev 13 §2.1–2.2); the commit calls only the `staged:` overloads (e.g. TA:4580–4585), so planning writes no engine storage (P5) |
| `syncPhaseCommits` | :685 | machine | the commit epoch; the standalone initial sync's behind-commit check moves into `.initialSyncCommit`'s answer |
| `syncFailedPlans` | :820 | machine | counted where a plan throws (TA:3955) |
| `syncStreamDetail` | :860 | machine | has a setter (`setSyncStreamDetail`, TA:231–233): a setter query |
| `keyScopeResetPending`, `broadcastKeysMayBeDefined` | :765, :771 | machine | not in rev 13's list |
| `carriedDirtyFields` | :776 | machine | |
| the sync-stream sets | :784–797 | machine | |
| `lastSyncFailureLog` | :823 | machine | an instant; reads `Turn.now` |
| `pendingEventManager` | :872 | machine | the settle's publish and release read it with `core.read` (§4.4) |
| `initialSyncsDroppedBehindCommit` | :674 | machine | counted in `.initialSyncCommit`'s answer, with the check above |
| `initialSyncsDroppedStale`, `initialSyncsDroppedLandFailed` | :670, :678 | actor | counted by the actor's re-checks before the query (TA:5453–5470) |
| `inTurnJoinFlips`, `eventsHeldForJoiningSessions` | :661, :687 | actor | counted per flip by `.flipped`'s `flush` (they count actor-owned joins) |
| `framesDroppedLandFailed` | :681 | actor | counted by the outbound enqueue (`TransportAdapter+Outbound.swift:39`), which stays the actor's |
| `heldEventOverflows` | :690 | actor | appended where held events are held (`holdOrDropEvent`, TA:4278–4286), which is `.eventHeld`'s `flush`; failed by actor code after the query returns (`failHeldEventOverflows`, TA:4299) |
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

The keeper's sync-only turn and its tick turn call `runSyncPhaseInTurn` synchronously inside the keeper core's step, through `callOut` (KD:160–162, LK:8036), on the shared executor (`TransportAdapter.unownedExecutor` is the keeper's, TA:127–131; `assumeIsolated`, LKT:104). In B2 `runSyncPhaseInTurnIsolated` builds the `MembershipView` and calls `nestedQuery(.syncPhase(read, events, view, tools))`; the answer runs rev 13's decision 5 (the event prepass with `PhaseScratch`, then the commit's steps 0–7) and returns the `InTurnSyncOutput` the keeper reads today, `keepsEvents` included.

**What that means for the two cores** (decision N1):
- **No trap.** Each core's step guards count its own borrows (TC:536, :639–640, :703–705), so a query on the adapter's core from inside the keeper core's step isn't refused by either (P2 by reading; P3 ran it).
- **The precondition: the adapter core is idle.** `TurnActor.query` runs the answer's segment before it returns only when the core isn't inside a segment (TAc:105–121): "Called from inside a batch …, it leaves when that batch drains, after the return." A write borrow traps instead. So the keeper sees the phase's flips, held events and closes in the same turn only if no adapter segment is running when the keeper's `callOut` queries. That is true when nothing runs the keeper synchronously from an adapter segment, which §4.2.1's table makes a rule.
- **The guard.** The three nested queries (the sync phase here, the settle §4.4, and the supersede's `.playerCleared` inside the keeper's in-step join, §4.3) go through one helper, `nestedQuery(_:)`. It checks `!core.isInSegment` (B1's read) and the borrow before it queries. A violation is counted (`nestedQueryViolations`) and ends the land with a `LandFailure` of the sentinel's kind, as the keeper's reentry sentinel does (LK:7720–7727), in every build: the query would answer with the outputs still queued, and the keeper's turn would go on without them.
- **Its test.** A B2 test opens an adapter batch (a test seam in `flush` that runs the keeper's sync turn synchronously) and checks that the guard counts one violation, ends the land, and that the flips the phase made reach the actor in the batch's drain, not before the return. A mutant that drops the guard must fail the test (the keeper reports joins still awaiting sync). P3 covered the idle branch only.
- **Effects and timers the answer files** start from inside the keeper's step. They act only after the keeper's step yields the executor (a `perform` runs in its own task; a timer's sleeper wakes later), and the answer installs no hold that suspends anything. P3 (c) and (d): a request and a timer filed by a nested answer run, and their inputs come back to the inner core after the outer step. P3's timer ran on the test clock; B2's lag-timer test is the first to arm a real sleeper this way.

Rejected: answering a value and applying the outputs after the keeper's turn. Rev 13 §3.2 ("Bridges") says why: the keeper reads the phase's effects (flips, `keepsEvents`, `hasJoinsAwaitingSync`) in the same turn.

#### 4.2.1 Cross-core calls on B2's paths (decision N6)

The keeper's reentry sentinel refuses only calls made while a keeper turn body runs (`bodyDepth`). `sendNoted` and `post` aren't refused: they queue, or step an idle keeper at once (`submitSyncStream`, KO:614–617, "the `.syncStreamDraft` input, which steps now when no step or batch runs"). So `reentryViolations == 0` can't show that a call is absent, and the rule needs its own table and witnesses.

**The rule:** no answer and no `flush` calls the keeper. Keeper calls run either in actor code after the query returned (the adapter core idle again, the keeper's step not running), or in a `perform` (its own task, after the step).

| Call | Today | Where it may run in B2 | Visible to the keeper | Witness |
|---|---|---|---|---|
| `recordsSyncStream` read (`keeper.assumeIsolated`, TA:4013) | in the commit | actor code, into the view | now (a fixed read during the land's life) | lint count (§2) |
| `submitSyncStream`, a standalone initial sync's `.legacyCycle` drafts (TA:4041) | in the commit's `defer`: steps an idle keeper at once | `.initialSyncCommit`'s answer returns the drafts; the actor submits them right after the query returns, in the same segment | at that submit, before any other adapter segment runs: commit order stays stream order | a test with a standalone firstSync followed by an in-turn phase: the recorded stream lists the firstSync's entries first |
| `submitSyncStream`, a disconnect's or a no-sink supersede's clear (TA:4179) | in the clear: steps an idle keeper | `.playerCleared`'s answer returns the draft; the actor submits it after the query returns. In the keeper's in-step join the clear goes to the sink, as today (`SyncStreamClearSink`, TA:4183) | at that submit | the disconnect-clear stream test, plus a mutant that submits from `flush` (the order witness below fails) |
| `notePendingFailure` (the #732 `LandFailureMailbox`) and `submitNotedFailure` (`sendNoted(.landFailure)`), through `failOutsideTurn` (TA:5879–5890) | after an out-of-phase event loses its frame (TA:2934) and after a firstSync fails (TA:5508) | the answers of `.mergedEvent` and `.initialSyncCommit` return the failure; the actor runs `closeAndNoteOutsideTurn` in the same segment, right after the query, then awaits the submit, as today | the note at once (the keeper's next step ends the land first); the wake at the submit | `ClosedGatePendingFailureTests`' event and firstSync cases unchanged; the gate-close census (§2) |
| an in-turn phase's failure | returned as `.landFailed` (TA:3058–3066, :3113–3121) | unchanged: the answer returns it in `InTurnSyncOutput` | in the same keeper turn | the in-turn failure tests unchanged |
| `syncTurnTicket`, `syncTurnNow` (the repair, the lag sync, TA:3391–3395, :3701–3706) | in background `Task`s | each in its own `perform`, one call per request (§4.5) | as an entry of the keeper, after the adapter's step | §4.5's step tests |
| `hasPeriodicSync` | `keeper.hasPeriodicSync` reads | `Behavior` | fixed | none needed |
| the lag close (TA:3920–3924), the inbound drains (`startInboundDrain`), the join waiters' resume | from the commit or its `flush`: a `Task`, a continuation | `flush` (each starts a task or resumes a continuation; none calls the keeper synchronously) | after the step, in their own tasks | the order witness below |

**The order witness.** A debug probe on the keeper's core counts the steps it ran while an adapter segment was open (the keeper's step entry reads the adapter's `isInSegment` through a test hook). B2's suite asserts it stays zero across tests that exercise every row of the table; the mutant that moves a submit into `flush` makes it one. With the sentinel this catches both directions: a keeper step inside an adapter segment (this witness) and an adapter call into a keeper body (the sentinel).

#### 4.2.2 The flip is marked before publication (decision N5)

Today the commit marks each flipped attempt (`joining.inTurn?.attemptEnd?.markFlipped()`, TA:4447–4449) before it enqueues the frames (TA:4482): "once the client holds it, the router must already answer a second join as joined (#867)". In B2 the commit, and its enqueue, run in the answer, and the joins stay the actor's. So the view carries each flipping joiner's `JoinAttemptEnd` (a lock-backed `@unchecked Sendable` class, `JoinTimeout.swift:131`, :143), and the answer calls `markFlipped()` on it before it enqueues, in today's order. The rest of the flip (the join waiter's resume, `inTurnJoinFlips`, the held-events count, the test capture) stays `.flipped`'s `flush`, which runs before the query returns. Nothing outside the adapter observes those before the writer's consumer does.

Witnesses: #867's test, `joinAfterResponseBeforeRouterFlip` (`HandshakeFrameLimitTests.swift:703`), unchanged; and a counter at the enqueue, `joinResponsesBeforeFlip`, which counts JoinResponse frames enqueued for an attempt not yet marked flipped. B2's join tests assert it stays zero; a mutant that marks in `flush` makes it non-zero deterministically (the timing test alone could pass by luck).

Rejected: holding the frames until `flush` (an output `.publish(frames)` after `.flipped`). It keeps the order too, but moves the gate check and the enqueue out of the commit, which the gate-close census and rev 13's decision 5 place in it.

### 4.3 Bridges

Rev 13 §3.2's two bridge lists hold, minus the legacy cycle:
- **Outputs, machine to actor:** `.flipped(session, attempt)`, `.drainsStarted(sessions)`, `.initialSyncCommitted(session)`, `.initialSyncFollowUp`, `.eventHeld`, `.joiningEventsDropped`, `.joinFailed(session, .eventOverflow, dropped:)`, `.ceilingDropped`, `.syncDeferredByFreeze`, `.lagClose(session, generation, code)`, plus `.lagViewNeeded` (§4.5). Emission and flush order as rev 13's decision 5. No output's `flush` calls the keeper (§4.2.1).
- **Queries, actor to machine,** each at today's call site in the same segment: `.sessionEnded(session)` (disconnect, TA:1356, before any await), `.ticketRenewed(session)` (rebind, TA:1691), `.playerCleared(player, outsideTurn:)` (disconnect after `keeper.leave`, TA:1401–1403; supersede, TA:2066–2068), `.teardown` (TA:1730), `.ack(session, seq)` (`onSyncAck`, TA:3508), `.mergedEvent(…)` (`sendEvent` out of phase, TA:2926), `.immediateEvent(sessions)` (rev 13's out-of-phase immediate send), and the setters `.setLagPolicy`, `.setLagTimerInterval`, `.setSyncStreamDetail` (§4.1). An answer that carries keeper work back (drafts, a failure) hands it to the actor code that made the query (§4.2.1).

The supersede's `.playerCleared` runs inside the keeper's in-step join (`admitJoiningSessionInStep`, LKT:43, → `admitJoining` → `supersedeSessions`, TA:1837, :2037), so it is a nested query and goes through `nestedQuery` (§4.2). The others are queries from actor code outside any adapter step.

### 4.4 The settle, the initial sync and `syncNow`

- **The settle** (decision N2): `runSettlePhaseInTurnIsolated` (TA:6591) calls `nestedQuery(.settleCommit(read, settle, view, tools))`, the same nested shape and guard as §4.2. The empty-land copy and the generation fence (`InTurnSettle.generation`) move into the answer in today's order. `debugFreezeKeepsEventsUnsent` (TA:6643–6645) isn't read in the settle's phase today: it is read at the publish (TA:6555) and at the release (TA:6665), after suspensions, so whichever runs sees the events still queued. B2 keeps both reads where they are, fresh, each as `core.read { $0.pendingEventManager.hasAnyEvents } && !hasPeriodicSync`; no value captured by the settle stands in for them. The freeze's control (count, generation, `deferredSyncNow`, the resumes) stays on the actor until B5; `.syncDeferredByFreeze` is its only bridge from the commit. Rev 13's decision 2 is superseded.
- **The standalone initial sync** (`_syncStateForNewPlayer`, TA:5425) keeps rev 13's `.initialSyncCommit` query, called from actor code outside any step after its awaits and the actor's re-checks (the ticket and membership, TA:5448–5459; the closed gate, TA:5462–5470). The behind-commit check (TA:5480–5490) moves into the answer, which reads `syncPhaseCommits` there. The answer returns the drafts and any failure to the actor (§4.2.1). Its behind-commit follow-up is §4.5's repair.
- **`syncNow`** (TA+Sync.swift:6 → TA:3320) and `syncNowReportingOutcome` stay as they are: they request a keeper sync-only turn and await it (`keeper.syncTurnNow`), and that turn's phase is §4.2's query. No machine input. (`syncBroadcastOnly` has no public entry left; its witness goes with K2-3's step 5, P6.)

### 4.5 Follow-ups and the lag timer: one external act per request (decision N7)

Today both are adapter `Task`s (P5): `startBackgroundSync` (TA:3326) for the repair and the lag sync, and a looping `Task` with `safeTaskSleep` for the lag timer (TA:3527–3537). On the core, every act on the keeper after an await is its own request, filed by a step that re-validated what the act depends on, and its completion comes back as an input (Elm's `Cmd`/`Msg`, gen_server). A worker never does two acts with an await between them, because ending a key doesn't take back a call a worker already made.

**The repair** (`startDelayedFollowUpSync`, TA:3387: ticket, sleep 100 ms, hold `.failedPlanFollowUp`, `syncTurnNow(.behindCommitRepair, ticket:)`):
1. The answer's `.initialSyncFollowUp` starts key `.followUp(n)` and files `.repairTicket` under it. `perform`: `syncTurnTicket(via:)`, nothing else.
2. Its completion's step: a nil ticket ends the key (no turn, as today). Otherwise it arms a timer `.after(syncFailedPlanFollowUpDelay)` on the key with the ticket. The ticket is taken before the delay, as today (TA:3389–3391, N4).
3. The timer's step files `.repairHold(ticket)`. `perform`: `holds.at(.failedPlanFollowUp)` only.
4. Its completion's step files `.repairSync(ticket)`. `perform`: `syncTurnNow(.behindCommitRepair, ticket:)` only. Its completion ends the key.

Today's repair has no re-check after its hold: the ticket is its fence, and the keeper refuses a stale one. Steps 3 and 4 keep that: the step between them re-validates only that the key is live (the core drops a completion whose key ended).

**The lag timer** (TA:3518–3537, 3644–3684). The `.lagTimer` key's generation is today's `syncLagTimerEpoch`:
- **Start** (`startSyncLagTimerIfNeeded`): a commit that starts tracking with no timer armed and the policy's decisions on starts `.lagTimer` (a new generation, as today's `epoch += 1`) and arms its timer `.after(lagTimerInterval)`, the interval read now.
- **A wake** emits `.lagViewNeeded`; the actor's `flush` builds the view (`endedSessions`, the writer's `isFinished`) and calls `core.query(.lagTick(view))` (a query from `flush` is allowed between steps, TAc:105–115; it answers in place). The answer decides closes (`.lagClose`) and whether to sync, then re-arms the timer, unless `syncLag` is empty or the writer finished.
- **The natural stop** (TA:3655–3658: `syncLag` empty or the writer finished) arms no timer and leaves the key live, as today it clears `syncLagTimer` and leaves the epoch. A lag sync in flight stays current. The next start begins a new generation.
- **The explicit stop** (`stopSyncLagTimer`, TA:3644–3648, called at teardown, LKT:143) ends the key, as today's epoch bump: every request in flight under it is abandoned and its completion dropped.

**The lag sync** (`runSyncLagTimerSync`, TA:3692–3707: epoch check, ticket, hold, epoch check, `syncTurnNow`):
1. `.lagTick`'s answer, when it wants a sync, the land has no periodic sync and `lagSyncRequestedGeneration != generation`, sets that field and files `.lagTicket` under `.lagTimer`. `perform`: `syncTurnTicket(via:)` only. Today's first fence, "a stale callback takes no ticket", is the filing step's own check: a stale generation can't file.
2. Its completion's step (the key still at that generation, else dropped) files `.lagHold(ticket)`. `perform`: `holds.at(.syncLagTimerSync)` only.
3. Its completion's step, today's second fence ("the timer restarted meanwhile"), is the core's generation check again; a nil ticket ends here. It files `.lagSync(ticket)`. `perform`: `syncTurnNow(.lagTimer, ticket:)` only.
4. Its completion's step, and `handleAbandoned` for a request abandoned with its key, clear `lagSyncRequestedGeneration` if it still names this generation and lower `lagSyncsInFlight[generation]`.

"One in flight per generation, another after it retires" is today's rule: `syncLagTimerSyncRequestedEpoch` is set at the request and cleared when the callback ends (TA:3693–3696), and a pass of a newer epoch requests even while an older one runs. B2 keeps it with the field above.

| Today | B2 | D7 scheduling | Exits (D1) |
|---|---|---|---|
| Behind-commit repair | four requests and a timer on `.followUp(n)` | `.after(100 ms)`, today's delay | nil ticket: key ends, no turn; land end: `.land`'s `endAll` abandons it; a stale ticket is the keeper's to refuse |
| Lag timer | a timer on `.lagTimer`, re-armed per wake | `.after(interval)` | natural stop: no re-arm, key stays; explicit stop: key ends; land end: `endAll` |
| Lag sync | three requests under `.lagTimer`, one act each | `.now` (filed in the step) | a new generation or the explicit stop: dropped or abandoned, retired in step 4; nil ticket: no turn |

### 4.6 Holds and test waits

Rev 13 §3.2's hold list, minus the legacy driver's: `failedPlanFollowUp` and `syncLagTimerSync` become their own requests' `perform`s (§4.5); `syncLagClose` and `syncLagClosed` stay on the close `Task` (TA:3920–3924); `initialSync` and `initialSyncAfterRead` stay on the actor's path. A timer test steps the test clock and waits for the timer step's apply milestone.

**The quiescence wait.** `waitForQuiescence([.followUps, .requests, .timers])` would count the lag timer, which re-arms while any session is tracked, so on a tracked land it never returns. Today's wait (`waitForSyncQuiescenceForTesting`, `TransportAdapter+Outbound.swift:215–232`, and `waitForBackgroundSyncsForTesting`, TA:3342) waits for `backgroundSyncTasks`, never for the timer. B2's wait is a barrier wait on the adapter's core (#953's pattern), `.backgroundIdle`, released by the first step that leaves no `.followUp` key live and no lag sync in flight (`lagSyncsInFlight` empty); the outbound loop around it stays as today. The per-generation milestone (`waitForSyncLagTimerSyncsForTesting(epoch:)`, TA:3730) becomes the key `.lagSyncRetired(generation)`, released when that generation's count reaches zero. Both are test waits in the machine's barrier, `.cancelsCall`, so a test's bound withdraws them. The keeper's requested-turn wait follows, as today (TA:3348–3349).

## 5. Decisions

**N1: the commit query runs nested in the keeper's step, with its precondition guarded.** §4.2. P3 verified the idle branch (no trap, the flush before the return, the request and timer). The precondition, the adapter core idle at the query, is checked by `nestedQuery`'s guard at all three nested sites and tested on its violating branch. *Recommended.* The alternative (a deferred apply) loses the in-turn reads.

**N2: the settle's commit is a nested query too.** §4.4. *Recommended.* Keeping it actor code until B5 would leave the commit's state written from two places in B2.

**N3 (revised): configuration that changes after `init` is machine state with setter queries; only what is fixed goes in `Behavior`.** §4.1. Rev 14's "fixed configuration in `Behavior`" was wrong: `TurnCore.behavior` is a `let`, and `LandManager` sets the lag policy after the adapter's `init` (`LandManager.swift:654–656`). *Recommended:* setter queries, so `LandManager`'s order doesn't change. The alternative, passing the policy to `init` and reordering `LandManager`, moves a call site outside B2's files. Tools stay in the query value: `perPlayerTables` and the broadcast tables are non-`Sendable` classes.

**N4: the repair keeps "ticket before delay".** §4.5. *Recommended:* the ticket's request completes before the timer is armed, so a repair armed under an older binding still retires without a turn, as the comment at TA:3389 requires.

**N5: the flip is marked in the answer, before the enqueue.** §4.2.2. *Recommended:* today's order with the attempt's own object; the rest of the flip stays a `flush` output.

**N6: no keeper call from an answer or a `flush`.** §4.2.1. *Recommended:* keeper work an answer finds goes back in its return value to the actor code that queried, or into a `perform`. It keeps the adapter core idle whenever the keeper steps (N1's precondition) and keeps commit order as stream order.

**N7: one external act per request.** §4.5. *Recommended:* ticket, hold and turn are separate requests, each filed by a step that re-validated the key's generation.

## 6. #954's design inputs (D1–D18)

| ID | B1/B2's answer |
|---|---|
| D1 | **Handled, §4.5:** each async link (repair ticket, repair hold, repair sync, lag ticket, lag hold, lag sync) is a request under a key with the core's generation; every exit is listed in §4.5's table, and a request abandoned with its key is retired in `handleAbandoned`. |
| D2 | **Not applicable:** B2 adds no long flow; the repair and the lag sync are steps on one key each, with no phase beyond the key's generation. |
| D3, D4 | **Not applicable:** the machine uses the core's plain API, not #954's flow syntax. |
| D5, D6 | **Not applicable:** no join path moves (B3). |
| D7 | **Handled, §4.5:** `.after(100 ms)` for the repair, `.after(interval)` for the lag timer, `.now` for the lag sync's requests; no polling re-check. |
| D8 | **Handled, §4.2 and §4.5:** a nested answer's segment arms sleepers and launches workers synchronously inside the keeper's step. They act only after the keeper's step yields the executor, and the answer installs no hold that suspends. B2 adds no `continueBatch`, `.afterBatch`, due-now timer or self-fed mail, and doesn't rely on the launch budget (#1074). |
| D9 | **Not applicable:** no budget policy changes. |
| D10 | **Handled as a test:** (a) a ready joiner left out of `plan.flips` (`joinFlipBudgetForTesting`) must not re-arm every phase: `hasJoinsAwaitingSync` (TA:2010) stays actor-owned in B2, and B2 adds a test that the keeper's join-sync turns stop; (b) on main, `keepsEvents` is always false after a committed phase (P7, run and read), so the keeper's kept-events turn is unreachable from this adapter. B2 computes `keepsEvents` the same way in the answer and keeps the port condition, with a test that pins it false after a committed merged phase for every target shape. Removing the port condition and the keeper's `.keptEvents` turn is a separate change, filed as an issue once this plan is GO: it changes the keeper and its fakes, not the adapter. |
| D11 | **Handled:** the machine's steps are tested by name against a built state with the test clock (the turn core's test pattern, `Tests/SwiftStateTurnsTests`); each query and each output gets its witness row from rev 13's decision 5 list; §4.2's guard and §4.2.1's order witness are test support designed with the API. |
| D12 | **Handled:** B2's new tests run on one CPU (the strict pool) as well as CI's default (#1077's method). |
| D13 | **Handled, §4.6:** B2's test waits are barrier waits on the adapter's core, not hand-rolled waiter tables. |
| D14 | **Not applicable:** replay doesn't reach the adapter (it runs headless keepers, no transport). |
| D15 | **Handled, two exceptions named.** (1) #732's `LandFailureMailbox` stands in for the core's mailbox: B2's out-of-phase failures (an event that loses its frame, a firstSync that fails) keep it, through `closeAndNoteOutsideTurn` and `submitNotedFailure`, called by actor code right after the query returns (§4.2.1); in-turn failures stay on the returned `.landFailed`. It goes when #700 gives the keeper's core a mailbox. (2) The freeze drain (#129): the settle's commit moves into the answer (N2), while the freeze's control (`debugFreezeState`, the generation re-checks after its awaits) stays on the actor until B5 moves it. The join/leave resolvers' exception and #387 aren't on B2's paths. |
| D16 | **Handled, §4.5:** the lag timer re-arms through a timer wake, which suspends; the lag sync's requests are filed one per step, each after a completion. |
| D17 | **Handled:** the port conditions the keeper reads after the phase are `keepsEvents` (always false after a commit, D10 (b)) and `hasJoinsAwaitingSync` (cleared by the flip or the join's end). The fakes: `JoinsAwaitingTransport` (`KeeperCorePathTests.swift:81`) clears its wait at the next committed phase and counts the phases that cleared it (`clearingPhases`), as the adapter clears by flipping; `KeepsEventsTransport` (`KeeperCorePathTests.swift:2238`) never clears, on purpose, and ends its chain at `phaseBound` (10 000), so the keeper's side of a port that keeps is pinned. |
| D18 | **Handled, §4.2 and §4.2.1:** the three nested sites state the idle precondition and assert it (`nestedQuery`'s guard, counted and fatal to the land, tested on the violating branch); every cross-core call, queued sends (`sendNoted` through `submitSyncStream` and `submitNotedFailure`) included, is in §4.2.1's table with where it may run and when it is visible; the order witness counts keeper steps run inside an adapter segment, besides the reentry sentinel. |

## 7. Order and overlap

- **K2-3 (#700) first.** It collapses the path rows in the adapter's sync test files B2 rewrites, deletes the `.transportAndSink` witnesses in LKT (`syncNowFromTransport`, `syncBroadcastOnlyFromTransport`, step 5), and moves the golden harness onto the core (the maintainer, 2026-12-05). B1 lands after K2-3 too (decided 2026-12-05): it touches the same adapter files, its gate needs the harness on the core, and the flow keeps no stacked chains.
- **#953's finish** (the keeper's waits on the barrier, its own plan) touches the keeper's model, not the adapter. §4.6's test waits use the barrier as it is today.
- **#1040** (keyed state re-read after an await) is B3's: its sites are membership, join and inbound. No overlap with B1/B2 (comment on #1040, 2026-12-05).
- **#387** (server-originated inputs) isn't needed: the adapter's results come back as its own core's inputs.
- **Rev 13's B3–B6 outlines** read B2 as written there. B3's plan is checked against this one (the repair's key, the lag view, the nested-query rule and N6 for membership queries).

## 8. Risks

- **A nested case P3 didn't cover isn't clean** (the supersede's nesting, several answer kinds in one step, a real sleeper timer). `nestedQuery`'s guard turns a violation into a land failure in tests. If one is found, N1 changes: the commit's outputs go to an adapter field the keeper's turn reads after `callOut`, and the actor applies them in its own next segment. Stop and revise before code.
- **A keeper call hidden in a flush path, or a keeper step inside an adapter segment.** The sentinel catches the first in tests, the order witness (§4.2.1) the second.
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
  So, with the inner core idle: (a) no trap across the two cores, (b) the inner core's outputs are flushed before `query` returns, (c) the answer's request ran and its completion came back as an inner input, after the outer step, (d) the answer's timer fired, on the test clock. **What P3 doesn't cover**, each a B2 test: the `inSegment` branch (§4.2's guard test); the cross-core calls (§4.2.1; the probe has no `callOut`); the supersede's nesting; answers of more than one kind in one step; a real sleeper `Task` for the timer.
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

  Output line: `P8 answer=1 stamp=Optional(7) flushedNow=1 tools=["commit 1"] policy=500`. The fixes before it ran were access levels in the probe only. They give B1 a rule: when the actor is `package`, every `TurnMachine`/`TurnActor` requirement (`Input`, `Effect`, `Key`, `Query`, `Answer`, `Output`, `Reply`, `handle`, `answer`, `inputPolicy`, `core`, `perform`, `flush`) and every type they mention (the tools class, the lag policy) is `package` too (§3, Access). Not exercised: a non-nil diff value, and `isInSegment`, which B1 adds.
- **P9 (verified, read): the cross-core calls of §4.2.1.** The keeper calls on B2's paths at 3c728337, by `grep -n 'keeper[.?]'` over TA:2900–5560 and the failure helpers: TA:3322 and :3375 (`syncTurnNow`, `syncNow`'s path, unchanged), :3391/:3395 and :3701/:3706 (the workers' `syncTurnTicket`/`syncTurnNow`), :3675 and :5488 (`hasPeriodicSync`), :4013, :4041, :4179 (the three `assumeIsolated`), :5444 (`currentStateLocated`, the initial sync's read, actor code before the query), and `closeAndNoteOutsideTurn`'s `keeper.notePendingFailure` (TA:5890) under `failOutsideTurn` (TA:5879–5882), reached from TA:2934 and :5508. `submitSyncStream` steps now when nothing runs (KO:610–617: "the `.syncStreamDraft` input, which steps now when no step or batch runs").

## Questions

None open. (B1's order was asked in the first draft and is decided in §7.)
