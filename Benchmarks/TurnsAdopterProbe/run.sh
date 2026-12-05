#!/usr/bin/env bash
# #1087 adopter probe: per arm, instructions:u per action (plain and -cross-module-optimization
# release builds), the generic-metadata share of the samples, and whether the core's loop runs
# specialized. Linux, perf required. Run from this directory: ./run.sh [actions] [outdir]
# Per action = (I(N) - I(0)) / N, so setup and teardown don't count.
# SKIP_UPDATE=1 builds offline from already-fetched dependencies.
set -uo pipefail
N=${1:-200000}
OUT=${2:-out}
ARMS=${ARMS:-G E EI C CL}
mkdir -p "$OUT"
{ swift --version; perf --version; } > "$OUT/env.txt" 2>&1
META='_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable'
for build in plain cmo; do
  flags=(); [ "$build" = cmo ] && flags=(-Xswiftc -cross-module-optimization)
  swift build -c release --build-path ".build-$build" ${SKIP_UPDATE:+--skip-update} "${flags[@]}" 2>&1 | grep -E "error:|Build complete" | tail -3
  bin=".build-$build/release/ProbeApp"
  nm "$bin" | awk '{print $NF}' | swift demangle > "$OUT/symbols-$build.txt"
  grep "^generic specialization <" "$OUT/symbols-$build.txt" | grep -E "TurnActor\.(drainProducts|runSegment|sendAndWait|submit|launch|complete)" \
    | sed -E 's/^generic specialization <([^>]*)>.* of (\(extension in [^)]*\):)?/\1 :: /' | cut -c1-150 | sort | uniq -c > "$OUT/loop-specializations-$build.txt"
  for arm in $ARMS; do
    runs=3
    for r in $(seq 1 $runs); do
      perf stat -x, -e instructions:u -- "$bin" "$arm" "$N" 2> /tmp/stat.tmp > /tmp/app.tmp; full=$(awk -F, '/instructions/ {print $1}' /tmp/stat.tmp)
      perf stat -x, -e instructions:u -- "$bin" "$arm" 0 2> /tmp/stat.tmp > /dev/null; empty=$(awk -F, '/instructions/ {print $1}' /tmp/stat.tmp)
      echo "$arm $build run=$r instr_per_action=$(awk -v a="$full" -v e="$empty" -v n="$N" 'BEGIN {printf "%.1f", (a - e) / n}') $(cat /tmp/app.tmp)" | tee -a "$OUT/stat.txt"
    done
    perf record -q -e instructions:u -c 200003 -o /tmp/probe.data -- "$bin" "$arm" "$N" > /dev/null 2>&1
    perf report -q -i /tmp/probe.data --stdio --no-children --sort dso,symbol 2>/dev/null | grep -E '^ +[0-9]' | sed -E 's/ {2,}/  /g' > "$OUT/report-$arm-$build.txt"
    meta=$(grep -E "$META" "$OUT/report-$arm-$build.txt" | awk '{gsub("%", "", $1); s += $1} END {printf "%.1f", s}')
    # Samples in the core's loop functions: specialized copies (mangled with Tg5) vs generic ones.
    loop=$(grep -E "9TurnActorPAAE(13drainProducts|10runSegment|11sendAndWait|6submit|6launch|8complete)" "$OUT/report-$arm-$build.txt" \
      | awk '{gsub("%", "", $1); if ($0 ~ /Tg5/) s += $1; else g += $1} END {printf "specialized %.1f%% generic %.1f%%", s, g}')
    echo "$arm $build metadata_pct=$meta loop_samples: $loop" | tee -a "$OUT/bucket.txt"
  done
done
