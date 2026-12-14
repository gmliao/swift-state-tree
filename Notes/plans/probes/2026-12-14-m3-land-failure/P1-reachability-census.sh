#!/usr/bin/env bash
# P1 (M3 plan rev 0): the reachability census. Who reaches landDidFail, who sets the host's hook,
# which adapters are built without one, and when the hook answers false.
# Run from the repository root.
set -uo pipefail
echo "== callers of landDidFail in Sources (a call, not a declaration)"
grep -rn "landDidFail(" Sources --include=*.swift | grep -v "func landDidFail" | grep -v "///"
echo "== the declarations"
grep -rn "func landDidFail" Sources --include=*.swift
echo "== the hook: every write"
grep -rn "landFailureHook\|setLandFailureHook" Sources --include=*.swift | grep -v "///"
echo "== LandManager's installation (the only production setter)"
sed -n 640,655p Sources/SwiftStateTreeTransport/LandManager.swift
echo "== every TransportAdapter( construction in Sources, Examples and Benchmarks"
grep -rn "TransportAdapter(" Sources Examples Benchmarks --include=*.swift | grep -v "///" | grep -v "func \|class \|struct \|extension "
echo "== the host's hook: its installation closure (a gone server answers false) and every answer of stopForFailure (the whole function)"
awk '/landManager.landFailureStop.set/ {f=1} f {print NR": "$0} f && /^        }$/ {exit}' Sources/SwiftStateTreeNIO/NIOLandServer.swift
s=$(grep -n "private static func stopForFailure" Sources/SwiftStateTreeNIO/NIOLandServer.swift | cut -d: -f1)
awk -v s="$s" 'NR>=s && /return (true|false)/ { print NR": "$0 } NR>s+80 {exit}' Sources/SwiftStateTreeNIO/NIOLandServer.swift
echo "== the stop's close code is the land's cause as of each close request (4016 on a failed land)"
grep -n "destructionCause == .failed ? .landFailed : .landStopped" Sources/SwiftStateTreeNIO/NIOLandServer.swift
echo "== a host shutdown closes with 1001, not 4016"
grep -n "goingAway" Sources/SwiftStateTreeNIO/NIOLandServer.swift
echo "== zero calls: the guards before the notice (a drain already requested; an ordinary drain the land failed during)"
grep -n "guard !drainRequested else { return }" Sources/SwiftStateTree/Runtime/KeeperMachine.swift   # the one at startFailureTeardownIfNeeded is the later match
grep -n "teardownStartsOnFailure" Sources/SwiftStateTree/Runtime/KeeperModel.swift
echo "== the port the failure teardown captures (main): failureClosedPort ?? attachedTransport ?? sharedBoundRequester.port"
grep -n "side.failureClosedPort ?? side.attachedTransport" Sources/SwiftStateTree/Runtime/KeeperMachine.swift
echo "== the public registration API's callers in Sources and Examples (none besides tests)"
grep -rn "\.registerSession(\|adapter\.register(" Sources Examples --include=*.swift | grep -v "transport\.registerSession\|Transport\.registerSession\|///" || echo "none"
echo "== the keeper's only call: the drain flow's failureNotice link"
grep -n "landDidFail" Sources/SwiftStateTree/Runtime/KeeperDrainFlow.swift
echo "== the abandoned-destroy path that reaches the adapter's teardown without the keeper"
grep -n "endSessionTicketsForTeardown" Sources -r --include=*.swift | grep -v "///"
echo "== tests that call closeSessionsForLandFailure directly (the direct branch's callers besides landDidFail)"
grep -rn "closeSessionsForLandFailure" Tests Sources --include=*.swift | grep -v "///" | cut -c1-150
