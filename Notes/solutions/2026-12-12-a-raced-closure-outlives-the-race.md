---
title: "A closure raced against a deadline outlives the race's return, so what it captures is still alive right after"
module: SwiftStateTree
date: 2026-12-12
problem_type: gotcha
component: test-support
symptoms:
  - "a `weak` reference checked right after a scope ends is still non-nil, on Linux only, about one run in five"
  - "the same row passes every time on macOS"
  - "the scope's only other use of the object was a bounded wait (`raceDeadline`, `withinDeadline`, `withinHangBound`, a `boundedWait` helper)"
root_cause: unstructured_task_keeps_its_closure_until_it_ends
resolution_type: established_pattern
severity: low
tags:
  - flaky-test
  - deallocation
  - deadline
related:
  - "#614"
  - "#1074"
---

## Problem

`KeeperCorePathTests` "4e" builds a keeper in a `do` scope, waits for its initialization with
`boundedWait { await keeper.awaitInitialization() }`, leaves the scope, and expects
`weakKeeper == nil`. On Linux the check failed in some serial runs: the keeper was still alive.

## Root cause

`raceDeadline` runs the work in an unstructured `Task`, and that task resumes the caller from
inside itself (`race.finish(.finished(result))`) before it returns. The task, and the closure
context that holds the strong capture, are destroyed only after that. So the caller can leave
its scope and read the weak reference while the closure still holds the object. The window is
sub-microsecond; Linux's scheduler hits it, and macOS didn't in 30 runs.

## Fix

Don't capture the object strongly in the raced closure: `{ [weak keeper] in await
keeper?.awaitInitialization() }`. The strong reference then lives only for the call, which ends
before the race resumes the caller. Alternatives: race on something that doesn't hold the
object, or poll the weak reference with a bound.

## Prevention

An object captured by a closure passed to `raceDeadline`, `withinDeadline`, `withinHangBound` or
any helper built on an unstructured task can outlive the call. Never assert its deallocation
right after such a wait unless the capture is weak. The same holds for any `Task { … }` whose
value the test doesn't await to the end.
