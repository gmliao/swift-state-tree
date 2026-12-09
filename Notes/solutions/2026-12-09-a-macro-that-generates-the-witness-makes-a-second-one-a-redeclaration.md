---
title: "A macro that generates the witness makes a second one a redeclaration: generate == and hash instead of policing every place a witness can come from"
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

# A macro that generates the witness makes a second one a redeclaration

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
mirrored). Once the type declares them, the language does the policing. The probe (Swift 6.4.3,
release, a struct of two fields and an enum with payloads, a generic `T: Hashable` helper):

| Bypass | Result |
|---|---|
| a second `==` / `hash(into:)` in the body | refused: invalid redeclaration |
| `==` or `hash(into:)` in an extension | refused: invalid redeclaration |
| an extension through a typealias | refused: invalid redeclaration |
| a file-scope `==` | generic code, `Set`, `Dictionary` use ours; a concrete `k1 == k2` is "ambiguous use of operator '=='" |
| a protocol extension's default `==` | compiles, ours wins |
| a hand-written `rawValue` (body or extension), a raw-value enum | compiles, ours wins |
| `var hashValue` in an extension | compiles; `Set`/`Dictionary` use our `hash(into:)`, only `.hashValue` readers see it (the one documented limit) |

At `-O` the generated members compile to the same instruction counts as synthesis (`==` 16/16
and 34/34, `hash(into:)` 16/16 and 27/27, the hash bodies identical). The macro still refuses
a hand-written member in the declaration first, and then writes none, because its message is
clearer than the redeclaration error inside the expansion. The lint shrinks to conformances
that skip the macro.

## Lesson

When a rule needs "this type's witness is the structural one", don't enumerate the places a
witness can come from: declare the witness. A member the macro generates turns each other
candidate into a redeclaration or a loser in overload resolution, which the compiler enforces.
Probe each candidate with a one-file program (`a == b`, `hashValue`, `Set` count over
`T: Hashable`) before claiming which one wins.
