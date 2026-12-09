---
title: "A fast path in front of a single-flight skips its rules"
module: SwiftStateTreeTransport
date: 2026-12-09
problem_type: bug_class
component: land-router
symptoms:
  - "A join that names an instance is refused as shutting down while auto-create is on, instead of getting the fresh instance"
  - "A join during a land's creation gets 'not found'"
  - "A method's doc promises behaviour that its callers' shortcut never reaches"
root_cause: a_map_lookup_before_the_single_flight_without_its_liveness_rule
resolution_type: design_rule
severity: medium
tags:
  - reentrancy
  - router
  - single-flight
  - draining
related:
  - "#1215"
  - "#96"
---

# A fast path in front of a single-flight skips its rules

## Problem

`LandManager.getOrCreateLand` promises that a draining stored land counts as absent (the join gets a fresh instance once the destruction ends) and that concurrent callers share one creation. The router's join to a named instance called `getLand` first, a bare `lands[landID]`, and called `getOrCreateLand` only when that returned nil. So a draining instance was returned and joined, and its keeper refused the join; with auto-create off, a creation in flight was invisible and the join got "not found".

## Root cause

The shortcut read the same map as the single-flight, but without the two rules that make the single-flight's answer right: the liveness check (`isDraining`) and the in-flight table. A lookup in front of a single-flight is only a fast path if it answers exactly what the slow path would for the cases it returns.

## Fix

In #1215 (R12): `liveLand` returns a stored land only when it isn't draining. On a miss, auto-create goes through `getOrCreateLand`; without auto-create, `landForJoinWithoutCreation` waits for a creation in flight and otherwise returns the stored land (a draining one is refused by its keeper, since nothing may recreate it).

## Prevention

- A fast path in front of a `SingleFlight` (or any guarded creation) applies the same liveness rule as the slow path, and either sees the in-flight table or falls through to it.
- When a method's doc states a promise ("a draining land counts as absent"), grep its callers for reads of the same state that bypass it.
- The same shape, a read that misses work another call has started but not published, is `2026-11-11-a-per-instance-close-misses-a-bind-after-its-snapshot.md` (a stop's snapshot) and #1215's R26 (a start's path snapshot that missed a registration in flight).
