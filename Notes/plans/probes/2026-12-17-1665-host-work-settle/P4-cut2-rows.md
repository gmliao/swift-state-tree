# P4-cut2-rows

Review's P0 on the cut-3 restate: does main have a test for each of the plan's cut-2 rows A1–A7 and cut-3 rows B1–B3? Cut 2 landed inside #1725 under other names (`JoinAnswerOwnershipTests` in `JoinStartCommitTests.swift`). This lists the plan names found and the observations the landed rows make. The row-by-row reading is in the plan's § Cut 2 status.

```python
import subprocess

def grep(*args):
    r = subprocess.run(["git", "grep", "-n", *args, "--", "Tests"], capture_output=True, text=True)
    return [l for l in r.stdout.splitlines() if l]

names = ["anAnswerInTransitIsBusy", "cancelledTickJoinFollowsKeeperOwnership", "launchStaysBusyUntilKeeperIntake",
         "refusalBeforeIntakeTransfersTheAnswer", "rejectionAndThrowPreserveTheAnswer",
         "reusedSessionHasIndependentAnswerCredits", "finalReadRejectsAnInterveningTransfer",
         "owedIdleWaitIgnoresAAndIncludesParkedB", "anOpenedParkedHoldIsBusy", "owedCallsKeepDecisionOrder"]
for name in names:
    hits = grep("-e", f"func {name}\\b")
    print(f"{name}: {hits if hits else 'absent'}")
for needle in ["enum StartOutcome", "func transit(", "func twoDirectStarts(", "keeperJoinOutcomeBeforeReturn",
               "HoldRegistry.at(.join)", "hostWork[.joinAnswer].busy == 0", "passes > 1",
               "join answer's work"]:
    for hit in grep("-F", "-e", needle):
        print(f"{needle!r}: {hit}")
```
