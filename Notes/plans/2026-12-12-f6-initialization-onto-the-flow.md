# F6: the keeper's initialization onto a flow (#1335 §5)

Status: rev 0.1, plan only. Rev 0 GO assuming (A) (Review 6304774545); rev 0.1 folds in its two shoulds and a nit. Umbrella: #1335 §5. Its items:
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

This premise is a **maintainer item**: whether F6 is worth it at all, (A) against (B).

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

## 4. Pull requests

| PR | Track | Carries |
|---|---|---|
| F6a | full | The initialization flow behind `declareInitializationFlow()`, with rows on both paths |
| F6b | full | The flip and its caller sweep |
| F6c | light | Deleting `initializeDrive`, the phases it owned, `KeeperKey.initialization` and their census rows |
| F6d | full | #762: the tick and sync loops on core timers |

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

## Probes

Rev 0.1 fold-in:
Probes: none — wording and design from read code (mac-mini-3's post-apply trace at a8727e7a; the record request filed in a committed step keeps running, as F5's P1b shows: a settled step drops only its own staging). The pre-row and the waiters' row are F6a's red-first cases.

Rev 0:

Probes: none — the engine behaviors this plan relies on are F5's probes: P1a (a begin-only flow exits at a request seam during a drain) and P1b (a flow on a failed land settles at its next event). Both are in `Notes/plans/probes/2026-12-12-f5-drain-onto-the-flow/P1-teardown-seams.swift`, with its `.out`. The call sites in §1 are read at origin/main, with mac-mini-3's trace at 2361ec60. The keeper rows are F6a's red-first cases.
