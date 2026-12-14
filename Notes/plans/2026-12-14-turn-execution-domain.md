# A turn execution domain: actors that share one executor, with in-step calls declared (#1533)

Rev 4: **the declaration step only.** The maintainer chose (A) on #1533: this plan makes the shared executor a `SwiftStateTurns` concept (the domain owns it; members join at construction) and **declares** the existing cross-actor calls (the 45 `assumeIsolated` lines, 30 code sites) as `tell`, `ask` or `run`, with plain-data requests and a compile-time guarantee that a body has no `await`. Re-entry detection and refusal stay exactly as today (the core's `isStepping`, the keeper's sentinel and `refusesDuringStep`); there is **no new domain guard**, no `segment` or `enter`, no refusal table or hook. The guard design is §6, "Guard: a later plan, after the adapter move (#1312 M1–M4)", as stated inputs, not gates. Replay is out of scope (§7). History: rev 0 to 3 designed the guard and the replay mechanics on probes; four rounds of review kept finding new routes, and the adapter move reshapes most of these keeper-to-adapter calls anyway, so they wait for it. Base: main 2089e502. Plan and probes only: no `Sources/` change. Probes ran on `swift:6.4.3-noble` (Swift 6.4.3, x86_64 Linux, debug), in the pinned Linux dev container. P5 (the issue's per-call overhead measurement, release build) is not run; it is a named follow-up for a measurement brief.

## 1. What this changes, and what it must not

A land's keeper, its turn core and its transport adapter run on one serial executor, today the empty actor `LandExecutorHost` (`LiveLandTurns.swift:75`), and code crosses between them with `assumeIsolated`. `SwiftStateTurns` has no notion of it; the arrangement is held by convention, comments and `assumeIsolated`'s run-time trap. The issue (#1533) lists six places that depend on it; §4 maps each.

This change does two things:
1. **Executor ownership.** A `TurnDomain` owns the one serial executor. A `DomainMember` gets its `unownedExecutor` from the conformance (an extension default), not from a declaration of its own, and is checked to share the domain when a handle or port is made.
2. **Declared calls.** Each cross-actor call is written as a typed operation on a handle, so a reader and a lint can see which calls cross, which way and with what request.

Review's gate for rev 4, which the plan is written to:
1. **Labeling changes no behavior.** Every census call keeps its isolation path and the order of its effects. The `tell`, `ask` and `run` wrappers carry nothing beyond the label and the typed request: no journal, no liveness check, no refusal. P1 runs the declared forms and the bare `assumeIsolated` side by side: same effects, same order. The one added check is the same-domain test when a handle or port is made, which turns a later executor trap into a named refusal at construction; it adds no check on any call.
2. **Executor ownership is enforceable.** The extension default (P11), a lint on `unownedExecutor` declarations in members, and the same-domain check at construction. P11 shows why the lint is needed: an omitted or wrong executor declaration passes the construction check (they share the `domain` value) and traps at the first call.
3. **The PR cut and the probes are consistent.** No PR depends on a guard probe; the probes that only served the guard moved with it (§8).

## 2. The API sketch (the declaration)

The names are provisional. The probes use a toy with this shape; §5 says what the real one must prove again.

```swift
/// One serial executor, owned by the domain. Nothing else: no guard state.
public actor TurnDomain {}

/// A member runs on its domain's executor. The conformance's extension supplies `unownedExecutor`
/// (P11); a lint refuses a member's own declaration of it.
public protocol DomainMember: Actor { nonisolated var domain: TurnDomain { get } }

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
    init(_ target: B, from caller: isolated some DomainMember) throws        // same-domain check
    func tell<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) where Op.Callee == B, Op.Answer == Void
    func ask<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) -> Op.Answer where Op.Callee == B
    func run<R: Sendable>(from: isolated some DomainMember, _ body: @Sendable (isolated B) -> R) -> R
}

/// The same declaration for machine code (synchronous, value-type, no isolation of its own).
public struct Port<B: DomainMember>: Sendable {
    init(domain: TurnDomain, name: String, callee: B) throws                 // same-domain check
    func tell<Op: DomainOp>(_ op: Op) where Op.Callee == B, Op.Answer == Void
    func ask<Op: DomainOp>(_ op: Op) -> Op.Answer where Op.Callee == B
}
```

- **`tell`** is a call out of the machine's step that hands something out and has no answer. **`ask`** is one that returns a value the step uses, whether or not the callee changes (decided by the maintainer on #1533; names after Akka, mine: "recorded read" would suggest no side effects, and four census rows change the callee). **`run`** is the declared form of a bare `assumeIsolated` at a site that is not a call out of the machine's step (the adapter's own acts, keeper entries, the keeper's own core): what each is, and which later guard applies, is §6's.
- **Both `tell` and `ask` take a typed operation with a plain-data, `Equatable` request** (an operation id, the callee as the logical target, structural fields), and an `ask`'s answer is plain data. That is a requirement on the types. Today's `SyncStreamDraft` holds `@Sendable make` closures (`LandKeeperTransport.swift:255–268`), which are not plain data, so a data-only form of what the keeper numbers and records is a prerequisite for those calls to be written as `ask`s (PR 2b, §5). Until then they are written as `run`.
- **No `await` in a body**: the bodies are non-async closures, so the compiler refuses one (P2 CASE4). That is the compile-time guarantee the issue asked for between a decision and its in-step effect.
- **The route from a real step to a call.** A machine step is synchronous value-type code run inside the keeper actor's isolated method; it reaches the world through one door, `callOut` (`LandKeeper.swift:5638`), whose closure is where a port call is made. The declaration goes there: the closure calls the machine's `Port` (P8). Actor-method code uses `Near`. The domain does not change `callOut` or what it counts.

How the three adopters join (construction time; §5):
- **`LandKeeper`**: owns `let domain: TurnDomain` in place of `executorHost: LandExecutorHost`; `unownedExecutor` comes from the conformance and is the same executor as before.
- **`LiveLandTurns`**: `LandExecutorSource.host(...)` becomes `.domain(TurnDomain)`; `forwardSync` (`KeeperOwner.swift:790`) is written as a `run`.
- **`TransportAdapter`**: takes the domain at init (today `keeper.unownedExecutor`, `TransportAdapter.swift:164`); the keeper-instance witness stays (`runsSyncPhaseInTurn(of:)`).

**What enforces "no undeclared synchronous call".** The types alone do not: `assumeIsolated` and a nonisolated port requirement bypass them. A lint in the SwiftSyntax turn rules (PR 2) refuses `assumeIsolated` outside the domain's own files and an explicit allowlist of the sites not yet converted, and refuses a member's own `unownedExecutor` declaration. The allowlist empties in PR 4, except the sites marked out-of-domain in §4.

## 3. What the probes settle

All on the toy, Swift 6.4.3, region isolation included (probes run at `-emit-sil` or as full compiles, never `-typecheck` alone):

- **P1** Two members of one domain call each other inside a step, declared as `ask`, `tell` and `run`, with no `@unchecked`, `nonisolated(unsafe)` or `unowned(unsafe)`. The declared forms and the bare `assumeIsolated` give the same effects in the same order (`keeper log: advance, told, advance, advance`). Operation ids are `phase` and `note`; equal fields compare equal.
- **P1b** Why a naive version did not compile: (A) the closure captures the non-`Sendable` handle (`sending 'self'`) and a plain body (`sending 'body'`); (B) a plain body alone fails the same way; (C) a `@Sendable` body that touches the caller's isolated state fails; (C0) one over an immutable `Sendable` value passes. The wrappers take `@Sendable` bodies. Actors are `Sendable`, so capturing one is fine.
- **P2** At `-emit-sil`: a synchronous call from nonisolated code (CASE1), a handle sent into a task (CASE2, CASE2b), a handle sent and reused (CASE2c) and a handle read from nonisolated code (CASE3) fail. So do an `await` in a body (CASE4), an operation of another callee type (CASE5) and a `tell` with an operation that answers (CASE6). The control (CASE0) compiles.
- **P8** Machine code is synchronous value-type code with no isolated parameter, so it calls through a `Port`. A callee of another domain is refused when the port is made, by the port's name (`port adapter: callee is in another domain`). Off the domain's executor the `assumeIsolated` inside traps (`Incorrect actor executor assumption`: P11's `.out`, a Linux 6.4.3 message), as the bare call does today.
- **P11** `unownedExecutor` forms: forwarded works; an extension-only default works (this is how members get it); omitted and wrong-executor both trap at the first call, and the construction check does not see them.
- **Not reproduced:** the host's Swift 6.3.3 `swiftc` exited 132 compiling an earlier P1 after a clean `-typecheck`; I did not look further. 6.4.3 compiled and ran it, and the pinned toolchain is the gate.

## 4. The census: every site and how it is declared (main 2089e502)

`assumeIsolated` appears on 45 lines of `Sources/`; 15 are comments, so there are **30 code sites**. Directions: A to K is the adapter into the keeper, K to A is the keeper into the adapter, W is a flow worker into the adapter on the shared executor, K to C is the keeper into its own core. **Declared as** is the label only; nothing else about the call changes. A call called "outside a step" is made outside the core's step today and keeps that.

| # | Site | Dir | What it does | Declared as |
|---|---|---|---|---|
| 1 | `TransportAdapter.swift:4608` `refuseNestedQuery` | A to K | the adapter refuses a nested entry; the keeper counts a re-entry and ends the land | `run` |
| 2 | `TransportAdapter.swift:4653` `syncTurnTicket` | A to K | the keeper's sync ticket (a query step; can bind the requester) | `run` |
| 3 | `TransportAdapter.swift:4658` `syncTurnNow` | A to K | one sync-only keeper turn | `run` |
| 4 | `TransportAdapter.swift:5348` `recordsSyncStream` | A to K | whether the keeper records | `run` |
| 5 | `TransportAdapter.swift:5379` `submitSyncStream` | A to K | legacy drafts submitted | `run` |
| 6 | `TransportAdapter.swift:5530` `submitSyncStream` | A to K | clear draft submitted | `run` |
| 7 | `TransportAdapter+LandKeeperTransport.swift:22` `admitJoiningSessionInStep` | K to A | issue table row 2: admission and clears, returned | `ask` once drafts are plain data (PR 2b), `run` before |
| 8 | `TransportAdapter+LandKeeperTransport.swift:33` `retireSessionInStep` | K to A | issue table row 3: retirement and clear drafts | `ask` once plain data, `run` before |
| 9 | `TransportAdapter+LandKeeperTransport.swift:42` `refusesStaleJoin` | K to A | the stale-join check | **no keeper call at 2089e502** (the adapter's own implementation and the port requirement only): an orphan requirement, noted for #1333's rule; not a call |
| 10 | `TransportAdapter+LandKeeperTransport.swift:49` `noteJoinInputsConsumed` | K to A | the join inputs' results | `tell` |
| 11 | `TransportAdapter+LandKeeperTransport.swift:56` `hasJoinsAwaitingSync` | K to A | a flag read in the turn | `ask` |
| 12 | `TransportAdapter+LandKeeperTransport.swift:88` `runSyncPhaseInTurn` | K to A | issue table row 1: frames out, drafts back | `ask` once plain data, `run` before |
| 13 | `TransportAdapter+LandKeeperTransport.swift:101` `runSettlePhaseInTurn` | K to A | issue table row 4: the settle turn | `ask` once plain data, `run` before |
| 14–28 | `TransportAdapter+Flows.swift:45–118` (`AdapterAccess`, 15 acts, listed in the file) | W | the adapter's own state, entered from a link worker on the shared executor; two of them continue into rows 2 and 3 | `run` |
| 29 | `TransportAdapter+Flows.swift:630` | test | a probe for a nested entry | `run` (a test hook) |
| 30 | `KeeperOwner.swift:790` `forwardSync` | K to C | the keeper's entries run on its own core | `run` |

**K to A calls with no `assumeIsolated`**: the port's nonisolated requirements (`TransportAdapter+LandKeeperTransport.swift`). They share the executor by convention. The machine reaches most of them through `callOut`. Callers verified at 2089e502 by grep, including the ones made **outside a step** (Review asked that each have a label):

| Requirement | Callers | Declared as |
|---|---|---|
| `runsSyncPhaseInTurn(of:)` / `isAttached(to:)` (`:16`, `TransportAdapter.swift:169`) | in a step: `KeeperMachine.swift:2388, 2446`, `KeeperTurnSide.swift:357`, `LandKeeper.swift:7667`; **outside a step**: the attach (`LandKeeper.swift:268–281`, `refuseTransportWithoutInTurnPhase`), the `syncsInTurn` property (`:498`), the differential twin's binding (`:1775`, tests) | `ask`, in or outside a step; the witness keeps its keeper-instance meaning, and the domain adds the identity test `adapter.domain === keeper.domain` |
| `recordsInTurnSyncFolds` (`:65`) | in a step: `KeeperMachine.swift:2401`; **outside a step**: the attach and rebinding (`LandKeeper.swift:265, 928, 1753`) | `ask`, in or outside a step |
| `noteInTurnSyncFold` (`:67`) | `LandKeeper.swift:6750` | `tell` |
| `noteInTurnJoinSyncTick` (`:71`) | `LandKeeper.swift:6708` | `tell` |
| `closeOutputs(for:)` (`:112`) | `KeeperModel.swift:448`, `KeeperMachine.swift:2417`; **outside a step**: the failure path (`LandKeeper.swift:5519`) | **out-of-domain**: nonisolated by design (a land failure closes the gate from anywhere, while the keeper is busy), so it stays a nonisolated requirement, marked, and is not written as a `tell`; the lint's allowlist keeps it |
| the async port calls (`sendEventToTransport`, `onLandDestroyed`, `landDidFail`, `waitForWriterDrainForInTurnSync`) | | hops, not synchronous calls: unchanged |

Two places audited rather than skipped: the **entry-notice sink binding** (`LandKeeper.swift:5324`) takes a stored reference from the adapter and runs no host code: wiring, outside the call kinds. The **join's cancel callback** (`KeeperJoinTypes.swift:44`) is `@Sendable` closures from outside the domain read in the keeper's step: not a call to a member, outside the call kinds (§7).

Issue table rows that depend on the executor without an `assumeIsolated`: **registration's entry read** (`TransportAdapter+Flows.swift:383–398`) is `await keeper.entryRead(for:)`, then `await holds.at(...)`, then the check. It is not one segment today (two `await`s, one a test hold); this change writes the read as a `run` with no `await` in its body and does not make registration one segment. The **`isStepping` refusal** (`TurnCore.swift:137–142`, adapter side `TransportAdapter.swift:4596`) stays exactly as it is.

Counts: 6 A to K, 7 K to A with `assumeIsolated` (row 9 has no caller), 15 W, 1 test, 1 K to C, plus the 5 nonisolated K to A requirements.

## 5. Pull requests

Each is one PR with its tests. **No PR depends on a guard probe.** What each changes in code:

- **PR 1 (this)**: the plan and probes. "Part of #1533".
- **PR 2**: in `SwiftStateTurns`, `TurnDomain`, `DomainMember` (with the extension default for `unownedExecutor`), `DomainOp`, `Near` (`tell`, `ask`, `run`) and `Port`; the toy's checks ported as `@Test`s on the real types (P1, P2's compile-fail cases as an `-emit-sil` build test, P8, P11's construction-time refusal); and the lint (refuses `assumeIsolated` outside the domain's files and an allowlist of the 30 code sites and 5 requirements, and refuses a member's own `unownedExecutor`). No adopter. **Merge condition A1**: a concrete `TurnActor` with the domain's executor, the `@inlinable` core step and a `PlainData` machine, with a `Port` call through a `callOut`-shaped closure, compiles at `-emit-sil` and runs, with the core's `isStepping` unchanged. Mutants: the same-domain check removed; a member allowed its own `unownedExecutor`; a body allowed to be async.
- **PR 2b** (before the sync and settle calls are written as `ask`s): a data-only, comparable form of the requests and answers: `SyncStreamDraft` without closures, `InTurnSyncOutput`'s `settle`, the recording descriptor, the events. Changes no behavior.
- **PR 3**: `LandKeeper` and `LiveLandTurns` join the domain: `LandExecutorHost` goes, `executorHost` becomes `domain`, `LandExecutorSource.host` becomes `.domain`, and the keeper's `unownedExecutor` is the domain's, **the same `UnownedSerialExecutor` value the executor host gave before**, so the unmigrated adapter's `keeper.unownedExecutor` and its `assumeIsolated` keep working. Row 30 is written as a `run`. The adapter is not touched. Behavior is unchanged: the gates, the weak requester, attach and detach rebinding, the sentinel and `refusesDuringStep` stay as they are. Merge condition: the existing keeper and core suites pass unchanged, and the lint passes with the allowlist.
- **PR 4**: the adapter becomes a `DomainMember`; the 29 adapter-side sites and the nonisolated requirements are declared as §4 says (`run`, `tell`, `ask`; `closeOutputs` stays marked out-of-domain); `AdapterKeeperPort`'s `unownedExecutor` requirement becomes `domain`; the allowlist shrinks to the out-of-domain sites and the test hook. The adapter's constructor refuses a keeper of another domain at attach, where today the first `assumeIsolated` traps. After the adapter move (#1531), or folded into it if Review prefers; the sites reshaped by #1312 M1–M4 are declared as they then are. **Merge condition**: the transport suites pass unchanged.

The bridge between PR 3 and PR 4: until the adapter is a `DomainMember`, a `Port<Adapter>` cannot exist, so every keeper-to-adapter call stays a port-protocol requirement with its `assumeIsolated` (allowlisted) and the boundary is executor identity.

A1 is the only item not probed on the real types; the rest of the declaration is a label whose behavior P1 shows to be the bare call's.

## 6. Guard: a later plan, after the adapter move (#1312 M1–M4)

Re-entry detection, refusal and the keeper↔adapter calls' exact shape wait for the adapter move, which reshapes most of them. The design below was probed on the toy in rev 0 to 3 (probes in `guard-later/`, evidence, not gates) and reviewed four times; each item is a stated input to that plan, with the finding that put it here.

- **A domain re-entry guard**: busy sets (`stepping`: a member's step runs; `calling`: a callee's body is on the stack), a callee's body is a leaf (it may not call; today the in-step bodies get what they need as arguments, as `admitJoiningSessionInStep` takes `recordsSyncStream:`), and the core's read-borrow, segment and collaborator refusals (`TransportAdapter.swift:4592–4610`) composing with it. P3, P7, P13 show the toy.
- **Segment access and keeper entry**: worker acts must be guarded access that marks nothing; as a plain `enter` an ordinary background sync ends the land (P12). **Authority must come from the current execution context, not a stored holder**: a segment body can capture a keeper-owned `Sendable` port and ask an idle third member (the admission checks the holder captured at construction); a segment hands over an unrestricted `isolated B`, so a `TurnActor` B's synchronous query can call `core.stepAnswer` directly and bypass any stepping set; an `enter` accepts non-machine targets. A lint covers none of them. Review's definition for "refused from a non-machine caller": the caller is in `stepping`; then the census calls made outside a step (§4) each need a fate, and mutants for a `tell` from a segment and an `ask` from outside a step.
- **The refusal route, by context** (read in `KeeperOwner.swift:49–68`, `LandKeeper.swift:2762–2790, 5638–5665`): in the machine's step the gate closes and nothing is posted (a post would give the sentinel's cause a second consumer, `LandKeeper.swift:2775–2777`); outside it the failure is posted and the keeper woken. **There are two outside-step mails**, not one: `notePendingFailure` posts `.landFailure` and `submitLandFailure` posts `.landFailureSubmitted` (queued, or stashed before start), and a post can be rejected when the mailbox is full. A refusal made in the adapter's own step is not an outside-step case (P15's "outside" case ran inside the adapter's step). An entry that marks its target stepping before the body runs can make a forwarded outside-step `refuseNestedQuery` look in-step with no core step to consume the sentinel: **a real keeper step and an entry reservation must be told apart**. Tests for both mails (idle tickless, pre-start) and one terminal failure.
- **The refusal must carry its source**: `refuseNestedQuery` closes the refusing adapter's gate, even before attach or a requester is bound, so the hook needs the source gate; a failure `tell` must still work after the land is marked ended, and an emergency close must bypass admission. Probes wanted: an unattached refuser, a refusal during a keeper call, a close that calls back.
- **`Near` and `Port` parity**: the two paths must run the same checks (`guard-later/P8-machine-port-guarded.swift` shows a table's worth); `Port` holds its callee strongly, so a stored requester port keeps the requester alive, against today's weak requester (`KeeperBoundRequester`, P16); the lifetime, release, reuse and generation of a requester with a real port need defining (attach clears and rebinds; detach rebinds nothing). A persistent logical name is wrong for the live keeper (P16).
- **Operation identity**: P13's id check only shows two operation ids differ with the same target and a string compare; the real comparison needs an id, a logical target and a structural comparison, with a negative test. `Near` names its target by `B.self`, `Port` by a given name.
- **The lint allowlist**: PR 2's lint bans a member's `unownedExecutor` while the conformance supplies it; row 29's test hook keeps its `assumeIsolated` while PR 4 empties the allowlist: the guard plan states the final allowlist.

## 7. Input to #612 (replay; open questions, not this plan's gate)

Replay is out of scope here. The declaration gives #612 a place to hook, because every call out of the machine is a typed operation with a comparable request. What it does not decide, with the toy records in `replay-later/` (evidence, not gates):

- **The journal**: its form, keying, whether a call's request is compared and its body never run, the exhaustion check, what a failure replays as (P4, P10).
- **A headless keeper** has no adapter: a port needs a logical name and no callee (P9); the keeper's eligibility checks read physical facts (`attachedTransport != nil`, `holdsLivePort`, identity, `mode == .live`: `KeeperMachine.swift:2380–2447`, `KeeperTurnSide.swift:344–364`), so it would skip calls a journal holds; a logical gate stored from a journaled witness answer replays the full answer (P14).
- **The requester's replay identity** (a name for a headless keeper), the `machine` member's replay role, environment reads in a step that are not calls to a member (the join's cancel callback), and the step ordinal.
- **The answer of the sync and settle calls** carries more than drafts: `result`, `keepsEvents`, the sync-stream entries and `settle` (`LandKeeperTransport.swift:273–281`; the keeper's follow-up work depends on them, `LandKeeper.swift:5985–5999`).

## 8. Follow-ups, and what is where

- **P5 (the issue's per-call overhead measurement, not run; P6 is the census):** the overhead of the declared forms against the bare `assumeIsolated`, release build on the measurement host, 6.4.3, the same-toolchain rule of CLAUDE.md. The wrappers add a check at construction only, so the expectation is none per call; P5 would confirm. Not a merge gate.
- A solutions entry if PR 2 teaches something (the P1b region-isolation trap is a candidate: `assumeIsolated` closures that capture non-`Sendable` caller state fail region isolation; make the body `@Sendable`).
- Probe folders: the declaration's probes are in the folder root; the guard evidence is in `guard-later/`; the replay evidence is in `replay-later/`.

## Probes

All ran against `2089e502` + this branch, `swiftc -swift-version 6` in the pinned Linux dev container (Swift 6.4.3, x86_64 Linux, debug); each `.out` records the output. The marked probes are full compiles rerun by CI (`scripts/rerun-plan-probes.sh`, checked here in the same container: 13 passed, the evidence probes included). P1b, P2 and P11 are run per case with flags, include expected compile failures or traps, and carry no marker, so CI does not rerun them. The prelude (the toy domain) is the same text in P1, P2, P8 and P11. `-typecheck` is never used for a region-isolation claim.

**The declaration's probes (this plan's gate):**
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1-declared-calls.swift`: `ask`, `tell` and `run` between two members, effects and order identical to the bare call.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1b-capture-rules.swift`: which `assumeIsolated` captures Swift 6 accepts.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P2-no-outside-reference.swift`: must-not-compile at `-emit-sil`: CASE1 to CASE6 fail (outside call, handle sent, handle reused, handle read from nonisolated code, `await` in a body, wrong callee type, `tell` with an answer); CASE0 compiles.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P8-machine-port.swift`: a synchronous machine calls through a `Port`; a foreign callee is refused at construction by the port's name.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P11-executor-forms.swift`: forwarded and extension-only work; omitted and wrong-executor trap; the off-executor trap of P8.

**Guard evidence (a later plan's inputs, not gates):** `guard-later/P3-reentry.swift`, `guard-later/P7-chain.swift`, `guard-later/P8-machine-port-guarded.swift`, `guard-later/P12-worker-chain.swift`, `guard-later/P13-typed-op-and-leaf.swift`, `guard-later/P15-refusal-contexts.swift`, `guard-later/P16-requester-identity.swift` (each under `Notes/plans/probes/2026-12-14-turn-execution-domain/`). They use a toy with a guard, so their prelude differs from the declaration's.

**Replay evidence (#612's inputs, not gates):** `replay-later/P4-output-vs-read.swift`, `replay-later/P9-headless-replay.swift`, `replay-later/P10-exchange-request.swift`, `replay-later/P14-logical-binding.swift`.

P5: not run (§8). P6 (the census): from `grep -rn assumeIsolated Sources`, a grep of each port requirement's callers, and reading each site at 2089e502 (30 code sites by hand).

**Verified by a probe, on the toy:** §3's bullets, and that the declared forms are the bare call's effects in the bare call's order (P1). **Verified by reading the real code at 2089e502:** the file and line of each census row and port-requirement caller (grep), `callOut` and the guard evidence's reads of `KeeperOwner` and `LandKeeper`. **Assumptions, not verified on the real types:** A1 (PR 2's merge condition), the label assigned to each census row (by reading the site, not running it), that the extension default for `unownedExecutor` works on a `TurnActor` (P11 is a plain actor), and that nothing in the real call sites depends on the wrapper's closure being non-escaping beyond what P1b shows.
