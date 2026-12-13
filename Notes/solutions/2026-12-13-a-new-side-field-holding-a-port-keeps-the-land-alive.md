---
title: "A new side field that holds a port keeps the land and its adapter alive"
module: SwiftStateTree
date: 2026-12-13
problem_type: bug_class
component: land-teardown
symptoms:
  - "A transport test hangs for its whole time limit after a land failure, then DrainsFixtureKeepersTrait records an issue"
  - "The hang appears after adding a keeper side field typed as a LandKeeperTransport"
  - "Reverting one change at a time doesn't move the hang, because each partial revert keeps the new field"
root_cause: a_side_field_holding_the_transport_is_never_cleared_at_the_drain_end
resolution_type: code_fix
severity: medium
tags:
  - memory
  - reference-cycle
  - teardown
  - testing
  - keeper
related:
  - "#346"
  - "#1425"
  - "#1430"
---

# A new side field that holds a port keeps the land and its adapter alive

## Problem

#1430 (Codex r2 F2) added `KeeperTurnSide.failureClosedPort`, the port `failLand` closes, so the failure's teardown would tell that port rather than one bound later. Afterward, `SyncOutputVerifierTests`' two debug-freeze settle-failure tests hung until their 60-second limit. Before the change they passed in 0.05 s.

## Root cause

The adapter holds its keeper, and the new field made the keeper's side hold the adapter. `teardownPort` is dropped at the drain flow's end (`KeeperDrainFlow`, "the side keeps no port past the end", #346), but the new field was never dropped. The cycle kept both alive, and the fixture's wait for its keepers to drain and release never returned.

The search took several rounds. Each partial revert of the round's other fixes (F3, F4, F5) still left the field in place, so the hang stayed and pointed nowhere. Reverting only F2's read also left the field. A log of the two ports at the teardown's start showed one adapter, which ruled out a difference in which port was told. That left the field's lifetime.

## Fix

The failure's teardown moves the record into `teardownPort` and sets `failureClosedPort` to nil. The drain flow's `end` link drops both, which covers a land whose failure never reached that teardown, and `endCore` drops the record for a core that ends before either.

## Prevention

- A side field that holds a `LandKeeperTransport` (or anything that holds the keeper) is dropped where `teardownPort` is, in the drain flow's `end` link. State that in the field's doc comment.
- Drop it on every path that ends the core without that link too: `endCore` (an early end such as `.endCoreForTesting`, before the failure's teardown took the record) drops `failureClosedPort` (Codex r3 on #1430).
- When a change hangs a transport test only after a land failure, check new fields that hold the port before bisecting logic: revert the field itself, not only the code that reads it.
