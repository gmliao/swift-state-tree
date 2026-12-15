---
title: "A row that pins a cross-actor order must hold the decision point itself; a removed lane item turns its implicit order into a race only a serial run shows"
module: SwiftStateTreeTransport
date: 2026-12-15
problem_type: testing_practice
component: join-answer-ordering-rows
symptoms:
  - "a row passes in the parallel suite and fails in `swift test --no-parallel` (or alone, red 20/20)"
  - "the expected answer flips between two legitimate outcomes (stale nil vs JoinError.alreadyJoined; refused vs rebound)"
root_cause: row_held_a_nearby_point_while_a_removed_lane_item_had_supplied_the_order
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - ordering
  - hold-points
  - turn-core
related:
  - "#1588"
  - "#546"
---

**Problem.** #546 B3-3d 1c-2c replaced the join's end item (a membership lane item) with a credited mail whose step decides the answer. Three Takeover rows still placed their second actor (a teardown, a `registerSession`, a second join start) relative to a *nearby* point (the keeper's `.turnRecord`, `.keeperJoinOutcome`, a held CanJoin resolver) and relied on the lane to put the join's end after it. Without the lane item, the decision runs whenever the mail is stepped: one row read stale state in every run (the record hold sits after the keeper's commit point), and one flipped between two legitimate outcomes depending on scheduling, visible only in a serial run.

**Fix.** Each row holds the decision point itself (`.joinAnswerStep`, the answer before its post, or `.registrationBound`, the owed commit) and runs the other actor to completion on one side of it; where both orders are legitimate, the row is split into two arguments, one per side, each with its own expectation (`teardownBeforeEndCheck`, `registerOnMainRebinds`, `joinEndDoesntPassItsOwnSessionsStart`).

**Prevention.** When a change removes a queue or lane item, grep the rows that hold points near the old item's run and ask which point now *decides*; hold that one. A row that holds a point before the work it orders, rather than the decision, passes only by scheduling. Run the touched target with `--no-parallel` once before calling such a change green: parallel load hides an order that serial runs expose.
