#!/usr/bin/env bash
# Fails on new wall-clock polls and bare sleeps in the Swift tests (Tests/, Examples/*/Tests), #457.
#
# A test that polls state against a deadline fails on a loaded runner while the order it asserts
# holds (#447). Tests wait on the event the code reports, or step a clock
# (Notes/solutions/2026-11-05-hold-points-not-timing-in-race-tests.md). Rules, per line:
#
#   clock-poll  a `while`, `guard` or `if` comparing `ContinuousClock.now`, `Date()` or a
#               `clock.now`.
#   yield-poll  a loop whose body spins on `Task.yield()`; on a one-line loop, any yield inside its
#               braces, whatever else the body does (#1571).
#   sleep-poll  `Task.sleep` or `safeTaskSleep` inside a `while`, `repeat` or `for … in` loop.
#   bare-sleep  `Task.sleep` or `safeTaskSleep` outside any loop: a fixed wait that stands in for
#               an event (#1399). A deliberate one carries a marker like any other site; a
#               sleep in a loop is a `sleep-poll`, not this. A marker on a sleep inside a
#               helper lets every caller of that helper through, on purpose: counting callers
#               would count every `raceDeadline` caller through HangBound's deadline sleep.
#   poll-helper a call to `pollUntil`, the shared condition poll (its own loop is marked). Prefer
#               an event (`TestGate`, `HoldPoints`); a new call needs a stated reason, like any
#               raised count (for example "no event to await").
#   helper-poll a call to a polling helper: a function whose body has a `sleep-poll` or a
#               `poll-helper` hit (#472), whether or not that line is marked: a wrapper around
#               `pollUntil` is a helper too. Its loop is one `sleep-poll` hit however many
#               tests call it, so each call counts too; a marker on the loop allows the loop,
#               not the calls, so a call is allowed only by a marker of its own. A `private` or `fileprivate` helper counts in its own file; any other one in
#               every file of its test target (`Tests/<Target>`, `Examples/<X>/Tests/<Target>`),
#               like a shared fixture's method. Two passes: the helpers are collected first, so a
#               call above the declaration, or in a file sorted before it, counts. `pollUntil`
#               keeps its own rule. Direct calls only: a function that calls a helper isn't a
#               helper itself. A `@Test` function is never a helper (#1105): nothing calls it, and
#               its name would make an unrelated `.name(` (an enum case) count.
#               A test-support helper in the library's `Sources/` counts in every test file: a
#               name in SOURCE_TEST_HELPERS, collected from `Sources/` like a test helper. A
#               listed name that no longer polls there fails, so the list can't go stale. Other
#               polling functions in `Sources/` (a product API's own deadline) aren't counted.
#
# A `for … in` loop counts as a loop: a poll spelled `for _ in 0..<N { if done { break }; sleep }`
# is the same wait with its deadline as an iteration count. Loops are tracked by brace depth.
# String literals (one-line and `"""` multi-line) and comments are ignored; raw strings
# (`#"…"#`) and `/* */` block comments are not recognized.
#
# A deliberate site carries `// wall-clock: <reason>`, with a non-empty reason, in a comment on
# the line or on a comment line directly above it; a marked loop allows every line inside it. A
# call to a polling helper is a site of its own: mark the call, not only the helper's loop.
# A loop that waits for something other than a condition (a `while true` sleep that ends when the
# task is cancelled) says so with `// wall-clock: not-a-poll: <reason>`: it allows the loop like
# any marker, and its function isn't collected as a polling helper, so its name can't make
# unrelated calls count. A real poll is never marked this way; a poll with a common name is renamed.
#
# Ratchet: scripts/wall-clock-baseline.txt holds the existing hits as `<file> <rule> <count>`.
# A count above its baseline (a file not listed counts 0) fails, with the new lines. A count
# below its baseline fails too, until the baseline is lowered in the same change (#458 burns
# it down). Raising the baseline passes, but loudly: with --base-baseline <file> (the base
# branch's copy), every count raised over it prints `BASELINE RAISED: <file> <rule> a→b` and a
# CI warning, and the PR states the reason.
#
# Usage: scripts/lint-wall-clock-tests.sh [--self-test | --write-baseline] [--base-baseline <file>] [repo root]

set -euo pipefail

BASELINE_REL='scripts/wall-clock-baseline.txt'

# Test-support polling helpers defined in the library's `Sources/` (see `helper-poll`).
SOURCE_TEST_HELPERS='waitForOutboundDrain'

# Prints `file:line: [rule] text` for every unmarked hit in the files named on stdin, one per
# line, relative to the current directory. With mode `collect`, prints `file<TAB>name<TAB>scope`
# instead for every function whose body has a `sleep-poll` or `poll-helper` hit, marked or not,
# unless it is marked `not-a-poll` (scope `file` for a private one, else `target`); mode `scan` reads those from the file $2 and reports calls to
# them as `helper-poll`.
scan_files() {
  # shellcheck disable=SC2016 # awk program, not shell
  xargs awk -v mode="$1" -v helpers_file="${2:-}" '
    BEGIN {
      if (helpers_file != "") {
        while ((getline pair < helpers_file) > 0) {
          split(pair, kv, "\t")
          if (kv[3] == "global") globalHelpers = globalHelpers " " kv[2]
          else if (kv[3] == "target") targetHelpers[target_of(kv[1])] = targetHelpers[target_of(kv[1])] " " kv[2]
          else helpers[kv[1]] = helpers[kv[1]] " " kv[2]
        }
      }
    }
    # The test target a file belongs to: `Tests/<Target>` or `Examples/<X>/Tests/<Target>`.
    function target_of(file,    parts, n) {
      n = split(file, parts, "/")
      if (parts[1] == "Examples" && n >= 4) return parts[1] "/" parts[2] "/" parts[3] "/" parts[4]
      return parts[1] "/" parts[2]
    }
    # Whether `code` calls one of the file`s polling helpers (not its declaration).
    function calls_helper(code,    names, n, i, name, t) {
      t = target_of(FILENAME)
      if (!(FILENAME in helpers) && !(t in targetHelpers) && globalHelpers == "") return 0
      n = split(helpers[FILENAME] " " targetHelpers[t] " " globalHelpers, names, " ")
      for (i = 1; i <= n; i++) {
        name = names[i]
        if (code ~ ("(^|[^A-Za-z0-9_])" name "[ \t]*[({]") && code !~ ("func[ \t]+" name "([^A-Za-z0-9_]|$)")) return 1
      }
      return 0
    }
    # Splits a line, with string literals emptied, into code (`c`) and its trailing comment (`cm`).
    function split_line(s,    i) {
      gsub(/"([^"\\]|\\.)*"/, "\"\"", s)
      i = index(s, "//")
      if (i) { c = substr(s, 1, i - 1); cm = substr(s, i) } else { c = s; cm = "" }
    }
    # A marker: `// wall-clock:` followed by a non-empty reason, in the comment part only.
    function has_marker(comment) { return comment ~ /^\/\/[ \t]*wall-clock:[ \t]*[^ \t]/ }
    # The `not-a-poll` form of the marker, with a non-empty reason.
    function has_notapoll(comment) { return comment ~ /^\/\/[ \t]*wall-clock:[ \t]*not-a-poll:[ \t]*[^ \t]/ }
    FNR == 1 { depth = 0; nloops = 0; prevMark = 0; prevNP = 0; inML = 0; nfuncs = 0; pendingTest = 0 }
    {
      raw = $0
      # A multi-line `"""` literal: its lines are string, not code. Keep the code before an
      # opening `"""` and after a closing one.
      line = raw
      if (inML) {
        i = index(line, "\"\"\"")
        if (!i) next
        line = substr(line, i + 3); inML = 0
      }
      n = gsub(/"""/, "\"\"\"", line)
      if (n % 2 == 1) { i = index(line, "\"\"\""); line = substr(line, 1, i - 1); inML = 1 }
      split_line(line)
      code = c
      marked = prevMark || has_marker(cm)
      notapoll = prevNP || has_notapoll(cm)
      if (code ~ /^[ \t]*$/ && cm != "") { prevMark = marked; prevNP = notapoll; next }
      prevMark = 0; prevNP = 0
      inMarked = 0; inNotAPoll = 0
      for (i = 1; i <= nloops; i++) { if (loopMarked[i]) inMarked = 1; if (loopNotAPoll[i]) inNotAPoll = 1 }
      isLoop = (code ~ /(^|[^A-Za-z0-9_.])(while|repeat)([^A-Za-z0-9_]|$)/) || (code ~ /(^|[^A-Za-z0-9_.])for[ \t].*[ \t]in[ \t]/)
      # A function declaration: its body is open while the depth stays above the line`s depth. A
      # declaration without a body (a protocol requirement) goes when its enclosing scope closes.
      # A `@Test` attribute, on this line or on the lines above (its arguments can span lines),
      # belongs to the next declaration: a `@Test` function is never a polling helper (#1105).
      if (code ~ /(^|[^A-Za-z0-9_])@Test([^A-Za-z0-9_]|$)/) pendingTest = 1
      if (match(code, /(^|[^A-Za-z0-9_])func[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
        decl = substr(code, RSTART, RLENGTH); sub(/^.*func[ \t]+/, "", decl)
        nfuncs++; funcName[nfuncs] = decl; funcDepth[nfuncs] = depth; funcOpened[nfuncs] = 0; funcLine[nfuncs] = FNR
        funcPrivate[nfuncs] = (code ~ /(^|[^A-Za-z0-9_])(private|fileprivate)[ \t]/)
        funcTest[nfuncs] = pendingTest; pendingTest = 0
      } else if (code ~ /(^|[^A-Za-z0-9_])(struct|class|enum|actor|extension|var|let|init)([^A-Za-z0-9_]|$)/) pendingTest = 0
      rule = ""
      if (code ~ /(^|[^A-Za-z0-9_.])pollUntil[ \t]*[({]/ && code !~ /func[ \t]+pollUntil/) rule = "poll-helper"
      else if (mode == "scan" && calls_helper(code)) rule = "helper-poll"
      else if (code ~ /(^|[^A-Za-z0-9_.])(while|guard|if)[ (!].*(ContinuousClock\.now|Date\(\)|[A-Za-z]*[cC]lock\.now)/) rule = "clock-poll"
      else if (isLoop && code ~ /\{.*(^|[^A-Za-z0-9_.])Task\.yield\(\)/) rule = "yield-poll"
      else if (code ~ /(Task\.sleep|safeTaskSleep)\(/ && (nloops > 0 || isLoop)) rule = "sleep-poll"
      else if (code ~ /(Task\.sleep|safeTaskSleep)\(/) rule = "bare-sleep"
      else if (code ~ /^[ \t]*(await[ \t]+)?Task\.yield\(\)/ && nloops > 0) rule = "yield-poll"
      if (rule != "" && mode == "collect") {
        # A poll that is marked still makes its function a polling helper: the marker allows
        # the loop, not every call to it. The innermost open function polls, one whose body
        # opens on this line included; `pollUntil` has its own rule.
        for (i = nfuncs; i > 0 && !funcOpened[i] && !(funcLine[i] == FNR && code ~ /\{/); i--) ;
        if ((rule == "sleep-poll" || rule == "poll-helper") && !notapoll && !inNotAPoll && i > 0 && !funcTest[i] && funcName[i] != "pollUntil" && !((FILENAME, funcName[i]) in seen)) {
          seen[FILENAME, funcName[i]] = 1
          print FILENAME "\t" funcName[i] "\t" (funcPrivate[i] ? "file" : "target")
        }
      } else if (rule != "" && !marked && !inMarked) {
        text = raw; sub(/^[ \t]+/, "", text)
        print FILENAME ":" FNR ": [" rule "] " text
      }
      opens = gsub(/\{/, "{", code); closes = gsub(/\}/, "}", code)
      if (isLoop && opens > closes) { nloops++; loopDepth[nloops] = depth + opens - closes; loopMarked[nloops] = marked; loopNotAPoll[nloops] = notapoll }
      depth += opens - closes
      while (nloops > 0 && depth < loopDepth[nloops]) nloops--
      if (nfuncs > 0 && !funcOpened[nfuncs] && depth > funcDepth[nfuncs]) funcOpened[nfuncs] = 1
      while (nfuncs > 0 && ((funcOpened[nfuncs] && depth <= funcDepth[nfuncs]) || depth < funcDepth[nfuncs])) nfuncs--
    }'
}

# Prints `file<TAB>name<TAB>global` for each SOURCE_TEST_HELPERS name that polls in `Sources/`,
# from the current directory.
source_test_helpers() {
  [[ -d Sources ]] || return 0
  find Sources -name '*.swift' -not -path '*/.build/*' | LC_ALL=C sort | { grep . || true; } |
    scan_files collect |
    awk -F'\t' -v keep=" $SOURCE_TEST_HELPERS " 'index(keep, " " $2 " ") { print $1 "\t" $2 "\tglobal" }'
}

# Fails for a SOURCE_TEST_HELPERS name that no longer polls in `Sources/` under $1.
check_source_test_helpers() {
  local found name status=0
  found=$(cd "$1" && source_test_helpers | cut -f2)
  for name in $SOURCE_TEST_HELPERS; do
    if ! grep -qx "$name" <<< "$found"; then
      echo "::error file=scripts/lint-wall-clock-tests.sh::SOURCE_TEST_HELPERS lists $name, which no longer polls in Sources/: remove it from the list"
      status=1
    fi
  done
  return $status
}

# Prints the hits under the repository root $1, sorted.
scan() {
  local tmp status=0
  tmp=$(mktemp -d)
  (
    cd "$1"
    {
      [[ -d Tests ]] && find Tests -name '*.swift' -not -path '*/.build/*'
      [[ -d Examples ]] && find Examples -path 'Examples/*/Tests/*' -name '*.swift' -not -path '*/.build/*'
    } | LC_ALL=C sort | { grep . || true; } > "$tmp/files"
    if [[ -s "$tmp/files" ]]; then
      # `scan` runs in a command substitution, where `set -e` is off: each step's status is
      # checked by hand, so an awk that fails (a syntax error does) fails the lint (#1120).
      scan_files collect < "$tmp/files" > "$tmp/helpers" || exit 1
      source_test_helpers >> "$tmp/helpers" || exit 1
      scan_files scan "$tmp/helpers" < "$tmp/files" || exit 1
    fi
  ) | LC_ALL=C sort -t: -k1,1 -k2,2n || status=1
  rm -rf "$tmp"
  if [[ $status -ne 0 ]]; then
    echo "lint-wall-clock-tests: awk failed in scan" >&2
    return 1
  fi
}

# Reads hits on stdin; prints `file rule count` per file and rule, sorted.
counts() {
  awk '{ file = $0; sub(/:.*/, "", file); rule = $0; sub(/^[^[]*\[/, "", rule); sub(/\].*/, "", rule); n[file " " rule]++ }
       END { for (k in n) print k, n[k] }' | LC_ALL=C sort
}

# Reads a baseline file, dropping comments and blank lines.
baseline_entries() {
  [[ -f $1 ]] || return 0
  grep -vE '^[[:space:]]*(#|$)' "$1" | LC_ALL=C sort || true
}

lint() {
  local root=$1 base_baseline=$2 hits current baseline status=0
  hits=$(scan "$root")
  check_source_test_helpers "$root" || status=1
  current=$(printf '%s\n' "$hits" | { grep . || true; } | counts)
  baseline=$(baseline_entries "$root/$BASELINE_REL")

  # Per file and rule: above the baseline fails with the lines; below it fails until lowered.
  local report
  report=$(join -a1 -a2 -e 0 -o 0,1.2,2.2 \
             <(printf '%s\n' "$current" | awk 'NF { print $1 "|" $2, $3 }' | LC_ALL=C sort) \
             <(printf '%s\n' "$baseline" | awk 'NF { print $1 "|" $2, $3 }' | LC_ALL=C sort) |
           awk '{ split($1, k, "|"); if ($2 > $3) print "over", k[1], k[2], $3, $2; else if ($2 < $3) print "under", k[1], k[2], $3, $2 }')
  if [[ -n $report ]]; then
    while read -r kind file rule was now; do
      if [[ $kind == over ]]; then
        echo "::error file=$file::$file: $now $rule hit(s), baseline $was. Wait on an event or a stepped clock, not on time; a deliberate site carries // wall-clock: <reason>"
        printf '%s\n' "$hits" | grep -F "$file:" | grep -F "[$rule]" || true
      else
        echo "::error file=$file::$file: $now $rule hit(s), baseline $was: lower $BASELINE_REL to $now in this change (scripts/lint-wall-clock-tests.sh --write-baseline)"
      fi
      status=1
    done <<< "$report"
  fi

  # Raises over the base branch's baseline: loud, not failing.
  if [[ -n $base_baseline ]]; then
    local raised
    raised=$(join -a1 -e 0 -o 0,1.2,2.2 \
               <(printf '%s\n' "$baseline" | awk 'NF { print $1 "|" $2, $3 }' | LC_ALL=C sort) \
               <(baseline_entries "$base_baseline" | awk 'NF { print $1 "|" $2, $3 }' | LC_ALL=C sort) |
             awk '{ split($1, k, "|"); if ($2 > $3) print k[1], k[2], $3, $2 }')
    if [[ -n $raised ]]; then
      while read -r file rule was now; do
        echo "BASELINE RAISED: $file $rule ${was}→${now}"
        echo "::warning file=$BASELINE_REL,title=Wall-clock baseline raised::$file $rule ${was}→${now}. State the reason in the PR body (Baseline raised: <reason>)."
      done <<< "$raised"
    fi
  fi

  local total
  total=$(printf '%s\n' "$hits" | grep -c . || true)
  echo "lint-wall-clock-tests: $total hit(s), $(printf '%s\n' "$baseline" | awk 'NF { s += $3 } END { print s + 0 }') in the baseline"
  return $status
}

write_baseline() {
  local root=$1
  {
    echo "# Wall-clock polls and bare sleeps in tests that predate the check (#457, #1399), as <file> <rule> <count>."
    echo "# Counts only go down: rewrite a poll to wait on an event (#458), then lower its count."
    echo "# Regenerate with scripts/lint-wall-clock-tests.sh --write-baseline."
    scan "$root" | counts
  } > "$root/$BASELINE_REL"
  echo "wrote $BASELINE_REL"
}

self_test() {
  local tmp out status
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/t/Tests/A" "$tmp/t/Examples/G/Tests/B" "$tmp/t/Examples/G/Sources" "$tmp/t/scripts"
  cat > "$tmp/t/Tests/A/Polls.swift" <<'SWIFT'
func a() async {
    while ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    guard try await withinDeadline("x", { () async -> Void in
        while await !keeper.isDone() { await Task.yield() }
    }) != nil else { return }
    repeat {
        await Task.yield()
    } while !done
    while Date() < end { }
    // wall-clock: a hang guard, far past any stall
    while !(await condition()), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    while true { try await safeTaskSleep(for: .seconds(60)) } // wall-clock: stuck until cancelled
    try await Task.sleep(for: .milliseconds(5))
    let s = "while ContinuousClock.now < x { }"
    // while ContinuousClock.now < deadline {
    for x in xs { try await Task.sleep(for: .milliseconds(1)) }
    for _ in 0..<20 { await Task.yield() }
    while Date() < end { } // see "// wall-clock: in a string"
    while Date() < end { } // wall-clock:
    let fixture = """
        while Date() < end { await Task.yield() } {
        """
    try await Task.sleep(for: .milliseconds(5))
    for frame in frames(for: x) { send(frame) }
    try #require(await pollUntil { done })
}
func pollUntil(_ condition: () async -> Bool) async -> Bool { true }
SWIFT
  # A one-line loop with other statements around its yield is still a yield-poll (#1571); a
  # one-line loop without a yield, and a yield in a closure on a non-loop line, are not.
  # Line 6 over-counts (its yield is after the loop's `}`); mark such a line with a wall-clock
  # marker if it ever appears. Stopping the match at the first `}` would drop it, but would miss
  # line 7, a closure before the yield inside the loop: a silent miss is worse than a markable
  # over-count (#1572 review).
  cat > "$tmp/t/Tests/A/OneLine.swift" <<'SWIFT'
func b() async throws {
    while !f() { try Task.checkCancellation(); await Task.yield() }
    while !f() { await Task.yield(); tick() }
    for x in xs { send(x) }
    let t = Task { await Task.yield() }
    while f() { tick() }; await Task.yield()
    while !f() { g { y() }; await Task.yield() }
}
SWIFT
  # A file's own polling helper (#472): each call counts, the first one above the declaration. A
  # helper whose loop is marked is still a helper: `guardedUser` calls it unmarked and counts,
  # `guardedMarked` and `guardedMarkedAbove` mark the call and don't. So is a wrapper around
  # `pollUntil` (`pollWrapper`): `wrapperUser` counts, `wrapperMarked` doesn't. A loop marked
  # `not-a-poll` keeps its function out (`stuckUser` doesn't count); one with no reason doesn't.
  # A sleep outside a loop is a `bare-sleep`; a marked one (same line or the line above) isn't.
  cat > "$tmp/t/Tests/A/Bare.swift" <<'SWIFT'
func b() async throws {
    try await Task.sleep(for: .seconds(1))
    try await Task.sleep(for: .seconds(1)) // wall-clock: no event to await
    // wall-clock: no event to await
    try await safeTaskSleep(for: .seconds(1))
    try? await safeTaskSleep(for: .seconds(1))
}
SWIFT
  cat > "$tmp/t/Tests/A/Helpers.swift" <<'SWIFT'
func early() async {
    await waitFor(3)
}
private func waitFor(_ n: Int) async {
    while count < n {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
func quiet() { while busy { step() } }
protocol Waits {
    func wait()
}
func callers() async {
    await waitFor(1)
    await fixture.waitFor(2)
    await waitFor(4) // wall-clock: a hang guard
    quiet()
    let waitForLabel = "waitFor(5)"
}
func outer() async {
    func inner() async { while busy { try? await Task.sleep(for: .seconds(1)) } }
    await inner()
}
func user() async { await outer() }
func guarded() async {
    // wall-clock: a hang guard, far past any stall
    while !done {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
func guardedUser() async { await guarded() }
func sharedUser() async throws { try await fixture.waitUntilHeld() }
func guardedMarked() async { await guarded() } // wall-clock: no event to await
func guardedMarkedAbove() async {
    // wall-clock: no event to await
    await guarded()
}
private func pollWrapper(_ n: Int) async -> Bool {
    // wall-clock: the shared poll, wrapped
    await pollUntil { count >= n }
}
func wrapperUser() async { _ = await pollWrapper(1) }
func wrapperMarked() async { _ = await pollWrapper(2) } // wall-clock: no event to await
func stuckForever() async throws {
    while true { try await Task.sleep(for: .seconds(60)) } // wall-clock: not-a-poll: ends when cancelled
}
func stuckUser() async throws { try await stuckForever() }
func emptyReason() async throws {
    while true { try await Task.sleep(for: .seconds(60)) } // wall-clock: not-a-poll:
}
func emptyReasonUser() async throws { try await emptyReason() }
SWIFT
  # A `@Test` function is never a helper (#1105): its body may poll, but nothing calls it, and
  # its name (`room`) would make an unrelated `.room(` (an enum case) count as a helper poll.
  cat > "$tmp/t/Tests/A/TestRow.swift" <<'SWIFT'
@Test("a row whose body polls")
func room() async {
    // wall-clock: no event to await
    #expect(await pollUntil { done })
}
@Test func seat() async { while busy { try? await Task.sleep(for: .seconds(1)) } }
enum Key {
    case room(Int)
    case seat(Int)
}
func usesCases() { _ = Key.room(1); _ = Key.seat(2) }
SWIFT
  # A non-private helper counts in every file of its target, not in another target.
  cat > "$tmp/t/Tests/A/Shared.swift" <<'SWIFT'
struct Fixture {
    func waitUntilHeld() async throws {
        while !held { try await Task.sleep(for: .milliseconds(1)) }
    }
}
func privateElsewhere() async { await waitFor(6) }
SWIFT
  mkdir -p "$tmp/t/Tests/C"
  printf '%s\n' 'func other() async throws { try await fixture.waitUntilHeld() }' > "$tmp/t/Tests/C/Other.swift"
  mkdir -p "$tmp/t/Examples/G/Tests/D"
  printf '%s\n' 'func settle() async { while busy { try? await Task.sleep(for: .seconds(1)) } }' 'func near() async { await settle() }' > "$tmp/t/Examples/G/Tests/B/Settle.swift"
  printf '%s\n' 'func far() async { await settle() }' > "$tmp/t/Examples/G/Tests/D/Far.swift"
  printf '%s\n' 'while clock.now < deadline { await Task.yield() }' > "$tmp/t/Examples/G/Tests/B/E.swift"
  printf '%s\n' 'while ContinuousClock.now < deadline { }' > "$tmp/t/Examples/G/Sources/NotATest.swift"
  # A listed test-support helper in the library's Sources/ counts in every test file; a product
  # API's own deadline there doesn't.
  mkdir -p "$tmp/t/Sources/M"
  cat > "$tmp/t/Sources/M/Drain.swift" <<'SWIFT'
public func waitForOutboundDrain() async -> Bool {
    while backlog > 0 { try? await safeTaskSleep(for: .milliseconds(1)) }
    return true
}
public func debugFreeze() async {
    while busy { try? await safeTaskSleep(for: .milliseconds(1)) }
}
SWIFT
  printf '%s\n' 'func drains() async { _ = await adapter.waitForOutboundDrain() }' 'func freezes() async { await keeper.debugFreeze() }' > "$tmp/t/Examples/G/Tests/D/Drains.swift"
  local expected
  expected=$(cat <<'OUT'
Examples/G/Tests/B/E.swift:1: [clock-poll] while clock.now < deadline { await Task.yield() }
Examples/G/Tests/B/Settle.swift:1: [sleep-poll] func settle() async { while busy { try? await Task.sleep(for: .seconds(1)) } }
Examples/G/Tests/B/Settle.swift:2: [helper-poll] func near() async { await settle() }
Examples/G/Tests/D/Drains.swift:1: [helper-poll] func drains() async { _ = await adapter.waitForOutboundDrain() }
Tests/A/Bare.swift:2: [bare-sleep] try await Task.sleep(for: .seconds(1))
Tests/A/Bare.swift:6: [bare-sleep] try? await safeTaskSleep(for: .seconds(1))
Tests/A/Helpers.swift:2: [helper-poll] await waitFor(3)
Tests/A/Helpers.swift:6: [sleep-poll] try? await Task.sleep(for: .milliseconds(5))
Tests/A/Helpers.swift:14: [helper-poll] await waitFor(1)
Tests/A/Helpers.swift:15: [helper-poll] await fixture.waitFor(2)
Tests/A/Helpers.swift:21: [sleep-poll] func inner() async { while busy { try? await Task.sleep(for: .seconds(1)) } }
Tests/A/Helpers.swift:22: [helper-poll] await inner()
Tests/A/Helpers.swift:31: [helper-poll] func guardedUser() async { await guarded() }
Tests/A/Helpers.swift:32: [helper-poll] func sharedUser() async throws { try await fixture.waitUntilHeld() }
Tests/A/Helpers.swift:42: [helper-poll] func wrapperUser() async { _ = await pollWrapper(1) }
Tests/A/Helpers.swift:51: [helper-poll] func emptyReasonUser() async throws { try await emptyReason() }
Tests/A/OneLine.swift:2: [yield-poll] while !f() { try Task.checkCancellation(); await Task.yield() }
Tests/A/OneLine.swift:3: [yield-poll] while !f() { await Task.yield(); tick() }
Tests/A/OneLine.swift:6: [yield-poll] while f() { tick() }; await Task.yield()
Tests/A/OneLine.swift:7: [yield-poll] while !f() { g { y() }; await Task.yield() }
Tests/A/Polls.swift:2: [clock-poll] while ContinuousClock.now < deadline {
Tests/A/Polls.swift:3: [sleep-poll] try? await Task.sleep(for: .milliseconds(5))
Tests/A/Polls.swift:6: [yield-poll] while await !keeper.isDone() { await Task.yield() }
Tests/A/Polls.swift:9: [yield-poll] await Task.yield()
Tests/A/Polls.swift:11: [clock-poll] while Date() < end { }
Tests/A/Polls.swift:17: [bare-sleep] try await Task.sleep(for: .milliseconds(5))
Tests/A/Polls.swift:20: [sleep-poll] for x in xs { try await Task.sleep(for: .milliseconds(1)) }
Tests/A/Polls.swift:21: [yield-poll] for _ in 0..<20 { await Task.yield() }
Tests/A/Polls.swift:22: [clock-poll] while Date() < end { } // see "// wall-clock: in a string"
Tests/A/Polls.swift:23: [clock-poll] while Date() < end { } // wall-clock:
Tests/A/Polls.swift:27: [bare-sleep] try await Task.sleep(for: .milliseconds(5))
Tests/A/Polls.swift:29: [poll-helper] try #require(await pollUntil { done })
Tests/A/Shared.swift:3: [sleep-poll] while !held { try await Task.sleep(for: .milliseconds(1)) }
Tests/A/TestRow.swift:6: [sleep-poll] @Test func seat() async { while busy { try? await Task.sleep(for: .seconds(1)) } }
OUT
)
  out=$(scan "$tmp/t")
  if [[ "$out" != "$expected" ]]; then
    echo "lint-wall-clock-tests self-test FAILED: scan"; echo "--- got"; echo "$out"; echo "--- expected"; echo "$expected"
    return 1
  fi

  # The baseline as written passes.
  write_baseline "$tmp/t" > /dev/null
  set +e; out=$(lint "$tmp/t" ""); status=$?; set -e
  if [[ $status -ne 0 || "$out" != "lint-wall-clock-tests: 34 hit(s), 34 in the baseline" ]]; then
    echo "lint-wall-clock-tests self-test FAILED: at the baseline (exit $status)"; echo "$out"
    return 1
  fi

  # A new poll fails and prints its line.
  cp -R "$tmp/t" "$tmp/over"
  printf '%s\n' 'while ContinuousClock.now < later { }' >> "$tmp/over/Tests/A/Polls.swift"
  set +e; out=$(lint "$tmp/over" ""); status=$?; set -e
  if [[ $status -eq 0 ]] || ! grep -q '^::error file=Tests/A/Polls.swift::Tests/A/Polls.swift: 5 clock-poll hit(s), baseline 4' <<< "$out" \
     || ! grep -qF 'Tests/A/Polls.swift:32: [clock-poll] while ContinuousClock.now < later { }' <<< "$out"; then
    echo "lint-wall-clock-tests self-test FAILED: a new poll (exit $status)"; echo "$out"
    return 1
  fi

  # A removed poll fails until the baseline is lowered.
  cp -R "$tmp/t" "$tmp/under"
  rm "$tmp/under/Examples/G/Tests/B/E.swift"
  set +e; out=$(lint "$tmp/under" ""); status=$?; set -e
  if [[ $status -eq 0 ]] || ! grep -q '^::error file=Examples/G/Tests/B/E.swift::Examples/G/Tests/B/E.swift: 0 clock-poll hit(s), baseline 1: lower' <<< "$out"; then
    echo "lint-wall-clock-tests self-test FAILED: a removed poll (exit $status)"; echo "$out"
    return 1
  fi

  # A listed Sources/ helper that no longer polls fails, so the list can't go stale.
  cp -R "$tmp/t" "$tmp/stale"
  printf '%s\n' 'public func waitForOutboundDrain() async -> Bool { await writer.waitForIdle(); return true }' > "$tmp/stale/Sources/M/Drain.swift"
  write_baseline "$tmp/stale" > /dev/null
  set +e; out=$(lint "$tmp/stale" ""); status=$?; set -e
  if [[ $status -eq 0 ]] || ! grep -q '^::error file=scripts/lint-wall-clock-tests.sh::SOURCE_TEST_HELPERS lists waitForOutboundDrain, which no longer polls' <<< "$out"; then
    echo "lint-wall-clock-tests self-test FAILED: a stale Sources/ helper (exit $status)"; echo "$out"
    return 1
  fi

  # A raised baseline passes, and says so against the base branch's copy.
  cp -R "$tmp/t" "$tmp/raised"
  cp "$tmp/t/$BASELINE_REL" "$tmp/base-baseline.txt"
  printf '%s\n' 'while ContinuousClock.now < later { }' >> "$tmp/raised/Tests/A/Polls.swift"
  write_baseline "$tmp/raised" > /dev/null
  set +e; out=$(lint "$tmp/raised" "$tmp/base-baseline.txt"); status=$?; set -e
  if [[ $status -ne 0 ]] || ! grep -qx 'BASELINE RAISED: Tests/A/Polls.swift clock-poll 4→5' <<< "$out" \
     || ! grep -q '^::warning file=scripts/wall-clock-baseline.txt,title=Wall-clock baseline raised::' <<< "$out"; then
    echo "lint-wall-clock-tests self-test FAILED: a raised baseline (exit $status)"; echo "$out"
    return 1
  fi
  # And an unchanged baseline prints no raise.
  set +e; out=$(lint "$tmp/t" "$tmp/base-baseline.txt"); status=$?; set -e
  if [[ $status -ne 0 ]] || grep -q 'BASELINE RAISED' <<< "$out"; then
    echo "lint-wall-clock-tests self-test FAILED: an unchanged baseline (exit $status)"; echo "$out"
    return 1
  fi
  # A scan whose awk fails fails the lint instead of passing it (#1120): a shim first on PATH
  # breaks the collect pass of `scan_files`.
  mkdir -p "$tmp/bin"
  local real_awk
  real_awk=$(command -v awk)
  printf '%s\n' '#!/bin/sh' "case \"\$*\" in *mode=collect*) exec '$real_awk' 'BEGIN {' ;; esac" "exec '$real_awk' \"\$@\"" > "$tmp/bin/awk"
  chmod +x "$tmp/bin/awk"
  set +e; out=$(PATH="$tmp/bin:$PATH" lint "$tmp/t" "" 2>&1); status=$?; set -e
  if [[ $status -eq 0 ]] || ! grep -q -F "lint-wall-clock-tests: awk failed in scan" <<< "$out"; then
    echo "lint-wall-clock-tests self-test FAILED: a broken awk did not fail the lint (exit $status)"; echo "$out"
    return 1
  fi
  echo "lint-wall-clock-tests self-test passed"
}

mode=lint base_baseline="" root=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --self-test) mode=self-test ;;
    --write-baseline) mode=write-baseline ;;
    --base-baseline) base_baseline=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift ;;
    *) root=$1 ;;
  esac
  shift
done
root=$(cd "${root:-$(dirname "$0")/..}" && pwd)
case $mode in
  self-test) self_test ;;
  write-baseline) write_baseline "$root" ;;
  lint) lint "$root" "$base_baseline" ;;
esac
