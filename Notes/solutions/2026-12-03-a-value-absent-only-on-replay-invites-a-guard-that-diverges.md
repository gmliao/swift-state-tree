---
title: "A value that is absent only on replay invites a guard-return that makes replay diverge"
module: SwiftStateTree (HandlerServices)
date: 2026-12-03
problem_type: design_trap
component: replay
symptoms:
  - "Replay's state differs from the live run after a handler that fetches a sink"
  - "The divergence starts at a `guard let x = ctx.services.get(X.self) else { return }`"
root_cause: control_flow_depends_on_a_replay_only_nil
resolution_type: documentation
severity: medium
tags:
  - replay
  - determinism
  - services
  - optional
related:
  - "#855"
  - "#1016"
---

# A value that is absent only on replay invites a guard-return that makes replay diverge

## Problem

#855 makes a replaying keeper drop sinks (`LandSinkService`), so a handler's `ctx.services.get(Stats.self)` returns nil on replay and the call `?.note()` does nothing. That is the point: a sink's write isn't repeated. The repository's habit for services is `guard let config = ctx.services.get(Config.self) else { return }`. Written for a sink, that guard returns early on replay only, so every state write, `ctx.random` draw and event after it happens live and not on replay. `if let stats { state.x += 1; stats.note() }` does the same. Nothing the sink returns reaches the state; its presence does.

## Root cause

An API that answers differently in live and in replay mode is safe only while the answer can't steer control flow. An `Optional` steers it whenever the caller branches on it, and `guard let … else { return }` is the idiomatic way to read an optional service.

## Fix

The sink contract (`LandSinkService`'s doc and `docs/core/land-dsl.md`, both languages) says: never branch on whether a sink is present; call it through optional chaining, and keep an `if let` body to the sink's own calls. Review checked that every GameDemo sink call site uses `?.`.

## Prevention

- When a value is present live and absent on replay (or the other way round), say in its API doc that control flow must not depend on it, and give the one safe call shape.
- In review, look for `guard let` / `if let` on such a value with other work in the body or after the guard.
- If a land ever needs a sink's presence to steer behavior, the answer belongs in a resolver output or in the record, not in the services bag.
