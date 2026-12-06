# Specialize the keeper's action path: C, with LandOps as the land's single erasure point (#1097)

Rev 3, 2026-12-06. Plan only. Base: main 51ed25b4 (#1089, K2-3, merged); every anchor below is at that commit.

**What rev 3 folds.** Rev 3 folds the maintainer's decisions of 2026-12-05 on #1097:
- **C, not E** (issuecomment-7438694095).
- **Public API may change where needed** (issuecomment-7439576693). There are no external users, so there are no deprecations and no typealias bridges, and each step's PR lists its public changes.
- **LandOps is the land's single erasure point.** It is built once per land and shared by `KeeperModel` and the adapter's machine. Only `LandKeeper<State>` and `TransportAdapter<State>` stay, as thin generic facades (issuecomment-7439593365, §5).
- **MF-1 goes to option (a): split the storage, and unify the DSL on four stages** (issuecomment-7439689507, §4.2–§4.5). The stages are decode / prepare / resolve / validate / apply. `resolvers:` becomes `prepare:`, validate returns accept or refuse, client events gain resolver forms, and OnJoin, OnLeave and CanJoin move off `ContextResolver`.
- **#87 is closed by types** through this (#87, 2026-12-06): after step 2 no handler stage can throw after it writes.

It also folds:
- Review's shoulds and nits on rev 2 (issuecomment-7439551422; §3, §6, §8, §9);
- Main's two additions: the test migration (§11), and the facade's own cost with the guard's reach (§12, probe P12);
- Code-1's three items before step 1: no typealias bridges (§4.1, §7); the State-carrying lifecycle types and how each goes non-generic (§3.1); the adapter's actor allow-listed from #546 B1 until step 8, with a non-generic `AdapterMachine` (§5);
- a full answer to #954's design-input checklist, D1–D26 (§9).

Rev 2b's open-in-place (b) is not withdrawn. It remains the way the erased **apply** reaches the state (§4.4), because it costs no allocation (P8). What changes is the storage: the stages are stored and called apart.

## 1. Summary

Since #1074, a land's action runs through unspecialized generic code, because the keeper's actor and machine are generic over the user's `State` and compiled in `SwiftStateTree`. The evidence (§2) still settles the line: **C for the whole machine**. `KeeperModel`, its inputs, effects, replies and answers, `KeeperBehavior` and `LiveLandTurns` become non-generic. The state is held as `any StateNodeProtocol`, and the State-dependent operations go through one per-land table, `LandOps`, built from the `LandDefinition<State>`.

Rev 3 widens three things:
- **LandOps serves the adapter too.** `TransportAdapter<State>`'s State-dependent work is four sites (§5): the sync-table classes, the layout tables, two downcasts and the freeze's settled state. All four fit LandOps. The adapter's actor goes non-generic in the same shape, in #546's B1 (§5, step 8).
- **The DSL gets one shape for every staged entry** (§4.2–§4.3). Entries have up to four stages:
  - `prepare`: sync, reads, can't fail;
  - `resolve`: async; the only stage that throws;
  - `validate`: sync, reads, returns `Verdict<Plan>`;
  - `apply`: sync, writes, can't fail.

  The definition stores the stages apart (§4.4), and LandOps erases them. P11 shows the whole overload set type-checks in a 36-node land with no expression over 4 ms. It also finds one inference rule users must know (§4.2): a `return .refuse(…)` before the first `.accept(x)` leaves `Plan` uninferred.
- **The generic facade's own cost is measured** (P12, §12). Main's question for the maintainer was whether a table built inside the generic facade still pays metadata, and what the facade's hops cost.

## 2. Evidence

Unchanged from rev 2b, so it is not repeated: P1–P4 and P8–P10, in the Probes section. In short:
- **The keeper floor** (P1, P2). Arm M, the land inside `SwiftStateTree`, costs 177.7 k (plain) and 365.2 k (resolved) instructions:u per action. Arm A, today's shape, costs 441.5 k and 700.7 k. A concrete actor over a generic machine (E-shell) recovers only 51–53 % of the gap.
- **The core layer** (P3, P4), k per action:

  | G | E | EI | C | CL |
  |---|---|---|---|---|
  | 99.6 | 31.9 | 17.2 | 20.9 | 21.1 |

  CL is C with the table built generically in the library; it adds 0 % metadata.

**New in rev 3:**
- **P11:** the four-stage DSL type-checks (§4.2, §4.3).
- **P12:** a generic facade over the non-generic core (§12).

## 3. The line, re-anchored at 51ed25b4

### 3.1 What becomes non-generic, and what stays generic (P6, re-run)

**Seventeen types are declared `<State: StateNodeProtocol>` in `Sources/SwiftStateTree/Runtime`.**
- `LandKeeper` (LandKeeper.swift:157)
- `KeeperModel` (KeeperModel.swift:13)
- `KeeperBehavior` (:265)
- `KeeperActionJob` (:510)
- `KeeperInput`, `KeeperJoinStage`, `KeeperAnswer`, `KeeperEffect` and `KeeperReply` (KeeperMachine.swift:135/447/602/615/710)
- `KeeperOwner` (KeeperOwner.swift:16)
- `KeeperDifferentialRead` (KeeperSideStore.swift:103)
- `LiveLandTurnsOwnerBox`, `LiveLandTurnsReference` and `LiveLandTurns` (LiveLandTurns.swift:81/140/149)
- `SyncOutputDriverBox` (ReevaluationEngine.swift:605)
- `SyncOutputShadow` and `SyncOutputReplayDriver` (SyncOutputVerifier.swift:249/717)

Two protocols are tied to `State` as well: `LiveLandTurnsTestHooks<State>` (LiveLandTurns.swift:15) and `LandKeeperProtocol` (an associated type).

**`actor LandKeeper` (LK:157–3649) nests 35 types and 6 typealiases.**
- Five carry a `State`-typed field:
  - `SettleTurnOutcome` (`.settled(state: State, …)`, LK:1712);
  - `DestroyHandlerStep` (`(inout State, LandContext) -> Void`, LK:1962);
  - `AfterFinalizeStep` (`snapshot: State` and an async handler, LK:1973);
  - `InitializeResolving` (`InitializeHandler<State>`, LK:1996);
  - `TwinSource` (`KeeperModel<State>`, LK:2214).
- `DrainRequest` and `InitializeRequest` carry one indirectly.
- The other 28 types have no `State` field. They are generic only because they are nested.

**Correcting rev 2's row (should).** These cases carry the State-typed lifecycle types:
- `KeeperInput.initializeResolved` (:214) and `.destroyHandlerResolved` (:223);
- `KeeperEffect.initializeResolvers` (:634), `.destroyResolvers` (:640) and `.afterFinalize` (:643);
- `KeeperAnswer.settle` (:610).

Once those types are erased (§4.4), the cases carry erased values. **How each goes non-generic** (Code-1's item 2; step 1 hoists them, step 4 erases them):

| Type | Today's `State` field | After step 4 | Who reads it |
|---|---|---|---|
| `InitializeResolving` (LK:1996) | `handler: InitializeHandler<State>`; its `ResolverContext` snapshot (LK:7149) | `KeeperInitializeResolving`: no handler field, since the stages live in `LandOps.initialize` (§4.4) and the step that applies reads them there; the snapshot is already `any StateNodeProtocol` (`ResolverContext.currentState`) | `KeeperInput.initializeResolved` (:214), `KeeperEffect.initializeResolvers` (:634), `LiveLandTurnsTestHooks` |
| `DestroyHandlerStep` (LK:1962) | `handler: (inout State, LandContext) -> Void` | `KeeperDestroyHandlerStep`: `kind: DestroyHandlerKind` (`.onDestroyWhenEmpty` / `.onFinalize`), and the handler is looked up in `LandOps` by kind when the step applies, through the in-place apply of §4.4 | `KeeperInput.destroyHandlerResolved` (:223), `KeeperEffect.destroyResolvers` (:640), `DrainRequest` |
| `AfterFinalizeStep` (LK:1973) | `snapshot: State`; `handler: (State, LandContext) async -> Void` | `KeeperAfterFinalizeStep`: `snapshot: any StateNodeProtocol`; `handler: @Sendable (any StateNodeProtocol, LandContext) async -> Void`, built once in `LandOps` from the typed closure (it opens and rebinds the snapshot, as a read does in §4.4) | `KeeperEffect.afterFinalize` (:643), `DrainRequest`, LiveLandTurns.swift:609, ReplayLegacy:1013 |
| `SettleTurnOutcome` (LK:1711) | `.settled(state: State, …)` | `KeeperSettleTurnOutcome.settled(state: any StateNodeProtocol, …)`; the facade's `settleTurn` (LK:1743) maps it to a typed value for `TransportAdapter<State>` (TA:6522) until step 8 | `KeeperAnswer.settle` (:610), KeeperOwner.swift:93, TA:6509/6522 |
| `TwinSource` (LK:2214) | `model: KeeperModel<State>` | holds the non-generic `KeeperModel` | KeeperOwner.swift:677/682, LK:2222 |
| `DrainRequest`, `InitializeRequest` | through the three above | follow them, with no field of their own changed | |

The new names drop `LandKeeper<State>.` and take a `Keeper` prefix where the bare name would be ambiguous at the top level (`KeeperSettleTurnOutcome`, `KeeperSettleFence`). Step 1 moves the types without changing their fields. Step 4 changes the fields as above.

| Stays generic | Why |
|---|---|
| `LandKeeper<State>` | the public, typed facade: `currentState() -> State`, `LandDefinition<State>` in, the tests' entry (§11, §12) |
| `TransportAdapter<State>` | the same, for the transport (§5) |
| `SyncOutputShadow`, `SyncOutputReplayDriver`, `SyncOutputDriverBox` | the replay verifier, built per land by `ReevaluationEngine` and off the live path. They hold `State` values (`window: [Int64: State]`, SyncOutputVerifier.swift:722) and a `SyncEngine(for: State.self)`. Nothing here needs them erased; #612 decides their shape |
| `LandDefinition<State>`, `LifetimeHandlers<State>`, the DSL's node types | the user's typed declaration. LandOps is built from them (§4.4) |

Everything else in the first list loses `<State>`. `TwinSource` and `KeeperDifferentialRead` hold the non-generic `KeeperModel`. `KeeperOwner` and its boxes follow `LiveLandTurns`.

### 3.2 Every site that uses `State` itself (re-run; rev 2's misses folded)

**Handler calls on the model's state, in place: 12 sites** (rev 2 counted 11):
- LandKeeper.swift: :6334 (OnInitialize), :6360 and :6383 (OnJoin and OnLeave), :6467 (action), :6534 (event), :6575 (server input), :6754 (tick), :7012 (OnFinalize) and :7433;
- LandKeeper+ReplayLegacy.swift: :158 and :824 (tick).

**Calls that pass the state by value:**
- CanJoin (LK:7714);
- the sync handler (KeeperModel+Drivers.swift:110);
- AfterFinalize (`step.handler(step.snapshot, scoped)`, ReplayLegacy:1013, LiveLandTurns.swift:609).

**Resolver builds** (should):
- the resolved action (LK:4523, `resolvers.build((state, decodedAction), …)`);
- OnFinalize (LK:6981);
- OnInitialize (LK:7139).

**`ResolverContext(…currentState: state)`:**
- LK:4211 (`makeResolverContext`, which feeds `KeeperActionJobStart`, KeeperMachine.swift:494);
- LK:5213, :5582 and :7815;
- the snapshot in `DestroyHandlerStep` (LK:6991) and in `InitializeResolving` (LK:7149).

**Ports:**
- `runSyncPhaseInTurn` (LK:6169, KeeperModel+Drivers.swift:161);
- `runSettlePhaseInTurn` (LK:7662, after `let copy = state` at :7647).

Both requirements are already generic over `S` (LandKeeperTransport.swift:198, :327).

**Others:**
- `state.clearDirty()` (LK:6005, :7678);
- `liveStateHash`;
- `KeeperModel.init(state:landRandom:)` (KeeperModel.swift:257, called at LK:1195);
- the replay reads: `stateAfter = model.state` (ReplayLegacy:403) and `replayPassObserver: (Int64, State)` (LK:453, set at ReplayLegacy:486).

How each is reached after step 4 is in §4.4's table.

## 4. Shape

### 4.1 The keeper

- `LiveLandTurns: TurnActor` is non-generic, with `M = KeeperModel`, so its step path is compiled concrete in `SwiftStateTree` (P3/P4 arm C).
- `LandKeeper<State>` stays a public generic actor and the land's typed API:
  - its init builds `LandOps` from the definition and erases the initial state;
  - its State-returning reads (`currentState()`, `currentStateLocated()`, the replay observer) cast once at the edge, with `as! State`. The cast can't fail, because the keeper built the state from that type;
  - every other entry forwards. P12 prices the forwarding (§12).
- The nested types move to the top level as non-generic `Keeper…` types (step 1). The public ones (`LifecycleKind`, `PendingLifecycleItem`, `PendingAction<ID>`) move outright, and their users follow in the same PR (§11). **No typealias keeps an old `LandKeeper<State>.X` spelling** (Code-1's item 1): rev 2b's §7 line that said typealiases would keep them is withdrawn, and step 1 and §7 agree.
- `SettleTurnOutcome.settled` carries `any StateNodeProtocol` inside the keeper. The facade's `settleTurn` (LK:1743) maps it to the typed value its Transport caller reads (TransportAdapter.swift:6522), until step 8 erases that caller too.
- No macro and no generated actor (§4 of rev 2b, upheld). D25 (§9) leaves the `@TurnMachine` macro to #954.

### 4.2 The four stages and the verdict

| Stage | When | Reads | Writes | Fails | Async |
|---|---|---|---|---|---|
| decode | framework, at intake (live) or record read (replay) | the payload | no | a payload that doesn't decode is dropped or refused, as today | no |
| prepare | at admission, in the turn that takes the input | `State`, the input, `ValidateContext` | no | **can't** | no |
| resolve | the resolvers prepare returned, as one job off the actor | services | no | **throws**: the only stage that does | yes |
| validate | in the applying turn, against the **current** state | `State`, the input, the outputs, `ValidateContext` | no | returns `.refuse(error)`; can't throw | no |
| apply | right after an `.accept`, in the same segment | | `inout State`, `LandContext` (events, sync, random) | **can't** | no |

The verdict is a public generic enum:

```swift
/// What `validate` decides (#1097): the input happens with this plan, or it is refused.
public enum Verdict<Plan> {
    case accept(Plan)
    case refuse(any Error)
}
extension Verdict where Plan == Void {
    /// `.accept` with nothing to pass to `apply`.
    public static var accept: Verdict<Void> { .accept(()) }
}
extension Verdict {
    /// A plan computed by code that throws: a throw becomes the refusal. Before the write, as
    /// every refusal is.
    public init(catching body: () throws -> Plan)
}
/// CanJoin's verdict: the player admitted, or the refusal.
public typealias JoinDecision = Verdict<PlayerID>
extension Verdict where Plan == PlayerID {
    public static func allow(playerID: PlayerID) -> Self { .accept(playerID) }
    public static func deny(reason: String?) -> Self { .refuse(JoinError.custom(reason ?? "join denied")) }
}
```

- **`Plan` is unconstrained, and `Verdict` isn't `Sendable`.** It never crosses an actor: validate and apply run back to back in one segment. So there is no `Plan: Sendable` source break (Review MF-1), and `refuse` can carry the `any Error` a validate throws today. The erased storage carries the plan as `Any` (§4.4).
- **`.refuse` carries the error the caller gets.** It is the error `validate` throws today, with the same mapping per entry (§4.5).
- **`JoinDecision` keeps its spelling.** `.allow(playerID:)` and `.deny(reason:)` are now `Verdict<PlayerID>` helpers, so the 8 `.deny(` sites and every `.allow` compile unchanged. `.deny`'s error is the one the facade builds today (LK:1795, KeeperOwner.swift:194).
- **`Verdict` is the type #954 uses** (D26): a chain link's validate returns it.

**The inference rule (P11, cases C1–C16).** In a multi-statement `validate`, Swift solves the statements in order. So a `return .refuse(e)` before the first `return .accept(x)` leaves `Plan` uninferred: "generic parameter 'Plan' could not be inferred". Today's throwing form doesn't have this problem, because `throw` carries no type (C8 compiles).

These spellings fail:
- C1–C4, C6, C7: guards that refuse, then accept;
- C12: the same in a resolver form.

These compile with no annotation:
- C9: the accept first;
- C11: an `if` expression;
- C13: the no-plan form, `Verdict<Void>`;
- C14 and C16: `Verdict { … }` around throwing guards.

These compile with one annotation:
- C5: `-> Verdict<P> in`;
- C10: apply's plan parameter typed;
- C15: one `Verdict<P>.refuse`.

The docs state the rule. The guard-first style writes `-> Verdict<P> in` or wraps its body in `Verdict { … }`. The migration (§11) uses whichever keeps a site's body unchanged.

### 4.3 Every entry's forms (the exact signatures)

The same three labels everywhere an entry has stages: `prepare:`, `validate:` and `apply:`. A trailing closure fills the last of them, as today. The single-closure forms keep their signatures (`_ body:`), except CanJoin's, whose closure is its validate. `Rk` stands for k resolvers:

| k | `prepare` returns | outputs passed on |
|---|---|---|
| 1 | `R1?` | `R1.Output?` |
| 2 | `(R1?, R2?)` | `(R1.Output?, R2.Output?)` |
| 3 | `(R1?, R2?, R3?)` | `(R1.Output?, R2.Output?, R3.Output?)` |

Every resolver form returns `ResolvingNode<Node, Services>` with `Rk.Dependencies == Services`, as today. `fileID:` and `line:` are omitted below.

| Entry | Forms (count) | Signatures |
|---|---|---|
| `HandleAction` | 9: k = 0, 1, 2 × (single, plan, no plan) | `(_ A.Type, _ body: (inout S, A, LandContext) -> A.Response)`; `(_:validate: (S, A, ValidateContext) -> Verdict<Plan>, apply: (inout S, A, Plan, LandContext) -> A.Response)`; `(_:validate: … -> Verdict<Void>, apply: (inout S, A, LandContext) -> A.Response)`; with resolvers: `(_:prepare: (S, A, ValidateContext) -> Rk, apply: (inout S, A, Outk, LandContext) -> A.Response)`, `(_:prepare:validate: (S, A, Outk, ValidateContext) -> Verdict<Plan>, apply: (inout S, A, Outk, Plan, LandContext) -> A.Response)` and the `Verdict<Void>` variant |
| `HandleEvent` | 9 (today 3): the same shapes, `Void` for the response | resolver forms new (§4.5) |
| `HandleServerInput` | 3 (no resolvers) | single; `validate:apply:` with `Verdict<Plan>`; `Verdict<Void>` |
| `OnInitialize` | 12: k = 0–3 × (single, plan, no plan) | `prepare: (S, ValidateContext) -> Rk`; `validate: (S, Outk, ValidateContext) -> Verdict<Plan>`; `apply: (inout S, Outk, Plan, LandContext) -> Void`; plus `onResolverFailure:` on the resolver forms, as today |
| `OnFinalize` | 4: single; prepare + apply, k = 1–3 | `prepare: (S, ValidateContext) -> Rk`, `apply: (inout S, Outk, LandContext) -> Void` |
| `OnJoin`, `OnLeave` | 4 each: single; prepare + apply, k = 1–3 | `prepare: (S, ValidateContext) -> Rk`, `apply: (inout S, Outk, LandContext) -> Void`; `ValidateContext` carries the joiner's or leaver's identity |
| `CanJoin` | 4: validate only, k = 0–3 | `(_ validate: (S, PlayerSession, ValidateContext) -> JoinDecision)`; `(prepare: (S, PlayerSession, ValidateContext) -> Rk, validate: (S, PlayerSession, Outk, ValidateContext) -> JoinDecision)` |
| `Tick`, `StateSync`, `DestroyWhenEmpty`, `AfterFinalize` | unchanged | no stages: a tick and the destroy handler must happen; sync and AfterFinalize read only |

- **Why OnFinalize, OnJoin and OnLeave have no validate.** Each must happen:
  - the land is ending (OnFinalize);
  - whether a player may join is CanJoin's decision (OnJoin, `LandDSL.swift:141`);
  - a leave always happens (OnLeave).

  A refusal would have nothing to act on. They have prepare and apply.
- **Counts.** The overload sets total 49, against 43 today. The 6 new ones are HandleEvent's resolver forms. The 9 `prepare:` forms of OnJoin, OnLeave and CanJoin replace the 9 `ContextResolver` metatype forms one for one (LandDSL+Resolvers.swift:576–707).
- **P11 models the whole set** in one module, with the typed builder and a land of 36 nodes using every form unannotated. Results:
  - typecheck 0.205–0.215 s (median 0.208 s); the same file without the land takes 0.130 s;
  - the slowest single expression is 4 ms (the budget is 200 ms, the method of the DSL plan's D0 #4);
  - a throwing body in `validate`, `prepare` or `apply` doesn't compile ("invalid conversion from throwing function …");
  - another State's node is refused.

  One timing caveat: a ternary of implicit members (`price == nil ? .refuse(e) : .accept`) took 258 ms, but only while another statement in the same builder failed to type-check. Alone, and in the green land, it was under 10 ms (T1–T4).

### 4.4 The storage: stages apart, and LandOps

**In the definition (step 2).** Every staged node stores its stages as separate closures, typed on `State`, erased on the input and the plan:

```swift
/// An entry's stages as the definition stores them (#1097).
package struct EntryStages<State: StateNodeProtocol, Output>: Sendable {
    /// Builds the resolvers to run; nil when the entry declares none. Reads; can't fail.
    package let prepare: (@Sendable (State, Any, ValidateContext) -> [any AnyResolverExecutor])?
    /// The decode check, then validate: reads the current state and the outputs.
    package let validate: @Sendable (State, Any, LandContext) -> ErasedVerdict
    /// Writes the accepted plan; can't fail.
    package let apply: @Sendable (inout State, Any, Any, LandContext) -> Output
    /// The resolvers' names, services type and site, for registration (today's `ResolverDeclaration`).
    package let resolverNames: [String]
    package let servicesType: Any.Type?
    package let site: String?
}
package enum ErasedVerdict {
    case accept(Any)          // the plan
    case refuse(any Error)    // validate's refusal
    case wrongType            // the payload isn't this entry's type (the decode stage's check)
}
```

- **The forms with no validate** store an always-accept validate: `.accept(())`, which stays inline in `Any`.
- **`.wrongType` keeps each kind's current answer:**
  - an action refuses with `LandError.invalidActionType`, as `makeActionHandler` throws today;
  - an event is skipped and logged. That is the `Bool` contract of `invokeDecoded` (LK:6534–6543), not a refusal (Review MF-1);
  - a server input traps, as `ServerInput.swift`'s precondition does.
- **The resolver outputs** are read from the context in validate and again in apply, by name, as `ResolverSlot.output(in:)` reads them today. Neither reads them twice within itself. The two-stage forms' "computed once" property (LandDSL+Resolvers.swift:101–104) becomes two dictionary reads; that is the nit's answer.
- **The plan as `Any`.** A plan of up to three words (`Void`, an `Int`, a small enum, a class reference) stays in the existential's inline buffer. A larger one costs one box per accepted input. Today it lives on the stack. It's the user's own type, so the cost is theirs, and it is stated in the docs. No allocation-budget test changes, because those lands' actions have no plan (`LandKeeperAllocationBudgetTests`: 7 for the empty tick, 10 for the tickless action).
- **The fused closures go:**
  - `AnyActionHandler.handler`, `AnyClientEventHandler.handler/.decodedHandler`, `AnyServerInputHandler.handler`, `InitializeHandler.invoke`, `OnJoinNode.handler`, `OnLeaveNode.handler`, `CanJoinNode.handler`;
  - the package fused inits (LandDefinition.swift:262/335/430, ServerInput.swift:96);
  - and with them, the one test that builds one (`LandRandomStepTests.swift:435`, rewritten onto the stages).
- **The public invokers** `AnyActionHandler.invoke` / `invokeErased` (LandDefinition.swift:373–388) and `AnyClientEventHandler.invoke` go too (public change, §7). Their 5 test users (§11) call the stages.

**LandOps (step 3)**, built once per land from the `LandDefinition<State>`, is non-generic. It holds:
- per entry (keyed as today), its stages erased on the state;
- the resolver builds;
- the state's metatype;
- the adapter's per-type factories (§5);
- the definition's non-generic parts: id, config, registries, intervals, the services type, `duplicateHandlers`.

The state is reached as follows:

| Use | How | Sites |
|---|---|---|
| apply (writes) | open the existential in place (SE-0352) as an `inout T`, `precondition(T.self == S.self)`, `withMemoryRebound(to: S.self)`: a rebind to the identical type (rev 2b (b), P8: 663 instructions, 0 mallocs boxed at -O) | every handler call of §3.2 |
| prepare, validate, CanJoin, the sync handler, AfterFinalize (read) | the existential opened as `T`, then the same identity rebind through `withUnsafePointer` | §3.2's by-value calls and resolver builds |
| `clearDirty`, hash and snapshot, the sync and settle ports, `ResolverContext.currentState` | no entry: SE-0352 opens the existential at the generic call, or the value is already `any StateNodeProtocol` | LK:6005/7678, `liveStateHash`, LK:6169/7662, `makeResolverContext` |
| `State()` | the stored metatype's `init()` | the refused read's fallback, the model's init |

**What the split buys.** The write runs in one non-throwing call. Since the throwing closures are gone, the existential is never left half-written by a throw, whatever the open-in-place shape's soundness argument. #87's partial write can't happen.

**The tests that pin it** (step 3, so the same test runs on the typed model in step 3 and on the erased one in step 4):
- buffer identity: a state with a reserved-capacity array, and an apply that writes a fixed index. The buffer's base address is unchanged across an accepted action at -Onone; only the address is held;
- stage order: a refusal writes nothing and runs no apply; an accept runs apply once with the plan validate returned. P11's `POS_RUN` is that test's shape: `refused: notFound gold: 5`, `applied: true gold: 2`, `wrong type`.

### 4.5 Behaviour per entry (what changes for a caller)

| Entry | A refusal (`.refuse(e)`) | What changes |
|---|---|---|
| action | the caller gets `e`, as for a `validate` throw today (`ACTION_HANDLER_ERROR`; a tick land's caller had its ACK). Recorded before validate, as today, so replay refuses it the same way | `resolvers:` → `prepare:` |
| client event | tickless: an error payload to the client; tick: logged, as today | resolver forms are new: an event that declares resolvers takes the action's job path (prepare at intake, resolve as a job, validate and apply in a later turn). The record gains `resolverOutputs` and `resolvedAtTick` on `ReevaluationRecordedClientEvent` (ActionRecorder.swift:977); the record fingerprint changes and replay feeds the recorded outputs. Events without resolvers keep today's path and order |
| server input | the input fails alone, nothing written, recorded, as today | none |
| OnInitialize | the initialization fails, as a `validate` throw does today (`JOIN_DENIED`, retryable, no destroy handlers) | `resolvers:` → `prepare:` |
| CanJoin | the join is denied with `e` (`JoinError.custom(reason)` for `.deny`), as a throw or `.deny` is today | the closure no longer throws: 8 `throw JoinError…` lines in 3 test files become `return .refuse(…)` (§11) |
| OnJoin, OnLeave, CanJoin resolvers | n/a | `ContextResolver` metatypes → `prepare:` building `Resolver` values (#769 R3). Output names are unchanged: both forms name an output `convertResolverTypeToPropertyName(baseTypeName)` (Resolver.swift:67), so recorded outputs keep their keys when the `Resolver` value type keeps the old type's name |
| OnFinalize | n/a | `resolvers:` → `prepare:` |

## 5. `TransportAdapter<State>` (#546): non-generic in the same shape

**The audit** (at 51ed25b4; TA = TransportAdapter.swift). `State` has a real use in four places. Everything after extraction is the non-generic `StateSnapshot`, `StatePatch` and `StateUpdate`; the encoders and the send path never see `State`.

1. **The sync-table classes** `SyncTableBroadcastDiff<State>` and `SyncTablePerPlayerDiff<State>` (SyncTables.swift:1593/1880, built at TA:1117/1135).
   - Their `planDiff`, `stageSeed`, `stageSeedIfAbsent` and `stageReseed` take `_ state: State` (SyncTables.swift:1664/1682/1945/2034/2046).
   - They are built from `State._syncTableFields() -> [SyncTableField<Self>]?` (StateNodeProtocol.swift:249/255). That puts `Self` inside a generic argument of a result, so it **can't be erased**, only used where the type is opened.
   - **A LandOps factory** builds them per type and returns an erased box (a protocol whose diff methods take `any StateNodeProtocol` and rebind inside). Their other members (`apply`, `liveDigestForm`, `viewPatches`, `lastSentSnapshot`, `isSeeded`, `kinds`, `fieldNames`, `clear`) don't mention `State` and go on the box as they are.
2. **The layout and order tables**: `SyncEngine(for: State.self)` (TA:413), `CanonicalPatchOrder.forState` and `AtomicLayoutTable.forState` (TA:1068/1071/1099). These are metatype lookups behind `ObjectIdentifier`-keyed caches; LandOps builds them once.
3. **Two downcasts** `state as? State` (TA:3094, :6615). They go: the port hands the existential on.
4. **The freeze's settled state** `DebugFreezeState<State>.Settled.state` (DebugFreeze.swift:130). It becomes `any StateNodeProtocol`.

**What opens without an entry.** Every `SyncEngine` call that takes the state takes it by value and returns non-`State` types:
- `extractBroadcastSnapshot`, `extractPerPlayerSnapshot`, `extractWithSnapshotForSync` and `lateJoinSnapshot`;
- the dirty reads;
- `computeSyncModes`.

So they open from `any StateNodeProtocol` (SE-0352). The `SyncEngine` diff calls take snapshots and patches only. StateNodeProtocol has no associated types; its only requirements that can't be called on an existential are `init()` and the two `_syncTable…` statics, which are the factory's.

**Decision: the adapter's machine is non-generic from #546's B1; its actor goes non-generic at step 8, on LandOps** (Code-1's item 3, with Code-2's #546 rev 16.3 note).
- **B1, as Code-2 proposes.** `AdapterMachine` is non-generic from the start. B1's machine is empty, so it holds no `State` anyway. The actor `TransportAdapter<State>` conforms to `TurnActor` while still generic, and sits on the lint's allow-list (§8.1 item 4) with the reason "the adapter actor's erasure is #1097 step 8". The runtime detector logs it once per core; it is log-only, so nothing fails.
  - The cost of that interim: the adapter's step path runs unspecialized for its few B1 steps. There is no adapter action path on the core in B1, so #1087's per-action cost isn't in it.
- **Step 8 (with B2 or before it).** The adapter's actor goes non-generic on LandOps' factories, as below, and the allow-list entry is removed in the same PR.
- `TransportAdapter<State>` stays a thin public facade for `LandManager<State>`, `LandRouter<State>` and `LandTypeRegistry<State>`. These hold no `State` value; they stay generic because they take the user's `LandDefinition<State>` factory.
- The adapter plan's B1 (2026-12-05-adapter-b1-b2-on-the-turn-core.md:155) declares `AdapterMachine<State>` generic, "with no type erasure or box". **That plan is to be revised:**
  - the machine is non-generic;
  - B2's commit queries carry the state as `any StateNodeProtocol` and the tables as the erased boxes;
  - the plan states that the stored part never held a `State` value.

  This is recorded as a design input on #546.
- **Cost.** Today the adapter's sync path runs generic `SyncEngine` code unspecialized (Review's should: §5's "already go through the conformance" was loose). After erasure it runs the same generic code through opened existentials: the metadata is the one the state already has, and nothing is instantiated per call. The CL arm is that shape on the core, and it measured 0 % metadata (P4).

  The measurement is the host EncodingBenchmark A/B after step 8 merges (the standing rule: on the merged SHA, never holding a merge).
- **The lint (§8.1 item 4):** `AdapterMachine` needs no entry. `TransportAdapter` has one from B1 until step 8.

## 6. The replay and reevaluation keepers (#612)

- **They share the machine.** A reevaluation keeper is `LandKeeper<State>(reevaluating:…)`, built by `ReevaluationEngine` (ReevaluationEngine.swift:302). Both keeper kinds share the non-generic `KeeperModel` and `LandOps`.
- **The legacy sites go through the table's entries.** The two legacy replay sites (ReplayLegacy:158, :824) use the same entries as the live path.
- **The replay owner's 11 keeper entries stay on the generic `LandKeeper<State>` and forward** (D14, Review's should): `awaitInitialization`, `currentState`, `replaySequenceExhausted`, `replayedInitializeRefusal`, `setReplayFailureEnd`, `setReplayPassObserver`, `setReplayRecordsPassOrdinals`, `setReplayRecordsRejected`, `stepTickOnce`, `takeRecordedPassMismatch` and `tickId`.
  - `currentState` casts at the edge.
  - The observer is stored erased, as `(Int64, any StateNodeProtocol)`; the facade wraps the caller's typed closure with `as! State` (ReplayLegacy:486). That is the observer's edge cast.
- **The replay verifier's `SyncOutput*` types stay generic** (§3.1).
- **The modify access keeps its check (should).** The replay keeper's handlers run under an actor-stored-property modify access, which release builds still check dynamically, so a re-entrant getter traps before it reads. With apply opened in place, that check stays the guard on that path.

  The comments that claim Swift's check covers the *live* path "in release builds too" are wrong: `TurnCore`'s storage is `@exclusivity(unchecked)` in release. The three Review named (LK:6201–6207, LandContext.swift:13–19, KeeperModel.swift:250–251, the last without the release claim), plus a fourth at StateNodeProtocol.swift:235–237, are fixed in step 4. Step 4 also states the invariant: the machine's state is read only inside a step, or through `TurnCore.read`.
- **Replay's semantics don't change**, except the event record of §4.5, which step 7 changes on both sides. Neither does the replay land.

## 7. Public API

Public API may change (the maintainer, for #1097). Each step's PR lists its changes, with `swift package diagnose-api-breaking-changes` against main quoted.

| Step | Public changes |
|---|---|
| 0 | `TurnDiagnostics.unspecializedStep` (SwiftStateTurns), the docs' rule |
| 1 | `LandKeeper<State>`'s nested public types move to the top level (`LifecycleKind`, `PendingLifecycleItem`, `PendingAction<ID>`, `SettleTurnOutcome`'s shape) |
| 2 | `Verdict`, `JoinDecision = Verdict<PlayerID>`; `resolvers:` → `prepare:` on HandleAction, OnInitialize and OnFinalize; `validate:` returns `Verdict<Plan>` on HandleAction, HandleEvent, HandleServerInput and OnInitialize; CanJoin's closure stops throwing; `AnyActionHandler`, `AnyClientEventHandler` and `AnyServerInputHandler` lose their public two-stage inits and invokers; `InitializeHandler`, `OnJoinNode`, `OnLeaveNode` and `CanJoinNode` change their stored shape (their public inits take stages) |
| 3, 4, 5 | none (internal) |
| 6 | the OnJoin, OnLeave and CanJoin `prepare:` forms; `ContextResolver` and the metatype forms removed (#769 R3) |
| 7 | HandleEvent's resolver forms; the record's client-event fields |
| 8 | none outside Transport's package types |

## 8. The CI guard (extends #760's `check-turns-inlinable.sh`)

Unchanged from rev 2b in substance:
- **Case 1, the keeper.** `Sources/KeeperStepBench`, a land declared outside `SwiftStateTree`, lands with step 4. Its symbols must show a non-generic `KeeperModel.handle`, and `TurnActor`'s step path specialized on `LiveLandTurns`.
- **Case 2, the adopter.** A trimmed `Benchmarks/TurnsAdopterProbe`, arms E and C, lands in step 0.
- **The standing negative control.** P9's G shape, which must report, and must fail the symbol check.
- **The budget.** `KeeperStepBench`'s per-step instruction count on the host, against a recorded budget.

**Rev 3 adds the facade and the table to what the guard covers** (Main's question 3, §12):
- **The symbol check.** Case 1 also asserts that `KeeperStepBench`'s binary has no generic (unspecialized) copy of the facade's forwarding entries on the action path. These are `LandKeeper.submitAction`, `submitClientEvent` and `submitServerInput`, named in the check's list. It also asserts that LandOps' entry closures are the ones built in `LandOps.init(definition:)`.
- **What CI can't see.** A table closure compiled generically is the CL shape: it runs with the metadata it captured at build, so its cost is in instructions, not in a symbol (P4: +0.8 %; P12: CL vs C). CI's symbol check can't price that. `KeeperStepBench`'s budget on the host does: the gate (step 4) and the recorded budget read instructions and the metadata share. A table entry that instantiates metadata per call would show up as metadata samples, as A's 36.5 % did.
- **The runtime detector covers neither** (rev 2b §8.1 item 3: it sees a generic actor only). The docs say so.

### 8.1 What the turn core provides, so the next adopter can't fall into this

Rev 2b's §8.1 stands:
1. the rule in the docs;
2. the CI symbol checks;
3. the log-only runtime detector, for the generic-actor half only, gated on `_isDebugAssertConfiguration()`, with a per-core one-shot `Bool`;
4. the source lint, `scripts/check-turns-generic-machines.py`, with an exact allow-list. Rev 3 adds that `AdapterMachine` needs no entry, while `TransportAdapter` has one from #546 B1 until step 8 (§5). D25's `@TurnMachine` macro is the compile-time check, deferred to #954.

## 9. #954's design inputs: every row

The checklist (#954 issuecomment-7429672558 and the rows appended after it) asks every plan touching flows to answer every row: handled, deferred, or not applicable.

| Row | Answer |
|---|---|
| D1 | **Handled, the stage types.** A link's stages are §4.2's. Its effect and result input are cases of the non-generic `KeeperEffect` and `KeeperInput`. A link's payload isn't state-free: `KeeperActionJobStart` (KeeperMachine.swift:494) carries a `ResolverContext` whose `currentState` is the state as `any StateNodeProtocol` (LK:4211). The seam work (ticket, re-read, exits) is #954's |
| D2 | Not applicable: phase enums are #954's |
| D3 | **Handled for the stages.** prepare, validate and apply are synchronous by type (non-async closures), so resolve is the only seam an entry has. Hiding one is a compile error (P11 MNC cases) |
| D4 | Deferred to #954. Each erased entry keeps its `site` (`fileID:line`) and kind for naming |
| D5 | Not applicable: the join prototype is #954's. Step 6's CanJoin and OnJoin forms are its stage types |
| D6 | Not applicable: the join's cancel contract is unchanged; `KeeperCoreDifferentialTests` stay green through steps 2–7 |
| D7–D10 | Not applicable: scheduling and budget rows (#1076, #954); #1097 adds no follow-up, timer or self-fed path |
| D11 | **Handled.** A single stage runs by name against a typed state: the definition's stages are callable alone (P11 `POS_RUN` runs validate and apply apart), and `LandKeeper<State>`'s init erases a typed state |
| D12 | **Handled for #1097's tests.** The new tests (buffer identity, stage order, refusal mapping, event resolvers) assert values, not timing, and wait only on turn completions; they pass on one CPU by construction. Step 7's event-resolver tests use the action path's `HoldPoints`, never timing |
| D13 | Not applicable |
| D14 | **Handled** (§6): the 11 entries stay on `LandKeeper<State>` and forward; the observer's edge cast is named |
| D15 | Not applicable: no reentrancy exception moves. Step 4 fixes the four wrong comments |
| D16, D17 | Not applicable: the ports change only their state parameter's type |
| D18 | Not applicable: the cross-core seam (#1083 §4.2.1) is unchanged; step 8 erases the adapter's state type, not its calls |
| D19–D21 | Not applicable |
| D22 | (a) Deferred to #954: a link's cost is measured on the non-generic machine. (b) Partial: the generic step path and the generic `handle` are removed; the facade's forwarding remains, priced by P12 (§12). (c) Still owed by #954: `KeeperStepBench`'s budget runs on the host, and CI runs only symbol checks |
| D23 | Not applicable: no stage stages a user-code effect before a port call. apply's context outputs are the ones today's handlers have |
| D24 | **Answered by this plan.** The types D24 names lose `<State>` (§3.1), and `LandKeeper<State>` stays as the facade. #954's plan answers its D24 against this table |
| D25 | **Compatible.** After step 4 no generic `TurnMachine` remains in `Sources/`. After step 8 no generic `TurnActor` remains: `TransportAdapter` is allow-listed from #546 B1 until then (§5). `LandKeeper<State>` and, after step 8, `TransportAdapter<State>` are plain actors, not conformers. The interim guard is step 0's |
| D26 | **Handled** (§4.2, §4.3): `Verdict` and the stage labels are #954's. #954 reviews §4.3's signatures before step 2's PR is final. The maintainer chose a result-builder spelling for #954's chain, with `Prepare`, `Validate` and `Apply` as builder components. #1097 keeps the same stage names and order, and the same closure shapes: prepare reads and returns the resolvers, validate returns `Verdict<Plan>`, apply writes and can't fail. So a chain component can wrap an entry's stage closure as it is, and a single entry stays a one-link chain |

A design input for #546 (§5): `AdapterMachine` is non-generic from B1; the actor is allow-listed until step 8 puts it on LandOps' factories.

## 10. Steps

Each step is one PR. Steps 6 and 7 don't block the performance fix and can follow step 5 in either order.

0. **The SwiftStateTurns guards** (rev 2b MF-5): the docs' rule, the log-only detector, the lint with its exact allow-list, §8's case 2 and the negative control.
1. **Hoist the nested types.** A pure move. Its proof is the existing tests; 8 test files name nested types (§11).
2. **The four-stage DSL, part 1** (public). `Verdict`; `prepare:` for HandleAction, OnInitialize and OnFinalize; `Verdict`-returning validate for HandleAction, HandleEvent, HandleServerInput and OnInitialize; CanJoin validate-only. The keeper's call sites run the stages:
   - prepare where `resolvers.build` runs today;
   - validate, then apply, where the fused `invoke` runs.

   It also includes the split storage (§4.4) and the scripted migration (§11). There is no record change. Closes #87.
3. **LandOps.** Built from the split stages at the keeper's init, with generic `apply<T>`/`validate<T>` entries. The model is still `State`-typed, and the entries are called with `T = State`. The buffer-identity and stage-order tests land here.
4. **The non-generic machine.** Rev 2b's step 3:
   - `KeeperModel.state: any StateNodeProtocol`;
   - every keeper type of §3.1 loses `<State>`;
   - the facade erases on the way in and casts at the edge;
   - `KeeperStepBench` lands with the fatal detector flag set for it alone;
   - the allow-list's keeper entries go;
   - the four exclusivity comments of §6 are fixed, and the invariant is stated;
   - the "Declared last: its size depends on the land" comment on `KeeperModel.state` (KeeperModel.swift:252) goes, since an existential's size doesn't (nit).

   **The gate:** instructions:u per action on `KeeperStepBench`, plain and resolved. X (step 4's build) must be within 5 % of M on both kinds. Suspects on a miss, ranked:
   1. the facade's hops, which P12 prices;
   2. the edge cast and the existential opens;
   3. the table's indirect calls;
   4. a plan boxed in `Any` (only for actions with a plan).

   A miss holds the step and goes to the maintainer with the profile. The host's EncodingBenchmark A/B runs after the merge.
5. **The keeper's symbol case**, with §8's facade and table checks.
6. **The four-stage DSL, part 2 (#769 R3).** OnJoin, OnLeave and CanJoin take `prepare:` with `Resolver` values. `ContextResolver` and the 9 metatype forms are removed. The 21 conformers become `Resolver` values; there are 39 `resolvers: X.self` sites.
   - Output names are unchanged (§4.5). Recorded fixtures replay unchanged, and the step's test replays one.
7. **Client events gain resolver forms.** The job path for an event with resolvers, the record fields and the replay feed. Tests:
   - an event with a resolver: tickless and tick, live and replay;
   - an event without one: order unchanged;
   - a refused event with outputs: recorded and refused the same way in replay.
8. **The adapter's actor on LandOps** (§5), with #546's B2 or before it. #546 B1 lands first with a non-generic `AdapterMachine` and the actor allow-listed; this step removes the entry.

Size: steps 1, 2 and 4 are wide but mechanical. Steps 2, 3 and 7 are the design steps.

## 11. Test migration

Counts by `grep -F` over `Tests/**/*.swift` at 51ed25b4. They are files / lines; Main's counts were taken with another pattern, and the differences are small.

| Reference | Files / lines | Changes in | How |
|---|---|---|---|
| `LandKeeper<` | 173 / 641 | none | `LandKeeper<State>` keeps its name, its inits and its typed API (§4.1). Tests build and drive the facade exactly as today; most of the 173 files don't change |
| `LandKeeper<X>.Nested` | 8 files (`InitializeResolving` 4, `SettleTurnOutcome` 3, `SettleFence` 3, `PendingItem` 3, `LifecycleFlagsForTesting` 3, 8 others once or twice) | step 1 | the hoisted names, mechanically |
| `LandKeeper(` | 32 / 51 | none | as above |
| `LandDefinition<` | 133 / 263 | none | the definition stays generic |
| `KeeperModel`, `LiveLandTurns`, `KeeperInput`, `KeeperReply`, `KeeperAnswer`, `KeeperBehavior`, `KeeperDifferentialRead` with `<…>` | 10 files: `KeeperModel<` 47, `LiveLandTurns<` 10, `KeeperInput<` 8, `KeeperReply<` 5, `KeeperAnswer<` 4, `KeeperDifferentialRead<` 3, `KeeperBehavior<` 1 | step 4 | the internals tests: `KeeperCensusTests`, `KeeperCoreDifferentialTests`, `KeeperCorePathTests`, `KeeperPlainFormsConformanceTests`, `RemovePendingItemsTests`, `ShutdownTurnTests`, `LandKeeperAllocationBudgetTests`, `IntakeAdmittedMembershipTests`, plus the turns tests' `MembershipActor` and `ModelHoldsLintTests` (names only). They drop `<State>`; a test that reads `model.state` as `State` casts. Their assertions don't change |
| `resolvers:` (closure forms: HandleAction 54, OnInitialize 25, OnFinalize 6) | 53 / 139 in Tests, 6 in Examples/Tools/Benchmarks | step 2 | **scripted:** the label `resolvers:` becomes `prepare:` where the argument is a closure. The script matches the call by its entry name (a SwiftSyntax pass, as the DSL plan's D2 tool did, kept in `Tools/Codemods/` for the PR and deleted in its last commit). A re-run is a no-op, and re-running at the base reproduces the commit |
| `resolvers: X.self` (OnJoin 16, OnLeave 14, CanJoin 6 forms) | 39 sites, 21 `ContextResolver` conformers | step 6 | **by hand,** listed by the step 2 script: a `ContextResolver` that reads only the context becomes a `Resolver` value built in `prepare:` (#769 R1's rewrite, already done for actions) |
| `validate:` | 10 / 32 in Tests, 2 in Examples | step 2 | **by hand** (34 sites): `throw e` → `return .refuse(e)`, `return p` → `return .accept(p)`, with `-> Verdict<P> in` where a refusal comes first (§4.2), or the body wrapped in `Verdict { … }` where it calls throwing code |
| `CanJoin` throwing bodies | 3 files / 8 `throw JoinError…` lines | step 2 | by hand, `return .refuse(…)`. The 8 `.deny(` and every `.allow(` compile unchanged |
| `AnyActionHandler`, `.invoke(`, `invokeTyped`, `invokeErased`, `InitializeHandler` | 6 / 7, 4 / 8, 1 / 2, 1 / 3, 1 / 4 | step 2 | rewritten onto the stages (`validate` then `apply`) |
| `HandleEvent(` | 38 / 83 | none, until step 7 adds forms | |

**What asserts behaviour, and what reaches internals:**
- **Behaviour.** Every test that builds a land with the DSL and drives `LandKeeper<State>` or the adapter asserts behaviour, and its assertions don't change in any step. That includes #1090's ports of the actor-path tests (#1092): they drive the facade.
- **Internals.** The 10 files above reach `KeeperModel`, `LiveLandTurns` or the machine's inputs. They change type spellings in step 4, not assertions.
- **The two DSL steps change how a test declares a handler,** not what it asserts. Step 2's scripted commit and its by-hand commit are separate, so Review can check the mechanical part apart.

**D25 compatibility.** The tests keep constructing through `LandKeeper<State>`. That is an actor facade, not a `TurnMachine`, and no generic machine is introduced for tests: the facade drives the same non-generic `KeeperModel` production runs. There is one path: tests and production share the facade, LandOps and the machine, so there's nothing like the actor path K2-3 deleted. D25's macro, rejecting a generic machine, finds none.

## 12. The generic facade's own cost, and the guard's reach (P12)

Main's three questions for the maintainer, answered with P12's numbers. P12 extends the adopter probe (`wip/1087-turns-adopter-probe` @ 10444069) with three arms over C's non-generic core:
- **CF:** a generic facade actor `FacadeLand<State>` in the library. It builds the table inside itself, generically (`libraryBuilt`, as LandOps would be built in `LandKeeper<State>.init`), and forwards with the two awaited hops `LandKeeper.submitAction` makes (`startOwned`, then the submit, LK:2734).
- **CFN:** the same forward, `nonisolated`: no hop onto the facade itself.
- **CFI:** CFN `@inlinable`.

k instructions:u per action, median of 3 (the adopter probe's land-shaped machine on SwiftStateTurns, 200,000 actions):

| Arm | plain | CMO | metadata (plain / CMO) | the core's loop samples |
|---|---|---|---|---|
| C: the app builds the table, the app calls the core | 20.90 | 20.91 | 0 % / 0 % | all specialized |
| CL: the library builds the table generically | 21.07 | 20.90 | 0 % / 0 % | all specialized |
| **CF: CL behind a generic facade actor, two hops** | **21.66** | **21.49** | 0 % / 0 % | all specialized |
| CFN: CF's forward nonisolated | 22.58 | 22.53 | 0 % / 0 % | all specialized |
| CFI: CFN `@inlinable` | 22.56 | 22.34 | 0 % / 0 % | all specialized (0.1 % generic, plain) |

1. **The table built inside the generic facade.** No metadata per call. CL against C costs +0.17 k (+0.8 %) in the plain build and nothing under CMO, with 0 % metadata in both. The table's closures run generic code, but with the metadata they captured when the table was built, once, so nothing is instantiated per call. The table can stay built in `LandKeeper<State>.init` from the `LandDefinition<State>`, with no `@inlinable` builder and no user-module code.
2. **The facade's residual cost.** The facade's own cost is CF − CL: +0.59 k plain and +0.59 k CMO per action, with 0 % metadata. It is the two awaited hops, not generic code: the facade's entries show 0.06–0.14 % of samples each.
   - Against the keeper's floor M (177.7 k plain), that is 0.3 %, well inside step 4's 5 % gate.
   - **`@inlinable` doesn't remove it.** CFI is no better than CFN (22.56 vs 22.58 plain). Both are worse than CF by about +0.9 k, because a nonisolated async forward from a generic type hops through the global executor (`swift_task_switch` 2.68 % and `swift_task_enqueue` 0.55 % of CFN's samples). Making the forward `@inlinable` would expose the facade's stored core (`@usableFromInline let core`) and every type in the forward's signature, and it buys nothing here.
   - **Recommendation:** keep the facade's entries isolated and not inlinable, as today. If a later profile shows the hop, the remedy is one hop instead of two: forward `startOwned` inside the core's submit, not in the facade. That isn't `@inlinable`.
3. **How the guard catches a fallback in the facade or the table:** §8. A generic copy of a forwarding entry is a symbol, so CI catches it. A table closure compiled generically runs on captured metadata (CL), so it costs instructions, not metadata. Only the host budget (`KeeperStepBench`) prices it, and the gate's 5 % holds it.

## 13. Open questions for the maintainer

- **Q1 (answered).** C, not E.
- **Q2.** `LandKeeper<State>` stays the public generic facade. P12 answers its cost; the question is in §12's recommendation.
- **Q3 (answered).** MF-1 (a), with the four-stage DSL.
- **Q4.** Should client events with resolvers (step 7) take the action's job path, with the record change of §4.5? The alternative is to drop "client events gain resolver forms" from #1097 and leave events resolver-free, which needs no record change.
- **Q5.** The inference rule of §4.2. Is a guard-first `validate` writing `-> Verdict<P> in` acceptable, or should the docs steer to `Verdict { … }` with throwing guards?

## Probes

Environment, unless a line says otherwise: Swift 6.4.3 (`swift:6.4.3-noble`; perf runs in `sst-perf:6.4.3-noble`), x86_64 Linux, release, CPUs 10–11, no network. Reads were at 66e5b60f for P1–P10 and at 51ed25b4 for rev 3.

- **Rev 3's reads (51ed25b4).** The State-typed sites of §3.1, §3.2 and §6, and the adapter audit of §5, were re-run by grep and read at 51ed25b4. Counts:
  - 17 generic types in Runtime; 35 nested types, of which 5 carry `State`;
  - 12 in-place handler sites;
  - `<State>` appears 154 times on 121 lines of KeeperMachine.swift.
  The test counts of §11 come from `grep -F` over `Tests/**/*.swift`.
- **P1–P10:** as in rev 2b; their texts follow unchanged.
- **P11, the four-stage DSL type-checks (rev 3).** `2026-12-05-concrete-keeper-actor-p11.swift` (next to this plan; the run recipe is in its header). It is a one-module model of the DSL:
  - the typed builder;
  - `Verdict`;
  - every entry's overload set as §4.3 lists it (49 forms);
  - erased stage storage;
  - a land of 36 nodes using every form.

  Run with `swiftc -typecheck` in `sst-dev64` (`swift:6.4.3-noble`, 12 CPUs):
  - `-warn-long-expression-type-checking=200`: exit 0, no warning. The three slowest expressions at the 1 ms threshold are 4, 4 and 4 ms.
  - Typecheck time, 7 runs, sorted: 0.205 0.205 0.206 0.208 0.208 0.209 0.215 s. The same file without the land: 0.128 0.129 0.129 0.130 0.130 0.130 0.131 s.
  - Must-not-compile, first error:
    - `MNC_THROW_IN_VALIDATE`: "invalid conversion from throwing function of type '(GameState, Buy, ValidateContext) throws -> Verdict<Item>' to non-throwing function type '(GameState, Buy, ValidateContext) -> Verdict<Item>'";
    - `MNC_THROW_IN_PREPARE`: "… throws -> Price?' to non-throwing function type …";
    - `MNC_THROW_IN_APPLY`: "… '(inout GameState, Buy, LandContext) throws -> Buy.Response' … to non-throwing function type …";
    - `MNC_OTHER_STATE`: "cannot convert value of type 'LifecycleNode<OtherState>' to expected argument type 'LifecycleNode<GameState>'".
  - Inference, errors per case: C1=2 C2=2 C3=2 C4=2 C5=0 C6=2 C7=2 C8=0 C9=0 C10=0 C11=0 C12=2 C13=0 C14=0 C15=0 C16=0. The failing cases' errors are "generic parameter 'Plan' could not be inferred" and "cannot infer type of closure parameter 'plan' without a type annotation". The case list is in the file.
  - `-DPOS_RUN` output: `refused: notFound gold: 5`, `applied: true gold: 2`, `wrong type: not this handler's payload`, `nodes: 36`.
  - The ternary timing (T1–T4, 3 runs each): no expression over 10 ms, alone or in place in the land. The 258 ms seen once was in a run where another statement of the same builder failed (C12's shape, since annotated).
- **P12, the generic facade (rev 3).** Branch `wip/1087-turns-adopter-probe` @ 10444069, `ARMS="C CL CF CFN CFI" ./run.sh 200000`, the build offline from resolved dependencies. Builds offline from dependencies resolved before the run (`swift package resolve` per build path), in `sst-perf:6.4.3-noble`, CPUs 10–11, `--network none`. The new arms are in `ProbeLib/ProbeMachine.swift` (`FacadeLand<State>`: `act`, `actNonisolated`, `actInlinable`) and in `ProbeApp/main.swift`. Per-run instructions:u per action:
  - plain: C 20902.9 / 20897.5 / 20897.6; CL 21139.5 / 21065.0 / 21065.9; CF 21657.0 / 21654.6 / 21655.8; CFN 22600.4 / 22580.8 / 22584.2; CFI 22562.2 / 22558.2 / 22629.0;
  - CMO: C 20908.8 / 20908.9 / 20900.3; CL 20905.3 / 20902.8 / 20903.6; CF 21463.8 / 21493.4 / 21491.1; CFN 22539.9 / 22530.6 / 22420.4; CFI 22324.7 / 22340.0 / 22392.3.

  `bucket.txt`: metadata 0.0 % in all ten builds and arms; the core's loop samples specialized in all, with generic 0.0 % except CFI plain at 0.1 %. CFN's report: `swift_task_switch` 2.68 %, `swift_task_enqueue` 0.55 %, `swift_task_enqueueGlobalImpl` 0.11 %. `FacadeLand`'s entries have no specialized copy in the binary's symbols: they run generic, at 0 % metadata. Outputs are archived as `code3-runs/adopter-1087/out4-cf` on the 7600X.

### Rev 2b's probes (P1–P10), unchanged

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
- **Arm CF** (rev 2b: "not yet run"): run in rev 3 as P12.
