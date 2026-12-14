#!/usr/bin/env bash
# P3 and P6 (M3 plan rev 1): run P3-held-close-vs-destroy.swift and P6-router-delegate-forward.swift
# as throwaway tests in SwiftStateTreeTransportTests, print their PROBE lines and the run's
# result, then remove the copies. Refuses to overwrite a file that is already there, and exits
# with the test run's status.
# Run from the repository root: bash Notes/plans/probes/2026-12-14-m3-land-failure/P3-held-close-vs-destroy.sh
set -uo pipefail
dir=Notes/plans/probes/2026-12-14-m3-land-failure
dst1=Tests/SwiftStateTreeTransportTests/ProbeM3HeldClose.swift
dst2=Tests/SwiftStateTreeTransportTests/ProbeM3RouterForward.swift
for f in "$dst1" "$dst2"; do
  [ -e "$f" ] && { echo "refusing to overwrite $f"; exit 2; }
done
cp "$dir/P3-held-close-vs-destroy.swift" "$dst1"
cp "$dir/P6-router-delegate-forward.swift" "$dst2"
trap 'rm -f "$dst1" "$dst2"' EXIT
swift build --build-tests >/dev/null 2>&1 || { echo "swift build --build-tests failed"; exit 1; }
out="$(swift test --skip-build --filter 'ProbeM3HeldClose|ProbeM3RouterForward' 2>&1)"
rc=$?
echo "swift test --skip-build --filter ProbeM3HeldClose|ProbeM3RouterForward rc=$rc"
grep -E "^PROBE|✘|Test run with" <<<"$out" | sort
exit $rc
