#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 9, probe P11: Codex's M1 (a send's entry takes the mailbox first; the
# teardown's order), M2a (an adapter close marks the attempt closed and touches no waiter) and
# M3 (the insert callback and the started flag today). git grep only, no build.
# Usage: bash P11-rev9.sh [commit]
set -euo pipefail
C="${1:-7d5f04d7a}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## M1 a send's entry steps the mailbox before its own input"
f 'takeMailBeforeStep()' Sources/SwiftStateTurns/TurnActor.swift
echo "## M1 the teardown's order: tickets, the core send, then the waiters"
f 'sessionTickets.endAll()' Sources/SwiftStateTreeTransport/TransportAdapter.swift
f 'coreSend("endSessionTicketsForTeardown", .membershipTeardown)' Sources/SwiftStateTreeTransport/TransportAdapter.swift
f 'failInTurnJoin(sessionID: sessionID, reason: .landClosed)' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## M2a the adapter's closes mark the attempt closed; that cancels the handle, no waiter"
f 'func closeSessionsForLandFailure(_ failure: LandFailure) async {' Sources/SwiftStateTreeTransport/TransportAdapter.swift
f 'markJoinAttemptClosed(sessionID, generation:' Sources/SwiftStateTreeTransport
f 'if record.state == .started { record.handle?.cancel() }' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## M3 the insert callback and the started flag"
f 'inserted = { attemptEnd.markInserted() }' Sources/SwiftStateTreeTransport/TransportAdapter.swift
f 'attemptEnd?.markKeeperJoinStarted()' Sources/SwiftStateTreeTransport/TransportAdapter.swift
