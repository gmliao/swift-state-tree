---
title: "A rollback snapshot of a value-type model on every step copies each collection the step touches"
module: SwiftStateTurns
date: 2026-12-16
problem_type: performance_collapse
component: flow-engine
symptoms:
  - "a step that used to cost microseconds costs milliseconds once the engine keeps a copy of the model for a rare rollback"
  - "the cost grows with the size of the collections the step writes, not with what it writes"
root_cause: copy_on_write_turns_a_retained_snapshot_into_a_full_copy_on_first_write
resolution_type: design_rule
severity: high
tags:
  - performance
  - copy-on-write
  - value-types
  - rollback
  - flow-engine
related:
  - "#1637"
  - "#1650"
---

# A rollback snapshot of a value-type model on every step copies each collection the step touches

## Problem

#1637 PR 1a's first head (#1650) let a step round be refused whole: to undo its model writes, the engine kept `let modelBefore = self` before every round's body. The refusal is rare (a reply from a token kept past its round), but the snapshot was taken every round.

## Root cause

The model is a value type whose collections are copy-on-write. While the snapshot holds a reference to a collection's storage, the body's first write to that collection finds the storage shared and copies all of it. So every round pays a full copy of each collection it touches. Review measured it (`swiftc -O`, Swift 6.4.2): 200 rounds writing to a 200k-entry dictionary took 6 µs without the snapshot and 63 ms with it.

The rollback also had no precedent. The engine's existing failure path, a failed final check, doesn't roll the model back: it records the land's failure, and the host drops the work the step owed.

## Fix

The stale refusal drops the round's owed effects and its `then` and ends the instance, but keeps its model writes, as a failed final check does. The plan lists this under its Limits.

## Prevention

- Before adding a rollback, check what the existing failure path does. Match it unless there is a reason not to.
- Never hold a copy of a value-type model across the code that writes to it on a hot path just in case. If a rollback is truly needed, record undo entries for the writes made, or validate before writing.
- A rare path's guard shouldn't add cost to the common path: measure both with an optimized build.
