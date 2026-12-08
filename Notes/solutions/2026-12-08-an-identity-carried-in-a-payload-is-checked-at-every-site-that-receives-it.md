---
title: "An identity carried in a payload is checked at every site that receives it, or better, only its owner can build it"
module: SwiftStateTurns
date: 2026-12-08
problem_type: bug_class
component: flow-engine
symptoms:
  - "a parked flow instance ends with a deadline or a cancel that wasn't its own"
  - "the caller whose wait timed out is never answered"
  - "an instance's own waiter comes back `.answered` and is counted as a stray"
root_cause: a_payload_identity_matched_on_one_field_at_one_of_its_receiving_sites
resolution_type: design_rule
severity: high
tags:
  - barrier
  - flow-engine
  - identity
related:
  - "#954"
  - "#1152"
---

# An identity carried in a payload is checked at every site that receives it, or better, only its owner can build it

## Problem

A flow's barrier wait holds `.flow(instance)`. Three places in the engine receive such a payload back: the releases, the debug check for a lost wait, and the hook for a wait that ended (`flowWaitEnded`). The releases matched the instance and the key it is parked on; the lost-wait check matched the caller, the key and the payload. The hook matched the instance alone: "is `i` on record?".

So a second wait that carried `.flow(i)`, from another caller on another key, was taken for `i`'s own when it timed out or its caller cancelled. The engine ended `i` (a live, parked instance), answered `i`'s caller with the deadline, never answered the caller whose wait had ended, and later counted `i`'s real waiter as a stray.

The round before had added the branch for "no instance on record", and its test ended the flow first, so the instance was never on record when the stray's hook stepped.

## Root cause

A payload is a claim, not a proof. "This wait names instance `i`" is true of any wait that was filed with that payload; "this is `i`'s wait" also needs the caller and the key the record holds. The check existed, but only where the payload was released, and each receiving site had been written with its own idea of what makes a match.

## Fix

`flowWaitEnded` treats a `.flow(i)` wait as the instance's own only when the record agrees on all of it: `i` is on record, `record.caller == ended.caller` and `record.waitKey == ended.key`. Anything else is a stray: counted, its caller answered where the hook owes the answer, and the instance left alone.

Two cases keep the instance parked while the stray ends (by its budget, by its caller's cancel) and then release the flow normally.

That closed one site and left another: a review run with probes then found a second caller holding `.flow(i)` on `i`'s own key, which the end walks took as `i`'s wait, because the releases matched the key and not the caller. A third matching check would have closed it, and left the next site to be found the same way. The fix that ended the series makes the claim unforgeable: `FlowWait` is a struct whose flow side only the engine's module can build. A host builds its own side and reads either back. Every wait that holds an instance is then the engine's by construction, and the per-site checks shrink to one guard the engine keeps as its own tripwire.

## Prevention

- **List every site that receives the identity, and give them one test.** When a value carries "whose this is" (an instance in a payload, a ticket in a result, a generation in a callback), find each place it comes back and check the same fields there. A site that checks fewer fields than another is the bug.
- **Test the stranger while the owner is alive.** A foreign value is usually tested after its owner is gone, where "not found" already rejects it. The case that fails is the one where the owner is still on record and the stranger merely names it.
- **Prefer an identity nobody else can mint.** Matching checks have to be kept in step at every site, and the missing one is found late. If the owner alone can build the value (an internal initializer, a private-constructor newtype, a capability), the receiving sites have nothing to tell apart. Ask first whether the other party needs to build the value at all, or only to read it.
- **Prior art.** A wake matched by owner as well as by address (`FUTEX_WAKE_BITSET`); a condition variable's waiter identified by its own node, not by what it sleeps on; an unforgeable token (capabilities, Dennis and Van Horn 1966).
