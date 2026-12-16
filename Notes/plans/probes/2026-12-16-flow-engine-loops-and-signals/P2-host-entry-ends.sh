#!/usr/bin/env bash
# P2 (#1637, plan rev 0 §1): two existing rows run as they are, three times, at the commit
# checked out (no source change).
# - FlowEngineRuleTests.flowEndRefusesTheWorkersAct: flowEnd(where:), the host's only entry that
#   picks live instances, ends the picked instance and retires its request in flight: its kept
#   worker's act is refused. Nothing marks an instance and lets its request run on (M2's
#   `submitting` cell needs that).
# - AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch (P20 of the #1312 plan): a request
#   filed and ended in one step still launches its worker, cancelled (M2's marked `.pending`
#   cell, the step's `abandons`).
set -uo pipefail
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
for i in 1 2 3; do
  echo "== run $i"
  timeout 300 swift test --skip-build --filter 'FlowEngineRuleTests/flowEndRefusesTheWorkersAct|abandonedBeforeTheLaunch' > "$LOG.run" 2>&1
  sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^(✔|✘) (Test|Suite)|Test run with' | cut -c1-220
done
