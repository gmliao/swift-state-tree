---
title: "A test hook that wakes a waiter in the middle of a keeper segment shows the test a half-done segment; resume it after the segment"
module: SwiftStateTree
date: 2026-12-13
problem_type: testing_practice
component: keeper-test-hooks
symptoms:
  - "A row that waits for the land's failure and then reads the output gate fails every time, serially: the gate is still open"
  - "waitForFailureForTesting returns true, and the state it should have left behind isn't there yet"
root_cause: the_waiters_were_resumed_inside_the_call_that_sets_the_flag_not_after_the_segment_that_sets_it
resolution_type: code_fix
severity: low
tags:
  - testing
  - waiters
  - keeper
  - segment
related:
  - "#1453"
---

# A test hook that wakes a waiter in the middle of a keeper segment shows the test a half-done segment; resume it after the segment

## Problem

`failureReachesTheBoundRequester` waited with `waitForFailureForTesting()` and then expected the bound adapter's output gate to be closed. It failed 20 of 20 serial runs on main at `5b00f860`.

## Root cause

On the core path the wait parked on the shared drain flag, and `KeeperDrainFlag.setFailed` resumed the waiter inside the call that set the flag. That call is in the middle of `failLand`'s segment. The segment goes on after it (the recorder entry, dropped inputs, cleared players) and only then closes the output gate. The test task woke on another thread and read the gate about 150 µs before the close returned (markers, three red runs: waiter resumed, test reads `closed=false`, `closeOutputs` returns). The keeper-side waiters already avoided this: they are staged into the segment's outputs and resume after it.

## Fix

`setFailed` wakes nobody. `failLand` stages `endFailureSegment` into the segment's outputs, next to the keeper-side waiters, and the wait returns true only once that has run. A waiter that parks between the flag and the end of the segment waits for the end too, so the wait checks "the segment ended", not "the flag is set". The test needed no edit.

## Prevention

A hook that wakes a test must wake it after the segment whose effects the test will read, not at the line that sets the observable flag. Check the flag's other readers too: a late arrival must wait for the same event. A mutant that resumes inside the setter again turns the row red serially, so the row pins the order.

A flow link that sets the flag in an entry that then settles drops its staging and skips `failLand`, so nothing ends the segment: that test link calls `endFailureSegment` itself. A new staged wake-up has the same hole wherever a step's staging can be dropped.
