---
title: "A race built from unstructured tasks misses its caller's cancel"
module: SwiftStateTree
date: 2026-12-11
problem_type: bug_class
component: manual-tick-driver
symptoms:
  - "a cancelled caller waits out a helper's whole deadline"
  - "a cancelled stepTicks throws notAnswered instead of CancellationError"
  - "cancel is seen only after the race between two awaits ends"
root_cause: race_continuation_not_bound_to_caller_cancellation
resolution_type: code_fix
severity: medium
tags:
  - cancellation
  - unstructured-task
  - continuation
  - race
  - deadline
related:
  - "#1333"
  - "#1314"
---

## Problem

`LandKeeper.stepTicks(until:maxTicks:within:)` races its call against "a join waits for a tick" in `firstOf`. The race is a `withCheckedContinuation` resumed once by whichever of two unstructured tasks finishes first. A caller cancelled while neither side had finished waited for the rest of `within:` (30 s by default). Then `stepTicks` checked the deadline before the cancel, so the caller got `ManualTickError.notAnswered`, not its call's `CancellationError`.

## Root cause

A continuation doesn't see its task's cancel, and an unstructured `Task { }` doesn't inherit it either. A wait made of a continuation plus `Task`s therefore ends only when one of its sides ends, however long that takes. The caller's own cancellation check after the race comes too late.

## Fix

Wrap the continuation in `withTaskCancellationHandler`. The handler cancels the call, and doesn't resume the race itself: the call's side answers once the call ended and the other side's wait was withdrawn, as it does for an answered call. The cancellation check after the race then returns the call's own answer to the cancel (`Sources/SwiftStateTree/Runtime/LandKeeper+StepTicks.swift`, `firstOf`).

Two traps on the way:
- **A handler that resumes the race answers too early.** A first fix resumed the race from the handler. It answered at once, but before the join side's wait on the core was withdrawn. A read of the core right after the cancelled call then found the stepper's wait there, which breaks the promise #954 F2 pinned for an answered call (`answersAfterItsWaitWasWithdrawn`). Answer from the side that withdraws the other side's wait first.
- **The handler can run before the sides exist.** A task cancelled already runs `onCancel` at once, before the operation's closure. A resume or a cancel it sends into a box that nothing was put in yet is lost, unless the box keeps it ("sticky": a write before `set` is stored and applied by `set`, the classic lost-wakeup fix; Review nit on #1340). The fix here sidesteps it: the handler writes only to the call, which exists before the handler is installed.

## Prevention

- Every hand-made race (a continuation resumed by one of several unstructured tasks) gets a cancellation handler that cancels the work it owns. Its answer comes from the side that withdraws the others' waits, not from the handler. The handler writes only to what exists before it is installed, or into a box that keeps the write. Read the cancel before any deadline or limit check that throws its own error.
- Pin it with a row that cancels the caller with nothing else pending, and asserts both the error type and a short elapsed bound under the helper's deadline. Unfixed, the row then fails by expectation, not by a hang (`StepTicksTests.cancelledCallerReturnsPromptly`). A second row reads the core right after each of a thousand cancelled calls and expects no waiter (`cancelledCallerLeavesNoWait`). It is racy per call, so it needs the loop: a hundred calls showed the leak on 2 runs of 4, and a thousand on 4 of 4.
- Related: [a cancelled task waits for its cancellation handler](2026-11-09-a-cancelled-task-waits-for-its-cancellation-handler.md) (the handler must not block), [a time limit does not end a wait that never resumes](2026-11-20-a-time-limit-does-not-end-a-wait-that-never-resumes.md).
