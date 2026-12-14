#!/usr/bin/env bash
# P5 (rev 1): the B2 inventory's A-table at the checked-out main: for each row, the code that
# says whether it runs on the adapter's core, is in flight, or is still actor code.
set -euo pipefail
T=Sources/SwiftStateTreeTransport
TA=$T/TransportAdapter.swift
FL=$T/TransportAdapter+Flows.swift
echo "== the adapter core's flows (A1-A10, A24, A25 done; A11's chain on the core, its sleep not)"
grep -n "static func \(repair\|lagSync\|flipTimeout\|disconnect\|register\|joinEnd\|joinStart\)(" "$FL"
grep -n "case lane(UInt64)\|case membershipTeardown" $T/AdapterMachine.swift
echo "== the membership queue is gone (A1): enqueueMembership / membershipTurn hits"
grep -c "enqueueMembership\|membershipTurn" "$TA" || true
echo "== A11: the flip timeout's sleep is still a Task that submits the chain (B3-3d, #1428)"
grep -n "waiter.timeout = Task\|await adapter.runFlipTimeout(sessionID: sessionID, ticket: ticket)" "$TA"
echo "== A13: onConnect writes by ID (owned by #652's plan)"
grep -n "        sessionToClient\[sessionID\] = clientID$" $T/MembershipCoordinator.swift
echo "== A15/A16: the inbound drain is still a Task with a ticket"
d=$(grep -n "    private func startInboundDrain" "$TA" | cut -d: -f1)
grep -n "    private func startInboundDrain" "$TA"
awk -v s="$d" 'NR>s && NR<s+12 && /let task = Task \{/ { print NR": "$0 }' "$TA"
echo "== A17: routing from actor code, stamped"
grep -n "await routingTable.route(transportMsg, from: sessionID, admittedAs: admitted, to: self)" "$TA"
echo "== A18: the action answers' ticket, and the client event's error reply"
grep -n "private var actionResponseTickets\|await holds.at(.clientEventErrorReply)" "$TA"
echo "== A20: the legacy join is gone (#1487): enableLegacyJoin hits"
grep -c "enableLegacyJoin" "$TA" || true
echo "== A21-A23: the not-in-turn initial sync is deprecated, its callers (#1333 removes them)"
grep -rn "syncStateForNewPlayerNotInTurn(" Sources | grep -v "func syncStateForNewPlayerNotInTurn"
echo "== A26/A27: the writer is a locked FIFO class; closes after the decision are Tasks that call the transport only"
grep -n "^final class OutboundWriter" $T/OutboundWriter.swift
grep -n "            await transport.closeSession(sessionID, with: close, generation: generation)" "$TA"
echo "== A28: the writer-drain wait is a keeper-core worker (the sync follow-up), not adapter actor code"
grep -n "            case .writerDrain:" Sources/SwiftStateTree/Runtime/LiveLandTurns.swift
echo "== A29: the debug freeze's settle Task and auto-resume Task with tickets"
grep -n "debugFreezeState.settleTask = Task\|debugFreezeState.autoResumeTask = Task\|private var debugFreezeTickets" "$TA"
echo "== A30: the land failure's closes, from the keeper's port call (actor code)"
grep -n "    public func landDidFail(_ failure: LandFailure) async\|        await closeSessionsForLandFailure(failure)" $T/TransportAdapter+LandKeeperTransport.swift
grep -n "    func closeSessionsForLandFailure(_ failure: LandFailure) async" "$TA"
echo "== A32: the land's destruction: writer finish, then the callback, once"
grep -n "    public func onLandDestroyed() async" $T/TransportAdapter+LandKeeperTransport.swift
