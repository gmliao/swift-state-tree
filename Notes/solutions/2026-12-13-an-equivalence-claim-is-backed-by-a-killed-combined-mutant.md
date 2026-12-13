---
title: "Overlapping guard terms make each one-term mutant survive: back the equivalence claim with a combined mutant that a row on the guarded route kills"
module: SwiftStateTree
date: 2026-12-13
problem_type: testing_practice
component: flow-engine-host
symptoms:
  - "each mutant that drops one term of a guard survives, and each is reported as equivalent"
  - "a row was added for a term's route, and the term's mutant still survives it"
  - "a guard reads state that the code before it already changed, so its terms overlap"
root_cause: overlapping_guard_terms_hide_each_one_term_mutant
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - mutants
  - equivalence
  - guards
related:
  - "#1420"
  - "#1422"
---

# Overlapping guard terms make each one-term mutant survive: back the equivalence claim with a combined mutant

## Problem

#1420's host guard on the flow's owed loop start has three terms: `!settled`, `side.failure == nil` and `!side.isDraining`. cloud2 ran a mutant for each term, and M1 (drop `!settled`) and M2 (drop `failure == nil`) both survived. Review asked whether a failure could reach the end link's own step. It can: a failure mail posted while the step runs settles it. A new row, `failurePostedDuringTheEndStepStartsNoLoops`, posts the mail from a probe hook in the end link, and M1 still survived it.

## Root cause

The terms overlap. The S1 fix moved the guard after `initializationFlowEndIfDue`, and that end's steps fail the land on the noted mail. A diagnostic print at the guard, under the new row, read `settled=true failure=true draining=true`: each term alone withholds the start, so dropping any one of them changes nothing. "Equivalent" was true for each one-term mutant, but a reviewer couldn't tell that from "the row doesn't reach the route".

## Fix

M123 drops all three terms at once. It dies on the new row: "loop starts after a failure settled the end's step: 1". That kill shows the row reaches the route and the guard holds there, so each surviving one-term mutant is equivalent by overlap, not uncovered. #1422 did the same for its M3 with M3b.

## Prevention

- **An equivalence claim for a guard term comes with a killed combined mutant.** Drop the term together with the terms that overlap it, and show that a row on the term's route kills that. Without the kill, the survivor may only mean the row never reaches the route.
- **Read the guard's inputs at the guard under the row**, as a diagnostic print does, before arguing which term carries the route. A fix that moves a guard (here, after the end's acts) can make its terms overlap.
- Related: [an "equivalent" mutant needs the combined-failure case checked](2026-11-24-an-equivalent-mutant-needs-the-combined-failure-case.md), the same idea for an aggregating validator's early guard.
