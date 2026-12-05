# Specialize the keeper's action path: where E ends and C begins (#1097)

Rev 2, 2026-12-05. Plan only, for Review. Rev 2 (the maintainer's two points) splits every mutating entry into a throwing prepare on a read-only view and a non-throwing apply, which moves the state out with `consume` instead of rebinding a pointer (§4.4, P8). It also adds what the turn core provides against a generic machine running unspecialized (§8.1, P9, P10). Rev 1 added §4.4 and P8 (Main's point: a type-erased handler entry must not copy the state out of its existential, or every copy-on-write buffer the handler mutates is copied in full), and names D24 in §9. Base: main 3c728337. The code was read at #1089's head (66e5b60f, K2-3, which deletes the keeper's actor path). This plan lands after #1089 and before #954's code.

## 1. Summary

Since #1074, an action runs through unspecialized generic code: the keeper's actor and machine (`LiveLandTurns<State>`, `KeeperModel<State>`) are generic over the user's `State`, and they are compiled in `SwiftStateTree`, which never sees that `State`. #1097 proposes two remedies:
- **E:** generate the concrete actor in the user's module;
- **C:** a per-land table, where E would force a wide `@inlinable` surface.

This plan settles the line with probes on the real keeper path (§2):

- **E alone recovers about half.** A concrete actor and step path over a generic machine (arm E-shell) recovers 51–53 % of the gap. The rest is the machine.
- **E for the machine is the wide surface.** Specializing the machine across the module boundary means making everything `KeeperModel.handle` reaches `@inlinable` or `@usableFromInline`. The CMO walk found 1,168 functions reachable from the action entry (P5).
- **The machine is generic only by accident.** No input, effect, reply, answer or queued item on the action path holds a `State` value (P6). Most are generic only because they are nested in `LandKeeper<State>`. `State` itself is touched in a handful of places:
  - the model's `state` field;
  - the definition's handlers;
  - the state hash and snapshot;
  - `clearDirty`;
  - the sync phase's port call;
  - four lifecycle steps.

**The line:** C for the whole machine and its actor. `KeeperModel`, its inputs and effects, `KeeperBehavior` and `LiveLandTurns` become non-generic in `SwiftStateTree`. The state is held as `any StateNodeProtocol`, and the State-dependent operations go through one per-land table (`LandOps`), built from the `LandDefinition<State>` when the keeper starts.

A non-generic actor specializes the core's step path in the module that declares it (adopter probe, arm C, §2). So **the keeper needs no generated actor**. The only E left would be where the table's entries are compiled. P4 measured that, and a table built in the library costs the same as one built in the app (§4.3), so E is not needed at all. `LandKeeper<State>` stays the public generic facade: a thin layer that erases on the way in and casts on the way out.

## 2. Evidence

All counts are instructions:u per action, median of 3 runs. Spread is under 1 % on the keeper probe and under 5 % on the adopter probe. The environment: Swift 6.4.3, release, x86_64 Linux, plain build unless marked CMO.

**The keeper path** (P1, P2: `wip/1087-keeper-floor-probe`). One small tickless land, driven `LandKeeper.submitAction` → `LiveLandTurns` → `KeeperModel` → the handler, with no adapter or encoding. Each action kind is measured: plain (no resolver) and resolved (a trivial resolver, so the job path through `launch`/`complete` runs).

| Arm | What is concrete | plain (k) | resolved (k) | metadata share, plain / resolved |
|---|---|---|---|---|
| M | everything: the land is declared in `SwiftStateTree`, so whole-module optimization sees `State` | 177.7 | 365.2 | 2.4 % / 1.2 % |
| E-shell | the actor, its facade, `perform`, `flush` and the core's step path. `KeeperModel`'s machine entries stay generic and out of line (M's build with `-DPROBE1087_ESHELL`) | 305.7 | 522.0 | 23.6 % / 17.0 % |
| A | nothing: the land is declared in the executable (today's shape) | 441.5 | 700.7 | 36.5 % / 31.0 % |

How the gap splits:
- **plain:** A − M = 263.8 k, which matches #1074's +264 k. The actor layer is A − E = 135.8 k (51 %); the machine is E − M = 128.0 k (49 %).
- **resolved:** A − M = 335.5 k. The actor layer is 178.7 k (53 %); the machine is 156.8 k (47 %).

Where the samples land (nm and perf report):
- In M, `KeeperModel.handle`, `drainProducts` and `runSegment` all run specialized.
- In E-shell, `drainProducts` and `runSegment` run specialized and every `handle` sample lands in the generic copy.
- In A, all three run generic.

**The core layer** (P3, P4: `wip/1087-turns-adopter-probe`). A separate package on `SwiftStateTurns` with a land-shaped machine; k per action:

| Arm | plain | CMO |
|---|---|---|
| G: generic actor in a library | 99.6 | 99.6 |
| E: concrete actor in the app, machine generic in the library | 31.9 | 17.2 |
| EI: E with the machine's `handle` `@inlinable` | 17.2 | 17.3 |
| C: non-generic machine and actor in the library; the app builds the table | 20.9 | 20.9 |
| CL: C with the table built in the library, generically | 21.1 | 20.9 |

Arm C's actor (`ErasedLand`) is declared in the library and is non-generic. Its step path is compiled concrete there, with 0 % metadata, and it needs no code in the app beyond the table.

## 3. The line on `KeeperModel`'s action path

### 3.1 What is generic, and why (P6)

Seventeen keeper types are declared generic over `State`, and 35 more are generic only because they are nested in `LandKeeper<State>`. On the action path, none of them holds a `State` value:

| Type | Why it is generic |
|---|---|
| `KeeperInput`, `KeeperEffect`, `KeeperReply`, `KeeperAnswer`, `KeeperJoinStage` | their cases carry `LandKeeper<State>.PendingItem`, `.JoinCall`, `.JoinRequest`, `.LeaveCapture`, `.OnJoinCapture`, …: nested, with no `State`-typed field |
| `KeeperActionJob` | `item: LandKeeper<State>.PendingActionItem`: nested, with no `State`-typed field |
| `KeeperModel` | `var state: State` and nested queue types |
| `KeeperBehavior` | `let definition: LandDefinition<State>`: the handlers |
| `LiveLandTurns`, `KeeperOwner`, `LiveLandTurnsOwnerBox`, `LiveLandTurnsReference`, `LiveLandTurnsTestHooks` | `M = KeeperModel<State>`, plus the owner keeper's type |

These carry a `State` value or a handler: `InitializeResolving` (`InitializeHandler<State>`), `DestroyHandlerStep` (`(inout State, LandContext) -> Void`), `AfterFinalizeStep` (`snapshot: State` and an async handler) and `SettleTurnOutcome.settled(state:)`. These are lifecycle steps and a debug read, not the action path.

The places that use `State` itself:
- the handler invocations `handler.invoke(&m.state, …)`: 9 sites in `LandKeeper.swift` and 2 in `LandKeeper+ReplayLegacy.swift`;
- `liveStateHash` (`ReevaluationEngine.calculateStateHashAndSnapshot(state)`);
- `state.clearDirty()`;
- `transport.runSyncPhaseInTurn(state:…)`;
- the facade's `currentState()` and `currentStateLocated()`;
- `State()` as the fallback of a refused read.

### 3.2 What E alone would make `@usableFromInline`

To specialize the machine in the user's module, `KeeperModel.handle` must be `@inlinable` (arm EI), so everything it reaches must be `@inlinable` or `@usableFromInline`. On the action path, that is:
- `actionStep`, `actionIntakeBody`, `fillActionSlot`, `makeContext` and the input turn (`InputApplication`, `AppliedInputs`, `ApplyEnd`);
- the record path (`RecorderSubmission`, `awaitRecordTaken`, `recordTaken`);
- the failure path (`failLand`, `dropPendingInputs`, `endAllLeavesInFlight`);
- the side store (`KeeperSideStore`, `KeeperTurnSide` and their tables);
- `KeeperBehavior` and its `KeeperConfig`;
- the sequence lease;
- every type in their signatures.

The CMO walk from `submitAction` (P5, at 3c728337) reached **1,168** `SwiftStateTree`/`SwiftStateTurns` functions. That is the order of the EI surface. K2-3 removes some of them; the count is quoted at its commit. That surface would freeze most of the keeper as the module's inlinable ABI, and it would make every keeper change an inlinable change. This is the case #1097 names: "where E would force a wide inlinable surface".

### 3.3 What the table hides

`LandOps`, built once per keeper from the `LandDefinition<State>`, holds the State-dependent operations:
- `makeState: () -> any StateNodeProtocol`;
- the action, client-event and server-input handlers, keyed as today, each taking `inout any StateNodeProtocol`;
- the lifecycle handlers: initialize, tick, sync, join, leave, destroy, after-finalize;
- `stateHashAndSnapshot(any StateNodeProtocol)`;
- `clearDirty(inout any StateNodeProtocol)`;
- `runSyncPhase(transport, any StateNodeProtocol, …)`.

The definition's non-generic parts move into `LandOps` as they are: id, config, registries, intervals, `duplicateHandlers`.

Everything else becomes non-generic, with no table entry, because it never touches `State`:
- every type in the first row group of §3.1;
- `KeeperModel` (with `var state: any StateNodeProtocol`; `StateNodeProtocol` refines `PlainData`, so `@PlainData` accepts the existential, P7);
- `KeeperBehavior` (holding `LandOps`);
- `LiveLandTurns`, `KeeperOwner` and its boxes.

The four lifecycle types of §3.1 hold an erased handler and `any StateNodeProtocol`.

## 4. Shape

### 4.1 The keeper

- `LiveLandTurns: TurnActor` is non-generic, with `M = KeeperModel`. Its step path is compiled concrete in `SwiftStateTree`, as arm C's `ErasedLand` is in its library.
- `LandKeeper<State>` stays a public generic actor. It is the land's API: `currentState() -> State`, `LandDefinition<State>`, the test helpers.
  - Its init erases the definition into `LandOps` and the initial state into `any StateNodeProtocol`.
  - Its State-returning reads cast once at the edge (`as! State`, which can't fail: the keeper built the state from that type).
  - Every other entry forwards to the non-generic core. That is today's forwarding, minus the generic hop.
- The nested types of `LandKeeper<State>` move to the top level as non-generic `Keeper…` types. The public ones (`LifecycleKind`, `PendingLifecycleItem`, `PendingAction<ID>`) keep their `LandKeeper<State>.X` spelling as typealiases.

### 4.2 The macro's output

**None.** This plan adds no macro. `@StateNodeBuilder` already emits the State's `StateNodeProtocol` conformance in the user's module, so the snapshot, hash, dirty flags and sync calls the table makes through `any StateNodeProtocol` reach concrete user-module code through the witness table. No generic metadata is instantiated per call. The generated concrete actor that #1097 sketches is not needed for the keeper, because a non-generic actor specializes where it is declared (§2, arm C).

### 4.3 Where the table's entries are compiled (P4)

The handler entries wrap the user's typed closure: decode `Any` to the action type, open the state, call, box the response. Today these wrappers are built by `AnyActionHandler.init` and its siblings, which are generic library code reached from the user's `Land { … }` builder.

- **CL ≈ C** (the table built generically in the library costs about what the app-built table costs): nothing changes in the DSL. `LandOps` is built in `SwiftStateTree`.
- **CL ≫ C:** the wrapper builders become `@inlinable`: `HandleAction`'s overloads, `AnyActionHandler.init`, `HandleEvent`, the server-input and lifecycle builders, with `@usableFromInline` on the stored closures they set. The wrappers are then compiled in the user's module, specialized. This is the "E" that remains: tens of declarations on the DSL's surface, not the keeper's.

P4's result: **CL ≈ C**: plain 21.1 k against 20.9 k (+0.8 %), equal under CMO, 0 % metadata in both. The table is built in `SwiftStateTree` from the `LandDefinition<State>`, and the DSL is unchanged.

### 4.4 How an entry mutates the state: a read-only prepare, then a non-throwing move (P8)

The model holds the state in an existential (`any StateNodeProtocol`). A mutating entry must not copy the value out while the existential still holds it. If it does, every copy-on-write buffer the handler mutates (arrays, dictionaries, the sync containers) is copied in full: O(state size) per call. P8 measures that copy on a state with a 10k-element array; the probes' small states would hide it.

**What throws, and where (the audit, at 66e5b60f).** No user body throws after it writes (#586, `LandDSL.swift:909–914`). Only the erased `invoke` wrappers throw, and only before the write:

| Entry | Erased form today | What throws | Before the write? |
|---|---|---|---|
| Action, every form (`HandleAction`: single, two-stage, with 1–3 resolvers; `makeActionHandler`, `twoStage`, `LandDSL+Resolvers.swift`) | `(inout State, Any, LandContext) throws -> any ResponsePayload` | the payload cast (`LandError.invalidActionType`); `validate` (`State` as a constant, plus the resolvers' outputs) | yes. Every body and `apply` is non-throwing |
| Client event (`HandleEvent` forms; `AnyClientEventHandler.handler` and `decodedHandler`) | `(inout State, …) throws -> Void/Bool` | the decode (it returns early and writes nothing); `validate` | yes |
| Server input (`HandleServerInput` forms; `AnyServerInputHandler.handler`) | `(inout State, any ServerInputPayload, LandContext) throws -> Void` | `validate` (the payload cast is a precondition) | yes |
| OnInitialize (`InitializeHandler`: single; the plan form `validate` → `Plan` → `apply`; the resolver forms through `init(invoke:)`) | `(inout State, LandContext) throws -> Void` | `validate` | yes |
| OnJoin, OnLeave, tick, OnDestroyWhenEmpty, OnFinalize | `(inout State, LandContext) -> Void` | nothing | n/a |
| CanJoin (all forms) | `(State, PlayerSession, LandContext) throws -> JoinDecision` | the body, on a read-only `State` | it never writes |
| sync handler, AfterFinalize | `(State, LandContext) [async] -> Void` | nothing; read-only | it never writes |

**The shape.** Every mutating table entry is two closures:

```swift
struct MutatingEntry {
    /// The payload check and `validate`, on the state as a `let`. May throw; writes nothing.
    let prepare: (any StateNodeProtocol, Any, LandContext) throws -> any Sendable   // the plan
    /// The write. Can't throw, so the state is always put back.
    let apply: (inout any StateNodeProtocol, Any, any Sendable, LandContext) -> any ResponsePayload
}
// apply, built where S is known (the table's builder, generic over S):
{ state, input, plan, ctx in
    var s = (consume state) as! S     // a move, also at -Onone
    let response = typedApply(&s, input as! A, plan as! Plan, ctx)
    state = s                          // reinitialized on the only path out
    return response
}
```

`consume` on the `inout` parameter (SE-0366) is legal because the non-throwing `apply` reinitializes the parameter on its only path out. It makes the move explicit:
- **at -O:** plain copy-out is already moved by the optimizer;
- **at -Onone:** plain copy-out copies (P8: +1 malloc per call over M). `swift test` runs at -Onone, so step 2's buffer-identity test needs the explicit move.

The read-only entries are a cast to a `let`, which copies no buffer (P8's read shape): `canJoin`, the sync handler, AfterFinalize (on its snapshot), `stateHashAndSnapshot` and the facade's `currentState()`. `clearDirty` is a mutating entry with no prepare.

**No entry needs `withConcrete`.** It was rev 1's in-place opening through unsafe pointer rebinding. No entry throws after writing (the audit above), so the move is always completed. The rebinding and its review track go away.

**The one cost the move keeps (P8, boxed state).** A land's state is larger than the existential's 3-word inline buffer, so it lives in a heap box, and `state = s` puts the value into a new box. That's one small allocation per mutating call: about 1,600 instructions over the in-place floor, and constant in the state's size (no buffer is copied).
- **Instructions:** P8 measured 2,189 instructions with 1 malloc for consume-move, against 663 with 0 for open-in-place and 171 for the concrete floor. On the keeper floor's 177.7 k per plain action, the move's cost is under 1 %.
- **Fallback:** if step 3's gate (arm A within 5 % of arm M) misses and the profile names the box, `withConcrete`'s in-place opening is the measured alternative (0 mallocs). It would be added then, with its own review.

**The test that pins it (step 2).** A state with a large array, a two-stage action whose `validate` can throw and whose `apply` appends. The array's buffer base address (`withUnsafeBufferPointer`) must be unchanged across a successful action, at -Onone (`swift test`). The test fails on the plain copy-out adapter. A `validate` that throws leaves the state untouched; that's today's behavior and is tested again on the erased path.

## 5. `TransportAdapter<State>` (#546)

The adapter is a generic actor over `State` (7.5 k lines). It reaches the keeper through `LandKeeper<State>`'s facade.
- **This plan:** the adapter stays generic. Its action path is the adapter's own intake, then `keeper.submitAction`, then the reply. It runs no machine step of its own today, so the #1074 cost isn't in it.
- **Its turn-core rewrite (#546 B1/B2):** it gets a machine. That machine follows this plan's rule from the start: non-generic, with the state reached through `any StateNodeProtocol` and the land's `LandOps`. The adapter's State-dependent work is the sync phase's snapshot and diff, which already go through the State's conformance. This is recorded as a design input on #546 (§9).
- **Whether the adapter actor itself is erased** is decided by a measurement after step 3 (§10): the EncodingBenchmark wide tickless cell, A/B on the measurement host, with the adapter's generic share read from the profile. It is not decided now.

## 6. The replay and reevaluation keepers (#612)

- **Who builds them:** a reevaluation keeper is `LandKeeper<State>(reevaluating:…)`, built by `ReevaluationEngine` (`ReevaluationEngine.swift:302`) and the runner, generic over `State` as the live one is.
- **Its legacy replay path:** until #612, it keeps the non-turn path in `LandKeeper+ReplayLegacy.swift`. That path invokes handlers on `&m.state` at two sites.
- **What changes:** with this plan, both keeper kinds share the non-generic `KeeperModel` and `LandOps`. The two legacy sites go through the table's entries, which take `inout any StateNodeProtocol`, the same entries the live path uses.
- **What doesn't change:** replay's semantics, the record format, and the replay land (`GenericReplayLand`, a live land).
- **Not a hot path:** replay has no performance target here. It only has to compile on the erased model and pass its tests unchanged.
- **#612:** when it moves the reevaluation keeper onto turns, it inherits the non-generic machine and needs nothing from this plan.

## 7. Public API

`SwiftStateTree` adds nothing. `SwiftStateTurns` adds one hook, from §8.1: `TurnDiagnostics.unspecializedStep`, which a host sets to log or to fail. That PR's Public API section names it.
- The nested public types of `LandKeeper<State>` (`LifecycleKind`, `PendingLifecycleItem`, `PendingAction<ID>`) move to the top level, and typealiases keep their old spellings.
- `LandDefinition<State>`, `AnyActionHandler<State>` and the DSL keep their signatures.
- P4 settled §4.3 on its first branch, so no DSL builder gains `@inlinable`.

Each PR runs `swift package diagnose-api-breaking-changes` against main and quotes the result in its Public API section.

## 8. The CI guard (extends #760's `check-turns-inlinable.sh`)

- **What #760 checks today:** TurnsBench, a client of `SwiftStateTurns` in the same package, gets the step path specialized. It has a negative control.
- **New case 1, the keeper:** build one executable outside `SwiftStateTree` that declares its own land and drives `submitAction`: the probe's arm A, as `Sources/KeeperStepBench`. Its symbols must show the following, with no generic `KeeperModel` entry:
  - `KeeperModel.handle` as a non-generic function;
  - `TurnActor.runSegment`, `drainProducts`, `sendAndWait`, `launch` and `complete` specialized on `SwiftStateTree.LiveLandTurns`.
  - **Negative control:** a copy of the check run on main's shape before step 3 (generic `KeeperModel`) must find the generic `handle` and fail. Like #760's control, this shows the check can tell the two apart.
- **New case 2, the cross-package adopter (the #760 case):** a trimmed `Benchmarks/TurnsAdopterProbe` (arms E and C only), its own package depending on `SwiftStateTurns` by path. `TurnActor`'s step path must be specialized on the app's actor (E) and on the library's non-generic actor (C).
- **The instruction budget (#954 D22 (c)):** `KeeperStepBench` doubles as the core's instruction-budget run on the measurement host, with instructions:u per action against a recorded budget. CI's runners don't expose perf counters, so CI runs only the symbol checks.

### 8.1 What the turn core provides, so the next adopter can't fall into this

The class: a generic machine or actor instantiated from another module runs its step path unspecialized, silently. The core gives four guards:

1. **The rule, in the core's docs.** `TurnMachine`'s and `TurnActor`'s doc comments, and the SwiftStateTurns guide in `docs/` (both languages), get the same sentence: a machine and its actor are non-generic; an app's types are erased at the machine's edge (a table of operations, `any P` with `P: PlainData` for values). The reason sits next to it: the core's step path is `@inlinable`, and it is specialized only where the actor's type is concrete. A generic actor in a library is instantiated by its users' modules, which can't specialize it (#1087: +264 k instructions per action).
2. **The CI symbol check (§8's cases 1 and 2).** It covers a same-package executable for the keeper and a cross-package adopter (#760).
3. **A runtime detector at no cost on the specialized path (P9).** `TurnActor.runSegment` checks `_isConcrete(Self.self)`, a transparent stdlib builtin that the optimizer folds to a constant.
   - In a specialized copy it is `true`, and the check disappears.
   - In the generic copy it is `false`, and the core reports once per actor type: a `TurnDiagnostics.unspecializedStep` hook, which logs by default and is fatal under a test flag.
   - The check is meaningful only in optimized builds: at -Onone nothing is specialized, and P9's detector fires in every arm. So it's compiled under `#if !DEBUG`.
   - Who it catches: an adopter's release build, a benchmark, and CI's release-mode symbol job, which runs `KeeperStepBench` with the fatal flag.
4. **A compile-time check, as far as one exists (P10).**
   - **The compiler:** it has no diagnostic for this. The declaring module can't know that its users instantiate across a module boundary.
   - **A macro:** it can't see the conformance. An attached macro sees only its declaration, and `KeeperModel`'s `TurnMachine` conformance is an extension in another file (`KeeperMachine.swift:724`); `@PlainData`'s own doc states the limit.
   - **What works for this repository:** a source lint, `scripts/check-turns-generic-machines.py`, in pre-push and CI's lint job. It finds every type that conforms to `TurnMachine` or `TurnActor` (on its declaration or on an extension) and is declared generic. P10's version finds exactly `KeeperModel` and `LiveLandTurns` in `Sources/`, plus two test types in `Tests/SwiftStateTurnsTests`. Those test types are machines instantiated in their own module, allow-listed with a reason. After step 3, `Sources/` must report none.
   - **External adopters:** they get the docs' rule and the runtime detector.

## 9. #954's design inputs: rows this plan changes

#954 lists D1–D24. D24 (#954 issuecomment-7438184858) is #1097 itself: #954's plan answers it against this plan before code starts. This plan changes these rows:

| Row | Change |
|---|---|
| D1 | A link's effect and its result input are cases of `KeeperEffect`/`KeeperInput`, which become non-generic. A link carries no `State`; the state it reads is the model's `any StateNodeProtocol` through `LandOps` |
| D11 | "a single step run by name against a given state": the test support takes a typed `State` and erases it into the model, as `LandKeeper<State>`'s init does |
| D14 | The reevaluation keeper shares the non-generic model and table (§6). The replay owner's 11 keeper entries keep their number; their types lose `<State>` |
| D24 | Answered by this plan: the types D24 names lose `<State>` (§3.3, §4.1); `LandKeeper<State>` stays as the public facade. #954's plan answers D24 against this table |
| D22 | (a) a link's cost is measured on the non-generic machine; (b) the hot paths #1087 found (the generic step path and the generic `handle`) are removed by this plan; (c) the per-step budget run is §8's `KeeperStepBench` |

No other row changes. A design input for #546 (§5): the adapter's machine is non-generic from B1.

## 10. Steps

Each step is one PR, after #1089:

1. **Hoist the nested types.** `LandKeeper<State>`'s nested types move to the top level as non-generic `Keeper…` types, with typealiases for the public ones. A pure move; the existing tests are the proof.
2. **`LandOps`.** The per-land table, built from `LandDefinition<State>` at the keeper's init. `KeeperBehavior` holds it, and the handler, hash, dirty and sync sites call through it. The model is still generic in this step. Mutating entries are split into prepare and apply, and apply moves with `consume` (§4.4); the buffer-identity test pins it.
3. **The non-generic machine.**
   - `KeeperModel.state` becomes `any StateNodeProtocol`; `KeeperModel`, its inputs, effects, replies and answers, `LiveLandTurns` and `KeeperOwner` lose `<State>`.
   - `LandKeeper<State>` erases on the way in and casts at the edge.
   - The gate: the keeper probe's arm A within 5 % of arm M on both kinds, then the host's EncodingBenchmark A/B.
4. **The guards of §8 and §8.1.** The CI symbol checks and the source lint go in this repo's scripts. The docs' rule and the runtime detector change `SwiftStateTurns`, so they are their own PR, which can land before step 1.

Size: steps 1 and 3 are wide but mechanical (`KeeperMachine.swift` alone names `<State>` 121 times). Step 2 is the design step.

## 11. Open questions for the maintainer

- **Q1 (answered).** C-first instead of E: the maintainer chose C (#1097 issuecomment-7438694095).
- **Q2.** `LandKeeper<State>` stays the public generic facade (§4.1). Making it non-generic, with typed views, would be a public API change and is left out. Agreed?

## Probes

Environment for the runs, unless a line says otherwise: Swift 6.4.3 (`swift:6.4.3-noble` with perf), x86_64 Linux, release, CPUs 10–11, no network. Reads were at 66e5b60f.

- **P1, the keeper floor (arms M and A).** Branch `wip/1087-keeper-floor-probe` @ f14e7515 on 66e5b60f, `Benchmarks/KeeperProbe1087/run.sh 50000` (now `BUILDS=floor`). It produced the M and A rows of §2, with the specializations and sample sites. Posted on #1087 (issuecomment-7437780986).
- **P2, E-shell.** The same branch @ 077104d8, `BUILDS=eshell`: `-DPROBE1087_ESHELL` puts `@_semantics("optimize.sil.specialize.generic.never") @inline(never)` on `KeeperModel`'s `handle`, `answer`, `handleAbandoned` and `inputPolicy`.
  - Results: plain 305.3 / 307.1 / 305.7 k; resolved 521.9 / 522.0 / 526.6 k. Metadata 23.6 % and 17.0 %.
  - `specializations-eshell.txt` lists `TurnActor.sendAndWait`, `runSegment`, `drainProducts`, `launch` and `complete` specialized on `LiveLandTurns<Probe1087State>`, and no specialized `KeeperModel.handle`.
  - The samples in `handle` are all in the generic copy.
- **P3, the adopter probe (G, E, EI, C).** Branch `wip/1087-turns-adopter-probe` @ 05ea318a, `Benchmarks/TurnsAdopterProbe/run.sh 200000`. Posted on #1087 (issuecomment-7437490745).
- **P4, CL.** The same branch @ 48d1d01d, `ARMS="C CL"`: `ProbeOps.libraryBuilt(for:)` builds the table in `ProbeLib`, generically. Results: C 20.91 / 20.92 / 20.91 k plain and 20.92 / 20.90 / 20.90 k CMO; CL 21.07 / 21.01 / 21.07 k plain and 20.89 / 20.87 / 20.89 k CMO. Metadata 0 % in all four; the step path is specialized in all four. CL is +0.8 % over C in the plain build and equal under CMO.
- **P5, the EI surface.** #1087's SIL step at 3c728337: a walk of the serialized SIL from `LandKeeper.submitAction` on the CMO probe branch `wip/1087-cmo-probe` (c4865ce9). It reached 1,168 `SwiftStateTree`/`SwiftStateTurns` functions, 120 of them without a serialized body.
- **P6, the type survey.** A read at 66e5b60f, with two greps over `Sources/SwiftStateTree/Runtime`:
  - one for types declared `<State: StateNodeProtocol>` (17 results);
  - one for the types nested in `actor LandKeeper` (35 results), each body read for a `State`-typed field.
  Only the four lifecycle types of §3.1 have one. The `&m.state` invocation sites were counted by grep: 9 in `LandKeeper.swift`, 2 in `LandKeeper+ReplayLegacy.swift`.
- **P7, a `PlainData` machine holding the state existentially.** P3's arm C compiles a `@PlainData` machine with `var state: any ProbeStateBase` (`ProbeStateBase: PlainData`) and mutates it in place through `mutate(as:)`. `StateNodeProtocol` refines `PlainData` (`StateNodeProtocol.swift:36`), so `KeeperModel` can hold `any StateNodeProtocol` under `@PlainData`.
- **P8, how an erased entry mutates a large state (rev 1).** A one-file `swiftc -O` program, `2026-12-05-concrete-keeper-actor-p8.swift` (next to this plan; the run recipe and the malloc shim are in its header), with an `LD_PRELOAD` malloc counter, in `swift:6.4.3-noble` with perf. It reports instructions:u and mallocs per call = (X(20k) − X(0)) / 20k.
  - The state: `BigState`, with a 10k-element `[Int]` (append and remove-first per call), a 64-element `Set<Int>` and an `Int`.
  - The storage: the state is a `Model` field of a class-held core; the entries sit in a table and are built generically from a typed handler.
  - Instructions undercount a bulk copy (`rep movsb` counts once), so the malloc count is the signal.

  Results (instructions per call / mallocs per call):

  | shape | handler | `clearDirty`-like (Set) |
  |---|---|---|
  | M: concrete state | 171 / 0 | 852 / 0 |
  | copy-out, non-throwing | 697 / 0 (moved by the optimizer) | 1,333 / 0 |
  | **copy-out, throwing** | **1,609 / 1** | **3,132 / 1** |
  | open in place, throwing | 620 / 0 | 1,234 / 0 |
  | move out and back, throwing | 1,015 / 0 | 1,666 / 0 |
  | final class box | 370 / 0 | 1,190 / 0 |
  | control: a second reference held | 1,615 / 1 | 3,179 / 1 |
  | read (cast to a `let`) | 579 / 0 | n/a |

  The control's malloc shows the counter catches a full copy, and throwing copy-out matches the control. The throwing concrete floor is 142 / 717.
- **P8, rev 2: the split shape, -O and -Onone, inline and boxed state.** The same program, extended with `splitcopy` (a throwing prepare on the state as a `let`, then a non-throwing apply that copies the value out and back) and `splitconsume` (the same, with `(consume state) as! S`). `-DBOXED_STATE` adds four `Int`s, so the state no longer fits the existential's 3-word inline buffer and lives in a heap box. A real land state does too. Instructions / mallocs per call:

  | shape | inline, -O | inline, -Onone | boxed, -O | boxed, -Onone |
  |---|---|---|---|---|
  | M (concrete) | 171 / 0 | 3,272 / 1.01 | 171 / 0 | 3,270 / 1.01 |
  | copy-out, throwing | 1,608 / 1 | 5,319 / 2.01 | 1,966 / 2 | 5,733 / 3.01 |
  | open in place, throwing | 620 / 0 | 4,439 / 1.01 | 663 / 0 | 4,473 / 1.01 |
  | split, copy-out apply | 1,748 / 0 | 6,768 / 2.01 | 2,184 / 1 | 7,177 / 3.01 |
  | **split, consume apply** | 1,753 / 0 | 5,964 / 1.01 | 2,189 / 1 | 6,441 / 2.01 |

  M's -Onone malloc is the debug build's own, in the handler.
  - **The array is never copied by the split shapes at -O.** At -Onone, only the `consume` variant avoids the copy.
  - **The boxed state's extra malloc** for both split shapes is the new box `state = s` makes. Copy-out's second malloc is the array's full copy.
  - **The `clearDirty`-like entry agrees:** boxed -O gives 2,805 / 1 for consume against 1,120 / 0 in place and 3,404 / 2 for throwing copy-out.
- **P9, the runtime detector.** `2026-12-05-concrete-keeper-actor-p9.swift`: two modules built with `swiftc`, a library (`-enable-library-evolution`) and an app. The library has an `@inlinable` protocol-extension `step` (the position of `TurnActor.runSegment`) that calls a counter when `!_isConcrete(Self.self)`. Steps counted unspecialized, of 1,000 per arm:

  | arm | -O | -Onone |
  |---|---|---|
  | G: a generic driver in the library, instantiated by the app | 1,000 | 1,000 |
  | C: a non-generic driver in the library | 0 | 1,000 |
  | E: a concrete driver in the app | 0 | 1,000 |

  Swift 6.4.3, x86_64 Linux. In optimized builds the check tells today's shape from both fixes; at -Onone it can't, so it's gated to optimized builds.
- **P10, the source lint.** A Python reader over `Sources/` and `Tests/` at 66e5b60f. It looks for a declaration or extension whose inheritance clause (before any `where`) names `TurnMachine` or `TurnActor`, on a type declared with a generic clause. Its output:
  - `Sources/`: `extension KeeperModel: TurnMachine` (`KeeperMachine.swift:724`, declared generic at `KeeperModel.swift:13`) and `actor LiveLandTurns` (`LiveLandTurns.swift:149`);
  - `Tests/`: `OrderActor` (`GeneratedOrderTests.swift:89`) and `OrderModel` (`Support/OrderModel.swift:38`).

  The core's own `<M: TurnMachine>` helpers (`Turn`, `Runtime`, `ReleasedWait`, …) aren't reported: they are constrained on a machine, not conformers.
