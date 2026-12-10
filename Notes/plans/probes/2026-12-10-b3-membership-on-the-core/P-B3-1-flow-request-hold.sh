#!/usr/bin/env bash
# P-B3-1: can a #954 flow hold a turn key (a per-session lane) across its links today?
# Read-only. Prints the core's holding request, the flow engine's request call, how an input
# parks (inputPolicy -> isBlocked -> park, and the land-wide queueLimit), and what `acquires:` is.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
echo "## Turn.request: the holding and the plain form"
grep -nE "func request\(|makeRequest\(effect, for: key, hold" Sources/SwiftStateTurns/Turn.swift
echo "## the flow engine files its link requests with"
grep -nE "turn\.request\(" Sources/SwiftStateTurns/Flow.swift
echo "## a normal input parks only behind a key the runtime holds or has parked inputs on"
grep -nE "func isBlocked|held\[key\] != nil|parked\[key\]" Sources/SwiftStateTurns/Runtime.swift
grep -nE "isBlocked\(hold\)|parkedCount >= core.queueLimit" Sources/SwiftStateTurns/TurnActor.swift
echo "## acquires: host bookkeeping, released by the host (no turn key)"
grep -nE "flowReleaseAcquired\(_ hold: String|acquires\`: a name its apply acquires" Sources/SwiftStateTurns/Flow.swift
echo "## Hold's two forms"
grep -nE "case untilRequestCloses|case untilWorkerReturns" Sources/SwiftStateTurns/Values.swift
