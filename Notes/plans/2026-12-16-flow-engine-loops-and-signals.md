# Plan: loops, a model write between requests, and signals in the flow engine (#1637)

Rev 0, plan only. Base: main at 5132e7f72. Q1 and Q2 are the maintainer's (2026-12-16). G1 is #1321's gap. P3 runs M2's disconnect marking on a prototype: three cells green, the `abandons` cell red (engine requirement E1). Engine lines (`Flow.swift`) are at that commit. M2's lines are at #1632's head f439a6973 (step 1, a draft). The maintainer's direction (2026-12-16): simple handlers stay one-shot, and anything complex goes through flows. So the engine should cover the shapes that #1312's M1, M2 and M4 hand-rolled as machine-level request chains (`Notes/solutions/2026-12-16-a-loop-that-writes-between-requests-is-not-a-flow.md`).

## Decisions first

- **Q1 (decided, the maintainer, 2026-12-16: (a)): a looping step makes one decision per round, and waits between rounds.** Each round obeys rule 6 on its own: it decides, and runs its effects and its reply, in one step. A wait between rounds is allowed. **Every round re-reads the current model; no decision or local carries over from the previous round** (precedent: gen_server, where each message is one complete decision). §3.1 "No carry-over" says how the API makes a stale carry-over impossible, and which residue is a review rule.
- **Q2 (decided, the maintainer, 2026-12-16: (a)): a flow may answer its caller once, mid-flow, and then carry on to its end with no caller waiting.** Precedents: Temporal's Update (accepted, then the workflow continues) and gen_statem's reply-and-`keep_state` (§2). M2's intake call (the frame chain) is answered in the submit's result step, and the instance then awaits a pending result with no caller. After the answer, the caller's cancel isn't read, as after a commit point. **The guarantee: exactly one answer per caller,** including on cancel, failure, deadline, drain, supersede, the land's failure and the core's end (`flowEndAll`). It reuses the turn core's `reply(to:_:after:)` semantics, which answer on every abandonment (`Runtime.closeRequest`; Gemini's G4 on #1632). **A second answer is unrepresentable, not a runtime check.** A round gets the caller as a noncopyable token (`FlowCallerToken: ~Copyable`), only while the caller is unanswered, and answering consumes it. The record then drops the caller, so no later round gets a token (§3.1, P3a). §5 has a row per abandonment kind.
- **Q3: how does an outside event reach a waiting instance? Recommendation: a signal.** It is a plain value delivered to the instance's step body in the sender's step, by instance or by a group the definition derives from its begin value. The body decides what the signal means where it is: keep the request in flight (M2 `submitting`), end and cancel it (M2 `awaiting`), or re-arm a timer (M4's admission). The alternative is the model-only "signal": the host writes the model and the instance reads it at its next wake, as M1 does. That covers M1, but not M2's `awaiting` cell, where the signal must cancel the worker now (§4.2).
- **Q4: where does an instance's own state live? Recommendation, after Q1's answer: in the model, keyed by the instance (`model.actions[step.instance]`), never in a carried value.** A step body's only mutable input is `inout M`. The begin's value is read-only for the instance's life (the record's `call`, a `let`). So the round reads its phase and its mark from the current model, as #1632's result steps do. The rejected alternative was a carried `inout` value, which is Akka Typed's behavior state and gen_statem's data. It is a second place where a round's decision could outlive the round.
- **G1: M2's begin carries an input that isn't plain, and that is #1321's gap.** An action's envelope (`ActionEnvelope.source: any PayloadDecodingSource`, `TransportMessage.swift:4–8`) is born at the intake. A flow's begin value and its record must be `PlainData` (`FlowValue: PlainData`). #1321's first PR (07464011f, #1332) gave a request a `Sendable` payload that the engine holds outside the plain record and hands to the worker (`FlowAsk`, `FlowCall.payload`, `FlowWorker.payload`). It is dropped with the request: on completion, on abandonment, or at the core's end. But a payload is built by the filing link from the model, the frame and the carried value. A frameless host's begin input has no way into it. The shape (§3.4), as the maintainer wants core gaps filled: a **begin payload**, handed to the round that runs in the begin's own step. That round passes it into the request it files (`FlowAsk`'s payload), and the engine drops it if that round files none, so it is never stored. #1321's two users:
  - M2's envelope, through the begin payload;
  - the join flow's resolver inputs (`parkResolverInputs` / `takeResolverInputs`, `endedBeforeTake`, `KeeperJoinFlow.swift:255–323`). Its filing step has the inputs in the keeper's frame, so it needs only #1321's merged payload, no new shape. Its deletion is #1321's open second PR, in this plan's acceptance list (§5).

  Rejected: (b) a plain envelope, decoded to a plain tree at the intake. That undoes #521's kept source (the keeper decodes the action from the payload as it was received), at a per-action cost on the hot path. Refused: (c) the host keeps the envelope by instance outside the model until the submit is filed. That is host state the model doesn't own (rule 7).

## 1. What today's engine can't express (P1, P2)

P1 reads the engine at 5132e7f72 (output quoted in Probes):
- (a) a `.gate` body gets the model by value, `(M, borrowing M.Frame, any FlowValue, FlowGateWake)` (`Flow.swift:463–464`, call at `:2374`); only `.apply` and `.validate` get `inout M` (`:440`);
- (b) a record's link index is only ever `+= 1` (eight sites, `:1721` … `:2457`), so no link leads back;
- (c) a gate's failed request goes to `onFailure`, and the body never sees it (`:172–173`). M2's intake failure must be answered as the action's error, from the instance;
- (d) one gate run returns one of open, wait, request or timer (`FlowGateStep`, `:165–176`). M4's span has its settle request and its auto-resume timer out at once. The record already has the two slots apart (`inFlight` `:949`, `timerAt` `:964`);
- (e) no entry carries an outside event into a live instance. The host's entries that pick instances all end them (`flowEnd(where:)` `:2136`, `flowEndStale` `:2165`, `flowEndAll` `:2089`);
- (f) a frameless host's `flowRoute` discards what the entry returns (`:3357–3360`). The adapter is frameless, so a round's owed effects would be lost;
- (g) `flowRouteLate` reports only that a result was a flow's (`:2007–2011`). M2 counts a late await's completion (§5.3 of the #1312 plan), so it needs the definition and link;
- (h) `FlowCall.name` is internal (`:207`), so the host can't route a call to its own effect by definition name. M1's dispatch is an adapter effect, not a worker's act (`interimAct` is frozen, #1427).

P2 runs two existing rows as they are. `flowEnd(where:)` ends a picked instance, and its worker, kept with the request in flight, is refused its act (`FlowEngineRuleTests`, "a picked instance's worker, kept with its request in flight, is refused its act"). So today's only host-to-instance entry retires the request. M2's `submitting` cell needs the opposite: the instance marked, and its submit left running (#1632's `endActions`, `AdapterMachine+Actions.swift:103–110` at f439a6973). P20 (`AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch`) is the Turn property M2's marked `.pending` cell rests on: a request filed and ended in one step still launches its worker, cancelled.

## 2. Prior art

| System | What matches | Reference |
|---|---|---|
| Temporal | Signals are "asynchronous write requests" into a running workflow; Updates are "synchronous, tracked write requests" that answer while the workflow keeps running (Q2, Q3) | docs.temporal.io/encyclopedia/workflow-message-passing |
| Erlang `gen_statem` | State data per machine (Q4); "a reply can be sent from any state callback", e.g. `{keep_state, Data, [{reply, From, Data}]}` (Q2); the `postpone` action (a signal kept for the next state, §3.3) | erlang.org/doc/apps/stdlib/gen_statem.html |
| Akka Typed | "Send Future result to self": an async result comes back as a message the behavior handles (a step's `.result` wake); `Behaviors.withTimers`, timers as messages to self (`.timer` wake) | doc.akka.io/libraries/akka-core/current/typed/interaction-patterns.html |
| redux-saga | `while (true) { yield take(...) }`, where `take` "will suspend the Generator until a matching action is dispatched" (a loop with a write per round); `race` "automatically cancels the loser Effects", e.g. a request against `take('CANCEL_TASK')` or a `delay` (M2's awaiting cell, M4's settle against its timer) | redux-saga.js.org/docs/advanced/FutureActions/, …/RacingEffects/ |

What we keep from our own rules, unlike some of these: no step body awaits (all four allow an `await` or `yield` inside the handler). A step is synchronous, and everything async is a request whose result is a later wake (CLAUDE.md, Reentrancy; Elm's `Cmd`/`Msg`).

## 3. The shapes

### 3.1 A step link

```swift
case step(String, maxRuns: Int?, resolves: FlowTypeCheck?, failures: Bool, run: FlowRun<M>?,
          body: @Sendable (inout M, inout M.Frame, FlowStep) -> FlowStepNext<M>)   // no carried value (Q1)

struct FlowStep {            // what the body is told
    let instance: FlowInstanceID
    let call: any FlowValue  // the begin's value, read-only
    var caller: FlowCallerToken?  // ~Copyable: present only while the caller is unanswered; `take()` it to answer (Q2)
    let wake: FlowStepWake   // .first, .result(v), .failure(e) (only with `failures: true`), .timer, .released, .signal(v)
    let now: TurnInstant
    let behavior: M.Behavior // read-only use, as a step's `turn.behavior`
}

struct FlowStepNext<M> {
    var then: Then           // .request(ask, deadline:, timer:), .timer(at), .wait(key, …), .keep(timer:), .open(value), .exit(FlowExit)
    var answered: FlowCallerToken? = nil  // set only by `.answering(token, value)`, which consumes the round's token (Q2)
    var owes: [M.Owed] = []               // host effects of this round, run by the host in this step after the final check
    var abandons: (any FlowValue)? = nil  // with .exit: a request filed and ended in this step (P20)
}
```

- **No carry-over (Q1).** By construction:
  - the body is a `@Sendable` closure, so it can't capture a `var` (Swift 6 refuses the capture);
  - its only mutable parameter is `inout M`, the current model;
  - the begin's value is read-only;
  - the wake carries only the current event (a result, a signal's value), never an earlier round's.

  Anything a round wants the next round to know, it writes into the model, where the next round reads it as current state. The residue is a reference type reached through the behavior: M4's `freezeSlots` (a `Mutex`) is written by one round and read by a later one, as today's step does. That residue gets a lint: a step body may name the behavior only through the reads its definition declares (`reads:`), and the turn lint's flow rules refuse another use. Review checks that a declared read isn't a decision carried between rounds.
- **One round per wake.** The body runs in one segment, under the deciding tripwire, so it can't wait and can't hand work to a later step: rule 2 holds per round. Its writes (`inout M`, its state) and its `then` are staged and filed at the commit, as a gate's request is (MF-3).
- **The seams.** Each wake passes the same seam checks as a gate's wake: the drain, supersede, the caller's cancel while there is a caller, the generation, and the final fail-stop check. A signal wake passes them too, in the sender's step.
- **`.keep(timer:)`** is allowed only on a wake that isn't the request's own result. It leaves the request in flight and the timer armed, or re-armed at the given instant. It is M2's `submitting` cell and M4's admission.
- **A new `.request` or `.exit` while a request is in flight** retires that request with its key, as `flowEnd` does. Its worker is cancelled and its result comes back late. This is redux-saga's `race` loser.
- **`.request(ask, deadline:, timer:)`** arms the request and the timer together. Whichever comes first wakes the body (d).
- **Exactly one answer (Q2).** `FlowStep` is `~Copyable` because of its token, and the body gets it `consuming`. A round that answers moves the token into its `FlowStepNext`, and the engine then clears the record's caller. A round that doesn't answer drops the token. The caller stays on the record, and the next round gets a fresh token. Every exit that finds the caller still on the record answers it with the exit's value, as today's exits do. P3a (`swiftc -emit-sil`): one `take()` and one `answering` compile; answering the same token twice is refused with "'token' consumed more than once".
- **`failures: true`** delivers a failed request as `.failure(e)` instead of taking `onFailure` (c). A deadline still takes `onFailure`.
- **Forward only, as replay sees it.** A round is one step, driven by one typed input (a result, a timer, the sender's input), so #612's replay of typed inputs replays it. The link index still only moves forward (`.open` moves to the next link). A loop is a link that runs again, as a gate already does, not a link that leads back.

### 3.2 Signals

```swift
FlowDefinition.signalGroup: (@Sendable (any FlowValue) -> String)?    // from the begin's value; nil: none
mutating func flowSignal(_ instance: FlowInstanceID, _ signal: any FlowValue, _ turn: inout Turn<Self>) -> Bool
mutating func flowSignal(group: String, _ signal: any FlowValue, _ turn: inout Turn<Self>) -> Int
func flowInstances(group: String) -> [FlowInstanceID]   // reads; the host reads each one's facts from the model
```

- **Delivered in the sender's step, in instance order.** It is synchronous and deterministic, and the sender's input is what replay replays.
- **To an instance at a step link**, the body runs with `.signal(v)` now.
- **To an instance elsewhere** (a `.prepare` in flight, a `.gate`), the signal is kept in its record and delivered at its next step link's first run. That is gen_statem's `postpone`. A definition whose instance must not miss one ends its signals' reach at its last step link (`buildRefusal`: a signal group with no step link is refused).
- **`abandons` needs its own commit order (E1, P3 red).** The engine's staging drops a request of an instance that exits in the same step, so the engine files an exit's abandoned request first and ends the key after it, as P20's Turn order does.
- **A host's entry, never a link body's.** A body signalling another instance would re-enter the engine inside a step, so the deciding tripwire traps it, as it traps a request filed between validate and apply.
- **The group is the engine's.** It is written at the begin and removed at the exit, so the host keeps no index and no end hook (#1632's `actionsBySession` goes).

### 3.3 What the host gets back

- **`FlowEntryResult.owed`:** each round's owed effects, with their instance, handed back by every entry (begin, route, signal, end) in the step, after the final check. The host runs them, as the join's handoffs are run (rule 6, `repliesThroughHost`). The frameless `flowRoute` returns the result instead of a `Bool` (f).
- **`flowRouteLate` returns the late result's definition and link label** (g). The host does its accounting, such as M2's completion count, with no instance.
- **`FlowCall.name` becomes `package`** (h). The host's `flowEffect` can then map a definition's call to its own effect: M1's dispatch, which must run on the adapter's actor, not in a worker.

### 3.4 The begin payload (#1321)

```swift
mutating func flowBegin(_ definition: Int, caller: InputID?, value: any FlowValue, payload: (any Sendable)?, _ turn: inout Turn<Self>) -> FlowEntryResult
// FlowStep.beginPayload: (any Sendable)?, set only on the begin's own round (wake .first)
```

- **Only the begin's round sees it.** Its request may carry it as `FlowAsk`'s payload, and the worker reads it from `FlowWorker.payload`, as #1332 built. A round that files no request drops it.
- **It is never in the record or the model,** so replay and `@PlainData` are untouched. A later round has no way to reach it: no carry-over (Q1).
- **Rows (engine PR):**
  - an ended-at-begin instance never launches its payload's worker;
  - a payload dropped by a round that files none is released (a weak reference's probe);
  - a must-not-compile check that a step body can't store it: the payload isn't `PlainData`, under `-emit-sil` (`Notes/solutions`' sendability probe rule).

### 3.5 What stays

- **Rule 2:** a step body is validate and apply in one closure, under the deciding tripwire. `.validate` keeps its separate decision for one-shot links.
- **Rule 6:** a step can't follow a `.cancelContract` commit link (`buildRefusal`). Owed effects run only when the step didn't settle (`side.failure == nil`, #1413). Consuming the caller token is the caller's commit: after it, the caller's cancel isn't read.
- **The framework's seam checks (#954):** every wake, signals included.
- **#612's replay:** typed inputs only. A signal is replayed by replaying its sender's input.
- **The gate:** it stays, read-only, for every wait that writes nothing (the lane links, the join's takeover). Review asks of every step link whether its body writes. A step that never writes is a gate.
- **Handlers stay one-shot** (the maintainer's direction). A step is for flows.

## 4. M1, M2 and M4 on the new shapes (acceptance on paper)

### 4.1 M1, the post-join drain

```swift
AdapterMachine.flow("inboundDrain", trigger: SessionID.self)                // the begin's value (plain): the session
    .step("pop", resolves: Bool.self, run: nil /* the host's effect, §3.3 */) { model, frame, step in
        let session = step.call as! SessionID
        // The flip's step installed the queue with `drain: nil` and begins this flow; the first
        // round claims it. Every round re-reads the queue (Q1): an end by session removed it,
        // a later join's queue names another drain.
        if case .first = step.wake, model.inboundQueues[session]?.drain == nil {
            model.inboundQueues[session]?.drain = step.instance
            model.inboundDrainsOut[step.instance] = session
        }
        guard var q = model.inboundQueues[session], q.drain == step.instance, !q.frames.isEmpty else {
            if model.inboundQueues[session]?.drain == step.instance { model.inboundQueues[session] = nil }
            model.inboundDrainsOut[step.instance] = nil
            return .init(then: .exit(.done(true)))
        }
        let next = q.frames.removeFirst(); q.bytes -= next.count; model.inboundQueues[session] = q
        return .init(then: .request(DispatchAsk(drain: step.instance, session, next), deadline: nil, timer: nil))
    }
    .unsuperseded().uncancellable().runsDuringDrain(.begin).end()
```

- The queue stays in the model, because the ingress reads it in the same segment (§2.4 of the #1312 plan). The end by session (`endInboundQueue`) still removes the entry, and the next round finds it gone. No signal is needed.
- The drain's key is the instance's own (`.flow(id)`), a fresh key per drain, as `Key.inboundDrain(id)` is.
- **Unchanged:** rows m1–m5 and B3-3's inbound rows, and the mutants: the end by session instead of by instance (m3), the pop before the previous result (m1), the membership lane instead of `InboundHolds.drain`.

### 4.2 M2, an action (the hardest: the disconnect's marking)

```swift
// The model (Q4): `actions[FlowInstanceID]: ActionInstance{phase, connectionEnded}`, keyed by the
// instance, read fresh by every round. The begin's value is the plain context (session, request
// ID, type name, player, client, sender ticket, start); the envelope is the begin payload (§3.4).
AdapterMachine.flow("action", call: ActionIntake.self)                     // the frame chain's call, .ignoresCancel
    .signalGroup { ($0 as! ActionIntake).sessionID.rawValue }
    .step("action", resolves: ActionStep.self, failures: true, run: { ask, worker in
        switch ask as! ActionAsk {
        case .submit(let intake):                                            // the envelope: worker.payload (#1321)
            return ActionStep.submitted(try await keeper.submitAction(worker.payload as! ActionEnvelope, intake…))
        case .await(let seq):                                                // never returns early on cancel (#1632)
            let r = await Result { try await keeper.awaitActionResult(sequence: seq) }
            await holds.at(.actionResponse); return ActionStep.finished(r)
        } }) { model, _, step in
        var step = step                                                      // ~Copyable: rebind to take the token
        let intake = step.call as! ActionIntake
        let id = step.instance
        switch (model.actions[id]?.phase, step.wake) {
        case (nil, .first):
            model.actions[id] = ActionInstance(phase: .submitting, connectionEnded: false)
            return .init(then: .request(FlowAsk(ActionAsk.submit(intake), payload: step.beginPayload), deadline: nil, timer: nil))
        case (_, .signal(ActionSignal.connectionEnded)):
            model.actions[id]?.connectionEnded = true
            if case .awaiting? = model.actions[id]?.phase {                  // its await's worker is cancelled: the slot is read
                model.actions[id] = nil
                return .init(then: .exit(.done(false)))
            }
            return .init(then: .keep(timer: nil))                            // submitting: the submit runs on
        case (.submitting?, .result(.submitted(.completed(let r)))):
            let marked = model.actions.removeValue(forKey: id)!.connectionEnded
            return .init(then: .exit(.done(true)), answered: step.caller.take(), owes: marked ? [] : [.actionAnswer(intake, .success(r))])
        case (.submitting?, .failure(let e)):
            let marked = model.actions.removeValue(forKey: id)!.connectionEnded
            return .init(then: .exit(.done(true)), answered: step.caller.take(), owes: marked ? [] : [.actionAnswer(intake, .failure(e))])
        case (.submitting?, .result(.submitted(.pending(let seq)))):
            if model.actions[id]!.connectionEnded {                          // P20's cell
                model.actions[id] = nil
                return .init(then: .exit(.done(true)), answered: step.caller.take(), abandons: ActionAsk.await(seq))
            }
            model.actions[id]!.phase = .awaiting(seq)
            return .init(then: .request(ActionAsk.await(seq), deadline: nil, timer: nil), answered: step.caller.take())
        case (.awaiting?, .result(.finished(let r))):
            model.actions[id] = nil
            return .init(then: .exit(.done(true)), owes: [.actionAnswer(intake, r), .actionFinished])
        default: preconditionFailure("action \(id): \(String(describing: model.actions[id]?.phase)) woken by \(step.wake)")
        }
    }
    .unsuperseded().uncancellable().end()
```

The lifetime table of the #1312 plan (§5.3), cell by cell:

| #1312 §5.3 cell | On the step |
|---|---|
| intake `.completed`, not marked / marked | the caller's token consumed plus `.exit`; the answer is owed only when not marked |
| intake failure, not marked / marked | the `.failure` wake (`failures: true`), the same two outcomes |
| intake `.pending`, not marked | `.request(.await)`, the token consumed |
| intake `.pending`, marked | `.exit` plus `abandons: .await(seq)`: filed and ended in one step, launched cancelled (P20) |
| await result | owed answer and `.actionFinished`, then `.exit` |
| marking a `submitting` instance | `.signal` → `.keep`: the submit runs on |
| marking an `awaiting` instance | `.signal` → `.exit`: its request is retired, its worker cancelled, the result comes back late |
| a late result | `flowRouteLate` names `action`/`action`; the host emits `.actionFinished` (the completion count) |

- `.actionsEnd(SessionID)` becomes `flowSignal(group: sessionID.rawValue, .connectionEnded)` at the same two sites.
- `pendingActionCountForTesting` counts the session's group instances whose `model.actions[id]` is `awaiting`.
- The intake call stays `sendAndWait(.actionReceived, .ignoresCancel)`; its step begins the flow with the call's caller.
- **Unchanged:** rows m2-1 … m2-9, q1, q2 and d1 as #1632 has them, and the three mutants of the #1312 plan's §5.3.

### 4.3 M4, the debug freeze

One definition per span. Its first step link is the span, its second is the resume chain, so a refreeze's new instance never touches an older chain (as `Key.freezeResume(g)` is apart from `Key.freeze`).

```swift
AdapterMachine.flow("freeze", trigger: UInt64.self)                    // generation
    .step("span", resolves: FreezeSettled.self, failures: true, run: settle) { model, _, step in
        let gen = step.call as! UInt64                                  // every round re-reads model.freeze
        switch step.wake {
        case .first:
            return .init(then: .request(.settle(gen, model.freezeSettleDeadline), deadline: nil,
                                        timer: step.now + model.freezeAutoResumeTimeout))
        case .signal(FreezeSignal.admitted):                            // each admission re-arms (Codex M5)
            return .init(then: .keep(timer: step.now + model.freezeAutoResumeTimeout))
        case .result(let settled):                                      // the publish's reads, in this segment
            if let ended = step.behavior.freezeSlots.readLandEnd() { return release(&model, ended, bySettle: true) }
            step.behavior.freezeSlots.writeSettled(settled, generation: gen)
            model.freeze?.settled = settled.facts
            return .init(then: .keep(timer: nil), owes: [.answerSettledWaiters(gen)])   // the timer stays armed
        case .failure(let outcome): return release(&model, outcome, bySettle: true)
        case .timer:                return release(&model, .released, bySettle: false, autoResumed: true)
        case .signal(FreezeSignal.lastResumed): return release(&model, .released, bySettle: false)
        }
    }   // release: model.freeze = nil, freezeEnded[g] = …, owes [.freezeReleased(g), waiter answers], .open(gen)
    .step("resume", resolves: Bool.self, run: resumeCalls) { model, _, step in   // re-reads freezeEnded[g] each round
        // .first: .keep (waits for .signal(.resumeStart(keepsEvents)), which `flush` sends after sampling)
        // .signal(.resumeStart): runSyncNow |= keepsEvents; .request(.keeperResume(g))
        // .result after keeperResume: model.freeze != nil → defer the sync, .exit; else .request(.resumeSync(g, runSyncNow))
        // .result after resumeSync(continues): model.freeze != nil || !continues → .exit; else .request(.joinSync(g))
        // .result after joinSync → .exit
        // every exit owes [.answerResumedWaiters(g)] and prunes freezeEnded[g]
    }
    .unsuperseded().uncancellable().end()
```

- The span's facts that the queries answer stay in the model (`AdapterFreeze`: count, token, settled, awaiting, deferred). `.freezeAdmit` begins the flow, or signals `.admitted` to the instance the record names. `.freezeResume` drops a reference and, at the last one, signals `.lastResumed`. Both answer from the model in the same step, as today.
- The callers' barrier parks stay the host's (`.freezeSettled(g)`, `.freezeResumed(g)`). The span's rounds owe the host the releases (`flowHostRelease` in the host's after-step), with the payload rule of rev 1.1 unchanged.
- **Unchanged:** M4's rows f0 … f11 and their mutants (`2026-12-14-m4-debug-freeze-on-core.md` §4).

### 4.4 What the three need, and what is still out of reach

| Need | M1 | M2 | M4 |
|---|---|---|---|
| a model write per round (`inout M`) | the pop | the instance's phase and mark (`actions[id]`) | the record, `freezeEnded` |
| failure as a wake | — | the intake's error answer | the settle's outcome |
| request and timer together | — | — | the settle and the auto-resume |
| a signal | — (the model's entry suffices) | the disconnect's mark | admission, last resume, resume start |
| answering mid-flow (Q2) | — (a trigger) | the frame chain | — (callers park on host barriers) |
| `abandons` | — | marked `.pending` | — |
| a begin payload (#1321) | — | the envelope | — |
| owed effects on a frameless host | — | the answer, the count | waiter releases, `.freezeReleased` |
| late result by definition | — | the completion count | `freezeLateSettles` (tests) |
| a host effect for a call | the dispatch | — | — |

Nothing in the three needs a link that leads back, a body that awaits, or a signal from a link body. So far two gaps have been found and placed, not designed around. G1 (a non-plain begin input) is #1321's, and the begin payload of §3.4 covers it. E1 (P3's red cell) is an engine commit-order requirement. **No case the shapes can't express has been found yet.** If Review turns one up, it goes to the maintainer before any design around it.

## 5. Testing the design

- **P3 (the hardest case: M2's disconnect marking), run.** A throwaway patch at 5132e7f72 (`P3-signal-prototype.patch`) gives the gate a `.signal` wake, `.with` (set the carried value), `.keep` and `.exit(abandoning:)`, and adds `flowSignal`. A probe test on `FlowProbeMachine` plays the cells with holds, ×3:
  - **green:** marking a `submitting` instance keeps its submit in flight, and the result's round finds the mark (`submit cancelled=false`, then `completed marked=true`);
  - **green:** marking an `awaiting` instance ends it at once. Its await's worker is cancelled (`await cancelled=true`), and its result comes back late;
  - **green, the control:** today's `flowEnd(where:)` during the submit retires it (`submit cancelled=true`). That is P2's finding, and the opposite of the first cell;
  - **red: the marked `.pending` cell (`abandons`).** The abandoned await's worker never launches. By reading, `finishStep` files a staged request only for a record still live (`Flow.swift:2989–2990`, `guard var record = flows.records[id] else { continue }`). The exit removed the record in the same step, so the request is dropped silently. Turn itself can file and then end (P20), but the engine's staging can't. **Engine requirement E1:** an exit's `abandons` is filed before the exit's key end, in the commit's order (file, then end), and is never kept in the record. The red cell is its row, red first at the engine's base.

  The prototype carried the instance's mark in the carried value (`.with`), because a gate's body can't write the model. That is the mechanics' probe, not the API: §3.1 keeps the mark in the model (Q1).
- **Exactly one answer (Q2), one row per kind,** each in two arms (the caller already answered mid-flow, so the exit sends nothing; not yet answered, so the exit answers once):
  - the flow's `.done`;
  - a refusal or failure (`onFailure`);
  - a request's deadline;
  - the caller's cancel (read only before the answer);
  - the drain (`onDrain`);
  - a supersede;
  - the land's failure and closing (`landFailed`, `landClosed`);
  - a moved generation;
  - `flowEnd(where:)`;
  - the core's end (`flowEndAll`).

  Each row counts the caller's replies (exactly 1). A must-not-compile row (P3a's negative, under `-emit-sil`) pins the double answer.
- **The engine's own rows** (in the engine's PR): a step's seam checks per wake (drain, supersede, cancel before the answer, generation, fail-stop), signal delivery order, a postponed signal, `.keep`'s precondition, retiring a request on `.exit` and on a new `.request`, the request-and-timer race both ways, and `buildRefusal`'s new refusals. Each gets a `FlowMutations` switch, as the engine's rules have (`Flow.swift` header).
- **Acceptance:** M1, M2 and M4 rewritten on the shapes, one PR each, after the engine's. Also #1321's second PR: the join flow's side table (`parkResolverInputs`, `takeResolverInputs`, the `endedBeforeTake` tombstone and the drain special case) is deleted, its resolver inputs carried as the request's payload, and the "stated exception to §7.4 item 4" note on `KeeperJoinResolveAsk` removed. Their existing rows and mutants pass unchanged (§4.1–4.3). The hand-rolled keys `.inboundDrain`, `.action`, `.actionCompletions` (kept for the count's output), `.freeze` and `.freezeResume` go, except where a row names them.
- **Nothing here needs an exit test or a cloud run.** Mutants go to the cloud as usual.

## 6. Pull requests

1. The engine: the step link, signals, owed effects, the late result's definition and `FlowCall.name`, with §5's engine rows. `SwiftStateTurns` only.
2. M1 onto a flow. 3. M2 onto a flow (after #1632 merges as it is). 4. M4 onto a flow. Each is a behavior-preserving move, with its rows unchanged.

## 7. The checklist's rows

- **Sources read:**
  - #1637;
  - `Notes/solutions/2026-12-16-a-loop-that-writes-between-requests-is-not-a-flow.md` (P18);
  - `Notes/design/handler-principles.md` rules 2, 6 and 7;
  - `Notes/plans/2026-12-05-chain-api.md` (#954, the engine's rules);
  - `Notes/plans/2026-12-14-action-reply-fence.md` §2.2 (M1) and §5.3 (M2's lifetime table);
  - `Notes/plans/2026-12-14-m4-debug-freeze-on-core.md` (M4);
  - `Flow.swift`, `FlowBuilder.swift`, `FlowTripwire.swift` at 5132e7f72;
  - `AdapterMachine+Inbound.swift`, `AdapterMachine+Freeze.swift`, and #1632's `AdapterMachine+Actions.swift`;
  - `FlowEngineRuleTests`' `flowEnd(where:)` rows; P20.
- **Reach:** the engine's hosts are the keeper's machine (`LiveLandTurns`), the adapter's machine and the test machines. The step link and signals are opt-in per definition, so no existing flow changes. A land developer's resolver retry or paced action would reach the step only through a DSL that isn't in scope here (#1637 names it as a later need).
- **Precedent:** the gate already re-runs on each wake with a bound (`maxRuns`). The step is a gate whose body may write. The join's `repliesThroughHost` handoffs are the precedent for owed effects. `flowEnd`'s retirement of a request in flight is the precedent for `.exit` and a new `.request` retiring one.
- **Who can trigger it:** today only framework authors (the adapter, the keeper). A land author once a DSL exposes it.
- **Existing mechanisms:** `maxRuns` (the step keeps it; nil only for a definition that declares its own exit, as the drain does), the deciding tripwire and the commit tripwire, `flowEnd(where:)` and `flowEndStale`, barrier waits and `flowHostRelease`, generations (#1266).
- **Alternatives:**
  - leave the three as machine-level chains, the status quo (P18's design rule);
  - a back edge (`goto label`), refused because replay and the seam rules assume a forward index;
  - a step that may `await`, refused (reentrancy rule);
  - signals as model writes only (Q3's alternative, which leaves M2's `awaiting` cell to the host);
  - a compile-time check that a step's body writes: none found, since Swift can't tell an `inout` that is only read; this is a review rule.
- **Claims and their evidence:**
  - (a)–(h): **verified**, P1.
  - "today's only host-to-instance entry retires the request": **verified**, P2.
  - "a request filed and ended in one step launches cancelled": **verified**, P20 (rerun in P2).
  - "§4.2's marking cells play on a signal into a waiting instance": **verified** for `keep` and for the cancelling exit (P3, green ×3). The `abandons` cell is **red** on the prototype (P3), which gives engine requirement E1.
  - "M1 and M4 fit": on paper (§4.1, §4.3), checked by their PRs' unchanged rows.

## Probes

Probes: P1, P2, P3a, P3 — rev 0: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P1-engine-facts.sh`, `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P2-host-entry-ends.sh`, `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P3a-caller-token.sh` (with its two `.swift` files), `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P3-signal-prototype.sh` (with `P3-signal-prototype.patch`), each with its `.out` beside it.
- **P1:** `P1-engine-facts.sh`, output `P1-engine-facts.out`. A git grep at main 5132e7f72, no build. Facts (a)–(h) of §1 and the three hand-rolled keys, each with the lines it rests on: the gate's body by value (`Flow.swift:463–464`, `:2374`); `record.link += 1` at eight sites and no other write; a gate's failed request goes to `onFailure` (`:172–173`); `FlowGateStep`'s five cases; `inFlight` and `timerAt` apart (`:949`, `:964`); no `flowSignal`, and the host's picking entries all end (`:2089`, `:2136`, `:2165`); the frameless `flowRoute` discards its result (`:3357–3360`); `flowRouteLate` returns a `Bool` (`:2007–2011`); `FlowCall`'s `name` internal (`:207`).
- **P2:** `P2-host-entry-ends.sh`, output `P2-host-entry-ends.out`. At main 5132e7f72, built and run on the development Mac (macOS debug, Swift 6.4.2), ×3, all green: `FlowEngineRuleTests.flowEndRefusesTheWorkersAct` ("a picked instance's worker, kept with its request in flight, is refused its act") and `AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch` (both arguments). Today's only host-to-instance entry retires the request. A request filed and ended in one step launches its worker, cancelled.
- **P3a:** `P3a-caller-token.sh` with `P3a-caller-token-once.swift` and `P3a-caller-token-twice.swift`, output `P3a-caller-token.out`. `swiftc -swift-version 6 -emit-sil`, Swift 6.4.2 on macOS, standalone files. The once file compiles, and built and run it prints `1 1`. The twice file is refused: `error: 'token' consumed more than once`. The pinned 6.4.3 is the engine PR's must-not-compile row.
- **P3:** `P3-signal-prototype.sh` with `P3-signal-prototype.patch`, output `P3-signal-prototype.out`. At main 5132e7f72 plus the patch, built and run on the development Mac (macOS debug, Swift 6.4.2), ×3. Three cells are green: marking while submitting keeps the submit; marking while awaiting cancels the await's worker, and its result is late; the control, `flowEnd`, retires the submit. One cell is red: the marked `.pending` cell's abandoned request is dropped by `finishStep` (`Flow.swift:2989–2990`), so its worker never launches. That red cell gives E1 (§3.2, §5).
