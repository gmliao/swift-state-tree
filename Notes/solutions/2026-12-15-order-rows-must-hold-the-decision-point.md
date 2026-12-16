---
title: "When a change removes serialization, rows that leaned on it go wrong in three ways: effects read before the owed calls, orders pinned to a nearby point, and exact counts of load-sensitive mechanisms"
module: SwiftStateTreeTransport
date: 2026-12-15
problem_type: testing_practice
component: join-answer-ordering-rows
symptoms:
  - "a row passes in the parallel suite and fails in `swift test --no-parallel` (or alone, red 20/20)"
  - "the expected answer flips between two legitimate outcomes (stale nil vs JoinError.alreadyJoined; refused vs rebound)"
  - "a row reads an effect (a mapping, a settle count) right after the caller resumes, and fails under a legal delay of the work after the reply"
  - "an exact count of back-pressure deferrals is off by one under load (2 where 1 is expected)"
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
  - "#908"
  - "#917"
  - "#1105"
  - "#1596"
  - "#1598"
  - "#1645"
---

**Problem.** #546 B3-3d 1c-2c replaced the join's end item (a membership lane item) with a credited mail whose step decides the answer. Three Takeover rows still placed their second actor (a teardown, a `registerSession`, a second join start) relative to a *nearby* point (the keeper's `.turnRecord`, `.keeperJoinOutcome`, a held CanJoin resolver) and relied on the lane to put the join's end after it. Without the lane item, the decision runs whenever the mail is stepped: one row read stale state in every run (the record hold sits after the keeper's commit point), and one flipped between two legitimate outcomes depending on scheduling, visible only in a serial run.

**Fix.** Each row holds the decision point itself (`.joinAnswerStep`, the answer before its post, or `.registrationBound`, the owed commit) and runs the other actor to completion on one side of it; where both orders are legitimate, the row is split into two arguments, one per side, each with its own expectation (`teardownBeforeEndCheck`, `registerOnMainRebinds`, `joinEndDoesntPassItsOwnSessionsStart`).

**Prevention.** When a change removes a queue or lane item, grep the rows that hold points near the old item's run and ask which point now *decides*; hold that one. A row that holds a point before the work it orders, rather than the decision, passes only by scheduling. Run the touched target with `--no-parallel` once before calling such a change green: parallel load hides an order that serial runs expose.

## The wider class (#1588's later rounds, #1596)

2c removed more than a lane item: the join's caller is answered at its decision, and the answer's effects (the leave, the mapping's commit or undo, the join's sync request) are owed calls that run after it. Every row that leaned on the old chain's order went wrong in one of three ways.

1. **A reply no longer means its effects ran.** Six rows read an owed effect right after the join returned (E1, S2, `refusedBindLeavesNoMapping`, r18 `refusedStartUndoesItsHoldOnce`, BindFence r2, `joinEndPendingMappingIsNotRoutable`: #1105 S-5). All six went red under a legal 100 ms delay of the owed Task and green with one `waitForJoinAnswerOwedIdleForTesting()` each. Read an effect only after the owed work is idle, or at a hold placed on it.
2. **An order claim holds the decision point, never "the Nth arrival".** Besides the three rows above, `joinEndDoesntPassADisconnect` waited for the fifth `.membershipQueued` arrival as A's end; the fifth was A's second disconnect (the router's own undo of a stale attempt), so the row tested nothing it named (Review M2 on #1596).
3. **An exact count of a load-sensitive mechanism asserts the load.** The #908 row expected exactly one back-pressure deferral; under load a later phase meets the first join's frames still in the writer and is deferred too (a Mac mini's loaded A/B: 4/20 on 2c, 0/20 on main). Assert the part the row injects (`OneBusyRead.deferralsForced == 1`) and bound the rest. Where the count is a design invariant instead (#917: a scenario that forces no back-pressure defers nothing), fix the harness, not the assertion: the differential runner's `sync()` now settles the owed calls, the input drain and the writer before its cycle, as its hold sites do.

**How it is caught.** Before such a change is ready: the touched targets once with `--no-parallel`; an owed-delay probe (a legal ~100 ms delay on the moved work) over the touched rows; a loaded run of the touched suites (×20 beside CPU burners); and the harness's perturbation mode (#1598). Each ✘ is named and fixed by intent, never with a longer timeout.

**Where the delay goes.** A delay only at the start of the moved work misses rows that already wait at one of its holds: they pass the start before the row lets the hold go, and the race is in what follows the hold. On 2e (#546) a start-only delay left `JoinFlipBeforeCommitTests` green; it read the mapping's commit right after the join's reply, and the commit follows the owed Task's `.registrationBound` hold. A delay after each hold as well turned it red every time, and over the whole Transport and NIO modules found three more rows outside the touched suites (f0b, r1t, a superseded routed join). Put the delay at the start and after every hold in the moved work, and run whole modules.

## A mailbox query can return before retirement (#1645)

Four tests took the adapter's mailbox with `waiterCountForTesting(.backgroundIdle)` and assumed a keeper-only leave had retired the session. A removal taken inside a keeper step cannot clear player state there without calling back into the keeper. [TransportAdapter](../../Sources/SwiftStateTreeTransport/TransportAdapter.swift) queues it in `deferredRetires` for its next own job. A later query can find the mailbox empty while the session is still bound.

Wait for the work's own observable. In these rows, wait for the session's close before checking the unbind, rejoining under the same IDs, or sending the next frame. Keep the close-code assertion separate so a wrong code fails directly. To expose the missing order, temporarily delay the drain task before it calls `runDeferredRetires()`, then repeat without the delay. A mailbox-taking query alone is no completion barrier.
