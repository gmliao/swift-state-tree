#!/usr/bin/env bash
# P1 (#546 2e plan): decisions per cell and per flag combination over the Transport and NIO suites. As run.
# P-cells (#546 2e prep): which of §R6.3's flag combinations production reaches, per cell, over
# the full Transport and NIO suites, on 2c's head. Throwaway: it adds one print to
# `decideJoinAnswer` right after the cell is taken, builds, runs both suites, counts the printed
# lines, and restores the file with `git checkout`. Run it in a clean clone at the 2c commit
# named in the output.
set -uo pipefail
LOG=$(mktemp)
OUT=$(mktemp)
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
python3 - "$TA" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
anchor = "        let cell = JoinAnswerCell.of(joinAnswerFlags(sessionID, answer.ended))\n        var plan = joinEndDecide(item)\n"
assert s.count(anchor) == 1, "anchor"
probe = anchor + """        do {
            let f = joinAnswerFlags(sessionID, answer.ended)
            let bits = [f.inserted, f.admitted, f.ticketCurrent, f.closed, f.left, f.failed, f.waiterFailed, f.landClosing].map { $0 ? "1" : "0" }.joined()
            let branch = plan.needsEntryRead ? "entryRead" : (plan.proceeds ? (cell == .waiterFailed ? "4a" : "bind") : "refused")
            print("JOINCELL IATCLFWZ=\\(bits) cell=\\(cell.rawValue) branch=\\(branch)")
        }
"""
open(p, "w").write(s.replace(anchor, probe))
PY
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; grep -m 5 -E "error:" "$LOG" || true
  git checkout -- "$TA"; exit 1
fi
swift test --skip-build --filter "SwiftStateTreeTransportTests|SwiftStateTreeNIOTests" > "$OUT" 2>&1
# Every bundle's summary line and every failed test, not the last line alone: a green
# summary of the last bundle hid failures in an earlier one (Review on #1589).
echo "== suites (every bundle's summary)"
grep -E "Test run with" "$OUT"
echo "== failed tests (✘)"
grep -E "✘" "$OUT" || echo "(none)"
echo "== decisions per cell"
grep -o "JOINCELL .*" "$OUT" | sed -E 's/.* cell=([a-zA-Z]+).*/\1/' | sort | uniq -c | sort -rn
echo "== decisions per flag combination, cell and the old path's branch"
grep -o "JOINCELL .*" "$OUT" | sed 's/^JOINCELL //' | sort | uniq -c | sort -rn
echo "== cells never reached"
for c in notInserted retired terminalAdmitted waiterFailed failedAfterAdmission bound detached terminalUnadmitted retryable; do
  grep -q "cell=$c " "$OUT" || echo "$c"
done
git checkout -- "$TA"
git diff --stat -- "$TA"
