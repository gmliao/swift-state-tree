#!/usr/bin/env bash
# CI's build-free checks, run locally before a push (to main or a PR branch), so a check that only
# CI runs can't turn main red after the push. No build, no build slot.
#
# Always (cheap, as CI runs them on every push):
#   lessons     scripts/lint-lessons.sh --self-test, then the repository (CI: build › Lint lessons)
#   solutions-index  scripts/solutions-index.py --self-test, then --check: every entry of
#               Notes/solutions/ has well-formed front matter (CI: the Plan index workflow)
#   wall-clock  scripts/lint-wall-clock-tests.sh --self-test, then with the base's baseline
#               (CI: wall-clock-tests)
#   turns       scripts/lint-turns.sh --self-test, then the repository (CI: build › Lint turns); a
#               line-reading pre-filter: the SwiftSyntax lint tests are authoritative
#   gate-close  scripts/gate-close-census.sh --self-test, then Sources (CI: build › Gate-close census)
#   fortesting  scripts/check-fortesting-ratchet.py --self-test, then Sources against
#               scripts/fortesting-baseline.txt, one line per file, with the base's baseline for
#               the raise warning (CI: build › ForTesting ratchet)
#   keeper-entry  scripts/lint-keeper-entry.py --self-test, then Tests against
#               scripts/keeper-entry-baseline.txt, one line per file and rule: the raw keeper
#               calls that bypass KeeperTestHarness only go down (#1319), with the base's baseline
#               for the raise warning (CI: build › Keeper entry ratchet)
#   order-proxies  scripts/check-order-proxies.py --self-test, then Tests and Examples against
#               scripts/order-proxies-baseline.txt: a release ordered on a frozen settle or a
#               count poll instead of the event the row asserts (#1399) (CI: build › Order proxies)
#   debug-only-uses  scripts/check-debug-only-uses.py --self-test, then Sources and Tests against
#               scripts/debug-only-uses-baseline.txt: a declaration that exists only under
#               #if DEBUG, used from code a release build compiles (#1711, #1700) (CI: build › Debug-only uses)
#   timelimit-hangbound  scripts/check-timelimit-hangbound.py --self-test, then Tests: every
#               `.timeLimit` is longer than the largest hang bound (60 s, read from its source), so a
#               wait's named failure doesn't race "Time limit was exceeded" (#1105)
#   citations   scripts/check-citations.py --self-test, then the checked documents: each citation's
#               token occurs once in its file or scope, and no line numbers (#1720) (CI: lints ›
#               Citations; plan-index.yml › citations)
#   blocking-waits  scripts/check-blocking-waits.py --self-test, then Tests: no semaphore wait,
#               usleep or Thread.sleep outside a `blocking-wait:` marker (an exit-test child, a
#               thread the test owns) or scripts/blocking-waits-baseline.txt, which only shrinks:
#               a blocked pool thread can starve the work it waits for (#1721) (CI: lints ›
#               Blocking waits)
#   turns-doc-blocks  scripts/check-turns-doc-blocks.py --self-test, then the repository: every
#               Swift block of the Turns docs appears in a tested file, the comparison
#               SwiftStateTurnsTests makes after a build (CI: build › swift test)
#   turns-generic  scripts/check-turns-generic-machines.py --self-test, then the repository: no
#               generic type conforms to TurnActor, and every TurnMachine conformer carries
#               @TurnMachine, each outside its exact list, as does each use of the macro's
#               opt-out (#1097 §8.1, #954 step 2b)
#               (CI: build › Generic turn machines)
#   unordered-iteration  scripts/check-unordered-iteration.py --self-test, then the output-path
#               files of SwiftStateTreeTransport: every Dictionary or Set iteration is sorted
#               or carries `// unordered: <tag>` from a fixed set (#1580)
#               (CI: build › Unordered iteration)
#   register-session  scripts/check-register-session-callers.py --self-test, then the repository:
#               reject calls to the removed adapter registration and _registerSessionQueued
#               outside Tests/ and Notes/ (#1312 q2g, #1333) (CI: build › Register-session callers)
#   submodels   scripts/lint-submodels.py --self-test, then the repository: no whole replacement of
#               a keeper sub-model, and no side, behavior, logger, probe or fileprivate in a
#               sub-model's file (#1382) (CI: build › Keeper sub-models)
#   plan-index  scripts/check-plan-index.sh --self-test, then Notes/plans/README.md: one row per plan
#               and no conflict marker; scripts/plans-index.py --self-test (CI: the Plan index workflow)
#   plan-probes scripts/check-plan-probes.sh --self-test, then the plans this push changes: as a
#               hook, since the remote head the push replaces (`--since <remote sha>`, as CI's Plan
#               index workflow checks each push on its own), so a later revision that adds no Probes
#               entry fails here (#1037, #1065); a new branch, or command-line use, checks since the
#               base's merge base. Each changed plan adds a Probes entry, and a new plan has a
#               Probes section and a Status line
#   prose-readers  scripts/check-prose-readers.py --self-test, then the repository: every reader of
#               a prose-looking file names the exclude of scripts/ci-prose-paths.txt that covers it
#               (CI: build › Prose readers)
#   workflow-permissions  scripts/check-workflow-permissions.py --self-test, then the workflows:
#               every local reusable-workflow call grants what the called workflow's permissions
#               blocks ask for, or GitHub fails the run at startup (#1079) (CI: build › Workflow
#               call permissions)
#   image-pin   scripts/check-ci-image-pin.sh --self-test, then the repository: one Swift image
#               digest in the workflows and the Dockerfiles, named by every SwiftPM cache key
#               (CI: the Image pin workflow)
#   variant-selection  scripts/check-variant-test-selection.sh --self-test, then the repository: the
#               build job's variant runs read nothing the left-out tests could (a TransportAdapter
#               built without transportEnvConfig outside the filtered targets, R1, and the rest of
#               R1-R3 and E1-E5). Python, plus `swift package dump-package` for the test targets'
#               dependencies: that compiles Package.swift with swiftc (a few seconds), builds no
#               target and needs no build slot; fails, not skips, when `swift` is missing
#               (CI: build › The variant runs left out can't read their variable)
#   text-encoding  scripts/lint-text-encoding.py --self-test, then deep-research/ and scripts/:
#               Python text I/O without encoding= (a non-UTF-8 locale, such as cp950 on Windows,
#               breaks it). Not in CI yet.
#   classify    scripts/classify-golden-changes.py --self-test: the golden-change classes, the
#               recordPayload class for #700 K1a included, on fixtures. Not in CI yet.
#   ShellCheck  every tracked script, plus new untracked ones, outside CI's exclusion; an excluded
#               script with no findings fails (CI: shellcheck). The exclusion is read from the
#               workflow, so it can't drift. Needs ShellCheck 0.11.0, the version CI pins: a missing or
#               other version is refused up front (exit 2) when this topic is selected. Skipped
#               when no .sh/.bash file and not the workflow changed: CI's result can't differ from
#               the base's then, so a host without ShellCheck can push other changes.
# When the change reaches them (files changed since the merge base with <base>, committed or not):
#   deep-research  deep-research/** changed: deep-research/run-tests.sh (every test file, Linux-gated
#               classes forced off Linux)
#   readers     deep-research didn't change: each deep-research test that reads files outside
#               deep-research/ runs when one of the paths it reads changed (the table below): the
#               server env list against Sources (#513), the pipefail-reader check against every
#               tracked shell script, `bash -n` over every workflow's bash `run:` blocks, the
#               sync-lag defaults against Sources and ws-loadtest, the state-shape fixtures, and
#               the ignore rules the record paths rely on
# Not covered (the build-slot verification and the push's own CI): swift build and test (with
# them the SwiftSyntax lint tests), E2E, generated schemas and codegen, the TypeScript SDK and
# ws-loadtest tests.
#
# As a pre-push hook, git writes one `<local ref> <local sha> <remote ref> <remote sha>` line per
# ref to stdin before it starts the script. The checks then run on the commits being pushed, not on
# the checkout (#856):
#   - a pushed sha other than HEAD is checked in a temporary detached worktree, removed on exit;
#   - HEAD is checked the same way when the checkout has uncommitted or untracked changes, so a
#     fix or a broken file that isn't in the pushed commit can't change the result; a clean checkout
#     is checked in place;
#   - a deleted ref (all-zero local sha) is skipped.
# Command-line use is unchanged: the checkout is checked, uncommitted changes included. Stdin is
# not what tells the two apart (`! -t 0` is also true for `ssh host cmd`, a background job or an
# agent with an open pipe, which never ends): the first read waits 5 seconds for a ref line, and
# none means command-line use. A worktree run executes this checkout's copy of the script against
# the pushed commit's files, so the helper scripts it calls (lint-*.sh, check-*.sh, the Python
# checks) are the pushed commit's own: when a push changes them, one run mixes the two versions.
#
# Before any check, a preflight verifies the contributor tools every run needs (AGENTS.md,
# "Contributor tools"): python3 >= 3.12 and swift >= 6.4. ShellCheck 0.11.0 is checked the same way
# but only when the shellcheck topic is selected, so a host without it can still push other changes.
# One line per missing prerequisite, then exit 2, instead of a traceback per check. It runs under macOS /bin/bash 3.2 (no bash 4 features) and
# needs no external command, so its self-test can run it with only shims on PATH.
#
# Usage: scripts/pre-push-checks.sh [base]   (default origin/main; run `git fetch` first)
#        scripts/pre-push-checks.sh --self-test   (the preflight against shim tools)
# Tests: scripts/test-pre-push-checks.sh
set -uo pipefail
# git exports GIT_DIR to a hook run from a linked worktree. Drop git's repository variables, so
# neither these commands nor a test's own `git init` or `git commit` in a temporary directory
# reach that repository (a deep-research test once set core.bare on the clone that way).
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars)
# Python's own text I/O in UTF-8 whatever the host's locale (belt and braces: the lint below keeps
# deep-research/ and scripts/ explicit).
export PYTHONUTF8=1
self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
# PRE_PUSH_CHECKS_ROOT is set only by this script's own worktree runs, below.
root="${PRE_PUSH_CHECKS_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

# Prerequisites of the checks below. Prints one line per missing one and returns 1 if any is.
# Pure bash (no sed, grep or awk): a tool that is absent can't be told apart from a missing
# helper otherwise, and bash 3.2 has [[ =~ ]] with the pattern in a variable.
preflight() {
  local out re rc=0
  re='Python ([0-9]+)\.([0-9]+)'
  if out="$(python3 --version 2>&1)" && [[ $out =~ $re ]]; then
    if [ "${BASH_REMATCH[1]}" -lt 3 ] || { [ "${BASH_REMATCH[1]}" -eq 3 ] && [ "${BASH_REMATCH[2]}" -lt 12 ]; }; then
      echo "pre-push-checks: needs python3 >= 3.12 (found ${out#Python })"
      rc=1
    fi
  else
    echo "pre-push-checks: needs python3 >= 3.12 (not found)"
    rc=1
  fi
  re='[Ss]wift version ([0-9]+)\.([0-9]+)'
  if out="$(swift --version 2>&1)" && [[ $out =~ $re ]]; then
    if [ "${BASH_REMATCH[1]}" -lt 6 ] || { [ "${BASH_REMATCH[1]}" -eq 6 ] && [ "${BASH_REMATCH[2]}" -lt 4 ]; }; then
      echo "pre-push-checks: needs swift >= 6.4 first on PATH (found ${BASH_REMATCH[1]}.${BASH_REMATCH[2]})"
      rc=1
    fi
  else
    echo "pre-push-checks: needs swift >= 6.4 first on PATH (not found)"
    rc=1
  fi
  return $rc
}

# ShellCheck, needed only when the shellcheck topic runs (checked there, so a host without it, or
# with another version, can still push changes that don't reach that topic).
check_shellcheck() {
  local out re rc=0
  re='version: ([0-9][0-9.]*)'
  if out="$(shellcheck --version 2>&1)" && [[ $out =~ $re ]]; then
    if [ "${BASH_REMATCH[1]}" != 0.11.0 ]; then
      echo "pre-push-checks: needs shellcheck 0.11.0, the version CI pins (found ${BASH_REMATCH[1]})"
      rc=1
    fi
  else
    echo "pre-push-checks: needs shellcheck 0.11.0, the version CI pins (not found)"
    rc=1
  fi
  return $rc
}

preflight_self_test() {
  local tmp bin fail=0 out rc
  tmp="$(mktemp -d)"
  bin="$tmp/bin"
  mkdir -p "$bin"
  trap 'rm -rf "$tmp"' RETURN
  shim() {  # name, first line of its --version output
    printf '#!/bin/sh\necho "%s"\n' "$2" > "$bin/$1"
    chmod +x "$bin/$1"
  }
  expect() {  # case, wanted exit, wanted output (whole), [function, default preflight]
    out="$(PATH="$bin" "${4:-preflight}" 2>&1)"
    rc=$?
    if [ "$rc" -eq "$2" ] && [ "$out" = "$3" ]; then
      echo "ok   preflight $1"
    else
      echo "FAIL preflight $1: exit $rc (wanted $2), output:"
      echo "$out"
      fail=1
    fi
  }
  good_py='Python 3.12.1'; good_sc='version: 0.11.0'; good_sw='Swift version 6.4.3 (swift-6.4.3-RELEASE)'
  shim python3 "$good_py"; shim shellcheck "$good_sc"; shim swift "$good_sw"
  expect all-good 0 ""
  shim python3 'Python 3.9.6'
  expect old-python 1 "pre-push-checks: needs python3 >= 3.12 (found 3.9.6)"
  shim python3 'Python 3.13.18'
  expect newer-python 0 ""
  shim python3 "$good_py"
  expect good-shellcheck 0 "" check_shellcheck
  rm "$bin/shellcheck"
  expect no-shellcheck-preflight-still-passes 0 ""
  expect missing-shellcheck 1 "pre-push-checks: needs shellcheck 0.11.0, the version CI pins (not found)" check_shellcheck
  shim shellcheck 'version: 0.10.0'
  expect wrong-shellcheck 1 "pre-push-checks: needs shellcheck 0.11.0, the version CI pins (found 0.10.0)" check_shellcheck
  shim shellcheck "$good_sc"
  shim swift 'Apple Swift version 6.3.3 (swiftlang-6.3.3.1.1 clang-2100.0.1.1)'
  expect old-swift 1 "pre-push-checks: needs swift >= 6.4 first on PATH (found 6.3)"
  shim swift 'Apple Swift version 6.4.3 (swiftlang-6.4.3.1.1 clang-2100.0.1.1)'
  expect apple-swift-good 0 ""
  shim python3 'Python 3.9.6'; rm "$bin/swift"
  expect all-missing 1 "pre-push-checks: needs python3 >= 3.12 (found 3.9.6)
pre-push-checks: needs swift >= 6.4 first on PATH (not found)"
  rm "$bin/python3"
  # The script itself, not just the function: nonzero and no check runs.
  shim python3 'Python 3.9.6'; shim shellcheck "$good_sc"; shim swift "$good_sw"
  out="$(PATH="$bin:$PATH" bash "$self" origin/main < /dev/null 2>&1)"
  rc=$?
  if [ "$rc" -eq 2 ] && [ "$out" = "pre-push-checks: needs python3 >= 3.12 (found 3.9.6)" ]; then
    echo "ok   preflight stops the script before any check"
  else
    echo "FAIL preflight in the script: exit $rc (wanted 2), output:"
    echo "$out"
    fail=1
  fi
  [ "$fail" -eq 0 ] && echo "pre-push-checks: self-test passed"
  return "$fail"
}

if [ "${1:-}" = --self-test ]; then
  preflight_self_test
  exit $?
fi
preflight || exit 2

cd "$root" || exit 1
base="${1:-origin/main}"
workflow=.github/workflows/build-and-test.yml
failed=()

if [ -z "${PRE_PUSH_CHECKS_ROOT:-}" ] && [ ! -t 0 ]; then
  head_sha="$(git rev-parse HEAD)"
  pushed=()
  # "<local sha> <remote sha>" per pushed commit: the remote head each push replaces, for
  # plan-probes (all zeros for a new branch). No associative array: macOS ships bash 3.2.
  since_pairs=()
  check_head=0
  saw_line=0
  # Only the first read is bounded: git has written every line before it starts the hook.
  first_read=(-t 5)
  while read -r ${first_read[@]+"${first_read[@]}"} pushed_ref lsha _ rsha _; do
    first_read=()
    [ -n "${lsha:-}" ] || continue
    saw_line=1
    case "$lsha" in *[!0]*) ;; *) echo "pre-push-checks: $pushed_ref is a deletion, nothing to check"; continue ;; esac
    sha="$(git rev-parse --verify -q "$lsha^{commit}")" || { echo "pre-push-checks: pushed $pushed_ref $lsha is not a commit here" >&2; exit 2; }
    since_pairs+=("$sha ${rsha:-}")
    if [ "$sha" = "$head_sha" ]; then
      check_head=1
    else
      case " ${pushed[*]-} " in *" $sha "*) ;; *) pushed+=("$sha") ;; esac
    fi
  done
  if [ "$saw_line" -eq 1 ]; then
    since_of() {  # the remote head a pushed commit replaces, or nothing
      local pair
      for pair in ${since_pairs[@]+"${since_pairs[@]}"}; do
        case "$pair" in "$1 "*) echo "${pair#* }"; return ;; esac
      done
    }
    if [ "$check_head" -eq 1 ] && [ -n "$(git status --porcelain)" ]; then
      echo "pre-push-checks: HEAD (${head_sha:0:12}) is pushed but the checkout has uncommitted changes: checking the commit in a temporary worktree"
      pushed+=("$head_sha")
      check_head=0
    fi
    worktrees=()
    cleanup() {
      local w
      for w in ${worktrees[@]+"${worktrees[@]}"}; do
        git worktree remove --force "$w/tree" > /dev/null 2>&1
        rm -rf "$w"
      done
      git worktree prune
    }
    trap cleanup EXIT
    trap 'exit 130' INT TERM
    for sha in ${pushed[@]+"${pushed[@]}"}; do
      wt="$(mktemp -d)"
      worktrees+=("$wt")
      echo "pre-push-checks: pushed ${sha:0:12} is checked in a temporary worktree"
      if git worktree add -q --detach "$wt/tree" "$sha" && (cd "$wt/tree" && PRE_PUSH_CHECKS_ROOT="$wt/tree" PRE_PUSH_SINCE="$(since_of "$sha")" bash "$self" "${1:-origin/main}" < /dev/null); then
        :
      else
        failed+=("pushed-${sha:0:12}")
      fi
    done
    # HEAD, checked in place below: since the remote head its push replaces.
    PRE_PUSH_SINCE="$(since_of "$head_sha")"
    if [ "$check_head" -eq 0 ]; then
      if [ ${#failed[@]} -ne 0 ]; then
        echo "pre-push-checks: FAILED: ${failed[*]}"
        exit 1
      fi
      echo "pre-push-checks: passed (the pushed commits; the checkout is not what is pushed)"
      exit 0
    fi
  fi
fi

fork="$(git merge-base "$base" HEAD 2>/dev/null)" || { echo "pre-push-checks: no merge base with $base" >&2; exit 2; }
changed="$( { git diff --name-only "$fork"; git ls-files --others --exclude-standard; } | sort -u)"
touches() { grep -qE "$1" <<<"$changed"; }
if touches '\.(sh|bash)$' || touches "^${workflow//./\\.}$"; then
  check_shellcheck || exit 2
fi

run() {  # name, command...
  local name=$1 log rc=0
  shift
  log="$(mktemp)"
  "$@" > "$log" 2>&1 || rc=$?
  if [ $rc -eq 0 ]; then
    echo "ok    $name"
    # A passing check's warnings that the change's description must answer (the ForTesting
    # ratchet's raised files).
    grep '^BASELINE RAISED' "$log" | sed 's/^/      /' || true
  else
    echo "FAIL  $name (exit $rc)"
    tail -25 "$log" | sed 's/^/      /'
    failed+=("$name")
  fi
  rm -f "$log"
}

lessons() { scripts/lint-lessons.sh --self-test && scripts/lint-lessons.sh; }

solutions_index() { python3 scripts/solutions-index.py --self-test && python3 scripts/solutions-index.py --check; }

fortesting() {
  local baseline rc=0
  baseline="$(mktemp)"
  git show "$fork:scripts/fortesting-baseline.txt" > "$baseline" 2>/dev/null || : > "$baseline"
  { python3 scripts/check-fortesting-ratchet.py --self-test && python3 scripts/check-fortesting-ratchet.py --base-baseline "$baseline"; } || rc=$?
  rm -f "$baseline"
  return $rc
}

keeper_entry() {
  local baseline rc=0
  baseline="$(mktemp)"
  git show "$fork:scripts/keeper-entry-baseline.txt" > "$baseline" 2>/dev/null || : > "$baseline"
  { python3 -I scripts/lint-keeper-entry.py --self-test && python3 -I scripts/lint-keeper-entry.py --base-baseline "$baseline"; } || rc=$?
  rm -f "$baseline"
  return $rc
}

wall_clock() {
  local baseline rc=0
  baseline="$(mktemp)"
  git show "$fork:scripts/wall-clock-baseline.txt" > "$baseline" 2>/dev/null || : > "$baseline"
  { scripts/lint-wall-clock-tests.sh --self-test && scripts/lint-wall-clock-tests.sh --base-baseline "$baseline"; } || rc=$?
  rm -f "$baseline"
  return $rc
}

# The check reads the package manifest with `swift package dump-package`: without Swift it can't
# tell which test targets reach the transport, so the topic fails with that, as the ShellCheck
# topic does without its pinned version, instead of passing on nothing.
# Per push, as CI's Plan index workflow checks it: since the remote head the push replaces
# (PRE_PUSH_SINCE, from the hook's ref lines). A new branch (all zeros) or command-line use (none)
# checks since the base's merge base. A remote head this clone doesn't have, or that isn't an
# ancestor (a force push), is the script's to handle: it compares with the base's merge base then.
plan_probes() {
  local since="${PRE_PUSH_SINCE:-}"
  scripts/check-plan-probes.sh --self-test || return 1
  if [ -n "$since" ] && [ -n "${since//0/}" ]; then
    scripts/check-plan-probes.sh --since "$since" "$base"
  else
    scripts/check-plan-probes.sh "$base"
  fi
}

variant_selection() {
  if ! swift --version > /dev/null 2>&1; then
    echo "swift not found on PATH: check-variant-test-selection.sh reads the package manifest with \`swift package dump-package\` (CI runs it after \`swift --version\`)"
    return 1
  fi
  scripts/check-variant-test-selection.sh --self-test && scripts/check-variant-test-selection.sh
}

shell_check() {
  local excluded version f
  version="$(shellcheck --version 2>/dev/null | sed -n 's/^version: //p')"
  if [ "$version" != 0.11.0 ]; then
    echo "ShellCheck ${version:-not found}, CI pins 0.11.0: install that version"
    return 1
  fi
  excluded="$(sed -n "s/^ *excluded='\(.*\)'$/\1/p" "$workflow")"
  if [ -z "$excluded" ]; then
    echo "no excluded='...' line in $workflow: update pre-push-checks.sh with the CI step"
    return 1
  fi
  local files=() held=()
  while IFS= read -r -d '' f; do files+=("$f"); done < <(git ls-files -z --cached --others --exclude-standard '*.sh' '*.bash' | grep -zvE "$excluded")
  while IFS= read -r -d '' f; do held+=("$f"); done < <(git ls-files -z '*.sh' '*.bash' | grep -zE "$excluded")
  [ "${#files[@]}" -gt 0 ] || { echo "no shell scripts found"; return 1; }
  shellcheck "${files[@]}" || return 1
  for f in "${held[@]}"; do
    if shellcheck "$f" > /dev/null; then
      echo "$f has no findings now: remove it from the exclusion in $workflow (CI fails otherwise)"
      return 1
    fi
  done
}

echo "pre-push-checks: base $base (merge base ${fork:0:12}), $(grep -c . <<<"$changed") changed file(s)"
run lessons lessons
run solutions-index solutions_index
run wall-clock wall_clock
run turns bash -c 'scripts/lint-turns.sh --self-test && scripts/lint-turns.sh'
run gate-close bash -c 'scripts/gate-close-census.sh --self-test && scripts/gate-close-census.sh'
run fortesting fortesting
run keeper-entry keeper_entry
run order-proxies bash -c 'python3 -I scripts/check-order-proxies.py --self-test && python3 -I scripts/check-order-proxies.py'
run debug-only-uses bash -c 'python3 -I scripts/check-debug-only-uses.py --self-test && python3 -I scripts/check-debug-only-uses.py'
run timelimit-hangbound bash -c 'python3 -I scripts/check-timelimit-hangbound.py --self-test && python3 -I scripts/check-timelimit-hangbound.py'
run citations bash -c 'python3 -I scripts/check-citations.py --self-test && python3 -I scripts/check-citations.py'
run blocking-waits bash -c 'python3 -I scripts/check-blocking-waits.py --self-test && python3 -I scripts/check-blocking-waits.py'
run turns-doc-blocks bash -c 'python3 scripts/check-turns-doc-blocks.py --self-test && python3 scripts/check-turns-doc-blocks.py'
run turns-generic bash -c 'python3 -I scripts/check-turns-generic-machines.py --self-test && python3 -I scripts/check-turns-generic-machines.py'
run unordered-iteration bash -c 'python3 -I scripts/check-unordered-iteration.py --self-test && python3 -I scripts/check-unordered-iteration.py'
run register-session bash -c 'python3 -I scripts/check-register-session-callers.py --self-test && python3 -I scripts/check-register-session-callers.py'
run submodels bash -c 'python3 -I scripts/lint-submodels.py --self-test && python3 -I scripts/lint-submodels.py'
run plan-index bash -c 'scripts/check-plan-index.sh --self-test && scripts/check-plan-index.sh && python3 -I scripts/plans-index.py --self-test'
run plan-probes plan_probes
run prose-readers bash -c 'python3 -I scripts/check-prose-readers.py --self-test && python3 -I scripts/check-prose-readers.py'
run workflow-permissions bash -c 'python3 -I scripts/check-workflow-permissions.py --self-test && python3 -I scripts/check-workflow-permissions.py'
run image-pin bash -c 'scripts/check-ci-image-pin.sh --self-test && scripts/check-ci-image-pin.sh'
run variant-selection variant_selection
run text-encoding bash -c 'python3 scripts/lint-text-encoding.py --self-test && python3 scripts/lint-text-encoding.py'
run classify python3 scripts/classify-golden-changes.py --self-test
if touches '\.(sh|bash)$' || touches "^${workflow//./\\.}$"; then
  run shellcheck shell_check
else
  echo "skip  shellcheck (no shell file changed)"
fi
# The deep-research tests that read files outside deep-research/, one row per reader: a label, the
# paths it reads (grep -E on the changed paths), the test file, and a unittest selector (empty: the
# whole file). A trigger must cover every path its test reads: a test that starts reading another
# path outside deep-research/ adds it here, or a change there skips the test until CI runs it.
# Fields are separated by tabs.
readers="$(cat <<'EOF'
serverenv	^Sources/	deep-research/test_serverenv.py	
pipefail-readers	\.(sh|bash)$|^\.github/workflows/[^/]*\.ya?ml$	deep-research/test_pipefail_readers.py	
workflow-bash-syntax	^\.github/workflows/[^/]*\.ya?ml$	deep-research/test_workflow_bash_syntax.py	
sync-lag-defaults	^Sources/SwiftStateTreeTransport/(SyncLag|TransportEnvKeys)\.swift$|^Examples/GameDemo/ws-loadtest/src/worker\.ts$	deep-research/network-impairment-2026-11/test_topic.py	SyncLagDefaults
stateshape-fixtures	^Examples/GameDemo/ws-loadtest/tests/fixtures/	deep-research/entity-delta-baseline/test_stateshape.py	
runmeta-ignored	(^|/)\.gitignore$	deep-research/test_runmeta_dirty.py	
multiroom-ignored	(^|/)\.gitignore$	deep-research/multiroom-load-2026-11/test_topic.py	Plan.test_outputs_stay_under_the_topics_ignored_raw
EOF
)"
reader() (  # test file, [selector]: from its own directory, as run-tests.sh runs it (a subshell, so
            # the cd doesn't leak into the next row)
  cd "$(dirname "$1")" && SST_FORCE_LINUX_TESTS=1 python3 "$(basename "$1")" ${2:+"$2"}
)
if touches '^deep-research/'; then
  run deep-research bash deep-research/run-tests.sh
else
  ran_reader=0
  while IFS=$'\t' read -r label trigger file selector; do
    if touches "$trigger"; then
      run "$label" reader "$file" "$selector"
      ran_reader=1
    fi
  done <<<"$readers"
  [ $ran_reader -eq 1 ] || echo "skip  deep-research and its readers (nothing they read changed)"
fi
echo "not covered: swift build/test (incl. the SwiftSyntax lint tests: plain-data and the turn rules), E2E, generated schemas/codegen, TypeScript SDK and ws-loadtest tests (build-slot verification and CI)"
if [ ${#failed[@]} -ne 0 ]; then
  echo "pre-push-checks: FAILED: ${failed[*]}"
  exit 1
fi
echo "pre-push-checks: passed"
