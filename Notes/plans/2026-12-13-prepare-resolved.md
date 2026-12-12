# A request link's prepare that has resolved its value in the turn (#1424)

Rev 1: rev 0 GO (Q1 agreed), with Review's should and nits folded in (§5, P2). Base: main 358a4f14 (#1423 merged).

## 1. The problem

A `.prepare` link files a request, and its worker runs its resolvers. Some links have no resolvers at all, yet still file the request:
- **The join's `resolve` link** (`KeeperJoinFlow.swift`, `.prepare("resolve", …, runsIn: .inputTurn)`) on a land whose CanJoin and OnJoin declare no resolvers. This is every join to such a land.
- **The drain's `onDestroyWhenEmpty` and `onFinalize` links**, when the handler is declared with no resolvers.

For each such link, the worker's run is a hop with no work: one `flowStep` core step to bring back an empty result. Probe P1 measures it for the join: one `flowStep` per join on a land with no join resolvers, with or without OnJoin. Probe P2 measures it for the drain: a stop of a land whose OnDestroyWhenEmpty and OnFinalize are declared with no resolvers takes three `flowStep`s (the two handlers and the notify), and both handlers run.

#1423 (`passingOn`) doesn't cover these links. `.passOn` skips the link's validate and apply. Here they must run: the join's validate is CanJoin and the system-player check, and the drain's apply runs the handler.

## 2. The shape

A second frame-free decision next to `passingOn`, made in the turn.

```swift
.prepare("resolve", resolving: KeeperJoinResolved.self, yields: KeeperJoinDecidedValue.self, runsIn: .inputTurn,
         resolvedInTurn: { m, gated in m.joinResolvedWithoutResolvers(behavior, gated.value) }) { m, frame, gated in
    …  // the request, as today
} run: { … } validate: { … } apply: { … }
```

- `resolvedInTurn: (M, Carried) -> Resolved?` returns the link's resolved value when there is nothing to ask, and nil when the link asks.
- It takes the model and the carried value, and no frame. This is #1423's rule: replay makes the same decision from the same inputs, and the decision has no record entry of its own.
- Order in the link: `passingOn` first (skip the whole link), then `resolvedInTurn` (skip only the request), then `prepare` (the request).
- The engine gets a third filing: `FlowFiling.resolved(any FlowValue)`. The builder erases it in `skippableLink`, as it does for `.passOn`.

What the engine does with `.resolved(value)` depends on where the link's decision runs (`runsIn`), so that the decision runs exactly where a worker's result would have brought it:
- **`.completion`:** the decision (`decide`, validate then apply) runs in this entry. A refusal goes to `refuse`, as a result's refusal does. On accept, `record.link += 1` and the loop goes on.
- **`.inputTurn`:** the value is set as `record.value` and appended as the land's input (`staging.inputTurns`, `flows.nextInputTurn`), as the result path does today. No worker runs. The decision still runs in the land's input turn (`flowInputTurn`), so the join keeps its place in the land's input order and its record number (`flowAppendInputTurn`; OnJoin's input is recorded by number, and replay reads it there). The issue's "validate and apply in the same entry" holds for `.completion` links. An `.inputTurn` link keeps its ordered turn by design. (Q1, agreed by Review on rev 0.)

Before the decision, the engine checks the resolved value's type against the link's `decision.input` (`mismatch`), as the result path does. A builder-made link can't fail it, because `resolvedInTurn` is typed `Resolved?`. Only a hand-built link can.

## 3. How it composes

- **Seams.** The result path runs `seamExit(.result)` before the decision: the generation, the caller's cancel flag, the drain, and the land failure. On the `.completion` path, the decision runs in the same segment as the link's prepare. The loop has already checked the generation before the link, so no turn input, supersede or drain can land in between. A caller's cancel flag set in that gap is read at the next seam (the commit's), which is the same as a cancel arriving a moment later. On the `.inputTurn` path, `flowInputTurn` runs its own `seamExit(.inputTurn)`, unchanged.
- **Acquires and holds.** A `.prepare` link declares no `supersedes` or `acquires`, and `decide` is called with nil for both, as on the result path. The holds that earlier links acquired (the join intake's `reservation`) stay held and are released on the instance's exit, as now.
- **The deadline.** No request means no deadline. The request's deadline bounds only the worker, and there is no worker.
- **The commit link.** `.resolved` on the commit link stops the process by name, as `.passOn` does (#1423). The builder refuses it, by not offering `resolvedInTurn` on the committing overloads. The maintainer's decision (2026-12-12) is that the commit-link case waits until a need appears. With this plan, the join's commit is link 3 and the resolve link is link 2, so `commitStepStart` is unchanged: `.resolved` moves the resolve link's decision earlier on `.completion` links only, and the join's link is `.inputTurn`.
- **Determinism.** The decision reads the model, the carried value and the behavior's fixed fields. For the join, that is `behavior.ops.canJoinResolverExecutors` and `onJoinResolverExecutors`, both empty. For the drain, it is `behavior.ops.onDestroyWhenEmptyResolverExecutors` empty, or `onFinalizeEntry`'s `declaration == nil`. An OnFinalize whose prepare is declared but builds no resolvers this time still files its request: that decision needs the context, which is in the frame.

## 4. The adopters

- **The join's `resolve` link:** `resolvedInTurn` returns `KeeperJoinResolved(admitted:, outputs: [:])` when neither CanJoin nor OnJoin declares a resolver.
  - The link's prepare doesn't park resolver inputs on that path. The join row then holds no inputs, and `pruneJoinRows` removes it when the attempt ends: it keeps a row only while `resolverInputs != nil` (P1: `joinRows=0` after the join today; the new row checks it on the new path).
  - The run's `takeResolverInputs(...) == .ended` branch (the join ended before its run) isn't reached on this path. Its job, nothing waiting for a result, is done by the seam check at the input turn.
- **The drain's `onDestroyWhenEmpty` and `onFinalize`:** `resolvedInTurn` returns `KeeperDrainHandlerResolved(progress:, outputs: [:], failure: nil)` when the handler declares no resolvers. Its `apply` runs the handler in this entry, as the result would have. `drainFlowHandlerAsk`'s teardown-random check (a `fatalError`) isn't reached on this path. The apply reads `side.teardownRandom` too, but returns the progress without running the handler when it's missing (`drainFlowApplyHandler`'s `guard let random … else { return resolved.progress }`), so on the new path a missing random would skip the handler silently. The adopter commit moves the `fatalError` into the apply, so both paths keep it.
- **The adapter's links** are #546 B3's (the maintainer's decision); they are not touched here.

## 5. Tests

Red first, on main, then green:
- **R1 (`SwiftStateTurnsTests`, `FlowPrepareResolvedTests`):** a `.completion` link with `resolvedInTurn` files no request (`flows.nextFiling == 0`), runs no worker, and runs its validate and apply in the same entry. A refusing validate ends the instance with `onFailure` in that entry.
- **R2:** an `.inputTurn` link with `resolvedInTurn` files no request and appends one input turn in the same entry. Its decision runs in the input turn: the decision isn't run before the land's input drain.
- **R3:** a link with both closures: `passingOn` wins when both return a value.
- **R4 (`SwiftStateTreeTestingTests`):** a join on a land with no join resolvers takes no `flowStep` (P1 counts one today), with and without OnJoin, and `joinRowCount == 0` after. The record is compared against the same land before the change: the row's record entries (OnJoin's input, its number and order) are a literal captured on main, and the red-first commit holds that half green on main. (Review's nit on rev 0: not a land whose CanJoin has a resolver.)
- **R5:** a stop of a land with OnDestroyWhenEmpty and OnFinalize declared without resolvers takes one `flowStep`, the notify's (P2's baseline on main: three). Both handlers ran, in order. A plain keeper, because the harness refuses `DestroyWhenEmpty`.
- **R7 (seam):** a resolver-less join whose attempt ends before its input turn (its session leaves while the input turn is queued behind a held land input): the join answers as today's (refused, superseded), OnJoin doesn't run, and no player is added. This is `flowInputTurn`'s `seamExit(.inputTurn)` on the new path.
- **R6 (cloud, exit test):** a hand-built commit link whose filing is `.resolved` stops the process with the link's name.

Mutants (spec JSON in the PR body):
- **U1:** the engine treats `.resolved` as `.passOn`: R1 (validate not run) and R5 (handlers not run) go red.
- **U2:** `.inputTurn` runs the decision in the entry instead of appending: R2 and R4's record row go red.
- **U3:** the join's `resolvedInTurn` ignores OnJoin's resolvers: the existing OnJoin-resolver rows go red (`KeeperJoinFlowTests`).
- **U4:** the drain's check reads the declaration the wrong way: R5 and the destroy-resolver rows go red.
- **U5:** the commit-link refusal is removed: R6 (cloud).
- **U6:** the adopter commit's move of the teardown-random `fatalError` into the drain apply is reverted (the apply's silent `guard let random … else { return resolved.progress }` kept): a debug exit row that removes the random before the resolved handler link goes red (cloud, with R6).

## Probes

- `Notes/plans/probes/2026-12-13-prepare-resolved/P1-join-without-resolvers.md`: a join on a land with no join resolvers takes one `flowStep` today, with and without OnJoin, and leaves `joinRowCount == 0` (`.out` next to it).
- `Notes/plans/probes/2026-12-13-prepare-resolved/P2-drain-without-resolvers.md` (rev 1, Review's should): a stop of a land with OnDestroyWhenEmpty and OnFinalize declared without resolvers takes three `flowStep`s on main, and both handlers run. Its `emptyTimeout` case didn't drain within the probe's bound and gives no baseline.

## Pull requests

One pull request for #1424: the engine's `.resolved` filing and the builder's `resolvedInTurn` (one commit), the red rows (one commit), and the two adopters (one commit). It is one area, and the adopters are the filing's only users.

## Questions for Review

- **Q1:** agreed on rev 0 (§2).
- **Q2:** the name: `resolvedInTurn`, next to `passingOn`.
