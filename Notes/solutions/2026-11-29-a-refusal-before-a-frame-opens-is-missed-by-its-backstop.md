---
title: "A refusal made before a frame opens is missed by that frame's backstop: every port or handler call in a step needs callOut or a step baseline"
module: SwiftStateTree
date: 2026-11-29
problem_type: bug_class
component: land-keeper
symptoms:
  - "a facade entry called back from a port is refused (`reentryViolations` grows) but the land stays live"
  - "the gate is closed, yet the step goes on to bind a requester or run a sync-only turn"
  - "a stale `reentryFailure` is reported by a later, unrelated re-entry"
root_cause: refusal_outside_any_frame_or_callout_baseline
resolution_type: design_rule
severity: high
tags:
  - turns
  - reentrancy
  - sentinel
  - callout
  - backstop
  - facade
related:
  - "#700"
  - "#997"
  - "2026-11-26-a-port-witness-read-through-a-computed-property-bypasses-the-call-out"
---

# A refusal made before a frame opens is missed by that frame's backstop: every port or handler call in a step needs callOut or a step baseline

## Problem

The `LandKeeper` facade on the turn core (#700 K2-2 commit 4d-1) refuses an entry called during a core step (`core.isStepping`). The refusal counts on the sentinel, sets its failure and closes the gate, but it writes no mailbox. It relies on the step to fail the land, in one of two ways:
- the `callOut` around the port call that made the callback sees the count move;
- the frame's backstop (`KeeperTurnFrame.run`'s `lateReentry`) sees it at the frame's end.

Review found port and handler calls that neither covers, in two places:
- `.syncTurnTicket` and `.syncTurnNow` asked the port's witness (`runsSyncPhaseInTurn(of:)`) in the query's step, before `step(...)` opened the frame;
- `syncDueStep` ran the definition's sync handler inside `withSide`, outside any frame.

A callback from either one was refused. The frame that came next read its baseline (`violationsBefore`) after the count had already moved, so it applied nothing. The step went on to bind the requester or run the sync-only turn, and the land stayed live behind a closed gate.

## Root cause

A frame's backstop covers only refusals made after the frame opens. The keeper's own refusal (`noteReentry`) also posts to the failure mailbox, so a refusal outside any frame is still applied at the keeper's next boundary. The facade's refusal posts nothing, so on the core a call outside every frame and every `callOut` left no route to the failure.

## Fix

- The two queries ask their witness through `callOut` inside the query's step (`KeeperModel.syncWitness`): a refused call answers nil or `.skipped` and fails the land there.
- `syncDueStep` applies the backstop right after the sync handler (`applyLateReentryOutsideFrame`), before the sync-only turn reads the failure.
- Each core step records the count when it starts (`stepReentryBaseline`, in `handle` and `answer`), and `endOfStep` applies any refusal left unapplied before the failure teardown. That catches a site nobody listed.

## Prevention

- A refusal that relies on `callOut` or a backstop instead of a mailbox must list every port and handler call a step makes, with the wrapping of each: `callOut`, a frame, or a backstop right after the call. Calls before the step's first frame and calls outside any frame are the ones that get missed.
- Keep a baseline at the step's own entry as well as each frame's, so that an unlisted site still fails the land in its step.
- Pin each site with a case where the callback comes from that site's own call, not from a site already inside `callOut`. Assert `reentriesAppliedInCall` for a `callOut` site, or `lateReentriesApplied` for a backstop site.
