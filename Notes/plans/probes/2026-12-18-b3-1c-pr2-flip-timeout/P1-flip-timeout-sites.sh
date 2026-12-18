#!/usr/bin/env bash
# P1 (B3-1c PR 2 plan): a read-only census of the sites the flip timeout's conversion touches,
# with git grep at a fixed commit. No build. Usage: P1-flip-timeout-sites.sh [commit]
set -euo pipefail
R="${1:-930ba822b}"
cd "$(git rev-parse --show-toplevel)"
echo "# commit $(git rev-parse "$R") · git grep, no build"
g() { git grep -n -E "$1" "$R" -- "${@:2}" | sed "s/^${R}://" | cut -c1-200; }
TA=Sources/SwiftStateTreeTransport
echo "## (a) the flow's definition: lane links, run (commit), timeout (prepare + worker act)"
g 'static func flipTimeout\(|\.validate\("run"|\.prepare\("timeout"|access\.flipTimeoutAct' $TA/TransportAdapter+Flows.swift
echo "## (b) the chain's start and its rendezvous table (G2)"
g 'func startFlipTimeout|func runFlipTimeout|pendingFlipTimeouts|nextFlipTimeoutKey|struct PendingFlipTimeout|item\.flipTimeout = true|item\.key = key' $TA
echo "## (c) the act and the re-check (E1, E2), and the shared failure helper with its callers"
g 'func flipTimeoutAct|func timeOutJoin|joiningSessions\[sessionID\]\?\.ticket == ticket|failInTurnJoin\(' $TA
echo "## (d) the waiter: resolve's core send (G1) and every caller of resolve"
g 'func resolve\(_ outcome|coreSend\("cancelFlipTimeout"|\.resolve\(\.(failure|success)' $TA
echo "## (e) what a failed mark does to later events and frames (no hold, no defer)"
g 'func holdsEvents|return !inTurn\.failed|deferInbound\(message, from: sessionID, joinFailed|guard !joinFailed' $TA
echo "## (f) the item: plain, its flipTimeout flag and key; the ticket type"
git grep -n -B1 -E 'package struct MembershipItem' "$R" -- $TA/AdapterMachine+Membership.swift | sed "s/^${R}[:-]//"; g 'var flipTimeout|var key: UInt64' $TA/AdapterMachine+Membership.swift
g 'typealias SessionTicket' $TA
echo "## (g) the core timer and the emit that starts the chain (G4)"
g 'case armFlipTimeout|case cancelFlipTimeout|case flipTimeoutDue|\.flipTimeoutDue\(' $TA
echo "## (h) pins: interimAct sites (ActFreezeLint) and the timeout's LinkWorkerAwaitLint entry"
echo "interimAct sites in Sources/SwiftStateTreeTransport: $(git grep -c -E '\.interimAct[[:space:]]*[({]' "$R" -- $TA | awk -F: '{s+=$NF} END {print s}')"
g 'link: "timeout"' Tests/SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests.swift
echo "## (i) test users of the seams PR 2 changes"
for s in flipTimeoutForTesting pendingChainRendezvousCountForTesting isJoinFailedForTesting; do
  echo "$s: $(git grep -l "$s" "$R" -- Tests | wc -l | tr -d ' ') test files, $(git grep -c "$s" "$R" -- Tests | awk -F: '{s+=$NF} END {print s+0}') uses"
done
