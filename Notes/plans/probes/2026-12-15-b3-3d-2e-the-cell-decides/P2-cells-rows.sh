#!/usr/bin/env bash
# P2 (#546 2e plan): for the flag combinations where the cell's name and the old path's branch
# read differently, which tests reach them and what the old path answers. Throwaway: two prints
# in `decideJoinAnswer`, a serial run of the Transport and NIO suites (each print falls between
# its test's "started" and "passed" lines), then `git checkout` restores the file. As run: the
# print is built with `+=` (a one-line concatenation hit the type checker's time limit).
set -uo pipefail
LOG=$(mktemp)
OUT=$(mktemp)
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | head -1)"
python3 - "$TA" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
a1 = "        let cell = JoinAnswerCell.of(joinAnswerFlags(sessionID, answer.ended))\n        var plan = joinEndDecide(item)\n"
assert s.count(a1) == 1, "a1"
p1 = a1 + (
    "        let probeFlags = joinAnswerFlags(sessionID, answer.ended)\n"
    "        let probeBits = [probeFlags.inserted, probeFlags.admitted, probeFlags.ticketCurrent, probeFlags.closed, probeFlags.left, probeFlags.failed, probeFlags.waiterFailed, probeFlags.landClosing].map { $0 ? \"1\" : \"0\" }.joined()\n"
    "        let probeBranch = plan.needsEntryRead ? \"entryRead\" : (plan.proceeds ? (cell == .waiterFailed ? \"4a\" : \"bind\") : \"refused\")\n"
)
s = s.replace(a1, p1)
a2 = "        let answerResult = pending?.answer ?? .failure(MembershipItemRefused.ended)\n"
assert s.count(a2) == 1, "a2"
p2 = a2 + (
    "        var probeLine: String = \"JOINCELL \"\n"
    "        probeLine += probeBits\n"
    "        probeLine += \" \"\n"
    "        probeLine += cell.rawValue\n"
    "        probeLine += \" \"\n"
    "        probeLine += probeBranch\n"
    "        probeLine += \" answer=\"\n"
    "        probeLine += String(String(describing: answerResult).prefix(160))\n"
    "        print(probeLine)\n"
)
s = s.replace(a2, p2)
open(p, "w").write(s)
PY
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; grep -m 5 -E "error:" "$LOG" || true
  git checkout -- "$TA"; exit 1
fi
swift test --skip-build --no-parallel --filter "SwiftStateTreeTransportTests|SwiftStateTreeNIOTests" > "$OUT" 2>&1
# Every bundle's summary line and every failed test, not the last line alone: a green
# summary of the last bundle hid failures in an earlier one (Review on #1589).
echo "== suites (every bundle's summary)"
grep -E "Test run with" "$OUT"
echo "== failed tests (✘)"
grep -E "✘" "$OUT" || echo "(none)"
awk '
  /Test .* started\./ { t = $0; sub(/^.*Test /, "", t); sub(/ started\..*$/, "", t) }
  /^JOINCELL / {
    split($0, f, " ")
    key = f[2] " " f[3] " " f[4]
    if ((f[3] == "terminalAdmitted" && f[4] == "bind") || (f[3] == "retired" && f[4] == "bind") || f[3] == "terminalUnadmitted" || f[3] == "retryable" || f[3] == "detached") {
      ans = $0; sub(/^.* answer=/, "", ans)
      print key " | " t " | " ans
    }
  }' "$OUT" | sort | uniq -c | sort -k2,2 -k1,1rn
git checkout -- "$TA"
git diff --stat -- "$TA"
