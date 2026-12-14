#!/usr/bin/env bash
# P3: what sits next to the fence in removeSession (B3-3d's disconnect edits), the adapter
# core's inputs today, and the client event's error reply's fence for comparison.
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
start=$(grep -m1 -n "routerAnswerOwed.removeValue(forKey: sessionID)" "$TA" | cut -d: -f1)
sed -n "$((start-1)),$((start+16))p" "$TA" | awk -v s="$((start-1))" '{ print s+NR-1": "$0 }'
echo "== the adapter core's inputs today (AdapterMachine): none carries an action"
grep -n "^        case " Sources/SwiftStateTreeTransport/AdapterMachine.swift | grep -ic "action" || true
echo "== the client event's error reply: fenced by the membership stamp, not a connection ticket (#1039)"
grep -n "await holds.at(.clientEventErrorReply)" -A1 Sources/SwiftStateTreeTransport/TransportAdapter.swift
