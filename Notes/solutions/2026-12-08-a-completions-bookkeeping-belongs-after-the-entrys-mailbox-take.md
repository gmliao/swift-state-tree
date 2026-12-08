---
title: "A completion's bookkeeping belongs after the entry's mailbox take, not at the top of the completion"
module: SwiftStateTurns
date: 2026-12-08
problem_type: logic_error
component: turn-core
symptoms:
  - "a quiescence waiter is answered between a worker's return and the step of its result"
  - "only on a machine with a mailbox, and only when mail is waiting when the worker returns"
  - "tests without mail pass; a waiter registered late hides it too"
root_cause: state_lowered_before_an_entry_that_runs_a_whole_segment_first
resolution_type: code_fix
severity: medium
tags:
  - turn-core
  - mailbox
  - quiescence
  - ordering
related:
  - "#1136"
  - "#1142"
  - "#1091"
---

# A completion's bookkeeping belongs after the entry's mailbox take

## Problem

`TurnWork.effects` (#1142) counts untracked effects in flight, for a test's settle. Its first
version lowered the count at the top of `TurnActor.complete`, as soon as the worker had returned,
and relied on this: the result steps in the same segment, a step that runs the next effect raises
the count again, and the quiescence waiters are only checked at the segment's end. So a waiter
would never see the count at 0 between one effect's return and the next one's start.

On a machine with a mailbox that is false. `complete` calls `beginEntry()`, which takes the
mailbox first. When mail is waiting, the take steps it and runs a whole segment, and that
segment's end checks the waiters, before the worker's result has stepped. With the count already
lowered, the waiter is answered true with the next effect about to start.

A smaller form exists without a mailbox: checking the waiters directly when a worker returns
nothing, and then running a segment that can still step parked inputs, reads the count before
those inputs ran.

## What didn't work

- Reasoning from "one completion, one segment". An entry on a mailbox machine can run two: the
  mail's, then its own.
- The first tests. They had no mail waiting, and their waiter was only a task that had been
  created, not one known to be registered, so on some orders the wrong path was never taken.

## Solution

Keep the effect counted until the actor actually processes its return:
- with a result, lower the count right before `core.step(input, …)`, after `beginEntry()` and
  `entryBoundary()`;
- with no result and no mailbox, lower it after `beginEntry()` and let the segment's end check the
  waiters;
- with no result on a mailbox machine, the path that returns without a segment: lower it and
  check the waiters there. It is the only place they are checked outside a segment's end.

The regression posts a mail while the first effect is out, with the waiter confirmed registered
(`onQuiescenceRegistrationForTesting`), and reads `quiescenceWaitersForTesting` once the chained
effect has entered.

## Prevention

- In `complete`, `gateReturned` and any other entry: state a waiter can observe changes after the
  entry's mailbox take, next to the step it belongs to. Anything changed before `beginEntry()` is
  visible to a full segment that isn't the entry's own.
- A test of "no gap" needs the event that can open the gap (here, mail waiting), and a waiter the
  test knows is registered before it releases the work.
