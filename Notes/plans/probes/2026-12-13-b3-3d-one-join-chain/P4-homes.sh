#!/usr/bin/env bash
# B3-3d plan rev 3, P4: where the admission's reads live today and under B3, and whether a keeper
# step can read or write the adapter core's model in-step. git grep at one commit, no build.
# Usage: Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P4-homes.sh [commit]
set -euo pipefail
C=${1:-HEAD}
S=Sources
T=$S/SwiftStateTreeTransport/TransportAdapter.swift
g() { local title=$1 path=$2; shift 2; echo "## $title"; git grep -n "$@" "$C" -- "$path" | sed "s/^$C://" | cut -c1-190; echo; }
echo "# commit $(git rev-parse "$C") · $(bash --version | head -1)"
echo
g "H1 today the admission reads and writes adapter ACTOR state through assumeIsolated (joinAttempts), not the core's model" "$S/SwiftStateTreeTransport" -e 'assumeIsolated { adapter in' -e 'guard let expected = joinAttempts\[sessionID\], expected.state == .started, expected.isLive' -e 'joinAttempts\[sessionID\]?.state = .admitted(entryGeneration)'
g "H2 the session tickets are actor state, ended in actor code (the disconnect's endSessionOwnState)" "$T" -e 'private var sessionTickets = GenerationTable' -e 'sessionTickets.end(SessionLifeKey(sessionID))' -e 'private func endSessionOwnState'
g "H3 the void flag lives in a lock-guarded reference, set from the router and the adapter (not the model)" "$S/SwiftStateTreeTransport/JoinTimeout.swift" -e 'final class JoinAttemptEnd' -e 'func markEnded()'
g "H4 a core's model can be read from outside its step (reads nest), never from inside it" "$S/SwiftStateTurns/TurnCore.swift" -e 'Reads the machine. Between steps only' -e 'nest; a step entered from a read.s body'
g "H5 a send steps the core at once when it is idle: from a keeper step it would nest an adapter step" "$S/SwiftStateTurns/TurnActor.swift" -e 'Steps now when the core is idle'
g "H6 the B3 plan's row d: the admission reaches the adapter core as mail, taken first by the next adapter step" Notes/plans/2026-12-10-b3-membership-on-the-core.md -e 'the admission creates the joining record' -e 'posts the admission to the adapter core'
g "H7 B3 puts the bind's writes (membership, sessionTickets, the joining record) in an adapter step's apply" Notes/plans/2026-12-10-b3-membership-on-the-core.md -e 'apply binds the session (membership, .sessionTickets.'
