---
title: "A launched task reads a side table after the step that launched it: a later step may have removed its entry"
module: SwiftStateTree (join flow)
date: 2026-12-11
problem_type: race_condition
component: keeper-join-flow
symptoms:
  - "Fatal error: #954: the resolve link's prepare parks its resolvers' inputs before its request"
  - "the test runner dies with SIGILL when a newer login for the same player arrives while the older join's resolvers wait"
root_cause: effect_task_reads_state_its_launching_step_left_for_it_after_a_later_step_pruned_it
resolution_type: code_fix
severity: high
tags:
  - effects
  - side-table
  - supersede
  - precondition
related:
  - "#954"
  - "#1321"
---

# A launched task reads a side table after the step that launched it

## Problem

The join flow's resolve link parks its resolvers' inputs in a side table (`KeeperFlowReads`
rows, by caller) and requests the merged resolver run in the same step. The run is an effect:
`TurnActor.launch` starts its task, and the task takes the inputs when it begins. The keeper
prunes a row at the end of any step in which the row's join ended. A newer login for the same
player supersedes the older join at its intake. When that step ran before the older run's task
began, the prune removed the row with its inputs, and the task's take found nothing and hit
the precondition that guards the park-before-request order. A test harness hold before the
take widened the window; in production it is the task's start latency.

## Cause

The step that launches an effect and the effect's task are not one segment. Any state the task
reads from shared storage, rather than from its own request, can change in between, and an
end hook that cleans up "rows of ended joins" doesn't know a launched task still needs one.

## Fix

- The prune keeps an ended row whose inputs are still parked and marks it
  (`endedBeforeTake`). The task's take then answers `.ended` and removes it, and the run
  throws `CancellationError` without running a resolver.
- The take comes before the "no resolvers" early return, so every launched run takes, and no
  kept row waits for a take that never comes.
- On a draining land the prune drops kept rows too, and a take that finds no row there answers
  `.ended`. On a live land a missing row is still the precondition failure: the order guard
  stays.

## Lesson

When a step hands work to a task through shared storage, the storage's cleanup must know about
tasks that were launched but haven't read yet. Prefer passing the data in the request: that is the
preferred shape, and #1321 asks the turn core for a request payload that isn't plain data, after
which this workaround goes. Until then, when it can't go there, make the reader's take the one
place that ends the entry, and give the cleanup a tombstone instead of a delete. A test holds the task before its read (a hold
at the effect's start) and ends the owner in between.
