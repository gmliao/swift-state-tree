---
title: "A macro expansion names the module behind its checks with a selector (`M::T`): `M.T` breaks on any client declaration named `M`"
module: SwiftStateTurnsMacros
date: 2026-12-03
problem_type: gotcha
component: macros
symptoms:
  - "A client declaration named like the core's module (a type, a generic parameter, a static member) makes the expansion fail with \"'PlainData' is not a member type of enum 'main.SwiftStateTurns'\" or \"value of type 'Int' has no member 'PlainDataCheck'\""
  - "A must-not-compile snippet fails, but for the shadowing, not for the check it means to pin"
  - "A lint keeps a list of reserved names only to stop the expansion's qualifier from being rebound"
root_cause: dot_qualified_module_name_resolves_through_client_scope
resolution_type: design_rule
severity: medium
tags:
  - swift
  - macros
  - name-shadowing
  - module-selector
  - swift-syntax
related:
  - "#772"
  - "#774"
  - "#776"
---

# A macro expansion names the module behind its checks with a selector (`M::T`): `M.T` breaks on any client declaration named `M`

## Problem

An attached macro's expansion is compiled in the client's scope, so each name in it resolves the way the client's module says. `@PlainData` wrote `SwiftStateTurns.PlainData` and `SwiftStateTurns.PlainDataCheck.field(…)`. With dot qualification, `SwiftStateTurns` is an ordinary name lookup: a module-level `enum SwiftStateTurns`, a generic parameter `<SwiftStateTurns>` or a `static let SwiftStateTurns` in scope wins over the module. A lint refused those names to protect the expansion.

## Symptoms

Probed with `swiftc -typecheck` on Swift 6.4.2 against a stub `SwiftStateTurns` module:

| Client declares | `SwiftStateTurns.PlainDataCheck` | `SwiftStateTurns::PlainDataCheck` |
|---|---|---|
| `enum SwiftStateTurns {}` | 'PlainData' is not a member type of enum 'main.SwiftStateTurns' | the core's check runs |
| `struct Wrap<SwiftStateTurns>` | 'PlainData' is not a member type of type 'SwiftStateTurns' | the core's check runs |
| `static let SwiftStateTurns = 0` | value of type 'Int' has no member 'PlainDataCheck' | the core's check runs |
| `enum PlainDataCheck` (namesake) | the core's check runs | the core's check runs |
| `extension SwiftStateTurns::PlainDataCheck { static func field(_: Ref) }` | compiles: the overload wins | compiles: the overload wins |

## Root cause

`M.T` looks `M` up as an unqualified name first, so any declaration named `M` in scope hides the module. A module selector (`M::T`, SE-0491) names the module itself and skips declarations of that name.

A selector doesn't stop overload resolution: an extension of the selected type adds members that compete as usual. Only the lint keeps those out.

## Fix

The expansion writes `SwiftStateTurns::PlainData` and `SwiftStateTurns::PlainDataCheck` (#776). The lint dropped `SwiftStateTurns` and `Swift` from its reserved names and still refuses `PlainDataCheck` as any token. The helpers that pin the standard library's wrappers (`PlainDataCheck.array(_: Swift.Array<E>, …)`) stay in the core. An identity coercion at the client (`(value as Swift::Array<_>).forEach { … }`) can be hijacked by a client extension `extension Swift::Array where Element == any P { func forEach(_: (Int) -> Void) }`, which compiles and which the lint doesn't see.

swift-syntax parses `::` from 603.0.0 (`ModuleSelectorSyntax`; 602.0.0 has no `colonColon` token). A macro plugin built on 602 gets a parse error from its own string-interpolated syntax, so the package's swift-syntax range starts at 603.0.0.

## Prevention

- When a client namesake could make a macro's check or conformance pass for the wrong reason (here `PlainData` and `PlainDataCheck`), the expansion names the declaration with a module selector (`Module::Name`), not `Module.Name`, as long as the package's floor compiler and swift-syntax parse it. A name whose namesake only makes the expansion fail to compile (`SnapshotValue.make(…)` in `@SnapshotConvertible`) can stay bare.
- A selector doesn't replace a guard against extensions of the selected type: an added overload still competes.
- A check that matches attributes by name reads the module selector as well as a member type's base: `@M::X` parses as an `IdentifierTypeSyntax` with a `moduleSelector`, not as a `MemberTypeSyntax`. `PlainDataWalk.isProjectAttribute` first took `@Other::SnapshotConvertible` for the project's macro (#1000 review); a built-in's shortcut accepts only the bare spelling, since `@Other::TaskLocal` can name a macro of `Other`.
- Pin it with a must-not-compile snippet that declares the module's name in the client and expects the check's own error (`scripts/must-not-compile/turns/plaindata-module-enum.swift`), plus a `compiles` snippet with the same names (`plaindata-module-enum-compiles.swift`). Before selectors, the first snippet failed for the shadowing, so it couldn't pin the check.
