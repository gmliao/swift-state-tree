#!/usr/bin/env bash
# P20, P21 (#1312 M2, plan rev 6 §5.3): two existing rows that M2's shape rests on, run as they
# are, three times each, at the commit checked out (no source change).
# P20: AbandonedWorkerCancellationTests' abandonedBeforeTheLaunch (both arguments): a request
#      ended (or cancelled) in the step that made it still launches its worker, cancelled. M2's
#      abandoned pending job reads its slot through such a request.
# P21: TransportAdapterActionJobTests' disconnectDuringSubmitReturn: a disconnect while the
#      action's submit is held inside the keeper facade (`.actionSubmitted`) returns, and the
#      job is cancelled with its slot read. The disconnect doesn't wait behind the intake.
set -uo pipefail
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
for i in 1 2 3; do
  echo "== run $i"
  timeout 300 swift test --skip-build --filter 'abandonedBeforeTheLaunch|disconnectDuringSubmitReturn' > "$LOG.run" 2>&1
  sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^(✔|✘) (Test|Suite)|Test run with' | cut -c1-220
done
