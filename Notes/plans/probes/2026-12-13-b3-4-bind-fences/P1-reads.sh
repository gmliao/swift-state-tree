#!/usr/bin/env bash
# B3-4 plan, probe P1: code readings at a fixed main commit, git grep only, no build.
# Usage: bash P1-reads.sh [commit]  (default: the commit the plan read)
set -euo pipefail
C="${1:-892c7d837}"
g() { git grep -n "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220; }
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## R1 a registration's bind is a fenced act from a worker, outside the model's turns (no mailbox take)"
g 'let undo = await worker.interimAct' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
g 'An interim exception (#1427): a fenced act runs host code from a worker' Sources/SwiftStateTurns/Flow.swift
echo "## R2 handleDisconnection removes the queue and the player mappings, then awaits onDisconnect"
g 'sessionQueues.removeValue(forKey: sessionID)' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'playerSessions\[playerID\]?.remove(sessionID)' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'await delegate?.onDisconnect(sessionID: sessionID, clientID: clientID)' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "## R3 the mapping: inserted flag, undo by (player, session, generation)"
g 'let inserted = playerSessions\[playerID, default: \[\]\].insert' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'guard sessionQueues\[sessionID\]?.generation == connectionGeneration else { return }' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
g 'mappedGeneration = mapping.flatMap' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "## R4 connection generations are one counter per transport"
g 'lastConnectionGeneration' Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "## R5 registerBind refuses connectionNotLive only on the transport's own answer"
g 'plan.transportAsked && plan.acceptedByTransport == nil && plan.acceptedGeneration != nil' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## R6 the join end's transport link and bind (same window as the registration)"
g 'let mapping = await webSocketTransport.mapSession' Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
g 'func joinEndBind' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## R7 a mail post schedules a wake Task; the next step of another core can run first"
g 'if needsWake { Task { await self.ownJob(.edgeWake) } }' Sources/SwiftStateTurns/TurnActor.swift
echo "## R8 the in-turn sync phase runs in the keeper's step through assumeIsolated (not an adapter step)"
g 'public nonisolated func runSyncPhaseInTurn' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
g 'func runSyncPhaseInTurnIsolated' Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "## R9 the in-step admission writes the joining record, which owns OnJoin's targeted events"
g 'adapter.admitJoiningSessionIsolated' Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
g 'joiningSessions\[sessionID\] = joining' Sources/SwiftStateTreeTransport/TransportAdapter.swift
g 'guard !isJoiningInTurn(sessionID) else' Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
g 'recordSyncStream(behavior, side, answer.syncStreamDrafts)' Sources/SwiftStateTree/Runtime/KeeperJoinFlow.swift
echo "## R10 TransportDelegate's requirements (a new one needs a default, #240)"
g 'func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async$' Sources/SwiftStateTreeTransport/Transport.swift
g 'func onDisconnect(sessionID: SessionID, clientID: ClientID) async$' Sources/SwiftStateTreeTransport/Transport.swift
echo "## R11 the B3 plan's B3-4 list and the B3-3d order"
g 'B3-4:\*\* the public changes' Notes/plans/2026-12-10-b3-membership-on-the-core.md
g '4. B3-4: the bind in the admission step.' Notes/plans/2026-12-13-b3-3d-one-join-chain.md
