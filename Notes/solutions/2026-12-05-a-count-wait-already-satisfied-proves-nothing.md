---
title: "A count wait that the state already satisfies proves nothing; wait for the exact count, and run each suite alone in a gate"
module: SwiftStateTreeTransport
date: 2026-12-05
problem_type: testing_practice
component: requested-sync-turns
symptoms:
  - "a test passes in the full run and fails every time when its suite runs alone"
  - "a wait like waitForRequestedSyncTurnsForTesting(atMost: 1) returns, and the next check misses the frames the awaited work should have sent"
  - "the frames the check looks for arrive a moment later"
root_cause: a_count_wait_already_satisfied_before_the_event_it_waits_for
resolution_type: established_pattern
severity: low
tags:
  - testing
  - wait
  - race
  - test-isolation
  - requested-sync
related:
  - "#700"
  - "#1091"
---

## Problem

`TransportAdapterRequestedSyncTurnTests.olderBindingsRetryDoesNotBlockTheCurrentOne` armed a writer-drain retry under adapter A, attached adapter B, armed B's retry, released B's writer, and then waited for `waitForRequestedSyncTurnsForTesting(atMost: 1)`. Its comment said "B's retry retires (A's stays pending)", so one pending follow-up meant B's had run. The suite passed in the full run. Run alone (a gate that ran one suite per process), it failed every time: B had received only its first sync, not the deferred one.

## Root cause

The premise was out of date. On the turn core, the attach that rebinds the requester abandons the older binding's waiting retry (K2-2 commit 3c), so A's retry was already gone when B's was armed. The count was 1 before B's writer drained, and the wait returned at once. The frame check then raced B's retry. In the full run, other suites' load made the retry win the race often enough that nobody saw it.

A wait for "at most N" has the same problem whenever the count is already N or less before the awaited event happens: it returns before the event, every time.

## Fix

The test is now `rebindAbandonsTheOlderBindingsRetry`. It pins what the core does:

- After the attach, it waits for the count to reach 0 while A's writer is still held, and expects no retry binding to be armed.
- After B's writer drains, it waits for 0 again, then checks B's frames.

The first wait hangs, and so fails, if the core ever keeps the older retry.

## Prevention

- Before a count wait, assert the count it starts from (or wait for it). A wait for "at most N" means something only when the count is above N at that point.
- Wait for the exact final count, usually 0, rather than a count that one leftover follow-up satisfies.
- Run each suite alone in the gate, one suite per process, as well as the full run. A test that depends on another suite's timing or state fails there.
- A quiescence wait counts pending work, so it doesn't wait for work that has left the count but still runs. In #1091, an ended key closed a follow-up whose gate was still running: `waitForQuiescence(.followUps)` returned at once, and the gate's result stepped a moment later. Wait for the event the work reports when it lands (here the `stale follow-up` diagnostic), not for a count it has already left.
