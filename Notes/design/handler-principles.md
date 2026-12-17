# Handler and flow principles

The rules that shape how a land's handlers and multi-step flows are written and run. The maintainer decided them on 2026-12-06. Each rule gives why it holds and where it comes from.

These rules cover one handler or one flow inside one machine. For a flow whose decision and effects span machines (the transport adapter, the land keeper, the transport), see `cross-actor-turn-principles.md` and its ownership table.

For how a machine's state is split into sub-models, and where a boundary between them goes, see `keeper-submodels.md` (the maintainer's decision, 2026-12-12).

Status: the target. Since #1097 PR B (#1116) the handlers follow rules 1, 3 and 4; the join follows rule 2 only after #1097 step 6, and flows (rule 5) come with #954. Each rule ends with what is still missing.

**Machine and host.** A *machine* (`TurnMachine`) decides. It is pure data: in a step it reads its model, changes it, and writes down what should happen outside (outputs, effects, owed commands). It never touches the outside and never awaits. A *host* (`TurnActor`, sometimes called the adopter) runs the machine. It owns the core, takes inputs in through its entries, steps the core, and turns what the machine wrote down into real actions: it runs effects off the actor (`perform`), sends outputs (`flush`), and runs owed commands after the commit, in the commit's step (from 0a). When an outcome matters, the host brings it back as an input. In the target, the host decides nothing and never writes the model, and its own state outside the model (tasks, timers, connections, waiters) changes only as an effect the model owes (rule 7). Until #546 B3-1c finishes, the adapter's actor code still changes some host state directly; `ActFreezeLint` and the link-worker await lint (#1686, under review) freeze those sites. The rules below say what each side may do; "the host" in them always means this role.

```mermaid
flowchart LR
  subgraph A["Machine A's actor (host A)"]
    direction TB
    IN_A["inputs / mail<br/>(send, post, reply credit)"] --> STEP_A["step (a turn)<br/>machine A decides:<br/>reads + writes ITS model"]
    STEP_A -- "writes down" --> OUT_A["outputs · effects · owed commands"]
    OUT_A --> HOST_A["host A runs them<br/>(flush · perform · runOwed)<br/>decides nothing, never writes the model"]
  end
  HOST_A -- "output (to clients)" --> CLIENTS(("clients"))
  HOST_A -- "command / effect:<br/>post an INPUT to B's mailbox<br/>(+ a reply credit)" --> IN_B
  HOST_A -. "query (read only)" .-> MODEL_B
  subgraph B["Machine B's actor (host B)"]
    direction TB
    IN_B["inputs / mail"] --> STEP_B["step: machine B decides<br/>in ITS own turn"]
    STEP_B --> MODEL_B[("B's model")]
  end
  STEP_B -- "reply via the credit<br/>(becomes A's input)" --> IN_A
  WORLD(("outside world:<br/>connections, timers")) -- "input" --> IN_A
```

Rules the picture encodes:
- Arrows into a machine are inputs only.
- No arrow goes from one actor into another's model except a read-only query.
- A host only turns what its machine wrote down into actions.
- A reply comes back as an input through a reply credit, never as a return value that someone awaits inside a link.

## 1. Data and structure in the DSL, process in the chaining API

Describe data and structure with the result-builder DSL: `Land`, `Rules`, `AccessControl`, `ClientEvents`, `ServerEvents`, `Lifetime`. Describe a process with the chaining API: a handler's stages, and a #954 flow's links. Each thing has one spelling, never two.

- A handler is a one-link chain with trailing closures, and its method is named after its first stage: `HandleAction(X.self).prepare { } validate: { } apply: { }`.
- The closure-only `HandleAction(X.self) { }` stays. It is the apply-only shorthand, not a second spelling of the same thing.
- A chain's start alone isn't a node: `HandleAction(X.self)` with no stage doesn't build.

**Why.** A builder fits a declaration whose parts have no order: the land's handlers, its events, its access rules. A process has an order, and its stages pass values to each other, so it reads best as a chain. Then a user's handler and a #954 flow share one shape (a handler is a one-link flow). Two spellings for one thing would double the docs, the overloads and the type-check paths.

**Source.** #1097 plan §4.3, "The spelling" (rev 3.1); #954 plan rev 0.3 (chain spelling by first stage, `Flow` in `Rules`), D26. P13 type-checks the full overload set in this spelling: a 26-node land inside `Rules {}` and `Lifetime {}`, with no expression over 4 ms.

**Not yet.** The handlers use the chain spelling since #1097 PR B; #954 brings flows.

## 2. Validate and apply run back-to-back in one turn segment

Every handler's validate and apply, and every #954 link's, run back-to-back in one turn segment. The framework never awaits between them.

A design that would put a wait between them is reshaped until the wait comes before validate. It never re-runs validate, and it never adds an exception to this rule.

**Why.** Validate reads the state and decides; apply writes on the strength of that decision. If the keeper suspended between them, other turns could change the state, and the decision would be stale when apply ran: the reentrancy bug class the repository's rule "keeper state changes only in turns" exists to prevent (CLAUDE.md, Reentrancy). Re-running validate after the wait hides the problem without removing it: validate then has to be safe to run twice, and the two runs can disagree after the framework has already acted on the first, for example by kicking a session. Moving the wait out of the gap removes the case.

**Source.** The maintainer, 2026-12-06. The first use is #1097 §4.6, the join's takeover. The old session's leave completes, its save included, before the new join's prepare and resolve. The new join's validate and insert then run with no wait between them.

**Not yet.** At 51ed25b4 the join's decision (J2, `joinDecide`) and its insert (J3, `joinInsert`) are apart: the join hold, the kick's leave or the wait for a previous leave run between them (#1097 §4.6, "Today"). The #1097 plan's rev 3.2 still has validate re-run after the framework waited, and its next revision reshapes §4.6 to this rule. #954 links follow it from their first version.

## 3. Four stages: prepare, resolve, validate, apply

A handler or a link has four stages, each with one job.

| Stage | Runs | Can await | Can throw | May write |
|---|---|---|---|---|
| `prepare` | in the turn, on the current state | no | no | no: it reads and returns the resolvers to run |
| `resolve` | out of the core, as a job | yes, the only stage that does | yes, the only stage that does | no: it returns outputs |
| `validate` | in the turn, after resolve | no | no | no: pure, it returns `Verdict<Plan>` |
| `apply` | in the turn, right after validate | no | no | yes: it is the only writer |

- `validate` returns `.accept(plan)` or `.refuse(error)`. Apply gets the plan validate returned.
- A stage left out takes the framework's default:
  - no `prepare`: nothing is resolved;
  - no `validate`: the input is accepted with no plan (`Verdict<Void>.accept`);
  - the closure-only form: apply alone.
- `prepare` may find nothing to resolve this time; the link then passes its value on in the same turn (a flow link's `passingOn` closure returns the value to pass, #1417). No request is filed, no worker runs, and the link's validate and apply don't run. A pass-on decision reads the model, the carried value and the behavior's fixed fields, never the side: its closure takes no frame, so the signature enforces it, and replay makes the same decision from the same inputs with no record entry of its own.

**Why.** Each stage has one property the core relies on:
- Only resolve awaits, so every wait sits before validate (rule 2).
- Only resolve throws, so a failure refuses the input before anything was written.
- Validate is pure, so a refusal writes nothing and needs no rollback.
- Apply can't throw, so a write that started always finishes.

**Source.** #1097 plan §4.2 (the four stages and `Verdict`) and §4.4 (one erased entry per handler); #954 plan §3.4 and D26 (a link is #1097's four stages, with its verdict type and labels).

**Not yet.** Since #1097 PR B, validate returns a verdict and resolvers come from a `prepare` stage. The join still has two handlers: step 6 makes CanJoin and OnJoin one `HandleJoin`.

## 4. Client events are notifications: no resolvers

A client event has no `prepare` and no resolvers. An event that needs data from outside the land is an action.

**Why.** An event is a one-way notification: no caller waits for its outcome, and nothing answers it. A resolver is async work whose failure has to reach someone; an event has no one to tell, and its order with the land's other inputs would depend on how long the resolver took. An action has a caller, a response and a refusal path, which is what async work needs.

**Source.** #1097 plan §4.3, the `HandleEvent` row (Q4): `EventChain` has no `prepare`. P13's `MNC_EVENT_PREPARE` shows the compiler refuses one: "value of type 'EventChain<Chat>' has no member 'prepare'".

**Not yet.** Nothing missing: since #1097 PR B, `EventChain` has no `prepare`.

## 5. A multi-link flow writes its verdict types

A link in a multi-link #954 `Flow` writes its validate's verdict type: `-> Verdict<P> in`. A single handler, a one-link chain, keeps the unannotated shorthand.

**Why.** In a long chain, Swift infers types along the whole expression. An unannotated seam can move a type error to the wrong link, or make the type checker give up: in #954's P9 an unannotated ternary inside `Rules` turned one seam error in a 16-link chain into "unable to type-check this expression in reasonable time". In a single handler the error stays on the right handler, so the annotation buys nothing there: P13's E1 to E3 put 16 handlers in one `Rules` with one broken apply at the ninth. The error landed on that handler in 0.317 s unannotated and 0.303 s annotated, against 0.249 s with no error.

A guard-first validate needs the annotation anyway: a `return .refuse(…)` before the first `.accept(x)` leaves `Plan` uninferred. `-> Verdict<P> in` is the documented primary form; `Verdict { … }` around throwing guards is the secondary one, for migrating today's throwing validates.

**Source.** #1097 plan §4.3, "The Plan/Void pair and the error path" (P13 E1–E3), and §4.2, the inference rule (Q5, P11 and P13 cases C1–C16); #954 plan rev 0.3 ("seam types written out", P9).

**Not yet.** Flows arrive with #954, and the verdict type with #1097 PR B.

## 6. From the decision to its effects and its reply is one turn

External uncertainty is settled before validate: by resolvers, or by a link's request (`.prepare`, a gate's `.request`). From the decision to its effects and its reply is one turn. After the commit point nothing waits, and no link body makes an effectful port call. The calls the commit needs (the join's admission, an outbox item) are made by the host in the commit's own step, after the final check, never in a later turn. They run only when that step didn't settle (`side.failure == nil`): the engine's settle keeps a link body's model writes, so the host drops work a link owed it once the land failed (#1413, #1414; `Notes/solutions/2026-12-12-flow-settle-keeps-link-writes-host-drops-owed-work.md`).

Starting anything that later submits inputs back to the keeper (its tick and sync loops, a timer, a task, a transport's stream) is such a commit effect too. It is never a port call in a link body and never a worker's act. The host starts it in the committed step, so the owner flushes the start in that step's segment, and nothing it starts can submit before the decision's effects (#1420, F6b's MF1). An act ran the start outside the segment: the act's result came back as a later step, and a loop's first tick could step before it.

A flow worker's fenced act (`worker.interimAct`) is an interim exception, frozen by #1427 until the adapter's state moves into its model (#546 B3), and then removed. New flows decide in an apply, leave effects owed to the host's after-commit step, and return work as a worker's result. `ActFreezeLintTests` pins the call sites, so a new one fails with this reason.

**Why.** A window between the decision and its effects is a state the rest of the system can see and act on: a cancel after the insert, a leave or a takeover before the admission, an answer stored for a turn that finds it stale. Each needs its own contract, and #954's plan found six of them in one review round (#1248 round 4) once the join's admission moved after the commit. Removing the window removes the contracts. A port call inside a link body is the same problem in small: its callee is the transport's or a user's code, which can re-enter the keeper while the decision's effects are staged but not yet committed.

**A wait after the commit is a window, even when the next round re-checks.** Re-validating rounds make a window safe to cross. They don't remove it. A committed instance that parks for an external result reopens the window this rule removes. For example, a join that commits, owes a mapping, and idles until the mapping's answer arrives. Each input that can land while it waits (expiry, teardown, a dropped connection, a late answer, a retry) then needs its own re-check: the contract-per-window shape again. If the decision doesn't need the result, the effect is a command and the instance doesn't wait. If it does need the result, it's a request, filed before validate. If it needs neither and the outcome still matters (a failure the host must react to), the outcome comes back as an independent input in its own turn. In 2026-12, a code read of a proposal to let a committed join wait through re-validating rounds counted about seven window contracts, and none for the command shape (#546, issuecomment-7802691241).

**Prior art.** Phoenix's channel `join/3` answers inside the callback, so a join is accepted or refused in one call. Akka Persistence's `persist` stashes new commands between the decision and its handler, so no command sees the half-applied state. Nakama's and Colyseus's matchmaking and room joins each carry window machinery (reservations with timeouts, seat states) once the reservation and the seat are two steps.

**Where it's enforced.**
- P9's `FlowNoWaits`, for a flow written in the chain spelling: a gate after the link that `commits:` can't take a barrier wait (the wait's key type is `Never`). A hand-built `FlowLink` list isn't checked by it.
- A definition that replies through its host (`repliesThroughHost`) with a link after its commit is refused when it's added and when it's begun (`FlowDefinition.buildRefusal`).
- Only the commit step's answers (the flow's `.done`, and a decision's refusal in the entry that runs the commit) are handed to the host; every other exit is answered by the engine.
- The keeper's `callOut` traps while the engine has a flow frame lent, in a release build too.
- `FlowLinkCallOutLintTests` finds a `callOut` or a `flush` in a link body.
- `KeeperFlowLoopStart`'s init is private to the keeper machine's file: only the host's after-commit step (`initializationFlowAfterEntry`) can emit the flow's loops start.
- `ActFreezeLintTests` fails on a new `interimAct` call site (#1427).

Each message names this rule.

**Source.** The maintainer, 2026-12-10 (#161), on #954 plan §7.5; #1248 rounds 4–7.

**Not yet.** The join's flow (#954 5b-2) is its first user: its admission runs in the commit's step through the host's drain.

**A step link's rounds (#1637).** A step link is a loop as a link that runs again, never a link that leads back. Each round is one wake (a result, a failure with `failures: true`, the timer, a release), one segment and one turn, so this rule holds per round: the round decides from the model as it is now, stages its writes and its next request, and the commit files them. Two rules close the loop's own windows:
- **No carry-over (Q1).** Nothing passes from one round to the next except the model. The body gets no carried value; it reads what the earlier rounds wrote. A round that wants the next to know something writes it into the model.
- **Exactly one answer (Q2).** The caller can be answered mid-flow, on any round, and the flow goes on. The answer token (`FlowStep.answer`, taken with `consume step.answer`) exists only while the caller is unanswered, and `reply(_:)` consumes it, so a second answer doesn't compile. Dropping the token means "not yet", never "answered nil". The engine answers a caller that is still unanswered when the instance ends (its exit's value, or the abandonment answer), and a settled round's answer is dropped with the round, so the settlement answers that caller instead.

The host effects a round owes (`FlowStepNext.owes`) are commands in rule 7's sense: committed with the round's step and run by the host after the final check, in the same step (`flowTakeOwed()`).

## 7. The model is the only source of truth; host state follows it

Anything a decision reads lives in the model. The host keeps some state outside it: running tasks, timers, connections, and, until #546 B3, the adapter's session mappings. That state changes only as an effect the model owes: the apply decides, and the host runs it after the commit (rule 6). A worker never writes it. `interimAct` is the one exception, and it has an end date (#1427).

The other direction is an input, never a write. When the outside world changes on its own (a connection drops, a timer fires, a loop ticks), the change reaches the model as an input, a notification as in rule 4, and a turn decides what it means.

The four ways a flow meets the outside world:

| Way | Direction | When | For | Today |
|---|---|---|---|---|
| request | out; the answer comes back as an input | before the decision | uncertainty the decision needs | `.prepare`, a gate's `.request` |
| command | out | after the commit, in the same step | a one-shot effect | owed outputs (`.startFlowLoops`, sends) |
| wanted | out, declared | reconciled after each commit | a long-lived resource (loops, timers, subscriptions) | proposed, #1428 |
| input | in | queued into a turn | the outside world changed on its own | turn inputs, notifications |

Which one to use:
- You need an answer before you can decide: a request.
- You decided, and something should happen once: a command.
- You decided, and something should keep existing: wanted.
- The world changed: an input.

There is no fifth way. Writing state outside the model from outside a turn (`interimAct`) is an exception with an end date (#1427).

Two limits on these ways:
- In a flow, a link's request, filed before validate, only reads, or asks another machine for its decision. It never changes external state itself: the answering machine changes its own state, in its own commit (cross-actor rule 9). A change to external state, such as taking a hold, writing a mapping or registering a session, is an effect a step decides. It takes one of two forms: an owed command that the host runs synchronously in the commit's span, or a core effect (`Turn.request`/`run`) that runs off the actor and returns its outcome as an input. Neither leaves the decision waiting for it. Filing a state change as a link's request instead turns every exit before the commit into an undo: a reservation with compensation.
- A command never runs another machine's turn. It sends or posts an input to that machine, and that machine's own turn decides. A command that ran another machine's turn synchronously could re-enter the machine whose owed commands are still running (the lag timer's keeper sync re-enters the adapter, #546 B3-1c).

In Elm's terms: a request is a `Cmd` that returns a `Msg`, a command is a `Cmd` with no `Msg`, wanted is a `Sub`, and an input is a `Msg`.

**Why.** A write the model hasn't decided opens a window: reality has changed and the model doesn't know it, so every turn in between decides on stale facts. F6b's MF1 was one: the initialization flow started its loops from a worker's act, and a tick handler ran before the initialization ended (#1420).

**Prior art.** The Elm architecture: the model returns a `Cmd`, the runtime performs it, and its outcome comes back as a `Msg`. The transactional outbox: an effect is recorded with the decision and sent after the commit. Redux: state changes only through a reducer, and side effects run outside it.

**Where it's enforced.**
- `ActFreezeLintTests` pins the `interimAct` call sites (#1427).
- A producer start needs a token only the host's after-commit step can make (`KeeperFlowLoopStart`, F6b).
- The turn lint's `flow-act` rule checks what an `interimAct` body may hold.

**Source.** The maintainer, 2026-12-12 (#1427).

**Not yet.** The adapter's flows still write its session state through `interimAct` until #546 B3 moves that state into its model.
