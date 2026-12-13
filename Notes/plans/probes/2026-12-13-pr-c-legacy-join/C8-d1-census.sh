#!/usr/bin/env bash
# C8 (rev 1.4): D1 (a)'s reach, by git grep, no build. Who passes `enableLegacyJoin`, in Sources,
# Examples, the benchmarks and the tests, and the per-file count of `enableLegacyJoin: true`; every
# other legacy-join site in the tests; the adapter's frame-path helpers (Review-2 on rev 1.4).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
echo "== enableLegacyJoin outside Tests (Sources, Examples, Benchmarks)"
git grep -n 'enableLegacyJoin' -- Sources Examples Benchmarks ':!Sources/SwiftStateTreeTransport/TransportAdapter.swift' || true
echo "== enableLegacyJoin in TransportAdapter.swift"
git grep -n 'enableLegacyJoin' -- Sources/SwiftStateTreeTransport/TransportAdapter.swift
echo "== enableLegacyJoin: true, per test file"
git grep -c 'enableLegacyJoin: true' -- Tests
echo "== total"
git grep -c 'enableLegacyJoin: true' -- Tests | awk -F: '{s+=$2} END {print s}'
echo "== every other legacy-join site in Tests, case-insensitive (the 'true' sites above excluded)"
git grep -n -i 'legacyjoin' -- Tests | grep -v 'enableLegacyJoin: true' || true
echo "== the adapter's own frame-path helpers and performJoinAnyPath's callers"
git grep -n -E 'func sendJoinResponse|func sendJoinError|func joinErrorData|sendJoinError\(|joinErrorData\(|performJoinAnyPath\(' -- Sources/SwiftStateTreeTransport/TransportAdapter.swift Sources/SwiftStateTreeTransport/TransportAdapterBenchmarkHandle.swift
echo "== what a join frame reaching the adapter gets without legacy mode"
git grep -n 'should be handled by Router' -- Sources
