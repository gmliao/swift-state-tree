---
title: "An input producer started from a worker's act can submit before the decision's step: start it as the host's commit effect, flushed in the deciding step's segment"
module: SwiftStateTree
date: 2026-12-13
problem_type: bug_class
component: flow-engine-host
symptoms:
  - "a tick handler runs while the initialization is still .startingLoops"
  - "a loop's first .tickDue steps before the .flowStep that ends the phase its start belonged to"
  - "an act's result arrives as a later step than what the act started"
root_cause: producer_start_outside_the_deciding_segment
resolution_type: design_rule
severity: high
tags:
  - flow
  - act
  - loops
  - rule-6
  - rule-7
  - ordering
related:
  - "#1420"
  - "#1426"
  - "#1427"
---

## Problem

On the flow path, F6a-1's initialization started the tick and sync loops in its loops gate's worker act (`worker.act { access.startLoops }`). The act ran on the core's actor and returned. Its result then reached the core as a later `.flowStep`, and only that step ended `.startingLoops`. A loop task the act had started could submit its first `.tickDue` in between, so the tick handler ran before the initialization ended. KCD's `tickRightAfterTheLoopsStart` showed it at #1420's c9bfca2d: `["startLand", "awaitInitialized", "initialize", "flowStep", "tickDue", "flowStep"]`. The drive never had the window: its owner starts the loops and sends `.initializeDone` in one segment.

## Root cause

The start and the decision it belonged to were in different segments. A fenced act runs outside any step. Whatever it starts can submit as soon as the act's segment ends, and the act's own result is one more submit behind it. A first fix posted the act's result as mail inside the act's body (#1426). It narrowed the window but didn't close it. With a synchronous submit in the start's segment, the probe stayed red: a submit outside a segment steps at once, before the post exists.

## Fix

Make the start a commit effect, as rule 6 makes a port call one. The link's apply decides and owes the start to the host. The host emits the start in the committed step (`.startFlowLoops`, after `initializationFlowAfterEntry`'s checks). The owner starts the tasks in that step's flush, which runs inside the step's segment (`drainProducts` in `runSegment`). A submit made while the segment runs is queued (`TurnActor.submit`), so no input the start produces can step before the decision's step ends. Only the host can make the start: `KeeperFlowLoopStart`'s init is `fileprivate` to the machine's file, and a mutant that emits it from the apply doesn't compile.

## Prevention

- Anything that later submits inputs back to the same core (loops, timers, tasks, a transport stream) starts as a commit effect, never in a link body and never in an act (`Notes/design/handler-principles.md`, rules 6 and 7).
- `interimAct` is frozen (#1427). `ActFreezeLintTests` fails on a new call site.
- To test the order, have the start itself send the producer's first input, both from a task and synchronously in its segment. Then check that it steps after the input whose step made the decision.
