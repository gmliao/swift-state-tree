#!/usr/bin/env bash
# P4 (M2 plan rev 1): runs P4-core-contracts.swift as a throwaway test in SwiftStateTurnsTests,
# prints its PROBE lines and the run's result, then removes the copy.
# Run from the repository root: bash Notes/plans/probes/2026-12-14-m2-actions-events/P4-core-contracts.sh
set -uo pipefail
dst=Tests/SwiftStateTurnsTests/ProbeM2CoreContracts.swift
cp Notes/plans/probes/2026-12-14-m2-actions-events/P4-core-contracts.swift "$dst"
trap 'rm -f "$dst"' EXIT
swift build --build-tests >/dev/null 2>&1 || { echo "swift build --build-tests failed"; exit 1; }
out="$(swift test --skip-build --filter ProbeM2CoreContracts 2>&1)"
rc=$?
echo "swift test --skip-build --filter ProbeM2CoreContracts rc=$rc"
grep -E "^PROBE|✘|Test run with" <<<"$out"
