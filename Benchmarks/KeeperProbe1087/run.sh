#!/usr/bin/env bash
# #1087 keeper-floor probe, NOT FOR MERGE. Builds KeeperProbe1087 (release, plain) and per arm
# (M: land in SwiftStateTree, A: land in the executable) and action kind (plain, resolved)
# reports instructions:u per action = (I(N) - I(0)) / N, the generic-metadata share of the
# samples, and whether KeeperModel.handle / drainProducts / runSegment run specialized.
# Linux with perf. Run from the repo root: Benchmarks/KeeperProbe1087/run.sh [actions] [outdir]
# SKIP_UPDATE=1 builds offline from already-fetched dependencies.
set -uo pipefail
N=${1:-50000}
OUT=${2:-out-keeperprobe}
mkdir -p "$OUT"
{ swift --version; perf --version; } > "$OUT/env.txt" 2>&1
META='_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable'
swift build -c release --product KeeperProbe1087 ${SKIP_UPDATE:+--skip-update} 2>&1 | grep -E "error:|Build complete" | tail -5
bin="$(swift build -c release --show-bin-path)/KeeperProbe1087"
nm "$bin" | awk '{print $NF}' | swift demangle > "$OUT/symbols.txt"
grep -E "^generic specialization <.*Probe1087State" "$OUT/symbols.txt" \
  | grep -E "KeeperModel.*handle|TurnActor\.(drainProducts|runSegment|sendAndWait|launch|complete)" \
  | cut -c1-200 | sort > "$OUT/specializations.txt"
for kind in plain resolved; do
  for arm in M A; do
    for r in 1 2 3; do
      perf stat -x, -e instructions:u -- "$bin" "$arm" "$kind" "$N" 2> /tmp/stat.tmp > /tmp/app.tmp; full=$(awk -F, '/instructions/ {print $1}' /tmp/stat.tmp)
      perf stat -x, -e instructions:u -- "$bin" "$arm" "$kind" 0 2> /tmp/stat.tmp > /dev/null; empty=$(awk -F, '/instructions/ {print $1}' /tmp/stat.tmp)
      echo "$arm $kind run=$r instr_per_action=$(awk -v a="$full" -v e="$empty" -v n="$N" 'BEGIN {printf "%.1f", (a - e) / n}') $(cat /tmp/app.tmp)" | tee -a "$OUT/stat.txt"
    done
    perf record -q -e instructions:u -c 200003 -o /tmp/probe.data -- "$bin" "$arm" "$kind" "$N" > /dev/null 2>&1
    perf report -q -i /tmp/probe.data --stdio --no-children --sort dso,symbol 2>/dev/null | grep -E '^ +[0-9]' | sed -E 's/ {2,}/  /g' > "$OUT/report-$arm-$kind.txt"
    swift demangle < "$OUT/report-$arm-$kind.txt" > "$OUT/report-$arm-$kind.demangled.txt"
    meta=$(grep -E "$META" "$OUT/report-$arm-$kind.txt" | awk '{gsub("%", "", $1); s += $1} END {printf "%.1f", s}')
    loop=""
    for f in "KeeperModel.*\.handle\(" "TurnActor\.drainProducts" "TurnActor\.runSegment"; do
      loop="$loop $(echo "$f" | sed -E 's/[^A-Za-z]+/ /g; s/ +$//; s/.* //')=$(grep -E "$f" "$OUT/report-$arm-$kind.demangled.txt" \
        | awk '{gsub("%", "", $1); if ($0 ~ /generic specialization/) s += $1; else g += $1} END {printf "spec%.1f/gen%.1f", s, g}')"
    done
    echo "$arm $kind metadata_pct=$meta loop_pct:$loop" | tee -a "$OUT/bucket.txt"
  done
done
