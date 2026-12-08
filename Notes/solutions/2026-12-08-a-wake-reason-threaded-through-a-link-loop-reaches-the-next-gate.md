---
title: "A wake reason threaded through a link loop reaches the next gate"
module: SwiftStateTurns
date: 2026-12-08
problem_type: bug_class
component: flow-engine
symptoms:
  - "a gate that waits on its first run opens without waiting"
  - "a gate's first run is told `.timer` instead of `.first`"
  - "`Gated.waited` is true for a gate that never waited"
root_cause: an_event_argument_outlives_the_link_it_belongs_to
resolution_type: design_rule
severity: high
tags:
  - flow-engine
  - timers
  - gates
related:
  - "#954"
  - "#1145"
---

# A wake reason threaded through a link loop reaches the next gate

## Problem

The flow engine's `advance` runs an instance's links in a loop and takes the reason the instance woke (`wake`). A gate reads it to tell its first run from a re-run. An `.after` link's timer stepped past that link and called `advance` with `wake: .timer`. The loop reset `wake` only where a gate consumed it, so `.apply` and `.validate` links passed it along, and the first gate reached in that step ran its first time with `.timer`. A gate written `wake.isFirst ? .wait(key) : .open(value)` opened without waiting.

Three review tracks found it; no test had a gate after an `.after` link, because the two delay tests went on to an `.apply`.

## Root cause

The wake is an event of one link: the link the instance was parked at. It was passed as an argument of the whole run, so it lived until the first consumer of its kind, whichever link that was. The timer input also served two links (an `.after` link and a gate's `.after`), and only the record told them apart.

## Fix

- The entry point decides whose event it is: a timer that belongs to an `.after` link advances the link and passes `.first`; `.timer` goes only to the gate that armed it.
- The loop clears the wake whenever the link index moves, so a later change to an entry point can't leak it again.
- Cases: a gate directly after `.after` and one through an `.apply`, each in a waiting form (assert the instance is parked on its wait) and an opening form (assert `Gated.waited == false`).

## Prevention

- **An event argument belongs to one position; clear it when the position moves.** When a loop walks several consumers and takes "why we are here" as an argument, the reason is valid for the first position only. Reset it at every advance, not at the consumer.
- **Test each event with the consumer placed right after its producer.** A test of a delay followed by a plain link can't see what the delay hands to a gate. For every wake kind, add the case where the next link is the one that reads wakes, both adjacent and through a synchronous link.
- **Assert the parked state, not only the final answer.** The buggy flow still ended with a plausible answer. The case that catches it reads the record after the timer's step (`waitKey`), before the release.
