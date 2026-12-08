---
title: "Moving a step later in an order opens a window: list every reader of the state it used to close, and test each on a harness that runs it"
module: SwiftStateTree (keeper join), SwiftStateTreeTransport
date: 2026-12-09
problem_type: logic_error
component: keeper-join
symptoms:
  - "a kicked session gets one more state update before its close"
  - "a land with DestroyWhenEmpty is destroyed in the middle of a sole player's takeover"
  - "a test of a timer passes with the fix removed"
root_cause: ordering_change_left_other_readers_of_the_window_unlisted
resolution_type: code_fix
severity: high
tags:
  - reentrancy
  - ordering
  - join
  - takeover
  - test-harness
related:
  - "#1097"
  - "#1160"
---

# Moving a step later opens a window: list who reads the old state in it

## Problem

Step 6 of #1097 makes a takeover's join wait until the old session's OnLeave has applied. On a
tick land that puts a tick between two things that used to share a step: the keeper removing
the old entry, and the keeper inserting the new one (with the transport admitting the new
session and ending the old one). Two readers of that gap behaved wrongly:

- **The transport's membership.** The old session was ended only at the new session's
  admission. In the gap it was still a member, so the tick's sync sent it a diff: a state
  update to a session that no longer owned the player.
- **The empty-room timer.** The land had no player in the gap. A `DestroyWhenEmpty` timer
  shorter than the tick fired there and destroyed the land in the middle of the takeover.

Neither is a bug in the code that moved. Each is a reader that relied on the gap being zero.

## Fix

- The old session is retired in the keeper's removal step, through a synchronous call on the
  transport port (`retireSessionInStep`), not at the admission.
- The timer's firing does nothing while a join's reservation is held, and the reservation's
  end starts the timer over when it leaves the room empty.

## The rule

When a change moves a step later (or splits one step into two), write down the state that is
now visible in between, and search for every reader of it: other modules, timers, the sync
phase, guards on "empty". Each reader gets a case that holds the system inside the window.

## The testing trap

The first two cases for the timer were written on the test core (the twin that the
differential tests drive). They passed with the fix removed. On the twin a timer's firing
never becomes an input, so the wait in the test was unreachable and the assertions after it
read a state the timer never touched. Rewritten on a live keeper, the same cases fail without
the fix.

Before trusting a green case, check that the event it waits for can happen on the harness it
runs on, and run it once with the fix removed.
