---
title: "A keeper-only settle in a count-bounded stepping loop races the work outside the core: settle the fixture, keep the count"
module: SwiftStateTreeTransportTests
date: 2026-12-16
problem_type: testing_practice
component: test-fixture-settle
symptoms:
  - "a row's 'step the commit tick until the join replied' loop times out after its 8 steps, then a hold arrival waits the full hang bound"
  - "every row of a suite fails in the same run, only under a writer or owed-call delay, and only when the rows run in parallel"
  - "a settle wait returns 'settled' while the join it waits for hasn't moved"
root_cause: the_keeper_core_settle_answered_while_the_join_waited_on_the_adapter_core_and_the_writer_so_the_loop_spent_its_count
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - settle
  - harness
  - turn-core
  - writer
  - owed-calls
related:
  - "#1626"
  - "#1635"
  - "#1598"
---

**Problem.** `JoinFlipBeforeCommitTests` :91, :171, :238 and :320 each start a join in a `Task` and then step the commit tick in a loop: settle the keeper's core, and if the join hasn't replied, `stepTickOnce`, at most 8 times. Under a 100 ms writer delay the suite was red in about 2 of 10 runs on main (#1635's step 1), every red a loop that had used its 8 steps with no reply; a green run needs 4 to 7, one row 7 or 8.

**Root cause.** `KeeperTestPort.settle` waits for the keeper's core only. The join's progress also waits on the adapter's core, the outbound writer and the join answer's owed calls, which run outside the keeper's core. So the settle answered "settled" while the join still had work in flight elsewhere, each step found nothing new for the keeper, and the loop spent its count before that work landed. Parallel rows slow every executor, so the count ran out more often there.

**Fix.** The loops settle the whole fixture: `FixtureSettle(FixtureCores(keeper:adapter:webSocket:)).settle()` waits for the keeper's core, the adapter's core (`AdapterTestPort.settle`), the owed calls, the writer and the send drains, then reads them all again (#1635's plan, PR 1). The count of 8 stays. A row that holds the join answer's work wraps its hold body in `AdapterTestPort.parked`, so the work stopped there is at rest, as a parked worker is in a core; a hook that is merely installed, or passes through, never counts (#1640 F1: the first version counted any installed hook as a park, and a passthrough read as at rest).

**Prevention.** A settle that a row uses between steps must cover every executor the awaited work passes through, not only the core the row steps. When a stepping loop needs more steps under a delay, the settle misses an executor: add it to the settle, never raise the count or bound the loop by time (`2026-11-05-hold-points-not-timing-in-race-tests.md`). A hold inside an executor counts as at rest only when it parks explicitly. The settle's final read re-reads every executor the pass waited for, not only the ones with a cheap count, and the executor list comes from a grep of the actor's `Task {` sites (#1640: the send drains, the closes outside both cores and the owed command's post window were each missed by a list kept from memory).
