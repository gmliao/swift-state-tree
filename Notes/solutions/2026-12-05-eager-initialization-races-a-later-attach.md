---
title: "A keeper's eager initialization races a transport attached after construction; build under defersInitialization"
module: SwiftStateTree
date: 2026-12-05
problem_type: testing_practice
component: keeper-initialization
symptoms:
  - "a test that attaches a fake transport after building a keeper sees no port call from the initialization, sometimes"
  - "about 1 run in 10 on the Mac; more often when another step runs before the attach"
  - "awaitInitialization returns, with no failure and no drain, but OnInitialize's sync phase never reached the port"
root_cause: unstructured_eager_start_races_the_test_setup
resolution_type: established_pattern
severity: low
tags:
  - testing
  - initialization
  - race
  - turn-core
  - test-fakes
related:
  - "#700"
---

## Problem

`KeeperTurnSkeletonTests.initializationReentryAtEveryPortCall`, moved to the core in K2-3, built a keeper, attached a re-entering fake transport, then awaited the initialization. About 1 run in 10, the sweep stopped after the attach's own call: the initialization had made no port call at all.

## Root cause

`LandKeeper`'s init starts the initialization eagerly, in an unstructured task (`Task { [weak liveTurns] in await liveTurns?.startOwned() }`; the actor path had the same `ensureInitialized` task). That's intended: OnInitialize runs when the land is created. But a test that attaches its transport after construction races that task. When the task's `.initialize` step runs first, the land has no attached transport, so the initialization's sync phase has no port to call. The attach's step comes after it.

Two things made the cause look like something else:
- Any extra step before the attach (a probe install) widened the window: 7 runs in 8 failed.
- The land ID shared across the suite was a suspect. Unique IDs still failed 1 in 20.

A trace of each port call, of the attach's edges and of `awaitInitialization`'s return showed it: in the failing runs, the initialization's calls never happened, and the land never failed.

## Fix

The sweep builds its keeper under `LandKeeperTesting.$defersInitialization.withValue(true)`. The first entry that awaits the initialization starts it, here `awaitInitialization` after the attach.

## Prevention

A test whose expectations depend on what the initialization does with a transport, a recorder or a hook set after construction builds the keeper under `defersInitialization`. Otherwise the eager start may already have run. Diagnose a flake like this with a trace or a hold, not with retries: the failing runs' trace answers it.
