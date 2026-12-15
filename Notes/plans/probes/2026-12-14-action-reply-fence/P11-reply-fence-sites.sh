#!/usr/bin/env bash
# P11 (rev 3, M2): every writer and reader of the action reply's fence, `actionResponseTickets`,
# and the rows that pin it. Source locations only.
set -euo pipefail
T=Sources/SwiftStateTreeTransport
TA=$T/TransportAdapter.swift
echo "== the table and the pending tasks"
grep -n "    private var actionResponseTasks: \[SessionID: \[Int64: Task<Void, Never>\]\] = \[:\]\|    private var actionResponseTickets = GenerationTable<ActionResponseKey>()" "$TA"
echo "== issued: per request, reusing the session's live ticket"
grep -n "        let ticket = actionResponseTickets.ticket(for: ActionResponseKey(sessionID)) ?? actionResponseTickets.issue(ActionResponseKey(sessionID))" "$TA"
echo "== ended: the session's end (disconnect), with the tasks cancelled"
grep -n "        actionResponseTickets.end(ActionResponseKey(sessionID))\|        actionResponseTasks.removeValue(forKey: sessionID)?.values.forEach { \$0.cancel() }\|    private func endSessionOwnState(_ sessionID: SessionID) {" "$TA"
echo "== who calls endSessionOwnState"
grep -n "endSessionOwnState(" "$TA" $T/*.swift | grep -v "private func endSessionOwnState" | sort -u
echo "== checked: the task's registration, the answer after its hold, each send in its own segment"
grep -n "        guard actionResponseTickets.isCurrent(ticket) else {\|        guard actionResponseTickets.isCurrent(ticket) else { return }\|        await holds.at(.actionResponse)\|            let sent: Void? = actionResponseTickets.ifCurrent(ticket) { _ in" "$TA"
echo "== the pending answer's task: awaits the keeper's slot, then hops back"
grep -n "                outcome = .success(try await keeper.awaitActionResult(sequence: sequence))\|            await self?.finishActionResponse(" "$TA"
echo "== the rows that pin it"
grep -n "    @Test(\"An old connection's pending answer, held until the SessionID reconnected with a new pending action, is dropped\")\|    @Test(\"An ACK or an intake error held on its way back from the keeper across a disconnect and a reconnect is dropped\", arguments: \[false, true\])\|    @Test(\"A disconnect while submitAction returns a pending job: no task is tracked, nothing is sent, the slot is read\")\|    @Test(\"A disconnect with held actions: nothing is sent to the session, no task stays tracked, the keeper's slots are read\")" Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
