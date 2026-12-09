---
title: "A reviewer's probes are written against the base: restage them before calling them the change's tests"
module: SwiftStateTreeTransport
date: 2026-12-09
problem_type: testing_practice
component: join-membership-queue
symptoms:
  - "A probe case that was red on main stays red after the fix, or one that was green turns red, and the fix is blamed"
  - "A plan says a change \"keeps main's behaviour\" and a side-by-side run of both paths shows a difference"
  - "A case reads a log or a counter right after a handler returns and fails only under a parallel run"
root_cause: probe_cases_model_the_base_or_a_mutant_not_the_change
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - review
  - probes
  - hold-points
  - join
related:
  - "#1097"
  - "#1172"
  - "#548"
  - "#1188"
---

## Problem

The join queue split (#1097, the membership queue no longer held while the keeper's join waits) went through four plan rounds. The review's second reader wrote probe cases for each round, against main, and they became the change's first tests. Applied to the branch, 19 of 35 were red, and not all for the same reason.

## Root cause

A probe is written to show something about the code it was run on. Four kinds came in one patch:

- **A defect of the base** that the change fixes: red on main, green after the fix. These are the change's tests as they stand.
- **The base's behaviour, pinned** ("main serializes this, then permits that"): green on main, red after the change by design. Kept as they are, they would fail the change for doing its job.
- **A mutant modelled through a hook** in Sources ("the same code with the refusal moved before the defer"): red by design, on any version. It is a note about a wrong implementation, not a test of the right one.
- **A defect the change leaves alone** (#548): red before and after. In the change's suite it would read as accepted, or as the change's failure.

Two more traps showed up while sorting them:

- A probe staged through a hook that bypasses the thing the change removes (here, the queue's wait) passes or fails for the hook's reason. After the change the real call does what the hook modelled, and the case has to make the real call.
- A case that reads the event log right after the handler returns was green on main and flaky on the branch: the frame goes through the session's writer, and the change moved the answer one queue hop later. The case was racing all along.

The plan had its own version of the first problem: it said a path "keeps main's behaviour" from reading one path. Run side by side, the two paths ran the same handlers and recorded different sync streams.

## Fix

Each probe case was sorted before it counted as a test: kept (a base defect the change fixes), rewritten to assert the change's promise (a pinned base behaviour), dropped with its hook (a mutant model), or moved to the issue that owns it (an out-of-scope defect, with its staging and source in a comment there). Cases staged through a probe hook were restaged through the change's own hold points, and every hook the patch had added to Sources was removed. Reads of a log after a handler's return wait for the frame first.

## Prevention

- Before a probe patch becomes a test suite, run it on the base and on the change, and for every case whose colour is not "red on the base, green on the change" write down which of the four kinds it is.
- A case that needs a hook in Sources to model the change is a sketch. Its real form calls the changed code and stages the order with a hold point.
- "Keeps the base's behaviour" in a plan is a claim about two runs. Make both, with the same schedule held the same way, and compare what is recorded, not only which handlers ran.
- A case must not read what a handler sends from the fact that the handler returned: wait for the frame (`waitFor`), then assert the whole list.
