#!/usr/bin/env bash
# P7 (rev 2): how long a join holds the session lane, which lanes a membership item takes, and
# when a flow's acquired holds are released (Codex r1 M1, M4, S1).
set -euo pipefail
FL=Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "== joinStart's worker awaits only the keeper join's intake, then the instance ends"
grep -n "                await handle.waitForIntake()" "$FL"
grep -n "            .acquires(MembershipHolds.session, MembershipHolds.land)" "$FL"
echo "== the lane links: every membership item takes its session's lane and the land-wide lane"
grep -n "acquires: MembershipHolds.session) { model, item -> FlowVerdict<Bool> in\|acquires: MembershipHolds.land) { model, _ -> FlowVerdict<Bool> in" "$FL"
grep -n "A membership item waiting for its lanes (its session's and \`.membership\`)" Sources/SwiftStateTreeTransport/AdapterMachine.swift
echo "== the joining record is the per-attempt inbound gate today (no lane involved)"
grep -n "        if let inTurn = joiningSessions\[sessionID\]?.inTurn {\|            deferInbound(message, from: sessionID, joinFailed: inTurn.failed)" Sources/SwiftStateTreeTransport/TransportAdapter.swift
