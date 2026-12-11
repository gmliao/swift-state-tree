#!/usr/bin/env bash
# Census of the keeper harness counters' readers (#1154): files and hits per symbol under
# Sources/ and Tests/. Run from the repository root.
set -euo pipefail
for s in harnessJoinsArrived harnessJoinsFinished harnessHeldRuns noteHeldRuns "settle(joinsBegun" joinNotTaken "standing().joins" JoinTickStepper joinSteppingTicksOnTickLand; do
  printf "%-28s files=%s hits=%s\n" "$s" "$(git grep -lF "$s" -- Sources Tests | wc -l | tr -d ' ')" "$(git grep -F "$s" -- Sources Tests | wc -l | tr -d ' ')"
done
