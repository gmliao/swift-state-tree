# Plan: loops, a model write between requests, and signals in the flow engine (#1637)

Rev 0.1, plan only. Base: main at 5132e7f72.

**Rev 0.5, 0c (2026-12-17; base main a63677697):**
- **Rule 6's refusal now covers every flow (C4, this PR):** a step after a `.cancelContract` commit link is a build refusal (`end()` traps; `buildRefusal` names it for a hand-built definition), not only for a flow that replies through its host. §3.5's line now holds as written.
- **M2 and M4 stay machine chains too (§4.2's and §4.3's status):** a flow adds no lane, caller, commit or seam either needs. M4's resume requests are commands into the keeper's turn, which rule 7 doesn't allow as a link's request. The engine items they needed stay unbuilt until a consumer asks (§6).
- **M1 stays the machine chain (§4.1's status):** its dispatch is a turn-core effect the step already decided, with the outcome back as an input, so a flow would add nothing and would cost an engine addition and a background-work filter.
- **A step's own commit mark is held (§3.6):** the maintainer asks whether a committed instance may wait at all (rule 6: after the commit point nothing waits). §3.6 keeps the proposal agreed by Main and Review, `.committing()`, as the text the decision is made on; none of it is in the code until it is decided.

**Rev 0.4, PR 1b's spec (signals), agreed by Main, Review and the Codex track on 2026-12-17 before this text; base main 138d325c4:**
- **The maintainer's two decisions (on #1637):** Q-1b-1 (c), a separate entry `signalFlow(_:call:signal:)` whose signal type is fixed at the start; `flow(...)` is unchanged. Q-1b-2 (a), a step in a signal flow has a second body, `onSignal`, whose return type has no `.wait`, with `FlowError.waitOnSignal` as the erased path's backstop. §3.2.1 is the typed spelling: one generic builder with a sixth policy parameter, `Signals`, so the links and the exits aren't duplicated (P8).
- **Beyond Q-1b-2: no step wait in a signal flow** (§3.2.2). Both bodies of a signal flow's step return a type with no `.wait`, so no signal ever meets a parked caller. This narrows (a); the maintainer decided it on 2026-12-17 (S2', recorded on #1637), and the alternative stays named there as the way to relax it later.
- **A signal is never a run's own wake** (the Codex track's C3, Review's S2). While an instance's queue isn't empty, a new signal is appended to it, even at a step link. A non-signal own wake that a signal run's `.request`, `.open` or `.exit` consumes is counted (`flows.wakesConsumed`), not refused (§3.2).
- **The group is per definition** (Review's S3): the engine's index is keyed by (definition, group), and the bound must be at least 1 (a build refusal). A signal of the wrong type, or to an instance of another definition, is refused and counted before it is delivered or queued (`flows.signalsRefused`).
- **Deferred:** a trigger-started `signalFlow(_:trigger:signal:)`, until M4's PR needs one (no API ahead of its user).

**Rev 0.3, with PR 1a (Review's early read of the typed spelling, relayed by Main, 2026-12-16):**
- **The answer becomes unrepresentable twice, with a runtime refusal only as a backstop** (Rust/Tokio's `oneshot::Sender::send(self)`). `FlowStep.answer: FlowAnswerToken?` is a `~Copyable` token with an engine-only init, present only while the instance's caller is unanswered; `reply(_:)` consumes it and returns a `~Copyable` `FlowReply` that only the engine reads. `canAnswer` is dropped. The token and the wake are the body's own `consuming` parameters (`{ model, frame, step, wake, answer in … if let token = consume answer { … token.reply(v) } }`), and `FlowStep` is copyable (instance, call, now): a host in another module, as every real host is, can't partially consume a noncopyable step (P6). P4's single-module spelling, `consume step.answer`, is superseded. This replaces rev 0.1's engine-owned answer value; the engine still stages the reply with the caller's clear as one write of the round (X4), and a dropped token means "not yet", never "answered nil".
- **Presence comes from the staged caller**, so a second body run in one step after an answering run gets nil. D2's `callersAtStart` is read only by the settlement after a failed final check.
- **An answer can ride on any round but `.wait`** (`.request`, `.keep`, `.idle`, `.open`, `.exit`), and `owes:` on any. Rev 0.3's first text listed `.wait` too, which was wrong (Review's F2 on #1650): `.wait` parks the caller that an answer would release, so its static takes no `answer:`, and a `.wait` from an instance whose caller is gone is refused (`FlowError.stepWaitWithoutCaller`; owes and `then` dropped, writes kept). The erased initializer can still write `.wait` with an answer, so the engine checks the pair before it stages anything and refuses it (`FlowError.stepWaitWithAnswer`, answered to the caller; Review's G1); `answer` is `internal(set)`. The check covers every `then` a round refuses, not only that pair (fold 3): `.wait` with an answer, `.keep` on a result wake (`stepKeepAfterResult`) and `.wait` with no caller (`stepWaitWithoutCaller`) are all refused before the answer is staged, so a refused round never answers success. `.exit(_:abandoning:)` is its own static and takes no token: the engine answers a still-unanswered caller.
- **The erased path** carries the `FlowReply` unchanged; one that names another instance is a debug trap and, in release, `FlowError.stepAnswerForAnotherInstance`.
- **The backstop for a token kept past its round** (the body owns the token, so a deliberate swap into a captured box compiles, P6 (b)): a reply that finds its instance's staged caller absent or already answered is refused in both builds, `FlowError.stepAnswerWithoutCaller`, counted in `flows.staleAnswers`, so the caller is answered exactly once. The round's `owes` and its `then` are dropped and only then does the instance end, so a stale reply can't smuggle an owed effect out (mutants `staleAnswerRunsOwes`, `staleAnswerKeepsThen`). Its model and frame writes stay, as a failed final check's do: a rollback would snapshot the model every round, and copy-on-write then copies every collection the body touches (Review's probe on #1650: 200 rounds over a 200k-entry dictionary, 6 µs without the snapshot, 63 ms with it); § Limits. No debug trap, so its row runs as an ordinary test.
- **`resolves:` per link, `signals:` per flow** (PR 1b). A noncopyable wake accepts `default:` and a bare `case .signal:`; a multi-pattern label isn't implemented, so the wake has a copyable `kind` to group by (P5).
- **`step.now` is read lazily** (Review's F5): a round that never reads it samples no clock (D27), and a replay serves it from the record. Pinned by a replay row that feeds the live run's engine inputs to a fresh actor whose workers don't run.
- **D5's shape, confirmed:** the typed wrapper converts the erased wake in a named function (shapeC): a closure with inferred parameters that partially consumes a noncopyable value hits a compiler bug on 6.4 (P5, P6).
- **"Unrepresentable" claims about `~Copyable` are gated on the pinned toolchain.** P4 ran on 6.4.2 (the Mac) and on the 6.4.3 pin (Main's run in `swift:6.4.3-noble`, identical results); CI on the pin covers PR 1a's code.
- `reads:` (the body's behavior view) moves to PR 1c with M4, its first user.

**Rev 0.2 folds Review's triage of the second track's delta on rev 0.1:**
- D2 (required): settlement answers a caller from the step's start, so a begun instance whose first round answered still gets its abandonment reply.
- D5 (required): the payload rides in the wake as a non-optional opaque handle, with no presence to observe.
- D3: `.wait` is refused on a signal wake, plus the ordering row.
- D4: static helpers are qualified, plus the lint's fixtures.
- The nit at §3.4's comment.

**Rev 0.1 folds Review's NOT GO on rev 0** ("the shape is right"; Review's first track and the second track's triage, one comment on #1641). The fixes:
- P1: signal entries return `FlowEntryResult`.
- P2: the answer's value.
- P3: the postponed signal's semantics.
- P4: the replay contract for postponed signals and the begin payload.
- P5a–c: M2's fence, the request kind of a late result, and "unchanged from #1632".
- P6: `.idle` and retirement on `.open`.
- P7: E1's order in every walk.
- The "no carry-over" lint now covers captures, the frame and behavior writes.

X1–X4 (mini-2's compile probes, issuecomment-7769700165) are folded in: X1 and X2 make the capture lint required; X3 moves the caller's answer into the engine (P3b); X4 makes the answer the engine's staging, not an owed effect. New in this revision: G2, a request's result that isn't plain (M4's settled copy), raised in Decisions.

Q1 and Q2 are the maintainer's (2026-12-16). G1 is #1321's gap. P3 runs M2's disconnect marking on a prototype: three cells green, the `abandons` cell red (engine requirement E1). Engine lines (`Flow.swift`) are at that commit. M2's lines are at #1632's head f439a6973 (step 1, a draft). The maintainer's direction (2026-12-16): simple handlers stay one-shot, and anything complex goes through flows. So the engine should cover the shapes that #1312's M1, M2 and M4 hand-rolled as machine-level request chains (`Notes/solutions/2026-12-16-a-loop-that-writes-between-requests-is-not-a-flow.md`).

## Decisions first

- **Q1 (decided, the maintainer, 2026-12-16: (a)): a looping step makes one decision per round, and waits between rounds.** Each round obeys rule 6 on its own: it decides, and runs its effects and its reply, in one step. A wait between rounds is allowed. **Every round re-reads the current model; no decision or local carries over from the previous round** (precedent: gen_server, where each message is one complete decision). §3.1 "No carry-over" says how the API makes a stale carry-over impossible, and which residue is a review rule.
- **Q2 (decided, the maintainer, 2026-12-16: (a)): a flow may answer its caller once, mid-flow, and then carry on to its end with no caller waiting.** Precedents: Temporal's Update (accepted, then the workflow continues) and gen_statem's reply-and-`keep_state` (§2). M2's intake call (the frame chain) is answered in the submit's result step, and the instance then awaits a pending result with no caller. After the answer, the caller's cancel isn't read, as after a commit point. **The guarantee: exactly one answer per caller,** including on cancel, failure, deadline, drain, supersede, the land's failure and the core's end (`flowEndAll`). It reuses the turn core's `reply(to:_:after:)` semantics, which answer on every abandonment (`Runtime.closeRequest`; Gemini's G4 on #1632). **The engine owns the caller (X3, X4).** A round never holds the caller. It takes the answer token (rev 0.3: `consume step.answer`) and returns `token.reply(v)`. The engine sends that reply and clears the record's caller in the round's own staging, together. A settled step (a failed final check) drops both, so the caller is still on the record, and the settlement answers it with the abandonment answer (X4).
  - **Within a round, a second answer is unrepresentable:** `answer` is one field.
  - **Across rounds,** a round whose step has no token can't write an answer (rev 0.3: the token is present only while the caller is unanswered). A `FlowReply` that names another instance (the erased path) is the framework's refusal: a trap in debug, `FlowError.stepAnswerForAnotherInstance` in release.
  - **Why engine-owned rather than rev 0's token: it is the simpler of the two, and it removes X4's path.** The maintainer's bar (§3.1) wouldn't require it just to stop X3's deliberate swap into a captured `Mutex`; the capture lint flags that shape anyway. But it drops the `~Copyable` `FlowStep`, the `consuming` parameter and the rebind in every body, and it makes the answer the engine's staging. So a settled round can't lose an answer the way an owed one would (X4, an ordinary path, not a bypass).
  - **The type-level alternative, not taken:** a `~Copyable & ~Escapable` handle. P3b shows it can't be stored in a `Mutex` (refused: "'Mutex' requires that 'CallerHandle' conform to 'Escapable'"), and a second answer is refused at compile time. But its initializer needs `@_lifetime`, so the package would need `-enable-experimental-feature Lifetimes`. Without it the compiler refuses: "an initializer cannot return a ~Escapable result". The package enables no experimental feature today. Taking one is the maintainer's call, so it is listed, not chosen.

  §5 has a row per abandonment kind.
- **Q3: how does an outside event reach a waiting instance? Recommendation: a signal.** It is a plain value delivered to the instance's step body in the sender's step, by instance or by a group the definition derives from its begin value. The body decides what the signal means where it is: keep the request in flight (M2 `submitting`), end and cancel it (M2 `awaiting`), or re-arm a timer (M4's admission). The alternative is the model-only "signal": the host writes the model and the instance reads it at its next wake, as M1 does. That covers M1, but not M2's `awaiting` cell, where the signal must cancel the worker now (§4.2).
- **Q4: where does an instance's own state live? Recommendation, after Q1's answer: in the model, keyed by the instance (`model.actions[step.instance]`), never in a carried value.** A step body's only mutable input is `inout M`. The begin's value is read-only for the instance's life (the record's `call`, a `let`). So the round reads its phase and its mark from the current model, as #1632's result steps do. The rejected alternative was a carried `inout` value, which is Akka Typed's behavior state and gen_statem's data. It is a second place where a round's decision could outlive the round.
- **G2 (raised, not designed around): a request's result that isn't plain.** M4's settle returns the settled copy (`FreezeSettled.state: any StateNodeProtocol`, `AdapterMachine+Freeze.swift`). A request's result is a `FlowValue`, so it must be plain (`resolves:` checks it). Today the machine-level input carries it, and the settle's step writes it to the behavior's slot. #1321 covers a worker's *input*, not its output. Options:
  - (a) a **result payload**, symmetric to the begin payload. It is opaque to the body, which can only move it into an owed effect (the host writes the slot after the final check).
  - (b) the worker writes the slot itself and returns plain facts. That is a worker writing host state (rule 7: refused).
  - (c) keep M4's span as a machine-level chain.

  Recommendation: (a). It needs the maintainer, as G1's direction did.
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
          body: @Sendable (inout M, inout M.Frame, FlowStep, consuming FlowStepWake, consuming FlowAnswerToken?) -> FlowStepNext<M>)
          // no carried value (Q1); rev 0.3: the wake and the token are their own parameters (P6)

struct FlowStep {            // what the body is told
    let instance: FlowInstanceID
    let call: any FlowValue  // the begin's value, read-only
    // rev 0.3: `answer`, the token, is the body's own parameter: present while the caller is unanswered (Q2); `consume answer`, then `token.reply(v)` once
    // rev 0.3: `wake` is the body's own parameter: .first(payload:), .result(v, payload:), .failure(e) (only with `failures: true`), .timer, .released, .signal(v)
                             // `payload`: a non-optional `FlowOpaquePayload` (§3.4, D5)
    let now: TurnInstant
    let behavior: M.Behavior.StepReads    // only the reads the definition declares (`reads:`); no writes (§3.1)
}

struct FlowStepNext<M> {
    var then: Then           // .request(ask, deadline:, timer:), .idle(timer:), .wait(key, …), .keep(timer:), .open(value), .exit(FlowExit)
    var answer: FlowReply? = nil          // rev 0.3: `token.reply(v)`; staged by the engine in this round (X4)
    var owes: [M.Owed] = []               // host effects of this round, run by the host in this step after the final check
    var abandons: (any FlowValue)? = nil  // with .exit: a request filed and ended in this step (P20)
}

enum FlowTimerChange { case keep, rearm(TurnInstant), clear }
// .keep(timer:)  — only on a wake that isn't the in-flight request's result: the request stays in flight
// .idle(timer:)  — no request out: the instance waits for a signal or its timer (M4's settled span, P6)
// .open(value)   — on to the next link: a request in flight is retired, the timer cleared (P6)
```

- **No carry-over (Q1).** By construction:
  - the body is a `@Sendable` closure, so it can't capture a `var` (Swift 6 refuses the capture);
  - its only mutable parameter is `inout M`, the current model;
  - the begin's value is read-only;
  - the wake carries only the current event (a result, a signal's value), never an earlier round's.

  **The bar (the maintainer, 2026-12-16):** "the goal is that an agent can't write it wrong by accident; a deliberate bypass doesn't need blocking." These guards are like the `PlainData` and determinism lints: they catch honest mistakes, and a deliberate bypass is out of scope.

  Anything a round wants the next round to know, it writes into the model, where the next round reads it as current state. `@Sendable` still lets a closure capture a `Sendable` reference with mutable state (a `final class` holding a `Mutex`, or an actor; X1). The `inout M.Frame` is a second mutable input (X2). And a body can reach the behavior. So the rule has three parts, and the turn lint's flow rules gain a `step-body` check (SwiftSyntax, over the body's closure) for each:
  - **captures (X1, confirmed on mini-2: a captured `Mutex` carried round 1's value into round 2), as a free-identifier rule (Review's nit: syntax can't see types).** The lint (SwiftSyntax, over the step body's closure) flags every free identifier: a name the body uses but doesn't bind as a parameter or a local. Exceptions:
    - type names, and member access on a type (`Self.x`, `T.y`, `Foo.bar` with a capitalized base), so a static helper is written `Self.release(...)` (D4);
    - contextual members with a leading dot (`.released`, `.first(let p)`);
    - literals;
    - names a `// step-body: allow <name> — <reason>` comment on the link lists. Review reads those.

    That catches the accidental shapes (a captured box, a captured `Mutex`, a captured actor or closure) whatever their type. A worker's `run` may still capture its keeper and holds, as today. The body's dependencies come through `FlowStep`.
  - **the frame (X2: the `inout` frame itself can't escape, the compiler refuses; a copy stored in a captured `Mutex` can):** a host frame is per-step scratch, built for the entry and dropped with it. The lint flags storing the frame, or a value read from it, anywhere but the model and the round's own locals. With the capture rule, that covers the accidental route.
  - **the behavior:** a body sees only `M.Behavior.StepReads`, the reads its definition declares (`reads:`). A behavior write moves to `owes`, run by the host after the final check. M4's `freezeSlots.writeSettled` becomes the owed effect `.writeSettled(g, payload)` (G2).

  Review checks that a declared read isn't a decision carried between rounds.
- **One round per wake.** The body runs in one segment, under the deciding tripwire, so it can't wait and can't hand work to a later step: rule 2 holds per round. Its writes (`inout M`, its state) and its `then` are staged and filed at the commit, as a gate's request is (MF-3).
- **The seams.** Each wake passes the same seam checks as a gate's wake: the drain, supersede, the caller's cancel while there is a caller, the generation, and the final fail-stop check. A signal wake passes them too, in the sender's step.
- **`.keep(timer:)`** is allowed only on a wake that isn't the in-flight request's own result. It leaves the request in flight, and the timer as `FlowTimerChange` says. It is M2's `submitting` cell and M4's admission while the settle is out.
- **`.idle(timer:)`** is for a round with no request out: the instance waits for a signal or its timer. It is M4's span after its settle succeeded, where the auto-resume timer stays armed (P6). After a result, `.keep` is refused (the request is done), and `.idle` is the spelling.
- **`.open(value)` retires** a request still in flight (its worker cancelled, its result late) and clears the timer before the next link runs (P6). M4's span moves to "resume" with neither out, but the rule holds for any definition.
- **A new `.request` or `.exit` while a request is in flight** retires that request with its key, as `flowEnd` does. Its worker is cancelled and its result comes back late. This is redux-saga's `race` loser.
- **`.request(ask, deadline:, timer:)`** arms the request and the timer together. Whichever comes first wakes the body (d).
- **Exactly one answer (Q2; X3, X4).** The engine keeps the caller on the record, and a round only names a value (`answer`). The engine stages the reply and the clearing of the caller as one write of the round, so a settled round drops both and the settlement answers the caller with the abandonment answer. **Settlement reads the caller from the step's start, not from the staged record (D2).** Today it recovers the caller from the live record, the staged write or the staged removal (`Flow.swift:3063–3074` at 5132e7f72). A begun instance has no live record, so a first round that answers clears the only caller it has, and a failed final check would then send nothing. The step therefore keeps `staging.callersAtStart: [FlowInstanceID: InputID]`: each touched instance's caller as it stood when the step first touched it, the begin's caller for a begun one. A settled step answers every caller in that map whose reply it dropped, once. An `.exit` in the answering round finds no caller and sends nothing more. The value is the caller's reply: M2's frame chain gets `true`, its `.success(true)` (P2). Every exit that finds the caller still on the record answers it with the exit's value, as today's exits do. P3a (rev 0's token) and P3b (the `~Escapable` alternative) are kept as the evidence for this choice.
- **`failures: true`** delivers a failed request as `.failure(e)` instead of taking `onFailure` (c). A deadline still takes `onFailure`.
- **Forward only, as replay sees it.** A round is one step, driven by one typed input (a result, a timer, the sender's input), so #612's replay of typed inputs replays it. The link index still only moves forward (`.open` moves to the next link). A loop is a link that runs again, as a gate already does, not a link that leads back.

### 3.2 Signals

```swift
FlowDefinition.signalGroup: (@Sendable (any FlowValue) -> String)?    // from the begin's value; nil: none
mutating func flowSignal(_ instance: FlowInstanceID, _ signal: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult
mutating func flowSignal(group: String, _ signal: any FlowValue, _ frame: inout Frame, _ turn: inout Turn<Self>) -> FlowEntryResult
// FlowEntryResult.signalled: the instances the signal reached (run now or postponed); its `owed` and `handoffs` as every entry's (P1)
func flowInstances(group: String) -> [FlowInstanceID]   // reads; the host reads each one's facts from the model
```

- **Delivered in the sender's step, in instance order.** It is synchronous and deterministic, and the sender's input is what replay replays.
- **To an instance at a step link**, the body runs with `.signal(v)` now.
- **To an instance elsewhere** (a `.prepare` in flight, a `.gate`, a link before its first step link), the signal is postponed, as gen_statem's `postpone` is (P3):
  - **FIFO, in the record:** `record.signals: [any FlowValue]`, which is plain, so it is model state.
  - **Bounded:** the definition's `signalBound` (default 8). One more ends the instance with `FlowError.signalBound`, the framework's answer to its caller.
  - **Delivered once,** at the next step link's first run, before that run's own wake. Each postponed signal is removed as it runs.
  - **The composition (Review's should on rev 0.1):** the step's runs are a sequence of wakes over the staged state, all in one step. First come the postponed signals, oldest first, then the run's own wake (`.first`, or the result that brought the instance there). Each run sees the model and the staging the previous run left.
    - **A signal run may not return `.wait` (D3).** A barrier wait belongs to a link's own wake. A signal run that returns one is the framework's refusal (rev 0.4.1: a uniform refusal in both builds, below). Statically, the typed builder's signal wake has no `.wait` in its return type. Rev 0.4: no run of a signal flow's step may return `.wait`, its own wake included (§3.2.2). The erased check is one more arm of the pre-stage chain (`Flow.swift:2643–2647`, with `stepWaitWithAnswer`, `stepKeepAfterResult` and `stepWaitWithoutCaller`): a uniform refusal in both builds, never a debug trap, so its row runs in debug as in release (rev 0.4.1, Review's should on #1658). It has its own `FlowMutations` switch (`waitInSignalFlowStagedFirst`), and the error is renamed `FlowError.waitInSignalFlow` (Review's nit: it no longer refuses only a signal run). This replaces rev 0.1's "debug trap, error in release" for this check.
    - **Rev 0.4: a signal is never the own wake** (the Codex track's C3). While the queue isn't empty, a signal that arrives is appended to it (FIFO, counted against the bound), even when the instance is at a step link. Only a non-signal wake (`.first`, `.result`, `.failure`, `.timer`) is a sequence's own wake. Otherwise a signal that arrived behind a backlog, at a step link with a request out, would run as the own wake, and an earlier signal's `.request` would consume it unseen. So with A, B and C queued, A's request out, and D arriving: D goes behind C. At the result's run, B, C and D run before the result. If B requests, C and D stay queued for that request's result. If B opens, C and D are carried to the next step link. If B exits (or `exitAbandoning`), C and D are dropped and counted. The runtime check behind this: when the own wake's body runs, the queue is empty (a debug assert; mutant `ownWakeBeforeQueue`).
    - A run that returns `.keep` or `.idle` lets the next wake in the sequence run. Its timer change is applied, and a later run may change it again.
    - A run that returns `.request`, `.open` or `.exit` ends the sequence. Its result is the step's. The run's own wake is consumed and doesn't run. Rev 0.4 (Review's S2): it is counted, `flows.wakesConsumed`. A consumed `.result` drops its value, and a consumed `.result` or `.first` releases its opaque payload unread (§3.4). It is counted, not refused: a cancelling signal that exits while a result waits behind it is the supersede it means to be, M2's `awaiting` cell made one wake earlier. A flow that declares `mustArrive` never postpones, so it never consumes a wake this way.
    - Signals still queued when a sequence ends this way stay queued for `.request` and `.open`: they are delivered at the next step link's first run, or at this link's next wake. For `.exit` they are dropped and counted (`flows.signalsDropped`).
    - An `answer` set by any run in the sequence is the round's one answer. A run after an answering run gets no token, so it can't answer again (rev 0.3; §3.1).
  - **Ordered against results** by the core's input order. A signal's sender input and a result input step in the order the core takes them. A postponed signal is always delivered before any wake that comes later.
  - **Dropped and counted when the instance never reaches a step link:** it exits, fails or is ended first (`flows.signalsDropped`). A signal has no caller, so nobody is answered.
  - **A definition that needs every signal** declares `signalsMustArrive` (rev 0.4: `signalFlow(…, mustArrive: true)`, §3.2.1). The builder then requires its first link to be a step link and every later non-step link to come after its last step link, so a signal can't be postponed, only dropped after the end. M2 and M4 declare it; their links are all step links.
- **E1, the commit order for `abandons` and every walk** (P3 red; P7). An exit's abandoned request is filed while the instance's key is live. It is then retired at once (in `flows.retiring`, so its late result routes as a late result, not unmatched). Then the key ends, and only then is the record dropped. This is P20's Turn order. `finishStep` today drops the removed records and ends their keys before it files the step's requests (`Flow.swift:2927–2955` at 5132e7f72), so an abandoned request finds no record (P3's red cell). The same order holds in `flowEndAll`'s walk and in `flowEnd(where:)`, and in the retirement bookkeeping of the removed records' loop: what an instance filed in its last step is retired by the same walk that ends its key, never left unfiled.
- **A host's entry, never a link body's.** A body signalling another instance would re-enter the engine inside a step, so the deciding tripwire traps it, as it traps a request filed between validate and apply.
- **The group is the engine's.** It is written at the begin and removed at the exit, so the host keeps no index and no end hook (#1632's `actionsBySession` goes). Rev 0.4 (Review's S3): the index is keyed by (definition, group), so two definitions that both group by a session's ID don't share a namespace. The erased entries take the definition by its start or its index, never its name: `flowSignal(_ start:, group:…)` / `flowSignal(definition: Int, group:…)`, `flowInstances(definition:group:)`, the start checked as `flowBegin` checks it (index and registration token). `FlowSet.add` doesn't refuse a duplicate name (`FlowBuilder.swift:876–883`), so a key by name would let two definitions share a group namespace again (rev 0.4.1, Review's should on #1658). The group function is `@Sendable (Call) -> String`, pure, evaluated once at the begin.
- **Rev 0.4, the entries' refusals** (Q7; the Codex track's C5). An entry by instance checks the instance's definition: the typed entry checks it is the start's definition, and the erased entry checks that the definition takes signals and that the signal passes its `FlowTypeCheck`. A mismatch is refused and counted (`flows.signalsRefused`) before anything is delivered or queued, as `stepAnswerWithoutCaller` is: a host value, never a trap. So the `preconditionFailure` in `typedWake` for a plain definition's `.signal` stays unreachable. It stays as the engine-invariant backstop (as `flowCast` is), its message reworded: "a plain definition's step got a signal: the entry refuses it".
- **Rev 0.4, the bound:** at least 1. Zero or a negative bound is a build refusal, as is `mustArrive`'s link layout. Rev 0.4.2 (#1663, the Codex track's must; Review's fix, Main's call): `end()` traps on both, as on its other build checks, so no refused signal definition exists, and `FlowDefinition.buildRefusal` names the same for a hand-built definition (its rows test that predicate).

### 3.2.1 The typed spelling (rev 0.4; Q-1b-1 (c), Q-1b-2 (a))

```swift
package protocol FlowSignalPolicy { associatedtype Signal: Sendable }
package enum FlowNoSignals: FlowSignalPolicy { typealias Signal = Never }   // Never is PlainData, not FlowValue
package protocol FlowTakesSignals: FlowSignalPolicy where Signal: FlowValue {}
package enum FlowSignals<S: FlowValue>: FlowTakesSignals { typealias Signal = S }

package struct Flow<M, Origin, Call, Carried, Waits, Signals: FlowSignalPolicy>   // a sixth parameter, as `Waits` is
static func flow<Call>(_ name: String, call: Call.Type) -> Flow<Self, FlowCaller, Call, Call, FlowCallerWaits<Self>, FlowNoSignals>
static func signalFlow<Call, S>(_ name: String, call: Call.Type, signal: S.Type,
                                group: (@Sendable (Call) -> String)? = nil, bound: Int = 8, mustArrive: Bool = false)
    -> Flow<Self, FlowCaller, Call, Call, FlowCallerWaits<Self>, FlowSignals<S>>

extension Flow where Signals == FlowNoSignals { func step(…) }        // today's two overloads, unchanged
extension Flow where Signals: FlowTakesSignals {                     // the same two, each with a required onSignal
    func step<Ask, Resolved, Next>(_ label: String, resolves:, yields:, maxRuns:, failures:, run:,
        _ body: (inout M, inout M.Frame, FlowStep, consuming FlowStepWake<Resolved, Never>, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Ask, Next, FlowNoWaits>,
        onSignal: (inout M, inout M.Frame, FlowStep, Signals.Signal, consuming FlowAnswerToken?)
            -> FlowStepTo<M, Ask, Next, FlowNoWaits>) -> Then<Next>
}
// FlowEnding gains `Signals` too; end() splits: TypedFlow<M, Origin, Call> for FlowNoSignals,
// TypedSignalFlow<M, Origin, Call, S> for FlowSignals<S>. FlowSet.add on a TypedSignalFlow returns
// FlowSignalStart<M, Origin, Call, S>: a FlowStart (`.start`, for flowBegin) and the typed entries
//   flowSignal(_ start: FlowSignalStart<…, S>, instance:, _ signal: S, …) / flowSignal(_ start:, group:, _ signal: S, …)
```

- **One builder, one split.** Every builder extension today leaves `Signals` unconstrained, so validate, gate, prepare, apply, wait and every exit are shared as they are, and `Then<Next>` carries the policy. Only `step` splits, by two extensions: `where Signals == FlowNoSignals` and `where Signals: FlowTakesSignals`, a refining protocol, so no method needs a generic of its own (P8 u2, u3). The commit links that move `Waits` to `FlowNoWaits` keep `Signals`. `FlowEnding` gains the parameter, every exit transition threads it, and `end()` has two constrained overloads over one shared assembly of the definition (Review's G1, the Codex track's C1; P8 u9–u13). The cost: the 11 spellings of `Flow<…>` outside `FlowBuilder.swift` (8 in `TransportAdapter+Flows.swift`, 3 in the turns' tests) gain the parameter; `FlowEnding<` has none outside. `TypedFlow` and `FlowStart` keep three parameters (27 spellings untouched).
- **Rejected:** a wrapper `SignalFlow` that forwards every builder (the duplication the maintainer ruled out); the signal type in `Origin` (`FlowSignalCaller<S>`), which needs a twin of every `Origin == FlowCaller` extension; `Never: FlowValue` for `FlowNoSignals` (the Codex track's C2), which would make the `Ask: FlowValue` overloads visible to a step that files no request.
- **`onSignal`** gets the signal as a plain copyable value, not a wake, and the answer token, because any run of the sequence may answer (§3.2, rev 0.3). It is required on every step of a signal flow: a default would hide a missed case, and a step that ignores signals says `.keep()`. `.keep` with no request out means "stay as you are", and the next wake still comes (a row).
- **The erased link is unchanged:** `FlowLink.step` keeps one body, and the typed wrapper routes the erased `.signal(v)` to `onSignal` and every other wake to `body`. The main body's wake stays `FlowStepWake<Resolved, Never>` in both kinds, and a switch over it needs no `.signal` case (P8 u1).
- **`.wait` moves:** `FlowStepTo.wait` and `FlowGate.wait` / `wait(until:)` move into an extension `where Waits == FlowCallerWaits<M>`, taking `M.BarrierKey`, and the `as? M.BarrierKey` casts in the erasure go. A post-commit link and both bodies of a signal step then can't spell `.wait` at all, not even with a `Never` key (P8 u4, u4b, u5; P9 against the built module).
- **Group, bound, `mustArrive`:** parameters of the entry, so the signal settings sit where the signal type is declared, read in one place at the flow's head (Main's call). `FlowEnding.generation` shows that a chained modifier typed on `Call` would also work; the entry was chosen for reading, not out of necessity.
- **Deferred:** `signalFlow(_:trigger:signal:)`, until M4's PR needs it (the Codex track's Q4).

### 3.2.2 Beyond Q-1b-2: no step wait in a signal flow (rev 0.4; decided 2026-12-17, S2')

Q-1b-2 (a) as decided removes `.wait` from `onSignal`. Rev 0.4 also removes it from the main body of every step in a signal flow: both bodies return `FlowStepTo<…, FlowNoWaits>` (P8 u4b).
- **Why:** a step that returned `.wait` parks its caller at the barrier, and a signal can arrive there. If `onSignal` then answers, opens or requests, something must remove the barrier wait and ignore its late release (`Flow.swift:1741`, `:1814`, `:3035–3067`): a new path with its own rows (the Codex track's C3). With no step wait in a signal flow, no signal meets a parked step.
- **The cost:** a signal flow that needs a barrier wait puts it in a gate. A signal that arrives at a gate is postponed, as at any non-step link. The gate's wait and release are unchanged, and if its wait times out (`onFailure`), its queued signals are dropped and counted (a row).
- **A limit this leaves:** with `mustArrive`, a gate can only come after the last step link (§3.2), so a signal flow can't both need every signal and wait at a barrier before its steps. Neither M2 nor M4 needs that (rev 0.4.1, Review's nit on #1658).
- **Nobody loses anything today:** §4.2's M2 steps and §4.3's M4 steps return no `.wait`. M4's parks are the host's waiters, not a step's (§4.3).
- **The alternative, the way to relax it later:** a parked step counts as "elsewhere". Its signals are postponed until the release and delivered before the `.released` own wake, so no wait is ever removed. Its cost: a signal can't end a parked caller's wait now. The maintainer chose the narrowing (S2', 2026-12-17, on #1637); this alternative is the path if a consumer later needs a step wait in a signal flow.

### 3.3 What the host gets back

- **`FlowEntryResult.owed`:** each round's owed effects, with their instance, handed back by every entry (begin, route, timer, resume, **signal**, end) in the step, after the final check (P1). The host runs them, as the join's handoffs are run (rule 6, `repliesThroughHost`). The frameless `flowRoute` returns the result instead of a `Bool` (f).
- **`flowRouteLate` returns a `FlowLateResult`: the definition, the link label, and the request's kind** (g; P5b). The kind is the filing's own tag: `FlowAsk`'s `kind`, a plain `String` the filing round sets and the engine keeps with the request in `flows.retiring`. A late submit and a late await of M2's one step link are told apart by it. The host does its accounting with no instance: M2 counts a late `await`, never a late `submit`.
- **`FlowCall.name` becomes `package`** (h). The host's `flowEffect` can then map a definition's call to its own effect: M1's dispatch, which must run on the adapter's actor, not in a worker.

### 3.4 Payloads in the wake (#1321; D5; G2's option (a))

```swift
mutating func flowBegin(_ definition: Int, caller: InputID?, value: any FlowValue, payload: (any Sendable)?, _ turn: inout Turn<Self>) -> FlowEntryResult
// the begin's round:  wake .first(payload: FlowOpaquePayload)       — non-optional
// a result's round:   wake .result(value, payload: FlowOpaquePayload) — non-optional; for a request whose worker returned one (G2)
struct FlowOpaquePayload: ~Copyable { /* no accessor, no presence test */ }
// its only uses, both consuming:
//   FlowAsk(ask, payload: consume payload)      — into the request the round files (the worker reads FlowWorker.payload)
//   M.Owed.carrying(effect, consume payload)    — into an owed effect the host runs after the final check (G2)
```

- **No decision can see it, or see whether it is there (D5).** The handle is non-optional, has no accessor and no presence test, and its only uses move it into a request or into an owed effect. Both run outside the decision: the worker runs the request, and the host runs the owed effect after the final check. Live, the engine backs the handle with the real value. On replay it backs it with an empty one. The body's decisions are the same either way, because they can't read it, and replay runs neither the worker nor the owed effect. Rev 0.1's `FlowOpaquePayload?` let a body test presence, and M4's `step.resultPayload!` would trap on a replay that passed none. Both are gone.
- **`~Copyable`, so it moves once.** A round that moves it nowhere drops it (the live value is released; the rows check it with a weak reference).
- **The begin payload is #1321's input side** (M2's envelope). **The result payload is G2's option (a)** (M4's settled copy). If the maintainer answers G2 otherwise, `.result` keeps its `payload:` for the begin's symmetry, and M4 alone changes. The engine's shape doesn't.
- **It is never in the record or the model,** so replay and `@PlainData` are untouched. A later round has no way to reach it: no carry-over (Q1).
- **Rows (engine PR):**
  - an ended-at-begin instance never launches its payload's worker;
  - a payload a round moves nowhere is released (a weak reference's probe);
  - **an absent-payload replay of a begin, and of a result with a payload** (D5): the same rounds run with an empty handle, the same decisions and model writes, no trap. The worker and the owed effect don't run;
  - a must-not-compile check that a body can't read the handle or store it: no accessor, and `~Copyable` and not `PlainData`, under `-emit-sil`.

### 3.5 What stays

- **Rule 2:** a step body is validate and apply in one closure, under the deciding tripwire. `.validate` keeps its separate decision for one-shot links.
- **Rule 6:** a step can't follow a `.cancelContract` commit link, in any flow (rev 0.5: `end()` traps, and `buildRefusal` names it for a hand-built definition; before 0c only a flow that replied through its host was refused). A step's own commit is §3.6's question (held). Owed effects run only when the step didn't settle (`side.failure == nil`, #1413). Setting `answer` answers the caller and clears it, so its cancel has nothing left to read; it isn't a commit.
- **The framework's seam checks (#954):** every wake, signals included.
- **Seams are read at entries** (rev 0.5, #1683): begin, resume, result, timer, signal and input turn. Links opened in one segment share the entry's seams; only the generation is read per link (#1266).
  - A link that must not run after its own flow's earlier link set the drain checks the drain itself.
  - A host-wide end that must stop links within a segment uses the generation fence (the join start's `.generation`, which the teardown moves).
  - A per-link drain or cancel read wouldn't close the race with a cancel flag set from another thread, which can flip right after the check. It would move MF-1's commit point and the join's commit step.
  - P1683 is the probe. `FlowSameSegmentTests` pins every link kind, with controls, and `FlowSignalTests.openWithEmptyTailRunsTheNextLink` (1c55c9bdd) pins the signal case.
- **#612's replay (P4):** typed inputs only.
  - A signal, run now or postponed, is replayed by replaying its sender's input. The postponed queue is plain record state, rebuilt by the same inputs.
  - A begin payload and a result payload are opaque to every decision (§3.4, G2). A replay that passes none gets the same decisions. Only the worker, which replay doesn't run, sees them.
  - The keeper's flows use neither today. A keeper flow that adopts one keeps this contract by the type, with no replay rule of its own.
- **The gate:** it stays, read-only, for every wait that writes nothing (the lane links, the join's takeover). Review asks of every step link whether its body writes. A step that never writes is a gate.
- **Handlers stay one-shot** (the maintainer's direction). A step is for flows.

### 3.6 A step's own commit (rev 0.5, 0c): held

**Status: held.** The maintainer asks whether a committed instance may wait at all (handler-principles rule 6: "after the commit point nothing waits"). A mark that the expiry and the generation compare skip makes a post-commit wait legal, so nothing below is in the code until that is decided; what B3-1c's `joinStart` waits for after its commit decides its shape. Only C4 (§3.5) ships with rev 0.5. The proposal, as Main and Review agreed it before the question:

A step link has no commit link of its own: §3.5 refuses a step after a `.cancelContract` link, so a step flow that decides at a round (B3-1c's `joinStart`: its `.first` commits, owes `.mapSession`, and idles for the session's later inputs) had no way to say so. Before 0c, the engine ended such an instance at the next expiry or epoch move, whether its caller was answered or not (P0c-1..4).

- **The spelling:** `.committing()`, a modifier on the round's result (`FlowStepNext` and the typed `FlowStepTo`): `.idle(timer: …, owes: [.mapSession]).committing()`. It needs no allocation and no new state on `FlowStep`, and it stages with the round. The rejected alternative, `step.commit()` on the body's `FlowStep`, needs a reference cell per round that the engine reads after the body and a refused round discards.
- **Where it is legal:** `.idle`, `.keep`, `.request` and `.open`. A `.wait` that carries it is refused before anything is staged, in debug and release (`FlowError.stepWaitCommitting`), as `waitInSignalFlow` is: a committed caller can't park. An exit is the instance's end, so the mark means nothing there; a debug assertion, and in release the mark is ignored.
- **Why `.wait` and `.exit` aren't excluded by the type:** the modifier would have to return a wrapper that only the four statics accept, which needs a phantom parameter on every `FlowStepTo` spelling (every step link, every host's body type). That isn't cheap for two cases the engine refuses at their first run.
- **What it sets:** `FlowRecord.committed`, plain data (in `_plainDataCheck`), set by a round that isn't refused, in the staged record, so a step that settles drops it with the round's owed effects. Never cleared: a later round without the mark, a timer or a signal round, leaves it set.
- **Who reads it:** `isPastCommit`, the one test that the caller's cancel (`callerCancelled`), the generation compare (`staleGeneration`, `flowEndStale`) and the expiry's `flowEnd(where:skippingCommitted:)` read. A marked instance is past its commit for each of them.
- **Explicit only:** no answer implies a commit. A round that answers clears the caller (§3.5), so the caller's cancel has nothing to read; a generation move still ends an unmarked instance that answered mid-flow (C-R5).
- **Rows (proposed; C-R7 is `FlowStepAfterCommitTests`, in this PR):** C-R1, a marked `.first` of each legal shape survives `flowEnd(skippingCommitted: true)`, which returns its ID; C-R2, the mark survives a signal round and a later timer round (joinStart's shape); C-R3, an epoch move and `flowEndStale` past the mark: kept; C-R4, the caller's cancel after a mark whose round didn't answer isn't read; C-R5, an unmarked mid-flow answer isn't a commit; C-R6, a refused marked round and a marked round whose step settles leave no mark and no owed effect; C-R7, the general refusal (the predicate, the begin's `refusedDefinition`, and `end()`'s trap, an exit test); C-R8, `.wait` with the mark refused in both builds, `.exit` with it an assertion (exit test, debug) and ignored (release row); C-R9, monotone: a plain round after the mark keeps it. Each marked row has its unmarked control, which ends as P0c-1..4 did.
- **Mutants (`FlowMutations`, run in the cloud; K4 `stepAfterCommitHostOnly` is in this PR):** K1 `commitMarkIgnored` (C-R1..C-R4, C-R9); K3 `signalRoundClearsMark` (C-R2); K4 `stepAfterCommitHostOnly` (C-R7's begin row); K5 `markWrittenUnstaged`, the mark kept and the owed effects dropped on a settled step (C-R6); K6 `markFromEachRound`, a round without the mark clears it (C-R2, C-R9). K2, "a refused round still marks", has no mutant: a refused round always ends its instance, so a mark it set can't be observed.

## 4. M1, M2 and M4 on the new shapes (acceptance on paper)

### 4.1 M1, the post-join drain

**Status (rev 0.5): M1 stays the machine chain; this section is the record of the move it doesn't make.** The drain's request is the dispatch, `Effect.inboundDispatch`. `perform` routes the popped frame into the land (`keeper.handleClientEvent`, in the land's own turn) or into the adapter's own intake (`sendAndWait(.actionReceived)`). It returns `.inboundDispatched`, a completion that no decision reads. So it is a turn-core effect the pop's step already decided, and its outcome comes back as an input (Cmd/Msg; Review, 2026-12-17). It is not a flow request, which comes before the decision. The chain already has the shape the phase split asks for:
- the pop is in the step;
- one dispatch is filed under the drain's own key;
- each result's step re-reads the queue.

As a flow, it would gain no lane, caller, commit or seam. It would cost an engine addition, because no builder spelling files a request that the host performs instead of a worker (`step(_:resolves:…)` requires `run:`, and `flowRun` traps on a link without one). It would also need a filter in `AdapterMachine.hasBackgroundWork`, which counts every non-membership flow instance and would make the lag sync's idle barriers wait on inbound drains.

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

**Status (rev 0.5): M2 stays the machine chain (#1632, as merged).** The shape below is the record of a move it doesn't make. As a flow it would gain nothing the chain lacks:
- it takes no lane and has no commit;
- it would be `.unsuperseded().uncancellable()` on a host whose `flowIsDraining` is `false`, so no seam fires that the chain lacks;
- the chain already answers the intake caller mid-chain, keys each action by its id, re-reads the model on each result, and handles the marking, the abandoned await and the late completion.

The move would cost several additions for the same behavior:
- the engine's `FlowLateResult` (§3.3 g, unbuilt);
- the begin payload for the envelope;
- a signal group per session for the marking;
- new sanctioned keeper calls in the link-worker await lint (#1686);
- a filter in `AdapterMachine.hasBackgroundWork`.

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
        let intake = step.call as! ActionIntake
        let id = step.instance
        switch (model.actions[id]?.phase, step.wake) {
        case (nil, .first(let envelope)):                                    // the begin payload (D5): moved, never read
            model.actions[id] = ActionInstance(phase: .submitting, connectionEnded: false)
            return .init(then: .request(FlowAsk(ActionAsk.submit(intake), payload: consume envelope), deadline: nil, timer: nil))
        case (_, .signal(ActionSignal.connectionEnded)):
            model.actions[id]?.connectionEnded = true
            if case .awaiting? = model.actions[id]?.phase {                  // its await's worker is cancelled: the slot is read
                model.actions[id] = nil
                return .init(then: .exit(.done(false)))
            }
            return .init(then: .keep(timer: nil))                            // submitting: the submit runs on
        case (.submitting?, .result(.submitted(.completed(let r)))):
            let marked = model.actions.removeValue(forKey: id)!.connectionEnded
            return .init(then: .exit(.done(true)), answer: true, owes: marked ? [] : [.actionAnswer(intake, .success(r))])
        case (.submitting?, .failure(let e)):
            let marked = model.actions.removeValue(forKey: id)!.connectionEnded
            return .init(then: .exit(.done(true)), answer: true, owes: marked ? [] : [.actionAnswer(intake, .failure(e))])
        case (.submitting?, .result(.submitted(.pending(let seq)))):
            if model.actions[id]!.connectionEnded {                          // P20's cell
                model.actions[id] = nil
                return .init(then: .exit(.done(true)), answer: true, abandons: ActionAsk.await(seq))
            }
            model.actions[id]!.phase = .awaiting(seq)
            return .init(then: .request(ActionAsk.await(seq), deadline: nil, timer: nil), answer: true)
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
| intake `.completed`, not marked / marked | `answer: true` plus `.exit`; the answer is owed only when not marked |
| intake failure, not marked / marked | the `.failure` wake (`failures: true`), the same two outcomes |
| intake `.pending`, not marked | `.request(.await)`, `answer: true` |
| intake `.pending`, marked | `.exit` plus `abandons: .await(seq)`: filed and ended in one step, launched cancelled (P20) |
| await result | owed answer and `.actionFinished`, then `.exit` |
| marking a `submitting` instance | `.signal` → `.keep`: the submit runs on |
| marking an `awaiting` instance | `.signal` → `.exit`: its request is retired, its worker cancelled, the result comes back late |
| a late result | `flowRouteLate` names `action`/`action`; the host emits `.actionFinished` (the completion count) |

- **The answer is a host effect, fenced in the host (P5a).** `owes` run after the engine has ended the instance's key, so an emit under `.flow(id)` would be dropped (`emit(_:for:)` drops an output whose key isn't live, `Turn.swift:321–329`). M2's `.actionAnswer` is an owed effect. The host encodes and enqueues it in the step's own segment, behind #1632 F2's fence (Review on #1632): the session isn't in `endedSessions ∪ inboundClosedSessions`. F2 isn't on #1632's head f439a6973 yet; M2's move follows #1632 as merged.
- **`.actionsEnd(SessionID)` becomes `flowSignal(group: sessionID.rawValue, .connectionEnded)` at every site where #1632, as merged, ends a session's actions** (P5a). That is `endSessionOwnState`'s two callers, plus each site F2's fold adds, the supersede's `.actionsEnd(old)` among them.
- `pendingActionCountForTesting` counts the session's group instances whose `model.actions[id]` is `awaiting`.
- The intake call stays `sendAndWait(.actionReceived, .ignoresCancel)`; its step begins the flow with the call's caller.
- **Unchanged from #1632 (as merged), not from main** (P5c): rows m2-1 … m2-9, q1, q2 and d1, and the three mutants of the #1312 plan's §5.3. Main differs from #1632 in places M2's move keeps as #1632 has them: profiling moves to `flush` (#1632 F3), and the stale intake answer is dropped unencoded (m2-7, accepted on #1632).

### 4.3 M4, the debug freeze

**Status (rev 0.5): M4 stays the machine chain.** The shape below is the record of a move it doesn't make, and it no longer fits the rules. Its resume step `.request`s `keeperResume`, `resumeSync` and `joinSync`. Rule 7 allows a request whose answering machine changes its own state in its own commit, so the keeper's own turn isn't what excludes them. They are commands because they carry out the freeze's decision, which is already made, instead of settling one that is pending. `joinSync` and `keeperResume` return only a completion, and `resumeSync` returns `continues`. Under `handler-principles.md` rule 7's limit, a link's request only reads or asks, so each would become an owed command whose completion returns as a signal. That needs a trigger-started `signalFlow` (deferred since rev 0.4), `reads:` and G2's non-plain result payload. The chain already has the shape: one effect per step under `Key.freeze` and `.freezeResume(g)`, the auto-resume timer, and each result as an input whose step re-reads the record. The host-state reads its effects still make are #1687's.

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
            return .init(then: model.freeze?.settled == nil ? .keep(timer: .rearm(step.now + model.freezeAutoResumeTimeout))   // the settle is out
                                                            : .idle(timer: .rearm(step.now + model.freezeAutoResumeTimeout)))  // settled
        case .result(let settled, let copy):                            // the publish's reads, in this segment; `copy`: the result payload (G2)
            if let ended = step.behavior.landEnd() { return Self.release(&model, ended, bySettle: true) }   // a declared read (`reads:`)
            model.freeze?.settled = settled.facts                       // plain facts; the copy rides as the result payload (G2)
            return .init(then: .idle(timer: .keep),                      // no request out; the auto-resume stays armed (P6)
                         owes: [.carrying(.writeSettled(gen), consume copy), .answerSettledWaiters(gen)])
        case .failure(let outcome): return Self.release(&model, outcome, bySettle: true)
        case .timer:                return Self.release(&model, .released, bySettle: false, autoResumed: true)
        case .signal(FreezeSignal.lastResumed): return Self.release(&model, .released, bySettle: false)
        }
    }   // release: model.freeze = nil, freezeEnded[g] = …, owes [.clearSettled(g), .freezeReleased(g), waiter answers],
        // .open(gen): the settle, if still out, is retired (its worker cancelled), the timer cleared (P6)
    .step("resume", resolves: Bool.self, run: resumeCalls) { model, _, step in   // re-reads freezeEnded[g] each round
        // .first: .idle(timer: .clear) (waits for .signal(.resumeStart(keepsEvents)), which `flush` sends after sampling)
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

  Each row counts the caller's replies (exactly 1). The double answer within a round has no row: `answer` is one field. Across rounds it is the refusal row above.
- **The settled answer (X4):** each arm of M2's step that sets `answer`, with the final check failed in that step: the frame chain gets the abandonment answer once, and no `.actionAnswer` is sent.
- **E1's rows:** P3's red cell, red first at the engine's base. Then the same order under `flowEndAll` and `flowEnd(where:)` with an abandoned request filed in the ending step: the worker launches cancelled, and its late result routes as late, not unmatched.
- **P3's postponed-signal rows:** FIFO order; delivery before the run's own wake; the bound; dropped and counted on an exit before a step link; `signalsMustArrive`'s build refusals.
- **Rev 0.4's rows** (PR 1b; each red first, each rule with a `FlowMutations` switch; the Codex track's matrix, C6):
  - **the backlog (C3):** A, B and C queued, A requests, D arrives while A's request is out: D is queued behind C, never run as the own wake. Then B requests: C and D stay queued for its result. B opens: C and D are carried to the next step link. B exits, and again with `exitAbandoning`: two dropped, counted;
  - **a consumed own wake (S2):** a signal run's `.request`, `.open` and `.exit` each with a `.result` own wake, a `.first(payload:)` own wake, and a `.failure(error)` own wake (a `failures: true` link): `flows.wakesConsumed` counts it, the result or the error isn't delivered, and the payload is released (a weak reference's probe);
  - **the own wake sees an empty queue:** the debug assert, and the mutant `ownWakeBeforeQueue` (the own wake runs before the queue) killed by the backlog row;
  - **exactly once:** every queued signal runs once or is counted once (`signalsDropped`), over open, exit, `exitAbandoning`, the bound's overflow, and a stale request's result;
  - **the bound:** the ninth signal at the default bound ends the instance with `FlowError.signalBound`, its caller answered once; `bound: 0` is a build refusal;
  - **no step wait in a signal flow (§3.2.2):** an erased step of a signal definition that returns `.wait`, from its own wake and from a signal, is refused before the answer or the owes are staged (`FlowError.waitInSignalFlow`); a gate's wait in a signal flow postpones its signals, delivered after the release, and dropped and counted when the wait times out;
  - **`.keep` from `onSignal` with no request out:** the instance stays, and its timer's wake still comes;
  - **the group:** two definitions grouped by the same string: a signal by (definition, group) reaches only its definition's instances, in instance order;
  - **the entries' refusals (Q7):** a signal of the wrong type to the erased entry; a signal to an instance of a plain definition; a typed start's signal to an instance of another definition. Each is refused and counted, nothing is delivered or queued;
  - **the typed API, must-not-compile (CI, against the real module; P8's cells):** a signal step without `onSignal`; a plain step with one; `.wait` in either body of a signal step; a signal of the wrong type to a typed start; a signal to a plain start.
- **The composition's rows:**
  - two postponed signals that each return `.keep`, then the own wake runs: three runs in one step, in order, each seeing the previous run's model writes;
  - **the first postponed signal exits:** nothing else runs. The second postponed signal and the own wake don't run, the second signal is counted in `signalsDropped`, and the caller is answered once;
  - a postponed signal that returns `.request`: the own wake is consumed, and the remaining signal is delivered at the result's run;
  - two runs that each set `answer`: the second is refused;
  - **the order across a retained signal (D3):** a postponed signal is retained across a `.request`, a fresh signal arrives while that request is out, and the older one is delivered first;
  - a signal run that returns `.wait`: refused.
- **The settled first answer (D2):** a begun instance whose first round answers and returns `.exit`, and one whose first round answers and returns `.request`, each with the final check failed. Each caller gets exactly one reply, the abandonment answer (`landFailed`).
- **The lint's fixtures (D4):** an unqualified static helper call in a step body (`release(&model, …)`) is flagged; the qualified call (`Self.release(&model, …)`) passes; a contextual enum case (`.released`, `.first`) passes.
- **The `step-body` lint's rows:** a capture of a `final class` with a `Mutex` (X1's shape) is refused; a frame read across rounds is refused, or the frame is refused to step bodies (X2); a behavior write is refused.
- **The answer (X3, X4; rev 0.3's token):** two body runs in one step, the first answers: the second gets no token. A round that drops its token: the caller stays unanswered, and the next round gets a token again. A round that answers and is then settled by a failed final check: the caller gets the abandonment answer, exactly once. An answering round that also exits: one reply.
- **The engine's own rows** (in the engine's PR): a step's seam checks per wake (drain, supersede, cancel before the answer, generation, fail-stop), signal delivery order, a postponed signal, `.keep`'s precondition, retiring a request on `.exit` and on a new `.request`, the request-and-timer race both ways, and `buildRefusal`'s new refusals. Each gets a `FlowMutations` switch, as the engine's rules have (`Flow.swift` header).
- **Acceptance:** M1, M2 and M4 rewritten on the shapes, one PR each, after the engine's. Also #1321's second PR: the join flow's side table (`parkResolverInputs`, `takeResolverInputs`, the `endedBeforeTake` tombstone and the drain special case) is deleted, its resolver inputs carried as the request's payload, and the "stated exception to §7.4 item 4" note on `KeeperJoinResolveAsk` removed. Their existing rows and mutants pass unchanged (§4.1–4.3). The hand-rolled keys `.inboundDrain`, `.action`, `.actionCompletions` (kept for the count's output), `.freeze` and `.freezeResume` go, except where a row names them.
- **Nothing here needs an exit test or a cloud run.** Mutants go to the cloud as usual.

## 6. Pull requests

1. The engine: the step link, signals, owed effects, the late result's definition and `FlowCall.name`, with §5's engine rows. `SwiftStateTurns` only. Split in two: 1a, the step link (merged, #1650); 1b, signals and §3.2.1's typed spelling (rev 0.4), which also touches the 11 `Flow<…>` spellings (`SwiftStateTreeTransport` and the turns' tests). 1b also rewrites `runStepRound`'s `let stepWake: FlowStepWake<…> = switch woke {…}` as a switch statement with a one-line comment citing #1660: a 6.4.3 +Asserts compiler crashes in its MoveOnlyChecker on that switch expression over a `~Copyable` enum (release toolchains compile it). 1b's new code over `~Copyable` wakes uses statements, not `if`/`switch` expressions, for the same reason.
1c. 0c: rule 6's step-after-commit refusal for every flow (C4, rev 0.5), `SwiftStateTurns` only; a step's own commit mark (§3.6) follows once the maintainer decides whether a committed instance may wait.
2. ~~M1 onto a flow~~: M1 stays the machine chain (§4.1's status, rev 0.5). 3. ~~M2 onto a flow~~: M2 stays the machine chain (§4.2's status). 4. ~~M4 onto a flow~~: M4 stays the machine chain (§4.3's status).

**Unbuilt until a consumer asks (rev 0.5):**
- `FlowLateResult` (§3.3 g);
- a trigger-started `signalFlow(_:trigger:signal:)`;
- `reads:`, the body's behavior view;
- a step request that the host performs instead of a worker (§4.1's status);
- 0c's step commit mark (§3.6).

None of M1, M2 and M4 moves, so the step link (1a) and signals (1b) have no production consumer yet. They are kept (maintainer, 2026-12-17, #1637 comment), to be re-checked at the pre-release cleanup; the deferred extensions stay unbuilt until a consumer asks.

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

## Limits

- **A stale answer's model writes stay (rev 0.3).** The backstop drops the round's owed effects and its `then` and ends the instance, but doesn't undo what the body wrote to the model or the frame, as a failed final check doesn't. The writes come from a deliberate bypass (below), and undoing them would cost a full snapshot per round.
- **A host module can call the harness's token factory (rev 0.3, Review's T1 on #1650).** `FlowAnswerToken.harness()` is `package`, because the harness is another module and `@_spi` refuses a non-public declaration (P7), so a host could forge a token and reply with it. It is a deliberate bypass: `HarnessOnlyLintTests` flags any call or reference outside `Sources/SwiftStateTurnsTesting`, and no second delivery is reachable (one answer slot per round, the staged-caller check, the stale refusal).
- **A deliberate swap of the answer token into a captured box compiles (rev 0.3, P6 (b)).** The body owns the token, so the same hole as D5's payload. A captured `var` (P6 (a)), the model (c) and the frame (d) refuse it. Under the maintainer's bar it is a documented limit; the D4 lint's captured-identifier rule flags the capture, and the engine's backstop (`FlowError.stepAnswerWithoutCaller`) keeps the caller answered exactly once.

- **A deliberate move of the `~Copyable` `FlowOpaquePayload` into a captured `Mutex` (a swap) still compiles: the same hole as X3.** The second track found it on rev 0.2 (E1–E3). Under the maintainer's bar (§3.1: accidental shapes are guarded, a deliberate bypass isn't), it is a documented limit, not a guard. The D4 free-identifier lint flags the capture that the swap needs.

## Probes

Probes: P1, P2, P3a, P3 — rev 0; P3b — rev 0.1: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P1-engine-facts.sh`, `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P2-host-entry-ends.sh`, `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P3a-caller-token.sh` (with its two `.swift` files), `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P3-signal-prototype.sh` (with `P3-signal-prototype.patch`), each with its `.out` beside it.
- **P1:** `P1-engine-facts.sh`, output `P1-engine-facts.out`. A git grep at main 5132e7f72, no build. Facts (a)–(h) of §1 and the three hand-rolled keys, each with the lines it rests on: the gate's body by value (`Flow.swift:463–464`, `:2374`); `record.link += 1` at eight sites and no other write; a gate's failed request goes to `onFailure` (`:172–173`); `FlowGateStep`'s five cases; `inFlight` and `timerAt` apart (`:949`, `:964`); no `flowSignal`, and the host's picking entries all end (`:2089`, `:2136`, `:2165`); the frameless `flowRoute` discards its result (`:3357–3360`); `flowRouteLate` returns a `Bool` (`:2007–2011`); `FlowCall`'s `name` internal (`:207`).
- **P2:** `P2-host-entry-ends.sh`, output `P2-host-entry-ends.out`. At main 5132e7f72, built and run on the development Mac (macOS debug, Swift 6.4.2), ×3, all green: `FlowEngineRuleTests.flowEndRefusesTheWorkersAct` ("a picked instance's worker, kept with its request in flight, is refused its act") and `AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch` (both arguments). Today's only host-to-instance entry retires the request. A request filed and ended in one step launches its worker, cancelled.
- **P3a:** `P3a-caller-token.sh` with `P3a-caller-token-once.swift` and `P3a-caller-token-twice.swift`, output `P3a-caller-token.out`. `swiftc -swift-version 6 -emit-sil`, Swift 6.4.2 on macOS, standalone files. The once file compiles, and built and run it prints `1 1`. The twice file is refused: `error: 'token' consumed more than once`. Rev 0.1: X3 showed the token escaping into a captured `Mutex`, so the token is replaced by the engine-owned answer (§ Q2); P3a stays as the record of rev 0's claim.
- **P3:** `P3-signal-prototype.sh` with `P3-signal-prototype.patch`, output `P3-signal-prototype.out`. At main 5132e7f72 plus the patch, built and run on the development Mac (macOS debug, Swift 6.4.2), ×3. Three cells are green: marking while submitting keeps the submit; marking while awaiting cancels the await's worker, and its result is late; the control, `flowEnd`, retires the submit. One cell is red: the marked `.pending` cell's abandoned request is dropped by `finishStep` (`Flow.swift:2989–2990`), so its worker never launches. That red cell gives E1 (§3.2, §5).

Probes: P3b — rev 0.1 (X3's alternative): `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P3b-escapable-handle.sh` (with its four `.swift` files), output `P3b-escapable-handle.out`.
- **P3b:** `swiftc -swift-version 6 -emit-sil`, Swift 6.4.2 on macOS, standalone files, at main ce12389a1. With `-enable-experimental-feature Lifetimes`: the `~Copyable & ~Escapable` handle consumed once into the engine's staging compiles, and built and run it prints `1 1 7`. Stored in a captured `Mutex`, X3's escape, it is refused: "type 'CallerHandle' does not conform to protocol 'Escapable'" and "'Mutex' requires that 'CallerHandle' conform to 'Escapable'". Answered twice, it is refused: "'handle' consumed more than once". Without the feature it is refused: "an initializer cannot return a ~Escapable result". So the type-level guarantee costs an experimental feature (§ Q2).
- **X1–X4** are mini-2's (issuecomment-7769700165 on #1641, standalone `swiftc`), relayed by Main and quoted in rev 0.1's fold, not rerun here.

Probes: none — rev 0.1's wording against the maintainer's bar for the guards (the accidental shape, not a deliberate bypass); P3b and mini-2's X1–X4 as cited above.

Probes: none — rev 0.1's fold of Review's should (the postponed signals' composition in one step) and nit (the capture lint as a free-identifier rule): plan text and rows only.

Probes: none — rev 0.2's fold of Review's triage (D2, D5, D3, D4 and a nit): plan text and rows; D2 reads `Flow.swift:3063–3074` at 5132e7f72, quoted.

Probes: none — the Limits line Review's final GO asked for (the second track's finding on rev 0.2: the payload's swap into a captured `Mutex` compiles), plan text only.

Probes: P4, P5 — rev 0.3: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P4-answer-token.sh` (with its eight `P4-token-*.swift` files), `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P5-wake-shape.sh` (with its nine `P5-wake-*.swift` files), each with its `.out` beside it.
- **P4:** `swiftc -swift-version 6 -emit-sil`, standalone files, at main 26fe6131d, Swift 6.4.2 on macOS. Partial consumption of two fields of one `~Copyable` step compiles: the wake consumed, then `if let token = consume step.answer` in the same case; `(consume step.answer)?.reply(v)` in one case and `default:` in another; a nested `switch consume step.answer`. Refused: a second `reply` ("'token' consumed more than once"); the token copied out of a borrowed step ("'step' is borrowed and cannot be consumed"); `step.answer.take()` ("cannot use mutating member on immutable value"). Built and run: `exit answered`, `keep`, `exit`. Main ran the same files in the pinned image (`swift:6.4.3-noble`, "Swift version 6.4.3 (swift-6.4.3-RELEASE)"): identical results.
- **P5:** the same flags and base. The erased link with a typed wrapper whose inferred-parameter closure partially consumes the step: "copy of noncopyable typed value. This is a compiler bug"; the same wrapper with typed parameters (A), a `var` copy (B) or a named function (C) compiles, and each runs `exit 5`. A payload moved twice, copied out of a borrow, or read from another file is refused. `case .a, .b:` on a noncopyable subject: "matching a non-'Copyable' value using a case label that has multiple patterns is not implemented".

Probes: P6 — rev 0.3: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P6-cross-module-step.sh` (with its sixteen `P6-*.swift` files), output `P6-cross-module-step.out`.
- **P6:** each library built as its own module, each use file compiled against it with `-emit-sil`, at main 26fe6131d, Swift 6.4.2 on macOS; Main ran the same files in the pinned image (`swift:6.4.3-noble`, "Swift version 6.4.3 (swift-6.4.3-RELEASE)") with identical results, line for line. A step partially consumed in another module: refused on a non-frozen type ("cannot partially consume 's' of non-frozen type … imported from"); compiles when `@frozen`; with a generic step in a closure with inferred parameters (W1, W2), "copy of noncopyable typed value. This is a compiler bug" (W1 is the minimal reproducer: reproduces on 6.4.2 and 6.4.3, a candidate for an upstream report); typed closure parameters (W4) or a `var` copy (W5) compile. The wake and the token as separate `consuming` parameters (X1–X3, the shape taken) compile. Token escapes: a captured `var`, refused ("mutation of captured var 'saved' in concurrently-executing code"); a captured locked box by `swap`, compiles (§ Limits); the model and the frame, refused ("stored property 'saved' of 'Copyable'-conforming struct … has non-Copyable type 'Token?'"). 6.4.3, pinned image: identical, the escape lines included.

Probes: P7 — rev 0.3 (Review's F2a and F3 on #1650): `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P7-api-checks.sh` (with its five `P7-*.swift` files), output `P7-api-checks.out`.
- **P7:** host-module code compiled with `-emit-sil` against the built `SwiftStateTurns` module at this PR's head (debug, Swift 6.4.2, macOS). Refused: an answer on `.wait`, erased and typed ("extra argument 'answer' in call"); a host module minting a token ("'FlowAnswerToken' initializer is inaccessible due to 'internal' protection level"). Compiles: `.wait` with no answer (the control); `FlowAnswerToken.harness()` from a host module, which is `package` because the harness is another module (`@_spi` refuses a non-public declaration: "only public and open declarations can be '@_spi'"), so `HarnessOnlyLintTests` keeps its calls under `Sources/SwiftStateTurnsTesting`.

Probes: P8 — rev 0.4: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P8-builder-sharing.sh` (with `P8-signals-lib.swift` and fourteen `P8-u*.swift` files), output `P8-builder-sharing.out`.
- **P8:** a mirror of the builder with the sixth policy parameter, on the real bounds (`FlowValue: PlainData, Sendable`, `Never` PlainData only), built as its own module; each use file compiled against it with `-emit-sil`, as every real host is another module (P6). Standalone files, at main 138d325c4, Swift 6.4.2 on macOS. Verified: both kinds share the builders and the ending, each kind takes only its own `step`, neither body of a signal step nor a post-commit step can spell `.wait`, `end()` → `add` → start keeps the signal type, and the typed entries refuse another type and a plain start. Inferred closure parameters that consume the wake and the token compile in both bodies (no P5/P6 compiler bug), and a body's switch needs no case for the `Never`-payload `.signal`. The first run's mirror declared `Never: FlowValue`, which hid the Codex track's C2; every cell below is the rerun on the real bounds. Output, verbatim:

```
# commit 138d325c46e404b9d3b63704788cec30bada821f · swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)
lib: builds
P8-u1-shared: compiles (SIL)
P8-u2-signal-step-without-onsignal: error: referencing instance method 'step(_:yields:_:)' on 'Flow' requires the types 'FlowSignals<MatchSignal>' and 'FlowNoSignals' be equivalent
P8-u3-plain-step-with-onsignal: error: referencing instance method 'step(_:yields:_:onSignal:)' on 'Flow' requires that 'FlowNoSignals' conform to 'FlowTakesSignals'
P8-u4-wait-in-onsignal: error: referencing static method 'wait' on 'StepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits' be equivalent
P8-u4b-wait-in-signal-step-body: error: referencing static method 'wait' on 'StepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits' be equivalent
P8-u5-wait-post-commit: error: referencing static method 'wait' on 'StepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits' be equivalent
P8-u6-generic-helper: compiles (SIL)
P8-u7-wrong-signal-type: error: cannot convert value of type '@Sendable (inout Model, String, consuming Token?) -> StepTo<Int, FlowNoWaits>' to expected argument type '@Sendable (inout Model, FlowSignals<MatchSignal>.Signal, consuming Token?) -> StepTo<Int, FlowNoWaits>' (aka '@Sendable (inout Model, MatchSignal, consuming Optional<Token>) -> StepTo<Int, FlowNoWaits>')
P8-u8-onsignal-answers-twice: error: 't' consumed more than once
P8-u9-end-typed: compiles (SIL)
P8-u10-plain-end-as-signal: error: cannot convert value of type 'TypedFlow<Int>' to specified type 'TypedSignalFlow<Int, MatchSignal>'
P8-u11-add-start-signal: compiles (SIL)
P8-u12-signal-wrong-type: error: cannot convert value of type 'String' to expected argument type 'FlowSignals<MatchSignal>.Signal' (aka 'MatchSignal')
P8-u13-signal-to-plain-start: error: cannot convert value of type 'FlowStart<Int>' to expected argument type 'FlowSignalStart<C, Int>'|error: generic parameter 'C' could not be inferred
```

  **On the pinned version (rev 0.4.1):** the same script at a173e028d (the probe files as here), run by a cloud worker on Linux with the 6.4.3 release toolchain (`Swift version 6.4.3 (swift-6.4.3-RELEASE)`, x86_64, the VM's toolchain, not the image). The lib line and all fourteen cells are identical to the macOS 6.4.2 run; only the header differs. Its output, verbatim:

```
# commit a173e028d1611c90d9d9331293039bbd92f25f03 · Swift version 6.4.3 (swift-6.4.3-RELEASE)
lib: builds
P8-u1-shared: compiles (SIL)
P8-u2-signal-step-without-onsignal: error: referencing instance method 'step(_:yields:_:)' on 'Flow' requires the types 'FlowSignals<MatchSignal>' and 'FlowNoSignals' be equivalent
P8-u3-plain-step-with-onsignal: error: referencing instance method 'step(_:yields:_:onSignal:)' on 'Flow' requires that 'FlowNoSignals' conform to 'FlowTakesSignals'
P8-u4-wait-in-onsignal: error: referencing static method 'wait' on 'StepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits' be equivalent
P8-u4b-wait-in-signal-step-body: error: referencing static method 'wait' on 'StepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits' be equivalent
P8-u5-wait-post-commit: error: referencing static method 'wait' on 'StepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits' be equivalent
P8-u6-generic-helper: compiles (SIL)
P8-u7-wrong-signal-type: error: cannot convert value of type '@Sendable (inout Model, String, consuming Token?) -> StepTo<Int, FlowNoWaits>' to expected argument type '@Sendable (inout Model, FlowSignals<MatchSignal>.Signal, consuming Token?) -> StepTo<Int, FlowNoWaits>' (aka '@Sendable (inout Model, MatchSignal, consuming Optional<Token>) -> StepTo<Int, FlowNoWaits>')
P8-u8-onsignal-answers-twice: error: 't' consumed more than once
P8-u9-end-typed: compiles (SIL)
P8-u10-plain-end-as-signal: error: cannot convert value of type 'TypedFlow<Int>' to specified type 'TypedSignalFlow<Int, MatchSignal>'
P8-u11-add-start-signal: compiles (SIL)
P8-u12-signal-wrong-type: error: cannot convert value of type 'String' to expected argument type 'FlowSignals<MatchSignal>.Signal' (aka 'MatchSignal')
P8-u13-signal-to-plain-start: error: cannot convert value of type 'FlowStart<Int>' to expected argument type 'FlowSignalStart<C, Int>'|error: generic parameter 'C' could not be inferred
```

  The PR's must-not-compile rows run the same cells against the real module on CI.

Probes: P9 — rev 0.4.1: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P9-onsignal-no-wait.sh` (with `P9-wait-before-commit.patch` and five `P9-*.swift` files), output `P9-onsignal-no-wait.out`.
- **P9:** applies `P9-wait-before-commit.patch` (`FlowStepTo.wait` and `FlowGate.wait` / `wait(until:)` into `where Waits == FlowCallerWaits<M>`, taking `M.BarrierKey`, the erasure's casts gone), builds the package with its tests (`swift build --build-tests`, so a test caller of the moved statics would fail the build: none does; the Codex track's C6), then compiles host-module files with `-emit-sil` against the built module, as P7, and reverts. Run at a173e028d, a plan-only commit on main 138d325c4 (its `Sources/`, `Tests/` and `Package.swift` identical), which the output's header names; Swift 6.4.2 on macOS, debug. Verified: a pre-commit step and gate spell `.wait`; `FlowNoWaits` (both bodies of a signal step, and a post-commit link) and a generic wait policy refuse it, for a step and for a gate, each for its wait policy (matched on meaning). The first run's negative cells passed a `Never` or `W.Key` value and were refused for its conversion instead; the cells now pass a valid `M.BarrierKey`, and this is the rerun. Output, verbatim:

```
# commit 138d325c46e404b9d3b63704788cec30bada821f · swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)
# run at a173e028d (a plan-only commit on 138d325c4: Sources/, Tests/ and Package.swift identical) + P9-wait-before-commit.patch
package build (with tests): succeeds
P9-wait-pre-commit: compiles (SIL)
P9-wait-no-waits: refused for its wait policy — error: referencing static method 'wait(_:timeout:owes:)' on 'FlowStepTo' requires the types 'FlowNoWaits' and 'FlowCallerWaits<M>' be equivalent
P9-wait-generic-waits: refused for its wait policy — error: referencing static method 'wait(_:timeout:owes:)' on 'FlowStepTo' requires the types 'W' and 'FlowCallerWaits<M>' be equivalent
P9-gate-no-waits: refused for its wait policy — error: referencing static method 'wait(_:timeout:)' on 'FlowGate' requires the types 'FlowNoWaits' and 'FlowCallerWaits<M>' be equivalent
P9-gate-generic-waits: refused for its wait policy — error: referencing static method 'wait(_:timeout:)' on 'FlowGate' requires the types 'W' and 'FlowCallerWaits<M>' be equivalent
```

Probes: P10 — rev 0.4.1: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P10-signal-sequence.sh` (with `P10-signal-sequence.patch`), output `P10-signal-sequence.out`.
- **P10:** the mechanics only, on a throwaway engine patch: a signal queue in the record, a prototype signal entry, a `stepP10` link with an `onSignal` body, a `wakesConsumed` count and one probe test, run with holds only, three runs. Run at 18f072e1d, plan-only commits on main 138d325c4 (`Sources/`, `Tests/` and `Package.swift` identical), Swift 6.4.2 on macOS, debug. The script applies the patch, runs the test, and reverts. The scenario: signals 1, 2 and 3 reach an instance parked at a gate and are queued. The release brings it to a step link, and signal 1 runs first and requests, which consumes the own `.first` (counted). Signal 4 arrives while that request is out and the queue holds 2 and 3, so it is queued behind them. The result's step runs 2, 3 and 4, then the own wake (the result). Signal 2 answers the caller; 3 and 4, after it, get no token. Verified: the sequence's order (the queue, then the own wake, each run seeing the last one's writes: `after n`); a signal behind a backlog is queued, never the own wake (the Codex track's C3); the consumed own wake is counted once; a run after an answering run gets no token; the caller is answered once (`success 2`). The first run was red in the probe's own wiring (it waited for "begun", and the actor's board opens "begun #1"), never reaching a signal; this is the rerun. The rest of the Codex track's matrix is §5's red-first rows. Output, verbatim:

```
# commit 138d325c46e404b9d3b63704788cec30bada821f · swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)
# run at 18f072e1d (plan-only commits on 138d325c4: Sources/, Tests/ and Package.swift identical) + P10-signal-sequence.patch · macOS debug
swift test rc=0
✔ Suite "P10: the signal sequence (#1637 1b probe)" passed after 0.004 seconds.
✔ Test "queued signals run before the own wake; a signal behind a backlog is queued; a consumed own wake is counted" with 3 test cases passed after 0.004 seconds.
✔ Test run with 1 test in 1 suite passed after 0.004 seconds.
P10 run 1: midway ["sig 1 after 0"] consumed 1 queued 2; after D queued 3; log ["sig 1 after 0", "sig 2 after 1 token true", "sig 3 after 2 token false", "sig 4 after 3 token false", "result 100 after 4"]; wakesConsumed 1; answer success 2
P10 run 2: midway ["sig 1 after 0"] consumed 1 queued 2; after D queued 3; log ["sig 1 after 0", "sig 2 after 1 token true", "sig 3 after 2 token false", "sig 4 after 3 token false", "result 100 after 4"]; wakesConsumed 1; answer success 2
P10 run 3: midway ["sig 1 after 0"] consumed 1 queued 2; after D queued 3; log ["sig 1 after 0", "sig 2 after 1 token true", "sig 3 after 2 token false", "sig 4 after 3 token false", "result 100 after 4"]; wakesConsumed 1; answer success 2
```

Probes: none — rev 0.4.2 (#1663, the Codex track's must): the bound and layout refusal stays in `end()` (a trap, as the other build checks), and `buildRefusal` names it for a hand-built definition; wording only, the predicate is #1663's tests.

Probes: P0c — rev 0.5: `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P0c-step-commit.sh` (with `P0c-step-commit.swift`), output `P0c-step-commit.out`.
- **P0c:** a throwaway test file copied into `SwiftStateTurnsTests`, built and run once at main 6b3061fbd (macOS debug, Swift 6.4.2), then removed. Four step flows whose `.first` decides: P0c-1 idles unanswered and P0c-2 answers and idles, each then swept by `flowEnd(where:skippingCommitted: true)`; P0c-3 waits on a barrier key and is swept the same way; P0c-4 answers and idles under an epoch fence, then the epoch moves and `flowEndStale` runs. In all four the instance ended (`live=false`, nothing kept): drain for the sweeps, `generationEnded` for the epoch move. So a step flow has no commit that the expiry or the generation compare can see: the question §3.6 holds. Output, verbatim:

```
# commit 6b3061fbdc069496cbd3ac5def55564f219e2fe7 · Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1) · macOS debug
test rc=0
P0c-2 answer=success 1 kept=[] live=false exits=["f1 drain"]
P0c-4 answer=success 1 live=false exits=["f1 framework(generationEnded(began: 0, current: Optional(1)))"]
P0c-1 kept=[] live=false answer=landShuttingDown
P0c-3 kept=[] live=false answer=landShuttingDown waiters=0
✔ Test "P0c-2: .first answers the caller and idles; flowEnd(skippingCommitted: true)" passed after 0.003 seconds.
✔ Test "P0c-4: .first answers and idles, fenced by epoch; epoch moves, flowEndStale" passed after 0.003 seconds.
✔ Test "P0c-1: .first idles with no answer; flowEnd(skippingCommitted: true)" passed after 0.004 seconds.
✔ Test "P0c-3: .first waits on a key (no answer: .wait refuses one); flowEnd(skippingCommitted: true)" passed after 0.004 seconds.
✔ Test run with 4 tests in 1 suite passed after 0.004 seconds.
```

Probes: none — rev 0.5's M1 status (§4.1, §6): a read of `TransportAdapter+TurnActor.swift:69` (`inboundDispatchWork`), `TransportAdapter.swift:3918–3928` and `:4135` (the routing), `FlowStepBuilder.swift:72` (`run:` required), `Flow.swift:3904` (`flowRun`'s trap) and `AdapterMachine.swift:503` (`hasBackgroundWork`) at main a63677697; no behavior is claimed beyond what those lines say.

Probes: none — rev 0.5's M2 and M4 status (§4.2, §4.3, §6): a read at main a63677697 of each effect's work in `TransportAdapter.swift` (`submitActionWork` :6949, `awaitActionWork` :6963, `freezeSettleWork` :7395, `freezeKeeperResumeWork` :7442, `freezeResumeSyncWork` :7450, `freezeJoinSyncWork` :7472), of `AdapterMachine.swift:503` (`hasBackgroundWork`), and a `git grep` of `Sources/` and `Examples/` outside `SwiftStateTurns` that finds no `.step("`, `signalFlow(` or `flowSignal(`.

Probes: P1683 — rev 0.5 (#1683, §3.5's "Seams are read at entries"): `Notes/plans/probes/2026-12-16-flow-engine-loops-and-signals/P1683-same-segment.sh` (with `P1683-same-segment.swift`), output `P1683-same-segment.out`.
- **P1683:** a throwaway test file copied into `SwiftStateTurnsTests`, built and run once at main 1a9e8634e (macOS debug, Swift 6.4.2), then removed. A plain flow's link 0 (`.apply`) sets the model's drain or the board's cancel; link 1 is an apply, a validate, a gate `.open` or a step `.first`. In all eight cells link 1 runs and the flow completes (`success 2`, `f1 done`). In the two controls the state is set before a park, and the release's resume seam reads it (`landShuttingDown` / `f1 drain`, `cancelled` / `f1 cancelled`); the next link doesn't run. Output, verbatim:

```
# commit 1a9e8634e9355e66d1e2d546ffd77e566bf42b54 · Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1) · macOS debug
test rc=0
P1683 same-segment next=apply set=drain: answer=success 2 log=["set drain", "next ran"] exits=["f1 done"]
P1683 same-segment next=apply set=cancel: answer=success 2 log=["set cancel", "next ran"] exits=["f1 done"]
P1683 same-segment next=gate set=cancel: answer=success 2 log=["set cancel", "next ran"] exits=["f1 done"]
P1683 same-segment next=step set=drain: answer=success 2 log=["set drain", "next ran"] exits=["f1 done"]
P1683 same-segment next=gate set=drain: answer=success 2 log=["set drain", "next ran"] exits=["f1 done"]
P1683 same-segment next=validate set=cancel: answer=success 2 log=["set cancel", "next ran"] exits=["f1 done"]
P1683 same-segment next=validate set=drain: answer=success 2 log=["set drain", "next ran"] exits=["f1 done"]
P1683 same-segment next=step set=cancel: answer=success 2 log=["set cancel", "next ran"] exits=["f1 done"]
P1683 control set=cancel: answer=cancelled log=["set cancel"] exits=["f1 cancelled"]
P1683 control set=drain: answer=landShuttingDown log=["set drain"] exits=["f1 drain"]
✔ Test run with 2 tests in 1 suite passed after 0.004 seconds.
```

Probes: none — rev 0.5 records the maintainer's keep decision for the step link and signals (#1637 comment); no claim needs a probe.
