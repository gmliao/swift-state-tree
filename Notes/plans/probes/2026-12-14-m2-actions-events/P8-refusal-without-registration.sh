#!/usr/bin/env bash
# P8 (M2 plan rev 2.2.1): a registration refusal can run with no registration: isAnotherConnection
# answers false when no registration or attempt exists (Codex's confirm on rev 2.2.1).
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
s=$(grep -n "func isAnotherConnection(" "$TA" | cut -d: -f1)
grep -n "func isAnotherConnection(" "$TA"
awk -v s="$s" 'NR>s && NR<=s+10 { print NR": "$0 }' "$TA"
