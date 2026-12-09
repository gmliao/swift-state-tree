---
title: "Idle is no member and no work in flight: a check on the member set alone misses work that already left it"
module: SwiftStateTree (keeper lifecycle)
date: 2026-12-09
problem_type: logic_error
component: keeper-lifecycle
symptoms:
  - "a land with DestroyWhenEmpty is destroyed while another player's OnLeave resolver still runs"
  - "the OnLeave of the second-to-last player to leave is never applied"
  - "a leave returns success although its OnLeave was dropped"
root_cause: idle_decided_from_members_while_work_that_left_them_is_in_flight
resolution_type: code_fix
severity: high
tags:
  - timer
  - lifecycle
  - leave
  - quiescence
related:
  - "#1167"
  - "#1164"
  - "#1097"
---

# Idle is no member and no work in flight

## Problem

The empty-room timer decided "empty" from `players.isEmpty`. A leave removes its entry from
`players` first and runs its OnLeave resolvers after; the OnLeave input is queued only at
their end. Two players leaving close together: p2's resolver runs, p1's leave ends and arms
the timer, the timer fires, the drain starts, and p2's OnLeave is dropped at its append. Its
`leave` returned success.

Each arm site knew its own leave was done; none knew about another leave still in flight.

## Cause

Quiescence decided from one counter (the members) while work that left that counter is still
running. The firing is a second decision point, later than the arm, and the state it reads
must include the work in flight, not only the members.

## Fix

- The firing does nothing while `leavesInFlight` is non-empty, as it already did for a rejoin
  reservation, and marks the firing spent (`destroyFiringIgnored`).
- Every end of a leave that is not a drain re-arms: the OnLeave's apply (`applyInputs`) and
  the end of a reservation through one helper (`rearmDestroyAfterIgnoredFiring`), the failed
  resolvers by calling `scheduleDestroyIfNeeded` directly, as they did before. The ends inside
  a drain need none.
- A leave whose OnLeave a drain drops returns `landClosed`, not success. A join's kick still
  goes on to J2c, which answers `landShuttingDown`.

## Lesson

When a check means "nothing left to do", list every piece of work that has left the counted
set but not finished, and count it too. Then list every end of that work and make each one
an arm site (or show it runs only inside the teardown).

A test holds the in-flight work on a gate and the firing at its hold point; a timer race
proves nothing.
