#!/usr/bin/env bash
# Owed-delay probe (#546 2e, the implicit-order sweep): a legal ~100 ms delay at the start of the
# join answer's owed Task (`runJoinAnswerOwed`) and after each of its holds (`.registrationBound`,
# `.joinSyncRequested`), then the whole Transport and NIO modules, parallel and serial. A row that
# reads an owed call's effect after the join's reply, not after the owed calls, turns red.
# Throwaway: it patches TransportAdapter.swift, restores it with `git checkout` and rebuilds.
# Run it in a clean checkout at the commit named in the output.
set -uo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
LOG=$(mktemp)
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
python3 - "$TA" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
delay = "try? await Task.sleep(for: .milliseconds(100)) // OWED-DELAY PROBE\n"
for anchor, indent in [
    ("        joinAnswerOwedInFlight += 1\n        Task {\n", "            "),
    ("                        await holds.at(.registrationBound)\n", "                        "),
    ("                    await holds.at(.joinSyncRequested)\n", "                    "),
]:
    assert s.count(anchor) == 1, anchor
    s = s.replace(anchor, anchor + indent + delay)
open(p, "w").write(s)
print("delays inserted:", s.count("OWED-DELAY PROBE"))
PY
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; grep -m 5 -E "error:" "$LOG" || true
  git checkout -- "$TA"; exit 1
fi
for mode in parallel serial; do
  extra=""; [ "$mode" = serial ] && extra="--no-parallel"
  swift test --skip-build $extra --filter "SwiftStateTreeTransportTests|SwiftStateTreeNIOTests" > "$LOG" 2>&1
  echo "== $mode: every bundle's summary"
  grep -E "Test run with" "$LOG"
  echo "== $mode: failed tests (✘)"
  grep -E "✘" "$LOG" || echo "(none)"
done
git checkout -- "$TA"
git diff --stat -- "$TA"
# A restored file doesn't rebuild the binary by itself.
swift build --build-tests > "$LOG" 2>&1; echo "rebuild after restore: exit $?"
