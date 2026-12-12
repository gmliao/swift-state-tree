#!/usr/bin/env bash
# P4 (F4 plan rev 3): the flow engine refuses a begin whose caller doesn't match the
# definition's origin: a caller's flow (`flow(_, call:)`) begun with no caller, and a trigger's
# flow (`flow(_, trigger:)`) begun with one. Runs FlowBuilderTests and prints the two rows.
# Run from the repository root: bash Notes/plans/probes/2026-12-12-f4-leave-onto-the-flow/P4-caller-origin.sh
set -uo pipefail
out="$(swift test --filter FlowBuilderTests 2>&1)"
rc=$?
echo "swift test --filter FlowBuilderTests rc=$rc"
grep -E "Test run with" <<<"$out"
grep -E "A caller's flow begun with no caller is refused at the begin|A trigger's flow begun with a caller is refused at the begin" <<<"$out"
