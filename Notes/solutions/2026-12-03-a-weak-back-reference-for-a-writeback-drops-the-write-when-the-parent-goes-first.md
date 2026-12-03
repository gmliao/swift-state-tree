---
title: "A weak back-reference for a write-back drops the write silently when the parent goes first"
module: SwiftStateTreeMessagePack
date: 2026-12-03
problem_type: bug_class
component: messagepack-value-encoder
symptoms:
  - "A hand-written encode(to:) loses fields on MessagePack and not on JSON"
  - "A nested container's or superEncoder's values are missing from the encoded value, with no error"
  - "A loop-built nested value encodes to the same few bytes at every depth"
root_cause: child_writes_back_through_a_weak_reference_to_a_parent_that_may_be_released_first
resolution_type: code_fix
severity: high
tags:
  - messagepack
  - codable
  - encoder
  - weak
  - silent-data-loss
related:
  - "#1044"
  - "#715"
---

# A weak back-reference for a write-back drops the write silently when the parent goes first

## Problem

`MessagePackValueEncoder` builds a value bottom-up. Each nested container, unkeyed element and `superEncoder` gets a closure that writes its value into the parent container's storage and passes the parent's new value up. The closure captured the parent's storage `weak` (six sites in `Sources/SwiftStateTreeMessagePack/MessagePackValueEncoder.swift`). When the parent container value was released before the child wrote, the closure found `nil` and did nothing, and the encode returned a value without the child's data (#1044).

A seventh site had the same effect by design: a keyed container's `superEncoder()` returned an encoder that discarded every write when `Key` had no "super" case, which is every `CodingKeys` enum without one.

## Symptoms

| `encode(to:)` pattern | `JSONEncoder` | MessagePack, before |
|---|---|---|
| `container = container.nestedContainer(keyedBy:forKey:)` in a loop, 3 levels | `{"n":{"n":{"v":1}}}` | `{"n":{}}` |
| a helper returns `root.nestedUnkeyedContainer(forKey:)`; the caller appends 1, 2 | `{"xs":[1,2]}` | `{"xs":[]}` |
| a helper returns `root.superEncoder(forKey:)`; the caller encodes 7 | `{"base":7}` | `{}` |

Found through #715's depth probe: a loop-built value encoded to 18 bytes on MessagePack at every depth.

## Root cause

A container's lifetime isn't tied to its parent's in `Codable`: a container is a view into the encoder's storage, and a caller may drop the parent first. The weak capture was presumably there to avoid a cycle, but no cycle exists. Children hold parents, and a parent never holds its children, because it receives their values by copy.

## Fix

Hold the parent's storage strongly in every write-back closure, which is the shape Foundation's `JSONEncoder` uses. Its nested containers wrap reference boxes (`JSONFuture.RefObject` and `RefArray`) that the parent's box holds, and `__JSONReferencingEncoder` (its `superEncoder`) holds the parent's box strongly and writes into it in `deinit` (swift-foundation, `Sources/FoundationEssentials/JSON/JSONEncoder.swift`). A keyed `superEncoder()` writes under "super" whatever `Key` is, as Foundation does.

## Prevention

- A child that writes back into its parent holds the parent strongly. A weak reference turns "the parent went first" into a silent loss, never an error. Use `weak` only to break a real cycle, and name the cycle where you write it.
- A fallback that discards (`setValue: { _ in }`) is a silent loss too. Write somewhere defined, or throw.
- Test a hand-written encoder against `JSONEncoder` on the patterns that release a parent early: a reassigned container variable, and a helper that returns a nested container or a `superEncoder`. Test each container kind (keyed, unkeyed, `superEncoder()`, `superEncoder(forKey:)`).
