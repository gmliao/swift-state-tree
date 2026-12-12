---
title: "A path selector (an env var or a task-local) needs a full test run on its new value before review, not only the touched suites"
module: SwiftStateTree
date: 2026-12-12
problem_type: testing_practice
component: keeper-drain-path
symptoms:
  - "the default run is green and the run with the selector set traps the test process"
  - "Precondition failed: #954 flow engine: the land ended with its teardown live"
  - "a test seam (a wait for a task) returns early on the new path"
  - "a test hits its 60 s time limit, then finishes in milliseconds once the limit cancels it"
root_cause: selector_verified_on_touched_suites_only
resolution_type: established_pattern
severity: medium
tags:
  - path-selector
  - drain-flow
  - test-harness
  - default-flip
related:
  - "#1335"
  - "#1362"
  - "2026-12-11-flipping-a-default-sweeps-every-caller-and-every-count.md"
---

## Problem

F5a (#1362) added the keeper's drain flow behind `KEEPER_DRAIN_PATH=flow`, with the drive as the default. Before review, the touched suites ran on both values and were green. A full macOS run under `KEEPER_DRAIN_PATH=flow` then trapped the whole `SwiftStateTreeTests` process and hid a second failure behind the crash. Both were in suites the change didn't touch (`KeeperCorePathTests`).

## Root cause

A selector changes every keeper a test builds without choosing a path, not only the rows written for the new path. The test seams that model the old path's structure meet the new one there:

- `.endCoreForTesting` ended the core mid-drain. That models a pre-4d-5 owner teardown. On the flow, the core can't end while its teardown is live (F5-core's precondition), so the engine trapped.
- `waitForTeardownTasksForTesting` awaited the owner's failure-teardown task. On the flow, that task only sends `.drainStart`, and the port's notice runs on a flow link, so the wait returned before the held notice.
- The first cut moved the `.landFailedTeardown` test hold from the owner's task into the notice link's worker, a core effect. Two `KeeperFlowFrameTests` rows then held it and read the core through `KeeperTestPort.flowCallersWaiting()`, which first waits for the core's quiescence (`.requests`, `.effects`). The read waited on the hold the test would open after it: a self-deadlock, broken only when the time limit's cancel ran the `defer { teardown.open() }`. The drain itself finished in milliseconds once the hold opened.

Neither seam is in a touched suite, so the touched-suite runs on both values couldn't see them. One trap in a shared test process also stops every later row, so a single run shows only the first problem.

## Fix

- Test seams learn the new path. `.endCoreForTesting` with a live teardown is refused with a test-only error, and the drive-only row says so. The teardown wait also waits for the drain's end when the drain flow is declared.
- The `.landFailedTeardown` hold went back to the owner's teardown task, before `.drainStart`, on both paths: no core request is in flight while a test holds it.
- Before review, run the full `swift test` (all targets) with the selector set to its new value.

## Prevention

- A change that adds a path selector reports two full runs before review: the default and the new value. A touched-suite run on both values is not enough.
- When the new-value run traps, bisect for the trapping row (`--no-parallel`, then the row alone), then rerun the rest of the target past it. The crash hides later failures.
- A test hold placed inside a core effect makes every quiescence-based read (a test port's settle) wait on that hold. Keep test holds outside the core's requests, or read without the settle while the hold is closed.
- Grep the test seams that encode the old path's structure (early ends, waits on old tasks, internal phase names) and give each one an explicit path or a form for the new path.
