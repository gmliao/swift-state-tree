# F6: the keeper's initialization onto a flow (#1335 §5)

Status: rev 0.2, plan only. Rev 0 GO assuming (A) (Review 6304774545); rev 0.1 folds in its two shoulds and a nit. Rev 0.2: the maintainer chose (A) (2026-12-12); §3.2 settles the four things the engine looked to be missing (mac-mini-3's inventory at e7ebceaf), each with a probe; §4 splits F6a; §6 is the census. Umbrella: #1335 §5. Its items:
- F6a, F6b, F6c;
- checked at F6: #744 and #999;
- #762 (the loops on core timers);
- #593's OnInitialize item;
- #1219.

This plan comes after F5 (`2026-12-12-f5-drain-onto-the-flow.md`). A failed initialization is torn down by F5's drain flow.

## 1. What exists (read at origin/main; mac-mini-3's trace at 2361ec60)

**The live initialization is already a core drive**, with steps and effects and no await-then-mutate.
- `.initialize` (KeeperMachine.swift ~:975) runs `initializeBegin` (LandKeeper.swift ~:6863). It covers the registration backstop, the sequence take, a drain that came first (`initializeEndedByDrain`, #955), and the OnInitialize resolvers' prepare.
- `initializeDrive` (KeeperMachine.swift ~:1896) maps each `KeeperInitializeRequest` onto the core:
  1. `.runResolvers` → the effect `.initializeResolvers` (deadline #104, hold `.initializeStart`) → `.initializeResolved`.
     - On a draining land, the drain ends it (#946).
     - A timeout or `.failLand` fails it.
     - Otherwise OnInitialize's `validate`/`apply` runs (`initializeApply`, `initializeTurnBody`).
  2. `.submitRecord` → `.initializeRecord` → `.initializeRecorded`.
  3. `.finish`, a second step in the same handler.
  4. `.startLoops(epoch)`: the owner configures the loops, then sends `.initializeDone`.
  5. `.done`: the initialization waits are answered. A failure goes to `tearDownAfterFailedInitialization` (KeeperMachine.swift ~:2622).
- `InitializationPhase` (KeeperModel.swift:639) is the hand state machine. Its cases: `notStarted`, `replaying`, `resolving`, `recording`, `finishing`, `startingLoops`, `done`, `failed` and `abandonedByDrain`. Every result case preconditions on the phase it expects.
- **Arrivals**: every facade entry waits in `.awaitInitialized`, a host wait on `.initialized`. A stop parks on `.stopAfterInitialization`.
- **A land failure during the initialization**: `failLand` cancels the resolvers' box by hand (LandKeeper.swift ~:5409), and the resolved step is then ended by the drain.

**Reevaluation (#612)** is the one place left that awaits and then mutates: `performInitialization` (LandKeeper+ReplayLegacy.swift ~:181) awaits the replay header check, then the replay before tick zero (`.checkReplayHeader` and `.runReplayBeforeTickZero`; the core refuses both, KeeperMachine.swift ~:1898). It stays with #612, as F4's and F5's reevaluation paths do.

**#593's OnInitialize item is already done in code.** OnInitialize has `validate`/`apply` (LandDSL+Chain.swift:345). A live `validate` throw fails the initialization with nothing written or recorded, and replay checks it at both sites (`InitializeTwoStageTests`). The box is ticked when this plan lands.

## 2. The premise: what does a flow buy here?

The live path has no reentrancy hazard left, so F6 isn't needed for the CLAUDE.md rule. What a flow would buy:
1. **The drain and the land's failure become the engine's, not hand branches.**
   - `initializeEndedByDrain` (#955) and the `.initializeResolved` drain branch (#946) are what seam check 2 does for any flow.
   - The hand cancel of the resolvers' box on `failLand`, plus the "resolved after the land failed" handling, is what the fail-stop and the generation fence do.
   - Both #946 and #955 were real bugs in this hand code, so this is the concrete gain.
2. **#1335's end state**: "`KeeperMachine` has no drive steps, barriers or continuations for … initialization". `initializeDrive` and the phase preconditions go.
3. **One shape for every keeper path.** Join, leave, drain and initialization would all be flows. A reader learns one mechanism, and the flow checks (the lost-wait check, the tripwire, the census) cover all of them.

What it doesn't buy:
- **#999** isn't fixed by F6. It needs the land's failure to wake a tick land during the initialization, and F5-0's `landFailure` mail does that: the mail steps the core whatever the tick. #999 is checked at F5-0, and its row moves there.
- **#744** is a decision about retries (a wire change or a backoff), not about how the initialization runs. F6 keeps today's answer (`JOIN_DENIED`, retryable). #744 stays open as its own maintainer item.
- **#762** (the loops on core timers) is independent of the flow. The `.startLoops` request can stay an owner effect inside the flow. It moves to its own step, F6d, after F6c, so F6 doesn't grow a timer redesign.

Options:
- **(A) A full flow (proposed).** The initialization is a trigger flow, begun at `.initialize`. Links:
  1. begin (act): the registration backstop and the sequence take;
  2. resolvers (request), then OnInitialize's `validate`/`apply` as the link's decision;
  3. record (request);
  4. loops (request: the owner's `.startLoops` and its `.initializeDone`);
  5. end (act): the initialization waits answered.

  The commit point is link 2's apply, as today (`initializeApply` → `.recording`/`.finishing`, LandKeeper.swift ~:7085-7089), where `initializationApplied` turns true. §3.1 says what happens after it.

  A refused or failed initialization ends the flow with its exit. The host then begins F5's drain flow, using F5's pattern (§3). A drain before the commit ends the flow with `onDrain`, so `abandonedByDrain` goes. `InitializationPhase` keeps `notStarted` and `replaying` (#612), and the rest go.
- **(B) Keep the drive, and narrow #1335's end state** to "no await-then-mutate". The smallest change, but #946/#955's class stays hand-written, and the keeper keeps two mechanisms.
- **(C) Only the resolvers and the apply as a flow.** The record and the loops stay host steps. That leaves two half-mechanisms in one path, so it's rejected.

**Recommendation: (A)**, for gain 1, the bug class that already bit twice. A failed initialization and a drained one become engine exits with rows, not phases. The cost is moderate: every step already exists as a core step with an effect, so F6a mostly maps the requests onto links.

This premise was a **maintainer item**: whether F6 is worth it at all, (A) against (B). **Decision (2026-12-12): (A).** (B) and (C) are dropped.

## 3. Design (A)

- **The flow**: `initialize`, a trigger flow with no caller, begun from `.initialize`, `.unsuperseded()`, `.uncancellable()`. It declares no drain form, so the engine's defaults apply:
  - a trigger begun on a draining land is refused at its begin with `onDrain`. That is #955's "a drain that came first".
  - every later seam checks the drain, so a drain during the resolvers ends the flow at link 2's result (#946).
  - Both replace `abandonedByDrain`.
- **A failed initialization begins F5's teardown in the host's own step.** An exit body runs inside the flow's entry and can't call `flowBeginTeardown`, which is an entry. On a failed land the exit body doesn't run at all. So:
  - after the initialization's entry, the host sees the instance ended without its end link;
  - it sets the named host field `teardownOwed(.initializationFailed)`, which gets a census row;
  - a follow-up input of its own begins the teardown with that start;
  - F5's drain flow skips the destroy handlers for that start, as `stateIsSetUp` does today (LandKeeper.swift ~:6733).
- **Arrivals**: unchanged. They are host waits on `.initialized`. The flow's end answers them, and so does F5's teardown on a failed or drained land (`answerEndedPlainWait`).
- **Stop during the initialization**: unchanged. It parks on `.stopAfterInitialization`, and the flow's end releases it.
- **A land failure during the initialization**: the fail-stop settles the flow at its next event. The teardown is F5's failure start (`startFailureTeardownIfNeeded`), not the initialization's, so this flow begins nothing. A failed land skips the destroy handlers on an initialization that never applied (`stateIsSetUp`, LandKeeper.swift ~:6733), as today.
- **The record**: the initialize record and tick 0's lifecycle item are unchanged. The record request carries the same submission.

### 3.1 After the commit point (mac-mini-3's trace at a8727e7a)

Only two windows come after the apply: `.recording` and `.startingLoops` (`.finishing` has no await). Today:
- A stop parks on `.stopAfterInitialization` until the initialization is done.
- No empty-room timer is armed yet.
- So a drain in those windows comes only from a land failure.

Under (A), on a failed land:
- **Link 3, the record.** Its request was filed in the apply's committed step, so its worker still runs and the recorder takes the record, as today (the effect awaits `taken()`, and `failLand`'s terminal entry comes after it). The record isn't cut, and replay sees OnInitialize applied together with its record. The result's step then settles the flow: no loops start, and the instance waits for the land's end.
- **Link 4, the loops.** Loops the owner already started are ended by the failure's flush (`cancelLoops()`, LiveLandTurns.swift ~:757), as today. The loops' result settles the flow.
- **A named change: the initialization's waiters.** Today a failure in `.recording` still ends in phase `.done`, so the waiters get success, and their calls then get `landClosed`. Under (A) the flow never reaches link 5, so F5's teardown answers the waiters with the land's end. The caller's outcome is the same refusal, but it arrives one step earlier. A row pins it.

Rows:
- the existing pins, InitAndDrainSegmentTests T2 (:360, held at the record) and T2b (:387, failure while held at the record: the teardown finishes, the destroy handlers run, no tick loop), on both paths;
- **new, before F6a** (a pre-row on today's drive, since no test holds this window today): a land failure while the loops start ends the loops already started, and the land tears down;
- the waiters' answer after a failure in the record window (the named change).
- **The selector**: `declareInitializationFlow()`, as F1's and F5a's were, read by the core differential and the NIO harness.
- **#1219**: `KeeperKey.initialization` is still unused once the flow keys its instance with `flowKey`, so F6c deletes it. `.entry` and `.syncBinding` are left to #1219's own step.

### 3.2 Four design decisions (rev 0.2)

mac-mini-3's inventory (read only, at e7ebceaf) found the live initialization already shaped as a flow: each synchronous segment returns a `KeeperInitializeRequest`, and the resolvers, the record and the loops are each a request and a turn input. It named four things the engine looked to be missing. The probes P-a, P-b and P-c (below, at ad3ccb18) settle what the engine does today. None of the four needs a new engine feature.

**(a) The loops link: a request whose worker acts on the host.** Today `.startLoops(epoch)` is an emit to the owner, and the owner answers with a `.initializeDone` input that carries the two flags. Under (A), link 4 is a request. Its worker makes the owner's start with a fenced value act (`FlowWorker.act`, D64) through a keeper access, and the act's value is the two flags.
- The access is a new `KeeperFlowAccess`, with one operation: configure the loops for `epoch` and return the flags. The adapter's `AdapterAccess` is the precedent. It carries the lint's `@available(*, unavailable) … : Sendable` and an empty `customMirror`.
- `.startLoops` and `.initializeDone` go. The act runs on the core's actor in the fence's segment, the same isolation `configureLoops` has today.
- `loopEpoch` stays: the loop tasks still carry it on every `.tickDue` and `.syncDue`. A stale loop's input is still dropped by epoch, and that is F6d's ground.
- The flow itself matches nothing by epoch. A loops result from an earlier instance can't reach this one, because the seam fences the result.
- **Limit, from P-a:** the act is not refused on a land whose failure the engine hasn't recorded yet. A failure posted while the worker runs lets the act configure the loops, and the instance settles at a later step (P-a "failed": `acts=[true]`, one live instance, no exit). Loops started that way are ended by the failure's flush (`cancelLoops()`, LiveLandTurns.swift ~:742-749), as today, so the flow claims no more than today's drive does.

**(b) The drain's start after the initialization: one owed field, replacing `stopAwaitsInitialization` and `endsCoreAfterInitialization`.** Today a stop during the initialization parks (`stopAwaitsInitialization`, KeeperMachine.swift ~:1207). A drain that finishes in the loops window ends the core after the initialization (`endsCoreAfterInitialization`, ~:1177, r7 #1004). Under (A):
- A stop during the initialization sets a host field, `drainOwedAfterInitialization`, with a census row. It keeps today's meaning: the stop waits for the initialization, and OnInitialize isn't cut by a stop.
- The host begins the drain in the step where the initialization's instance ends, by any exit, read with `flowIsLive` after that step's entry. This is the pattern of F5a's `teardownOwedAfterTick`.
- A land failure is the other way into a drain during the initialization. P-b shows that it always ends the instance at its next seam:
  - a drain at the resolvers ends it with nothing applied (#946);
  - at the record it keeps the commit, and neither the record's decision nor the loops run;
  - at the loops it ends after the act;
  - a drain that came first refuses the begin (#955).
  
  Each of these ends with exit `drain` and no live instance. So an owed drain always gets its step, and no second flag is needed for the core's end.
- Both old fields go in F6c.

**(c) One instance: the host's ticket, not an engine rule.** P-c shows that the engine runs two instances of one trigger definition side by side (`live true true`). So the keeper keeps it to one:
- `startOwned` already sends `.initialize` once (`ownedInitialize`, LiveLandTurns.swift ~:521-525);
- `.initialize`'s handler stores the begun instance (`initializationInstance: FlowInstanceID?`, census row), and a second `.initialize` that finds it set does nothing.

The off-phase preconditions (KeeperMachine.swift ~:999, 1009, 1017, 1029, 1985) become checks of that ticket. `InitializationPhase` keeps `notStarted` (the keeper's twin copy, `coreTwin`, requires it, and `defersInitialization` relies on it), and `replaying` (#612).

**(d) Reevaluation stays the keeper's actor code (#612).**
- Only a live core begins the initialization: `LiveLandTurns.startOwned` is the one sender of `.initialize` (LiveLandTurns.swift:525). A reevaluation keeper runs `performInitialization` (LandKeeper+ReplayLegacy.swift:85, :181), which awaits the replay header check and the replay before tick zero.
- F6 doesn't touch that path. The replay before tick 0 keeps its order by actor serialization, as today. Moving it onto the core needs an explicit barrier, which is #612's design, not F6's.
- Every replay row stays unchanged (§5).

**Kept exact:**
- **#999's boundary.** F5-0's `landFailureBody` applies a failure at once on a tick land when `!initializationApplied, !didInitialize`. Under (A), `initializationApplied` is set by the commit link's apply, in the same step as today's `initializeApply`. The F5-0 row `failureSubmittedBeforeATickLandsStartFailsIt` runs on both paths in F6a.
- **The lazy start.** A keeper built under `defersInitialization` (38 uses) sends no `.initialize` until its first entry, and that stays: the flow begins in `.initialize`'s step.

## 4. Pull requests

| PR | Track | Carries |
|---|---|---|
| F6a-1 | full | `declareInitializationFlow()`; `KeeperFlowAccess` (§3.2 a); the flow with all five links; the instance ticket (§3.2 c); rows on both paths, the drain rows of P-b among them |
| F6a-2 | full | The failed initialization's exit: `teardownOwed(.initializationFailed)` begins F5's drain flow (§3); `drainOwedAfterInitialization` (§3.2 b); the record-window row (#1372) flips on the flow path. Needs F5's drain flow live (F5b) |
| F6b | full | The flip and its caller sweep |
| F6c | light | Deleting `initializeDrive`, the phases it owned, `stopAwaitsInitialization`, `endsCoreAfterInitialization`, `.startLoops`/`.initializeDone`, `KeeperKey.initialization` and their census rows (§6) |
| F6d | full | #762: the tick and sync loops on core timers |

F6a is split because its second half depends on F5b. The first half can land behind the selector while F5b is under review. A single F6a would wait for F5b.

## 5. Tests

**Every initialization row runs on both paths**:
- InitAndDrainSegmentTests: T1, T1s, T2, T2b, T3, T10, T11, T12;
- InitializeTwoStageTests;
- KeeperCorePathTests' initialization rows;
- KeeperCoreDifferentialTests :3206, :3225, :4024;
- ResolverDeadlineTests :553, SyncRegistrationTests :292, TwoPhaseHandlerTests :472, TransportRefusalTests :109;
- KeeperTestHarnessTests :621, :636, :648;
- DeterminismCheckTests :409, :431;
- the replay rows (ReplaySequenceWatermarkTests :970, TicklessReplayPassTests :499, FullStateHashTests :110 and :339, LiveRoutingPinTests :271 and :294), unchanged, since reevaluation stays the keeper's.

**New rows**:
- a drain during the resolvers ends the flow with `onDrain`, and nothing applies (#946's row through the engine);
- a land failure during the resolvers settles the flow, and the waiters get `LandInitializationError` from the teardown (#955's row through the engine);
- a failed initialization begins F5's drain flow with `.initializationFailed`, which skips the destroy handlers.

## 6. Census (rev 0.2, read at ad3ccb18 with mac-mini-3's inventory at e7ebceaf)

| What | Under (A) |
|---|---|
| `initializationPhase`: `resolving`, `recording`, `finishing`, `startingLoops`, `done`, `failed`, `abandonedByDrain` | go (the engine's record and exit) |
| `initializationPhase`: `notStarted`, `replaying` | stay (`coreTwin`, `defersInitialization`, #612) |
| `didInitialize`, `initializationApplied` | stay; set by the end link and the commit link (#999, F5's `stateIsSetUp`, `drainAfterTicks`) |
| `initializationFailure` | stays; written by the flow's exit, read by the waits |
| `stopAwaitsInitialization`, `endsCoreAfterInitialization` | go; `drainOwedAfterInitialization` replaces both (§3.2 b) |
| `loopEpoch` | stays (the loop tasks; F6d) |
| `initializeResolversTask` (side) | goes; the request's own cancellation |
| new `initializationInstance`, `drainOwedAfterInitialization`, `teardownOwed(.initializationFailed)` | host fields, each with a census row |
| `.initialize`, `.awaitInitialized`, `.initialized` and `.stopAfterInitialization` waits | stay; answered at the flow's end or by F5's teardown |
| `.initializeResolved`, `.initializeRecorded`, `.initializeDone`, `.startLoops` | go (F6c) |
| `initializeDrive`, `endCoreAfterInitializationIfDue`, `tearDownAfterFailedInitialization`; LandKeeper's live `initializeBegin/Resolved/Apply/Recorded/Finish/Done/EndedByDrain/Fail/TurnBody` | go (F6c); their bodies become the links |
| `initializeAfterReplayHeader`, `performInitialization` and its teardown | stay (#612) |

## Probes

Rev 0.2:

Probes: P-a, P-b and P-c, in `Notes/plans/probes/2026-12-12-f6-initialization-onto-the-flow/P-abc-init-flow-shape.swift`, appended to `Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift` at ad3ccb18 (Apple Swift 6.4.2, debug, `swift test --filter f6Probe`, 3 tests passed). The output (`P-abc-init-flow-shape.out`), quoted:
```
F6-Pa failed committed=[7] log=["resolvers 7", "record 7", "loops 7", "end 7"] acts=[true] liveInstances=1 exits=[]
F6-Pa plain committed=[7] log=["resolvers 7", "record 7", "loops 7", "end 7"] acts=[true] liveInstances=0 exits=["f1 done"]
F6-Pb drain-at-loops7  committed=[7] log=["resolvers 7", "record 7"] acts=[true] liveInstances=0 exits=["f1 drain"]
F6-Pb drain-at-record7  committed=[7] log=["resolvers 7"] acts=[] liveInstances=0 exits=["f1 drain"]
F6-Pb drain-at-resolvers7  committed=[] log=[] acts=[] liveInstances=0 exits=["f1 drain"]
F6-Pb drain-first  committed=[] log=[] acts=[] liveInstances=0 exits=["f1 drain"]
F6-Pc  committed=[] log=["begun Optional(f1) Optional(f2) live true true"] acts=[] liveInstances=2 exits=[]
```
- (a) is verified by P-a "plain": a trigger flow's request link acts on its host and goes on to its end. Its limit is verified by P-a "failed": a failure not yet recorded doesn't refuse the act.
- (b) is verified by P-b: every drain ends the instance at its next seam, with none left live.
- (c) is verified by P-c: the engine doesn't keep a definition to one instance.
- (d) is from read code, not a probe: the one `.initialize` sender (LiveLandTurns.swift:525) and `performInitialization` (LandKeeper+ReplayLegacy.swift:85, :181), at ad3ccb18.
- Assumption, not probed: that `KeeperFlowAccess` can call the owner's `configureLoops` inside the act. The adapter's access does the same for its own owner. F6a-1's first red row checks it.

Rev 0.1 fold-in:

Rev 0.1 fold-in:
Probes: none — wording and design from read code (mac-mini-3's post-apply trace at a8727e7a; the record request filed in a committed step keeps running, as F5's P1b shows: a settled step drops only its own staging). The pre-row and the waiters' row are F6a's red-first cases.

Rev 0:

Probes: none — the engine behaviors this plan relies on are F5's probes: P1a (a begin-only flow exits at a request seam during a drain) and P1b (a flow on a failed land settles at its next event). Both are in `Notes/plans/probes/2026-12-12-f5-drain-onto-the-flow/P1-teardown-seams.swift`, with its `.out`. The call sites in §1 are read at origin/main, with mac-mini-3's trace at 2361ec60. The keeper rows are F6a's red-first cases.
