---
title: "A macro tested alone misses another macro's attribute allow-list; test the pair, and compile a control"
module: SwiftStateTurnsMacros
date: 2026-12-08
problem_type: testing_practice
component: turn-machine-macro
symptoms:
  - "every expansion test of a new macro passes, and a real compile of a type that carries it fails"
  - "the error comes from another macro on the same type (`from macro 'PlainData'`): \"@TurnMachine can't be on a PlainData type\""
  - "only the must-not-compile control snippet (`// expect: compiles`) shows it"
root_cause: a_macro_unit_test_expands_one_macro_while_a_neighbour_checks_the_attribute_list
resolution_type: code_fix
severity: medium
tags:
  - macros
  - swift-syntax
  - plaindata
  - must-not-compile
  - testing
related:
  - "#954"
  - "#1125"
  - "#837"
---

# A macro tested alone misses another macro's attribute allow-list

## Problem

`@TurnMachine` (#954 step 2a) writes a machine's conformance. Its expansion tests passed: each
refusal, the opt-out, the witness's access. The cloud's must-not-compile run then failed the one
control snippet, `turns/turnmachine-compiles.swift`, a machine that carries `@PlainData` and
`@TurnMachine`, as almost every machine does:

```
error: @TurnMachine can't be on a PlainData type: a macro there can add members the PlainData
check doesn't see; this type takes only @PlainData, @SnapshotConvertible and attributes that add
no members (from macro 'PlainData')
```

## Root cause

`@PlainData` refuses any attached macro it doesn't know on its type (`PlainDataAttributes`, #837),
because another macro could add a stored member that its check never sees. A new macro is unknown
to it until it is listed. The new macro's unit tests expanded `@TurnMachine` alone, with one
`MacroSpec`, so `@PlainData`'s attribute check never ran beside it. Only a real compile expands
both.

## Fix

- `PlainDataAttributes.plainData.allowed` lists `TurnMachine`, with the reason at the entry: an
  extension macro that adds a conformance and one static method, never a stored member. It is
  allowed, not advertised, because a refusal lists what a PlainData type is.
- `PlainDataWalk.modules(declaring:)` maps `TurnMachine` to its declaring module, so the qualified
  spelling `@SwiftStateTurns::TurnMachine` passes and a foreign one doesn't.
- A pair-expansion test expands both macros on one type, in either order, qualified and with the
  opt-out.

## Prevention

- When a new attached macro will sit on types that another macro of this project checks
  (`@PlainData`, `@SnapshotConvertible`, `@StateNodeBuilder`, `@Payload` all check attribute lists),
  add it to that macro's rule in the same change, with the reason it adds no stored member.
- Test the pair: an expansion test with both macros' specs on one type, in both attribute orders.
  A single-macro expansion test can't see a neighbour's attribute check.
- Give every new macro a `// expect: compiles` must-not-compile snippet that uses it the way real
  code will, with its usual companions. That control is the only check here that runs every macro
  on the type together.
