---
title: "An early return in a step handler skips its epilogue: a land failed in that step never tears down"
module: SwiftStateTree
date: 2026-12-11
problem_type: bug_class
component: keeper-turn-core
symptoms:
  - "a land fails (waitForFailureForTesting returns true) but its teardown never starts: waitUntilDrainStartedForTesting hangs"
  - "a join row or other end-of-step bookkeeping is left after the step that ended it"
  - "a test harness that settles on the stepped-input hook waits forever after one kind of input"
root_cause: early_return_skips_step_epilogue
resolution_type: architectural_fix
severity: high
tags:
  - keeper
  - turns
  - epilogue
  - teardown
  - defer
  - flow
related:
  - "#1278"
  - "#954"
---

**Problem.** `KeeperMachine.handle` ran one `switch` over the step's input and called `stepEpilogue` after it: `endOfStep` (the failure's teardown, the join rows' prune, the takeover waits' release), the stepped-input hook test harnesses settle on, and the debug mirror. The `.join` case added for `KEEPER_JOIN_PATH=flow` called `joinFlowBegin` and then `return`ed, so a join's begin step skipped the whole epilogue.

**Symptoms.** Nothing failed until a step that ended the land went through that case. A flow join whose begin step settled on a mailbox failure called `failLand`, so the land counted as failed, but `startFailureTeardownIfNeeded` (in `endOfStep`) never ran after it, and no later step came to run it. The land stayed failed with no teardown, its join row stayed, and `waitUntilDrainStartedForTesting` hung. It took a second question in review ("which step runs the end walk?") to find: the first reading blamed the engine's settle rule.

**Root cause.** An epilogue placed after a `switch` runs only if every case falls through. One `return` in one case, added for a new path, silently skips it for that input only. Nothing checks that the epilogue ran, and most steps of that input do nothing the epilogue was needed for.

**Fix.** The epilogue is a `defer` placed right after the only intended early exit (the core's refusal, which runs before any work and does its own hook), so no exit from a case can skip it. The `.join` case also falls through on both paths.

**Prevention.**
- A step's mandatory tail is a `defer` (the try/finally or RAII shape), not a call after the dispatch. The adapter's membership machine names the same class ("a hook that skipped the epilogue left a freed lane behind").
- A test that fails the land inside a new kind of step waits for the land's own teardown, with no outside shutdown call (`waitUntilDrainStartedForTesting`, then `waitUntilDrained`, each hang-bounded). A `forceShutdown` in the test would have run the teardown itself and hidden this.
- The revert check: with the `return` restored, `KeeperJoinFlowTests.postAfterBatchEndReadAppliesAtNextBoundary` is red ("teardown started false, drained false, rows 1").
