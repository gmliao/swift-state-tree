---
title: "A deadline from now plus a caller's duration wraps into the past, or traps, when the duration is huge"
module: SwiftStateTreeTransport, SwiftStateTurns
date: 2026-12-11
problem_type: bug_class
component: deadlines
symptoms:
  - "A far-future deadline times out at once"
  - "A trap in `Duration.components` for a duration whose seconds don't fit `Int64`"
root_cause: unchecked_wrapping_add_and_narrowing_conversion_of_a_caller_duration
resolution_type: established_pattern
severity: medium
tags:
  - deadline
  - duration
  - overflow
  - saturation
related:
  - "#1291"
  - "#1302"
  - "#1176"
  - "#963"
---

## Problem

#1302's first head turned a registration's `deadline:` into a budget and then into an absolute instant on the core's clock, `turn.now.nanoseconds &+ budget`. The budget's conversion saturated a huge duration to `Int64.max` nanoseconds. Then `&+` wrapped `now + Int64.max` to a negative instant, which is in the past. A contended registration with a far-future deadline was refused `.timedOut` at once, the opposite of what its caller asked. On the way there, `Duration.components` traps when the duration's seconds don't fit `Int64` (`Duration` is 128-bit), before any saturation could apply.

## Root cause

A caller's duration can be anything `Duration` holds, and the code assumed it fits. Each step was saturating or wrapping on its own: a saturated input fed into a wrapping add.

## Fix

- The instant is `TurnInstant + Duration`, which adds in `Int128` and clamps at `Int64`'s range.
- The nanoseconds conversion clamps from `duration.attoseconds / 1_000_000_000` in `Int128`, never through `components`.

Each is pinned by a case: a registration with a `.nanoseconds(Int64.max)` budget waits behind a held owner and registers after the release, and `nanoseconds(.seconds(Int64.max) * 4)` is `Int64.max`.

## Prevention

- An instant built from `now` and a duration a caller gave uses a saturating add (`TurnInstant + Duration`, `TurnCore.saturatingDeadline`), never `&+` or a plain `+` on `Int64`.
- Converting a `Duration` to integer nanoseconds goes through `attoseconds` in `Int128` and clamps. `components` traps on a huge duration.
- A test with the extreme value (a `Duration` past `Int64` seconds, a budget of `Int64.max` nanoseconds) sits beside any case with an ordinary deadline. It is the same class as `safeTaskSleep`'s overflow-safe conversion (#963, #1176).
