---
title: "A test machine can misread the core it tests: pin its own model with a row"
module: SwiftStateTurns
date: 2026-12-17
problem_type: testing_practice
component: turn-core-test-machines
symptoms:
  - "a timer row times out: the timer never fires"
  - "a test machine's op does nothing, and the row under it waits for an event that can't come"
root_cause: test_machine_assumed_core_behavior_the_core_does_not_have
resolution_type: established_pattern
severity: low
tags:
  - testing
  - turns
  - timers
  - test-machine
  - hang-bound
related:
  - "#546"
---

**Problem.** A new test machine (`OwedMachine`, for 0a's owed-command rows) had a `.timer` op that armed a timer under key `"t"` without starting the key. The row that waited for the timer's step timed out at its 60 s limit. The core was right, and it documents the rule: `Turn.timer(at:for:_:)` does nothing when `key` isn't live. The test machine's model of key lifetime was wrong: it assumed that arming a timer starts its key.

**Root cause.** A test machine is code that holds its own beliefs about the core. When a belief is wrong, the row under it fails far from the cause (here, as a timeout), or worse, passes for the wrong reason. A fixture bug of this kind can't be told apart from a core bug by the failing row alone.

**Fix.** The op starts the key when it isn't live, then arms the timer. A row pins the machine itself: after the op, the core holds a timer for the key (`core.rt.timers`, read through `@testable`). With the key start removed, that row fails at once, while the timer row fails only at its time limit.

**Prevention.** When a test machine's op relies on a core rule (a live key, a started generation, an open entry), give it a row that checks the op's effect on the core directly, right after the op. Give it a mutant that breaks the op, and check that the pin row goes red first. Read the core API's documentation for "does nothing when" clauses before writing an op that calls it.
