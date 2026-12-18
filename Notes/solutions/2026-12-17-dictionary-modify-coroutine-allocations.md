---
title: "Mutating a field through a Dictionary subscript can allocate three coroutine frames"
module: SwiftStateTurns
date: 2026-12-17
problem_type: gotcha
component: host-work
symptoms:
  - "Twelve allocations per cycle even with reserved dictionary capacity"
root_cause: dictionary_modify_coroutine_frames
resolution_type: code_fix
severity: medium
tags:
  - swift
  - dictionary
  - allocations
related:
  - "#1665"
---

## Problem

The [host work registry](../../Sources/SwiftStateTurns/HostWork.swift) reserved space for eight records at binding.
The [cut 1 allocation test](../../Tests/SwiftStateTreeAllocationTests/LandKeeperAllocationBudgetTests.swift)
used just two records. On Linux with Swift 6.4.3 in release mode it counted 13 allocations on first use,
12 on every subsequent cycle, and 13 with one intentional allocation.

## Root cause

Four operations changed a field through an optional dictionary subscript. Acceptance and reply changed
the phase. Parking and release changed the parked flag. In optimized IR each update entered three
nested modify accessors, on `Dictionary`, its `_Variant` and `_NativeDictionary`. Each called
`swift_coroFrameAlloc`. Four updates times three frames accounts for the recurring 12.
Reserving more buckets cannot eliminate those frames.

## Fix

Read the value, mutate the local copy and assign the whole value back. Keep all three operations
under the same lock so a concurrent phase change cannot be lost.

```swift
guard var record = state.records[id] else { return }
record.parked = false
state.records[id] = record
```

## Prevention

For a hot loop over value records, check optimized IR for `swift_coroFrameAlloc` as well as
`swift_allocObject`. The optimizer can change which accessors survive. Measure the actual build.
Only the Linux glibc release run of `swift test -c release --filter hostWorkAllocations` enforces
the [storage budget](../plans/2026-12-17-1665-host-work-settle.md). The test skips on macOS.
It counts each operation on first use and reuse and checks a one-allocation control.
Set `ALLOCATION_COUNTER_TRACE=1` to identify the allocating frames on a failure.
