---
title: "A macro check on a type's own fields doesn't cover the types of those fields"
module: SwiftStateTreeMacros (@Payload)
date: 2026-12-03
problem_type: review_finding
component: macros
symptoms:
  - "A doc says a macro refuses something, and a nested type with the same shape still compiles"
  - "A refused field shape reaches the wire or the record one level down"
root_cause: member_macro_sees_only_the_attached_types_declarations
resolution_type: documentation
severity: medium
tags:
  - macros
  - payload
  - plaindata
  - docs
related:
  - "#611"
  - "#1020"
  - "#1022"
---

# A macro check on a type's own fields doesn't cover the types of those fields

## Problem

#1020 made `@Payload` refuse a `let` with an initial value, which Swift's synthesized `Decodable` never sets. Its docs then said such a `let` "can't be in a payload". Review found that a `@PlainData` struct with `let fixed: Int = 3`, used as a payload's field type, still compiles: the payload's encode writes the field, and the decode skips it, the same trap one level down.

## Root cause

A member or extension macro reads the syntax of the declaration it is attached to. It sees the payload's own stored properties, and for a field it sees only the spelled type name, not that type's declaration. A field type's shape is checked only by that type's own macro, or by a runtime walk, which sees no syntax.

## Fix

The docs were scoped to "among the payload's own fields", and the field-type case went back into the reevaluation page's list of what the fingerprint doesn't see. #1022 tracks refusing it in `@PlainData` or at registration.

## Prevention

- When a macro refuses a field shape, ask where else that shape can sit: in a field's type, in a collection element, behind a typealias. Say in the docs which level the macro checks.
- A refusal that must hold at every depth belongs in the macro every reachable type carries (`@PlainData` here), or in a registration walk with metadata the macros emit.
- Probe the nested case before writing "can't" in a doc.
