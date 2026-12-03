---
title: "Standard library calls and key path literals over a `State`-generic element allocate in a keeper turn"
module: SwiftStateTree
date: 2026-12-03
problem_type: performance
component: keeper-turn
symptoms:
  - "an allocation trace of a keeper turn shows `removeAll(where:)`, `contains(where:)`, `firstIndex(where:)`, `_halfStablePartition` or `map` frames inside libswiftCore.so, called from KeeperModel"
  - "`swift_getKeyPath` allocates on every call of a function that uses `\\.field`"
  - "replacing a key path with a closure saves fewer allocations than expected"
root_cause: keeper_code_is_generic_over_the_apps_state_so_stdlib_algorithms_on_state_dependent_elements_run_their_unspecialized_library_bodies_and_key_path_literals_are_built_at_run_time
resolution_type: code_fix
severity: low
tags:
  - performance
  - allocation
  - generics
  - specialization
  - key-path
  - keeper
related:
  - "#1024"
  - "#1007"
  - "2026-11-19-a-cross-module-generic-wrapper-runs-unspecialized"
  - "2026-12-03-count-a-turns-allocations-on-its-own-thread"
---

# Standard library calls and key path literals over a `State`-generic element allocate in a keeper turn

## Problem

#1007's allocation budget counted 16 allocations in a tickless action turn. 6 came from one line that removed the turn's executed items from the pending queue:

```swift
removePendingItems(Array(items.prefix(consumed)))
// in removePendingItems:
let executed = Set(items.map(\.sequence))
pendingItems.removeAll { executed.contains($0.sequence) }
```

The first fix replaced the set and the key path with a closure (`pendingItems.removeAll { p in items.contains { $0.sequence == p.sequence } }`) and reached 12, not the 10 expected: `removeAll(where:)` and `contains(where:)` still allocated.

## Root cause

`KeeperModel<State>`'s code is generic over the application's `State`, which is defined in another module, so it isn't specialized for it. An element type that depends on `State` (`LandKeeper<State>.PendingItem`) makes standard library algorithms on it run their unspecialized bodies in libswiftCore: `removeAll(where:)` (through `_halfStablePartition` and `firstIndex(where:)`), `contains(where:)` and `map` each allocate there. And a key path literal over such a type (`\.sequence`) is instantiated at run time by `swift_getKeyPath`, two allocations per evaluation.

The trace showed it frame by frame (`ALLOCATION_COUNTER_TRACE=1`, symbolized with `llvm-symbolizer --inlining`, see [counting a turn's allocations](2026-12-03-count-a-turns-allocations-on-its-own-thread.md)):

- the key path, 2;
- `map`'s array and its growth, 2;
- the set, 1;
- inside `removeAll(where:)`, 1.

## Fix

#1024: `removePendingItems` takes an `ArraySlice` (no `Array` copy at the caller) and compacts the queue with plain loops over `Array` indices: a linear match for a batch of up to 16 items, a `Set<Int64>` filled in a loop for a larger one (replay). The turn went from 16 to 10 allocations, and the removal line from 6 to 0.

## Prevention

- In keeper code on a turn's path, don't use a key path literal over a `State`-dependent type; use a closure or the field directly.
- There, prefer an explicit loop over `removeAll(where:)`, `contains(where:)`, `filter` and `map` on collections of `State`-dependent elements; a closure instead of a key path isn't enough.
- Check with the allocation trace, not by reading: the budget test (`LandKeeperAllocationBudgetTests`) pins the count, and a change that saves fewer allocations than planned shows up there.
- "Allocates nothing" holds only while the array's storage is unique: a kept copy (a test snapshot, a value captured elsewhere) makes the first mutation copy it.
