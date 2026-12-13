#!/usr/bin/env bash
# B3-3d plan, P1: the load-bearing facts, read with git grep at one commit (no build).
# Usage: Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P1-reads.sh [commit]
set -euo pipefail
C=${1:-HEAD}
S=Sources
g() { local title=$1 path=$2; shift 2; echo "## $title"; git grep -n "$@" "$C" -- "$path" | sed "s/^$C://" | cut -c1-190; echo; }
echo "# commit $(git rev-parse "$C") · $(bash --version | head -1)"
echo
g "F1 lanes: a join takes the session and land lanes in its first links (laneLinks)" "$S/SwiftStateTreeTransport/TransportAdapter+Flows.swift" -e 'acquires: MembershipHolds\.'
g "F1 the land lane is an interim that joins were to leave (its doc)" "$S/SwiftStateTreeTransport/AdapterMachine.swift" -e 'leave it slice by slice' -e 'joins at B3-2'
g "F1 the B3 plan: per-session order only; the land-wide order is head-of-line blocking" Notes/plans/2026-12-10-b3-membership-on-the-core.md -e 'Only per-session order is needed' -e 'B3 orders each chain on its session'
g "F1 holds: the engine releases an acquired hold only where an instance ends (every call site)" "$S/SwiftStateTurns/Flow.swift" -e 'flowReleaseAcquired(hold'
g "F2 split: the start chain ends at the keeper's intake; the outcome begins a second chain" "$S/SwiftStateTreeTransport" -e 'waitForIntake()' -e 'let completion = Task' -e 'func endJoin('
g "F3 the void flag today: the join's caller flag (cancellation or the attempt's end)" "$S" -e 'var callerCancelled' -e 'cancelled: { call.callerCancelled }' -e 'attemptEnded: { attemptEnd.isEnded }'
g "F3 where the engine reads a caller flag (the commit-aware predicate and its seams: begin, wake, pre-commit seams, a worker's act)" "$S/SwiftStateTurns/Flow.swift" -e 'flowCallerFlag(' -e 'callerCancelled(record' -e 'callerCancelled(parked' -e 'machine.callerCancelled(' -e 'if isPastCommit(record'
g "F3 the join's makeJoin submits through a keeper-side Task; the start waits for its intake" "$S/SwiftStateTree/Runtime/LandKeeper.swift" -e 'package nonisolated func makeJoin' -e 'defer { intake.fire() }'
g "F4 who sets it: handle cancels and attempt ends" "$S/SwiftStateTreeTransport" -e 'handle?.cancel()' -e 'markEnded()'
g "F5 the admission (past the keeper's commit) checks only the adapter's liveness" "$S" -e 'state == .started && .*isLive' -e 'admitJoiningSessionInStep'
g "F6 #1428 items 4 and 5: the waiter's timeout Task and the start's completion Task" "$S/SwiftStateTreeTransport/TransportAdapter.swift" -e 'waiter.timeout = Task' -e 'timeout: Task<Void, Never>?' -e 'completion: Task<JoinResult'
g "F6 the adapter core's timer and its key (the lag timer, the shape F6d chose)" "$S/SwiftStateTreeTransport/AdapterMachine.swift" -e 'turn.timer(at:' -e 'case lagTimer'
g "F6 Turn.timer: one per key, ended with the key, a no-op on a key not live, refused while a link decides" "$S/SwiftStateTurns/Turn.swift" -e 'Arms .key..s timer' -e 'Does nothing when .key. isn.t live' -e 'flowDecidingTrap("arming a timer")'
g "F6 the keeper's notices reach the adapter's core by post (no await, in the keeper's step)" "$S/SwiftStateTreeTransport/TransportAdapter.swift" -e 'self.post(.entry'
g "F7 the hand-written compensation: leaveGeneration filings" "$S/SwiftStateTreeTransport/TransportAdapter.swift" -e 'leaveGeneration = ' -e 'leaveGeneration:'
g "F7 the end chain's leave calls" "$S/SwiftStateTreeTransport/TransportAdapter+Flows.swift" -e 'leaveEntry('
g "F8 the drive leave is still on main (F4c, #1439, deletes it)" "$S/SwiftStateTree/Runtime" -e 'enum KeeperLeavePath' -e 'case drive, flow'
g "F9 the act freeze pin" Tests/SwiftStateTurnsMacrosTests/ActFreezeLintTests.swift -e 'TransportAdapter+Flows.swift": '
