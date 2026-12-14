#!/usr/bin/env bash
# P3 (M3 plan rev 0): runs P3-held-close-vs-destroy.swift as a throwaway test in
# SwiftStateTreeTransportTests, prints its PROBE lines and the run's result, then removes the copy.
# Run from the repository root: bash Notes/plans/probes/2026-12-14-m3-land-failure/P3-held-close-vs-destroy.sh
set -uo pipefail
dst=Tests/SwiftStateTreeTransportTests/ProbeM3HeldClose.swift
cp Notes/plans/probes/2026-12-14-m3-land-failure/P3-held-close-vs-destroy.swift "$dst"
trap 'rm -f "$dst"' EXIT
swift build --build-tests >/dev/null 2>&1 || { echo "swift build --build-tests failed"; exit 1; }
out="$(swift test --skip-build --filter ProbeM3HeldClose 2>&1)"
rc=$?
echo "swift test --skip-build --filter ProbeM3HeldClose rc=$rc"
grep -E "^PROBE|✘|Test run with" <<<"$out"
