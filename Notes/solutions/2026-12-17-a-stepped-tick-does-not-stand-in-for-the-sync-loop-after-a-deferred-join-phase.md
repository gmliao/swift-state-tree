---
title: "A stepped tick doesn't stand in for the sync loop after a deferred join-only phase"
module: testing
date: 2026-12-17
problem_type: testing_practice
component: in-turn-sync
symptoms:
  - "under a writer delay a joiner never returns on a tick land whose loops a test steps by hand"
  - "stepping one more tick after the writer drained changes nothing: inTurnDeferredTurns and joinSyncTicks stay the same"
root_cause: a_deferred_join_only_phase_blocks_join_only_phases_until_a_sync_commits
resolution_type: established_pattern
severity: medium
tags:
  - back-pressure
  - join-flip
  - hand-stepped-loops
related:
  - "#1656"
  - "#1626"
  - "2026-11-26-a-harness-that-stands-in-for-the-loops-must-start-each-phase-with-an-idle-writer"
---

# A stepped tick doesn't stand in for the sync loop after a deferred join-only phase

## Problem

`TransportAdapterJoinHeldEventsTests` hung under a 100 ms writer delay (a probe): three rows waited for a join that never returned. The land ticks every hour and its loops are started, so it has periodic sync. The rows step ticks by hand.

## Root cause

A sync phase that ran only for ready joins (a join-only phase) met writer back-pressure and was deferred. On a land with periodic sync the keeper then sets `joinSyncWaitsForCommit`. From then on, `periodicJoinSyncAllowed` (`LandKeeper.swift`) refuses every join-only phase until a sync commits. The joiner flips in the next phase that commits: in production, the sync loop's next sync-only turn (#1656 kept that, option (c); `docs/core/runtime.md`, Writer Back-Pressure).

The first fix stepped one more tick once the writer drained. That tick changed no state, so its phase committed nothing, and the join-only phase stayed blocked: 8 of 8 runs red.

## Fix

The rows run one sync-only turn (`adapter.syncNow()`) after the fixture settles, only when `inTurnDeferredTurns` grew since the last one. That turn is the same kind the sync loop runs, so it commits and flips the joiner. Without a deferral nothing runs, so runs without the delay are unchanged. Writer delay: 10 of 10 green; owed delay: 10 of 10 green.

## Prevention

- When a test stands in for the land's loops, match the turn kind it replaces: a tick turn for the tick loop, a sync-only turn (`syncNow()`) for the sync loop. A tick that changes nothing isn't a sync.
- Check the claim with a counter the keeper writes (`inTurnDeferredTurns`, `joinSyncTicks`) before and after the stand-in step; a step that moves no counter did nothing.
