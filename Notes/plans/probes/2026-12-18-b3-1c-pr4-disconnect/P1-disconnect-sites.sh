#!/usr/bin/env bash
# P1 (B3-1c PR 4 plan): a read-only census of the disconnect's sites at main, with git grep.
# No build. Usage: P1-disconnect-sites.sh [commit]
set -euo pipefail
R="${1:-66b52bfec}"
cd "$(git rev-parse --show-toplevel)"
echo "# commit $(git rev-parse "$R") · git grep, no build"
g() { git grep -n -E "$1" "$R" -- "${@:2}" | sed "s/^${R}://" | cut -c1-190; }
TA=Sources/SwiftStateTreeTransport
echo "## (a) the flow: lane links, detach (prepare + act), keeperLeave (commit, worker: keeper leave, act)"
g 'static func disconnect\(|\.prepare\("detach"|holds\.at\(\.disconnectBeforeDetach\)|access\.disconnectDetach|\.prepare\("keeperLeave"|TransportAdapter\.keeperLeave\(plan|access\.disconnectClear' $TA/TransportAdapter+Flows.swift
echo "## (b) the caller and the acts"
g 'func _onDisconnectImpl|sendAndWait\(\.disconnect\(item\)|func disconnectDetach|func endSessionOwnState|func keeperLeave\(_ plan|func disconnectClear|func clearPlayerStateIfLastSession' $TA/TransportAdapter.swift
echo "## (c) detach's guards and writes (in endSessionOwnState and around it)"
g 'current != generation \{ return none \}|record\.isLive \? generation|incrementDisconnects|record\.left = true|record\.handle\?\.cancel\(\)|admittedTicket\(for: sessionID\)|connectionGenerations\.removeValue\(forKey: sessionID\)|endedSessions\.insert\(sessionID\)|memberJoinAttempts\.removeValue\(forKey: sessionID\)|routerAnswerOwed\.removeValue\(forKey: sessionID\)|reason: \.disconnected, removeRecord: true|currentPlayerEventCount|invalidateMembership\(sessionID|unregisterSession\(sessionID: sessionID\)|endInboundQueue\(sessionID\)|inboundClosedSessions\.remove\(sessionID\)|sessionTickets\.end\(SessionLifeKey\(sessionID\)\)|lagQuery\("endSyncLag"|lagQuery\("endActions"' $TA/TransportAdapter.swift
echo "## (d) the session's ends on the core: inbound, lag, actions (Turn needed only for actions)"
g 'mutating func endInboundQueue|mutating func endActions|actions\[id\]\?\.connectionEnded = true|turn\.end\(\.action|connectionEnded == true \{ retireAction|var connectionEnded' $TA/AdapterMachine+Inbound.swift $TA/AdapterMachine+Actions.swift
g 'case lagEnd\(SessionID\)|case actionsEnd\(SessionID\)' $TA/AdapterMachine.swift
echo "## (e) the lanes: owner type, release at an exit, the handoff, the prune, the epoch"
g 'struct MembershipLane|var owner: UInt64\?|func ownsLanes|func releaseMembershipLane|func drainLanes|func checkLanesDrained|func pruneMembershipInstances|func endMembershipEpoch' $TA/AdapterMachine+Membership.swift
g 'releaseMembershipLane\(hold, of: item\)' $TA/AdapterMachine.swift
echo "## (f) the leave plan and the keeper port's leaves"
g 'package struct LeavePlan|var droppedPlayerEvents' $TA/AdapterMachine+Membership.swift
g 'func leaveEntry\(|func leaveEntryOrIdentity\(|func leave\(playerID' Sources/SwiftStateTree/Runtime/AdapterKeeperPort.swift
echo "## (g) the waiter resolve on a disconnect (cancel send today; 0b's prepare/notify)"
g 'removeValue\(forKey: sessionID\)\?\.resolve\(\.failure\(\.disconnected\)' $TA/TransportAdapter.swift
echo "## (h) pins: interimAct sites, and the detach/keeperLeave/queued lint entries"
echo "interimAct sites in $TA at main: $(git grep -c -E '\.interimAct[[:space:]]*[({]' "$R" -- $TA | awk -F: '{s+=$NF} END {print s}')"
g 'link: "(detach|keeperLeave|queued)"' Tests/SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests.swift
echo "## (i) test users of the seams PR 4 moves (K5, K6)"
for s in disconnectBeforeDetach 'holds.at(.membershipQueued' membershipQueued; do
  echo "$s: $(git grep -l -F "$s" "$R" -- Tests | wc -l | tr -d ' ') test files, $(git grep -c -F "$s" "$R" -- Tests | awk -F: '{s+=$NF} END {print s+0}') uses"
done
g 'case disconnectBeforeDetach|case membershipQueued' $TA/TransportAdapter.swift
echo "## (j) the callers that await onDisconnect, and what each does after it returns"
g 'adapter\.onDisconnect\(|delegate\?\.onDisconnect\(|await _onDisconnectImpl' Sources
g 'disconnectForwardsInFlight \+= 1|leaveFinished\(\)$|holds\.at\(\.disconnectForwarded\)' $TA/LandRouter.swift
echo "tests calling onDisconnect: $(git grep -c 'onDisconnect(' "$R" -- Tests | awk -F: '{s+=$NF} END {print s}') calls in $(git grep -l 'onDisconnect(' "$R" -- Tests | wc -l | tr -d ' ') files"
echo "## (k) LinkWorkerAwaitLint entries by PR, and the ActFreezeLint pin"
git show "$R:Tests/SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests.swift" | grep -o 'removedBy: "B3-1c PR [0-9][^"]*"' | sort | uniq -c
g 'ActFreezeLint\.callSites\(in: fixture\) ==|ActFreezeLint.*== [0-9]' Tests/SwiftStateTurnsMacrosTests/ActFreezeLintTests.swift
