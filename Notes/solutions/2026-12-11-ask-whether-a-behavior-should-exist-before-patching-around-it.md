---
title: "Before patching around a behavior, ask whether it should exist: CanJoin's player mapping cost the join flow two gates and a known issue, and no caller used it"
module: SwiftStateTree (keeper join)
date: 2026-12-11
problem_type: gotcha
component: keeper-join
symptoms:
  - "a design keeps adding gates, flags or known issues to support one capability"
  - "a review question about an edge case of that capability stays open across rounds"
  - "the capability is exercised only by tests"
root_cause: unused_capability_kept_and_patched_instead_of_removed
resolution_type: design_change
severity: medium
tags:
  - design
  - join
  - api
related:
  - "#1309"
  - "#1278"
  - "#954"
---

# Ask whether a behavior should exist before patching around it

## Problem

`JoinDecision.allow(playerID:)` let CanJoin admit a join as a player other than the one it
requested. The join flow (#954, PR #1278) takes over the requested player at intake, before
CanJoin, which is only right when the requested player is the one that joins. To keep the
mapping working it grew:

- a second takeover of the mapped player after the resolvers (G2: a gate, a held place, a
  core flag for a gate that re-enters an input turn, and their tests);
- an open known issue: on a mapping land the intake kicks a bystander (case 7f, G3);
- an open question about which player the merged resolvers see (Q2).

Several review rounds went into these before anyone asked who maps a player. Nobody did:
the only CanJoin in `Examples/` and every docs example return the session's own player, and
identity is settled at the router before the land is reached (`JOIN_PLAYER_MISMATCH`, #209).
The maintainer removed the capability (#1309): CanJoin allows or denies.

## Root cause

The capability was treated as a requirement because it was in the API, so each conflict with
the new design was answered by more mechanism instead of by a look at the capability itself.

## Fix

#1309: `JoinDecision` is `.allow` / `.deny(reason:)`; the keeper joins the requested player.
The mapping tests went with it, and #1278 drops G2, the re-entering gate flag and case 7f as
a pure deletion.

## Prevention

- When a design needs a second mechanism, a known issue or an open question only to keep one
  capability working, stop and ask whether the capability should exist: who uses it
  (Examples, docs, real callers, not tests), and what it costs.
- Bring that question to the maintainer before the next patch round, with the cost and the
  callers you found. Removing an unreleased capability is cheaper than any patch.
- A capability exercised only by tests is a candidate for removal, not a constraint.
