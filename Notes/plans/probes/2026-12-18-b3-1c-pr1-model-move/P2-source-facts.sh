#!/usr/bin/env bash
# P2 (B3-1c PR 1 plan rev 0): source facts the plan's layout rests on, git grep at a named
# commit (no build). Usage, from the repository root: P2-source-facts.sh <main commit>
set -uo pipefail
M=${1:?main commit}
echo "# commit $(git rev-parse HEAD) · $(git --version)"
echo "== main $M"
echo "== (a) the ID types: none is Comparable"
git grep -n 'public struct SessionID\|public struct PlayerID\|public struct ClientID' "$M" -- Sources/SwiftStateTree
git grep -n 'extension \(SessionID\|PlayerID\|ClientID\): *Comparable' "$M" -- Sources || echo "(no Comparable conformance)"
echo "== (b) SortedMap: @PlainData, Key: Comparable; production users outside its file; a SortedSet type"
git grep -n -B1 'public struct SortedMap' "$M" -- Sources/SwiftStateTurns/SortedMap.swift
git grep -n 'SortedMap<' "$M" -- Sources ':!Sources/SwiftStateTurns/SortedMap.swift' || echo "(no SortedMap user outside its file)"
git grep -n 'struct SortedSet' "$M" -- Sources || echo "(no SortedSet type)"
echo "== (c) today's orders by rawValue on the adapter's paths"
# shellcheck disable=SC2016 # a literal $1 in the pattern
git grep -n 'rawValue < \$1.rawValue\|\.rawValue < ' "$M" -- Sources/SwiftStateTreeTransport
echo "== (d) the coordinator's eight maps and its change counter"
f=Sources/SwiftStateTreeTransport/MembershipCoordinator.swift
git show "$M:$f" | awk 'NR>=39 && NR<=57 { print NR": "$0 }'
echo "== (e) plain-data status of the types the move reads"
git grep -n -B1 'package struct JoinAttemptIdentity\|enum SenderTicket\|struct EndedSessionSet\|struct InTurnJoin\|struct JoiningSession\|struct JoinAttemptRecord\|struct PendingJoinStart\|package struct GenerationTable' "$M" -- Sources
echo "== (f) an interim act runs between steps: flowActIsolated reads the core and calls the body; no entry"
f=Sources/SwiftStateTurns/Flow.swift
s=$(git show "$M:$f" | grep -n 'package func flowActIsolated<T: Sendable>(_ seam: FlowSeam, stale: FlowStaleNote?, _ body' | cut -d: -f1)
git show "$M:$f" | awk -v s="$s" 'NR>=s && NR<=s+5 { print NR": "$0 }'
echo "== (g) the model's existing per-session tables (AdapterMachine), for the layout"
git grep -n 'package var .*SessionID' "$M" -- Sources/SwiftStateTreeTransport/AdapterMachine.swift
