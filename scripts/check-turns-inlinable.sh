#!/usr/bin/env bash
# Checks that a client of SwiftStateTurns gets the core's step path specialized for its own
# machine, with no build flag (Notes/plans/2026-11-18-swift-state-turns-core.md, rule 19).
#
# Builds TurnsBench and TurnsMailboxBench in release and reads their symbols: the core's generic
# code inlined into a bench appears as generic specializations on its machine and actor types.
# Each driver function in REQUIRED (and in the follow-up and mailbox lists) must have one; a
# missing one means the step path runs through unspecialized generic code, several times slower
# per step. The usual cause is a function on it that lost `@inlinable`, or a type it touches
# that lost `@usableFromInline`.
#
# The negative control builds a copy of the package with every `@inlinable` in the core removed
# (internal ones become `@usableFromInline`, so the copy still compiles), and expects the same
# check to find nothing. A check that passes there can't tell the two apart.
#
# The cross-package adopter (#1097 §8, case 2): Benchmarks/TurnsAdopterProbe, its own package that
# depends on SwiftStateTurns by path. Its step path must be specialized on the app's concrete actor
# (E, `ProbeApp.GameLand`) and on the library's non-generic actor (C, `ProbeLib.ErasedLand`). Its
# standing negative control is G, a generic actor declared in the library and instantiated by the
# app (`ProbeLib.GenericLand<ProbeApp.GameState>`): the check must find generic driver code and
# no driver specialization on G.
# Then the runtime detector (`TurnDiagnostics`): the adopter built with
# `-Xswiftc -assert-config -Xswiftc Debug` runs `ProbeApp detector`, which fails unless the detector
# is compiled in, G reports (the canary) and E and C don't.
#
# The transport adapter's core (#546 B2-3): KeeperStepBench's `adapter` mode steps it, and its step
# path must be specialized on `TransportAdapter` / `AdapterMachine` (the symbol leg; the detector
# can't show it, the adapter being non-generic) and run with the detector fatal (the detector leg,
# which guards against the adapter becoming generic again).
#
# Usage: scripts/check-turns-inlinable.sh [scratch path]   (default .build)
#        scripts/check-turns-inlinable.sh --self-test   (the query-branch pattern on fixtures only)
# Needs the build slot (it builds both benches, then both again in the control).
set -euo pipefail

# The #1671 leg reads each demangled branch line's TARGET operand: the text inside `<...>` after
# the address (objdump), or the operand after the mnemonic (otool). A branch to the generic entry
# is one whose target starts with the entry's name. Never a substring of the line: an
# optimizer-merged or outlined helper carries another function's name after `in`
# (`merged $defer #1 <A ...>() -> () in (extension in SwiftStateTurns):...receiveAndQuery(...)`,
# #1694), and a `generic specialization <...> of ...` target doesn't start with the entry's name.
branch_targets() {  # demangled branch lines on stdin; prints each line's target operand
  sed -nE \
    -e 's/^.*[[:space:]](callq?|jmpq?|bl?)[[:space:]]+[0-9a-f]+ <(.*)>[[:space:]]*$/\2/p;t' \
    -e 's/^.*[[:space:]](callq?|jmpq?|bl?)[[:space:]]+(.*)$/\2/p'
}
generic_query_branches() {  # demangled branch lines on stdin; prints the targets that are a generic query entry
  branch_targets | grep -E '^[(]extension in SwiftStateTurns[)]:SwiftStateTurns[.]TurnActor[.](checkedQuery|receiveAndQuery)[(]' || true
}

# The fixtures, run before every scan and by `--self-test`: per line, whether its target is a
# generic query entry, in both disassemblers' forms.
query_pattern_self_test() {
  local failed=0 line want got
  while IFS='|' read -r want line; do
    if [ -n "$(printf '%s\n' "$line" | generic_query_branches)" ]; then got=generic; else got=none; fi
    if [ "$got" = "$want" ]; then echo "ok   self-test: $want: ${line:0:110}"
    else echo "FAIL self-test: wanted $want, got $got: $line"; failed=1; fi
  done <<'FIXTURES'
none|  1363c4:	e8 07 f6 fc ff       	call   1059d0 <merged $defer #1 <A where A: SwiftStateTurns.TurnActor>() -> () in (extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?>
none|0000000100003f50	bl	merged $defer #1 <A where A: SwiftStateTurns.TurnActor>() -> () in (extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?
none|  1363c4:	e8 07 f6 fc ff       	call   1059d0 <generic specialization <SwiftStateTree.LiveLandTurns> of (extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?>
none|0000000100003f50	bl	generic specialization <SwiftStateTree.LiveLandTurns> of (extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?
generic|  1363c4:	e8 07 f6 fc ff       	call   1059d0 <(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?>
generic|0000000100003f50	bl	(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?
generic|  1363c4:	e9 07 f6 fc ff       	jmp    1059d0 <(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.checkedQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?>
generic|0000000100003f50	b	(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.checkedQuery(_: A.M.SwiftStateTurns.TurnMachine.Query, in: SwiftStateTurns.TurnDomain) -> A.M.SwiftStateTurns.TurnMachine.Answer?
FIXTURES
  return $failed
}

if [ "${1:-}" = "--self-test" ]; then
  query_pattern_self_test
  exit $?
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="${1:-$root/.build}"
cd "$root"

# The driver functions that must be specialized on TurnsBench's types, per bench machine.
# BenchMachine declares no follow-ups (`FollowUpSlot == Never`), so the core's follow-up paths
# fold away on it; they are checked on FollowUpBenchMachine, which has them. Not covered: the
# gate path (`gateReturned`, `launchGate`), which needs a bench machine whose `Effect` isn't
# `Never`.
BENCH_TYPES='TurnsBench\.(BenchMachine|BenchActor)'
REQUIRED='SwiftStateTurns.TurnCore.step(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.runSegment('
FOLLOW_UP_TYPES='TurnsBench\.(FollowUpBenchMachine|FollowUpBenchActor)'
FOLLOW_UP_REQUIRED='SwiftStateTurns.TurnCore.step(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.runSegment(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.continueBatch(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.scheduleContinuation(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.settleQuiescence(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.registerQuiescenceWaiter('
# The deadline paths (a machine timer, a barrier wait's timeout, the sleeper's wake) are checked
# on TimerBenchMachine, whose benches take them.
TIMER_TYPES='TurnsBench\.(TimerBenchMachine|TimerBenchActor)'
TIMER_REQUIRED='SwiftStateTurns.TurnCore.step(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.runSegment(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.timerWoke(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.fireDeadline('
# The mailbox's paths fold away on machines without mail; they are checked on TurnsMailboxBench's
# MailBenchMachine, which takes them (a separate binary, so its machines don't merge with
# TurnsBench's gated ones).
MAILBOX_TYPES='TurnsMailboxBench\.(MailBenchMachine|MailBenchActor)'
MAILBOX_REQUIRED='SwiftStateTurns.TurnCore.step(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.runSegment(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.takeMailBeforeStep(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.takeMail(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.mailboxWoke('

# The adopter's step path, specialized on its E and C actors and not on its G actor.
ADOPTER_REQUIRED='(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.runSegment(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.drainProducts(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.complete('

# The keeper's step path, specialized on SwiftStateTree's non-generic core and machine.
KEEPER_REQUIRED='SwiftStateTurns.TurnCore.step(
(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.runSegment('
# Builds product $3 (default TurnsBench) in release in package $1 with scratch path $2; prints its
# path. Fails when the build fails, so a stale binary from an earlier build is never read.
build_bench() {  # package scratch [product] [extra swift build arguments...]
  local log product="${3:-TurnsBench}"
  local extra=("${@:4}")
  log="$(mktemp)"
  if ! (cd "$1" && swift build -c release --product "$product" --scratch-path "$2" ${extra[@]+"${extra[@]}"}) > "$log" 2>&1; then
    grep -m 20 -E "error:" "$log" >&2 || tail -20 "$log" >&2
    rm -f "$log"
    echo "check-turns-inlinable: FAILED: the release build of $product failed" >&2
    return 1
  fi
  rm -f "$log"
  local binary
  binary="$(cd "$1" && swift build -c release --product "$product" --scratch-path "$2" ${extra[@]+"${extra[@]}"} --show-bin-path)/$product"
  [ -x "$binary" ] || { echo "check-turns-inlinable: FAILED: no $product binary at $binary" >&2; return 1; }
  echo "$binary"
}

# Read only defined text symbols (global T or local t in BSD-format nm output).
defined_text_symbols() {  # binary
  local symbols
  symbols="$(nm -B "$1")" || { echo "check-turns-inlinable: FAILED: nm couldn't read $1" >&2; return 1; }
  # Full demangling: `--simplified` drops the specialization's type arguments.
  awk 'NF == 3 && $1 ~ /^[[:xdigit:]]+$/ && $2 ~ /^[Tt]$/ { print $3 }' <<<"$symbols" | swift demangle --compact \
    || { echo "check-turns-inlinable: FAILED: swift demangle failed on $1" >&2; return 1; }
}

specialized_functions() {  # types ERE; reads demangled symbols
  # Identical specializations on two bench actors are folded into one `merged generic
  # specialization` symbol, named after one of them: it counts.
  # A generic specialization whose unused parameter the optimizer dropped is named
  # `function signature specialization <Arg[1] = Dead> of generic specialization <…> of …`
  # (`fireDeadline`'s `generation` on a machine without a mailbox): it counts too.
  # Split only at top-level commas. Match the whole argument, not a prefix, a nested type,
  # or an occurrence later in the symbol's function signature.
  TURN_SYMBOL_TYPES="$1" awk '
    BEGIN { types = "^(" ENVIRON["TURN_SYMBOL_TYPES"] ")$" }
    {
      sub(/^function signature specialization <([^<>]|<[^<>]*>)*> of /, "")
      if (!sub(/^(merged )?generic specialization </, "")) next
      depth = 0
      start = 1
      found = 0
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c == ">" && substr($0, i - 1, 1) == "-") continue
        if (depth == 0 && (c == "," || c == ">")) {
          arg = substr($0, start, i - start)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", arg)
          if (arg ~ types) found = 1
          if (c == ">") {
            if (found && substr($0, i + 1, 4) == " of ") print "@@" substr($0, i + 5)
            break
          }
          start = i + 1
        } else if (c == "<" || c == "(" || c == "[") depth++
        else if (c == ">" || c == ")" || c == "]") depth--
      }
    }'
}

# Prints the functions of `required` that have no specialization on `types`, one per line.
# Fails when the binary has no code symbols from the expected module, so a wrong path can't
# pass as "nothing specialized".
missing_in() {  # binary types required
  local demangled specialized required
  demangled="$(defined_text_symbols "$1")" || return 1
  local module="${2%%.*}"; module="${module%?}"  # drop the escaped dot
  grep -q -F "$module." <<<"$demangled" \
    || { echo "check-turns-inlinable: FAILED: no $module text symbols in $1" >&2; return 1; }
  specialized="$(specialized_functions "$2" <<<"$demangled")" || return 1
  while IFS= read -r required; do
    [ -n "$required" ] || continue
    grep -q -F -- "@@$required" <<<"$specialized" || echo "$required"
  done <<<"$3"
}

binary="$(build_bench "$root" "$scratch")"
missing="$(missing_in "$binary" "$BENCH_TYPES" "$REQUIRED")" || exit 1
follow_up_missing="$(missing_in "$binary" "$FOLLOW_UP_TYPES" "$FOLLOW_UP_REQUIRED")" || exit 1
timer_missing="$(missing_in "$binary" "$TIMER_TYPES" "$TIMER_REQUIRED")" || exit 1
mailbox_binary="$(build_bench "$root" "$scratch" TurnsMailboxBench)"
mailbox_missing="$(missing_in "$mailbox_binary" "$MAILBOX_TYPES" "$MAILBOX_REQUIRED")" || exit 1
if [ -n "$missing$follow_up_missing$timer_missing$mailbox_missing" ]; then
  if [ -n "$missing" ]; then
    echo "check-turns-inlinable: FAILED: no specialization on BenchMachine/BenchActor for:"
    awk '{ print "  " $0 }' <<<"$missing"
  fi
  if [ -n "$follow_up_missing" ]; then
    echo "check-turns-inlinable: FAILED: no specialization on FollowUpBenchMachine/FollowUpBenchActor for:"
    awk '{ print "  " $0 }' <<<"$follow_up_missing"
  fi
  if [ -n "$timer_missing" ]; then
    echo "check-turns-inlinable: FAILED: no specialization on TimerBenchMachine/TimerBenchActor for:"
    awk '{ print "  " $0 }' <<<"$timer_missing"
  fi
  if [ -n "$mailbox_missing" ]; then
    echo "check-turns-inlinable: FAILED: no specialization on MailBenchMachine/MailBenchActor for:"
    awk '{ print "  " $0 }' <<<"$mailbox_missing"
  fi
  echo "(check that the step path is @inlinable and what it touches @usableFromInline)"
  exit 1
fi
echo "check-turns-inlinable: every required driver function is specialized on TurnsBench's and TurnsMailboxBench's types"

# The negative control: the same package with the core's @inlinable attributes removed.
control="$scratch/turns-inlinable-control"
rm -rf "$control/package"
mkdir -p "$control/package/Sources"
cp Package.resolved "$control/package/"
cp -R Sources/SwiftStateTurns Sources/SwiftStateTurnsMacros Sources/PlainDataMacroSupport Sources/TurnsBench Sources/TurnsMailboxBench "$control/package/Sources/"
# The same five targets as the package's, and its swift-syntax requirement.
syntax="$(grep -E '\.package\(url: "https://github.com/apple/swift-syntax.git"' Package.swift | sed -E 's/^[[:space:]]*//; s/,$//')"
cat > "$control/package/Package.swift" <<EOF
// swift-tools-version: 6.0
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "TurnsInlinableControl",
    platforms: [.macOS(.v15)],
    dependencies: [$syntax],
    targets: [
        .target(name: "SwiftStateTurns", dependencies: ["SwiftStateTurnsMacros"], path: "Sources/SwiftStateTurns"),
        .macro(
            name: "SwiftStateTurnsMacros",
            dependencies: [
                "PlainDataMacroSupport",
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ],
            path: "Sources/SwiftStateTurnsMacros"
        ),
        .target(
            name: "PlainDataMacroSupport",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftDiagnostics", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ],
            path: "Sources/PlainDataMacroSupport"
        ),
        .executableTarget(name: "TurnsBench", dependencies: ["SwiftStateTurns"], path: "Sources/TurnsBench"),
        .executableTarget(name: "TurnsMailboxBench", dependencies: ["SwiftStateTurns"], path: "Sources/TurnsMailboxBench"),
    ]
)
EOF
for file in "$control/package/Sources/SwiftStateTurns"/*.swift; do
  # `@inlinable` before a public declaration goes; before an internal one it becomes
  # `@usableFromInline`, so the inlinable code that remains still type-checks.
  perl -0pi -e 's/\@inlinable((?:\s+\@\w+(?:\([^)]*\))?)*\s+(?:public|open)\b)/$1/g; s/\@inlinable\b/\@usableFromInline/g; s/\@usableFromInline(\s+\@usableFromInline)+/\@usableFromInline/g' "$file"
done
# Only stdout is the path; the build's diagnostics go to a log shown on failure.
if ! control_binary="$(build_bench "$control/package" "$control/build" 2>"$control/build.log")"; then
  echo "check-turns-inlinable: FAILED: the negative control didn't build:"
  cat "$control/build.log"
  exit 1
fi
control_missing="$(missing_in "$control_binary" "$BENCH_TYPES" "$REQUIRED")" || exit 1
control_follow_up_missing="$(missing_in "$control_binary" "$FOLLOW_UP_TYPES" "$FOLLOW_UP_REQUIRED")" || exit 1
control_timer_missing="$(missing_in "$control_binary" "$TIMER_TYPES" "$TIMER_REQUIRED")" || exit 1
if ! control_mailbox_binary="$(build_bench "$control/package" "$control/build" TurnsMailboxBench 2>>"$control/build.log")"; then
  echo "check-turns-inlinable: FAILED: the negative control's TurnsMailboxBench didn't build:"
  cat "$control/build.log"
  exit 1
fi
control_mailbox_missing="$(missing_in "$control_mailbox_binary" "$MAILBOX_TYPES" "$MAILBOX_REQUIRED")" || exit 1
if [ "$control_missing" != "$REQUIRED" ] || [ "$control_follow_up_missing" != "$FOLLOW_UP_REQUIRED" ] || [ "$control_timer_missing" != "$TIMER_REQUIRED" ] || [ "$control_mailbox_missing" != "$MAILBOX_REQUIRED" ]; then
  echo "check-turns-inlinable: FAILED: the negative control (no @inlinable) still has specializations for:"
  grep -v -x -F -f <(printf '%s\n' "$control_missing") <<<"$REQUIRED" | sed 's/^/  BenchMachine: /' || true
  grep -v -x -F -f <(printf '%s\n' "$control_follow_up_missing") <<<"$FOLLOW_UP_REQUIRED" | sed 's/^/  FollowUpBenchMachine: /' || true
  grep -v -x -F -f <(printf '%s\n' "$control_timer_missing") <<<"$TIMER_REQUIRED" | sed 's/^/  TimerBenchMachine: /' || true
  grep -v -x -F -f <(printf '%s\n' "$control_mailbox_missing") <<<"$MAILBOX_REQUIRED" | sed 's/^/  MailBenchMachine: /' || true
  echo "(the check can't tell an inlinable step path from one that isn't)"
  exit 1
fi
echo "check-turns-inlinable: negative control: none of them specialized without @inlinable, as expected"

# The cross-package adopter (case 2), its negative control (G) and the runtime detector.
adopter="$root/Benchmarks/TurnsAdopterProbe"
cp Package.resolved "$adopter/Package.resolved"
adopter_binary="$(build_bench "$adopter" "$scratch/turns-adopter" ProbeApp)"
adopter_missing="$(missing_in "$adopter_binary" 'ProbeApp\.GameLand' "$ADOPTER_REQUIRED")" || exit 1
adopter_missing="$adopter_missing$(missing_in "$adopter_binary" 'ProbeLib\.ErasedLand' "$ADOPTER_REQUIRED")" || exit 1
if [ -n "$adopter_missing" ]; then
  echo "check-turns-inlinable: FAILED: the adopter's step path isn't specialized on its concrete actors (E, C) for:"
  awk '{ print "  " $0 }' <<<"$adopter_missing"
  exit 1
fi
generic_missing="$(missing_in "$adopter_binary" 'ProbeLib\.GenericLand<ProbeApp\.GameState>' "$ADOPTER_REQUIRED")" || exit 1
if [ "$generic_missing" != "$ADOPTER_REQUIRED" ]; then
  echo "check-turns-inlinable: FAILED: the negative control (G, a generic actor from the library) has specializations for:"
  grep -v -x -F -f <(printf '%s\n' "$generic_missing") <<<"$ADOPTER_REQUIRED" | sed 's/^/  /' || true
  echo "(the check can't tell a generic adopter actor from a concrete one)"
  exit 1
fi
echo "check-turns-inlinable: adopter: specialized on E and C, not on G (the negative control), as expected"
# The symbol table establishes that the generic bodies exist. The detector below establishes
# that G actually runs the generic path; it is not enough to find no specialization on G.
adopter_symbols="$(defined_text_symbols "$adopter_binary")" || exit 1
echo "check-turns-inlinable: adopter: defined generic driver symbols for G's path:"
while IFS= read -r required; do
  if ! awk -v prefix="$required" 'index($0, prefix) == 1 { print "  " $0; found = 1 } END { exit !found }' <<<"$adopter_symbols"; then
    echo "check-turns-inlinable: FAILED: no defined generic driver symbol for $required" >&2
    exit 1
  fi
done <<<"$ADOPTER_REQUIRED"
detector_binary="$(build_bench "$adopter" "$scratch/turns-adopter-detector" ProbeApp -Xswiftc -assert-config -Xswiftc Debug)"
if ! "$detector_binary" detector; then
  echo "check-turns-inlinable: FAILED: the runtime detector's check (ProbeApp detector)"
  exit 1
fi

# The concrete keeper (#1097 PR C): KeeperStepBench declares its land outside SwiftStateTree. The
# keeper's step path must be specialized on the library's non-generic types (the core's actor
# `LiveLandTurns`, its machine `KeeperModel`) in the plain release build, and the bench must run
# in the build where the detector runs: its `main` sets `TurnDiagnostics.unspecializedStepMode`
# to `.fatal`, so a keeper core that ran unspecialized would stop it.
keeper_binary="$(build_bench "$root" "$scratch" KeeperStepBench)"
keeper_missing="$(missing_in "$keeper_binary" 'SwiftStateTree\.(LiveLandTurns|KeeperModel)' "$KEEPER_REQUIRED")" || exit 1
if [ -n "$keeper_missing" ]; then
  echo "check-turns-inlinable: FAILED: the keeper's step path isn't specialized on LiveLandTurns/KeeperModel for:"
  awk '{ print "  " $0 }' <<<"$keeper_missing"
  exit 1
fi
echo "check-turns-inlinable: keeper: the step path is specialized on LiveLandTurns and KeeperModel"
adapter_missing="$(missing_in "$keeper_binary" 'SwiftStateTreeTransport\.(TransportAdapter|AdapterMachine)' "$KEEPER_REQUIRED")" || exit 1
if [ -n "$adapter_missing" ]; then
  echo "check-turns-inlinable: FAILED: the transport adapter's step path isn't specialized on TransportAdapter/AdapterMachine for:"
  awk '{ print "  " $0 }' <<<"$adapter_missing"
  exit 1
fi
echo "check-turns-inlinable: adapter: the step path is specialized on TransportAdapter/AdapterMachine"
# A specialized send path can coexist with a generic query entry that calls the generic
# stepAnswer and runSegment. Check the two cross-module entries on their own actors (#1671).
keeper_query_missing="$(missing_in "$keeper_binary" 'SwiftStateTree\.LiveLandTurns' \
  '(extension in SwiftStateTurns):SwiftStateTurns.TurnActor.receiveAndQuery(')" || exit 1
# checkedQuery can fold into lagQuery and its callers. Require the concrete answer
# path and reject direct calls (including tail calls) to the generic wrapper.
adapter_query_missing="$(missing_in "$keeper_binary" 'SwiftStateTreeTransport\.AdapterMachine' \
  'SwiftStateTurns.TurnCore.stepAnswer(')" || exit 1
query_branches() {
  if [ "$(uname -s)" = Darwin ]; then
    otool -tvV "$1"
  else
    objdump -d "$1"
  fi | awk '/[[:space:]](b|bl|callq?|jmpq?)[[:space:]]/ && /checkedQuery|receiveAndQuery/ && !/\+0x/' | swift demangle --compact
}
branches="$(query_branches "$keeper_binary")" || exit 1
query_pattern_self_test > /dev/null || { query_pattern_self_test; echo "check-turns-inlinable: FAILED: the query-branch pattern's self-test"; exit 1; }
generic_branches="$(generic_query_branches <<<"$branches")"
if [ -n "$generic_branches" ]; then
  echo "check-turns-inlinable: FAILED: direct branch to a generic query entry"
  awk '{ print "  " $0 }' <<<"$generic_branches"
  exit 1
fi
if [ -n "$keeper_query_missing$adapter_query_missing" ]; then
  if [ -n "$keeper_query_missing" ]; then
    echo "check-turns-inlinable: FAILED: no specialization on LiveLandTurns for $keeper_query_missing"
  fi
  if [ -n "$adapter_query_missing" ]; then
    echo "check-turns-inlinable: FAILED: no specialization on AdapterMachine for $adapter_query_missing"
  fi
  exit 1
fi
echo "check-turns-inlinable: query entries specialized on LiveLandTurns and TransportAdapter"
keeper_fatal_binary="$(build_bench "$root" "$scratch/keeper-step-fatal" KeeperStepBench -Xswiftc -assert-config -Xswiftc Debug)"
for kind in plain resolved; do
  if ! keeper_out="$("$keeper_fatal_binary" "$kind" 2000 2>&1)"; then
    echo "check-turns-inlinable: FAILED: KeeperStepBench $kind stopped in the detector's build:"
    printf '%s\n' "$keeper_out" | tail -20
    exit 1
  fi
  grep -q "^kind=$kind actions=2000 checksum=" <<<"$keeper_out" \
    || { echo "check-turns-inlinable: FAILED: KeeperStepBench $kind printed no result: $keeper_out"; exit 1; }
done
echo "check-turns-inlinable: keeper: KeeperStepBench ran plain and resolved with the detector fatal, no report"
if ! adapter_out="$("$keeper_fatal_binary" adapter 2000 2>&1)"; then
  echo "check-turns-inlinable: FAILED: KeeperStepBench adapter stopped in the detector's build:"
  printf '%s\n' "$adapter_out" | tail -20
  exit 1
fi
# Each step is a send (the lag timer's start or stop) that runs a segment of its own, and the
# detector's build (assertions on) counts the segments the core entered: they must equal the
# steps (Review on #1246: round 0's queries and round 1's clean steps entered none).
grep -q "^kind=adapter steps=2000 segments=2000$" <<<"$adapter_out" \
  || { echo "check-turns-inlinable: FAILED: KeeperStepBench adapter didn't step the adapter's core 2000 times: $adapter_out"; exit 1; }
echo "check-turns-inlinable: adapter: KeeperStepBench ran the adapter's core with the detector fatal, no report"
# The canary (TurnsUnspecializedCanary, a generic actor from SwiftStateTurns): it must report in
# the detector's build, and the same mode must fail in the plain release build, where the
# detector is compiled out. Without the second leg a canary that never checks would pass.
# Exit 0 and the canary's own success line: a mode that exited 0 without checking would fail.
if ! canary_out="$("$keeper_fatal_binary" canary 2>&1)" \
  || ! grep -q "^canary: the detector is compiled in and reported .*TurnsUnspecializedCanary.* once$" <<<"$canary_out"; then
  echo "check-turns-inlinable: FAILED: the keeper bench's canary didn't report in the detector's build:"
  printf '%s\n' "$canary_out" | tail -20
  exit 1
fi
# The expected failure only: exit 1 with the canary's own line, "compiled in false", the ping
# answered and no report. A trap, a crash or a loader error exits otherwise and fails the check.
canary_status=0
canary_err="$("$keeper_binary" canary 2>&1 >/dev/null)" || canary_status=$?
if [ "$canary_status" -ne 1 ] || ! grep -q "canary: FAILED: compiled in false, answer 7, reports \[\]" <<<"$canary_err"; then
  echo "check-turns-inlinable: FAILED: the keeper bench's canary in a plain release build should exit 1 with 'compiled in false, answer 7, reports []'; it exited $canary_status:"
  printf '%s\n' "$canary_err" | tail -20
  exit 1
fi
echo "check-turns-inlinable: keeper: the canary reported in the detector's build and failed without it, as expected"
