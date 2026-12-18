#!/bin/bash
# Survey probe P2: runs the Transport test module with the census probe applied; $1 = label.
# The module's exit tests are skipped. PROBE_DIR holds the outputs.
set -u
C=${PROBE_DIR:?set PROBE_DIR to a scratch dir holding P2-LogWindowProbe.swift and P2-apply.py}
SKIP=$(find Tests/SwiftStateTreeTransportTests -name "*.swift" -exec awk '/func [a-zA-Z0-9_]+\(/{match($0,/func [a-zA-Z0-9_]+/); fn=substr($0,RSTART+5,RLENGTH-5)} /processExitsWith/{print fn}' {} \; | sort -u | paste -sd'|' -)
[ -n "$SKIP" ] || { echo "empty skip"; exit 9; }
echo "skip: $SKIP" > "$C/census-$1.skip"
rm -f "$C/census-$1.tsv"
LOG_WINDOW_PROBE_FILE="$C/census-$1.tsv" timeout 1800 swift test --skip-build --filter SwiftStateTreeTransportTests --skip "$SKIP" > "$C/census-$1.log" 2>&1
echo "test rc=$?" >> "$C/census-$1.log"
tail -3 "$C/census-$1.log"
echo "lines: $(wc -l < "$C/census-$1.tsv" 2>/dev/null || echo 0)"
