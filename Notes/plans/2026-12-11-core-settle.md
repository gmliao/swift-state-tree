# A test harness's settle in the turn core, not in harness counters (#1154)

**Status:** rev 2 (2026-12-12): D3 as built in PR 2 (#1361), a deviation Review agreed before coding; see D3's note. Rev 1 answers Review's round on rev 0 (NOT GO, review 6301791867): MF1 parks by worker identity (P6); MF2 a settle check with its own outcome (P5); MF3 the keeper's intake signal instead of a ticket (P7), and the reply-fixed gap (P8); MF4 the stepper on `keeper.stepTicks` and PR 2's census of counter readers (§4); the shoulds in D1, D2 and §3. Rev 0's P1–P4 stay as the record of the first prototype; P1's scalar credit and P3's ticket are superseded by D2 and D3 below. Rev 0: read at origin/main `e8aeb23d`. The 12-08 design spike (issue #1154's comments) set the direction. Its prototype (`SettleObserver.swift`) is gone, so each claim this plan relies on is re-probed here (P0, P1, P3, P4).

## 1. What is there (at `e8aeb23d`)

KM is `Sources/SwiftStateTree/Runtime/KeeperMachine.swift`, KO `KeeperOwner.swift`, KTH `Sources/SwiftStateTreeTesting/KeeperTestHarness.swift`, TA `Sources/SwiftStateTurns/TurnActor.swift`.

### 1.1 The keeper's harness state

- Inputs: `KeeperTestWait.settled(joinsBegun:)` (KM:100) and `.harnessNote(KeeperHarnessNote)` (KM:103), with notes `.heldRuns(delta)` and `.joinNotTaken` (KM:116–128).
- Counters in the side store's test hooks: `harnessJoinsArrived` (bumped on every `.join` input, KM:911), `harnessJoinsFinished` (KM:3393, at the join's reply), `harnessHeldRuns` (moved only by the harness's notes).
- The predicate `isSettled(joinsBegun:arrived:drainScheduled:syncWork:effects:held:teardownPending:)` (KM:1395): `arrived >= joinsBegun && !drainScheduled && syncWork == 0 && effects - held == 0 && !teardownPending`, with `effects = turn.untrackedEffectsInFlight + flows.inFlight.count`. A frozen keeper answers `.frozen` first; an ended core answers `.ended` (KM:1336).
- Where it is answered: `awaitTest` (KM:1325), `answerTestWaits` after each step and in `handleAbandoned` (KM:1316, KM:1406).
- KO: `noteJoinNotTakenForHarness` (KO:456), `settleForHarness` (KO:470), `standingForHarness` (KO:493).

### 1.2 The harness side

- KTH counts `joinsBegun` itself and compares with the keeper's `joinsArrived` after a settle to refuse a join it didn't begin (KTH:124–131): the "a direct join stands in for the harness's" gap the spike named.
- A hold: `park` enrols the run in the arming, then `noteHeldRuns(1)` in a keeper step, then waits on the gate; `release` notes `-n` before opening the gate (KTH:353–380). `deinit` opens the gates without the `-n` note: #1154's third comment (a dropped harness leaves `heldRuns` at 1; `KeeperTestHarnessTests.droppedHarnessLetsRunsGoOnATickLand` works around it by hand).
- `reply(of:)` reads `joinsFinished` because the keeper has no per-join ticket (KTH:205).
- `Tests/SwiftStateTreeTestSupport/JoinTickStepper.swift` drives `settle(joinsBegun:)` directly from the arrival and finish counts; about ten test files use it or `joinSteppingTicksOnTickLand`.

### 1.3 The turn core today

- `waitForQuiescence(kinds:key:atMost:)` (TA:~915) with `quiescenceWaiters`, checked in `settleQuiescence` after a step (TA:1091) and at the driver's idle exit (TA:480). It reads `rt.pendingCount` only: no model predicate, no parked-run credit.
- `rt.untrackedEffects` (Runtime.swift:176) is the count a keeper's settle subtracts `held` from.
- `FlowHarness` (SwiftStateTurnsTesting) counts its own hand-offs (timers, timed waits) for its settle (FlowHarness.swift:213–252).

### 1.4 What #1097 and #700 left

Both are closed. Neither shipped the spike's prerequisite pieces: no per-attempt join ticket that a settle can acknowledge (the counters remain), and the keeper's settle is still a keeper test wait, not a core-owned waiter. This plan covers all three of the spike's steps.

## 2. The design

- **D1. A settle wait of its own, answered in one check** (MF2, P5). `TurnActor.waitForSettle(_ check:)` is a `package` entry. Its waiters are kept apart from the quiescence waiters. The public `waitForQuiescence` keeps its semantics: no parked credit and no new wake on its waiters (Review's should; `KeeperTestPort.flowCallersWaiting` reads it unchanged). The check is the machine's closure over a `TurnSettleView`: the machine, the core's live keys, the untracked effects in flight, and the parked workers. It returns the whole answer in one read, or nil to keep waiting. The keeper's check, in order:
  1. `.ended` when `.land` isn't live;
  2. `.frozen` when `debugFrozen`, even with work in flight;
  3. `.settled` when all of these hold: no input drain is scheduled, no sync work is requested, no untracked effect is in flight unparked, no flow request (`flows.inFlight`, the term rev 0 left out) is in flight unparked, and no teardown is pending.

  The answer is computed and resumed in the same segment, at registration and at each re-check, so no second actor call reads a later state. Re-checks run at each segment's end, at an untracked worker's nil return, at each park and release, and in `leaveStep` for a step that left `rt.dirty` false. That last one is a waiter-only re-check: no segment runs and no release budget is spent (Review's should on rev 0's `enterStep` dirty mark). With no settle waiter registered, each site pays one `isEmpty` load.
  - Mail and continuation terms: none in this plan. The keeper declares no mail (#700's `landFailure` mail will be its first), so the terms would be inert, and Review's second track found gaps in them (a continuation that took its follow-ups into a local array; a replaying core never drains its physical mailbox). A machine with mail adds them, with those two rows red first. Rev 0's P4 stays as evidence for the mail term only.
- **D2. Parked workers by identity** (MF1, P6). A worker held on a test gate parks through `parkWorker(_ key: TurnParkKey, owner:)`. A flow request's worker passes `.filing(seam.filing)` (the flow's own per-filing identity, `FlowSeam.filing`); an untracked run passes `.untracked(run)`. The park, the waiters' re-check and the continuation happen in one entry. `releaseParked(key)` retires the park, then resumes the worker, in one entry. A release that arrives before its park is kept, and the park returns at once.
  - The credit is per worker, not a scalar (Dijkstra–Scholten: each held worker carries its own credit). The keeper's check counts a flow request as unparked when its filing isn't parked, and an untracked effect against the parked untracked runs.
  - A supersede that retires the request of a held worker removes it from `flows.inFlight`. Nothing is left to subtract, and the parked entry is retired when the worker is released (P6: filing 1 stays parked, only filing 2's request is in flight, and the land settles).
  - The dropped-harness leak (#1154's third comment) and its enrolment race (Review's should): `releaseOwner(owner)` is sticky. It releases every worker the owner parked, and any park for that owner afterwards returns at once. The harness's `deinit` calls it.
  - Replaces `harnessHeldRuns`, `KeeperHarnessNote.heldRuns`, `noteHeldRuns`, and the harness's own `HarnessGate` per arming.
- **D3. Join arrival by the keeper's intake signal** (MF3, P7, P8). No ticket and no keeper input. The harness begins each join through `LandKeeper.makeJoin` and keeps its `KeeperJoinHandle`. Before it registers the core settle, it awaits every open call's `waitForIntake()`, bounded by its hang bound. The keeper fires the intake in the `.join` step that gives the join its place (KM ~:3552). `makeJoin`'s task also fires it in a `defer` on every return and throw (LandKeeper ~:1584), so a refusal before intake fires it too (P7: a failed initialization fires it, and the settle answers `.ended`).
  - **As built in PR 2 (rev 2, a deviation from the paragraph above, agreed with Review before coding).** The intake handle doesn't reach the adapter-attached form (#1319 §3.2): there the keeper's join is made inside `adapter.performJoin`, in the adapter's membership queue, and the harness holds no `KeeperJoinHandle`. So the keeper marks a join by its session through two synchronous seams on `KeeperHarnessSeams`; the harness refuses a second join on one session for its whole life. `joinTaken(session)` is called in the `.join` step beside the intake signal (`joinFlowBegin`), and at the three refusals before intake. `joinReplied(session)` is called where the step that fixes the reply prunes the join's row (`pruneJoinRows`), and at those refusals (P8's mark). Neither awaits, sends an input or keeps a counter, and both are nil with no harness attached. The harness's settle first waits, for each begun join, until it is marked taken or its task has ended. A join made on the keeper directly carries no mark and is waited for as work in flight.
  - **The task-end condition (rev 2).** A join's task ending counts as its arrival only if the task can't end between handing the join over and the keeper taking it. Read at `cc5bda14`: in `TransportAdapter.admitJoin` the keeper's join is made synchronously inside the start's act (`joinStartAct` → `makeJoinStart` → `makeJoin`), and the caller then awaits `completion.value`. Every early return (the reserved-ID throw, `attemptEnd.isEnded`, the lane deadline, a refused or stale start) comes before any keeper join exists. PR 2 pins both sides: `adapterJoinSettleWaitsForItsIntake` (with no `joinTaken` mark the settle hangs) and `adapterRefusalBeforeTheKeeperEndsTheWait` (an adapter refusal before the keeper ends the wait).
  - Removed: `harnessJoinsArrived`, `.joinNotTaken` and `noteJoinNotTakenForHarness`, `settled(joinsBegun:)`, and the harness's `arrived <= begun` compare. Rev 0's refusal matrix goes too: `.queueFull` and `.withdrawn` have no producer for a keeper `.join` (Review).
  - **The reply is fixed in the keeper's step, not at the call's end** (P8). A settle can answer `settled` after the keeper replied and before the call's task ran its `defer`: P8 shows `settled` with the call not yet ended. `reply(of:)` would then step one more tick. So the call carries a per-call mark, set in the segment that publishes its reply, beside `inserted` (a `replied` reference on `KeeperJoinCall` that `makeJoin` takes). `reply(of:)` reads that mark at each settle. That this mark closes P8's gap is an assumption until PR 2's red-first row (P8's case with the mark).
  - `harnessJoinsFinished` goes; `reply(of:)` no longer counts finished joins.
  - `foreignJoinIsRefused` changes on purpose. With no count, a join the test made on the keeper directly is just work in flight, and the settle waits for it like any other: the harness can't name it. The row becomes "a direct join is waited for, not refused" (P3's count-keyed answer was the bug the rename removes).
- **Out (stated limit):** a land's own unstructured `Task` that submits a server input later (#1151 round-2 probe) stays outside until #387.

## 3. Questions

- Q1. Closed by MF3: no ticket. The intake signal is the arrival.
- Q2. Closed (Review): `FlowHarness` keeps its own counts in this plan (its hand-offs tell timed waits and host input turns apart); it moves later, if at all.
- Q3. Closed (MF4): `joinSteppingTicks` and `joinSteppingTicksOnTickLand` are re-implemented on `keeper.stepTicks(until:)`, the counter-free stepper F1 added and F2 (#1339) makes the only one (`LiveLandTurns.stepTicks`, `joinsAwaitingTick`, which with F2 also counts a leave that a join is parked behind). The 59 call sites stay as they are and need no identity. `JoinTickStepper`'s own users move to it too (§4).

## 4. PR 2's census: every reader of the counters and the count-keyed settle

At `e8aeb23d`. A worker's census matches it: 3 counters; 16 `settle(joinsBegun:)` callers, 2 of them in Sources. Each reader gets a named replacement:

| Reader | Where | Replacement |
|---|---|---|
| `KeeperTestHarness.settle` | SwiftStateTreeTesting, KTH:125 | D1's settle after D3's intake waits |
| `KeeperTestHarness.park`/`release`/`deinit` | KTH:356, :376, :112 | D2's `parkWorker`/`releaseParked`/`releaseOwner` |
| `KeeperTestHarness.reply(of:)` | KTH:205 | D3's per-call `replied` mark |
| `DeterminismCheck` | SwiftStateTreeTesting ~:288, :320 (F2 changes :288) | `keeper.stepTicks(until:)` for its joins; D1's settle where it waits for rest. Rebased on F2 |
| `DiffRunner` | ~:667, :767 (F2 changes it) | as `DeterminismCheck`, rebased on F2 |
| `JoinTickStepper`, `joinSteppingTicks(OnTickLand)` | Tests/SwiftStateTreeTestSupport | `keeper.stepTicks(until:)` |
| direct `settle(joinsBegun:)` | JoinTakeoverStep6Tests, RejoinHoldsPlaceTests, KeeperCoreDifferentialTests, EmptyRoomTimerJoinInFlightTests, InTurnSyncFoldReportTests, HybridEventFrameGoldenTests | `keeper.stepTicks(until:)` where they step a join's tick; a package `settle()` on the test port (D1's check) where they wait for rest |
| `noteHeldRuns` crediting its own gate | ActionJobTests, ResolverDeliveryTests, RejoinHoldsPlaceTests, KeeperTestHarnessTests :386/:404/:453 (the cancelled-takeover row, `droppedHarnessLetsRunsGoOnATickLand`) | `parkWorker` with the run's identity through the seam; `droppedHarness*` lose the manual `noteHeldRuns(-1)` |
| `standing().joinsArrived/joinsFinished` | 11 files (P0) | the harness's own per-call state; the counts go |

PR 2 is based on F2 (#1339), which is changing `DeterminismCheck` and `DiffRunner` now.

## Probes

- `Notes/plans/probes/2026-12-11-core-settle/P0-harness-counter-census.sh`: the counters and notes are narrow (3–6 files each; `settle(joinsBegun` 14 files, `standing().joins` 11), but `joinSteppingTicksOnTickLand` is in 59 files (224 hits) and `JoinTickStepper` in 9. Verified: Q3 decides whether this plan's last pull request is small or a 59-file migration.

- `Notes/plans/probes/2026-12-11-core-settle/P1-core-settle-waiter.md` (macOS, Swift 6.4.2, debug; a throwaway diff on `e8aeb23d`): verified, D1 needs no new observer. The existing quiescence waiter, given a machine predicate and a parked credit, is the settle. A parked run settles (P1b). A released run counts until its worker returns, because the release retires the credit before it resumes the worker, in one entry (P1b). A release that arrives before its park, and `releaseAllParked`, leave no credit (P1c). The 12-08 spike's "a model edit with no products" risk is real: run 1's P1a hung at its 60 s limit, because a step that only edits the model leaves `rt.dirty` false and runs no segment, so no waiter is re-checked. Run 2 adds one line: `enterStep` marks the segment dirty while a waiter is registered. With it, P1a passes and the `SwiftStateTurnsTests` filter is green (651 tests, 50 suites). A result that launches a successor shows no gap: the existing `UntrackedEffectCountTests` cover that, and they pass on both runs. P1 merges the skeleton's P1 and P2.

- `Notes/plans/probes/2026-12-11-core-settle/P3-join-ticket-attribution.md` (macOS, Swift 6.4.2, debug; a throwaway diff on `e8aeb23d`): verified. After a direct join alone, a count-keyed settle for "one more join" answers `settled`. A ticket-keyed settle parks, and answers `settled` after the ticket's own join steps. `KeeperTestHarnessTests` stays green with the field added (29 tests).
- `Notes/plans/probes/2026-12-11-core-settle/P4-mail-keeps-settle-waiting.md` (same run, on P1's diff): verified for mail. A settle registered while mail waits with its wake held isn't answered, and is answered after the mail steps. The continuation term has no case here; it is an assumption until pull request 1's red-first test.

Rev 1 (one prototype, a throwaway diff on `e8aeb23d`, macOS Swift 6.4.2 debug; `SettleR1ProbeTests` 32 tests and `UntrackedEffectCountTests` 13 passed):
- `Notes/plans/probes/2026-12-11-core-settle/P5-settle-outcome-in-one-check.md` (the diff): verified. With the CanJoin run in flight and unparked, a registered settle answers `.frozen` on a debug freeze and `.ended` on a shutdown, at once (MF2).
- `Notes/plans/probes/2026-12-11-core-settle/P6-held-canjoin-then-supersede.md`: verified. The held CanJoin flow run parks as `filing(1)`, and the land settles. A newer login of the same player parks `filing(2)`, while `filing(1)`'s request is retired (1 flow request in flight), and the land settles. After release the first join is refused and the second joins; settled, with nothing parked (MF1).
- `Notes/plans/probes/2026-12-11-core-settle/P7-handle-join-refused-before-intake.md`: verified. A `makeJoin` join on a land whose initialization failed fires its intake, the join is refused, and the settle answers `.ended` (MF3).
- `Notes/plans/probes/2026-12-11-core-settle/P8-reply-fixed-gap.md`: verified that the gap is real. A settle between the keeper's reply and the call's own end answers `settled`, with the call not ended. That D3's `replied` mark closes the gap is an assumption, pinned by PR 2's red-first row.

Rev 2:
Probes: none — D3's as-built note is pinned by PR 2's red-first rows (`adapterJoinSettleWaitsForItsIntake`, `adapterRefusalBeforeTheKeeperEndsTheWait`, `replyFixedInTheKeepersStep`), and its task-end condition is a source read of `TransportAdapter.admitJoin` at `cc5bda14`.

Not probed:
- Cost with no waiter registered: the `enterStep` line adds one `isEmpty` load per step. That is an assumption from the source. Measuring it needs a release build, which isn't run on the dev Mac; pull request 1 records a turn-core micro-benchmark from CI or the cloud.

## Pull requests

1. **The core settle** (SwiftStateTurns): D1's `waitForSettle` and `TurnSettleView`, and D2's parks by identity with `releaseOwner`. Pinned red first: rev 1's prototype rows, P5 to P6's shapes on a core machine, and P1b/P1c's shapes on identity keys. The public `waitForQuiescence` is untouched; a row pins that its legacy `.effects` waiter gets no credit. Turn-core track: Codex, plus mutants on the cloud (drop the `leaveStep` re-check; resume before retiring the park; drop the sticky owner).
2. **The keeper and its harness onto it** (SwiftStateTree, SwiftStateTreeTesting, tests), based on F2 (#1339). D1's keeper check, D2's seam with the filing, D3's intake waits and `replied` mark, and §4's census row by row. Removed: `KeeperTestWait.settled`, `.harnessNote`, the three counters, `noteHeldRuns`, and the harness branches in `awaitTest`, `answerTestWaits` and `handleAbandoned`. Before the old settle goes, both implementations are compared on freeze, teardown, takeover and the tickless drain (the spike's migration note).

Order: 1 then 2. PR 2 opens after PR 1 and F2 merge (no stacks).

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
