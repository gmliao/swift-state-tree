---
title: "A no-deadline fallback that awaits the group directly can't be ended: the end needs a handle and a race"
module: SwiftStateTree
date: 2026-11-28
problem_type: bug_class
component: land-keeper-initialization
symptoms:
  - "with RESOLVER_INIT_TIMEOUT_MS=0, a land that fails during OnInitialize's resolvers leaves every join and leave waiting on the initialization"
  - "the land has failed and drained, and its initialization's waiters still wait for a resolver that never returns"
  - "a routed join parked at the initialization holds its connection's membership queue past the land's end"
root_cause: no_deadline_path_awaits_a_structured_group_and_no_one_holds_a_cancel_handle
resolution_type: code_fix
severity: medium
tags:
  - cancellation
  - task-group
  - structured-concurrency
  - resolver-deadline
  - initialization
  - land-failure
related:
  - "#955"
  - "#946"
  - "#364"
  - "Notes/solutions/2026-11-17-a-hang-guard-in-a-task-group-waits-for-the-hang.md"
---

## Problem

`ResolverExecutor.executeInitializeResolvers` raced OnInitialize's resolver group against `RESOLVER_INIT_TIMEOUT_MS` (`runWithDeadline`). With the deadline off, it called `runGroup` directly. The keeper's initialization awaited that call, and every join, leave and action awaits the initialization.

A land that failed during those resolvers (a failure the transport reported, #946) drained and ended. Nothing ended the resolvers' await, so its waiters kept waiting until the resolver returned. A resolver that never returns stranded them for good.

## Root cause

Two gaps, each enough on its own:

- **Nobody held a handle to the run.** `failLand` cancelled the action jobs, whose boxes it can reach. The initialization's resolvers ran inline on the initialization's task, and no segment could cancel them.
- **The no-deadline path couldn't return early anyway.** A task group waits for its children, so cancelling the task around `runGroup` ends it only once every resolver honours the cancellation. The deadline path runs the group in an unstructured task and races it, which is what lets it return at once. The fallback for "no deadline" dropped the race along with the timer.

## Fix

- `runWithDeadline` takes an optional deadline, and a nil one arms no timer. The init resolvers always run in the race, so a cancel returns `CancellationError` at once, and the group counts as abandoned until it ends (#364's gauges).
- The initialization's begin segment makes a cancel box (`KeeperInitializeResolversTask`, which decides the start) with the `.runResolvers` request and keeps it on the side. The driver runs the resolvers in a task of their own, started through the box. `failLand` cancels the box in the failing segment, so both paths do it. The segment after the resolvers clears the box, so a failure during the record hand-off that follows cancels nothing.
- The existing drain guard in `initializeResolved` ends the initialization with the land's failure (`initializeEndedByDrain`).
- Review r1 on #996 found the other order: a failure applied before the begin segment found no box to cancel, and the box made after it was never cancelled. `initializeBegin` now checks the drain flag before either of its branches (`initializeApply`'s own check is now defensive). Review r2 then had the box decide the start: the driver creates the resolvers' task through the box, under its lock, so a cancel that comes first starts no task. `executeInitializeResolvers` (OnInitialize's lane alone) checks the caller's cancellation before the race, which narrows the window that is left: a cancel that lands after that check, before the race creates the group's task, still starts the group. The race still answers the waiters at once, and only a resolver that ignores the cancellation runs on the failed land. Closing it in code would need the check inside the race after the group's task exists, which isn't worth it for a resolver that already ignores cancellation (Review r3 on #996).

## Prevention

- A wait that something must be able to end needs both a handle the ending code can reach and a race that doesn't wait for the work. Check both when a deadline is optional: "no deadline" should mean "no timer", not "no race".
- When you add a way to end a flow (a failure, a drain, a stop), list the awaits it must cut and check each one has a cancel path from the segment that ends it.
- A cancel handle reaches only the ends that come after it exists. Where the handle is made, check for an end that came before (the drain flag, the caller's cancellation) before starting the work, and test that order on both paths: the end applied first, then the begin.
- Test with a resolver that ignores cancellation (`WatermarkGate.holdIgnoringCancellation`) and one that honours it. Only the first fails when the race is missing; only a missing cancel fails both.
- Bound such a test's waits on an event the waiting task's end appends (`EventLog.waitFor`), not on `withinHangBound`: that helper is a task group, so on the red run it waits for the very hang it bounds. #955's hosted case hit this first (the slot's watchdog killed the run at 300 s with no output), the same trap as [the 11-17 entry](2026-11-17-a-hang-guard-in-a-task-group-waits-for-the-hang.md).
