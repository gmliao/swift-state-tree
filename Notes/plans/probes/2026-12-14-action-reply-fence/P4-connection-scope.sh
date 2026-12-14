#!/usr/bin/env bash
# P4 (rev 0.1): who ends the action ticket (endSessionOwnState and its two callers), the
# disconnect's older-connection return that skips it (#911), where a session's connection
# generation is written, and the keeper hold q1 uses.
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
grep -n "private func endSessionOwnState\|        endSessionOwnState(sessionID)" "$TA"
grep -n "func disconnectDetach\|func joinEndUndoClosed" "$TA"
grep -n "if let generation, let current = connectionGenerations\[sessionID\], current != generation { return none }" "$TA"
grep -n "connectionGenerations\[sessionID\] = generation" "$TA"
grep -n "case actionSubmitted" Sources/SwiftStateTree/Runtime/LandKeeper.swift
