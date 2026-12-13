#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 12, probe P14: Review's must (a flip the commit skips keeps its frames,
# stopped only by the bounded endedSessions filter), Codex's M1 (the budget reads whether the
# keeper returned) and M2 (the over-budget refusal). git grep only, no build.
# Usage: bash P14-rev12.sh [commit]
set -euo pipefail
C="${1:-7d5f04d7a}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
T=Sources/SwiftStateTreeTransport
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## Review's must: the batch before the loop's guard; the bounded filter at the enqueue"
f 'var frames = plan.frames.map { sessionFrame($0.data, kind: $0.kind, to: $0.sessionID) }' $T/TransportAdapter.swift
f 'for flip in plan.flips where joiningSessions[flip.sessionID]?.ticket == flip.ticket {' $T/TransportAdapter.swift
f 'guard let joining = joiningSessions.removeValue(forKey: flip.sessionID) else { continue }' $T/TransportAdapter.swift
f 'let live = endedSessions.isEmpty ? frames : frames.filter { !endedSessions.contains($0.sessionID) }' $T/TransportAdapter+Outbound.swift
f 'func setEndedSessionCapacityForTesting(_ capacity: Int) {' $T/TransportAdapter.swift
echo "## Codex M1: the budget's cancel needs a keeper that hasn't returned"
f 'if let record = joinAttempts[sessionID], record.state == .started, record.isLive, !record.keeperReturned,' $T/TransportAdapter.swift
f 'self.joinAttempts[sessionID]?.keeperReturned = true' $T/TransportAdapter.swift
echo "## Codex M2: the counted over-budget refusal"
f 'private func refuseOverBudget(_ sessionID: SessionID, errorData: Data, kind: WebSocketFrameKind) async {' $T/LandRouter.swift
f 'await refuseHandshakeSession(sessionID, errorData: errorData, kind: kind, close: .handshakeRefusedFrames)' $T/LandRouter.swift
