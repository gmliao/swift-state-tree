---
title: "Check the keeper and adapter query entries for cross-module specialization"
module: SwiftStateTurns
date: 2026-12-17
problem_type: performance_collapse
component: turn-actor
symptoms:
  - "KeeperStepBench dirty-output instructions more than double while the step specialization check passes"
root_cause: opaque_cross_module_query_entry
resolution_type: code_fix
severity: high
tags:
  - specialization
  - turn-actor
  - keeper
related:
  - "#1688"
  - "#1671"
  - "#1625"
---

## Problem

The first release comparison for #1671 measured 16.82% more instructions per clean
answer and 127.83% more per dirty output. The send and step specialization checks passed.

## Root cause

In the release binary, `LiveLandTurns.syncTurnTicket` called the generic
`TurnActor.receiveAndQuery`. The wrapper's body was invisible to the keeper's module.
It called generic `stepAnswer` and, for dirty answers, generic `runSegment` and
`drainProducts`. Specialized copies reached by send could coexist with these calls.
The adapter crosses the same module boundary through `checkedQuery`.

## Fix

Expose the query wrappers, entry check and delivery callback to specialization with
`@inlinable` in [TurnActor.swift](../../Sources/SwiftStateTurns/TurnActor.swift).
Keep delivery ordering intact. The DEBUG nested entry test counts appends directly,
including batches drained before the caller can inspect the queue.

## Prevention

The core owns the entry and step annotations. An adopter keeps its actor non-generic.
It cannot expose a missing body across the module boundary. Run
`swift test --filter TurnInlinableLintTests` to catch missing `@inlinable` declarations
without a release build. The [source lint](../../Tests/SwiftStateTurnsMacrosTests/TurnInlinableLintTests.swift)
also fails when a reasoned exception goes stale.

When adding a driver entry, trace calls from the actual adopter in a release binary.
[check-turns-inlinable.sh](../../scripts/check-turns-inlinable.sh) checks the keeper's
`receiveAndQuery` and adapter’s `checkedQuery` path separately. Remove `@inlinable` from
the keeper wrapper alone to verify the check catches a regression. Rerun the paired
benchmark to measure the effect. Symbol presence alone cannot establish its size.
