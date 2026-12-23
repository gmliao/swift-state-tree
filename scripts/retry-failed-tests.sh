#!/usr/bin/env bash
# Re-runs a failed test step's failed tests once, for the Windows job (#1026). The shared runners
# stall for minutes (three runs on 2026-12-03, one with a ~2.5 min gap in the log), and the tests'
# own short deadlines expire in the stall. A test that fails twice is a real failure.
#
#   counts <results> <log>   prints the results' case count and the log's (informational: the
#                            step prints it on every run, so a mismatch shows before it matters).
#   filters <results> <log>  prints one `swift test --filter` per failed Swift Testing case, read
#                            from the first run's xunit results (`--xunit-output <path>` writes
#                            `<base>-swift-testing.xml`); exits 1, with the reason, when the run
#                            isn't retried (below).
#   verify <results> <file>  checks the retry's own xunit results against the filters in <file>:
#                            each filter matched at least one case, every matched case passed, and
#                            no case failed. Exits 1 otherwise, so a filter that missed its test
#                            (a nested suite, an ID the filter doesn't match) can't turn the step
#                            green.
#   --self-test
#
# Not retried, so the step stays red:
#   - no results file, or one that doesn't parse (a crash ends the run before it is written);
#   - results that don't hold every test the log ran: their case count must equal the sum of the
#     log's Swift Testing closing lines (`Test run with N tests`), so a results file that kept only
#     some bundles' cases can't hide another bundle's failure;
#   - an XCTest failure in the log (`Executed N tests, with M failures`, M > 0): the results read
#     here are Swift Testing's only;
#   - a failed run with no failed case in its results (a crash or an XCTest failure);
#   - more than RETRY_MAX_FAILED (default 25) failed cases: that is a breakage, not a stall.
#
# A filter is `<suite>/<function>\(`, escaped: Swift Testing matches it as a regular expression
# against the test's ID (`Module.Suite/function()`), and the xunit file names the suite as
# `Module.Suite`, so the filter names the innermost suite and the function. It may also select a
# same-named test in another bundle; that one re-runs too, which is harmless. A test outside any
# suite has the ID `Module.function()`, and the xunit file names only its module (`Module`), so its
# filter is `<module>\.<function>\(`, escaped the same way (#1792). `verify` matches both forms.
#
# What a retry hides: a test that fails in the full run and passes alone, from shared state, a
# parallel neighbour, or a race the stall exposed. That is accepted because Linux and macOS run the
# same suite with no retry, and the step's ::warning names every retried test. When the same test
# is retried on two runs, file an issue for it by hand from the warnings (the test, both run ids).
#
# Logs are read with carriage returns and NUL bytes removed, as scripts/check-test-run.sh does, so
# a log with Windows line ends or written as UTF-16 is read whole.
#
# Usage: scripts/retry-failed-tests.sh filters <xunit-swift-testing.xml> <log>
#        scripts/retry-failed-tests.sh verify <retry xunit-swift-testing.xml> <filters file>
#        scripts/retry-failed-tests.sh --self-test

set -euo pipefail

python_bin() {
  if command -v python3 > /dev/null 2>&1 && python3 -c '' > /dev/null 2>&1; then
    echo python3
  else
    echo python
  fi
}

# Runs the reader in mode $1 with the rest as arguments. Windows' Python ends its lines with CR LF.
reader() {
  local out
  out=$(RETRY_MAX_FAILED="${RETRY_MAX_FAILED:-25}" "$(python_bin)" - "$@" <<'PY'
import os, re, sys, xml.etree.ElementTree as ET

def cases(path, what):
    try:
        return list(ET.parse(path).getroot().iter("testcase"))
    except (OSError, ET.ParseError) as error:
        sys.exit(f"retry-failed-tests: no Swift Testing results {what} ({error})")

def failed(case):
    return case.find("failure") is not None or case.find("error") is not None

# The end of the test's Swift Testing ID that a filter names: `Suite/function()`, or
# `Module.function()` for a test outside any suite, whose classname is its module alone.
def test_id(case):
    module, dot, suite = case.get("classname", "").rpartition(".")
    return suite + ("/" if dot else ".") + case.get("name", "")

def log_text(path):
    try:
        data = open(path, "rb").read()
    except OSError as error:
        sys.exit(f"retry-failed-tests: no log ({error})")
    return data.replace(b"\0", b"").replace(b"\r", b"").decode("utf-8", "replace")

mode = sys.argv[1]
if mode == "counts":
    all_cases = cases(sys.argv[2], "to count")
    ran = sum(int(n) for n in re.findall(r"Test run with (\d+) tests? in ", log_text(sys.argv[3])))
    print(f"retry-failed-tests: the results hold {len(all_cases)} test case(s); the log's runs ran {ran}"
          + ("" if len(all_cases) == ran else " (a failure in this run would not be retried)"))
elif mode == "filters":
    results, log = sys.argv[2], sys.argv[3]
    all_cases = cases(results, "to retry from")
    text = log_text(log)
    ran = sum(int(n) for n in re.findall(r"Test run with (\d+) tests? in ", text))
    print(f"retry-failed-tests: the results hold {len(all_cases)} test case(s); the log's runs ran {ran}",
          file=sys.stderr)
    if len(all_cases) != ran:
        sys.exit("retry-failed-tests: the results don't hold every test the log ran: not retried")
    xctest = [m for m in re.findall(r"Executed \d+ tests?, with (\d+) failures?", text) if int(m) > 0]
    if xctest:
        sys.exit("retry-failed-tests: an XCTest test failed (these results are Swift Testing's only): not retried")
    names = sorted({test_id(c).split("(", 1)[0] for c in all_cases if failed(c)})
    names = [n for n in names if n[0] not in "/." and n[-1] not in "/."]
    if not names:
        sys.exit("retry-failed-tests: the results list no failed test (a crash or an XCTest failure): not retried")
    limit = int(os.environ["RETRY_MAX_FAILED"])
    if len(names) > limit:
        sys.exit(f"retry-failed-tests: {len(names)} tests failed, more than {limit}: not retried")
    for name in names:
        print(re.escape(name) + r"\(")
elif mode == "verify":
    results, filters_file = sys.argv[2], sys.argv[3]
    all_cases = cases(results, "from the retry")
    filters = [line.strip() for line in open(filters_file, encoding="utf-8") if line.strip()]
    problems = []
    for filter in filters:
        matched = [c for c in all_cases if re.search(filter, test_id(c))]
        if not matched:
            problems.append(f"{filter} matched no test in the retry")
        elif any(failed(c) for c in matched):
            problems.append(f"{filter} failed again")
        else:
            print(f"retry-failed-tests: {filter} passed on the retry ({len(matched)} case(s))", file=sys.stderr)
    others = [test_id(c) for c in all_cases if failed(c) and not any(re.search(f, test_id(c)) for f in filters)]
    problems += [f"{name} failed on the retry" for name in others]
    if problems:
        sys.exit("retry-failed-tests: the retry didn't pass: " + "; ".join(problems))
    print(f"retry-failed-tests: every retried test passed ({len(filters)} filter(s))", file=sys.stderr)
else:
    sys.exit(f"retry-failed-tests: unknown mode {mode}")
PY
  ) || return 1
  [ -z "$out" ] || printf '%s\n' "$out" | tr -d '\r'
}

self_test() {
  local dir status=0 out
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' RETURN
  # Expects the reader to refuse; $1 names the case.
  refuses() {
    local name=$1
    shift
    if reader "$@" > /dev/null 2>&1; then
      echo "self-test: $name was accepted"
      status=1
    fi
  }

  # Four cases, two failed: one plain, one parameterized test whose two cases both failed.
  cat > "$dir/two.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="TestResults" errors="0" tests="4" failures="3" skipped="0" time="1.0">
    <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1">
      <failure message="Issue recorded"/>
    </testcase>
    <testcase classname="SwiftStateTreeTests.LandDSLTests" name="passes()" time="0.1"/>
    <testcase classname="SwiftStateTreeTests.InitAndDrainSegmentTests" name="t10(tick:)" time="0.2">
      <failure message="Issue recorded"/>
    </testcase>
    <testcase classname="SwiftStateTreeTests.InitAndDrainSegmentTests" name="t10(tick:)" time="0.2">
      <failure message="Issue recorded"/>
    </testcase>
  </testsuite>
</testsuites>
EOF
  # A log whose runs ran those 4 tests (one bundle), and one whose runs ran 7: a results file that
  # kept only the last bundle's cases.
  printf '%s\r\n' '◇ Test run started.' '✘ Test run with 4 tests in 2 suites failed after 1.0 seconds with 3 issues.' \
    '	 Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds' > "$dir/four.log"
  printf '%s\n' '✘ Test run with 3 tests in 1 suite failed after 1.0 seconds with 1 issue.' \
    '✘ Test run with 4 tests in 2 suites failed after 1.0 seconds with 3 issues.' > "$dir/seven.log"
  printf '%s\n' '✘ Test run with 4 tests in 2 suites failed after 1.0 seconds with 3 issues.' \
    '	 Executed 1 test, with 1 failure (0 unexpected) in 0.0 (0.0) seconds' > "$dir/xctest.log"

  out=$(reader filters "$dir/two.xml" "$dir/four.log" 2> /dev/null) || true
  if [ "$out" != $'InitAndDrainSegmentTests/t10\\(\nLandDSLTests/onInitializeBeforeTick\\(' ]; then
    echo "self-test: two failed tests (one parameterized, twice): got [$out]"
    status=1
  fi
  refuses "results that hold fewer cases than the log ran (another bundle's results lost)" \
    filters "$dir/two.xml" "$dir/seven.log"
  refuses "a run with an XCTest failure" filters "$dir/two.xml" "$dir/xctest.log"
  cat > "$dir/none.xml" <<'EOF'
<testsuites><testsuite name="TestResults"><testcase classname="M.S" name="ok()" time="0.1"/></testsuite></testsuites>
EOF
  printf '%s\n' '✔ Test run with 1 test in 1 suite passed after 0.1 seconds.' > "$dir/one.log"
  refuses "a run with no failed test case" filters "$dir/none.xml" "$dir/one.log"
  refuses "a missing results file" filters "$dir/missing.xml" "$dir/one.log"
  printf '<testsuites><testsuite' > "$dir/cut.xml"
  refuses "a cut-off results file" filters "$dir/cut.xml" "$dir/one.log"
  RETRY_MAX_FAILED=1 refuses "more failed tests than the limit" filters "$dir/two.xml" "$dir/four.log"

  # The retry's results: both filters' tests passed.
  printf '%s\n' 'InitAndDrainSegmentTests/t10\(' 'LandDSLTests/onInitializeBeforeTick\(' > "$dir/filters"
  cat > "$dir/retry-pass.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"/>
  <testcase classname="SwiftStateTreeTests.InitAndDrainSegmentTests" name="t10(tick:)" time="0.2"/>
  <testcase classname="SwiftStateTreeTests.InitAndDrainSegmentTests" name="t10(tick:)" time="0.2"/>
</testsuite></testsuites>
EOF
  if ! reader verify "$dir/retry-pass.xml" "$dir/filters" > /dev/null 2>&1; then
    echo "self-test: a retry where every filter's test passed was refused"
    status=1
  fi
  # One filter among two matched nothing (its test didn't re-run): not green.
  cat > "$dir/retry-miss.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"/>
</testsuite></testsuites>
EOF
  refuses "a retry where one filter of two matched no test" verify "$dir/retry-miss.xml" "$dir/filters"
  # One case of a parameterized test failed again.
  cat > "$dir/retry-again.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"/>
  <testcase classname="SwiftStateTreeTests.InitAndDrainSegmentTests" name="t10(tick:)" time="0.2"/>
  <testcase classname="SwiftStateTreeTests.InitAndDrainSegmentTests" name="t10(tick:)" time="0.2"><failure message="x"/></testcase>
</testsuite></testsuites>
EOF
  refuses "a retry where a case failed again" verify "$dir/retry-again.xml" "$dir/filters"
  refuses "a retry with no results" verify "$dir/missing.xml" "$dir/filters"

  # A failed test outside any suite (its classname is its module alone), beside one in a suite.
  cat > "$dir/suiteless.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests" name="testOnInitializeBeforeTick()" time="0.1"><failure message="x"/></testcase>
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"><failure message="x"/></testcase>
</testsuite></testsuites>
EOF
  printf '%s\n' '✘ Test run with 2 tests in 1 suite failed after 1.0 seconds with 2 issues.' > "$dir/suiteless.log"
  out=$(reader filters "$dir/suiteless.xml" "$dir/suiteless.log" 2> /dev/null) || true
  if [ "$out" != $'LandDSLTests/onInitializeBeforeTick\\(\nSwiftStateTreeTests\\.testOnInitializeBeforeTick\\(' ]; then
    echo "self-test: a failed test outside a suite, beside one in a suite: got [$out]"
    status=1
  fi
  printf '%s\n' 'LandDSLTests/onInitializeBeforeTick\(' 'SwiftStateTreeTests\.testOnInitializeBeforeTick\(' > "$dir/suiteless.filters"
  # Expects verify to refuse the results $2 and to say $3; $1 names the case.
  refuses_saying() {
    if out=$(reader verify "$2" "$dir/suiteless.filters" 2>&1); then
      echo "self-test: $1 was accepted"
      status=1
    elif [[ "$out" != *"$3"* ]]; then
      echo "self-test: $1 was refused for another reason: got [$out]"
      status=1
    fi
  }
  cat > "$dir/suiteless-pass.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests" name="testOnInitializeBeforeTick()" time="0.1"/>
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"/>
</testsuite></testsuites>
EOF
  if ! reader verify "$dir/suiteless-pass.xml" "$dir/suiteless.filters" > /dev/null 2>&1; then
    echo "self-test: a retry where the test outside a suite passed was refused"
    status=1
  fi
  # Only the test in a suite re-ran. A same-named test in a suite isn't the one outside it.
  cat > "$dir/suiteless-miss.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"/>
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="testOnInitializeBeforeTick()" time="0.1"/>
</testsuite></testsuites>
EOF
  refuses_saying "a retry that missed the test outside a suite" "$dir/suiteless-miss.xml" \
    'the retry didn'"'"'t pass: SwiftStateTreeTests\.testOnInitializeBeforeTick\( matched no test in the retry'
  cat > "$dir/suiteless-again.xml" <<'EOF'
<testsuites><testsuite name="TestResults">
  <testcase classname="SwiftStateTreeTests" name="testOnInitializeBeforeTick()" time="0.1"><failure message="x"/></testcase>
  <testcase classname="SwiftStateTreeTests.LandDSLTests" name="onInitializeBeforeTick()" time="0.1"/>
</testsuite></testsuites>
EOF
  refuses_saying "a retry where the test outside a suite failed again" "$dir/suiteless-again.xml" \
    'the retry didn'"'"'t pass: SwiftStateTreeTests\.testOnInitializeBeforeTick\( failed again'

  [ "$status" = 0 ] && echo "retry-failed-tests: self-test passed"
  return "$status"
}

case "${1:-}" in
  --self-test) self_test ;;
  counts) [ $# = 3 ] || { echo "usage: $0 counts <results> <log>" >&2; exit 2; }; reader "$@" ;;
  filters) [ $# = 3 ] || { echo "usage: $0 filters <results> <log>" >&2; exit 2; }; reader "$@" ;;
  verify) [ $# = 3 ] || { echo "usage: $0 verify <results> <filters file>" >&2; exit 2; }; reader "$@" ;;
  *) echo "usage: $0 filters <results> <log> | verify <results> <filters file> | --self-test" >&2; exit 2 ;;
esac
