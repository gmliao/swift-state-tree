# F4: the keeper's leave onto the flow, with OnLeaveFailed (#1335 §3, #1326)

Status: rev 1, plan only. Umbrella: #1335 §3 (F4a, F4b, F4c; checked at F4: #1326, #1069, #993; #1097 row 4.7.1). After #1238 PR 2: the leave flow is written against the core's router, not hand forwarding.

## 1. What exists (read at origin/main 8919214e; mac-mini-3's inventory at e8aeb23d)

Every live leave already runs inside core steps, as drive code: the plain leave, a leave by entry, a disconnect, a takeover's leave inside the join flow, and drain/shutdown. The reevaluation keeper's leave is the exception: it is actor code (`driveLeave`), and it stays with #612.

- **Begin** (`leaveBegin`, LandKeeper.swift:5196):
  - removes the entry (`players.removeValue`);
  - posts `entryNotices .removed`;
  - opens the `leavesInFlight` window;
  - all of that before the resolvers run.
- **Resolvers**: run as an effect (`LiveLandTurns.perform .leave`, inside `harnessRun(.onLeave)`). They come back as the `.leaveStepped` input (KeeperMachine.swift:253, :957).
- **Success** (`leaveAppend`, LandKeeper.swift:5338): appends a `PendingLifecycleItem(kind: .leave)` with the outputs and `resolvedAtTick`.
  - A tickless land waits for its input turn (`.awaitInputTurn`).
  - A drain that started during the resolvers drops it (`.droppedByDrain` → `landClosed`).
- **Failure, a throw or a deadline** (`leaveResolversFailed`, LandKeeper.swift:5318):
  - ends the window;
  - counts `onLeaveDropped`;
  - logs a warning;
  - appends nothing and records nothing. This is #1326's ghost: the entry is gone, OnLeave never runs, and the land state keeps what OnLeave would have cleaned up.
- **Apply** (`applyLifecycleItem .leave`, LandKeeper.swift:6437): sets the broadcast-only flag, runs `ops.onLeave`, and records a `ReevaluationRecordedLifecycleEvent` (kind `"leave"`, with the resolver outputs). Replay (LandKeeper+ReplayLegacy.swift:749) feeds the recorded outputs back and never re-runs a resolver.
- **Drive glue that F4c deletes**: `leaveDrive` (KeeperMachine.swift:3399), `continueAfterLeave`, `KeeperLeaveRequest`, `.leaveStepped`, and the `.leave` continuation of `awaitCoreInputTurn`.
- **The takeover's leave**: `joinFlowDriveTakeovers` (KeeperMachine.swift:3560) → `leaveDrive(…, .reply(nil))`; the join parks on `.leaveEnd(player, generation)`.

Reusable from the join flow:
- the `.leaveEnd` barrier and its release (`releaseEndedLeaveWaits`, `wakeCancelledLeaveWaits`);
- `KeeperMembership`'s `leavesInFlight` and `rejoinReservations` (F3);
- `KeeperFlowFrame` and `withFlowFrame`;
- `harnessRun(.onLeave)`;
- the core's `awaitInputTurn`.

## 2. Decisions this plan follows

- **#1326**, maintainer, 2026-12-11; it confirms the 2026-11-05 decision in `2026-11-05-reentrancy-helpers.md`:
  - A new optional DSL handler, `OnLeaveFailed { state, ctx, error in … }`, runs instead of OnLeave when OnLeave's resolvers fail.
  - Without it, OnLeave runs with empty outputs and `ctx.resolverFailure` set. Empty outputs are already representable: every typed OnLeave parameter is optional (`R1.Output?`, LandDSL+Resolvers.swift:56).
  - A resolver timeout is handled like a throw.
  - Either way the entry is removed. The delivery is a normal lifecycle input, recorded with its sequence and `resolvedAtTick`, and the failure is recorded as `ResolverFailure { code, description }`. Replay consumes the recorded failure and never re-runs the resolver.
- **#162's constraints** (same plan): the removal stays unconditional, in the leave's segment, and the broadcast-only flag is set before the handler (OnLeave or OnLeaveFailed) runs.
- **The F series** (#1335): flows replace drive code. A behavior change ships apart from the mechanical move, so the flip's review compares like with like.

## 3. Design

### 3.1 F4-0: #1326 on today's leave path (behavior change, before the flow)

1. **DSL.** `OnLeaveFailed` in `Rules`, beside `OnLeave`:
   - an `OnLeaveFailedNode` and a builder slot (`LandBuilder.onLeaveFailed`);
   - once per land, the same site check as OnLeave (#796);
   - its body is `(inout State, ResolverFailure, LandContext) -> Void`.
   - A land may declare `OnLeaveFailed` without `OnLeave`: it then runs only on a failure.
2. **`ResolverFailure`**: `public struct ResolverFailure: Codable, Sendable, Equatable { code: String; description: String }`.
   - `code` is `"timeout"` for the resolver deadline and `"threw"` otherwise.
   - `description` is `String(describing: error)` for a throw, and the deadline's text for a timeout.
   - The raw error isn't kept, because a record must be stable across builds.
3. **`ctx.resolverFailure: ResolverFailure?`** on `LandContext`. It is set only for an OnLeave that runs after a failure; `nil` everywhere else.
4. **The keeper.** `leaveResolversFailed` stops dropping the leave. It appends a `PendingLifecycleItem(kind: .leave)` with empty outputs and a new `resolverFailure` field, through the same path as `leaveAppend`.
   - That means the same drain check, the same tickless input-turn wait and the same window end.
   - It keeps the warning log.
   - `onLeaveDropped` stops counting failures; it is renamed to what it now counts: `onLeaveResolverFailures`.
5. **Apply.** `applyLifecycleItem .leave` with a failure sets the broadcast-only flag, then runs `onLeaveFailed` if declared, else `onLeave` with `ctx.resolverFailure` set.
6. **Record and replay.** `ReevaluationRecordedLifecycleEvent` gets `resolverFailure: ResolverFailure?`. A nil field changes nothing in an encoded record, and an old record decodes (P1). Replay passes the recorded failure into the item, so it runs the same handler.

   **The record minor goes from 3.7 to 3.8 (`resolverFailureMinor`). This is a maintainer item; the plan assumes the bump.**
   - The precedent: every recorded field so far bumped the minor (3.2 server inputs, 3.4, 3.5 `rejected`), and since 3.2 a reader refuses a newer minor (`newerMinor`, ActionRecorder.swift:255-298).
   - `minimumReplayable` stays 3.7, because a 3.7 record has no failures to replay.
   - The schema fingerprint doesn't move, because lifecycle handlers aren't in the schema.
   - **Alternative: no bump.** A 3.7 reader decodes a record with failures and ignores the field (P1 (c)). For a land that declares OnLeaveFailed, it would then run OnLeave where live ran OnLeaveFailed, and the replay would report a mismatch, not a refusal.

### 3.2 F4a: the leave flow (behind a selector, both paths)

A `leave` flow definition on the keeper, built with the chain API, as the join flow is.

1. **intake** (act, in the input's turn): `leaveBegin`'s body, unchanged. It removes the entry, posts the notice, opens the window, and captures the leave.
   - A leave of an absent player answers at once, as today.
2. **resolve** (`prepare`, a request): the OnLeave resolvers, held by the harness as `.onLeave`.
   - The link's `run` closure is the keeper's own code, as the join's is (KeeperJoinFlow.swift:486).
   - A throw and the resolver deadline both surface inside `ResolverExecutor`, in the worker (LiveLandTurns.swift:809-818).
   - So the closure catches the error and returns `.failed(ResolverFailure)` as its value, and the flow doesn't end on it. This needs no chain API change.
   - The link sets no request `deadline:` of its own: the engine would fail the link on that one (P3).
3. **append** (act): F4-0's append for both outcomes, the drain check included.
   - `.droppedByDrain` ends the flow answering `landClosed`, as today.
4. **inputTurn** (tickless lands only): waits for the item's input turn. A tick land's flow ends here, and its item applies at the tick.
5. **end**: releases `.leaveEnd(player, generation)` with the leave's outcome: applied, failed or dropped. It answers the caller.

**The takeover's leave**:
- `joinFlowDriveTakeovers` begins a leave flow, where it called `leaveDrive` before.
- The join stays parked on `.leaveEnd`, as it is today.
- #1097 row 4.7.1: the release carries the outcome, so the join learns how the displaced leave ended. Today it only learns that it ended.

**The selector** is a keeper declaration (`declareLeaveFlow()`), as F1's was for the join. The core differential and the NIO harness take it from the same declaration (the F2 lesson).

### 3.3 F4b: the flip

The leave flow becomes the live default. Sweep for callers of the old path, as F1's lesson says:
- `Examples/*` and `Tools/*`, and the scripts that run them;
- the test twins;
- the drivers that step once per signal (`waitForJoinsAwaitingTick`'s readers).

### 3.4 F4c: delete the drive leave

Delete:
- `leaveDrive`, `continueAfterLeave`'s leave arm, `KeeperLeaveRequest`, `.leaveStepped`;
- the `.leave` continuation of `awaitCoreInputTurn`;
- the census rows for each, and the drive-only tests (raw tests of drive-only paths are deleted, not migrated, #1319).

## 4. Public API and maintainer items

**Public API, decided by the maintainer** (#1326: 2026-11-05 in `2026-11-05-reentrancy-helpers.md`, confirmed 2026-12-11):
- `OnLeaveFailed { state, failure, ctx in … }` in `Rules`;
- `public struct ResolverFailure { code, description }`;
- `LandContext.resolverFailure: ResolverFailure?`.

The plan only names the parameter order: the failure comes before the context, as typed resolver outputs come before it in `OnLeave`.

**Maintainer item: the record minor goes 3.7 → 3.8** (§3.1 item 6; the war room's `d1326-record-minor`, recommended: bump). F4-0's code waits for the answer; this plan doesn't.

## 5. Checked at F4

- **#1326**: closed by F4-0.
- **#1069** (a session stays bound in the adapter after a keeper-only leave): adapter state. The leave flow doesn't change it. F4c re-reads it against the flow and re-files it under the adapter's step (#1335 §5) if it still holds.
- **#993** (a routed rejoin on a never-returning OnLeave resolver holds its membership queue when the deadlines are off): the flow doesn't bound a resolver with the deadlines off. Same re-check and re-file as #1069.

## 6. Pull requests

| PR | Track | Carries |
|---|---|---|
| F4-0 | full (keeper state, replay) | #1326: `OnLeaveFailed`, `ResolverFailure`, `ctx.resolverFailure`, the failure item, record and replay, the counter's rename |
| F4a | full (keeper flow) | The leave flow behind `declareLeaveFlow()`; the differential runs both paths; #1097 row 4.7.1 |
| F4b | full | The flip and its caller sweep |
| F4c | light | Deleting the drive leave; #1069 and #993 re-checked |

F4-0 doesn't depend on #1238; F4a does (PR 2).

## 7. Tests

- **F4-0**, all red first on today's drop:
  - a throwing resolver with OnLeaveFailed declared: OnLeaveFailed runs and OnLeave doesn't;
  - the same without OnLeaveFailed: OnLeave runs with nil outputs and `ctx.resolverFailure`;
  - a deadline instead of a throw: the same two rows, `code == "timeout"`. A manual clock moves past the deadline inside a hold, never by timing (#1326's probe plan);
  - a takeover whose kick's OnLeave resolvers fail: the old entry's handler runs, and the new session's OnJoin follows it (RejoinHoldsPlaceTests' #1326 row changes from "OnLeave dropped" to "OnLeave ran with the failure");
  - a replay of each on a tick land and a tickless land: 0 mismatches;
  - a drain during the failing resolvers: still dropped, `landClosed`.
- **F4a**: every leave row runs on both paths (the core differential's leave cells, plus `KeeperTestHarness`'s leave form). The census counts the flow's links. Every flow's lost-wait check stays on.

## Probes

- `Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P1-optional-failure-field.swift`: a nil `resolverFailure` leaves an encoded record byte-identical, with both of the recorder's `JSONEncoder` settings. An old record decodes in the new shape, and a record with the field decodes in the old shape with the field ignored. Compiled and run.
- P2, not probed: what an older reader does with the field. P1 (c) shows it decodes and ignores the field. The record's minor rules (ActionRecorder.swift:255-298) make a 3.7 reader refuse a 3.8 record. Hence §3.1 item 6's bump, a maintainer item.
- P3, not probed: a request whose failure becomes the next link's value. The `run` closure is host code (KeeperJoinFlow.swift:486), and the resolver deadline throws inside the worker (LiveLandTurns.swift:809-818). F4a's first red-first row (a throwing resolve link reaching the append link) checks it before any other F4a code.

The call sites in §1 are read at 8919214e.
