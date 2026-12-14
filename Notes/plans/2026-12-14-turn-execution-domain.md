# A turn execution domain: actors that share one executor, with in-step calls declared (#1533)

Rev 3: **narrowed to the live domain.** The maintainer said replay will be redesigned later and is out of scope for now, so the replay mechanics (the journal, how a failure replays, a headless keeper's gate and full answer, the requester's replay identity, the `machine` member's replay role) moved to §5, "Input to #612", which states each open question and stops. What stays is the live contract: one executor, guarded calls between the members, `tell` and `ask` with plain-data comparable requests, one refusal route that ends the land. History: rev 0 and 1 answered Review and a Codex track on the probes; rev 2 (82b07ee1a) was NOT GO from a second Codex track; rev 3 answers its live points and Review's, each live point probed on the toy on 6.4.3 before the text changed. Base: main 2089e502. Plan and probes only: no `Sources/` change. Probes ran on `swift:6.4.3-noble` (Swift 6.4.3, x86_64 Linux, debug), in the pinned Linux dev container. P5 (the issue's per-call overhead measurement, release build) is not run; it is a named follow-up for a measurement brief.

## 1. The problem, and what the probes add

A land's keeper, its turn core and its transport adapter run on one serial executor (`LandExecutorHost`, `LiveLandTurns.swift:75`), and code crosses between them with `assumeIsolated`. `SwiftStateTurns` has no notion of it. The issue (#1533) lists six places that depend on the shared executor; §6 maps each to a site and a call kind. This change gives the three actors one executor and one place to declare and guard the calls between them.

What the probes settled (all on the toy, Swift 6.4.3, region isolation included: probes run at `-emit-sil` or as full compiles, never `-typecheck` alone):

- **P1, P1b** A call from one member to another inside a step compiles with no `@unchecked`, no `nonisolated(unsafe)` and no `unowned(unsafe)`. P1b reproduces why the first attempt did not, case by case: (A) the domain's `assumeIsolated` closure captures the non-`Sendable` handle (`sending 'self' risks causing data races`) and a plain body (`sending 'body'`); (B) a plain body alone fails the same way; (C) a `@Sendable` body that touches the caller's isolated state fails; (C0) a `@Sendable` body over an immutable `Sendable` value passes. Actors are `Sendable`, so capturing one is fine. The constraint is wanted: what crosses is values.
- **P2** At `-emit-sil`: a synchronous call from nonisolated code (CASE1), a handle sent into a task (CASE2, CASE2b), a handle sent and then reused (CASE2c) and a handle read from nonisolated code (CASE3) all fail; the control (CASE0) compiles. A handle leaves a member only by a deliberate `sending` result (`Near.handoff`).
- **P3** Re-entry is refused before the callback's body runs and ends the land (§3 rule 6): a `failure` entry, the owner's gate closes, every later call fails at once. The same B called twice in one step, in a land with no refusal, is not re-entry. A handle made in one domain and used by a member of another, and a `Near` made across domains, are refused by the domain check.
- **P7** The chain keeper entry (its step) then a call back out to the adapter passes; the recursive entry and a callback into a member in its own step are refused, each ending its own land.
- **P8** Machine code is synchronous value-type code with no isolated parameter, so it calls through a `Port`, a `Sendable` value, which checks the executor at run time in one place. The port takes the same typed operation and runs the same checks as `Near.ask` (§2 table); a callee of another domain is refused at construction by the port's name; a refusal swallowed inside a callee's body still fails the call and records no success. Off the domain's executor it traps (`Incorrect actor executor assumption`, P11's `.out`; a Linux 6.4.3 message).
- **P11** `unownedExecutor` forms: forwarded works; an extension-only default **works**; omitted and wrong-executor both trap at the first `assumeIsolated`.
- **P12** The chain that runs in the background starts at a flow worker: worker, adapter act, keeper entry, ask the adapter. If the worker's act on the adapter is a plain `enter` (rev 1.2's census), the adapter is "in its step" and the keeper's call back is refused: **an ordinary background sync would end the land.** As a guarded `segment` access (refuses a busy target, marks nothing) the chain passes. Negatives next to it: the machine (the keeper) using `segment` is refused (an unrecorded effect), and a callee's body using `segment` on a third member is refused (the leaf rule).
- **P13** (1) With the closure form of an `ask` the request and the call can differ (the toy records `includeSync=true` while the callee ran `false`); a typed operation, where the request value is the thing the callee performs, closes it. Two operations with the same description are told apart by operation id and target (`opA@Adapter`, `opB@Adapter`). The machine may not `enter` another member. (2) A callee's body that calls an idle third member would record an inner entry before the outer one; with the leaf rule on, the call is refused.
- **P15** The refusal contexts: in the machine's step the owner sees `machineInStep` and the toy owner closes the gate and posts nothing; outside the machine's step it closes the gate and posts once (§3 rule 6). With no member running, an outside caller reaches a member through an `await`, which is a hop and refuses nothing.
- **P16** The live requester identity: the weak object identity (today's `KeeperBoundRequester`) lets another instance bind after the first is released, and refuses a second instance while the first is bound; a persistent logical name never frees and admits an impostor under a reused name. Detach rebinds nothing; attach clears the binding and bumps the generation.
- **Not reproduced:** the host's Swift 6.3.3 `swiftc` exited 132 compiling P1 after a clean `-typecheck`; I did not look further. 6.4.3 compiled and ran it, and the pinned toolchain is the gate.

The replay-side probes (P4, P9, P10, P14) stay in the folder as **evidence for #612**, not as gates of this plan (§5).

**Not probed with the real types** (§8): the integration with the real `TurnActor` and `TurnCore` (A1, a condition of PR 2), and the refusal hook against the keeper's real guards (A10, a condition of PR 3).

## 2. The API sketch (the live contract)

The names are provisional. The probes use a toy with this shape; §8 says what the real one must prove again.

```swift
/// One serial executor, owned by the domain; also the domain's bookkeeping (isolated state).
public actor TurnDomain { /* stepping and calling sets, the land's failure, the refusal owner */ }

/// A member runs on its domain's executor. The conformance's extension supplies `unownedExecutor`
/// (P11), so omitting it is impossible; declaring another one in the actor is what a lint refuses.
public protocol DomainMember: Actor { nonisolated var domain: TurnDomain { get } }

/// A typed operation: the request IS the operation, so the recorded request can't differ from what
/// the callee performs (P13). `id` names the operation (not a type name); the callee is the logical
/// target; the fields are plain data and compare structurally (Equatable).
public protocol DomainOp: Sendable, Equatable {
    associatedtype Callee: DomainMember
    associatedtype Answer: Sendable            // plain data
    static var id: String { get }
    func perform(on callee: isolated Callee) -> Answer
}

/// The static layer: actor-method code (the adapter, the keeper's actor methods). Not `Sendable`.
public struct Near<B: DomainMember> {
    init(_ target: B, from caller: isolated some DomainMember) throws
    static func handoff(_ target: B, from: isolated some DomainMember) throws -> sending Near<B>
    func tell<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) throws where Op.Callee == B, Op.Answer == Void
    func ask<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) throws -> Op.Answer where Op.Callee == B
    func enter<R: Sendable>(from: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R) throws -> R    // a keeper entry
    func segment<R: Sendable>(from: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R) throws -> R  // guarded access
}

/// The dynamic layer: machine code (synchronous, value-type, no isolation of its own).
public struct Port<B: DomainMember>: Sendable {
    init(domain: TurnDomain, name: String, callee: B?, holder: some DomainMember) throws   // same-domain check
    func tell<Op: DomainOp>(_ op: Op) throws where Op.Callee == B, Op.Answer == Void
    func ask<Op: DomainOp>(_ op: Op) throws -> Op.Answer where Op.Callee == B
}

/// What a land's owner (the keeper) installs, once. The domain reports; the owner decides.
public protocol DomainRefusalOwner: Sendable { func refused(_ report: DomainRefusal) }
public struct DomainRefusal: Sendable { let reason: String; let machineInStep: Bool }
```

**The same checks in `Near` and `Port`** (Review asked for the line-by-line diff; P8 and P13 run each row). The shared checks live in one domain function both call:

| Check, in order | `Near.tell/ask` | `Port.tell/ask` | `Near.enter` | `Near.segment` |
|---|---|---|---|---|
| Land alive (else `landEnded`) | each call | each call | each call | each call |
| Same domain | each call | at construction (`foreignCallee(port:)`) | each call | each call |
| Callee has an instance | always | `noCallee` if nil | always | always |
| Target not busy (not stepping, not calling) | yes | yes | yes | yes |
| Caller not a callee's body (leaf rule) | yes | yes (the holder) | yes | yes |
| Caller is not the machine | n/a (the machine's calls) | n/a (the holder is the machine) | **refused if it is** | **refused if it is** |
| Marks the target | `calling` during the body | `calling` during the body | `stepping` during the body | nothing |
| Land alive again after the body | yes | yes | yes | yes |
| Records the call | yes (one entry) | yes (one entry) | no | no |

**What a segment body may call next.** A segment is guarded access to a member's own work from a worker or from another member's segment. Its body runs as the target member and may call: `enter` (into the machine, which is the chain worker, adapter act, keeper entry, ask the adapter of P12) and `segment` on another member. It may not `tell` or `ask` (those are the machine's calls; PR 2 refuses them from a non-machine caller; the toy does not, so that is an assumption, §8 A12), and it cannot mark a step: the domain marks `stepping`, from the core's own step entry or from `enter`, and member code that touches the set is what a lint refuses (§8 A4). A segment on a busy target, a segment from the machine, and a segment from a callee's body are refused (P12, P13).

**The route from a real step to a call.** A machine step is synchronous value-type code run inside the keeper actor's isolated method; it reaches the world through one door, `callOut` (`LandKeeper.swift:5638`): its closure is where a port call is made, after the step's staged outputs flush, with a re-entry sentinel around it. The domain's call goes there: the closure calls the machine's `Port` (P8). Actor-method code (the adapter's entries, the keeper's `forwardSync`) uses `Near`. Wrapping `TurnActor.send` alone would miss queries, stale inputs, abandonment and mail (`TurnCore.swift:676–749`), so the stepping mark is set wherever the core marks `isStepping`, not at the actor's entry.

How the three adopters join (construction time; §10):

- **`LandKeeper`**: owns `let domain: TurnDomain` in place of `executorHost: LandExecutorHost`; `unownedExecutor` returns `domain.unownedExecutor`.
- **`LiveLandTurns`**: `LandExecutorSource.host(...)` becomes `.domain(TurnDomain)`. `forwardSync` (`KeeperOwner.swift:790`) becomes the domain's entry for the keeper's own core.
- **`TransportAdapter`**: takes the domain at init (today `keeper.unownedExecutor`, `TransportAdapter.swift:164`). The keeper-instance witness stays (`runsSyncPhaseInTurn(of:)`, §6): the domain's identity test is `adapter.domain === keeper.domain`, and the witness still says which keeper this adapter is attached to.

**What enforces "no undeclared synchronous call".** The types alone do not: `assumeIsolated` and a nonisolated port requirement bypass them. Enforcement is a lint in the SwiftSyntax turn rules (PR 2): `assumeIsolated` outside the domain's own files and an explicit allowlist of the bridge sites kept until PR 4 (§10), a declaration of `unownedExecutor` in a member actor, member code that touches the stepping or calling sets, and a nonisolated requirement of a port protocol not marked as an out-of-domain call, are errors.

## 3. The rules, as probed

1. **Members are on the domain's executor** through the conformance's extension (P11). A member of another domain is refused by the same-domain check (P3, P8) before any body runs. The domain is a value (one per land), so this is a run-time refusal, not a compile error.
2. **A call out of the machine's step is a declared kind** (§4): `tell` or `ask`, with a typed operation. No unlabeled synchronous call.
3. **A call into the machine is a keeper entry** (`enter`): it runs as the target's step, so it is refused while the target is in its step or in a call. The machine itself may not `enter` or `segment` (P12, P13).
4. **What "busy" means.** Two sets, both on the domain: `stepping` (a member's machine step runs) and `calling` (a callee's body, run for another member's call, is on the stack). A call is refused when its target is in either. A member in its *segment* is in neither, so a worker's act must be a guarded `segment` access, not an `enter` (P12). The core's other states stay the core's: the read borrow (`isReading`), the segment (`isInSegment`) and the collaborator's refusals (`TransportAdapter.swift:4592–4610`) are consulted before the domain call (assumption, §8 A5).
5. **A callee's body is a leaf**, enforced (P13): a call made from inside another call's body is refused. This matches how the in-step bodies are written today: they get what they need as arguments (`admitJoiningSessionInStep` takes `recordsSyncStream:`, so the adapter does not call the keeper) rather than reading the keeper from inside.
6. **A refused call ends the land through one route** (Q1, decided by the maintainer: (b); `fatalError` only where no land exists). The domain has one `refuse` path for every refusal (a re-entry, a leaf violation, an undeclared `enter` or `segment` from the machine): it marks the land ended so every later call fails at once, does not record the answer of a call whose body saw a refusal (P3, P8), and calls the **owner's hook** with the reason and the context (`machineInStep`). The domain does not decide what to do about it; the owner does, and the live routes differ by context (read in `KeeperOwner.swift:49–68`, `LandKeeper.swift:2762–2790, 5638–5665`):

   | Context | Today's route | What the owner's hook must do |
   |---|---|---|
   | The machine is in its step (`core.isStepping`, or a body runs on the sentinel) | `refusesDuringStep` counts the refusal on the sentinel and closes the gate; `callOut` sees the count move and ends the land through `applyReentryFailure`. **No post**: the step fails on the sentinel's cause, and a post would give it a second consumer at the next boundary (`LandKeeper.swift:2775–2777`, #1335 F5-0) | count once, close the gate, post nothing |
   | Outside the machine's step (an adapter decided: `refuseNestedQuery`) | `notePendingFailure` and `submitLandFailure`: the post wakes a keeper with no step due; the gate closes | count once, close the gate, post the failure and wake |
   | No member running | an outside caller reaches a member by `await`, a hop, not a refusal | nothing |

   P15 shows the toy owner receiving each context and doing the right one. The real hook must keep that distinction (A10, a condition of PR 3), and the domain's guard replaces `refusesDuringStep`'s count, so the two must not both count.
7. **The requester's live identity is the object, held weakly, as today** (P16). `KeeperBoundRequester.object` is a weak reference compared by identity; the domain adds no identity of its own. A released requester frees the slot (another can bind), a second instance is refused while the first lives, and nothing is stored as a bare `ObjectIdentifier` (an address can be reused after release; a weak reference cannot be: reasoning, not run). Attach clears the bound requester and rebinds (`syncBinding.rebind()`); detach rebinds nothing, as today. A persistent logical name is rejected for the live keeper: it never frees, and admits another instance under a reused name. Names belong to replay (§5).

## 4. Call kinds

A call out of the machine's step is one of two kinds, decided by the maintainer on #1533 (names mine):

| Kind | Used for |
|---|---|
| **`tell`** | frames and events handed out; notes the keeper makes of consumed inputs; a failure signal; no answer |
| **`ask`** | a request with an answer the step uses; the callee may change: a "joins awaiting sync" flag, admit and retire (which change the adapter's sessions), `runSyncPhaseInTurn`, `runSettlePhaseInTurn` |

`tell` and `ask` after Akka: the second kind must not suggest "no side effects", and four census rows change the callee. **Both kinds take a typed operation with a plain-data, comparable request** (P13): an operation id (not a type name), the callee's logical name, and fields that compare structurally; an `ask`'s answer is plain data too. That is a requirement on the types, not on the domain: today's results do not all qualify. `SyncStreamDraft` holds `@Sendable make` closures (`LandKeeperTransport.swift:255–268`), which are not plain data, so a data-only form of what the keeper numbers and records is a prerequisite for those calls to become `ask`s (PR 2b, §10). The sync and settle calls' answers carry more than drafts: `InTurnSyncOutput` has `result`, `keepsEvents`, the sync-stream entries and `settle` (`LandKeeperTransport.swift:273–281`), and the keeper's follow-up work depends on `keepsEvents` and `settle` (`LandKeeper.swift:5985–5999`); the request is `includeSync`, the events, the recording descriptor and, for settle, the `InTurnSettle` value. The keeper's `state` argument is not part of the request.

`runSyncPhaseInTurn` enqueues frames on the adapter and returns drafts the keeper numbers in the same turn: one `ask`. Splitting it would open a gap between the effect and its answer, which the shared segment exists to remove.

**A call into the machine** (the adapter into the keeper) is a **keeper entry**: it runs as the keeper's step, is refused while the keeper is busy, and when it changes the keeper it is the keeper's input (`syncTurnNow`, `submitSyncStream`, `refuseNestedQuery`, a join, a leave). `syncTurnTicket` is one: it enters a query step, asks the witness through `callOut`, and `bindSyncRequester` can set the bound requester, call `syncBinding.rebind()` and bind the entry notice sink (`KeeperOwner.swift:91–100`, `KeeperMachine.swift:1849–1860`, `LandKeeper.swift:5732–5745`). A call that only reads the keeper (`recordsSyncStream`, `entryRead`) is a read-only entry, and its body must be pure (a read-only view, A3, §8); an `ask`'s body is not pure.

## 5. Input to #612 (open questions; not this plan's gate)

Replay is out of scope here. The domain gives #612 a place to hook, because every call out of the machine is declared and has a comparable request; the mechanics are #612's. The questions this plan found and stops at, with the toy records in the probe folder (P4, P9, P10, P14: evidence, not gates):

- **The journal**: its form, keyed how (P4's toy keys by label in call order), whether a call's request is compared and its body never run, the exhaustion check, and what a `failure` entry replays as (the toy ends the land at the same call).
- **A headless keeper**: it has no adapter, so a port needs a logical name and no callee (P9). The keeper's eligibility checks read physical facts today (`attachedTransport != nil`, `holdsLivePort`, identity, `mode == .live`: `KeeperMachine.swift:2380–2447`, `KeeperTurnSide.swift:344–364`), so a headless keeper would skip calls a journal holds; P14's toy shows a logical gate (stored from a journaled witness answer) replaying the full answer through the same machine code. The real checks are #612's to change.
- **The requester's replay identity**: a logical name for a headless keeper, and how the binding change replays from it (live identity is §3 rule 7).
- **The `machine` member** and its replay role: the live domain declares it only to refuse `enter` and `segment` from it.
- **Environment reads in a step** that are not calls to a member: the join's cancel callback (`KeeperJoinTypes.swift:44`, `callerCancelled`) is read in the keeper's step from outside the domain; whether today's recorder records it is not probed.
- **The step ordinal** and the journal's on-disk form.

## 6. P6: the migration census (main 2089e502)

`assumeIsolated` appears on 45 lines of `Sources/`; 15 are comments, so there are **30 code sites**. Directions: A to K is the adapter into the keeper (a keeper entry, §4), K to A is the keeper into the adapter (a call out of the step), W is a flow worker into the adapter on the shared executor, K to C is the keeper into its own core.

| # | Site (the adapter-side method; `TransportAdapter.swift` rows cite the `assumeIsolated` line) | Dir | What it does | Target |
|---|---|---|---|---|
| 1 | `TransportAdapter.swift:4608` `refuseNestedQuery` | A to K | the adapter refuses a nested entry; the keeper counts a re-entry and ends the land | keeper entry (a land-failure input) |
| 2 | `TransportAdapter.swift:4653` `syncTurnTicket` | A to K | the keeper's sync ticket: a query step that asks the witness and can bind the requester | keeper entry (an input), §4 |
| 3 | `TransportAdapter.swift:4658` `syncTurnNow` | A to K | one sync-only keeper turn | keeper entry (input); settles Q3 |
| 4 | `TransportAdapter.swift:5348` `recordsSyncStream` | A to K | whether the keeper records | read of the keeper, not journaled |
| 5 | `TransportAdapter.swift:5379` `submitSyncStream` | A to K | legacy drafts submitted | keeper entry (input) |
| 6 | `TransportAdapter.swift:5530` `submitSyncStream` | A to K | clear draft submitted | keeper entry (input) |
| 7 | `TransportAdapter+LandKeeperTransport.swift:22` `admitJoiningSessionInStep` | K to A | issue table row 2: admission and clears, returned | ask |
| 8 | `TransportAdapter+LandKeeperTransport.swift:33` `retireSessionInStep` | K to A | issue table row 3: retirement and clear drafts | ask |
| 9 | `TransportAdapter+LandKeeperTransport.swift:42` `refusesStaleJoin` | K to A | the stale-join check | **no keeper call at 2089e502** (a grep finds the adapter's own implementation and the port requirement, no caller): not a call; an orphan port requirement (noted for #1333's rule); it can go, or wait for its caller |
| 10 | `TransportAdapter+LandKeeperTransport.swift:49` `noteJoinInputsConsumed` | K to A | the join inputs' results | tell |
| 11 | `TransportAdapter+LandKeeperTransport.swift:56` `hasJoinsAwaitingSync` | K to A | a flag read in the turn | ask |
| 12 | `TransportAdapter+LandKeeperTransport.swift:88` `runSyncPhaseInTurn` | K to A | issue table row 1: frames out, drafts back | ask |
| 13 | `TransportAdapter+LandKeeperTransport.swift:101` `runSettlePhaseInTurn` | K to A | issue table row 4: the settle turn | ask |
| 14–28 | `TransportAdapter+Flows.swift:45–118` (`AdapterAccess`, 15 acts, listed in the file) | W | the adapter's own state, entered from a link worker on the shared executor; `syncTurnTicket` and `syncTurnNow` continue into rows 2 and 3 | **guarded segment access** (`segment`: refuses a busy target, marks nothing), not `enter` (P12: as an `enter` the keeper's call back to the adapter ends the land); not in a keeper replay |
| 29 | `TransportAdapter+Flows.swift:630` | test | a probe for a nested entry | test hook; keeps `assumeIsolated` or moves to `enter` |
| 30 | `KeeperOwner.swift:790` `forwardSync` | K to C | the keeper's entries run on its own core | keeper-own entry (`enter`) |

**K to A calls that have no `assumeIsolated`** (the port's nonisolated requirements, `TransportAdapter+LandKeeperTransport.swift`; rev 0's census missed them). They share the executor by convention, not by an isolation check. The machine reaches most of them through `callOut` (`LandKeeper.swift:5638`), so each is a declared call there. Callers verified at 2089e502 by grep:

| Requirement | Callers | Target |
|---|---|---|
| `runsSyncPhaseInTurn(of:)` / `isAttached(to:)` (`:16`, `TransportAdapter.swift:169`) | `KeeperMachine.swift:2388, 2446`; `KeeperTurnSide.swift:357`; `LandKeeper.swift:280, 498, 1775, 7667` | ask (the answer picks the sync path the step takes). It keeps its keeper-instance meaning (which keeper this adapter is attached to); the domain adds identity (`adapter.domain === keeper.domain`) and does not replace it |
| `recordsInTurnSyncFolds` (`:65`) | `KeeperMachine.swift:2401`; `LandKeeper.swift:265, 928, 1753` | ask (it decides whether folds are recorded) |
| `noteInTurnSyncFold` (`:67`) | `LandKeeper.swift:6750` | tell |
| `noteInTurnJoinSyncTick` (`:71`) | `LandKeeper.swift:6708` | tell |
| `closeOutputs(for:)` (`:112`) | `KeeperModel.swift:448`; `KeeperMachine.swift:2417`; `LandKeeper.swift:5519` (Codex also cites `KeeperOwner.swift:55, 67`; not re-read) | failure `tell`, and the **re-entry exception**: a land failure closes the gate while the keeper is busy, so it must stay callable then (it is already nonisolated for that reason) |
| the async port calls (`sendEventToTransport`, `onLandDestroyed`, `landDidFail`, `waitForWriterDrainForInTurnSync`) | | hops, not synchronous: stay asynchronous |

Two more places where the keeper reads or hands over something from outside the domain, audited rather than skipped:

- **The entry-notice sink binding** (`LandKeeper.swift:5324`, `bindEntryNoticeSink`): at a binding change the keeper takes a stored reference from the adapter (`owner.entryNoticeSink`); the code's own comment says no host code runs. It is wiring, not an in-step call; outside the call kinds.
- **The join's cancel callback** (`KeeperJoinTypes.swift:44`, `callerCancelled`: `callerCancellation?.isSet`, `attemptEnded?()`): `@Sendable` closures from outside the domain, read inside the keeper's step. This is an environment read in a step; it is outside the call kinds (the callee is no member) and is an input to #612 (§5).

Issue table rows not at an `assumeIsolated`:

| Issue row | Site | Target |
|---|---|---|
| Registration's entry read (B2 row A9) | `TransportAdapter+Flows.swift:383–398`: `await keeper.entryRead(for:)` (against `LandKeeper.swift:1309`), then `await holds.at(.registrationAfterKeeperRead)`, then `worker.interimAct { registerCheck }` | read of the keeper (§4), not journaled. **Registration is not one segment today**: the read and the check are separated by two `await`s, and the hold can suspend in a test. What this change removes is the `await` on the keeper's read (it becomes a synchronous read with no hop); the test hold stays a gap, and the generation and notice-ticket checks (`noticeTicket`, taken before the read) stay as the guard for it. A9's "read and bind in one segment" is not delivered by this change. |
| `isStepping` refusal | `TurnCore.swift:137–142`; adapter side `TransportAdapter.swift:4596` `refusesNestedCoreEntry` | the domain's stepping set answers "is this member in its step"; the adapter's check and the core's `isStepping` become one rule (Q1) |

Counts: 6 A to K, 7 K to A with `assumeIsolated` (rows 7, 8, 12, 13 are `ask`s that change the adapter; row 9 has no caller), 15 W, 1 test, 1 K to C, plus the 5 nonisolated K to A requirements above (2 `tell`s, 2 `ask`s, and the failure `tell`, through `callOut`), and 2 audited places outside the call kinds.

Rows 1 to 6 are keeper entries and rows 14 to 28 are segment accesses; Codex's citations for the A to K side (`KeeperOwner.swift:82–100, 693–719`; `TransportAdapter.swift:6907, 7362, 7653`; `TransportAdapter+Flows.swift:387, 453`) name the keeper-side entries those calls reach; I did not re-read them for this revision.

## 7. Questions

Decided by the maintainer on #1533: **Q1** a refused re-entry ends the land (§3 rule 6); **Q2** two call kinds, `tell` and `ask` (§4); replay is out of scope (§5). Open:

- **Q4** Order: PR 2 (the primitive, no adopter) can merge after #546 B3-3d PR 1c as the issue says; the adopter PRs are cut after the adapter move (#1531), because the census changes size when it lands.
- **Q5** Whether a domain call made outside a step or a segment is refused (the `isolated` parameter says only "on a member's executor"). Recommendation: refuse in debug and assert in release only if P5 says it is free.

## 8. What the real API must prove again

The probes use a toy `DomainHost` actor and plain actors, not `TurnActor`/`TurnCore`. Marked **assumption** until the PR named runs its test:

- **A1** The route in §2: a concrete `TurnActor` with the domain's executor, the `@inlinable` core step, a `PlainData` machine, a sync port through `callOut`, an isolated member, compiled at `-emit-sil`, with the core's `isStepping` and the domain's stepping set agreeing in every entry the core has (send, query, timer, completion, abandonment, mail). **Not probed. A condition of merging PR 2.**
- **A2** Release builds stay specialized. The canary (`TurnsUnspecializedCanary.swift`) is negative only; PR 2 adds a positive specialized check on `LiveLandTurns`, and checks that the domain API used in the core's step path is `@inlinable`/`@usableFromInline` where `TurnActor.swift:12–16` requires it.
- **A3** A read-only entry's purity is enforceable with a read-only view.
- **A4** The lint (§2) catches the bypasses: `assumeIsolated` outside the allowlist, an `unownedExecutor` declaration in a member, member code touching the sets, an unmarked nonisolated port requirement.
- **A5** The domain's refusal composes with the adapter's own matrix (`refusesNestedCoreEntry`) and with the core's read-borrow and segment rules.
- **A6** A plain-data, comparable form exists for every request and answer (§4): PR 2b.
- **A8** `-emit-sil` is what decides region-isolation claims: every probe that depends on one runs at `-emit-sil` or as a full compile.
- **A10** The refusal route against the keeper's real guards: a refusal made inside a step and one made outside any step each reach the real owner hook; the gate closes once and the land fails once, with no double count against `refusesDuringStep`'s record; a post is made only outside the step. **A condition of merging PR 3**, with mutants (§10).
- **A11** The P11 trap text is Linux Swift 6.4.3's; macOS and Windows differ in wording, not in the trap.
- **A12** `tell` and `ask` are refused from a non-machine caller, and a segment body can only `enter` and `segment` (§2). The toy does not enforce it.

## 9. Follow-ups, named

- **P5 (the issue's per-call overhead measurement, not run; P6 is the census):** the overhead of `tell`/`ask` vs. today's `assumeIsolated`, release build on the measurement host, 6.4.3, the same-toolchain rule of CLAUDE.md. The toy's per-call work (two array appends, a few identity compares) is not the real cost. Not a merge gate (flow rules: a host A/B never gates a merge).
- A solutions entry if PR 2 teaches something (the P1 region-isolation trap is a candidate: `assumeIsolated` closures that capture non-`Sendable` caller state fail region isolation; make the body `@Sendable`).

## 10. Pull requests

Each is one PR with its tests. The sequence below is the one place that says what moves where.

- **PR 1 (this)**: the plan and probes. "Part of #1533".
- **PR 2**: `TurnDomain`, `DomainMember`, `DomainOp`, `Near` (`tell`, `ask`, `enter`, `segment`) and `Port` in `SwiftStateTurns`, the refusal-owner protocol, and the lint with an allowlist of the bridge sites that keep `assumeIsolated` until PR 4. The toy's tests ported to the real types (P1 to P3, P7, P8, P12, P13, P15 as `@Test`s), with mutants: re-entry check removed, leaf check removed, same-domain check removed, machine allowed to `enter` or `segment`, the post-body liveness check removed, `Port` and `Near` check lists diverging. No adopter. **Merge condition: A1** (the integration test with the real `TurnActor`, `TurnCore` and a `PlainData` machine is in PR 2).
- **PR 2b** (before PR 4; a #612 prerequisite too): a data-only, comparable form of the requests and answers: `SyncStreamDraft` without closures, `InTurnSyncOutput`'s `settle`, the recording descriptor, the events. It changes no behavior.
- **PR 3**: `LandKeeper` and `LiveLandTurns` join the domain; `LandExecutorHost` goes; census row 30 (`forwardSync`) moves; the owner hook is installed (§3 rule 6). The adapter is not touched. **PR 3 must not change a live keeper's eligibility or requester binding**: the gates, the weak requester and attach/detach rebinding stay as today, so a live keeper behaves as before and a reevaluation keeper (no transport attached) still makes no port call. **Merge condition A10**: a refusal inside a step and one outside any step each reach the real hook, the gate closes once and the land fails once, with mutants that drop the gate close, let both paths count, and post inside the step.
- **PR 4**: the adapter becomes a `DomainMember`; rows 1 to 29 and the five nonisolated requirements move (rows 7 to 13 become `Port` calls; rows 14 to 28 become `segment`; rows 1 to 6 become `enter`); `AdapterKeeperPort`'s `unownedExecutor` becomes `domain`; the allowlist empties. **The PR 3 to PR 4 bridge**: `Port<B: DomainMember>` needs a `DomainMember` callee, which the unmigrated adapter is not until PR 4, so until then every keeper-to-adapter call stays a port-protocol requirement with its `assumeIsolated`, which the lint allowlists, and the compatibility boundary is executor identity: after PR 3 the keeper's `unownedExecutor` is the domain's, the same `UnownedSerialExecutor` value the executor host gave before, so the unmigrated adapter's `keeper.unownedExecutor` and `assumeIsolated` keep working.

PR 3 and PR 4 are separate because PR 4 touches the adapter-side sites and needs its own review; PR 2 is separate because it has no adopter and can merge early. The recorder and replay seam is #612's, not a PR here.

## Probes

All ran against `2089e502` + this branch, `swiftc -swift-version 6` in the pinned Linux dev container (Swift 6.4.3, x86_64 Linux, debug); each `.out` records the output. The marked probes are full compiles rerun by CI (`scripts/rerun-plan-probes.sh`, checked here in the same container: 12 passed). P1b, P2 and P11 are run per case with flags, include expected compile failures or traps, and carry no marker, so CI does not rerun them. The prelude (the toy domain) is the same text in every probe except P1b and P16: diff them. `-typecheck` is never used for a region-isolation claim. The toy's `exchange` is the `ask` kind and its `output` is `tell`; the probe files keep the toy names where an operation id is not needed.

**Live probes (this plan's gate):**
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1-near-call.swift`: two members call each other in a step; compiles clean, no unsafe annotation.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1b-capture-rules.swift`: which `assumeIsolated` captures Swift 6 accepts.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P2-no-outside-reference.swift`: must-not-compile at `-emit-sil`: CASE1, CASE2, CASE2b, CASE2c and CASE3 fail; CASE0 compiles.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P3-reentry.swift`: a re-entry ends the land; sibling calls pass; foreign handles are refused.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P7-chain.swift`: the chain from a keeper entry passes; recursion and a callback into a stepping member are refused.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P8-machine-port.swift`: a synchronous machine calls through a `Port` with the same typed operation and checks as `Near`; a foreign callee is refused at construction; a swallowed refusal still fails the call.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P11-executor-forms.swift`: forwarded and extension-only work; omitted and wrong-executor trap.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P12-worker-chain.swift`: the worker chain with segment access passes, with `enter` it ends the land; the machine and a callee body using `segment` are refused.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P13-typed-op-and-leaf.swift`: typed operations vs the closure form; operation id and target; the machine may not `enter`; the leaf rule.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P15-refusal-contexts.swift`: the owner receives the context: in the machine's step (gate, no post), outside it (gate and post), idle (no refusal).
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P16-requester-identity.swift`: weak object identity vs a persistent name; attach and detach.

**Evidence for #612 (not gates):** `P4-output-vs-read.swift` (a toy journal: served, compared, extra, omitted, reordered, short, exhausted), `P9-headless-replay.swift` (a port with no callee), `P10-exchange-request.swift` (the request compared), `P14-logical-binding.swift` (a physical gate vs a logical gate on a headless replay), all in the same folder.

P5 (per-call overhead): not run (§9). P6 (the census): from `grep -rn assumeIsolated Sources`, a grep of each port requirement's callers, and reading each site at 2089e502 (30 code sites by hand).

**Verified by a probe, on the toy:** §1's bullets and §3 rules 1 to 7 as behaviors of the toy domain (rule 7 for the identity choice only). **Verified by reading the real code at 2089e502:** the file and line of each census row and port-requirement caller (grep), `callOut`'s sentinel, the refusal routes in the table, `syncTurnTicket`'s query and binding, the weak requester, the eligibility checks and the `InTurnSyncOutput` fields; Review verified the core's `fatalError` and the keeper's interception. **Assumptions, not verified on the real types:** §8 A1 to A12, the call kind assigned to each census row, that the 15 worker rows are not part of any replay, and that the owner hook can do what `refusesDuringStep` and the sentinel do together.
