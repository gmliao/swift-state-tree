#!/usr/bin/env bash
# B3-3d plan rev 2, P3: every way a host-made keeper join ends, and the one place all of them pass.
# git grep at one commit, no build.
# Usage: Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P3-keeper-ends.sh [commit]
set -euo pipefail
C=${1:-HEAD}
S=Sources
g() { local title=$1 path=$2; shift 2; echo "## $title"; git grep -n "$@" "$C" -- "$path" | sed "s/^$C://" | cut -c1-190; echo; }
echo "# commit $(git rev-parse "$C") · $(bash --version | head -1)"
echo
g "K1 the choke point: makeJoin's task fires on every return and throw (where the intake signal fires)" "$S/SwiftStateTree/Runtime/LandKeeper.swift" -e 'fires the intake signal' -e 'on every return' -e 'defer { intake.fire() }'
g "K2 the join's await and each way it ends: a reply, or a throw (closed, queue full, withdrawn, a flow error)" "$S/SwiftStateTree/Runtime/KeeperOwner.swift" -e 'callNoted(.join(call)' -e 'catch let error as TurnError where error == .closed' -e 'error == .queueFull || error == .withdrawn' -e 'catch let error as FlowError'
g "K3 a land failure and the core's end reply to the caller directly, not through the host's reply step" "$S/SwiftStateTurns/Flow.swift" -e 'turn.reply(to: caller, .failure(FlowError.landFailed'
g "K4 the keeper's join answers through its host otherwise" "$S/SwiftStateTree/Runtime/KeeperJoinFlow.swift" -e '.repliesThroughHost()'
g "K5 a cancel of the handle wakes a parked join through a Task; a flag alone wakes nothing" "$S/SwiftStateTree/Runtime/KeeperOwner.swift" -e 'cancellation.set()' -e 'sendNoted(.joinCallerCancelled)' -e 'Only a wake'
g "K6 the budget's expiry cancels a started join's handle and leaves the answer to the join's handler" "$S/SwiftStateTreeTransport/TransportAdapter.swift" -e 'record.handle?.cancel()' -e 'Its handler still answers with the outcome' -e 'which no$' -e 'deadline bounds, so it is cancelled'
g "K7 the outcome: the decision and whether the transport admitted in the join" "$S/SwiftStateTree/Runtime/KeeperJoinTypes.swift" -e 'package struct KeeperJoinOutcome' -e 'package let decision: JoinDecision' -e 'package let admitted: Bool'
