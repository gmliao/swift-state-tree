#!/usr/bin/env bash
# P4 (F4 plan rev 3): the flow engine refuses a begin whose caller doesn't match the
# definition's origin: a caller's flow (`flow(_, call:)`) begun with no caller, and a trigger's
# flow (`flow(_, trigger:)`) begun with one. Builds, runs FlowBuilderTests with --skip-build (the
# .out's command), and prints the two rows.
# Run from the repository root: bash Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P4-caller-origin.sh
set -uo pipefail
swift build --build-tests >/dev/null 2>&1 || { echo "swift build --build-tests failed"; exit 1; }
out="$(swift test --skip-build --filter FlowBuilderTests 2>&1)"
rc=$?
echo "swift test --skip-build --filter FlowBuilderTests rc=$rc"
grep -E "Test run with" <<<"$out"
grep -E "A caller's flow begun with no caller is refused at the begin|A trigger's flow begun with a caller is refused at the begin" <<<"$out"
