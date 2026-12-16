#!/usr/bin/env bash
# P23 (#1312 M2, plan rev 6 §5.3, prep): the pending half of §5.3 as a prototype, applied to the
# commit checked out (main ca33e7d64): a pending action's await is a request on the adapter's
# core keyed per await (`Key.actionAwait`), `.actionsEnd(SessionID)` ends those keys at the
# session's end, `.actionResponse` sits in the await's worker, and the finished count is a core
# barrier (the plan rejects that barrier: DifferentialHarnessHooksTests:302 goes red). Applies
# P23-m2-prototype.patch, builds, runs the touched suites once, and reverts the patch.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
git apply "$HERE/P23-m2-prototype.patch" || { echo "patch failed"; exit 1; }
if swift build --build-tests > "$LOG" 2>&1; then
  timeout 900 swift test --skip-build --filter 'TransportAdapterActionJob|ActionJobReplayOrder|ClosedGatePendingFailure|DifferentialHarnessHooks|JoinPendingInbound|ModelHoldsLint|TurnRulesLint' > "$LOG.run" 2>&1
  sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^(✔|✘) (Test|Suite)|Test run with' | cut -c1-240
else
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
fi
git apply -R "$HERE/P23-m2-prototype.patch"
git status --short -- Sources
