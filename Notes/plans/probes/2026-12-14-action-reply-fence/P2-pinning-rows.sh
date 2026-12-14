#!/usr/bin/env bash
# P2: the rows that pin the action reply's fence today, and the hold points they use.
set -euo pipefail
T=Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
grep -n '@Test("' "$T" | grep -i 'disconnect\|reconnect\|SessionID'
echo "== hold points used"
grep -n "\.actionResponse, arrival\|\.actionSubmitted" "$T"
echo "== other test files that read the fence's diagnostics"
grep -rln "waitForActionResponsesFinishedForTesting\|actionResponseTaskCountForTesting" Tests | sort
