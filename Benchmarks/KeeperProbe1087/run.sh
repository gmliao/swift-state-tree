#!/usr/bin/env bash
# #1087 keeper-floor probe, NOT FOR MERGE. Per arm and action kind (plain, resolved), reports
# instructions:u per action = (I(N) - I(0)) / N, the generic-metadata share of the samples, and
# whether KeeperModel.handle / drainProducts / runSegment run specialized.
#
# Arms:
#   M: the land declared in SwiftStateTree (whole-module optimization sees State concrete): the floor.
#   A: the same land declared in the executable: today's shape.
#   E: M built with -DPROBE1087_ESHELL, which keeps KeeperModel's machine entries (handle, answer,
#      handleAbandoned, inputPolicy) generic and out of line: the actor, its facade, perform,
#      flush and the core's step path are concrete, the machine is not. This is what a generated
#      concrete actor over a machine that isn't @inlinable gets.
#
# Linux with perf. Run from the repo root: Benchmarks/KeeperProbe1087/run.sh [actions] [outdir]
# SKIP_UPDATE=1 builds offline from already-fetched dependencies; BUILDS="floor eshell" picks builds.
set -uo pipefail
N=${1:-50000}
OUT=${2:-out-keeperprobe}
BUILDS=${BUILDS:-floor eshell}
mkdir -p "$OUT"
{ swift --version; perf --version; } > "$OUT/env.txt" 2>&1
META='_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable'
for build in $BUILDS; do
  flags=(); scratch=.build; arms="M A"
  if [ "$build" = eshell ]; then flags=(-Xswiftc -DPROBE1087_ESHELL); scratch=.build-eshell; arms="E"; fi
  swift build -c release --product KeeperProbe1087 --scratch-path "$scratch" ${SKIP_UPDATE:+--skip-update} "${flags[@]}" 2>&1 \
    | grep -E "error:|Build complete" | tail -5
  bin="$(swift build -c release --product KeeperProbe1087 --scratch-path "$scratch" "${flags[@]}" --show-bin-path)/KeeperProbe1087"
  nm "$bin" | awk '{print $NF}' | swift demangle > "$OUT/symbols-$build.txt"
  grep -E "^generic specialization <.*Probe1087State" "$OUT/symbols-$build.txt" \
    | grep -E "KeeperModel.*handle|TurnActor\.(drainProducts|runSegment|sendAndWait|launch|complete)" \
    | cut -c1-200 | sort > "$OUT/specializations-$build.txt"
  for kind in plain resolved; do
    for tag in $arms; do
      arm=$tag; [ "$tag" = E ] && arm=M
      for r in 1 2 3; do
        perf stat -x, -e instructions:u -- "$bin" "$arm" "$kind" "$N" 2> /tmp/stat.tmp > /tmp/app.tmp; full=$(awk -F, '/instructions/ {print $1}' /tmp/stat.tmp)
        perf stat -x, -e instructions:u -- "$bin" "$arm" "$kind" 0 2> /tmp/stat.tmp > /dev/null; empty=$(awk -F, '/instructions/ {print $1}' /tmp/stat.tmp)
        echo "$tag $kind run=$r instr_per_action=$(awk -v a="$full" -v e="$empty" -v n="$N" 'BEGIN {printf "%.1f", (a - e) / n}') $(cat /tmp/app.tmp)" | tee -a "$OUT/stat.txt"
      done
      perf record -q -e instructions:u -c 200003 -o /tmp/probe.data -- "$bin" "$arm" "$kind" "$N" > /dev/null 2>&1
      perf report -q -i /tmp/probe.data --stdio --no-children --sort dso,symbol 2>/dev/null | grep -E '^ +[0-9]' | sed -E 's/ {2,}/  /g' > "$OUT/report-$tag-$kind.txt"
      swift demangle < "$OUT/report-$tag-$kind.txt" > "$OUT/report-$tag-$kind.demangled.txt"
      meta=$(grep -E "$META" "$OUT/report-$tag-$kind.txt" | awk '{gsub("%", "", $1); s += $1} END {printf "%.1f", s}')
      loop=""
      for f in handle drainProducts runSegment; do
        pat="TurnActor\\.$f"; [ "$f" = handle ] && pat="KeeperModel.*\\.handle\\("
        loop="$loop $f=$(grep -E "$pat" "$OUT/report-$tag-$kind.demangled.txt" \
          | awk '{gsub("%", "", $1); if ($0 ~ /generic specialization/) s += $1; else g += $1} END {printf "spec%.1f/gen%.1f", s, g}')"
      done
      echo "$tag $kind metadata_pct=$meta loop_pct:$loop" | tee -a "$OUT/bucket.txt"
    done
  done
done
