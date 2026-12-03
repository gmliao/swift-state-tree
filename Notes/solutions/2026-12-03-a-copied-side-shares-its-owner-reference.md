---
title: "A turn side copied for a second owner keeps the first owner's references: its failure stages the wrong teardown, and the transport cycle never breaks"
module: SwiftStateTree
date: 2026-12-03
problem_type: bug_class
component: keeper-core-cutover
symptoms:
  - "A keeper built on the core path is never released after a failed initialization, though its transport was detached"
  - "The core's side shows the released stand-in, yet the keeper still holds the live transport in its own fields"
  - "A drain handle's task holds the keeper after `waitUntilDrained` returned"
root_cause: value_copy_shares_reference_boxes_with_its_source
resolution_type: design_rule
severity: high
tags:
  - keeper
  - turns
  - retain-cycle
  - transport
  - value-copy
  - cutover
related:
  - "#700"
  - "#1017"
  - "#346"
---

## Problem

The 4d-5 cutover has a live keeper build its turn core in its init. The first version gave the core a copy of the keeper's own `KeeperTurnSide` (`KeeperSideStore(side: turnSide)`). `KeeperTurnSide` is a struct, but several of its fields are reference boxes: `keeperReference`, `sharedDrainHandle`, `sharedAttachedGate` and others. A copy shares every one of them with its source.

## Root cause

Two references in the copy still pointed at the first owner:

1. **`keeperReference`.** When the core's step failed the land, `markFailed` staged the teardown through `side.keeperReference.keeper`, which was the keeper. It started the keeper's actor-path `runFailureTeardown` in a task stored in the shared drain handle, and that task held the keeper.
2. **The attached transport.** The copy moved it to the core, but the keeper kept its own `transport` and `turnSide.attachedTransport`. The core's drain detached only its own side's copy (M10). The adapter holds its keeper (`TransportAdapter.keeper`), so keeper → transport → keeper stayed a cycle (#346's shape).

Clearing the keeper's copy afterwards brought a third problem. `attachedTransport`'s `didSet` writes `sharedAttachedGate.port`, and the gate is shared, so clearing the keeper's field cleared the core's gate as well. The next step tripped the debug check that the gate and the attached transport agree.

## Fix

Build the second owner's side fresh, as the differential's twin does (`coreTwinForTesting`):

- **New:** a new `KeeperReference`, so no keeper teardown is staged, plus its own drain handle and its own gate box.
- **Shared on purpose:** only the boxes the keeper's nonisolated reads answer from. These are the drain flag, the failure mailbox, the bound requester, the output counters and the abandonment counter.
- **The transport:** it moves to the new side, and the keeper holds none.

The release cases in `KeeperCorePathTests` attach a transport that holds its keeper, then check that both are released after `forceShutdown` and after a failed initialization, on both paths. The failed-initialization case was red until both references were gone. A companion case shows that the cycle does hold without a drain, so the release cases can see a leak.

## Prevention

- Never hand a second owner a copy of a struct that carries reference boxes. Build it from its initializer, and list each box it shares with the reason.
- A field whose `didSet` writes a shared box can't be cleared on one copy alone.
- Any change that moves an attached transport between owners gets a release case: a transport that holds its owner, a weak reference to both, and an exit (drain, failed initialization) after which both must be nil.
