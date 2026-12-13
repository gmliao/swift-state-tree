#!/usr/bin/env bash
# The patterns are literal Swift source, `$0` included: nothing in them expands.
# shellcheck disable=SC2016
# B3-3d plan rev 8, probe P10: Codex's B3 (the keeper join is a handle; the awaiter's cancel
# isn't forwarded) and B5 (step 5 snapshots its abandoned lands once, within a bound),
# git grep only, no build.
# Usage: bash P10-rev8.sh [commit]
set -euo pipefail
C="${1:-0649db099}"
f() { git grep -nF "$1" "$C" -- "${@:2}" | sed "s|^$C:||" | cut -c1-220 || echo "(no match: $1)"; }
echo "# commit $(git rev-parse "$C") · $(swift --version 2>&1 | head -1)"
echo "## B3 makeJoin returns a handle at once; its task runs the join"
f '    ) -> KeeperJoinHandle {' Sources/SwiftStateTree/Runtime/LandKeeper.swift
f 'return KeeperJoinHandle(task: task, intake: intake)' Sources/SwiftStateTree/Runtime/LandKeeper.swift
echo "## B3 outcome() awaits the task and doesn't forward the awaiter's cancel; cancel() cancels the task"
f "/// The join's one completion. The awaiting task's cancel is not forwarded:" Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift
f 'package func outcome() async throws -> KeeperJoinOutcome { try await task.value }' Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift
f 'package func cancel() { task.cancel() }' Sources/SwiftStateTree/Runtime/KeeperJoinTypes.swift
echo "## B3 the join task's cancel sets the caller flag and wakes the keeper"
f 'cancellation.set()' Sources/SwiftStateTree/Runtime/KeeperOwner.swift
f 'Task { await self.sendNoted(.joinCallerCancelled) }' Sources/SwiftStateTree/Runtime/KeeperOwner.swift
echo "## B3 markEnded only flips a flag"
f 'func markEnded() { lock.withLock { ended = true } }' Sources/SwiftStateTreeTransport/JoinTimeout.swift
echo "## B5 step 5 reads the unfinished lands once, then ends their sessions within a fixed bound"
f 'let abandoned = lands.unfinishedInstances' Sources/SwiftStateTreeNIO/NIOLandHost.swift
f '_ = await BoundedWait.run(until: { try? await safeTaskSleep(for: .seconds(1)) }) {' Sources/SwiftStateTreeNIO/NIOLandHost.swift
f 'ended.add(await participant.endSessions(ofAbandoned: abandoned))' Sources/SwiftStateTreeNIO/NIOLandHost.swift
