---
title: "A filter by a value's dynamic type misses what its registered key promises"
module: SwiftStateTree (LandServices)
date: 2026-12-03
problem_type: bug_class
component: replay
symptoms:
  - "A replaying keeper calls a sink that #855 should have dropped"
  - "The sink is a class registered under its own type, and the instance is a subclass that is also a `PureLandService`"
root_cause: a_filter_reads_the_stored_values_dynamic_type_while_callers_fetch_by_the_registered_type
resolution_type: code_fix
severity: medium
tags:
  - replay
  - services
  - class-hierarchy
  - registration
related:
  - "#855"
  - "#1016"
  - "#1018"
---

# A filter by a value's dynamic type misses what its registered key promises

## Problem

`LandServices` stores each service under the type it was registered as, and a handler fetches it by that type. #855's `removingSinks()` dropped a service when the stored value was a `LandSinkService` and not a `PureLandService`. A sink class `Stats` with a pure subclass `PureStats`, registered as `register(PureStats(), as: Stats.self)`, passed that check: the value is pure. A handler fetches `Stats.self`, which is a sink to the compiler, and calls it; on replay the call ran again.

## Root cause

Two places describe one entry: the key (the registered type, which callers see) and the value (whose dynamic type can be any subtype). A subclass can add a conformance the key's type lacks, so a check on the value answers a different question from the one callers ask. The reverse also happens: a value registered under `any LandSinkService` has a key type that isn't itself a `LandSinkService` metatype, so a check on the key alone misses it.

## Fix

#1018: `register` records, per key, whether the registered type is sink-only (`type is any LandSinkService.Type && !(type is any PureLandService.Type)`), and `removingSinks()` drops an entry when that flag or the value check says sink-only. The flag lives in the same entry as the value, so `merge` carries it with the value that wins.

## Prevention

- In a registry keyed by type, decide a property of an entry by the key's type when callers fetch by that key. Check the value too when a key can be an existential.
- Test a subclass that adds a conformance, registered under its base class, and a value registered under an existential.
- Keep per-key facts in the same entry as the value, so a merge or a removal can't separate them.
