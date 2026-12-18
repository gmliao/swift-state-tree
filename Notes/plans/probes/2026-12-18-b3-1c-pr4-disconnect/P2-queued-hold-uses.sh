#!/usr/bin/env bash
# P2 (B3-1c PR 4 plan, rev 0.2): each test use of the `.membershipQueued` hold at main, with the
# lines before it that show whether its gate is opened first (an observation) or stays closed
# (a stop). Read-only, git grep and git show; no build. Usage: P2-queued-hold-uses.sh [commit]
set -euo pipefail
R="${1:-66b52bfec}"
cd "$(git rev-parse --show-toplevel)"
echo "# commit $(git rev-parse "$R") · git grep, no build"
git grep -n -F "membershipQueued" "$R" -- Tests | sed "s/^${R}://" | while IFS=: read -r file line _; do
  start=$(( line > 12 ? line - 12 : 1 ))
  opened=$(git show "$R:$file" | sed -n "${start},${line}p" | grep -c -E '(queued|opQueued|queuedGate)\.open\(\)' || true)
  echo "== $file:$line (gate opened in the 12 lines before: $opened)"
  git show "$R:$file" | sed -n "${line}p" | sed 's/^ *//' | cut -c1-170
done
