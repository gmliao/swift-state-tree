# P3-test-census

Revision 0.3, §5.7: which existing tests touch the mechanisms that cut 1 (wide scope) removes. Read at #1740's head `8e3d2d459`; the checker reran at #1740's merge commit `3f0c0e4c7` with the same results (revision 0.4) (`git grep` and `git show` on that commit). This is a source census, not a run: a read-only search pass, with five of its anchors checked by hand (`TransportAdapterRegisterSessionTests.swift:1585`, `JoinAttemptLifecycleTests.swift:73`, `KeeperJoinFlowTests.swift:1217`, `TakeoverRetiresOldSessionTests.swift:772`, `HeldLeaveResolverLaneTests.swift:81`; all five hold the named test). Rerun at 1b's base: line numbers move. The hand-checked anchors and a file count per mechanism are re-checked by `P3-test-census.py` (output `P3-test-census.out`).

**Classes:**
- **R** pins the mechanism itself. It is rewritten when the mechanism goes.
- **K** asserts an end behaviour through harness or public APIs, and touches the mechanism only through a hold point, an argument or a helper. It is the safety net: it stays green, unchanged apart from a moved helper.

**Mechanisms:**
- M1 `JoinAttemptEnd`;
- M2 the keeper's join caller cancel;
- M3 the `.membership` land lane;
- M4 the port calls inside keeper steps;
- M5 the join reaching the keeper by an awaited Task;
- M6 the disconnect's keeper leave as an awaited call.

**Abbreviations:**
- `TT` = `Tests/SwiftStateTreeTransportTests/`;
- `ST` = `Tests/SwiftStateTreeTests/`;
- `RS` = `TT/TransportAdapterRegisterSessionTests.swift`.

**Left out (false positives):**
- the action job's caller cancellation;
- SwiftStateTurns' `CallerCancellation`;
- `KeeperCensusTests`' "D13", a different plan's;
- the host keeper-only `keeperLeave` fixture helpers;
- `attemptEnd` names on the keeper side (`attemptEndStepReports`, `attemptEndedBeforeItsInputTurn`);
- about 330 direct facade `keeper.join(` calls in keeper unit tests: not the adapter's path.

## Totals

| Mechanism | Tests | R | K |
|---|---|---|---|
| M1 `JoinAttemptEnd` | 45 | 20 | 25 |
| M2 caller cancel | 16 | 13 | 3 |
| M3 `.membership` | 41 | 27 | 14 |
| M4 port calls (stay in cut 1, §5.5) | 4 (+35 conformance files) | 4 | 0 |
| M5 join by Task | ~85 | 10 | ~75 |
| M6 awaited leave | 29 | 2 | 27 |

Tests appear under more than one mechanism. About 150 distinct test functions, mostly in RS, `JoinEndChainTests`, `TakeoverRetiresOldSessionTests` and `RoutedJoinSupersededTests`.

## M1, `JoinAttemptEnd`

R:
- `TT/JoinAttemptLifecycleTests` :42, :62, :73, :99, :107 (the stage machine itself);
- `TT/JoinAnswerSlotTests:49` `startsBoundedByQueueLimit`;
- `TT/TakeoverRetiresOldSessionTests` :725 `finalFrameClose`, :772 `endedBetweenInsertAndAdmissionIsNotAdmitted`, :1596 `budgetAfterTheKeeperReturned`;
- `TT/LandRouterJoinTimeoutTests:649` `expiryAfterAdmissionBeforeOutcome`;
- RS :846, :866, :888, :906, :927 (`JoinStartEndTests`, the budget's expiry);
- `TT/JoinEndChainTests` :962 (Cell 7), :1080 `expiryAtHandoff`, :1148 `answerWorkBusyWithoutStartIsNotAtRest`;
- `TT/ModelMoveRowsTests:123` `endVisibleToTheNextStep`;
- `TT/JoinStartCommitTests:30` `startBound`.

K:
- RS :949–:1153 (`JoinStartEndTests`' deadline rows), :213, :1370;
- `TT/JoinEndChainTests` :845, :867, :886, :910, :934, :1016, :1268;
- `TT/RoutedJoinSupersededTests` :1570, :2071, :2121;
- `TT/FlipTimeoutCoreClockTests:102`.

Helpers:
- `JoinAttemptLifecycleTests:13`, :137, :142;
- `JoinEndChainTests` :815 `admit(attemptEnd:)`, :830 `joinEndedAtItsAdmission`;
- RS:803.

## M2, the caller cancel

R:
- `ST/KeeperCoreDifferentialTests` :1664, :1693, :1735, :1755, :1777 (they read `steppedCount("joinCallerCancelled")`);
- `ST/KeeperJoinFlowTests` :1157 `cancelledParkedTakeoverIsAnsweredByItsVoid`, and v1 to v5 at :1217, :1233, :1253, :1273, :1294;
- `TT/JoinStartCommitTests:77` `transit`;
- RS:888.

K:
- `ST/KeeperJoinFlowTests:411` `cancelledJoinLeavesNoRow`;
- `SwiftStateTreeTestingTests/JoinTakeoverStep6Tests:646`;
- `KeeperTestHarnessTests:425`;
- `TT/HeldLeaveResolverLaneTests:52`.

The facade keeps the flag for hosts (§5.4), so the keeper-only rows among these stay; their adapter-path twins are j3 and j7.

## M3, `.membership`

R:
- `TT/HeldLeaveResolverLaneTests:81`;
- RS :357, :416, :451 (`B3LanePlacesTests`);
- RS :1214, :1235, :1269, :1293, :1311, :1330, :1417, :1441 (`DisconnectPermanentEndTests`);
- RS :1476, :1532, :1552, :1668, :1717, :1760 (`DisconnectFlowRowsTests`);
- `TT/JoinEndChainTests:499`;
- `TT/FlipTimeoutCommitTests` :149, :361;
- `TT/KeeperOnlyLeaveRetireTests:602`;
- `TT/DifferentialHarnessHooksTests:229`;
- `TT/TakeoverRetiresOldSessionTests:669`;
- `TT/LandRouterJoinTimeoutTests`, the helper `holdSessionOwner` (:516) and its callers.

K (only `allFree`, or session-lane checks):
- `JoinEndChainTests` :221, :253, :380;
- `JoinStartCommitTests:260`;
- `JoinStartSessionLaneTests` :87, :117, :148;
- `JoinPendingInboundTests:489`;
- `LandRouterJoinTimeoutTests` :534, :596;
- RS :275, :306, :611, :646.

Helpers:
- `TT/TransportTestHelpers.swift:96–139` (`LanePlaces`, `waitForLanes`);
- RS :153, :1199;
- `SwiftStateTreeNIOTests/Differential/DiffScenarios.swift:436`.

## M4, the port calls (they stay in cut 1)

R:
- `ST/InTurnSyncFoldReportTests:412`;
- `ST/KeeperCoreDifferentialTests:2857`;
- `ST/KeeperTurnSkeletonTests:744`;
- `TT/RoutedJoinSupersededTests:2395`.

Also 35 `LandKeeperTransport` conformances in test files.

## M5, the join by an awaited Task

R:
- `JoinStartCommitTests:77`;
- `TT/FixtureSettleTests` :70, :187, :216;
- `JoinEndChainTests` :1080, :1148, :1268;
- `TT/JoinEndFailureTests:76`;
- `SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests:354` (its allowlist names `keeper.makeJoin`, `end?.advance`, `attemptEnd.endFlip`);
- `KeeperTestHarnessTests:794`.

K: about 75 outcome rows that reach the join only through its hold points (`.joinAnswerStep`, `.keeperJoinOutcome`, `.keeperJoinOutcomeBeforeReturn`, the keeper's `.join`), in:
- `TakeoverRetiresOldSessionTests` (15);
- `RoutedJoinSupersededTests` (7);
- `TransportAdapterJoinFlipTests` (6);
- `JoinEndChainTests` (9);
- `LandFailureCloseContractTests` (4);
- `JoinStartSessionLaneTests` (4);
- `BindFenceTests`, `JoinBudgetFormsTests`, `JoinAsAnotherPlayerRefusalTests` (2 each);
- `LandRouterJoinAttemptTests` (3);
- one each in `AdapterLateRegistrationTests`, `AdapterRecoveryTests`, `DifferentialHarnessHooksTests`, `JoinFlipBeforeCommitTests:125`, `JoinStartCommitTests:144`, `LandManagerSingleFlightTests`, `LandRouterJoinTimeoutTests:378`, `SupersedeCloseOrderTests`, `JoinDecisionDeadlineTests`, RS:240;
- `SwiftStateTreeNIOTests` `GracefulShutdownTests:1844` and `DiffLeaveTurnTests:65`;
- the `joinReportingAdmission` facade callers.

The hold points that live on the Task's path (`.keeperJoinOutcome*`) get new places on the posted path, and these rows move with them.

Helpers:
- `SwiftStateTreeTestSupport/FixtureSettle.swift:36–167`;
- `BindFenceTests:92`;
- `JoinEndChainTests` :119, :128;
- `JoinEndFailureTests:58`;
- `TransportAdapterJoinFlipTests` (5);
- `TransportAdapterJoinHeldEventsTests` :187, :198;
- `DiffRunner.swift:283`;
- `DiffScenarios.swift` (4).

## M6, the awaited leave

R:
- RS:1585 `settleSeesTheDisconnect` (D13);
- `LinkWorkerAwaitLintTests:354`.

K:
- RS `AdapterLeaveChainTests` :498, :519, :544, :573;
- RS :275, :357, :646, :1214, :1476, :1552, :1684, :1717, :1760;
- `TT/LandRouterShutdownTests` :243, :274;
- `TT/TransportAdapterActionJobTests:297`;
- `TT/TransportAdapterDisconnectOwnershipTests:104`;
- `FlipTimeoutCommitTests:361`;
- `KeeperOnlyLeaveRetireTests:602`;
- `RoutedJoinSupersededTests` :1952, :1981, :2247, :2287, :2324;
- `SwiftStateTreeNIOTests/Differential` `DiffSelfCheckTests:295`, `DiffLeaveTurnTests:65`.

Helpers:
- `DiffRunner.swift` :142, :310;
- RS:1199;
- `SwiftStateTurnsTests/Support/MembershipModel.swift` :51, :146, and `MembershipActor.swift:219`.
