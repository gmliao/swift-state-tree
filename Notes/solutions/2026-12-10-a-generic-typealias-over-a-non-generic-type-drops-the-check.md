---
title: "A generic typealias over a non-generic type keeps the spelling and drops the type check"
module: SwiftStateTreeTransport
date: 2026-12-10
problem_type: gotcha
component: type-erasure
symptoms:
  - "TransportAdapter<S1> accepts a LandKeeper<S2>"
  - "two generic instantiations of an alias are the same type"
  - "a type parameter that the compiler never checks"
root_cause: unused_generic_parameter_in_typealias
resolution_type: design_rule
severity: medium
tags:
  - erasure
  - generics
  - typealias
related:
  - "#1097"
  - "#1220"
---

## Problem

The adapter actor's erasure (#1097 step 8) drops `<State>` from `TransportAdapter`. About 120 call sites spell `TransportAdapter<S>(keeper: …)`. A generic typealias over the new non-generic actor would have kept every one of them compiling with no edit:

```swift
typealias TransportAdapter<State: StateNodeProtocol> = AdapterCore
```

## Root cause

Swift accepts a generic typealias whose parameter the aliased type doesn't use. Every instantiation names the same type: `TransportAdapter<S1>` and `TransportAdapter<S2>` are both `AdapterCore`. Nothing relates the parameter to anything, so a `TransportAdapter<S1>` built from a `LandKeeper<S2>` compiles and runs. The annotation reads as a constraint, but it constrains nothing.

Probes (swiftc, Swift 6.4.2): `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-E1-generic-alias-facade.swift` (every spelling compiles: construction, `.init`, `.self`, `extension`, a conformance) and `P-E1b-alias-state-unchecked.swift` (the mismatched keeper compiles; its `.out` shows `dotInit: S2`).

## Fix

No alias. The parameter is dropped and the call sites are renamed, with the type inferred from the keeper (B2 plan rev 0.2, `Notes/plans/2026-12-09-b2-adapter-chains.md` §4; the maintainer's decision).

## Prevention

- When a type loses a generic parameter, rename its uses. Don't keep the old spelling through a generic alias: a type parameter the compiler doesn't check misleads the reader.
- If a spelling must stay for a deprecation period, keep a real generic wrapper whose parameter is used, or a non-generic alias with no parameter.
