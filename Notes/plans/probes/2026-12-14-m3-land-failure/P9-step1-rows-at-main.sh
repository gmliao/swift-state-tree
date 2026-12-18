#!/usr/bin/env bash
# P9 (M3 plan rev 2): step 1's rows (f1-f11, LandFailureCloseContractTests' three suites) and the
# two .landFailureClose hold users (ClosedGatePendingFailureTests) at the checked-out commit,
# three runs: the baseline step 2 must keep. Run from the repository root, with the build slot.
set -uo pipefail
echo "# commit $(git rev-parse HEAD) · $(swift --version 2>&1 | sed -n 1p)"
git diff --quiet HEAD -- Sources Tests Package.swift Package.resolved || { echo "dirty Sources/Tests: refusing"; exit 2; }
F='LandFailureCloseContractTests|LandFailureCloseRoutedContractTests|LandFailureCloseJoinMarkTests|ClosedGatePendingFailureTests'
swift build --build-tests 2>&1 | grep -E "error:|Build complete" | grep -v "any Error" | tail -3
for i in 1 2 3; do
  echo "== run $i"
  swift test --skip-build --filter "$F" 2>&1 | grep -E "^✘|\.swift:[0-9]+: error:|Test run with|Executed" | tail -4
done
