#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 11, probe P13: Codex's M2 (the router's budget timer sends a stored refusal
# outside the final-frame operation) and M3 (the commit's flip loop marks flipped before the
# output gate and the writer). git grep only, no build.
# Usage: bash P13-rev11.sh [commit]
set -euo pipefail
C="${1:-7d5f04d7a}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
T=Sources/SwiftStateTreeTransport
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## M2 the handler leaves the answer to the timer; the timer suspends, then sends"
f 'if leaveAnswerToExpiry(sessionID, code: errorCode' $T/LandRouter.swift
f 'private func leaveAnswerToExpiry(' $T/LandRouter.swift
f 'await holds.at(.joinBudgetAdmissionAnswered)' $T/LandRouter.swift
f 'refusing: nil, code: unanswered.code, message: unanswered.message)' $T/LandRouter.swift
echo "## M3 the flip loop marks flipped before the gate check and the enqueue"
f 'joining.inTurn?.attemptEnd?.markFlipped()' $T/TransportAdapter.swift
f 'if !outputGate.isClosed {' $T/TransportAdapter.swift
f 'counters.droppedAfterFinish += 1' $T/OutboundWriter.swift
