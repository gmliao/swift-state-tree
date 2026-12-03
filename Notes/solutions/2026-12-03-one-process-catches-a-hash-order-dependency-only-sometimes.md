---
title: "One process catches a hash-order dependency only sometimes: compare across processes"
module: SwiftStateTreeTesting (DeterminismCheck)
date: 2026-12-03
problem_type: testing_practice
component: determinism-check
symptoms:
  - "Two keepers on the same script agree, yet replay in another process gives another state"
  - "A test meant to catch a dictionary walked in hash order passes on macOS and fails sometimes on Linux"
  - "With SWIFT_DETERMINISTIC_HASHING=1 the divergence never appears"
root_cause: per_instance_seeds_from_addresses_that_repeat_in_one_process
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - determinism
  - hash-order
  - replay
  - cross-platform
related:
  - "#854"
  - "Notes/solutions/2026-11-07-encoded-bytes-vary-with-per-process-hash-order.md"
---

# One process catches a hash-order dependency only sometimes: compare across processes

## Problem

#854 needed a unit test that fails when a land's handler is nondeterministic. Two live keepers ran one script in lockstep and compared state after each tick. A `Date()` write and a counter shared between the keepers failed every time. A dictionary walked in hash order did not: a dictionary built and walked inside one handler call diverged 0 of 20 times on macOS, in lockstep and in run-then-release order; on Linux, 0–1 of 20 in lockstep and 12–14 of 20 run-then-release.

## Root cause

Swift seeds each process's hasher once, and each `Dictionary` instance also mixes in a per-instance value taken from its storage address. Two keepers in one process share the process seed. When A's temporary dictionary is freed at the end of the call and B's is allocated next, B's storage often reuses A's address, so both walk in the same order. The macOS and Linux allocators reuse addresses differently, which is why the rates differ by platform. Across processes the process seed differs: tick-0 hashes differed in 3 of 3 separate `swift test` processes on both platforms, while a deterministic land's hashes were equal across processes and between macOS and Linux.

`SWIFT_DETERMINISTIC_HASHING=1` fixes the seed, and the state-dictionary walk then diverged 0 of 20 in lockstep: the setting hides the class.

## Fix

`DeterminismCheck` (#854) keeps the in-process comparison (A and B in lockstep, then a third keeper C after both are released, so its storage lands elsewhere) and adds a trace file: per-tick state hashes written by one process and compared by a later one. A missing or stale trace fails unless `SST_DETERMINISM_TRACE_UPDATE` is set, so it can't pass without comparing. CI's step "Determinism trace across processes" writes and compares in two `swift test` processes, with a deterministic control land that must still match. The check refuses to run while `SWIFT_DETERMINISTIC_HASHING` is set.

## Prevention

- Don't assert that one process catches a hash-order dependency: such a test is flaky, and on macOS it may never fail. Compare across processes (a committed trace, or two CI steps).
- Give a cross-process comparison a control that must match. Without it, a fingerprint or hash that varies per process looks like a catch.
- Never run a determinism check with `SWIFT_DETERMINISTIC_HASHING` set; refuse it in the tool rather than documenting it.
- Measure catch rates on both macOS and Linux before relying on an in-process arrangement; the allocators differ.
