---
title: "A test adapter with sync lag on the wall clock closes a reader that never acks once the run passes the ack timeout"
module: SwiftStateTreeTransport
date: 2026-12-12
problem_type: testing_practice
component: sync-lag
symptoms:
  - "a client view stops at one step and never reaches the live state, on a slow CI runner only"
  - "the same row passes locally in well under a second, every time"
  - "only the first-joined reader falls behind"
  - "a feature-off and a feature-on run of the same script disagree on whether a step sent a firstSync"
root_cause: wall_clock_lag_policy_in_a_test_without_acks
resolution_type: established_pattern
severity: medium
tags:
  - sync-lag
  - flaky-test
  - clock
related:
  - "#332"
  - "#1369"
---

## Problem

RowAddressingAdapterTests' oracle failed on main's macOS CI (#1369): reader p1 of the feature-off run stopped getting frames midway, its view stayed at an earlier step, and the feature-on run's p1 reported a firstSync the other run didn't. On other macOS machines the oracle ran in under 0.1 s and never failed (30 runs on one, 3 on another).

## Root cause

Every run in that file tracks sync lag (`withSyncSequence(true)`, #332), runs its adapter core on `SystemTurnClock`, and its readers never ack. The lag policy's decisions read the core's clock:

- A reader's firstSync heads its unacked FIFO. A full view is exempt from `resyncAfter` (3 s), so the first guess, a resync after 3 s, can't happen there.
- It is not exempt from the ack timeout (10 s): with acks stale past it, the plan closes the reader as unresponsive, and it gets no more frames.

A runner slow enough to take more than 10 s from p1's firstSync to a later step (the suite part took about 17 s there) closes p1. The first-joined reader has the oldest unacked frame, so it is the one closed. On a fast machine the threshold is never reached, so the row can't be reproduced by repetition.

## Fix

- The test fixture defaults its core clock to `HeldTurnClock` (`RowAddressingRun.make`): time moves only when a row moves it, so no lag decision acts in a row that isn't about lag.
- A row that is about lag passes its own held clock and moves it (`unackedLagFreezesAReader`: `advance(11)`, then the reader gets nothing and `syncLagUnresponsiveCloses == 1`).
- The oracle ends by expecting every lag counter at zero, so a later wall-clock fixture fails loudly instead of flaking.

## Prevention

- A test adapter that turns on the sync sequence either acks what its readers read, passes a held clock, or sets `setSyncLagPolicy` with thresholds out of reach. A wall-clock default plus no acks is a flake on a slow runner.
- When a flake needs a slow machine, prove the cause with a held clock moved past the threshold, not with repetition: a fast machine never reaches it.
- Check the order of the policy's rules before naming the threshold: an exemption (full views and `resyncAfter`) can make the obvious threshold impossible.
