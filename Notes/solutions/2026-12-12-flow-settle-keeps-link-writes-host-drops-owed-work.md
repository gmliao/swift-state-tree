---
title: "The flow engine's settle keeps a link body's model writes: after a settled step the host makes none of the port calls a link owed it, but still records the writes that stayed"
module: SwiftStateTurns
date: 2026-12-12
problem_type: bug_class
component: flow-engine-host
symptoms:
  - "a port call, a record or an OnLeave runs after the land failed in the same step"
  - "an initialize record is staged after failLand's terminal entry"
  - "a link's commit was refused by the final check, yet its follow-up work still went out"
root_cause: settle_drops_staging_but_not_link_writes
resolution_type: design_rule
severity: high
tags:
  - flow
  - settle
  - rule-6
  - land-failure
related:
  - "#1413"
  - "#1414"
---

## Problem

Rule 6 keeps port calls out of link bodies: a link that needs one leaves the work owed to the host (a field, a box, a phase), and the host makes the call after the entry, in the same step. On #1413 (the keeper's initialization as a flow) the host's step after the entry made OnInitialize's port calls and staged its record even when the land had failed in that step: by OnInitialize's late backstop (T11), or by a fail-stop that refused the link's commit (Review S1, mac-mini-3's G1 (b), (c)). mac-mini-3's scan found the same class in the join takeover (#1414): a takeover acting after its intake step settled on a failed land.

## Root cause

`settle` (`Sources/SwiftStateTurns/Flow.swift`) drops the step's handoffs and staging, records the failure, releases the holds and marks the instance awaiting its end. It does not undo a link body's writes to the model: the phase it set and the work it owed stay. A host that reads "owed" without checking the step's outcome acts for a decision the engine discarded, after the failure's terminal entry.

## Fix

The host takes owed work after every entry, so nothing stays owed. It reads the entry's outcome right after it (`flows.stepSettled`). A settled step kept its links' writes, so dropping all its owed work would lose the record of state that stayed. A settled step and a committed step on a land that failed after it are treated alike: no port call, and the record of the apply is staged, as the drive staged it (#1413, Codex MF3 and Review's settled-step row). In #1413 this is `initializationFlowAfterEntry` (`KeeperMachine.swift`) and `initializeOwedOutputs` (`LandKeeper.swift`).

## Prevention

- Any host follow-up of a link's owed work checks the step's outcome first, as `Notes/design/handler-principles.md` rule 6 now says.
- Pin it with a row whose land fails in the link's own step (a handler re-entry the backstop catches) and assert the follow-up never runs; check the row goes red with the guard removed. #1413's is KeeperCoreDifferentialTests `initializationLateReentry` on the flow path.
