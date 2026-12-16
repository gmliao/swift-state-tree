---
title: "A lock you remove takes the order it carried with it: hold the old waiter past the new one, and re-anchor each row on what still orders"
module: SwiftStateTreeTransport
date: 2026-12-15
problem_type: design_trap
component: adapter-membership-lanes
symptoms:
  - "removing a land-wide lane makes a fence that a doc says covers the case go red"
  - "rows that queued behind another session's item wait out the hang bound after the lane goes"
root_cause: ordering_implied_by_a_lock
resolution_type: design_rule
severity: high
tags:
  - lanes
  - ordering
  - join
  - re-anchor
  - mutants
related:
  - "#546"
  - "#548"
  - "#363"
---

**Problem.** #546 B3-3d 1c-2d took a join's start off the land-wide `.membership` lane (D1), so that a join held in the keeper no longer holds every other session's disconnect. The plan said the order the lane gave, between two join attempts of one player, now rests on the router's attempt fence (`staleJoinAttempt`). Row r6b held the older attempt's keeper join before its intake while a newer attempt joined on another session. It was red. Released, the older intake took over the newer session's entry, and the player ended with no entry.

**Root cause.**
- **The fence ran in one place; the lane covered a span.** `staleJoinAttempt` runs once, in the older attempt's act. The keeper's intake (`joinIntake`) reads only the player's entry and takes over a live one; no attempt number reaches it. While the start held `.membership` up to its intake, no newer start could pass in between. So the lane, not the fence, was what ordered the act and the intake.
- **"X now orders it" was a reading, not a probe.** The claim held at the check's own site and not across the await after it.
- **The rows inherited the lane's premise.** Rows in five families queued a start behind another session's held item on `.membership` (72 issues in the first full run). With the lane gone they waited for a park or a queue arrival that never came, out to the 60 s hang bound. The failures looked like hangs, not like a broken order.

**Fix.**
- For every order a removed lock gave, write the row that holds the old waiter **past** the new one, across the window the lock spanned (r6b: at the keeper's facade, after the act, before the intake). Run it on the change before claiming another mechanism orders it.
- Check the order at the owner of the effect, with a fencing token: here, the router's attempt number reaches the keeper (`KeeperJoinCall.routerAttempt`), stored on the player's entry and on its in-flight attempts, and the keeper's intake refuses a numbered join older than either as stale (`isOlderThanPlayersRouterAttempts`, #548). A first fix voided the older attempts from the newer one's act (`voidBySupersede`); it closed this window but left the owner unchecked, and #548 replaced it. Mutant: `isOlderThanPlayersRouterAttempts` → `false` → r6b red.
- Re-anchor each row that queued behind another owner on what still orders it: an item of the same session (a registration held after its keeper read), or the keeper's own order (a join parked behind the player's leave in flight). Give each family one mutant on its new anchor, shown red, so a re-anchor that lost its teeth shows.
- Say which behaviour changed and is kept, rather than re-anchoring it silently: direct joins (no attempt number) are now ordered by their arrival at the intake, and a registration beside another session's held join registers and is superseded later.

**How to recognise it.** A change removes or narrows a lock, a lane or a queue, and the design says "the order now comes from X". Ask where X runs, and whether the old waiter can still be between X and the effect it guards.
