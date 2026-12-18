#!/usr/bin/env bash
# P1683 (#1683, plan §3.5): a link opened in the same segment as a link that set the drain or the
# caller's cancel: does its first body run? A plain flow's link 0 (`.apply`) sets the model's
# drain or the board's cancel; link 1 is an apply, a validate, a gate `.open` or a step `.first`.
# Control: the same state set before a park is read by the resume's seam.
# Copies P1683-same-segment.swift into the test target, builds, runs it once, and removes it.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git -C "$HERE" rev-parse --show-toplevel)
DEST="$ROOT/Tests/SwiftStateTurnsTests/Probe1683Tests.swift"
LOG=$(mktemp)
trap 'rm -f "$DEST"' EXIT
echo "# commit $(git -C "$ROOT" rev-parse HEAD) · $(swift --version 2>/dev/null | head -1) · macOS debug"
cp "$HERE/P1683-same-segment.swift" "$DEST"
cd "$ROOT" || exit 1
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
timeout 300 swift test --skip-build --filter 'Probe1683Tests' > "$LOG.run" 2>&1
echo "test rc=$?"
sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^P1683|Test run with' | cut -c1-220
