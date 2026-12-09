---
title: "Host code after a final check hides in a key's `==` and `hash`"
module: SwiftStateTurns
date: 2026-12-09
problem_type: bug_class
component: flow-engine
symptoms:
  - "a step's commit is documented as framework code only, and a counting key type shows comparisons after the final check"
  - "after a recorded land failure a later step still calls the host's key equality"
  - "a debug check costs the product of two populations (4,000,000 key comparisons for 2,000 steps against 2,000 parked waits)"
root_cause: selection_by_host_values_inside_the_commit
resolution_type: design_rule
severity: medium
tags:
  - flow-engine
  - barrier
  - fail-stop
  - two-phase
related:
  - "#1157"
  - "#954"
  - "#1152"
---

# Host code after a final check hides in a key's `==` and `hash`

## Problem

The flow engine's step has three parts: user code, a final fail-stop check, then a commit that runs "framework code only" (#954's D27). The commit ran no closure of the host's, and still ran the host's code, in three shapes nobody had counted as code:

- **A predicate applied at the removal.** `flowRelease` ran the host's `matches` after its own final check, inside the release.
- **Value operations of a host type.** The takes compared the record's key with the entry's (`==`), a wake asked `keys.contains`, and every removal and every filing updated a count dictionary keyed by the host's key (`hash`, then `==`). A `Hashable` conformance is the host's code.
- **A lookup made before the guard that should skip it.** After a failure was recorded, entries still read the host's definitions, the drain predicate and the caller's flag, because the lookup sat above the `halted` branch, or inside a shared `exit` that every branch called.

Codex's probes on #1152 made it visible with a key type whose `==` and `hash` report to a meter: 3 comparisons and 2 hashes after the end walk's check, 8 and 5 after a wake's.

The debug lost-wait check added a cost problem of the same origin: it walked every parked record in every step and compared keys, so 2,000 unrelated begins against 2,000 parked waits made 4,000,000 comparisons.

## Root cause

The commit both chose and removed. Choosing needs the host's values (which key, which predicate); removing doesn't. With the two in one call (`release(matching:)`), the choice ran wherever the removal had to run, which was after the check.

## Fix (#1157)

- **A handle per registration.** Every successful barrier registration gets a serial; the caller and the serial are a `BarrierRegistrationID`, the framework's own numbers. The engine keeps the serial in the instance's record when it files the wait.
- **Select, then apply.** Part 1 picks registrations (`Turn.registrations(matching:)`, or the records' own serials) where the host's code may run, and stages the IDs. Part 3 takes by ID (`Turn.take(_:)`): a registration that left, or whose caller waits again, is skipped. This is the prepare-then-commit shape of two-phase commit.
- **Ownership is the handle.** "Is this wait the instance's own" used to be a comparison of instance, caller and key at every site that received a payload. It is now "is this the registration the record names", so no site compares a key.
- **Bookkeeping that needs the host's hash is left for a place where it may run.** The per-key counts are updated from a short list at their next read.
- **The guard comes first.** A recorded failure is read before any lookup, and the shared exit reads the definitions only in the arms that call them.
- **The debug check reads what changed.** The engine watches the registrations it files; the core journals a watched registration's removal; the check reads each by ID, and not again while it is held for a pending hook.

What #1157 leaves, measured by Review on #1162: the host's `Key` (the instance's queue key) is still hashed in part 3, where the commit queues a resume, starts a key, arms a timer or files a request; and the core's own removals between steps (a reply's claim, a timeout, a withdrawal, the waits ended after `endAll`) still hash the barrier key. The rule as implemented is about the barrier seam of an engine step.

## Prevention

- **`==`, `hash`, `<` and `description` of a type the host supplies are host code.** A rule that says "no user code here" covers them. So does a dictionary or a set keyed by such a type, and `contains` on an array of them.
- **Pin the rule with a counting type, not a review.** A key whose `==` and `hash` count their calls, and a predicate that counts, with a marker set when the final check runs: "late" calls must be zero (`FlowPartThreeTests`). The meter is a task local set around one call, so parallel tests and later steps don't add to it. (Since #1180 the key's calls are no longer pinned: D47 lets a key's `==` and `hash` run in part 3, because `@TurnKey` generates them, structural; see `2026-12-09-a-generated-witness-makes-a-second-one-a-redeclaration-with-two-exceptions.md`. The meter still counts the host's predicates and definitions.)
- **When a commit must not run someone's code, split choose from apply and give the applied thing a framework identity.** If the apply step takes a predicate or a value of theirs, the split isn't done.
- **Put the fail-stop guard above every lookup, and keep lookups out of the shared tail.** A helper that every branch calls (`exit`) and that begins with a lookup undoes each branch's care.
- **A per-step check over a whole table is a product.** If it runs every step, it must cost what changed, not what exists; keep a journal keyed by identity.
- **A list that a later reader drains keeps what its reader would filter out.** The first journal here took every removal and let the reader drop the host's own: it grew while no engine step ran and kept the host's payloads alive past their release, in a debug-only check. Register the interest at the producer (a watch on what the reader filed), so what the reader doesn't want never enters.
- **A deferred list stays bounded only if every producer's step has a drain.** The per-key count changes were applied at a park and at a release and not at a wake, which also produces them: a run of wakes left about 2N changes each. For each list, name every step that appends and check that each one drains first.
