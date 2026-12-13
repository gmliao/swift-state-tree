---
title: "A settle predicate counts a hand-off in the step that makes it: an unstructured task that later sends an input needs something non-zero in between"
module: SwiftStateTree (keeper test harness)
date: 2026-12-08
problem_type: logic_error
component: test-harness
symptoms:
  - "a test harness reads a land as settled while a teardown, or an initialization, is about to start"
  - "a tick is stepped on a land that is ending, or a state is read before OnInitialize ran"
  - "nothing is in flight by any count at that moment"
root_cause: work_handed_to_an_unstructured_task_is_invisible_until_the_task_sends_its_input
resolution_type: code_fix
severity: medium
tags:
  - test-harness
  - quiescence
  - termination-detection
  - keeper
related:
  - "#1136"
  - "#1151"
  - "#1142"
---

# A settle predicate counts a hand-off in the step that makes it

## Problem

The keeper's test harness (#1151) settles a land before it steps a tick or reads the state:
"every call arrived, no drain scheduled, no effect in flight that isn't held". Review found two
moments when all of that is zero and work is still on its way:

- **A failure's teardown.** The step that fails the land sets `drainRequested` and emits an
  output; an owner task picks the output up and sends `.drainStart` later. Between the two no
  effect is in flight, so the land read as settled, and a harness would step a tick on a land
  that is about to end.
- **The initialization.** The keeper's `init` starts it from a task of its own. A settle that
  arrived before that task ran saw an idle, uninitialized land.

Both have the same shape: a step (or an initializer) hands work to an unstructured task, and
the work becomes countable only when that task sends its input.

## The rule

A predicate over "nothing can run" must count a hand-off **in the step that makes it**, not
when the receiver picks it up. For every unstructured task on a path that later sends an input,
something must be non-zero from the hand-off until that input steps.

This is the classic rule of termination detection: `sync.WaitGroup` wants `Add` called before
the goroutine starts, never inside it, and Dijkstra–Scholten counts a message at its sender
until the receiver acknowledges it. An idle check that only reads receivers' state has a window
at every hand-off.

## What was done

- The teardown: the settle refuses while `drainRequested && drainPhase == .notStarted`. The
  flag is set in the failing step, so the window is closed by a value that step already wrote.
- The initialization: the harness builds its keeper through a named entry that has no eager
  start (`LandKeeper.init(withoutEagerInitialization:)`), attaches its seams, then starts and
  awaits the initialization itself. No task of the keeper's own is in the path.

A trap on the way: the first form of that fix bound the keeper's test-only switch
(`LandKeeperTesting.$defersInitialization`) from the harness, which lives in Sources. A census
test pins "no source sets it", and the filtered run that verified the fix didn't include it.
A fix that reaches for a test-only switch from Sources trips the census that guards it: grep
the switch's own guard test before using it, and give the caller a named entry whose callers
the census can count.
- The effect count (#1142) is already of this kind: it is raised in the step that calls `run`,
  before the worker is launched.

## How to check a new path

For a predicate like this, list every `Task { }` and every emitted output on the paths the
predicate covers, and for each one name the value that is non-zero between the hand-off and the
input it leads to. A path with no such value is a window. A test forces it with a hold at the
receiver (here the keeper's `.landFailedTeardown` hold, and the initialization's deferral), and
asserts the wait is parked while the hold is closed.

The core's mailbox is a hand-off too (#1105): a posted mail changes nothing the predicate reads
until a step takes it, and a settle's own check takes no mail, so the predicate counts stored
mail (`TurnSettleView.hasMail`).
