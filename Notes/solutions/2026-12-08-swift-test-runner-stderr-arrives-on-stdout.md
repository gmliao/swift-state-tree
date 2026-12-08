---
title: "Under swift test, a test runner's stderr arrives on swift test's stdout: read both streams"
module: Tests
date: 2026-12-08
problem_type: measurement_pitfall
component: allocation-counter
symptoms:
  - "ALLOCATION_COUNTER_TRACE=1 prints no backtraces in the captured stderr of `swift test`"
  - "A script that splits a test's diagnostic output from stderr finds nothing to split"
root_cause: swiftpm_forwards_the_test_runners_stderr_to_its_own_stdout
resolution_type: design_rule
severity: low
tags:
  - allocation
  - measurement
  - swift-test
  - linux
related:
  - "#1097"
  - "#1007"
---

# Under swift test, a test runner's stderr arrives on swift test's stdout: read both streams

## Problem

The allocation counter (`Tests/CAllocationCounter`) writes each counted allocation's backtrace to
file descriptor 2 when `ALLOCATION_COUNTER_TRACE` is set. A cloud run of
`swift test -c release --skip-build --filter LandKeeperAllocationBudgetTests` with the trace on
(`swift:6.4.3-noble`, x86_64, #1097 PR C's budget re-derivation) captured stdout and stderr in
separate files. The backtraces were all in the stdout file; the stderr file had none.

## Root cause

`swift test` runs the test runner as a child and forwards what the runner writes, its stderr
included, on its own stdout. A runner's fd 2 is not `swift test`'s fd 2.

## Fix

The counter's, the header's and the budget test's comments say where the trace lands under
`swift test`, and the trace is read from `swift test`'s stdout (or from both streams merged,
`2>&1`).

## Prevention

When a test writes diagnostics a script must find, capture `swift test`'s output with `2>&1`, or
run the runner binary directly when the stream matters. Don't conclude "nothing was written" from
`swift test`'s stderr alone.
