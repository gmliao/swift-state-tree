---
title: "A permanent latch that stops a dispatcher must refuse, at admission, every kind of item that would wait on it"
module: SwiftStateTreeTransport
date: 2026-12-22
problem_type: bug_class
component: adapter-membership-lanes
symptoms:
  - "a join start on a destroyed land never returns when another start of the same session is ahead of it"
  - "an item queued after the land's permanent end stays queued for good"
root_cause: the_latch_stopped_the_grants_but_admission_still_queued_one_kind_of_item
resolution_type: design_rule
severity: high
tags:
  - reentrancy
  - membership
  - lanes
  - shutdown
  - lost-wakeup
related:
  - "#1740"
  - "#546"
---

**Problem.** The land's permanent end latches the adapter's membership (`membershipEnded`), and from then on `drainLanes` grants nothing. Admission refused every late item except a join's start. Two starts admitted after the latch on one session: the first found the lane free and took it, the second queued behind it. When the first exited, no grant came, and the second's caller never returned (#1740 F1, found by a reviewer's probe).

**Root cause.** The exception for join starts was right for the starts admitted before the latch: the teardown's epoch sweep ends those. It didn't hold for later ones, which no sweep follows. The latch removed the only wakeup a queued item has, and admission still let one kind of item queue: a lost wakeup.

**Fix.** Admission checks the latch first and refuses every kind of item before any lane. A late join start gets `JoinError.landShuttingDown`, the keeper's own answer on a destroyed land, so a router still tells the client to retry.

**Prevention.**
- When a latch stops a dispatcher for good, list every kind of item that can wait on it. Each is either refused at admission from then on, or ended by a sweep that runs after the latch. An exception needs the sweep named, and the sweep must cover items admitted after the latch.
- Pin it with two items on one lane admitted after the latch, not one: a single item finds the lane free and passes on the broken code (`joinStartsAfterThePermanentEndAreRefused`).
