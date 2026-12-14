# A turn execution domain: actors that share one executor, with in-step calls declared (#1533)

Rev 2 (rev 1.2 at 748ccda2c was NOT GO from the Codex delta: 4 must, 4 should, 5 nit; each point below was probed on 6.4.3 before the text changed; the maintainer's Q1 and Q2 decisions stand). Rev 1.2 (the maintainer decided Q1 (a refused re-entry ends that land, §3 rule 6) and Q2 (two call kinds, `tell` and `ask`, §4); a rev 1.1 GO from Review, 2 nits folded in). Rev 1.1 (rev 0 NOT GO from Review: 2 must, 3 should, folded in rev 1; rev 0 Codex track, read-only: 8 must, 5 should, 5 nit, folded in here). Base: main 2089e502. Plan and probes only: no `Sources/` change. Probes ran on `swift:6.4.3-noble` (Swift 6.4.3, x86_64 Linux, debug), in the pinned Linux dev container. P5 (per-call overhead, release) is not run; it is a named follow-up for a measurement brief (§9).

## 1. The problem, and what the probes add

A land's keeper, its turn core and its transport adapter run on one serial executor (`LandExecutorHost`, `LiveLandTurns.swift:75`), and code crosses between them with `assumeIsolated`. `SwiftStateTurns` has no notion of it. The issue (#1533) lists six places that depend on the shared executor; §6 maps each to a site and a call kind.

Codex's core point, which this revision adopts: **sharing an executor is not sharing a replay boundary.** A replayed keeper is headless; adapter activity stays out of keeper replay. The domain gives the three actors one executor and one place to declare and guard calls between them; what a call means for replay depends on which side of the replayed machine it is on (§4).

What the probes settled (all on 6.4.3, region isolation included: probes run at `-emit-sil` or as full compiles, never `-typecheck` alone):

- **P1, P1b** A call from one member to another inside a step compiles with no `@unchecked`, no `nonisolated(unsafe)` and no `unowned(unsafe)`. The first attempt did not. P1b reproduces why, case by case: (A) the domain's `assumeIsolated` closure captures the non-`Sendable` handle (`sending 'self' risks causing data races`) and a plain body (`sending 'body'`); (B) a plain body alone fails the same way; (C) a `@Sendable` body that touches the caller's isolated state fails (`actor-isolated property 'local' can not be mutated from a nonisolated context`); (C0) a `@Sendable` body over an immutable `Sendable` value passes. Actors are `Sendable`, so capturing one (`let me = self` in P3) is fine; what fails is capturing the non-`Sendable` handle or the caller's state. The constraint is wanted: what crosses is values.
- **P2** At `-emit-sil`: a synchronous call from nonisolated code (CASE1) fails; a handle sent into a task (CASE2, CASE2b) fails, and so does a handle sent into a task and then reused in the sending isolation (CASE2c); a handle kept in a member and read from nonisolated code (CASE3) fails; the control (CASE0) compiles. Codex expected CASE2b (a detached transfer, then an awaited use) to emit cleanly; it does not: `sending 'near' risks causing data races`. Rev 0 had the opposite error, from `-typecheck`. A handle can leave a member only by a deliberate `sending` result, `Near.handoff` (P3).
- **P3** Re-entry is refused before the callback's body runs, and the refusal ends the land (Q1): the domain records a `failure` entry, runs the owner's effects (the owner's gate closes), and every later call fails at once (`a later call: A saw: land ended`). The sibling case (the same B twice in one A step) runs in a fresh land and passes. A handle made in one domain and used by a member of another is refused by the per-call domain check; so is making one across domains.
- **P4** A toy `read` (an `ask`) is served from the journal and its body never runs; a toy `output` (a `tell`) is compared and its body never runs. A replay with an extra call, an omitted call, a reordered call or a step that stops early fails at the first difference, naming both the call made and the journal's entry; the exhaustion check (`finish`) names the next entry never made.
- **P7** Started inside the keeper's own entry, the chain keeper step, call back out to the adapter passes, and the recursive entry is refused; each scenario runs in its own land, and a refusal closes the owner's gate and journals a `failure` entry, not a successful answer. A callback into a member in its own step (the adapter's own step entering the keeper) is refused too.
- **P12** The chain that actually runs in the background starts at a flow worker: worker, adapter act, keeper entry, ask the adapter. If the worker's adapter act is a plain `enter` (rev 1.2's census for the 15 `AdapterAccess` rows), the adapter is "in its step" and the keeper's call back is refused: **an ordinary background sync would end the land.** If the act is a guarded segment access (refuses a busy target, marks nothing), the chain passes. The census now says segment access (§6).
- **P8** Machine code is synchronous value-type code with no isolated parameter, so it cannot use `Near`'s static form. It calls a `Port`, a `Sendable` value, which checks the executor at run time in one place; it compiles clean, and called off the domain's executor it traps with `Incorrect actor executor assumption` (the `.out` of P11 holds that run, a Linux 6.4.3 message). A `Port` is made by a checked construction: a callee of another domain is refused when the port is made, by name (`foreign callee: no Near: target is in another domain`), not by a trap at the first call.
- **P9** A headless (replay) keeper whose port has no callee replays the same machine code from the journal, with no live/replay branch in the machine; a live run with no callee fails by name. This holds for a machine that calls without a gate; the real keeper gates its calls (P14).
- **P10** A call that has effects on the callee and returns a value (the toy's `exchange`, the `ask` kind of §4) journals the request and the answer and compares the request on replay: a wrong `includeSync` stops at that call. The toy's `read` is an `ask` with no request beyond its label; its `output` is a `tell`.
- **P11** `unownedExecutor` forms: forwarded works; an extension-only default **works** (the extension supplies the executor, which rev 0 said it would not); omitted and wrong-executor both trap at the first `assumeIsolated` with `Incorrect actor executor assumption; expected '<type>' executor`.
- **P13** (1) With the closure form of an `ask`, the journaled request can differ from what the callee receives: live journals `includeSync=true` while the callee ran `false`, and the replay of a step that asks for `true` replays clean. A typed operation (the request value is the thing the callee performs) closes it: a different operation fails at the call. The replayed machine may not `enter` another member (`enter` is not journaled): it is refused and ends the land. (2) A callee's body that calls an idle third member journals the inner entry before the outer one; replay never runs bodies, so the replay fails at the first call. With the leaf rule on, the call is refused and the land ends.
- **P14** The keeper gates its port calls on physical facts (a transport is attached, `mode == .live`). A headless replay keeper with a physical gate skips the calls, and the journal's calls are never made (`1 journaled call(s) never made`). The same machine code with a **logical gate**, the binding stored from the journaled witness answer, makes them: the answer's `keepsEvents` drives the same follow-up work, and `finish` passes. The answer journaled is the full one (result, `keepsEvents`, settle), not only drafts.
- **Not reproduced:** the host's Swift 6.3.3 `swiftc` exited 132 compiling P1 after a clean `-typecheck`; I did not look further. 6.4.3 compiled and ran it, and the pinned toolchain is the gate.

**Not probed, and marked so wherever it matters (§8):** the integration with the real `TurnActor` and `TurnCore` (MF6's SIL probe: concrete `TurnActor`, the `@inlinable` core step, a `PlainData` machine, the sync port, an isolated adapter). It needs the package built with the real macros; it is PR 2's first test, and §2 states the route it has to prove.

## 2. The API sketch

The names are provisional. The probes use a toy with this shape; §8 says what the real one must prove again.

```swift
/// One serial executor, owned by the domain; also the domain's bookkeeping (isolated state).
public actor TurnDomain { /* stepping and calling sets, the recorder/replayer seam, mode */ }

/// A member runs on its domain's executor. The conformance's extension supplies `unownedExecutor`
/// (P11: an extension-only default works), so omitting it is impossible; declaring another one in the
/// actor is what a lint refuses (P11: a wrong executor traps at the first `assumeIsolated`).
public protocol DomainMember: Actor { nonisolated var domain: TurnDomain { get } }

/// The static layer: actor-method code (the adapter, the keeper's actor methods). The caller is an
/// `isolated` parameter, so outside code can only reach it through an `await` hop; not `Sendable`.
public struct Near<B: DomainMember> {
    init(_ target: B, from caller: isolated some DomainMember) throws        // same-domain check
    static func handoff(_ target: B, from: isolated some DomainMember) throws -> sending Near<B>
    /// tell: hand something out; no answer. Replay compares the request and does not run the body.
    /// All three below take a typed operation, not a closure with a separate request (P13): the
    /// journaled request is the value the callee performs.
    func tell<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) throws where Op.Callee == B, Op.Answer == Void
    /// ask: a request with an answer the step uses; the callee may change. Replay compares the request,
    /// supplies the recorded answer, and does not run the body.
    func ask<Op: DomainOp>(_ op: Op, from: isolated some DomainMember) throws -> Op.Answer where Op.Callee == B   // Answer: Journalable & Sendable
    func enter<R: Sendable>(from: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R) throws -> R         // a keeper entry; refused from the replayed machine (P13)
    func segment<R: Sendable>(from: isolated some DomainMember, _ body: @Sendable (isolated B) throws -> R) throws -> R       // guarded access, marks nothing (P12)
}

/// The dynamic layer: machine code (synchronous, value-type, no isolation of its own). A `Sendable`
/// value with a logical name and an optional callee; the executor is checked at run time, in one place.
public struct Port<B: DomainMember>: Sendable { let name: String; let callee: B? /* nil when headless */; init(domain:name:callee:) throws /* same-domain check, P8 */ }

/// What a land's owner (the keeper) installs, once: the effects of a refused call the domain cannot know.
public protocol DomainRefusalOwner: Sendable { func refused(_ reason: some Sendable) }
```

**The route from a real step to a call (MF6).** A machine step is synchronous value-type code run inside the keeper actor's isolated method; it reaches the world through one door, `callOut` (`LandKeeper.swift:5638`): its closure is where a port call is made, after the step's staged outputs flush, with a re-entry sentinel around it. The domain's call goes there: `callOut` takes the call's declared kind, and the closure calls the machine's `Port` (the dynamic layer, P8). Actor-method code (the adapter's entries, the keeper's `forwardSync`) uses `Near` (the static layer). Both layers share one implementation of the checks and the journal. Wrapping `TurnActor.send` alone would miss queries, stale inputs, abandonment and mail (`TurnCore.swift:676–749`), so `inStep` marks the core's step wherever the core marks `isStepping`, not at the actor's entry. The real step keeps its `R: Sendable` bodies only where the toy does; whether the real result types fit is part of §8's A1.

How the three adopters would join (construction time; PR 3 and PR 4 below):

- **`LandKeeper`**: owns `let domain: TurnDomain` in place of `executorHost: LandExecutorHost`; `unownedExecutor` returns `domain.unownedExecutor`. `LandExecutorHost` goes once nothing names it.
- **`LiveLandTurns`**: `LandExecutorSource.host(...)` becomes `.domain(TurnDomain)`; the core is created with the keeper's domain, as it borrows the host today. `forwardSync` (`KeeperOwner.swift:790`) becomes the domain's entry for the keeper's own core.
- **`TransportAdapter`**: takes the domain at init (today `keeper.unownedExecutor`, `TransportAdapter.swift:164`). The keeper-instance witness stays (`runsSyncPhaseInTurn(of:)`, §6): the domain's identity test is `adapter.domain === keeper.domain`, but the witness still says which keeper this adapter is attached to. The adapter then refuses a keeper of another domain **at attach**, which today is only the trap inside the first `assumeIsolated`.

**What enforces "no undeclared synchronous call" (S5).** The types alone do not: `assumeIsolated` and a nonisolated port requirement bypass them. Enforcement is a lint in the SwiftSyntax turn rules (PR 2): `assumeIsolated` outside the domain's own files, a declaration of `unownedExecutor` in a member actor, and a nonisolated requirement of a port protocol that is not marked as an out-of-domain call, are errors. The `isolated` caller parameter says "on a member's executor", not "in a step or a segment": whether a call outside a step or segment is refused is open (§7, Q5); the toy does not refuse it.

## 3. The rules, as probed

1. **Members are on the domain's executor** through the conformance's extension (P11). A member of another domain is refused by the same-domain check on every call (P3), before any body runs. The domain is a value (one per land), so this is a run-time refusal, not a compile error.
2. **A call out of a step is a declared kind** (§4): no unlabeled synchronous call. The label is what a recorder and a replay driver key on.
3. **A call into the replayed machine is a keeper entry** (`enter`, §4): it runs as the target's step, so it is refused while the target is in its step or in a call.
4. **What "busy" means.** Two sets, both on the domain: `stepping` (a member's machine step runs) and `calling` (a callee's body, run for another member's call, is on the stack). A call is refused when its target is in either. A member in its *segment* (a flow worker's act on the adapter, the adapter between steps) is in neither, so a worker's act must be a **guarded segment access** (`segment`: refuses a busy target, marks nothing), not an `enter`: P12 shows that making it an `enter` puts the adapter in `stepping` and the keeper's call back ends the land on an ordinary sync. The core's other states stay the core's: the read borrow (`isReading`), the segment (`isInSegment`) and the collaborator's refusals (`TransportAdapter.swift:4592–4610`) are consulted before the domain call (assumption, §8 A5).
5. **A callee's body is a leaf**, and the domain enforces it (P13): a call made from inside another call's body is refused. Without the rule the inner call would journal its entry before the outer's, and a replay, which never runs bodies, could not consume it. This matches how the in-step bodies are written today: they get what they need as arguments (`admitJoiningSessionInStep` takes `recordsSyncStream:` so the adapter does not call the keeper) rather than reading the keeper from inside.
6. **A refused call ends the land through one route** (Q1, decided: (b)). The domain has one `refuse` path for every refusal (a re-entry, a leaf violation, an undeclared `enter` from the replayed machine): it records a terminal `failure` entry in the journal, calls the **owner's hook** (installed once by the keeper, `DomainRefusalOwner`), marks the land ended so every later call fails at once, and does not journal the answer of a call whose body saw a refusal (P3, P7, P12, P13). The hook is called by the domain itself, outside every member's guard, synchronously and without `await`, so a busy member cannot block it. What the hook does is the keeper's today (record the re-entry, close the output gate through `closeOutputs`, set the sentinel `callOut` reads, wake the owner by posting land-failure mail to the core's mailbox, which is nonisolated and needs no await); the core stays generic and knows only the protocol. Today two paths do this separately: the keeper's `refusesDuringStep` answers an adapter's call during a step with nil or `.skipped` and records it, and `callOut` ends the land when the sentinel's count changes after a port call (`LandKeeper.swift:5638`; `KeeperOwner.swift:49–68`). The domain's guard sits before both, so the hook must do what both do; that composition is not probed with the real types (§8 A10). On replay, reaching a journaled `failure` entry ends the land the same way. `fatalError` remains only where no land exists (a toy machine, a test domain); the toy throws as its stand-in.

## 4. Call kinds, from the replayed machine's side

The replayed machine is the keeper's turn core. The adapter is never replayed (a reevaluation keeper is headless), so a call is classified by what the replay driver must do with it:

**A call out of the replayed machine's step** (the keeper into the adapter, K to A) is one of two kinds, journaled and never run on replay. The maintainer decided on #1533 that there are two, not three; the names are mine to propose:

| Kind | Live | Replay | Used for |
|---|---|---|---|
| **`tell`** (an output) | runs; the request is journaled | not run; the request is compared | frames and events handed out; notes the keeper makes of consumed inputs; a failure signal |
| **`ask`** (a recorded read) | runs (the callee may change); the request and the answer are journaled | not run; the request is compared and the recorded answer is supplied | a value the step uses, whether or not asking changes the callee: a stale-join check, a "joins awaiting sync" flag, admit and retire (which change the adapter's sessions), `runSyncPhaseInTurn`, `runSettlePhaseInTurn` |

Why `tell` and `ask` (after Akka's `tell` and `ask`): the second kind must not suggest "no side effects". "Recorded read" does, and four of its rows change the callee; the callee is never replayed, so that change is not the replay's concern, only the answer is. If the maintainer prefers other names, the kinds do not change.

**Both kinds need a plain-data request that can be compared** (and `ask` a plain-data answer that can be journaled). That is a requirement on the types, not on the domain: today's results do not all qualify. `SyncStreamDraft` holds `@Sendable make` closures (`LandKeeperTransport.swift:255–268`), which can be neither journaled nor compared, so a data-only form of what the keeper numbers and records is a prerequisite (§8 A6, a #612 item and a PR before the adopters). P10 is the rule for the request: the comparison on replay is what makes a wrong `includeSync` or retire request fail instead of replaying clean.

`runSyncPhaseInTurn` enqueues frames on the adapter and returns drafts the keeper numbers in the same turn: one `ask`, whose answer is the draft data. Splitting it into a `tell` and an `ask` would open a gap between the effect and its answer, which the shared segment exists to remove; with two kinds it is not needed.

**A call into the replayed machine** (the adapter into the keeper, A to K): these are not calls to be journaled by the domain. They are **keeper entries**: when one changes the keeper, it is the keeper's input and is recorded as such (`syncTurnNow`, `submitSyncStream`, `refuseNestedQuery`, a join, a leave), by the keeper's own input journal, not by the domain's call journal. A call that only reads the keeper (`recordsSyncStream`, `entryRead`) is not part of the replayed machine's step and is not journaled. The domain's job here is the entry and the guard: it enters the keeper on the shared executor, refuses re-entry (the keeper in its step), and the keeper's entry declares itself an input. This settles the issue's open Q3 (`syncTurnNow`): it is a keeper entry that runs a sync-only turn, an input, not an exchange.

**Purity applies to read-only entries only.** An `ask` may change the callee, so its body is not pure; what is pure is a *read-only entry* (a keeper-side read such as `entryRead`, `recordsSyncStream`), which the real API gives a read-only view (A3, §8).

**`syncTurnTicket` is a keeper entry, not a pure read** (rev 1.2 said pure; that was wrong). It enters a query step, asks the witness through `callOut`, and `bindSyncRequester` can set `sharedBoundRequester`, call `syncBinding.rebind()` and bind the entry notice sink (`KeeperOwner.swift:91–100`, `KeeperMachine.swift:1849–1860`, `LandKeeper.swift:5732–5745`, read). It changes the keeper, so it is an input and is recorded as one. Headless, the requester cannot be `ObjectIdentifier(port)` (a headless keeper has no port object): the journaled input carries a logical requester name (the `Port`'s name), the binding compares names, and the notice-sink binding (a live-only effect on an adapter object) is not part of the replay. Whether the binding change replays identically from a logical name is not probed (§8 A9).

**The eligibility checks read physical facts, and must read a logical binding** (P14). Today the keeper decides whether to call the port from `attachedTransport != nil`, `holdsLivePort`, identity (`ObjectIdentifier`) and `behavior.config.mode == .live` (`KeeperMachine.swift:2380–2447`, `KeeperTurnSide.swift:344–364`, read). A headless replay keeper has none of them, so it would skip the calls the journal holds. The keeper instead stores a **logical binding**, set by the `setTransport` entry from the witness's journaled answer (`attachedSyncsInTurn`, the fold flag), and the eligibility checks read that; `mode == .live` stops gating the call and the domain's mode (live or replay) decides whether the body runs. That is a change to the keeper's eligibility code (PR 3, §10), and the headless test must go through the real checks (A9).

**The full request and answer for the sync and settle calls.** The answer is not only drafts: `InTurnSyncOutput` carries `result`, `keepsEvents`, the sync-stream entries and `settle` (`LandKeeperTransport.swift:273–281`), and the keeper's follow-up work depends on `keepsEvents` and `settle` (`LandKeeper.swift:5985–5999`); P14 journals and replays the full answer. The request is what makes the call replay-comparable: `includeSync`, the events handed to the sync phase, the recording descriptor (`InTurnSyncRecording`: turn kind and read position) and, for settle, the `InTurnSettle` value. The keeper's `state` argument is **not** journaled: a replay recomputes it, and the existing state-hash comparison covers it. Each of these needs a plain-data, comparable form; the closures in `SyncStreamDraft` and the commit values are the open part (§8 A6).

## 5. How it serves #612's rule

#612 requires that a synchronous cross-actor call inside a step be an output (compared, not run on replay) or a recorded environment read. With the domain API that rule is a property of the call itself, not of the adopter's discipline:

- The **recorder** hooks the domain's one seam: each `tell` or `ask` appends a journal entry keyed by its label, in call order (P4's `journal`; the step ordinal is #612's to add).
- The **replay driver** sets the domain to replay mode: a `tell` is compared, an `ask` is compared and answered; no member's body runs, so a headless reevaluation keeper needs no adapter (today it is "never behind a transport adapter" by construction).
- A call out of the step that is not declared cannot be made (rule 2), and an entry into the keeper is its input, so a new in-step call (the adapter move, #1312/#1531) cannot be added without choosing a replay behavior. This is the "needs a place in the core to be enforced" of the issue.
- A mismatch is reported at the first differing call with both entries (P4, replay 2).

- **A headless keeper has no callee** (P9, P14). The keeper's side holds a `Port` with a logical name; a replay's port has no callee and resolves every call from the journal. The machine code has no live/replay branch, but the keeper's **eligibility checks must read the logical binding** (§4, P14): with the physical gate the keeper skips the calls and `finish` fails. A live run with no callee fails by name.
- **Journal discipline** (S4): the journal is consumed one entry per call in call order; at the end `finish` fails on entries never made; a mismatch reports the call made and the entry found (P4). A callee's body is a leaf (§3 rule 5).

What it does not do: decide what the journal's on-disk form is, or how the recorder numbers steps. That is #612's plan; this plan gives it the seam and the two kinds.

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
- **The join's cancel callback** (`KeeperJoinTypes.swift:44`, `callerCancelled`: `callerCancellation?.isSet`, `attemptEnded?()`): `@Sendable` closures from outside the domain, read inside the keeper's step. This is an environment read in a step, which #612's rule says must be recorded; whether today's recorder journals it is **not probed**. The domain's `Near`/`Port` do not cover it (the callee is no member); it is #612's item (§8 A7).

Issue table rows not at an `assumeIsolated`:

| Issue row | Site | Target |
|---|---|---|
| Registration's entry read (B2 row A9) | `TransportAdapter+Flows.swift:383–398`: `await keeper.entryRead(for:)` (against `LandKeeper.swift:1309`), then `await holds.at(.registrationAfterKeeperRead)`, then `worker.interimAct { registerCheck }` | read of the keeper (§4), not journaled. **Registration is not one segment today**: the read and the check are separated by two `await`s, and the hold can suspend in a test. What this change removes is the `await` on the keeper's read (it becomes a synchronous read with no hop); the test hold stays a gap, and the generation and notice-ticket checks (`noticeTicket`, taken before the read) stay as the guard for it. A9's "read and bind in one segment" is not delivered by this change. |
| `isStepping` refusal | `TurnCore.swift:137–142`; adapter side `TransportAdapter.swift:4596` `refusesNestedCoreEntry` | the domain's stepping set answers "is this member in its step"; the adapter's check and the core's `isStepping` become one rule (Q1) |

Counts: 6 A to K, 7 K to A with `assumeIsolated` (rows 7, 8, 12, 13 are `ask`s that change the adapter; row 9 has no caller), 15 W, 1 test, 1 K to C, plus the 5 nonisolated K to A requirements above (2 `tell`s, 2 `ask`s, and the failure `tell`, through `callOut`), and 2 audited places outside the call kinds.

Rows 1 to 6 are keeper entries and rows 14 to 28 are segment accesses; Codex's citations for the A to K side (`KeeperOwner.swift:82–100, 693–719`; `TransportAdapter.swift:6907, 7362, 7653`; `TransportAdapter+Flows.swift:387, 453`) name the keeper-side entries those calls reach; I did not re-read them for this revision.

## 7. Questions

Decided by the maintainer:

- **Q1** Settled by the maintainer (#1533): (b). A refused re-entry inside a domain ends that land, by the keeper's path today; `fatalError` only where no land exists. Not (a), throwing to callers, and not (c), stopping the process. Facts it rests on: the core's own refusal is a `fatalError`, a process crash (`TurnCore.swift:568, 677–678, 745–747`); the keeper intercepts first, records the re-entry, closes the output gate and fails only that land (`KeeperOwner.swift:53–68`; `LandKeeper.swift:2772–2788`); `callOut` already has the sentinel (`LandKeeper.swift:5638`).
- **Q2** Settled by the maintainer (#1533): two kinds, `tell` and `ask`, as in §4. No question left.

Mine:

- **Q5** Whether a domain call made outside a step or a segment is refused (the `isolated` parameter says only "on a member's executor"). Recommendation: refuse in debug and assert in release only if P5 says it is free.
- **Q3** settled in §4: `syncTurnNow` and the other adapter-to-keeper rows are keeper entries (inputs), not call kinds of the domain.
- **Q4** Order: PR 2 (the primitive, no adopter) can merge after #546 B3-3d PR 1c as the issue says; the adopter PRs are cut after the adapter move (#1531), because the census changes size when it lands. Planned in §10.

## 8. What the real API must prove again

The probes use a toy `DomainHost` actor and plain actors, not `TurnActor`/`TurnCore`. Marked **assumption** until PR 2's tests run:

- **A1** The route in §2: a concrete `TurnActor` with the domain's executor, the `@inlinable` core step, a `PlainData` machine, a sync port through `callOut`, an isolated member, compiled at `-emit-sil`, with the core's `isStepping` and the domain's stepping set agreeing in every entry the core has (send, query, timer, completion, abandonment, mail). **Not probed. It is a condition of merging PR 2** (the primitive): PR 2 is not mergeable without that test in it; if it fails, §2's two layers change before any adopter moves.
- **A2** Release builds stay specialized. The canary (`TurnsUnspecializedCanary.swift`) is negative only (it reports an unspecialized path); PR 2 adds a positive specialized check on `LiveLandTurns`, and checks that the domain API used in the core's step path is `@inlinable`/`@usableFromInline` where `TurnActor.swift:12–16` requires it.
- **A3** A read body's purity is enforceable with a read-only view.
- **A4** Windows and macOS builds; P1 to P10 ran on Linux 6.4.3 only (CI's rerun covers the pinned image).
- **A5** The domain's refusal composes with the adapter's own matrix (`refusesNestedCoreEntry`, `TransportAdapter.swift:4592–4610`) and with the core's read-borrow and segment rules: the domain adds a check, it does not replace them.
- **A6** A callee's body is a leaf (§3 rule 5), and a plain-data, comparable form exists for every request and answer: `SyncStreamDraft`'s closures need a data-only form of what the keeper numbers and records (what `make` produces) before the keeper's calls can be `tell`s and `ask`s.
- **A7** The join's cancel callback and any other environment read inside a step is journaled by today's recorder (#612).
- **A8** `-emit-sil` is what decides region-isolation claims: every probe that depends on one runs at `-emit-sil` or as a full compile.
- **A9** The logical binding (§4, P14) through the keeper's **real** eligibility checks (`KeeperMachine.swift:2380–2447`, `KeeperTurnSide.swift:344–364`), with a headless keeper and the requester represented by a logical name. P14 proves the shape on a toy gate; the real checks are the test PR 3 adds first.
- **A10** The refusal route composes with the real guards: the domain's guard sits before the keeper's `refusesDuringStep` and `callOut`'s sentinel check; the owner hook must do what both do (record, close the gate, wake by posting mail), and an adapter call made outside any step must still reach it (`KeeperOwner.swift:49–68`, `LandKeeper.swift:2772–2788`). Not probed with the real types.
- **A11** The P11 trap text (`Incorrect actor executor assumption`) is Linux Swift 6.4.3's; macOS and Windows differ in wording, not in the trap.

## 9. Follow-ups, named

- **P5 (per-call overhead measurement, not run; the issue's numbering. P6 is the census):** per-call overhead of `read`/`output` vs. today's `assumeIsolated`, release build on the measurement host, 6.4.3, the same-toolchain rule of CLAUDE.md. The toy has a `stepping` array append and a pointer compare per call; the real cost is what P5 measures. Not a merge gate (flow rules: a host A/B never gates a merge).
- A solutions entry if step 1 teaches something (the P1 region-isolation trap is a candidate: "`assumeIsolated` closures that capture non-`Sendable` caller state fail region isolation; make the body `@Sendable`").

## 10. Pull requests

Each is one PR with its tests; none changes behavior of a land.

- **PR 1 (this)**: the plan and probes. "Part of #1533".
- **PR 2**: `TurnDomain`, `DomainMember`, `Near` with `tell` and `ask` in `SwiftStateTurns`, the toy tests ported (P1 to P4 as `@Test`s on the real types, with mutants: re-entry check removed, replay running the body, cross-domain check removed). No adopter. Stands alone.
- **PR 3**: `LandKeeper` and `LiveLandTurns` join the domain; `LandExecutorHost` removed; census rows 30 and the keeper side of 7 to 13 move.
- **PR 4**: `TransportAdapter` joins; rows 1 to 29 move; `AdapterKeeperPort`'s `unownedExecutor` becomes `domain`. After the adapter move (#1531) or folded into it if Review prefers.
- **PR 5**: the recorder/replayer seam, with #612.

PR 3 and PR 4 are separate because 4 touches the adapter-side sites (rows 1 to 29 and the five nonisolated requirements) and needs its own review; PR 2 is separate because it has no adopter and can merge early.

- **PR 2b** (before PR 4, and the prerequisite for any `tell` or `ask` on the keeper's real calls): a data-only, comparable form of the requests and answers: `SyncStreamDraft` without closures (what the keeper numbers and records), `InTurnSyncOutput`'s `settle`, the sync recording descriptor and the events. A #612 item; it changes no behavior.

**The PR 2 merge condition** is A1: the integration test with the real `TurnActor`, `TurnCore` and a `PlainData` machine is in PR 2 itself.

**The PR 3 to PR 4 bridge.** `Port<B: DomainMember>` needs a callee that is a `DomainMember`; the unmigrated `TransportAdapter` is not one until PR 4. So PR 3 uses the domain only for the keeper and its own core (`LandExecutorHost` goes, `forwardSync` becomes the domain's entry) and leaves every keeper-to-adapter call as the port protocol's nonisolated requirements with their `assumeIsolated`; PR 4 makes the adapter a `DomainMember`, turns each requirement into a `Port` call (`tell` or `ask`), and the `AdapterKeeperPort` requirement `unownedExecutor` becomes `domain`. PR 3 also moves the keeper's eligibility checks to the logical binding (§4), which does not depend on the adapter. **The compatibility boundary is executor identity.** After PR 3 the keeper's `unownedExecutor` is the domain's, the same `UnownedSerialExecutor` value the keeper's executor host gave before; the unmigrated adapter still returns `keeper.unownedExecutor` and its `assumeIsolated` calls keep working unchanged (the call sites do not know about the domain). PR 4 changes the adapter to take the domain and the port protocol's `unownedExecutor` requirement to `domain`; PR 3 does not touch either. PR 2's tests are: the toy's P1 to P10 ported to the real types; an omitted, an extra, a reordered and a nested call on replay; the exhaustion check; a headless replay with no callee; and the mutants: re-entry check removed, replay running a body, cross-domain check removed, request not compared, `finish` not checked.

## Probes

All ran against `2089e502` + this branch, `swiftc -swift-version 6` in the pinned Linux dev container (Swift 6.4.3, x86_64 Linux, debug); each `.out` records the output. P1, P3, P4 and P7 to P10 and P12 to P14 are full compiles and are rerun by CI (`scripts/rerun-plan-probes.sh`, checked here in the same container: 10 passed). P1b, P2 and P11 are run per case with flags, include expected compile failures or traps, and carry no marker, so CI does not rerun them; their commands and diagnostics are in the `.out`. The prelude (the toy domain) is the same text in every probe except P1b: diff them. `-typecheck` is never used for a region-isolation claim. The toy's `exchange` is the `ask` kind and its `output` is `tell`; the probe files keep the toy names.

- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1-near-call.swift`: two members in one domain call each other in a step; compiles clean, no unsafe annotation.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P1b-capture-rules.swift`: which `assumeIsolated` captures Swift 6 accepts (the rev 0 shape fails, a plain body fails, a `@Sendable` body over isolated state fails, one over an immutable value passes).
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P2-no-outside-reference.swift`: must-not-compile at `-emit-sil`: CASE1, CASE2, CASE2b, CASE2c and CASE3 fail; CASE0 compiles.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P3-reentry.swift`: a re-entry ends the land (a `failure` entry, the owner's gate closes, a later call fails at once); sibling calls in a fresh land pass; a foreign handle and a foreign `Near` are refused.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P4-output-vs-read.swift`: live and six replays: served reads, compared outputs, the callee untouched; extra, omitted, reordered and short replays fail at the first difference; the exhaustion check.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P7-chain.swift`: the chain from a keeper entry passes; the recursive entry and a callback into a member in its own step are refused, each ending its own land with a `failure` entry.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P8-machine-port.swift`: a synchronous value-type machine calls through a `Port`; a foreign callee is refused at construction (the off-executor trap, run with `-D TRAP`, is recorded in `P11-executor-forms.out`).
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P9-headless-replay.swift`: an ungated machine replays with no callee instance; a live run with no callee fails by name.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P10-exchange-request.swift`: an `ask` journals and compares the request as well as the answer.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P11-executor-forms.swift`: forwarded and extension-only work; omitted and wrong-executor trap.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P12-worker-chain.swift`: worker, segment access, keeper entry, ask the adapter passes; the same chain with `enter` for the worker's act ends the land.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P13-typed-op-and-leaf.swift`: the closure form's request can differ from the call (replays clean); a typed operation can't; the replayed machine may not `enter`; a callee body calling a third member breaks replay without the leaf rule and is refused with it.
- `Notes/plans/probes/2026-12-14-turn-execution-domain/P14-logical-binding.swift`: a physical gate skips the calls on a headless replay (calls never made); a logical gate replays the full answer through the keeper's own eligibility.
- P5 (per-call overhead): not run (§9). P6 (the census): from `grep -rn assumeIsolated Sources`, a grep of each port requirement's callers, and reading each site at 2089e502 (30 code sites by hand).

**Verified by a probe, on the toy:** §1's bullets (each by the probe it names) and §3 rules 1 to 6 as behaviors of the toy domain. **Verified by reading the real code at 2089e502:** the file and line of each census row and port-requirement caller (grep), `callOut`'s sentinel, `syncTurnTicket`'s query and binding, the eligibility checks and the `InTurnSyncOutput` fields; Review verified the core's `fatalError` and the keeper's interception. **Assumptions, not verified on the real types:** §8 A1 to A11, the call kind assigned to each census row, that the 15 W rows are not part of any replay (the reevaluation keeper has no adapter), and that the owner hook can do what `refusesDuringStep` and the sentinel do together.
