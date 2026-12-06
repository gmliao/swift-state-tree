#!/usr/bin/env bash
# KeeperStepBench on one build (#1097 §8, the budget): per kind (plain, resolved), instructions:u per
# action = (I(N) - I(0)) / N, three runs each and their median, plus the generic-metadata share of a
# sampled run and whether KeeperModel.handle and the step path run specialized.
# Linux with perf; on the measurement host only (instructions:u, so the user-mode counters are
# enough). Run from the repository root:
#   Benchmarks/KeeperStepBench/run.sh [actions] [outdir]
# CPUS (default 10,11) pins every run with taskset. The build is
# `swift build -c release --product KeeperStepBench -Xswiftc -enforce-exclusivity=checked`, as the
# gate builds it; extra `swift build` arguments go in BUILD_ARGS (for example
# `--disable-automatic-resolution`).
set -euo pipefail
N=${1:-200000}
OUT=${2:-out-keeper-step-bench}
CPUS=${CPUS:-10,11}
mkdir -p "$OUT"
{ swift --version; perf --version; } > "$OUT/env.txt" 2>&1
META='_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable'
read -r -a extra <<<"${BUILD_ARGS:-}"
build=(swift build -c release --product KeeperStepBench -Xswiftc -enforce-exclusivity=checked ${extra[@]+"${extra[@]}"})
echo "${build[*]}" > "$OUT/build-command.txt"
"${build[@]}" 2>&1 | grep -E "error:|Build complete" | tail -5
bin="$("${build[@]}" --show-bin-path)/KeeperStepBench"
[ -x "$bin" ] || { echo "run.sh: no binary at $bin" >&2; exit 1; }
nm "$bin" | awk '{print $NF}' | swift demangle > "$OUT/symbols.txt"
grep -E "^(merged )?generic specialization <.*BenchState" "$OUT/symbols.txt" \
  | grep -E "KeeperModel.*handle|TurnActor\.(drainProducts|runSegment|sendAndWait|launch|complete)" \
  | cut -c1-200 | sort > "$OUT/specializations.txt" || true

count() {  # kind actions -> instructions:u of one run
  perf stat -x, -e instructions:u -o "$OUT/stat.tmp" -- taskset -c "$CPUS" "$bin" "$1" "$2" > "$OUT/app.tmp"
  awk -F, '/instructions/ {print $1}' "$OUT/stat.tmp"
}

for kind in plain resolved; do
  values=()
  for r in 1 2 3; do
    full=$(count "$kind" "$N"); empty=$(count "$kind" 0)
    per=$(awk -v a="$full" -v e="$empty" -v n="$N" 'BEGIN {printf "%.1f", (a - e) / n}')
    values+=("$per")
    echo "$kind run=$r instr_per_action=$per full=$full empty=$empty $(cat "$OUT/app.tmp")" | tee -a "$OUT/stat.txt"
  done
  median=$(printf '%s\n' "${values[@]}" | sort -n | sed -n 2p)
  echo "$kind median_instr_per_action=$median" | tee -a "$OUT/medians.txt"
  perf record -q -e instructions:u -c 200003 -o "$OUT/perf-$kind.data" -- taskset -c "$CPUS" "$bin" "$kind" "$N" > /dev/null 2>&1
  perf report -q -i "$OUT/perf-$kind.data" --stdio --no-children --sort dso,symbol 2>/dev/null \
    | grep -E '^ +[0-9]' | sed -E 's/ {2,}/  /g' | swift demangle > "$OUT/report-$kind.txt" || true
  meta=$(grep -E "$META" "$OUT/report-$kind.txt" | awk '{gsub("%", "", $1); s += $1} END {printf "%.2f", s}')
  # A generic keeper's samples split between its specialization on BenchState and its generic copy;
  # from #1097 PR C, `handle` is non-generic and all its samples count as "other".
  handle=$(grep -E "KeeperModel.*\.handle\(" "$OUT/report-$kind.txt" \
    | awk '{gsub("%", "", $1); if ($0 ~ /specialization/) s += $1; else g += $1} END {printf "in specializations %.2f%% other %.2f%%", s, g}')
  echo "$kind metadata_pct=$meta KeeperModel.handle: $handle" | tee -a "$OUT/bucket.txt"
done
rm -f "$OUT/stat.tmp" "$OUT/app.tmp"
