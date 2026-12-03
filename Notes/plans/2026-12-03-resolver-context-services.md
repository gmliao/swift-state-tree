# Close the ResolverContext bypass of a handler's service markers (#1019)

Status: rev 1. Depends on #1016 (#855), which adds `HandlerServices` and `LandContext.allServices`.

## Problem

After #855 a handler's `ctx.services` fetches only `PureLandService` and `LandSinkService` types. `ResolverContext` has a public `init(landContext:actionPayload:eventPayload:currentState:)` that copies `landContext.allServices`, the full bag, into its public `services: LandServices`. So a handler can write:

```swift
let all = ResolverContext(landContext: ctx, currentState: state).services
all.get(Clock.self)?.now()   // an unmarked service, from inside a handler
```

That has to be spelled on purpose, but it is a hole in the rule.

## Callers of the public init

- `LandKeeper.swift`: `makeResolverContext` and three direct builds (the join, leave and server-input resolver paths). Same module.
- `Tests/SwiftStateTreeTests`: `InitializeResolversPreCancelTests`, `ResolverDeadlineSettledResultTests`, `ResolverValueTests`, and four sites in `ResolverFeasibilityTests`. All `@testable import`.
- `Examples/GameDemo/Tests/DeterministicTests.swift:72`: builds one to call `UserLevelResolver.resolve(ctx:)` directly. A separate package, so this is the public use: a client unit-testing a resolver.

## Options

| Option | Closes the hole | GameDemo's resolver test | Public API |
|---|---|---|---|
| A. `package init(landContext:…)`, plus a public field-by-field init for tests | yes | moves to the new init | source break for outside callers of `init(landContext:)` |
| B. Keep `init(landContext:…)`, add a required `services: LandServices` | yes: a handler passes only a bag it built itself, since `allServices` is `package` | adds `services: LandServices()` | source break: the old call fails with "missing argument for parameter 'services'" |
| C. Document it as a typed guard, not a sandbox | no | unchanged | none |

**Pick: B.** It is one signature change, and a test still builds a context from a `LandContext` it made, naming the bag. A handler can pass only services it constructs itself, which it could already create without any context. The keeper's builds move to a `package` init that keeps reading `allServices`.

## Nits folded in

1. **An observer's CanJoin resolvers on a replaying keeper** get the sink-filtered context (the resolver context is built from the context the merge filtered). One line in `land-dsl.md` (EN and zh-TW): on a replaying keeper, a resolver sees no sinks either.
2. **`Mirror(reflecting: ctx.services)` shows the stored bag.** One sentence in `HandlerServices`' doc and in `land-dsl.md`: the markers are a typed guard, not a sandbox.
3. **`Examples/GameDemo/README.md:223`** lists RNG under `ctx.services`; it's `ctx.random`.
4. **Pre-existing:** on headless replay, a per-player pure service comes from the keeper's current player table, not the record. One line in `reevaluation.md` (EN and zh-TW): values specific to a player come from recorded resolver outputs.

## Steps

1. Failing-first: a must-not-compile snippet `resolver-context-from-handler.swift`: a handler building `ResolverContext(landContext: ctx, currentState: state)`. It compiles at main, and after the change fails with "missing argument for parameter 'services'".
2. `ResolverContext`: the public init gains `services: LandServices`; a `package init(landContext:actionPayload:eventPayload:currentState:)` keeps the old body for the keeper.
3. Tests: in-package call sites keep the package init (no change). GameDemo's test adds `services: LandServices()`.
4. Docs: the nits above, EN and zh-TW.
5. Mutant m1: the public init reads `landContext.allServices` instead of its `services` argument. The snippet still fails for the missing argument, so add a runtime test: a context built with `services: LandServices()` from a `LandContext` whose bag holds a service returns nil for it.

## Probes

The snippet prelude's land isn't needed: a function taking a `LandContext` is the handler's view. `swiftc -typecheck` against a debug build of the library:

```swift
import SwiftStateTree

struct Unmarked: Sendable {}

func handlerBody(ctx: LandContext, state: any StateNodeProtocol) -> Unmarked? {
    ResolverContext(landContext: ctx, currentState: state).services.get(Unmarked.self)
}
```

- P1, at #1016's head: exit 0, no diagnostic. The bypass compiles.
- P2, a `package` init isn't visible from `Examples/GameDemo`: not run; the language guarantees it, and it is why B is picked over A.
- P3, with B applied: `error: missing argument for parameter 'services' in call`. The snippet `resolver-context-from-handler.swift` expects that text.
