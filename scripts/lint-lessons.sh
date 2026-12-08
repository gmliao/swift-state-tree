#!/usr/bin/env bash
# Lessons enforced in CI instead of prose (CLAUDE.md § Coding Conventions):
#
#   task-sleep  `Task.sleep(for:` and `Task.sleep(until:` (also `Task<…>.sleep(…)`) in Sources/,
#               except Sources/SwiftStateTree/Support/SafeTaskSleep.swift: `for:` crashes the Swift
#               runtime on macOS release builds under load, and `until:` was not shown safe. Use
#               `safeTaskSleep(for:)` or `safeTaskSleep(until:)`. Only a `Task` receiver is
#               matched: a Swift `Clock`'s own sleep (`ContinuousClock().sleep(`) is not, and
#               none exists in Sources/ today.
#   format-s    a `%s` specifier (not `%%s`) in a `String(format:` call in Sources/ or Examples/:
#               `%s` reads a C string pointer, and a Swift String there crashes release builds. Use
#               `%@` or interpolation.
#   ticket-after-await
#               a generation ticket issued (`.issue(`, `?? <table>.issue(` included) after an `await`
#               in the same function in Sources/SwiftStateTreeTransport/: a teardown or another
#               turn can end the key during the await, and a ticket issued then is current for a
#               key that is gone (#531). Take the ticket before the first `await` and pass it on;
#               to move a held ticket to a new generation, `renew(_:)` (it checks the ticket is
#               still current). A hint, not a proof: it reads lines in order, and every line that
#               declares a `func` or an `init` starts a new scope, a nested one too (an `await`
#               before it no longer counts after it); a closure isn't a scope (an `await` in it
#               counts for the rest of the function). It can't see an `issue` inside a helper
#               called after an `await`: there the ticket has to be a parameter.
#
# A line that must keep the pattern carries `// lint-allow: <rule>` on the same line.
# Comment-only lines are skipped. The check is per line: a format string on a later line than
# `String(format:` is not seen.
#
# Usage: scripts/lint-lessons.sh [--self-test] [repo root]
#   Exits 1 and prints `file:line: [rule] text` for every finding; prints the finding count.

set -euo pipefail

TASK_SLEEP='Task(<[^>]*>)?\.sleep\((for|until):'
# A `%` not escaped as `%%`: preceded by an even number of `%`.
FORMAT_S='String\(format:.*([^%]|^)(%%)*%[-+ #0]*[0-9*]*(\.[0-9*]+)?s'
SAFE_TASK_SLEEP='Sources/SwiftStateTree/Support/SafeTaskSleep.swift'

# Runs one awk program of a rule over its stdin. When awk exits nonzero or writes to stderr (a
# syntax error does both), it prints `lint-lessons: awk failed in <rule>` as a finding instead of
# the rule's output: a rule that could not run must not pass (#1120).
run_rule_awk() {  # rule command args...
  local rule=$1 err result rc=0
  shift
  err=$(mktemp)
  result=$("$@" 2>"$err") || rc=$?
  if [[ $rc -ne 0 || -s $err ]]; then
    cat "$err" >&2
    echo "lint-lessons: awk failed in $rule"
  elif [[ -n $result ]]; then
    echo "$result"
  fi
  rm -f "$err"
}

# Prints `rel:line: [rule] text` for each matching line of the files on stdin (NUL-separated).
# `grep -a` reads a file with a NUL byte or invalid UTF-8 as text, as it would any other, so its
# match is a plain finding instead of a "Binary file ... matches" line or a failure.
# grep's "no match" (exit 1) passes; a grep error (exit 2: a bad pattern, an unreadable file)
# prints `lint-lessons: grep failed in <rule>` as a finding, as `run_rule_awk` does for awk.
# xargs folds grep's 1 and 2 into one status, so each batch's grep runs in `sh`, which turns 1
# into 0 and an error into 255: xargs stops at 255 and exits nonzero (GNU and BSD alike).
scan() {
  local root=$1 rule=$2 pattern=$3 err matches rc=0
  err=$(mktemp)
  # shellcheck disable=SC2016 # sh program, not this shell's
  # `tr -d '\000'` drops a NUL byte a matching line holds: bash 3.2 drops it silently, but bash 4.4 and
  # later warn "ignored null byte in input" into the output. LC_ALL=C, since macOS tr rejects invalid
  # UTF-8. Under pipefail a grep error still reaches rc through xargs' 255.
  matches=$(xargs -0 sh -c 'grep -anHE -e "$0" -- "$@"; s=$?; [ "$s" -le 1 ] && exit 0; exit 255' "$pattern" 2>"$err" | LC_ALL=C tr -d '\000') || rc=$?
  if [[ $rc -ne 0 || -s $err ]]; then
    cat "$err" >&2
    rm -f "$err"
    echo "lint-lessons: grep failed in $rule"
    return
  fi
  rm -f "$err"
  [[ -n $matches ]] || return 0
  # LC_ALL=C: a line with bytes that aren't valid UTF-8 makes a multibyte awk fail (BSD awk's
  # "towc: multibyte conversion failure"); the rule works on bytes.
  printf '%s\n' "$matches" | LC_ALL=C run_rule_awk "$rule" awk -v root="$root/" -v rule="$rule" '
    {
      file = $0; sub(/:.*/, "", file)
      rest = substr($0, length(file) + 2)
      line = rest; sub(/:.*/, "", line)
      text = substr(rest, length(line) + 2)
      if (text ~ /^[ \t]*\/\//) next
      if (text ~ ("//.*lint-allow: " rule)) next
      sub(/^[ \t]+/, "", text)
      print substr(file, length(root) + 1) ":" line ": [" rule "] " text
    }'
}

# Prints `rel:line: [ticket-after-await] text` for each `.issue(` after an `await` in the same
# function, in the files on stdin (NUL-separated).
scan_ticket_after_await() {
  local root=$1
  # shellcheck disable=SC2016 # awk program, not shell
  LC_ALL=C run_rule_awk ticket-after-await xargs -0 awk -v root="$root/" '
    FNR == 1 { awaited = 0 }
    {
      text = $0
      if (text ~ /^[ \t]*\/\//) next
      code = text; sub(/\/\/.*/, "", code)
      if (code ~ /^[ \t]*((@[A-Za-z_]+(\([^)]*\))?|public|private|fileprivate|internal|package|static|class|override|nonisolated|mutating|final|convenience|required|isolated)[ \t]+)*(func[ \t]|init[ \t]*[(<?])/) awaited = 0
      at = match(code, /\.issue\(/)
      if (at > 0 && text !~ /\/\/.*lint-allow: ticket-after-await/) {
        before = substr(code, 1, at - 1)
        if (awaited || before ~ /(^|[^A-Za-z0-9_])await([ \t(]|$)/) {
          line = text; sub(/^[ \t]+/, "", line)
          print substr(FILENAME, length(root) + 1) ":" FNR ": [ticket-after-await] " line
        }
      }
      if (code ~ /(^|[^A-Za-z0-9_])await([ \t(]|$)/) awaited = 1
    }'
}

lint() {
  local root=$1 out
  out=$(
    find "$root/Sources" -name '*.swift' -not -path "$root/$SAFE_TASK_SLEEP" -not -path '*/.build/*' -print0 2>/dev/null \
      | scan "$root" task-sleep "$TASK_SLEEP"
    find "$root/Sources" "$root/Examples" -name '*.swift' -not -path '*/.build/*' -print0 2>/dev/null \
      | scan "$root" format-s "$FORMAT_S"
    find "$root/Sources/SwiftStateTreeTransport" -name '*.swift' -not -path '*/.build/*' -print0 2>/dev/null \
      | scan_ticket_after_await "$root"
  )
  local findings=0
  if [[ -n $out ]]; then
    echo "$out"
    findings=$(echo "$out" | wc -l | tr -d ' ')
  fi
  echo "lint-lessons: $findings finding(s)"
  [[ $findings -eq 0 ]]
}

self_test() {
  local tmp out status
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/seeded/Sources/A/Support" "$tmp/seeded/Sources/SwiftStateTree/Support" "$tmp/seeded/Examples/B/Sources"
  cat > "$tmp/seeded/Sources/A/Bad.swift" <<'SWIFT'
try await Task.sleep(for: .seconds(1))
let a = String(format: "%s", name)
let b = String(format: "%-27s|%.1f", name, x)
// try await Task.sleep(for: .seconds(1)) and String(format: "%s") in a comment
try await Task.sleep(for: .seconds(1)) // lint-allow: task-sleep
let c = String(format: "%@ %d", name, n)
let d = String(format: "%.2f%%", x)
try await Task<Never, Never>.sleep(for: .seconds(1))
print("lint-allow: task-sleep"); try await Task.sleep(for: .seconds(1))
let e = String(format: "100%%s", x)
let f = String(format: "%%%s", name)
try await Task.sleep(until: deadline, clock: .continuous)
try await Task<Never, Never>.sleep(until: deadline, clock: .continuous)
try await Task.sleep(until: deadline, clock: .continuous) // lint-allow: task-sleep
SWIFT
  echo 'try await Task.sleep(for: .seconds(1))' > "$tmp/seeded/Sources/SwiftStateTree/Support/SafeTaskSleep.swift"
  echo 'try await Task.sleep(for: .seconds(1))' > "$tmp/seeded/Sources/A/Support/SafeTaskSleep.swift"
  printf '%s\n' 'try await Task.sleep(for: .seconds(1))' 'print(String(format: "%5s", s))' > "$tmp/seeded/Examples/B/Sources/main.swift"
  mkdir -p "$tmp/seeded/Sources/SwiftStateTreeTransport"
  cat > "$tmp/seeded/Sources/SwiftStateTreeTransport/Tickets.swift" <<'SWIFT'
func before(_ k: Int) async {
    let t = tickets.ticket(for: k) ?? tickets.issue(k)
    await work(t)
}
private func after(_ k: Int) async {
    let entry = await read(k)
    let t = tickets.ticket(for: k) ?? tickets.issue(k)
}
func sameLine(_ k: Int) async {
    let e = await read(k); let t = tickets.issue(k)
}
func renews(_ t: Ticket) async {
    await work(t)
    let next = tickets.renew(t)
}
func allowed(_ k: Int) async {
    await work(k)
    // tickets.issue(k) in a comment
    let t = tickets.issue(k) // lint-allow: ticket-after-await
}
    init(k: Int) {
        let t = tickets.issue(k)
    }
func closure(_ k: Int) {
    Task { await work(k) }
    let t = tickets.issue(k)
}
SWIFT
  echo 'func f() async { await g(); let t = tickets.issue(1) }' > "$tmp/seeded/Sources/A/OtherModule.swift"
  local expected
  expected=$(cat <<'OUT'
Examples/B/Sources/main.swift:2: [format-s] print(String(format: "%5s", s))
Sources/A/Bad.swift:1: [task-sleep] try await Task.sleep(for: .seconds(1))
Sources/A/Bad.swift:2: [format-s] let a = String(format: "%s", name)
Sources/A/Bad.swift:3: [format-s] let b = String(format: "%-27s|%.1f", name, x)
Sources/A/Bad.swift:8: [task-sleep] try await Task<Never, Never>.sleep(for: .seconds(1))
Sources/A/Bad.swift:9: [task-sleep] print("lint-allow: task-sleep"); try await Task.sleep(for: .seconds(1))
Sources/A/Bad.swift:11: [format-s] let f = String(format: "%%%s", name)
Sources/A/Bad.swift:12: [task-sleep] try await Task.sleep(until: deadline, clock: .continuous)
Sources/A/Bad.swift:13: [task-sleep] try await Task<Never, Never>.sleep(until: deadline, clock: .continuous)
Sources/A/Support/SafeTaskSleep.swift:1: [task-sleep] try await Task.sleep(for: .seconds(1))
Sources/SwiftStateTreeTransport/Tickets.swift:7: [ticket-after-await] let t = tickets.ticket(for: k) ?? tickets.issue(k)
Sources/SwiftStateTreeTransport/Tickets.swift:10: [ticket-after-await] let e = await read(k); let t = tickets.issue(k)
Sources/SwiftStateTreeTransport/Tickets.swift:26: [ticket-after-await] let t = tickets.issue(k)
lint-lessons: 13 finding(s)
OUT
)
  set +e; out=$(lint "$tmp/seeded"); status=$?; set -e
  if [[ $status -eq 0 || "$(echo "$out" | LC_ALL=C sort)" != "$(echo "$expected" | LC_ALL=C sort)" ]]; then
    echo "lint-lessons self-test FAILED on the seeded tree (exit $status)"; echo "--- got"; echo "$out"; echo "--- expected"; echo "$expected"
    return 1
  fi
  # A clean tree passes: exit 0 and no findings.
  mkdir -p "$tmp/clean/Sources/A" "$tmp/clean/Examples/B"
  printf '%s\n' 'try await safeTaskSleep(for: .seconds(1))' 'let a = String(format: "%@ %d%%", name, n)' > "$tmp/clean/Sources/A/Good.swift"
  set +e; out=$(lint "$tmp/clean"); status=$?; set -e
  if [[ $status -ne 0 || "$out" != "lint-lessons: 0 finding(s)" ]]; then
    echo "lint-lessons self-test FAILED on the clean tree (exit $status)"; echo "$out"
    return 1
  fi
  # A rule whose awk fails fails the lint instead of passing it (#1120): a shim first on PATH
  # (xargs runs awk by PATH, so a shell function would not do) breaks the ticket-after-await program.
  mkdir -p "$tmp/bin"
  local real_awk
  real_awk=$(command -v awk)
  printf '%s\n' '#!/bin/sh' "case \"\$*\" in *ticket-after-await*) exec '$real_awk' 'BEGIN {' ;; esac" "exec '$real_awk' \"\$@\"" > "$tmp/bin/awk"
  chmod +x "$tmp/bin/awk"
  # The tree has a file in scope of ticket-after-await: BSD xargs (macOS) runs no command on empty
  # input, so without one the shimmed awk would never run there.
  mkdir -p "$tmp/broken/Sources/SwiftStateTreeTransport"
  echo 'func ok() {}' > "$tmp/broken/Sources/SwiftStateTreeTransport/Ok.swift"
  set +e; out=$(PATH="$tmp/bin:$PATH" lint "$tmp/broken" 2>&1); status=$?; set -e
  if [[ $status -eq 0 ]] || ! grep -q -F "lint-lessons: awk failed in ticket-after-await" <<<"$out"; then
    echo "lint-lessons self-test FAILED: a broken awk did not fail the lint (exit $status)"; echo "$out"
    return 1
  fi
  # A rule whose grep fails (a bad pattern here) fails the lint instead of passing it, and a valid
  # pattern that matches nothing still passes (#1105, Review on #1121).
  mkdir -p "$tmp/grep"
  echo 'let x = 1' > "$tmp/grep/A.swift"
  set +e; out=$(printf '%s\0' "$tmp/grep/A.swift" | scan "$tmp/grep" bad-pattern '(' 2>&1); status=$?; set -e
  if ! grep -q -F "lint-lessons: grep failed in bad-pattern" <<<"$out"; then
    echo "lint-lessons self-test FAILED: a broken grep pattern did not fail the rule (exit $status)"; echo "$out"
    return 1
  fi
  set +e; out=$(printf '%s\0' "$tmp/grep/A.swift" | scan "$tmp/grep" no-match 'nothing_matches_this' 2>&1); status=$?; set -e
  if [[ -n $out ]]; then
    echo "lint-lessons self-test FAILED: a pattern that matches nothing reported something (exit $status)"; echo "$out"
    return 1
  fi
  # A file with a NUL byte or bytes that aren't valid UTF-8 gives the plain finding (Review of #1144),
  # not a "Binary file ... matches" line, an awk multibyte failure or a "grep failed".
  mkdir -p "$tmp/binary"
  printf 'let a = 1\ntry await Task.sleep(for: .seconds(1))\n\0\n' > "$tmp/binary/NulElsewhere.swift"
  printf 'try await Task.sleep(for: .seconds(1)) // \377\376\n' > "$tmp/binary/BadUtf8.swift"
  printf 'try await Task.sleep(for: .seconds(1)) // a\0b\n' > "$tmp/binary/NulOnLine.swift"
  local binary_name binary_line
  for binary_name in NulElsewhere:2 BadUtf8:1 NulOnLine:1; do
    binary_line=${binary_name#*:}; binary_name=${binary_name%%:*}
    set +e; out=$(printf '%s\0' "$tmp/binary/$binary_name.swift" | scan "$tmp/binary" task-sleep "$TASK_SLEEP" 2>&1); status=$?; set -e
    if [[ $(grep -c . <<<"$out") -ne 1 ]] || ! grep -q -F "$binary_name.swift:$binary_line: [task-sleep] try await Task.sleep(for: .seconds(1))" <<<"$out"; then
      echo "lint-lessons self-test FAILED: $binary_name.swift didn't give its plain finding (exit $status)"; echo "$out"
      return 1
    fi
  done
  # The ticket-after-await rule reads such a file too: an awk that fails on invalid UTF-8 would fail
  # the lint (and fail closed) on a line a human can't see is wrong.
  mkdir -p "$tmp/tickets/Sources/SwiftStateTreeTransport"
  printf 'func f() async {\n    await work() // \377\376\n    let t = tickets.issue(1)\n}\n' > "$tmp/tickets/Sources/SwiftStateTreeTransport/BadUtf8.swift"
  set +e; out=$(lint "$tmp/tickets" 2>&1); status=$?; set -e
  if [[ $status -eq 0 ]] || ! grep -q -F "BadUtf8.swift:3: [ticket-after-await] let t = tickets.issue(1)" <<<"$out" || grep -q -F "awk failed" <<<"$out"; then
    echo "lint-lessons self-test FAILED: ticket-after-await didn't give its plain finding on invalid UTF-8 (exit $status)"; echo "$out"
    return 1
  fi
  echo "lint-lessons self-test passed"
}

if [[ ${1:-} == --self-test ]]; then
  self_test
else
  lint "$(cd "${1:-$(dirname "$0")/..}" && pwd)"
fi
