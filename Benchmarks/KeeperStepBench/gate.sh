#!/usr/bin/env bash
# #1097 step 4's gate (plan §10): KeeperStepBench's instructions:u per action on X, the head under
# test, must be within 5 % of M, the keeper compiled all-concrete, per kind (plain, resolved).
#
#   Benchmarks/KeeperStepBench/gate.sh <M-sha> <X-sha> [outdir]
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
#      and a metadata share under 1 %;
#    - per kind and build, three runs of (instructions:u of N = 200,000 actions - of 0 actions) / N,
#      and their median; the checksums must be equal between M and X for each kind;
#    - the verdict: X's median within 5 % of M's, per kind.
# It prints the SHAs, both build commands and `swift --version`, the evidence, every run, the
# medians, the checksums and the verdict, and keeps them in the output directory.
#
# Inside the container it runs itself again as `gate.sh --inside`.
set -euo pipefail

N=${N:-200000}
CPUS=${CPUS:-10,11}
LIMIT_PCT=5

inside() {
  local out=/out work=/work cache=/work/cache
  local -A product=([m]=KeeperStepBenchM [x]=KeeperStepBench)
  local -A bin
  swift --version | tee "$out/swift-version.txt"
  for side in m x; do
    local cmd=(swift build -c release --product "${product[$side]}" -Xswiftc -enforce-exclusivity=checked
      --cache-path "$cache" --disable-automatic-resolution)
    echo "build $side ($(cat "$work/$side.sha")): ${cmd[*]}" | tee -a "$out/build-commands.txt"
    (cd "$work/$side" && "${cmd[@]}") > "$out/build-$side.log" 2>&1 \
      || { grep -m 20 "error:" "$out/build-$side.log" || tail -20 "$out/build-$side.log"; echo "gate: FAILED: the $side build"; exit 1; }
    bin[$side]="$(cd "$work/$side" && "${cmd[@]}" --show-bin-path)/${product[$side]}"
  done

  # The evidence that M specialized.
  nm "${bin[m]}" | awk '{print $NF}' | swift demangle > "$out/symbols-m.txt"
  local handle runseg
  handle=$(grep -cE "^(merged )?generic specialization <.*BenchState.*> of .*KeeperModel.*\.handle\(" "$out/symbols-m.txt" || true)
  runseg=$(grep -cE "^(merged )?generic specialization <.*BenchState.*> of .*TurnActor\.runSegment\(" "$out/symbols-m.txt" || true)
  echo "evidence (symbols): M has $handle specialization(s) of KeeperModel.handle and $runseg of TurnActor.runSegment on BenchState" | tee -a "$out/evidence.txt"
  if [ "$handle" -eq 0 ] || [ "$runseg" -eq 0 ]; then
    echo "gate: STOPPED: M didn't specialize (see symbols-m.txt)"; exit 1
  fi
  perf record -q -e instructions:u -c 200003 -o "$out/perf-m-resolved.data" -- taskset -c "$CPUS" "${bin[m]}" resolved "$N" > /dev/null 2>&1
  perf report -q -i "$out/perf-m-resolved.data" --stdio --no-children --sort dso,symbol 2>/dev/null \
    | grep -E '^ +[0-9]' | sed -E 's/ {2,}/  /g' | swift demangle > "$out/report-m-resolved.txt" || true
  local meta unspecialized
  meta=$(grep -E '_swift_getGenericMetadata|swift_getGenericMetadata|GenericCache|MetadataCacheKey|swift_getWitnessTable' "$out/report-m-resolved.txt" \
    | awk '{gsub("%", "", $1); s += $1} END {printf "%.2f", s}')
  unspecialized=$(grep -E "KeeperModel.*\.handle\(" "$out/report-m-resolved.txt" | grep -vc "specialization" || true)
  echo "evidence (profile): M resolved: metadata ${meta} %, $unspecialized sample line(s) in an unspecialized KeeperModel.handle" | tee -a "$out/evidence.txt"
  if [ "$unspecialized" -ne 0 ] || ! awk -v m="$meta" 'BEGIN { exit !(m < 1) }'; then
    echo "gate: STOPPED: M's profile shows generic code (see report-m-resolved.txt)"; exit 1
  fi

  # The statistic.
  local verdict=0
  for kind in plain resolved; do
    local -A median checksum
    for side in m x; do
      local values=() sum=""
      for r in 1 2 3; do
        local full empty app
        perf stat -x, -e instructions:u -o "$out/stat.tmp" -- taskset -c "$CPUS" "${bin[$side]}" "$kind" "$N" > "$out/app.tmp"
        full=$(awk -F, '/instructions/ {print $1}' "$out/stat.tmp"); app=$(cat "$out/app.tmp")
        perf stat -x, -e instructions:u -o "$out/stat.tmp" -- taskset -c "$CPUS" "${bin[$side]}" "$kind" 0 > /dev/null
        empty=$(awk -F, '/instructions/ {print $1}' "$out/stat.tmp")
        local per
        per=$(awk -v a="$full" -v e="$empty" -v n="$N" 'BEGIN {printf "%.1f", (a - e) / n}')
        values+=("$per")
        local this="${app##*checksum=}"
        [ -z "$sum" ] || [ "$sum" = "$this" ] || { echo "gate: FAILED: $side $kind checksums differ between runs"; exit 1; }
        sum="$this"
        echo "$side $kind run=$r instr_per_action=$per full=$full empty=$empty $app" | tee -a "$out/runs.txt"
      done
      median[$side]=$(printf '%s\n' "${values[@]}" | sort -n | sed -n 2p)
      checksum[$side]="$sum"
    done
    local delta
    delta=$(awk -v x="${median[x]}" -v m="${median[m]}" 'BEGIN {printf "%.2f", (x - m) / m * 100}')
    local pass=PASS
    awk -v d="$delta" -v l="$LIMIT_PCT" 'BEGIN { exit !(d <= l) }' || { pass=FAIL; verdict=1; }
    [ "${checksum[m]}" = "${checksum[x]}" ] || { pass="FAIL (checksums differ: M ${checksum[m]}, X ${checksum[x]})"; verdict=1; }
    echo "$kind: M median ${median[m]}, X median ${median[x]}, X - M = ${delta} % (limit ${LIMIT_PCT} %), checksum ${checksum[x]}: $pass" | tee -a "$out/verdict.txt"
  done
  rm -f "$out/stat.tmp" "$out/app.tmp"
  exit "$verdict"
}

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
echo "gate: M $m_sha, X $x_sha, image $image" | tee "$out/shas.txt"

work="$(mktemp -d "${TMPDIR:-/tmp}/keeper-step-gate.XXXXXX")"
if command -v cygpath > /dev/null; then work="$(cygpath -m "$work")"; fi
cleanup() {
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
