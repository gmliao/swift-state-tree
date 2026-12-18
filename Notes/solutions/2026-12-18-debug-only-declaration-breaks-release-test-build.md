---
title: "A DEBUG-only declaration used from an unguarded test extension breaks the release test build; GO gates must compile tests in release"
module: SwiftStateTreeTransport
date: 2026-12-18
problem_type: build_failure
component: test-hooks
symptoms:
  - "swift test -c release: error: cannot find '<hook>ForHarness' in scope, in a test file"
  - "debug builds, the local runs and the review's GO all green"
root_cause: test_hook_declared_under_if_debug_used_outside_it
resolution_type: code_fix
severity: medium
tags:
  - release-build
  - test-hooks
  - conditional-compilation
related:
  - "#1711"
---

## Problem

On #1711, `supersedeRefusalForHarness` (and its `SupersedeRefusal` enum) was declared inside
`#if DEBUG` in `TransportAdapter.swift`. A test file used it from a `private extension
TransportAdapter` outside any `#if DEBUG`. The debug build compiled, every local run and the
review passed, and `swift test -c release` failed to compile the test target.

## Root cause

The local loop on the Mac builds tests in debug only (release test builds run on CI or the
mini). A hook placed under `#if DEBUG` in Sources stays invisible to release only until a test
reaches it from unguarded code, and nothing in the debug loop catches that.

## Fix

The hook exists in both configurations, nil unless a test sets it, so its rows also run in
release (as PR 3's S1 did for `beforeRun`). The production path checks a nil optional; no
`#if DEBUG` / `#else` split around it.

## Prevention

- A test hook that a row needs in release is declared unconditionally (nil by default). A hook
  that is DEBUG-only by design is used only from tests inside `#if DEBUG`, its extension and
  every caller included.
- A GO gate compiles the tests in release (`swift build -c release --build-tests` on the mini
  or CI) before the merge call, not only the debug test run.
- The class check: `scripts/check-debug-only-uses.py` (#1722), in pre-push and CI, lists the
  names declared only inside DEBUG regions (Sources and test support libraries, and each test
  target's own) and flags their uses outside DEBUG, in Sources and Tests alike. The same class
  broke #1700's release build from Sources (`traceActionsEnded` called after an `#endif`), which
  a test-only sweep missed.
