---
title: "A sends baseline read before the writer is idle counts an earlier turn's frame against the pass under test"
module: SwiftStateTreeTransport
date: 2026-12-16
problem_type: testing_practice
component: outbound-send-path
symptoms:
  - "a \"no frame goes out\" check fails now and then under load with one extra frame"
  - "the extra frame is a sync of state committed before the pass under test"
  - "the row is green alone and red only with its suite in the same process"
root_cause: baseline_read_while_a_committed_frame_was_still_in_the_writer
resolution_type: established_pattern
severity: low
tags:
  - testing
  - writer
  - baseline
  - ordering
related:
  - "#1612"
  - "#1610"
  - "2026-11-10-a-returned-send-is-not-a-delivered-frame"
---

# A sends baseline read before the writer is idle counts an earlier turn's frame against the pass under test

## Problem

`ClosedGatePendingFailureTests.failureBetweenQueuedActionsClosesEveryCaller` checks that no frame of a failing pass goes out: `transport.sends == sentBefore`. Under CPU load it was red now and then with exactly one extra frame, a `/round = 1` state patch.

## Root cause

The earlier action's turn commits its sync in its own step, before the row holds its record and before A is queued. The keeper probe trail shows `sync-committed` there in every run. That frame goes to the outbound writer, which hands it to the transport on its own Task. The row read `sentBefore` right after queuing A, sometimes before the writer had handed the frame over, so a legitimate frame of an earlier, committed turn was counted against the failing pass.

The keeper reorders nothing. A first reading, that the earlier turn's sync follow-up raced A's input in the keeper, was wrong; the trail and a writer-delay probe settled it.

## Fix

`await land.adapter.waitForOutboundIdleForTesting()` before reading `sentBefore`. That's a wait on an event, not on time.

## Prevention

- A frame count taken as a baseline is read only once the writer is idle, whenever a turn before it may have committed output: a returned call or a committed turn doesn't mean a delivered frame (see 2026-11-10).
- Find such rows with a delay at the writer's hand-off (a sleep before `transport.sendSessionFrames` in `OutboundWriter`). A row whose baseline is read while a frame is in flight goes red every time; here, red 10/10 without the wait and green 10/10 with it.
- Before naming the order behind an extra frame, decode it and trail the keeper's steps (its in-turn probe labels). The value in the frame says which turn's state it carries.
