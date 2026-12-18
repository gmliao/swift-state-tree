#!/usr/bin/env bash
# P1 (B3-1c PR 3 plan): a read-only census of the join start's sites at main, and of 0b's
# command surface at its PR head, with git grep. No build.
# Usage: P1-join-start-sites.sh [main commit] [0b commit]
set -euo pipefail
R="${1:-66b52bfec}"
B="${2:-129e13ed3}"
cd "$(git rev-parse --show-toplevel)"
echo "# commit $(git rev-parse "$R") · git grep, no build (main; 0b at $(git rev-parse "$B"))"
g() { local c="$1"; shift; local pat="$1"; shift; git grep -n -E "$pat" "$c" -- "$@" | sed "s/^${c}://" | cut -c1-190; }
TA=Sources/SwiftStateTreeTransport
echo "## (a) the flow: lane links, run (commit), start (prepare + worker: entry hold, mapSession, act, undo)"
g "$R" 'static func joinStart\(|\.validate\("run"|\.prepare\("start"|holds\.at\(\.join(StartEntry|MapRequested|MapAnswered)\)|mapSession\(item|interimAct\(\{ access in access\.joinStartAct|unregisterSession\(item' $TA/TransportAdapter+Flows.swift
echo "## (b) admitJoin: the rendezvous table, the early isEnded refusal, the reads after sendAndWait"
g "$R" 'pendingJoinStarts\[key\] = PendingJoinStart|defer \{ pendingJoinStarts\.removeValue|if attemptEnd\.isEnded \{|recordMembershipItemKey|let started = pendingJoinStarts\[key\]|if let refusal = started\?\.refusal|started\?\.refusedByCheck != true|return try await completion\.value' $TA/TransportAdapter.swift
echo "## (c) the act's checks in order (makeJoinStart), each with its counter or refusal"
g "$R" 'attemptEnd\?\.isEnded == true|let endedDirectStart|joinStartsUnmapped \+= 1|known != connectionGeneration|staleJoinAttempt\(joinAttempt|if joinAttempts\[sessionID\] != nil|bound != PlayerID|refusal = JoinError\.alreadyJoined|guard let credit = reserveMail\(\)|refusal = TurnError\.queueFull|advance\(to: \.keeperStarted\)|memberJoinAttempts\[sessionID\] = joinAttempt|let handle = keeper\.makeJoin|joinAttempts\[sessionID\] = record|pendingJoinStarts\[key\]\?\.completion = completion' $TA/TransportAdapter.swift
echo "## (d) the answer today: a credited post from the completion task, the decision's flush, the owed calls"
g "$R" 'func awaitJoinAnswer|credit\.post\(\.joinAnswered|case joinAnswered\(JoinAnswer\)|func runJoinAnswerOwed|joinAnswerOwedInFlight \+= 1|joinAnswerPostOwed \+= 1|commitMapping\(plan\.sessionID|unregisterSession\(plan\.sessionID' $TA
echo "## (e) the mapping today: two phases (hold, then commit or undo) on WebSocketTransport"
g "$R" 'func mapSession\(|func commitMapping\(|func unregisterSession\(_ sessionID: SessionID, for playerID: PlayerID, owner|func registerSession\(_ sessionID: SessionID, for playerID: PlayerID, connectionGeneration|func isLiveConnection' $TA/WebSocketTransport.swift $TA/Transport.swift
echo "## (f) the keeper's join: nonisolated makeJoin"
g "$R" 'package nonisolated func makeJoin\(' Sources/SwiftStateTree/Runtime/LandKeeper.swift
echo "## (g) host work by identity (#1692)"
g "$R" 'package (final class|struct) HostWork' Sources/SwiftStateTurns/HostWork.swift
echo "## (h) 0b: the adapter's Owed, runOwed's mapping arm, enqueueMapping's result, the waiter split"
g "$B" 'case registerMapping\(|case supersedeClose\(|case registerMappingForHarness|package func runOwed|outboundWriter\.enqueueMapping\(session|func enqueueMapping\(|return \.droppedAfterFinish|func prepare\(_ outcome: Result<Void, JoinFlipError>\)' $TA
echo "## (i) pins: interimAct sites, and the start link's LinkWorkerAwaitLint entries"
echo "interimAct sites in $TA at main: $(git grep -c -E '\.interimAct[[:space:]]*[({]' "$R" -- $TA | awk -F: '{s+=$NF} END {print s}')"
g "$R" 'link: "start"' Tests/SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests.swift
echo "## (j) test users of the seams PR 3 moves"
for s in joinStartEntry joinMapRequested joinMapAnswered pendingChainRendezvousCountForTesting joinAnswerOwedInFlight; do
  echo "$s: $(git grep -l "$s" "$R" -- Tests | wc -l | tr -d ' ') test files, $(git grep -c "$s" "$R" -- Tests | awk -F: '{s+=$NF} END {print s+0}') uses"
done
