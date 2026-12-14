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
echo "== where the host's failed-land stop answers false (stopForFailure)"
grep -n "return false\|return true" Sources/SwiftStateTreeNIO/NIOLandServer.swift | awk -F: '$1>=266 && $1<=335'
echo "== the keeper's only call: the drain flow's failureNotice link"
grep -n "landDidFail" Sources/SwiftStateTree/Runtime/KeeperDrainFlow.swift
echo "== the abandoned-destroy path that reaches the adapter's teardown without the keeper"
grep -n "endSessionTicketsForTeardown" Sources -r --include=*.swift | grep -v "///"
echo "== tests that call closeSessionsForLandFailure directly (the direct branch's callers besides landDidFail)"
grep -rn "closeSessionsForLandFailure" Tests Sources --include=*.swift | grep -v "///" | cut -c1-150
