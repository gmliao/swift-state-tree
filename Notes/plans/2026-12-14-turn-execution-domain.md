# A turn execution domain: actors that share one executor, with in-step calls declared (#1533)

Rev 6, **the last prose round**: Review's PR split (the vocabulary lands with its first callers in PR 4) and the Codex delta at ed213753c folded in. What concerns PR 4's sites is not argued further here: it is PR 4's **red-first input list** (§5), reviewed as code. The scope is the declaration step only, narrowed by what the code allows. The maintainer chose (A) on #1533: this plan makes the shared executor a `SwiftStateTurns` concept (the domain owns it; members join at construction), fixes a typed vocabulary for the cross-actor calls (`tell`, `ask`, `run` with plain-data requests and a compile-time guarantee that a body has no `await`), classifies every `assumeIsolated` site by the kind it will take, and **freezes** the set of sites with the lint that already exists. Re-entry detection and refusal stay exactly as today (the core's `isStepping`, the keeper's sentinel and `refusesDuringStep`); there is no new domain guard, no `segment` or `enter`, no refusal table or hook (§6 holds the guard design as inputs for a later plan, after the adapter move, #1312 M1–M4). Replay is out of scope (§7). **What the reviews found, and the plan says plainly: no call site can be written with a wrapper today without changing a representation or a signature.** The callee is reached through an existential, or the caller is a value type or a nonisolated function with no isolated parameter, or the read is a nonisolated requirement made off the executor, or the request carries a non-`Equatable` state, an `AnyObject` identity or closures (§4, each with the probe that shows it). So the sites are **not declared now**; each carries the kind it takes when its shape allows, and the step ships the ownership, the lint and the classification now and the vocabulary with its first callers. Base: main 2089e502. Plan and probes only: no `Sources/` change. Probes ran on `swift:6.4.3-noble` (Swift 6.4.3, x86_64 Linux, debug), in the pinned Linux dev container. P5 (the issue's per-call overhead measurement, release build) is not run; it is a named follow-up for a measurement brief.

## 1. What this changes, and what it must not

A land's keeper, its turn core and its transport adapter run on one serial executor, today the empty actor `LandExecutorHost` (`LiveLandTurns.swift:75`), and code crosses between them with `assumeIsolated`. `SwiftStateTurns` has no notion of it; the arrangement is held by convention, comments and `assumeIsolated`'s run-time trap. The issue (#1533) lists six places that depend on it; §4 maps each.

This step does four things:
1. **Executor ownership** (PR 3). A `TurnDomain` owns the one serial executor. A `DomainMember` gets its `unownedExecutor` from the conformance (an extension default), not from a declaration of its own, and binds its domain once at construction (a stored `let`).
2. **The vocabulary** (the contract of §2; lands with its first callers in PR 4). `tell`, `ask` and `run` on a checked handle (`Near`) or a port (`Port`), typed operations (`DomainOp`) with plain-data requests, bodies that are not `async`. It does not land before a caller exists: with no caller the types would be orphans under #1333's rule, and a shape proved against today's port could change in the adapter move.
3. **The freeze** (PR 2), built on the lint that exists. `scripts/lint-turns.sh` already counts the unmarked `assumeIsolated` calls per file against `ISOLATED_BOUNDARIES` (5 files, each with the reason it may; kept equal to the tests' copy by `TurnRulesLintTests.scriptListsMatch`) and has `lint-allow` markers; those per-file counts are the freeze of the 30 sites, and a site declared later lowers its file's count. PR 2 adds the domain rules to the same script (§2): a member's own `unownedExecutor` declaration and a computed or replaceable `domain` are errors. The adapter move should not add more ad-hoc `assumeIsolated`; the count rule is what stops it.
4. **The classification** (this plan, §4). Every site, and every nonisolated port requirement, with the kind it takes when declared or the reason it is out-of-domain.

Review's gate for rev 4, which the plan is still written to:
1. **Labeling changes no behavior.** Every census call keeps its isolation path and the order of its effects. The wrappers carry nothing beyond the label and the typed request: no journal, no liveness check, no refusal. P1 runs the declared forms and the bare `assumeIsolated` from the same initial state, on two fresh keepers, and compares the values, the effect order and the final state. The one added check is the same-domain test when a handle or port is made; it is **fatal at the call site**, as today's executor trap is (a thrown error could be swallowed and silently drop an in-step call, which would break this gate: P8 `-D FOREIGN`).
2. **Executor ownership is enforceable.** The extension default (P11), a lint on `unownedExecutor` declarations and on a computed or replaceable `domain` (a protocol requirement `var domain { get }` allows both; the lint requires a stored `let`, in the member's declaration or any extension), and the same-domain check at construction. P11 shows why the lint is needed: an omitted or wrong executor declaration passes the construction check (they share the `domain` value) and traps at the first call.
3. **The PR cut and the probes are consistent.** No PR depends on a guard probe; the probes that only served the guard are in `guard-later/` (§8).

## 2. The API sketch (the declaration)

The names are provisional. The probes use a toy with this shape; the Pull requests section says what the real one must prove again.

```swift
/// One serial executor, owned by the domain. Nothing else: no guard state.
public actor TurnDomain {}

/// A member runs on its domain's executor. The conformance's extension supplies `unownedExecutor`
/// (P11); a lint refuses a member's own declaration of it.
public protocol DomainMember: Actor { nonisolated var domain: TurnDomain { get } }   // a stored `let`; the lint refuses a computed or replaceable one

/// A typed operation: the request IS the operation. `id` names it (not a type name); the callee is
/// the logical target; the fields are plain data and compare structurally (Equatable).
public protocol DomainOp: Sendable, Equatable {
    associatedtype Callee: DomainMember
    associatedtype Answer: Sendable            // plain data for an `ask`
    static var id: String { get }
    func perform(on callee: isolated Callee) -> Answer
}

/// A checked handle for actor-method code (the adapter, the keeper's actor methods). Not `Sendable`.
public struct Near<B: DomainMember> {
    init(_ target: B, from caller: isolated some DomainMember)                // same-domain check: fatal, as today's trap
    func tell<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) where Op.Callee == B, Op.Answer == Void
    func ask<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) -> Op.Answer where Op.Callee == B
    func run<R: Sendable>(from: isolated some DomainMember, _ body: @Sendable (isolated B) -> R) -> R
}

/// The same declaration for machine code (synchronous, value-type, no isolation of its own).
public struct Port<B: DomainMember>: Sendable {
    init(domain: TurnDomain, name: String, callee: B)                        // same-domain check: fatal, naming the port
    func tell<Op: DomainOp>(_ op: Op) where Op.Callee == B, Op.Answer == Void
    func ask<Op: DomainOp>(_ op: Op) -> Op.Answer where Op.Callee == B
}
```

- **`tell`** is a call out of the machine's step that hands something out and has no answer. **`ask`** is a typed request, made in the machine's step, whose answer the step uses, whether or not the callee changes (decided by the maintainer on #1533; names after Akka, mine: "recorded read" would suggest no side effects, and four census rows change the callee). A read made outside a step is neither (§4: it is out-of-domain). **`run`** is the declared form of a bare `assumeIsolated` at a site that is not a call out of the machine's step (the adapter's acts, keeper entries, the keeper's own core): what each is, and which later guard applies, is §6's.
- **Both `tell` and `ask` take a typed operation with a plain-data, `Equatable` request** (an operation id, the callee as the logical target, structural fields), and an `ask`'s answer is plain data. That is a requirement on the types, and three of today's calls do not meet it: the sync and settle calls take a generic `S: StateNodeProtocol` state (`PlainData` and `Sendable`, not `Equatable`: P2 CASE8), and the witness takes the keeper as an `AnyObject` identity (not `Sendable`: P2 CASE9). Their requests keep the snapshot and the exact instance comparison as today; what the request would contain instead is the later plan's. Today's `SyncStreamDraft` holds `@Sendable make` closures (`LandKeeperTransport.swift:255–268`), which are not plain data, so a data-only form of what the keeper numbers and records is a prerequisite for those calls to be written as `ask`s (PR 2b, Pull requests section).
- **No `await` in a body**: the bodies are non-async closures, so the compiler refuses one (P2 CASE4). That is the compile-time guarantee the issue asked for between a decision and its in-step effect.
- **The route from a real step to a call.** A machine step is synchronous value-type code run inside the keeper actor's isolated method; it reaches the world through one door, `callOut` (`LandKeeper.swift:5638`), whose closure is where a port call is made. When a keeper-to-adapter call is declared (PR 4, once the port is concrete), the declaration goes there: the closure calls the machine's `Port` (P8). Actor-method code uses `Near`. The domain does not change `callOut` or what it counts.

How the three adopters join (construction time; Pull requests section):
- **`LandKeeper`**: owns `let domain: TurnDomain` in place of `executorHost: LandExecutorHost`; `unownedExecutor` comes from the conformance and is the same executor as before.
- **`LiveLandTurns`**: `LandExecutorSource.host(...)` becomes `.domain(TurnDomain)`; `forwardSync` (`KeeperOwner.swift:790`) stays bare in this step (row 30: it is nonisolated, and its declared form must keep `bindOwned()` first).
- **`TransportAdapter`**: takes the domain at init (today `keeper.unownedExecutor`, `TransportAdapter.swift:164`); the keeper-instance witness stays (`runsSyncPhaseInTurn(of:)`).

**What enforces "no undeclared synchronous call" and a stable domain.** The types alone do not: `assumeIsolated` and a nonisolated port requirement bypass them. PR 2 extends `scripts/lint-turns.sh`, its self-test and `TurnRulesLintTests` (the existing per-file counts and markers stay; the `[isolated]` rule is the freeze of the 30 sites). New rules: **`[domain]`**, a type that conforms to `DomainMember` (the script keeps a list of the protocol's name and of the protocols that refine it, as it keeps other lists) declares `domain` as anything but a stored `let`, or declares `unownedExecutor`, in the type or in any extension of it, in any file. It is a text lint like the others, so its limits are stated in its header as theirs are: a conformance reached through a typealias or a protocol it doesn't know is not seen, which is why the list of refining protocols is part of the rule and why the executor-identity test (PR 2's merge condition) runs against the real conformers. **Negative fixtures** in `TurnRulesLintTests`: an extension in another file with a computed `domain`; an executor override in another extension; a conformance through a refining protocol; a `var domain`. The tests' bare `assumeIsolated` re-entry probes (`KeeperCoreDifferentialTests.swift:1002, 1020, 1040`) keep their markers.

## 3. What the probes settle

All on the toy, Swift 6.4.3, region isolation included (probes run at `-emit-sil` or as full compiles, never `-typecheck` alone):

- **P1** Two members of one domain call each other inside a step, declared as `ask`, `tell` and `run`, with no `@unchecked`, `nonisolated(unsafe)` or `unowned(unsafe)`. The declared forms and the bare `assumeIsolated`, run from the same initial state on two fresh keepers, give the same values, the same effect order and the same final state. Operation ids are `phase` and `note`; equal fields compare equal.
- **P1b** Why a naive version did not compile: (A) the closure captures the non-`Sendable` handle (`sending 'self'`) and a plain body (`sending 'body'`); (B) a plain body alone fails the same way; (C) a `@Sendable` body that touches the caller's isolated state fails; (C0) one over an immutable `Sendable` value passes. The wrappers take `@Sendable` bodies. Actors are `Sendable`, so capturing one is fine.
- **P2** At `-emit-sil`: a synchronous call from nonisolated code (CASE1), a handle sent into a task (CASE2, CASE2b), a handle sent and reused (CASE2c) and a handle read from nonisolated code (CASE3) fail. So do an `await` in a body (CASE4), an operation of another callee type (CASE5) and a `tell` with an operation that answers (CASE6). **The shapes that stop a wrapper today:** a value-type worker, as `AdapterAccess` is (CASE7), and a nonisolated forwarder, as `forwardSync` is (CASE7b), have no isolated caller to pass; an operation carrying a non-`Equatable` state, as the sync call's generic state is (CASE8), or an `AnyObject` identity, as the witness's argument is (CASE9), cannot be a plain-data comparable request. The control (CASE0) compiles.
- **P8** Machine code is synchronous value-type code with no isolated parameter, so it calls through a `Port`. A callee of another domain is **fatal when the port is made**, naming the port (`-D FOREIGN`, exit 132: `Port adapter: callee Adapter is in another domain`). Off the domain's executor the `assumeIsolated` inside traps (`Incorrect actor executor assumption`: recorded in P11's `.out`, a Linux 6.4.3 message), as the bare call does today.
- **P11** `unownedExecutor` forms: forwarded works; an extension-only default works (this is how members get it); omitted and wrong-executor both trap at the first call, and the construction check does not see them.
- **P17** The out-of-step reads stay as they are: a nonisolated read of a `let` flag from a nonisolated `init` works; the same read written as a declared `Port.ask` there traps (`-D TRAP`, recorded in P11's `.out`), so declaring it would add a trap the plain read does not have.
- **Not reproduced:** the host's Swift 6.3.3 `swiftc` exited 132 compiling an earlier P1 after a clean `-typecheck`; I did not look further. 6.4.3 compiled and ran it, and the pinned toolchain is the gate.

## 4. The census: every site, its kind, and why it is not declared now (main 2089e502)

`assumeIsolated` appears on 45 lines of `Sources/`; 15 are comments, so there are **30 code sites**. Directions: A to K is the adapter into the keeper, K to A is the keeper into the adapter, W is a flow worker into the adapter on the shared executor, K to C is the keeper into its own core. **Kind when declared** is what the site is written as once its shape allows; **why not now** gives the shape that stops a wrapper today (read in the code; the probe that shows the obstacle in brackets):

- **E1** (rows 1–6): the callee is `any AdapterKeeperPort` (`TransportAdapter.swift:126`), which refines `LandKeeperProtocol`, which is actor-constrained, and the adapter holds a concrete `LandKeeper<State>` before erasing it (`TransportAdapter.swift:1178, 1203`). A wrapper on the concrete type needs the adapter to keep it (a representation change) or the port to expose a generic entry (a signature change).
- **E2** (rows 7–13 and the in-step requirements): the callee is `any LandKeeperTransport`, whose conformers include non-actor classes (`ReleasedLandTransport` and several test doubles, `@unchecked Sendable`), so `Near<B: DomainMember>` and `Port<B>` cannot hold it.
- **V**: the caller is a value type or a nonisolated function, with no isolated parameter to pass (P2 CASE7, CASE7b).
- **N**: a nonisolated requirement read off the executor (the keeper's `init`, the attach); a declared call there adds a trap (P17).
- **G**: the request or the answer carries a generic non-`Equatable` state, an `AnyObject` identity (the witness's argument is `any AnyObject & Sendable`) or closures (`SyncStreamDraft`'s `make`) (P2 CASE8, CASE9). `Sendable & Equatable` does not by itself enforce plain data; PR 4 requires the plain-data check the turn core already has (`PlainData`), not just those two.

| # | Site | Dir | What it does | Kind when declared | Why not now |
|---|---|---|---|---|---|
| 1 | `TransportAdapter.swift:4608` `refuseNestedQuery` | A to K | the adapter refuses a nested entry; the keeper counts a re-entry and ends the land | `run` | E1 |
| 2 | `TransportAdapter.swift:4653` `syncTurnTicket` | A to K | the keeper's sync ticket (a query step; can bind the requester) | `run` | E1 |
| 3 | `TransportAdapter.swift:4658` `syncTurnNow` | A to K | one sync-only keeper turn | `run` | E1 |
| 4 | `TransportAdapter.swift:5348` `recordsSyncStream` | A to K | whether the keeper records | `run` | E1 |
| 5 | `TransportAdapter.swift:5379` `submitSyncStream` | A to K | legacy drafts submitted | `run` | E1 |
| 6 | `TransportAdapter.swift:5530` `submitSyncStream` | A to K | clear draft submitted | `run` | E1 |
| 7 | `TransportAdapter+LandKeeperTransport.swift:22` `admitJoiningSessionInStep` | K to A | issue table row 2: admission and clears, returned | `ask` once drafts are plain data (PR 2b) | E2, V (a nonisolated requirement), G (the answer holds closures) |
| 8 | `TransportAdapter+LandKeeperTransport.swift:33` `retireSessionInStep` | K to A | issue table row 3: retirement and clear drafts | `ask` once plain data | E2, V, G |
| 9 | `TransportAdapter+LandKeeperTransport.swift:42` `refusesStaleJoin` | K to A | the stale-join check | **not a call**: no keeper caller at 2089e502 (the adapter's own implementation and the port requirement only); an orphan requirement, noted for #1333's rule; it keeps its `assumeIsolated` and its allowlist entry until deleted | n/a |
| 10 | `TransportAdapter+LandKeeperTransport.swift:49` `noteJoinInputsConsumed` | K to A | the join inputs' results | `tell` | E2, V |
| 11 | `TransportAdapter+LandKeeperTransport.swift:56` `hasJoinsAwaitingSync` | K to A | a flag read in the turn | `ask` | E2, V |
| 12 | `TransportAdapter+LandKeeperTransport.swift:88` `runSyncPhaseInTurn` | K to A | issue table row 1: frames out, drafts back | `ask` once plain data | E2, V, G (generic `S` state) |
| 13 | `TransportAdapter+LandKeeperTransport.swift:101` `runSettlePhaseInTurn` | K to A | issue table row 4: the settle turn | `ask` once plain data | E2, V, G |
| 14–28 | `TransportAdapter+Flows.swift:45–118` (`AdapterAccess`, 15 acts, listed in the file) | W | the adapter's own state, entered from a link worker on the shared executor; two of them continue into rows 2 and 3 | `run` | V (`AdapterAccess` is a value type with 15 synchronous methods) |
| 29 | `TransportAdapter+Flows.swift:630` | test | a probe for a nested entry | stays bare for good: a test hook | V (a closure) |
| 30 | `KeeperOwner.swift:790` `forwardSync` | K to C | the keeper's entries run on its own core; it calls `bindOwned()` before the body | `run` | V (`nonisolated`; the declared form must keep `bindOwned()` first) |

**K to A calls with no `assumeIsolated`**: the port's nonisolated requirements (`TransportAdapter+LandKeeperTransport.swift`). Callers verified at 2089e502 by grep. **In a step** (the machine reaches them through `callOut`) they take a kind; **out of a step** they are out-of-domain:

| Requirement | In a step | Out of a step | Kind when declared |
|---|---|---|---|
| `runsSyncPhaseInTurn(of:)` / `isAttached(to:)` (`:16`, `TransportAdapter.swift:169`) | `KeeperMachine.swift:2388, 2446`, `KeeperTurnSide.swift:357`, `LandKeeper.swift:7667` | the attach (`LandKeeper.swift:268–281`, `refuseTransportWithoutInTurnPhase`, a nonisolated static), the `syncsInTurn` property (`:498`), the keeper's `init` (`:1103`), the differential twin's binding (`:1775`, tests) | in a step `ask` (E2, G: the witness's argument is the keeper as `any AnyObject & Sendable`); out of a step **out-of-domain** (N), unlabeled: the witness is `isAttached`, a `let` identity compare, with no executor dependency |
| `recordsInTurnSyncFolds` (`:65`) | `KeeperMachine.swift:2401` | the keeper's `init` (`LandKeeper.swift:928`), the attach (`:265`), the twin (`:1753`) | in a step `ask` (E2); out of a step **out-of-domain** (N), unlabeled: the flag is `profilerCounters != nil` |
| `noteInTurnSyncFold` (`:67`) | `LandKeeper.swift:6750` | none | `tell` (E2); the notes go to a thread-safe profiler |
| `noteInTurnJoinSyncTick` (`:71`) | `LandKeeper.swift:6708` | none | `tell` (E2) |
| `closeOutputs(for:)` (`:112`) | `KeeperModel.swift:448`, `KeeperMachine.swift:2417` | the failure path (`LandKeeper.swift:5519`) | **out-of-domain** at every site: nonisolated by design (a land failure closes the gate from anywhere, while the keeper is busy) |
| the async port calls (`sendEventToTransport`, `onLandDestroyed`, `landDidFail`, `waitForWriterDrainForInTurnSync`) | | | hops, not synchronous calls: unchanged |

Out-of-domain means: not written as a declared call, left nonisolated exactly as today, allowlisted for good. P17 shows why writing them as `ask` or `tell` would be wrong (it adds a trap off the executor).

Two places audited rather than skipped: the **entry-notice sink binding** (`LandKeeper.swift:5324`) takes a stored reference from the adapter and runs no host code: wiring, outside the call kinds. The **join's cancel callback** (`KeeperJoinTypes.swift:44`) is `@Sendable` closures from outside the domain read in the keeper's step: not a call to a member, outside the call kinds (§7).

Issue table rows that depend on the executor without an `assumeIsolated`: **registration's entry read** (`TransportAdapter+Flows.swift:383–398`) is `await keeper.entryRead(for:)`, then `await holds.at(...)`, then the check. The `await` stays: the read is made asynchronously (the keeper's `forwardSync` inside it, `LandKeeper.swift:1309–1311`, is the inner forward and is row 30); registration is not one segment today and this step does not make it one. The **`isStepping` refusal** (`TurnCore.swift:137–142`, adapter side `TransportAdapter.swift:4596`) stays exactly as it is.

Counts: 6 A to K, 7 K to A with `assumeIsolated` (row 9 has no caller), 15 W, 1 test, 1 K to C, plus the 5 nonisolated K to A requirements, of which the out-of-step uses are out-of-domain.

## Pull requests

Each is one PR with its tests. **No PR depends on a guard probe**, and no PR lands the vocabulary before it has a caller (an orphan under #1333's rule, and a shape proved against today's port could change in the adapter move). What each changes in code:

- **PR 1 (this)**: the plan and probes. "Part of #1533".
- **PR 2**: in `SwiftStateTurns`, `TurnDomain` and `DomainMember` (the extension default for `unownedExecutor`, a stored `let domain`), and the lint rules of §2 on the existing script and tests. No vocabulary, no adopter. **Merge condition: the executor identity PR 3 relies on**: a member whose executor comes from the extension default shares the domain's `UnownedSerialExecutor`, and `assumeIsolated` between two such members works. Mutants: a member allowed its own `unownedExecutor`; a computed `domain` allowed; the lint's negative fixtures of §2.
- **PR 2b** (before PR 4): a data-only, comparable form of the requests and answers: `SyncStreamDraft` without closures, `InTurnSyncOutput`'s `settle`, the recording descriptor, the events, and what replaces the generic state and the `AnyObject` witness identity in the request, with the snapshot and the exact instance comparison kept as they are. Changes no behavior.
- **PR 3**: `LandKeeper` and `LiveLandTurns` join the domain, with this representation: `LandKeeper` stores `nonisolated let domain: TurnDomain` in place of `executorHost: LandExecutorHost`; `LiveLandTurns` stores `nonisolated let domain: TurnDomain` in place of `executorSource: LandExecutorSource` (the seam's own purpose, choosing the executor, is the domain's, so the enum goes) and derives `unownedExecutor` from it, which is fine: the stored-`let` rule is about the `domain` property; `KeeperOwnerIdentity.executorHost` (`LiveLandTurns.swift:96–97`) becomes `domain`, and so do the `executorHost:` parameters of `LiveLandTurns`'s inits. The keeper's `unownedExecutor` is the domain's, **the same `UnownedSerialExecutor` value the executor host gave before**, so the unmigrated adapter's `keeper.unownedExecutor` and its `assumeIsolated` keep working. The adapter is not touched; no call site changes. **Tests migrated in PR 3**: `KeeperCorePathTests.swift:369–370` (`case .host = core.executorSource` and `host === keeper.executorHost`) becomes `#expect(core.domain === keeper.domain)`; `KeeperCensusTests.swift:71`'s stored-property key `"actor.executorHost"` becomes `"actor.domain"` with the same home (`.outside(.executor)`), and the census gains `LiveLandTurns`'s `domain` the same way. **Merge conditions**: the existing keeper and core suites pass with those two migrations and no other change; and a test with two extension-only members, a `TurnActor` and a third actor forwarding through the keeper existential, with `assumeIsolated` in both directions between each pair, passes. Behavior is unchanged: the gates, the weak requester, attach and detach rebinding, the sentinel and `refusesDuringStep` stay as they are.
- **PR 4** (after the adapter move, #1531, or folded into it): the vocabulary lands with its first callers (`DomainOp`, `Near` with `tell`, `ask`, `run`, and `Port` in `SwiftStateTurns`, the toy's checks ported as `@Test`s on the real types: P1's same-state comparison, P2's compile-fail cases as an `-emit-sil` build test, the fatal same-domain checks as exit tests that check the message, P11's forms), the adapter becomes a `DomainMember`, and each site of §4 is declared when its obstacle is gone (its count in `ISOLATED_BOUNDARIES` drops with it). **Merge condition A1, on the real post-move port**: a concrete `TurnActor` with the domain's executor, the `@inlinable` core step and a `PlainData` machine, with a `Port` call through a `callOut`-shaped closure, compiles at `-emit-sil` and runs, with the core's `isStepping` unchanged. Mutants: the same-domain check made throwing (a swallowed refusal drops a call); the check removed; a body allowed to be async; the handle built before an early exit of the attach.

### PR 4's red-first input list

Each is a failing test first; they are stated, not argued, in this plan:
1. **The attach's bootstrap.** The witness (`runsSyncPhaseInTurn(of:)`) must run before a checked handle can exist, yet §4 declares the in-step witness an `ask`, which needs a handle: PR 4 defines a bootstrap exception or a pre-handle operation. The same for `syncWitness` in a sync or settle query (a false witness there is a rejection, not fatal). `setTransport` returns `Void` today and a healthy foreign attach is fatal (an exit test checks the message), so "the attach's Result refusal" has no home yet: PR 4 says where a Result is produced and consumed, keeping the fatal message, the query rejection and the `callOut` bookkeeping (`KeeperMachine.swift:2373–2425, 2440–2453`; `TransportAdapterInTurnSyncTests.swift:456–475`). The attach's early exits stay: a failed land binds without asking, a destroyed keeper installs its stand-in, a healthy keeper with a false witness hits its own `fatalError`; the handle is built after them. Tests: a foreign adapter on a failed land and on a healthy one.
2. **Rows 1 to 6 (E1)**: the representation or signature change that gives the adapter a concrete callee, chosen with the adapter move.
3. **Rows 7 to 13 and the in-step requirements (E2, V, G)**: the keeper's port stops being an existential with non-actor conformers (or the test doubles become members), and the generic state and the witness identity get their plain-data form (PR 2b).
4. **Rows 14 to 30 (V)**: `AdapterAccess` and `forwardSync` get an isolated caller (or stay bare and allowlisted); `forwardSync` keeps `bindOwned()` before the body.
5. **Plain data**: the request and answer types pass the `PlainData` check, not just `Sendable & Equatable`.
6. **The out-of-step reads and `closeOutputs`** stay nonisolated and allowlisted, with the tests that the attach and `init` paths still do not trap.
7. **The executor check** (found reviewing PR 2, #1554): the `domain` lint reads this package only, so an actor of another module can return the right stored `domain` and declare an executor of its own. The handle's construction validates the callee's executor itself, not only `callee.domain === caller.domain`, and stops the process there with the same fatal message. Test: such a member (a retroactive or external-style conformer with its own `unownedExecutor`) is refused when the handle is made; mutant: the check reduced to the domain comparison.

The bridge between PR 3 and PR 4: until the adapter is a `DomainMember` and the port is concrete, every keeper-to-adapter call stays a port-protocol requirement with its `assumeIsolated` (counted), and the boundary is executor identity.

**What is not probed on the real types:** A1 and PR 3's merge-condition test (both new on the real types), and the real shape of the port and adapter after the adapter move. The rest of this step is the executor value, whose identity P11 shows on the toy, the lint, and the labels.

## 6. Guard: a later plan, after the adapter move (#1312 M1–M4)

Re-entry detection, refusal and the keeper↔adapter calls' exact shape wait for the adapter move, which reshapes most of them. The design below was probed on the toy in rev 0 to 3 (probes in `guard-later/`, evidence, not gates) and reviewed four times; each item is a stated input to that plan, with the finding that put it here.

- **A domain re-entry guard**: busy sets (`stepping`: a member's step runs; `calling`: a callee's body is on the stack), a callee's body is a leaf (it may not call; today the in-step bodies get what they need as arguments, as `admitJoiningSessionInStep` takes `recordsSyncStream:`), and the core's read-borrow, segment and collaborator refusals (`TransportAdapter.swift:4592–4610`) composing with it. P3, P7, P13 show the toy.
- **Segment access and keeper entry**: worker acts must be guarded access that marks nothing; as a plain `enter` an ordinary background sync ends the land (P12). **Authority must come from the current execution context, not a stored holder**: a segment body can capture a keeper-owned `Sendable` port and ask an idle third member (the admission checks the holder captured at construction); a segment hands over an unrestricted `isolated B`, so a `TurnActor` B's synchronous query can call `core.stepAnswer` directly and bypass any stepping set; an `enter` accepts non-machine targets. A lint covers none of them. Review's definition for "refused from a non-machine caller": the caller is in `stepping`; then the census calls made outside a step (§4) each need a fate, and mutants for a `tell` from a segment and an `ask` from outside a step.
- **The refusal route, by context** (read in `KeeperOwner.swift:49–68`, `LandKeeper.swift:2762–2790, 5638–5665`): in the machine's step the gate closes and nothing is posted (a post would give the sentinel's cause a second consumer, `LandKeeper.swift:2775–2777`); outside it the failure is posted and the keeper woken. **There are two outside-step mails**, not one: `notePendingFailure` posts `.landFailure` and `submitLandFailure` posts `.landFailureSubmitted` (queued, or stashed before start), and a post can be rejected when the mailbox is full. A refusal made in the adapter's own step is not an outside-step case (P15's "outside" case ran inside the adapter's step). An entry that marks its target stepping before the body runs can make a forwarded outside-step `refuseNestedQuery` look in-step with no core step to consume the sentinel: **a real keeper step and an entry reservation must be told apart**. Tests for both mails (idle tickless, pre-start) and one terminal failure.
- **The refusal must carry its source**: `refuseNestedQuery` closes the refusing adapter's gate, even before attach or a requester is bound, so the hook needs the source gate; a failure `tell` must still work after the land is marked ended, and an emergency close must bypass admission. Probes wanted: an unattached refuser, a refusal during a keeper call, a close that calls back.
- **`Near` and `Port` parity**: the two paths must run the same checks (`guard-later/P8-machine-port-guarded.swift` shows a table's worth); `Port` holds its callee strongly, so a stored requester port keeps the requester alive, against today's weak requester (`KeeperBoundRequester`, P16); the lifetime, release, reuse and generation of a requester with a real port need defining (attach clears and rebinds; detach rebinds nothing). A persistent logical name is wrong for the live keeper (P16).
- **Operation identity**: P13's id check only shows two operation ids differ with the same target and a string compare; the real comparison needs an id, a logical target and a structural comparison, with a negative test. `Near` names its target by `B.self`, `Port` by a given name.
- **The final allowlist**: the out-of-domain sites and row 29's test hook stay bare for good (§4); every other entry goes with its site. Row 9 (no caller) goes when the requirement is deleted. The guard plan restates the final list.

## 7. Input to #612 (replay; open questions, not this plan's gate)

Replay is out of scope here. The declaration gives #612 a place to hook, because every call out of the machine is a typed operation with a comparable request. What it does not decide, with the toy records in `replay-later/` (evidence, not gates):

- **The journal**: its form, keying, whether a call's request is compared and its body never run, the exhaustion check, what a failure replays as (P4, P10).
- **A headless keeper** has no adapter: a port needs a logical name and no callee (P9); the keeper's eligibility checks read physical facts (`attachedTransport != nil`, `holdsLivePort`, identity, `mode == .live`: `KeeperMachine.swift:2380–2447`, `KeeperTurnSide.swift:344–364`), so it would skip calls a journal holds; a logical gate stored from a journaled witness answer replays the full answer (P14).
- **The requester's replay identity** (a name for a headless keeper), the `machine` member's replay role, environment reads in a step that are not calls to a member (the join's cancel callback), and the step ordinal.
- **The answer of the sync and settle calls** carries more than drafts: `result`, `keepsEvents`, the sync-stream entries and `settle` (`LandKeeperTransport.swift:273–281`; the keeper's follow-up work depends on them, `LandKeeper.swift:5985–5999`).

## 8. Follow-ups, and what is where

- **P5 (the issue's per-call overhead measurement, not run; P6 is the census):** the overhead of the declared forms against the bare `assumeIsolated`, release build on the measurement host, 6.4.3, the same-toolchain rule of CLAUDE.md. The wrappers add a check at construction only, so the expectation is none per call; P5 would confirm. Not a merge gate.
- A solutions entry if PR 4 teaches something (the P1b region-isolation trap is a candidate: `assumeIsolated` closures that capture non-`Sendable` caller state fail region isolation; make the body `@Sendable`).
- Probe folders: the declaration's probes are in the folder root; the guard evidence is in `guard-later/`; the replay evidence is in `replay-later/`.

## Probes

All ran against `2089e502` + this branch, `swiftc -swift-version 6` in the pinned Linux dev container (Swift 6.4.3, x86_64 Linux, debug); each `.out` records the output. The marked probes are full compiles rerun by CI (`scripts/rerun-plan-probes.sh`, checked here in the same container: 14 passed, the evidence probes included). P1b, P2 and P11 are run per case with flags, include expected compile failures or traps, and carry no marker, so CI does not rerun them. The toy domain's prelude is one file's text inserted into P1, P2, P8, P11 and P17 (diff them; each adds only its own actors). `-typecheck` is never used for a region-isolation claim.

Rev 6 changed the pull-request cut, the input list and PR 3's representation, and no probe: its probe comments were reworded and the whole set rerun, `Notes/plans/probes/2026-12-14-turn-execution-domain/P1-declared-calls.swift` and every probe below, with `scripts/rerun-plan-probes.sh` in the pinned container (14 passed, 0 failed).

Rev 6.2 adds one input to PR 4's list (the executor check) and changes no probe.

Probes: none — rev 6.2 states a test for PR 4 and no claim a probe backs; no probe was run or changed.

**The declaration's probes (this plan's gate):**
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1-declared-calls.swift`: `ask`, `tell` and `run` between two members, compared with the bare call from the same initial state: values, effect order and final state identical.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1b-capture-rules.swift`: which `assumeIsolated` captures Swift 6 accepts.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P2-no-outside-reference.swift`: must-not-compile at `-emit-sil`: CASE1 to CASE9 fail (outside call, handle sent, handle reused, handle read from nonisolated code, `await` in a body, wrong callee type, `tell` with an answer, a value-type worker, a nonisolated forwarder, a non-`Equatable` state, an `AnyObject` identity); CASE0 compiles.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P8-machine-port.swift`: a synchronous machine calls through a `Port`; a foreign callee is fatal at construction, naming the port (`-D FOREIGN`).
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P11-executor-forms.swift`: forwarded and extension-only work; omitted and wrong-executor trap; its `.out` also records P8's off-executor trap and foreign-callee fatal and P17's trap.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P17-nonisolated-reads.swift`: a nonisolated read at `init` works; the declared form there traps.

**Guard evidence (a later plan's inputs, not gates):** `guard-later/P3-reentry.swift`, `guard-later/P7-chain.swift`, `guard-later/P8-machine-port-guarded.swift`, `guard-later/P12-worker-chain.swift`, `guard-later/P13-typed-op-and-leaf.swift`, `guard-later/P15-refusal-contexts.swift`, `guard-later/P16-requester-identity.swift` (each under `Notes/plans/probes/2026-12-14-turn-execution-domain/`). They use a toy with a guard, so their prelude differs from the declaration's.

**Replay evidence (#612's inputs, not gates):** `replay-later/P4-output-vs-read.swift`, `replay-later/P9-headless-replay.swift`, `replay-later/P10-exchange-request.swift`, `replay-later/P14-logical-binding.swift`.

P5: not run (§8). P6 (the census): from `grep -rn assumeIsolated Sources`, a grep of each port requirement's callers, and reading each site at 2089e502 (30 code sites by hand).

**Verified by a probe, on the toy:** §3's bullets, and that the declared forms are the bare call's values, effects and final state from the same initial state (P1). **Verified by reading the real code at 2089e502:** the file and line of each census row and port-requirement caller (grep), `callOut` and the guard evidence's reads of `KeeperOwner` and `LandKeeper`. **Verified by reading the real code at 2089e502:** also the shapes of §4 (the `any` existentials and the non-actor conformers, `AdapterAccess` as a value type, `forwardSync` as `nonisolated`, the keeper's `init` reads, the generic `S` state). **Assumptions, not verified on the real types:** A1 (PR 4's merge condition), the kind assigned to each census row (by reading the site, not running it), that the extension default for `unownedExecutor` works on a `TurnActor` (P11 is a plain actor), and that PR 4's attach can build its handle after the early exits without changing the paths the existing tests cover.
