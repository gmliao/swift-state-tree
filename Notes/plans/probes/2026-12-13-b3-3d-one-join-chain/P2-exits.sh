#!/usr/bin/env bash
# B3-3d plan rev 1, P2: the exits a link chain has after a request's result, and what an exit
# can do; the mail and late-result routes Shape B' and D2 rely on. git grep at one commit, no build.
# Usage: Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P2-exits.sh [commit]
set -euo pipefail
C=${1:-HEAD}
S=Sources
g() { local title=$1 path=$2; shift 2; echo "## $title"; git grep -n "$@" "$C" -- "$path" | sed "s/^$C://" | cut -c1-190; echo; }
echo "# commit $(git rev-parse "$C") · $(bash --version | head -1)"
echo
g "E1 an exit hook gets the model (by value) and the link label, not the instance's value: it can't file a leave or see the result" "$S/SwiftStateTurns/FlowBuilder.swift" -e 'package func on[A-Z][a-zA-Z]*(_ exit'
g "E2 the adapter registers no caller flag and never drains: those seams can't exit an adapter chain today" "$S/SwiftStateTreeTransport/AdapterMachine.swift" -e 'func flowCallerFlag(_: InputID' -e 'func flowIsDraining(_: AdapterFlowBehavior)'
g "E3 a membership item's chain is fenced by the membership epoch; the teardown ends that epoch" "$S/SwiftStateTreeTransport" -e '[.]generation { model' -e 'case .membershipTeardown:' -e 'coreSend("endSessionTicketsForTeardown", .membershipTeardown)'
g "E3 the teardown runs at the land's teardown only" "$S" -e 'endSessionTicketsForTeardown()' -e 'at the land.s teardown'
g "E4 a late result reaches the host with its input (handleLateResult), so a host can read the result" "$S/SwiftStateTreeTransport/AdapterMachine.swift" -e 'func handleLateResult(_ input: Input' -e 'func handleAbandoned('
g "E5 a mail is taken at the entry, before the step's input, and posted without an await" "$S/SwiftStateTurns/TurnCore.swift" -e 'the entry.s mailbox take' -e 'an entry.s mailbox take'
g "E5 the keeper's entry notices are adapter mail today" "$S/SwiftStateTreeTransport/AdapterMachine.swift" -e 'case entryInserted(PlayerID, Epoch)' -e 'case entriesCleared'
g "E6 the keeper's join answers through its host, in its commit's step (rule 6); the in-step admission is that step" "$S/SwiftStateTree/Runtime" -e '.repliesThroughHost()' -e 'port.admitJoiningSessionInStep('
g "E7 the router join's start: membership items ignore the caller's cancel" "$S/SwiftStateTreeTransport/TransportAdapter.swift" -e 'cancellation: .ignoresCancel)'
echo "## E8 the adapter's chains declare no supersede scope (a newer attempt queues on the session lane; it can't supersede an older chain)"
n=$(git grep -c 'supersedes:' "$C" -- "$S/SwiftStateTreeTransport/TransportAdapter+Flows.swift" | cut -d: -f3 || true)
echo "count of 'supersedes:' in TransportAdapter+Flows.swift: ${n:-0}"
