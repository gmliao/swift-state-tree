---
title: "Flipping a default path: sweep Examples, Tools and their scripts, the test twins, the merge's other side, and absolute event counts"
module: SwiftStateTree
date: 2026-12-11
problem_type: testing_practice
component: keeper-join-path
symptoms:
  - "a test that passed on the flip's branch fails after the merge that brings in main's new rows"
  - "an example or a tool still runs the old path after the default flipped"
  - "a filtered test row is red 2 times in 5 alone, after a shared helper changed"
  - "waitForInputs(named:count: 1) returns before the step the row meant"
  - "a test driver throws that a join wasn't answered at its tick, on tick lands only"
root_cause: default_flip_missed_callers_outside_sources_and_tests
resolution_type: established_pattern
severity: medium
tags:
  - default-flip
  - join-flow
  - test-harness
  - flaky-test
related:
  - "#954"
  - "#1314"
  - "#1335"
---

## Problem

#954 moved the keeper's join from the old "drive" path to the join flow in two steps: F1 made the flow the default (#1314), and F2 deleted the drive. Each step found callers of the old path that the first sweep missed, and one shared test helper changed what other rows counted.

## Root cause

A default flip changes every caller that didn't choose a path, not only the ones under `Sources/` and `Tests/`:

- `Examples/*` and `Tools/*` build their own keepers and lands, and run under the new default.
- Scripts that run those tools (load tests, benchmarks, E2E wrappers) pass environment and flags that may still name the old path.
- A test twin that builds the keeper's core by hand (the core differential's harness) declared its own join path instead of reading the keeper's default, so it kept testing the old one.
- A merge of `main` into the flip's branch brings rows written against the old default. They only run under the new default after the merge.

F2's shared stepper (`LiveLandTurns.stepTicks`, used by the core harness's `coreJoin`) also started stepping ticks during joins. Each tick takes its own record later, so a row that waited for `tickRecordTaken` with an absolute `count: 1` could be satisfied by a join tick's record, before the tick the row held. The row then read the stop's phase too early: red 2 times in 5 alone, green 10 of 10 after the fix.

F2 also widened a wait count: `joinsAwaitingTick` started counting a join parked on its player's leave, so the stepper would step the leave's tick (the takeover gap). Two drivers outside the keeper stepped one tick per "a join waits for its tick" signal and then expected the join answered: the NIO differential harness (`DiffRunner`) and the public `DeterminismCheck`. For a takeover, that one tick was the leave's, and the join was answered a tick later. The full macOS run caught the harness on its tick cells; the draft's cheap checks build no Swift, and the touched suites didn't include either driver.

## Fix

- Sweep `Examples/*`, `Tools/*` and the scripts that run them for the old path's name and its environment key, and build each one.
- Make a test twin take the same declaration the keeper uses (`declareJoinFlow()`), not a path of its own.
- After merging `main` into a flip branch, rerun the suites whose rows the merge added or changed, under the new default.
- Count an event from a baseline taken after the set-up: wait for every set-up event to land first, then wait for `baseline + 1` (`shutdownDropsQueuedLeave512`).
- A driver that steps on a wait count's signal steps until the thing it waits for happened, bounded, not one step per signal (`DeterminismCheck`'s join steps, `DiffRunner`'s leave-then-join steps).

## Prevention

- A default flip's plan lists every caller outside `Sources/` and `Tests/` and the scripts that start them, with a build or a run for each.
- A test harness builds its core from the same declaration as production.
- A flip branch that merges `main` reruns the merged rows before it asks for review.
- A row that waits for "the next" event of a kind never uses an absolute count when a shared helper can produce that event too.
- Widening what a wait count counts sweeps every driver that steps once per signal: grep the count's readers (`waitForJoinsAwaitingTick`) in `Sources/`, `Tests/` and the public testing products, and run each one.
