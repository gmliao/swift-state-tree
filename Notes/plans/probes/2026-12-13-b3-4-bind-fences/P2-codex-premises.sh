#!/usr/bin/env bash
# B3-4 plan rev 1, probe P2: the premises of Codex's round on rev 0.1, git grep only, no build.
# Usage: bash P2-codex-premises.sh [commit]
set -euo pipefail
C="${1:-892c7d837}"
g() { git grep -n "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220; }
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## M1 stop clears the queues and the mappings in bulk, before awaiting each close"
g 'sessionQueues.removeAll()' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'playerSessions.removeAll()' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'try? await queue.connection.close' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'stop(closingWith' Sources/SwiftStateTreeNIO/NIOLandServer.swift
echo "## M2 the binds reach the transport as a cast; a protocol default would answer for a non-witness"
g 'transport as? WebSocketTransport' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "## M4 the public registerSession wrapper keeps only the generation"
g 'mapSession(sessionID, for: playerID, connectionGeneration: connectionGeneration)?.generation' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "## M5 an immediate send stamps by the coordinator's session membership; no stamp, no send"
g 'func currentMembershipStamp(for sessionID: SessionID)' Sources/SwiftStateTreeTransport/MembershipCoordinator.swift
g 'currentMembershipStamp(for' Sources/SwiftStateTreeTransport/TransportAdapter.swift Sources/SwiftStateTreeTransport/Pipeline
g 'let outcome = enqueueEventSynchronously(item.event, to: item.target' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'membershipCoordinator.sessionIDs(for: playerID)' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## M6 the join end checks the admitted ticket before its bind; the admission issues the session ticket"
g 'admittedTicket(for' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'let ticket = sessionTickets.issue(SessionLifeKey(sessionID))' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## M7 the supersede ends the old session's lag through an adapter-core query from the keeper's step"
g '_ = lagQuery("endSyncLag", .lagEnd(old))' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'case .query: stops = core.isStepping || core.isReading' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## S1 the router's disconnect forwards from a Task"
g 'await adapter.onDisconnect(sessionID: sessionID, clientID: clientID, generation: generation)' Sources/SwiftStateTreeTransport/LandRouter.swift
echo "## S3 the keeper's kick retires the old session in its step, before the admission"
g 'func retireSessionIsolated' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'port.admitJoiningSessionInStep' Sources/SwiftStateTree/Runtime/KeeperJoinFlow.swift
echo "## S4 the joining record's consumed flag is the keeper's acknowledgement today"
g 'func noteJoinInputsConsumedIsolated' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## R8 correction: a full sync reaches applySyncLag, an adapter-core query"
g 'func applySyncLag' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'applySyncLag(' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## Nit: the join end's transport link already has a hold"
g 'registrationTransportAnswered' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
