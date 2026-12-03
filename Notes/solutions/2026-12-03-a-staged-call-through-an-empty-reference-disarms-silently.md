---
title: "A staged call through an empty weak reference disarms its work silently: give the new owner its own input"
module: SwiftStateTree (LandKeeper, turn core)
date: 2026-12-03
problem_type: logic_error
component: keeper-turn-core
symptoms:
  - "A land with DestroyWhenEmpty is never destroyed once live keepers run on the turn core"
  - "waitUntilDrainStarted never returns; LandManager never removes the emptied land"
  - "No error, no log line: the timer runs, sleeps and ends"
root_cause: staged_closure_calls_an_owner_through_a_reference_left_empty_on_purpose
resolution_type: code_fix
severity: high
tags:
  - turn-core
  - timers
  - weak-reference
  - cutover
related:
  - "#700"
  - "#896"
---

# A staged call through an empty weak reference disarms its work silently: give the new owner its own input

## Problem

After the switch that builds live keepers on the turn core (#700 K2-2 4d-5), a `DestroyWhenEmpty` land was never destroyed. LandManager's auto-removal, the lifecycle log and the single-flight destruction cases all waited at their time limits. Nothing failed loudly.

## Root cause

A turn body stages its side effects as closures that reach the keeper through the side's weak `KeeperReference`. `scheduleDestroyIfNeeded` staged `destroyTimer(keeper: keeperReference?.keeper, ...)`. The core's side is built with a fresh, empty reference on purpose, so that a failing core step can't stage the actor path's teardown. The timer therefore got `keeper == nil`: it slept, checked its cancellation, called `keeper?.destroyTimerFired(ticket)` on nil and ended. The core had no input for the firing at all.

## Fix

- A new core input, `.destroyTimerFired(DestroyTicket)`. Its step checks that the ticket is still the side's current one and the land is empty, starts the drain with cause `.emptyTimeout`, and answers `.done`.
- The core's side carries a `destroyTimerTarget`. It takes the `.destroyTimerFired` hold point, then sends the input through the same weak core reference the server-input submitter uses.
- The call is awaited, so the timer's task ends after the step. A test can await the task and then read the drain flag.
- Cases: the timer drains the land. A stale timer (rejoin, then a new leave, after its own check) doesn't drain.

## Prevention

- When one owner's state moves to another (here, the keeper's to the core), grep every closure staged through the old owner's reference (`keeperReference?.keeper`), and decide for each where it goes on the new path. An optional-chained call on an empty reference is a silent no-op.
- Prefer an input on the owner that holds the state over a call back into an object that may not exist.
- A switch's first full run should include the slow, timer-driven paths (empty-room destruction, removal), not only the hold-based unit cases.
