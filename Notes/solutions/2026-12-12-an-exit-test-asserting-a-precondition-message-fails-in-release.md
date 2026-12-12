---
title: "An exit test that asserts a `precondition`'s message passes in debug and fails in release CI"
module: SwiftStateTurns
date: 2026-12-12
problem_type: testing_practice
component: exit-tests
symptoms:
  - "an exit test reading standardErrorContent for a trap's message passes with swift test and fails in the release job"
  - "the process still exits with failure, but stderr has no message"
root_cause: precondition_message_is_dropped_in_optimized_builds
resolution_type: design_rule
severity: low
tags:
  - exit-test
  - precondition
  - fatalError
  - release
related:
  - "#1380"
  - "#1387"
---

# An exit test that asserts a `precondition`'s message passes in debug and fails in release CI

## Problem

#1387 added `precondition(..., "flowBegin(0) names the teardown flow ...")` and an exit test that checks the message on stderr. The debug run passed. CI's job that runs `SwiftStateTurnsTests` with `-c release` would have failed: in `-O` a failed `precondition` traps without printing its message.

## Root cause

`precondition`'s message is printed only in debug builds. `fatalError` prints it in every configuration.

## Fix

Use `if !condition { fatalError("...") }` where an exit test reads the message, as `end()` and `waitForQuiescence` do.

## Prevention

- An exit test that asserts stderr text pins a `fatalError`, never a `precondition`.
- A pin that only needs the process to die (`processExitsWith: .failure` with no text) works with either.
- Run the suite in both debug and `-c release` (with `-Xswiftc -enable-testing`) before pushing a new exit test.
