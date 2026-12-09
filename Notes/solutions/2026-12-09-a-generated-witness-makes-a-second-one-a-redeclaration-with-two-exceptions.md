---
title: "A generated witness makes a second one a redeclaration, with two exceptions: a constrained extension, on a generic key or one nested in a generic type (state the conformance on every declaration), and a parent's use of the field (call fields through generic helpers)"
module: SwiftStateTurns, SwiftStateTurnsMacros (turn keys)
date: 2026-12-09
problem_type: logic_error
component: turn-keys
symptoms:
  - "a @TurnKey type passes the macro and the lint, yet two equal keys hash differently"
  - "a Set of keys holds two values that compare equal"
  - "each review round finds one more place a hand-written == can hide (file scope, alias, protocol default, raw value)"
root_cause: equatable_witness_from_outside_the_declaration
resolution_type: code_fix
severity: high
tags:
  - macro
  - lint
  - hashable
  - turn-core
related:
  - "#1169"
  - "#1180"
  - "#1157"
---

# A generated witness makes a second one a redeclaration, with two exceptions

## Problem

#1169 made a turn machine's keys `TurnKey`s, whose `==` and `hash` must be structural so the
core's tables can't hold two equal keys with different hashes. The first design relied on the
compiler's synthesis and refused hand-written operations: the macro read the declaration, and
a lint read extensions. Review then found one more place per round where Swift takes the
`Equatable` or `Hashable` witness from: a file-scope `==`, an extension through a typealias, a
protocol extension's default `==`, a `RawRepresentable` key's raw value (a hand-written
`rawValue` made `room(1) == room(2)`), a member `==` of another type. A syntactic lint can't
close that list.

## Cause

With synthesis, the type declares no `==` of its own until the compiler derives one, and that
derivation is the fallback: any other candidate the lookup finds wins first.

## Fix

`@TurnKey` is also a member macro, `names: named(==), named(hash(into:))`, that generates both
members field by field (an enum by case, the case index hashed first as a `UInt`, `#if`
mirrored). Once the type declares them, the language does most of the policing. The probe of a
hand-written expansion (Swift 6.4.3, release, a struct of two fields and an enum with payloads, a generic
`T: Hashable` helper):

| Bypass | Result |
|---|---|
| a second `==` / `hash(into:)` in the body | refused: invalid redeclaration |
| `==` or `hash(into:)` in an unconstrained extension, or through a typealias | refused: invalid redeclaration |
| a file-scope `==` | the key's own witness is ours; a concrete `k1 == k2` calls the file-scope one (with the macro's members; beside hand-written members it is ambiguous), which is why a parent compares through the helpers |
| a protocol extension's default `==` | compiles, ours wins |
| a hand-written `rawValue` (body or extension), a raw-value enum | compiles, ours wins |
| `var hashValue` in an extension | compiles; only a direct `.hashValue` reader sees it |

Review's round 1 found the two exceptions, each with a probe:

1. **A constrained extension on a generic key, or on a key nested in a generic type.** With
   `Hashable` stated only in a constrained extension, that extension's `==` and `hash(into:)`
   are the witnesses. Round 1's fix keyed the rule on the key's own generic clause; round 2
   found a key with no clause of its own, nested in a generic type, conditional through its
   parent. Fix: every key states `Hashable` on its declaration (a macro diagnostic); then an
   extension's members compile but are never the witness.
2. **A parent's use of a field.** The generated parent wrote `lhs.x == rhs.x` and
   `hasher.combine(self.x)`, and overload resolution picks a more specific hand-written
   overload in scope: a constrained extension's `==` on `Box<Int>`, a file-scope `==` on
   `Key?` or `[Key]`, an `extension Hasher { func combine(_: Key) }`. `==` and `hash` then
   disagree. Fix: every field goes through `TurnKeyCheck.equal<T: Equatable>` and
   `.hash<T: Hashable>`, generic functions inside which the only `==` for `T` is the witness.
   This is Rust's derive, which calls `::core::cmp::PartialEq::eq(&self.x, &other.x)` by its
   full path. `TurnKeyGeneratedTests.parentReachesOnlyWitnesses` counts the overloads' calls.

At `-O` the generated members compile to the same instruction counts as synthesis, the enum's guard-per-payload `==` included (P16 in `Notes/plans/probes/2026-12-05-chain-api/`: `==` 16/16 and 34/34, `hash(into:)` 16/16 and 27/27). The macro
still refuses a hand-written member in the declaration first, and then writes none. The lint
shrinks to conformances that skip the macro. What is left takes a member written on purpose
and is documented: `hashValue`, and the underscored `_rawHashValue(seed:)` and `@_implements`,
which `Set` and `Dictionary` do call.

## Lesson

When a rule needs "this type's witness is the structural one", don't enumerate the places a
witness can come from: declare the witness, on the declaration, so a conditional conformance
can't supply another. And when generated code uses another type's witness, call it through a
generic function: a concrete `a == b` is overload resolution, not the witness. A rule keyed on a
type's own generic clause misses a type that is generic through its parent: key it on what makes
the conformance conditional, or require the conformance on every declaration. Probe with the
real macro, not a hand-written expansion: they resolved a file-scope `==` differently.
Probe each candidate with a one-file program (`a == b`, `hashValue`, `Set` count over
`T: Hashable`) before claiming which one wins.
