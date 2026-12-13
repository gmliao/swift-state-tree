#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 14, probe P16: Codex's must (today's pre-keeper expiry owns the timeout's
# answer and returns .ended), should 1 (JoinAttemptEnd's one non-recursive lock) and should 2
# (the router marks the attempt ended from removeSession). git grep only, no build.
# Usage: bash P16-rev14.sh [commit]
set -euo pipefail
C="${1:-7d5f04d7a}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
T=Sources/SwiftStateTreeTransport
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## must: the pre-keeper expiry marks, sends the final frame and close, returns .ended"
f '        attemptEnd.markEnded()' $T/TransportAdapter.swift
f 'sendFinalFrameAndClose(finalFrame.data, kind: finalFrame.kind, to: sessionID, generation: connectionGeneration)' $T/TransportAdapter.swift
f '        return .ended' $T/TransportAdapter.swift
echo "## should 1: one NSLock; markEnded takes it"
f '    private let lock = NSLock()' $T/JoinTimeout.swift
f '    func markEnded() { lock.withLock { ended = true } }' $T/JoinTimeout.swift
echo "## should 2: the router's removeSession marks the attempt ended"
f 'if case .joining(let current) = sessionHandshakePhase[sessionID] { current.end.markEnded() }' $T/LandRouter.swift
