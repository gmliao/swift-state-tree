#!/usr/bin/env bash
# P3 (#1637, plan rev 0 §4.2, §5): M2's disconnect-marking cells on a throwaway prototype of the
# step link's signal, keep, exit and abandon (`P3-signal-prototype.patch`: Flow.swift's gate
# gains a `.signal` wake, `.with`/`.keep`/`.exit(abandoning:)` steps and `flowSignal`; the test
# file `P3SignalPrototypeTests.swift`). Applied at main 5132e7f72, debug, three runs.
# Not for merge: the engine PR builds the real step link (§3.1).
set -uo pipefail
git apply "$(dirname "$0")/P3-signal-prototype.patch" || { echo "patch did not apply"; exit 1; }
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) + P3-signal-prototype.patch · $(swift --version 2>/dev/null | head -1)"
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; sed 's/\x1b\[[0-9;]*m//g' "$LOG" | awk '/error:/ && n++ < 8'
  exit 1
fi
for i in 1 2 3; do
  echo "== run $i"
  timeout 300 swift test --skip-build --filter 'P3SignalPrototypeTests' > "$LOG.run" 2>&1
  sed 's/\x1b\[[0-9;]*m//g' "$LOG.run" | grep -E '^(✔|✘) |Test run with' | cut -c1-260
done
git apply -R "$(dirname "$0")/P3-signal-prototype.patch"
