#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 16.1, probe P17: the hook sites PR 1's split names (Review on the PR 1 body
# draft), and the rev 4 mutants' rows. git grep only, no build.
# Usage: bash P17-split.sh [commit]
set -euo pipefail
C="${1:-9d537e5ec}"
f() { git grep -nF -e "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
T=Sources/SwiftStateTreeTransport
P=Notes/plans/2026-12-13-b3-3d-one-join-chain.md
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## the flip commit: the plan's frames, the flip loop, the success resolve, the gate check before the enqueue"
f '        var frames = plan.frames.map { sessionFrame($0.data, kind: $0.kind, to: $0.sessionID) }' $T/TransportAdapter.swift
f '        for flip in plan.flips where joiningSessions[flip.sessionID]?.ticket == flip.ticket {' $T/TransportAdapter.swift
f '            joinWaiters[flip.sessionID]?.resolve(.success(()))' $T/TransportAdapter.swift
f '        if !outputGate.isClosed {' $T/TransportAdapter.swift
echo "## the router: the flip answer's first hop, the failure hold, the success arm"
f '        await pending.adapter.forgetFlipWaiter(sessionID, attemptEnd: end)' $T/LandRouter.swift
f '        await holds.at(.flipFailed)' $T/LandRouter.swift
f '        case .success(let joinResult?) where joinResult.completedInTurn:' $T/LandRouter.swift
echo "## the disconnect: the forward's Task holds after removeSession, before the adapter"
f '    private func removeSession(_ sessionID: SessionID) -> BoundLand? {' $T/LandRouter.swift
f '                    await holds.at(.disconnectForwarding)' $T/LandRouter.swift
f '                    await adapter.onDisconnect(sessionID: sessionID, clientID: clientID, generation: generation)' $T/LandRouter.swift
echo "## the writer's ceiling is a config value"
f 'outboundWriterMaxBytes' $T/TransportEnvConfig.swift
echo "## the rev 4 mutants and their rows"
for m in M-D2d-a M-D2d-b M-D2e-a M-D2e-b M-D2e-c; do f "- $m:" "$P"; done
f "mutant M-E0" "$P"
