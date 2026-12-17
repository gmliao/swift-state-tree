---
title: "An await inside a link worker bypasses the phase split: only sanctioned ports and frozen interim sites"
module: SwiftStateTurns
date: 2026-12-17
problem_type: bug_class
component: flow-engine
symptoms:
  - "a link's worker awaits some actor or service, and what it learns reaches the decision through that await instead of the link's input"
  - "a worker awaits, then acts on host state (`interimAct`) with what it read before the await"
root_cause: arbitrary_await_in_a_link_worker_reads_or_changes_state_outside_the_phase_split
resolution_type: design_rule
severity: medium
tags:
  - rule-6
  - phase-split
  - flow-engine
  - reentrancy
  - lint
related:
  - "#1616"
  - "#546"
  - "#1427"
---

# An await inside a link worker bypasses the phase split

## Problem

A flow link's worker (the `run:` closure of `.prepare`, `.gate` or `.step`) runs off the turn, so it may await. Nothing stopped a worker from awaiting an arbitrary actor or service: what that await returned reached the decision without passing through the link's input, and the adapter's workers awaited and then acted on host state (`interimAct`, #1427).

## Root cause

Rule 6 (`Notes/design/handler-principles.md`) splits a flow into phases: what a resolver or a request settles reaches the decision through its context or its input, never through an await inside a link (the maintainer's decision on #546, issuecomment-7802691241; #1616). A free-form await inside a worker is a second channel into the decision that no seam, fence or replay sees.

## Fix

`LinkWorkerAwaitLintTests` (SwiftSyntax) finds every link worker in `Sources/` and every await inside it, including `for await`, `async let` and awaits in nested closures. Each await must be one of two kinds:
- **Sanctioned**, keyed by callee and permanent. This is a framework port or resolver whose result comes back as the worker's result: the keeper join's and leave's resolvers, the drain's handler resolvers, and the teardown's ports. #1616 later describes each of these as a request. A test hold point (`holds.at`: no state, no effect, a no-op outside tests) is sanctioned too.
- **Interim**, frozen per site by (file, link label, callee), with its issue and the B3-1c PR that removes it. These are the adapter's `interimAct`, `mapSession`, `unregisterSession` and `keeperLeave` calls, which #546 B3-1c PRs 2–5 empty.

The interim list uses `==` semantics, as `ActFreezeLint` does: a new await fails, and so does a stale entry. A worker passed by name outside the engine fails too, because the lint can't read its awaits.

## Prevention

- A new worker awaits only a sanctioned callee.
- A result the decision needs is the worker's result, and the decision reads it from its input.
- Work after the decision is an owed effect that the host runs after the commit.
- To add a sanctioned callee, say in the list why its result comes back as input.
- Never add an interim site without its issue and its removing change.
