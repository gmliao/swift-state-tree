#!/usr/bin/env bash
# P0c (#1637 0c, plan §3.6): does today's engine keep a step instance past its first round?
# P0c-1: `.first` idles with no answer, then flowEnd(where:skippingCommitted: true).
# P0c-2: `.first` answers the caller and idles, then the same expiry.
# P0c-3: `.first` waits on a barrier key, then the same expiry.
# P0c-4: `.first` answers and idles, fenced by the host's epoch; the epoch moves, flowEndStale.
# Copies P0c-step-commit.swift into the test target, builds, runs it once, and removes it.
# Not for merge: the rows that keep these cases are FlowStepCommitTests' controls.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git -C "$HERE" rev-parse --show-toplevel)
DEST="$ROOT/Tests/SwiftStateTurnsTests/Probe0cTests.swift"
LOG=$(mktemp)
trap 'rm -f "$DEST"' EXIT
echo "# commit $(git -C "$ROOT" rev-parse HEAD) · $(swift --version 2>/dev/null | head -1) · macOS debug"
cp "$HERE/P0c-step-commit.swift" "$DEST"
cd "$ROOT" || exit 1
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
timeout 300 swift test --skip-build --filter 'Probe0cTests' > "$LOG.run" 2>&1
echo "test rc=$?"
sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^P0c-|^(✔|✘) (Test|Suite)|Test run with' | cut -c1-220
