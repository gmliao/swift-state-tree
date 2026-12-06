---
title: "A core port re-checks intake closure before applying each new input batch: a drain requested in one step and started later leaves a window"
module: SwiftStateTree
date: 2026-12-06
problem_type: bug_class
component: turn-core
symptoms:
  - "a queued input applied after an empty-room drain was requested"
  - "a tickless stop's shutdown input applied although the timer's drain started first"
  - "shutdownTurnApplied true while the drain is held at its start"
root_cause: drain_request_and_start_split_across_steps
resolution_type: code_fix
severity: medium
tags:
  - turn-core
  - drain
  - reentrancy
  - actor-port
related:
  - "#1090"
  - "#1092"
---

**Problem.** On the turn core a drain is requested in one step (`startDrainIfIdle` sets `drainRequested` and the drain flag, which closes intake) and started in a later one: the owner cancels its loops, takes the `.drainStart` hold, then sends `.drainStart`, whose step drops the pending inputs (`drainAfterTicks` → `dropPendingInputs`). An `.inputDrainDue` already queued stepped in between, and `inputDrainStep` took the next batch without looking at the drain: a queued action, client event, server input or the tickless stop's shutdown item applied after the land had stopped taking input.

**Root cause.** The actor ran the drain's request and start in one task and dropped the inputs at its start under its own holds, so the order looked settled. The port split them across steps, and the check that intake is closed was made only at intake, not where queued inputs are taken.

**Fix.** `inputDrainStep` takes no batch once `drainRequested` is set; it ends as an empty drain does, and the drain's start drops the inputs. Callers still waiting for their input to apply get `.landClosed`; a server input's caller already had its admission answer. Tests: `KeeperCoreDifferentialTests.drainRequestedBeforeTheInputDrainStep` (action, client event) and `ShutdownTurnTests.emptyRoomDrainBeforeTheTurn` (the shutdown item), both failing first.

**Prevention.** When a request and its effect are split across core steps, every step re-checks closure before it applies a new input batch, not only the intake that queued the input. Steps that finish work already applied (a record's handoff, a teardown's completion) still run. A ported test pins the window with a hold at the later step (`.drainStart`) and a step driven inside it.
