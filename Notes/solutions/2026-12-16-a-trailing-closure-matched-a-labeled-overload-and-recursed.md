---
title: "A trailing closure matched another overload's labeled parameter, and the helper called itself"
module: SwiftStateTurns
date: 2026-12-16
problem_type: gotcha
component: flow-builder
symptoms:
  - "every test whose flow files a request dies with signal 10 (SIGBUS) and no Fatal error line"
  - "lldb: EXC_BAD_ACCESS (code=2) in the same static helper, frame after frame (a stack overflow)"
  - "the tests that file no request pass"
root_cause: trailing_closure_forward_scan_matched_a_labeled_parameter_of_a_sibling_overload
resolution_type: code_fix
severity: medium
tags:
  - swift
  - overload-resolution
  - trailing-closure
  - recursion
  - flow-builder
related:
  - "#1637"
---

# A trailing closure matched another overload's labeled parameter, and the helper called itself

## Problem

#1637 PR 1a's typed step link converts the erased wake with two `static` overloads in `FlowStepBuilder.swift`:

```swift
static func typedWake<Resolved: Sendable>(_ wake: consuming …, _ resolved: (any FlowValue) -> Resolved) -> …
static func typedWake<Resolved: FlowValue>(_ wake: consuming …, mismatch: @escaping @Sendable (any FlowValue) -> String) -> … {
    typedWake(wake) { flowCast($0, mismatch) }   // meant: the first overload
}
```

The second was meant to forward to the first. The trailing closure `{ flowCast($0, mismatch) }` also fits the second overload's `mismatch:` parameter (Swift's forward-scan matching gives a trailing closure to a labeled closure parameter), with `flowCast` inferred to return `String`. The call resolved to itself. Every step that filed a request recursed until the stack overflowed: signal 10 (SIGBUS), and no message, because nothing trapped by name.

## Root cause

A trailing closure isn't bound to an unlabeled parameter only. When two overloads differ in the label of their closure parameter, a trailing-closure call can match either, and the type checker may choose the caller itself. A generic return type (`flowCast<T>`) makes both fit.

## Fix

The forwarded-to overload's closure parameter got its own label (`resolving:`), and every call passes it by label: `typedWake(wake, resolving: { flowCast($0, mismatch) })`. No trailing closure is left that could match the other overload.

## Prevention

- When an overload forwards to a sibling, call the sibling with every closure argument labeled, never as a trailing closure.
- Give overloads that differ only in a closure parameter distinct argument labels.
- A crash with no `Fatal error` line and signal 10 or 11 in a test run: get a backtrace first (lldb on the test helper, `DYLD_FRAMEWORK_PATH` and `DYLD_LIBRARY_PATH` set to the platform's `Developer/Library/Frameworks` and `Developer/usr/lib`). A repeated frame means recursion.
- Pinned by `FlowStepLinkTests`: every row that files a request runs through the forwarding overload.
