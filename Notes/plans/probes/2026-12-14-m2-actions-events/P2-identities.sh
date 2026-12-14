#!/usr/bin/env bash
# P2: the identities an answer and an event's error reply are checked against, and where a
# connection generation is known (Codex r1 on #1531: M5, M6).
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== the frame's membership stamp, checked when the routed frame reaches the adapter"
grep -n "    func handlePlayerMessage(_ message: TransportMessage, from sessionID: SessionID, admittedAs admitted: InboundSender?) async {\|              membershipCoordinator.currentMembershipStamp(for: sessionID) == admitted.stamp else {" "$TA"
echo "== the keeper's intake checks the sender ticket (#1055)"
grep -n "                ticket: senderTicket" "$TA"
echo "== the event's error reply: the membership stamp re-read after the await (#1039)"
grep -n "                        guard membershipCoordinator.currentMembershipStamp(for: sessionID) == admitted.stamp else {" "$TA"
echo "== the action answer: today's ticket, per SessionID"
grep -n "        let ticket = actionResponseTickets.ticket(for: ActionResponseKey(sessionID)) ?? actionResponseTickets.issue(ActionResponseKey(sessionID))" "$TA"
echo "== the outbound frame is stamped with the current generation at enqueue"
grep -n "        SessionFrame(data: data, sessionID: sessionID, connectionGeneration: connectionGenerations\[sessionID\], kind: kind)" Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
echo "== the transport drops a frame stamped for another connection"
grep -n "            if let generation = frame.connectionGeneration, generation != queue.generation {" Sources/SwiftStateTreeTransport/WebSocketTransport.swift
echo "== the inbound delegate call carries no generation"
grep -n "    public func onMessage(_ message: Data, from sessionID: SessionID) async {" Sources/SwiftStateTreeTransport/TransportAdapter+MessageHandling.swift
echo "== where the adapter records a connection's generation"
grep -n "connectionGenerations\[sessionID\] = " "$TA"
