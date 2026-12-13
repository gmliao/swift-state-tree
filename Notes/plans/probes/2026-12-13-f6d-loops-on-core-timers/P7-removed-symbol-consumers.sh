#!/usr/bin/env bash
# P7 (Review S3 on #1440): for each symbol F6d removes or moves, the files and lines under
# Sources/ and Tests/ that name it (whole word), then each file. Re-run at F6d's base after #1438.
set -euo pipefail
for s in TickLoopClock tickLoopWake startFlowLoops KeeperFlowLoopStart startLoopTasks cancelLoops loopTick loopSync \
         noteNextTickDeadline loopGeneration nextTickDeadline pendingFold loopTasksForTesting restartLoopsForTesting \
         runLoopSyncForTesting hasTickLoopForTesting hasSyncLoopForTesting startLoopsGate loopEpoch tickLoopConfiguredAt; do
  echo "== $s: $(git grep -l -w "$s" -- Sources Tests | wc -l | tr -d ' ') files, $(git grep -w "$s" -- Sources Tests | wc -l | tr -d ' ') lines"
  git grep -c -w "$s" -- Sources Tests | sed 's/^/   /'
done
