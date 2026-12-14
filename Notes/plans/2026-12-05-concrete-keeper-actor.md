# Specialize the keeper's action path: C, with LandOps as the land's single erasure point (#1097)

Rev 4.1, 2026-12-09 (rev 4, 2026-12-08, with a second reader's audit folded into §4.7: §4.7.2, §4.7.3, §4.7.4 and the new §4.7.12). Plan only. Base: main 51ed25b4 (#1089, K2-3, merged); every anchor below is at that commit, except §4.7's, which are at d883cccd (they are re-anchored on main after PR C, #1128, merges).

**What rev 4 folds.** Review's round 1 on rev 3.4 (#1129, NOT GO: 10 must-fix, 10 should, 4 nits), in §4.7:
- **Replay** re-runs only the land's validate. The framework's dispositions are recorded as facts in the 3.8 `"join"` event, with the requested and the accepted ID (MF1, MF2). A refused join reaches the rejected list (MF3). Conversions keep their source version (MF4).
- **Ordering.** The old session is retired in the keeper's removal segment through the transport port, not the membership queue (MF5). An attempt completes exactly once, through a phase in turn state (MF6, §4.7.11).
- **Lifecycle.** The empty-room timer re-arms when the last reservation ends (MF7). A leave that queues no input ends in its removal segment (MF8).
- **Tests.** The tests hold at an unstepped tick or a debug apply gate, and the manual-tick drivers are inventoried (MF9).
- **Eligibility.** A verified attempt's claim lasts until the attempt ends (MF10).
- **The reconnect:** option B, docs only, the maintainer's decision of 2026-12-08.

**What rev 3.4 folded.** Step 6's plan round (§4.7): #1109's ten items and the design rows D1–D8 of its re-anchoring (#1109, issuecomment-7504663312), with the maintainer's three decisions of 2026-12-08. The record's marker is metadata minor 3.8, not 3.6 (D1); a leave and the join it releases share a tick turn today, and step 6 builds the separation (D2); `AdapterErrorMapping.mapJoinFailure` gains two arms (D3). Two probes (P-2a, P-7) run before the round closes (§ Probes); D1's refusal is verified by reading. A second reviewer's early read of rev 3.4 (no must-fix) is folded: replay runs the join's validate with its inputs recorded (§4.7.5), the retirement's order on a successful takeover (§4.7.4), the cancel at the fence's re-checks (§4.7.2), and the fast reconnect without the opt-in (§4.7.3, a recommendation for the maintainer).


**What rev 3.3.2 folds.** Code-2's cross-read (through Main): the join's turn also refuses an accepted player whose leave is in flight (§4.6, order step 4.3 and the mapping lands' cost).

**What rev 3.3.1 folded.** Review's preliminary read of rev 3.3 (no must-fix; the verdict waits for Codex high), its shoulds, all in §4.6 and §7:
- a takeover whose old leave is dropped (its resolver failed or timed out): the join proceeds, and the land can see it;
- identity: every entry point that sets `isVerified`; the opt-in moves from `NIOLandServerConfiguration` to the land's `AccessControl`, so it reaches every keeper whatever hosts it; who relies on reconnect by name (the maintainer's confirmation of the default is pending, through Main);
- the mapping lands lose the takeover, a stated cost;
- §7's step 6 row lists the new public API, and `JoinError.alreadyJoined` breaks exhaustive switches;
- a docs line on what a save in the leave's resolve sees.

**What rev 3.3 folded.** The maintainer's decisions of 2026-12-06 (through Main), and Review's verdict on rev 3.2 (issuecomment-7450124818: no must-fix outside the takeover; rev 3.1's must-fix closed):
- **a foundation rule,** stated as §4.2's invariant: for every handler and every #954 link, validate and apply run back-to-back in one turn segment, and the framework never awaits between them. A design that collides reshapes to fit; it never re-runs validate or adds an exception. Rev 3.2's validate re-run is withdrawn;
- **the takeover** (§4.6, rewritten, again to be read in full), after Review's early input (a reconnect's lost update): the old session's leave completes fully, its resolve and its apply, before the new join's prepare; then the join's validate and apply in one turn. A takeover needs a verified identity; an unverified rejoin is refused unless the land opts in;
- **Review's two shoulds on rev 3.2:** which old records stop replaying, with a format-minor marker (§4.6, Replay), and what an observer's join on a reevaluation keeper runs (§4.6, "An observer's join").

Validate stays pure, with rev 3.2's moves of CanJoin's effects.

**What rev 3.2 folded.**
- **A plan change, to be read in full: the join handler (§4.6, new).** The maintainer's direction (2026-12-06, through Main): CanJoin and OnJoin merge into one join handler, a one-link chain like an action, so every resolve runs before any write. Main's addendum: a validate that can run twice must be free of side effects, so the join's validate takes the read-only `ValidateContext`, which reverses rev 3.1's answer to rev 3's MF-3 (§4.6 lists what the affected tests pin and where each effect goes). The merge is step 6, and PR B now leaves CanJoin and OnJoin alone (§10).
- **Review's NOT GO on rev 3.1** (issuecomment-7449986347), one must-fix: M's recipe also needs the driver in the library (§10 PR C), with evidence that M specialized, the statistic, and pinned flags. Its shoulds and nits are folded where they land: the legacy join mapping (§4.6), the non-generic resolver metadata and the public inits (§4.4, §7), the settle outcomes' `Sendable` and the owner box keeping `AnyObject` (§3.1, §4.4), §12's stale sentence, P9 re-run with `-assert-config Debug` (§8.1), step 6's per-entry services (§4.6), `onResolverFailure` on the chain start (§10), and the census label (§3.2).
- **Code-2's finding from #954's P9** (through Main): inside `Rules`, the Plan/Void validate pair plus an unannotated ternary turned a seam error elsewhere in a 16-link chain into "unable to type-check this expression in reasonable time". The rule (§4.3): single handlers keep the pair and the unannotated shorthand, because P13's E1–E3 show the error lands on the right handler in 0.3 s; a multi-link #954 Flow link writes its verdict type.

**What rev 3.1 folded.** Review's NOT GO on rev 3 (issuecomment-7449721016), with its seven must-fix items, shoulds and nits, and the maintainer's four decisions of 2026-12-06 (through Main):
- **The spelling** (§4.3): data and structure use the result-builder DSL (`Land`, `Rules`); a process uses the chaining API, never two spellings. A handler's stages are a one-link chain with trailing closures, the method named after the first stage: `HandleAction(X.self).prepare { } validate: { } apply: { }`. The closure-only `HandleAction(X.self) { }` stays as the apply-only shorthand. P13 re-runs P11 on this spelling.
- **Q4, client events stay resolver-free** (§4.5): they are notifications, and work that needs a resolver uses an action. Rev 3's step 7 and its record change are dropped, not deferred. HandleEvent has no prepare stage.
- **Q5, the inference rule's spelling** (§4.2): `-> Verdict<P> in` is the documented primary form for a guard-first validate; `Verdict { … }` around throwing guards is the secondary form, for migrating today's throwing validates.
- **Three main-line PRs** (§10): A = steps 0 + 1, B = steps 2 + 3, C = steps 4 + 5; each merges before the next opens. Step 6 and step 8 follow as their own PRs. Step 4's M is built from PR B's merged main (§10).

| Review rev 3 | Where rev 3.1 answers it |
|---|---|
| MF-1 `JoinDecision` Sendable; `.allow`/`.deny` patterns | §4.2 (`Verdict: Sendable where Plan: Sendable`), §11 (22 pattern sites) |
| MF-2 CanJoin's two refusal routes | §4.6 (rev 3.1 had it in §4.5): `.refuse` takes the throw route; what changes on the client; the tests |
| MF-3 CanJoin's context | rev 3.1 kept CanJoin's scoped `LandContext`; rev 3.2 reverses it with the pure validate (§4.6) |
| MF-4 the erased entry's type | §4.4: `StagedEntry`/`JoinEntry`, protocols with generic methods; P13 `POS_RUN` calls one entry with `T == State` and on an opened existential |
| MF-5 the settle outcome; LandOps' missing edges | §3.1 (`LandSettleTurnOutcome<State>`), §4.4 (the edges) |
| MF-6 the facade symbol check | §8: the facade is generic by design, priced by the budget, not a symbol |
| MF-7 step 4's M | §10 PR C: M built from PR B's merged main, recipe and commands |

**What rev 3 folded.** Rev 3 folds the maintainer's decisions of 2026-12-05 on #1097:
- **C, not E** (issuecomment-7438694095).
- **Public API may change where needed** (issuecomment-7439576693). There are no external users, so there are no deprecations and no typealias bridges, and each step's PR lists its public changes.
- **LandOps is the land's single erasure point.** It is built once per land and shared by `KeeperModel` and the adapter's machine. Only `LandKeeper<State>` and `TransportAdapter<State>` stay, as thin generic facades (issuecomment-7439593365, §5).
- **MF-1 goes to option (a): split the storage, and unify the DSL on four stages** (issuecomment-7439689507, §4.2–§4.5). The stages are decode / prepare / resolve / validate / apply. `resolvers:` becomes `prepare:`, validate returns accept or refuse, and OnJoin, OnLeave and CanJoin move off `ContextResolver`. (Rev 3 also gave client events resolver forms; Q4 dropped that in rev 3.1.)
- **#87 is closed by types** through this (#87, 2026-12-06): after step 2 no handler stage can throw after it writes. What that does and doesn't cover is in §4.5: a later failure of an accepted input (its response encode, its sync) still ends the land with the write kept, as today.

It also folds:
- Review's shoulds and nits on rev 2 (issuecomment-7439551422; §3, §6, §8, §9);
- Main's two additions: the test migration (§11), and the facade's own cost with the guard's reach (§12, probe P12);
- Code-1's three items before step 1: no typealias bridges (§4.1, §7); the State-carrying lifecycle types and how each goes non-generic (§3.1); the adapter's actor allow-listed from #546 B1 until step 8, with a non-generic `AdapterMachine` (§5);
- a full answer to #954's design-input checklist, D1–D26 (§9).

Rev 2b's open-in-place (b) is not withdrawn. It remains the way the erased **apply** reaches the state (§4.4), because it costs no allocation (P8). What changes is the storage: the stages are stored and called apart.

## 1. Summary

Since #1074, a land's action runs through unspecialized generic code, because the keeper's actor and machine are generic over the user's `State` and compiled in `SwiftStateTree`. The evidence (§2) still settles the line: **C for the whole machine**. `KeeperModel`, its inputs, effects, replies and answers, `KeeperBehavior` and `LiveLandTurns` become non-generic. The state is held as `any StateNodeProtocol`, and the State-dependent operations go through one per-land table, `LandOps`, built from the `LandDefinition<State>`.

Rev 3 widens three things:
- **LandOps serves the adapter too.** `TransportAdapter<State>`'s State-dependent work is four sites (§5): the sync-table classes, the layout tables, two downcasts and the freeze's settled state. All four fit LandOps. The adapter's machine is non-generic from #546's B1; its actor goes non-generic in the same shape at step 8, with #546's B2 (§5).
- **The DSL gets one shape for every staged entry** (§4.2–§4.3). Entries have up to four stages:
  - `prepare`: sync, reads, can't fail;
  - `resolve`: async; the only stage that throws;
  - `validate`: sync, reads, returns `Verdict<Plan>`;
  - `apply`: sync, writes, can't fail.

  The definition stores each entry's stages behind one erased entry (§4.4), and LandOps collects them. P13 shows the whole overload set, in the chain spelling, type-checks in a 26-node land inside `Rules {}` and `Lifetime {}` with no expression over 4 ms. It also confirms one inference rule users must know (§4.2): a `return .refuse(…)` before the first `.accept(x)` leaves `Plan` uninferred.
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
- **P11:** the four-stage DSL type-checks, in rev 3's labelled-init spelling (§4.2).
- **P13 (rev 3.1):** the same in the chain spelling, with the erased entry of §4.4 run (§4.2–§4.4).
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
| `SettleTurnOutcome` (LK:1711) | `.settled(state: State, …)` | two types (Review MF-5). The core's: `package enum KeeperSettleTurnOutcome: Sendable { case settled(state: any StateNodeProtocol, tickId: Int64, membershipEpoch: UInt64, planned: Bool); case timedOut, released; case closed(LandFailure?); case refused(InTurnSettleRefusal); case failed(LandFailure) }`. The facade's: `package enum LandSettleTurnOutcome<State: StateNodeProtocol>: Sendable`, the same six cases with `state: State` (`State` is `Sendable` through `StateNodeProtocol`). Both conform to `Sendable`, as today's outcome does: the core's travels in `KeeperAnswer: Sendable`, the facade's crosses `forwardSync` (Review's should on rev 3.1). `LandKeeper.settleTurn(via:fence:) -> LandSettleTurnOutcome<State>` (LK:1743) maps every case one for one, casting `state` with `as! State` in `.settled` and passing the five others through; it is the only map. `TransportAdapter<State>` (TA:6509–6523) reads the typed outcome until step 8, then the core's. KCD's reads take the core's type at :4024–4037; its settle helper at :5320 serves both paths (:5343 on `LiveLandTurns`, :5391 on the facade), so it takes both types (nit) | `KeeperAnswer.settle` (:610), KeeperOwner.swift:93, TA:6509/6522, KCD |
| `TwinSource` (LK:2214) | `model: KeeperModel<State>` | holds the non-generic `KeeperModel` | KeeperOwner.swift:677/682, LK:2222 |
| `DrainRequest`, `InitializeRequest` | through the three above | follow them, with no field of their own changed | |

The new names drop `LandKeeper<State>.` and take a `Keeper` prefix where the bare name would be ambiguous at the top level (`KeeperSettleTurnOutcome`, `KeeperSettleFence`). `AfterFinalizeStep`'s wrapper casts the snapshot to an owned `S` (`snapshot as! S`, a copy) before it awaits the handler: the pointer rebind the reads use gives no borrow that lives across an `await` (Review's should). Step 1 moves the types without changing their fields. Step 4 changes the fields as above.

| Stays generic | Why |
|---|---|
| `LandKeeper<State>` | the public, typed facade: `currentState() -> State`, `LandDefinition<State>` in, the tests' entry (§11, §12) |
| `TransportAdapter<State>` | the same, for the transport (§5) |
| `SyncOutputShadow`, `SyncOutputReplayDriver`, `SyncOutputDriverBox` | the replay verifier, built per land by `ReevaluationEngine` and off the live path. They hold `State` values (`window: [Int64: State]`, SyncOutputVerifier.swift:722) and a `SyncEngine(for: State.self)`. Nothing here needs them erased; #612 decides their shape |
| `LandDefinition<State>`, `LifetimeHandlers<State>`, the DSL's node types | the user's typed declaration. LandOps is built from them (§4.4) |

Everything else in the first list loses `<State>`. `TwinSource` and `KeeperDifferentialRead` hold the non-generic `KeeperModel`. `KeeperOwner` and its boxes follow `LiveLandTurns`.

### 3.2 Every site that uses `State` itself (re-run; rev 2's misses folded)

**Handler calls on the model's state, in place: 11 sites** (rev 3 said 12, counting ReplayLegacy:158, which is the initialization; nit):
- LandKeeper.swift: :6334 (OnInitialize), :6360 and :6383 (OnJoin and OnLeave), :6467 (action), :6534 (event), :6575 (server input), :6754 (tick), :7012 (OnFinalize) and :7433;
- LandKeeper+ReplayLegacy.swift: :824 (tick) and :158, the replayed OnInitialize, which calls the handler with `&m.state` (nit: it belongs in the census under that label; the count of 11 includes it).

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
- `KeeperSettleTurnOutcome.settled` carries `any StateNodeProtocol` inside the keeper. The facade's `settleTurn` (LK:1743) maps every case to `LandSettleTurnOutcome<State>`, which its Transport caller reads (TransportAdapter.swift:6522), until step 8 erases that caller too (§3.1).
- No macro and no generated actor (§4 of rev 2b, upheld). D25 (§9) leaves the `@TurnMachine` macro to #954.

### 4.2 The four stages and the verdict

| Stage | When | Reads | Writes | Fails | Async |
|---|---|---|---|---|---|
| decode | framework, at intake (live) or record read (replay) | the payload | no | a payload that doesn't decode is dropped or refused, as today | no |
| prepare | at admission, in the turn that takes the input | `State`, the input, `ValidateContext` | no | **can't** | no |
| resolve | the resolvers prepare returned, as one job off the actor | services | no | **throws**: the only stage that does | yes |
| validate | in the applying turn, against the **current** state | `State`, the input, the outputs, `ValidateContext` (CanJoin: its scoped `LandContext`, §4.5) | no | returns `.refuse(error)`; can't throw | no |
| apply | right after an `.accept`, in the same call (§4.4) | | `inout State`, `LandContext` (events, sync, random) | **can't** | no |

The verdict is a public generic enum:

```swift
/// What `validate` decides (#1097): the input happens with this plan, or it is refused.
public enum Verdict<Plan> {
    case accept(Plan)
    case refuse(any Error)
}
/// `JoinDecision` crosses actors (rev 3.1, Review MF-1); `any Error` is `Sendable`.
extension Verdict: Sendable where Plan: Sendable {}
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
    /// The message is the router's for a denial today ("Join denied", LandRouter.swift:1184).
    public static func deny(reason: String?) -> Self { .refuse(JoinError.custom(reason ?? "Join denied")) }
}
```

- **`Plan` is unconstrained; `Verdict` is `Sendable` when its plan is** (rev 3.1, Review MF-1). Rev 3 said `Verdict` never crosses an actor. A plan doesn't: validate and apply run in one call (§4.4). But `JoinDecision` does: it is stored in the `Sendable` structs `KeeperJoinDecided` and `KeeperJoinOutcome` (KeeperJoinTypes.swift:26–37), carried by `KeeperReply.join`, and returned from `LandKeeper.join` and `LandKeeperProtocol` (LK:1828–1860, LandKeeperProtocol.swift:24–30). The conditional conformance compiles with `Plan` unconstrained (P13), so there is still no `Plan: Sendable` source break.
- **`.refuse` carries the error the caller gets.** It is the error `validate` throws today, with the same mapping per entry (§4.5).
- **`JoinDecision` keeps its constructors, not its patterns.** `.allow(playerID:)` and `.deny(reason:)` are now static helpers, so every construction compiles unchanged, but they can't be patterns. The 22 `case .allow` / `case .deny` match sites (5 in Sources, 17 in Tests) become `.accept(let id)` / `.refuse(let e)` (§11). After §4.5's routing most of the Sources sites go.
- **`Verdict` is the type #954 uses** (D26): a chain link's validate returns it.

**The invariant** (the maintainer's foundation rule, 2026-12-06, rev 3.3). For every handler, and every link of a #954 Flow, **validate and apply run back-to-back in one turn segment: the framework never awaits between them.** Async work goes before validate (prepare and resolve) or after apply (an effect the apply issues, a sink). A design that collides with the rule is reshaped to fit; it never re-runs validate and never adds an exception. §4.6's takeover is the first case reshaped. The guards:
- **structural:** a validate closure is called only from the entry's `validateApply` (§4.4) and the join entry's `decideApply` (§4.6), both non-`async` methods called from a turn body, itself a non-`async` `mutating func` ("a segment never awaits", LK:2611);
- **compiler** (step 3; replaces rev 3.3's lint, Review on #1116 agreed): `TypedEntry`'s five stored stages (`prepareStage`, `outputs`, `validate`, `apply`, `respond`) are `private`, so only `StagedEntry.swift` can call a stored validate, and it does so only inside `validateApply`. Neither method can be `async`: a non-`async` protocol requirement can't be witnessed by an `async` method. A type rule beats a source lint for an honest mistake. A test that the stages stay `private` keeps the guard from being widened back;
- **debug** (step 6, with the join entry; not in PR B or PR C): the turn driver asserts at each await it performs that no verdict is open (a counter on the turn side, raised when a validate returns and lowered when its apply or refusal finishes), so a later change that splits the two fails in every debug test that crosses it.

**The inference rule (P11 and P13, cases C1–C16).** In a multi-statement `validate`, Swift solves the statements in order. So a `return .refuse(e)` before the first `return .accept(x)` leaves `Plan` uninferred: "generic parameter 'Plan' could not be inferred". Today's throwing form doesn't have this problem, because `throw` carries no type (C8 compiles). P13 gives the same split in the chain spelling, with `@Sendable` stage closures under `-swift-version 6`:

These spellings fail:
- C1–C4, C7: guards that refuse, then accept;
- C6 (a chain outside a builder): "cannot infer type of closure parameter 'plan'";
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

**The documented forms (the maintainer, Q5, 2026-12-06).** A guard-first validate writes `-> Verdict<P> in`; that is the primary form in the docs. `Verdict { … }` around throwing guards is the secondary form, for migrating today's throwing validates. The migration (§11) uses whichever keeps a site's body unchanged.

### 4.3 Every entry's forms, in the chain spelling (the maintainer, 2026-12-06)

**The rule.** A handler's stages are a one-link chain. The entry's call starts it (`HandleAction(X.self)`, `OnInitialize()`, `CanJoin()`), and one method call, named after the first stage present, takes every stage as a trailing closure: `.prepare { } validate: { } apply: { }`, `.prepare { } apply: { }`, `.validate { } apply: { }`. The closure-only call, `HandleAction(X.self) { state, action, ctx in }`, stays as the apply-only shorthand: it is today's form, unchanged.

**Two kinds of default, kept apart.**
- **Omitted stages.** A stage left out takes the framework's default: no `prepare`, nothing is resolved; no `validate`, the input is accepted with no plan (`Verdict<Void>.accept`); the closure-only call is apply alone. So every chain ends in `apply` (CanJoin: in `validate`). A chain's start alone is not a node: `HandleAction(X.self)` with no stage doesn't build (P13 `MNC_BARE_START`: "no exact matches in call to static method 'buildExpression'").
- **Framework-default exits** (Main's wording of the maintainer's line, clarified 2026-12-06). These are #954's chain exits: `onDrain`, `onSuperseded`, `onCancelled` and `onFailure`. A #954 Flow writes all four. A handler, a one-link chain, gets them from the framework, as today's behaviour:
  - drain: the caller gets today's refusal for a land that is closing (the `landClosed`-style answer);
  - failure (a resolve that throws, or a validate that refuses): the caller gets that error (§4.5);
  - superseded and cancelled: today's behaviour, unchanged.

  #1097 adds no exit and changes none. When #954 adds the chain's exits, a handler's are these defaults.

`Rk` stands for k resolvers:

| k | `prepare` returns | outputs passed on (`Outk`) |
|---|---|---|
| 1 | `R1?` | `R1.Output?` |
| 2 | `(R1?, R2?)` | `(R1.Output?, R2.Output?)` |
| 3 | `(R1?, R2?, R3?)` | `(R1.Output?, R2.Output?, R3.Output?)` |

Every resolver form returns `ResolvingNode<Node, Services>` with `Rk.Dependencies == Services`, as today. Every closure is `@escaping @Sendable`, as today. The starts take `fileID: String = #fileID, line: Int = #line`, which the chain carries to the node as its `site`. S is `State`.

| Entry | Forms (count) | Start and methods (the exact closure types) |
|---|---|---|
| `HandleAction` | 9: k = 0, 1, 2 × (apply only, plan, no plan) | shorthand `HandleAction(_: A.Type, fileID:line:, _ body: (inout S, A, LandContext) -> A.Response) -> AnyActionHandler<S>`. Start `HandleAction(_: A.Type, fileID:line:) -> ActionChain<A>`; `ActionChain<A>.validate(_: (S, A, ValidateContext) -> Verdict<Plan>, apply: (inout S, A, Plan, LandContext) -> A.Response) -> AnyActionHandler<S>`; the same with `Verdict<Void>` and `apply: (inout S, A, LandContext) -> A.Response`; `.prepare(_: (S, A, ValidateContext) -> Rk, apply: (inout S, A, Outk, LandContext) -> A.Response)`; `.prepare(_:validate: (S, A, Outk, ValidateContext) -> Verdict<Plan>, apply: (inout S, A, Outk, Plan, LandContext) -> A.Response)` and the `Verdict<Void>` variant, each `-> ResolvingNode<AnyActionHandler<S>, Services>` |
| `HandleEvent` | 3: apply only, plan, no plan | shorthand `(_: E.Type, …, _ body: (inout S, E, LandContext) -> Void)`; `EventChain<E>.validate(_:apply:)` with `Verdict<Plan>` / `Verdict<Void>`. **No `prepare`** (Q4): `EventChain` has no such method (P13 `MNC_EVENT_PREPARE`: "value of type 'EventChain<Chat>' has no member 'prepare'") |
| `HandleServerInput` | 3 (no resolvers) | as HandleEvent, on `ServerInputChain<I>` |
| `OnInitialize` | 12: k = 0–3 × (apply only, plan, no plan) | shorthand `OnInitialize(fileID:line:, _ body: (inout S, LandContext) -> Void) -> LifetimeDirective<S>`. Start `OnInitialize(onResolverFailure: InitializeResolverFailure = .failLand, fileID:line:) -> InitializeChain`; `.validate(_: (S, ValidateContext) -> Verdict<Plan>, apply: (inout S, Plan, LandContext) -> Void)` and the `Verdict<Void>` variant; `.prepare(_: (S, ValidateContext) -> Rk, apply: (inout S, Outk, LandContext) -> Void)`; `.prepare(_:validate: (S, Outk, ValidateContext) -> Verdict<Plan>, apply: (inout S, Outk, Plan, LandContext) -> Void)` and the `Verdict<Void>` variant. Inside `Lifetime {}`, as today. `onResolverFailure:` moves from the resolver forms to the start; it is used at 4 sites in Tests and Examples |
| `OnFinalize` | 4: apply only; prepare + apply, k = 1–3 | shorthand as OnInitialize's; `FinalizeChain.prepare(_: (S, ValidateContext) -> Rk, apply: (inout S, Outk, LandContext) -> Void)`. Inside `Lifetime {}` |
| `HandleJoin` (step 6, §4.6) | 12: k = 0–3 × (validate only, apply only, validate + apply) | shorthand `HandleJoin(fileID:line:, _ body: (inout S, LandContext) -> Void)`: apply only, admitting the session's player. Start `HandleJoin(fileID:line:) -> JoinChain`; `.validate(_: (S, PlayerSession, ValidateContext) -> JoinDecision)` and `.validate(_:apply: (inout S, LandContext) -> Void)`; `.prepare(_: (S, PlayerSession, ValidateContext) -> Rk, apply: (inout S, Outk, LandContext) -> Void)`, `.prepare(_:validate: (S, PlayerSession, Outk, ValidateContext) -> JoinDecision)` and `.prepare(_:validate:apply: (inout S, Outk, LandContext) -> Void)`. Until step 6, `CanJoin` and `OnJoin` keep today's forms |
| `HandleLeave` (step 6) | 4: apply only; prepare + apply, k = 1–3 | shorthand `HandleLeave(fileID:line:, _ body: (inout S, LandContext) -> Void)`; `LeaveChain.prepare(_: (S, ValidateContext) -> Rk, apply: (inout S, Outk, LandContext) -> Void)`; `ValidateContext` carries the leaver's identity. A leave can't be refused: no validate. Until step 6, `OnLeave` keeps today's forms |
| `Tick`, `StateSync`, `DestroyWhenEmpty`, `AfterFinalize` | unchanged | no stages: a tick and the destroy handler must happen; sync and AfterFinalize read only |

- **Why OnFinalize and HandleLeave have no validate.** Each must happen: the land is ending (OnFinalize); a leave always happens (HandleLeave). HandleJoin has one: it is today's CanJoin decision (§4.6).

  A refusal would have nothing to act on. They have prepare and apply.
- **Counts.** PR B leaves 43 forms, as today: HandleAction 9, HandleEvent 3, HandleServerInput 3, OnInitialize 12, OnFinalize 4, and the untouched OnJoin 4, OnLeave 4, CanJoin 4. Step 6 replaces CanJoin's and OnJoin's 8 with HandleJoin's 12, and OnLeave's 4 with HandleLeave's 4: 47 forms. Rev 3's 49 included HandleEvent's 6 resolver forms, which Q4 drops. Each entry gains its chain start and chain type, a `struct` holding the site and, for OnInitialize, `onResolverFailure`.
- **The Plan/Void pair and the error path** (Code-2's #954 P9, through Main). Single handlers keep the pair (`Verdict<Plan>` with a plan-taking apply, `Verdict<Void>` with a plan-free apply) and an unannotated validate. P13's E1–E3 put 16 handlers in one `Rules`, alternating unannotated ternary validates of both kinds, with one broken apply (`dx + "x"`) at the ninth: the error lands on that handler ("cannot convert value of type 'String' to expected argument type 'Int'") in 0.317 s unannotated (E1), 0.303 s annotated (E2), against 0.249 s with no error (E3). So a handler, a one-link chain, keeps the shorthand. A link of a multi-link #954 Flow writes its verdict type (`-> Verdict<P> in`), in line with "seam types written out": that is #954's rule, and both plans state it in these words.
- **P13 models the whole set** in one module: the chain types, the real builder nesting (handlers inside `Rules {}`, OnInitialize and OnFinalize inside `Lifetime {}`), `@Sendable` closures and the `fileID:`/`line:` defaults, and a land of 26 nodes using every form, unannotated except where §4.2's rule needs `-> Verdict<P> in`. Results:
  - typecheck 0.217–0.237 s (median 0.226 s); the same file without the land takes 0.146–0.156 s (median 0.148 s);
  - the slowest single expression is 4 ms (the budget is 200 ms, the method of the DSL plan's D0 #4);
  - a throwing body in `validate`, `prepare` or `apply` doesn't compile ("invalid conversion from throwing function …");
  - another State's node is refused; an event's `prepare` and a bare start don't build.

  P13 is still a model. PR B runs `-warn-long-expression-type-checking=200` on the real test targets (Review's should).

### 4.4 The storage: one erased entry per handler, and LandOps

**In the definition (step 2).** Each staged node holds its stages in one entry value, typed on the land's `State`, the input, the outputs, the plan and the output, and stored behind a protocol whose methods are generic over the state (Review MF-4):

```swift
/// What one entry's validate-then-apply did (#1097).
package enum EntryRun<Output> {
    case applied(Output)
    case refused(any Error)
    case wrongType            // the payload isn't this entry's type (the decode stage's check)
}

/// One staged entry (action, event, server input, OnInitialize, OnFinalize, OnJoin, OnLeave),
/// erased on everything but the state, which its methods take generically: the same entry is
/// called with `T == State` (step 3, the typed model) and on an opened existential (step 4).
package protocol StagedEntry: Sendable {
    /// Its resolvers' names, services type and site, for registration. Non-generic: today's
    /// `ResolverDeclaration<Input>` also stores the typed build, which stays in `prepare`.
    var declaration: ResolverDeclarationInfo? { get }
    /// prepare: the resolvers to run; empty when the entry declares none. Reads; can't fail.
    func prepare<T: StateNodeProtocol>(_ state: borrowing T, _ input: any Sendable, _ ctx: ValidateContext) -> [any AnyResolverExecutor]
    /// Decodes the outputs once, validates against the current state and, on an accept, applies
    /// in the same call: the plan never leaves it.
    func validateApply<T: StateNodeProtocol>(_ state: inout T, _ input: any Sendable, _ ctx: LandContext) -> EntryRun<any ResponsePayload>
}

/// The join's entry (step 6, §4.6): prepare, then validate and apply in one call (§4.2's invariant).
package protocol JoinEntry: Sendable {
    var declaration: ResolverDeclarationInfo? { get }
    func prepare<T: StateNodeProtocol>(_ state: borrowing T, _ session: PlayerSession, _ ctx: ValidateContext) -> [any AnyResolverExecutor]
    /// In the join's input turn: validate (pure), then `admit` (the framework's in-segment steps:
    /// the slot, the player limit, the insert, returning the apply's context or a refusal), then
    /// the join's write (today's OnJoin). Nothing awaits inside.
    func decideApply<T: StateNodeProtocol>(_ state: inout T, _ session: PlayerSession, _ outputs: JoinOutputs, _ ctx: ValidateContext,
                                           admit: (inout T, PlayerID) -> Result<LandContext, JoinError>) -> Result<PlayerID, any Error>
}
/// What the join's prepare resolved, read once and kept from the resolve to the apply.
package struct JoinOutputs: Sendable { let held: [String: HeldResolverOutput] }
/// A resolver set's registration facts, non-generic (Review's should on rev 3.1).
package struct ResolverDeclarationInfo: Sendable { let names: [String]; let servicesType: Any.Type; let site: String? }

/// The one implementation, built by the DSL's chain methods; `Out` is the outputs' tuple (`Outk`).
package struct TypedEntry<S: StateNodeProtocol, I: Sendable, Out, Plan, R>: StagedEntry {
    let prepareStage: (@Sendable (S, I, ValidateContext) -> [any AnyResolverExecutor])?
    let outputs: @Sendable (LandContext) -> Out                 // reads the slots once
    let validate: @Sendable (S, I, Out, ValidateContext) -> Verdict<Plan>
    let apply: @Sendable (inout S, I, Out, Plan, LandContext) -> R
    let respond: @Sendable (R) -> any ResponsePayload         // an action's response; `Void` → the empty one

    package func validateApply<T: StateNodeProtocol>(_ state: inout T, _ input: any Sendable, _ ctx: LandContext) -> EntryRun<any ResponsePayload> {
        precondition(T.self == S.self)
        guard let i = input as? I else { return .wrongType }
        let out = outputs(ctx)
        return withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: S.self, capacity: 1) { s in
                switch validate(s.pointee, i, out, ValidateContext(ctx)) {
                case .refuse(let e): return .refused(e)
                case .accept(let plan): return .applied(respond(apply(&s.pointee, i, out, plan, ctx)))
                }
            }
        }
    }
    // prepare<T> is the same rebind through withUnsafePointer.
}
```

- **How it is called.** Step 3, with the model still typed: `entry.validateApply(&model.state, action, ctx)`, `T == State`. Step 4, with `model.state: any StateNodeProtocol`: a generic helper `func run<T: StateNodeProtocol>(_ s: inout T, …) -> EntryRun<…> { entry.validateApply(&s, …) }` called as `run(&model.state, …)`, which SE-0352 opens in place. P13's `POS_RUN` runs both on one entry: "typed: refused: notFound gold: 5", "typed: applied: true gold: 2", "opened: applied: true gold: 2", "opened: wrong type".
- **The same entry at validate and at apply.** They are one call, so there is nothing to select twice, and the plan stays typed inside it: rev 3's plan-as-`Any` box and its paragraph go.
- **The outputs are read once** (Review's should): `outputs(ctx)` reads the resolver slots once per input and passes the same value to validate and apply. On replay that is one decode and at most one warning per output, as today's two-stage forms (LandDSL+Resolvers.swift:101–104).
- **The typed response.** `apply` returns the action's `A.Response`; `respond` boxes it as `any ResponsePayload`, the form `AnyActionHandler.invokeTyped` returns today (LandDefinition.swift:391). An event, a server input and a lifecycle entry return `Void`.
- **The join** (step 6) has the framework's in-segment steps between its validate and its apply (the slot, the player limit, the insert), passed in as `admit`, a synchronous closure; the takeover's wait precedes prepare (§4.6), so nothing awaits between them. Until step 6, PR B stores today's CanJoin closure (throwing, read-only) and OnJoin closure in two package entries of the same protocols' shapes, so PR C can erase them without a public change.
- **What P13 doesn't model** (Review's should): the registration metadata, the `ResponsePayload` bridge, `JoinEntry.prepare` and an accepted join. PR B's unit tests cover the first three on the real types; step 6's tests the join.
- **The forms with no validate** store an always-accept validate, `.accept(())`.
- **`.wrongType` keeps each kind's current answer:**
  - an action refuses with `LandError.invalidActionType`, as `makeActionHandler` throws today;
  - an event is skipped and logged. That is the `Bool` contract of `invokeDecoded` (LK:6534–6543), not a refusal (Review MF-1 of rev 2);
  - a server input traps, as `ServerInput.swift`'s precondition does.
- **The validate context.** Every stored validate takes `ValidateContext`; the entry builds it from the step's `LandContext` (`ValidateContext(ctx)`), as `TypedEntry.validateApply` shows (nit). From step 6 that includes the join's, which no longer takes a `LandContext` (§4.6). Until then, CanJoin's package entry keeps today's scoped `LandContext`.
- **Public and package.** The protocols, `TypedEntry` and `EntryRun` are `package`. The public surface is the chain methods of §4.3 and the nodes they return; the nodes' stored entry is `package` (§7). The public `AnyActionHandler` and `AnyClientEventHandler` inits (LandDefinition.swift:311, :418), which delegate to the fused package inits PR B removes, go too: a node is built by the DSL only. Nothing in Tests or Examples calls them (`grep` at 51ed25b4: 0 sites).
- **The fused closures go:**
  - `AnyActionHandler.handler`, `AnyClientEventHandler.handler/.decodedHandler`, `AnyServerInputHandler.handler`, `InitializeHandler.invoke`, `OnJoinNode.handler`, `OnLeaveNode.handler`, `CanJoinNode.handler`;
  - the package fused inits (LandDefinition.swift:262/335/430, ServerInput.swift:96);
  - and with them, the one test that builds one: `LandRandomStepTests.swift:433` ("draws before a handler throws are kept") can't be expressed any more and is deleted, not rewritten (Review's should).
- **The public invokers** `AnyActionHandler.invoke` / `invokeErased` (LandDefinition.swift:373–388) and `AnyClientEventHandler.invoke` go too (public change, §7). Their 5 test users (§11) call the entry.

**LandOps (step 3)**, built once per land from the `LandDefinition<State>` in `LandKeeper<State>.init`, is non-generic. It holds:
- per entry (keyed as today), its `any StagedEntry` / `any JoinEntry`, taken from the definition's nodes as they are: the erasure point is the entry, built once by the DSL;
- the state's metatype and its `init()` (the refused read's fallback, the model's init);
- the adapter's per-type factories (§5);
- the definition's non-generic parts: id, config, registries, intervals, the services type, `duplicateHandlers`, `clientEventMismatches`, `unrecognizedNodes`, `resolverDeclarationProblems`;
- **the edges rev 3 missed** (Review MF-5):
  - **the server inputs:** per declared type, its `ObjectIdentifier` and its typed decoder from the record form, so the identity check of LK:3920–3922 (`ObjectIdentifier(handler.inputType) == ObjectIdentifier(type(of: input))`) and replay's decode run on LandOps, not on `LandDefinition<State>`;
  - **the registration check:** `SyncRegistration.cachedProblems(State.self)`, computed once at the build and stored as its result; `acceptsServices` as the definition's erased closure (`(Any) -> Bool`, LK:7085–7090); the declared services type's name. The check of LK:7077–7104 then reads only LandOps and the keeper's config;
  - **the owner:** `LiveLandTurnsOwnerBox` (LiveLandTurns.swift:81–96) becomes non-generic: `weak var stored: AnyObject?` with the same lock and `hadKeeper`, its `isReleased` answer unchanged. It hands out the object itself, because the port's witness `runsSyncPhaseInTurn(of: AnyObject)` (LandKeeperTransport.swift:91) is compared with `===` by the adapter (TA:134); passing an `ObjectIdentifier` would change that public witness (Review's should). The core never calls the keeper through it;
  - **`LandKeeper.definition`** stays a stored property of the facade, typed. Nothing in the core reads it after step 4: its reads in the machine (`behavior.definition`) move to LandOps' fields above, which step 4's PR lists by site.

The state is reached as follows:

| Use | How | Sites |
|---|---|---|
| validate + apply (writes) | the entry's `validateApply<T>`, on the model's state opened in place (SE-0352): `precondition(T.self == S.self)`, then `withMemoryRebound(to: S.self)`, a rebind to the identical type (rev 2b (b), P8: 663 instructions, 0 mallocs boxed at -O) | every handler call of §3.2 |
| prepare, CanJoin, the sync handler (reads) | the existential opened as `T`, then the same identity rebind through `withUnsafePointer` | §3.2's by-value calls and resolver builds |
| AfterFinalize (read across an await) | cast to an owned `S` (`as! S`) before the await (§3.1) | ReplayLegacy:1013, LiveLandTurns.swift:609 |
| `clearDirty`, hash and snapshot, the sync and settle ports, `ResolverContext.currentState` | no entry: SE-0352 opens the existential at the generic call, or the value is already `any StateNodeProtocol` | LK:6005/7678, `liveStateHash`, LK:6169/7662, `makeResolverContext` |
| `State()` | the stored metatype's `init()` | the refused read's fallback, the model's init |

**What the split buys.** The write runs in one non-throwing call after a non-throwing validate. Since the throwing closures are gone, the existential is never left half-written by a throw, whatever the open-in-place shape's soundness argument.

**The tests that pin it** (step 3, so the same test runs on the typed model in step 3 and on the erased one in step 4):
- buffer identity: a state with a reserved-capacity array, and an apply that writes a fixed index. The buffer's base address is unchanged across an accepted action at -Onone; only the address is held;
- stage order: a refusal writes nothing and runs no apply; an accept runs apply once with the plan validate returned and the outputs read once. P13's `POS_RUN` is that test's shape.

### 4.5 Behaviour per entry (what changes for a caller)

**Three outcomes, kept apart** (Review's should on #87):
- **a refusal:** validate returned `.refuse(e)`; nothing was written; the caller gets `e`;
- **an apply:** the write, which can't fail;
- **a later land failure:** an accepted input that writes and then fails after the write, as today: its response encode (`.responseEncode`, TA:5850–5862) or its sync, closes the gate and ends the land, with the write kept (there is no rollback). #1097 doesn't change this. #87's "closed by types" covers the handler's own stages only: none can throw after it writes.

| Entry | A refusal (`.refuse(e)`) | What changes |
|---|---|---|
| action | the caller gets `e`, as for a `validate` throw today (`ACTION_HANDLER_ERROR`; a tick land's caller had its ACK). Recorded before validate, as today, so replay refuses it the same way | `resolvers:` → `.prepare { }`; the chain spelling |
| client event | tickless: an error payload to the client; tick: logged, as today | **no resolver forms and no prepare stage** (the maintainer, Q4): events are notifications; work that needs a resolver uses an action. The record is unchanged. The docs state the rule |
| server input | the input fails alone, nothing written, recorded, as today | the chain spelling |
| OnInitialize | the initialization fails, as a `validate` throw does today (`JOIN_DENIED`, retryable, no destroy handlers) | `resolvers:` → `.prepare { }` |
| join and leave | unchanged in PR B | step 6 merges CanJoin and OnJoin into HandleJoin and renames OnLeave to HandleLeave (§4.6) |
| OnFinalize | n/a | `resolvers:` → `.prepare { }` |

### 4.6 The join handler (rev 4; §4.7 amends it)

**Open for step 6's own plan round:** #1109 tracks the ten non-blocking items from Review's GO on rev 3.3.2 (issuecomment-7453095128). They are: the leave's end as the takeover waits on it; the attempt's ownership from intake to every end; takeover eligibility; the old socket on a refused takeover; the replay marker's layer and which joins are recorded; the observer's membership; the §4.2 guards' precision; the inventory; §7's completeness; and a nit. They belong to step 6, its own PR after PR C, not to PR C. This section is settled in that round.

**The direction** (the maintainer, 2026-12-06, through Main). CanJoin and OnJoin merge into one join handler, a one-link chain like an action. Every resolve runs before any write, so the window in which a player is inserted while its OnJoin resolvers are still pending disappears, and with it the rollback case. It lands in step 6, with #769 R3.

**Today, at 51ed25b4** (the order, read from the code; Probes, "the join's order"):
1. J1, the CanJoin request: CanJoin's resolvers run as a job (`runCanJoinResolvers`, LK:1878).
2. J2, `joinDecide` (LK:7700): CanJoin (LK:7714, a scoped `LandContext` with a detached generator), the stale-join refusal (#234), the drain refusal, the player limit (LK:7750, `roomIsFull`), the rejoin reservation and the arrival token.
3. J2b, `joinKickCheck` (LK:5295), after the join hold: the fence, then the kick decision (LK:5314) or the wait for a previous leave (`awaitLeave`).
4. The kick, the old session's leave with its OnLeave (LK:1911), or the wait (`awaitLeaveEnd`).
5. J2c, `joinAfterKick` (LK:5340): the fence again, and the slot by identity.
6. J3, `joinInsert` (LK:5368): the entry is inserted; if OnJoin declares resolvers, they are requested now (LK:5434) and the entry is marked `onJoinPending`.
7. The OnJoin resolvers run as a job. On failure, `onJoinResolversFailed` (LK:5537) removes the entry: the rollback.
8. J4, `joinAppend`: the OnJoin input is appended (recorded as the `"join"` lifecycle event with its `resolverOutputs`, ActionRecorder.swift:422), and applied in input order.

So CanJoin already precedes any kick today; what moves is step 7, from after the insert to before J2.

**The shape.**

```swift
HandleJoin()
    .prepare { state, session, ctx in (Profile(id: session.playerID), Ban(id: session.playerID)) }   // today's CanJoin and OnJoin resolvers together
    validate: { state, session, outputs, ctx -> JoinDecision in                                        // today's CanJoin decision; pure
        guard outputs.1 != true else { return .deny(reason: "banned") }
        return .allow(playerID: PlayerID(session.playerID))
    }
    apply: { state, outputs, ctx in state.players[ctx.playerID] = PlayerInfo(level: outputs.0 ?? 1) }  // today's OnJoin write
```

**The rule** (§4.2's invariant): **nothing awaits between a validate and its apply.** Rev 3.2's re-run of validate after a framework wait is withdrawn. A join is an input, like an action: its async part (prepare and resolve) comes first, and validate and apply run in the join's input turn, in one segment.

**The takeover** (rev 3.3; Review's early input on rev 3.2, through Main). A takeover is a join of a player who already has an entry: a reconnect from a new connection. Today OnJoin's resolvers run after the kick's leave (steps 4 and 7 above), so the rejoin's resolver reads what the old session's OnLeave saved. Rev 3.2 put every join resolver before J2, so before the kick: the rejoin would load the data as it stood before the old session's save, a lost update. Rev 3.3 orders the handoff as the classic does (a session handoff drains the old owner's writes before the new owner reads; Orleans completes a grain's deactivation, `OnDeactivateAsync`, before it places a new activation of the same identity): **the old session's leave completes fully before the new join reads anything.**

The order after step 6:
1. **intake**, in the turn that takes the join: the arrival token (newest wins, #940), the stale-join and drain refusals, the identity check (below). If the session's verified `PlayerID` has an entry, or a leave of it is in flight, the takeover starts: the old entry's leave is submitted as an ordinary leave (its entry removed in that segment, as L1 does today) and the place is reserved for the joiner (the rejoin reservation, kept).
2. **the wait**, if a takeover started: for the old leave's **end**, applied or dropped. The leave runs its `HandleLeave` prepare, resolve and apply in input order (the leave below); its window marker ends on both outcomes (`endLeaveInFlight`, LK:4751, called from the append, the drop and `leaveResolversFailed`, LK:5224). This await precedes the join's prepare; nothing of the join has validated.
3. **prepare and resolve**, after the fence (a newer attempt of the player arrived meanwhile: `.superseded`): every join resolver, from the session, in one job. A failure refuses the join (the throw route below); nothing was inserted.
4. **the join input's turn**, one segment (tickless: its own input turn; tick land: a tick turn, in input order):
   1. the drain refusal and the fence;
   2. **validate**, on the current state, with the outputs. A refusal ends the join here, with nothing written;
   3. the accepted `PlayerID`'s slot: if it has an entry, **or a leave of it is in flight** (its entry already removed in L1, its apply not yet run), the join is refused with `JoinError.alreadyJoined` (new). This happens when validate mapped the session to another player, or when an entry or a leave arrived since intake. Today J2c checks both (LK:5356 the leave in flight, LK:5359 the entry). No takeover and no wait start inside the turn: either would put an await between validate and apply (§4.2)
   4. the player limit (`roomIsFull`), counting the reservation;
   5. **the insert** and the join's **apply** (today's OnJoin write), then the admission through the transport port, in this segment, as today's live join admits in its step (K2-3).

**The maintainer's confirmation** (2026-12-06, through Main, on rev 3.3.2): the takeover's three costs are accepted as this section states them:
1. a takeover whose validate refuses leaves the player with no session;
2. an unverified rejoin of a live entry is refused by default, with `AccessControlConfig.unverifiedTakeover` as the opt-in;
3. after a dropped old leave the join proceeds, and `ValidateContext.takeover` tells the land.

**User docs** (step 6, the join guide), from the same decision: a check whose failure should keep the old session (a ban, the account's state) belongs at intake, in the host's `AuthInfoResolver` or the adapter's session. That runs before the takeover starts. In validate the check runs after the old session has left.

**A dropped old leave** (Review's should on rev 3.3). Today a leave whose resolvers fail or pass their deadline is dropped: its write doesn't run, its sequence is a gap, and the metric counts it (`leaveResolversFailed`, LK:5224; ResolverDeadlineTests:349). In a takeover, the join **proceeds**: the old entry is already removed, so refusing the joiner would leave the player locked out and recover nothing the failed save lost; Orleans makes the same choice (a throwing `OnDeactivateAsync` still completes the deactivation). The land decides whether that is acceptable: the join's prepare and validate see `ValidateContext.takeover` (new: `nil`, `.applied` or `.dropped`), so a land that must not run on unsaved data refuses with its own error. **User docs** (step 6, the join guide): the handoff guarantee, that a rejoin reads what the old session's leave saved, holds only for a leave whose resolve succeeded.

**What the takeover costs.** The old session goes before validate runs. A takeover whose validate refuses (the player was banned since the old session joined) leaves the player with no session, where today CanJoin refused before the kick and the old session stayed. Rev 3.3 accepts that: the joiner is the same verified player, whose newest connection is the one that counts (#940), and a refused player has no claim on the old session. Step 6's test pins it.

**Lands without verified identity** (Main's question; my call). The takeover has to find the old entry at intake, before validate, by the session's `PlayerID`; so the session's `PlayerID` must be the player's, which only a verified identity says. Today `PlayerSession.isGuest` is true only with no token and no requested ID (TA:2214–2216): a join that names a `playerID` without a token is neither a guest nor verified. Step 6 adds `PlayerSession.isVerified` (public, default `false`).
- **An unverified join whose `PlayerID` has a live entry is refused** at intake with `JoinError.alreadyJoined`, before prepare. "Treat it as a new player" can't work: its `PlayerID` collides with the entry, and validate would have to invent another. A takeover would let a client that only names a player evict that player's verified session; today the land's CanJoin could refuse it before the kick, and after rev 3.3 nothing runs before the kick. An unverified join of a player whose leave is in flight (the old connection already closed) isn't a takeover: it waits for that leave's end and proceeds, so a reconnect after a disconnect works by name as today.
- **The opt-in** is the land's, in its `AccessControl` block (`AccessControlConfig.unverifiedTakeover`, default `false`; rev 3.3 had it on `NIOLandServerConfiguration`). It reaches the keeper through the definition's `LandConfig`, the way `maxPlayers` does, so it holds for a keeper hosted by NIO, by a test's `LandManager` or by none. A land whose clients are trusted (behind an authenticating gateway, the demos, tests) sets it and keeps today's takeover by name, with the cost above.
- **Guests** get a fresh `PlayerID` at each join, so they never take over.

**Who sets `isVerified`** (at 51ed25b4, every place a `PlayerSession` is built in Sources):
- `TransportAdapter.preparePlayerSession` (TA:2161): `true` when the join has authenticated info (`authInfo ?? membershipCoordinator.authInfo(for:)`, TA:2169), so a token validated by the host's `AuthInfoResolver` (NIOLandHost.swift:637–661, NIOJWT.swift:235); `false` otherwise. Both the adapter's own join (TA:6125) and the router's (LandRouter.swift:1048, `sessionToAuthInfo`) build through it;
- the adapter's `createGuestSession` (TA:929): `false`;
- the legacy server-side joins by `PlayerID` (`LandKeeper.join(playerID:)`, LK:1790; `KeeperOwner.join(playerID:)`, KeeperOwner.swift:193): `true`: the server names the player;
- `LandKeeper.join(session:)` (LK:1828) and `LandKeeperProtocol.join`: the caller's session as given; server code that builds a session and means a takeover sets `isVerified: true`;
- the benchmarks' sessions (TransportAdapterSyncBenchmarkRunner.swift:263, TransportAdapterConcurrentStabilityBenchmarkRunner.swift:159): the default, `false`; they never rejoin a joined player;
- `LandManager` and `LandTypeRegistry` build no session (they pass the adapter's or the caller's).

**Who relies on reconnect by name without a token** (default `false`; the maintainer's confirmation pending, through Main). Neither demo authenticates (GameServer and DemoServer: "NIO has no JWT", GameServer/main.swift:24, DemoServer/main.swift:26), so their named joins are unverified:
- **E2E:** `Tools/CLI/scenarios/game/test-join-supersede.json` (two clients with one `playerID`, #69/#92: a takeover by name) needs the GameDemo land's opt-in; `cookie/test-onjoin.json` names a `playerID` and step 6 checks whether it rejoins a live entry;
- **the TypeScript SDK:** `join` sends an optional `playerID` (protocol.ts:1069–1096); its reconnect (session.ts:82, live/replay switching) rejoins after the old connection closed, so it waits for the old leave and proceeds, not a takeover. Step 6 runs its tests against the change;
- **Swift tests:** every test that joins a joined player again by name without a token (the newest-wins and takeover tests: TransportAdapterNewestWinsTests, RoutedJoinSupersededTests, JoinReplacedDuringOnJoinTests, RejoinHoldsPlaceTests, the differential `second-session`) sets the opt-in on its land or a verified session; step 6 lists each.

**The mapping lands lose the takeover** (Review's should on rev 3.3, a stated cost). A land whose validate accepts a `PlayerID` other than the session's (LegacyJoinAdmissionTests:30 `"mapped"`, LandRouterJoinAttemptTests:163) is refused with `alreadyJoined` when the mapped player has an entry: the takeover looks up the session's ID at intake, and none can start inside the turn. A land that needs both maps the identity before the keeper, in the host's `AuthInfoResolver` or the adapter's session, so the session's `PlayerID` is already the mapped one. The same holds while the mapped player is leaving: its leave in flight refuses the join with the same `alreadyJoined` (Code-2's cross-read of rev 3.3.1), where today's J2c waited for it. One case serves both. The race needs a mapping land and a leave in its window, and a client that retries after the refusal joins once the leave has applied. A second, retryable case would add public API for that window alone.

**A tick land** (Main's question). The takeover's leave applies in a tick turn, as a leave input; the join's prepare and resolve start after it, so the join applies in a later tick turn, its validate and apply in that turn's one segment. They never share a tick turn.

**What goes from the join path.** The kick in the middle of a join (J2b's kick decision, the awaited leave at LK:1911, J2c `joinAfterKick` and its second fence) and the join hold between the decision and the kick: the wait now precedes prepare. `onJoinPending`, `runOnJoinResolvers`, `onJoinResolversFailed` and the rollback go: nothing is inserted before the join's turn. **What stays:** the arrival fence, the rejoin reservation (now from the takeover's start to the join's turn), the leave window (`leavesInFlight`, which the takeover waits on).

**The probe for "no await between validate and apply"** (Main asked for one with HoldPoints). It runs on step 6's code (on today's code the join has five awaits between CanJoin and OnJoin's write; Probes, "the join's order"):
- **structural and debug:** §4.2's guards;
- **the test** (step 6's acceptance): a takeover on a tickless land and on a tick land, with every keeper hold point on the join and leave paths (`LandKeeperHoldPoint.join`, `.leave`, `.actionJobStart`, `.turnRecord`, `.inputDrain`) installed as recording holds that release at once. The holds hit, in order, are recorded with markers from the join's validate and apply: none falls between them, and the old session's leave apply precedes the join's prepare.

**Validate is pure** (Main's addendum, kept in rev 3.3). It never runs twice, but validate takes the read-only `ValidateContext` anyway, as every validate does: no random, no events, no sync requests, only `PureLandServices` (ValidateContext.swift:37–41). It must be deterministic on the state, the session and the outputs. This reverses rev 3.1's answer to rev 3's MF-3, which kept CanJoin's scoped `LandContext`. What today's tests pin there, and where each goes:

| Test | What it pins in CanJoin | After step 6 |
|---|---|---|
| LandRandomStepTests:332 "CanJoin and the sync handler draw from copies" | CanJoin draws the land's next value from a detached copy | the CanJoin half is deleted (validate has no generator); the sync-handler half stays. Draws for a join go in apply, from the land's generator, recorded and replayed like OnJoin's today |
| LandRandomStepTests:366 "CanJoin with a resolver takes its copy after the resolver; the recorded run replays" | the copy is taken after the resolver | deleted with the CanJoin draw; the "replays" half is covered by the join's apply drawing after its resolver, which the rewritten test asserts on a recorded run |
| ReadOnlyHandlerOutputsTests:42–46, :155–161 | CanJoin's emits and sync requests are dropped and counted (8 = 3 CanJoins × 2 + the sync handler × 2) | CanJoin's emits are removed from the land (validate can't emit); the count becomes 2, the sync handler's. The test's land already emits from OnJoin, which becomes the join's apply |
| AfterFinalizeRaceTests:108–112, :129 | the actor is held inside CanJoin's segment, which writes the output collector, while AfterFinalize emits off the actor | the held segment moves to the join's apply, which writes the collector (its emits are kept, not dropped). The assertions about AfterFinalize's emit stay (`destroyHandlerOutputsDropped == 1`, `lateStepOutputs == 0`); `readOnlyHandlerOutputsDropped == 2` goes |
| HandlerServiceMarkerTests:65–69 | an observer's join on a replaying keeper runs CanJoin with its join services as an override, and CanJoin calls a sink (`MarkerStats.note()`) | a sink isn't pure, so validate can't call it. The test observes the override through the verdict instead: a pure marker service read in validate, which refuses unless the override is there. On a replaying keeper the observer's apply is skipped, as OnJoin is today, so validate is where the override is visible |

**Replay.** The join's prepare returns every join resolver, so the `"join"` lifecycle record's `resolverOutputs` holds all of them, keyed by name as today.
- **The takeover's record:** two records, in the order live ran them: the old entry's `"leave"` (with its resolver outputs), then the new entry's `"join"` (with all of its resolver outputs). The join takes its sequence when its input is appended, after its resolve, so after the leave's. No new field; the metadata minor goes to 3.8 (§4.7, D1), and replay applies both as it applies a leave and a join today.
- **Replay runs the join's validate** (rev 3.4, §4.7.5; rev 3.3 said it didn't). The join's validate runs in its input's segment, and replay runs the input turn's live code (ReplayLegacy:384–392 at d883cccd), so it runs validate as it runs an action's. Validate's inputs other than the state are recorded in the 3.8 `"join"` event (`takeover`, `isVerified`), and a replayed verdict that differs from the record's rejected list is a mismatch.
- **Old records** (Review's should on rev 3.2). Records made before step 6 hold only OnJoin's outputs in their `"join"` event, and CanJoin drew from a detached copy of the generator, which the land's sequence didn't see. So a pre-step-6 record does **not** replay after step 6 when its land's merged apply reads a former CanJoin resolver output (replayed as nil), or draws where its CanJoin drew (the draw now advances the land's generator): both show as a hash mismatch. Records do outlive a build: replay checks the metadata's `ReevaluationRecordVersion` (3.7 at d883cccd, ActionRecorder.swift:252), and a newer build replays an older minor. So step 6 adds a marker (§4.7, D1): the metadata minor goes to 3.8, a 3.7 build refuses a 3.8 record, a 3.7 record still replays, and a mismatch found at or after a pre-3.8 record's first `"join"` event is reported with the cause ("recorded before #1097 step 6: CanJoin's outputs and draws aren't in this record"). The fixtures:
  - **checked in:** only the differential goldens (`Tests/SwiftStateTreeNIOTests/Differential/Golden/`, 15 scenarios). DiffLand's CanJoin (DiffLand.swift:120) reads no resolver and draws nothing, so the goldens aren't of that kind; `second-session` (a takeover) changes with the takeover's order, and `refused-joins` with the refusal route, and step 6 regenerates both;
  - **recorded in the test run:** the 4 files that declare both CanJoin and OnJoin with resolvers (ActionJobTests, KeeperCoreDifferentialTests, LandRandomStepTests, ResolverValueTests) and LandRandomStepTests:366 record and replay in the same run, so they re-record by themselves.

**An observer's join on a reevaluation keeper** (Review's should on rev 3.2). Today a replay viewer's join runs CanJoin and CanJoin's resolvers, then skips OnJoin (LK:5411, `mode != .reevaluation`; OnLeave the same at LK:5175). After step 6 it runs the join's prepare, resolve and validate, and skips apply. So the former OnJoin resolvers (a profile load) run too, and their outputs are dropped. Rev 3.3 takes that cost (one extra resolve per viewer join) over a second, viewer-only prepare. Resolvers run off the turn, and a viewer join is rare. Step 6's HandlerServiceMarkerTests rewrite (the table above) asserts the resolve ran and the apply didn't.

**What the tests lose** (step 6 lists each case and whether its behaviour still exists): the OnJoin-pending window tests of JoinReplacedDuringOnJoinTests (19 tests, #860), and the kick-in-the-middle and OnJoin-pending cases in ActionJobTests, AsyncResolverConsistencyTests, KeeperCoreDifferentialTests, ResolverDeadlineTests, IntakeAdmittedMembershipTests, RoutedJoinSupersededTests and TransportAdapterNewestWinsTests. Newest-wins, the rejoin reservation (RejoinHoldsPlaceTests) and the leave window (DrainTurnTests) stay.

**What prepare sees.** prepare runs before validate, so it sees the session, not the `PlayerID` validate will accept. Today OnJoin's resolvers see the accepted ID. At 51ed25b4, two lands accept an ID other than the session's (LegacyJoinAdmissionTests:30 `"mapped"`, LandRouterJoinAttemptTests:163, a prefix strip); neither declares OnJoin resolvers. A resolver keyed by the accepted ID derives it in prepare.

**Per-entry services** (Review's should on rev 3.1). Today a join or leave resolver reads the merged per-entry `LandServices` through `ResolverContext.services` (ResolverContext.swift:67–71), while `ResolverValueExecutor` reads the keeper's `resolverServices` (Resolver.swift:87, LK:4172). After step 6, the join's prepare reads the per-entry bag through `ValidateContext.entryServices` (new, read-only, present on the join's prepare only) and builds each `Resolver` value with what it needs; the resolve itself reads the land's `Services` through `Dependencies`. KeeperPlayerServicesTests' `PlayerServicesJoinResolver` (:75) migrates that way; its leave resolver (:62) goes with the leave's resolvers (below), and the test's leave assertion reads the outgoing entry's services in the leave's apply, through `ctx.services`, as its OnLeave body already does (:104–105).

**The leave.** `HandleLeave` keeps OnLeave's shape: prepare (its resolvers, from the outgoing entry), resolve, apply; no validate, since a leave can't be refused. Its order is today's: the entry is removed in the leave's first segment (L1), the resolve runs in the leave window, and the apply runs in input order. A takeover waits for that apply (above). A save that a rejoin must read belongs in the leave's resolve, which completes before the rejoin's prepare starts. That save sees the state captured at the leave's prepare, not what the leave's apply computes from it (step 6's docs say so). A sink called from apply (`LandSinkService`, HandlerServices.swift:37) is fire-and-forget, and no join waits for it.
- **Today's OnLeave resolvers** (`grep -rn 'OnLeave(resolvers'` at 51ed25b4): 15 sites, 14 in Tests and 1 in Examples: ActionJobTests:1071, AsyncResolverConsistencyTests:82, DrainTurnTests:273, JoinReplacedDuringOnJoinTests:123/:148, KeeperCoreDifferentialTests:404, KeeperPlayerServicesTests:104, RejoinHoldsPlaceTests:78, ResolverDeadlineTests:90/:101/:119, ResolverValueTests:480, IntakeAdmittedMembershipTests:153, RoutedJoinSupersededTests:129, and the GameDemo's ResolverTestLand:402 (`state.leaves += 1`). None of their writes reads the output (every body binds it `_`). They exercise the leave window: its deadline, a drain during it, a join waiting for it, its services. Each becomes `HandleLeave(…).prepare { } apply: { }` with its body; the tests of a join waiting for the window become takeover tests.

**The refusal route.** Every refusal, from intake (`alreadyJoined`), the resolve, validate or the in-segment steps, takes the throw route: the keeper's join throws the error. `.deny(reason:)` is `.refuse(JoinError.custom(reason ?? "Join denied"))`.
- **The router** maps it with `joinErrorResponse` (LandRouter.swift:1701): `JOIN_DENIED` with the reason, where a denial today got the fixed "Join denied" (LandRouter.swift:1172–1186). The code is unchanged; a nil reason keeps the message.
- **The legacy adapter join** maps a thrown error with `AdapterErrorMapping.mapJoinFailure` (AdapterErrorMapping.swift:20), which had no `.custom` branch: a `JoinError` isn't `LocalizedError`, so the check for "full" in the error's text never matched one of its cases (a reason containing "full" never answered `JOIN_ROOM_FULL` for a `JoinError`), and a `.custom` went out as `JOIN_DENIED` with the error's description (`custom("…")`). Today a denial there takes the nil route. Both paths give the reason once the adapter answers a `JoinError` by its case, as the router does (done by #1199, D3).
- **The legacy `join(playerID:)` overload** (LK:1795) throws `JoinError.custom(reason ?? "join denied")` today; its nil default becomes "Join denied", one case change (LegacyJoinAdmissionTests:57 updates).
- **The keeper's types:** an accepted join's outcome carries the `PlayerID`; `LandKeeper.join(session:…)` and `LandKeeperProtocol.join` return `PlayerID` (public, §7). The adapter's `switch outcome.decision` (TA:2393–2456) loses its `.deny` arm. `JoinDecision` becomes `Verdict<PlayerID>` in step 6, and the 22 pattern sites (§11) move with it.
- **The tests:** the router's reason is asserted at LandRouterJoinAttemptTests:307, whose fixture already returns `.deny(reason: "denied")`; the legacy rollback stays asserted at TransportAdapterErrorHandlingTests:109; LandDSLTests:362 (a throw of `roomIsFull`) is unchanged.

**Names.** `HandleJoin` and `HandleLeave`, as `HandleAction`: the handler of an input. `CanJoin`, `OnJoin` and `OnLeave` are removed (public, step 6). Each is once per land (#796), as today's are. Leave has prepare and apply and no validate: it can't be refused.

**Migration** (step 6; counts at 51ed25b4 over Tests and Examples): `CanJoin` 32 sites in 20 files, of which 6 with resolvers; `OnJoin` 188 sites, of which 19 with resolvers; `OnLeave` 73 sites, of which 15 with resolvers (the leave's inventory above).
- **scripted:** `OnJoin { body }` → `HandleJoin { body }`, `OnLeave { body }` → `HandleLeave { body }`, and the join's metatype forms' labels into the chain;
- **by hand:** the 15 `OnLeave(resolvers:)` sites, onto `HandleLeave`'s prepare (the leave above);
- **by hand:** each land with a CanJoin (20 files): its CanJoin and its OnJoin become one `HandleJoin().validate { } apply: { }`, with `throw` → `return .refuse(…)`, emits and draws moved per the table above, and the `ContextResolver`s turned into `Resolver` values built in prepare (below).

**The resolvers' inventory** (#769 R3; Review's should on rev 3):
- `ContextResolver` conformers: 27 in Tests and 4 in Examples, 36 declarations counting the fixtures; 36 metatype calls (`resolvers: X.self`). `ResolverFeasibilityTests:150–219` uses `any ContextResolver.Type`, and is rewritten onto `Resolver` values. The public `ResolverExecutorWrapper` goes (§7).
- What prepare captures: the state and the session directly, the per-entry bag through `ValidateContext.entryServices` (above). Step 6's PR shows one conformer of each kind rewritten.
- **Output names are unchanged for non-generic types.** Both forms name an output `convertResolverTypeToPropertyName(baseTypeName)` (Resolver.swift:67), but a generic type's full name and base name differ (ResolverExecutor.swift:36 vs Resolver.swift:67). Every current conformer is non-generic, so recorded outputs keep their keys when the `Resolver` value type keeps the old type's name. Step 6's PR states it and checks it with a recorded fixture.

**The tests that pin the order** (step 6), with `HoldPoints`, never timing:
- **already on main's side:** `TakeoverHandoffTests` (PR #1107), Review's handoff test written against today's code; step 6 keeps it green (Probes, "The takeover's handoff");
- **no await between validate and apply:** the probe above, tickless and tick;
- **the handoff** (Review's test): the old session's leave resolver persists X to a store, the rejoin's join resolver reads X, and the join's apply writes what it read; the state shows X. A hold on the leave's resolver keeps the join's prepare from starting until it is released (a recorded marker);
- **a refused takeover:** the joiner is verified, the old session joined, validate refuses: the join is refused, the old session's leave is recorded, and no entry remains (the cost above);
- **an unverified rejoin:** of a live entry, refused with `alreadyJoined` and the old session still joined; with `unverifiedTakeover` on, the takeover runs; of a player whose leave is in flight, it waits and joins;
- **a dropped old leave:** the leave's resolver held past its deadline: the join proceeds, its validate sees `takeover == .dropped`, and a land refusing on it refuses;
- **the takeover's record:** a recorded takeover replays, the leave then the join;
- **no window:** a join whose resolver fails is refused with nothing inserted, and an action submitted for the player meanwhile is answered as for a player not joined.

### 4.7 Step 6's plan round, rev 4: #1109's items, D1–D8, and round 1's findings

Anchors in this section are at d883cccd (LK = LandKeeper.swift, KM = KeeperMachine.swift, TA = TransportAdapter.swift), from the re-anchoring posted on #1109 (issuecomment-7504663312) and Review's round 1 on #1129. They are re-anchored on main after PR C (#1128) merges. Every claim is marked **verified** (read at d883cccd, with its site) or **assumption** (each has a probe or a failing-first test in § Probes, rev 4). Where this section and §4.6 differ, this section holds.

**Rev 4.8** records the join queue split as built (§4.7.13's "As built" list): round 4 on #1172 was not a go, and under the standing rule the part went code first, with the second reader's probe cases restaged onto the split as its tests.

**Rev 4.7** answers round 3 on #1172 (three passes, triaged by Review: 3 must-fix), again in §4.7.13's text: a teardown between the admission and the registration is answered the waiter's failure, on the wire as main's; a close marks the record by the record's own connection generation; the tests table's rows are each stageable and name a mutant their case can see; a public `registerSession` for a session with a record is refused.

**Rev 4.6** answers round 2 on #1172, all in §4.7.13's text: the end item owns the entry when a close outside the queue is found after the admission (four close sites), state 1 is promised as a lifecycle with its sync-stream difference listed, one `inserted` mark replaces the marks at each exit, and the tests table is rewritten row by row.

**Rev 4.5** answers round 1 on #1172 with the smallest wire change: the teardown and #548 are left as they are (no closing mark, no drain), a join that disconnects after its insert still arrives and departs as on main, the ticket table goes, the record's state decides the disconnect's and the end item's branch, and §4.7.14 says what #954's step 5 owes the interface (the chain plan's D51–D56).

**Rev 4.4a** re-anchors §4.7.13 and §4.7.14 at d0e297c8 (#1165 merged) and adds the connection generation to the attempt record.

**Rev 4.4** adds §4.7.14 (the maintainer, 2026-12-09): the keeper's join and leave interface that §4.7.13 introduces, stated as the shape #954's step 5 also exposes, with what step 5 replaces behind it.

**Rev 4.3** rewrites §4.7.13 after round 0 on #1172: one attempt record from a join's start to its end, the keeper's intake signal written down, the end item owned by the adapter, one owner per undo, the teardown's closing mark and drain, and the wire-visible change stated as a rule (a join whose connection ended before its insert is voided).

**Rev 4.2** adds §4.7.13, the answer to design input I1 on #1097 (issuecomment-7531447791): a join that waits (for a leave's apply today, for its own apply under option A) must not hold the adapter's membership queue. It lands as its own pull request before option A's reply.

**Rev 4.1** folds a second reader's audit of rev 4 (posted on #1097, issuecomment-7523754027; its probes ran on main 991f5851). One must-fix and two shoulds: §4.7.2 and §4.7.3 state the rule for a second unverified attempt explicitly; §4.7.3 says which value a prebuilt adapter join trusts; §4.7.4 drops the reuse of a session ID as a supported reconnect. §4.7.12 lists the audit's probes, which become step 6's red tests.

**Rev 4** folds Review's round 1 on rev 3.4 (NOT GO: 10 must-fix, 10 should, 4 nits). The must-fixes are answered in §4.7.0–4.7.6 and the new §4.7.11 (MF6's attempt phase). Each is marked with its number.

#### 4.7.0 Premise corrections (D1, D2, D3)

- **D1, the marker's number and layer.**
  - The record carries two versions:
    - the envelope's `formatVersion` (3, 5), ReevaluationRecordLog.swift:27, refused when newer at :256–258. **It stays 3.5**;
    - the metadata's `ReevaluationRecordVersion.current`, "3.7", ActionRecorder.swift:252. Its minors are `rejectedMinor` 5, `fingerprintMinor` 6 and `payloadBytesMinor` 7 (**verified**).
  - Replay checks the metadata version (ReevaluationEngine.swift:261–269, **verified**).
  - **Decided (the maintainer, 2026-12-08, option A):** the minor goes to 3.8, a 3.7 build refuses a 3.8 record, and a join refused in its segment is recorded as rejected.
  - Step 6's marker is a metadata minor: **3.8** (`joinHandlerMinor = 8`). The metadata minor changes, and so does the lifecycle event's schema (the fields of §4.7.5). The envelope's layout doesn't.
  - **An older reader refuses a 3.8 record; the bump alone does it (verified by reading).**
    - Why it must: a 3.7 reader that read a 3.8 record as 3.7 would replay `"join"` events whose outputs now include CanJoin's outputs and draws. It would report mismatches with no cause.
    - `ReevaluationRecordVersion.isReadable` accepts a 3.x record only when its minor is at most the build's `current` minor (ActionRecorder.swift:382–389).
    - `ReevaluationEngine` throws `.incompatible` before replaying anything when the record isn't readable (ReevaluationEngine.swift:261–269).
  - **A 3.8 reader** of a pre-3.8 record reports a mismatch found at or after the record's first `"join"` event with the cause ("recorded before #1097 step 6: CanJoin's outputs and draws aren't in this record").
  - **Conversions keep the source version (MF4).**
    - Today two paths stamp the current version on data they didn't record:
      - GameDemo's ReevaluationRunner converts a JSON record to binary through `recorder.setMetadata`, which stamps `ReevaluationRecordVersion.current` (ReevaluationRunner/main.swift:603–626 → ReevaluationRecorder.swift:132–135, **verified**);
      - `LegacyRecordUpgrader` calls `stampedWithCurrentVersion()` (Tests/SwiftStateTreeTestSupport/LegacyRecordUpgrader.swift:95–99), against its doc's "as a 3.7 record".
    - After the bump, both would turn 3.7 data into a "3.8" record with old join semantics, and the pre-3.8 cause above would be lost.
    - Step 6 adds `ReevaluationRecorder.setMetadata(_:keepingVersion:)`. A conversion that only changes the representation keeps the source record's version, and the runner's converter calls it. The upgrader is pinned to the version it produces, "3.7".
    - The runner's binary-to-JSON branch skips the version check (main.swift:593–600, per Review r1). Step 6 makes it refuse a record newer than the build (`isReadable`), so a 3.7 CLI can't silently drop 3.8's new keys.
    - `minimumReplayable` stays 3.7.
    - **Test:** convert a 3.7 JSON fixture to binary with the 3.8 build. The result reads "3.7", and replaying it reports the pre-3.8 cause at its first join.
  - **The fixtures that change (S1):**
    - all 15 differential goldens (each carries `"version": "3.7"`, and `compareRecord` compares bytes and the decoded record, DiffCompare.swift:109–119);
    - `SyncOutputGoldenTests` (:3–8, :92–100);
    - the ReplayCompatibility and HybridEventFrame fixtures;
    - the hard-coded future-minor cases: NIOAdminRoutesReplayStartTests:312, SchemaFingerprintTests:707, ReevaluationRecordLogTests:438–451, ReevaluationReplayCompatibilityTests:660, and GameDemo's ReevaluationRunnerExitTests:81.

    Deliberate legacy fixtures (the 2.5 and 3.x compatibility fixtures) stay at their own version.
  - §4.6's Replay block, §6 and §10's step 6 row say this, and agree with §4.7.5 line by line.
- **D2, a leave and the join it releases share a tick turn today.**
  - The leave-in-flight marker clears at the leave's append (`endLeaveInFlight`, LK:5201), not at its apply.
  - The waiting join is released in the same step (KM:1286–1289 → `releaseEndedLeaveWaits`, KM:2937–2969).
  - On the resolver-free branch, its OnJoin is appended in that step (LK:5387 → 5479). With OnJoin resolvers the join goes to `.runOnJoinResolvers` (KM:2736–2738).
  - The tick takes every item with `resolvedAtTick < nextTickId`, ordered by (tick, sequence) (LK:4578–4586) (**verified**).
  - Rev 3.3's "They never share a tick turn" is therefore a property step 6 builds (§4.7.1), not today's behaviour.
- **D3, `AdapterErrorMapping.mapJoinFailure` has no switch.** It is an `if case .superseded`, a check for "full" in the error's text, and a fallback (AdapterErrorMapping.swift:20–29, **verified**).
  - Step 6 adds two arms, both before the "full" check:
    - `if case .alreadyJoined` → `JOIN_ALREADY_JOINED`;
    - `if case .custom(let m)` → `JOIN_DENIED` with `m`.
  - Done by #1199: one switch in `AdapterErrorMapping.joinErrorResponse`, used by the router and the adapter's join path.
  - The exhaustive switch over `JoinError` is the router's `joinErrorResponse` (LandRouter.swift:1699–1719, **verified**). It gains an `.alreadyJoined` arm, a compile error until it does.
  - §7's row maps `.alreadyJoined` to `JOIN_ALREADY_JOINED`, not `JOIN_DENIED` through `default` (S6).
  - **`JOIN_ALREADY_JOINED` isn't a new code (S6).** It exists (ErrorPayload.swift:7), and the router and the adapter already send it for a second join on a bound session (LandRouter:895–903, TA:6087–6093). After step 6 it has two causes: a second join on the same socket, and another session holding the player's slot. Its message names the cause.

#### 4.7.1 The leave's end (item 1, D2, MF8)

**The rule.** A takeover waits for the old leave's **end**, which is its apply or its drop, never its append. The window marker moves from "resolvers pending" to "from the entry's removal to its apply or drop".

- **The marker** is `leavesInFlight`, `[PlayerID: Epoch]` (KeeperModel.swift:43, **verified**), keyed by player with the removed entry's generation. The `Set<Epoch>` at LK:4718–4722 is the reservations, not the marker.
- **A leave that queues an input opens the marker.** The open moves from `leaveBegin`'s resolver branch (LK:5163–5164) to the segment that removes the entry (LK:5107), for every leave that goes on to queue a leave input. That is any leave with a handler on a live keeper, with or without resolvers.
- **A leave that queues no input ends in its removal segment (MF8).**
  - Two leaves queue no input. One has no handler; the other is a reevaluation keeper's viewer. `leaveBegin` returns `.done` with no lifecycle item for both (LK:5120–5123, **verified**). The `onJoinPending` branch (LK:5114–5118) is a third.
  - Such a leave opens no marker. Its end is in the removal segment, and it answers any waiter on that generation there with `.applied`: the entry is gone, and there was no write to wait for.
  - A viewer's leave (the observer, §4.7.6) also ends there. It removes the viewer's entry and its services, and touches no game state.
- **It closes in exactly three places:**
  - the leave's apply segment (in the turn that applies the leave input), after `HandleLeave.apply` returns;
  - its drop: `leaveResolversFailed` (LK:5177), a dropped leave input (`dropPendingInputs`, LK:5737) or a refused append;
  - the drain's `endAllLeavesInFlight` (LK:4710 and its four callers).

  `endLeaveInFlight` at the append (LK:5201) goes.
- **Each close answers every waiter on that generation** with the end's kind (`.applied` or `.dropped`), which becomes `ValidateContext.takeover`.
- **A duplicate disconnect** (a second leave for an entry that is already gone) finds no entry. It opens nothing and answers nothing, as today's `leaveBegin` returns `.done` when the entry is missing (LK:5071–5075, **verified**).
- **A drain or a land failure** answers the waiters with `.drained`. A waiting join is then refused with `JoinError.landShuttingDown` before its prepare, and its attempt ends there (§4.7.2).
- **Consequence on a tick land.**
  - The leave applies in tick N's turn.
  - The join's prepare starts only after that turn's close, so its input is resolved at a later tick and applies in tick N+1 or later.
  - The two never share a tick turn. This is a consequence of the wait, and the test asserts it.
- **The seam the tests hold at (MF9).** Live, nothing holds between a leave's append and its apply today:
  - only replay takes `.inputDrain` (ReplayLegacy:311), and KM:2588 says the core never takes it;
  - the live `.join` and `.leave` holds sit before intake (KeeperOwner:154–168, 199–206, **verified**).

  Step 6 uses no new await seam:
  - **On a tick land with its loops off**, the leave's input waits in `pendingItems` until the test steps the tick (`stepTickOnce()`). The hold is the unstepped tick.
  - **On a tickless land**, the input applies in the step that appends it, so step 6 adds a test-only apply gate, `KeeperTestGates.deferApply(of: .leave)`. It is a flag in the keeper's turn state that `applyInputs` reads: items of that kind stay pending, as if their tick hadn't come. `releaseApply(of:)` clears it and steps the input drain. It is a state flag, not an await, so the turn stays synchronous. It exists in DEBUG builds only.
- **Test** (no timing): a takeover on a tick land, through the unstepped tick, and on a tickless land, through the apply gate. Assert:
  - before the leave applies, the join's prepare hasn't started: its resolver records no call;
  - after the release, the join's apply sees the leave's write;
  - on a tick land, the join's tick id is greater than the leave's.
- **Tests for MF8:**
  - a takeover on a land with no leave handler: the join proceeds at once, and validate sees `.applied`;
  - a takeover on a land whose leave handler has no resolvers: the join waits until the leave input applies (held by the gate), then proceeds;
  - a duplicate disconnect during a takeover: no second marker, and the join proceeds once.

#### 4.7.2 Who owns the attempt (item 2, D7, D8, MF6, MF7, MF10, S3, S4, S10)

**The owner** is one value, `KeeperJoinAttempt`, a rename of `KeeperJoinDecided` (KeeperJoinTypes.swift:25–32), created at intake. It holds:
- the arrival token;
- the reservation, if one is taken;
- the generation it waits on;
- the session's identity (the requested `PlayerID`, `isVerified`);
- its **phase** (§4.7.11).

It travels with the join from intake through the wait, the resolve and the queued input. The keeper's turn state holds the active attempts by ticket (§4.7.11). Exactly one transition ends an attempt, `finishJoin(ticket, outcome)`. It releases the token and the reservation and answers the caller, and it is a no-op for an attempt that is already finished (MF6).

| End | Where (today → step 6) | Who ends it |
|---|---|---|
| refused at intake (stale #234, drain, `alreadyJoined` on a live entry, an unverified join while the player has an active attempt §4.7.3, ineligible takeover) | `joinDecide` LK:7686–7736 → intake | nothing is held yet: checks run before the token and the reservation are taken. No attempt exists, and no token is published |
| the wait ends drained | KM:2686–2698 / 1467–1481 → the waiter's answer | `finishJoin(.landShuttingDown)` |
| superseded (a newer attempt of the player that §4.7.3 lets start: a verified one, or any on a land that opted in) | LK:5252/5297/5461 → the fence after the wait and before the input's validate | `finishJoin(.superseded)` |
| cancelled (the caller withdrew, or its session disconnected, S3) | KM:2957–2963, 3035–3041; the router's `JoinAttemptEnd` | `finishJoin(.cancelled)` |
| prepare or resolve failed | CanJoin KM:2900, OnJoin KM:2921–2922 → one resolve | `finishJoin(error)` |
| append refused because a drain started during the resolve | the append's closed-intake path | `finishJoin(.landShuttingDown)` |
| validate refused, slot taken (`alreadyJoined`), `roomIsFull`, #234 stale on the accepted ID | LK:5305–5307, LK:7723 → the input's segment | `finishJoin(error)` in that segment |
| the join input dropped (drain or failure), tickless **and tick** | tickless KM:3156–3157; tick land: **no owner today** (D7: the join finished at `.done`, LK:5421) | `dropPendingInputs` ends the attempt the input carries with **`JoinError.landShuttingDown`** on both land kinds (S10: today a dropped wait gets `LandInputRejection.landClosed`, KM:3192, which the router charges to the refused-frame budget, LandRouter:142–147). It skips an attempt in the `applying` phase (§4.7.11) |
| applied | the insert, LK:5351 | `finishJoin(.joined(id))` at the end of the apply segment (§4.7.11) |

**The tick land's reply** (decided, the maintainer, 2026-12-08, option A): the join's caller is answered from the input's apply or drop, up to one tick later, and the answer can be validate's refusal. The tick land's early `.done` goes. Tickless lands are unchanged.

- **The fence's re-checks.** The arrival fence, the drain flag and the attempt's end are read twice:
  - at the leave's end, before the prepare, to skip a resolve nobody will use;
  - in the input's segment, before validate. This check is authoritative.

  The attempt's end covers the caller's cancel and its session's disconnect (S3). Today a routed disconnect marks `JoinAttemptEnd` and queues its cleanup behind the running join (LandRouter:~380; TA:1348–1352, 2375–2386), so a disconnected session can still reach apply. Step 6 sets the attempt's end from the router's mark through a nonisolated flag, as the caller's cancel does (`KeeperCallerCancellation`), so the authoritative check sees it. The remaining deadline is checked there too.

  **Tests:**
  - cancel an attempt while its resolve is held: after the release, no entry is inserted, the reservation is released, and the caller gets the cancel;
  - the peer disconnects while its join is parked behind a leave: no insert, no OnLeave for a join that never applied.
- **Two attempts sharing one leave.**
  - Today both wait on the same generation, and the newer one supersedes the older at the first fence, so only one reaches its prepare. This is today's newest-wins shape, #940 (**verified**; the audit's probe `Plan1129ProbeUnverifiedWaiterKeepsItsClaim` shows it for two unverified joins: the later token replaces the earlier while both wait behind one leave, LK:7633–7643, 5157–5166, 5201–5206 at 991f5851).
  - **Step 6 changes this for unverified joins (rev 4.1).** Two attempts share a leave only when §4.7.3 lets the second one start: it is verified, or the land opted in. Otherwise the second is refused at intake and never waits. So newest-wins remains for verified joins and for lands that opted in, and the first unverified attempt keeps its claim everywhere else.
  - The test that pins it is `RejoinHoldsPlaceTests` "a newer login during the older one's kick waits for that leave (#943): the older one is fenced out, the newer one joins, and p1's place is never given away".
  - Step 6 rewrites it on the leave's end, with both attempts held in the wait, and asserts that only the newer one's prepare runs. Its two logins are verified sessions (or its land opts in); a second case without either asserts the second login's `alreadyJoined` and that the first one joins.
  - Newest-wins is bounded by §4.7.3: an unverified attempt never supersedes another attempt, verified or not, unless the land opted in.
- **The cap (S4).**
  - Today the cap is skipped when the accepted ID has an entry or a reservation (`isReconnection`, LK:7709–7711, **verified**). A held reservation counts one place per player (LK:7716).
  - Step 6 keys the reservation on the session's ID at intake, and checks the accepted ID in the input's segment, after validate:
    - **The accepted ID has an entry, or a reservation that belongs to another active attempt:** the join gets `alreadyJoined`. So an alias join can't take the place a verified takeover of `mapped` reserved, which keeps #943's guarantee that the place is never given away.
    - **The accepted ID has a reservation that belongs to this attempt:** the cap is skipped, as for a reconnection today.
    - **Any other ID:** the cap counts entries plus every reservation not owned by this attempt.

  **Tests**, replacing rev 3.4's P-2a:
  - maxPlayers 2: p1 reserved by its takeover, p2 present, p3 refused `roomIsFull`, then p1 joins (today's `RejoinHoldsPlaceTests` "a newcomer during the kick is refused…" keeps this shape, **verified**: it passes at d883cccd);
  - an alias land (LandRouterJoinAttemptTests:163's): `alias-mapped` while a verified takeover of `mapped` is reserved gets `alreadyJoined`, and the verified joiner then joins.
- **A leaked reservation can't keep a land alive.**
  - Test: every attempt gets exactly one completion before any bulk clear. A debug counter of active attempts is asserted zero when the drain finishes.
  - The drain's `endAllLeavesInFlight` ends every active attempt through `finishJoin(.landShuttingDown)`, never by clearing reservations directly.
- **The empty-room timer (D8, MF7).**
  - It arms and fires on `players.isEmpty` only (LK:5039, KM:801, KM:2446; ReplayLegacy:970). Step 6 makes the condition `players.isEmpty && reservations.isEmpty`, so a takeover whose old entry is removed doesn't destroy the land during its wait.
  - **Re-arm (MF7).** `scheduleDestroyIfNeeded` is today called only from the leave paths (LK:5029–5041, **verified**). So a takeover of the last player that is then refused, cancelled or fails its resolve would leave an empty land with no timer. `finishJoin` therefore calls `scheduleDestroyIfNeeded` in the segment that releases a reservation, with the same guards: the drain flag (no arm after a drain started) and a fresh destroy ticket.
  - **Tests:** a takeover with OnDestroyWhenEmpty and a 0-second timer, held in the wait, after which the land survives and the join applies. Then three cases, each ending with the land destroyed: the held join refused by validate, cancelled, and failing its resolve.

#### 4.7.3 Takeover eligibility (item 3, D5, MF10)

- **Where `isVerified` is set:** as rev 3.3 lists (§4.6, "Who sets `isVerified`"). At d883cccd the adapter's identity flag is only `isGuest` (TA:2240, **verified**). `PlayerSession.isVerified` is new and public (§7). A guest's player ID defaults to the session ID, and hosts can supply a factory (TA:948–953, 1167–1168), so a guest's ID isn't always fresh. That is harmless, since guests are never verified.
- **Eligibility is decided at intake, before the arrival token is published.** A join is a takeover when the session's `PlayerID` has a live entry, a leave in flight, or an active attempt.
  - **The session is verified, or the land opted in** (`AccessControlConfig.unverifiedTakeover`): the takeover starts.
  - **A live entry, an unverified session and no opt-in:** `alreadyJoined`. No token is published and nothing is displaced.
  - **A leave in flight (the old socket is already closed) and an unverified session:** not a takeover. The join waits for the end and proceeds (a reconnect by name), unless the rule below refuses it.
  - **A fast reconnect without the opt-in.** An unverified client that reconnects before the server has seen its old connection close finds a live entry, so it gets `JOIN_ALREADY_JOINED`. After a half-open drop (no FIN) the old entry stays live until the keepalive closes it: a 30 s ping interval plus the 20 s default pong timeout (WebSocketSessionHandler.swift:119–121, NIOLandHost.swift:72, per Review r1), so up to about 50 s. **Decided (the maintainer, 2026-12-08, option B):** step 6 documents it, in §4.7.8 and the user docs: such a reconnect can be refused with `JOIN_ALREADY_JOINED` until the server sees the old connection close, and the app retries or the land opts in. No client change.
- **An attempt's claim lasts until the attempt ends, against every unverified join (rev 4.1).**
  - **The rule:** while a player has an active attempt, verified or not, an unverified join for that player is refused at intake with `alreadyJoined`. It doesn't wait, it publishes no arrival token, and it doesn't touch the cap. "Active" is from the attempt's intake to its one completion (§4.7.11), so it covers an attempt that has no entry yet.
  - **The exception:** a land that opted in (`AccessControlConfig.unverifiedTakeover`). There an unverified join starts as a verified one would: it supersedes the active attempt by newest-wins, which is today's behaviour.
  - **A verified join** is never refused by this rule. It supersedes an active attempt, verified or not, by newest-wins.
  - **Why the first one wins.** Without a verified identity the keeper can't tell the same person's second try from another client using the name. Refusing the second keeps the place for the one that asked first, as the live-entry rule above keeps it for the one that is in.
  - **This changes today's behaviour**, where the newer unverified join wins. It breaks no production path: the two server-side `join(playerID:)` constructors assert a verified session, and both wire paths build their session in `preparePlayerSession` from the host's authentication (the audit's reading, on main 991f5851).
  - **Decided** (Main, by the maintainer's delegation, 2026-12-08; recorded on #1097): the first unverified attempt keeps its claim. The refusal uses `JOIN_ALREADY_JOINED`, and the client retries after the first attempt ends.
  - **Tests:**
    - two unverified joins behind one leave, no opt-in: the second gets `alreadyJoined`, no second token is published, and the first applies;
    - the same on a land that opted in: the second supersedes the first, and only its prepare runs;
    - an unverified join, then a verified one for the same player: the verified one supersedes it.
- **The verified attempt's case of that rule (MF10).**
  - The claim is carried by the attempt (§4.7.2), not by the leave marker. The marker closes at the leave's apply or drop, while the verified join may still be in its prepare, its resolve or its queued input.
  - While a player has an active attempt whose session is verified, an unverified join for that player is refused at intake with `alreadyJoined` (unless the land opted in), as the rule above says for any active attempt. It publishes no arrival token, so it can't supersede the verified attempt by newest-wins. This holds whatever the verified attempt waits on: a takeover's leave, an ordinary disconnect's leave, or nothing (its resolve or its queued input).
  - A verified join that arrives while another verified attempt is active supersedes it by newest-wins, as today.
  - This closes #1109 item 3's hole: today J2b and J2c read the marker alone (LK:5257–5259, 5302–5304, **verified**).
  - **Decided (the maintainer, 2026-12-08, option A):** that refusal uses `JOIN_ALREADY_JOINED`. The client retries after the verified attempt ends.
  - **Tests**, one per point where the verified attempt can be:
    - an unverified join while a verified one waits on an ordinary disconnect's leave;
    - after the takeover's leave has ended, while the verified one resolves;
    - after its input is appended, before its tick.

    Each asserts the intruder's `alreadyJoined`, that no arrival token was published (the verified attempt isn't superseded), and that the verified join applies.
- **A prebuilt session is the server's assertion (rev 4.1, the audit's should 2).**
  - The adapter's public `performJoin` and `admitJoin` take a `PlayerSession` and an `AuthenticatedInfo` as two arguments, and the keeper receives the session unchanged. Nothing binds the authentication to the submitted player (the audit's probe `Plan1129ProbePrebuiltAdmissionDoesNotMixPrincipals`).
  - **The `PlayerSession` is authoritative** (confirmed by Review on #1160). A caller of those entries is server code, and the session it passes, `playerID` and `isVerified` included, is its assertion, as with `LandKeeper.join(session:)`. The `AuthenticatedInfo` is kept with the session's membership and isn't read for identity or eligibility. Their documentation says so, and says that a host passing a session built from a client's unauthenticated claim must leave `isVerified` false.
  - The wire paths don't use this form: they build the session and its `isVerified` from one source in `preparePlayerSession`. So this is a statement about the server API, not a wire bypass.
  - The alternative, deriving the session's identity from the `AuthenticatedInfo` inside those entries, changes two public signatures' meaning and is left out of step 6.
  - **Test:** `performJoin` with a session for `a` (unverified) and an `AuthenticatedInfo` for `b`: the join is `a`'s and is treated as unverified, on a live entry of `a` it gets `alreadyJoined`, and a verified session for `a` with the same `AuthenticatedInfo` for `b` takes over (confirmed by Review on #1160 for that head).
- **#234's stale refusal** stays on the **accepted** ID, in the join's turn, after validate (today LK:7686–7707 via `refusesResolvedJoinInTurn`, KeeperTurnSide.swift:343, **verified**). Intake sees only the session's ID, so the in-turn check is the one that covers a mapped ID. It is a synchronous `callOut` that can fail the land (LK:7688–7702, 5798–5818). On that exit the attempt ends through `finishJoin(.landShuttingDown)`, and the open-verdict counter (§4.7.7) closes too (S5).

#### 4.7.4 The old socket on a takeover (item 4, MF5)

Today the adapter retires the old session (its membership, tickets, `closeSessionBehindQueuedFrames`, sync state) only from `admitJoining`, on the new session's admission (TA:2061–2094 via TA:1861, **verified**). After step 6 the keeper removes the old entry at the takeover's start, so the old socket has to be retired at that point, whether or not the join later succeeds.

- **Not through the membership queue (MF5).** `performJoinQueued` holds the adapter's membership queue across `await keeper.joinReportingAdmission` (TA:2333–2357, 2395; the queue at TA:3269–3279, **verified**). A retirement queued there would run only after the whole join returns. If admission waited for it, that would be a self-deadlock, the classic `dispatch_sync` onto your own queue.
- **The ordering point: the keeper's removal segment, through the transport port.**
  - The segment that removes the old entry for a takeover is the join's intake step. It runs while the joining request holds the membership queue, as admission does.
  - That segment calls a new synchronous port method, `retireSessionInStep(playerID:sessionID:entryGeneration:connectionGeneration:)`. It is `nonisolated`, runs `assumeIsolated` on the shared executor, and has the same shape as `admitJoiningSessionInStep` (TransportAdapter+LandKeeperTransport.swift:20–26, **verified**).
  - The adapter retires that session when the entry generation and its connection generation are both still current (a `GenerationTable` ticket checked with `ifCurrent`). A late or duplicate retirement of a newer session is a no-op.
  - So the retirement precedes the join's prepare, and with it the admission in the join's apply segment, by construction: they are two segments of one turn order.
- **`supersedeSessions`** on admission keeps its checks but finds the session already retired (idempotent).
- **As built (slice 2).** The port method is `retireSessionInStep(playerID:sessionID:entryGeneration:joiningSessionID:recordsSyncStream:)`. `joiningSessionID` names the session taking over, so the adapter keeps the player's slot for that join and releases it at that join's exit when the player has no session left (a retirement leaves no later disconnect that would). A join whose admission was made in its step and no longer stands when the join returns (the session was retired meanwhile) ends there; it isn't admitted again. The empty-room timer starts over at the last reservation's end only after a firing was ignored for a reservation. It has no `connectionGeneration:` parameter: the keeper holds no connection generation. The adapter retires the session only while it is still a member of the player with the kicked entry's generation as its input ticket (stored at its admission, compared with the generation the kick captured). The keeper makes no call when the session taking over has the kicked entry's own session ID (a session's own rejoin, and the reused-ID case): the socket under that ID is the joiner's. `recordsSyncStream:` tells the adapter whether to return the player's clear marker, as it does for an admission; the keeper records it in the same step. The method has a default that retires nothing, so another transport keeps the retirement at its admission.
- **Tests, through the real routed join** (`LandRouter`, a real `TransportAdapter`):
  - a takeover that succeeds: the old socket is closed exactly once, before the new one's join reply, and the new socket stays open and joined;
  - a takeover whose validate refuses: the old socket is closed, its membership and tickets are gone, the new socket gets `JOIN_DENIED`, and the player has no session (rev 3.3's accepted cost 1);
  - a takeover by a session that reuses the old session's ID: the connection generation keeps the new connection.
- **Reusing a session ID is not a supported reconnect (rev 4.1, the audit's should 3).**
  - The case above pins that a retirement decided for the old connection can't close a new one with the same ID. It promises nothing more.
  - Today a connect with no authentication inherits the authentication cached for that session ID (the audit's probe `Plan1129ProbeReusedAdapterIDDoesNotInheritAuthentication`: the replacement gets the old connection's player, `isGuest: false`). With step 6 that inherited authentication would also make the session verified.
  - The stock WebSocket transport gives every connection a fresh ID, so no supported path reaches this. Step 6 states the requirement in the transport port's documentation (a transport must not reuse a session ID across connections) and makes no reconnect promise for a reused ID.
  - Fencing the cached authentication by connection generation is the full fix. It is adapter work outside step 6, tracked in #1159.

#### 4.7.5 Replay (item 5, D1, MF1, MF2, MF3, S9)

- **The marker:** see D1 (metadata 3.8).
- **The sequence stays at the append** (Review's early read). A tick turn orders its inputs by (tick, sequence) before any validate runs (LK:4578–4586, **verified**), so a join input needs its key when it is appended. Taking it at the accept would be circular.
- **The rule for what replay re-runs (MF1).** It follows rr's and Chronicle's: record the non-deterministic inputs at the boundary, and re-execute everything inside it.
  - A decision whose inputs are all in the record (the state, the recorded resolver outputs, the recorded context) is re-run on replay and compared.
  - A decision that reads anything else (the membership, the reservations, the arrival tokens, transport timing, cancellation, the drain) is recorded as a fact and replayed from the record.
  - Replay can't re-derive the framework's refusals:
    - replay never inserts recorded joins into `players` (the replayed `.join` only runs OnJoin, LK:6296–6315);
    - the reservations are added only on live intake (LK:7732);
    - `refusesResolvedJoinInTurn` returns false off live mode (KeeperTurnSide:325–327, 343–345);
    - `latestJoinArrivals` is live-only;
    - on a reevaluation keeper, `players` holds the viewers (§4.7.6).

    All of these are **verified**.
- **The 3.8 `"join"` event.** These are new optional fields of `ReevaluationRecordedLifecycleEvent` (ActionRecorder.swift:422–447):
  - `requestedPlayerID`: the session's `PlayerID`, which validate reads (MF2). The existing `playerID` field becomes the **accepted** ID, nil when the join was refused before an ID was accepted. `deviceID`, `isGuest` and `metadata` stay as they are, and they and `requestedPlayerID` rebuild the `PlayerSession` replay hands to validate (today it rebuilds it from the one ID, ReplayLegacy:750–764).
  - `isVerified`.
  - `takeover`: `applied`, `dropped`, or absent when the join isn't a takeover. It can't be read off a sequence gap, since a drained input is a gap too.
  - `disposition`: `accepted`, `refusedByValidate`, or a framework refusal kind (`superseded`, `cancelled`, `landShuttingDown`, `alreadyJoined`, `roomIsFull`, `stale`).
- **Replay, by disposition:**

  | Recorded disposition | Live validate ran | Replay |
  |---|---|---|
  | `superseded`, `cancelled`, `landShuttingDown` (checked before validate) | no | skips the input without running validate; replayed disposition = recorded |
  | `refusedByValidate` | yes | runs the land's validate with the recorded inputs; it must refuse |
  | `alreadyJoined`, `roomIsFull`, `stale` (checked after validate, on the accepted ID) | yes | runs validate; it must accept with the recorded accepted ID; then takes the recorded refusal instead of applying |
  | `accepted` | yes | runs validate; it must accept with the recorded accepted ID; then applies (OnJoin's apply) |

  A difference in verdict or in accepted ID is a mismatch. Replay keeps no membership of recorded players, and viewers are never part of any check.
- **The rejected list carries a refused join (MF3).**
  - `rejected` is a list of input sequences (`[Int64]`, ActionRecorder.swift:496, :538, **verified**).
  - Today a `.lifecycle` item never reaches the catch that fills it: it is applied, recorded as a success, and skipped with `continue` (LK:6604–6609, **verified**). Rev 3.4's "filled for any pending item" was wrong.
  - Step 6 gives the join input a fallible apply path. A refusal in the input's segment throws into the same catch as an action's (LK:6615–6624), so the join's sequence goes on the rejected list.
  - `rejectedDivergence` (ReplayLegacy:461–470) compares sequence sets only. For a join, the kinds are compared through the disposition field: replay's disposition must equal the record's.
- **Services on replay (S9).** Validate's `entryServices` on replay are the replay keeper's services override, as for an action's validate. The live per-entry merge (LK:4114–4126) isn't rebuilt: a per-session pure service binding is not reproduced on replay. That is a stated limit.
- **A join refused before its input is appended** (at intake, in the wait, in the resolve) takes no sequence and isn't recorded, as today.
- **The replay shapes**, each pinned by a test that records live and replays, on a tick frame and on a tickless pass (ReplayLegacy:384–392, 783–795):
  1. a leave, then a join, on separate tick frames (the takeover on a tick land, §4.7.1);
  2. **the leave, then the join recorded as rejected** (the takeover whose validate refused, §4.7.4). Both events are in the record, and the join's sequence is on the rejected list;
  3. the join alone, after a dropped leave (`takeover == .dropped`): the leave's sequence is a gap;
  4. **MF1's case:** maxPlayers 2, A joined, B's takeover holding its reservation, C joins and is refused `roomIsFull`. Replay passes, and C is never inserted;
  5. the same record replayed with a viewer whose ID equals a recorded player's: replay passes (viewers aren't checked);
  6. **MF2's case:** the alias land (LandRouterJoinAttemptTests:163, strips `alias-` and denies `deny`). `alias-deny` is accepted live as `deny`, and replay's validate sees the requested `alias-deny` and accepts it as `deny`.

#### 4.7.6 An observer's join on a reevaluation keeper (item 6, S7)

- Today the observer's insert is LK:5349, and OnJoin is skipped by the guard at LK:5355–5357 (**verified**).
- After step 6 the observer's join runs prepare, resolve and validate, and skips apply (rev 3.3). The membership is written by an **observer admission**: a keeper-side insert, with no call of the land's apply, in the same segment as validate.
- **It writes three things, and never game state:**
  - the entry;
  - the generation-bound `playerServices`;
  - the destroy timer's cancel (LK:5349–5353, **verified**): a viewer keeps the replay land alive as a player does.
- **It takes no sequence and never enters `pendingItems`.** Replay fails any queued item that no recorded pass names (ReplayLegacy:318–359, **verified**), and a tick land's reevaluation keeper only steps recorded ticks. So the observer's validate runs in its intake step, not in an input's segment.
- The test (HandlerServiceMarkerTests' rewrite) asserts:
  - the entry exists;
  - `state` is unchanged;
  - validate saw the services override;
  - the replay's pending items are untouched.

#### 4.7.7 The §4.2 guards (item 7, D6, S5)

- **The structural guard:** PR B's compiler guard.
  - The stored stages are `private` in `StagedEntry.swift`, and `StagedEntryGuardTests` keeps them so (#1116).
  - That test parses only `TypedEntry`. So the join entry is a `TypedEntry` (with `NoEntryInput`, as OnInitialize's is), not a type of its own, and the guard covers it unchanged (S5).
  - There is no lint: D6's finding stands, and the type rule replaces it (plan §4.2, amended in #1116).
- **The debug guard** (step 6): an open-verdict counter on `KeeperTurnSide`, raised when a validate returns `.accept`. It is lowered when that verdict's apply or refusal finishes, including the stale `callOut`'s land failure (§4.7.3).
  - It is asserted zero at two places: every await the turn driver performs, and the step's exit. The step's exit comes before any effect product launches, so a separate check at the launch would never fire first. Rev 3.4's third point is collapsed into the step's exit.
  - It builds on `TurnCore.isStepping` and `isInSegment` (SwiftStateTurns/TurnCore.swift:142 and :150, **verified** to exist).
  - **Negative tests, one per point, as exit tests** (CI and cloud, never the Mac):
    - a test-only entry that returns `.accept` and stages its apply into a product traps at the step's exit;
    - a test-only driver await with an open verdict traps at the await.
- **Standalone-stage access (D11) and PR B's retained legacy join:**
  - after PR B the stages can't be reached outside StagedEntry.swift;
  - the legacy CanJoin closure (`TypedCanJoinEntry`) is read-only and has no apply, so it can't split a verdict;
  - step 6 removes it.

#### 4.7.8 The inventory (item 8, MF9, S2, S6)

**Manual-tick drivers (MF9).** Under option A, a tick land's join is answered at its apply. So a caller that drives ticks itself (loops off) and awaits a join before stepping the tick that applies it hangs. The inventory, from a read-only sweep at d883cccd (a test counts when it awaits a join on a tick land whose ticks are driven by hand, before the tick that applies it: loops off, an hourly tick with loops on, or a router/adapter join that awaits admission inline):
  - **Totals:** about 77 files and about 335 test functions or sites:
    - about 182 in SwiftStateTreeTests, in 37 files;
    - about 123 in SwiftStateTreeTransportTests, in 24 files;
    - 2 in SwiftStateTreeNIOTests;
    - 20 in the Examples' tests, in 9 files;
    - 9 sites in the Examples' benchmarks and runner.
  - **Not found by a tick grep:**
    - `Rejoin.swift:76`;
    - four files that tick through `VerifierFixture.tick()` (SyncOutputGoldenTests, RecordLogLiveRunTests, PortlessInitializeRecordTests:49, RecorderReleaseTests:116);
    - `SwiftStateTreeTesting/DeterminismCheck.swift:318–320`, a **public** API whose `.join` step awaits before its `.ticks`;
    - `KeeperStepBench/BenchDriver.swift:28`.

    `simulateRouterJoin` (TransportTestHelpers.swift:23) is used by 46 Transport files; those on an hourly-tick land are at risk and aren't counted one by one.
  - **No existing helper survives.** `joinOnTickLand` (TransportAdapterJoinFlipTests:785) and `joinMember` (TransportAdapterJoinHeldEventsTests:204) step concurrently, but wait first for a milestone that comes only after the keeper's join returns. The join-then-step helpers hang:
    - `ShutdownTurnTests:223`, `InitializeTwoStageTests:290`, `ReplayRecordRangeTests:69`, `HandlerServiceMarkerTests:110`;
    - `VerifierFixture.join` (SyncOutputVerifierTests:299);
    - `SyncStreamProducerTests:109`.
  - **This cost wasn't known when option A was decided** (2026-12-08). It goes back to the maintainer with these numbers (below), before step 6 starts.

- **The fix in each:**
  - start the join as a task, step ticks until the task finishes, then await it;
  - or a shared helper, `joinStepping(_:)` in `SwiftStateTreeTestSupport`, which does that with a bound on the ticks (it fails the test past the bound instead of hanging).
- Benchmarks (EncodingBenchmark, `Rejoin.swift`) step their own ticks around the join in the same way.
- `Rejoin.swift` declares no handler, so it needs tick driving, not a migration to `HandleJoin`/`HandleLeave`. Rev 3.4 was wrong there.
- `TakeoverHandoffTests` (:129–163) awaits `joinAs` and `rejoin.value` before any `stepTickOnce()`, with loops off. It moves to the helper. Rev 3.3's "keeps it green" holds only after that change.
- **The question for the maintainer (through Main).** Option A answers a tick land's join at its apply. That changes the contract of about 335 test sites, 9 benchmark and runner sites, and the public `DeterminismCheck` join step. Three ways on:
  - **(A1) Keep A and migrate.** A bounded `joinStepping` helper, the two concurrent helpers reordered (step while waiting), every site moved, and `DeterminismCheck`'s `.join` step steps ticks until the join's reply. One mechanical commit in step 6, large but uniform.
  - **(A2) Keep A, with a manual-tick convenience.** A keeper with its loops off applies a join input in the step that appends it, as a tickless land does. Lands with loops on keep A. It saves the migration, but makes the join's tick differ between tests and production, so the tests stop covering D2's separation and A's reply timing on tick lands. Not recommended.
  - **(B') Revisit A.** The tick land answers the join at its append, as today, and a later refusal in its segment ends the player's new entry with a leave. This undoes the maintainer's decision and the takeover's handoff guarantee. Not recommended.

  Recommended: **(A1)**. The migration is mechanical, and the tests then exercise the production timing.

**Resolver declarations merged into the join (S2).**
- `KeeperCoreDifferentialTests:423–428` declares `CoreDiffJoinResolver` in both CanJoin and OnJoin. The merged declaration refuses same-name outputs (Resolver.swift:113–116), and the executor throws `duplicateOutput` (ResolverExecutor.swift:259–265).
- **The migration:** identical declarations of one resolver type merge into one; the join's prepare lists each resolver once.
- Under a mapped ID, CanJoin's copy saw the requested ID and OnJoin's the accepted one. After the merge the resolver runs once, in prepare, before the ID is accepted, so it sees the requested ID. The migration note says so, and the test that declared it twice asserts the one output.

**Other tests and callers:**
- **`LandRouterJoinAttemptTests.mappedNewerAttemptSupersedes`** (:599–618) becomes an `alreadyJoined` case. Two cases are added: a mapped join whose leave is in flight (`alreadyJoined`), and a retry after the leave's apply (joins).
- **`RejoinHoldsPlaceTests.failedKickReleasesTheHold`** (:173–190; D4) changes contract.
  - There is no kick in a join after step 6: the takeover's leave is an ordinary leave, and a dropped one lets the join proceed (`ValidateContext.takeover == .dropped`).
  - The case becomes "a dropped takeover leave: the join proceeds and validate sees `.dropped`".
  - Today's KM:3101–3104 failure path goes.

**The reconnect (decided, the maintainer, 2026-12-08, option B: docs only).**
- **Who hits it.** `Tools/CLI/scenarios/game/test-reconnect-rebuild.json` (line 18) and the SDK's `runReconnect` (sdk/ts/src/core/session.ts:93–113) rejoin after a close.
  - Once the server has seen the close, the rejoin waits and proceeds (§4.7.3).
  - A named client that rejoins **before** the server saw the close is a takeover by an unverified session. GameDemo sets `unverifiedTakeover` (rev 3.3), so it proceeds.
  - On a land without the opt-in (the Demo cookie land, any user land), that join gets `JOIN_ALREADY_JOINED`.
- **The decision.** Step 6 changes no client code, and the server's behaviour is as §4.7.3 states.
  - §4.7.3 and the user docs (`docs/`, English and zh-TW) say that on a land without the opt-in, a fast reconnect can be refused with `JOIN_ALREADY_JOINED` until the server sees the old connection close.
  - A half-open drop can take up to about 50 s (30 s ping + 20 s pong).
  - The app retries, or the land opts in.
  - An SDK retry, and keeping the wire code in the SDK's join result, are later optimizations.
- **SDK facts, recorded for that later work (S6).** These are out of step 6's scope.
  - `view.ts:291, 691–707` resolves a refused join as `{ success: false, reason }`: it drops the code and doesn't reject.
  - `JOIN_ALREADY_JOINED` also means a second join on one socket (D3).
  - A retry spends the refused-frame budget: 8 by default (HandshakeFrameLimit.swift:23), and LandRouter:1541–1547 closes the socket past it.
- The E2E suite and the SDK tests run unchanged in step 6's CI.

**Docs:**
- `.dropped` means the keeper dropped the leave's write;
- an abandoned resolver may still finish an external save;
- the handoff guarantee holds only for a leave whose resolve succeeded.

#### 4.7.9 §7's completeness (item 9, D3, S8)

These go into §7's step-6 row:
- `PlayerSession.isVerified`;
- `AccessControlConfig.unverifiedTakeover`, with its `LandConfig` plumbing and the initializer signatures;
- `JoinError.alreadyJoined`, mapped to `JOIN_ALREADY_JOINED`;
- `ValidateContext.takeover`, `ValidateContext.entryServices`;
- `HandleJoin`, `HandleLeave`, and the removal of `CanJoin`, `OnJoin` and `OnLeave`;
- `LifetimeHandlers.onLeave` and its resolver arrays, replaced by the leave entry;
- the public `canJoinResolverExecutors`, `onJoinResolverExecutors` and `onLeaveResolverExecutors`, and the public `LandDefinition` init's labels (LandDefinition.swift:105–126, 201–207, S8);
- `ReevaluationRecordedLifecycleEvent`'s new fields (`requestedPlayerID`, `isVerified`, `takeover`, `disposition`) and its memberwise init (ActionRecorder.swift:421–447, S8);
- `ReevaluationRecorder.setMetadata(_:keepingVersion:)` (D1, MF4);
- `LandKeeper.join(session:)` and `LandKeeperProtocol.join` returning `PlayerID`.

**The adapter mapping:** D3 above.

**Per-entry services for the leave's prepare.** KeeperPlayerServicesTests asserts that the leave resolver reads them (:151–159, :162–173, :225–234; the resolver is defined at :62–67, **verified**). §4.6 gives `entryServices` to the join's prepare only. So `ValidateContext.entryServices` is present on the **leave's** prepare too, built from the outgoing entry. The test's leave resolver keeps its assertion.

#### 4.7.10 The nit (item 10)

§4.6's heading reads "rev 4; §4.7 amends it". The "no version bump" sentence and §6's "no record format changes" follow D1.

#### 4.7.11 The attempt's phase: one completion (MF6)

- **The failure today.** `applyInputs` removes items only after the batch (LK:~6637).
  - A refused admission port call fails the land in the apply segment (`applyReentryFailure` → `failLand` → `dropPendingInputs`, LK:5610–5622, 5677, 5737–5755, **verified**).
  - So the join being applied is still pending, and it is dropped too.
  - With rev 3.4's table, the "applied" row and the "dropped" row would both end it: a debug trap, or two replies in release.
- **The phase.** The keeper's turn state keeps the active attempts by ticket: `[JoinAttemptTicket: JoinAttemptPhase]`, with `waiting`, `resolving`, `queued`, `applying` and `finished`. This is the complete-exactly-once rule of a continuation or a promise, kept in turn state.
  - The apply segment claims the attempt (`queued → applying`) before validate.
  - `dropPendingInputs` skips an item whose attempt is `applying` or `finished`.
  - `finishJoin` moves any phase to `finished` and is a no-op on `finished`. A late resolve completion for a finished attempt is discarded.
- **When the reply is final.** The apply segment's end decides it:
  - if the segment finished with the join inserted and admitted, the reply is `.joined(id)`;
  - if admission failed, or a sync failure failed the land within that segment, the reply is `JoinError.landShuttingDown`, and the land's failure is the cause.
- **What the record says** when apply ran and admission then failed: the `"join"` event with `disposition = accepted` (validate accepted and apply ran; the state changed), followed in the same pass or frame by the land's failure (`landFailure`, 3.4 on). Replay applies the join, then stops at the recorded failure, as for any input whose segment failed the land.
- **Test:** a join whose admission port call refuses (a test transport). Assert exactly one reply (`landShuttingDown`), no second `finishJoin` (the debug counter), and the record's accepted join followed by the land failure, replayed without a mismatch.

#### 4.7.12 The audit's probes, as step 6's red tests (rev 4.1)

The audit ran six probes on main 991f5851. Each names something step 6 changes, so each becomes a red test in the step-6 pull request's first commit, written on the harness (#1151) where it drives a keeper.

| The audit's probe | On main today | Step 6's test asserts |
|---|---|---|
| `Plan1129ProbeUnverifiedWaiterKeepsItsClaim` | the later unverified token replaces the earlier while both wait behind one leave | the second is refused `alreadyJoined`; the first applies (§4.7.3) |
| `Plan1129ProbeUnverifiedLiveEntryIsRefused` | an unverified join on a live entry kicks it | `alreadyJoined`, the entry untouched (§4.7.3) |
| `Plan1129ProbeResolverStartsAfterLeaveApply` | on a tick land the rejoin's OnJoin resolver starts after the old leave is appended and before its write applies | the join's prepare starts only after the leave's apply (§4.7.1) |
| `Plan1129ProbeJoinAppliesInLaterTick` | one manual tick applies the old leave and the new join at the same tick ID | the join applies in a later tick than the leave (§4.7.1, §4.7.8) |
| `Plan1129ProbePrebuiltAdmissionDoesNotMixPrincipals` | a prebuilt session and a separate authentication aren't bound to each other | the session is authoritative, as §4.7.3 states |
| `Plan1129ProbeReusedAdapterIDDoesNotInheritAuthentication` | a connect with no authentication inherits the cached one for its ID | not fixed in step 6 (§4.7.4); the test stays with the issue that fences it |

Not probed, because main has none of it yet: `isVerified`, `alreadyJoined`, the replay round trip and the opt-in. Their tests are rev 4's (Probes, "The step-6 cases").

#### 4.7.13 A waiting join and the adapter's membership queue (I1, rev 4.7)

Anchors in this section and in §4.7.14 are at d0e297c8, main with #1165 merged (TA = TransportAdapter.swift, LR = LandRouter.swift, LK = LandKeeper.swift, KM = KeeperMachine.swift, KO = KeeperOwner.swift). Rev 4.5 answered round 1 on #1172 rev 4.6 answered round 2, and rev 4.7 answers round 3 (3 must-fix after the three passes' triage, all in this section's text; the design stands). Two things guide it: the pull request changes as little on the wire as it can, and where main's behaviour is kept, the section says so and names what it leaves alone.

**As built (rev 4.8).** After round 4 this part went code first, and the section below is its design record. Where the code differs from the text that follows, the code is right and these lines say how:
- **The slot.** A live record keeps the slot of the player it requested and of the one CanJoin resolved it to, and the join's end releases under both names (`releasePlayerSlotIfUnused`). The tests table's row that says no schedule was found for two of the three releasers is wrong: both have cases (a live attempt naming the player when its member disconnects; a second join of a session that fails before its insert, which on main undid the session's earlier admission, #1188). The end item's failure arm undoes an admission only for a record that is `admitted`.
- **The `closed` arm** shares the disconnect's item's own code for the session's part and for the player's tail (`endSessionOwnState`, `clearPlayerStateIfLastSession`), so the sync cache, the per-player tables, the recorded clear and the initial-sync marker go with the slot; the four steps listed below name only part of that.
- **A flip failure thrown by the admission** is answered by the router's `answerFlipFailure`, the whole of the flip waiter's failure switch (a supersede, a flip timeout and an overflow included), and that arm comes before the hand-off to the budget's expiry.
- **A departed connection's join.** Its failure is the stale refusal only when the failure is the cancel that voided it; any other failure (the land failed or is shutting down) is thrown as before.
- **An older connection's final frame** returns before it changes anything when a later connection's record has another generation, as it already did against `connectionGenerations`; it doesn't write the tombstone either.
- **The `inserted` mark** is a flag on the router's `JoinAttemptEnd`, set through a closure the call carries; an adapter used directly has none and doesn't need one.
- **Not staged by a case:** the lag close as a close site (it reaches such a session only for a same-session rejoin of a flipped session), and the budget's cancel with the handler first for a parked takeover (the two orders are covered for a join in CanJoin's resolver, and the timer-first order for a parked takeover).
- **Left to #548:** the case showing that ending the tickets doesn't fence a parked join is on that issue, not in this change.

**The defect, on main today.** The adapter runs every membership change of a land through one serial queue (`enqueueMembership`, TA:3403). A join's queue item is `performJoinQueued` (TA:2466), and it awaits the keeper's whole join inside the item (TA:2514). The item therefore lasts as long as the keeper's join does:
- CanJoin's and OnJoin's resolvers, bounded by their own deadline;
- since slice 2 (#1164), a takeover's wait for the old leave's apply, bounded by the land's tick (`.awaitLeave`, LK:5217);
- under option A (§4.7.2), every join on a tick land, until the tick that applies it.

Every other join, disconnect and registration of that land waits behind it (probe P1). With option A as written, a tick land would admit one join per tick.

**The rule.** The queue orders a join's *start* and its *end*; it is not held in between. This is a monitor's wait: the lock is released for the wait and the condition is re-checked on wake. Narrowing a critical section across a wait is safe only when every invariant the section protected has a new home, so the rest of this section is that list.

##### The attempt record

One adapter record per join, by session ID, from the start item to the end item: `joinAttempts: [SessionID: JoinAttemptRecord]`. It replaces `expectedAdmissions` (TA:748), whose lifetime differs from the join's at both ends (it outlives the session's disconnect and is consumed at the in-step admission, TA:2185). It holds:
- the router's attempt number and the requested player; the resolved player once the keeper asked with it and the check passed (so a refused attempt doesn't shadow others until its end item runs). A direct join has no attempt number; its record gets the resolved player too, for the slot's rule;
- the connection generation the start was given (#911, #1159);
- what the admission needs (authentication, the join response builder, the deadline, the router's attempt end);
- the keeper's handle (below);
- its state: `started`, then `admitted(entryGeneration)`, written by the keeper's in-step admission;
- the `inserted` mark the keeper sets (below);
- two marks: `left` (the session's disconnect ran while the record was `started`) and `closed` (a close outside the queue ended the session, below);
- the completion task that owns the end item (below).

**No ticket table.** Rev 4.3 gave the record a ticket from a table of its own. With the writers written out it fences nothing: a second start is refused while the record exists, each record has one completion task that enqueues one end item, and nothing else removes a record. So the end item always finds its own record, and the record's presence is its identity. The table and its key type are dropped (rev 4.3a's `JoinAttemptKey` with them; that name is also taken, TA:3703).

**A live record** is one that isn't `left` or `closed`. Only live records count where records are read as claims (the stale checks and the slot, below): on main a newer session that disconnected is no member and so no contender, and a record marked `left` is the same thing.

##### The three parts

1. **Start (a queue item).** Today's checks in today's order: the attempt's end, an ID an earlier connection still holds as a member (#1159, TA:2485–2494), the stale attempt (#97), a session that already has a record (refused, below), `memberJoinAttempts`, `markKeeperJoinStarted`. Then, with no await in between: the keeper's handle is made (synchronously), the record is written with it, and the completion task is started. Then the item awaits the handle's intake and ends.
2. **The wait (outside the queue).** The record's completion task, owned by the adapter, awaits the keeper's outcome and then enqueues the end item, whoever is or isn't still waiting for the answer. `admitJoin`'s caller only awaits that task's result. So every start has its end by construction, not by each call site.
3. **End (a second queue item).** It applies the keeper's outcome to the state as it is now, by the record's state and marks, and removes the record. The start's `defer` (TA:2508–2511) moves here. In every arm but success it removes the flip waiter this attempt's admission started, by identity. The waiter of a successful in-turn join is `awaitJoined`'s to remove (TA:1998–2001): removed earlier, `performJoin` would return before the flip, and a failure a retirement had resolved it with would read as success. And it answers a `JoinResult` only for a session it registered: `_registerSessionImpl` returns early when the admission's session ticket has ended (TA:1712: a teardown, a supersede) and reports nothing today, so on main the end goes on to return a result for a session that isn't registered (a second reader's two cases, red on main). The registration reports whether it registered. When it didn't, the end item answers what the waiter holds if the waiter holds a failure (a teardown resolved it with `landClosed`, TA:1754–1766, 1992), as `awaitJoined` would have (TA:2400–2401), and the stale refusal otherwise (a supersede; an admission with no join response has no waiter). So through `performJoin` the answer stays main's, the land's closing error and not `JOIN_DENIED`, and `staleJoinAttemptsRefused` doesn't count the joins a shutdown catches; what changes is that a direct caller of `admitJoin` no longer gets a `JoinResult` for a session that isn't registered. On the wire it is main's answer exactly: through the router main answers this join in `awaitFlip`, where the waiter's `landClosed` becomes `JOIN_DENIED` "Land is shutting down, retry the join", sent with `refusing: nil` (not counted against the connection's refused frames) and fenced by the connection's generation (LR:1492–1493). The end item throws the waiter's failure as `awaitJoined` throws it, and the router's handler answers a flip failure that arrives as the admission's through the code `awaitFlip` uses, so the message, the retry hint, the refusal count and the fence are unchanged. Returning nil there would have made it "Join denied" with `refusing: frame` and no generation (LR:1191–1203), for every join a shutdown catches between its admission and its registration.

**Intake, and why the start waits for it.** Intake is the segment that publishes the arrival token (`joinDecide`, LK:7711–7712). That segment also asks the adapter's stale check with the resolved player (LK:7661), after CanJoin's resolvers. A start that returned earlier would let two joins of one player take tokens out of the queue's order, and a queued disconnect overtake the join's intake. So CanJoin's resolvers stay inside the start item for now, bounded by their deadline as today.

##### The keeper's side

The live join is one core call answered once (`callNoted(.join(call))`, KO:169), and every later step hangs on that call's caller: the reply, and the leave wait, which registers the caller as the barrier's waiter (KM:2797) and ends the join when the caller has no waiter (KM:2809). So the call is not split in two. The intake signal travels beside the one reply, as gen_server's deferred reply does (`{noreply, State}`, then `gen_server:reply/2`).

- **`KeeperJoinIntake`**: a set-once signal (a lock, a flag, the waiting continuations). `KeeperJoinCall` carries it. The segment that publishes the token fires it **directly**: a step sets it and never waits on it. This is the form the prototype has and the form `TurnRulesLint` and `ModelHoldsLint` passed with. The signal means "has its place, or ended"; nothing relies on it staying unfired for a step that fails, since the join's end fires it anyway (rev 4.4's staged form is withdrawn: it added nothing that is relied on).
- **`LandKeeper.makeJoin(…) -> KeeperJoinHandle`**, package, nonisolated and synchronous: it creates the signal and a task that runs `joinReportingAdmission` and **fires the signal on every return and throw**. So the start awaits the first of {the token's publication, the join's end}, and a missed exit is impossible by construction: the only firing site in the keeper is LK:7712, and every exit before it (the initialization's failure, `.closed` / `.queueFull` / `.withdrawn`, the cancel read in the `.join` step, CanJoin's resolver throwing, the stale refusal by the resolved player, a land failure during CanJoin's resolvers) ends the task, which fires.
- **`KeeperJoinHandle`**: `waitForIntake()`, `outcome()` and `cancel()`.
  - `cancel()` cancels the handle's task. On the core path that sets the call's set-once flag and sends the wake (`.joinCallerCancelled`, KO:168–174); the cut point is unchanged: every step before the insert reads the flag, and after the insert the join runs to its end. A keeper without a core (the body at LK:1487) reads `Task.isCancelled` at its own points (LK:1528) and has no wake input: `cancel()` reaches it through the task's cancel, and its cut points are that path's, as today.
- **The `inserted` mark**: one positive mark in place of a mark at each exit. The keeper sets it once, in the segment of the insert (LK:5308). "Voided before its insert" is then read as "the join's answer is a cancel, and `inserted` isn't set". Rev 4.5 marked the exits instead and listed four; there are seven (the three reads inside a step's closure, KM:880, 3028, 3244; the release of a leave wait, whose exit is KM:3086, after the drain check at KM:3085; the wake's path, `wakeCancelledLeaveWaits`, KM:1555–1558, which is where `cancel()` ends a parked join and so the budget's own case; and a failure of CanJoin's resolvers or of the kick answered as the cancel, KM:3023, 3239). One site can't be forgotten by a new exit. "A cancel" is what the router's classifier accepts: a bare `CancellationError` or the resolver's wrapped one (`ResolverExecutionError.isCancellation`); neither alone proves the cancel beat the insert, which is what the mark adds. A join the drain answers at the release (`landShuttingDown`) is not a cancel and is not read as voided.
  - **How it reaches its readers.** The mark is a set-once object the adapter makes at the start and hands to `makeJoin`; the call carries it. The adapter keeps it on the record, and puts the same object on the router's attempt end (`JoinAttemptEnd`), the one thing both sides hold today, so the router's handler reads it after `admitJoin` has returned and the record is gone.
- **The attempt's end, read by the steps** (the core path). `KeeperJoinCall` also carries a read of the router's attempt end (`JoinAttemptEnd.isEnded`, a lock-guarded read that calls nothing back), and `callerCancelled` is "the flag is set, or the attempt ended". Nothing is installed on the mark. A join whose connection dropped is voided at its next step before the insert; a join parked on a wait needs a wake to take that step, which the disconnect's item or the budget sends through `cancel()`.
- **`LandKeeper.leaveEntry(playerID:generation:)`**, package: removes the player's entry only if it is that generation, checked and removed in one keeper step, through `leaveBegin`'s existing `entryGeneration:` parameter (LK:5023, 5033). It uses the entry's own client and session IDs: the two mismatch checks that follow the generation check (LK:5041–5052) are a caller's, and are skipped. It passes the facade's `.leave` hold (KO:210), as the public leave does, so a test can count its calls. The ordinary leave follows from there, OnLeave included, by the keeper's rule: none for an entry whose OnJoin hasn't been **appended** (`onJoinPending`, LK:5068). The public leave can't do this: it sends an unfenced caller (KO:213) and can't tell a replacement that reuses both IDs.
- **An entry-generation read**, for the end item's not-admitted arm: the read the public `registerSession` already makes (`entrySession`, a synchronous read on the shared executor, so the read and the act are one segment; the comment at TA:1463–1464 states it).

No public signature changes. `joinReportingAdmission` stays for direct callers. **One behaviour change for a direct caller of the public `admitJoin`:** a second call for a session that has a record is refused (nil, the stale refusal, counted in `staleJoinAttemptsRefused`; the router answers it `JOIN_DENIED`). On main it waits in the queue behind the first and then runs, as the supported rebind (a second reader's case on main). After the split the first can be parked outside the queue, and waiting for it would put the hold back. The refusal also covers a record that is `left`: a later connection that reuses the session ID while the earlier connection's voided attempt still waits for its end item is refused, where on main it waits (production gives each connection a fresh ID, #652's neighbourhood). The router never sends a second attempt for a session. **And one for the public `registerSession`:** it is a queue item (TA:1475), so on main it waits behind the whole join; after the split it could run between the in-step admission and the end item and rebind the session to another player (TA:1715–1727). The entry it leaves behind is not new: on main the same call after the join rebinds the same way and leaves the previous player's entry to the host (the doc comment at TA:1470–1474). What the split would add is the join's answer: a join whose entry is in the keeper and whose OnJoin ran would be answered the stale refusal, because its end item finds another ticket. So a `registerSession` whose item finds a record for its session is refused: dropped, logged and counted in `staleRegistrationRefusals`, and the session is not closed (the join in flight answers for it). One whose item was queued before the join's start item runs first, as today. A package caller that joins with `admitThroughTransport` and a session ID that has a record consumes that record's admission, as it consumes an expected admission on main (the second reader's probe); the port calls find the record by session ID, and such a caller is unsupported, as it is today.

##### What the held queue protected, and where it goes

| Invariant (today, by the held queue) | After |
|---|---|
| **#97 and #234: an older attempt of a player never wins over a newer one.** `staleJoinAttempt` (TA:2626) and `refusesResolvedJoinIsolated` (TA:2175) read member sessions only; a newer join was a member before any older one could start. | Both read the live records too: a live record of another session whose attempt is newer and whose requested or resolved player is this one makes the attempt stale. |
| **The player's slot** is released when the player has no member session, at three sites: the kept slot's release (`releaseSlotKeptForTakeover`, TA:2126), a failed join's (`abandonJoining`, TA:2202–2213), and the member disconnect's tail (TA:1424–1434). | One function for the three: the slot is released when the player has no member session **and no live record names it**. A record that keeps the slot releases it at its end, by the same function. |
| **One join per session.** | The record: a second start is refused while it exists. |
| **A session that left is never admitted.** The disconnect's item ran after the join's. | The keeper's admission (`admitJoiningSessionIsolated`, TA:2184) admits only a record that is `started` and live, writes `admitted(g)`, and answers `.notAdmitted` otherwise. |
| **A disconnect acts on its own connection's session** (#911, #1159): `handleDisconnectQueued` compares the forward's generation with `connectionGenerations[sessionID]` (TA:1364–1367), written at registration. | A join in flight isn't registered, so that map has nothing for it. The disconnect's item compares its generation with the record's too, and leaves a record of another connection alone. |
| **A join's exit cleans up what its start wrote.** One function, one `defer`. | The end item, owned by the record's completion task. |
| **The budget finds a join either not started or inside a bounded keeper call.** | A third case, a waiting join (below). |
| **The registration follows the admission with nothing in between.** | The end item registers only if the admission still stands: for the admitted arm today's check (TA:2552, the `.joining` record and the entry's sender ticket); for the not-admitted arm, before `admitJoining` (which supersedes the player's other sessions), the record is live and the keeper's entry is still the outcome's generation (the entry-generation read above, in the segment that admits). |

**Three states of a join that is past its insert.** With an OnJoin resolver the insert and the admission are different steps (`joinInsert` returns `.runOnJoinResolvers`, LK:5344; the admission comes at the append, LK:5354–5365):
1. inserted, not admitted: the keeper has an entry, the session is not this attempt's member;
2. admitted in the step, not registered: this attempt's member with a `.joining` record;
3. registered (the end item ran).

**The record's state decides, never membership.** A session can be a member under an earlier binding while its new join is in flight (`admitJoin` is public, and a join that rebinds a session to another player is supported, TA:1715–1719), and a session admitted by this attempt can stop being a member before its end item (a takeover retired it). So the disconnect's item and the end item both switch on the record:

| The record, when the session's disconnect item runs | The disconnect's item | The end item then |
|---|---|---|
| `started` (states 0 and 1) | marks `left`, calls `cancel()`. If the session is a member under an earlier binding, that binding's entry is left **by its generation** (`leaveEntry` with the session's admitted ticket's generation), not by the public leave | if the join inserted: `leaveEntry` with the outcome's generation. In both cases: the record, `memberJoinAttempts` and the slot (by the one function); the stale refusal |
| `admitted(g)`, and the session's admitted ticket is `.entry(g)` (state 2) | leaves this attempt's member, by `leaveEntry(playerID, g)` (the member branch at TA:1388–1406 with the generation it knows, so it doesn't depend on the public leave's two ID checks) | finds no admission; the waiter, the record; no leave |
| `admitted(g)`, no ticket (retired by a takeover or a supersede) | nothing to leave; the kick removed the entry and `endSupersededSession` (TA:2089–2106) the membership | the waiter that retirement resolved and left in `joinWaiters`, the record; no leave |

An `admitted(g)` record's ticket is `.entry(g)` or none: a second `admitJoin` is refused, a takeover leaves no ticket, and a public `registerSession` for a session that has a record is refused (below), so nothing rebinds the session between its in-step admission and its end item. An earlier binding that a `registerSession` made with no keeper entry has an `.unfenced` ticket (TA:1602) and no generation: for it row 1's leave reads "nothing to leave".

**Why the earlier binding is left by generation.** The public leave is unfenced. A session that is a member of `P` (entry `g1`) and joins `P` again on the same session (the supported rebind, TA:1715–1719) kicks `g1` at its intake with no session retired (the socket is the joiner's, KM:2825–2827) and inserts `g2`, its OnJoin pending. If it disconnects then, the public leave carries no generation, `g2` has the same client and session, and the leave removes `g2` with `onJoinPending` set: neither handler runs, which contradicts state 1's promise below. `leaveEntry(P, g1)` finds `g1` gone and does nothing, and the end item's `leaveEntry(P, g2)` gives the arrival and the departure.

The same table read by cause, for an end item that finds itself stale with no disconnect: a takeover's retirement in state 2 is its third row's right half (as today, TA:2552–2560); a land failure is the land's drain. At most one leave applies to an entry: every `leaveEntry` is fenced by the generation. And the end item looks for "no admission left" before it looks at `closed`: in state 2 with the record `closed`, the session's disconnect item can run first and leave the entry; the end item then finds no admission and calls no `leaveEntry` (a second call would change nothing, but it would be a second arrival at the `.leave` hold).

**State 1: the lifecycle is kept; the joiner's sync stream is not.** With the record `left` the admission answers `.notAdmitted`, and the join goes on as the keeper's own rule has it (`joinAfterAdmission`: done at the append on a tick land, LK:5380; the OnJoin turn awaited on a tickless one, LK:5388). The flag was cleared in the append's segment, so the end item's `leaveEntry` runs an ordinary leave. **What is promised:** one OnJoin, then one OnLeave, no entry left, and nothing planned for, sent to or recorded for the joiner. A veto (neither handler runs) would need the keeper to learn of the `left` record before the append, a new keeper rule and a second wire-visible change; it is not taken.

This is not "main's behaviour", as rev 4.5 said. A second reader ran the two paths side by side on main d0e297c8, the admission answered as today and answered `.notAdmitted`: both run OnJoin and then OnLeave and leave nothing behind, on a tick land and a tickless one, and the joiner's sync records differ, `["seed", "clear"]` on main against `[]`. On a tick land a bystander doesn't always see two diffs on either path: both writes can apply in one tick. On a tickless land with `.notAdmitted` it is always two: the OnJoin turn commits before the leave is submitted. On main the session is admitted and is a member until its disconnect's item runs, so main does three things this change doesn't, and one differently:
- the admission supersedes the player's other member sessions (`applySessionPerPlayerPolicy`, TA:1864) and hands their clears to the keeper's record (KM:2025–2030);
- if the land's tick comes before the disconnect's item, the session's in-turn join can complete: its JoinResponse and firstSync are committed for a connection that is gone;
- the member disconnect's tail records the player's clear (TA:1430);
- on a tickless land main's join returns at its append (`.admittedCompletesInTurn`, LK:5381–5386); with `.notAdmitted` it waits for its OnJoin turn (LK:5388), so its arrival token lives until that turn (the reservation ended in the insert's segment, LK:5310).

So a recorded run's sync stream differs for this schedule (no seed and no clear for the joiner), and on main it already depends on whether the tick or the disconnect's item comes first. It is listed under the wire-visible change below.

**Closes outside the queue.** Four sites end a session from wherever they run, not from a queue item: `closeSessionsForLandFailure` (TA:4037–4049), `endAndCloseSession` (TA:4065, the lag close), the outbound ceiling in `writeElement` (TransportAdapter+Outbound.swift:88–90) and `sendFinalFrameAndClose` (Outbound:112–123). In the last one the mark is written right after the generation check (Outbound:113), before the early return for an ID that is still in `endedSessions` (Outbound:115–118): an ID that ended once and joins again is in that set until its registration. Each writes `closed` on the session's record, in its own segment, when the close is this connection's. **Which close is this connection's.** The record keeps the connection generation its start item was given (`acceptedConnectionGeneration`), and a close marks it when the close carries that generation or none; a close that carries another generation doesn't. The comparison can't be the one these sites make today: the disconnect's item and `sendFinalFrameAndClose` compare with `connectionGenerations[sessionID]` (TA:1367, Outbound:113), which has no entry before the registration, so it passes for any generation. On main that costs nothing (a second reader's case: an older connection's final-frame close sent while a later connection under the ID is before its registration puts the ID in `endedSessions`, and the registration erases it at TA:1733); with the mark beside it, the older connection's close would void the newer connection's live join. A close without a generation acts on whatever holds the ID (`closeSessionsForLandFailure` reads the map at TA:4043, `endAndCloseSession` at TA:4072, `sendFinalFrameAndClose` falls back to it at Outbound:114, each nil for a session that isn't registered), and marks the record as it closes the session. **What these sites don't see.** The land-failure loop visits connected and joined sessions only (a second reader's two cases on main), so it never finds a routed attempt before its admission: that attempt is answered by the keeper's own failure and the teardown that follows (the end item, above). And the adapter's closes that don't write `endedSessions` (TA:2699–2704 is one) are not marks: they rely on the transport's disconnect, as on main. **On a `started` record the close also calls `cancel()`**, as the disconnect's item does: where the transport closes, the disconnect follows and cancels anyway, but on a transport that can't close nothing else would, and a join parked on a leave would stay parked until the tick and run OnJoin and OnLeave for a closed session. A second reader's cases on main, held at `.keeperJoinReturned`: a land-failure close, a final-frame close and a ceiling close are each erased by the registration.
- **Where it is read.** In the segment that registers, and first in it: with the ticket's resolve at the top of `_registerSessionImpl` (TA:1712), not at the end item's earlier check, which is an await away (TA:2570). TA:1733, where the session leaves `endedSessions`, is that segment's last line; before it the segment has renewed the ticket for a rebind (TA:1716), superseded the player's other sessions (TA:1720) and registered the player and the client (TA:1721–1727), so a `closed` session refused any later would supersede live sessions on its way out. The report "registered" is computed here, in this segment, before the two awaits that follow (TA:1734–1736). A close that arrives during those awaits is an ordinary close of a registered session, as on main; there is no second read. A teardown during them is main's too (a probe of the review's, red on main): it ends the ticket, the transport call still completes, and the in-turn join is answered the waiter's `landClosed` when `performJoin`'s `awaitJoined` reads it. So the waiter's failure answers a teardown on both sides of the await: from the end item when the ticket had ended before the read, from `awaitJoined` after it.
- **What the end item does with `closed` in state 2.** The entry is this attempt's and nobody else will leave it: a close with no disconnect behind it (the ceiling on a transport that can't close) leaves no disconnect item, and one that does come finds no member once the admission is undone. So the end item owns all of it, in the disconnect's item's order (TA:1374–1434): what is the session's own before the keeper call, what is the player's after it.
  1. Before any await: the session's held events and deferred inbound discarded, the waiter resolved and removed, the `.joining` record, the session ticket and the membership. Keeping the membership across the leave's await would let a takeover admitted during it supersede a session that is already closed (a 4017 and a count for nothing).
  2. `leaveEntry(playerID, g)`. After a land failure it finds a closed intake and returns. If it throws (OnLeave's handler failed) the rest still runs, as the disconnect's item catches and goes on (TA:1410).
  3. The player's slot, by the one function, and `memberJoinAttempts`.
  4. The record, last. That is why cleanup by ID after the await is safe: while the record exists, a second join and a `registerSession` for the ID are refused, so nothing else can be installed under the ID during the await.

  `admitJoin` answers the refusal, not a `JoinResult`. ("Resolved and removed" wherever this section says an arm removes a waiter: a `JoinWaiter` cancels its timeout task only in `resolve`, TA:653–657.) **An earlier binding** of a session whose record is `closed` and whose disconnect never comes stays until a disconnect, as a closed member does on main; the arm leaves only this attempt's entry.
- **In states 0 and 1** a `closed` record is not live: the admission answers `.notAdmitted`, and the end item's arm is the `left` one's (the entry left by generation if the join inserted).
- **`endedSessions` is not used for this**: it says "ended at some time" (a session ID that ended once and joins again is in it; the registration is its only removal), and it evicts (TA:1944–1945). Its four other writers are not closes outside the queue: the disconnect's item (TA:1372) is a queue item and writes the record's state itself; a refused registration (TA:1584) is the public `registerSession`'s queue item, for a session with no join in flight (one with a record is refused before it gets there); the end before admission (TA:1951) runs only when the keeper's join hasn't started, so there is no record; a supersede (TA:2104) is the retirement row of the table above.

##### Who cancels a waiting join

- **The joiner's disconnect.** The router marks the attempt's end in its own segment (LR:403); the keeper's steps read it. The forwarded disconnect's item, which now waits behind short items only, finds the record and acts by its state (the table above): on a `started` record it marks `left` and calls `cancel()`, the wake. A disconnect during CanJoin's resolvers waits behind the start item, and the join is already voided by the mark at its next step. An adapter used directly has no attempt end; its disconnect's item cancels through the record in the same way.
- **The router's budget** (LR:1327). `endJoinBeforeAdmission` (TA:1933) gains a third answer, *cancelled, waiting for the keeper*, for a live `started` record; it calls `cancel()`.
  - **A mark of its own.** The router sets `budgetCancelled` on the attempt, read only for the voided join. `expiring` is still cleared as today (LR:1373): if it stayed, a denial or a stale refusal that raced the cancel would be left to an expiry that has already returned.
  - **Which record the third answer cancels.** `endJoinBeforeAdmission` is given the attempt's `JoinAttemptEnd` and reads everything else by session ID (TA:1939–1942). The third answer requires the record to hold that same end, so the expiry of one connection's attempt can't cancel a later attempt under a reused ID. The handler likewise reads `inserted` from the end it handed to the adapter, not from a lookup by ID after its await (LR:1147 is one).
  - **The timer returns first.** The handler's failure arm, when `budgetCancelled` is set, the failure is a cancel and the attempt's `inserted` mark isn't set, answers with the timeout's error, counts `noteJoinTimedOut(.admission)` and closes.
  - **The handler comes first** (the timer is still suspended in the adapter's call, so the attempt is `expiring`). The failure arm leaves its answer to the expiry as today (`leaveAnswerToExpiry`, LR:1395–1400), recording that it is the voided join. The timer's arm then answers that `unanswered` with the timeout's error, counts it and closes, but only when its own call returned the third answer: that is what shows the budget's cancel caused it (a resolver's own failure can be a wrapped cancellation too, and with the handler first main answers the handler's error from the timer, LR:1385, and counts no timeout). After any other answer, as today (LR:1372–1386).
  - **The walk after the timer's await.** LR:1364 doesn't check `admitted == nil` as LR:1332 does, and a join that inserted may have been moved to admitted by the handler while the timer was suspended: the third answer's arm checks it. LR:1366's count belongs to the answer that sent the final frame, which the third answer doesn't. Both arms send the timeout's error themselves.
  - A join that inserted anyway ignores the mark (its flip has what is left of the budget, #104). A denial that races the cancel gets one answer, the denial's.
  - This also reaches a join still in CanJoin's resolvers when the budget ends, and there it changes the reply's content, not its time. `cancel()` sets the call's flag and sends the wake; the wake releases a join parked on a leave and nothing else, and CanJoin's resolver runs in the core's own task, which the handle's cancel doesn't reach. So the join still ends when the resolver returns or hits its deadline (the read at KM:3023–3028); what changes is that it then answers the cancel, which the handler turns into the timeout's error, where today it answers the resolver's outcome. The reply that moves in time is the parked takeover's, from the tick to the budget's end, which is the fix.
- **The caller's task.** Not forwarded. A join made through the queue never saw its caller's cancel (the item runs in an unstructured task, TA:3407), and it still doesn't: the wait is in the adapter's completion task. The second reader's probe 7 stays as it is on main, on purpose.

##### The teardown: unchanged, and why that is enough here

Rev 4.3 added a closing mark and a drain of the completion tasks. Both are withdrawn: the drain fits only one of the teardown's two callers, and the mark changes a frozen golden. What the teardown is today is kept.

- **Its two callers.** `endSessionTicketsForTeardown` (TA:1754) is synchronous and is called from `onLandDestroyed` (TransportAdapter+LandKeeperTransport.swift:132), which the keeper runs after its drain, and from `NIOLandServer.endSessions(ofAbandoned:)` (NIOLandServer.swift:426), the host's shutdown of lands whose destroy didn't finish by the deadline. The second must not wait on anything of the keeper's: the keeper is what hangs there. A synchronous function that awaits no join serves both, so it stays as it is.
- **What releasing the queue does to its window.** #548 (open) is: `sessionTickets.endAll()` (TA:1756) doesn't stop a later issue, so an admission after the teardown gets a session ticket on a closed adapter. That needs a keeper that still admits after the adapter was torn down. After a real drain it doesn't: every step that leads to an admission checks the drain flag in its own segment (`joinDecide`, LK:7675; the kick check and its return, LK:5208, 5253; the insert, LK:5305; the append, LK:5405), and a join parked on a leave is answered by the drain (§4.7.1). **A drain fences the admission; ending the tickets doesn't** (a second reader's two cases on main: a real drain answers a parked join and leaves no ticket, slot or waiter; a teardown that only ends the tickets doesn't stop the parked join's admission from issuing a fresh one). On the abandoned path the keeper may be slow, not dead: after `stopBegin` sets `shutdownRequested` (KM:2466) the drain flag isn't set yet (a tick in flight, KM:2470–2471; a tickless land's shutdown item still queued, KM:2476–2484), and a join step in that window passes every drain check and admits after the tickets ended. That is #548's window as it is on main, where the join inside its queue item does the same. So a parked join doesn't make #548 reachable where it wasn't; what changes is how many joins can be in that window at once, which is recorded on #548; the scenario that reaches it calls the function by hand with the keeper alive (`teardown-during-keeper-join`, DiffScenarios.swift:251–295), and that scenario, its six cells and its recorded `#548` differences are untouched. #548 keeps its own fix.
- **The records at a teardown.** They are not disposed of. Each ends when the keeper answers (with `landShuttingDown` at a drain), and its end item removes what its start wrote, on an adapter that is closed, as the `defer` does on main. A join that is before its intake when the keeper's shutdown completes (CanJoin's resolver held; the second reader's probe shows the drain is no reply barrier for it) ends when its resolver does and finds the drain flag at `joinDecide`: the same as main, where that join's queue item is what waits.
- **The count of started and ended joins** is asserted in tests after the joins' callers have returned, which is a point that has the order. It is not asserted at the teardown.
- A start that runs after the teardown writes a record on a closed adapter, the keeper answers `landShuttingDown`, and the end item removes it: as on main, where the start writes its expected admission the same way.

##### Wire-visible change (for the maintainer's word)

**A join whose connection ended before its insert is voided.** Today the disconnect waits in the queue behind the join: the join completes (OnJoin and its resolvers run, a sync goes out), then the leave runs (OnLeave and its resolvers), all for a connection that is gone; a bystander receives the player's arrival and its departure. After the change the join's steps read the attempt's end and stop before the insert: no OnJoin and no OnLeave for the joiner, nothing of the join on the wire or in the record.
- **One exception to "nothing".** A takeover voided while it waits for the old leave has already removed the old entry and retired the old session at its intake. That session's close and its OnLeave stay on the wire and in the record: a bystander sees the old player leave and nobody arrive, as on main at the tick (`routedTakeoverDroppedWhileParked`).
- **A disconnect after the insert and before the admission (state 1)** keeps the lifecycle (one OnJoin, then one OnLeave) and loses the joiner's sync stream: main records a seed and a clear for the joiner and can commit its JoinResponse and firstSync to the dead connection; after the change nothing is planned for, sent to or recorded for it. State 2 is unchanged (the ordinary leave).
- The order is decided by two synchronous events, the router's mark and the keeper's last read of it before the insert (not the insert step: a mark that lands after that read and before LK:5308 is a disconnect after the insert, state 1 or 2), so a scenario that holds the join before its intake and then disconnects is deterministic.
- **Goldens.** `disconnect-during-keeper-join` holds the join at the keeper's `.join` hold and then disconnects, so the join is voided in all six in-turn cells (tick and tickless, three encodings), and the scenario's own step "reach keeper.leave" is never reached. The scenario is replaced by a voided-join scenario with new cells, and `DiffLeaveTurnTests`' pinned row (#676), which reads this scenario's leave turn, moves to a scenario that still has one. This is the one scenario the maintainer is asked about; `teardown-during-keeper-join` is not changed (above).
- **What was measured, and what wasn't.** On the prototype's second form (the records read by the stale checks and the slot's release, the attempt's end read by the steps, the disconnect's item taking the admission away): that scenario's six cells and the pinned row differ, and every other differential cell matches its golden. That prototype had no completion task, no `leaveEntry`, no `closed` mark, no third answer and no state switch; the cells are measured again in the pull request with those in, and a cell that moves beyond the one scenario goes back to the maintainer before it is re-recorded.

##### What stays in the queue, on purpose

A disconnect's item still awaits the keeper's leave (TA:1406). On a tick land the leave returns at its append; on a tickless one after its input turn (LK:5189); in both it contains the leave's resolvers, bounded by their deadline. It is not bounded by a tick, so it is not I1's case.

##### Order of work

This lands as its own pull request, before option A's reply (the rest of step 6). Its reply changes are the ones named above: a parked takeover is answered at the budget's end and not at the tick; a join in CanJoin's resolvers when the budget ends is answered the timeout's error when its resolver ends, not the resolver's outcome; a join whose connection ended before its insert is voided; a second `admitJoin` or `registerSession` for a session with a record is refused. A tick land's join still returns at its append (LK:5380); option A then moves the keeper's answer to the apply and changes nothing in the adapter.

##### Tests

Holds, no timing; through the router and a real adapter unless a row says "adapter-direct". Each row names the mutant its assertions change. None of the split's mutants has been run (the split isn't built); the pull request runs each and reports the one that survives.

| Case | Asserts | Kills |
|---|---|---|
| P1's scenario: a takeover parked, then another player's join and a joined player's disconnect, before any tick (red on main) | the join is admitted; the disconnect ran its leave | the wait moved back into the item |
| One case per pre-intake exit of a first join: the initialization's failure, a closed intake, the cancel read in the `.join` step, CanJoin's resolver throwing, a denial, `alreadyJoined`, a full room, the stale refusal by the resolved player, a land failure during CanJoin's resolvers; a second player's join is queued behind it | the second join's start **returns** (admitted where the land lives on; its refusal where the land is ending or failed) | the task's `fire` on exit removed (the second start would never run). `.queueFull` and `.withdrawn` are not in the list: a keeper's `.join` can't be refused with either today (every `.normal` keeper input has `waitsFor: nil` and no scope or token, KM:764–772; the catch at KO:179 is defensive) |
| The first join held before its intake (the keeper's `.join` hold), a second session's join of the same player sent | the second's start doesn't run until the first's intake; tokens in queue order | intake awaited outside the item |
| #97 behind a parked join: a newer takeover parked on its leave, an older attempt of the same player started (probe 9, red on main). Two fixtures, each with one check refusing: a plain land (the requested player's check, at the start); a mapping land on which the two attempts request different players that CanJoin resolves to one (only the resolved player's check can refuse) | the older is refused as stale, in each | the records dropped from that fixture's check (one fixture in which both refuse can't see one dropped) |
| The newer join in state 1 with its OnJoin resolver held (so its record stays), its session disconnects (the record is `left`), then an older attempt of the same player starts | the adapter's stale checks don't refuse the older attempt (`staleJoinAttemptsRefused` unchanged; it reaches the keeper) | "live" dropped from the stale checks |
| Two takeovers of one player parked on one leave, the first's connection ends before the second is admitted (probe 8). This staging reaches the kept slot's release (`releaseSlotKeptForTakeover`, TA:2126–2130) | the player **has a slot** between the first's end and the second's admission (a released slot comes back as the same number, MembershipCoordinator.swift:221–247, so comparing numbers proves nothing) | the records dropped from the slot's one function |
| The other two releasers (`abandonJoining`, TA:2210–2212; the member disconnect's tail, TA:1434): a source check, a row of `scripts/lint-turns.sh` with its twin in `TurnRulesLintTests`: the adapter calls `releasePlayerSlot` in one place, the slot's function. No schedule was found that brings either to its release while a live record names the player (a takeover's intake retires the member's session, so its disconnect finds no membership, TA:1388; before the intake the start item holds the queue, so neither item runs; `abandonJoining` returns at its guard for a session that was never admitted, TA:2205), so the case above can't be staged at them | one call site | a releaser that calls `releasePlayerSlot` itself |
| State 0 with a kept slot: a `left` takeover that never inserted | no `leaveEntry` call (the `.leave` hold armed, no arrival); the slot released | the slot's release in the end item's `left` arm |
| A second start for a session that has a record, adapter-direct: the first parked, a second `admitJoin` for the session; and the same between the first's in-step admission and its end item (probe 3) | the second returns nil and `staleJoinAttemptsRefused` counts it; the first's end removes its own record and the first is admitted | the record replaced by `expectedAdmissions`; the refusal dropped |
| A disconnect during CanJoin's resolver of a takeover that would park (probe 2) | **the old session is still joined**; the new one has no entry or member | the attempt's end not read by the steps (with the mutant the join passes its intake, removes the old entry and is cancelled while parked) |
| `routedTakeoverDroppedWhileParked`, flipped | the dropped connection's join ends before the tick | the disconnect item's `cancel()` (the wake) removed |
| State 1, adapter-direct (no attempt end): OnJoin's resolver held, the session disconnects, the resolver returns; a hold between the outcome and the end's enqueue; on a tick land and a tickless one (probe 5 is its control) | **at the hold, before the end item:** the admission answered `.notAdmitted`, and no session ticket, slot or flip waiter was issued for the session. **After it:** one OnJoin, then one OnLeave; no entry or member; the record's sync stream has no seed and no clear for the joiner | `live` dropped from the admission's check (a ticket would be issued); the end's `leaveEntry` (the entry would stay) |
| A second call of the admission port for a record that is already `admitted` (a direct call of the port method, with the first admission's session) | `.notAdmitted`; no second ticket or waiter | `started` dropped from the admission's check |
| The same-session rejoin, adapter-direct: a member of `P` joins `P` again on its session, its OnJoin resolver held, then disconnects | one OnJoin, then one OnLeave, for the new entry (the `.leave` hold: one arrival that finds the old generation gone, one that leaves the new) | the earlier binding left by the public leave (neither handler would run) |
| A member under an earlier binding (another player) whose new join is `started`, adapter-direct, then its disconnect (the second reader's probe, red on main) | the old player leaves; the record is `left`; the new join is not admitted | the disconnect's item switching on membership |
| State 2: a hold between the outcome and the end's enqueue (a new hold; `.keeperJoinReturned` is inside the end item, TA:2570), the session disconnects | the disconnect's item leaves; the `.leave` hold has **one** arrival in all | a second leave from the end item (it would find no entry and change nothing, so the OnLeave count can't see it) |
| State 2, a takeover retires the session, then the session's disconnect, then its end item | the `.leave` hold has no arrival (a kick's leave is driven inside the keeper, KM:2832, and never passes the facade's hold); the waiter is gone from `joinWaiters` | the end item's `left` arm taken for a retired record; the waiter's removal kept in one arm only |
| State 2, a takeover retires the session before its end item, no disconnect | the stale refusal; the waiter gone | (today's check, TA:2552, kept) |
| A successful in-turn join | the flip waiter is still in `joinWaiters` when the end item returns, and `performJoin` returns only after the flip | the waiter removed in the success arm |
| State 2 across a teardown: the session ticket ended before the end item's check, and after it (the second reader's two cases, red on main) | the session isn't registered with the transport in either; an in-turn join is answered the waiter's failure (`landClosed`) in both, through `admitJoin` and through `performJoin`, and `staleJoinAttemptsRefused` is unchanged; through the router the frame is main's: `JOIN_DENIED`, "Land is shutting down, retry the join", not counted against the connection's refused frames, and not delivered to a later connection of the ID; an admission with no join response is answered the stale refusal | the end item answering a `JoinResult` whatever the registration did; the waiter's failure dropped for the stale refusal |
| A public `registerSession` for another player, for a session in state 2, held between the outcome and the end's enqueue (the hold of the state-2 row) | the registration is refused (`staleRegistrationRefusals`), the session isn't closed, and the join's end registers it as the player it joined | the refusal (the session would be rebound, and the attempt's entry left by nobody: no OnLeave for it at the disconnect) |
| State 2 with the record `closed` (a final-frame close by ID), and the session's disconnect item runs before the end item | the `.leave` hold has one arrival in all | the end item reading `closed` before "no admission left" |
| The not-admitted arm when the keeper's entry changed before the end item | `admitJoining` isn't called; the newer session isn't superseded | the entry-generation read |
| `leaveEntry` against a replacement that reuses both IDs (probe 4 is the public leave's red) | the replacement's entry stays | the generation check |
| A forwarded disconnect of an earlier connection that **never registered** (nothing in `connectionGenerations` for the ID, so the existing compare at TA:1364–1367 doesn't answer first) while a later connection's join of the same ID is parked | the join isn't marked or cancelled, and is admitted at the tick | the record's generation compare |
| The budget ends a parked takeover, the timer returning first and the handler coming first (the router's holds `.joinBudgetAdmissionAnswered`, `.joinBudgetLeftToHandler`; probe 1) | in both: one timeout error, the count, the close, no leave-end waiter | the handler's arm; the timer's arm (the wake's exit, KM:1555–1558, is this case's). Not "the mark not reaching the router": a parked takeover never inserts, so a router that never sees the mark reads the same |
| A denial that races the budget's cancel after the third answer, **the timer already returned**. Staging: the keeper has answered the denial and the hold between the outcome and the end's enqueue keeps it back; the budget ends, the timer gets the third answer and returns; the hold is released | one answer, the denial's | the mark made `expiring` itself (with the handler first a kept `expiring` still hands the denial to the timer, so the order is pinned) |
| The budget's cancel loses to the insert, then OnJoin's resolver fails with the wrapped cancellation `ResolverExecutionError.isCancellation` accepts (the only form a resolver gives on a live land: every error it throws is wrapped, ResolverExecutor.swift:245–250) | not answered as a timeout | the `inserted` read dropped, leaving the classifier alone; the `inserted` mark not reaching the router (it would read "not inserted") |
| The bare form, at the classifier: a unit case on the router's handler with a stub adapter whose `admitJoin` throws a bare `CancellationError`, the budget's mark set, once with `inserted` set and once without | a timeout only without `inserted` | `is CancellationError` alone in place of the mark's read |
| The drain wins over the cancel at the release of a leave wait (KM:3085–3086). Staging, on the keeper: `makeJoin` with an `attemptEnded` closure the test flips once the takeover is parked (the read sends no wake, so the join stays parked), then the land is shut down | `landShuttingDown`; not answered as a timeout | the voided reading taken from the cancel flag instead of the answer |
| The budget ends during CanJoin's resolver, which is held; the case releases the resolver before it expects the answer (the handle's cancel doesn't reach the resolver's task) | no answer while the resolver is held; then the timeout's error, not the resolver's outcome | the cancel read after CanJoin's resolvers (KM:3023–3028) |
| A close outside the queue between the end item's check and the registration (held at `.keeperJoinReturned`), the close acting by ID (the session isn't registered, so it has no generation), once per site: the land failure, the outbound ceiling, the final frame (the second reader's probes, red on main); and the lag close in a staging of its own, a same-session rejoin of a session that already flipped, since `closeLaggingSession` returns unless the session has a `syncLag` entry (TA:3998) and a first join has none | the session isn't registered; no entry in the keeper, no membership, no slot, no `.joining` record, ticket or waiter, no held events or deferred inbound; `admitJoin` answers the refusal | the mark read at the end item's check instead of in the registering segment; a site that doesn't write the mark; the arm's `leaveEntry` (killed at the ceiling and the final frame only: a failed keeper has dropped its entries itself, LK:5643) |
| Its control: a session ID that ended earlier joins again, by a direct `admitJoin` with no attempt number (with one, the start's stale check refuses an ID in `endedSessions` before anything is registered, TA:2495, 2627) | registered | `endedSessions` used for the mark |
| A final-frame close that carries an older connection's generation, sent while a later connection under the same ID is before its registration (held at `.keeperJoinReturned`; the review's probe on main) | the record isn't marked; the join registers | the mark compared with `connectionGenerations` (nothing there yet, so any generation passes) in place of the record's generation |
| A close by ID on a `started` record of a join parked on a leave, on a transport whose close does nothing (no disconnect follows) | the join ends before any tick; no OnJoin and no OnLeave for the joiner | the close's `cancel()` |
| A teardown with a join parked, then the keeper's drain; and a start queued behind the teardown | the held record is still there right after the teardown, and is consumed once; `landShuttingDown`; no record afterwards; started equals ended once the callers returned | the end item skipped on a closed adapter; the record disposed at the teardown with the end item a no-op (the counts alone can't see it) |
| `teardown-during-keeper-join`'s six cells | unchanged, **and** started equals ended at the scenario's end (the goldens record tickets, wire and lifecycle, not how many end items ran) | a closing mark; records disposed at the teardown |

#### 4.7.14 The keeper's join and leave interface, and what step 5 owes it (rev 4.6)

The maintainer's direction (2026-12-09): the keeper's interface isn't built twice. §4.7.13 adds keeper entry points to today's hand-written join drive, and #954's step 5 then rewrites the join as a chain flow (`Notes/plans/2026-12-05-chain-api.md` §3.1, §7 step 5). This section was read against that plan and against the engine on main (`Flow.swift`), both the same at d0e297c8 as at 8269369d.

**Result.** The interface stays: nothing in the handle or in `leaveEntry` has to be built again at step 5. But the chain plan and the engine don't yet give what the interface's contract needs, so step 5 owes the six items below. Rev 4.4 said "step 5 replaces internals only" and "one line moves"; that was stated more strongly than the two support.

**The interface.** The call's envelope: how a caller starts a join (`makeJoin`), learns it has its place (`waitForIntake()`), gets its one answer (`outcome()`), withdraws (`cancel()`, the attempt's end read by the steps, the `inserted` mark), is asked for its admission (the port call, answered from the adapter's record, `.notAdmitted` included), and how one entry is left (`leaveEntry(playerID:generation:)`).

**What step 5 owes**, as rows of the chain plan's §8 (D51–D56, added with this revision) and of #954's checklist:

1. **A firing site for intake (D51).** `flowBegin` runs the links from link 0 until the instance parks or ends, in one step (Flow.swift:751–752, 1230): the `.intake` link, the takeover gate's first run and, when the gate opens, the `.join` link's staging. A link body takes no outputs. So "the `.intake` link's commit" is the begin step's commit, and the site is the keeper's `.join` handler after `flowBegin` returns, or a hook the engine doesn't have. Today's site (LK:7712) moves there. The `inserted` mark has the same question at the other end: the insert becomes the commit link's `apply`, a link's closures get the model and the value only (Flow.swift:131–150), and a `FlowValue` can't carry a lock-guarded reference, so a link can't set it. The keeper's handler sets it around the engine's call; `flowInputTurn` returns nothing (Flow.swift:947–973), so the handler learns that the commit inserted by reading the player's entry after the call, or step 5 adds a hook.
2. **A cancel read before link 0 (D52, #1181).** Today the `.join` step reads the flag before anything (KM:880). `flowBegin` goes from its type checks to `advance` (Flow.swift:719–751); seam check 4 is read at later seams. A join whose attempt has already ended would reach the `.intake` link's `apply`, which submits the old entry's leave. "Voided before its commit point" needs a read before link 0 claims or removes anything.
3. **What a refused intake does to the scope's claim (D53, #1182).** The claim is staged before the link decides (Flow.swift:1215–1220). §4.7.3's rule (an unverified join of a player with an active attempt is refused at intake and publishes no arrival token) needs a refused intake to supersede nobody.
4. **`.notAdmitted` as an admission outcome (D54, step 1b's).** The chain plan's §4.9 item 3 puts the admission's call in part 3 of the commit link's step, and its step 1b pins "the adapter gone or not admitting" as: the entry removed, the admission's error as the reply. Here a record that isn't `started` and live answers `.notAdmitted`, the join completes, and the end item leaves the entry by generation. They are two rows and must not be merged. (`leaveEntry` keeps its callers either way: the `closed` arm and the disconnect's leaves by generation don't depend on `.notAdmitted`.) The row is step 1b's, not step 5's: 1b's acceptance pins a failed admission "from today's code at 1b's base", and once this change is in, that code has this third outcome.
5. **#234 for mapped lands (D55, the maintainer's to approve).** The chain's commit link runs `validate` and `apply` back to back, and its one call out is the admission (D18); the port check by the resolved player has no place there, and the chain plan replaces it by the accepted player's "has an entry or a leave in flight: `alreadyJoined`" (§3.1). A mapped identity is only known at the commit, so the record has no resolved player while the join waits. Dropping the check drops a behaviour unless another mechanism keeps #234's order on a mapping land, so it is the maintainer's to approve, not the step's author's to choose; the two mapped-player orders are green on main today (a second reader's cases) and are the regression pair. Rev 4.4's paragraph that had the check "run at the commit" is withdrawn.
6. **The drain's answer (D56).** §4.7.13 relies on `landShuttingDown` for a join dropped at a drain. The engine answers `FlowError.landClosed` for an ended core (Flow.swift:726–727) and `onDrain`'s exit for a parked instance. Two more ends reach a join: an input turn dropped by a drain answers `landClosed` while the core is live (`flowInputDropped`, Flow.swift:978–984), and a failed land answers `FlowError.landFailed` and never calls `onDrain` (Flow.swift:702, 1342); a call refused before `flowBegin` is a fifth. Step 5 maps each; a recorded land failure stays a failure and isn't flattened into the drain's answer.

**Open rows of the chain plan this section answers or touches.**
- **D39** (whether `.joinCallerCancelled` stays as the wake input): it stays. `cancel()`'s contract is "a parked join takes its next step", and that input is the wake. It leaves step 5 something to build: the input carries no caller (KM:227), the engine's wake takes one (`flowCallerWake`, Flow.swift:844), and the chain plan's §4.5 routes it to a wake the engine doesn't have yet; so either a wake for every cancelled caller of the flow, or the call's ID carried with the wake.
- **D37** (the actor-path join): `cancel()` cancels the handle's task, which that path reads as `Task.isCancelled` (LK:1528). The attempt's end is the core path's; on the actor path the disconnect's item and the budget reach the join through `cancel()` alone. The contract's finer points are scoped to the core path until D37 is decided.
- **D33**: `outcome()` is its row.
- The call now carries three lock-guarded references (the signal, the end's read, the `inserted` mark) beside the caller's flag. The chain's call type is a `FlowValue: PlainData`; step 5 carries them beside the call value, not in it (noted on D51). The engine's `onCancelled` receives the model and the link's index only (Flow.swift:214), so the `inserted` mark is set by the keeper's handler around the engine's call, not in a link.

**What step 5 deletes behind the interface.** `joinDrive`, `KeeperJoinStage`, `.joinAfterLeave`, `latestJoinArrivals` and the hand-written seam checks (`.joinAfterKick` goes earlier, with #1097's step 6: the chain plan's D35). Of §4.7.13: the signal's firing site moves (item 1), and the port check by the resolved player goes with the record's resolved-player field if item 5 drops it.

**What step 5 must not change** (each has a case in §4.7.13's table; they join step 5's acceptance set): the handle's operations and their contracts; the signal fired on every exit, by the task around the call; intake as the first thing that orders two joins of one player; the admission answered from the adapter's record; `leaveEntry`'s check and removal in one step.

**Size.** The keeper part as prototyped is +108 lines in three files (64 in `KeeperJoinTypes.swift`, 38 in `LandKeeper.swift`, 6 in `KeeperOwner.swift`), one of them inside the hand-written drive. `leaveEntry`, the `inserted` mark and the entry-generation read are not in the prototype yet.

**Order.** Unchanged: §4.7.13's pull request first, then option A's reply, then (after step 6) the chain's step 5 behind this interface, with D51–D56 answered in the chain plan's revision for that step.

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
- **Step 8 ships in #546's B2 PR** (the maintainer, 2026-12-06; #546 plan rev 16.4, which states it in B2's acceptance). The adapter's actor goes non-generic on LandOps' factories, as below, and the allow-list entry is removed in that PR. The PR that moves adapter work onto the turn core thus never leaves an unspecialized adapter step path on the hot path. If B2 is ready before PR C (steps 4 and 5) has merged, B2 waits.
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
- **Replay's semantics don't change**, and no record format changes in PR C (rev 3's event-record change went with Q4); step 6's metadata minor 3.8 is §4.7's (D1). Neither does the replay land.

## 7. Public API

Public API may change (the maintainer, for #1097). Each PR lists its changes, with `swift package diagnose-api-breaking-changes` against main quoted.

| PR (steps) | Public changes |
|---|---|
| A (0, 1) | `TurnDiagnostics.unspecializedStep` and its mode setting (SwiftStateTurns, §8.1); `LandKeeper<State>`'s nested public types move to the top level (`LifecycleKind`, `PendingLifecycleItem`, `PendingAction<ID>`), with no typealias for the old spellings |
| B (2, 3) | `Verdict` (`Sendable` when the plan is); the chain spelling of §4.3 for HandleAction, HandleEvent, HandleServerInput, OnInitialize and OnFinalize: the starts, the chain types and their methods; their labelled forms (`resolvers:`, `validate:`/`apply:`) removed, the shorthands kept; `AnyActionHandler.invoke`/`invokeErased` and `AnyClientEventHandler.invoke` removed; the public `AnyActionHandler` and `AnyClientEventHandler` inits removed (§4.4); `InitializeHandler` loses its public stored closure and init. CanJoin, OnJoin and OnLeave don't change in PR B. `AnyServerInputHandler`'s two-stage init and invoker are internal today, so they aren't public changes (nit) |
| C (4, 5) | none (internal) |
| step 6 | `HandleJoin` and `HandleLeave` (§4.6); `CanJoin`, `OnJoin`, `OnLeave`, `CanJoinNode`, `OnJoinNode` and `OnLeaveNode` removed; `JoinDecision = Verdict<PlayerID>`; `LifetimeHandlers.canJoin`/`onJoin` replaced by the join entry; `LandKeeper.join(session:…)` and `LandKeeperProtocol.join` return `PlayerID` and throw on a refusal; `ValidateContext.entryServices`; `ContextResolver`, the metatype forms and `ResolverExecutorWrapper` removed (#769 R3); new: `PlayerSession.isVerified` (default `false`; its init gains the parameter, defaulted), `AccessControlConfig.unverifiedTakeover` and its `AccessControl` spelling, `ValidateContext.takeover` and its enum, `JoinError.alreadyJoined`. `JoinError` is a public non-frozen enum in a package built without library evolution, so the new case **breaks an exhaustive `switch`** in a client; in this repository the only one is the router's `joinErrorResponse` (LandRouter.swift:1701–1722), which gains an arm answering `JOIN_ALREADY_JOINED` (an existing wire code, ErrorPayload.swift:7), and the adapter's join path answers a `JoinError` through the same `joinErrorResponse` (done by #1199, §4.7.0, D3) |
| step 8 | none outside Transport's package types |

**The docs** change in PR B (Review's should): `docs/core/land-dsl`, `resolver`, `quickstart`, `FAQ` and `transport/auth`, each with its `.zh-TW.md` (the bilingual-sync rule), and `Resolver/README.md`; and the 35 or so `resolvers: {` occurrences in doc comments. They state the chain spelling, §4.2's documented forms (Q5), and that HandleEvent has no prepare stage (Q4). Step 6 updates the join and leave pages (`transport/auth` included) for HandleJoin, HandleLeave and the pure validate.

## 8. The CI guard (extends #760's `check-turns-inlinable.sh`)

Unchanged from rev 2b in substance:
- **Case 1, the keeper.** `Sources/KeeperStepBench`, a land declared outside `SwiftStateTree`. It lands in PR A, so PR B's merged main has it for step 4's M (§10); the symbol case runs from PR C. Its symbols must show a non-generic `KeeperModel.handle`, and `TurnActor`'s step path specialized on `LiveLandTurns`.
- **Case 2, the adopter.** A trimmed `Benchmarks/TurnsAdopterProbe`, arms E and C, lands in PR A.
- **The standing negative control.** P9's G shape, which must report, and must fail the symbol check.
- **The budget.** `KeeperStepBench`'s per-step instruction count on the host, against a recorded budget.

**The facade and the table** (Main's question 3, §12; rev 3.1 corrects rev 3, Review MF-6):
- **The symbol checks stay on the machine.** They assert the concrete machine (`KeeperModel.handle` non-generic) and the specialized step path on `LiveLandTurns`. They assert nothing about the facade: its entries (`LandKeeper.submitAction`, `handleClientEvent`, `submitServerInput`, …) are generic out-of-line functions in `SwiftStateTree` by design, since §12 keeps them isolated and not inlinable, and P12 found exactly that (only generic copies of `FacadeLand`'s entries) at 0 % metadata. Rev 3's assertion that no generic copy exists would fail the intended build; it is withdrawn.
- **LandOps' entries are built once by construction,** not by a symbol: the only code that makes a `StagedEntry` is the DSL's chain methods and shorthands, and LandOps takes the entries from the definition's nodes without wrapping them (§4.4). A unit test in PR B pins it: two keepers built from one definition hold the same entry instances (`ObjectIdentifier` of a class-boxed probe entry). Rev 3's "entry closures are the ones built in `LandOps.init`" claim is dropped.
- **The facade and the table are priced by the budget.** A table entry compiled generically is the CL shape: it runs with the metadata it captured, so its cost is in instructions, not in a symbol (P4: +0.8 %; P12: CL vs C). A generic facade entry is the CF shape (P12). Only `KeeperStepBench`'s budget on the host sees either: step 4's gate and the recorded budget read instructions and the metadata share. A table entry that instantiated metadata per call would show as metadata samples, as A's 36.5 % did.
- **The runtime detector covers neither** (rev 2b §8.1 item 3: it sees a generic actor only). The docs say so.

### 8.1 What the turn core provides, so the next adopter can't fall into this

Rev 2b's §8.1 stands:
1. the rule in the docs;
2. the CI symbol checks;
3. the log-only runtime detector, for the generic-actor half only, gated on `_isDebugAssertConfiguration()`, with a per-core one-shot `Bool`. **How `KeeperStepBench` alone makes it fatal** (Review's should): not by a compile-time define, which an executable can't pass to its dependency's compilation and which a package-wide define would give every target. The mode is a runtime setting in SwiftStateTurns, `TurnDiagnostics.unspecializedStepMode` (`.log` by default, `.fatal`), which `KeeperStepBench`'s `main` sets before it builds a keeper. It has effect only where the detector runs, so the bench's fatal job is a separate invocation, `swift build -c release --product KeeperStepBench -Xswiftc -assert-config -Xswiftc Debug`: optimized code generation (P9: the check tells the shapes apart only when optimized) with the debug assert configuration that turns the detector on. The flag reaches every module of that one invocation, which is the point, and no other build. P9 re-run with that flag pair (rev 3.2, Probes): G 1,000 of 1,000 unspecialized, C 0, E 0, the same as plain `-O`; `-Onone` reports all three, as before. The symbol case runs on the plain release build;
4. the source lint, `scripts/check-turns-generic-machines.py`, with an exact allow-list (Review's should: its scope stated):
   - **scope:** `Sources/` and `Tests/`, as P10 read them;
   - **entries from PR A until PR C:** `KeeperModel` (its `TurnMachine` extension) and `LiveLandTurns`, reason "#1097 PR C erases them";
   - **from #546 B1 until step 8:** `TransportAdapter`, reason "the adapter actor's erasure is #1097 step 8";
   - **permanent, in `Tests/`:** `OrderModel` and `OrderActor` (SwiftStateTurnsTests), reason "the turn core's own generic test machine, which tests the core, not an adopter". `AdapterMachine` needs no entry.

   D25's `@TurnMachine` macro is the compile-time check, deferred to #954. §11's D25 line is corrected accordingly.

## 9. #954's design inputs: every row

The checklist (#954 issuecomment-7429672558 and the rows appended after it) asks every plan touching flows to answer every row: handled, deferred, or not applicable.

| Row | Answer |
|---|---|
| D1 | **Handled, the stage types.** A link's stages are §4.2's. Its effect and result input are cases of the non-generic `KeeperEffect` and `KeeperInput`. A link's payload isn't state-free: `KeeperActionJobStart` (KeeperMachine.swift:494) carries a `ResolverContext` whose `currentState` is the state as `any StateNodeProtocol` (LK:4211). The seam work (ticket, re-read, exits) is #954's |
| D2 | Not applicable: phase enums are #954's |
| D3 | **Handled for the stages.** prepare, validate and apply are synchronous by type (non-async closures), so resolve is the only seam an entry has. Hiding one is a compile error (P11 and P13 MNC cases) |
| D4 | Deferred to #954. Each erased entry keeps its `site` (`fileID:line`) and kind for naming |
| D5 | **Partly handled** (§4.6): the join becomes a one-link chain, [a takeover's leave, completed] → prepare → resolve → validate → [the in-segment framework steps] → apply, validate and apply in one segment (§4.2's invariant, which #954's links follow too). The join's prototype beyond one link, and its exits, are #954's |
| D6 | Not applicable: the join's cancel contract is unchanged; `KeeperCoreDifferentialTests` stay green through PRs A–C and step 6 |
| D7–D10 | Not applicable: scheduling and budget rows (#1076, #954); #1097 adds no follow-up, timer or self-fed path |
| D11 | **Handled.** A single stage runs by name against a typed state: an entry runs alone against a typed state or an opened existential (P13 `POS_RUN`); validate and apply run in one call by design (§4.4), so a single stage alone is #954's to expose; `LandKeeper<State>`'s init erases a typed state |
| D12 | **Handled for #1097's tests.** The new tests (buffer identity, stage order, the entries built once, and step 6's join order, takeover handoff and refusal route) assert values, not timing, and wait only on turn completions; they pass on one CPU by construction |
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
| D26 | **Handled** (§4.2, §4.3). `Verdict` and the stage names are #954's. Rev 3 said #954's chain used `Prepare`, `Validate` and `Apply` as builder components; that was wrong. The maintainer's decision (2026-12-06): data and structure use the result-builder DSL, a process uses the chaining API, never two spellings. A handler's stages are a one-link chain, `HandleAction(X.self).prepare { } validate: { } apply: { }`, which is §4.3's spelling. A longer #954 chain adds links with the same method names and closure shapes: prepare reads and returns the resolvers, validate returns `Verdict<Plan>`, apply writes and can't fail. #954 reviews §4.3's signatures before PR B is final |

A design input for #546 (§5): `AdapterMachine` is non-generic from B1; the actor is allow-listed until step 8 puts it on LandOps' factories.

## 10. Steps, in three main-line PRs (the maintainer, 2026-12-06)

PR A, PR B and PR C each merge before the next opens: no stack. Step 6 and step 8 follow as their own PRs and don't block the performance fix. Rev 3's step 7 is dropped (Q4).

**PR A = steps 0 + 1.**
0. **The SwiftStateTurns guards** (rev 2b MF-5): the docs' rule, the log-only detector and its mode setting (§8.1), the lint with its exact allow-list, §8's case 2 and the negative control. **`KeeperStepBench` lands here** (its land, its harness, `run.sh` and the gate script below), so that PR B's merged main has it.
1. **Hoist the nested types.** A pure move, with no typealias for the old spellings. Its proof is the existing tests; 8 test files name nested types (§11).

**PR B = steps 2 + 3.**
2. **The four-stage DSL, part 1** (public). `Verdict`; the chain spelling (§4.3) for HandleAction, HandleEvent, HandleServerInput, OnInitialize and OnFinalize; the entry storage (§4.4), with today's CanJoin and OnJoin closures in package entries (no public change to them; §4.6 is step 6). The keeper's call sites run the entries:
   - prepare where `resolvers.build` runs today;
   - `validateApply` where the fused `invoke` runs.

   It also includes the scripted migration (§11) and the docs (§7). **Acceptance also** checks that `OnInitialize(onResolverFailure: .continue)` still reaches the keeper through the real directive, now on the chain's start (InitializeTwoStageTests:57, LandDSL.swift:696, LK:7219; Review's should). There is no record change. Closes #87, in §4.5's sense. **Acceptance** keeps §4.5's three outcomes apart: a refusal test (nothing written, the error mapped), an apply test, and the existing response-encode failure test (the land ends, the write kept), unchanged.
3. **LandOps.** Built in the keeper's init from the definition's entries (§4.4), with the edges of §4.4. The model is still `State`-typed, and the entries are called with `T == State`. The buffer-identity, stage-order and built-once tests land here.

**PR C = steps 4 + 5.**
4. **The non-generic machine.** Rev 2b's step 3:
   - `KeeperModel.state: any StateNodeProtocol`;
   - every keeper type of §3.1 loses `<State>`; `LandSettleTurnOutcome<State>` is the facade's typed outcome (§3.1);
   - the facade erases on the way in and casts at the edge;
   - `KeeperStepBench`'s fatal mode is on in its CI job;
   - the allow-list's keeper entries go;
   - the four exclusivity comments of §6 are fixed, and the invariant is stated;
   - the "Declared last: its size depends on the land" comment on `KeeperModel.state` (KeeperModel.swift:252) goes, since an existential's size doesn't (nit).

   **The gate** (Review MF-7; the maintainer, 2026-12-06: M is built from PR B's merged main). Instructions:u per action, plain and resolved; X must be within 5 % of M on both kinds.
   - **M:** PR B's merged SHA on main, with `KeeperStepBench`'s land **and its driver** compiled into `SwiftStateTree` (Review MF-1 on rev 3.1). The keeper specializes where it is instantiated, so the land's type alone in the library would leave the executable instantiating `LandKeeper<BenchState>` and the library's step path running unspecialized: that is arm A (441.5 k plain), not M (177.7 k). `KeeperStepBench` is two files from PR A on: `BenchLand.swift` (the state, the actions, the definition) and `BenchDriver.swift`, the shared typed driver, `func keeperStepBenchRun(kind: BenchKind, actions: Int) async throws -> UInt64` (it builds `LandKeeper<BenchState>`, runs the workload, returns the checksum), as P1's `_probe1087RunInModule` (f14e7515, `Sources/SwiftStateTree/Probe1087/Probe1087Land.swift:72`) was. For M, `gate.sh` copies both files into `Sources/SwiftStateTree/_BenchLand/` in a scratch worktree at that SHA, marks the driver `public`, and builds the bench's `M` executable, whose `main` only parses its arguments and calls `SwiftStateTree.keeperStepBenchRun`. The two files are the same at that SHA and at PR C's head; PR C doesn't change them.
   - **X:** PR C's head, with both files in the bench's own module, as shipped.
   - **Evidence that M specialized,** printed by `gate.sh`, which stops if either is missing: (1) the symbols: `nm` on M's binary, demangled, shows a specialization of `KeeperModel.handle` (and of `TurnActor.runSegment`) on `BenchState`; (2) the profile: `perf report` on M's resolved run shows no samples in the unspecialized `KeeperModel.handle` and a metadata share under 1 % (A had 36.5 %).
   - **The statistic.** Per kind (plain, resolved) and per build: instructions:u per action = (instructions:u of a run of N = 200,000 actions − instructions:u of a run of 0 actions, which builds, initializes and tears down the same keeper) / N. Each is measured 3 times; the gate compares the medians: X's median within 5 % of M's, per kind.
   - **Pinned builds.** Both worktrees build against one dependency cache, resolved once from `Package.resolved` at PR B's SHA into a shared `--cache-path` and built with `--disable-automatic-resolution`, offline (`--network none`). Both use the same command, `swift build -c release --product <arm> -Xswiftc -enforce-exclusivity=checked`, with no other flag; `gate.sh` prints both command lines and each `swift --version`.
   - **One container, one recipe:** `Benchmarks/KeeperStepBench/gate.sh <M-sha> <X-sha>` runs in one container from the pinned `swift:6.4.3-noble` image (by digest) with `perf`, on CPUs 10–11. It prints the two SHAs, the evidence, the per-run numbers, the medians and the checksums, which must be equal between M and X for each kind. The commands and the output go in PR C's description and in the plan's Probes.
   - Suspects on a miss, ranked: (1) the facade's hops, which P12 prices on the probe (§12); (2) the edge cast and the existential opens; (3) the table's indirect calls. A miss holds the step and goes to the maintainer with the profile. The host's EncodingBenchmark A/B runs after the merge.
5. **The keeper's symbol case**, as §8 states it (the machine only).

**Then, each its own PR:**
6. **The join handler and #769 R3** (§4.6). CanJoin and OnJoin merge into `HandleJoin`; OnLeave becomes `HandleLeave`; prepare takes `Resolver` values; validate is pure, and validate and apply run in one segment; a takeover's leave completes before the join's prepare, and an unverified rejoin of a live entry is refused unless the land opts in (`AccessControl`); the record's metadata minor goes to 3.8 and a 3.7 build refuses it (§4.7, D1); the join's window and rollback go; every refusal takes the throw route, with the legacy mapping's `.custom` branch; `JoinDecision` becomes `Verdict<PlayerID>` and the 22 pattern sites move. `ContextResolver`, the 9 metatype forms and `ResolverExecutorWrapper` are removed. Tests: §4.6's order, handoff, refused-takeover, unverified-rejoin and no-window tests, the pinned tests' rewrites, and one recorded fixture replayed.
8. **The adapter's actor on LandOps** (§5), in #546's B2 PR, which waits for PR C (the maintainer, 2026-12-06). #546 B1 lands first with a non-generic `AdapterMachine` and the actor allow-listed; this step removes the entry.

Size: PR A is small; PR B is wide (the DSL, the migration, the docs) and holds the design (§4.4); PR C is wide but mechanical, and carries the gate.

## 11. Test migration

Counts by `grep -F` over `Tests/**/*.swift` at 51ed25b4. They are files / lines; Main's counts were taken with another pattern, and the differences are small.

| Reference | Files / lines | Changes in | How |
|---|---|---|---|
| `LandKeeper<` | 173 / 641 | none | `LandKeeper<State>` keeps its name, its inits and its typed API (§4.1). Tests build and drive the facade exactly as today; most of the 173 files don't change |
| `LandKeeper<X>.Nested` | 8 files (`InitializeResolving` 4, `SettleTurnOutcome` 3, `SettleFence` 3, `PendingItem` 3, `LifecycleFlagsForTesting` 3, 8 others once or twice) | PR A (step 1) | the hoisted names, mechanically |
| `LandKeeper(` | 32 / 51 | none | as above |
| `LandDefinition<` | 133 / 263 | none | the definition stays generic |
| `KeeperModel`, `LiveLandTurns`, `KeeperInput`, `KeeperReply`, `KeeperAnswer`, `KeeperBehavior`, `KeeperDifferentialRead` with `<…>` | 10 files: `KeeperModel<` 47, `LiveLandTurns<` 10, `KeeperInput<` 8, `KeeperReply<` 5, `KeeperAnswer<` 4, `KeeperDifferentialRead<` 3, `KeeperBehavior<` 1 | PR C (step 4) | the internals tests: `KeeperCensusTests`, `KeeperCoreDifferentialTests`, `KeeperCorePathTests`, `KeeperPlainFormsConformanceTests`, `RemovePendingItemsTests`, `ShutdownTurnTests`, `LandKeeperAllocationBudgetTests`, `IntakeAdmittedMembershipTests`, plus the turns tests' `MembershipActor` and `ModelHoldsLintTests` (names only). They drop `<State>`; a test that reads `model.state` as `State` casts; KCD's settle reads take `KeeperSettleTurnOutcome` or `LandSettleTurnOutcome<State>` (§3.1). Their assertions don't change |
| labelled forms: `resolvers:` (closure forms: HandleAction 54, OnInitialize 25, OnFinalize 6) and `validate:`/`apply:` | `resolvers:` 53 / 139 in Tests, 2 closure forms elsewhere (VisibilityTestLand.swift:484, ResolverTestLand.swift:407; rev 3's "6" counted metatype forms, nit); `validate:` 32 in Tests, 2 in Examples | PR B (step 2) | **scripted:** a SwiftSyntax pass rewrites each labelled call into the chain spelling, keeping every closure body and parameter list: `E(X.self, resolvers: p, validate: v, apply: a)` → `E(X.self).prepare { p } validate: { v } apply: { a }`; `E(X.self, resolvers: p) { b }` → `E(X.self).prepare { p } apply: { b }`; `E(X.self, validate: v, apply: a)` → `E(X.self).validate { v } apply: { a }`; `onResolverFailure:` moves to the start. Matched by entry name (as the DSL plan's D2 tool did), kept in `Tools/Codemods/` for the PR and deleted in its last commit. A re-run is a no-op, and re-running at the base reproduces the commit. The shorthands are untouched |
| `resolvers: X.self` (OnJoin 16, OnLeave 14, CanJoin 6 forms) | 36 metatype calls; `ContextResolver` conformers 27 in Tests and 4 in Examples (36 declarations counting fixtures; rev 3 said 21); `ResolverFeasibilityTests:150–219` (`any ContextResolver.Type`) | step 6 | **by hand,** listed by PR B's script: a `ContextResolver` becomes a `Resolver` value built in the join's or leave's prepare (§4.6) |
| validate bodies | the 34 `validate:` sites above | PR B (step 2) | **by hand,** after the script: `throw e` → `return .refuse(e)`, `return p` → `return .accept(p)`, with `-> Verdict<P> in` where a refusal comes first (the documented form, §4.2), or the body wrapped in `Verdict { … }` where it calls throwing code |
| `CanJoin` and `OnJoin` → `HandleJoin`; `OnLeave` → `HandleLeave` | CanJoin 32 sites / 20 files; OnJoin 188; OnLeave 73 | step 6 | §4.6's migration: the renames scripted, each land with a CanJoin merged by hand (its 8 `throw JoinError…` lines become `return .refuse(…)`), and the pinned tests of §4.6's table rewritten as it says |
| `case .allow` / `case .deny` patterns (Review MF-1 on rev 3) | 22 sites: 5 in Sources (LK:1795, :7718, KeeperOwner.swift:194, TA:2393, :2454), 17 in Tests (among them LandDSLTests:307/1182, TransportTestHelpers:48, KCD:1355/1627/1863, SingleValuedNodeTests:125); plus the optional pattern `.allow?` at SingleValuedNodeTests:124, which becomes `.accept?` (nit) | step 6 | **by hand:** the helpers can't be patterns. With the throw route, `join` returns the `PlayerID`, so a test that matched `.allow(let id)` reads the value, and one that matched `.deny` catches the error (`JoinError.custom`). A site that still holds a `JoinDecision` (the join entry's own result) matches `.accept(let id)` / `.refuse(let e)` |
| `LifetimeHandlers.canJoin` called directly | SingleValuedNodeTests:124 (with `try`) | step 6 | onto the join entry's `decideApply` with an `admit` that refuses nothing: no `try`, the result a `JoinDecision` |
| `AnyActionHandler`, `.invoke(`, `invokeTyped`, `invokeErased`, `InitializeHandler` | 6 / 7, 4 / 8, 1 / 2, 1 / 3, 1 / 4 | PR B (step 2) | rewritten onto the entry's `validateApply`. `LandRandomStepTests:433` ("draws before a handler throws are kept") is deleted: no stage can throw after a draw any more |
| `HandleEvent(` | 38 / 83 | PR B, labelled forms only | the script's chain rewrite; no new forms (Q4) |
| docs | the 5 pages and their `.zh-TW.md`, `Resolver/README.md`, about 35 doc-comment examples | PR B | by hand, with §7's list |

**What asserts behaviour, and what reaches internals:**
- **Behaviour.** Every test that builds a land with the DSL and drives `LandKeeper<State>` or the adapter asserts behaviour, and its assertions don't change in any step. That includes #1090's ports of the actor-path tests (#1092): they drive the facade.
- **Internals.** The 10 files above reach `KeeperModel`, `LiveLandTurns` or the machine's inputs. They change type spellings in step 4, not assertions.
- **The two DSL steps change how a test declares a handler,** not what it asserts, except in step 6: the join refusal tests read the error instead of a `.deny` value, and the tests of §4.6's table change as it lists. PR B's scripted commit and its by-hand commit are separate, so Review can check the mechanical part apart. Neither builds alone (a site with both `resolvers:` and a throwing `validate:` needs both): they are reviewed apart and built together, at the PR's head (nit).
- **CanJoin's context tests** (LandRandomStepTests:332–400, ReadOnlyHandlerOutputsTests, AfterFinalizeRaceTests:108–112, HandlerServiceMarkerTests:65–69) are unchanged through PR C and change in step 6, as §4.6's table says: rev 3.1 kept CanJoin's `LandContext`; rev 3.2's pure validate reverses that.

**D25 compatibility.** The tests keep constructing through `LandKeeper<State>`. That is an actor facade, not a `TurnMachine`, and no generic machine is introduced for tests: the facade drives the same non-generic `KeeperModel` production runs. There is one path: tests and production share the facade, LandOps and the machine, so there's nothing like the actor path K2-3 deleted. In `Sources/`, D25's macro, rejecting a generic machine, finds none after PR C. In `Tests/`, the turn core's own generic test machine (`OrderModel`, `OrderActor`) remains, allow-listed (§8.1 item 4); rev 3's "finds none" was false for `Tests/`.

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
   - **It is an adopter-probe number, not a gate argument** (Review's should; rev 3 compared it with M). `FacadeLand` and `ErasedLand` run on separate default executors, and the probe's `startOwned()` is empty; `LandKeeper` and `LiveLandTurns` share one `LandExecutorHost` executor (LiveLandTurns.swift:59–75), and the keeper's `startOwned()` runs its guards. The facade's real cost is in X, and step 4's gate measures it on `KeeperStepBench` (§10).
   - **`@inlinable` doesn't remove it.** CFI is no better than CFN (22.56 vs 22.58 plain). Both are worse than CF by about +0.9 k, because a nonisolated async forward from a generic type hops through the global executor (`swift_task_switch` 2.68 % and `swift_task_enqueue` 0.55 % of CFN's samples). Making the forward `@inlinable` would expose the facade's stored core (`@usableFromInline let core`) and every type in the forward's signature, and it buys nothing here.
   - **Recommendation:** keep the facade's entries isolated and not inlinable, as today. If a later profile shows the hop, the remedy is one hop instead of two: forward `startOwned` inside the core's submit, not in the facade. That isn't `@inlinable`.
3. **How the guard catches a fallback in the facade or the table:** §8. The symbol checks stay on the machine; the facade's entries are generic by design. A table closure compiled generically runs on captured metadata (CL), so it costs instructions, not metadata. Only the host budget (`KeeperStepBench`) prices the facade and the table, and the gate's 5 % holds them.

## 13. Open questions for the maintainer

- **Q1 (answered).** C, not E.
- **Q2.** `LandKeeper<State>` stays the public generic facade. P12 answers its cost; the question is in §12's recommendation.
- **Q3 (answered).** MF-1 (a), with the four-stage DSL.
- **Q4 (answered, 2026-12-06).** Client events are notifications and stay resolver-free; work that needs a resolver uses an action. Step 7 and the record change are dropped (§4.5).
- **Q5 (answered, 2026-12-06).** `-> Verdict<P> in` is the documented primary form for a guard-first validate; `Verdict { … }` around throwing guards is the secondary form, for migration (§4.2).
- **Q6 (closed, 2026-12-06).** "Framework-default exits" meant #954's chain exits, which a handler gets from the framework. The defaults for omitted stages are a separate point. §4.3 states both.

## Probes

### Rev 4.8, after #1199 (2026-12-09)

Probes: none — a few sentences about step 6's join error mapping now say what #1199 built (one switch, `AdapterErrorMapping.joinErrorResponse`, used by the router and the adapter's join path) and that a reason containing "full" never answered `JOIN_ROOM_FULL` for a `JoinError` (it isn't `LocalizedError`); nothing was run for the plan text, and the new case that pins a custom refusal mentioning "full" is in `AdapterErrorMappingTests`.

### Rev 4.2 (2026-12-09)

- `Notes/plans/probes/2026-12-09-join-queue/P1-queue-held-by-a-parked-takeover.md` with its `.out`, on main 8269369d: while a routed takeover waits for its leave's tick, another player's join doesn't reach the keeper and a joined player's disconnect doesn't end its membership (both `false` after 2 s, no tick stepped); after two ticks both joins are answered. This is §4.7.13's defect, measured for the one join that parks on main today.
- Not probed at 88abb530: the three-part join itself. Its first acceptance case is P1's scenario with the two waits reached before any tick (§4.7.13, Tests).

### Rev 4.8 (2026-12-09)

Probes: none — the revision records what the implementation's own cases show, in the same pull request (`Tests/SwiftStateTreeTransportTests/TakeoverRetiresOldSessionTests.swift`, 32 cases, most of them restaged from the second reader's probes for #1172's rounds 2 to 4; the engine's two gaps stay with #1181 and #1182, and #548's case with #548). No probe file is added: the cases are the record.

### Rev 4.7 (2026-12-09)

Probes: none — Review's round 3 on #1172 (3 must-fix after its triage of three passes) folded into §4.7.13's and §4.7.14's text, and nothing was run for it. The sites were read at d0e297c8: the router's two answers (LR:1191–1203, 1492–1493), the final frame's early return (Outbound:113–118), the registration's segment (TA:1712–1736), the public registration (TA:1475, 1584, 1602), the slot's three releasers (TA:1434, 2126–2130, 2205–2212), the lag close's guard (TA:3998), the keeper's inputs (KM:764–772) and the resolver's wrapping (ResolverExecutor.swift:245–250). The tests table's stagings are read from the source, not run: the split isn't built. Two sentences about main rest on a second reader's pass on main, for the review (its probes `round3StaleFinalFrameBeforeRegistration`: an older connection's final-frame close before a later connection's registration writes the tombstone, which the registration erases; and `round3TeardownDuringRegistration`, red on main: a teardown during the registration's awaits), as reported in the review's comments; neither was rerun here. Before that, the same revision's first part: three points from Review's read of rev 4.6 folded into §4.7.13's text (what the end item answers when the registration didn't register; a close without a connection generation marks the record by ID; the `closed` arm is `leaveEntry` then `abandonJoining`, and a close cancels a `started` join). The sites were read at d0e297c8 (TA:1754–1766, 1992, 2202–2213, 2400–2401, 4043, 4072; Outbound:114).

### Rev 4.6 (2026-12-09)

Probes: none — this revision answers round 2 on #1172 and runs nothing of its own. What it cites was run by the review's second reader on main d0e297c8, with the plan's schedules staged by holds (25 cases, 12 red and 13 green, in review 6253034895): state 1's two paths side by side (the joiner's sync records `["seed", "clear"]` against `[]`, and both writes applied in one tick); a second `admitJoin` for a session admitted after the first on main; a final-frame, a ceiling and a land-failure close each erased by the registration; a session ticket ended before and after the end's check, neither registered and both answered with a result; a real drain answering a parked join, and a teardown that only ends the tickets not fencing its admission; both mapped-player orders of #234 green. The seven exits before the insert and the close sites were read at d0e297c8. None of the split's mutants has been run.

### Rev 4.5a (2026-12-09)

Probes: none — a renumbering: §4.7.14's six rows are the chain plan's D51–D56, since #954's checklist already had a D50.

### Rev 4.5 (2026-12-09)

Probes: none — this revision answers round 1 on #1172 and runs nothing new. The red probes it cites are the second reader's, on main d0e297c8, posted with the review (existing membership is not the in-flight join's admission; a close after the admission check undone by the registration; the drain is no reply barrier for a join before its token; a not-admitted append still enables OnLeave; a post-insert failure carrying a cancel; a matching session ID is not the call's provenance). The measured sentence about the goldens is scoped in §4.7.13 to what the prototype's second form had; `teardown-during-keeper-join` matched its golden in that run, which had no closing mark, and this revision withdraws the mark.

### Rev 4.4a (2026-12-09)

Probes: none — §4.7.13 and §4.7.14 are re-anchored at d0e297c8 (main with #1165), each cited line looked up by its text with `git show d0e297c8:<file> | grep -n -F`; three anchors that were off by three lines at 8269369d too are corrected (the adapter's ticket tables). One invariant is added from reading #1165's merged code: a forwarded disconnect is fenced by the connection generation, which a join in flight doesn't have in `connectionGenerations` yet, so the record carries it (the inventory's new row and its case).

### Rev 4.4 (2026-12-09)

Probes: none — §4.7.14 compares two plans' shapes and runs nothing. The chain plan was read at 8269369d (§3.1, §4.2, §4.3, §4.6, §4.8, §7), and the line counts are `git diff --stat` of the local prototype's keeper files against main 8269369d. The leave's generation parameter and its check were read at LK:5023 and LK:5033.

### Rev 4.3a (2026-12-09)

Probes: none — one paragraph of §4.7.13 names the attempt table's key type (`JoinAttemptKey`) and which of the adapter's tables key on what; the three declarations were read at 8269369d (TA:511, 517, 908).

### Rev 4.3 (2026-12-09)

Probes: none — this revision answers round 0 on #1172, whose red probes on main 8269369d are a second reader's (ten cases, posted with the review; §4.7.13's test table names the ones it turns into cases), and records a second run of the local prototype, which is the start of the implementation's branch and not a probe file. On main 8269369d plus the prototype's second form (the records written before any await and read by both stale checks and the slot's release; the attempt's end read by the join's steps, no hook; the disconnect's item taking the admission away), development Mac, debug, Swift 6.4.2: the transport module's 1123 tests, the harness module's 79 and `TurnRulesLint|ModelHoldsLint`'s 44 pass, so the intake signal fired from the token's segment passes both lints; in the NIO module, `disconnect-during-keeper-join` throws in all six cells at its step "reach keeper.leave" (the join was voided), `DiffLeaveTurnTests`' pinned row fails with it, and every other differential cell matches its golden. Not in that prototype yet: the adapter-owned completion task, `leaveEntry`, the closing mark, the budget's third answer.

### Rev 4.2a (2026-12-09)

Probes: none — this revision records what a local prototype of §4.7.13 showed, and the prototype is the start of the implementation's branch, not a probe file. On main 8269369d plus the prototype (development Mac, debug, Swift 6.4.2): P1's scenario written as a case with holds passes (the other player's join is admitted and the third player's disconnect runs its leave before any tick); `routedTakeoverDroppedWhileParked` flips as §4.7.13 says (the dropped connection's join ends before the tick); the transport module's 1123 tests, the harness module's 79 and `TurnRulesLint|ModelHoldsLint`'s 44 pass; the NIO module's 395 pass except three golden cells, named in §4.7.13's wire-visible paragraph.

### Rev 4.1, as built in slice 2 (2026-12-09)

Probes: none — one bullet of §4.7.4 records the port method as built and why it differs from the planned signature. The cases that pin it are slice 2's (`TakeoverRetiresOldSessionTests`, `SupersedeCloseOrderTests.reusedSessionIDKeepsTheJoiningConnection`). Round 0's additions to the bullet (the joining session's ID, the slot, the returning join, the timer's flag) each have a case that was red before its fix: `failedTakeover`, `failedTakeoverOnATickLand`, `aRetiredSessionIsNotAdmittedAgainByItsReturningJoin`, `cancelledRejoinArmsNoTimerBeforeTheLeaveIsQueued`.

### Rev 4.1, after the first review round on slice 1 (2026-12-09)

Probes: none — two sentences of §4.7.3 changed: the prebuilt session's rule is marked confirmed, and the `AuthenticatedInfo` is said to be kept with the session's membership. The cases that pin it are slice 1's (`JoinByNameOnTheWireTests`).

### Rev 4.1 (2026-12-09)

Probes: none — this revision folds a second reader's audit, whose six probes ran on main 991f5851 and whose results are quoted on #1097 (issuecomment-7523754027). §4.7.12 lists them with what step 6's tests assert in their place.

### Rev 4's probes and the tests round 1 asked for (2026-12-08)

- **What is settled by reading, at d883cccd.** Every current-code claim rev 4 rests on cites its site and is marked **verified**. I re-read these in this revision:
  - `leaveBegin`'s three no-input exits (LK:5071–5075, 5114–5118, 5120–5123);
  - `scheduleDestroyIfNeeded` and its callers (LK:5029–5041);
  - `finishJoin` (KM:3050–3065), which arms no timer;
  - the in-step port shape (`admitJoiningSessionInStep`, TransportAdapter+LandKeeperTransport.swift:20–26);
  - the facade's `.join`/`.leave` holds (KeeperOwner:154–168, 199–206) and KM:2588's "the core never takes" `.inputDrain`;
  - the converter's version stamp (ReevaluationRunner/main.swift:603–626 → ReevaluationRecorder.swift:128–135);
  - the lifecycle item's `continue` past the rejected catch (LK:6604–6624);
  - `rejected`'s element type (ActionRecorder.swift:496, :538).

  Review r1's other sites (LK:7709–7732, 6296–6315, 5610–5755; KeeperTurnSide:325–345; ReplayLegacy:318–359, 461–470, 750–764; TA:2333–2395, 3269–3279) are cited as Review read them.
- **P-2a is replaced** (S4). Its cap-2 shape is today's `RejoinHoldsPlaceTests` "a newcomer during the kick is refused, the returning player keeps its place, and the land never holds more than maxPlayers". That test passes at d883cccd and in every full run since (macOS debug, 1636 tests in the main run at #1128's head c0de26d1). The mapped case is a new step-6 test (§4.7.2).
- **The step-6 cases** (MF1's replay case, MF2's alias replay, MF3's rejected join, MF6's admission failure, MF7's three re-arms, MF8's no-handler takeover, MF10's three eligibility points, MF9's held takeover on both land kinds, and P-7's two exit tests).
  - They exercise API that step 6 adds (`HandleJoin`, the attempt phase, the 3.8 event's fields, the apply gate), so they can't be compiled against main before it.
  - They are the step-6 PR's first commit. It is written against stubs that compile and fail, and run red with that output quoted in the PR body before the implementation commits.
  - P-7's exit tests run on CI and the cloud, never the Mac.
- **MF9's inventory** comes from a read-only sweep of every file that both steps ticks by hand and joins (§4.7.8).

### Rev 3.4's probes (superseded by rev 4's above)

- **Read at d883cccd (2026-12-08, the early read's fold), no run needed:** D1's refusal (`isReadable`, ActionRecorder.swift:382–389; `ReevaluationEngine` throws `.incompatible`, ReevaluationEngine.swift:261–269), so P-D1 is dropped; the rejected list's element is an input sequence (`[Int64]`, ActionRecorder.swift:496, :538; filled at LK:6620–6624 for any pending item, compared by `rejectedDivergence`, ReplayLegacy:384–392), and a `"join"` event has a `sequence` (ActionRecorder.swift:424).
- **P-2a:** the `roomIsFull` check with the attempt's own reservation held: a land at `maxPlayers` minus one, with a takeover in its wait. Does the joiner pass?
- **P-7:** that the debug counter's assertion at the driver's awaits fires on a staged split (an exit test, cloud).

### Earlier probes

- **§4.2's compiler guard (2026-12-08, Review r1 on #1116):** no separate probe. `StagedEntryGuardTests` (SwiftSyntax over StagedEntry.swift) asserts the five stored stages are `private`, with a fixture case that a widened stage is flagged; the full debug `swift test` on macOS passed with the stages private (1636 tests in the main run).
- **Step 8's placement (2026-12-06):** no probe needed. Step 8 now ships in #546's B2 PR, which waits for PR C; nothing about the code's shape changes. The allow-list lint (§8.1 item 4) checks that the entry is gone.

Environment, unless a line says otherwise: Swift 6.4.3 (`swift:6.4.3-noble`; perf runs in `sst-perf:6.4.3-noble`), x86_64 Linux, release, CPUs 10–11, no network. Reads were at 66e5b60f for P1–P10 and at 51ed25b4 for rev 3 and rev 3.1.

- **Rev 3's reads (51ed25b4).** The State-typed sites of §3.1, §3.2 and §6, and the adapter audit of §5, were re-run by grep and read at 51ed25b4. Counts:
  - 17 generic types in Runtime; 35 nested types, of which 5 carry `State`;
  - 11 in-place handler sites (rev 3 said 12; ReplayLegacy:158 is the initialization);
  - `<State>` appears 154 times on 121 lines of KeeperMachine.swift.
  The test counts of §11 come from `grep -F` over `Tests/**/*.swift`.
- **Rev 3.2's reads (51ed25b4): the join's order.** The order quoted in §4.6 comes from reading the join path at 51ed25b4, with `grep -n` over `LandKeeper.swift` for `runCanJoinResolvers`, `joinDecide`, `joinKickCheck`, `joinAfterKick`, `joinInsert`, `onJoinResolverRequest`, `onJoinResolversFailed` and `joinAppend`. The lines: J1 LK:1878 (`case let .runCanJoinResolvers`), J2 LK:7700 (`mutating func joinDecide`; CanJoin at :7714, the player limit at :7750 throwing `roomIsFull` at :7759), J2b LK:5295 (`joinKickCheck`; `.kick` returned at :5317), the kick's leave LK:1911, J2c LK:5340 (`joinAfterKick`), J3 LK:5368 (`joinInsert`; the OnJoin resolver request at :5434 after `players[playerID] = playerSession` at :5403), the rollback LK:5537. So at 51ed25b4 CanJoin precedes any kick, and OnJoin's resolvers follow the insert. Counts for §4.6's migration: `grep -rn 'CanJoin {\|CanJoin('` over Tests and Examples 32 (20 files), `OnJoin {\|OnJoin(` 188, `OnLeave {\|OnLeave(` 73; `CanJoin(resolvers` 6, `OnJoin(resolvers` 19, `OnLeave(resolvers` 15; `onJoinPending` in Sources 8. The accepted-ID count: `.allow(playerID: PlayerID(session.playerID))` 19 times, and two other spellings (LegacyJoinAdmissionTests:30, LandRouterJoinAttemptTests:163) in files with no `OnJoin(resolvers`.
- **Rev 3.3's reads (51ed25b4): the leave, identity and records.** `grep -rn -A3 'OnLeave(resolvers' Tests Examples`: 15 sites (§4.6's list), every body binding the output `_`. `LeaveRequest` (LK:2550) and `leaveBegin` (LK:5116): the entry removed in L1's segment (LK:5161), the reevaluation skip at LK:5175, the window marker `leavesInFlight` (11 uses in LK, 14 in SwiftStateTree). The join's reevaluation skip at LK:5411. Identity: TA:2214–2216 (`finalIsGuest = requestedPlayerID == nil && jwtAuthInfo == nil`). Records: `ReevaluationRecordLog.formatVersion` (3, 5) at ReevaluationRecordLog.swift:27, and the newer-minor refusal at :237. The checked-in records: `ls Tests/SwiftStateTreeNIOTests/Differential/Golden` (15 scenarios plus `index`), all from DiffLand, whose CanJoin (DiffLand.swift:120) reads no resolver and draws nothing.
- **Rev 3.3.1's reads (51ed25b4): identity and the dropped leave.** `grep -rn 'PlayerSession(' Sources`: TA:929 (guest), TA:2219 inside `preparePlayerSession` (TA:2161; its auth info at TA:2169), reached from TA:6125 and LandRouter.swift:1048; LK:1790 and KeeperOwner.swift:193 (the joins by `PlayerID`); the two benchmark runners; none in LandManager or LandTypeRegistry. Auth over NIO: NIOLandHost.swift:637–661, NIOJWT.swift:235; the demos' "NIO has no JWT" at GameServer/main.swift:24 and DemoServer/main.swift:26. The leave's end: `endLeaveInFlight` LK:4751, `leaveResolversFailed` LK:5224, ResolverDeadlineTests:349. `LandConfig`/`AccessControlConfig` in LandConfig.swift:6/:40. `JoinError` (JoinTypes.swift:55) is switched exhaustively only at LandRouter.swift:1701 (`grep -rn 'case \.roomIsFull' Sources Tests Examples`). E2E scenarios naming a `playerID`: `grep -rln 'playerI[dD]' Tools/CLI/scenarios` gives test-join-supersede.json and cookie/test-onjoin.json. The SDK's join options at protocol.ts:1069–1096, its reconnect at session.ts:82.
- **Rev 3.3.2's read (51ed25b4): J2c's two checks.** `joinAfterKick` (LK:5340): the leave in flight at LK:5356 (`leavesInFlight[decided.playerID]`, which answers `.awaitLeave`), the entry at LK:5359. `grep -n '2×\|17–19' ` over the plan finds no citation of Code-2's withdrawn figure.
- **The takeover's handoff, against today's code** (Main's probe, run in the cloud: Swift 6.4.3, Linux, debug). It is the regression guard step 6 must keep green: `TakeoverHandoffTests`, PR #1107, at `test/1097-handoff-guard` @ 5bf534cb. A rejoin kicks the old session. The old session's OnLeave resolver saves to a fake store, held on a `TestGate`; the rejoin's OnJoin resolver reads it. The test runs on a tickless and a tick land.
  - **Run A, unchanged code:** `swift test --filter TakeoverHandoffTests` passed, 1 test with 2 cases, in 0.028 s.
  - **Run B, a local mutant** (not committed): the join goes on without waiting for the kick's leave. In the core's `.kick` (KeeperMachine.swift:2665), `leaveDrive` gets `.reply(nil)` and is followed at once by `.joinAfterKick`; J2c (LK:5356) skips `awaitLeave` for the kicked generation. Red in 5 of 5 runs, each with exactly 6 issues. The failing lines, for `tick → true` and `tick → false`:
    - :147 `!insertedEarly`: the rejoin was admitted before the old session's leave completed;
    - :158 `store.reads == ["p1:a=none","p1:b=saved-by-a"]`;
    - :159 `loaded == […, "p1:b=saved-by-a"]`.
    No run passed. An earlier head (9037c807), whose first check depended on scheduling, was also red 5 of 5, at its :138/:144/:145.
  - **So today's order holds** (OnJoin's resolvers run after the kick's leave), and the guard catches a reorder deterministically.
- **P9 re-run with the debug assert configuration (rev 3.2).** P9's file as it stands, split into `Lib.swift` and `main.swift`, in a Linux container (Swift 6.4.3, x86_64 Linux), each configuration built as P9's header says, with the configuration's flags on both `swiftc` calls:
  ```
  == swiftc -O
  G (generic driver in the library): unspecialized steps = 1000 of 1000
  C (non-generic driver in the library): unspecialized steps = 0 of 1000
  E (concrete driver in the app): unspecialized steps = 0 of 1000
  == swiftc -O -assert-config Debug
  G (generic driver in the library): unspecialized steps = 1000 of 1000
  C (non-generic driver in the library): unspecialized steps = 0 of 1000
  E (concrete driver in the app): unspecialized steps = 0 of 1000
  == swiftc -Onone
  G (generic driver in the library): unspecialized steps = 1000 of 1000
  C (non-generic driver in the library): unspecialized steps = 1000 of 1000
  E (concrete driver in the app): unspecialized steps = 1000 of 1000
  ```
- **P13 E1–E3, the error path (rev 3.2).** Added to the P13 file (`-DE1`, `-DE2`, `-DE3`): 16 handlers in one `Rules`, alternating a `Verdict<Int>` ternary validate and a `Verdict<Void>` ternary validate; E1 and E3 unannotated, E2 with `-> Verdict<…> in`; E1 and E2 with the ninth handler's apply broken (`dx + "x"`). `time swiftc -typecheck -swift-version 6 -D<E> -Xfrontend -warn-long-expression-type-checking=200 P13.swift`:
  - E1: one error, at the ninth handler, "cannot convert value of type 'String' to expected argument type 'Int'"; no slow-expression warning; 0.317 s;
  - E2: the same error at the same handler; 0.303 s;
  - E3: exit 0, no warning; 0.249 s.
- **Rev 3.1's Q6 note (5ec2c7dd):** prose only. It states #954's exits apart from the omitted-stage defaults; it runs no probe, and the signatures P13 checked don't change.
- **P13, the chain spelling and the erased entry (rev 3.1).** `2026-12-05-concrete-keeper-actor-p13.swift`, with its overloads generated by `2026-12-05-concrete-keeper-actor-p13-gen.py` (both next to this plan; the recipe is in the Swift file's header). P11's model re-done in §4.3's spelling: the 8 chain starts and types, 43 forms, `@Sendable` closures, `fileID:`/`line:` defaults, `Rules {}` and `Lifetime {}` builders as LandDSL.swift has them, `Verdict: Sendable where Plan: Sendable`, and §4.4's `StagedEntry`/`JoinEntry` with `TypedEntry`. Run with `swiftc -typecheck -swift-version 6` in a Linux container (`swift:6.4.3-noble`), 2026-12-06:
  - `-Xfrontend -warn-long-expression-type-checking=200`: exit 0, no warning. With `=1`, the slowest expressions: 4 at 4 ms, 6 at 3 ms, 8 at 2 ms.
  - typecheck, 7 runs sorted: P13 `0.217 0.220 0.221 0.226 0.230 0.232 0.237`; without the land: `0.146 0.147 0.148 0.148 0.149 0.150 0.156`.
  - must-not-compile, each exit 1:
    - `-DMNC_THROW_IN_VALIDATE`: "invalid conversion from throwing function of type '@Sendable (GameState, Buy, ValidateContext) throws -> Verdict<Item>' to non-throwing function type '@Sendable (GameState, Buy, ValidateContext) -> Verdict<Item>'";
    - `-DMNC_THROW_IN_PREPARE`: "invalid conversion from throwing function of type '@Sendable (GameState, Buy, ValidateContext) throws -> Price?' to non-throwing function type …";
    - `-DMNC_THROW_IN_APPLY`: "invalid conversion from throwing function of type '@Sendable (inout GameState, Buy, LandContext) throws -> Buy.Response' …";
    - `-DMNC_OTHER_STATE`: "cannot convert value of type 'OnJoinNode<OtherState>' to expected argument type 'OnJoinNode<GameState>'";
    - `-DMNC_EVENT_PREPARE`: "value of type 'EventChain<Chat>' has no member 'prepare'";
    - `-DMNC_BARE_START`: "no exact matches in call to static method 'buildExpression'".
  - inference, each alone: C1–C4, C7, C12 exit 1 "generic parameter 'Plan' could not be inferred"; C6 exit 1 "cannot infer type of closure parameter 'plan' without a type annotation"; C5, C8 (control), C9, C10, C11, C13, C14, C15, C16 exit 0.
  - `-DPOS_RUN` (built and run):
    ```
    typed: refused: notFound gold: 5
    typed: applied: true gold: 2
    opened: applied: true gold: 2
    opened: wrong type
    prepare: ["Price"]
    resolved: applied, gold: 4
    canJoin: 2 refuse(pos.JoinError.custom("level"))
    nodes: 26
    ```
- **P1–P10:** as in rev 2b; their texts follow unchanged.
- **P11, the four-stage DSL type-checks (rev 3).** `2026-12-05-concrete-keeper-actor-p11.swift` (next to this plan; the run recipe is in its header). It is a one-module model of the DSL:
  - the typed builder;
  - `Verdict`;
  - every entry's overload set as rev 3's §4.3 listed it (49 forms, in the labelled-init spelling; P13 supersedes it for rev 3.1);
  - erased stage storage;
  - a land of 36 nodes using every form.

  Run with `swiftc -typecheck` in a Linux container (`swift:6.4.3-noble`, 12 CPUs):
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

  `bucket.txt`: metadata 0.0 % in all ten builds and arms; the core's loop samples specialized in all, with generic 0.0 % except CFI plain at 0.1 %. CFN's report: `swift_task_switch` 2.68 %, `swift_task_enqueue` 0.55 %, `swift_task_enqueueGlobalImpl` 0.11 %. `FacadeLand`'s entries have no specialized copy in the binary's symbols: they run generic, at 0 % metadata. Outputs are archived as `code3-runs/adopter-1087/out4-cf` on the measurement host.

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

  Swift 6.4.3, x86_64 Linux. In optimized builds the check tells today's shape from both fixes; at -Onone it can't, so it's gated to optimized builds. (That sentence is rev 2's claim about the actor half; §8 corrects its reach: the detector sees a generic actor, not a generic machine behind a concrete one.)
- **P10, the source lint.** A Python reader over `Sources/` and `Tests/` at 66e5b60f. It looks for a declaration or extension whose inheritance clause (before any `where`) names `TurnMachine` or `TurnActor`, on a type declared with a generic clause. Its output:
  - `Sources/`: `extension KeeperModel: TurnMachine` (`KeeperMachine.swift:724`, declared generic at `KeeperModel.swift:13`) and `actor LiveLandTurns` (`LiveLandTurns.swift:149`);
  - `Tests/`: `OrderActor` (`GeneratedOrderTests.swift:89`) and `OrderModel` (`Support/OrderModel.swift:38`).

  The core's own `<M: TurnMachine>` helpers (`Turn`, `Runtime`, `ReleasedWait`, …) aren't reported: they are constrained on a machine, not conformers.
- **Arm CF** (rev 2b: "not yet run"): run in rev 3 as P12.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
