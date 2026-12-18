---
title: "A builder join without the keeper's transport binding silently takes the not-in-turn path"
module: SwiftStateTreeTransport
date: 2026-12-13
problem_type: testing_practice
component: join-path
symptoms:
  - "a test passes performJoin(joinResponse:) yet the join answers completedInTurn == false"
  - "no frame reaches the session, not even the JoinResponse, after a join that answered"
  - "inTurnAdmissionCountForTesting stays 0"
root_cause: in_turn_admission_needs_the_keepers_binding_not_the_adapters
resolution_type: established_pattern
severity: medium
tags:
  - join
  - in-turn
  - test-fixture
  - silent-fallback
related:
  - "#1333"
  - "#1447"
---

> **Superseded (2026-12-18):** #1648 deleted the not-in-turn join and #1697 removed `completedInTurn`, so this fallback can't happen and the advice below to assert `completedInTurn` no longer applies; the lesson (a path chosen by a missing precondition should refuse loudly) stands.

## Problem

A test fixture moved to the in-turn join by passing a JoinResponse builder to `TransportAdapter.performJoin(joinResponse:)`, but its keeper was never given the adapter as its transport (`keeper.setTransport(adapter)`). The join didn't fail. It answered with `completedInTurn == false` and the session stayed joining, so a row that looked migrated still ran the not-in-turn path. In a trial move of the shared helper `simulateRouterJoin` onto the builder join (not on main yet), 156 tests across 15 files failed with sessions that never received a frame. One #1447 row (`ConnectReplacesCachedAuthenticationTests`) passed while silently downgraded.

## Root cause

The keeper admits a join in its join's step only when it holds the adapter as its own transport (`side.storedSyncsInTurn` in `KeeperJoinFlow`). Without that binding it doesn't admit in the step, the adapter admits the session after the join returns, and the in-turn record (the builder's JoinResponse) is never created. `adapter.runsSyncPhaseInTurn(of: keeper)` is the adapter's side of the binding and is true before the keeper's `setTransport`, so checking it doesn't show the downgrade.

## Fix

Bind the keeper's transport in the fixture, as a host does, before the join (`await keeper.setTransport(adapter)`). The join helpers assert `completedInTurn` so a fallback is loud: `TransportAdapterJoiningAdmissionTests`' `flip`, `TransportAdapterNewestWinsTests`' `join`, the `firstSyncLocatedAfterTick` row and `ConnectReplacesCachedAuthenticationTests`' control row. #1333's PR C deletes the not-in-turn path, which removes the fallback itself.

## Prevention

- A path chosen by a missing precondition should refuse loudly, not answer as the other path. Until it does, assert the path the row means: `#expect(result.completedInTurn)` for an in-turn join.
- To find silent downgrades, log the case (a join with a builder that answered `completedInTurn == false`) and run the suites. Don't infer them from fixture shape: a static scan of builder use against bindings didn't settle it.
- Check a binding from the side that acts on it (the keeper's), not from the other side's flag.
