#!/usr/bin/env bash
# The patterns are literal Swift source: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 13, probe P15: Codex's M2 (the admission moves the attempt out of .started;
# the router leaves an admitted join to its handler) and the retracted B2 (endAttempt unbinds,
# so the forwarded disconnect takes the unbound branch). git grep only, no build.
# Usage: bash P15-rev13.sh [commit]
set -euo pipefail
C="${1:-7d5f04d7a}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-200 || echo "(no match: $1)"; }
T=Sources/SwiftStateTreeTransport
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## M2 the admission's state change; the router's admitted check"
f 'joinAttempts[sessionID]?.state = .admitted(entryGeneration)' $T/TransportAdapter.swift
f 'if answer == .cancelled, after.admitted == nil { after.budgetCancelled = true }' $T/LandRouter.swift
echo "## B2 endAttempt unbinds; the forward's unbound branch only logs"
f 'sessionToBound.removeValue(forKey: sessionID)' $T/LandRouter.swift
f 'logger.info("Client disconnected (was not joined): session=\(sessionID.rawValue)")' $T/LandRouter.swift
