---
title: "A test helper's leave must wait for the leave's own sync phase to leave the writer, or the next sync is deferred"
module: SwiftStateTreeTransport
date: 2026-12-10
problem_type: test_flake
component: byte-identity-tests
symptoms:
  - "SyncTablesByteIdentityTests: one arm sends 119 frames, the other 117, about 1 run in 60 on macOS"
  - "s1 and s3 get one frame more, the late joiner's frame 2 differs"
  - "inTurnDeferredTurns 1 and syncSkips outboundBacklog 1 in the odd arm, the same commits"
root_cause: leave_helper_returned_before_the_leave_turns_phase_left_the_writer
resolution_type: established_pattern
severity: medium
tags:
  - back-pressure
  - determinism
  - test-helpers
  - leave
related:
  - "#1163"
  - "2026-11-26-a-harness-that-stands-in-for-the-loops-must-start-each-phase-with-an-idle-writer"
---

# A test helper's leave must wait for the leave's own sync phase to leave the writer

## Problem

#1163: `SyncTablesByteIdentityTests.onAndOffSendIdenticalFrames` failed now and then because one arm sent two more frames than another. The flake was seen on macOS (about 1 run in 60 alone, 8 in 60 on a Mac mini) and never in 200 Linux runs. It showed in tables-on and tables-off arms alike.

## Root cause

A leave on a land without a tick (`autoStartLoops: false`) runs its own broadcast-only sync phase in the leave's turn: the OnLeave pass sets `shouldSyncBroadcastOnly`. That phase's frames are a sync-cycle element in the outbound writer. The script's `DirtyIdentityRun.leave` waited for the keeper's in-flight work (`waitForInFlightWorkForTesting`), which doesn't cover the writer. So the next `sync()` could find that element still queued. Back-pressure then deferred the sync (`.deferredBackPressure`), and its writer-drain retry ran when the writer drained. When the retry reached the keeper after the late joiner's OnJoin, it sent that change in a frame of its own: one more frame each to the members, and the joiner's later frame without the change. Every client's final state was the same; only the split into frames differed.

The pattern was found by reading cumulative counters (deferrals, backlog skips, phases entered and committed, requested turns by reason) only after a failing comparison. Reading them between steps, or running another suite in the same process, changed the timing and hid the race (0 in 60).

## Fix

`DirtyIdentityRun.leave` also waits for the writer (`waitForOutboundIdleForTesting`). `DirtyIdentityRun.sync` checks its outcome (`syncNowReportingOutcome`) and fails on `.deferredBackPressure`, so a future gap shows as a deferral, not as a frame count. `SyncDeferredLeaveSyncTests` forces the path with the back-pressure override: it defers the sync after the leave and holds the retry until after the late join's OnJoin. It gives the failing runs' frames and counters.

## Prevention

- The 2026-11-26 rule applies to every scripted runner, not only the differential harness. Before each sync a test runs, the writer must be idle, including after the phases the keeper starts on its own: a leave's turn, a join's sync turn, a kept-events follow-up.
- "In-flight work is idle" is not "the writer is idle". A helper that ends a step which may enqueue frames waits for both.
- A runner that compares frames should check each sync's outcome: a deferral is the event that makes frame splits timing-dependent.
- To find a rare race, read cumulative counters once, after the failure. Per-step observation adds suspension points and can hide it.
