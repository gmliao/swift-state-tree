# F4: the keeper's leave onto the flow, with OnLeaveFailed (#1335 §3, #1326)

Status: rev 3.3, F4c as built (§3.4, corrected). F4-0 merged (#1360, 3e011f45). Rev 3 rewrites §3.2 for F4a against the engine as it stands after F5c (#1411): two flow definitions instead of one with two start values, the drain exit (which ends the leave's window), no scope claim, and the selector; it folds in a worker's premise read at 3e011f45. Rev 2 answered Review on rev 1: the reply to a failed leave, the takeover's start, the counter, the record wiring, `description`'s stability, and who reads the leave's outcome. Umbrella: #1335 §3 (F4a, F4b, F4c; checked at F4: #1326, #1069, #993; #1097 row 4.7.1). After #1238 PR 2: the leave flow is written against the core's router, not hand forwarding.

## 1. What exists (read at origin/main 8919214e; a worker's inventory at e8aeb23d)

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
Since F4-0 (#1360, 3e011f45), §1's failure bullet below is history: `leaveResolversFailed` (LandKeeper.swift:5216) appends the leave with its failure (:5229-5233), and `leaveAppend`'s drain branch (:5236) ends the window and counts `onLeaveDropped` (:5248-5257). At 3e011f45 `leaveBegin` is at LandKeeper.swift:5100, `leaveDrive` at KeeperMachine.swift:3163, and `joinFlowDriveTakeovers` at :3303-3318. The bullets keep their rev 2 text and lines (8919214e).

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
   - `description` is diagnostic, not a branch key:
     - for a timeout it is fixed text with no resolver or type names ("the resolver deadline passed"). A timeout's error names differ between runs, and `DeterminismCheck` compares two live runs;
     - for a throw it is `String(describing: error)`, so it is as stable as the land's own error.
   - Handlers branch on `code`; the DSL doc says so.
   - The raw error isn't kept, because a record must be stable across builds. Replay feeds the recorded failure back, so a replay sees the live run's text.
3. **`ctx.resolverFailure: ResolverFailure?`** on `LandContext`. It is set only for an OnLeave that runs after a failure; `nil` everywhere else.
4. **The keeper.** `leaveResolversFailed` stops dropping the leave. It appends a `PendingLifecycleItem(kind: .leave)` with empty outputs and a new `resolverFailure` field, through the same path as `leaveAppend`.
   - That means the same drain check, the same tickless input-turn wait and the same window end.
   - It keeps the warning log, with new text: "OnLeave resolvers failed".
   - **The counters** (`ResolverDeadlineMetrics.Snapshot`, ResolverDeadline.swift:126). Both are additive and source-compatible: a new field and an init label with a default.
     - A new `onLeaveResolverFailures` counts the leaves whose resolvers failed. Their handler (OnLeave or OnLeaveFailed) still ran.
     - `onLeaveDropped` keeps its literal meaning: a leave whose OnLeave never ran. From F4-0 it counts only the drain's drops. Before F4-0, `leaveAppend`'s drain branch only logged (LandKeeper.swift:5354-5360 at 8919214e); F4-0 counts there (:5248-5257 at 3e011f45). It isn't deprecated.
     - The profiler's JSONL gets the new key beside `onLeaveDropped` (TransportProfilingActor.swift:424, :657).
     - The arithmetic: Σ applied leaves (OnLeave + OnLeaveFailed, failures included) + `onLeaveDropped` (drain only) == the leaves the clients sent. A failed leave counts in Σ applied leaves, not in `onLeaveDropped`.
   - **deep-research/external-input-failure** reads `onLeaveDropped` for its injected resolver failures (collect.py:227, gate `dropped_leaves_match_server` at :230), and `leaves_per_room` expects the land's OnLeave count to exclude them. After F4-0:
     - the experiment's land declares `OnLeaveFailed` and counts it apart;
     - `leaves_per_room` keeps `leaves == sent - failures` and adds `leaveFailures == failures`;
     - the dropped gate becomes `onLeaveResolverFailures == expected failures` and `onLeaveDropped == 0` (no drain before the read).
     - The experiment's README says that runs before F4-0 counted failures as dropped. Their data stays valid at its commit.
   - **Docs**: `docs/core/resolver.md` :296, :303 and its zh-TW twin; `docs/transport/README.md` :296 and its zh-TW twin (:288); the comment in `Examples/GameDemo/Sources/GameContent/ResolverTestLand.swift:41`.
5. **Apply.** `applyLifecycleItem .leave` with a failure sets the broadcast-only flag, then runs `onLeaveFailed` if declared, else `onLeave` with `ctx.resolverFailure` set.
6. **Record and replay.**
   - **The item**: `PendingLifecycleItem` gets `resolverFailure: ResolverFailure?` (package, like `heldResolverOutputs`).
   - **The record**: `ReevaluationRecordedLifecycleEvent` gets `resolverFailure: ResolverFailure?`, through synthesized `Codable`. A nil field changes nothing in an encoded record, and an old record decodes (P1).
   - **Apply**: `applyLifecycleItem`'s record constructor (LandKeeper.swift ~:6446) copies it from the item.
   - **Replay**: the conversion (LandKeeper+ReplayLegacy.swift:749) builds the item with the recorded failure, so replay runs the same handler.
   - **The version** lives in the record's metadata header (`ReevaluationRecordVersion.current`); the envelope doesn't change.
   - **Five tests** use "3.8" as a future version and move to "3.9":
     - ReevaluationRecordLogTests.swift:469, :471;
     - ReevaluationReplayCompatibilityTests.swift:662;
     - NIOAdminRoutesReplayStartTests.swift:312;
     - SchemaFingerprintTests.swift:707;
     - Examples/GameDemo/Tests/ReevaluationRunnerExitTests.swift:82.

   **The record minor goes from 3.7 to 3.8 (`resolverFailureMinor`). This is a maintainer item; the plan assumes the bump.**
   - The precedent: every recorded field so far bumped the minor (3.2 server inputs, 3.4, 3.5 `rejected`), and since 3.2 a reader refuses a newer minor (`newerMinor`, ActionRecorder.swift:255-298).
   - `minimumReplayable` stays 3.7, because a 3.7 record has no failures to replay.
   - The schema fingerprint doesn't move, because lifecycle handlers aren't in the schema.
   - **Alternative: no bump.** A 3.7 reader decodes a record with failures and ignores the field (P1 (c)). For a land that declares OnLeaveFailed, it would then run OnLeave where live ran OnLeaveFailed, and the replay would report a mismatch, not a refusal.
7. **The reply to a failed leave. This is a maintainer item; the proposal is success.** Today the caller gets the resolver's error: `.leaveStepped(.failure)` → `continueAfterLeave(.failure(error))`, KeeperMachine.swift:957-961, :3427. After F4-0 the leave applies, so under the proposal it answers like any applied leave:
   - **tick land**: success after the append, as `leaveAppend`'s `.done` does;
   - **tickless land**: success after the item's input turn, as `answerCoreInputWait`'s `.leave` does (KeeperMachine.swift:3505-3512);
   - **drain wins**: unchanged. The drop throws `LandInputRejection.landClosed` to a `.reply` caller (#1167; DrainTurnTests:464, EmptyRoomTimerLeaveInFlightTests:184 and ShutdownTurnTests:463 keep their throw);
   - **a closed intake**: unchanged; the public `LandKeeper.leave` returns normally (KeeperOwner.swift:242-246);
   - **a drive kick's `.joinAfterKick`**: gone; F2 deleted it before F4-0 merged (no match in `Sources/` at 3e011f45).

   Only the resolver-failure branch changes. Rows that flip:
   - `ResolverDeadlineTests` :407-413 expects the timeout's throw (and :416 counts `onLeaveDropped`); :545-552 and :570-576 use `try?` and change only their counter;
   - `KeeperCoreDifferentialTests`' kick whose OnLeave resolver throws (:2185, F2's `kickWithFailingLeave`): the join is admitted.

   The adapter never throws a leave's error. `keeperLeave` returns it for the log (TransportAdapter.swift:1590-1607), so its "❌ OnLeave handler failed" log for a resolver failure goes. The keeper's warning stays.

   **Alternative: keep the error.** The leave applies (its handler runs), and the caller still gets the resolver's error. A caller would then read a failure for a leave that took effect.
### 3.2 F4a: the leave flow (behind a selector, both paths)

Two flow definitions on the keeper, built with the chain API, as the join flow is (rev 3):
- **`leave`** (`flow("leave", call:)`): a leave call. It has a caller, and it answers that caller.
- **`takeoverLeave`** (`flow("takeoverLeave", trigger:)`): a leave the join's intake already began. It has no caller.

Why two (P4): a definition fixes whether it has a caller, and the engine checks it at the begin (Flow.swift:1570). A caller's flow begun without one exits `.noCaller`; a trigger's flow begun with one exits `.callerOfATrigger`. The builder always states one of the two (FlowBuilder.swift:243, :250). Rev 2's one definition with two start values therefore can't be built. The other shape, one trigger flow whose caller waits in `KeeperFlowReads` and is answered by the host, was rejected (Review, 2026-12-12): it hides a real caller from the engine, so the host would rebuild the engine's per-caller parts (the cancel seam, `onCancelled`, the drain answer, the superseded and failure replies). The join's `repliesThroughHost` is no precedent: it changes who sends a known caller's reply (KeeperJoinFlow.swift:394-438), not whether the engine knows the caller.

One link builder makes the links both definitions share (resolve, append). They differ in their first link and their end:

1. **intake** (act, in the input's turn):
   - `leave`: `leaveBegin`'s body, unchanged. It removes the entry, posts the notice, opens the window and captures the leave. A leave of an absent player answers at once, as today;
   - `takeoverLeave`: it carries the capture on, and runs `leaveBegin` no second time.
2. **resolve** (`prepare`, a request): the OnLeave resolvers, held by the harness as `.onLeave`.
   - The link's `run` closure is the keeper's own code, as the join's is (KeeperJoinFlow.swift:486).
   - A throw and the resolver deadline both surface inside `ResolverExecutor`, in the worker (LiveLandTurns.swift:809-818).
   - So the closure catches the error and returns `.failed(ResolverFailure)` as its value, and the flow doesn't end on it. This needs no chain API change.
   - The link sets no request `deadline:` of its own: the engine would fail the link on that one (P3).
   - In `LiveLandTurns.perform`'s `.flow` branch, the worker runs this link under `harnessRun(.onLeave)`, as it runs the join's resolve link under `.canJoin`. F4a lands after #1154 PR 2, whose `.filing` park wraps the worker's run in the same branch. #1238 doesn't touch `perform`.
3. **append** (act, the flow's last link, on both land kinds): F4-0's append for both outcomes, with the drain check. It appends the leave's ordinary `.lifecycle` item, as today, so the item applies through `applyLifecycleItem` and its record is unchanged. A drop by the append's drain check (`.droppedByDrain`) ends the window and counts there, as today, and `leave` answers its caller `landClosed`.
4. **end**: the instance ends at the append.
   - `takeoverLeave` answers no one.
   - `leave` on a tick land answers success at once.
   - `leave` on a tickless land declares `repliesThroughHost()`. The host takes the append's handoff (a known caller, as the join's commit hands its caller to the host) and parks it as today's core input wait, `awaitCoreInputTurn(sequence, .leave(.reply(caller)))`. The item's apply answers success, and the item's drop answers `landClosed` (`answerDroppedCoreInputWaits`), both through the existing code (KeeperMachine.swift `answerCoreInputWait .leave`). The keeper's guard that a flow hands off only from an input-turn item (KeeperMachine.swift:2502) admits the leave definitions' handoff.

Rev 3 does not use the engine's own `.inputTurn` wait for the tickless leave. That wait would apply the leave inside a flow input turn, not as a `.lifecycle` item, which changes the record path, and its drop exit (`flowDropPendingInputTurns` → `flowInputDropped`, KeeperMachine.swift:2462, Flow.swift:1898-1909) exits `.framework(landClosed)` without `onDrain`, so it would need its own window end and count (Review on rev 3, line comment 4898283095). A gate on `.leaveEnd` instead would race: a drain that starts between the item's apply and the gate's re-run exits the gate's seam with `onDrain`, which would answer `landClosed` for a leave that applied.

**No scope claim** (P5). Neither definition declares `supersedes:`. The engine keys a claim by its scope alone, whatever the definition (`flows.latest[scope]`, Flow.swift:2509-2510, :2824). The join's intake claims `player:<requested>`, so a leave flow that claimed the same scope would be superseded by the takeover join that waits for it. A leave needs no supersede of its own. The guard against a second leave of the same entry is the entry's removal: `leaveBegin` of a player with no entry returns `.done` (LandKeeper.swift:5115 at 3e011f45). `leavesInFlight` is only a debug assert there (:5187). The join's takeover reads it (KeeperJoinFlow.swift:446), and the commit refuses an insert while it is set (:588).

**The drain.** Today's `leaveBegin` doesn't refuse on a draining land, so both definitions declare `.runsDuringDrain()` (the begin only). The engine names this case: a later seam exits with `onDrain` (Flow.swift:551).

The rule (Review on rev 3): a flow that runs during the drain needs every drain exit to do what the drain-start sweep (`endAllLeavesInFlight`, `dropPendingInputs`) did for the instances before it. The leave has three drain exits, and each ends the window, counts `onLeaveDropped` once, and answers `leave`'s caller `LandInputRejection.landClosed` (#1167):
1. **A drain before the leave begins** (or before its append, with no resolvers): intake runs under `.runsDuringDrain()`, and the append's drain check drops it (`leaveAppend`'s drain branch, LandKeeper.swift:5248-5257 at 3e011f45, which ends the window and is the only place that counts `onLeaveDropped` today, :5254).
2. **A drain during the resolvers**: the resolve result's seam exits with `onDrain`, before the append link, so the flow never reaches that branch. `onDrain` only picks the reply (`landClosed`): an exit closure can't change the model. The window end and the count are the release of the flows' acquired `leaveWindow`, which runs on every exit (rev 3.1 below). Today the drive ends the window there (:5251-5253).
3. **A drain between the append and the item's input turn** (tickless): the instance has ended, and `dropPendingInputs` drops the item. It ends the window already (LandKeeper.swift:5538-5541) and fails the host's parked wait with `landClosed`. It doesn't count `onLeaveDropped` today, on either path, which breaks §3.1 item 4's sum. F4a counts it there, a counter fix in shared code, so the drive path gets it too, with a red-first row on both paths.

Rev 3 said here that a stop with players present keeps them and leaves the land open, so a later leave would open a window under the drain flag. That premise was wrong. On a live land the shutdown turn's apply removes every player before the drain flag is set (LandKeeper.swift:6382-6386, `mode == .live`). `failLand` clears the players too (:5471), and the idle drain starts only on an empty land (KeeperMachine.swift:2675). So once the flag is set no player is left and no leave is in flight, and no leave can open a window after the drain mark. F4a's row `drainFlagMeansNoPlayersAndNoLeaves` checks this where the flag is set: after the shutdown turn, after `failLand`, and at the idle drain's start with a leave's window held. The release's window end (rev 3.1) therefore changes nothing in any state reachable today. It stays as the contract, and X1 is its direct check.

**The reply and the `.leaveEnd` release are separate.**
- The reply goes to the caller: tick, when the flow ends after the append; tickless, from the host when the item's input turn applies it (or its drop fails it); §3.1 item 7.
- The release wakes a join parked on `.leaveEnd(player, generation)`. It happens where the window ends, as today:
  - on a tick land, when the item applies at the tick (`applyLifecycleItem`, which ends the window);
  - on a tickless land, at the input turn's apply;
  - on a drain, at the drain mark's `endAllLeavesInFlight` (KeeperMachine.swift:2761 at 3e011f45) for the leaves begun before it, or at the leave's own drain exit (the three above; the dropped item's window end is LandKeeper.swift:5541).
- The release carries no outcome. Rev 1's outcome (#1097 row 4.7.1) has no reader: after F4-0 a leave always applies unless the drain drops it, and a drain already answers the parked join `landShuttingDown`. So rev 2 removes it.

**The takeover's leave** starts where it starts today: in the join flow's intake (`joinIntakeApply .takeOver`, KeeperJoinFlow.swift:472-480).
- The intake's `leaveBegin` there removes the entry, captures the generation and opens the window, all before the join's gate parks.
- `joinFlowDriveTakeovers` (KeeperMachine.swift:3560-3575) runs in the same step, after the join's begin:
  - first, the old session's retirement, a port call, so it stays in the host step and not in a link (rule 6);
  - then it begins `takeoverLeave` with the begun leave as its start value, where it called `leaveDrive` before.
- The flow has no caller to reply to. The join stays parked on `.leaveEnd`.
- **The drain exit**: `takeoverLeave`'s drain exits are the three above, with nobody answered. Each ends the window, which releases the join's `.leaveEnd` wait, and the join answers `landShuttingDown`, as today.

**The selector** follows F5's pattern with a type of its own: `KeeperLeavePath { drive, flow }`, read from `KEEPER_LEAVE_PATH` through a `@TaskLocal forNewKeepers`, default `drive` in F4a. Both declaration sites read it, the core's and the twin's (LandKeeper.swift ~:1077, ~:1785), so the core differential and the NIO harness take it from the same declaration (the F2 lesson), and a whole suite runs under either value. F4b flips the default; F4c deletes the enum with the drive leave. It is not F5's `KeeperDrainPath`, which F5c deletes.

**Base.** F4a builds on main after F5c (#1411): one drain path, so no drive-drain cells.

**A candidate invariant, probed before it is taken.** Every `leavesInFlight` entry has a live owner: a running `leave` or `takeoverLeave` instance for that player and generation, or a pending `.lifecycle` leave item for that player. It spans the membership sub-model and the flows, so it sits at the model level beside the sub-model report, not inside `KeeperMembership`. With it, a drain exit that forgets `endLeaveInFlight` fails at that step instead of as a land that never drains. F4a's first commit adds it report-only, across the touched suites, on both paths: the drive path may hold the window between its segments with no flow and no item (the resolvers' run). If it holds at every step end on the flow path, F4a makes it a check on the flow path; if not, the plan's next revision says where it fails and drops it.

#### Rev 3.1: F4a as built

What F4a changed from rev 3, and why:

- **The window end and the count are the release, not `onDrain`.** Both definitions acquire `leaveWindow` at intake. The intake records the window in the membership sub-model under the flow's number (`beginLeaveFlow`). The append marks it resolved on both outcomes (`resolveLeaveFlow`), because the pending item owns the window then, or the append's own drop ended it and counted. The engine releases the hold on every exit: commit, settle, the unfiled close and the failed land's end walk (FlowBuilder.swift:604-669; Flow.swift:2520, :2761, :2855, :3016). The release ends an unresolved window and counts `onLeaveDropped` once (`leaveFlowReleaseWindow`). A begin that ends before link 0 runs has acquired nothing and opened no flow window. Its window is `leaveBegin`'s, which the drain mark or `failLand` ends.
- **Only a leave whose resolvers run begins a flow.** `leaveBegin` still runs in the host's step. `.done`, `.awaitInputTurn` and `.droppedByDrain` stay synchronous host answers. Only `.runOnLeaveResolvers` begins `leave` (with a caller) or `takeoverLeave` (without one). The resolver inputs cross to the resolve link's prepare on the step's side, and the slot is empty at the step's end (asserted).
- **Every append answer continues as the drive continues the same request.** `leave`'s append hands its answer to the host (`repliesThroughHost`). `takeoverLeave`'s append leaves its answer on the step's side, because no caller takes it. The host continues both with `leaveDrive(answer.request, .reply(caller))`, the shared input-turn reply. Without that, a tickless takeover's input turn was never scheduled and the takeover join waited for ever (red first).
- **A leave flow's framework answer is `landClosed`.** The engine answers a caller `FlowError.landFailed` or `.landClosed` at the land's end. The owner's `leave` maps both to `LandInputRejection.landClosed`, which is the drive's answer at every place (the failed-land pin row).
- **The third drain exit counts.** `dropPendingInputs` counts `onLeaveDropped` for a dropped leave input, on both paths (red first on both).
- **#1414.** A land failure posted while a takeover join's `.join` step runs is taken at that step's final check. Probed: reachable. `joinFlowDriveTakeovers` then drives no takeover, so there is no old-session retirement and no OnLeave on a failed land. Rows at the keeper and at the transport each fail with the guard removed.
- **X1**, the owner invariant, is in the sub-model report as `crossViolations`. It is checked on the leave flow path only: on the drive, a running OnLeave effect owns the window, and the model can't see it. It is report-only. The leave rows assert it empty at every step, and a unit test checks a stale entry.

### 3.3 F4b: the flip

The leave flow becomes the live default. Sweep for callers of the old path, as F1's lesson says:
- `Examples/*` and `Tools/*`, and the scripts that run them;
- the test twins;
- the drivers that step once per signal (`waitForJoinsAwaitingTick`'s readers).

#### 3.3.1 Rev 3.2: F4b as built

- **The flip** is one default: `KeeperLeavePath.fromEnvironment` falls back to `flow` (KeeperLeaveFlow.swift:20). `KEEPER_LEAVE_PATH=drive` keeps the drive leave until F4c. Both declaration sites (LandKeeper.swift:1083, :1791) read the same TaskLocal, so the core and its twin flip together.
- **The sweep** found no other caller. Nothing in `Examples/`, `Tools/`, `scripts/`, `docs/` or `.github/` names `KEEPER_LEAVE_PATH` or `KeeperLeavePath`, so before the flip every suite ran on drive unless a row passed a path.
- **Rows.** The rows that take `[drive, flow]` stay as they are (KeeperLeaveFlowTests; OnLeaveFailedTests:245). The three that branch on the default already read the selector, not a constant: KeeperTestHarnessTests.swift:297 and :732, and KeeperCoreDifferentialTests.swift:837. They now test for `.drive` explicitly, and their comments name flow as the default. The rows that hold OnLeave and pass no path now run on flow. The hold matches on both paths: the drive's `.leave` effect with filing nil, and the flow's resolve seam with its filing (LiveLandTurns.swift:583-596).
- **For F4c:** the comment on `.leaveStepped`'s failure arm (KeeperMachine.swift:928, "the maintainer's choice is open") is stale. The maintainer decided it on 2026-12-11 (#1326), and it goes with the arm. #1326 is still open on GitHub, although §5 says F4-0 closed it.

### 3.4 F4c: delete the drive leave

Rev 3.3 corrects this section. The earlier list ("`leaveDrive`, `continueAfterLeave`'s leave arm, `KeeperLeaveRequest`, `.leaveStepped`; the `.leave` continuation of `awaitCoreInputTurn`") was wrong for four of its five items. The leave flows' answers still run through them:
- `leaveFlowAnswers` continues each answer with `leaveDrive(answer.request, .reply(caller))`;
- `KeeperLeaveFlowAnswer.request` converts the three flow outcomes into the matching non-resolver `KeeperLeaveRequest` cases (`.done`, `.awaitInputTurn`, `.droppedByDrain`);
- a tickless answer waits through `awaitCoreInputTurn(…, .leave(continuation))`.

What F4c deletes (inventory by a worker at f037e66d):
- the selector `KeeperLeavePath` and `KEEPER_LEAVE_PATH`, and its two readers, the core's and the twin's declarations, which now always declare the leave flows;
- the input `.leaveStepped` (its case, its route and its handler, with the stale "the maintainer's choice is open" comment of #1326);
- the effect `.leave(KeeperLeaveRequest, KeeperContinuation)` and its perform arm, the drive's untracked OnLeave run;
- `leaveDrive`'s `.runOnLeaveResolvers` arm, which is now a precondition failure, because `leaveDriveOrFlow` begins a flow for every such request;
- the `leaveResolversFailed(error:)` overload, whose only caller was the drive;
- X1's `leaveFlowIndex != nil` guard.

**The guard was probed.** It looked like the live/reevaluation gate as well, because a reevaluation keeper declares no flows. It isn't needed for that. A reevaluation keeper has no core (`liveTurns == nil`, LandKeeper.swift:1090), so no machine entry runs and no sub-model report is made. The test port's report hook refuses such a keeper (KeeperTestPort.swift:209). The probe replayed a join and a leave on a reevaluation keeper with no core: `liveTurnsIsNil=true`, log `["join:p1", "tick", "leave:p1", "tick"]`. Output: `Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P6-reevaluation-keeper-has-no-core.out`.

Tests:
- the `[drive, flow]` rows drop the argument;
- the three rows that branched on the default assert the flow;
- X1's drive tail is deleted with the guard;
- the routed input count goes 42 → 41.

`KeeperContinuation` keeps its one case. Collapsing it is a separate cleanup.

## 4. Public API and maintainer items

**Public API, decided by the maintainer** (#1326: 2026-11-05 in `2026-11-05-reentrancy-helpers.md`, confirmed 2026-12-11):
- `OnLeaveFailed { state, failure, ctx in … }` in `Rules`;
- `public struct ResolverFailure { code, description }`;
- `LandContext.resolverFailure: ResolverFailure?`.

The plan only names the parameter order: the failure comes before the context, as typed resolver outputs come before it in `OnLeave`.

**Public API this plan changes beyond #1326's decision:**
- `LandKeeper.leave`'s answer to a failed leave (§3.1 item 7);
- `ResolverDeadlineMetrics.Snapshot.onLeaveResolverFailures`, an additive field;
- `onLeaveDropped`'s narrower count (§3.1 item 4).

**Maintainer items.** F4-0's code waits for both answers; this plan doesn't.
- The record minor goes 3.7 → 3.8 (§3.1 item 6; the war room's `d1326-record-minor`, recommended: bump).
- A failed leave's reply (§3.1 item 7; proposal: success; the alternative: keep the error).

## 5. Checked at F4

- **#1326**: closed by F4-0.
- **#1069** (a session stays bound in the adapter after a keeper-only leave): adapter state. The leave flow doesn't change it. F4c re-reads it against the flow and re-files it under the adapter's step (#1335 §5) if it still holds.
- **#993** (a routed rejoin on a never-returning OnLeave resolver holds its membership queue when the deadlines are off): the flow doesn't bound a resolver with the deadlines off. Same re-check and re-file as #1069.

## 6. Pull requests

| PR | Track | Carries |
|---|---|---|
| F4-0 | full (keeper state, replay) | #1326: `OnLeaveFailed`, `ResolverFailure`, `ctx.resolverFailure`, the failure item, record and replay (3.8), the reply (§3.1 item 7), the counters, the experiment's gates and the docs |
| F4a | full (keeper flow) | `leave` and `takeoverLeave` behind `KeeperLeavePath` (default `drive`), one link builder; the differential runs both paths; `.onLeave` in perform's `.flow` branch, with the seam's filing; after F5c |
| F4b | full | The flip: `KeeperLeavePath`'s default becomes `flow`, and its caller sweep |
| F4c | light | Deleting the drive leave and `KeeperLeavePath`; #1069 and #993 re-checked |

F4-0 doesn't depend on #1238; F4a does (PR 2).

## 7. Tests

- **F4-0**, all red first on today's drop:
  - a throwing resolver with OnLeaveFailed declared: OnLeaveFailed runs and OnLeave doesn't;
  - the same without OnLeaveFailed: OnLeave runs with nil outputs and `ctx.resolverFailure`;
  - a deadline instead of a throw: the same two rows, with `code == "timeout"` and the fixed description. The deadline override runs with a resolver that never returns (ResolverDeadlineTests:394's shape), so the outcome doesn't depend on timing. A manual-clock seam for the deadline is a follow-up;
  - a takeover whose kick's OnLeave resolvers fail: the old entry's handler runs, and the new session's OnJoin follows it. RejoinHoldsPlaceTests' #1326 row changes from "OnLeave dropped" to "OnLeave ran with the failure". Its log helper `onLeaveDropped` (:165, used at :250 and :305) matches the old warning text, so it moves to the new text;
  - the reply rows (§3.1 item 7): a failed leave answers success on a tick land and on a tickless land; a drain during the failing resolvers still throws `landClosed`, and `onLeaveDropped` counts it;
  - the counters: one failed leave gives `onLeaveResolverFailures == 1` and `onLeaveDropped == 0`;
  - a `DeterminismCheck` row with a timed-out OnLeave resolver whose OnLeaveFailed writes `description` into the state: A and B agree;
  - a replay of each on a tick land and a tickless land: 0 mismatches;
  - a drain during the failing resolvers: still dropped, `landClosed`.
- **F4a**, each red first:
  - P3 on both definitions: a throwing resolve link's value reaches the append link, and OnLeaveFailed runs;
  - a `takeoverLeave` wakes the join parked on `.leaveEnd(player, generation)` on both of its exits, applied and dropped by a drain, so `endLeaveInFlight` runs on both;
  - a takeover join's intake doesn't supersede the `takeoverLeave` it waits for (P5's row: a mutant that adds the player's scope to the leave flow fails it);
  - each drain exit, on `leave` and on `takeoverLeave`: the window ends (a parked join wakes), `onLeaveDropped` counts it once, and `leave`'s caller gets `landClosed`: (1) a drain before the leave begins, (2) a drain during its resolvers, (3) a drain between the append and the input turn (tickless; this one also on the drive path, for the count);
  - a stop with a player present, then that player's leave: the leave's `onDrain` ends its window, and the land drains (the window gap above; a mutant that drops `endLeaveInFlight` from `onDrain` leaves the land undrained within the row's bound);
  - a takeover's leave flow begins from the begun leave and runs `leaveBegin` once. A drain while it runs answers the parked join `landShuttingDown`. Every leave row runs on both paths (the core differential's leave cells, plus `KeeperTestHarness`'s leave form). The census counts the flow's links. Every flow's lost-wait check stays on.

## Probes

- `Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P1-optional-failure-field.swift`: a nil `resolverFailure` leaves an encoded record byte-identical, with both of the recorder's `JSONEncoder` settings. An old record decodes in the new shape, and a record with the field decodes in the old shape with the field ignored. Compiled and run.
- P2, not probed: what an older reader does with the field. P1 (c) shows it decodes and ignores the field. The record's minor rules (ActionRecorder.swift:255-298) make a 3.7 reader refuse a 3.8 record. Hence §3.1 item 6's bump, a maintainer item.
- P3, not probed: a request whose failure becomes the next link's value. The `run` closure is host code (KeeperJoinFlow.swift:486), and the resolver deadline throws inside the worker (LiveLandTurns.swift:809-818). F4a's first red-first row (a throwing resolve link reaching the append link) checks it before any other F4a code.
- P4 (rev 3), run: the engine refuses a begin whose caller doesn't match the definition's origin. `FlowBuilderTests`' rows `callersFlowBegunWithNoCaller` and `triggersFlowBegunWithACaller`, run on a Mac mini at cfb8df1d (51 tests in the suite, all passed); output in `Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P4-caller-origin.out`.
- P5 (rev 3), read at cfb8df1d, not run: a scope claim supersedes the latest instance of that scope whatever its definition (`endSupersededByClaims`, Flow.swift:2507-2524, keyed by `flows.latest[scope]`; the commit sets it, :2824). F4a's no-supersede row checks it on the keeper.

The call sites in §1 are read at 8919214e.

Rev 3.3, F4c as built:
Probes: `Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P6-reevaluation-keeper-has-no-core.swift`, run: a reevaluation keeper has no core, so X1's guard is not a reevaluation gate (output beside it). The deletion is checked by the full `swift test` on the dev Mac.

Rev 3.2, F4b as built:
Probes: none — the flip is a default, not a claim about how Swift behaves. It is checked by two full `swift test` runs on the dev Mac (debug, Swift 6.4.3), one under the new default (flow) and one under `KEEPER_LEAVE_PATH=drive`. Before that, a worker's full run on #1434 at 1d8ce11c with `KEEPER_INITIALIZATION_PATH=flow KEEPER_LEAVE_PATH=flow` passed with 0 failures.

Rev 3.1, F4a as built:
Probes: none — rev 3.1 records F4a as built, and each of its claims is a named test row in F4a's own pull request, run red first on the dev Mac (debug, Swift 6.4.3), not a plan probe. The rows: `drainFlagMeansNoPlayersAndNoLeaves` (a worker's stop-then-leave premise does not hold), `failureDuringTakeoverIntake` and `failureInTakeoverIntakeRetiresNothing` (#1414), `failedLandDuringTheResolvers`, `takeoverLeaveAppliesItsFailure`, `droppedPendingLeaveCounts`, `stopDuringTheResolvers` and `x1ReportsALeaveWithNoOwner`.

Rev 3, Review's interim NOT GO (review 6312597311):
Probes: none — the three drain exits, the tickless reply through the host's existing core input wait, and the handoff guard are read at 3e011f45 with their lines in §3.2; no claim depends on how Swift behaves. F4a's drain-exit rows check each exit, and the owner invariant is a probe F4a runs report-only before it is taken.

Rev 3, the premise read at 3e011f45:
Probes: none — a worker's read at 3e011f45 (the drain window gap, the guard against a second leave, the stale rows, and the live leave callers: KeeperMachine.swift:918, :923 and KeeperJoinFlow.swift:475; LandKeeper.swift:2100, :2114 are #612's actor leave) cites lines, and no claim depends on how Swift behaves; F4a's stop-then-leave row checks the gap.

Rev 3:
Probes: P4 run (FlowBuilderTests' caller-origin rows, output in the probes folder); P5 read at cfb8df1d, checked by F4a's no-supersede row.

Rev 2:
Probes: none — rev 2 adds call sites and test rows read at 07464011 (a worker's inventory), quoted with their lines in §3.1 items 4, 6 and 7 and in §3.2. No new claim depends on how Swift behaves.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
