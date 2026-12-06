# Handler and flow principles

The rules that shape how a land's handlers and multi-step flows are written and run. The maintainer decided them on 2026-12-06. Each rule gives why it holds and where it comes from.

Status: the target. Today's code follows rules 1 and 4 only in part, and rules 2, 3 and 5 not yet. #1097 (the concrete keeper and the four-stage handlers) and #954 (the chain API for flows) bring the code to them. Each rule ends with what is still missing.

## 1. Data and structure in the DSL, process in the chaining API

Describe data and structure with the result-builder DSL: `Land`, `Rules`, `AccessControl`, `ClientEvents`, `ServerEvents`, `Lifetime`. Describe a process with the chaining API: a handler's stages, and a #954 flow's links. Each thing has one spelling, never two.

- A handler is a one-link chain with trailing closures, and its method is named after its first stage: `HandleAction(X.self).prepare { } validate: { } apply: { }`.
- The closure-only `HandleAction(X.self) { }` stays. It is the apply-only shorthand, not a second spelling of the same thing.
- A chain's start alone isn't a node: `HandleAction(X.self)` with no stage doesn't build.

**Why.** A builder fits a declaration whose parts have no order: the land's handlers, its events, its access rules. A process has an order, and its stages pass values to each other, so it reads best as a chain. Then a user's handler and a #954 flow share one shape (a handler is a one-link flow). Two spellings for one thing would double the docs, the overloads and the type-check paths.

**Source.** #1097 plan §4.3, "The spelling" (rev 3.1); #954 plan rev 0.3 (chain spelling by first stage, `Flow` in `Rules`), D26. P13 type-checks the full overload set in this spelling: a 26-node land inside `Rules {}` and `Lifetime {}`, with no expression over 4 ms.

**Not yet.** Today's handlers take labelled closures (`HandleAction(X.self, validate:, apply:)`, `resolvers:`). #1097 PR B brings the chain spelling; #954 brings flows.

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

**Why.** Each stage has one property the core relies on:
- Only resolve awaits, so every wait sits before validate (rule 2).
- Only resolve throws, so a failure refuses the input before anything was written.
- Validate is pure, so a refusal writes nothing and needs no rollback.
- Apply can't throw, so a write that started always finishes.

**Source.** #1097 plan §4.2 (the four stages and `Verdict`) and §4.4 (one erased entry per handler); #954 plan §3.4 and D26 (a link is #1097's four stages, with its verdict type and labels).

**Not yet.** Today's validate throws instead of returning a verdict, and resolvers are declared per handler, not returned by a `prepare`. #1097 PR B adds the stages; step 6 brings the join (CanJoin and OnJoin become one `HandleJoin`).

## 4. Client events are notifications: no resolvers

A client event has no `prepare` and no resolvers. An event that needs data from outside the land is an action.

**Why.** An event is a one-way notification: no caller waits for its outcome, and nothing answers it. A resolver is async work whose failure has to reach someone; an event has no one to tell, and its order with the land's other inputs would depend on how long the resolver took. An action has a caller, a response and a refusal path, which is what async work needs.

**Source.** #1097 plan §4.3, the `HandleEvent` row (Q4): `EventChain` has no `prepare`. P13's `MNC_EVENT_PREPARE` shows the compiler refuses one: "value of type 'EventChain<Chat>' has no member 'prepare'".

**Not yet.** Today's `HandleEvent` takes no resolvers either; the rule makes that permanent, and #1097 PR B gives `EventChain` no `prepare`.

## 5. A multi-link flow writes its verdict types

A link in a multi-link #954 `Flow` writes its validate's verdict type: `-> Verdict<P> in`. A single handler, a one-link chain, keeps the unannotated shorthand.

**Why.** In a long chain, Swift infers types along the whole expression. An unannotated seam can move a type error to the wrong link, or make the type checker give up: in #954's P9 an unannotated ternary inside `Rules` turned one seam error in a 16-link chain into "unable to type-check this expression in reasonable time". In a single handler the error stays on the right handler, so the annotation buys nothing there: P13's E1 to E3 put 16 handlers in one `Rules` with one broken apply at the ninth. The error landed on that handler in 0.317 s unannotated and 0.303 s annotated, against 0.249 s with no error.

A guard-first validate needs the annotation anyway: a `return .refuse(…)` before the first `.accept(x)` leaves `Plan` uninferred. `-> Verdict<P> in` is the documented primary form; `Verdict { … }` around throwing guards is the secondary one, for migrating today's throwing validates.

**Source.** #1097 plan §4.3, "The Plan/Void pair and the error path" (P13 E1–E3), and §4.2, the inference rule (Q5, P11 and P13 cases C1–C16); #954 plan rev 0.3 ("seam types written out", P9).

**Not yet.** Flows arrive with #954, and the verdict type with #1097 PR B.
