---
title: "A new arm site of a timer inherits none of the old sites' preconditions: list the states the old sites don't arm in"
module: SwiftStateTree (keeper lifecycle)
date: 2026-12-09
problem_type: logic_error
component: keeper-lifecycle
symptoms:
  - "a land with DestroyWhenEmpty is destroyed while its last player's OnLeave resolver still runs"
  - "the OnLeave of the last player is never applied"
  - "an empty land's destroy is pushed back by a full delay after a failed join"
root_cause: new_timer_arm_site_without_the_old_sites_preconditions
resolution_type: code_fix
severity: high
tags:
  - timer
  - lifecycle
  - join
  - reentrancy
related:
  - "#1097"
  - "#1164"
---

# A new arm site of a timer inherits none of the old sites' preconditions

## Problem

The empty-room timer (`DestroyWhenEmpty`) had a few arm sites, each reached only in a state
where arming is right: after a leave's OnLeave was queued, after a rollback. #1097 step 6 made
the timer's firing do nothing while a join's reservation stands, and added one arm site to
make up for such a spent firing: "when the last reservation ends and the room is empty, arm".

That condition was true in states the old sites never arm in:

- The last player's leave was still in its OnLeave resolver, so its OnLeave was not queued and
  no timer was armed yet. A rejoin waited behind that leave, took a reservation and was
  cancelled. The new site armed the timer. A timer shorter than the rest of the resolver
  destroyed the land, and the drain dropped the OnLeave.
- A join that had already inserted its entry and failed later still carried its reservation
  in the attempt's data. The new site armed a second time, over the timer the rollback armed,
  and pushed the land's end back by a full delay.

## Fix

The new site arms only for the event it exists for. A flag is set where a firing is ignored
for a reservation, and cleared by a cancel and by any arm. The reservation's end arms only
when the flag is set and no reservation is left.

## The rule

Before adding an arm site for a timer (or a start site for any one-shot), list the states in
which the existing sites do not arm, and why. The new site's condition must be false in each
of them, or the reason must not apply. "The room is empty" was the old sites' result, not
their precondition: each of them also knew that its own leave's OnLeave was queued.

That knowledge is about the site's own leave only. With two leaves, the first one's append
arms the timer while the second player's OnLeave resolver still runs, and the land can be
destroyed with that OnLeave never applied. That happens without any takeover and predates
this change (#1167). So the old sites are not a safe model either: list the states, don't
copy a site.

Prefer a condition that names the event the new site compensates for (a firing was ignored)
over one that describes the state it expects to find (empty, no reservation).

## Test

A case per state the old sites don't arm in. The second state above (a join that failed
after its insert) has no case of its own; the flag covers it because no firing was ignored
there. For the first one: a tickless land with a 1 ms
`DestroyWhenEmpty`, OnLeave's resolver on a gate, the rejoin cancelled with the gate closed;
no timer is armed, and the OnLeave applies once the gate opens.
