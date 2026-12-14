#!/usr/bin/env bash
# P7 (M2 plan rev 2.2.1): a session's connection generation only increases, the adapter stores
# the current one, and sendAndWait submits in its caller's segment (Codex's confirm on rev 2.2, M1).
set -euo pipefail
T=Sources/SwiftStateTreeTransport
echo "== the transport mints every connection's generation from one counter"
grep -n "    private var lastConnectionGeneration: UInt64 = 0\|        lastConnectionGeneration += 1\|        let generation = lastConnectionGeneration" $T/WebSocketTransport.swift
echo "== the adapter's current generation: written at the registration and the in-turn bind, removed at the disconnect and the supersede"
grep -n "connectionGenerations\[sessionID\] = \|connectionGenerations.removeValue" $T/TransportAdapter.swift
echo "== sendAndWait submits inside its continuation's closure, before it suspends"
grep -n "    @inlinable public func sendAndWait(_ input: M.Input, cancellation: CallerCancellation) async throws -> M.Reply {\|                self.submit(input, caller: id)" Sources/SwiftStateTurns/TurnActor.swift
