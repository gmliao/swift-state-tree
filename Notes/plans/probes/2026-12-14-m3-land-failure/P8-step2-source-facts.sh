#!/usr/bin/env bash
# P8 (M3 plan rev 2): the source facts step 2's shape rests on, read with git grep at a named
# commit (no build). Usage, from the repository root:
#   P8-step2-source-facts.sh <main commit> <0a head commit>
set -uo pipefail
M=${1:?main commit}; A=${2:?0a head commit}
show() { git show "$1:$2" | awk -v s="$3" -v e="$4" 'NR>=s && NR<=e { print NR": "$0 }'; }
echo "# commit $(git rev-parse HEAD) · $(git --version)"
echo "== main $M, 0a head $A"
echo "== (a) the keeper's caller: the drain flow's failureNotice prepare link, its run awaits the port; no commits: link; uncancellable"
git grep -n 'failureNotice\|landDidFail\|commits:\|uncancellable' "$M" -- Sources/SwiftStateTree/Runtime/KeeperDrainFlow.swift
echo "== (b) today's adapter call and the direct branch's body"
f=Sources/SwiftStateTreeTransport/TransportAdapter+LandKeeperTransport.swift
s=$(git show "$M:$f" | grep -n 'public func landDidFail' | cut -d: -f1); show "$M" "$f" "$s" $((s+3))
f=Sources/SwiftStateTreeTransport/TransportAdapter.swift
s=$(git show "$M:$f" | grep -n 'func closeSessionsForLandFailure' | cut -d: -f1); show "$M" "$f" "$s" $((s+29))
echo "== (c) hidden entries in the body: endInboundQueue is a core query (spec v6 §0's helper rule)"
s=$(git show "$M:$f" | grep -n 'private func endInboundQueue' | cut -d: -f1); show "$M" "$f" "$s" $((s+4))
s=$(git show "$M:$f" | grep -n 'func closeGeneration(of' | cut -d: -f1); show "$M" "$f" "$s" $((s+2))
echo "== (d) the .landFailureClose hold and its users"
git grep -n 'landFailureClose\b' "$M" -- Sources Tests
echo "== (e) 0a: query computes the answer, then the entry's end hands off (runOwed) before it returns"
t=Sources/SwiftStateTurns/TurnActor.swift
s=$(git show "$A:$t" | grep -n '@inlinable public func query(_ query: M.Query) -> M.Answer' | cut -d: -f1); show "$A" "$t" "$s" $((s+20))
s=$(git show "$A:$t" | grep -n 'func handOffOwed' | cut -d: -f1); show "$A" "$t" "$s" $((s+21))
echo "== (f) 0a C5 on the hook: may launch a task; never enters a core of its domain"
s=$(git show "$A:$t" | grep -n 'func runOwed(_ owed: \[M.Owed\])' | cut -d: -f1); show "$A" "$t" $((s-6)) "$s"
echo "== (g) M2 settled the pending sequence's consumer (action-reply-fence plan :205)"
git grep -n 'func abandonedBeforeTheLaunch\|A disconnect while submitAction returns a pending job' "$M" -- Tests
git grep -n 'actionAwait(id, context, sequence)\|connectionEnded == true { retireAction' "$M" -- Sources/SwiftStateTreeTransport/AdapterMachine+Actions.swift
echo "== (h) the model already keys plain data by SessionID (a close plan of SessionID and UInt64? is plain)"
git grep -n 'inboundQueues\[\|var inboundQueues' "$M" -- Sources/SwiftStateTreeTransport/AdapterMachine+Inbound.swift | sed -n 1,3p
git grep -n -B1 'package struct InboundQueue' "$M" -- Sources/SwiftStateTreeTransport/AdapterMachine+Inbound.swift
