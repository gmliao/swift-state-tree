---
title: "An unowned actor capture passed as an isolated argument crashes an Asserts toolchain's SIL verifier; capture strongly and clear the hook"
module: SwiftStateTurnsTests
date: 2026-12-08
problem_type: toolchain_trap
component: test-hooks
symptoms:
  - "the Windows job fails with every file of one compile batch \"failed with a nonzero exit code\" and no diagnostic"
  - "the log shows `SIL verification failed: Only any actor types can be isolated` in silgen of a test helper"
  - "Linux and macOS compile the same code"
root_cause: asserts_toolchain_sil_verifier_rejects_unowned_actor_as_isolated_argument
resolution_type: code_fix
severity: low
tags:
  - toolchain
  - windows
  - concurrency
  - isolation
  - test-hooks
related:
  - "#954"
  - "#1118"
---

# An unowned actor capture passed as an isolated argument fails SIL verification

## Problem

A test actor installed a hook on its core that calls back into the actor:

```swift
core.onDeadlineClosedForTesting = { [unowned self] _ in self.noteAct(self.flowAct(seam) {}) }
```

`flowAct` is an actor-isolated method of a `TurnActor` extension. The advisory Windows job, which
installs Swift 6.4.3 with assertions on (`6.4.3+Asserts`), crashed the frontend in silgen of that
helper:

```
SIL verification failed: Only any actor types can be isolated: argType->canBeIsolatedTo() || ...
```

The crash took down the whole compile batch, so the job listed 14 test files as failed with no
diagnostic of their own. The release toolchains on Linux and macOS run no SIL verifier, and built it.

## Root cause

The closure is isolated to the actor because it captures `self`. With `[unowned self]` the
captured value has the type `@sil_unowned FlowProbeActor`, and silgen passes it as the isolated
argument of `flowAct`. The verifier accepts only an actor type there, not its unowned storage
type.

## Fix

A weak capture is no way out: `[weak self]` makes `self` optional, and the closure loses the
actor's isolation ("call to actor-isolated instance method in a synchronous nonisolated context").
So the hook captures the actor strongly, and breaks the core-to-actor cycle by clearing itself
when it fires:

```swift
core.onDeadlineClosedForTesting = { _ in
    self.core.onDeadlineClosedForTesting = nil
    self.noteAct(self.flowAct(seam) {})
}
```

## Prevention

- A hook that the core stores and that calls an isolated method of its actor captures the actor
  strongly and clears itself (one-shot), or is cleared by the test. It isn't `unowned`, and it
  isn't `weak` when the call must stay isolated.
- A Windows failure that lists many files with no diagnostic is a frontend crash: search the job log
  for `SIL verification failed` or `Stack dump`, and find the `While silgen` line that names the
  function.
