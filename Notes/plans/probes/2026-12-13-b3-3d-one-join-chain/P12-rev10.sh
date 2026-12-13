#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 10, probe P12: Codex's B1 (who builds and sends a success), B2 (the waiter's
# error type; the admission-failure reply) and B3 (the close's guard on the attempt record).
# git grep only, no build.
# Usage: bash P12-rev10.sh [commit]
set -euo pipefail
C="${1:-7d5f04d7a}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
T=Sources/SwiftStateTreeTransport
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## B1 the JoinResponse is the adapter commit's frame"
f '/// A join that completes in a turn (#69): its JoinResponse and firstSync are frames of the' $T/TransportAdapter.swift
f 'if let inTurn, let response = inTurn.joinResponse(playerID, slot) {' $T/TransportAdapter.swift
f '// JoinResponse and firstSync are sent in the flip.' $T/LandRouter.swift
f 'if !answered { closeSessionBehindQueuedFrames(old, generation: generation, with: .superseded) }' $T/TransportAdapter.swift
echo "## B2 the flip error has no general case; the admission's failure is a refusal"
f 'public enum JoinFlipError: Error, Sendable, Hashable {' $T/TransportEnvKeys.swift
f 'case onJoinFailed' $T/TransportEnvKeys.swift
f 'refusing: frame.unlessServerCaused(error),' $T/LandRouter.swift
echo "## B3 the close returns early without the attempt record"
f 'guard var record = joinAttempts[sessionID], !record.closed else { return }' $T/TransportAdapter.swift
echo "## markKeeperJoinStarted before makeJoin"
f 'attemptEnd?.markKeeperJoinStarted()' $T/TransportAdapter.swift
f 'let handle = keeper.makeJoin(' $T/TransportAdapter.swift
echo "## the writer drops after finish"
f 'counters.droppedAfterFinish += 1' $T/OutboundWriter.swift
