#!/usr/bin/env bash
# #1097 step 4's gate (plan §10): KeeperStepBench's instructions:u per action on X, the head under
# test, must be within 5 % of M, the keeper compiled all-concrete, per kind (plain, resolved).
#
#   Benchmarks/KeeperStepBench/gate.sh <M-sha> <X-sha> [outdir]
#   Benchmarks/KeeperStepBench/gate.sh --self-test    (the parsing and compare helpers, on fixtures;
#                                                       no Docker, no perf, no benchmark)
#
# Run from the repository root, on the measurement host: Linux or WSL with Docker. Both SHAs must
# have Sources/KeeperStepBench, and the same Package.resolved. From Git Bash on Windows it converts
# its scratch and output paths to Windows form (`cygpath -m`) for git and Docker, and turns off
# MSYS's argument conversion for the `docker run` calls; there it needs a short TMPDIR (for example
# `TMPDIR=C:/kg`), or the worktrees' deep paths fail with "Filename too long".
#
# - M: the M SHA (PR B's merged main) with KeeperStepBench's BenchLand.swift and BenchDriver.swift
#   copied into Sources/SwiftStateTree/_BenchLand/ (their `import SwiftStateTree` dropped, the
#   driver and `BenchKind` made public), and an executable KeeperStepBenchM whose `main` only parses
#   its arguments and calls `SwiftStateTree.keeperStepBenchRun`. The keeper specializes where it is
#   instantiated, so the land and its driver both live in the library.
# - X: the X SHA, with both files in the bench's own module, as shipped.
#
# One recipe, in a scratch directory with a git worktree per side:
# 1. An image from the pinned `swift:6.4.3-noble` digest (read from CI's workflow) plus perf.
# 2. A container with network resolves both sides' dependencies into one shared `--cache-path`.
# 3. One container with `--network none` and `--security-opt seccomp=unconfined` (perf needs
#    `perf_event_open`; no added capability) builds both sides with the same command,
#    `swift build -c release --product <arm> -Xswiftc -enforce-exclusivity=checked` plus the cache
#    and `--disable-automatic-resolution`, then runs everything pinned with `taskset -c 10,11`:
#    - the evidence that M specialized, which stops the gate if missing: `nm` shows a
#      specialization of `KeeperModel.handle` and of `TurnActor.runSegment` on `BenchState`, and
#      `perf report` on M's resolved run shows no samples in the unspecialized `KeeperModel.handle`
#      and a metadata share under 1 % (samples in the runtime's metadata functions whose first own frame is in SwiftStateTree or SwiftStateTurns, the bench's Bench* types excluded, plus those whose walk finds no own frame or an [unknown] one, which can't be ruled out; recorded with --call-graph fp --user-callchains);
#    - per kind and build, three runs of (instructions:u of N = 200,000 actions - of 0 actions) / N,
#      and their median; the checksums must be equal between M and X for each kind;
#    - the verdict: X's median within 5 % of M's, per kind.
# It prints the SHAs, both build commands and `swift --version`, the evidence, every run, the
# medians, the checksums and the verdict, and keeps them in the output directory.
#
# Inside the container it runs itself again as `gate.sh --inside`.
#
# On a failure nothing is thrown away: every perf and bench call keeps its stdout, its stderr and its
# exit status in the output directory (`<step>.out`, `<step>.err`, `<step>.status`) and prints the
# stderr's tail, and the scratch directory (both worktrees, the shared cache, the builds) is kept and
# its path printed, with the commands that remove it. KEEP_SCRATCH=always keeps it on a pass too;
# KEEP_SCRATCH=never removes it on a failure as well.
#
# perf writes its files (the sample data, the counter output) to a directory local to the container
# and the gate copies them into the output directory: on Docker Desktop with WSL2, perf can't write
# to the Windows bind mount (`failed to write perf data, error: Bad address`, exit 255).
#
# A build killed by a signal (a compiler crash, "Stack dump:", but also an OOM kill or an external
# SIGTERM: the pattern can't tell them apart) is built once more, and the crash
# is kept in `build-<side>.crash-1.log` and noted in `build-retries.txt`; a second crash, or any
# other build error, stops the gate.
set -euo pipefail

N=${N-200000}
CPUS=${CPUS:-10,11}
LIMIT_PCT=5

# Every value the verdict uses is checked: a perf field that isn't a positive integer (`<not
# counted>`, empty), a full run that doesn't exceed its empty run, an app line that isn't exactly
# `kind=<kind> actions=<N> checksum=<digits>`, a failed `perf report`, or an empty parsed report
# stops the gate. A false PASS is the failure that matters.
die() { echo "gate: FAILED: $*"; exit 1; }

# N is the action count: a positive decimal integer, with no sign, no leading zero (bash would read
# 010 as octal in arithmetic) and nothing else. It reaches `docker run -e` and the bench's argv.
valid_count() { [[ $1 =~ ^[1-9][0-9]*$ ]]; }
valid_count "$N" || die "N must be a positive integer, got '$N'"

# Preserve grep's match/no-match distinction, but stop on errors. Send the diagnostic to stderr
# so it stays visible inside command substitutions and pipelines.
grep_match() {
  local status=0
  grep "$@" || status=$?
  [ "$status" -le 1 ] || die "grep failed (status $status): grep $*" >&2
  return "$status"
}
grep_ok() { grep_match "$@" || [ "$?" -eq 1 ]; }

# Compare the raw median instruction deltas. N is shared, so dividing both by N would cancel.
# Split M into quotient and remainder to get floor(M * limit / 100) without overflowing.
within_limit() {  # x m limit
  local x=$1 m=$2 limit=$3
  (( x - m <= (m / 100) * limit + (m % 100) * limit / 100 ))
}

per_action() {  # raw delta
  awk -v d="$1" -v n="$N" 'BEGIN {printf "%.6f", d / n}'
}
delta_pct() {  # x m, for display only
  awk -v d="$(( $1 - $2 ))" -v m="$2" 'BEGIN {printf "%.2f", d / m * 100}'
}

# Checks the bench's line is exactly `kind=<kind> actions=<actions> checksum=<digits>` and sets
# `sum`. The kind and the count are matched as text, not as a pattern.
parse_bench_line() {  # kind actions line
  [[ $3 =~ ^"kind=$1 actions=$2 checksum="([0-9]+)$ ]] || return 1
  sum=${BASH_REMATCH[1]}
}

# Runs `cmd...` with its stdout in `$out/<step>.out`, its stderr in `$out/<step>.err` and its exit
# status in `$out/<step>.status`. On a non-zero status it prints the stderr's last lines and the
# status, and returns the status.
logged() {  # out step cmd...
  local out=$1 step=$2 status=0
  shift 2
  "$@" > "$out/$step.out" 2> "$out/$step.err" || status=$?
  echo "$status" > "$out/$step.status"
  if [ "$status" -ne 0 ]; then
    echo "gate: '$*' exited with status $status; the last lines of its stderr ($out/$step.err):"
    tail -n 20 "$out/$step.err" | sed 's/^/  | /'
  fi
  return "$status"
}

# A compiler crash, as opposed to an error in the code: a frontend signal or a stack dump.
is_compiler_crash() {  # log
  grep_match -E "Stack dump:|compile command failed due to signal|PLEASE submit a bug report|error: .*signal [0-9]+" "$1" > /dev/null
}

# One run: sets `instr` (instructions:u) and `sum` (the checksum) for `bin kind actions`.
measure() {  # bin kind actions out
  local bin=$1 kind=$2 actions=$3 out=$4 line
  logged "$out" "measure" perf stat -x, -e instructions:u -o "$perfdir/stat.tmp" -- taskset -c "$CPUS" "$bin" "$kind" "$actions" \
    || die "perf stat or the bench failed: $bin $kind $actions (see measure.err, measure.status)"
  instr=$(awk -F, '/instructions/ {print $1; exit}' "$perfdir/stat.tmp")
  [[ $instr =~ ^[0-9]+$ ]] && [ "$instr" -gt 0 ] \
    || { cp "$perfdir/stat.tmp" "$out/stat-failed.txt"; die "instructions:u isn't a positive count ('$instr'): $bin $kind $actions (see stat-failed.txt)"; }
  line=$(cat "$out/measure.out")
  parse_bench_line "$kind" "$actions" "$line" || die "unexpected bench output '$line': $bin $kind $actions"
}

inside() {
  local out=/out work=/work cache=/work/cache
  # perf's files, local to the container (see the header); `measure` reads it too.
  perfdir=$(mktemp -d /tmp/keeper-step-perf.XXXXXX)
  local -A product=([m]=KeeperStepBenchM [x]=KeeperStepBench)
  local -A bin
  echo "N=$N CPUS=$CPUS limit=${LIMIT_PCT} %" | tee "$out/parameters.txt"
  swift --version | tee "$out/swift-version.txt"
  for side in m x; do
    local cmd=(swift build -c release --product "${product[$side]}" -Xswiftc -enforce-exclusivity=checked
      --cache-path "$cache" --disable-automatic-resolution)
    echo "build $side ($(cat "$work/$side.sha")): ${cmd[*]}" | tee -a "$out/build-commands.txt"
    local attempt status
    for attempt in 1 2; do
      status=0
      (cd "$work/$side" && "${cmd[@]}") > "$out/build-$side.log" 2>&1 || status=$?
      [ "$status" -ne 0 ] || break
      if [ "$attempt" -eq 1 ] && is_compiler_crash "$out/build-$side.log"; then
        cp "$out/build-$side.log" "$out/build-$side.crash-1.log"
        echo "build $side: the compiler crashed (status $status); building once more (build-$side.crash-1.log)" | tee -a "$out/build-retries.txt"
        continue
      fi
      grep_match -m 20 -E "error:|Stack dump:" "$out/build-$side.log" || tail -20 "$out/build-$side.log"
      die "the $side build (status $status, attempt $attempt; see build-$side.log)"
    done
    bin[$side]="$(cd "$work/$side" && "${cmd[@]}" --show-bin-path)/${product[$side]}"
    [ -x "${bin[$side]}" ] || die "no binary at ${bin[$side]}"
  done

  # The evidence that M specialized.
  nm "${bin[m]}" | awk '{print $NF}' | swift demangle > "$out/symbols-m.txt" || die "nm or swift demangle on M"
  [ -s "$out/symbols-m.txt" ] || die "no symbols read from M"
  local handle runseg
  handle=$({ grep_ok -E "^(merged )?generic specialization <.*BenchState.*> of SwiftStateTree\.KeeperModel(<[^>]*>)?\.handle\(" "$out/symbols-m.txt"; } | wc -l)
  runseg=$({ grep_ok -E "^(merged )?generic specialization <.*BenchState.*> of \(extension in SwiftStateTurns\):SwiftStateTurns\.TurnActor\.runSegment\(" "$out/symbols-m.txt"; } | wc -l)
  echo "evidence (symbols): M has $handle specialization(s) of KeeperModel.handle and $runseg of TurnActor.runSegment on BenchState" | tee -a "$out/evidence.txt"
  if [ "$handle" -eq 0 ] || [ "$runseg" -eq 0 ]; then
    echo "gate: STOPPED: M didn't specialize (see symbols-m.txt)"; exit 1
  fi
  logged "$out" "record-m-resolved" perf record --call-graph fp --user-callchains -e instructions:u -c 200003 -o "$perfdir/perf-m-resolved.data" -- taskset -c "$CPUS" "${bin[m]}" resolved "$N" \
    || die "perf record on M (see record-m-resolved.err, record-m-resolved.status)"
  # Kept with the evidence at once, so a failed report or script below still leaves the data.
  cp "$perfdir/perf-m-resolved.data" "$out/" || die "copying perf-m-resolved.data into $out"
  logged "$out" "report-m-resolved" perf report -q -i "$perfdir/perf-m-resolved.data" --stdio --no-children --sort dso,symbol \
    || die "perf report on M (see report-m-resolved.err)"
  mv "$out/report-m-resolved.out" "$out/report-m-resolved.raw"
  { grep_ok -E '^ +[0-9]' "$out/report-m-resolved.raw"; } | sed -E 's/ {2,}/  /g' | swift demangle > "$out/report-m-resolved.txt" \
    || die "swift demangle on M's report"
  [ -s "$out/report-m-resolved.txt" ] || die "M's perf report has no sample lines (see report-m-resolved.raw)"
  local meta total bound unspecialized
  # The metadata share counts only the samples whose first own frame is the keeper's: a sample in
  # the runtime's metadata functions is walked up its call chain past the runtime, Foundation and
  # libc, and counted when the first frame left is in SwiftStateTree or SwiftStateTurns, and not
  # the bench's own types (Bench*, compiled into SwiftStateTree for M), whose payload Codable is
  # the harness's cost. The evidence profile is separate from the measured `perf stat`.
  # bash with pipefail, not `sh -c`: under dash a failed `perf script` left an empty pipe and a
  # 0.00 % share that passed.
  logged "$out" "script-m-resolved" bash -o pipefail -c "perf script -i '$perfdir/perf-m-resolved.data' -F ip,sym,dso | swift demangle" \
    || die "perf script on M (see script-m-resolved.err)"
  read -r meta total bound < <(awk -v callers="$out/metadata-callers.txt" '
    function flush() {
      if (n > 0) {
        total++
        if (frame[1] ~ /_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable/) {
          for (i = 2; i <= n; i++) if (dso[i] !~ /libswiftCore|libswift_Concurrency|libFoundation|libdispatch|libc\.so|ld-linux/) break
          own = (i <= n) ? frame[i] : "(none)"
          # The frame name, with generic arguments dropped: a specialization on BenchState
          # (generic specialization <BenchState> of KeeperModel.handle) is keeper code.
          name = own
          while (gsub(/<[^<>]*>/, "", name) > 0) {}
          counted = (name ~ /SwiftStateTree\.|SwiftStateTurns\./ && name !~ /Bench|keeperStepBench/)
          # No own frame, or one perf left unnamed: such a sample may be keeper code.
          unresolved_frame = (own == "(none)" || own ~ /^\[unknown\]/)
          caller[(counted ? "keeper" : (unresolved_frame ? "unresolved" : "other")) "\t" own]++
          if (counted) keeper++
          else if (unresolved_frame) unresolved++
        }
      }
      n = 0
    }
    /^[[:space:]]*$/ { flush(); next }
    {
      line = $0; sub(/^[[:space:]]*[0-9a-f]+[[:space:]]+/, "", line)
      d = line; sub(/.*\(/, "", d); sub(/\)[[:space:]]*$/, "", d)
      sub(/[[:space:]]*\([^()]*\)[[:space:]]*$/, "", line)
      n++; frame[n] = line; dso[n] = d
    }
    END {
      flush()
      for (c in caller) printf "%d\t%s\n", caller[c], c > callers
      share = (total > 0) ? 100 * keeper / total : 0
      bound = (total > 0) ? 100 * (keeper + unresolved) / total : 0
      printf "%.2f %d %.2f\n", share, total, bound
    }' "$out/script-m-resolved.out")
  [ "${total:-0}" -gt 0 ] || die "M's perf script has no samples (see script-m-resolved.err)"
  sort -rn -o "$out/metadata-callers.txt" "$out/metadata-callers.txt" 2>/dev/null || true
  rm -f "$out/script-m-resolved.out"
  unspecialized=$({ grep_ok -E "KeeperModel.*\.handle\(" "$out/report-m-resolved.txt"; } | { grep_ok -v "specialization"; } | wc -l)
  echo "evidence (profile): M resolved: metadata ${meta} % of $total samples (first own frame in the keeper), ${bound} % with the unresolved ones (no own frame, or [unknown]; every caller in metadata-callers.txt, marked keeper, unresolved or other), $unspecialized sample line(s) in an unspecialized KeeperModel.handle" | tee -a "$out/evidence.txt"
  # The unresolved samples count against the limit: keeper plus unresolved must stay under 1 %.
  if [ "$unspecialized" -ne 0 ] || ! awk -v m="$bound" 'BEGIN { exit !(m < 1) }'; then
    echo "gate: STOPPED: M's profile shows generic code (see report-m-resolved.txt)"; exit 1
  fi
  # The state's layout, from X (its main has the mode): whether the erased state is boxed.
  logged "$out" layout "${bin[x]}" layout || die "X's layout mode failed (see layout.err)"
  echo "evidence (layout): $(cat "$out/layout.out")" | tee -a "$out/evidence.txt"

  # Take the median of three integer I(N) - I(0) deltas per kind and side. Only the displayed
  # instructions per action and percentage are divided and rounded.
  local verdict=0 instr sum
  for kind in plain resolved; do
    local -A median checksum
    for side in m x; do
      local values=() first=""
      for r in 1 2 3; do
        local full empty full_sum raw
        measure "${bin[$side]}" "$kind" "$N" "$out"; full=$instr; full_sum=$sum
        measure "${bin[$side]}" "$kind" 0 "$out"; empty=$instr
        [ "$full" -gt "$empty" ] || die "$side $kind run $r: the full run ($full) doesn't exceed the empty run ($empty)"
        [ -z "$first" ] || [ "$first" = "$full_sum" ] || die "$side $kind: checksums differ between runs ($first, $full_sum)"
        first=$full_sum
        raw=$(( 10#$full - 10#$empty ))
        values+=("$raw")
        echo "$side $kind run=$r instr_per_action=$(per_action "$raw") full=$full empty=$empty checksum=$full_sum" | tee -a "$out/runs.txt"
      done
      median[$side]=$(printf '%s\n' "${values[@]}" | sort -n | sed -n 2p)
      checksum[$side]=$first
    done
    local delta pass=PASS
    delta=$(delta_pct "${median[x]}" "${median[m]}")
    within_limit "${median[x]}" "${median[m]}" "$LIMIT_PCT" || { pass=FAIL; verdict=1; }
    [ "${checksum[m]}" = "${checksum[x]}" ] || { pass="FAIL (checksums differ: M ${checksum[m]}, X ${checksum[x]})"; verdict=1; }
    echo "$kind: M median $(per_action "${median[m]}"), X median $(per_action "${median[x]}"), X - M = $delta % (limit ${LIMIT_PCT} %), checksum ${checksum[x]}, N=$N CPUS=$CPUS: $pass" \
      | tee -a "$out/verdict.txt"
  done
  # A build the compiler crashed on and that passed on its second attempt is part of the verdict.
  if [ -s "$out/build-retries.txt" ]; then
    { echo "note: a build was retried after a compiler crash; the crash logs are kept:"
      sed 's/^/  /' "$out/build-retries.txt"; } | tee -a "$out/verdict.txt"
  fi
  rm -rf "$perfdir"
  rm -f "$out/measure.out" "$out/measure.err" "$out/measure.status"
  exit "$verdict"
}

# Fixtures cover invalid N, literal bench fields, grep errors, and raw medians near the limit.
self_test() {
  local failed=0 out
  check() {  # name, then "ok" or "fail" for what it expects of the command that follows
    local name=$1 want=$2 got=ok
    shift 2
    ( "$@" ) > /dev/null 2>&1 || got=fail  # a subshell: `die` exits
    if [ "$got" = "$want" ]; then echo "ok   self-test: $name"; else echo "FAIL self-test: $name: $got, wanted $want"; failed=1; fi
  }
  local count
  for count in 1 200000 7; do check "N=$count is valid" ok valid_count "$count"; done
  # shellcheck disable=SC2016 # '$(true)' is a hostile value, not an expansion
  for count in "" abc 0 -5 +5 1e5 "1 2" 0123 2.5 "5;true" '$(true)' " 7"; do check "N='$count' is refused" fail valid_count "$count"; done
  local sum=""
  check "a bench line matches" ok parse_bench_line plain 200000 "kind=plain actions=200000 checksum=123"
  check "a bench line with another kind is refused" fail parse_bench_line resolved 200000 "kind=plain actions=200000 checksum=123"
  check "a bench line with an extra count digit is refused" fail parse_bench_line plain 200000 "kind=plain actions=2000000 checksum=123"
  check "a kind with a pattern character matches as text only" fail parse_bench_line "pl.in" 200000 "kind=plain actions=200000 checksum=123"
  check "a count with a pattern character matches as text only" fail parse_bench_line plain "2.0000" "kind=plain actions=200000 checksum=123"
  check "a bench line with an extra field is refused" fail parse_bench_line plain 200000 "kind=plain actions=200000 checksum=123 extra"
  check "a bench line without digits in the checksum is refused" fail parse_bench_line plain 200000 "kind=plain actions=200000 checksum=abc"
  parse_bench_line plain 200000 "kind=plain actions=200000 checksum=4711"
  if [ "$sum" = 4711 ]; then echo "ok   self-test: the checksum is read"; else echo "FAIL self-test: the checksum is read: '$sum'"; failed=1; fi
  # grep: a match and no match pass, an error stops.
  local dir
  dir=$(mktemp -d)
  printf 'alpha\n' > "$dir/f"
  check "grep_ok passes a match" ok grep_ok -E alpha "$dir/f"
  check "grep_ok passes no match" ok grep_ok -E zzz "$dir/f"
  check "grep_ok stops on an unreadable file" fail grep_ok -E alpha "$dir/missing"
  check "grep_ok stops on a bad pattern" fail grep_ok -E '(' "$dir/f"
  out=$(grep_ok -E alpha "$dir/missing" 2>&1) || true
  case $out in *"grep failed (status 2)"*) echo "ok   self-test: grep_ok says what failed";; *) echo "FAIL self-test: grep_ok says what failed: '$out'"; failed=1;; esac
  out=$( ( set -euo pipefail; n=$({ grep_ok -E alpha "$dir/missing"; } | wc -l); echo "reached $n" ) 2>&1 ) || true
  case $out in *reached*) echo "FAIL self-test: a failed grep inside \$(...) didn't stop the script: '$out'"; failed=1;; *) echo "ok   self-test: a failed grep inside \$(...) stops the script";; esac
  printf '#!/bin/sh\nexit 3\n' > "$dir/grep"
  chmod +x "$dir/grep"
  PATH="$dir:$PATH" check "grep_ok stops on status above 2" fail grep_ok
  rm -rf "$dir"
  # With N=10000000, one instruction changes the displayed rate by less than six decimals show.
  local N=10000000
  check "5 % exactly is within the limit" ok within_limit 10500000000 10000000000 5
  check "one instruction above 5 % is over the limit" fail within_limit 10500000001 10000000000 5
  check "one instruction below 5 % is within the limit" ok within_limit 10499999999 10000000000 5
  check "a speedup is within the limit" ok within_limit 900 1000 5
  check "a fractional instruction allowance rounds down" fail within_limit 20 19 5
  check "large instruction counts do not overflow" ok within_limit 9223372036854775807 9000000000000000000 5
  check "large counts one instruction above 5 % still fail" fail within_limit 8400000000000000001 8000000000000000000 5
  check "the displayed median hides the one-instruction difference" ok test "$(per_action 10500000001)" = "$(per_action 10500000000)"
  exit "$failed"
}
if [ "${1:-}" = "--self-test" ]; then
  self_test
fi

if [ "${1:-}" = "--inside" ]; then
  inside
fi

[ $# -ge 2 ] || { echo "usage: Benchmarks/KeeperStepBench/gate.sh <M-sha> <X-sha> [outdir]" >&2; exit 2; }
root="$(git rev-parse --show-toplevel)"
cd "$root"
m_sha="$(git rev-parse --verify "$1^{commit}")"
x_sha="$(git rev-parse --verify "$2^{commit}")"
out="$(mkdir -p "${3:-out-keeper-step-gate}" && cd "${3:-out-keeper-step-gate}" && pwd)"
# Git Bash on Windows: git.exe and Docker Desktop take Windows paths (C:/...), not /c/....
if command -v cygpath > /dev/null; then out="$(cygpath -m "$out")"; fi
image="$(grep -hoE 'swift:6\.4\.3-noble@sha256:[0-9a-f]{64}' .github/workflows/build-and-test.yml | head -1)"
[ -n "$image" ] || { echo "gate: no pinned swift:6.4.3-noble digest in .github/workflows/build-and-test.yml" >&2; exit 1; }
# A reused output directory starts empty of the appended files, so a failed rerun can't leave an
# earlier run's PASS lines under its SHAs.
rm -f "$out/runs.txt" "$out/verdict.txt" "$out/evidence.txt" "$out/build-commands.txt" "$out/build-retries.txt" "$out/metadata-callers.txt"
echo "gate: M $m_sha, X $x_sha, image $image" | tee "$out/shas.txt"

work="$(mktemp -d "${TMPDIR:-/tmp}/keeper-step-gate.XXXXXX")"
if command -v cygpath > /dev/null; then work="$(cygpath -m "$work")"; fi
cleanup() {
  local status=$?
  local keep=${KEEP_SCRATCH:-on-failure}
  if [ "$keep" = always ] || { [ "$keep" = on-failure ] && [ "$status" -ne 0 ]; }; then
    echo "gate: exit status $status; the scratch directory is kept: $work" >&2
    echo "gate: remove it with: git worktree remove --force '$work/m'; git worktree remove --force '$work/x'; rm -rf '$work'" >&2
    return
  fi
  git worktree remove --force "$work/m" 2> /dev/null || true
  git worktree remove --force "$work/x" 2> /dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
git worktree add -q --detach "$work/m" "$m_sha"
git worktree add -q --detach "$work/x" "$x_sha"
echo "$m_sha" > "$work/m.sha"
echo "$x_sha" > "$work/x.sha"
cmp -s "$work/m/Package.resolved" "$work/x/Package.resolved" \
  || { echo "gate: Package.resolved differs between M and X; pin the same dependencies first" >&2; exit 1; }

# M: the land and its driver compiled into SwiftStateTree.
for file in BenchLand.swift BenchDriver.swift; do
  [ -f "$work/m/Sources/KeeperStepBench/$file" ] || { echo "gate: M has no Sources/KeeperStepBench/$file" >&2; exit 1; }
  # Both sides run the same land and driver (§10): only the keeper under them differs.
  cmp -s "$work/m/Sources/KeeperStepBench/$file" "$work/x/Sources/KeeperStepBench/$file" \
    || { echo "gate: Sources/KeeperStepBench/$file differs between M and X; the gate compares one bench on two keepers" >&2; exit 1; }
done
mkdir -p "$work/m/Sources/SwiftStateTree/_BenchLand" "$work/m/Sources/KeeperStepBenchM"
for file in BenchLand.swift BenchDriver.swift; do
  sed '/^import SwiftStateTree$/d' "$work/m/Sources/KeeperStepBench/$file" > "$work/m/Sources/SwiftStateTree/_BenchLand/$file"
done
sed -i.orig -E 's/^enum BenchKind/public enum BenchKind/; s/^func keeperStepBenchRun/public func keeperStepBenchRun/' \
  "$work/m/Sources/SwiftStateTree/_BenchLand/BenchDriver.swift"
rm -f "$work/m/Sources/SwiftStateTree/_BenchLand/BenchDriver.swift.orig"
if ! grep -q '^public func keeperStepBenchRun' "$work/m/Sources/SwiftStateTree/_BenchLand/BenchDriver.swift" \
  || ! grep -q '^public enum BenchKind' "$work/m/Sources/SwiftStateTree/_BenchLand/BenchDriver.swift"; then
  echo "gate: couldn't make M's driver public" >&2; exit 1
fi
cat > "$work/m/Sources/KeeperStepBenchM/main.swift" <<'EOF'
// The gate's M executable (Benchmarks/KeeperStepBench/gate.sh): the land and its driver are in
// SwiftStateTree; this only parses the arguments.
import Foundation
import SwiftStateTree

let args = CommandLine.arguments
guard args.count > 1, let kind = BenchKind(rawValue: args[1]) else {
    FileHandle.standardError.write(Data("usage: KeeperStepBenchM <plain|resolved> [actions]\n".utf8))
    exit(2)
}
let actions = args.count > 2 ? Int(args[2]) ?? 200_000 : 200_000
let checksum = try await SwiftStateTree.keeperStepBenchRun(kind: kind, actions: actions)
print("kind=\(kind.rawValue) actions=\(actions) checksum=\(checksum)")
EOF
cat >> "$work/m/Package.swift" <<'EOF'

// Added by Benchmarks/KeeperStepBench/gate.sh: the gate's M executable.
package.targets.append(.executableTarget(name: "KeeperStepBenchM", dependencies: ["SwiftStateTree"], path: "Sources/KeeperStepBenchM"))
EOF
cp "$0" "$work/gate.sh"

# 1. The image: the pinned toolchain plus perf.
tag="keeper-step-gate:${image##*:}"
tag="${tag:0:40}"
docker build -q -t "$tag" - > /dev/null <<EOF
FROM $image
RUN apt-get update && apt-get install -y --no-install-recommends linux-tools-generic && rm -rf /var/lib/apt/lists/* \\
 && ln -sf "\$(ls -d /usr/lib/linux-tools/*/perf | head -1)" /usr/local/bin/perf
EOF
mkdir -p "$work/cache" "$work/home"
# Both containers run as the caller, so the scratch directory stays removable.
user=(--user "$(id -u):$(id -g)" -e HOME=/work/home)
# 2. Dependencies, with network, into the shared cache.
MSYS_NO_PATHCONV=1 docker run --rm "${user[@]}" -v "$work:/work" "$tag" bash -c \
  'for side in m x; do (cd /work/$side && swift package resolve --cache-path /work/cache) || exit 1; done' > "$out/resolve.log" 2>&1 \
  || { tail -20 "$out/resolve.log"; echo "gate: FAILED: resolving the dependencies" >&2; exit 1; }
# 3. Build and run, offline.
MSYS_NO_PATHCONV=1 docker run --rm --network none --security-opt seccomp=unconfined "${user[@]}" \
  -v "$work:/work" -v "$out:/out" -e N="$N" -e CPUS="$CPUS" \
  "$tag" bash /work/gate.sh --inside
