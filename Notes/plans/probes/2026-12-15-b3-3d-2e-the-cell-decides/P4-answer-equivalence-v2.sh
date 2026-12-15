#!/usr/bin/env bash
# P-answer-equivalence (#546 2e prep): option (b)'s answer, computed beside the old path's at the
# same hook point, over the full Transport and NIO suites, printing every disagreement.
# (b), v2: for an inserted entry, admitted: `bound` → success; else flipped first → success; else
# the waiter's stored failure (W, before Z); else the exit's fallback: the ledger's C → nil; a
# stale exit (the ticket ended, the closed mark) → `landClosed` under the teardown's latch Z,
# else nil. Inserted, unadmitted: not live, or the router ended it (not `mayBeAdmitted`) → the
# stale fallback (Z → `landClosed`, else nil); the ledger refused the mapped generation → nil;
# else `notAttached`. A not-inserted answer is the keeper's own and isn't compared.
# Compared by kind: success (a result), nil, or the failure's description.
# Throwaway: the hooks are added to `decideJoinAnswer`, built and run, and the file is restored
# with `git checkout`. Run in a clean clone at the 2c commit named in the first line.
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
before = """        let cell = JoinAnswerCell.of(joinAnswerFlags(sessionID, answer.ended))
        // P-answer-equivalence: option (b)'s answer, from the state before the old path runs.
        var expectedKind: String? = nil
        if let probeRecord = joinAttempts[sessionID], case let .answered(allowed, _, _, entryGeneration) = answer.ended, allowed, entryGeneration != nil {
            var waiterFailure: String? = nil
            if let waiterResult = joinWaiters[sessionID]?.result, case .failure(let reason) = waiterResult, reason != .disconnected {
                waiterFailure = String(describing: reason)
            }
            // The stale fallback reads Z (the teardown's latch): the land's closing, else nil.
            let staleKind = landClosingLatch ? "failure " + String(describing: JoinFlipError.landClosed) : "nil"
            if case .admitted = probeRecord.state {
                if cell == .bound {
                    expectedKind = "success"
                } else if probeRecord.flippedSlot != nil {
                    expectedKind = "success"
                } else if let waiterFailure {
                    expectedKind = "failure " + waiterFailure
                } else if cell == .terminalAdmitted, !probeRecord.closed {
                    // C by the ledger, not the mark: nil, not stale (Z doesn't apply).
                    expectedKind = "nil"
                } else {
                    expectedKind = staleKind
                }
            } else if !probeRecord.isLive || probeRecord.mayBeAdmitted == false {
                expectedKind = staleKind
            } else if mappedConnectionEnded(probeRecord, of: sessionID) {
                expectedKind = "nil"
            } else {
                expectedKind = "failure " + String(describing: JoinFlipError.notAttached)
            }
        }
        var plan = joinEndDecide(item)
"""
s = s.replace(a1, before)
a2 = "        let answerResult = pending?.answer ?? .failure(MembershipItemRefused.ended)\n"
assert s.count(a2) == 1, "a2"
after = a2 + """        if let expectedKind {
            var actualKind = "nil"
            switch answerResult {
            case .success(let value): actualKind = value == nil ? "nil" : "success"
            case .failure(let error): actualKind = "failure " + String(describing: error)
            }
            var probeLine = "JOINANSWER "
            probeLine += actualKind == expectedKind ? "agree " : "DISAGREE "
            probeLine += cell.rawValue
            probeLine += " expected=" + expectedKind
            probeLine += " actual=" + actualKind
            print(probeLine)
        }
"""
s = s.replace(a2, after)
open(p, "w").write(s)
PY
if ! swift build --build-tests > "$LOG" 2>&1; then
  echo "build failed"; grep -m 8 -E "error:" "$LOG" || true
  git checkout -- "$TA"; exit 1
fi
swift test --skip-build --no-parallel --filter "SwiftStateTreeTransportTests|SwiftStateTreeNIOTests" > "$OUT" 2>&1
# Every bundle's summary line and every failed test, not the last line alone: a green
# summary of the last bundle hid failures in an earlier one (Review on #1589).
echo "== suites (every bundle's summary)"
grep -E "Test run with" "$OUT"
echo "== failed tests (✘)"
grep -E "✘" "$OUT" || echo "(none)"
echo "== compared decisions, by cell and verdict"
grep -o "JOINANSWER .*" "$OUT" | awk '{print $2, $3}' | sort | uniq -c | sort -rn
echo "== disagreements, with the test that last started"
awk '
  /Test .* started\./ { t = $0; sub(/^.*Test /, "", t); sub(/ started\..*$/, "", t) }
  /^JOINANSWER DISAGREE / { line = $0; sub(/^JOINANSWER DISAGREE /, "", line); print line " | " t }' "$OUT" | sort | uniq -c
git checkout -- "$TA"
git diff --stat -- "$TA"
