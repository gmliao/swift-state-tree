# A flow request that carries its worker's non-plain input by value (#1321)

**Status:** rev 0.2 (2026-12-11). Rev 0.2 folds #1332's review round 0: a kept worker must not keep the payload (MF1, §2), and §4's rows as they landed. Rev 0.1 Rev 0.1 folds Review's GO on rev 0 (Q1 and Q2 as recommended): S1 and S2 widen R1 and R2, the type invariant gets a named failure, the payload rides on `FlowWorker` rather than a new `FlowRun` parameter (§2, so gates and the hosts' `flowRun` calls don't change), and PR 2 is sequenced after F2. Rev 0: Read at origin/main `8e34477f` for SwiftStateTurns, and at F1's head `aeb5dcc3` (#1314, `feat/954-flip-join-flow`) for the join flow's workaround. The code lands after #1314 merges, since the workaround it deletes is F1's.

## 1. The gap, and the premise questioned

A link's `prepare` runs in the turn and returns the request's ask; the worker's `run` gets the ask off the turn. The ask is a `FlowValue`, and `FlowValue: PlainData` (Flow.swift:1024). The join flow's resolve link needs non-plain inputs in its worker: a `ResolverContext` and a `LandContext` (services, a counter reference, the state), built from the frame in the turn. F1 parks them in a host side table keyed by caller (`KeeperFlowReads` join rows, `parkResolverInputs`), and the worker takes them when its task starts (`takeResolverInputs`). The task starts after the step that filed the request. A later step can end the instance first (a newer login's supersede at intake), and the host's end-of-step prune then removed the row: the take found nothing and trapped (`KeeperJoinFlow.swift:545` at F1). F1's fix keeps an ended row whose inputs are still parked (`endedBeforeTake`); the take answers `.ended` and removes it; a draining land drops kept rows (`pruneJoinRows`, `takeResolverInputs`).

**Is parking plus a tombstone the right shape after all?** Three alternatives, read against the engine:

- **(a) Keep the tombstone, host side.** It works, but the race is generic: any host whose worker reads something a later step may remove hits it (the F1 lesson, `Notes/solutions/2026-12-11-a-launched-task-reads-what-a-later-step-may-have-removed.md` on F1's branch). Each such host would rewrite the take, the kept row and the drain case. Rejected as the general shape.
- **(b) The engine refuses to run a worker whose request is no longer open.** An instance's end abandons its in-flight request and cancels its worker (`TurnActor` step loop, TurnActor.swift:1004; a worker not launched yet is cancelled at `launch`, :1264). The launched task's first statement runs on the actor (:1245–1256), so it could check `rt.open[id]` there. That closes the window only up to `perform`: the host's `perform` hops off the actor (`flowRun` is nonisolated, Flow.swift:2906), and the take runs off the actor, where a step can still end the instance and prune the row before it. It narrows the race; it doesn't remove it.
- **(c) Carry the input by value with the request.** The step that files the request captures the inputs; the worker gets them whatever a later step does to the host's tables. There is nothing to take, so nothing to find missing. A worker of an ended instance has its inputs, is cancelled by the abandonment, and its result is a stale seam the engine drops.

**(c) is the shape**, provided the value never enters the plain record. P2 reads where a filed request lives: `stageRequest` (Flow.swift:2197) builds a `FlowCall` (definition, link, ask, owner, name) and `fileRequest` (:2518) hands it to the host as its effect (`flowEffect(seam, call)`, e.g. `KeeperEffect.flow`, KeeperMachine.swift:652). The record keeps only `inFlight` (a `RequestID`) and the instance's `value` (Flow.swift:831–855). The effect is `Sendable`, not plain (`TurnMachine.Effect: Sendable`, Machine.swift:16), and already carries non-plain values (`FlowCall.owner`, a class; `KeeperEffect.join`'s request). So a `Sendable` payload in `FlowCall` stays out of the record, with no change to what the record or the model holds.

## 2. The API

A `prepare` overload whose body returns the ask and a payload, and whose `run` takes both:

```swift
/// A request's ask (plain, as every ask) and its worker's input by value (`Sendable`, not plain).
package struct FlowAsk<Ask: FlowValue, Payload: Sendable>: Sendable {
    package let ask: Ask
    package let payload: Payload
}

extension Flow {
    package func prepare<Ask: FlowValue, Payload: Sendable, Resolved: FlowValue, Plan: Sendable, Next: FlowValue>(
        _ label: String, resolving: Resolved.Type, yields: Next.Type, carrying: Payload.Type,
        deadline: Duration? = nil, runsIn: FlowRunsIn = .completion,
        _ prepare: @escaping @Sendable (M, borrowing M.Frame, Carried) -> FlowAsk<Ask, Payload>,
        run: @escaping @Sendable (Ask, Payload, FlowWorker<M>) async throws -> Resolved,
        validate: …, apply: …
    ) -> Then<Next>
}
```

The same overload for the commit link's `prepare` (`commits:`). The engine side:
- `FlowCall` gains `payload: (any Sendable)?`. `stageRequest` takes it from the untyped link's `prepare`, which now returns `(any FlowValue, (any Sendable)?)`. The existing overloads pass nil.
- The worker gets it on its handle: `FlowWorker.payload: (any Sendable)?`, set by `flowRun` from the call (rev 0.1: rev 0 added it to `FlowRun`'s parameters, which every gate and every host's `flowRun` call would have had to change; the worker is already the run's one per-request handle). The typed overload's erased `run` casts it back; a mismatch is an engine invariant broken, and fails by name like `flowRun`'s other invariants: `fatalError("flow \(name) link \(link): its request's payload is \(type(of:)), not \(Payload.self)")`.
- `FlowLink.prepare`'s turn-side closure returns a `FlowFiling` (the ask and an optional payload) under the label `files:`; static `FlowLink.prepare(…, prepare:)` factories keep today's hand-built links (an ask, no payload) compiling unchanged.
- **The run owns it, not the worker (rev 0.2, #1332 MF1).** A worker may be kept past its request (a supported contract: its acts are refused after, FlowEngineRuleTests' kept-worker rows), so a payload on the kept worker would outlive the request, and for the join flow keep a `LandContext` past the land's end. The typed `run` gets the payload as its argument and a worker copy without it (`FlowWorker.withoutPayload()`); `flowRun`'s own copy dies with the task. The payload lives as long as the run's reference to it (scoped ownership: the run borrows it for its length). A guard `guard let carried = worker.payload, let payload = carried as? Payload` keeps a lost payload on the named stop even when `Payload` is optional (a nil optional rides as `Optional.none` inside the existential).
- **Its lifetime is the request's:** held by the effect from filing to launch, by the worker's task while it runs, dropped when the task ends (a result, a failure, a cancel). A filing the ended core refuses (`closeUnfiled`) or a staged request a failed check drops never launches; its `FlowCall` goes with the staging. Nothing in the record, the model, the mailbox or a replay holds it.
- **Not offered in this change:** a payload on a gate's `.request(any FlowValue, deadline:)`. No gate needs one; it is the same change if one does.

The ask stays `FlowValue: PlainData`, so whatever a record, a log or a differential compares of an ask is unchanged.

## 3. Probes

- **P1 (compile, must-not-compile, `-emit-sil`):** a `prepare` whose payload is a non-`Sendable` class doesn't compile; one that captures a non-`Sendable` value into a `Sendable` payload by `sending` doesn't either. Region-isolation errors show only in SIL (the #1227 lesson: `-typecheck` reports "compiles"). Run with `scripts/must-not-compile/flows/`' flags (`swiftc -emit-sil -wmo -package-name …`), on CI or the cloud, not the Mac slot.
- **P2 (code reading, done):** where a filed request lives (§1): `FlowCall` is built in `stageRequest`, kept in `staging.requests` until the commit, filed as the host's effect; the record keeps the `RequestID`. Readings at `8e34477f`: Flow.swift:831–855, 2197–2215, 2518–2527; TurnActor.swift:1245–1265; Machine.swift:16; KeeperMachine.swift:652.
- **P3 (runtime, the red-first case R1 on a test machine):** run before the engine change as a throwaway test that parks the input in a host table with F1's prune and no tombstone: it traps (the F1 failure, at the core level). After the change, R1 passes.

## 4. Red-first cases (SwiftStateTurnsTests, on a core-level flow test machine)

A small frameless `FlowHost` in `Tests/SwiftStateTurnsTests/Support` (like `FramedFlowMachine`): one flow, intake → a `prepare` carrying a payload class instance (it counts its deinits) → commit; a second input that supersedes the instance; a hold in the host's `perform` before `run` (a `TestGate`), so the test orders "filed, superseded, then the worker starts". Each wait bounded.

- **R1. The payload reaches a worker whose instance ended before it started.** File, hold the worker before `run`, supersede the instance in a later step (its prune runs), release. The worker's `run` gets the payload by value, and its result is dropped as stale; no trap, the caller answered `.superseded` once. Rev 0.1 (Review S1): the run records whether its first `Task.isCancelled` check read true, and the row expects true and no work body run, so §5's claim (an ended instance's worker runs no resolver) is pinned at the core, not only on F1's keeper rows. A second variant ends the instance before the launch (`launch` cancels a worker whose request is already closed, TurnActor.swift:1264), so the task starts cancelled: same expectations.
- **R2. The payload is released with its request.** A weak reference to the payload is nil after: the worker's result (the normal path), the request's deadline (abandonment), the launch-cancelled worker (R1's second variant), the core's end with the request staged but not filed (`closeUnfiled`), and (rev 0.1, Review S2) the core's end with the effect filed but never launched (in the step's outbox when the core ends, distinct from `closeUnfiled`). Each read after the worker's end, bounded.
- **R2 (rev 0.2), as landed in #1332:** also a worker kept past its request (`ProbeKeptWorker`) doesn't keep the payload (MF1's red row), and a request staged in a step whose final check fails is dropped with its payload and never runs. `closeUnfiled` is a backstop no filing reaches today (§2), so it has no row; an effect "filed and never launched" doesn't exist on a `TurnActor` (`drainProducts` launches every queued effect in the step's segment, TurnActor.swift:1187; a closed request's worker runs, started cancelled, :1264), so its row is the host's `perform` answering in place of `run`, and the core's end with the worker parked.
- **R3. One payload per filing.** Rev 0.2: two carrying links in one instance (a gate's requests carry none, §2), each worker sees its own payload, both released.
- **R4. The record holds no payload.** Rev 0.2: a differential against a plain twin flow (same links, ask and worker body, no payload): the models read equal mid-flight and after; a reflection walk finding no payload in the model is the second check.
- **R5. The ask is unchanged.** The logged ask is the plain ask, read again after the payload is freed.
- **R1 (rev 0.2):** the supersede row holds the worker in the host's `perform` before `flowRun` (F1's take window), and every row reads the worker's note only after a bounded event the worker opens after it.

## 5. What F1's workaround becomes

In `KeeperJoinFlow.swift` (at #1314's merge):
- The resolve link uses the carrying `prepare`: `joinParkResolverInputs` becomes the body that builds `KeeperJoinResolverInputs` and returns it as the payload (`FlowAsk(ask: KeeperJoinResolveAsk(admitted:), payload: inputs)`).
- `joinRunResolvers(ask, inputs, behavior)` takes the inputs by value; the take and its three cases go.
- Deleted: `parkResolverInputs`, `takeResolverInputs`, `KeeperJoinResolverInputsTake`, `KeeperJoinCallRow.resolverInputs` and `endedBeforeTake`, and `pruneJoinRows`'s kept-row and drain branches (it drops every ended row with its caller's flag, as before F1's fix).
- The "stated exception to §7.4 item 4" note on `KeeperJoinResolveAsk` goes.
- **Behavior:** a join ended before its run started now has its worker cancelled by the abandonment instead of throwing at the take. `joinRunResolvers` checks `Task.isCancelled` first and throws `CancellationError` before running a resolver, so an ended join still runs none (the same observable result as F1's `.ended`). F1's rows that pin it stay green unchanged: the supersede at intake (#954 5c) and the drain case.

## 6. Questions

- **Q1. A typed payload, or `any Sendable`?** *Recommended: typed at the builder (`Payload`), erased in `FlowCall`,* as asks are typed at the builder and erased in the record.
- **Q2. Should the engine skip `perform` for a request no longer open at the worker's first statement (§1 (b)) as well?** *Recommended: no.* With (c) it buys nothing but a saved resolver start, and the abandonment's cancel already makes the worker's first `Task.isCancelled` check true in that case.

## Pull requests

1. **SwiftStateTurns** (full track, turn core): the carrying `prepare`, `FlowCall.payload`, `FlowRun`'s payload, R1–R5 red first, P1 as must-not-compile rows.
2. **SwiftStateTree** (light-plus track, after #1314, PR 1 and F2): §5's migration of the join flow, with F1's rows as the regression set and one mutant (drop the `Task.isCancelled` check: an ended join runs its resolvers). It touches the join rows F2's deletions touch (`pruneJoinRows`, `KeeperJoinCallRow`), so it goes after F2, not beside it (Review, rev 0.1).

PR 1's mutants (Review, rev 0.1), on the cloud: drop the payload from `FlowCall` (R1 fails to compile or goes red); release the payload before the worker runs (R1 red); keep the payload on the record (R4 red). Codex reviews PR 1 on the dev Mac.

#1321 stays open until PR 2 merges.

## Probes

Probes: none — P2 is a code reading at origin/main `8e34477f` (the lines are cited in §1 and §3), and the F1 workaround is read at `aeb5dcc3`; P1 (compile, `-emit-sil`) and P3 (the trap reproduced at the core level) run with PR 1, on CI or the cloud, since the Mac slot is held.

Probes: none — rev 0.1 folds Review's round (S1, S2, two nits) and moves the payload onto `FlowWorker`, read at `8e34477f`: `FlowWorker` is built in one place, `flowRun` (Flow.swift:2917), and `FlowCall` in one, `stageRequest` (:2203).

Probes: none — rev 0.2 records #1332's review round 0 as landed; the claims it adds are pinned by FlowRequestPayloadTests' rows (MF1's kept-worker row red at 4235de16, green at ff8e2d9a on a Mac mini), not by a separate probe.

Probes: none — wording only: host and session names replaced with neutral wording; no claim changes.
