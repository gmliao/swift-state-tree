#!/usr/bin/env bash
# P9 (rev 2): the inbound path M1 moves: the ingress, its ACK bypass, the two bounds and their
# overflow policies, the drain's start from the sync commit, the drain loop's replacement guard,
# the routing call that leaves the executor, and the teardown's drain half (Codex r1 S2, S3, M9).
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== the ingress and its ACK bypass"
grep -n "    func _onMessageImpl(_ message: Data, from sessionID: SessionID, ackChecked: Bool = false) async {\|            onSyncAck(seq, from: sessionID)" "$TA"
echo "== the two bounds' overflow policies: a joining session's join fails; a flipped one is closed"
grep -n "            failInTurnJoin(sessionID: sessionID, reason: .inboundOverflow)\|            inboundOverflowClosures += 1" "$TA"
echo "== the drain starts from the sync commit, after the flip element's enqueue"
grep -n "    private func commitSyncPhaseAfterCheck(\|                startInboundDrain(drain.sessionID, ticket: drain.ticket)" "$TA"
echo "== the drain loop's replacement guard (#1033) and the ticket check before each dispatch"
grep -n "            guard var drain = inboundAfterFlip\[sessionID\], drain.ticket == ticket else { return }\|            guard sessionTickets.isCurrent(drain.ticket) else {" "$TA"
echo "== the routing call leaves the adapter's executor"
grep -n "            await routingTable.route(transportMsg, from: sessionID, admittedAs: admitted, to: self)" "$TA"
grep -n "func route(" Sources/SwiftStateTreeTransport/Pipeline/MessageRoutingTable.swift
echo "== the teardown's drain half (A31)"
grep -n "        inboundAfterFlip.removeAll()" "$TA"
echo "== the land failure's host branch (A30)"
grep -n "        if let landFailureHook, await landFailureHook() { return }" Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
echo "== the model read the ingress can use"
grep -n "        return core.read(body)" "$TA"
