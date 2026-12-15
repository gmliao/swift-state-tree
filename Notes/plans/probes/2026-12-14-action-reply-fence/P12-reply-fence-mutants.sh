#!/usr/bin/env bash
# P12 (rev 3, M2): which layer of the action reply's fence stops which race. Each mutant removes
# one layer (or two), builds, runs the four rows that pin the fence, and is reverted by a
# reverse replace. Needs a build: run it in a clean clone at the commit named in the .out.
#   M2-e   the session's end no longer ends the ticket
#   M2-f   the pending answer's guard after its hold removed
#   M2-s   both sends' `ifCurrent` replaced by an unconditional send
#   M2-fs  M2-f and M2-s together
set -uo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
FILTER='TransportAdapterActionJobTests/(staleAnswerAfterReconnect|staleIntakeAnswer|disconnectDuringSubmitReturn|disconnectDropsPendingResponses)'
END_OLD='        actionResponseTickets.end(ActionResponseKey(sessionID))'
END_NEW='        _ = ActionResponseKey(sessionID) // M2-e'
FIN_OLD='        guard actionResponseTickets.isCurrent(ticket) else { return }'
FIN_NEW='        // M2-f: guard removed'
SEND_OLD='            let sent: Void? = actionResponseTickets.ifCurrent(ticket) { _ in'
SEND_NEW='            let sent: Void? = { (_: Int) in'
SEND_CLOSE_OLD='                enqueueOutbound(responseData, to: sessionID, kind: messageEncoder.encoding.frameKind)
            }'
replace() { python3 - "$TA" "$1" "$2" "$3" <<'PY'
import sys
p, old, new, count = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
s = open(p).read()
assert s.count(old) == count, (old, s.count(old))
open(p, "w").write(s.replace(old, new))
PY
}
run() {
  echo "== $1"
  if swift build --build-tests > /tmp/p12-build.log 2>&1; then
    swift test --skip-build --filter "$FILTER" 2>&1 | grep -E "✔ Test|✘ Test|recorded an issue" | sed -E 's/ after [0-9.]+ seconds//'
  else
    echo "build failed"; grep -E "error:" /tmp/p12-build.log | head -5
  fi
}
run "control (no mutant)"
replace "$END_OLD" "$END_NEW" 1; run "M2-e"; replace "$END_NEW" "$END_OLD" 1
replace "$FIN_OLD" "$FIN_NEW" 1; run "M2-f"; replace "$FIN_NEW" "$FIN_OLD" 1
# M2-s: the closure form keeps the call shape: `{ (_: Int) in … }(0)` runs the send unconditionally.
python3 - "$TA" <<'PY'
import sys, re
p = sys.argv[1]; s = open(p).read()
old = "            let sent: Void? = actionResponseTickets.ifCurrent(ticket) { _ in\n                enqueueOutbound({d}, to: sessionID, kind: messageEncoder.encoding.frameKind)\n            }\n"
for d in ("responseData", "errorData"):
    o = old.replace("{d}", d)
    assert s.count(o) == 1, d
    s = s.replace(o, o.replace("actionResponseTickets.ifCurrent(ticket) { _ in", "Optional(()); _ = ticket; do {").replace("            }\n", "            } // M2-s\n", 1))
open(p, "w").write(s)
PY
run "M2-s"
replace "$FIN_OLD" "$FIN_NEW" 1; run "M2-fs"; replace "$FIN_NEW" "$FIN_OLD" 1
git checkout -- "$TA"   # the clean clone this runs in has no other change to this file
git diff --stat -- "$TA"
