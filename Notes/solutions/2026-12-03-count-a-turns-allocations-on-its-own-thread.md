---
title: "A fraction of an allocation per iteration is noise: count one turn's allocations on its own thread"
module: SwiftStateTree
date: 2026-12-03
problem_type: measurement_pitfall
component: keeper
symptoms:
  - "A whole-scenario A/B shows malloc per iteration off its expected integer by a fraction (+2.117 where +2.000 was expected) that reproduces across days"
  - "A heap profiler finds no call site behind the fraction; the per-arm spread is as large as the gap"
root_cause: whole_process_allocation_means_include_scheduling_dependent_allocations
resolution_type: test_added
severity: medium
tags:
  - allocation
  - malloc
  - measurement
  - keeper
  - release-only
  - linux
related:
  - "#887"
  - "#1007"
---

# A fraction of an allocation per iteration is noise: count one turn's allocations on its own thread

## Problem

#887: the host A/B of #853 measured rows-mp at +2.117 malloc per iteration where the change
explained +2.000. A heaptrack attribution (47200 minus 4000 iterations, three reps per arm) found
the +2.000 (one `DeterministicRngService` per tick handler call) and nothing else. The remainder
sat in allocations whose rate depends on scheduling: dispatch timers and continuations, actor
enqueue and unlock, sleep timers, sort buffers. One binary's own runs varied by 0.1 to 0.25 per
iteration.

## Symptoms

- A fractional per-iteration delta that reproduces, but with a per-arm range as large as the delta.
- No single call site differs between the arms.

## Root cause

A whole-process count divided by iterations mixes the code under test with every other thread's
allocations and with amortized growth (a timer heap, a sort buffer) that lands on some iterations
and not others. Its mean can't separate a real fraction from scheduling.

## Fix

Count the turn itself. `Tests/CAllocationCounter` replaces glibc's allocation functions in one test
runner (forwarding to `__libc_malloc` and the rest, so no `dlsym` bootstrap) and counts per thread,
only while armed. `LandKeeperAllocationBudgetTests` arms at the keeper's `turn-begin` probe and reads
at `turn-end`: the probes bracket one synchronous segment on the keeper's executor thread, so every
counted allocation is the turn's. After warm-up turns, each counted turn must equal an integer
budget (7 for an empty tick turn, 16 for a tickless action turn on Swift 6.4.3). The counts had no
spread across 32 turns and three builds; a planted allocation moved both by exactly one.
`ALLOCATION_COUNTER_TRACE=1` prints each counted allocation's backtrace;
`llvm-symbolizer --inlining` names the inlined frames (`backtrace_symbols_fd` sees only dynamic
symbols).

## Prevention

- To check a per-call allocation claim, assert the call's count on its own thread as an integer
  (the budget tests), not a whole-scenario mean. Keep the mean for regressions that are whole
  allocations per iteration.
- A budget that changes names its allocations in the change (trace mode), and a lower count lowers
  the budget in the same change.
- Pitfalls met on the way:
  - `swift build -c release --build-tests` doesn't build modules for `@testable import`; use
    `swift test -c release`, as CI does.
  - The counts are release-only: debug builds allocate differently.
  - A `while pgrep -f "<cmd>"` wait loop matches its own `bash -c` command line and never ends;
    wait on a marker the command writes instead.
