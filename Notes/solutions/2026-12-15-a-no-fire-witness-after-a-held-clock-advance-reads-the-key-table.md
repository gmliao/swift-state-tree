---
title: "A \"no fire\" witness after a held-clock advance reads the core's key table; wait for the sleep to park before move(to:)"
module: SwiftStateTurns
date: 2026-12-15
problem_type: test_trap
component: turn-core-timers
symptoms:
  - "a mutant that leaves a timer's key live survives every row that checks the fire count"
  - "a row that moves a held clock past a deadline drains a room it expected to keep"
root_cause: witness_ordered_before_the_wake
resolution_type: test_rule
severity: medium
tags:
  - turn-core
  - timers
  - held-clock
  - mutants
related:
  - "#1446"
  - "#1578"
---

**Problem.** #1446 moved the empty-room destroy timer onto a turn-core key (`.destroyTimer`). Its rows checked "no fire" by advancing a `HeldTurnClock` past the deadline, making a query (`playerCount()`), then reading the fire count. Mutant MX2 removed the key's `turn.end` and still cleared the deadline. It survived every row: on a Mac mini, a broad run (200 + 21 tests) and e1/o1 ×10 were all green.

**Root cause.**
- **A query is no barrier for a wake.** The advance resumes the core's sleeper, whose wake reaches the core as a later job. The query is often stepped first, so the count it reads precedes the fire it should have caught.
- **A re-arm can't stand in.** Review suggested arming a later deadline and waiting for the core to sleep until it. But `Turn.start` on a live key supersedes it and drops its timer (`Turn.swift:72–76`). Under MX2 the re-arm drops the stale fire too, so the count stays 0 and the mutant hides.
- **The stale rows had a race of their own.** They waited for `waitForSleep(until:)` and then called `move(to:)`. `HeldTurnClock.sleep` logs the sleep (:35) before it parks (:42). A move between the two lets the park return at once, and the old wake drains the empty room before the rejoin. A probe forced that order: a throwaway 300 ms delay between log and park, and a 600 ms wait after the move. Both rows went red with `.landShuttingDown` (`KeeperCorePathTests:2031`, `LandDSLTests:984`).

**Fix.**
- e1 and o1 read the core's live keys (`TurnCore.stats.liveKeys`) right after the commit's step. They compare it against a control read taken in the same state: joined, with no flow in flight. Under MX2 the count is one higher, and both rows are red.
- The stale rows wait for `waitForParked(1)` before `move(to:)`. With both probes in, they are green.

**Prevention.**
- To check that a key ended, read the key table in the step that should end it. A fire count read after a query, or a later re-arm, can't tell.
- With `HeldTurnClock`, "a sleep began" (`waitForSleep`, `slept(until:)`) isn't "a sleep parked" (`waitForParked`). Only a parked sleep is left undelivered by `move(to:)`.
- When a review suggests a witness, run the mutant against that witness. If the witness passes under the mutant, it can't detect it.
