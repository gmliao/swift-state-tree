---
title: "An erasure audit must count the stored references to generic types, not only the values of the type parameter"
module: SwiftStateTreeTransport
date: 2026-12-10
problem_type: bug_class
component: type-erasure
symptoms:
  - "an erasure plan lists every State value, but the type still needs <State>"
  - "a stored property of a generic type keeps the parameter"
root_cause: audit_searched_values_not_stored_generic_references
resolution_type: design_rule
severity: medium
tags:
  - erasure
  - generics
  - audit
related:
  - "#1097"
  - "#1220"
---

## Problem

The concrete-keeper plan's audit of `TransportAdapter<State>` (`Notes/plans/2026-12-05-concrete-keeper-actor.md` §5) named four places where `State` had a real use: the sync-table classes, the layout tables, two downcasts and the freeze's settled state. It concluded that the adapter could go non-generic on LandOps. It missed the adapter's keeper: `private let keeper: LandKeeper<State>` (TransportAdapter.swift:112 at f8fc9f3a). The adapter calls 25 keeper members through it, at about 48 sites, and runs on the keeper's executor.

## Root cause

The audit looked for values of type `State` and for `State.self`. A stored property whose type is another generic type instantiated on `State` holds no `State` value. It still ties the containing type to the parameter, and so does every call made through it, even when a call returns no `State`. Two of the keeper's members do return `State`-typed results (`currentStateLocated()`, `settleTurn(via:fence:)`).

## Fix

The B2 plan's rev 0.2 (`Notes/plans/2026-12-09-b2-adapter-chains.md` §4.1, §4.2) adds the keeper as a fifth site, and gives it a seam. `LandKeeperProtocol` is reshaped with no associated type and refined by a package `AdapterKeeperPort`; the adapter holds `any AdapterKeeperPort`, and the two State-typed members get erased twins under names of their own. Probes `P-E2-keeper-seam.swift` and `P-E3-split-seam.swift` under `Notes/plans/probes/2026-12-09-b2-adapter-chains/` show that the seam keeps the shared executor and costs no extra hop.

## Prevention

- An erasure audit lists four kinds of use: the parameter's values, its metatype, the generic types instantiated on it that the type stores (`LandKeeper<State>`, `Foo<State>?`, `[Bar<State>]`), and the calls made through those stored references.
- A quick check: remove the parameter in a scratch build, or grep the type's stored properties for `<State>`, before writing the plan's site list.
