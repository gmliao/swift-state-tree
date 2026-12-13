# F6c-2: the initialization's phases and box as values (#1335 §5)

Status: rev 0, for Review; P2 run (D2.2's record is parked: the initialize record isn't plain). This plan follows F6c-1 (#1438, 2dd25611), which deleted the drive initialization. The F6 plan (`2026-12-12-f6-initialization-onto-the-flow.md` §4.2, rev 0.5) split F6c and gave F6c-2 this scope: the phases and `KeeperInitializationFlowBox` as link values, `initializationFlowEnded` reading the instance's exit instead of a phase, and `initializeResolversTask`'s place as the #955 cancel.

It also closes two items the F6 plan still owes: #593's OnInitialize item, and #744, which was to be checked at F6 (§6).

Every file:line below was read at 2dd25611 (P1). Each claim is marked verified (with its probe) or hypothesis (with its first check).

## 1. What exists

**The phase.** `KeeperModel.initializationPhase` (`KeeperModel.swift:173`, enum at `:633`) has nine cases. `didInitialize` is `isOver` (`.done`, `.failed`, `.abandonedByDrain`). `initializationApplied` is `applied` (`.recording`, `.finishing`, `.startingLoops`, `.done`). Verified, P1 "the phase writes by case":
- The live path writes `.resolving` (`LandKeeper.swift:7026`), `.recording` (`:7182`), `.finishing` (`:7006`, `:7178`, `:7260`), `.startingLoops` (`:7276`), `.done` (`:7301`), `.abandonedByDrain` (`:7346`) and `.failed` (`:7365`).
- Replay (#612, `LandKeeper+ReplayLegacy.swift` `performInitialization`) writes `.replaying` (`:6998`), and through the shared segments `initializeFinish`, `initializeDone` and `initializeFail` it writes `.startingLoops`, `.done` and `.failed`.
- On the live path the four middle phases say only where the instance is. One read uses them for something else: `initializationFlowEnded` classifies a stopped instance by phase. `.notStarted` and `.resolving` end by drain, and `.recording`, `.finishing` and `.startingLoops` end done with no loops (P1 "classifies the exit by phase"). The applied/not-applied split is load-bearing there. The drain also needs it (`stateIsSetUp`, `LandKeeper.swift:6824`; `KeeperDrainFlow.swift:169`; `KeeperMachine.swift:2163`).

**The box.** `KeeperInitializationFlowBox` (`LiveLandTurns+FlowAccess.swift:16`) has six slots (P1 "the box's slots"):
- link → owner: `resolving` (a `KeeperInitializeResolving`, with closures, a `LandContext` and the #955 cancel handle);
- owner → link: `resolved` (`Result<LandContext, any Error>`, `cancelled`);
- link → host: `owedOutputs` (a `KeeperInitializeOwedOutputs` holding a `LandContext`);
- host → owner: `stagedRecord` and `submission` (a `RecorderSubmission`, which wraps a Task);
- link → host: `owedLoopStart` (`UInt64?`).

Only `stagedRecord` and `owedLoopStart` are plain. A link value must be `FlowValue`, which is `PlainData` (P1, `Flow.swift:1123`).

**How the join flow does it** (verified, P1):
- Its non-plain resolver inputs are parked in `KeeperFlowReads` by the prepare link and taken once by the worker (`parkResolverInputs`/`takeResolverInputs`, `KeeperJoinFlow.swift:275`, `:281`; the stated exception to §7.4 item 4).
- The worker returns a plain `KeeperJoinResolved` with `[String: HeldResolverOutput]` (`:93`; `HeldResolverOutput` is `@PlainData`, `LandContext.swift:361`).
- The verdict rebuilds a context from those outputs.
- The host reads the commit's value only through `FlowEntryResult.handoffs`, which the engine stages only for an instance with a caller (`Flow.swift:2510`).
- The initialization begins with `caller: nil` (`KeeperMachine.swift:1885`), so it gets no handoff.
- `FlowRecord.link` and `.value` are `package`, so the host can read a live instance's link and value (`Flow.swift:928`–`930`). Once the instance has ended, though, its record is gone.

**What the owed outputs need.** The host's `initializeOwedOutputs` reads `owed.ctx` only to pass it to `initializeTickRecord`. That function reads only `ctx.getAllResolverOutputs()` (P1, `LandKeeper.swift:7248`, `:7204`). So the plain part is: the sequence, the tick ID, the resolver outputs, and the record (`ReevaluationRecordedInitialize`, which is `Codable` but not `@PlainData`, `ReevaluationSyncStream.swift:426`).

**The failure.** `initializeFail` records `LandInitializationError(underlying: error)` on the side (`LandKeeper.swift:7362`). The waiters get that error, and its underlying error is the resolver's `any Error`, which is not plain.

**The #955 cancel.** `KeeperTurnSide.initializeResolversTask`:
- set by the begin (`LandKeeper.swift:7028`);
- cancelled by `failLand` (`:5487`);
- cleared by `initializeResolved` (`:7085`) and `initializationFlowEnded` (`:7315`);
- read by the debug field `holdsInitializeResolversTask` (`KeeperSideStore.swift:165`), which six KCD rows pin.

## 2. Design

### D1. The live phase becomes an outcome; "applied" becomes its own fact

On the live path, the instance is the progress. `initializationInstance` names it, and the engine's record has its link. The model keeps the outcome:
- not started;
- in flight (the instance is live);
- `.done`, `.failed` or `.abandonedByDrain`.

It also keeps one plain fact, `initializationApplied: Bool`, written by `initializeApply` when OnInitialize applied. A land without OnInitialize has none to apply, and the drain already reads the definition for it (`:6824`).

- The live path stops writing `.resolving`, `.recording`, `.finishing` and `.startingLoops`. `initializeFinish` and `initializeDone` keep writing `.startingLoops` and `.done` for replay. The live path calls a split variant, or the shared segment takes a `live` flag. The choice is made at the build, by whichever leaves fewer branches.
- `initializationFlowEnded` reads `initializationApplied` instead of the phase: not applied ends by drain, applied ends done with no loops. The cases it reads today map one to one: `.notStarted` and `.resolving` are exactly "not applied", and `.recording`, `.finishing` and `.startingLoops` are exactly "applied" (§1).
- Tests that read a middle phase read the instance's link label instead, through a harness accessor (`initializationLink`). Four KCD rows read `.recording` (`:3980`, `:4015`, `:4185`, `:4407`). Hypothesis: `flows.records[instance].link` names the gate a held instance rests at. First check: the accessor in the F6c-2 build on the record-gate row (`drainDuringTheInitializeRecordDefersTheCoreEnd`).
- Replay keeps `.replaying` and `.startingLoops` until #612. The enum keeps those cases. `.resolving`, `.recording` and `.finishing` go once no writer is left; that is verified at the build by the compiler, since the switches are exhaustive.

### D2. The box becomes three values and one parked owner slot

1. **The resolvers' ask and result (link values).**
   - The begin parks the non-plain inputs in `KeeperFlowReads`, under the instance, as the join parks its own: `executors`, `resolverContext`, the base `LandContext` and the #955 cancel handle.
   - Its link value is a plain `KeeperInitializationAsk { sequence, sequenceAfterTake }`.
   - The worker takes the inputs once and runs the resolvers. It returns a plain `KeeperInitializationResolved { sequence, sequenceAfterTake, outcome, cancelled }`, with `outcome` one of `.outputs([String: HeldResolverOutput])`, `.timedOut` or `.threw`.
   - The error of `.timedOut` and `.threw` is not plain, so the worker parks it under the instance and the apply link takes it. It is the one non-plain value going owner → link, and it follows the join's stated exception.
   - The `initialize` apply link rebuilds the context from the outputs, as `joinResolveVerdict` does. Hypothesis: `makeContext(…, resolverOutputs:)` gives OnInitialize the same context `resolving.ctx` plus `getAllResolverOutputs` gives today. First check: the frames row pins (`InitAndDrainSegmentTests`' two record rows, `57d82113601def3f`) and `InitializeTwoStageTests` at the build.
2. **The owed outputs (a model value).** The apply link writes a plain `KeeperInitializeOwed { sequence, tickId, resolverOutputs, record }` to the model, and the host takes it after the entry. This works with or without a recorder, where the instance may already have ended. The record can't be in it. P2 (verified, red) adds `@PlainData` to `ReevaluationRecordedInitialize` and its `ReevaluationRecordedServerEvent`, and the build fails: two of the event's fields aren't plain, and its stored fields include `payload: AnyCodable`. So the model value carries `{ sequence, tickId, resolverOutputs }`, and the record (`ReevaluationRecordedInitialize?`) is parked in the instance's `KeeperFlowReads` row by the apply link and taken by the host after the entry. That is a link → host transfer through the exception, the one place this design uses the exception outside owner work. Making the recorded event plain (a canonical-bytes payload, as `RecordedResolverOutput` did, #700 K1b-1) would remove it, but that is a record-format change and out of scope.
3. **The loop start (a model value).** The end link sets `owesLoopStart` in the model. The epoch is already the model's `loopEpoch` (`KeeperInitializationFlow.swift:163`). The host takes the flag after the entry, as it takes `owedLoopStart` today.
4. **The record's submission (a parked owner slot).** It is a Task made in the step's flush, so it can't be a value. The host parks it under the instance in `KeeperFlowReads` after the flush (`fillSubmission` today), and the record gate's worker takes it once. This is the join's exception again, owner → owner.

With these, `KeeperInitializationFlowBox` goes. `KeeperFlowReads` gains one per-instance initialization row (inputs, error, submission), cleared at the instance's end as the box is today (`clear()`, Codex S4 on #1413).

**Why not an engine handoff for a callerless instance.** That would be a core change (`Flow.swift:2510`) for one adopter, and the two host-owed values are plain and fit the model. If Review sees a second adopter (F5's drain flow also begins without a caller, `flowBeginTeardown` at `KeeperMachine.swift:1876`), the core change is the better cut, and it goes first as its own PR (the "core gap → fix the core first" rule).

### D3. The #955 cancel moves with the parked inputs

The cancel handle is parked with the inputs (D2.1). `failLand` cancels it through `behavior.flowReads` instead of `side.initializeResolversTask`. Hypothesis: `failLand`'s step reaches `behavior.flowReads`. First check: `LandKeeper.swift:5487`'s enclosing function at the build. `holdsInitializeResolversTask` reads the parked row, and the six KCD rows keep their meaning. The census row `turnSide.initializeResolversTask` (`KeeperCensusTests.swift:216`, `:381`) goes.

### D4. The #612 boundary

These stay until #612, because replay uses them (P1 "the replay path's requests and segments"):
- `.replaying`, `.startingLoops`;
- `initializeBegin`'s replay branch, `initializeAfterReplayHeader`, `initializeFinish`'s `.startLoops` request, `initializeDone`;
- `KeeperInitializeRequest`'s `.checkReplayHeader`, `.runReplayBeforeTickZero`, `.startLoops`, `.done`;
- `LandKeeper.configureLoops()`.

The §7 sub-model move of the initialization fields (`initializationPhase`, `initializationInstance`, `initializationFailure`, `endsCoreAfterInitialization`, `stopAwaitsInitialization`; inventory §9b) waits for both F6c-2 and #612. F6c-2 adds `initializationApplied` and the two owed values to that group, and does not move the group.

## 3. Out of scope

- #762 (the loops on core timers) is F6d.
- `loopEpoch` stays.
- #744 (below).
- Moving the initialization fields into a sub-model (D4).

## 4. Pull requests

One PR, full track (turn core). Its order inside the branch:
1. The parked row and the plain values.
2. The phase split.
3. The tests' link accessor.

If Review prefers the engine handoff (D2), that core PR goes first and this PR shrinks by the two model values.

## 5. Tests

- **Unchanged in meaning:** every KCD row that reads `.done`, `.failed` or `.abandonedByDrain`; the six `holdsInitializeResolversTask` rows; `InitAndDrainSegmentTests`' pinned frames; `InitializeTwoStageTests`.
- **Rewritten:** the rows that read `.recording` (and `initializationApplied` where they read `.applied`) use the link accessor and the new field.
- **New:**
  - a row where the apply link takes a parked error, for both `.timedOut` and `.threw` with `.failLand`, whose waiters get `LandInitializationError` with the same underlying error;
  - a row where the instance ends at the drain seam with an error, inputs or a submission still parked, and the row is cleared (S4's twin);
  - a census row for the parked initialization row.
- **Mutants (cloud):**
  - `initializationFlowEnded` reads `!initializationApplied`: the two "ends by drain" rows go red;
  - the host drops `owesLoopStart`: `initializationStartsLoops` goes red;
  - the worker returns `.outputs` for a `.failLand` throw: the new failure row goes red.

## 6. Owed items

- **#593's OnInitialize item (two-phase or not): done in code.** OnInitialize has `validate`/`apply` (`LandDSL+Chain.swift`). A refusal fails the initialization with nothing written or recorded, and waiting calls get the refusal. Replay checks it at both sites. `InitializeTwoStageTests` pins each of these: `:524` (a refusal records nothing), `:541` (nothing runs or goes out after validate refuses), `:667` (waiting calls get the refusal) and `:600` (both replay sites). Main ticks #593's item and #1335's "F6 plan decides #593's OnInitialize item" when this plan lands.
- **#744: checked at F6, not decided by it.** #744 asks whether a refused initialization should tell the client not to retry (a wire change) or make the server back off (per land type or key), and what the creator sees. Neither depends on the initialization's shape: the flow answers the waiters with `LandInitializationError` and the join with the retryable `JOIN_DENIED`, as the drive did. #744 stays open as a maintainer decision. Main ticks #1335's "checked at F6: #744" with that note.

## Probes

Rev 0, P2:

`Notes/plans/probes/2026-12-13-f6c2-initialization-values/P2-record-plaindata.md` (output `Notes/plans/probes/2026-12-13-f6c2-initialization-values/P2-record-plaindata.out`, at 2dd25611, Apple Swift 6.4.2, `swift build --target SwiftStateTree`): `@PlainData` on the initialize record and its server event doesn't compile, so D2.2's record is parked, not a model value.

Rev 0:

`Notes/plans/probes/2026-12-13-f6c2-initialization-values/P1-reads.sh` (output `Notes/plans/probes/2026-12-13-f6c2-initialization-values/P1-reads.out`, at 2dd25611, read-only greps on the dev Mac). It verifies every §1 claim and D4's replay list. Assumptions, each with its first check in §2: the link accessor (D1), the rebuilt context (D2.1), and `failLand` reaching `flowReads` (D3).
