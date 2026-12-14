#!/usr/bin/env bash
# P6 (rev 1): per-connection order today (NIO's chain awaits each frame's handling before the
# next), and the awaits an action and an event take today on the adapter.
set -euo pipefail
echo "== NIO's per-connection chain: each operation awaits the previous one"
grep -n "await previous?.value\|await operation()" Sources/SwiftStateTreeNIO/InboundTaskChain.swift
grep -n "await self.transport.handleIncomingMessage(" Sources/SwiftStateTreeNIO/WebSocketSessionHandler.swift
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== an action's awaits on the adapter before its handler returns (the completed path)"
grep -n "switch try await keeper.submitAction(\|            await recordProfiling(startTime: handleStart, operation: .handle)" "$TA"
echo "== an event's submit"
grep -n "                        try await keeper.handleClientEvent(\|                        await holds.at(.clientEventErrorReply)" "$TA"
