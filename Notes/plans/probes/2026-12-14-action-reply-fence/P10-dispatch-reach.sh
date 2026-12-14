#!/usr/bin/env bash
# P10 (rev 2.1): a flow worker can't reach the adapter; perform runs the adapter's effects and
# routes a link's result by its seam; send's contract; today's ticket check and dispatch start
# share one segment (Review on rev 2).
set -euo pipefail
T=Sources/SwiftStateTreeTransport
TA=$T/TransportAdapter.swift
echo "== the flows are built with the keeper and transport ports only"
grep -n "    init(followUpDelay: Duration, keeper: any AdapterKeeperPort, transport: any Transport) {" $T/TransportAdapter+Flows.swift
echo "== perform: the adapter's effects, a link's result routed back by its seam"
grep -n "    @concurrent package nonisolated func perform(_ effect: AdapterMachine.Effect) async -> AdapterMachine.Input? {\|        case .flow(let seam, let call): .result(seam, await flowRun(seam, call, behavior: flowBehavior))" $T/TransportAdapter+TurnActor.swift
grep -n "    package enum Effect: Sendable {" $T/AdapterMachine.swift
echo "== send's contract"
grep -n "    /// Submits \`input\`. Steps now when the core is idle; queued when a step or batch runs." Sources/SwiftStateTurns/TurnActor.swift
echo "== today: the drain's ticket check, then the dispatch, in one segment; dispatchInbound has no check"
grep -n "            guard sessionTickets.isCurrent(drain.ticket) else {\|            await dispatchInbound(frame, from: sessionID)\|    private func dispatchInbound(_ message: Data, from sessionID: SessionID) async {" "$TA"
