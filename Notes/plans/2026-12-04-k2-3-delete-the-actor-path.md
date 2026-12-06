# K2-3: delete the actor path (#700)

Draft 2 (2026-12-05). The plan branch now sits on PR C's reviewed head (#1074 at `debd8ea9`, round 7). The deletion starts on a branch off main right after PR C merges, and step 1 retakes the counts there. Inputs:
- the maintainer's method and decision A (both 2026-12-04, below);
- decision B on the differential suites (#135, 2026-12-05, below);
- the trap list, rev 2 (Appendix A: Code-2's `0b59910b`, taken at a2770b69, which is PR C round 1 plus a test-hook commit);
- PR C round 3's actor-path table (`2026-12-03-k2-2-4d-5-cutover.md`, "PR C round 3");
- #954's design-inputs checklist, for the rows this change touches (§ Design inputs).

PR C's rounds 5–7 (after round 3) change nothing this plan deletes. They add the turn core's launch-yield budget and its tests (`LaunchYieldTests`, core only), and fix three test fakes. Two of those fakes are in suites that stay: `JoinsAwaitingTransport` and `KeepsEventsTransport` in `KeeperCorePathTests`. The third is in `InTurnSyncFoldReportTests`, whose actor-path cases go in step 4. `CoreDiffTraceTransport`'s finite follow-up defaults go with `KeeperCoreDifferentialTests` (decision B).

Line numbers in Appendix A are a2770b69's. Every count is redone at the merge head (risk R7).

## Goal

After PR C, every live keeper runs on the turn core, and the actor-side code in `LandKeeper.swift` has two users left:
- the `.actor` test path (`LandKeeperTesting.path == .actor`);
- the re-evaluation keepers the replay runner builds.

K2-3 removes the first user and everything that only it reaches. It moves what the second user still calls into a file of its own, which #612 deletes. When K2-3 is done:
- `LandKeeper.swift` holds the facade, the core forwards and the shared model;
- the public init builds live keepers only;
- no test runs a live keeper on the actor.

Out of scope:
- the replay redesign (#612), which stays deferred until after #954 (the maintainer, 2026-12-04);
- #953 and #954, which follow K2-3 on the main line.

## The method (the maintainer, 2026-12-04)

This replaces the K2 plan's §6 rule ("one commit per path proven unreachable").

1. **Paths with no caller left are deleted in bulk.** The compiler is the proof: a compile error names whoever still uses one. Appendix A (a) lists 7 members (19 lines). More appear once the tests in § Tests go.
2. **Paths that still have a caller but should be unreachable at runtime are trapped, then deleted.**
   - Every candidate gets `preconditionFailure("K2-3: unreachable <name>")` at once: Appendix A (b1), (b2) and (b3), about 1,130 lines plus the transport branches.
   - Then one round on Linux runs the gate set below. All green: delete them all.
   - A trap fires: read its stack trace for the caller.
     - A production caller (the replay runner, the core, Examples, Tools): keep the path, and name the caller in the PR.
     - A test only: the path still goes, and so does that test's case. If its rule matters for replay, rewrite it on the runner's keeper shape (Review on the plan, MF2c).
     - Delete the rest.
   - One round, two at most. No per-path loop and no bisection.
3. **Commits may be grouped by module** for review. The proof is the trap round, not how the commits are split.

**The caveat.** A trap that doesn't fire only means no test reached it. The evidence is exactly the gate set:
- a full debug `swift test` (all test targets);
- E2E for all three encodings, with the reevaluation E2E at 0 mismatches;
- the Examples' tests: Demo, GameDemo, and the ReevaluationRunner executables, which reach `ReevaluationEngine.run`.

A path that only production traffic reaches, outside these gates, is not proven. The trap round therefore runs on the same head as the test removal (§ Tests), so a trap can't be masked by a test that still drives the actor.

## Decision A: the public init is live-only (the maintainer, 2026-12-04)

- **The public `LandKeeper` init builds live keepers only.** The `mode:`, `reevaluationSource:`, `reevaluationSink:`, `reevaluationOutputMode:` and `payloadDecoders:` parameters leave it.
- **Only the replay runner builds a `.reevaluation` keeper**, through a non-public init. The runner sits in two modules: `ReevaluationEngine` in `SwiftStateTree`, and `ReevaluationRunnerImpl` in `SwiftStateTreeReevaluationMonitor`. So the init is `package`, not `internal`. `LandKeeper.swift` already uses `package init` for its nested items (Probes).
- **The `package` init has the runner's shape and no more** (Review on the plan, MF2a). It takes only what the runner's three construction sites pass. There is no transport parameter, and no loops: `autoStartLoops` is absent and fixed to false. So no keeper, a test's included, can reach a (b3) path that the runner's keeper can't.
- **`ReevaluationOutputMode.transportAndSink` goes.** No Source constructs it. Its only users are `LandKeeperReevaluationOutputModeTests`' two tests, which build a `.reevaluation` keeper through the public init with a transport. Those tests go with it.
  - If `.sinkOnly` is then the only case, the type and its parameter go too. The runner always passes the default.
- **The ~560 lines a public-init `.reevaluation` keeper could reach** (viewer join and leave, the loops, the destroy timer, the debug freeze, `setTransport`, the re-entry and sync entries) become trap candidates: Appendix A (b3).
- **No deprecation:** there are no external users (the maintainer, 2026-11-18).

**Public API (draft list for the PR body; a source break throughout):**
- `LandKeeper.init(definition:initialState:…)` and `LandKeeper.init(land:resolverServices:initialState:…)`: `mode:`, `reevaluationSource:`, `reevaluationSink:`, `reevaluationOutputMode:` and `payloadDecoders:` removed from both. A caller that passed `.live` or nothing compiles once the label is dropped.
- `ReevaluationOutputMode.transportAndSink` removed. This is a public enum case, so an exhaustive `switch` over the type breaks. The type is also removed if `.sinkOnly` is left alone.
- `ReevaluationEngine.run(…)` and the runner's public API are unchanged. The Examples' ReevaluationRunners call `ReevaluationEngine.run` and are unaffected (Probes).
- `LandKeeperTransport.syncNowFromTransport()` and `syncBroadcastOnlyFromTransport()` (`LandKeeperTransport.swift:55`, `:61`) are public protocol requirements. Their last caller goes in step 5, so the requirements go. Their default implementations (`:404`, `:407`) and the drop-recording stand-in (`:512`, `:513`) go too, and so do `TransportAdapter`'s public witnesses (`TransportAdapter+LandKeeperTransport.swift:18`, `:24`). A conformer outside the repository that implements them still compiles: the methods become plain members.
- `public enum LandMode` (`LandKeeper.swift:33`) loses its only public use when `mode:` leaves the public init. It narrows to `package`, which the runner and the `package` init need. `LandKeeper.getMode()` returned it publicly, so it narrows to `package` too (its two callers are tests).
- `ReevaluationOutputMode` (both cases) is removed: `.sinkOnly` was its only other case, and the type and its parameter go with `.transportAndSink`. The flush's transport branch goes with it.
- Docs: `docs/core/reevaluation.md` and its `.zh-TW.md` showed a re-evaluation keeper built through the public init. They now show `ReevaluationEngine.run`, and two sentences that named the direct construction as an exception go.
- Whatever the trap round deletes that was `public` (to be listed at the merge head; Appendix A's candidates are almost all `private`).

## Decision B: the differential suites (the maintainer, #135, 2026-12-05)

Option (a) of the former Q1.
- **The actor-against-core comparisons go.** `KeeperCoreDifferentialTests` (167 at the merge head) loses its reference with the actor, and is deleted in step 4.
- **Decision B covers only the actor-against-core suites. #555's NIO golden harness stays and moves to the core** (the maintainer, 2026-12-05, option (a); Review's MF1 on the plan).
  - Five suites under `Tests/SwiftStateTreeNIOTests/Differential/` carried `.actorPath`: the `DifferentialHarness` parent, `DifferentialHarnessTests` and `DiffSelfCheckTests` (#555), and `DiffBackPressureProbeTests` (#917, off by default). `DiffLeaveTurnTests` (#676) inherits it from the parent.
  - These suites compare #555's scenarios × cells (3 encodings × tick/tickless) with the goldens in `Differential/Golden/*.json`, through a property oracle and an expected-differences list. Nothing in them compares two keepers; they were pinned only because the goldens were recorded on the actor.
  - **K2-3 drops `.actorPath` from them and keeps everything the harness carries:**
    - `.github/workflows/differential-harness.yml` and `differential-paths.yml` (protected paths);
    - `scripts/differential-gate.sh`, whose `SUITES` names both files and fails closed without them;
    - `scripts/record-differential-goldens.sh` and `scripts/classify-golden-changes.py`;
    - the golden directory;
    - the path exclusions in `build-and-test-windows.yml` and `e2e-tests.yml`.
  - **The probe** (step 1's first build item, at 3c728337; see Probes) found 12 red cells out of 84. Every one was a harness step waiting on a hold point that only the actor fires. None was a difference between actor and core. With the core's `.join` hold at its facade seam, all 84 cells pass on the core. The bytes are still to be compared on the pinned image (CI's harness job).
  - The goldens are not re-recorded. A byte difference that the pinned-image job finds goes to the maintainer before any golden or core change.
- **A case's core half stays only where it asserts something itself.** It is rewritten as a plain core test, against the core's own seams: a core hold point, a barrier park, or a `.control` input. A case whose only check is "the same as the actor" goes with nothing in its place. Step 1 sorts the 167 (first pass below) into "keep as a core test" and "delete", and the PR lists both.
  - **The sort, first pass at 3c728337** (every test body read; each row is checked again when it is rewritten in step 4):
    - 167 cases: **159 keep**, 2 delete and 6 open.
    - **Delete:** `freezeWatcherCountsEndedRegistration` runs on the actor only and has no core half. `joinShapesMatchTheKeeper` checks only "equal to the keeper".
    - **Open:** `joinThenLeave` and `tickLandClientEvent` (their core values are trivial), `refusalReasonsAreNamed` (possibly obsolete on its own), `orderedTraceOnAnEventfulTick` (weak core checks), `heldIntakeReleasedOnFailure` (it needs a concrete expected answer), and `syncStreamDraft` (frame equality only; leaning delete).
    - So the suite mostly stays, as a core suite. The work is to strip the actor halves:
      - Setup through `bothJoin`, `CoreDiffPair.make`, `pair.keeper.…` and `heldActionOnBothPaths` becomes core-only.
      - `expectSame`'s core-side checks become a core-only helper: no violations, no waits left, an empty barrier, no deferred inputs.
      - `expectInitializationCauses`, `expectNotFrozenAgain` and `expectSameTrace(failed:)` lose their keeper half.
      - The two exit tests (`staleInitializeResolutionStops`, `rejectingWitnessStopsTheProcess`) drop the `$path.withValue(.actor)` in their child.
      - Step 4 keeps the file's name, or renames it to a core name; the rename is listed in the PR.
  - Keep, at least: the join's cancel contract (MF2 on #1004, #954's D6). Cancelled before the insert, the join is void: `CancellationError`, no insert, no OnJoin. Cancelled after the insert, it completes. #954 builds on that rule.
- **The comparison stays reproducible by a tag, not by code.** There is no `#if` and no moved copy.
  - `actor-reference-final` is an annotated tag on main's commit right before the actor implementation is deleted: the parent of K2-3's squash commit on main.
  - It is created right after K2-3 merges, from the merge commit: `git tag -a actor-reference-final <K2-3 merge>^ -m "Last commit with the actor keeper and the differential suites"`, then `git push origin actor-reference-final`.
  - The message stays neutral. Before the push, check `git show actor-reference-final:Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift` (the file exists at the tag).
- **The rerun command** is recorded in this plan and in a Notes/solutions entry written in K2-3's change:

  ```bash
  git checkout actor-reference-final
  swift test --filter KeeperCoreDifferentialTests
  ```

  The entry is titled along the lines of "Rerun the actor-against-core differential at a tag after the actor is deleted". It names the tag, the commands and the toolchain the suites last passed on (CI's pinned image at the tag), and why a tag replaced the code (decision B).

## Tests: convert or delete in the same change

The trap round can't run while tests still drive live keepers on the actor: every such keeper reaches almost every trap (Appendix A, e5). So the change that adds the traps also removes or converts every actor-path live test. At PR C round 3 (00cd34ff) these are:

| Group | Count | What happens |
|---|---|---|
| Per-test `.actorPath` | 104 tests (57 traps on the core, 47 hold points or actor-only shapes) | Delete. A test that pins a behavior with no core-path equivalent gets a core-path test first, written against the core's own seam: a core hold point (`LiveLandTurns.hooks`), a barrier park signal, or a `.control` input. The reason comments in the 4d-5 plan's table say which seam each one used. |
| Reference suite | `KeeperCoreDifferentialTests` (167) | Its reference keeper is the actor. Decision B: deleted; a case's core half that asserts something itself becomes a plain core test; the comparison stays reproducible at the `actor-reference-final` tag. |
| NIO differential harness | `DifferentialHarness` and its suites (`DifferentialHarnessTests`, `DiffSelfCheckTests`, `DiffLeaveTurnTests`, `DiffBackPressureProbeTests`) | Referenced by goldens, not by the actor. They stay, and move to the core (the maintainer, option a): `.actorPath` is dropped, and the core's `.join` hold is placed at its facade. |
| Both-path rows | 61 argument sites (`[LandKeeperPath]`, `CorePathCase`, `AllocationBudgetPath`, `intakeFencePaths`) | Collapse to the core row. Each loses its `path` argument; the path assertion goes with it. |
| Exit tests' actor children | `TransportRefusalTests` (9), `TransportAdapterInTurnSyncTests` (1) | Drop the actor child; the core child stays. |
| The `.actorPath` trait and its lints | `KeeperPathTrait.swift` (3 targets), the census's two exit-test lints, the `.actorPath` reason convention | Delete. `LandKeeperTesting.path` goes too, and the census then pins that nothing names it. |
| **`.reevaluation` keepers built through the public init** | 25 test files (Probes) | Move to the `package` init. They aren't actor-path *live* tests and stay. Split out of each mixed file first, so a whole-file delete can't drop them (Appendix A, e3). Two of them (`transportAndSink…`) go with the case. |

**Split before delete.** Ten suites mix actor-path live tests with `.reevaluation` keepers: TransportRefusal, ServerInput, TicklessReplayPass, ShutdownTurn, InitAndDrainSegment, ReevaluationDrain, LandRandomStep, LandKeeperReevaluationOutputMode, ServerInputDecodeAtSubmit, ReevaluationLiveInput, and ActionJob. Their reevaluation tests move first, in their own commit, onto the `package` init. Then the live tests go.

**Actor-only `…ForTesting` hooks.** Appendix A (d) lists 45 hooks plus 4 child hooks, about 261 lines, with no user once the tests go. Round 3's by-body sweep added preconditions to 8 more and gave 3 a core branch. They are deleted with their tests. Mixed hooks lose their actor branch.

## The ReplayLegacy file (the maintainer, 2026-12-04)

After the live-only deletions, every actor-side body the replay runner's keeper still calls moves out of `LandKeeper.swift` into `Sources/SwiftStateTree/Runtime/LandKeeper+ReplayLegacy.swift`, as extensions.
- **Inventory:** Appendix A (c), from the replay-reach probe (Table A). It holds the 11 replay entries, the replay-only members they reach (about 910 lines), and two replay-only `KeeperModel` members (`initializeAfterReplayHeader`, `reportJoinsOutsideTurn`).
- **What stays in `LandKeeper.swift`:** both inits, `refuseTransportWithoutInTurnPhase`, `deinit`, the static helpers the core calls, the nested item types, `KeeperDrainFlag`, and the whole `KeeperModel` extension that KeeperMachine calls.
- **Mechanics:** the moved members read `private` stored properties (`model`, `turnSide`, `transport`, `holds`, `syncTask` and others). Each one is widened to `internal`, and the widening is listed in the PR. The file stays in Sources because the runner calls it.
- **The file's header:**

  ```swift
  // LandKeeper+ReplayLegacy.swift
  //
  // The actor-side bodies a re-evaluation keeper still runs: the replay runner's keeper
  // (`ReevaluationEngine`, `ReevaluationRunnerImpl`) replays a record through them, outside
  // the turn core. Live keepers never reach this file: they run on the turn core (#700).
  // #612 redesigns replay on typed inputs and the turn core and deletes this file. Until then
  // the reevaluation E2E (0 mismatches) guards it; don't add live behavior here.
  ```

## Order

All of this is one PR. A trap round needs the tests gone on the same head, so it can't be split into stacked PRs (their tests would overlap). Its commits:
1. Refresh Appendix A at PR C's merge head (counts, lines, the (e4) `incomingCalls` checks).
2. Split the `.reevaluation` tests out of the mixed suites; add the `package` init (the runner's shape: no transport, no loops) and move every `.reevaluation` construction onto it, the runner's and the tests'. Sort each reevaluation test by what it reaches (Review on the plan, MF2b):
   - Only the runner's 11 entries: it stays.
   - A (b3) path, such as a transport, `forceShutdown`'s non-live branch, viewer joins and leaves, or the empty-room destroy: it is deleted, or rewritten on the runner's shape when its rule matters for replay. Example: `ReevaluationDrainTests.reevaluationDrainRunsNoLandCode` builds a keeper with a transport and calls `forceShutdown()`. Its rule ("a drain runs no land code") can be asserted through `stepTickOnce` and the replay's end.
   - The PR counts each group.
3. Decision A: the public init loses its reevaluation parameters; `.transportAndSink` and its two tests go.
4. Delete or convert the actor-path live tests (§ Tests), by module; add a core-path test wherever a deleted one pinned something nothing else does.
5. Bulk-delete Appendix A (a) and whatever the compiler now names as unused.
6. Trap every (b) candidate. Run the trap round on Linux with the gate set.
7. Delete the traps that didn't fire. Keep any that fired, with their callers named in the PR.
8. Move the replay-only bodies into `LandKeeper+ReplayLegacy.swift`.
9. Update the K2 plan's row and this plan's row. Add the decision B solutions entry (the tag and its rerun command), and another entry if the trap round finds a path the reading missed.
10. After the merge (not a commit in the PR): create and push the `actor-reference-final` tag on the merge commit's parent (decision B).

Step 4 also does decision B's sort. The kept core halves land in the same commit as the differential suites' deletion.

## Carried from PR C's review (Review r4 on #1074, non-blocking)

These go into this change, which touches the same files anyway:
1. **The reverse exit-test lint** (`KeeperCensusTests`, `actorOnlyExitTests`). Its 3-line window can credit a parent's `.core` setter when a compact child closes inside the window. It should scan the child's closure by brace depth, with a fixture for a compact one-line child. Once the actor path is gone the lint only needs to refuse any `.actor` setter, so this may reduce to deleting it (§ Tests).
2. **Bounds:**
   - W7 (`RejoinHoldsPlaceTests`): the join, `leaving.value` and `rejoin.value`;
   - `inFlightWorkWaitFollowsTheCore`: the join and the submission.
3. **Nit:** `setTransport`'s doc says "On the core path (every live keeper)"; it should say "the default for live keepers". After this change it becomes simply "a live keeper".
4. **The 4d-5 plan's mutant table**, from the run at PR C's 00cd34ff:
   - C-M3 is now killed only by `droppedKeeperReleasesTheCore` (`KeeperCorePathTests`), no longer by `RecorderReleaseTests`;
   - C-M9 busy-loops the full `JoinPendingInboundTests` suite, and only `heldFlipAwaitsNoSyncTurn` run alone kills it.

   This is recorded in this plan rather than by editing the merged 4d-5 plan.

## Questions

None open. Q1 (the differential suites) is decided: see decision B (#135).

## Design inputs (#954's checklist, the rows this change touches)

#954's checklist (D1–D17, https://github.com/gmliao/swift-state-tree/issues/954#issuecomment-7429672558) binds #954's plan, not this one. K2-3 answers only the rows it touches, so that #954 finds them where it expects them.

| ID | K2-3's answer |
|---|---|
| D5 | **Deferred to #954.** #954's join prototype runs against the hand-written join on the core (`KeeperMachine`), not the actor. K2-3 removes the actor harness; the core's interleaving tests (#943 rejoin, #940/#860 ordering, T6/Tk/T8) stay where they run on the core. |
| D6 | **Handled here.** The differential cases that pin the join's cancel contract (MF2 on #1004) are kept as plain core tests (decision B):<br>• before the insert, void: `joinCancelledDuringCanJoinIsVoid`, `rejoinCancelledInTheBarrierIsVoid`, `joinCancelledThenCanJoinResolverThrowsIsCancelled`, `joinCancelledThenKickResolverThrowsIsCancelled`, `facadeRejoinCancelledAsTheLeaveEndsIsVoid`, `joinCancelledBeforeItStepsIsVoid`;<br>• after the insert, completes: `joinCancelledDuringOnJoinCompletes`;<br>• the flipped divergences, renamed for their core half (the contract above): `joinCancelledBeforeJ2bIsVoid`, `joinCancelledDuringTheKickAppliesItsLeave`, `joinCancelledDuringOnJoinCompletesOnALiveKeeper` (were `…Diverges`);<br>• `joinCallerCancelledReparksTheOthers`.<br>The kept tests get a mutant for the cloud: the core's before-insert cancel check removed must fail them. |
| D12 | **Not applicable for flows; deferred to #954 and #1077.** K2-3 adds no flow. The one-CPU failures on main are #1077; PR C's budget cleared 36 of main's 37. The core tests that K2-3 writes (the kept differential halves and the replacements for deleted actor-path tests) still go through the one-CPU cloud run once, as PR C's did. |
| D14 | **Deferred to #954 and #612; K2-3 supplies the input.** Designing replay on the flows is #954's and #612's. K2-3 produces the inventory: the replay owner's 11 entries in `LandKeeper+ReplayLegacy.swift` (Appendix A, c). |
| D15 | **Deferred to #954.** K2-3 deletes the actor's live join and leave, but the CLAUDE.md exceptions name the keeper's resolvers, the freeze drain (#129) and `LandFailureMailbox` (#732), and these stay until flows replace them. K2-3 only rewords a line in that section if a named path is gone. |
| D17 | **Handled here.** The fakes that stay already clear the way the adapter does (PR C round 5). A kept core half from the differential that uses `CoreDiffTraceTransport` keeps its finite limits. |
| D1–D4, D7–D11, D13, D16 | **Not applicable.** These rows are about #954's flows, the turn core's scheduling and the budget (#1076). K2-3 deletes code and changes none of them. |

## Risks

- **R1. A trap that didn't fire isn't proof** (§ The method). Mitigation: the gate set is named in the PR, and the trap round runs on the head with the tests removed.
- **R2. A live-only predicate on a shared path changes replay** (`Notes/solutions/2026-11-21-a-live-only-predicate-widened-on-a-shared-path-changes-replay.md`). Trapping a branch inside a member replay also runs (Appendix A b2: `runTick`, `flushOutputs`, `processPendingActions`, `performInitialization`, `runSync`) must leave the replay branch byte-for-byte. Mitigation: the reevaluation E2E at 0 mismatches is in the gate set, and each b2 trap sits after its guard line.
- **R3. Closures and `Task` bodies LSP can't see** (Appendix A, e4): the staged `keeperReference` closures, `ServerInputSubmitter`, and the loop and timer tasks. Each is read, not inferred. The three `KeeperModel` sync-follow-up stagings get `incomingCalls` before they are trapped.
- **R4. Losing coverage with the 104 deletions.** A deleted actor-path test may pin a rule no core test pins. Mitigation: § Tests' rule, checked row by row against the 4d-5 table's reasons. The 47 hold-point rows are the likely gaps: their behavior is real on the core, reached through another seam.
- **R5. Splitting the mixed suites.** A whole-file delete would drop the reevaluation tests, which are the replay path's only unit coverage. Mitigation: the split is its own commit, before any delete, and the PR body counts the `.reevaluation` tests before and after.
- **R6. Widening `private` to `internal`** for the ReplayLegacy move lets new code in the module reach actor state. Mitigation: the header's rule, and #612 deletes the file. If the widening is large, the fallback is to keep the members in `LandKeeper.swift` under a `// MARK: ReplayLegacy` (Appendix A, c).
- **R7. Line drift and a stale LSP index** (Appendix A, e6). Every count here is a2770b69's or 00cd34ff's. Step 1 redoes them at the merge head.
- **R8. Source break for anyone outside the repository** (Decision A). There is none (2026-11-18), but the PR lists every break.
- **R9. Lints and pinned counts that move:** `lint-turns.sh`'s allow-marker counts (with `TurnRulesLintTests`), the census's routed-input count, the wall-clock baseline, and the plan index. Each is updated in the commit that moves it.
- **R10. The trap round's cost.** The round needs the Linux run, E2E and the Examples. A second round is allowed once (§ The method). A third means a reading error, which gets a solutions entry rather than another round.

## Gates

- Mac: a debug build and the touched suites, plus a full debug `swift test` before each push.
- Linux: the trap round (§ The method), then the full CI after Review's GO.
- Review checks: Decision A's Public API list, the split commit's reevaluation test count, and every kept trap's named caller.

## Probes

- **Who uses the public init's reevaluation parameters** (grep over Sources, Examples, Tools and Tests, at 00cd34ff):

  ```
  == mode: \.reevaluation
    Sources: Sources/SwiftStateTreeReevaluationMonitor/ReevaluationRunnerImpl.swift Sources/SwiftStateTree/Runtime/ReevaluationEngine.swift
    Examples/Tools:
    Tests files: 25
  == reevaluationOutputMode:
    Sources: Sources/SwiftStateTree/Runtime/KeeperModel.swift Sources/SwiftStateTree/Runtime/LandKeeper.swift
    Examples/Tools:
    Tests files: 1
  == transportAndSink
    Sources: Sources/SwiftStateTree/Runtime/LandKeeperTransport.swift Sources/SwiftStateTree/Runtime/LandKeeper.swift Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
    Examples/Tools:
    Tests files: 1
  == payloadDecoders:
    Sources: Sources/SwiftStateTreeReevaluationMonitor/ReevaluationRunnerImpl.swift Sources/SwiftStateTree/Runtime/KeeperModel.swift Sources/SwiftStateTree/Runtime/LandKeeper.swift Sources/SwiftStateTree/Runtime/ReevaluationEngine.swift
    Examples/Tools: Examples/Demo/Sources/ReevaluationRunner/main.swift Examples/GameDemo/Sources/ReevaluationRunner/main.swift
    Tests files: 3
  ```

  The Examples' `payloadDecoders:` is an argument to `ReevaluationEngine.run` (`Examples/Demo/Sources/ReevaluationRunner/main.swift:161-168`), not to the keeper's init. The runner's `.reevaluation` keepers are built in `SwiftStateTreeReevaluationMonitor` (`ReevaluationRunnerImpl.swift:239`, `:317`), another module, hence the `package` init. The other two Sources hits are doc comments: `TransportAdapter+LandKeeperTransport.swift:17` and `LandKeeperTransport.swift:53`. Both say a transport method stays, as the witness a `.transportAndSink` keeper calls from its sync loop, "until #612". With the case gone that method has no caller, so it joins step 5's bulk delete, and both comments go with it.
- **`package` access already used in the file:** `LandKeeper.swift:262` and `:311` (`package init(` on the nested items). So a `package` init on `LandKeeper` needs no new language mode.
- **The actor-path inventory:** the 4d-5 plan's "PR C round 3" table (104 per-test, 57 traps; three reference suites), generated from the reason comments.
- **The carried items:** Probes: none new. Each is a review finding on #1074 r4, checked by Review in code; item 1 gets its fixture when it is fixed.
- **Still to run (step 1, at the merge head):** `incomingCalls` on `M.requestSyncTurnAfterThisTurn`, `retrySyncOnlyTurnAfterWriterDrain` and `scheduleJoinSyncTurn` (Appendix A, e4); `awaitLeaveEnd`'s reach; the trap list's counts again; decision B's sort of the 167 differential cases (first pass done: § Decision B).
- **Decision B's tag target exists only after the merge**, so there is nothing to probe now. The check is the post-merge `git show actor-reference-final:Tests/SwiftStateTreeTests/KeeperCoreDifferentialTests.swift` before the push (§ Decision B).
- **#555's harness on the core** (the MF1 probe, Mac, debug, 3c728337 with `.actorPath` dropped from the four suites; `swift test --skip-build --filter DifferentialHarness`):

  ```
  ↳ disconnect-during-keeper-join inturn.json.tick threw; the sweep goes on: disconnect-during-keeper-join inturn.json.tick: step 6 (reach keeper.join): keeper.join didn't finish within 30.0 seconds
  … the same for all 6 cells of disconnect-during-keeper-join and of teardown-during-keeper-join …
  Differential harness: 84 cell(s) run, 72 compared, 12 threw, 0 replaced, 84 listed
  ✘ Test "The pinned row keeps the leave's sync in its turn" … step 6 (reach keeper.join): keeper.join didn't finish within 30.0 seconds
  ```

  Why it failed: `HoldPoint.join` fires only in the actor's join (`LandKeeper.swift`, before the kick check). The core's steps are synchronous, so no hold can sit between a join's checks and its insert. A join's resolvers and a parked rejoin do cross effect boundaries, but J2 and the kick check run in the same step (`KeeperMachine.swift`, `.holdThenKickCheck`). Like `.leave` (Review r1 on #1074), the core's `.join` goes at the facade, before the call goes in (`KeeperOwner.joinReportingAdmission`). The scenarios check what the adapter sees (no insert yet, the disconnect queued behind the join), and a hold there gives them that. Rerun with that hold:

  ```
  Differential harness: 84 cell(s) run, 84 compared, 0 threw, 0 replaced, 84 listed
  ✔ Test run with 20 tests in 5 suites passed after 6.420 seconds.
  ```

  The Mac compares only decoded views (the goldens were recorded on CI's toolchain). The bytes are compared by the pinned-image harness job.
- **Step 2's evidence** (§ Step 2): the full debug run after each of its two commits. SwiftStateTreeTests ran 1671 tests in 184 suites after the conversion and 1656 in 182 after the sort; the other eight runners were unchanged (290, 88, 1103, 34, 395, 89, 146, 3). A grep for `mode: \.reevaluation` over Sources, Tests and Examples finds only `LandKeeper.swift`'s own forwarding. The two cloud results at 1c51121d are quoted in § Step 2.
- **Step 3's evidence:** the debug build, then a full debug run after the change. All nine runners are unchanged from step 2 (290, 88, 1103, 1656 with 6 known issues, 34, 395, 89, 146, 3). A grep for `ReevaluationOutputMode|reevaluationOutputMode|mode: \.reevaluation|reevaluationSource:` over Sources, Tests, Examples, Tools and docs finds only the designated and `package` inits in `LandKeeper.swift`. GameDemo's EncodingBenchmark is a separate package, so it isn't built here; CI's Examples job builds it.
- **Step 4's evidence:**
  - **4a:** a full debug run at eb1c8e97. 290, 88, 1090, 1612 with 6 known issues, 34, 395, 89, 146, 3: 57 fewer than step 3.
  - **4b:** a full debug run at this head. 290, 88, 1086, 1599 with 6 known issues, 34, 394, 89, 146, 3.
  - **Probe C (Mac, 3 of 3 runs):** freeze, three actions, three "input-held-frozen", resume, logged `["input-batch-3"]`.
  - **Group B:** green on the Mac and on Linux (cloud1, e1ab9277).
  - **The init-sweep flake:** a trace of each port call and of the attach's edges. In the failing runs the initialization made no port call; with a probe step before the attach, 7 of 8 runs failed; with unique land IDs, still 1 in 20. The cause is the eager start (§ Step 4).
- **Step 4's both-path rows and exit-test children:** the touched suites on the Mac after the collapse. KeeperCorePath 73 (4 suites), KeeperCoreLoop 11, TicklessActionJob 22, ResolverDeadline 15, IntakeAdmittedMembership 20, InitAndDrainSegment 13, LandKeeperInputTurn 13, TransportRefusal 8, TransportAdapterInTurnSync 9, census 10, all passed. `otherJobsRunBetweenInputTurnsOnTheCore` passed 6 runs of 6. The full debug run after it: 290, 88, 1087, 1599 with 6 known issues, 34, 394, 89, 146, 3; one cell of `SyncTablesByteIdentityTests` failed with a frame count of 119 against 117 (#474's shape; 1 run of 8 alone also failed), the rest passed.
- **E's seam** (cloud, at eb1c8e97, 5 runs of 5): with the failure posted after the "leave" step, the steps were `[awaitInitialized, leave, failLandForTesting, inputDrainDue, drainStart, drainFinished]`, the leave answered `landClosed` and no timer was armed. Without it: `[awaitInitialized, leave, inputDrainDue, recordTaken]`, one timer. The Mac then ran the four cases (in-turn and portless, dropped or not) 10 runs of 10.
- **Appendix A is Code-2's rev 2 as committed:** a diff of the appendix against `0b59910b`'s file shows only the demoted headings and the one omitted scratch-file line.
- **Step 9 (2026-12-05):** the K2 plan row and the plan index row updated; the decision B entry is `Notes/solutions/2026-12-05-rerun-the-actor-differential-at-a-tag.md` (the tag, its rerun command, the toolchain). Probes: none needed, prose only.
- **Step 8 (2026-12-05):** the replay-only actor members move to `LandKeeper+ReplayLegacy.swift` (987 lines, one `extension LandKeeper`). `currentState`, `awaitInitialization` and `stepTickOnce` stay in `LandKeeper.swift`: each forwards to the core first, so a live caller reaches them, and their actor tail is one call into the moved code. The computed and stored properties stay. The private members the moved code reads are widened to internal (listed in the PR). Mac: build, then the full debug test; one #474 byte-identity flake, which passed 3 of 3 alone.
- **Trap round result (2026-12-05):** none of the 43 sites fired. The cloud run used one process per suite (439 of 440 suites; the one red was a pre-existing test race, fixed as `rebindAbandonsTheOlderBindingsRetry`), plus `test-e2e-ci.sh` (all encodings), `test-e2e-game.sh` with `ENABLE_REEVALUATION=true`, Demo (8) and GameDemo (186). The reevaluation, replay and monitor suites, 38 in all, ran again for the three bridge traps, with none firing. The bulk delete removes all 43 sites, the two `LandKeeperTransport` requirements, and `SyncTurnReason.broadcastOnly` with the adapter's `_syncBroadcastOnlyImpl`. Mac full debug test after the delete: 9 targets green, 0 failures.
- **Review r1 round (2026-12-05, Mac, debug):** MF-2's adapter case and KCD's backstop case show the refusal applied before the output step: `reentryViolations` +1, `lateReentriesApplied` +0, no flip, no frame. `lateReentryBackstop` (no transport) still applies the refusal by the frame's backstop, once. S-2's single failing pass gave `round == 11` (the earlier action and A applied, B dropped), and it passed 10 runs of 10 together with the join-flip suites. The touched suites: 351 tests in 29 suites, 60 in 7, 25 in 3, all passed. The full debug run is quoted in the PR's round comment. The 4a audit was a read-only pass over the 57 tests at a3dd2546 (no build); its "to decide" rows are probed in #1090.
- **Review r2 round (2026-12-05, Mac, debug):** the tickless input-turn case (S-A) shows the stored refusal applied at the output step's start: the caller gets `landClosed`, `reentryViolations` +1, `lateReentriesApplied` +0, no phase planned. A first build applied the stored refusal in the tick body even without a transport, and `lateReentryBackstop` failed (`coreLate == 1` expected): with no output step the frame's backstop must apply it, so the early check runs only when the tick has a transport. The refused tick's frame (S-B) holds the `.keeperReentry` failure without `endsInputs`, its hash, and no sync output. Full debug run: 290, 88, 1090, 1598 (6 known issues), 34, 394, 89, 146, 3, all passed.
- **Trap round, the legacy sync bridge (2026-12-05):** the three `syncNowFromTransport`/`syncBroadcastOnlyFromTransport` calls (processPendingActions, runTick's replayed passes, runSync's reevaluation branch) are trapped when the keeper holds a transport. The requirements go in step 5 only if no trap fires. Probes: the trap round's cloud runs (full test, E2E with reevaluation, Examples).
- **The 4a correction's checks (#1090, 2026-12-06, Mac, debug, at 7994fac2):** the suites holding them passed: 25 tests in 3 suites, 73 in 7, 307 in 29, 0 failures. Among them `teardownWaitsForTheFailingStep` (order `[joinReport, landDidFail]`), `flipWaitsForRegistration` on the core, `shutdownBatchThatFailsTheLand` with the report before `landDidFail`, and T5–T8 with `destroyHandlerOutputsDropped` 1 after the drain (0 while T7 holds).

---

## Review r1 on #1089 (2026-12-05)

- **MF-1, the maintainer's choice (b):** a refusal during a step ends the land before that step's output step; no mailbox is involved. `runTurnOutputs` applies the sentinel's stored failure at its start, so the sync phase, its join flips and its sync lag don't run on a refused tick. This matches when the removed actor keeper's mailbox applied it. K2-2 plan §14.2 carries the line. Entry: `Notes/solutions/2026-12-05-a-failure-found-in-a-step-ends-the-land-before-its-output-commit.md`.
- **MF-2:** the adapter-level case `handlerReentryEndsTheLandBeforeTheOutputStep`, plus the KCD backstop case with the same expectations.
- **MF-3, decision A held by construction:** the designated init is private, and its precondition says a re-evaluation keeper has no transport and runs no loops; `setTransport`'s actor tail asserts the same. The (b3) members a re-evaluation keeper still compiles wait for #612.
- **The `admitJoiningSession` requirement (Main, 2026-12-05):** only the actor's join called it, and the re-evaluation keeper's join never could (no transport). It is removed with the actor's `admitJoiningInTurn`; `admitJoiningSessionInStep` is now required, with no default. Migration: a conformer that relied on the default implements `admitJoiningSessionInStep` and returns `InStepJoinAdmission(.notAdmitted)`. The two tests of the forwarding default go with it.

### Step 4a's deleted tests: the audit

All 57 tests deleted in 6afdf38a (44) and e7e387da (13) were audited one by one, counted by test function (a parameterized test is one): 15 covered by a surviving test (4 of them partly, one with the core's changed contract), 32 portable onto a core driver, 4 actor-only, 6 to decide. The rows below sum to those counts: 15 in the covered group, 32 in the ported and #1090 rows, 4 actor-only, 6 in the two to-decide places (the handler-index row and the last row). Most used the actor only as a driver: `runSyncLoopIterationForTesting` becomes `liveTurns.driveSyncDueForTesting(now:tickDeadline:)`, and `stepTickOnceForTesting(at:)` becomes `stepTickOnce()` with lateness checked by inequality.

| group | tests | decision |
|---|---|---|
| The sync handler's outputs, scope and RNG | `ReadOnlyHandlerOutputsTests` (3), `StepScopeTests.syncHandlerContextIsScoped`, `LandRandomStepTests.canJoinAndSyncAreDetached` | **ported in this PR** (driver swap only) |
| #69/#90 late-joiner decode | `flippedJoinerDecodesBroadcastKeysDefinedBeforeItJoined` (3 encodings), `pathIndexMemberAndJoinerDecode` | **ported in this PR**: the join flips in the sync-only turn its registration requests |
| Tick-turn re-entry | `tickTurnReentryAtEveryPortCall`, `tickTurnReentryEndsTheLand` | #1090: the expected call counts per tick kind have to be re-derived on the core |
| Failed-tick replays | `failureOutsideATickReplays`, `failureInsideTheFirstTickReplays`, `recordedTickRefusalReplays`, `recordedStaleRefusalReplays` | #1090: each needs a recording core keeper replayed through `ReevaluationEngine.run` |
| Fold reporting | `foldsAreReported`, `noFoldWhenTickFarAway`, `lateTickCountsOneFold`, `foldEndsWithAPortlessTickTurn`, `reportedAtFirstTurnWhenItsSyncDefers`, `notCalledWhenNotRecording`, `coincidentSyncFolds`, `cadenceKeepsSyncLoopInterval` | #1090: exact values need the harness's `.syncDue`/`.tickDue(fold:foldStart:)` |
| Frame, twin and portless singles | `queuedFailureOutranksAJoinReportReentry`, `fallbackEncodeErrorStaysWithItsInput`, `syncLoopWithoutPort`, `throwingBodyFlushes`, `stagedEffectsRunInOrderAtTheFlush` | #1090: the first two on the core twin (`appendPendingItemForTesting`, `queueLandFailureForTwinForTesting`), the portless loop sync by `driveSyncDueForTesting`, the last two as `KeeperTurnFrame.run` unit tests |
| The join-flip set | `flipBudgetIsFIFO`, `joinSyncUnderBackPressureWaitsForThePeriodicSync`, `registrationInFoldWindowWaitsForTheTick`, `failedFirstSyncNotesItsFailure`, `syncOnlyTurnAfterTheNoteRunsNoPhase` | #1090, same driver swap; the uncovered halves of `joinTimesOut` and `freezeDropsPendingFold` (covered group) go with it |
| ActionHandlerIndex edges | `outOfRangeIndexIsSkipped`, `itemWithoutAnIndexRunsTheValueTypesHandler` | out of range: #1090, through the core twin. No index: nothing builds a nil index, so the branch and its test are a #612 question |
| Covered (15) | `cancelledWhileWaiting` (W6): KCD "W6 on the core"; `cancelledBeforeTheWait` (W6b): KCD's MF2 (b) case, cancelled before J2b, and its `.noWaiter` case (the actor's waiter-cancel counters have no core counterpart: the core withdraws in a `.joinCallerCancelled` step); `cancelAfterTheLeaveEnded` (W6c): KCD "W6c on the core"; `cancelAfterTheDrainReleased` (W6d): KCD "W6d on the core"; `drainHeldAtEachAwaitOnTheCore`: `InitAndDrainSegmentTests` T5–T8 on the live core keeper; `throwingDestroyResolverOnTheCore`: `InitializeTwoStageTests.destroyHandlers(failingResolver:)`; `teardownWaitsForTheFailingTurn`: KCD's `TracePair.expectTrace(failed:)`, which requires the teardown's `landDidFail` and `onLandDestroyed` last in the port trace; `newerJoinSupersedes`: `TransportAdapterJoinHeldEventsTests.endedJoinDiscardsItsEvents(disconnect: false)`; `flipWaitsForRegistration`: `TransportAdapterJoinHeldEventsTests.registrationAfterOnJoinKeepsTheStamp` (the join completes with no later tick or sync, so the registration's turn flipped it); `sessionEventBeforeFlipIsHeld`: the same test, plus `onJoinEventsFollowTheFirstSync`; `fallbackEncodeRunsBeforeTheHold`, with the core's changed contract: KCD `entryRefusedFromAPayloadEncode` (the encode runs before the batch's frame, and a callback from it is refused); partly: `freezeDropsPendingFold` (KCD `freezeAndResume` pins the `.dropFold`), `flagReadOnSetTransport` (KCD `ticklessRefusedAttachEndsTheTurnRecord(foldRead: true)` reads the flag at the attach), `backstopAppliesLateReentry` (KCD `lateReentryBackstop`, the first half) and `joinTimesOut` (`LandRouterTests.timeoutIsCleanedUp`) | covered; the partial ones' remainders (the end-to-end freeze, the folds reported after a late attach, the second re-entry on a failed land, "never flips later") are #1090 rows |
| Actor-only | `inputTurnResultSetterConsumesWhatItDisplaces`, `loopStartDeadlineOrder`, `cancelledWaiterWaitReturnsFalse`, `turnRecordAwaitsItsOwnSubmission` | stay deleted: the behavior has no counterpart on the core |
| To decide | `drainHeldOnTickInFlight`, `emptyRoomDrainBeforeTheTurn`, `callOutFlushesFirst`, `reentryInTheFlushSkipsTheCall`, `replayRereadsAChangedQueue` | #1090: the two drain races are probed on the core first; the two `callOut` cases become `KeeperTurnFrame.run` unit tests; the replay one runs on a re-evaluation keeper |

**Correction (Review's final round on #1089, done in #1090):** three covered rows overstated, and count as partly covered: 7 of the 15, not 4. Their missing checks were added in #1090:
- `teardownWaitsForTheFailingTurn`: no `expectTrace(failed:)` caller drives a queued failure with a join report. Ported on the twin (`KeeperTurnSkeletonTwinTests.teardownWaitsForTheFailingStep`); `shutdownBatchThatFailsTheLand` now also checks that the report reaches the port before `landDidFail`.
- `flipWaitsForRegistration`: `registrationAfterOnJoinKeepsTheStamp` lost the negative half (no flip and no frame while the registration is held, through a tick and a sync loop iteration). Ported on the core driver (`TransportAdapterJoinFlipTests.flipWaitsForRegistration`).
- `drainHeldAtEachAwaitOnTheCore`: T5–T8 didn't count the output AfterFinalize makes after its await (m12). Each now expects `destroyHandlerOutputsDropped == 1` after the drain, and T7 expects 0 while held.

The dead leftovers the audit found are deleted in this round: the actor-only hooks with no caller (S-6), `syncThenTick`, `runSyncOnlyTurn`, `Site`, `TickKind`, `HeldLoopStartClock` and the unused `ActionHandlerIndexTests` fixtures.

## Step 1: the refresh at 3c728337 (main after PR C)

**Whole members, (a) and (b1).** Every member's body is byte-identical to a2770b69's. Only the lines moved: `LandKeeper.swift` grew from 9,541 to 9,741 lines. The current ranges:

| Member | Lines at 3c728337 |
|---|---|
| `debugHeldInputCount` | **gone**: PR C deleted it. (a) is 6 members, 18 lines |
| `ensureTickIdForTicklessLand` | 3604-3610 |
| `recordsInputs` | 523 |
| `countsPasses` | 4542 |
| `makeResolverContext(_:)` (actor) | 3524-3526 |
| `detachedRandom()` (actor) | 3595-3597 |
| `debugBeginWork()` (actor) | 2068-2070 |
| `runTickTurn`, `finishTickTurn` | 4487-4500, 4506-4508 |
| `runInputDrain`, `scheduleInputDrain` | 5187-5207, 5174-5180 |
| `awaitInputTurn` | 5160-5171 |
| `rejectIfAppendedInputDropped`, `debugWaitWhileFrozen` | 5152-5158, 2058-2065 |
| `kickServerInputTurn`, `startServerInputKick` | 3474-3478, 3482-3489 |
| `completeAction`, `releaseCompletedActionJob` | 2672-2680, 2686-2690 |
| `resumeSlotWatchers` | 2973-2979 |
| `runSyncOnlyTurn`, `runSyncOnlyTurnIfInTurn` | 4829-4836, 4839-4842 |
| `runRetriedSyncOnlyTurn`, `runJoinSyncTurn`, `runPendingSyncTurnAfterTurn` | 4845-4850, 4854-4862, 4955-4961 |
| `runFollowUpSyncOnlyTurn`, `acceptsSyncTurn(through:)`, `endRequestedSyncWork` | 4907-4910, 4896-4905, 4980-4989 |
| `bindSyncRequester` | 4886-4888 |
| `periodicJoinSyncAllowed` (actor) | 2440-2442 |
| `runOnJoinResolvers` (actor) | 2140-2156 |
| `endDebugFreezeForShutdown`, `applyShutdownTurnBetweenTicks` | 3202-3214, 3219-3225 |
| `runFailureTeardown` | 5407-5411 |

The list comes from a script: each member's declaration is found and its range taken by brace matching, then its body is compared with a2770b69's. Where a name has a second match, it is the `KeeperModel` member of the same name, and that member stays.

**The hosts of (b2) and (b3).** Three of the members holding trap branches changed: `submit`, `handleClientEvent` and `joinReportingAdmission`. In all three, the change threads #1055's sender ticket (`ticket: SenderTicket`, `entryGeneration`). No guard line moved relative to its branch, so the guards Appendix A names hold. The other hosts are byte-identical. The branch line numbers inside them are retaken in step 6, where each trap is placed by reading.

**(e4) `incomingCalls` on the three `KeeperModel` sync follow-up stagings** (LSP, 3c728337):
- `requestSyncTurnAfterThisTurn` (7910), `retrySyncOnlyTurnAfterWriterDrain` (7939) and `scheduleJoinSyncTurn` (7976) have one caller each, `KeeperModel.applyInTurnSyncResult` (7855).
- `applyInTurnSyncResult` is called by `runTurnOutputs` (8006) and `syncOnlyTurnBody` (`KeeperModel+Drivers.swift:132`).
- `syncOnlyTurnBody` is called from `KeeperMachine` (`answerQuery`, `requestJoinSyncTurnBody`, `syncDueStep`, `syncFollowUpDueBody`) and from the actor's `runSyncOnlyTurn`.
- So the three are live core paths. They are **not** trap candidates and stay in the shared model. Only the actor-side members they stage when `!onCore`, which are (b1)'s `runRetriedSyncOnlyTurn`, `runJoinSyncTurn` and `runPendingSyncTurnAfterTurn`, are traps.

**`awaitLeaveEnd`** (2809): LSP finds one caller, the actor's `joinReportingAdmission` (2240, `.awaitLeave`). On the core a join waits for the leave in the core's barrier (`KeeperMachine`, `turn.wait(... .leaveEnd ...)`). The replay runner's keeper does run the actor's join head (Table A, "Joins"). There, `awaitLeaveEnd` needs a leave in flight, and reevaluation skips OnLeave (Appendix A, e). So it stays where rev 2 put it: a (b3) trap. If the trap fires, it moves to ReplayLegacy with the join head.

## Step 2: done (1b6e5fac, then the sort commit)

- **The `package` init** `LandKeeper(reevaluating:initialState:source:payloadDecoders:sink:services:landID:logger:)` builds the runner's shape: `.reevaluation`, `.sinkOnly`, no transport, no loops, no live state-hash recording. `source` is optional, so a test can build a keeper that replays nothing in order to check what such a keeper refuses. The runner's three sites (`ReevaluationEngine.swift:302`, `ReevaluationRunnerImpl.swift:239`, `:315`) and 30 test sites moved onto it. The full debug run was unchanged (1671 in the SwiftStateTreeTests runner).
- **The sort (MF2b)**, read test by test:
  - 48 tests build a re-evaluation keeper. 30 call only the runner's entries and stay.
  - 18 reach something the runner never does:
    - **13 deleted:** `ReevaluationDrainTests`' two reevaluation cases, `HandlerServiceMarkerTests.replayDropsAnObserversSink`, `LandRandomStepTests.viewerCanJoinOnReplayIsDetached`, three of `ReevaluationLiveInputTests`, `TransportRefusalTests.reevaluationIsExempt`, `LandKeeperLoopPhaseOffsetTests.reevaluationAppliesNoOffset`, `InitAndDrainSegmentTests.replayAttachDuringOnLandDestroyed`, and the three of `LandKeeperReevaluationOutputModeTests`, whose file goes.
    - **3 rewritten:**
      - `RecordPayloadFormatTests`' two initialization probes use `initialize()` instead of a `leave`.
      - `ShutdownTurnTests.replayShutdownKeepsTheViewers` folds its "the replay land stays open" into `replayStopsAtShutdown`; its viewer part goes.
    - **1 kept:** `ServerInputTests.refusalsQueueNothing`. A replayed handler can submit through `ctx.serverInputs`, and gets `.refused(.notLive)`.
    - `ReevaluationLiveInputTests.otherEntriesRefuse` pinned the same refusal, plus an action and an event that no production caller can send to a replay keeper. Its file goes whole.
  - Result: the SwiftStateTreeTests runner goes from 1671 to 1656 tests and 184 to 182 suites. The other runners are unchanged.
- **Step 3 (decision A):** both public inits lose `mode:`, `reevaluationSource:`, `payloadDecoders:`, `reevaluationSink:` and `reevaluationOutputMode:`. `ReevaluationOutputMode` is removed. `LandMode` and `getMode()` become `package`. The three call sites that passed `mode: .live` drop it: one test, and two in GameDemo's EncodingBenchmark, an Examples commit. The `.reevaluation` sync-loop branch that calls `syncNowFromTransport` stays for the trap round (b3). Its comment no longer names the removed type.
- **Nothing builds a re-evaluation keeper through a public init** (grep over Sources, Tests and Examples). Step 3 takes the parameters out of both public inits: `init(definition:…)` and `init(land:resolverServices:…)`. Both belong in the Public API list.

**Cloud, at 1c51121d** (carries to this head; the later commits are comments, plan and the steps above):
- `k23-golden-bytes`: CI's byte gate on Swift 6.4.3 x86_64 gave "84 run, 84 compared, 0 threw, 0 replaced, 84 listed", with bytes compared and the git status clean. There is no byte difference and no golden to re-record.
- `k23-m-joinhold` (the facade `.join` hold removed) is **killed**. The 12 `*-during-keeper-join` cells and `DiffLeaveTurnTests`' pinned row fail at "step 6 (reach keeper.join)". The golden-index test stays green, and nothing hangs past its bound.

## Step 4: the per-test `.actorPath` tests

**4a (6afdf38a, e7e387da):** the 57 tests whose reason was a trap on the core are deleted. On the core they call an actor turn body or `runSyncLoopIterationForTesting` directly, so they test the actor's own mechanics.

**4b: the other 48.** These hold at a point the core doesn't take, or pin an actor-only shape. A read-only audit at 721c0754 checked each against every core test.

| Verdict | Count | What happens |
|---|---|---|
| COVERED | 12 | Deleted. A core test already pins the rule. |
| ACTOR-ONLY | 8 | Deleted. The window doesn't exist on the core (the kick and its leave are one step), or the test is a lint of the `.actorPath` trait itself. |
| GAP | 28 | A core test first, then deleted. |

The 28 GAP rows, by seam:

| Actor test | Core replacement | Seam |
|---|---|---|
| `ActionJobTests.kindsAreSeparate` | `kindsAreSeparateByDeadline` | The group is abandoned by its deadline, not by a cancel |
| `KeeperSequenceLeaseTests.takeWhileLentIsCounted` | The same test, on the core | `.takeSequenceWhileLentForTesting` (a new control input) |
| `TransportAdapterActionJobTests.disconnectDuringSubmitReturn`, `.staleIntakeAnswer` | The same tests, on the core | `.actionSubmitted`, which the facade's `submitAction` now fires |
| `KeeperTurnSkeletonTests`: `reentryEndsTheLandInTheTurn` and the four `…AtEveryPortCall` sweeps, `staleRefusalReentryRefusesTheJoin` | The same tests, on the core | The core's own call lists (input 4, initialization 4, sync-only 3, settle 2, stale refusal 1). The actor mailbox check is dropped, and so is the witness-after-phase case, a read the core doesn't make. |
| `RejoinHoldsPlaceTests.secondLoginKeepsItsHold` | `secondLoginKeepsItsPlaceAfterTheFirstFails` | The leave-end barrier and the OnLeave resolver gate |
| `LandManagerSingleFlightTests.joinSuspendedBeforeInsertIsRejected`, `TransportAdapterRegisterSessionTests.registrationWaitsForQueuedJoin` | The same tests, on the core | `.join` at the facade |
| `JoinReplacedDuringOnJoinTests.drainWhileTheRejoinWaits` (failure cause) | `failureWhileTheRejoinWaits` | The OnLeave resolver gate. The shutdown cause is `KeeperCoreDifferentialTests.stopWhileTheRejoinWaits`. |
| Batching: `LandKeeperInputTurnTests.clientEventsInOneDrainGetTheirOwnOutcomes`, `.throwAfterInnocentInputInOneBatch`, `TicklessReplayPassTests.multiInputPassReplaysExactSequences`, `ClosedGatePendingFailureTests.failureItemInTheBatchClosesEveryCaller` | `…OnTheCore` / `…BehindAFreeze` versions | The freeze barrier. A resume releases the held inputs as one batch. |
| `TicklessPassOrdinalTests.ticklessFailureInsideAPass` | `ticklessFailureInsideAPassBehindAHeldRecord` | An earlier action's `.turnRecord` held, so the action and the failure queue behind it. The freeze can't build this batch: a frozen action has no sequence yet, so a failure submitted meanwhile is appended ahead of it. |
| `LandKeeperInputTurnTests.otherJobsRunBetweenInputTurns` | `otherJobsRunBetweenInputTurnsOnTheCore` | Planned for #1076, but green on main (cloud1, both pools): each batch that applied an input ends its step at the record's handoff (`.awaitRecordTaken`), so a job runs before the next batch. A plain core test on a non-recording land; on a recording land the job and `.recordTaken` race. |
| Recording-land holds: `DrainTurnTests.drainWaitsForOverlappingTicks`, `InitAndDrainSegmentTests.heldAtInitializeRecord`, `.failedAtInitializeRecordStartsNoLoop`, `ShutdownTurnTests.tickStopGate`, `.shutdownTurnSendsNoFrame`, `IntakeAdmittedMembershipTests.nonDeferringJoinGapFrameCarriesTheGeneration`, `TicklessActionJobTests.leaveBetweenDeliveryAndApply`, `.landFailureBetweenDeliveryAndApply` | Core tests, each naming its row | `.turnRecord` (on the initialization record too, a new seam that mirrors the actor's), `.drainStart` |
| `ShutdownTurnTests.droppedLeaveArmsNoDestroyTimer` | The same name, on the core | The post-step hook (`onInputSteppedForTesting`) posts `.failLandForTesting` after the "leave" step; it is stepped before the leave's queued `.inputDrainDue`. Found by a seam search on the cloud (candidate c of three). |

34 of the 48 are deleted here. The other 14:
- 11 run on the core as they are (the rows above that keep their name).
- `droppedLeaveArmsNoDestroyTimer` is rewritten on the core in place (its seam is in the table).
- The census's two `.actorPath` lints go with the trait.

**The init sweep's race.** A keeper's init starts the initialization eagerly, so a test that attaches its transport afterwards races it. The sweep builds under `defersInitialization` (`Notes/solutions/2026-12-05-eager-initialization-races-a-later-attach.md`).

**A core gap found and fixed here.** A re-entry from `syncTurnNow`'s witness ended the land, but the caller got `.skipped`, where the actor answered `.landFailed`. The `.syncTurnNow` step now answers `.landFailed(failure)` when the witness's refused call failed the land. The sync-only sweep's call 1 pins this. So do the two #997 pins (Review r1 MF1, r2 should 3), which expected `.skipped` before; this is a change to a reviewed answer.

## Appendix A: the trap list, rev 2 (draft input, at a2770b69)

Kept as it was written, so its line numbers are a2770b69's; step 1 retakes it. Its headings are demoted to the third level, and one line naming a local scratch file is left out.

### K2-3 trap list (draft input, #700)

Draft input for K2-3: not indexed, not a plan yet. Base: a2770b69 (PR C #1074 at b702b0d5 plus a test-hook commit); refresh against PR C r2. Appendix: the replay-reach inventory it builds on.

Revision 2 (2026-12-04): **the maintainer's decision A** on the public-init reevaluation path. Only the replay runner builds `.reevaluation` keepers, through an internal init, and the public init is live-only. The about 560 lines that were "needs a decision" in (c) move to the trap candidates as (b3). The (e1)–(e3) prunes that rested on a public-API reevaluation keeper fall with them. `.transportAndSink`'s users were rechecked (b3).

### K2-3 trap list: LandKeeper.swift actor-side code

Based on a2770b69, which is b702b0d5 (PR C #1074) plus the hooks commit. The checked-out tree is a987ada7, whose Sources equal a2770b69.
Every line number refers to `Sources/SwiftStateTree/Runtime/LandKeeper.swift` in the current file.
Evidence tags:
- **LSP**: `findReferences`/call hierarchy. The index is stale (positions sit about 50 lines behind), so I queried at LSP's coordinates and checked each result by reading.
- **read**: established by reading the source or by a whole-repo grep over Sources and Tests.

Two premises:
- **"Live" means a core keeper.** `liveTurns` is set only when `mode == .live && LandKeeperTesting.path != .actor` (1388). A core keeper builds its turn side with an empty `KeeperReference()` (1402). So every staged `keeperReference?.keeper as? LandKeeper` closure does nothing on the core (read).
- **"Replay" means a `.reevaluation` keeper the runner builds** (decision A, rev 2): `ReevaluationEngine.run` and the two `ReevaluationRunnerImpl` sites, through an internal init, with `autoStartLoops: false`, no transport and the default `.sinkOnly` output. Rev 1 also counted a keeper built through the public API; see (e1) for what that covered.

### (a) Delete outright: no caller left
| Member | Lines | # | Evidence |
|---|---|---|---|
| `debugHeldInputCount` (internal var) | 999 | 1 | LSP: 1 ref, the declaration. read: no hit in Sources/Tests |
| `ensureTickIdForTicklessLand()` | 3473-3479 | 7 | LSP: declaration only. read: no hit |
| `recordsInputs` (private var) | 514 | 1 | LSP: declaration only. read: callers use `behavior.recordsInputs` |
| `countsPasses` (private var) | 4406 | 1 | LSP: declaration only. read: callers use `behavior.countsPasses` |
| `makeResolverContext(_:)` (actor, 1 argument) | 3397-3399 | 3 | LSP: declaration only. read: every call is `KeeperModel.makeResolverContext(behavior,_)` 5845 |
| `detachedRandom()` (actor) | 3464-3466 | 3 | LSP: declaration only. read: every call is `KeeperModel.detachedRandom(behavior)` 6358 |
| `debugBeginWork()` (actor) | 2022-2024 | 3 | read: `kickServerInputTurn` 3349 calls `model.debugBeginWork()` directly. Every other hit is the model's. LSP gave 1 reference at its coordinate |

**Total: 7 members, 19 lines.** None is public or package API, and no member is reachable only from them.
The `cancel…/expire…/remove…ForTesting` hooks that grep showed with no caller are each called from a `Task`/`onTermination` inside a sibling hook (785, 2723, 2806, 2868, 4863, 4954). They belong to (d), not here.

### (b) Trap candidates
Each of these has a caller, but by reading it can't run on a core keeper or on any `.reevaluation` keeper. Today only the `.actor` test path reaches them.
The guard reason names the line that stops reevaluation. Core keepers never reach actor members, because the entries forward before.

### (b1) Whole members: 26 members, 205 lines
All are `private`/`fileprivate` except `startServerInputKick`, which is nonisolated internal. That is why grep hits in KeeperMachine and LiveLandTurns are same-name members of other types (read).

| Member | Lines | # | Guard reason (read) |
|---|---|---|---|
| `runTickTurn`, `finishTickTurn` | 4351-4364, 4370-4372 | 17 | only caller is `runTick` past `routesThroughTurn` (4015, `mode == .live`). LSP |
| `runInputDrain`, `scheduleInputDrain` | 5034-5054, 5021-5027 | 28 | callers: `runTick` 3974 (tickless and live), `awaitInputTurn`, the live part of `runForceShutdown`, and the staged `M.scheduleInputDrain` 6491 (`!onCore`) |
| `awaitInputTurn` | 5007-5018 | 12 | callers are all past live guards: `submit` 3204, `handleClientEvent` 3282, join `.awaitInputTurn` (needs an OnJoin input; reevaluation skips it at 7066), `driveLeave` (`leaveBegin` returns `.done` at 6830), `startServerInputKick` |
| `rejectIfAppendedInputDropped`, `debugWaitWhileFrozen` | 4999-5005, 2012-2019 | 15 | only `submit`/`handleClientEvent` past 3204/3282 |
| `kickServerInputTurn`, `startServerInputKick` | 3347-3351, 3355-3362 | 13 | callers: `submitLandFailure` past 4923; `releaseServerInputsHeldWhileFrozen`, whose list stays empty because `serverInputIntake` refuses `.notLive` at 5584; `M.kickServerInputTurn` 9488 (`!onCore`) |
| `completeAction`, `releaseCompletedActionJob` | 2604-2612, 2618-2622 | 14 | staged only by `M.startActionJob` with `!onCore` (5989, 6005). Action jobs start from live `actionIntake` only |
| `resumeSlotWatchers` | 2880-2886 | 7 | only `awaitActionResult` past its slot guard 2646. Reevaluation fills no action slots (`submit` returns at 3204) |
| `runSyncOnlyTurn`, `runSyncOnlyTurnIfInTurn` | 4680-4687, 4690-4693 | 12 | every caller sits behind `syncsInTurn` (911: `mode == .live`), `acceptsSyncTurn` (4748: `mode == .live`) or `transportHasJoinsAwaitingSync` (2361) |
| `runRetriedSyncOnlyTurn`, `runJoinSyncTurn`, `runPendingSyncTurnAfterTurn` | 4696-4701, 4705-4713, 4806-4812 | 22 | staged only from M bodies 7728, 7750, 7789 when `!onCore`. Their callers run in the in-turn sync phase (live). See (e4) |
| `runFollowUpSyncOnlyTurn`, `acceptsSyncTurn(through followUp:)`, `endRequestedSyncWork` | 4758-4761, 4754-4756, 4827-4836 | 17 | callers are all in this group, or `syncTurnNow` past `acceptsSyncTurn` (4793) |
| `bindSyncRequester` | 4737-4739 | 3 | callers `acceptsSyncTurn` 4748 and `syncTurnTicket` 4768 both test `mode == .live` first |
| `periodicJoinSyncAllowed` (actor var) | 2393-2395 | 3 | only `requestJoinSyncTurn` past 2372 (`transportHasJoinsAwaitingSync`, live) |
| `runOnJoinResolvers` (actor) | 2094-2110 | 17 | join `.runOnJoinResolvers` is returned only past the reevaluation guard 7066 |
| `endDebugFreezeForShutdown`, `applyShutdownTurnBetweenTicks` | 3109-3121, 3126-3132 | 20 | only `runForceShutdown` past 3067 (`mode == .live`) |
| `runFailureTeardown` | 5254-5258 | 5 | staged by `M.failLand` 7412 only past the reevaluation return 7362. On the core, `keeperReference` is empty |

### (b2) Live-only branches inside members that stay: 20 sites, about 365 lines
Each trap goes at the first line inside the guard.

| Member | Branch lines | # | Guard line |
|---|---|---|---|
| `runTick` | 3974-3981, 4015-4026, 4298-4308, 4315-4324 | 41 | 3974 (tickless, live); 4015 `routesThroughTurn`; 4298/4315: the state hash and recorder exist only when `mode == .live` (1328, read) |
| `flushOutputs` `.live` case | 842-860 | 19 | switch on mode. **Keep** the `.transportAndSink` case at 861 (e1) |
| `processPendingActions` | 3692-3710 | 19 | 3692 |
| `performInitialization` `.runResolvers`, `.submitRecord`, `.finish` | 1687-1727 | 41 | requested only by the live `initializeBegin` path (8762 returns before). **Not** `.startLoops` 1728 (e2) |
| `runSyncRequests` | 892-894 | 3 | 892 (`syncsInTurn`) |
| `runSync` in-turn branch | 5148-5163 | 16 | 5148 `syncsInTurn`. **Keep** the reevaluation branch 5164-5166 |
| `runForceShutdown` live part | 3078-3097 | 20 | 3067 |
| `submit` tail | 3206-3234 | 29 | 3204 |
| `handleClientEvent` tail | 3284-3305 | 22 | 3282 |
| `submitLandFailure` tail | 4924-4936 | 13 | 4923 |
| `requestJoinSyncTurn` tail | 2373-2384 | 12 | 2372 |
| `syncTurnNow` tail | 4794-4802 | 8 | 4793 `acceptsSyncTurn` |
| `driveLeave` `.runOnLeaveResolvers`, `.awaitInputTurn` | 2994-3017 | 24 | `leaveBegin` 6830 (reevaluation: `.done`) |
| `joinReportingAdmission` `.admit` with a sequence, `.runOnJoinResolvers`, `.awaitInputTurn` | 2221-2232 | 12 | 7066: no OnJoin input, so `joinSequence` is nil (2217) |
| `releaseServerInputsHeldWhileFrozen` body | 3368-3371 | 4 | 3367 (the list is empty, 5584) |
| `awaitActionResult` past the slot guard | 2650-2672 | 19 | 2646 |
| `M.startActionJob` actor staging | 5988-5990, 6003-6025 | 26 | `onCore` 5996. Actions are live-only |
| `M.scheduleInputDrain` staging | 6492-6496 | 5 | 6491 |
| `M.requestSyncTurnAfterThisTurn` / `retrySyncOnlyTurnAfterWriterDrain` / `scheduleJoinSyncTurn` staging | 7728-7734, 7750-7759, 7789-7798 | 27 | `stageCoreSyncFollowUp` (core); in-turn sync phase (live) |
| `M.failLand` keeper teardown, `M.kickServerInputTurn` staging | 7412-7414, 9488-9489 | 5 | 7362 / 9483 |

**(b1)+(b2) total: about 570 lines.** That is 205 in whole members and about 365 in branches. The two `M.*` sync-follow-up rows need the check in (e4) before trapping.

### (b3) By decision A: the public-init reevaluation path, about 560 lines
Rev 1 listed these as "needs a decision" in (c): a `.reevaluation` keeper built through the public API reached them, and the runner never did. Under decision A the public init is live-only, so a live keeper is a core keeper and forwards before every one of them. The runner's keeper doesn't reach them either (Table A). They are trap candidates on the same terms as (b1)/(b2): only the `.actor` test path reaches them today.
- Joins: `joinReportingAdmission` head 2150-2220, `ensureInitializedForJoin` 1564-1570, `admitJoiningInTurn` 2351-2354, `resolverAbandonment` 2587-2592, `awaitLeaveEnd` 2735-2754 (probably dead, unchecked)
- Leaves: `leave` x3 2955-2984, `driveLeave` head
- Shutdown: `forceShutdown` 3045-3054 (the non-forwarding tail), `runForceShutdown` 3063-3076
- Destroy: `destroyTimerFired` 5221-5224, plus the destroy-timer task
- Loops: `configureLoops` 1746-1779, `configureTickLoop` 3520-3562, `configureSyncLoop` 5088-5124, `runSync`, `noteNextTickDeadline` 3564-3566, `loopPhaseOffset` 3511-3514, and `performInitialization`'s `.startLoops` case 1728-1735 (e2: every runner site passes `autoStartLoops: false`)
- Debug freeze: `debugDrain` 1873-1913, `debugDrainAnswer`, `debugWakeDrainWaiter` 2034-2038, `debugResume` 1922-1935
- Transport attach: `setTransport` 606-621, `noteTransportBound` 4727-4731
- Re-entry and sync: `noteReentry` 4477-4481, `submitSyncStream` 4583-4595, `syncTurnTicket` 4766-4773, `transportHasJoinsAwaitingSync` 2360-2363
- The heads of the (b2) tails, up to each guard

**`.transportAndSink` users, rechecked (read, by a grep at main 8a79e7de).**
- No Source constructs it. Its only Sources reads are the two branches that act on it: `flushOutputs`' `.transportAndSink` case (LandKeeper.swift:847 at main) and `runSync`'s reevaluation transport tail (comment at :5148 at main).
- The three runner sites pass no `reevaluationOutputMode:`, so they get the default `.sinkOnly` (the inits' default, :1152/:1192/:1230 at main), and they pass no transport.
- Its only users are `LandKeeperReevaluationOutputModeTests`' two tests (`transportAndSinkForwardsToBoth` :142 and `transportAndSinkSyncLoopReachesTransport` :187). Both build a `.reevaluation` keeper through the public init with a transport, which decision A removes.

So under decision A, rev 1's (e1) "reachable with a transport" list joins the traps: `flushOutputs`' `.transportAndSink` case, the transport calls in `runTick`/`processPendingActions`, `runSync`'s transport tail, `noteReentry`, and `notePendingFailure` → `M.applyPendingTransportFailure` → `M.failLand` from a reevaluation keeper. The two tests go with it: delete them, or rebuild them on the runner if the behavior is kept. **Public API:** `ReevaluationOutputMode.transportAndSink` (and the type, if `.sinkOnly` becomes the only case) and the public inits' `mode:`/`reevaluationOutputMode:` parameters lose their meaning. Removing or deprecating them is a public API change that the K2-3 PR must state, including the switch break for a `public enum` case.

**(b) total, rev 2: about 1,130 lines**, plus the transport branches above.

### (c) Moves to LandKeeper+ReplayLegacy.swift
**The 11 replay entries:** `replayedInitializeRefusal` 460; `setReplay…`/`replaySequenceExhausted`/`takeRecordedPassMismatch` 3871-3935; `stepTickOnce` 3579-3585; `currentState` 1784-1788; `awaitInitialization` 1468-1480.

**The replay-only members they reach** (Table A's "Live? = no" rows, minus the (b2) branches):
- Initialization: `ensureInitialized` 1485-1506, `noteInitializationWait`/`resumeInitializationWaitWatchers` 1513-1523, `throwIfInitializationFailed` 824-828, `failure(for:)` 2442-2445, `performInitialization` 1663-1742, `replayedResolverOutputs` 1590-1597, `replayInitializeBeforeTickZero`/`noteReplayedInitializeRefusal` 1602-1639, `tearDownAfterFailedInitialization` 1577-1584
- Ticks and pass replay: `runTick` 3957-4328, `processPendingActions` 3675-3715, `replayRecordedPasses` 3749-3865, `malformedRejected` … `restoreSequenceWatermark` 3883-3955, `debugEndWork` 2028-2030, `endTickInFlight` 4882-4887, `waitForTickInFlight` 4891-4894
- Turn plumbing: `runInputTurn` 5078-5085, `prepareFallbackRecordBytes(_:)` 535-537, `flushOutputs`/`runSyncRequests` 832-895, `withTurn`/`withTurnSubmitting`/`flushOutsideTurn`/`applyLateReentry` 4420-4502, `submitTurnRecord` 4649-4655
- Drain, closure target, vars: `shutdownIfIdle`/`drainAfterIdleCheck` 5226-5314; `submitServerInputErased` 3330-3338; computed vars 903-953 and 510

That comes to **about 910 lines**. 1,043 replay-only, minus the trap branches, minus what the shared list below keeps.

**Replay-only but inside `KeeperModel`** (they can move as a `KeeperModel` extension in the same file):
- `initializeAfterReplayHeader` 8809-8824
- `reportJoinsOutsideTurn` 8535-8537

**Shared; these stay in LandKeeper.swift:**
- Both inits, 1172-1205 and 1249-1463
- `refuseTransportWithoutInTurnPhase` 627-640
- `deinit` 1834-1838
- `decodeWithDescriptorType` 566-581, which `clientEventIntake` uses
- `static prepareFallbackRecordBytes(_:_:)` 542-557, used by `KeeperMachine.inputDrainStep`
- `failure` 727, `definition` 491, `shutdownLifecycleKind` 219
- The nested item inits 262-415 and 5471-5498
- `KeeperDrainFlag` 5335-5364
- The whole `KeeperModel` extension 5526-9490, which the core calls through KeeperMachine. That includes `initializeBegin`/`Finish`/`Done`/`Fail`, `applyInputs`, `applyPendingItem`, `inputTurnBody`, the drain segments and `serverInputIntake`.

**Mechanics (read).** The moved members read many `private` stored properties: `model`, `turnSide`, `transport`, `holds`, `syncTask` and others. A move to another file means widening each one to `internal`, or keeping the members in this file under a `// MARK: ReplayLegacy`.

**Rev 2: the list below moved to (b3) by decision A, and is kept here as rev 1's text.** Rev 1's heading was "Members that need a decision before (c) (e1, e2)": a `.reevaluation` keeper built through the public API reaches these, and the in-repo replay owners never do.
- Joins: `joinReportingAdmission` head 2150-2220, `ensureInitializedForJoin` 1564-1570, `admitJoiningInTurn` 2351-2354, `resolverAbandonment` 2587-2592, `awaitLeaveEnd` 2735-2754 (probably dead, unchecked)
- Leaves: `leave` x3 2955-2984, `driveLeave` head
- Shutdown: `forceShutdown` 3045-3054, `runForceShutdown` 3063-3076
- Destroy: `destroyTimerFired` 5221-5224, plus the destroy-timer task
- Loops: `configureLoops` 1746-1779, `configureTickLoop` 3520-3562, `configureSyncLoop` 5088-5124, `runSync` minus the 5148 branch, `noteNextTickDeadline` 3564-3566, `loopPhaseOffset` 3511-3514
- Debug freeze: `debugDrain` 1873-1913, `debugDrainAnswer`, `debugWakeDrainWaiter` 2034-2038, `debugResume` 1922-1935
- Transport attach: `setTransport` 606-621, `noteTransportBound` 4727-4731
- Re-entry and sync: `noteReentry` 4477-4481, `submitSyncStream` 4583-4595, `syncTurnTicket` 4766-4773, `transportHasJoinsAwaitingSync` 2360-2363
- The heads of the (b2) tails, up to each guard

That is **about 560 lines**, counting the members above and the heads of the forward tails.

### (d) ForTesting hooks whose only users are `.actorPath` tests
- **Method (read).** A test counts as actor-path when its `@Test` or `@Suite` has `.actorPath`, or when it sets `LandKeeperTesting.$path` to `.actor`. That gives 40 suite-level files (about 540 `@Test`), 62 test-level traits in 18 files, and `$path` in 5 files.
- **Firm or provisional.** A Transport or NIO use is per-test, so it is firm. Any SwiftStateTreeTests or Allocation suite-level use makes the row **prov(isional)**.
- **Core branch.** "core" means the hook has an `if let liveTurns` branch. "pre" means its core branch is `precondition(liveTurns == nil)`.
- **Non-actor users.** None for every row below.

| Hook @line (#) | Core branch | Actor-path users | Status |
|---|---|---|---|
| actionResultHasWaiter @2845 (3) | - | ActionJob | prov |
| actionSlotIsFilled @2775 (3) | - | JoinReplacedDuringOnJoin, TicklessActionJob | prov |
| appendPendingItem @3627 (3) | - | KeeperCoreDifferential | prov |
| applyPendingItem @3642 (8) | - | ActionHandlerIndex | prov |
| cadenceCounters @1045 (5) | - | InTurnSyncFoldReport, KeeperCoreDifferential, TransportAdapterInTurnSync | prov |
| censusLabels @2566 (13) | - | KeeperCensus | prov |
| debugIsFrozen @2825 (3) | - | ServerInput, TicklessActionJob | prov |
| endLeaveInFlight @2695 (3) | - | JoinReplacedDuringOnJoin | prov |
| failureTableCount @2461 (1) | - | HeldFailureTable | prov |
| hasRequestedSyncWork @4872 (5) | core | KeeperCoreDifferential, KeeperTurnSkeleton, RequestedSyncTurnKeeper | prov |
| inTurnSyncDue @1037 (1) | - | InTurnSyncFoldReport, KeeperTurnSkeleton, LiveRoutingPin, TransportAdapterJoinFlip | prov |
| initializationWaits @1553 (3) | - | InitAndDrainSegment, KeeperCoreDifferential | prov |
| inputTurnResultCount @1128 (3) | - | TicklessReplayPass | prov |
| installResumedHolds @817 (3) | - | InitAndDrainSegment, KeeperCoreDifferential | prov |
| landRandom @665 (1) | - | LandRandomStep | prov |
| lateReentriesApplied @4508 (1) | - | InTurnSyncFoldReport, InitAndDrainSegment, KeeperCoreDifferential, KeeperTurnSkeleton, TickLandFailureBeforeFirstTick | prov |
| latestJoinArrivals @2684 (3) | - | JoinReplacedDuringOnJoin | prov |
| leaveEndWaiterCount @2705 (3) | - | JoinReplacedDuringOnJoin, RejoinHoldsPlace | prov |
| leavesInFlight @2689 (3) | - | JoinReplacedDuringOnJoin, RejoinHoldsPlace | prov |
| lifecycleFlags @1109 (12) | - | InitAndDrainSegment, KeeperCoreDifferential | prov |
| markDraining @4552 (8) | - | ActionJob, KeeperCoreDifferential, LandKeeperDebugFreeze | prov |
| pendingItemScans @3656 (3) | - | TicklessReplayPass | prov |
| pendingItems @1123 (3) | - | RecordedPayloadReplay (Transport) | **firm** |
| putCoreInputWait @2551 (3) | - | HeldFailureTable | prov |
| reentriesAppliedInCall @4510 (1) | - | InTurnSyncFoldReport, KeeperCoreDifferential, KeeperTurnSkeleton | prov |
| rejoinReservationCount @2700 (3) | - | JoinReplacedDuringOnJoin | prov |
| removePendingItem @3661 (3) | - | TicklessReplayPass | prov |
| runEmptyRoomShutdown @3101 (3) | - | InitAndDrainSegment, ReevaluationDrain, ShutdownTurn | prov; **used on `.reevaluation` keepers**, so it follows the destroy decision in (c) |
| runInputTurn @3634 (5) | - | InputTurnHold, KeeperTurnSkeleton | prov |
| runTestBody @4522 (5) | - | KeeperTurnSkeleton, TickLandFailureBeforeFirstTick | prov |
| serverInputsInFlight @3388 (3) | - | ServerInputDecodeAtSubmit, ServerInput | prov |
| setFlushTrace @977 (3) | - | KeeperCoreDifferential | prov |
| setInputTurnResult @2579 (3) | - | HeldFailureTable | prov |
| setLateStepOutputAsserts @3458 (3) | - | StepScope | prov |
| setNextTickDeadline @1039 (3) | - | InTurnSyncFoldReport, KeeperCoreDifferential, TickLandFailureBeforeFirstTick, TransportAdapterInTurnSync, TransportAdapterJoinFlip | prov |
| stepTickOnce @1073 (8) | pre | InTurnSyncFoldReport, KeeperCoreDifferential, TickLandFailureBeforeFirstTick | prov |
| submitTurnRecord @4544 (3) | - | KeeperTurnSkeleton | prov |
| syncBinding @4816 (1) | - | TransportAdapterRequestedSyncTurn (Transport) | **firm** |
| takeFromSequenceWhileLent @3443 (13) | - | KeeperSequenceLease | prov |
| waitForInitializationWaiters @1530 (21) | - | InitAndDrainSegment, InitializeResolversLandFailureHosted, InitializeTwoStage, KeeperCoreDifferential | prov |
| waitForLeaveEndWaiters @2711 (15) + cancelLeaveEndWaiterWatcher @2727 (3) | - | JoinReplacedDuringOnJoin, KeeperCoreDifferential, RejoinHoldsPlace, RoutedJoinSuperseded | prov |
| waitForRequestedSyncTurns @4841, @4848 (21) + cancelRequestedSyncWorkWaiter @4867 (3) | core | KeeperCoreDifferential, RequestedSyncTurnKeeper, TransportAdapterRequestedSyncTurn | prov |
| waitUntilFreezeRegistrations @2800 (13) + expireFreezeWatcher @2814 (3) | - | KeeperCoreDifferential, LandKeeperDebugFreeze, TransportAdapterDebugFreeze | prov |
| waitUntilFreezeWaits @2789 (3) | - | KeeperCoreDifferential, LandKeeperDebugFreeze, ServerInput, TicklessActionJob | prov |
| watchActionSlot @2855 (16) + removeSlotWatcher @2872 (6) | - | HeldFailureTable, HeldFailure, KeeperCoreDifferential, TicklessActionJob | prov |

**(d) total: 45 hooks plus 4 child hooks, about 261 lines.** 2 rows are firm and 43 provisional.
Three rows have a core branch but no core-path user today: hasRequestedSyncWork, waitForRequestedSyncTurns, and stepTickOnce (whose core branch is the `pre` precondition).

**Mixed hooks.** These have both actor-path and non-actor users, so they stay. Their actor-only branches go with the tests:
- With a core branch: `transportForTesting`, `failLandForTesting`, `waitForFailureForTesting`, `waitForInFlightWorkForTesting`, `setInTurnProbeForTesting`, `destroyTimerForTesting`, `hasSyncLoop`/`hasTickLoopForTesting`, `setServerInputMaxInFlightForTesting`, `waitUntilDrainStartedForTesting`, `waitForDrainTaskForTesting`.
- `runSyncLoopIterationForTesting` (pre): its users include LandKeeperReevaluationOutputMode on `.reevaluation` keepers (e1).
- 33 more without a core branch. Examples: `coreTwinForTesting` (its 2480 precondition is actor-path; its only non-A user is KeeperCoreDifferential), `differentialReadForTesting`, `pendingItemSequencesForTesting`, `waitForRecorderSubmissionsForTesting`.

### (e) Risks

**e1. Transport re-check** (rev 1. Under decision A, (b3) supersedes it: a runner keeper has no transport. The `failLand` reading below still holds for the `.actor` test path). The earlier claim "replay has no transport" is wrong for public-API keepers.
- Why (read): `ReevaluationOutputMode.transportAndSink` is public (44) and every init takes `reevaluationOutputMode:` (1179/1219/1257); `refuseTransportWithoutInTurnPhase` exempts reevaluation keepers (633); no Source passes `.transportAndSink`, but LandKeeperReevaluationOutputModeTests does (169, 207). This is the case in Notes/solutions/2026-11-21-a-live-only-predicate-widened-on-a-shared-path-changes-replay.md.
- Reachable with a transport, so out of the trap list: `setTransport` → `noteTransportBound`; `flushOutputs` `.transportAndSink` (861); `transport?.syncBroadcastOnlyFromTransport()` in `runTick`/`processPendingActions`; `runSync` 5164 (`syncNowFromTransport`); `noteReentry` (through `settleTurn`, `submitSyncStream`, `syncTurnNow`, `setTransport`); `notePendingFailure` → `M.applyPendingTransportFailure` → `M.failLand`, and `KeeperTurnFrame`'s late re-entry → `failLand`.
- **`failLand` result.** On a reevaluation keeper `failLand` *is* reachable, but it returns at 7362 ("replay doesn't end the land") before the teardown. So `runFailureTeardown` and the 7412 staging stay traps, on that guard and on the empty core `keeperReference`.
- The `syncsInTurn` paths stay traps, because `syncsInTurn` is `mode == .live && …` (911). Those are `runSyncOnlyTurn`, `admitJoiningInTurn`'s admission, and the requested-sync family.

**e2. Loops on reevaluation keepers** (rev 1. Under decision A these are (b3) traps).
- The public init defaults `autoStartLoops: true` (1182/1222/1260). For a reevaluation keeper that means `initializeFinish` (8990) → `.startLoops` → `configureLoops`, the tick loop (`runTick`) and the sync loop (`runSync`'s reevaluation branch).
- Only the in-repo owners pass `false`. So `.startLoops` (1728-1735) and the `configure*Loop` family are "needs decision", not traps.

**e3. Other public entries that reach actor code on reevaluation keepers** (rev 1. Under decision A these are (b3) traps, and the tests below build their `.reevaluation` keepers through the public init, so they must move to the runner's internal path or be deleted. Read):
- join (viewer joins), `leave`, `forceShutdown` (non-live branch 3067-3075), destroy timer / empty-room shutdown, `debugDrain`/`debugResume` (no mode guard), `awaitActionResult` (throws at 2646).
- They are listed in (c) under "needs decision". Ten actor-path suites build `.reevaluation` keepers and keep exercising this code after K2-3: TransportRefusal, ServerInput, TicklessReplayPass, ShutdownTurn, InitAndDrainSegment, ReevaluationDrain, LandRandomStep, LandKeeperReevaluationOutputMode, ServerInputDecodeAtSubmit, ReevaluationLiveInput (ActionJob too). So **don't delete them wholesale with the `.actorPath` trait**. Split their reevaluation tests out first.

**e4. Stored closures and `Task {}` bodies that LSP can't see (read):**
- `ServerInputSubmitter` (1313) → `submitServerInputErased` → `serverInputIntake` refuses `.notLive` (5584).
- Every `outputs.stage { keeperReference… }` site: 5988, 6005, 6493, 6762 (destroy, reachable on reevaluation), 7412, 7729, 7751, 7790, 9060 (init failure, Table A), 9488.
- `Task` bodies: `scheduleInputDrain`, `startServerInputKick`, the sync follow-ups, the destroy timer, `debugDrain`'s timer, `forceShutdownFlight`.
- **Unverified: the callers of `M.requestSyncTurnAfterThisTurn`/`retrySyncOnlyTurnAfterWriterDrain`/`scheduleJoinSyncTurn`.** I believe they are in-turn sync phases (live). Check them with LSP `incomingCalls` before the trap round.
- `awaitLeaveEnd` needs a leave in flight. Reevaluation skips OnLeave (6830), so it is probably dead. Not checked.

**e5. Which trap candidates the remaining `.actorPath` tests reach.**
- Essentially all of them. Every live keeper on `.actor` runs `runTick` → `runTickTurn` (ticked) or `submit`/`handleClientEvent` → `awaitInputTurn` → `runInputDrain` (tickless).
- The trap round therefore needs the `.actorPath` live tests disabled or removed first. As they stand, that means the 40 suite-level files (about 540 tests), the 62 test-level traits and the 5 `$path` files.
- By family (heuristic, from suite names): sync-turn requesters → InTurnSyncFoldReport, RequestedSyncTurnKeeper, TransportAdapterInTurnSync/RequestedSyncTurn/JoinFlip/SyncPhase, LiveRoutingPin, KeeperTurnSkeleton. Action jobs and slot watchers → ActionJob, TicklessActionJob, TransportAdapterActionJob, HeldFailure(Table), JoinReplacedDuringOnJoin. Server-input kick → ServerInput, ServerInputDecodeAtSubmit, KeeperProbeSignals. Debug freeze → LandKeeperDebugFreeze, TransportAdapterDebugFreeze. forceShutdown live part → ShutdownTurn, DrainTurn, GracefulShutdown (NIO). `runFailureTeardown` → ClosedGatePendingFailure, InitializeResolversLandFailureHosted, TickLandFailureBeforeFirstTick, KeeperCoreDifferential. Join/leave resolvers → JoinReplacedDuringOnJoin, RejoinHoldsPlace, RoutedJoinSuperseded, KeeperPlayerServices. Init `.runResolvers`/`.submitRecord` → InitializeTwoStage, InitAndDrainSegment, LandDSL (25 test-level).

**e6. Line drift.** All lines are a2770b69's. LSP positions are stale (about 50 behind). Re-run the counts after any rebase.


---

### Appendix: replay reach (read at a987ada7, Sources = a2770b69)

Correction: the "replay has no transport" prunes below are superseded by section (e) above (`.transportAndSink` is public).


Scope: what a `mode: .reevaluation` keeper (`liveTurns == nil`) executes in `Sources/SwiftStateTree/Runtime/LandKeeper.swift` (9541 lines).
Line numbers are the current file's. Counts run from the declaration to the closing brace. They leave out the doc comments above a member, stored properties and type declarations.
"LSP" means the edge came from `outgoingCalls`/`incomingCalls`. "read" means I established it by reading the source (closures, `Task {}`, stored closures, staged outputs).

### Entries (checked)
- `ReevaluationRunnerImpl.swift`: `findReferences` on `keeper` (LSP) returned 16 references: init x2, `setReplayRecordsPassOrdinals`, `setReplayRecordsRejected`, `setReplayFailureEnd`, `setReplayPassObserver`, `awaitInitialization`, `replaySequenceExhausted` x2, `currentState` x2, `replayedInitializeRefusal` x2, `stepTickOnce`, `takeRecordedPassMismatch`. That matches the list; there are no others.
- `ReevaluationEngine.swift:302-448`: LSP `findReferences` on the local `keeper` returned nothing twice. By reading, the same 11 members, with nothing extra.
- `GenericReplayLand` and `ReevaluationFeature.swift` reach no `LandKeeper` member directly. The replay land's keeper is built by `LandManager.swift:615` with the default `mode: .live`, and `resolveGenericReplayKeeperMode` answers `.live` or `.invalidReplaySession`. So it is a **live keeper on the core**, not replay (read).
- The three `.reevaluation` construction sites (`ReevaluationEngine.swift:305`, `ReevaluationRunnerImpl.swift:242/320`) all pass `autoStartLoops: false` and no transport.

### Table A: members a replay keeper executes
"Live?" asks whether the live path uses the member today: core code (KeeperMachine, LiveLandTurns, KeeperOwner) or a non-forwarding public entry.
"#954?" asks whether the member belongs to the flows the chain API replaces.

| Member(s) | Lines | # | How | Live? (caller) | #954? |
|---|---|---|---|---|---|
| `init(definition:…)` (public, delegating) | 1172-1205 | 34 | read (call sites) | yes: `LandManager:615` (read) | no |
| `init(definition:resolverServices:…)` | 1249-1463 | 215 | read | yes: every keeper; core built at 1388-1433 | partly: eager init start 1459-1462 |
| `refuseTransportWithoutInTurnPhase` (returns at 633) | 627-640 | 14 | read | yes: called from init (read) | no |
| `deinit` | 1834-1838 | 5 | read | yes (read) | no |
| `awaitInitialization`, `ensureInitialized`, `throwIfInitializationFailed`, `noteInitializationWait`, `resumeInitializationWaitWatchers` | 1468-1523, 824-828 | 42 | LSP | no: live forwards at 1470 (read) | yes: init wait, hold `.initializationStarterResumed` |
| `failure(for:path:sequence:)` (failed init only) | 2442-2445 | 4 | LSP | no (read) | yes: init failure |
| `performInitialization` (cases `.checkReplayHeader`, `.runReplayBeforeTickZero`, `.done`) | 1663-1742 | 80 | LSP | no: core uses `KeeperMachine.initializeDrive` (LSP) | yes: init driver |
| `replayInitializeBeforeTickZero`, `noteReplayedInitializeRefusal` | 1602-1639 | 35 | LSP | no (LSP) | yes: replay's OnInitialize (legacy, #612) |
| `replayedResolverOutputs` | 1590-1597 | 8 | LSP | no (LSP) | no: shared with tick loading |
| `currentState` | 1784-1788 | 5 | entry | no: forwards (read) | no |
| `replayedInitializeRefusal`, `setReplayRecordsPassOrdinals/Rejected`, `setReplayFailureEnd`, `replaySequenceExhausted`, `setReplayPassObserver`, `takeRecordedPassMismatch` | 460, 3871-3935 | 20 | entry | no (read) | no |
| `stepTickOnce` | 3579-3585 | 7 | LSP | no: forwards (read) | no |
| `runTick` | 3957-4328 | 372 | LSP | no: only stepTickOnce, tick loop, test hook (LSP) | no |
| `debugEndWork` (actor), `endTickInFlight` | 2028-2030, 4882-4887 | 9 | LSP | no (LSP) | no: freeze/tick accounting |
| `malformedRejected`, `rejectedDivergence`, `takeReplayRejected`, `restoreSequenceWatermark` | 3883-3955 | 41 | LSP | no (LSP) | no |
| `decodeWithDescriptorType` | 566-581 | 16 | LSP | yes: `clientEventIntake` (LSP) | no |
| `processPendingActions` (hold `.turnRecord`) | 3675-3715 | 41 | LSP | no (LSP) | no |
| `replayRecordedPasses` (hold `.inputDrain`) | 3749-3865 | 117 | LSP | no (LSP) | no |
| `runInputTurn`, `prepareFallbackRecordBytes(_:)` | 5078-5085, 535-537 | 11 | LSP | no (LSP) | no |
| `static prepareFallbackRecordBytes(_:_:)` | 542-557 | 16 | LSP | yes: `KeeperMachine.inputDrainStep` (LSP) | no |
| `flushOutputs`, `runSyncRequests` | 832-895 | 61 | LSP | no (LSP) | no |
| `withTurn`, `withTurnSubmitting`, `flushOutsideTurn`, `applyLateReentry`, `submitTurnRecord` | 4420-4502, 4649-4655 | 50 | LSP | no (LSP) | no |
| computed vars `isTickless`, `sentinel`, `routesThroughTurn`, `syncsInTurn`, `reevaluationRecorder` | 903-953, 510 | 7 | LSP | no (read) | no |
| `failure`, `definition`, `shutdownLifecycleKind` | 727, 491, 219 | 3 | LSP | yes: nonisolated/static, shared (read) | no |
| `tearDownAfterFailedInitialization`, `shutdownIfIdle`, `drainAfterIdleCheck`, `waitForTickInFlight`, `resumeDrainStartedWaitersForTesting`, `setTransport(nil)` (failed init only) | 1577-1584, 5226-5314, 4891-4894, 794-799, 606-621 | 105 | read (staged `Task` in `initializeFail`) | no: core has its own drain (LSP) | yes: destroy drain, holds `.failedInitializationTeardown`, `.drainStart` |
| `submitServerInputErased` (a replayed handler's `ctx.serverInputs.submit`) | 3330-3338 | 9 | read (stored closure, init 1311) | no: core's submitter at 1407 (read) | no |
| Nested: `PendingLifecycleItem.init(held…)`, `PendingActionItem.init(decoded…)`, `PendingClientEventItem.init`, `AppliedInputs.init`, `PendingItem.sequence/isShutdown/resolvedAtTick` | 262-415, 3602, 5471-5498 | 90 | LSP / read | yes: intake bodies (read) | no |
| `KeeperDrainFlag.isSet/cause/failure/set` | 5335-5364 | 16 | read | yes: shared box | `set`: yes (drain) |
| `KeeperModel.initializeBegin` (registration check, then the reevaluation branch at 8762) | 8716-8805 | 90 | LSP | yes: `KeeperMachine.handle` (LSP) | yes |
| `KeeperModel.initializeAfterReplayHeader` | 8809-8824 | 16 | LSP | **no**: only performInitialization (LSP) | yes |
| `KeeperModel.initializeFinish`, `initializeDone` | 8985-9020 | 30 | LSP | yes: `KeeperMachine.initializeDrive/handle` (LSP) | yes |
| `KeeperModel.initializeFail` (failure), `recordFailure` | 9047-9067, 6352-6356 | 26 | LSP | yes (LSP) | fail: yes; recordFailure: no |
| `KeeperModel.checkActionTables` (returns at 5955, test-only audit) | 5954-5963 | 10 | read | yes (read) | no |
| `KeeperModel.makeContext`, `withHandlerStep`, `endLease` | 5785-5841, 7883-7939 | 107 | LSP | yes: `tickTurnBody`, `runSyncHandler` (LSP) | no |
| `KeeperModel.executingTickIdForPendingItems`, `beginPass`, `takePassOrdinal`, `readyPendingItemsInOrder`, `removePendingItems`, `compactPendingItems` | 6256-6462 | 54 | LSP | yes: `inputTurnBody`, `nextInputTurnBatch` (LSP) | no |
| `KeeperModel.applyInputs` | 8278-8351 | 74 | LSP | yes: `tickTurnBody`, `inputTurnBody` (LSP) | no (calls the join report and the shutdown seam) |
| `KeeperModel.applyPendingItem`, `skipsAfterDestroy` | 8045-8266, 6431-6438 | 230 | LSP | yes (LSP) | no |
| `KeeperModel.applyLifecycleItem` | 7944-8040 | 97 | LSP | yes (LSP) | partly: applies queued OnJoin/OnLeave; no admission or resolvers |
| `KeeperModel.completeShutdownTurn` (replay runs 7570-7573) | 7569-7582 | 14 | LSP | yes: `applyInputs` (LSP) | yes: stop seam |
| `KeeperModel.reportJoinsOutsideTurn` | 8535-8537 | 3 | LSP | **no**: only processPendingActions/replayRecordedPasses (LSP) | yes: join report |
| `KeeperModel.reportJoinsInTurn`, `callOut` | 8542-8551, 7507-7527 | 31 | read (closure from inputTurnBody) | yes (read) | report: yes; callOut: no |
| `KeeperModel.inputTurnBody` | 9152-9222 | 71 | LSP | yes: `KeeperMachine.inputDrainStep` (LSP) | no |
| `KeeperModel.finishApply`, `applyPendingTransportFailure`, `setInputTurnResult`, `held`, `makeTurnRecord`, `takeEmittedEvents`, `stageRecorderSubmission` (returns at 7427) | 6313-8520 (scattered) | 79 | LSP / read | yes (LSP) | no |
| `KeeperModel.serverInputIntake` (refuses at 5584) | 5577-5648 | 72 | read (stored closure) | yes: `KeeperMachine.serverInputBody` (LSP) | no |
| `KeeperModel.debugEndWork` | 5568-5574 | 7 | LSP | yes (LSP) | no |
| `KeeperModel.drainBegin`, `drainAfterTicks`, `assertDrainIsClosed`, `drainFinished`, `dropPendingInputs`, `releaseHeldInputsForDrain`, `dropServerInputsHeldWhileFrozen`, `endAllLeavesInFlight`, `cancelAllActionJobs` (failed init only) | 6415-8710 (scattered) | 94 | LSP / read | yes: `KeeperMachine.handle`, `startDrainIfIdle`, `stopBegin` (LSP) | yes: drain |

### Prunes (each guard read)
- Every public entry's `if let liveTurns`: `liveTurns` is nil unless `mode == .live` (1388, 1434-1435).
- init: core build at 1388; recorder at 1328; eager core start at 1452.
- `refuseTransportWithoutInTurnPhase` returns at 633.
- `initializeBegin` returns at 8762, before the live OnInitialize and its resolvers. Not reached: `initializeResolved`, `initializeApply`, `initializeTurnBody`, `makeInitializeRecord`, `initializeRecorded`, `initializeEndedByDrain`, `resolverAbandonment`.
- `initializeFinish` 8990 (`autoStartLoops` is false at all 3 replay sites), so `configureLoops`, `configureTickLoop` and `configureSyncLoop` are not reached.
- `performInitialization`'s `.runResolvers`, `.submitRecord`, `.finish` and `.startLoops` (1687-1736) are never requested.
- `runTick`: 3974 (tickless live: `runInputDrain`), 4015 (`routesThroughTurn` is `mode == .live`: `runTickTurn`, `finishTickTurn`), 4298 (state hash is off for replay, init 1352), 4315 (no recorder).
- `processPendingActions` 3692. `flushOutputs` `.live` case at 842. `runSyncRequests` 892 (`syncsInTurn` at 911).
- `inputTurnBody` 9186 (`runTurnOutputs`). `completeShutdownTurn` 7571. `applyPendingItem` 8260.
- `drainAfterTicks` 8588: no destroy handlers in replay (`nextDestroyStep` and the rest).
- `applyInputs` 8299/8342 (`.landFailure` items come only from `submitLandFailure`) and `applyPendingTransportFailure` 7305 (no transport): `failLand` is not reached.
- `recordBytes`/`fallbackRecordBytes`: replay items always carry `recorded` bytes, so the `??` fallback never runs.

### Other-file callees that matter
`KeeperModel+Drivers.swift`: `tickAdmit`, `tickStart`, `tickEnd`, `resumeInputTurnWaiters`. `KeeperTurnFrame.swift`: `run`, `applyLateReentry`, `noteLateReentry`. `KeeperTurnSide.swift`: `flush`, `openStepScope`, `noteJoinInputsConsumed` (returns before the port when not live), `noteReplayedInitializeRefusal`, `currentPlayerServices`, `cancelDestroy`, `isDraining`. `KeeperModel.swift`: `KeeperSequenceCounter.take`, `behavior.recordsInputs/countsPasses/routesThroughTurn`. `HoldPoints.at`. `SyncRegistration.cachedProblems`. `ReevaluationSource.*`, `ReevaluationSink.onEmittedServerEvents`, `RecordPayloadDecoders.check`.

### Totals
- **Table A: 2,538 member lines** in 112 members.
  - Actor-side and nested types: 1,433. KeeperModel extension: 1,105.
  - **Replay-only** (Live = no): 1,043 lines, all actor-side except `initializeAfterReplayHeader` and `reportJoinsOutsideTurn` (19 lines).
  - About 132 of those 1,043 are live-only branches inside replay-reached members: runTick 41, flushOutputs 19, processPendingActions 19, performInitialization cases 50, runSyncRequests 3. So about **910 lines remain for replay alone** once the live-only drivers go. The other 1,495 lines of Table A are shared with the core.
- **K2-3 deletion candidates, about 1,050 member lines** (with their `///` comments, about 1,400 file lines; 1,052 `///` lines sit in 160-5318).
  - Method: `documentSymbol`/brace-parse sweep of the 286 `LandKeeper` members (3,100 lines), minus Table A, then sorted into three groups:
    - 611 lines: non-forwarding actor members not reached by replay, such as `joinReportingAdmission`, `driveLeave`, `runForceShutdown`, `submit`, `runInputDrain`, `runSync`, `configure*Loop`, the sync-turn requesters and `awaitActionResult`.
    - 305 lines: the tails after `if let liveTurns` in forwarding entries that replay doesn't call.
    - About 132 lines: the live-only branches above.
  - Kept out: 174 lines that live still needs (static helpers the core calls, nonisolated shared-box reads, public delegating overloads), and 524 lines of `…ForTesting` hooks not reached by replay. Many of those hooks are actor-path only, so 524 is an upper bound to add.
- The KeeperModel extension in this file (3,424 lines, 128 members) is shared turn bodies, not actor-side: the core calls it through KeeperMachine. Its 2,319 lines that replay doesn't reach are core-only.

### Caveats
- **Stale LSP index.** The call-site lines `outgoingCalls`/`incomingCalls` return are about 150-230 lines behind the current file, and `documentSymbol` positions are about 45-55 lines behind. I queried at the LSP's own coordinates and re-read every Table A edge in the current source. A call added after the index was built would be missing from the LSP results, but I would have seen it in the reads of the members' bodies.
- **Stored closures.**
  - `ServerInputSubmitter` reaches `submitServerInputErased` → `serverInputIntake`, which refuses `.notLive`.
  - `initializeFail`'s staged `Task` runs the teardown and drain, but only when the registration check, the record header or the decoder check fails.
  - `withTurn`'s `flush`/`lateReentry` closures. The `reportJoins` closures.
  - `ReevaluationRunnerImpl`'s pass observer (`replayPassObserver`) calls back out of the keeper.
- **`Task {}` bodies.** The init's eager `ensureInitialized` races the replay's `awaitInitialization`; that race is why `noteInitializationWait` is reached. `ensureInitialized`'s initialization task.
- **Not traced.** Handler code (user closures) and `LandContext`'s emit/requestSync closures (they write the lease/collector only). `KeeperTurnFrame.run`'s late re-entry: a re-entry needs a transport, and replay has none, so `failLand` is treated as unreachable.
- **`.actor` test path.** `LandKeeperTesting.path == .actor` runs a live keeper on the actor-side code. "Live?" ignores that test-only path. K2-3 removing it removes the only non-replay user of the 1,043 replay-only lines.
