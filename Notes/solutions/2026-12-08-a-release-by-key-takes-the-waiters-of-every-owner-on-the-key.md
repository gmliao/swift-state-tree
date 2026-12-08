---
title: "A release by key takes the waiters of every owner on the key"
module: SwiftStateTurns
date: 2026-12-08
problem_type: bug_class
component: flow-engine
symptoms:
  - "a caller waiting on a barrier key is never answered after another component released the key"
  - "a barrier waiter leaves the table and its payload never comes back"
  - "the core ends with a continuation nobody can resume"
root_cause: a_take_all_by_key_on_a_table_two_components_share
resolution_type: design_rule
severity: high
tags:
  - barrier
  - flow-engine
  - shared-table
related:
  - "#954"
  - "#983"
---

# A release by key takes the waiters of every owner on the key

## Problem

The turn core's barrier table is one per machine, and `Turn.release(where:)` takes every waiter on a matching key. The flow engine released its gates' keys with it and then looked each released payload up in its own table, skipping the ones it didn't own. A waiter the host itself had registered on the same key was taken out of the table and dropped: no reply, no `handleWaitEnded`. Its caller's continuation stayed parked for good. The engine's end walk took every key, so there the key didn't even have to be shared.

The mirror case is the same bug with the roles swapped: a host that releases a shared key takes the engine's waiter, and the engine's instance stays on record as parked on a wait nobody holds.

A cloud probe confirmed it on step 1a's engine before any fix was written (#954's D36): all three hazards red, and a control with the core's plain `endAll` green.

## Root cause

A removal keyed on something two components share, followed by a filter on ownership. Once the entry is out of the table, "not mine" has no good branch: putting it back is a new registration (a new timer, a new place in the order, and a refusal after a cancel or the core's end), and dropping it loses a caller. And a released wait steps no hook, so the owner can't notice.

## Fix

- The removal takes ownership in its predicate: `Turn.release(matching:)` reads the key and the payload, and leaves every other waiter registered.
- The payload says whose a wait is, in a type the framework owns (`FlowWait<HostWait>`: `.flow(instance)` or `.host(payload)`), so neither side maps or guesses.
- Each side has its own release (`flowRelease`, `flowHostRelease`), and neither calls the take-all on a key the other may use.
- A debug check finds the state the bug leaves, an instance on record as parked with no waiter, at the next engine step, and ends the instance so its caller is answered.

## Prevention

- **Filter before you remove, never after.** On a table two components share, a take-all followed by "skip what isn't mine" loses the skipped entries. Put ownership in the removal's predicate.
- **Check both directions.** When component A can take B's entries, B can take A's. Fixing one side and documenting the other leaves a hang behind a comment; give the second side its own call and a check that finds a violation.
- **Look for the event that steps no hook.** A removal that calls nobody back is the one the owner can't detect. Either add the callback or add a check for the state it leaves.
- **Probe the end path separately from the keyed path.** Here the keyed releases were wrong only on a shared key, and the end walks were wrong on every key. A test with the host's waiter on its own key found the second.
