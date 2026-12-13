# F6c-2: the initialization's phases and box as values (#1335 §5)

Status: rev 3, the S3 rows as built on #1442 (no weak reference to the recorder: a parked submission keeps only its handle and result). Rev 2: Review r2 GO with one nit folded (D2.3's order within one entry). Rev 1: Review r1 answered (§7: MF1, S1–S3, the nit). Rev 0 plus P2 (D2.2's record is parked: the initialize record isn't plain). This plan follows F6c-1 (#1438, 2dd25611), which deleted the drive initialization. The F6 plan (`2026-12-12-f6-initialization-onto-the-flow.md` §4.2, rev 0.5) split F6c and gave F6c-2 this scope: the phases and `KeeperInitializationFlowBox` as link values, `initializationFlowEnded` reading the instance's exit instead of a phase, and `initializeResolversTask`'s place as the #955 cancel.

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

It also keeps one plain stored fact, `onInitializeAppliedInFlight: Bool`, which `initializeApply` writes when OnInitialize applied. `initializationApplied` stays derived, so it holds on both paths (rev 1, MF1): `onInitializeAppliedInFlight || initializationPhase.applied`, where `.applied` keeps `.startingLoops` and `.done`, the two applied phases that replay still writes. Replay never calls `initializeApply`; it runs OnInitialize itself (`LandKeeper+ReplayLegacy.swift:159`). The derived form gives replay today's answer without a write on that path. A land without OnInitialize has none to apply, and both drains already read the definition for it (`:6824`, `KeeperDrainFlow.swift:169`).

- The live path stops writing `.resolving`, `.recording`, `.finishing` and `.startingLoops`. `initializeFinish` and `initializeDone` keep writing `.startingLoops` and `.done` for replay. The live path calls a split variant, or the shared segment takes a `live` flag. The choice is made at the build, by whichever leaves fewer branches (rev 1, the nit). Either way, two rows must stay green: `KeeperCoreDifferentialTests.initializationStartsLoops` (`:4285`, live, the loop start) and `InitializeTwoStageTests.replayedRefusalFailsTheCheck` (`:600`, replay at both sites, tick and tickless). So must the reevaluation rows that run `initializeFinish`/`initializeDone`. A segment that serves one path only gets a precondition on `behavior.config.mode`.
- `initializationFlowEnded` reads `onInitializeAppliedInFlight` instead of the phase (live only, so the derived form's replay half never applies there): not applied ends by drain, applied ends done with no loops. The cases it reads today map one to one: `.notStarted` and `.resolving` are exactly "not applied", and `.recording`, `.finishing` and `.startingLoops` are exactly "applied" (§1).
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

   **Taken exactly once (rev 1, S1).** `initializationFlowAfterEntry` (`KeeperMachine.swift:1900`) takes `KeeperInitializeOwed?` and `owesLoopStart` and resets both to nil/false in the same entry, before it acts on them. Nothing else reads them, so a second entry finds nothing to act on. A debug assert in `initializationFlowEnded` checks both are empty when the instance ends, with the message "F6c-2: the initialization ended with an owed record or loop start untaken".

   **Order within one entry (rev 2, the r2 nit).** `initializationFlowAfterEntry` (`KeeperMachine.swift:1900`) does three things in order:
   1. It takes the owed outputs and the parked record, and stages the record in a host step (`:1902`–`:1906`).
   2. It takes the loop start (`:1909`).
   3. Only then does it call `initializationFlowEndIfDue` (`:1910`), whose `initializationFlowEnded` clears the parked row.

   So an entry that ends the instance takes what that entry owed before the clear. The collision case is a final check that takes a land failure and settles the entry, ending the instance in that same entry. The record is still taken and staged: a settled entry keeps OnInitialize's write, makes no port call, and stages its record, as the drive did (`settled:`, `:1895`–`:1899`, Review on #1413). What the clear drops is only what no later step can use: the parked submission whose record gate won't run, plus any inputs or error left by an exit before the apply. That is what today's `clear()` drops. The F6c-2 PR keeps this order, and the S1 row's second variant pins it: a settled final check in the applying entry, with the record staged once and nothing left parked. New row (§5): an entry that stages the owed outputs, then a second host entry in the same step's drain (a queued input), and the record and the loop start each appear once (`initializeTickRecord` count 1, `startFlowLoops` once).
4. **The record's submission (a parked owner slot).** It is a Task made in the step's flush, so it can't be a value. The host parks it under the instance in `KeeperFlowReads` after the flush (`fillSubmission` today), and the record gate's worker takes it once. This is the join's exception again, owner → owner.

With these, `KeeperInitializationFlowBox` goes. `KeeperFlowReads` gains one per-instance initialization row (inputs, error, submission), cleared at the instance's end as the box is today (`clear()`, Codex S4 on #1413).

**Cleared on every end (rev 1, S3; P3).** In production, the core ends only after the initialization has ended. `endCore` has three callers. `drainEnded` calls it when `didInitialize` (`KeeperMachine.swift:1840`). Otherwise it defers to `endCoreAfterInitializationIfDue` (`:1812`), which runs from `initializationFlowEndIfDue` after `initializationFlowEnded` has cleared the row. The third, `.endCoreForTesting` (`:1021`), can end the core with the instance live, and `flowEndAll` then drops it without `initializationFlowEnded`. Today that path leaves the box filled. So `endCore` also clears the initialization row, before `flowEndAll`. What stays parked otherwise is the submission's Task handle and its result, the parked inputs' executors and context, and a late resolver result. These then go with the core's end, not with the keeper (#1430's `failureClosedPort` lesson: keep nothing past the end). A parked submission doesn't keep the recorder alive: a running Task retains its own closure until it completes, whether or not the box keeps its handle. New rows (§5): the core's end while the resolver is held, then the row is empty (`holdsInitializeResolversTask == false`, `initializationParkedIsEmpty`); and a box-level row in which a parked submission is gone after `clear()` (`isEmpty`, and `takeRecord` finds none). Rev 3 (Review on #1442): this replaces rev 1's weak reference to the recorder, which couldn't tell a cleared box from an uncleared one.

**Why not an engine handoff for a callerless instance.** That would be a core change (`Flow.swift:2510`) for one adopter, and the two host-owed values are plain and fit the model. F5's drain flow is not a second adopter (rev 1, S2; P3). It also begins without a caller (`flowBeginTeardown`, `KeeperMachine.swift:1876`). But it hands its host no value: its end check `drainFlowEndIfDone` reads only the model (`drainPhase`, `destructionFinished`, the teardown records). Its non-plain values (`teardownPort`, `teardownRandom`) are owner-side fields that its own links set (`KeeperDrainFlow.swift:165`, `:168`) and clear (`:132`, `:133`); none crosses to the host. So no core change comes first. A later flow that must hand a host a value after its instance ends would be the second adopter, and then the engine handoff is the better cut.

### D3. The #955 cancel moves with the parked inputs

The cancel handle is parked with the inputs (D2.1). `failLand` cancels it through `behavior.flowReads` instead of `side.initializeResolversTask`. Hypothesis: `failLand`'s step reaches `behavior.flowReads`. First check: `LandKeeper.swift:5487`'s enclosing function at the build. `holdsInitializeResolversTask` reads the parked row, and the six KCD rows keep their meaning. The census row `turnSide.initializeResolversTask` (`KeeperCensusTests.swift:216`, `:381`) goes.

### D4. The #612 boundary

These stay until #612, because replay uses them (P1 "the replay path's requests and segments"):
- `.replaying`, `.startingLoops`;
- `initializeBegin`'s replay branch, `initializeAfterReplayHeader`, `initializeFinish`'s `.startLoops` request, `initializeDone`;
- `KeeperInitializeRequest`'s `.checkReplayHeader`, `.runReplayBeforeTickZero`, `.startLoops`, `.done`;
- `LandKeeper.configureLoops()`.

The §7 sub-model move of the initialization fields (`initializationPhase`, `initializationInstance`, `initializationFailure`, `endsCoreAfterInitialization`, `stopAwaitsInitialization`; inventory §9b) waits for both F6c-2 and #612. F6c-2 adds `onInitializeAppliedInFlight` and the two owed values to that group, and does not move the group.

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
- **Rewritten:** the rows that read `.recording` use the link accessor. The rows that read `initializationApplied` keep reading it, since it stays derived (D1).
- **New:**
  - a row where the apply link takes a parked error, for both `.timedOut` and `.threw` with `.failLand`, whose waiters get `LandInitializationError` with the same underlying error;
  - a row where the instance ends at the drain seam with an error, inputs or a submission still parked, and the row is cleared (S4's twin);
  - a census row for the parked initialization row;
  - S1: the owed outputs and the loop start taken once across two host entries (D2.3);
  - S3: `.endCoreForTesting` while the resolver is held clears the row, and a box-level row shows that `clear()` drops a parked submission (D2).
- **Mutants (cloud):**
  - `initializationFlowEnded` reads `!onInitializeAppliedInFlight`: the two "ends by drain" rows go red;
  - `initializationApplied` loses its `initializationPhase.applied` half: the reevaluation rows that read `lifecycleFlagsForTesting().initializationApplied` after a replayed initialization go red. If none does, the PR adds one (MF1's pin);
  - `initializationFlowAfterEntry` doesn't reset the owed value: the S1 row goes red;
  - `endCore` doesn't clear the row: the S3 row goes red;
  - the host drops `owesLoopStart`: `initializationStartsLoops` goes red;
  - the worker returns `.outputs` for a `.failLand` throw: the new failure row goes red.

## 6. Owed items

- **#593's OnInitialize item (two-phase or not): done in code.** OnInitialize has `validate`/`apply` (`LandDSL+Chain.swift`). A refusal fails the initialization with nothing written or recorded, and waiting calls get the refusal. Replay checks it at both sites. `InitializeTwoStageTests` pins each of these: `:524` (a refusal records nothing), `:541` (nothing runs or goes out after validate refuses), `:667` (waiting calls get the refusal) and `:600` (both replay sites). Main ticks #593's item and #1335's "F6 plan decides #593's OnInitialize item" when this plan lands.
- **#744: checked at F6, not decided by it.** #744 asks whether a refused initialization should tell the client not to retry (a wire change) or make the server back off (per land type or key), and what the creator sees. Neither depends on the initialization's shape: the flow answers the waiters with `LandInitializationError` and the join with the retryable `JOIN_DENIED`, as the drive did. #744 stays open as a maintainer decision. Main ticks #1335's "checked at F6: #744" with that note.

## 7. Review r1 (rev 1)

- **MF1 (replay never calls `initializeApply`): taken, with a correction to its consequence.** The premise holds (P3): `initializeApply`'s only callers are `LandKeeper.swift:7038` and `:7123`, both live, and replay runs OnInitialize itself (`LandKeeper+ReplayLegacy.swift:159`). The stated consequence does not: no reevaluated land runs its destroy handlers, whatever the flag says. Both drains gate them on `behavior.config.mode == .live` (`LandKeeper.swift:6825`, `KeeperDrainFlow.swift:170`; #826, pinned by `ShutdownTurnTests` "A re-evaluation keeper's teardown runs no destroy handler (#826)"). A stored flag written only on the live path would still have been wrong on replay: `lifecycleFlagsForTesting` (`LandKeeper.swift:635`) reports it. And the destroy guard would break silently if #826's gate ever moved. So D1 keeps `initializationApplied` derived, which is the review's second option, and stores only the live in-flight half. Reader table by path:

  | Reader | Path | Reads |
  |---|---|---|
  | `KeeperDrainFlow.swift:169` (`stateIsSetUp`) | live | derived (stored half on the live path) |
  | `KeeperMachine.swift:2163` (failure before start) | live | derived |
  | `LandKeeper.swift:6824` (reevaluation drain) | reevaluation | derived (phase half); handlers gated off by mode anyway |
  | `LandKeeper.swift:635` (`lifecycleFlagsForTesting`) | both | derived |
  | `initializationFlowEnded` (new) | live | stored half only |

  The reevaluation row: `ReevaluationDrainTests:136` is a live keeper's row ("Live keeper: forced shutdown runs all destroy handlers"), so it does not cover replay. A reevaluation row "with OnInitialize and destroy handlers" can't go red under either shape, because #826 runs no handler there. MF1's pin is instead the mutant in §5 (drop the phase half), with a reevaluation row on `initializationApplied` added if none goes red.
- **S1 (taken exactly once): taken.** D2.3's paragraph, plus a row and a mutant.
- **S2 (does F5's drain flow hand values to the host outside the model?): no.** See D2's "Why not an engine handoff" (P3). No core change comes first.
- **S3 (the parked row cleared on every end, including `endAll`): taken.** `endCore` clears it before `flowEndAll`; only the test-only end could skip `initializationFlowEnded` (P3). Plus a row and a mutant.
- **Nit (the rows that decide split segment or live flag): named in D1.**

## Probes

Rev 3:

Probes: none — wording only (the S3 rows as built on #1442; the weak-reference claim corrected).

Rev 2:

Probes: none — wording only. The order and the settled entry's record are read from `KeeperMachine.swift:1895`–`:1910` at a6f105df, the lines P3's end-path greps sit in.

Rev 1:

`Notes/plans/probes/2026-12-13-f6c2-initialization-values/P3-review-r1.sh` (output `Notes/plans/probes/2026-12-13-f6c2-initialization-values/P3-review-r1.out`, at 8e20a9a8, read-only greps on the dev Mac). It covers the reads behind §7: `initializeApply`'s callers and replay's own OnInitialize run, every `initializationApplied` reader, both drains' mode gate and #826's row, the drain flow's owner-side fields and its model-only end check, and the box's one clear and the three `endCore` callers. Assumptions: none new. S1's and S3's rows are first checked at the build.

Rev 0, P2:

`Notes/plans/probes/2026-12-13-f6c2-initialization-values/P2-record-plaindata.md` (output `Notes/plans/probes/2026-12-13-f6c2-initialization-values/P2-record-plaindata.out`, at 2dd25611, Apple Swift 6.4.2, `swift build --target SwiftStateTree`): `@PlainData` on the initialize record and its server event doesn't compile, so D2.2's record is parked, not a model value.

Rev 0:

`Notes/plans/probes/2026-12-13-f6c2-initialization-values/P1-reads.sh` (output `Notes/plans/probes/2026-12-13-f6c2-initialization-values/P1-reads.out`, at 2dd25611, read-only greps on the dev Mac). It verifies every §1 claim and D4's replay list. Assumptions, each with its first check in §2: the link accessor (D1), the rebuilt context (D2.1), and `failLand` reaching `flowReads` (D3).
