#!/usr/bin/env bash
# B3-4 plan rev 2, probe P4: Codex's B5 (stop's stale-alive case, by host lifecycle) and B6 (a nil
# accepted generation that the transport maps), git grep only, no build.
# Usage: bash P4-rev2-reads.sh [commit]
set -euo pipefail
C="${1:-7ff9adb96}"
g() { git grep -n "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220; }
W=Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## B5a stop detaches every queue and closes it; it never calls handleDisconnection"
g 'package func stop(closingWith' $W
g 'sessionQueues.removeAll()' $W
g 'try? await queue.connection.close' $W
git show "$C:$W" | sed -n '/package func stop(closingWith/,/WebSocketTransport stopped/p' | grep -c 'handleDisconnection' || true
echo "## B5b a later handleDisconnection with no queue returns early only for a server-closed session, else reaches onDisconnect"
g 'serverClosedSessions.remove(sessionID) != nil' $W
g 'await delegate?.onDisconnect(sessionID: sessionID, clientID: clientID)' $W
echo "## B5c the NIO handler enqueues its own disconnect when the handler goes"
g 'await self.transport.handleDisconnection(sessionID: self.sessionID)' Sources/SwiftStateTreeNIO/WebSocketSessionHandler.swift
g 'enqueueDisconnect()' Sources/SwiftStateTreeNIO/WebSocketSessionHandler.swift
echo "## B5d the managed host's shutdown: leaves, destroy, end the abandoned lands' sessions, then stop the transports"
g '// [3456]\. ' Sources/SwiftStateTreeNIO/NIOLandHost.swift
g 'endSessionTicketsForTeardown()' Sources/SwiftStateTreeNIO/NIOLandServer.swift
g 'endSessionTicketsForTeardown()' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
g 'public func onLandDestroyed()' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
g 'await transport.stop(closingWith: .goingAway)' Sources/SwiftStateTreeNIO/NIOLandServer.swift
echo "## B5e the bind checks its ticket first: an ended ticket refuses before any write"
g 'guard let pending = pendingRegistrations\[plan.key\], var ticket = sessionTickets.resolve' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## B6 a nil accepted generation maps the live connection; the plan carries the transport's answer"
g 'if let connectionGeneration, queue.generation != connectionGeneration { return nil }' $W
g 'answered.acceptedByTransport = mapping?.generation' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
g 'plan.transportAsked && plan.acceptedByTransport == nil && plan.acceptedGeneration != nil' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'connectionGeneration: UInt64? = nil' Sources/SwiftStateTreeTransport/TransportAdapter+Membership.swift
