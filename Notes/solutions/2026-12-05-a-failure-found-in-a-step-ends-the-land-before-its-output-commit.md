---
title: "A failure found during a step ends the land before that step's output commit, not after it"
module: SwiftStateTree
date: 2026-12-05
problem_type: bug_class
component: turn-core
symptoms:
  - "a tick handler that calls the keeper ends the land, yet the tick's sync phase still ran"
  - "a join flipped, or sync lag moved, in the tick whose handler was refused"
  - "lateReentriesApplied moved where the refusal should have been applied before the output step"
root_cause: failure_applied_after_side_effecting_commit
resolution_type: code_fix
severity: high
tags:
  - turn-core
  - reentrancy
  - output-gate
  - failure-ordering
related:
  - "#700"
  - "#1089"
  - "#1105"
---

## Problem

A tick handler that calls the keeper's facade during the core's step is refused: the sentinel counts it, stores a `.keeperReentry` failure and closes the output gate. On the actor keeper the refusal went through the mailbox, which the keeper read before the turn's sync phase. On the core no mailbox is involved. The frame's late backstop (`lateReentry`) applied the failure only after the turn's output step. So the sync phase ran on a land that was already failing. The closed gate dropped its frames, but the commit around them still happened: a ready join flipped and its waiter resolved, sync lag moved, and the recorded drafts were kept (#1089 r1, MF-1).

## Root cause

The output gate guards only the enqueue (`if !outputGate.isClosed`). The output step's other effects are commits: the join flips, the `joinWaiters` resolutions and `applySyncLag`. They don't read the gate. "The gate is closed" is therefore not the same as "nothing of this step happens". A failure must be applied before the step that commits, not just before the frames go out.

## Fix

`runTurnOutputs` checks the sentinel's failure at its start, right after the pending transport failure: if a refusal is stored and the land hasn't failed yet, it applies it (`applyReentryFailure`) and returns before the sync phase. A refusal during a step ends the land before that step's output step, with no mailbox (maintainer's choice (b), plan K2-2 §14.2). The adapter-level test `handlerReentryEndsTheLandBeforeTheOutputStep` pins it. What tells the fix apart is the commits, not the frames (the closed gate drops those either way): the ready join doesn't flip and no flip commits, `reentryViolations` moves by 1 and `lateReentriesApplied` by 0. In KCD, `tokenlessStepBackstop` also sees no `runSyncPhaseInTurn` after the close.

## Prevention

- When a failure can be found inside a step, list every commit that the step's output phase makes, not only its sends, and apply the failure before the first one. A closed gate that drops frames doesn't undo state commits made around them.
- When a refusal moves from a mailbox to direct application, check that it is applied at the same point the mailbox was read, not at the next backstop.
- The output phase can find a failure too: user code that the sync plan runs (a policy's closure) can call the facade, and the refusal closes the gate while the plan is built. Re-check the gate before the commit, not only before the phase (#1095). The commit runs user code itself: the typed tables' writes re-insert each dictionary key and set element, which runs a user `Hashable` key's `hash(into:)` and `==`. So the gate is checked once more after those writes and before the first commit visible from outside, the join flips (#1101). Every site that runs user code before a commit needs its own check after it.
- A log handler is user code too: SwiftLog calls the handler synchronously, so a log line written inside the commit runs it between the gate check and the flips. A gate check can't follow every log line. So every log line the adapter's sync commit writes, through its own logger, the lifecycle log's error line or the outbound writer's ceiling line, goes through `logAfterCommit`, which emits it when `commitSyncPhase` returns (#1105). That covers the commit only: a log line from another step of the adapter still runs its handler where it is written. The tests use real log lines whose handler calls the facade (the lag close's warning, the joining-event drop, the lifecycle log's failed write at a join's flip), and check that the phase's frames went out before the land failed.
- Pin it with a counter that tells the two application points apart (here `lateReentriesApplied` stays 0), not only with "the land failed".
