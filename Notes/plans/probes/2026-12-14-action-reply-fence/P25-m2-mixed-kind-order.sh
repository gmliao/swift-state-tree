#!/usr/bin/env bash
# P25 (#1312 M2 step 2, plan rev 6.1 §5.4): row m2-1 at step 1's head (#1632), run as it is,
# three times, at the commit checked out (no source change).
# JoinPendingInboundTests' intakeAcrossDrain: an action held inside M1's drain, an event that
# arrives during that hold, and a direct action after the drain, from one session, reach the
# keeper in arrival order, and the action's ACK comes after the sync frame it reports. Under
# step 1 the action intake is a core call the frame chain awaits until its submit's result step,
# and the event is still a direct await on the same chain: rev 6.1 keeps events off the core and
# rests the order across kinds on this row.
set -uo pipefail
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>/dev/null | head -1)"
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
for i in 1 2 3; do
  echo "== run $i"
  timeout 300 swift test --skip-build --filter 'JoinPendingInboundTests/intakeAcrossDrain' > "$LOG.run" 2>&1
  sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^(✔|✘) (Test|Suite)|Test run with' | cut -c1-220
done
