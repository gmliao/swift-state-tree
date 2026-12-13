---
title: "One answer, several senders: an obligation taken once, not each sender's own guess"
module: SwiftStateTreeTransport
date: 2026-12-14
problem_type: bug_class
component: join-flip
symptoms:
  - "A join whose flip failed and was then superseded gets a bare close 4017 with no JOIN_DENIED"
  - "A superseded join's JoinResponse or firstSync goes out after its close, or only when an ended-session entry was evicted"
  - "Two answers, or none, for one join attempt, depending on which path ran first"
root_cause: each_sender_inferred_whether_the_answer_was_still_owed_from_its_own_state
resolution_type: design_change
severity: medium
tags:
  - join
  - exactly-once
  - supersede
  - eviction
  - testing
related:
  - "#1451"
  - "#546"
---

## Problem

A routed join's answer (its JoinResponse, a JOIN_DENIED, or no frame when the session is gone) can be sent by any of several paths: the adapter's flip commit, the router after the flip wait, a supersede, a land-failure or writer-drop or lag close, the disconnect, the teardown's `landClosed` refusal. Each path decided on its own state whether the answer was still owed.

## Root cause

The supersede built the JOIN_DENIED only while the flip waiter was unresolved (`result == nil`). A flip that had already failed (timeout, overflow) left a resolved waiter, so the supersede sent its close without an answer, and the router, which then found the session ended, sent nothing either: a bare 4017. Elsewhere "already answered" rested on `endedSessions`, a bounded evicting set: once the entry was evicted, a skipped flip's frames could still go out.

## Fix

A per-attempt obligation, `routerAnswerOwed[session] = attemptEnd`, set with the flip waiter and keyed by the attempt's identity. Each sender takes it first, in the segment that acts (`takeRouterAnswer`), and a failed take sends nothing. The flip commit takes inside its loop, filters every planned flip that didn't flip out of the batch, and a failed take fails that join only. The B3-3d plan's §R6.2 lists the five owners (`Notes/plans/2026-12-13-b3-3d-one-join-chain.md`).

## Prevention

- When several paths can send one answer, make "is it still owed?" a token the attempt carries, taken once, before each path's own guard. Don't infer it from a waiter's result, a record's presence or a bounded set.
- List every sender and give each a row: drive each one at its hold and expect the obligation gone and at most one answer (r23e).
- Check at the writer's input, not on the wire: a frame queued behind a close never reaches the wire, so a wire-only row passes while the bug is there (r23g, r23k). See also [An evicting set lets an ended attempt back in](2026-11-07-evicting-set-lets-an-ended-attempt-back-in.md).
