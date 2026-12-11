# A test harness's settle in the turn core, not in harness counters (#1154)

**Status:** rev 0 (2026-12-11), for review. Read at origin/main `e8aeb23d`. The 12-08 design spike (issue #1154's comments) set the direction. Its prototype (`SettleObserver.swift`) is gone, so each claim this plan relies on is re-probed here (P0, P1, P3, P4).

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

- **D1. A core-owned settle waiter.** Not a new observer: the existing `waitForQuiescence` waiter gains a machine predicate (P1), checked where the waiters are checked already: each segment's end and an untracked worker's nil return. With no waiter registered, the existing `isEmpty` check is all that runs. One new wake: `enterStep` marks the segment dirty while a waiter is registered, so a step that only edits the model still re-checks (P1, run 1 vs run 2). The keeper's predicate: input drain, requested sync work, the teardown hand-off, frozen. A settle waiter also requires an empty mailbox and no scheduled continuation (P4 shows the mail term; the continuation term is an assumption, pinned by a red-first test in pull request 1). `.ended` wins, as the keeper's settle answers it now.
- **D2. Parked runs owned by the core.** `TurnActor.parkUntrackedWorker(run)` parks an untracked worker on a test gate in one actor entry: the credit (`rt.parkedEffects`), the waiters' re-check and the continuation. `releaseParked(run)` retires the credit and then resumes the worker, in one entry; a release that arrives before its park is kept and the park returns at once; `releaseAllParked()` lets every parked run go (P1). The harness's `park`/`release` call these instead of `noteHeldRuns(±n)` and its own `HarnessGate`; its `deinit` calls `releaseAllParked` in a task, so a dropped harness leaves no credit (the #1154 third comment's leak, closed by construction; P1c). Replaces `harnessHeldRuns`, `KeeperHarnessNote.heldRuns`, `KeeperTestPort.noteHeldRuns`, and the manual `noteHeldRuns(-1)` in `droppedHarnessLetsRunsGoOnATickLand`. Only a test-controlled gate earns the credit: the core can't tell that an arbitrary await is blocked.
- **D3. Join attribution by ticket.** `KeeperJoinCall.harnessTicket: UInt64?`, set by the harness's `begin(join:)` before the call's task spawns. The `.join` step acknowledges it (a set keyed by ticket in the side store's test hooks, where `harnessJoinsArrived` is bumped now). The harness's settle predicate is "every ticket it began has arrived, or its call has ended". A direct join carries no ticket, so it can't stand in for one (P3). That replaces `harnessJoinsArrived`, the harness's `arrived <= begun` refusal, and `settled(joinsBegun:)`. A join's end is read from its own call (`HarnessCall.isEnded`), as now. With an exact ticket, `reply(of:)` no longer needs `joinsFinished` to know how many calls to wait for, so `harnessJoinsFinished` goes too. A refusal before intake ends the call in its own task, with no keeper step. The settle must still wake for it: `.joinNotTaken` stays, renamed to an acknowledgment of the ticket (`harnessTicketEnded(t)`), because a call's end outside the keeper wakes no core waiter; a red-first row per refusal (`.closed`, `.queueFull`, `.withdrawn`, initialization failure) pins that each one ends the harness's wait.
- **Out (stated limit):** a land's own unstructured `Task` that submits a server input later (#1151 round-2 probe) stays outside until #387.

## 3. Questions

- Q1. D3's ticket: a new field on the join call, or the existing join attempt's identity (`JoinAttemptEnd`, #867)? Reading so far (assumption until P3): `JoinAttemptEnd` lives in the transport (TransportAdapter, LandRouter, JoinTimeout), and a harness join calls the keeper directly, so it carries none. `KeeperJoinCall` (KeeperJoinTypes.swift:8) already carries per-attempt references (`intake`, `attemptEnded`, `inserted`, `routerAttempt`); a `harnessTicket: UInt64?` beside them is the smaller change. The `.join` step acknowledges it where `harnessJoinsArrived` is bumped now (KM:911): a set keyed by ticket replaces the count, and a direct join, which carries no ticket, can't stand in. Every refusal before intake (`ensureInitialized` failing, `.closed`, `.queueFull`, `.withdrawn`; KO:167–197) throws in the caller's own task, so the harness learns of it from its call's end. But that end steps no keeper, so it wakes no core waiter; that is why `.joinNotTaken` is a keeper step today. P3 verified the attribution: a direct join answers a count-keyed settle, and parks a ticket-keyed one until the ticket's own join steps. Decision (reversible): a new field, not `JoinAttemptEnd`. Still open for pull request 2's red-first tests: the refusals before intake keep a keeper step (D3).
- Q2. Does `FlowHarness` move onto D1 in this plan, or keep its counts (#954 3c's owner)?
- Q3 (for Review to decide at plan review). Who migrates the `joinSteppingTicksOnTickLand` call sites (59 files, 224 hits, P0)? **Recommendation:** not this plan. The wrapper's signature (`keeper, maxTicks, join`, JoinTickStepper.swift:73) names no counter; only its body reaches them, through `joinSteppingTicks` → `JoinTickStepper` → `settle(joinsBegun:)` and `standing().joinsArrived/Finished`. This plan re-implements `JoinTickStepper`'s body on the core settle and the join ticket (one file, plus its 9 users of `JoinTickStepper` itself where they read the counts) and leaves the 59 call sites unchanged; removing the wrapper, where the in-turn join makes it moot, goes with #1319 M1, which touches those files anyway. The alternative, migrating them here, makes this plan's last pull request a 59-file test change with no behavior of its own.

## Probes

- `Notes/plans/probes/2026-12-11-core-settle/P0-harness-counter-census.sh`: the counters and notes are narrow (3–6 files each; `settle(joinsBegun` 14 files, `standing().joins` 11), but `joinSteppingTicksOnTickLand` is in 59 files (224 hits) and `JoinTickStepper` in 9. Verified: Q3 decides whether this plan's last pull request is small or a 59-file migration.

- `Notes/plans/probes/2026-12-11-core-settle/P1-core-settle-waiter.md` (macOS, Swift 6.4.2, debug; a throwaway diff on `e8aeb23d`): verified, D1 needs no new observer. The existing quiescence waiter, given a machine predicate and a parked credit, is the settle. A parked run settles (P1b). A released run counts until its worker returns, because the release retires the credit before it resumes the worker, in one entry (P1b). A release that arrives before its park, and `releaseAllParked`, leave no credit (P1c). The 12-08 spike's "a model edit with no products" risk is real: run 1's P1a hung at its 60 s limit, because a step that only edits the model leaves `rt.dirty` false and runs no segment, so no waiter is re-checked. Run 2 adds one line: `enterStep` marks the segment dirty while a waiter is registered. With it, P1a passes and the `SwiftStateTurnsTests` filter is green (651 tests, 50 suites). A result that launches a successor shows no gap: the existing `UntrackedEffectCountTests` cover that, and they pass on both runs. P1 merges the skeleton's P1 and P2.

- `Notes/plans/probes/2026-12-11-core-settle/P3-join-ticket-attribution.md` (macOS, Swift 6.4.2, debug; a throwaway diff on `e8aeb23d`): verified. After a direct join alone, a count-keyed settle for "one more join" answers `settled`. A ticket-keyed settle parks, and answers `settled` after the ticket's own join steps. `KeeperTestHarnessTests` stays green with the field added (29 tests).
- `Notes/plans/probes/2026-12-11-core-settle/P4-mail-keeps-settle-waiting.md` (same run, on P1's diff): verified for mail. A settle registered while mail waits with its wake held isn't answered, and is answered after the mail steps. The continuation term has no case here; it is an assumption until pull request 1's red-first test.

Not probed:
- Cost with no waiter registered: the `enterStep` line adds one `isEmpty` load per step. That is an assumption from the source. Measuring it needs a release build, which isn't run on the dev Mac; pull request 1 records a turn-core micro-benchmark from CI or the cloud.

## Pull requests

1. **The core settle** (SwiftStateTurns, SwiftStateTurnsTesting): D1 and D2's core half: the predicate on the quiescence waiter, the `enterStep` wake, the mail and continuation terms, the parked credit and its operations. Each is pinned red first by P1's and P4's cases, as tests. Turn-core track: Codex, plus mutants on the cloud (drop the `enterStep` wake; drop the credit's retirement before resume; drop the mailbox term).
2. **The keeper onto it** (SwiftStateTree, SwiftStateTreeTesting): D2's harness half and D3. The keeper's settle wait becomes the core waiter with the keeper's predicate. Removed: `KeeperTestWait.settled`, `.harnessNote`, `harnessJoinsArrived/Finished/HeldRuns`, `noteHeldRuns`, and the harness branches in `awaitTest`/`answerTestWaits`/`handleAbandoned`. `JoinTickStepper`'s body moves onto the ticket settle; its 9 users change where they read the counts. Before #1151's witnesses retire, both implementations are compared on freeze, teardown, takeover and the tickless drain (the spike's migration note).
3. No third: the 59 `joinSteppingTicksOnTickLand` call sites stay (Q3; recommendation: #1319 M1).

Order: 1 then 2; 2 opens after 1 merges (no stacks).
