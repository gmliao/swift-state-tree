#!/usr/bin/env bash
# C8 (rev 1.4): D1 (a)'s reach, by git grep, no build. Who passes `enableLegacyJoin`, in Sources,
# Examples, the benchmarks and the tests, and the per-file count of `enableLegacyJoin: true`.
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
