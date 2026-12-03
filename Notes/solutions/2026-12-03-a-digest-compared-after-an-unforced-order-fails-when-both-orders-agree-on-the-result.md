---
title: "A digest compared after an unforced order fails even when both orders agree on the result"
module: SwiftStateTreeTests
date: 2026-12-03
problem_type: testing_practice
component: differential-harness
symptoms:
  - "a differential case fails once in many runs at expectSame, while its result assertions pass"
  - "the two digests differ only in a counter, such as nextSequence or pendingItemScans"
root_cause: an_unforced_order_that_changes_bookkeeping_but_not_the_outcome
resolution_type: established_pattern
severity: low
tags:
  - testing
  - differential
  - hold-points
  - flake
related:
  - "#1004"
  - "2026-11-19-a-harness-with-its-loops-off-must-order-the-work-it-starts"
  - "2026-11-26-read-the-failing-logs-codes-before-calling-a-flake"
---

# A digest compared after an unforced order fails even when both orders agree on the result

## Problem

`shutdownWhileFrozenDropsHeldIntakes` (the K2 differential) failed once in a combined suite run and passed in the next fourteen. Its result assertions held: both paths answered the held action `landClosed`. The failure was in the final `expectSame`, which compares the keeper's and the core's model digests.

## Root cause

The keeper's stop ends the debug freeze and schedules its input drain in one segment. After that, two things can run first: the resumed held action, and the drain that carries the shutdown turn. Nothing forced either order.
- If the action runs first, it takes a sequence and is queued, and the shutdown drops it.
- If the shutdown turn runs first, the action's intake throws `landClosed` before it takes a sequence.

Both orders give the caller `landClosed`. But in the second order the keeper's `nextSequence` and `pendingItemScans` end one lower. The core always takes the first order, because its re-entry happens inside its own step. So the digests matched only when the keeper happened to take the same order.

A test that asserts only results can't see this. Bookkeeping that the result doesn't depend on still differs, and a digest compares all of it.

## Fix

Force the order the core takes. The case holds the keeper's input drain (`LandKeeperHoldPoint.inputDrain`) until the resumed action's `action-queued` probe fires, then releases the drain. The silent `#expect`s now print their values, so a failure names its field.

## Rule

- A differential that compares whole digests needs every order before the compare forced, including orders that can't change the result.
- When a case fails only at the digest compare, read which fields differ before calling it a flake. A counter one apart is an unforced order, not noise.
- Give every `#expect` in such a case a message with its values. A failure seen once and not reproduced is lost if the assertion printed nothing.
- Save the log of a failing run to a file. Piping the run straight into `grep` loses the one failure you needed.
