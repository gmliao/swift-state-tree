#!/usr/bin/env bash
# P1: the pending sequence's consumer today, and the core's request lifetimes (Codex r1 on
# #1531: M3 exactly-once, M4 intake and answer lifetimes, S1 what an intake waits on).
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
KO=Sources/SwiftStateTree/Runtime/KeeperOwner.swift
echo "== today: a pending job's task is started even when the session ended during the submit, then cancelled"
grep -n "    private func trackActionResponse(\|        guard actionResponseTickets.isCurrent(ticket) else {\|            task.cancel()" "$TA"
echo "== today: the disconnect cancels the tasks; the task still reads the slot"
grep -n "        // cancels its job (its caller stopped waiting); the task still reads the job's slot.\|        actionResponseTasks.removeValue(forKey: sessionID)?.values.forEach { \$0.cancel() }" "$TA"
echo "== the keeper's read: ignoresCancel, and the caller's cancel cancels the job"
grep -n "    func awaitActionResult(sequence: Int64) async throws -> InputOutcome {\|            try await callNoted(.awaitActionResult(sequence: sequence), cancellation: .ignoresCancel)\|            box?.callerCancelled.set()" "$KO"
echo "== the intake waits on initialization, and a tickless land's input turn"
grep -n "    private func submit(_ envelope: ActionEnvelope, _ caller: KeeperCaller, enforcingLimits: Bool) async throws -> ActionSubmission {\|        try await ensureInitialized()\|        let cancelled = Task.isCancelled" "$KO"
echo "== the core: an abandoned request's work is cancelled; run is untracked and never cancelled"
grep -n "    /// A tracked request's work (\`Turn.request\`) is cancelled when its request is abandoned (a" Sources/SwiftStateTurns/TurnActor.swift
grep -n "    /// Untracked work: nothing owns it and nothing cancels it. Its result comes back as a\|    @inlinable public mutating func run(_ effect: M.Effect) {" Sources/SwiftStateTurns/Turn.swift
echo "== the adapter's late results"
grep -n "    package mutating func handleLateResult(_ input: Input, _ turn: inout Turn<AdapterMachine>) {" Sources/SwiftStateTreeTransport/AdapterMachine.swift
echo "== the row M2 extends"
grep -n "    func disconnectDuringSubmitReturn() async throws {\|        #expect(await f.keeper.actionJobCountsForTesting() == (jobs: 0, slots: 0, started: 1))" Tests/SwiftStateTreeTransportTests/TransportAdapterActionJobTests.swift
