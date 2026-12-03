---
title: "A type's reflecting name isn't stable across processes for a private or local type: never persist it"
module: SwiftStateTreeTesting (DeterminismCheck)
date: 2026-12-03
problem_type: gotcha
component: persistence
symptoms:
  - "A committed file keyed by a type name reads as stale, or as diverged, in every new process"
  - "The type name holds `(unknown context at $…)` with an address"
root_cause: reflecting_name_embeds_a_per_launch_address
resolution_type: design_rule
severity: medium
tags:
  - swift
  - reflection
  - persistence
  - determinism
  - trace
related:
  - "#854"
  - "#1006"
---

# A type's reflecting name isn't stable across processes for a private or local type: never persist it

## Problem

#854's determinism trace is a committed file that a later process compares with. Its fingerprint, its error outcomes and its fallback for the state type held `String(reflecting: T.self)`. For a `private` or function-local type, that prints the module, then `(unknown context at $<address>)`, then the name. The address changes per launch, so a test with a private payload type read its committed trace as `traceStale` in every new process, and an error outcome of a private error type read as "diverged from the trace". One process never shows it: the address is the same for the whole run.

## Root cause

`String(reflecting:)` gives a fully qualified name. A `private` or local declaration has no stable qualified path, so the runtime prints its context descriptor's address instead. `String(describing:)` prints the bare name, which is stable.

## Fix

Every name that reaches the trace uses `String(describing:)`. A test (`privateTypeNameIsStable`) checks that a private payload's fingerprint form has no `unknown context`. That check works in one process.

## Prevention

- Never write `String(reflecting:)` of a type into anything a later process reads: a file, a record, a cache key, a hash. Use `String(describing:)`, or a name the type states itself (a `static let typeIdentifier`).
- `String(describing:)` can give the same name to two types in different modules. Where that matters, add a name the code controls; don't fall back to the reflecting name.
- A test of "stable across processes" that runs in one process can still check the text for what varies (`unknown context`, `0x`), instead of comparing two runs.
