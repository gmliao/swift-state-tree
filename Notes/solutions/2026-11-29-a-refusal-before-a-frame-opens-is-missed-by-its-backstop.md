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

Review found port, handler and user-code calls that neither covers, in three places, over two rounds:
- `.syncTurnTicket` and `.syncTurnNow` asked the port's witness (`runsSyncPhaseInTurn(of:)`) in the query's step, before `step(...)` opened the frame;
- `syncDueStep` ran the definition's sync handler inside `withSide`, outside any frame;
- the input drain ran the payloads' own `encode(to:)` (`prepareFallbackRecordBytes`) before the batch's frame (round 2). There the batch's turn applied first, and only the step's own baseline failed the land, after it.

A callback from any of them was refused. The frame that came next read its baseline (`violationsBefore`) after the count had already moved, so it applied nothing. The step went on to bind the requester, run the sync-only turn or apply the batch, and the land stayed live behind a closed gate.

## Root cause

A frame's backstop covers only refusals made after the frame opens. The keeper's own refusal (`noteReentry`) also posts to the failure mailbox, so a refusal outside any frame is still applied at the keeper's next boundary. The facade's refusal posts nothing, so on the core a call outside every frame and every `callOut` left no route to the failure.

## Fix

- The two queries ask their witness through `callOut` inside the query's step (`KeeperModel.syncWitness`): a refused call answers nil or `.skipped` and fails the land there.
- `syncDueStep` applies the backstop right after the sync handler (`applyLateReentryOutsideFrame`), and the step that applies it neither folds nor syncs. A later `.syncDue` still reaches the fold decision before it reads the stored failure.
- The input drain applies it right after the encode, and the batch's turn doesn't run.
- `handle` and `answer` record the count when the step starts, in a local passed to `endOfStep`, which applies any refusal left unapplied before the failure teardown. That catches a site nobody listed; the empty drain's end probe pins it. The baseline is step-local, not model state, so the differential digest doesn't see it.
- One rule for every backstop applied outside a body: it ends a tickless land's turn record after the failure's record, as a body's refused call does.

The keeper and the core differ here, and the difference is stated: on the keeper the fallback encode and the sync handler run at `bodyDepth == 0`, where a guarded entry is allowed; on the core they run during a step, where the facade refuses it.

## Prevention

- A refusal that relies on `callOut` or a backstop instead of a mailbox must list every port call, handler call and other user-code call a step makes (a payload's `encode(to:)` is one), with the wrapping of each: `callOut`, a frame, or a backstop right after the call. Calls before the step's first frame and calls outside any frame are the ones that get missed.
- Keep a baseline at the step's own entry as well as each frame's, so that an unlisted site still fails the land in its step, and pin that baseline with a site only it covers.
- Pin each site with a case where the callback comes from that site's own call, not from a site already inside `callOut`. Assert `reentriesAppliedInCall` for a `callOut` site, or `lateReentriesApplied` for a backstop site.
