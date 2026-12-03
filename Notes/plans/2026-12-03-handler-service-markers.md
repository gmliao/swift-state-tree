# Restrict a handler's services to pure and sink services (#855)

Rev 2, plan for review. No code until Review's GO. Line numbers are at main 885aca4b. Rev 2 answers Review's round on rev 1 (one must-fix, four shoulds, one nit), listed in § Rev 2: what changed.

## Goal

A handler's `ctx.services` fetches only two kinds of service. Fetching anything else doesn't compile:
- `PureLandService`: the same inputs always give the same answer, synchronously and without blocking;
- `LandSinkService`: write-only, so nothing it returns reaches state.

This is the issue's "Done when":
- a must-not-compile snippet pins the refusal;
- the demo lands compile with their services marked;
- the docs state the rule in both languages.

Naming is decided (maintainer, 2026-11-25, on #855): `ReadOnlyLandService` is renamed `PureLandService`, and the sink marker is `LandSinkService`. The docs give the test: would a live run and a replay days later get the same answer?

## Prior work consulted

- `Notes/solutions/2026-11-25-a-handler-replay-does-not-repeat-must-not-move-replayed-state.md`: state that replay reproduces is written only by handlers that replay repeats. A sink obeys that, because nothing it returns reaches state.
- #586 (`ValidateContext`), the restriction this extends.
- The K2 plan, §5 K2-Q1, `Notes/plans/2026-11-25-k2-cut-over-onto-the-turn-core.md`:
  - option (b) there is this issue;
  - its survey of the three kinds (constant reads, sinks, external I/O) is the classification used below.
- The #769 plan, `Notes/plans/2026-11-24-resolvers-as-values.md` (§3.1 and §4, lines 77 and 303): it deletes `ContextResolver` and `ResolverContext`. So the issue's bullet on moving the remaining `ContextResolver` uses belongs to #769, not here (D6).
- The `PlainDataCheck` fallback, in `Sources/SwiftStateTurns/PlainData.swift:35-38`: an `@available(*, unavailable, message:)` unconstrained overload that is chosen only when the constrained one doesn't apply. P1 reuses it for the error message.

## Today

**The service API.** `LandServices` (`Land/Types.swift:121`) is a bag keyed by `ObjectIdentifier(type)`:
- `register(_:as:)`;
- `get<Service: Sendable>(_:) -> Service?`;
- `merge`, `merging`, and the internal `removing`.

The keeper builds one `LandContext` per handler call (`LandKeeper.swift:5400`, the only construction in `Sources`). Its `services` is `public let services: LandServices` (`Land/LandContext.swift:80`). Every handler gets this `LandContext`:
- actions, client events and server inputs;
- `Tick`, `OnJoin`, `OnLeave` and `CanJoin`;
- `OnInitialize`, `OnFinalize` and `OnDestroyWhenEmpty`;
- the sync handler;
- `AfterFinalize`.

The closure types are in `Land/LandDefinition.swift:105-199` and `Land/LandDSL.swift`. Only `AfterFinalize` is async (`LandDefinition.swift:199`). It runs after the land's last turn, not in a step.

**validate's restriction** (#586, `Land/ValidateContext.swift`):
- the marker `public protocol ReadOnlyLandService: Sendable {}` (`:13`);
- the view `ReadOnlyLandServices` (`:21-32`), whose only member is `get<Service: ReadOnlyLandService>`;
- `ValidateContext.services` returns that view (`:68`).

`ValidateContext` wraps a `LandContext`, so the restriction is a type over the same bag.

**Who reads the full bag internally:**
- `LandContext.random`, which gets `DeterministicRngService` (`LandContext.swift:206`);
- `ResolverContext.init`, which copies `landContext.services` (`Resolver/ResolverContext.swift:93`).

Resolvers run outside the step and keep the full bag.

## Decisions

### D1. The handler's view: `HandlerServices`, two constrained overloads and one unavailable fallback; a service is pure or a sink, never both

`LandContext.services` becomes a view, as `ValidateContext.services` already is:

```swift
public protocol PureLandService: Sendable {}   // renamed from ReadOnlyLandService
public protocol LandSinkService: Sendable {}

public struct HandlerServices: Sendable {
    public func get<S: PureLandService>(_ type: S.Type) -> S?
    public func get<S: LandSinkService>(_ type: S.Type) -> S?
    @available(*, unavailable, message: "a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver")
    public func get<S>(_ type: S.Type) -> S?
}

public struct LandContext {
    package let allServices: LandServices         // was `public let services`
    public var services: HandlerServices { … }
}
```

Why this shape (P1, P3):
- **A service is pure or a sink, never both** (Review MF1, Main's pick (b)). A handler's fetch of a type with both markers doesn't compile: the two constrained overloads are equally good, so the call is ambiguous (P1 NOBOTH, `error: ambiguous use of 'get'`).
  - Rev 1 had a third overload for that type. Review's fix was to make it `@available(*, unavailable, message: "a service is either pure or a sink; split it into two")`, so its message would show. P3 shows that it doesn't: an unavailable overload drops out of ranking, and the error stays "ambiguous use of 'get'" with the note "found this candidate in module 'Land'".
  - So rev 2 has no third overload. The refusal is the compiler's own, and both markers' docs say "never both; split the service in two". A must-not-compile snippet pins the message.
- **validate can't refuse it at compile time.** In validate's view, the one `get<S: PureLandService>` takes a type with both markers, with or without an unavailable both-markers overload (P3: both variants compile). D3 handles that case on replay.
- Without the fallback, the error names only one candidate: "candidate requires that 'Clock' conform to 'PureLandService'". A sink author is pointed at the wrong marker.
- With the fallback, all three refusal cases print the decision's own message:
  - an unmarked type;
  - an existential `(any P).self`, even where `P` refines `PureLandService`, as in validate today;
  - a generic `S: Sendable` forwarded by a helper.
- Rejected, a parent marker (`_LandStepService`, refined by both; variant PARENT). It compiles the good cases, but its error names the underscored parent: "instance method 'get' requires that 'Clock' conform to '_LandStepService'".

The view's name is `HandlerServices` (Main's pick, question 3). Validate's view is renamed `PureLandServices`.

**`ValidateContext` keeps pure-only.** Its view is renamed `PureLandServices`, with the same single `get`. validate decides whether an input may happen, so a write has no place there. A sink call from validate would also repeat for a refused input.

**The rename.** `ReadOnlyLandService` and `ReadOnlyLandServices` become `@available(*, unavailable, renamed: "PureLandService")` aliases, which give a fix-it (P1 `bad-oldname`: "'ReadOnlyLandService' has been renamed to 'PureLandService'"). There are no external users. The aliases can be deleted at the next major version.

### D2. Library code keeps the full bag through `package` access

`allServices` is `package`, so the framework's own modules reach the whole bag, and a land in another package can't (P1 `bad-package`: "'allServices' is inaccessible due to 'package' protection level"). Every library site that would break uses it, each with a comment naming the issue that removes the exception:

| Site | Reads | Why it isn't marked | Ends with |
|---|---|---|---|
| `ReevaluationMonitorLand.swift:29`, `:93-94`, `:103-104`, `:121`, `:128` | `ReevaluationRunnerService` (a class with mutable run state), `ReevaluationMonitorRun` | The monitor's tick reads the runner's results, the exception CLAUDE.md already names | #387 (server-originated turn inputs) |
| `GenericReplayLand.swift:69`, `:113` | `ReevaluationRunnerService`, `ReevaluationReplayPolicyService` | The replay land's tick pops the runner's results | #612 deletes the land |
| `ReevaluationRecordSaver.swift:75` (`saveOnShutdown(ctx:)`, called from `AfterFinalize`) | `ReevaluationRecorderService` | It saves a file after the last turn | stays (D4) |
| `ResolverContext.swift:93` | the whole bag | Resolvers run outside the step and keep every service | #769 deletes `ResolverContext` |
| `LandContext.swift:206` (`random`) | `DeterministicRngService` | Internal | stays |

### D3. A sink never runs on replay

On replay, a sink's call is skipped, not repeated.

**Where the filter goes** (Review, should 1). It goes where a context's services are merged, `makeContext` (`LandKeeper.swift:5393-5394`):
```swift
let resolvedServices = behavior.services.merging(baseServices).merging(playerServices ?? LandServices())
    .removing(DeterministicRngService.self)
```
That merge holds the land's services, an override and the player's join services, and the RNG service is removed there too (the comment at `:5390`). On a re-evaluation keeper (`behavior.config.mode == .reevaluation`), the merged bag also drops every sink: `.removingSinks()`, a new internal method on `LandServices`. A sink registered with a player's join services is dropped too. The keeper's init (`:1182`) isn't enough on its own, because it never sees those services.

**Which services are dropped.** A service that is a `LandSinkService` and not a `PureLandService`.
- A type with both markers can't be fetched by a handler (D1). validate can fetch it as pure (P3), so it stays on replay, and a validate that read it reads the same value. Dropping it would make validate's replay read nil where the live run read a value, which is Review's MF1.
- Its sink side would then repeat on replay, if validate called it. That is the cost of breaking "never both", which the docs state. It doesn't move state.

`get` then returns nil for a dropped sink, and a handler's `?.note()` does nothing.

- P2 shows that the bag can be filtered by protocol. In rev 2 the filter is `value is any LandSinkService && !(value is any PureLandService)`; P2's filter dropped the both-markers type, and rev 2 keeps it.
- Today the demo avoids this by hand: GameServer registers `HeroDefenseStatsRecorder` on live lands only (`Examples/GameDemo/Sources/GameServer/main.swift:295`). D3 makes it the framework's rule.
- **Fit with #612.** #612 S2 deletes `LandMode` and the `.reevaluation` keeper (§4). The filter's condition then becomes "this keeper replays", wherever `ReplayRun`'s keeper builds its contexts. That is one line, and #612's S2 PR lists it with the mode branches it maps. Q4 is answered: the filter is in this PR (Main).
- **The sink contract** (Review, should 2), in `LandSinkService`'s doc:
  - a sink's methods are synchronous and don't block;
  - they enqueue, and the I/O happens elsewhere (a task, a writer thread), never in the handler's step;
  - nothing they return reaches state;
  - they never call back into the land.

  The demo's sinks already work this way: `InputProbe` and `TickProbe` take a lock and count, and `HeroDefenseStatsRecorder` writes from its own queue. The implementation PR checks each one against the contract and says so.
- Rejected: a replay-aware sink protocol (`func note(replaying: Bool)`). It adds API for a case no sink in the repository needs.

### D4. `AfterFinalize` gets the same view

`AfterFinalize` runs outside the step, so the restriction isn't needed there. Its closure takes the same `LandContext`, though, and splitting the type would break every `AfterFinalize` body (three in `Examples/Demo` and `Examples/GameDemo`, and the drain tests at `Tests/SwiftStateTreeTests/StepScopeTests.swift:172` and `InitAndDrainSegmentTests.swift:146`, `:174`). Those bodies also use `emitEvent`, `requestSyncNow` and `random`, which a new type would have to carry.

Decided (Review, Q2): keep one `LandContext`, and give `AfterFinalize` the restricted view too.
- A land author's finalize-time I/O (a save, a flush) marks its service `LandSinkService`. A save at finalize is write-only, which is what the sink contract says.
- The framework's own saver reads `allServices` (D2). HeroDefenseLand's `AfterFinalize` calls `saveOnShutdown(ctx:)` (`HeroDefenseLand.swift:203`) and is unchanged.
- The rejected choice was an `AfterFinalizeContext` with the full bag.

### D5. Where the restriction lives after K2: on `LandContext`, not in the core

After K2-2, handlers run inside the core's steps, but they still get a `LandContext`. In the K2 plan (§4.4 Outputs, "The scoped emitter"), each handler call gets a per-step scope, and `LandContext`'s three output closures capture that scope. The core's own context is the keeper's machinery and isn't what a handler sees. So:
- #855 changes `LandContext.services`' type and nothing in `SwiftStateTurns`;
- whether `LandContext` is built in the keeper today (`LandKeeper.swift:5400`) or in `LiveLandTurns`/the model after 4d-5, the view is the same.

Overlap with K2:
- K2-2 PR 2 (#1004) and the 4d-x PRs touch `LandContext.swift`'s closures. #855 touches its `services` property and the init's stored field. These are textual neighbours, so a rebase is all that's needed.
- **K2-2's doc task** (K2-2 plan, "5. The K2-Q1 docs": `LandContext.services`' `///` doc and `docs/core/land-dsl.md`'s rule) hasn't landed (main's `LandContext.swift:76-80` still says "database, metrics, or logging"). If #855 lands first, it writes that doc with the types, and K2-2's task shrinks to a link. If K2-2 lands first, #855 rewrites the paragraph. Either order works. Main schedules it.

Fit with #857 (the in-turn call-graph lint): #857's entry points are the same handler bodies. A marked service's methods are where the lint's walk stops at a trust boundary, because the marker is a promise the compiler can't check. The lint can still report a deny-listed call inside a `PureLandService`'s implementation. Nothing here blocks #857, and #857 needs nothing from #855 beyond the marker names.

Fit with #854: the determinism helper catches what a marker can't, such as a pure-marked service that isn't pure. Its docs link this rule.

### D6. Out of scope

- Moving `UserLevelResolver` and `ResolverTestLand`'s resolvers off `ContextResolver`: #769 deletes `ContextResolver` (resolvers-as-values plan §3.1 and §4). Resolvers run outside the step, so this issue doesn't touch them.
- Checking that a marked service really is pure or write-only. The markers are trust contracts, like `ReadOnlyLandService` today. #854 and #857 are the checks.

## Source-break scope

There are no external users. Every site in the repository that changes:

**Sources (library):**
- `Land/ValidateContext.swift`: the rename and the aliases. It keeps a single `get`.
- `Land/LandContext.swift`: `services` → `allServices` (package) plus the public view, the view type and the doc.
- `Land/LandContext.swift:206`: `random` reads `allServices`.
- `Resolver/ResolverContext.swift:93`: reads `landContext.allServices`.
- `Runtime/LandKeeper.swift:1181`: D3's sink filter on a re-evaluation keeper.
- `SwiftStateTreeReevaluationMonitor`: `ReevaluationMonitorLand.swift` (7 sites), `GenericReplayLand.swift` (2) and `ReevaluationRecordSaver.swift` (1) read `allServices` (D2).

**Examples (each type gains a marker; no call site changes):**

| Type | Marker | Read at |
|---|---|---|
| `GameConfigProviderService` (`GameContent/Config/GameConfigProvider.swift:45`) | `PureLandService` | `HeroDefenseLand.swift:38`, `:216`, `:380`, `:437`, `:477`; `CombatSystem.swift:13`, `:22`, `:32`, `:153`, `:162`, `:172`; `MonsterSystem.swift:13`, `:37`, `:87`; `MovementSystem.swift:39`, `:104`; `TurretSystem.swift:16` |
| `HeroDefenseStatsRecorder` (`HeroDefenseStats.swift:45`) | `LandSinkService` | `HeroDefenseLand.swift:176` |
| `InputProbe` (`InputProbe.swift:15`) | `LandSinkService` | `HeroDefenseLand.swift:279`; `VisibilityTestLand.swift:485`, `:533` |
| `TickProbe` (`TickProbe.swift:95`) | `LandSinkService` (it reads `ContinuousClock`, but only into its recorder, never into state) | `ResolverTestLand.swift:420`, `:428` |

`GameConfigProviderService` holds `any GameConfigProvider`. Marking the wrapper pure is a promise about every provider, so the provider protocol's doc says so as well.

**Not affected:** `ResolverTestLand.swift:320`, `:332`, which are `ContextResolver.resolve(ctx: ResolverContext)` bodies outside the step.

**Tests:**
- `TwoPhaseHandlerTests.swift:79`: `TwoPhaseCatalog: ReadOnlyLandService` → `PureLandService`.
- `KeeperPlayerServicesTests.swift:15`: `PlayerServicesTag` gains `PureLandService` (read in a handler at `:45`; `:65` and `:79` are resolvers).
- Not affected:
  - `LandRandomStepTests.swift:592` (a resolver);
  - `ReevaluationFeatureRegistrationTests.swift:284` (a `LandServices` value, not a context);
  - the tests that build `LandContext(…services:…)` through the internal init (`ResolverFeasibilityTests`, `InputOutcomeTests`, `MonitorTicketTests:213` and others), since the init keeps its `services:` parameter.

**Docs**, both languages:
- `docs/core/land-dsl.md:117` (validate's list) and `:271` (the LandContext list);
- `docs/core/resolver.md` § Services: one sentence that a handler's `ctx.services` holds only marked services, and other services reach the land through a resolver's `Dependencies`.

**New:**
- must-not-compile snippets, in the SwiftStateTree set (check-must-not-compile.sh):
  - `handler-service-unmarked.swift` (`// expect-error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService`);
  - `handler-service-existential.swift`, the same error;
  - `readonly-land-service-renamed.swift` (`// expect-error: 'ReadOnlyLandService' has been renamed to 'PureLandService'`);
  - `handler-service-both.swift` (`// expect-error: ambiguous use of 'get'`): a handler fetches a type with both markers;
  - `handler-service-marked-compiles.swift` (`// expect: compiles`): a pure service and a sink, in an action, a tick and `AfterFinalize`.
- Tests:
  - a re-evaluation keeper's handler sees nil for a sink in the land's services, and nil for one in a player's join services;
  - it sees the same pure service live and replayed;
  - a both-markers service read by validate gives the same answer live and replayed;
  - a live keeper's handler sees the pure service and the sink.

## Steps (after GO)

One PR, `Sources/` and `Examples/` in separate commits:
1. **Failing-first.**
   - **First, the DSL-closure probe** (Review, should 4). The fallback overload is checked against closures where `ctx`'s type is inferred:
     - `HandleAction`, `Tick`, `OnJoin` and `AfterFinalize` bodies;
     - a `@StateNodeBuilder` state's helper that takes `LandContext`;
     - a helper typed `LandDSL<…>`.
     Each fetches a pure service, a sink, an unmarked one and a both-markers one. The compiler output is quoted in the PR body before any library change.
   - The snippets: `handler-service-unmarked` compiles today, so it is red as an `expect-error`.
   - D3's replay tests, red today because the sink is still there on replay:
     - a sink registered in the land's services is nil in a replayed handler;
     - a sink registered in a player's join services is nil in that player's replayed handlers (should 1);
     - a both-markers service read by validate gives the same answer live and replayed (MF1).
2. **Library.** The markers, the view, the aliases, `allServices`, D2's sites and D3's filter. Docs: the `///` on `LandContext.services`, `PureLandService` and `LandSinkService` gives the replay test, as the maintainer's comment states it.
3. **Examples and Tests.** Add the markers listed above.
4. **Docs.** land-dsl and resolver, in both languages: the rule, the two markers, the replay test, and resolvers for anything else.

Mutants:
- drop the fallback overload → the snippets' expected message doesn't match, red;
- add back an available both-markers overload → the `handler-service-both` snippet compiles, red;
- filter in the keeper's init instead of `makeContext` → the join-services sink test sees the sink, red;
- drop a both-markers service on replay too → the MF1 test reads nil on replay, red;
- `get` constrained to `Sendable` again → the unmarked snippet compiles, red;
- drop D3's filter → the replay test sees the sink, red;
- filter sinks on live keepers too → the live test sees nil, red.

## Probes

All on macOS, Swift 6.4.2 (`swift-driver version: 1.168.6 Apple Swift version 6.4.2`). The source is in `Notes/plans/2026-12-03-handler-service-markers-probes.swift`.

**P1** is a model of the API compiled as module `Land` (`-package-name sst`). The clients are compiled as another package (`-package-name client`).

Variants:
- A: three overloads;
- NOBOTH: without the both-markers overload;
- PARENT: one parent marker;
- FALLBACK: A plus the unavailable overload.

Client files:
- `main.swift` fetches a pure struct, a sink class, a type with both markers, and a pure type through a protocol that refines the marker;
- the `bad-*` files fetch something they shouldn't.

```
===== variant A
--- ok: ok: 8
--- bad-unmarked: rc=1
bad-unmarked.swift:3:56: error: no exact matches in call to instance method 'get'
model.swift:29:17: note: candidate requires that 'Clock' conform to 'PureLandService' (requirement specified as 'S' : 'PureLandService')
--- bad-existential: rc=1
bad-existential.swift:3:56: error: no exact matches in call to instance method 'get'
--- bad-oldname: rc=1
bad-oldname.swift:2:16: error: 'ReadOnlyLandService' has been renamed to 'PureLandService'
--- bad-generic: rc=1
bad-generic.swift:3:79: error: no exact matches in call to instance method 'get'
--- bad-package: rc=1
bad-package.swift:4:48: error: 'allServices' is inaccessible due to 'package' protection level
===== variant NOBOTH
--- ok: main.swift:9:22: error: ambiguous use of 'get'
===== variant PARENT
--- ok: ok: 8
--- bad-unmarked: rc=1
bad-unmarked.swift:3:56: error: instance method 'get' requires that 'Clock' conform to '_LandStepService'
--- bad-existential: rc=1
bad-existential.swift:3:56: error: type 'any ConfigP' cannot conform to '_LandStepService' [#ProtocolTypeNonConformance]
===== variant FALLBACK (A + unavailable unconstrained overload)
--- ok: ok: 8
--- bad-unmarked: rc=1
bad-unmarked.swift:3:56: error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver
--- bad-existential: rc=1
bad-existential.swift:3:56: error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver
--- bad-generic: rc=1
bad-generic.swift:3:79: error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver
```

In variant A, the unmarked error's only note names `PureLandService`, even for a type a sink author meant. That is why FALLBACK is the choice.

**P2** (rev 1's filter). A services bag filtered with `!(value is any LandSinkService)` keeps only the pure service, of a sink class, a pure struct and a type with both markers. Rev 2's filter keeps the type with both markers too (D3):

```
kept: ["Config"]
```

**P3** (rev 2: the both-markers type, same setup as P1). The handler's view is FALLBACK plus an unavailable both-markers overload (`-DFALLBACK -DBOTHUNAVAILABLE`); validate's view has one pure overload, with and without an unavailable both-markers overload:

```
===== variant FALLBACK + BOTHUNAVAILABLE (rev 2)
--- ok-split: rc=0
--- bad-both: rc=1
bad-both.swift:3:57: error: ambiguous use of 'get'
model.swift:29:17: note: found this candidate in module 'Land'
--- bad-unmarked: rc=1
bad-unmarked.swift:3:56: error: 'get' is unavailable: a handler can fetch only a PureLandService or a LandSinkService; read other services in a resolver
--- validate view PLAIN, a both-marked type: rc=0
--- validate view VALIDATEBOTH, a both-marked type: rc=0
```

The unavailable both-markers overload changes nothing: the handler's fetch is ambiguous either way, and validate's compiles either way.

**Not yet probed** (for the implementation PR, on the real package):
- the fallback overload against `@StateNodeBuilder`-generated and DSL closures, where `ctx`'s type is inferred. This is step 1's first item;
- the `Examples/` build with the markers;
- D3's filter on a re-evaluation keeper.

## Public API (Review, should 3; Main approves)

New:
- `public protocol PureLandService: Sendable {}`, renamed from `ReadOnlyLandService`;
- `public protocol LandSinkService: Sendable {}`;
- `public struct HandlerServices: Sendable`, with `get<S: PureLandService>`, `get<S: LandSinkService>` and the unavailable `get<S>`;
- `public struct PureLandServices: Sendable` (validate's view, renamed from `ReadOnlyLandServices`), with `get<S: PureLandService>`.

Changed:
- `LandContext.services`: `public let services: LandServices` becomes `public var services: HandlerServices`. This is a **source break** for any handler that fetches an unmarked service. There are no external users; every site in the repository is listed above.
- `ValidateContext.services` returns `PureLandServices`.

Removed from the public surface:
- the full bag on `LandContext`, which becomes `package let allServices`.

Kept for a fix-it:
- `@available(*, unavailable, renamed: "PureLandService") public typealias ReadOnlyLandService`;
- the same for `ReadOnlyLandServices` → `PureLandServices`.

Unchanged:
- `LandServices` (register, get, merge);
- `ResolverContext.services`;
- the registration APIs.

## Open questions for Review

All four of rev 1's are answered (Review, Main):
1. FALLBACK, yes. The both-markers overload is gone (D1, P3).
2. `AfterFinalize` keeps the restricted view.
3. `HandlerServices`; validate's view is `PureLandServices`.
4. The replay filter is in this PR, at the merge point.

None open.

## Rev 2: what changed

- **MF1** (a both-markers service dropped on replay while validate reads it as pure):
  - a handler can't fetch a type with both markers (the compiler's ambiguity; P3 shows that an unavailable overload's message doesn't show);
  - the replay filter keeps such a type, so validate's read is the same;
  - the markers' docs say never both;
  - new snippet and test.
- **Should 1:** the filter moves to `makeContext`'s merge (`:5393-5394`), so a sink in a player's join services is dropped too, with a test.
- **Should 2:** the sink contract (synchronous, enqueue, never call back), in D3.
- **Should 3:** the § Public API list.
- **Should 4:** the DSL-closure probe is the first item of step 1, its output quoted.
- **Nit:** #1001 → #1004.
- **Q1–Q4:** answered.
