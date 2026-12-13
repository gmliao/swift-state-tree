---
title: "Owner work that returns after a flow's end refills the box its end cleared"
module: SwiftStateTree
date: 2026-12-13
problem_type: bug_class
component: keeper-flows
symptoms:
  - "A row that ends the core (or the instance) while a flow's owner work is held finds the parked box non-empty right after the end"
  - "The box's clear ran, but a slot is filled again a moment later"
root_cause: owner_work_writes_its_result_into_the_box_without_checking_its_run_is_still_parked
resolution_type: code_fix
severity: medium
tags:
  - flows
  - reentrancy
  - lifetime
  - keeper
related:
  - "#955"
  - "#1335"
  - "#1413"
  - "#1430"
---

# Owner work that returns after a flow's end refills the box its end cleared

## Problem

F6c-2's S3 row ends the core (`.endCoreForTesting`) while OnInitialize's resolver is held. `endCore` clears the initialization flow's box, but the row then found the box non-empty: the resolving was gone, and the resolvers' result was there again.

## Root cause

The core's end cancels the flow's in-flight request. The owner work (`initializationFlowWork`) was awaiting the resolvers' run, and the cancel made that await return. The owner work then wrote the result into the box (`holdResolved`) after the clear. Nothing would read the result again, and it held a `LandContext`. Codex S4 on #1413 added the instance-end clear, which has the same gap: the clear runs in the end's step, and the owner work is an await that outlives it.

## Fix

`holdResolved` takes the run's cancel handle (`KeeperInitializeResolversTask`) and writes only while the parked resolving is that same run (`resolving?.cancellation === run`). A clear drops the resolving, so a late result is dropped with it.

## Prevention

- Any owner work or worker that writes back into a shared box after an await checks that what it belongs to is still parked: an identity or ticket captured before the await, checked under the box's lock in the same act as the write (the `GenerationTable.ifCurrent` shape, CLAUDE.md § Reentrancy).
- A row for a box's clear reads the box after the end returns, while the owner work is still held at its await, and again after releasing it. Reading only before the release misses a write that the cancel triggers.
