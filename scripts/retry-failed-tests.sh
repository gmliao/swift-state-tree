#!/usr/bin/env bash
# Prints `swift test` filters that re-run only the tests a run failed, read from Swift Testing's
# xunit results (`--xunit-output <path>` writes `<base>-swift-testing.xml`), one per line. The
# Windows job re-runs a failed test step once with them: the shared runners stall for minutes
# (#1026: three runs on 2026-12-03, one with a ~2.5 min gap in the log), and the tests' own
# short deadlines expire in the stall. A test that fails twice is a real failure.
#
# Not retried (exit 1, with the reason), so the step stays red:
#   - no results file, or one that doesn't parse (a crash ends the run before it is written);
#   - a failed run with no failed test case in it (a crash or an XCTest failure);
#   - more than RETRY_MAX_FAILED (default 25) failed test cases: that is a breakage, not a stall.
#
# A filter is `<suite>/<function>(`, escaped: Swift Testing matches a filter as a regular
# expression against the test's ID (`Module.Suite/function()`), and the xunit file gives the
# suite as `Module.Suite` (a nested suite's path may differ), so the filter names the innermost
# suite and the function. It may also select a same-named test in another bundle; that one
# re-runs too, which is harmless.
#
# Usage: scripts/retry-failed-tests.sh <xunit-swift-testing.xml>
#        scripts/retry-failed-tests.sh --self-test

set -euo pipefail

python_bin() {
  if command -v python3 > /dev/null 2>&1 && python3 -c '' > /dev/null 2>&1; then
    echo python3
  else
    echo python
  fi
}

filters() {
  local out
  out=$("$(python_bin)" - "$1" "${RETRY_MAX_FAILED:-25}" <<'PY'
import re, sys, xml.etree.ElementTree as ET
path, limit = sys.argv[1], int(sys.argv[2])
try:
    cases = list(ET.parse(path).getroot().iter("testcase"))
except (OSError, ET.ParseError) as error:
    sys.exit(f"retry-failed-tests: no Swift Testing results to retry from ({error})")
failed = []
for case in cases:
    if case.find("failure") is not None or case.find("error") is not None:
        suite = case.get("classname", "").rsplit(".", 1)[-1]
        name = case.get("name", "")
        function = name.split("(", 1)[0]
        if suite and function:
            failed.append(f"{suite}/{function}")
failed = sorted(set(failed))
if not failed:
    sys.exit("retry-failed-tests: the results list no failed test (a crash or an XCTest failure): not retried")
if len(failed) > limit:
    sys.exit(f"retry-failed-tests: {len(failed)} tests failed, more than {limit}: not retried")
for test in failed:
    print(re.escape(test) + r"\(")
PY
  ) || return 1
  # Windows' Python ends its lines with CR LF.
  printf '%s\n' "$out" | tr -d '\r'
}

self_test() {
  local dir status=0 out
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' RETURN
  cat > "$dir/two.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="TestResults" errors="0" tests="4" failures="2" skipped="0" time="1.0">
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
  out=$(filters "$dir/two.xml")
  if [ "$out" != $'InitAndDrainSegmentTests/t10\\(\nLandDSLTests/onInitializeBeforeTick\\(' ]; then
    echo "self-test: two failed tests (one parameterized, twice): got [$out]"
    status=1
  fi
  cat > "$dir/none.xml" <<'EOF'
<testsuites><testsuite name="TestResults"><testcase classname="M.S" name="ok()" time="0.1"/></testsuite></testsuites>
EOF
  if filters "$dir/none.xml" > /dev/null 2>&1; then
    echo "self-test: a run with no failed test case was retried"
    status=1
  fi
  if filters "$dir/missing.xml" > /dev/null 2>&1; then
    echo "self-test: a missing results file was retried"
    status=1
  fi
  printf '<testsuites><testsuite' > "$dir/cut.xml"
  if filters "$dir/cut.xml" > /dev/null 2>&1; then
    echo "self-test: a cut-off results file was retried"
    status=1
  fi
  if RETRY_MAX_FAILED=1 filters "$dir/two.xml" > /dev/null 2>&1; then
    echo "self-test: more failed tests than the limit were retried"
    status=1
  fi
  [ "$status" = 0 ] && echo "retry-failed-tests: self-test passed"
  return "$status"
}

case "${1:-}" in
  --self-test) self_test ;;
  "") echo "usage: $0 <xunit-swift-testing.xml> | --self-test" >&2; exit 2 ;;
  *) filters "$1" ;;
esac
