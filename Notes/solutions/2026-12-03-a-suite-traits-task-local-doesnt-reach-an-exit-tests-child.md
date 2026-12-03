---
title: "A suite trait's task-local doesn't reach an exit test's child: set it inside the body"
module: Tests (Swift Testing exit tests)
date: 2026-12-03
problem_type: testing_practice
component: exit-tests
symptoms:
  - "An exit test in a suite with a path trait behaves as if the trait were absent"
  - "The child traps on an unrelated precondition (\"Index out of range\") before the check the test expects"
  - "An exempt case (expected exit 0) exits with the code its own guard uses"
root_cause: exit_test_body_runs_in_a_fresh_process_without_the_parents_task_locals
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - exit-tests
  - task-local
  - traits
related:
  - "#700"
---

# A suite trait's task-local doesn't reach an exit test's child: set it inside the body

## Problem

After the switch that builds live keepers on the turn core by default (#700 K2-2 4d-5), every exit test in a `.actorPath` suite ran its keepers on the core:
- the differential's MF1 child trapped with "Index out of range" instead of printing the refusal it checks;
- TransportRefusalTests' exempt case after the destruction exited 3, its own guard, instead of 0.

The suites carry `.actorPath`, a `TestScoping` trait that sets the task-local `LandKeeperTesting.path = .actor` around each test.

## Root cause

`#expect(processExitsWith:)` runs its body in a new child process. The child runs only that body. A task-local set by the parent's trait, or by any `withValue` around the `#expect`, doesn't exist in the child. So the child reads the default path, which is the core since the switch.

## Fix

Each exit-test body in a `.actorPath` suite sets the path itself: `await LandKeeperTesting.$path.withValue(.actor) { ... }` inside the closure. That covers TransportRefusalTests (9), TransportAdapterInTurnSyncTests (1) and the differential's two.

A lint keeps the next one from forgetting it: `KeeperCensusTests.exitTestsInActorPathScopesSetThePath` scans `Tests/`. It fails for every `processExitsWith` in an `.actorPath` suite or test whose first lines don't set `$path.withValue(.actor)`. It was red on the 12 bodies before the wrap.

## Prevention

- A trait that scopes a task-local (or any in-process setting) doesn't apply to an exit test's body. Set it inside the body, or pass it through the environment.
- When a default changes, grep the exit tests in suites that opt out of it (`processExitsWith` in the trait's files). They don't opt out unless the body does.
- An exit test that dies early on an unrelated trap usually built something other than what the test meant to build. Read the child's stderr before suspecting the check.
