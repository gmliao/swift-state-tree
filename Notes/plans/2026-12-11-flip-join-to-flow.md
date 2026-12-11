# Flip the keeper's join to the flow, then delete the old join path (#954 5c)

**Status:** rev 0.2 (2026-12-11), open. Rev 0.2 revises §4, §5 and §7 for F2 after F1 (#1314), with the line numbers read at F1's head 97412445, and adds §8 (F2's decisions for Review). Parent: `2026-12-05-chain-api.md` (§3.1, §7.5, rev 0.5.20).

**Decisions this plan builds on:**

- 2026-12-11, maintainer: the next keeper step is to make the join flow the only live join path and delete the old one. Other join patches (5b-2b-2 and later) wait unless this flip needs one; Code-1 says which one and why.
- 2026-12-11, maintainer (#828): a reevaluation keeper takes no join. This moots #828's options a–d, and the delete PR closes it.
- 2026-12-11, maintainer (#1309): CanJoin allows or denies, and a join joins as the player it requested.
- 2026-12-11, maintainer: `KeeperModel` splits into plain sub-structs with no framework. Join and leave state goes into `KeeperMembership` (rule below). The move is a pure-move PR of its own.
- 2026-12-11, maintainer: Review is tiered by risk. A pure deletion or move gets Review plus CI; a behavior change gets the full track. Delete and move commits stay apart from behavior commits.

## 1. What exists after #1278

Two live join paths sit behind `KeeperJoinPath` (`KEEPER_JOIN_PATH`, default `.drive`):

- `.drive`: `joinDrive`, `joinStepped` and `.joinAfterKick` in `KeeperMachine.swift`. They drive the J-stage functions in `LandKeeper.swift`:
  - `joinBegin`, `joinDecide`, `joinKickCheck`, `joinAfterKick`, `joinInsert` and `joinAfterAdmission`;
  - their request enum;
  - the arrival fence (`latestJoinArrivals`, `joinArrivals`, `endJoinArrival`, `refusesSecondUnverifiedAttempt`);
  - the entry's `onJoinPending` (#860).
- `.flow`: `KeeperModel.joinFlowDefinition` (`KeeperJoinFlow.swift`), driven by `joinFlowBegin` and its drain (`joinFlowDrain`).

A reevaluation keeper has no core (`LandKeeper.liveTurns` is nil). Its join runs `LandKeeper.joinReportingAdmission`'s non-core loop over the same J-stage functions (LandKeeper.swift:1603-1670).

Replay never uses that loop. A recorded join is a `KeeperPendingItem.lifecycle` item (`LandKeeper+ReplayLegacy.swift`, the frame load). `applyLifecycleItem`'s `.join` case applies it: it builds the context from the item and runs OnJoin. It calls none of the J-stage functions and doesn't touch `players`. Verified by reading at 12b115e6. No production code joins a reevaluation keeper: `ReevaluationEngine` and `ReevaluationRunnerImpl` build one and never call join. A recorded keeper's GameDemo runner joins a live keeper.

Consequence (verified by grep at 12b115e6): the J-stage functions have exactly two callers, the live drive and the reevaluation loop. Once both go, the functions and their state go too. `applyLifecycleItem` stays, because replay and the flow's drain use it.

## 2. The PR cut

| PR | Track | Content |
|---|---|---|
| F1 | full | The flow's harness resolver hold (seam a). The default becomes `.flow`; `.drive` stays reachable by `KEEPER_JOIN_PATH=drive` for this PR only. Fixes for every `.flow`-red row of the sweep (§3). Rewrites of the R rows. |
| F2 | light | Pure deletion: the switch, the live drive, the reevaluation join, the J-stage functions and their state, the `.drive` arguments and branches (R0 rows), the D rows. Also the flow's own unreachable stale checks (§5), each with its premise line. |
| F3 | light | Pure move: `KeeperMembership` (§6). |

F1 is the only behavior change. F2 deletes code that F1 left unused on the default path, and its evidence is the test run with the switch gone. If F1's sweep shows that a `.flow`-red row needs a 5b-2b-2 item (for example, the replay acceptance of case 15), F1 names the item and why before it lands. It isn't pulled in silently.

## 3. F1: the flip

1. **Seam (a), the harness resolver hold.**
   - Today `LiveLandTurns.perform` holds a join's resolver run by kind: `harnessRun(.canJoin)` and `harnessRun(.onJoin)` around `.joinStepped`'s runs (LiveLandTurns.swift:550-552).
   - The flow's resolve link runs its merged resolvers through `.flow(seam, call)` → `flowRun` (:545), which has no hold. So a harness-built `.flow` land can't park a join in its resolvers.
   - F1 wraps the join flow's resolve request in `harnessRun(.canJoin)`. The merged group's hold is CanJoin's, as its deadline is (F-d).
   - `KeeperResolverRunKind.onJoin` has no join run left to hold on `.flow`. F2 deletes it with the drive, after F1 rewrites its callers (the R rows that hold `.onJoin`).
   - The hold must not change what an unheld run does: no extra step, no extra input turn.
2. **The default.** `KeeperJoinPath.fromEnvironment` returns `.flow` when the variable is unset. `.drive` stays selectable.
3. **The `.flow`-red rows.** Mini-1's full `.flow` sweep is the list. Every red row is fixed in F1, or classified with its reason: deleted in F2 with a premise line, or moved to an R rewrite. A time limit is a failure until a case proves it's environmental (CLAUDE.md: mutants and cases fail on an expectation, never on a time limit). One row is open as of rev 0.1: `TakeoverRetiresOldSessionTests` under `.flow` (time limits at :461, :712, :932, :1003, :1092, :1097, :1150, :1177, :1215, :1291 on the dev Mac at 12b115e6). It waits for mini-1's answer at 2418c529 before any bisect.
4. **The inventory** (mini-3's read-only inventory at 2418c529, 36 rows):
   - R, 3 rows and 12 tests, rewritten in F1:
     - `KeeperFlowFrameTests`: a helper pins `.drive` for 10 tests, and its park needs a key that nothing releases on `.flow`;
     - one row in `KeeperCoreDifferentialTests`;
     - one more row.
   - R0, 23 rows: they already run on `.flow`. F2 drops their `.drive` argument or branch.
   - D, 3 rows, deleted in F2. Example: `KeeperTurnSkeletonTests`' stale-refusal re-entry; its `.flow` twin at :789 covers it.
   - ?, 7 rows:
     - six `KeeperCoreDifferentialTests` join cancel-contract cases. On `.flow`, OnJoin runs in the commit's step, so "cancelled during OnJoin after the insert" doesn't exist there;
     - `AfterFinalizeRaceTests:129`, which holds a CanJoin segment that `.flow` doesn't have.

     Each ? row ends as R (the property has a `.flow` place) or D (a premise line naming the place that no longer exists). Review checks the line.
   - Every new or rewritten wait is bounded (`within:`).

## 4. F2: the deletion

Rev 0.2: every site below with its line at F1's head 97412445. F2 re-reads them at its base before it starts. Deleted, with what each protected and why nothing needs it:

- **The switch**: `KeeperEnvKeys.joinPath`, `KeeperJoinPath`, `forNewKeepers`, `current` and `fromEnvironment` (KeeperJoinFlow.swift:14–31); `KeeperModel.joinPath` (KeeperModel.swift:351) and its assignment (LandKeeper.swift:1057). Every `behavior.joinPath` branch keeps its `.flow` arm. The flow is the only path.
- **The live drive**:
  - `joinDrive` (KeeperMachine.swift:2957), `joinStepped` (:3210), `KeeperInput.joinStepped` (:247), `KeeperJoinStage` with `.canJoinResolvers` (:488) and `.joinAfterKick` (:505), and the core's `.join` case's drive branch;
  - `LiveLandTurns.perform`'s two `.joinStepped` runs (LiveLandTurns.swift:557, :559) and `KeeperResolverRunKind.onJoin` (:178). `.canJoin` stays: since F1 it is the hold of the join flow's merged resolver run (seam (a), :550).
- **The reevaluation join (#828)**: `LandKeeper.joinReportingAdmission`'s non-core loop (the `while true` at LandKeeper.swift:1620). A reevaluation keeper refuses a join at the facade with a typed error. It doesn't trap: a test or a misrouted call gets an answer.
- **The J-stage functions, their request enum, and the state only they write**:
  - `joinDecide` (LandKeeper.swift:7938), `joinBegin` (:8072), `joinKickCheck` (:5378), `joinAfterKick` (:5423), `joinInsert` (:5469) and `joinAfterAdmission` (:5572);
  - `latestJoinArrivals` and `joinArrivals` (KeeperModel.swift:48–49), `endJoinArrival` (LandKeeper.swift:4792), `refusesSecondUnverifiedAttempt` (:8043) and its caller's clause (:8035). The flow's identity rule is `refusesUnverifiedFlowJoin` (KeeperJoinFlow.swift:567) on `joinAttempts`;
  - `KeeperPlayerEntry.onJoinPending` (KeeperModel.swift:532) and its readers (LandKeeper.swift:5246, :5486). It paired an OnJoin input with a leave between the insert and the OnJoin append. The flow runs OnJoin in the commit's step, so no window is left;
  - every `ForTesting` reader of those fields (`latestJoinArrivalsForTesting`, LandKeeper.swift:1923, and the rest a grep at F2's base finds).
- **Test support**: `KeeperTestPort.joinWaitsForTick` (KeeperTestPort.swift:36; §8 item 1). `isJoinTick` (Tests/SwiftStateTreeTestSupport/JoinTickStepper.swift:86) loses its path clause and reads `ctx.tickId == 0`.
- **Tests**. The inventory at 8d410acc found 129 references to `KeeperJoinPath`, `joinWaitsForTick`, `isJoinTick` and `KEEPER_JOIN_PATH` in 47 files. F2 handles them in groups:
  - 16 rows gated to the drive path: deleted. Each one's flow coverage is named in #1314's description;
  - the four rows pinned to `.drive` with `forNewKeepers`: below;
  - path arguments: `KeeperJoinFlowTests.paths` (:279) becomes `.flow` only, so its 13 tests run once; `KeeperTurnSkeletonTests:789` keeps `(.flow, 1)`; `KeeperJoinFlowTests:459`'s cross-path table becomes a flow expectation;
  - 5 rows gated to the flow: the gate goes;
  - 32 `joinWaitsForTick` branches and 16 expectations on `KeeperJoinPath.current`: the flow's arm or value stays, the drive's goes;
  - `CanJoinContextTests`' `reevaluating: true` argument (CanJoinContextTests.swift:53–80);
  - `ShutdownTurnTests:659` ("A re-evaluation keeper's leave sets no leave marker, so no join parks on it"). Premise: the case pins that a join on a reevaluation keeper never parks on a leave marker. With no join on a reevaluation keeper, nothing reads a leave marker there, so the property has no reader; it goes. Its twin "Every live keeper initializer assigns the turn core" stays.

**The four rows pinned to `.drive`** (F1 left them pinned; §3.4 listed the first as an R row):

- **`KeeperFlowFrameTests:247` (10 tests): R.** The park link waits on a leave's end with no leave in flight, which the flow's end-of-step release frees at once. The rewrite gives the park a key the test releases (a held leave's end, or a test-only key), so the 10 cases assert what they assert today, on the flow.
- **`KeeperTurnSkeletonTests:746`: D.** Premise: the case pins a re-entry at the drive's stale-join refusal port call. The flow makes no such port call (G1's check is in the turn). Its twin, a re-entry at the flow join's first port call (:789), stays.
- **`AfterFinalizeRaceTests:137`: R, or D if no segment exists.** The property (#893): an AfterFinalize emit made while the actor is held in another segment is dropped and counted, not appended. The drive's held segment is CanJoin's handler after the shutdown began. On the flow the drain ends a join parked in its resolver (`landShuttingDown`), and CanJoin never runs. F2 first rewrites it with another segment that runs a land handler after a shutdown began (an action handler, or a leave's OnLeave, held at its handler). If no such segment exists, the case goes with this premise line: "no keeper segment runs a land handler after the shutdown began, so an AfterFinalize emit can't land inside one".
- **`PortlessInitializeRecordTests:142`: R.** The format check compares with a base recorded on the drive path, where a join takes no tick. F2 records the base again on the flow, in a commit of its own with the classifier's output in the description, and drops the pin.

## 5. F2: the flow's stale checks that #1309 left without an input

Each item gets a premise line and a reachability argument. Review checks the argument, and a mutant is not required (light track):

- **Check 3** (`joinNewerAttemptNames`): a newer attempt in flight asked for this player. Premise: it refused an older attempt that CanJoin mapped onto a player a newer attempt had requested.
- **D55's issue refusal** (`joinIssues.canIssue`, case 7c): a newer reservation was issued for the player and ended. Premise: it refused an older mapped attempt after a newer one for the same player passed CanJoin and ended.
- **G1's mark** (`joinAttemptMarks`): a newer router attempt passed CanJoin for the player and ended while an older one is live. Premise: the same as D55's, in the router's order.

The reachability argument: since #1309, every attempt's player is its requested player. Intake supersedes by `FlowScope("player:<requested>")`, so a newer attempt's intake for player P ends every older live instance for P at its next seam (`onSuperseded`, `JoinError.superseded`) before its resolve link's `validate` reads these checks. An older attempt that begins after the newer one ended finds no mark (`joinAttemptEnd` prunes a mark once no older attempt is live) and no newer live attempt. A newer issue's high mark only matters for an older reservation that is still live, and that reservation's instance was superseded.

Kept: G1's entry check (`entry.routerAttempt > routerAttempt` from another session). The router can deliver an older attempt after a newer one committed, and that older intake then takes over the newer entry. That is main's `staleJoinAttempt` refusal, which the adapter makes first (`admitJoin`). F2 keeps the keeper's check unless the router fixture shows that the adapter's refusal always comes first. If it does, the keeper's check goes with its premise line.

If any of the three is still reachable, the case that reaches it is the evidence, and the check stays.

Rev 0.2, the evidence F1 adds: F1 puts a debug tripwire (`joinStaleTripwire`, KeeperJoinFlow.swift:133) on the three checks (:117, :123, :649, :654); it traps in a debug build. The full `swift test` at 8d410acc on the macOS test host, with the flow as the default, passed with no trap (4419 tests started, 4419 finished, 0 failures), and CI's E2E ran on the flow. That sweep stands beside the argument above. F2 deletes the checks and their tripwires.

## 6. F3: `KeeperMembership` (rule from F1 on)

**Rule.** From F1 on, any new join or leave state goes into a `KeeperMembership` struct, not into a new top-level field of `KeeperModel`. The struct is plain data with no framework. Land state it needs comes in as parameters (exclusivity). `KeeperCensus` lists it, and `ModelHoldsLint` applies.

**The move (F3, after F2).** The fields that remain after F2, read at 12b115e6:

- the entries: `players` stays on the model for now. F3 decides whether it moves with its generation counter `entryGenerations`, comparing the adapter's `Membership` shape;
- `rejoinReservations`, `rejoinReservationEpochs`;
- `leavesInFlight`;
- the flow's records: `joinAttempts`, `joinAttemptNumbers`, `joinInputTurnTakesSequence`, and whatever §5 leaves of `joinIssues` and `joinAttemptMarks`;
- the join's sync bookkeeping: `joinSyncTurnBinding`, `joinSyncTicks`, `joinSyncWaitsForCommit`, `joinSyncRequestTurnsForTesting`, `joinSyncTurnsForTesting`, `joinSyncTurnsScheduledForTesting`.

`latestJoinArrivals`, `joinArrivals` and `onJoinPending` are not on the list: F2 deletes them.

Other groups seen in the model (a later list, not this plan): sync binding and fold counters, the input queue, action jobs and slots, ticks and passes, lifecycle (init, stop, destroy, drain), debug freeze, the reentry guard, reevaluation and record (left until the replay redesign), flow bookkeeping, and failure counters.

## 7. Tests

- F1: the full `swift test` on mini-1 at F1's head, with `.flow` as the default. The touched suites on the dev Mac. A run of the suites with `KEEPER_JOIN_PATH=drive`, to show that the old path still passes while it exists.
  - Rev 0.2, what F1 found: the drive run at 8d410acc failed with 94 issue lines, all flow-shaped (goldens recorded on the flow, tick counts and logs that count a join's own tick, and three fixtures F1 rewrote for the flow). Review accepted them ungated: CI runs the flow, and F2 deletes the drive path. So the drive path is not green after F1, and F2 doesn't need it to be.
- F1, seam (a): a harness-built `.flow` land parks a join in its resolvers on `.canJoin`, releases it, and the join completes with one OnJoin. Red first with the wrap removed.
- F2: the full `swift test` with the switch gone, and a grep showing no reference to `KeeperJoinPath`, `KEEPER_JOIN_PATH`, `forNewKeepers`, `joinPath` or a `.drive` join path is left. The R0 rows run once each, not twice (`KeeperJoinFlowTests`' path-argument cases halve).
- F2, `AfterFinalizeRaceTests`' rewrite (if R): red first with the dropped-emit count removed. It is F2's one mutant; the rest is light track.

## 8. F2's decisions (rev 0.2), each with a recommendation

1. **`joinWaitsForTick`.** With the switch gone it equals `isTickLand`. Recommendation: delete it and switch its callers to `isTickLand`. The reason a caller branches ("a join on a tick land waits for the tick") goes into `isTickLand`'s doc once, not into a second name for the same value.
2. **The D lines.** `KeeperTurnSkeletonTests:746` is D with the premise line in §4. `AfterFinalizeRaceTests:137` is D only if the rewrite finds no segment. Recommendation: try the rewrite first.
3. **Goldens and old records.** The differential goldens are the flow's since F1, so nothing records again there. The `.pre-flip.reeval.sstr` sync-output pairs stay: they test the replay of a record made before the flip, not the drive path. Recommendation: keep them, and say so in F2's description. Only `PortlessInitializeRecordTests`' base records again.
4. **Track.** Light, as planned (Review and CI), with the one mutant in §7.

## Pull requests

Each one opens after its base merges.

1. **F1 (full track):** seam (a), the `.flow` default, the `.flow`-red fixes and the R rewrites (§3). The plan rides on it unless it lands first on its own. Shipped as #1314.
2. **F2 (light track):** the deletions of §4 and §5, the four pinned rows' rewrites or deletions, and `PortlessInitializeRecordTests`' base recorded again (its own commit). It closes #828. Rev 0.2 rides on it unless it lands first on its own.
3. **F3 (light track):** the `KeeperMembership` move (§6).

## Probes

Probes: none — the load-bearing claims are call sites and data flow read at 12b115e6 and quoted with their lines in §1 and §3. §5's reachability is an argument from the intake's supersede scope that Review checks in F2, and it names the case that would disprove it.

Probes: none — rev 0.2 maps call sites and test references read at 97412445 and quotes their lines; §5's added evidence is F1's full flow run (quoted in #1314), and the one open behavior question, whether a flow segment runs a land handler after a shutdown began, decides between the two outcomes §4 already writes for `AfterFinalizeRaceTests`.

Probes: none — rev 0.2's follow-up widens §7's F2 grep to `forNewKeepers` and `joinPath` (Review's early read); no claim changes.
