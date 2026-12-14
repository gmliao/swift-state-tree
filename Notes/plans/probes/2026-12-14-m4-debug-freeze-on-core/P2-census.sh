#!/usr/bin/env bash
# P2 for the M4 plan: the reachability census of the adapter's debug freeze, before any row.
# Each entry, each state field and its writers, the in-step reads, and the paths that don't exist.
set -euo pipefail
TA=Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== the freeze's state: one struct and one ticket table on the actor"
grep -n "    var debugFreezeState = DebugFreezeState()\|    let debugFreezeTickets = GenerationTable<DebugFreezeKey>()\|    var debugFreezeTickets = GenerationTable<DebugFreezeKey>()" "$TA" || true
grep -n "^    var \|^        var \|^    let " Sources/SwiftStateTreeTransport/DebugFreeze.swift | sed -n '1,40p'
echo "== the public entries and their production callers (LandKeeper.swift:1467 is the keeper's own isDebugFrozen, not the adapter's)"
for s in "debugFreeze()" "debugProjection(playerID" "debugResume(freezeToken" "isDebugFrozen()" "setDebugFreezeAutoResumeTimeout(" "setDebugFreezeSettleDeadline("; do
  echo "-- $s"
  grep -rn --include="*.swift" -F "$s" Sources Examples | grep -v "///\|// " | grep -v "func " || echo "   (no production caller)"
  echo "   test files: $(grep -rln --include="*.swift" -F "$s" Tests | wc -l | tr -d ' ')"
done
echo "== the writers of each field (line: field)"
# Assignments only: `=` not followed by `=`, and the compound ones (Codex S1 on #1565: `==` excluded).
grep -nE "debugFreezeState\.[a-zA-Z]+(\??\.[a-zA-Z]+)? *(=[^=]|\+=|-=|&\+=)" "$TA" | sed -E 's/^([0-9]+):.*debugFreezeState\.([a-zA-Z]+).*/\1: \2/'
echo "== test readers of the actor's freeze state (Codex S1 on #1565)"
grep -rn --include="*.swift" "debugFreezeState\." Tests | sed -E 's/^([^:]+):([0-9]+):.*debugFreezeState\.([a-zA-Z]+).*/\1:\2: \3/'
echo "== the ticket's issue, checks and end"
grep -n "debugFreezeTickets\.\(issue\|isCurrent\|ifCurrent\|end\)" "$TA" | sed -E 's/^([0-9]+):.*debugFreezeTickets\.([a-zA-Z]+).*/\1: \2/'
echo "== the two Tasks the actor keeps (settle, auto-resume)"
grep -n "debugFreezeState.settleTask = Task\|debugFreezeState.autoResumeTask = Task" "$TA"
echo "== the in-step reads: called from the keeper's sync and settle port calls"
grep -n "        if debugDeferSyncIfFrozen() { return .skipped }\|        guard debugIsCurrent(settle.generation) else { return .refused(.notCurrent) }" "$TA"
grep -n "    public nonisolated func runSyncPhaseInTurn<S: StateNodeProtocol>(\|    package nonisolated func runSettlePhaseInTurn<S: StateNodeProtocol>(" Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
echo "== a flow worker's act runs in the core's segment, and the sync calls come from one"
grep -n "    /// segment; its value comes back. \`nil\`: refused, and \`body\` didn't run. The contract on" Sources/SwiftStateTurns/Flow.swift
grep -n "await worker.interimAct { access in _ = access.syncTurnNow(reason: .behindCommitRepair, ticket: ticket) }\|await worker.interimAct { access in _ = access.syncTurnNow(reason: .lagTimer, ticket: ticket) }" Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift
echo "== a query is refused (and ends the land) from inside a step or a read"
grep -n "        case .query: stops = core.isStepping || core.isReading" "$TA"
echo "== the holds the freeze awaits"
grep -n "await holds.at(.settleBeforeCommit)\|await holds.at(.settleBeforePublish)\|await holds.at(.resumeAfterSync)\|await holds.at(.debugFreezeAutoResumeFired)\|await holds.at(.debugFreezeAutoResumeStale)" "$TA"
echo "== the adapter's core: no step ends .land, and nothing ends the core"
grep -n "turn.end(.land)\|turn.endAll()" Sources/SwiftStateTreeTransport/AdapterMachine*.swift || echo "   (none)"
echo "== the adapter's core takes a clock (tests drive timers with it)"
grep -n "        clock: any TurnClock = SystemTurnClock()" "$TA"
echo "== the keeper's half is on the keeper's core already (freezeStep, resumeStep)"
grep -n "    mutating func freezeStep(\|    mutating func resumeStep(" Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "== a reevaluation keeper takes no transport, so it runs no settle"
grep -n "a re-evaluation keeper takes no transport" Sources/SwiftStateTree/Runtime/LandKeeper.swift
