---
title: "A loop that writes the model between its requests can't be a flow of the engine: a gate reads the model read-only and links only move forward; use a machine-level request keyed per instance"
module: SwiftStateTreeTransport
date: 2026-12-16
problem_type: gotcha
component: adapter-turn-core
symptoms:
  - "a plan shapes a repeated pop-then-request loop (a drain, a retry, a paced send) as a flow, with a gate back to the pop"
  - "the gate's body can't remove the item it would ask for: it gets the model by value"
root_cause: flow_engine_gates_read_the_model_and_links_never_move_back
resolution_type: design_rule
severity: medium
tags:
  - turn-core
  - flows
  - reentrancy
  - design
related:
  - "#1312"
  - "#954"
---

**Problem.** The plan for #1312 M1 (`Notes/plans/2026-12-14-action-reply-fence.md` §2.2) shaped the inbound drain as a flow: a `pop` link that takes the oldest frame (a model write), a `dispatch` request, and "a gate back to `pop`". The engine can't run that loop.

**Root cause.** Two properties of the flow engine (`Sources/SwiftStateTurns/Flow.swift`, probe P18 in the plan's probe folder):
- a `.gate` body gets the model by value, `(M, borrowing M.Frame, …) -> FlowGateStep<M>`; only `.apply` and `.validate` links get it `inout`. A gate can re-run itself and file a request, but it can't write the model, so it can't pop.
- a record's link index only moves forward (`record.link += 1` at every site, no other write), so no link leads back to an earlier `apply`.

A host can still perform a flow's request under its own effect (`flowEffect` is the host's), so a host-performed dispatch alone was never the problem; the write between requests is.

**Fix.** The drain is a machine-level request chain, as the debug freeze's resume chain is (#1312 M4): a fresh key per drain (`Key.inboundDrain(id)`), whose step pops and files the request (`turn.request(.inboundDispatch(…), for: .inboundDrain(id))`), and whose result input pops again only while the model's queue entry still names that drain; otherwise it ends the key. An end by session removes the entry and leaves the dispatch in flight to find it gone, so no worker is cancelled mid-routing. `AdapterMachine+Inbound.swift`.

**Prevention.** Before shaping work as a flow, check that each model write sits in an `apply` or `validate` link that runs once per instance. A loop with a write per round is a machine-level chain: a fresh key per instance (`Turn.start`'s note: an input of an older instance must not step under a newer one), the write in the result's step, and an identity check (the instance ID in the model) before it. Name the engine property in the plan's probes, so Review checks the premise first.
