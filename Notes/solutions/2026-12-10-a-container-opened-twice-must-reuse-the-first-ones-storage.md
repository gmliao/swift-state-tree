---
title: "A container opened twice on one key or encoder must reuse the first one's storage, or the last writer wins silently"
module: SwiftStateTreeMessagePack
date: 2026-12-10
problem_type: bug_class
component: messagepack-value-encoder
symptoms:
  - "A hand-written encode(to:) loses some fields of a sub-object on MessagePack and not on JSON"
  - "A subclass that calls super.encode(to: encoder) loses the superclass's fields on MessagePack"
root_cause: each_container_got_fresh_storage_so_a_second_container_on_the_same_slot_replaced_the_first
resolution_type: code_fix
severity: medium
tags:
  - messagepack
  - codable
  - encoder
  - silent-data-loss
related:
  - "#1046"
  - "#1044"
  - "#1243"
  - "#1252"
---

# A container opened twice on one key or encoder must reuse the first one's storage, or the last writer wins silently

## Problem

`MessagePackValueEncoder` gave every container fresh storage. A container wrote its whole storage into the slot above it on each write. When an `encode(to:)` opened two containers on the same slot, each write replaced the other's map, and the slot kept only the last writer's fields, with no error (#1046). Two containers share a slot in two ways: two `nestedContainer(keyedBy:forKey:)` (or `nestedUnkeyedContainer(forKey:)`) calls on one key, and two `container(keyedBy:)` (or `unkeyedContainer()`) calls on one encoder. The second way is the common one: a subclass's `encode(to:)` that calls `super.encode(to: encoder)` and then opens its own container.

## Fix

The encoder and each keyed container's storage remember the storage they handed out, so a second container on the same slot reuses it, and both containers write into one map or array. A scalar, an encoded value or a `superEncoder` written on the key replaces the slot and drops what was remembered.

## Prevention

- In a hand-written `Encoder`, a container is a view of a slot, not an owner of a value. Opening a second view on a slot must reach the same storage.
- Don't infer Foundation's behavior from its source: probe it in the pinned toolchain, one process per case, because some mismatches trap. On Swift 6.4.3, `JSONEncoder` merges cases 1–3, does not merge case 4, and traps on case 5:
  1. two nested keyed containers on one key;
  2. two nested unkeyed containers on one key;
  3. two containers on one encoder;
  4. two `superEncoder(forKey:)` calls on one key, where the result depends on when the encoders are freed;
  5. a nested container on a key that already holds a scalar.
- Test the repeated-container cases against `JSONEncoder`, as #1044's entry says for the released-parent cases.

## Follow-up: what reuse doesn't cover (#1243)

Reusing the first container's storage left three gaps against `JSONEncoder` (probed on Swift
6.4.3, one process per case):

- **A stale child.** A nested container whose slot was replaced after it opened (by a scalar,
  an encoded value or a `superEncoder`) still wrote through to the parent. `JSONEncoder`'s
  writes go to an object no longer in the tree. The child's write-back now checks that its
  storage is still the key's entry (`===`) and is dropped otherwise.
- **A value already at the key.** A nested container opened on a key that holds an encoded
  map or array of the same shape continues it, as `JSONEncoder` reuses the object there.
- **A single value, then a container.** An encoder whose single-value container wrote a map
  continues it in a keyed container opened afterwards (an array, in an unkeyed one).

Where `JSONEncoder` traps (a container of the other shape on a key, or on an encoder that
wrote a scalar), there is no result to match. The rule is chosen and pinned instead: continue
a value of the container's own shape, and refuse any other.

Refusing replaced an earlier rule of replacing the value (#1252, the maintainer's decision on
2026-12-10). Replacing dropped what user code wrote, silently. A container method can't throw,
so the encoder records the refusal and `encode(_:)` throws it when the encode ends. The error
is an `EncodingError.invalidValue` at the container's coding path; the first refusal recorded
wins, as `CanonicalMessagePack`'s `deferredError` does. On the sync path, a thrown encode
already closes the land and logs. Rule: an encoder that can't refuse at the call refuses at the
end of the encode. It never repairs the caller's mistake by dropping data.
