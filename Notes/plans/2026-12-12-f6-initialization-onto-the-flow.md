# F6: the keeper's initialization onto a flow (#1335 §5)

Status: rev 0.7, F6c-1's scope read at the flip's merge (§4.3: keeps, deletions, the two `.startingLoops` rows' port probed (P-d), the record gate's rows, and the waiters' answer as built vs §3.1, a maintainer question). Rev 0.6: F6b as built (§4.2; MF2 decided by the maintainer on 2026-12-13: the flow's answer, `LandInitializationError`). Rev 0.5: the flip, and F6c split in two. Rev 0.4: F6a-1 as built (§4.1). Earlier revisions: Rev 0 GO assuming (A) (Review 6304774545); rev 0.1 folds in its two shoulds and a nit. Rev 0.2: the maintainer chose (A) (2026-12-12); §3.2 settles the four things the engine looked to be missing (a worker's inventory at e7ebceaf), each with a probe; §4 splits F6a; §6 is the census. Rev 0.3 folds in Review's shape GO on rev 0.2: S1 and S2 (§3.2 (b) keeps two owed acts, not one), and three nits (a second `.initialize` traps, the allocation line in §4, and F6a-1's behavior before F6a-2). Umbrella: #1335 §5. Its items:
- F6a, F6b, F6c;
- checked at F6: #744 and #999;
- #762 (the loops on core timers);
- #593's OnInitialize item;
- #1219.

This plan comes after F5 (`2026-12-12-f5-drain-onto-the-flow.md`). A failed initialization is torn down by F5's drain flow.

## 1. What exists (read at origin/main; a worker's trace at 2361ec60)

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
- **Stop during the initialization**: unchanged in what it does. It parks on `.stopAfterInitialization`, and the instance's end releases it into `admitStop` (§3.2 (b)).
- **A land failure during the initialization**: the fail-stop settles the flow at its next event. The teardown is F5's failure start (`startFailureTeardownIfNeeded`), not the initialization's, so this flow begins nothing. A failed land skips the destroy handlers on an initialization that never applied (`stateIsSetUp`, LandKeeper.swift ~:6733), as today.
- **The record**: the initialize record and tick 0's lifecycle item are unchanged. The record request carries the same submission.

### 3.1 After the commit point (a worker's trace at a8727e7a)

Only two windows come after the apply: `.recording` and `.startingLoops` (`.finishing` has no await). Today:
- A stop parks on `.stopAfterInitialization` until the initialization is done.
- No empty-room timer is armed yet.
- So a drain in those windows comes only from a land failure.

Under (A), on a failed land:
- **Link 3, the record.** Its request was filed in the apply's committed step, so its worker still runs and the recorder takes the record, as today (the effect awaits `taken()`, and `failLand`'s terminal entry comes after it). The record isn't cut, and replay sees OnInitialize applied together with its record. The result's step then settles the flow: no loops start, and the instance waits for the land's end.
- **Link 4, the loops.** Loops the owner already started are ended by the failure's flush (`cancelLoops()`, LiveLandTurns.swift ~:757), as today. The loops' result settles the flow.
- **A named change: the initialization's waiters** (not built; see §4.3). Today a failure in `.recording` still ends in phase `.done`, so the waiters get success, and their calls then get `landClosed`. Under (A) the flow never reaches link 5, so F5's teardown answers the waiters with the land's end. The caller's outcome is the same refusal, but it arrives one step earlier. A row pins it.

Rows:
- the existing pins, InitAndDrainSegmentTests T2 (:360, held at the record) and T2b (:387, failure while held at the record: the teardown finishes, the destroy handlers run, no tick loop), on both paths;
- **new, before F6a** (a pre-row on today's drive, since no test holds this window today): a land failure while the loops start ends the loops already started, and the land tears down;
- the waiters' answer after a failure in the record window (the named change).
- **The selector**: `declareInitializationFlow()`, as F1's and F5a's were, read by the core differential and the NIO harness.
- **#1219**: `KeeperKey.initialization` is still unused once the flow keys its instance with `flowKey`, so F6c deletes it. `.entry` and `.syncBinding` are left to #1219's own step.

### 3.2 Four design decisions (rev 0.2)

a worker's inventory (read only, at e7ebceaf) found the live initialization already shaped as a flow: each synchronous segment returns a `KeeperInitializeRequest`, and the resolvers, the record and the loops are each a request and a turn input. It named four things the engine looked to be missing. The probes P-a, P-b and P-c (below, at ad3ccb18) settle what the engine does today. None of the four needs a new engine feature.

**(a) The loops link: a request whose worker acts on the host.** Today `.startLoops(epoch)` is an emit to the owner, and the owner answers with a `.initializeDone` input that carries the two flags. Under (A), link 4 is a request. Its worker makes the owner's start with a fenced value act (`FlowWorker.act`, D64) through a keeper access, and the act's value is the two flags.
- The access is a new `KeeperFlowAccess`, with one operation: configure the loops for `epoch` and return the flags. The adapter's `AdapterAccess` is the precedent. It carries the lint's `@available(*, unavailable) … : Sendable` and an empty `customMirror`.
- `.startLoops` and `.initializeDone` go. The act runs on the core's actor in the fence's segment, the same isolation `configureLoops` has today.
- `loopEpoch` stays: the loop tasks still carry it on every `.tickDue` and `.syncDue`. A stale loop's input is still dropped by epoch, and that is F6d's ground.
- The flow itself matches nothing by epoch. A loops result from an earlier instance can't reach this one, because the seam fences the result.
- **Limit, from P-a:** the act is not refused on a land whose failure the engine hasn't recorded yet. A failure posted while the worker runs lets the act configure the loops, and the instance settles at a later step (P-a "failed": `acts=[true]`, one live instance, no exit). Loops started that way are ended by the failure's flush (`cancelLoops()`, LiveLandTurns.swift ~:742-749), as today, so the flow claims no more than today's drive does.

**(b) After the instance's end: two owed acts, each with its own consumer.** Rev 0.2 merged `stopAwaitsInitialization` and `endsCoreAfterInitialization` into one owed drain. Review's S1 and S2 showed that their consumers run different acts, so both stay, read at the instance's end instead of at phase `.done`.

1. **The stop** (`stopAwaitsInitialization`, KeeperMachine.swift ~:1205). A stop during the initialization parks on `.stopAfterInitialization`, as today.
   - Today `beginStopAfterInitialization` (~:2032) releases the parked callers into `admitStop`. `admitStop` runs the stop's arm 2, with its shutdown turn and the shutdown item in the record, and then the drain.
   - Under (A) the same call runs in the step where the initialization's instance ends, by any exit. The host reads `flowIsLive` after that step's entry; this is the pattern of F5a's `teardownOwedAfterTick`.
   - So a land stopped during the initialization still records its shutdown item. Beginning a bare drain would drop that item.
   - The field keeps its name and gets a census row.
   - P-b shows the instance always ends at its next seam once a drain begins, so a parked stop always gets its step:
     - a drain at the resolvers ends it with nothing applied (#946);
     - a drain at the record keeps the commit, and neither the record's decision nor the loops run;
     - a drain at the loops ends it after the act;
     - a drain that came first refuses the begin (#955).
   - `stopBegin` (~:2528) keeps its three arms:
     - arm 1, when a drain already started or the initialization failed, starts the drain with no record;
     - a tick land records the shutdown entry (`stopAfterTicks`, ~:2582);
     - a tickless land queues a `.shutdown` item, which its turn records (~:2557).
   - Red-first row, F6a-1: a stop during the resolvers, on both paths and on a tick land and a tickless one, expects the shutdown entry in the record and the stop's callers answered after it.
2. **The core's end** (`endsCoreAfterInitialization`, ~:1175). A teardown can finish before `didInitialize`: T2b, where a failure lands while the record is held. F5's drain flow then reaches its end, `drainEnded` finds `didInitialize` false, and the core's end is owed.
   - P-b doesn't cover this case. On a failed land the instance doesn't exit at a seam: it settles at its next event and waits for the land's end (P-a "failed": one live instance, no exit). That next event is the record request's result, and the record's worker returns only after the recorder `taken()` it.
   - Today the held record's `taken()` arrives as `.initializeRecorded` (~:1012). Then come finish and `.done`, and then `endCore` (~:1616).
   - **What ends the core:** the host, in the step where the initialization's instance has no request in flight left. That is either the step that settles the instance at the record's (or the loops') result, or the step that finds the instance already gone.
   - `endCore` then ends the settled instance with the rest (`flowEndAll`). So the record's `taken()` still comes before the terminal entry, as today.
   - The field keeps its name, with the new consumer, and gets a census row.
   - Probe: T2b on the flow path, in F6a-2, where the failure's teardown is F5's drain flow. It must show the record taken, then the core's end, with no step after the end. Its record dump also settles one open point: whether the initialize record sits before the failure's terminal entry in the log. It is staged at ~:1970, before the failure, so it likely does, but this is unverified.

3. **Both set, in one order.** A land can hold both: a stop during the initialization, then a failure while the record is held, and then the teardown finishes.
   - Today the initialization's end consumes them in one step, in this order: `answerInitializationWaits` → `beginStopAfterInitialization` → `endCoreAfterInitializationIfDue` (`.initializeDone`, ~:1024-1027; the drive's `.done`, ~:1997-2002, first tears down a failed initialization).
   - In that case `admitStop` takes arm 1, since the drain is done, and its callers park on `.drained`. `endCore` then answers them. No shutdown entry is recorded.
   - The stop must be admitted before the end. Otherwise `endCore` answers callers that never joined.
   - Under (A), the instance's end runs the same three calls in the same order, in one step. The two fields stay separate and are read in that order. An enum carrying both would be equivalent; F6a picks whichever reads more simply.
   - Red-first row, F6a-2: case 3 on the flow path. It expects no shutdown entry, the stop's callers answered by the core's end, and no step after the end.

Review's lesson, kept for F6c: when two flags would become one, check that each flag's consumer runs the same act.

**(c) One instance: the host's ticket, not an engine rule.** P-c shows that the engine runs two instances of one trigger definition side by side (`live true true`). So the keeper keeps it to one:
- `startOwned` already sends `.initialize` once (`ownedInitialize`, LiveLandTurns.swift ~:521-525);
- `.initialize`'s handler stores the begun instance (`initializationInstance: FlowInstanceID?`, census row). A second `.initialize` that finds it set traps (`preconditionFailure`), as today's off-phase `.initialize` does: no producer sends it, so a silent no-op would hide a broken sender.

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
| F6a-1 | full | `declareInitializationFlow()`; `KeeperFlowAccess` (§3.2 a); the flow with all five links; the instance ticket (§3.2 c); the stop owed at the instance's end (§3.2 b 1); rows on both paths, the drain rows of P-b and the stop row among them |
| F6a-2 | full | The failed initialization's exit: `teardownOwed(.initializationFailed)` begins F5's drain flow (§3); the core's end owed at the instance's last request (§3.2 b 2), with T2b on the flow path as its probe; the record-window row (#1372) flips on the flow path. Needs F5's drain flow live (F5b) |
| F6b | full | The flip and its caller sweep (rev 0.5, §4.2) |
| F6c-1 | light | Deleting the drive's arms (rev 0.5, §4.2) |
| F6c-2 | full | The phases and the box as link values (rev 0.5, §4.2) |
| F6d | full | #762: the tick and sync loops on core timers |

F6a is split because its second half depends on F5b. The first half can land behind the selector while F5b is under review. A single F6a would wait for F5b.

**F6a-1's flow path before F6a-2:**
- A failed initialization: the host sees the instance end without its end link. It then calls today's `tearDownAfterFailedInitialization` (KeeperMachine.swift ~:2616) in that step, as the drive does at phase `.failed`.
- A stop: it takes §3.2 (b) 1's path.
- A teardown that finishes before `didInitialize` keeps today's `endCoreAfterInitializationIfDue`, run at the instance's end.
- The rows that pin F6a-2's exit skip on the flow path until F6a-2, each with `.disabled("F6a-2")` naming the PR: the "begins F5's drain flow with `.initializationFailed`" row (§5), the waiters' row after a failure in the record window (§3.1, #1372's flip), and T2b's new ordering assertion. T2b's existing assertions run on both paths in F6a-1.

**Allocation:** the flow adds one fenced act and one flow instance per initialization, and nothing per tick. Main has the cloud worker's `-c release` allocation run made on F6a-1's head before its GO, as for every per-step core change.

### 4.1 Rev 0.4: F6a-1 as built

F6a-2 is folded into F6a-1: F5's drain flow is on main, so F6a-2 no longer waits for anything. F6b is the flip and its caller sweep only. A worker's premise check after F5c corrected four points of rev 0.3:
- There is no `teardownOwed(.initializationFailed)` field. A failed initialization's teardown stays `tearDownAfterFailedInitialization`, which the host runs at the instance's end. It is the exit's teardown and stays after F6c (§6).
- §5's row "a failed initialization begins F5's drain flow with `.initializationFailed`" is dropped: no change makes it red first.
- The `stateIsSetUp` that §6 names is the drain flow's (`KeeperDrainFlow.swift:166`). The one in `LandKeeper+ReplayLegacy.swift` is #612's copy.
- §4's "Needs F5b" and the T2b split reason are gone with the split.

**The record window (#1372).** A land that fails after the initialization's commit, in the record or loops window, still ends the initialization `.done` on the flow path, as on the drive. A worker's premise check on #1372 (https://github.com/gmliao/swift-state-tree/pull/1372#issuecomment-7650437932) finds the difference cosmetic and unreachable in production, so the row isn't flipped.

**A forced deviation: OnInitialize's port calls are the host's (rule 6).** OnInitialize's turn makes port calls: its sync marker and its in-turn sync. In the initialize link's body they stopped the process at `callOut`'s precondition ("callOut from a flow link body"): a link body makes no port call. So the link applies OnInitialize's state write and owes the rest (`KeeperInitializeOwedOutputs`, when `flowFrameLent`). The host makes the calls in a step right after the entry (`initializeOwedOutputs`) and stages the record there. The record gate's work awaits that submission. On the drive nothing changes: the same tail runs inline (`initializeTurnCallOuts`).

A failed land makes no port call (Review on #1413, S1, widened by a worker's G1), but keeps OnInitialize's record (Codex MF3). On the drive the port calls and the record ran in OnInitialize's step, before its late backstop (T11) could fail the land. On the flow path, the host's step comes after the entry, and by then that backstop may have failed it. The host takes the owed outputs after every entry, so the box never keeps them. On a failed land it makes none of OnInitialize's port calls, takes and drops its events and sync request (S5), and still stages its record with no sync marker, as the drive did (`initializeOwedOutputs`). Probe: InitAndDrainSegmentTests' `lateReentryInOnInitializeKeepsItsRecord` runs T11 with a recorder on both paths and compares the frames (tick, the initialize record's sequence, events and state hash, the lifecycle entries). Before the record was kept it failed with `flow ["tick 0 init=none lifecycle=[]"] vs drive ["tick 0 init=seq 0 events 0 hash 57d82113601def3f lifecycle=["initialize"]]`, and now it passes. Identical frames give replay the same input on both paths; no separate replay run was made. A step the engine settled is the same case by another route (Review on #1413). The final check took a failure and refused the commit, but the engine keeps its links' writes, so OnInitialize's state stays. The host reads `flows.stepSettled` right after the entry, makes no port call for such a step, and stages its record as on a failed land. Probe: InitAndDrainSegmentTests' `failurePostedInOnInitializeKeepsTheSameRecord`. Its OnInitialize posts a land failure as mail (`notePendingFailure`) in its own step; the row compares the frames and the state log across the paths. While a settled step's owed outputs were dropped, it failed with `flow ["tick 0 init=none lifecycle=[]", ..., "log [\"init:1\"]"] vs drive ["tick 0 init=seq 0 events 0 hash 57d82113601def3f lifecycle=[\"initialize\"]", ..., "log [\"init:1\"]"]`: the state stayed, and its record was lost. Now it passes.

On a drain that ends the flow at the loops gate's seam, the host's end calls `initializeDone` with no loops and drops the act's flags (a worker's G2). The flags don't matter there. The failure's flush cancels the loop tasks, and the drive also reports no loops on a draining land.

**The links as built.** begin, a resolvers gate, initialize, a record gate, finish, a loops gate, end. §3 had five request links that always file. Each request is a gate here, which files only when the segment before it asked for its work and otherwise opens in the same entry. So a failed initialization ends in its own entry, before the host's teardown. With links that always filed, KeeperCorePathTests' sync-init-failure row lost the teardown's order (the transport heard no destruction). The loops gate's worker starts the owner's loops through `KeeperFlowAccess` (§3.2 (a)). That answers rev 0.2's one unprobed assumption: the act calls the owner's loop start inside the fenced act.

**The values between links that aren't plain** go in one box per keeper, `KeeperInitializationFlowBox` in `KeeperFlowReads`: OnInitialize's resolving, its resolvers' result, the owed outputs, and the record's submission. The links and the owner's work before a worker (`LiveLandTurns.initializationFlowWork`) reach it through the behavior. The box goes when the links carry these as plain values (F6c).

**The acts owed to the end (§3.2 (b)).** The host's `initializationFlowEndIfDue` runs once the instance has no request in flight left (it is gone, or a failed land settled it). It answers the waits, tears down a failed initialization, begins the parked stop, then ends the core if a drain left that for it. This covers (b) 1 and (b) 2 in one place.

**Rows.** The KeeperCoreDifferentialTests and InitAndDrainSegmentTests rows that pin the initialization's steps take both paths as an argument (`CoreDiffInitPath.both`), so CI's default run covers the flow before F6b. These are the stop during the initialization (all four ends), the initialization on the core (with and without a record), autoStartLoops, the drain and the land failure during `.startingLoops`, the stale-epoch tick, and, after Review's S1 and S2: T11 (both suites), T2b, T12, #955's two rows, and the drain and the land failure during the record. The rows that waited for the drive's input names wait through a path-neutral helper. The rest of §5's list runs on the flow path under `KEEPER_INITIALIZATION_PATH=flow`, and becomes the default run at F6b.

### 4.2 Rev 0.5: F6b, and F6c in two

a worker's premise read at #1413's head (36ad3e49) sizes the flip and corrects §6's "go" list.

**F6b, the flip.** It's small:
- `KeeperInitializationPath.forNewKeepers` defaults to `.flow`.
- Nothing outside the tests sets `KEEPER_INITIALIZATION_PATH`: no CI workflow, script or example.
- 14 rows already take both paths (`CoreDiffInitPath.both`).
- Ten KeeperCoreDifferentialTests rows take no path argument and read the drive's phases, so the flip runs them on the flow path in CI for the first time: `:3199`, `:3318`, `:3976`, `:4004`, `:4035`, `:4054`, `:4242`, `:4286`, `:4475`, `:4517` (line numbers at 36ad3e49). F6b reads each one: path-neutral as it is, given a path argument, or pinned to `.drive` until F6c-1.
- `staleInitializeResolutionStops` (`:4242`) drives `.initializeResolved` itself (`:4261`), a drive input. It is pinned to `.drive` and goes with that input in F6c-1.
- Before the flip, a Mac mini ran the whole `swift test` with `KEEPER_INITIALIZATION_PATH=flow` at #1413's head, as the path selector's solutions entry asks: all green (Probes, rev 0.5).

**Differences the flip turns on** (Codex on #1413; each probed, and each gates F6b, not #1413):
- **MF2, a failed land with no OnInitialize.** A land without OnInitialize whose failure applied before `.initialize`: the drive ends the initialization `.done` and answers its waiters success, while the flow ends it `.abandonedByDrain` and answers `LandInitializationError`. Probe: KeeperCoreDifferentialTests' `landFailureBeforeTheInitializationWithoutOnInitialize` runs both paths and compares. Output: `flow ["phase abandonedByDrain", "early failure LandInitializationError", "late failure LandInitializationError", "log []"] vs drive ["phase done", "early success done", "late success done", "log []"]`. The flow's answer looks right (the land failed before it initialized), but it changes what a caller sees, so it was the maintainer's decision. The maintainer chose the flow's answer (2026-12-13).
- **F6b as built (rev 0.6).** The default is `.flow`; `KEEPER_INITIALIZATION_PATH=drive` keeps the drive until F6c-1. Of the ten rows: `staleInitializeResolutionStops` is pinned to `.drive` (it drives `.initializeResolved`); the other nine read the same on the flow path, as a worker's full flow-path run and the KCD flow-path runs showed, and stay unchanged. MF2 takes the flow's answer (`LandInitializationError`), as the maintainer decided on 2026-12-13: the row pins the flow's output above, and the drive's success as the difference the flip accepts until F6c-1 deletes the drive.
- **MF1, a tick before the initialization's end: probed red, fixed in F6b.** The loops gate's act started the loop tasks, and its result reached the core as a later `.flowStep`, so a loop's first tick could step and run the tick handler before the initialization ended. Red row: `tickRightAfterTheLoopsStart` at c9bfca2d, `["startLand", "awaitInitialized", "initialize", "flowStep", "tickDue", "flowStep"]`. The fix makes the start a commit effect, the drive's own shape. The loops gate, its worker and the act are gone. The end link applies `initializeDone`, with flags from `LandOps.tickLoopInterval` and `syncLoopInterval`, the same helpers `startLoopTasks` reads. It owes the start to the host. The host emits `.startFlowLoops` in the committed step, and the owner starts the tasks in that step's flush, inside its segment. No submit can step before that segment ends (`TurnActor.submit` queues while `inSegment`). The row now passes on both paths, with the tick sent from a task and synchronously in the start's segment. A mail-posting act (#1426) was probed first: with a synchronous tick it stayed red, so that shape only narrowed the window. Only the host's after-commit step can make the start: `KeeperFlowLoopStart`'s init is `fileprivate`. A mutant that emits it from the end link's apply fails to compile with `'KeeperFlowLoopStart' initializer is inaccessible due to 'fileprivate' protection level`. The two `.startingLoops` rows (`drainDuringStartingLoopsDefersTheCoreEnd`, `landFailureDuringStartingLoops`) pin the drive only: the flow never rests in that phase.

**F6c in two.** §6 marked as "go" several symbols that are shared or still used:
- `initializeBegin`, `initializeFinish`, `initializeDone` and `KeeperInitializeRequest` are also called by #612's `performInitialization` (`LandKeeper+ReplayLegacy.swift:182`, `:204`, `:213`). Of the request, only the `.runResolvers`, `.submitRecord` and `.finish` cases can go.
- `endCoreAfterInitializationIfDue` (`KeeperMachine.swift:1885`) is the flow host's too (`:1995`).
- The phases `.resolving` … `.abandonedByDrain` drive `initializationFlowEnded`, and the box goes with them. Dropping them is a reshape (the phase as a link value), not a deletion.
- `initializeResolversTask` is the flow's #955 cancel (census `:208`, `:370`).

So F6c becomes two PRs:
- **F6c-1 (light):** delete `initializeDrive`, the three drive inputs (`.initializeResolved`, `.initializeRecorded`, `.initializeDone`), the `.startLoops` output and its init parameter, and the drive's two effects, keeping their shared helpers (`runInitializeResolvers`, `awaitInitializeRecord`); delete `KeeperKey.initialization` and `KeeperInitializationPath`, sweeping `CoreDiffInitPath` and the `both` rows (InitAndDrainSegmentTests `:388`, `:489`, `:560` among them); delete census rows `:143`, `:225`, `:237`.
- **F6c-2 (full):** the phases and `KeeperInitializationFlowBox` as link values, so the links carry the resolving, the result, the owed outputs and the record as plain values; `initializationFlowEnded` reads the instance's exit, not a phase. It also settles `initializeResolversTask`'s place as the #955 cancel.

### 4.3 Rev 0.7: F6c-1's scope, read at the flip's head

A worker read the flip's head (1d8ce11c) for F6c-1; each item below was re-checked by `git grep` at 2094f6b0 (#1434's squash on main; the cited lines match its pinned head 640dea4b). It corrects §4.2's F6c-1 list and §6 where they differ.

**Keeps (corrections to §4.2 and §6).**
- `KeeperInitializeRequest.runResolvers` and `.finish` stay: `initializationFlowNext` maps them to the flow's next link (`KeeperInitializationFlow.swift:178`, `:183`). Only `.submitRecord` is the drive's: the flow traps on it (`:181`), and its one producer is `initializeApply`'s non-deferred branch (`LandKeeper.swift:7189`), which a flow link never reaches (`defersCallOuts` is the flow frame's).
- The request's `.startLoops` case stays: #612's `performInitialization` takes it (`LandKeeper+ReplayLegacy.swift:208`), and so does `initializationFlowNext` (`:187`). What goes is the output `KeeperOutput.startLoops(epoch:)` (`KeeperMachine.swift:1906`), its owner closure and init parameter (`LiveLandTurns.swift:248`, `:266`, `:293`), and the flush arm (`:792`).
- Two `configureLoops`: `LiveLandTurns.configureLoops(epoch:)` (`:327`, start the tasks then send `.initializeDone`) goes with the output; `LandKeeper.configureLoops()` (`LandKeeper.swift:1203`) stays, #612's replay calls it (`LandKeeper+ReplayLegacy.swift:210`).
- The model's segments `initializeResolved` and `initializeRecorded` (`LandKeeper.swift:7068`, `:7258`) stay: the flow's links call them (`KeeperInitializationFlow.swift:120`, `:132`). Only the inputs of the same names go. `initializeDone` (the segment) stays for #612 and the end link.
- `runInitializeResolvers` and `awaitInitializeRecord` stay (§4.2).
- `KeeperKey.syncBinding` is already gone (#1225). Of `KeeperKey`'s cases only `.initialization` and `.entry(PlayerID, Epoch)` have no use in Sources or Tests (`TurnKeyMacroTests.swift:70`'s `.entry` is its own fixture enum). F6c-1 deletes both and closes #1219 (Main, from Review-2).

**F6c-1 deletes.**
- Sources: `initializeDrive` (`KeeperMachine.swift:1876`) and its three `handle` arms (`:994`, `:1004`, `:1012`); the inputs `.initializeResolved`, `.initializeRecorded`, `.initializeDone` (`:249`, `:251`, `:253`) with their routes (`:346`, `:398`, `:426`–`:427`); the effects `.initializeResolvers` and `.initializeRecord` (`:630`, `:633`) and their `perform` arms (`LiveLandTurns.swift:658`, `:661`); the `.startLoops` output, init parameter, closure, flush arm and `LiveLandTurns.configureLoops(epoch:)`; `initializeApply`'s non-deferred `.submitRecord` branch and the request case; `KeeperInitializationPath` and its env key, with its two readers made unconditional (`LandKeeper.swift:1081`, `:1790`: `declareInitializationFlow()`); `KeeperKey.initialization` and `.entry`.
- Tests: the three drive-only rows (`staleInitializeResolutionStops` `KeeperCoreDifferentialTests.swift:4391`, `drainDuringStartingLoopsDefersTheCoreEnd` `:4487`, `landFailureDuringStartingLoops` `:4524`); the drive halves of three comparison rows (InitAndDrainSegmentTests `:583`, `:609`; MF2's row `:4673`, whose name loses "provisional", Review's deferred nit); the drive half of the 14 path-argument rows (10 `CoreDiffInitPath.both`, 4 with the path among other arguments: IDS `:488`, KCD `:3259`, `:3976`, `:4560`), and `CoreDiffInitPath`; the drive-only reads in the harness twin (KCD `:655`'s `startLoops:` closure). ModelHoldsLintTests' `initializeDrive` entry (`:142`) goes. KeeperCensusTests' routed count goes 42 → 39 (`:606`). ActFreeze is unchanged (its one frozen file is the transport's).
- §4.2's "census rows `:143`, `:225`, `:237`" don't match the flip's head: KeeperCensusTests names only `initializeResolversTask` there (`:216`, `:381`), which stays to F6c-2. F6c-1's census change is the routed count.

**Hypotheses, each with its first check.**
- The two `.startingLoops` rows, read against the flow rows at 2094f6b0 (the flow never rests in `.startingLoops`, §4.2):
  - `drainDuringStartingLoopsDefersTheCoreEnd` (`:4487`) has a flow twin: `drainDuringTheInitializationDefersTheCoreEnd` (`:4437`, no path argument, so the flow after the flip) pins the same deferred end, an ordinary input taken after the drain finished and refused `.closed` once the initialization ended. Deleting it loses nothing.
  - `landFailureDuringStartingLoops` (`:4524`) pins two windows the flow splits in two.
    - **A failure before the loops start** (in the end's step): `failurePostedDuringTheEndStepStartsNoLoops` (`:4190`) already uses `appliesWithDestroyHandlers` and pins no loop start, but checks neither the log nor the waiter. Probe P-d (`Notes/plans/probes/2026-12-12-f6-initialization-onto-the-flow/P-d-end-step-failure-port.md`) adds `:4524`'s other expectations there at 2094f6b0, and on the flow all three hold: the log is `["init:applied", "finalize"]`, the waiter gets `success(.done)`, and the phase ends `.done`. F6c-1 ports these three to `:4190`.
    - **A failure after the loops started:** on the flow the loops start in the end step's flush, so by then the initialization is over. That window is an initialized land's failure, and `KeeperCorePathTests.landFailureEndsTheLoops` (`:2387`) pins it: a real keeper on the default path initializes, and a land failure then ends both loops before the teardown's drain. No port is needed.
  - **The waiters' answer differs from §3.1's named change.** §3.1 says that under (A) a failure in the record window is answered from F5's teardown, not with success. As built, the flow answers it like the drive: success `.done`, then `landClosed` on later calls. P-d shows this for the end step, and `landFailureDuringInitializeRecordAnswersTheWaiter` (`:4216`) and `initializationDrainDuringRecord` (`:4120`) pin it for the record window on both paths. The two differ for the waiter: as built, `awaitInitialized` returns success (`:4216` expects `.success(.done)`), and under §3.1 it gets an error. Later calls are refused either way. This plan doesn't decide it: whether to keep the answer as built or make §3.1's change is a question for the maintainer. F6c-1 ports the answer as built, and §3.1's change, if chosen, is its own PR that flips those rows.
- **The flow's rest points after the commit point (Review's S1 on #1436).** The initialization flow has two request gates, `resolvers` and `record` (`KeeperInitializationFlow.swift`). The commit is the `initialize` apply between them, and the end link has no gate: the loops start in its step's flush. So the only rest after the commit is the `record` gate, on a land with a recorder. These rows pin that rest on the flow: `initializationDrainDuringRecord` (`:4120`), `parkedStopAtTheInitializationsEndStartsNoLoops` (`:4152`), `landFailureDuringInitializeRecordAnswersTheWaiter` (`:4216`), `landFailureAtInitializeRecordCancelsNothing` (`:4763`) and `initializationHeldRecordTwoWaiters` (`:4011`). None of them pins the deferred core end there: an ordinary input taken after the drain finished, then refused `.closed` once the initialization ended. `:4437` holds only the resolvers' window. F6c-1 adds that row with the record gate held (`records: true`, `armedRecordGate`). Hypothesis: the end is deferred there as at the resolvers. First check: the new row at F6c-1's build.
- After F6c-1, `.startingLoops` and the `initializeDone` segment are #612's only (F6c-2 question). First check: a reevaluation row with `autoStartLoops: true`, to see whether the replay path rests in `.startingLoops`.
- Routed 42 → 39 assumes no other route moves. Check: the census row at F6c-1's build.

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

## 6. Census (rev 0.2, read at ad3ccb18 with a worker's inventory at e7ebceaf)

| What | Under (A) |
|---|---|
| `initializationPhase`: `resolving`, `recording`, `finishing`, `startingLoops`, `done`, `failed`, `abandonedByDrain` | reshaped in F6c-2 (rev 0.5): they drive `initializationFlowEnded` today |
| `initializationPhase`: `notStarted`, `replaying` | stay (`coreTwin`, `defersInitialization`, #612) |
| `didInitialize`, `initializationApplied` | stay; set by the end link and the commit link (#999, F5's `stateIsSetUp`, `drainAfterTicks`) |
| `initializationFailure` | stays; written by the flow's exit, read by the waits |
| `stopAwaitsInitialization` | stays; consumed at the instance's end by `beginStopAfterInitialization` → `admitStop` (§3.2 b 1) |
| `endsCoreAfterInitialization` | stays; consumed when the instance has no request in flight left (§3.2 b 2) |
| `loopEpoch` | stays (the loop tasks; F6d) |
| `initializeResolversTask` (side) | stays to F6c-2 (rev 0.5): the flow's #955 cancel |
| new `initializationInstance` | a host field, with a census row (rev 0.4: no `teardownOwed`) |
| `.initialize`, `.awaitInitialized`, `.initialized` and `.stopAfterInitialization` waits | stay; answered at the flow's end or by F5's teardown |
| `.initializeResolved`, `.initializeRecorded`, `.initializeDone`, `.startLoops` | go (F6c-1) |
| `tearDownAfterFailedInitialization` | stays (rev 0.4): the failed initialization's teardown, run by the host at the instance's end |
| `endCoreAfterInitializationIfDue` | stays (rev 0.5): the flow host calls it |
| `initializeBegin`, `initializeFinish`, `initializeDone`, `KeeperInitializeRequest` | stay (rev 0.5): #612's `performInitialization` calls them; the request's `.runResolvers`, `.submitRecord` and `.finish` go in F6c-1 |
| `initializeDrive`; LandKeeper's live `initializeBegin/Resolved/Apply/Recorded/Finish/Done/EndedByDrain/Fail/TurnBody` | go (F6c); their bodies become the links |
| `initializeAfterReplayHeader`, `performInitialization` and its teardown | stay (#612) |

## Probes

Rev 0.7, the P-d gap (Review-2's MF1 on #1438):

`Notes/plans/probes/2026-12-12-f6-initialization-onto-the-flow/P-d-end-step-failure-port.md` gains a paragraph. Its log read had no ordering edge after the teardown, and a worker got 11/20 red at eaffd600 (`["init:applied"]`). With the `drainFinishes` wait, #1438's row passes ×20 `--no-parallel` on the dev Mac (Apple Swift 6.4.2, debug). No claim changes: the destroy handlers run, only after the waiter's answer.

Rev 0.7, Review r2 on #1436 (wording only):

Probes: none — no claim changed: the waiter's answer as built is `:4216`'s existing `.success(.done)`, and §3.1 is only marked as not built.

Rev 0.7, Review's MF1 and S1 on #1436:

`Notes/plans/probes/2026-12-12-f6-initialization-onto-the-flow/P-d-end-step-failure-port.md` (output `Notes/plans/probes/2026-12-12-f6-initialization-onto-the-flow/P-d-end-step-failure-port.out`, at 2094f6b0, Apple Swift 6.4.2, debug, dev Mac): `:4524`'s three expectations hold on `:4190` on the flow, with `success(.done)`, phase `done` and log `["init:applied", "finalize"]`, and the row passes. The rest points (S1) are a read of `KeeperInitializationFlow.swift`'s two `.gate`s and `git grep -n` for the record-window rows at 2094f6b0. The deferred end at the record gate stays an assumption, with its first check at F6c-1's build.

Rev 0.7, F6c-1's scope (§4.3):

Probes: none — no compiled probe: every file:line in §4.3 is a read-only `git grep -n` at 2094f6b0 (#1434's squash) on the dev Mac, and the runtime claims stay assumptions with their first check at F6c-1's build. Excerpt:

```
KeeperInitializationFlow.swift:181:        case .submitRecord:
KeeperInitializationFlow.swift:183:        case .finish:
KeeperInitializationFlow.swift:187:        case .startLoops:
KeeperMachine.swift:1876:    mutating func initializeDrive(...)
KeeperMachine.swift:249/251/253: case initializeResolved / initializeRecorded / initializeDone
KeeperMachine.swift:630/633: case initializeResolvers / initializeRecord
LandKeeper.swift:1203:    func configureLoops() {
LiveLandTurns.swift:327:    func configureLoops(epoch: UInt64) {
KeeperCoreDifferentialTests.swift:4190: func failurePostedDuringTheEndStepStartsNoLoops()
KeeperCoreDifferentialTests.swift:4437: func drainDuringTheInitializationDefersTheCoreEnd()
KeeperCoreDifferentialTests.swift:4487: func drainDuringStartingLoopsDefersTheCoreEnd(path:)
KeeperCoreDifferentialTests.swift:4524: func landFailureDuringStartingLoops(path:)
KeeperCoreDifferentialTests.swift:4549: #expect(log.contains("init:applied") && log.contains("finalize"), ...)
```

`git grep -n 'contains("finalize")' -- Tests/` at the same head: KCD `:3344` and `:3370` expect no `finalize`, `:4549` expects it, and the other two hits (ReevaluationDrainTests `:150`, ShutdownTurnTests `:409`) are not initialization rows. That is the claim that `:4549` is the only row to port. Verified: the keeps, the deletions and the port list. Assumption, each with its first check in §4.3: the flow's teardown runs the destroy handlers at `:4190`, `.startingLoops` is #612's only after F6c-1, and routed 42 → 39.

Rev 0.6, MF2 decided (wording only):

Probes: none — no claim changed: the maintainer chose the answer the row already pins (`landFailureBeforeTheInitializationWithoutOnInitialize`, flow `LandInitializationError`), so the plan records the decision in place of the provisional wording.

Rev 0.6, F6b as built:

Probes: none — the evidence is rows, run on the dev Mac (Swift 6.4.2, debug) at the flip's head: the touched suites (KCD, IDS, KCP, the lints, the initialization set, TransportAdapter, LandKeeper, KeeperTestHarness) pass with no `KEEPER_INITIALIZATION_PATH` (the new default) and with `=drive`, rc=0 and 0 ✘ on each (60/6, 368/42, 328/19, 41/2, 3/1), and MF2's row passes, no longer a known issue.

Rev 0.5, MF1 fixed (the loops' start as a commit effect):

Probes: none — the evidence is rows and a compile mutant, run on the dev Mac (Swift 6.4.2, debug), quoted in §4.2's MF1 entry. KCD, IDS, KCP, the lints and the initialization set pass on both paths (650/75 with 1 known issue, MF2's; 82/30, 72/15, 65/3, 60/4, 62/7 with TurnRulesLint's list lowered).

Rev 0.5, MF1 and MF2 probed:

Probes: none — the evidence is rows, run on the dev Mac (Swift 6.4.2, debug) at #1420's head with #1413's 6030cc6f merged: MF1's `tickRightAfterTheLoopsStart` and MF2's `landFailureBeforeTheInitializationWithoutOnInitialize` (outputs quoted in §4.2), each a known issue on the flow path; KCD, IDS, KCP and the lint suites pass on both paths (262/15 with 2 known issues, 57/5).

Rev 0.5:

Probes: none — §4.2 is a worker's read of #1413's head (36ad3e49), with its call sites re-checked by grep on the same head: `KEEPER_INITIALIZATION_PATH` appears only in tests, the plan and its own source file; `LandKeeper+ReplayLegacy.swift:182`, `:204`, `:213` call the shared segments; `KeeperMachine.swift:1995` calls `endCoreAfterInitializationIfDue`; `staleInitializeResolutionStops` drives `.initializeResolved` at `:4261`. The flip's probe is a worker's whole `swift test` with `KEEPER_INITIALIZATION_PATH=flow` at #1413's head 0d0dc456 (macOS, debug, a Mac mini; F6b itself isn't on that head):
```
rc=0, wall 89 s, no ✘, 0 XCTest failures
differential: 90/90 compared, 0 threw
Swift Testing runs: 685/52, 144/13, 1284/192 (4 known), 1705/198 (6 known), 101/9, 399/63, 96/13, 146/2, 3/1
```
The 1705/198 against 1698/197 on #1413's earlier heads is main's merge (#1394's membership and harness rows), not the initialization path.

Rev 0.4, Review's settled-step follow-up on #1413:

Probes: none — the evidence is a row, not a plan probe: `failurePostedInOnInitializeKeepsTheSameRecord` (dev Mac, Swift 6.4.2, debug) was red while a settled step dropped its owed outputs (the frames quoted in §4.1) and passes with the record staged; the initialization set passes on both paths.

Rev 0.4, the Codex round on #1413 (MF3, T7, S4, S5):

Probes: none — this round's evidence is rows, not plan probes, run on the dev Mac (Swift 6.4.2, debug):
- MF3: `lateReentryInOnInitializeKeepsItsRecord` was red before the fix (the frames quoted in §4.1) and passes after it.
- T7: four rows count the owner's loop starts on both paths (1 on success; 0 on the drain during the record, the failure during the record, and T11). A mutant whose loops gate fabricates `KeeperLoopsStarted` without the act fails `initializationStartsLoops` on the flow path (`loopStarts.value == 1`).
- Settled step (Review's follow-up): `failurePostedInOnInitializeKeepsTheSameRecord` was red while a settled step dropped its owed outputs (the frames quoted in §4.1) and passes now that it stages the record.

Rev 0.4, Review's S1/S2 fold-in on #1413:

Probes: none — the S1 guard's evidence is a mutant, not a plan probe: with `initializeOwedOutputs`' guard removed, KeeperCoreDifferentialTests' T11 row (`initializationLateReentry`, flow path) went red ("a record handed off after the backstop: [\"awaiting the hand-off\"]"), and with it back, the rows on both paths pass. That the engine keeps a link body's writes when it settles a step is Review's read of `Flow.swift` settle on main.

Rev 0.4 (F6a-1 as built):

Probes: none — rev 0.4 records what F6a-1 built and what a worker's premise check corrected (read code). Its evidence is F6a-1's rows: the six KeeperCoreDifferentialTests rows on both paths, and the initialization suites under `KEEPER_INITIALIZATION_PATH=flow`, run in the PR. The rule-6 deviation was found by `callOut`'s precondition on the first flow-path run.

Rev 0.3 fold-in:

Probes: none — S1 and S2 are read code at origin/main, with a worker's read-only trace of both owed flags at e96abbd3 (KeeperMachine.swift ~:1170-1176, ~:1191-1206, ~:1932-1936, ~:2032-2038). S2's probe is T2b on the flow path, a red-first case in F6a-2. S1's probe is the stop row in F6a-1, and case 3's probe is its row in F6a-2.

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
- (b) 1 is verified by P-b: every drain ends the instance at its next seam, with none left live. (b) 2 is not covered by P-b (rev 0.3, S2).
- (c) is verified by P-c: the engine doesn't keep a definition to one instance.
- (d) is from read code, not a probe: the one `.initialize` sender (LiveLandTurns.swift:525) and `performInitialization` (LandKeeper+ReplayLegacy.swift:85, :181), at ad3ccb18.
- Assumption, not probed: that `KeeperFlowAccess` can call the owner's `configureLoops` inside the act. The adapter's access does the same for its own owner. F6a-1's first red row checks it.

Rev 0.1 fold-in:

Rev 0.1 fold-in:
Probes: none — wording and design from read code (a worker's post-apply trace at a8727e7a; the record request filed in a committed step keeps running, as F5's P1b shows: a settled step drops only its own staging). The pre-row and the waiters' row are F6a's red-first cases.

Rev 0:

Probes: none — the engine behaviors this plan relies on are F5's probes: P1a (a begin-only flow exits at a request seam during a drain) and P1b (a flow on a failed land settles at its next event). Both are in `Notes/plans/probes/2026-12-12-f5-drain-onto-the-flow/P1-teardown-seams.swift`, with its `.out`. The call sites in §1 are read at origin/main, with a worker's trace at 2361ec60. The keeper rows are F6a's red-first cases.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
