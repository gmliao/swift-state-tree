#!/usr/bin/env bash
# KeeperStepBench (#1097 §8, the budget): per kind (plain, resolved), instructions:u per
# action = (I(N) - I(0)) / N, three runs each and their median, plus the generic-metadata share of a
# sampled run and whether KeeperModel.handle and the step path run specialized.
# Linux with perf; on the measurement host only (instructions:u, so the user-mode counters are
# enough). Run from the repository root:
#   Benchmarks/KeeperStepBench/run.sh [actions] [outdir]
#   Benchmarks/KeeperStepBench/run.sh --self-test    (the parsing helpers, on fixtures; no perf)
# CPUS (default 10,11) pins every run with taskset. The measured build is
# `swift build -c release --product KeeperStepBench -Xswiftc -enforce-exclusivity=checked`.
# Only the separate smoke build enables -DKEEPER_STEP_BENCH (#1625). Extra arguments for both
# builds go in BUILD_ARGS (for example `--disable-automatic-resolution`).
# perf writes its files to a local temporary directory, and they are copied into the output
# directory: on a Docker Desktop/WSL2 bind mount, perf can't write them ("Bad address"). Every perf
# call keeps its stdout, stderr and exit status in the output directory (`<step>.out`, `.err`,
# `.status`) and prints the stderr's tail on a failure.
set -euo pipefail

die() { echo "run.sh: FAILED: $*" >&2; exit 1; }

# The action count passed to the benchmark is a positive decimal integer with no sign or leading zero.
valid_count() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }

# Allow grep status 1 (no match), but stop on any error even inside a pipeline.
grep_ok() {
  local status=0
  grep "$@" || status=$?
  [ "$status" -le 1 ] || die "grep failed (status $status): grep $*"
}

# Whether the bench's line is exactly `kind=<kind> actions=<actions> checksum=<digits>`. The kind
# and the count are matched as text, not as a pattern.
bench_line_ok() {  # kind actions line
  [[ $3 =~ ^"kind=$1 actions=$2 checksum="[0-9]+$ ]]
}

self_test() {
  local failed=0 dir out
  check() {  # name, "ok" or "fail", then the command
    local name=$1 want=$2 got=ok
    shift 2
    ( "$@" ) > /dev/null 2>&1 || got=fail  # a subshell: `die` exits
    if [ "$got" = "$want" ]; then echo "ok   self-test: $name"; else echo "FAIL self-test: $name: $got, wanted $want"; failed=1; fi
  }
  local count
  for count in 1 200000; do check "N=$count is valid" ok valid_count "$count"; done
  # shellcheck disable=SC2016 # '$(true)' is a hostile value, not an expansion
  for count in "" abc 0 -5 +5 1e5 "1 2" 0123 2.5 "5;true" '$(true)' " 7"; do check "N='$count' is refused" fail valid_count "$count"; done
  check "a bench line matches" ok bench_line_ok plain 200000 "kind=plain actions=200000 checksum=123"
  check "a bench line with another kind is refused" fail bench_line_ok resolved 200000 "kind=plain actions=200000 checksum=123"
  check "a bench line with an extra count digit is refused" fail bench_line_ok plain 200000 "kind=plain actions=2000000 checksum=123"
  check "a kind with a pattern character matches as text only" fail bench_line_ok "pl.in" 200000 "kind=plain actions=200000 checksum=123"
  check "a count with a pattern character matches as text only" fail bench_line_ok plain "2.0000" "kind=plain actions=200000 checksum=123"
  check "a bench line with an extra field is refused" fail bench_line_ok plain 200000 "kind=plain actions=200000 checksum=123 extra"
  check "a bench line with a non-numeric checksum is refused" fail bench_line_ok plain 200000 "kind=plain actions=200000 checksum=abc"
  dir=$(mktemp -d)
  printf 'alpha\n' > "$dir/f"
  check "grep_ok passes a match" ok grep_ok -E alpha "$dir/f"
  check "grep_ok passes no match" ok grep_ok -E zzz "$dir/f"
  check "grep_ok stops on an unreadable file" fail grep_ok -E alpha "$dir/missing"
  check "grep_ok stops on a bad pattern" fail grep_ok -E '(' "$dir/f"
  out=$(grep_ok -E alpha "$dir/missing" 2>&1) || true
  case $out in *"grep failed (status 2)"*) echo "ok   self-test: grep_ok says what failed";; *) echo "FAIL self-test: grep_ok says what failed: '$out'"; failed=1;; esac
  # The outer || can suppress errexit in the subshell. Check the pipeline status explicitly.
  out=$( (
    set -euo pipefail
    n=$({ grep_ok -E alpha "$dir/missing"; } | wc -l) || exit 1
    echo "reached $n"
  ) 2>&1 ) || true
  case $out in *reached*) echo "FAIL self-test: a failed grep inside \$(...) didn't stop the script: '$out'"; failed=1;; *) echo "ok   self-test: a failed grep inside \$(...) stops the script";; esac
  printf '#!/bin/sh\nexit 3\n' > "$dir/grep"
  chmod +x "$dir/grep"
  PATH="$dir:$PATH" check "grep_ok stops on status above 2" fail grep_ok
  rm -rf "$dir"
  exit "$failed"
}
if [ "${1:-}" = "--self-test" ]; then
  self_test
fi

N=${1-200000}
valid_count "$N" || die "the action count must be a positive integer, got '$N'"
OUT=${2:-out-keeper-step-bench}
CPUS=${CPUS:-10,11}
mkdir -p "$OUT"
{ swift --version; perf --version; } > "$OUT/env.txt" 2>&1
META='_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable'
read -r -a extra <<<"${BUILD_ARGS:-}"
build=(swift build -c release --product KeeperStepBench -Xswiftc -enforce-exclusivity=checked ${extra[@]+"${extra[@]}"})
echo "${build[*]}" > "$OUT/build-command.txt"
"${build[@]}" 2>&1 | grep_ok -E "error:|Build complete" | tail -5
bin="$("${build[@]}" --show-bin-path)/KeeperStepBench"
[ -x "$bin" ] || { echo "run.sh: no binary at $bin" >&2; exit 1; }
nm "$bin" | awk '{print $NF}' | swift demangle > "$OUT/symbols.txt"
{ grep_ok -E "^(merged )?generic specialization <.*BenchState" "$OUT/symbols.txt"; } \
  | { grep_ok -E "KeeperModel.*handle|TurnActor\.(drainProducts|runSegment|sendAndWait|launch|complete)"; } \
  | cut -c1-200 | sort > "$OUT/specializations.txt"

PERFDIR=$(mktemp -d "${TMPDIR:-/tmp}/keeper-step-perf.XXXXXX")
trap 'rm -rf "$PERFDIR"' EXIT

# Runs `cmd...` with its stdout, stderr and exit status kept as `$OUT/<step>.{out,err,status}`;
# on a non-zero status prints the stderr's tail and returns the status.
logged() {  # step cmd...
  local step=$1 status=0
  shift
  "$@" > "$OUT/$step.out" 2> "$OUT/$step.err" || status=$?
  echo "$status" > "$OUT/$step.status"
  if [ "$status" -ne 0 ]; then
    echo "run.sh: '$*' exited with status $status; the last lines of its stderr ($OUT/$step.err):" >&2
    tail -n 20 "$OUT/$step.err" | sed 's/^/  | /' >&2
  fi
  return "$status"
}

# One run: sets `instr` (instructions:u) and `app` (the bench's output line) for `kind actions`.
# Runs in the current shell, so a failure stops the script.
measure() {
  logged measure perf stat -x, -e instructions:u -o "$PERFDIR/stat.tmp" -- taskset -c "$CPUS" "$bin" "$1" "$2" \
    || die "perf stat or the bench failed: $1 $2 (see measure.err, measure.status)"
  instr=$(awk -F, '/instructions/ {print $1; exit}' "$PERFDIR/stat.tmp")
  [[ $instr =~ ^[0-9]+$ ]] && [ "$instr" -gt 0 ] || die "instructions:u isn't a positive count ('$instr'): $1 $2"
  app=$(cat "$OUT/measure.out")
  bench_line_ok "$1" "$2" "$app" || die "unexpected bench output '$app': $1 $2"
}

# Exercise the opt-in modes on the measurement host. These are only smoke
# checks. The paired gate compares equal completed step counts across two builds.
step_build=("${build[@]}" --scratch-path "$PERFDIR/steps" -Xswiftc -DKEEPER_STEP_BENCH)
echo "${step_build[*]}" > "$OUT/step-build-command.txt"
"${step_build[@]}" 2>&1 | grep_ok -E "error:|Build complete" | tail -5
step_bin="$("${step_build[@]}" --show-bin-path)/KeeperStepBench"
[ -x "$step_bin" ] || die "no step binary at $step_bin"
for mode in clean-answer dirty-output join-churn; do
  logged "smoke-$mode" taskset -c "$CPUS" "$step_bin" "$mode" 4
  grep -Eq "^kind=$mode operations=4 steps=[1-9][0-9]* clean=[0-9]+ dirty=[0-9]+ checksum=4$" "$OUT/smoke-$mode.out" \
    || die "missing step summary for $mode"
done

for kind in plain resolved; do
  values=()
  for r in 1 2 3; do
    measure "$kind" "$N"; full=$instr; full_app=$app
    measure "$kind" 0; empty=$instr
    [ "$full" -gt "$empty" ] || die "$kind run $r: the full run ($full) doesn't exceed the empty run ($empty)"
    per=$(awk -v a="$full" -v e="$empty" -v n="$N" 'BEGIN {printf "%.1f", (a - e) / n}')
    values+=("$per")
    echo "$kind run=$r instr_per_action=$per full=$full empty=$empty $full_app" | tee -a "$OUT/stat.txt"
  done
  median=$(printf '%s\n' "${values[@]}" | sort -g | sed -n 2p) \
    || die "$kind: failed while computing the median"
  echo "$kind median_instr_per_action=$median" | tee -a "$OUT/medians.txt"
  logged "record-$kind" perf record -e instructions:u -c 200003 -o "$PERFDIR/perf-$kind.data" -- taskset -c "$CPUS" "$bin" "$kind" "$N" \
    || die "perf record: $kind (see record-$kind.err, record-$kind.status)"
  logged "report-$kind" perf report -q -i "$PERFDIR/perf-$kind.data" --stdio --no-children --sort dso,symbol \
    || die "perf report: $kind (see report-$kind.err)"
  mv "$OUT/report-$kind.out" "$OUT/report-$kind.raw"
  cp "$PERFDIR/perf-$kind.data" "$OUT/" || die "copying perf-$kind.data into $OUT"
  { grep_ok -E '^ +[0-9]' "$OUT/report-$kind.raw"; } | sed -E 's/ {2,}/  /g' | swift demangle > "$OUT/report-$kind.txt"
  [ -s "$OUT/report-$kind.txt" ] || die "the $kind report has no sample lines (see report-$kind.raw)"
  meta=$({ grep_ok -E "$META" "$OUT/report-$kind.txt"; } | awk '{gsub("%", "", $1); s += $1} END {printf "%.2f", s}') \
    || die "$kind: failed while summing metadata samples"
  # A generic keeper's samples split between its specialization on BenchState and its generic copy;
  # from #1097 PR C, `handle` is non-generic and all its samples count as "other".
  handle=$({ grep_ok -E "KeeperModel.*\.handle\(" "$OUT/report-$kind.txt"; } \
    | awk '{gsub("%", "", $1); if ($0 ~ /specialization/) s += $1; else g += $1} END {printf "in specializations %.2f%% other %.2f%%", s, g}') \
    || die "$kind: failed while summing KeeperModel.handle samples"
  echo "$kind metadata_pct=$meta KeeperModel.handle: $handle" | tee -a "$OUT/bucket.txt"
done
rm -f "$OUT/measure.out" "$OUT/measure.err" "$OUT/measure.status"
