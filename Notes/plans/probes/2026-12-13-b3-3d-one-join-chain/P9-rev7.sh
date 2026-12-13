#!/usr/bin/env bash
# The patterns are literal Swift source, `$0` included: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 7, probe P9: Codex's M4 (an output needs a live key), M1 (the drain's end
# can be bypassed), M3b (the final frame's ended guard), git grep only, no build.
# Usage: bash P9-rev7.sh [commit]
set -euo pipefail
C="${1:-bb78ea2d5}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## M4 the only emit takes a key; an output on a key that isn't live is dropped and counted"
git grep -n 'func emit(' "$C" -- Sources/SwiftStateTurns/ | sed "s|^$C:||" | cut -c1-200
f 'guard core.rt.live[key] != nil else {' Sources/SwiftStateTurns/Turn.swift
f 'core.rt.droppedOutputs += 1' Sources/SwiftStateTurns/Turn.swift
echo "## M4 the adapter starts .land only in its nested-entry probe"
git grep -n 'turn.start(' "$C" -- 'Sources/SwiftStateTreeTransport/AdapterMachine*.swift' | sed "s|^$C:||" | cut -c1-200
echo "## M1 the drain's host end finishes the destruction when a link failed before 'end'"
f 'mutating func drainFlowEndIfDone(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
f 'stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.drainFinished(behavior, &side, &outputs) }' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
f 'drainEnded(behavior, store, &turn)' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "## B1 the keeper's .land is started at its start input"
f '_ = turn.start(.land)' Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "## M3b the router's final frame on an ended session is reduced to a close"
f 'guard !endedSessions.contains(sessionID) else {' Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
f 'closeSessionBehindQueuedFrames(sessionID, generation: generation, with: close)' Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
f 'private func endSessionOwnState(_ sessionID: SessionID) {' Sources/SwiftStateTreeTransport/TransportAdapter.swift
f 'endedSessions.insert(sessionID)' Sources/SwiftStateTreeTransport/TransportAdapter.swift
