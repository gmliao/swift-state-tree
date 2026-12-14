#!/usr/bin/env bash
# P1: every site of the action reply's fence, and every await between an action's request and
# its answer, at the checked-out commit. Run from the repository root.
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== actionResponseTickets: declaration, issue, end, checks"
grep -n "actionResponseTickets" "$TA"
echo "== the two enqueues an answer goes through (inside ifCurrent)"
grep -n "enqueueOutbound(responseData\|enqueueOutbound(errorData" "$TA"
echo "== callers of the answer helpers"
grep -n "sendActionResponse(\|handleActionError(" "$TA" | grep -v "private func"
echo "== awaits in handleActionRequest, trackActionResponse's task and finishActionResponse"
start=$(grep -n "private func handleActionRequest(" "$TA" | cut -d: -f1)
end=$(grep -n "private func noteActionResponseFinished()" "$TA" | cut -d: -f1)
awk -v s="$start" -v e="$end" 'NR>=s && NR<e && /await / { sub(/^[ \t]+/, ""); print NR": "$0 }' "$TA"
echo "== the disconnect's end of the ticket and the tasks (removeSession)"
grep -n "actionResponseTickets.end\|actionResponseTasks.removeValue(forKey: sessionID)?" "$TA"
echo "== the frame's membership check before an action is handled (#1039)"
grep -n "currentMembershipStamp(for: sessionID) == admitted.stamp" "$TA"
