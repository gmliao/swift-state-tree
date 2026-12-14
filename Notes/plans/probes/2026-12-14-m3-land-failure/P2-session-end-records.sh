#!/usr/bin/env bash
# P2 (M3 plan rev 0): what the direct close writes per session, who reads each record, and who
# removes it. A bridge needs a remover for every record it writes (Main's lesson).
# Run from the repository root.
set -uo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
s=$(grep -n "func closeSessionsForLandFailure" "$TA" | cut -d: -f1)
echo "== closeSessionsForLandFailure's body"
awk -v s="$s" 'NR>=s && NR<=s+34 { print NR": "$0 }' "$TA"
for rec in "routerAnswerOwed" "markJoinAttemptClosed" "endedSessions" "inboundClosedSessions" "inboundAfterFlip"; do
  echo "== $rec: every site"
  grep -n "$rec" Sources/SwiftStateTreeTransport/*.swift | grep -v "///\|^[^:]*:[0-9]*:\s*//" | cut -c1-170
done
echo "== the disconnect's own-state end (the remover for the records above)"
awk 'NR>=1560 && NR<=1590 { print NR": "$0 }' "$TA"
echo "== the output gate: closed in the failing segment, read before every outbound enqueue"
grep -n "outputGate.close\|outputGate.isClosed" Sources/SwiftStateTreeTransport/*.swift | cut -c1-150
echo "== what the close set is made of"
grep -n "var connectedSessions\|var joinedSessions" -A3 Sources/SwiftStateTreeTransport/MembershipCoordinator.swift
