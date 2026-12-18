#!/bin/bash
# Survey probe P2: $1 = ref, $2 = label. Reverts the probe edits, checks out the ref, re-applies
# the probe, builds the tests, runs the census (P2-run-census.sh) and counts lines by window.
set -u
cd "$(git rev-parse --show-toplevel)" || exit 2
C=${PROBE_DIR:?set PROBE_DIR to a scratch dir holding P2-LogWindowProbe.swift and P2-apply.py}
git checkout -q -- Sources/SwiftStateTurns/TurnCore.swift Sources/SwiftStateTurns/TurnActor.swift Sources/SwiftStateTreeTransport/CommitTripwireLogHandler.swift || exit 3
rm -f Sources/SwiftStateTurns/_LogWindowProbe.swift
git checkout -q --detach "$1" || exit 4
python3 "$C/P2-apply.py" . "$C" || exit 5
echo "$2 at $(git rev-parse HEAD)" > "$C/census-$2.ref"
L="$C/build-$2-$(date +%s).log"
swift build --build-tests > "$L" 2>&1; rc=$?; echo "build rc=$rc"
[ $rc -eq 0 ] || { grep -E 'error:' "$L" | head -5; exit 6; }
bash "$C/P2-run-census.sh" "$2"
cut -f1 "$C/census-$2.tsv" | sort | uniq -c
