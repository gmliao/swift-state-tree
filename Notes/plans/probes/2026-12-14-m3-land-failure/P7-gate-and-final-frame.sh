#!/usr/bin/env bash
# P7 (M3 plan rev 1, Codex M3): the output gate is not a universal fence. Which sends it gates,
# which enqueue past it, what refuses them instead, and the bound of endedSessions.
# Run from the repository root.
set -uo pipefail
OB=Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== enqueueFrames: the gate is read first"
awk 'NR>=32 && NR<=44 { print NR": "$0 }' "$OB"
echo "== sendFinalFrameAndClose: refused by endedSessions, not by the gate; it enqueues directly"
awk 'NR>=132 && NR<=166 { print NR": "$0 }' "$OB"
echo "== a join's admission is refused by the join record's closed mark, not by endedSessions or the gate"
awk '/func markJoinAttemptClosed/ {f=1} f {print NR": "$0; if (++n==9) exit}' "$TA"
echo "== registerBind clears endedSessions for the session it binds"
grep -n "endedSessions.remove(sessionID)" "$TA"
echo "== endedSessions is bounded (4096) and evicts"
grep -n "init(capacity: Int = 4096)" "$OB"
echo "== readers of the gate"
grep -n "outputGate.isClosed\\|outputGate.failure" Sources/SwiftStateTreeTransport/*.swift | cut -c1-140
