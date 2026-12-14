---
title: "A mutant edit made while the previous run is still compiling can leave the mutant uncompiled, and the row passes under it: gate each mutated build on pgrep, or run the steps in one script"
module: SwiftStateTree
date: 2026-12-14
problem_type: testing_practice
component: test-method
symptoms:
  - "a row passes under the mutant that should kill it"
  - "a background run is reported as done when its launcher returned, not when swift test did"
  - "two swift test runs on one checkout, one editing sources while the other builds"
root_cause: mutant_edit_raced_the_previous_runs_build
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - mutants
  - build
  - pgrep
related:
  - "#1538"
  - "#1537"
---

# A mutant edit made while the previous run is still compiling can leave the mutant uncompiled

## Problem

For #1538 the first evidence run of the red-first row said it passed under the old settle, twice. The old settle was a mutant: one line removed from `harnessSettle`. A later run that logged every term of the settle at each check showed the old settle answers `settled` at once with all counts zero, and the same row went red. The two earlier "passes" were wrong.

## Root cause

The runs overlapped in one checkout. The green run was launched in the background and its launcher returned at once (the completion notice announced the launcher, not `swift test`). The next step restored one source file, edited another to make the mutant, and started the red run while the green run was still compiling. SwiftPM compiled whatever the files held at the moment each module was reached, so the red run's binary was built from a mix, or the first run's compile read the mutant and the second run reused its products. In either case the mutant was not what ran, and a passing row under an uncompiled mutant looks like a row that doesn't kill it.

## Fix

Re-ran the probe alone, after `pgrep -x swift-build || pgrep -x swift-test` printed nothing: the row went red under the real mutant. The two earlier results were discarded and said so in the PR.

## Prevention

- **Gate every mutated build on `pgrep -x swift-build || pgrep -x swift-test` printing nothing**, in the same command that edits the source and starts the run. Two separate `pgrep -x` calls, not `pgrep -x a b`: the two-pattern form is macOS-only. A background launcher's completion is not the run's end: wait on the run's exit file.
- **Or do the whole sequence in one script**: restore, mutate, run, wait, restore, in that order, so no edit can land while a build is going.
- **A row that passes under its own mutant needs one more check before it is reported as not killing it**: that the mutant was in the compiled binary. A diagnostic line at the mutated site, printed by the run, shows it.
- Related: [an "equivalent" mutant needs the combined-failure case checked](2026-11-24-an-equivalent-mutant-needs-the-combined-failure-case.md), for the other reason a mutant survives.
