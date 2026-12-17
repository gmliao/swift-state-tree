# Turn design across actors

`handler-principles.md` shapes one handler or one flow inside one machine. This guide covers a flow whose decision and effects span machines: the transport adapter, the land keeper, the transport. Each rule below comes from a class of finding that the plan reviews of #1248 (the host's frame for link bodies) and #1249 (B3, the adapter's membership on the turn core) kept finding again in a new place. The checklist at the end turns the rules into a table that a plan fills in and that a review checks row by row.

The rules are the architecture's specification: what the turn core and the flow engine are built to guarantee for a machine that runs on them. The ownership table and the review checks below are the hand-checked stand-in for transitional code that doesn't run on them yet (the adapter's membership until B3 lands), and for the gaps no tool covers yet.

Status: the target. Rule 1 is `handler-principles.md` rule 6, read across machines (#1260 lands it). Rules 2–7 are what #1249's plan settled for B3; rule 3's hop clause and rule 8 come from the reviews of #1262 (B3-1's lanes) and #1263 (the keeper's flow items). Rule 9 comes from the 2026-12-17 decision on #546 (commands, not post-commit waits) and #1685. Each rule says what already enforces it and what only a review checks today.

## 1. One turn from each machine's decision to its effects and its reply

Inside one machine, from the decision to its effects and its reply is one turn (`handler-principles.md`, rule 6). Across machines, each machine's commit follows that rule on its own. The gap between two machines' commits is not a wait after a commit point. It is a saga step, and any compensation runs before the later machine commits.

- A machine that needs another machine's decision files a request before its own commit point, and commits in the step that receives the answer. The request is the other machine's input. Whatever it changes there, it changes in that machine's own turn (rule 9). A call that writes another actor's state directly is not a request but a command, owed after the commit (`handler-principles.md` rule 7).
- The answering machine replies in its own commit's step. It never parks the answer for a later turn.
- A synchronous answer the commit needs (an admission, a port's verdict) is taken in the commit's own step, after the final check.

**Why.** A window between a decision and its effects is a state the rest of the system can see and act on: a cancel after the insert, a leave or takeover before the admission, an answer stored for a turn that finds it stale. #1248's round 4 found six such contracts once the join's admission moved after its commit. Removing the window removed all six. Across machines the window can't be removed, so it is made explicit: one machine's commit, a request in flight, the other machine's commit, each with its own reply boundary.

**Prior art.** Phoenix's channel `join/3` (one call decides and answers); Akka Persistence's `persist` (no command between the decision and its handler); sagas (Garcia-Molina and Salem, 1987) for the step between two commits.

**Enforced by.** P9's `FlowNoWaits` (a gate after `commits:` can't take a barrier wait). With #1260: `FlowDefinition.buildRefusal` (a host-replied definition has no link after its commit), the keeper's `callOut` check while a flow frame is lent (release builds too), and `FlowLinkCallOutLintTests`. A review checks each machine's reply boundary.

## 2. External waits only before validate, as requests

A wait on anything outside the machine is a request filed before validate. Its result comes back as a turn input, whose handler re-reads the current state. A link never holds a machine-wide resource across a wait that the core counts but doesn't own.

**Why.** #1249's first revision built per-session lanes on the turn core's `Hold`. A hold is a counter, not an owner: two requests could hold one key at once, and a hold ended with its request, so a parked input could step in between two links. A lane had to become a lock that a flow instance owns, taken by a link and released by the engine at every exit.

**Prior art.** Elm's `Cmd`/`Msg` and Erlang's `gen_server` call/reply: the effect goes out, and its result is a new message.

**Enforced by.** The types, in part: a link's `validate` and `apply` are synchronous and take no `Turn` (`FlowDecision`), so nothing can be awaited or requested between them. `TurnRulesLintTests`' machine-file rule (no task, `nonisolated(unsafe)` or `@unchecked Sendable` in a machine's file) keeps a step from starting a wait of its own. That a wait comes before validate as a request, and who owns what it holds, is a review check.

## 3. Every async result carries a generation, compared before any mutation

A result that crosses an `await` or a machine boundary carries the generation of what it acts on: an entry's `Epoch`, a session's ticket, a connection generation, a D55 issue. The receiver compares it with the current one in the same segment as the write, and drops a stale result with no write.

- Compare **before** the guarded write. A check after the write can suppress a follow-up, but it can't undo the write.
- Tell "current at n" from "retired through n". A mark that only says "the highest seen" accepts a result at the very issue it was told was retired, or refuses a valid rebind to the current one.
- Act by generation, never by key alone. A cleanup keyed by session or player removes a newer entry that a retry inserted (`leaveEntry(player, generation)`).
- Compare in the act's own segment. A design must not depend on which executor a nonisolated async function runs on: a compare and the write it guards sit in one synchronous segment, a turn handler or a fenced act (#1266), which is correct whichever way such a function runs. A compare one call early isn't enough: between an `await` and the act that follows a call, the actor can run other work. In this package a nonisolated async closure leaves the actor before its body runs, and its call back into the actor is a second hop, so a check placed before `await operation()` doesn't guard what the callee does. Read the token in the segment that enqueues the work, pass it in, and compare it in the callee's first synchronous segment, before its first act.

**Why.** #1249's round 2: a late compensating leave keyed by session would remove a retried join's new entry. In round 3, `registerSession` wrote `playerSessions` before it returned the generation, so dropping a stale answer couldn't undo the map write. Also in round 3, a single high mark let a bind held at issue 7 pass after 7's retirement (`7 < 7`). #1262's round 1 put the membership epoch's check in the segment that resumed with a join start's lane grant. The body was `await operation()`, a nonisolated closure, so a teardown during its hop onto the adapter still started a keeper join. Round 2 moved the check into `startJoinQueued`'s first segment, with the epoch read when the start was enqueued (`teardownInTheHopToTheStartStartsNothing`).

**Prior art.** Fencing tokens (Kleppmann, "How to do distributed locking", 2016); this repository's `GenerationTable` with `ifCurrent`, whose closure can't await.

**Enforced by.** `ifCurrent`'s non-async closure (the type system); the reentrancy rule's hold tests (`HoldPoints`, `TestGate`), with a hold at the callee's entry for the hop. Which results carry a generation, and in which segment the compare runs, is a review check.

## 4. Order travels with the request

When the outcome depends on which of two requests came first, the order is a number assigned where the requests are first serialized, and it travels with them through every hop. A later machine compares numbers, never arrival order. The number fences the **first destructive step**, not only the final decision.

**Why.** On main, #234's rule (the newer attempt for a player wins) relied on the adapter's land-wide membership queue holding join starts in order. #1249's round 2 found that removing the queue let two workers' requests reach the keeper in either order. Round 3 found that stamping the number at the adapter was still too late: the router numbers an attempt before its land lookup, so an attempt that stalls in the lookup can reach the adapter after a newer one. The keeper's intake can also start a takeover before the resolve link compares numbers, so the fence has to come before the takeover.

**Prior art.** Lamport timestamps; ticket locks (the order is the ticket, not the arrival).

**Enforced by.** A red-first case per order: hold the newer request's hop, deliver it first, and expect main's verdict. A review checks where the number is assigned and which step it fences first.

## 5. Every path that releases a resource wakes its waiters

A lock, a lane or a slot is handed on in one place that every release path runs through, not in a list of callers that remember to do it. The handoff loops until nothing is left to hand on, since waking one waiter can release another.

**Why.** #1249's round 2 drained freed lanes after a list of engine entries. The list missed `flowAbandoned`, where a request's deadline ends an instance, and `flowEnd(where:)`, which the teardown calls. A leave queued behind a join that timed out would wait forever on an idle land. Round 3 made the drain the epilogue of every machine hook that has a turn, with a debug trap at each hook's start if anything is still freed (P-B3-4).

**Prior art.** The lost-wakeup problem: the signal belongs on the unlock path (`pthread_mutex_unlock` paired with `pthread_cond_signal`). Hoare-style handoff to the oldest waiter (FIFO), not Mesa-style wake-all, keeps the oldest from starving.

**Enforced by.** The engine's lost-wait witness (`FlowTable.lostWaits`). With B3-1: the epilogue's debug trap. A case per exit kind (done, refusal, deadline, cancel, teardown) checks that the next waiter runs with no other input.

## 6. Each cleanup has one owner

Every effect that may need undoing has exactly one owner of its cleanup on every path: the instance while it lives, a named late-result path after it retires. The owner is decided before the last point that can file the cleanup. Cases count the cleanup's **effect** (one OnLeave), not its filings, since a second filing that is a no-op by generation is allowed.

**Why.** #1249's round 3: the compensation ran only when the session had ended. A live inserted result that `bind` then refused (a retired issue) had no cleanup owner, and the late-result path never saw it, because it arrived live. Round 2 also showed that a compensation can't be an exit body: the engine releases the instance's acquires at the exit, so the compensation is a link before the exit, and it holds the lane until its leave returns.

**Prior art.** Sagas: each step's compensating action, owned by the saga, not by whoever notices the failure.

**Enforced by.** Review: the ownership table's cleanup column. Cases: hold the result across each owner change (live, deadline, teardown) and count the effect once.

## 7. Define the success point before the guarded mutation

A flow names the point after which it has succeeded and can't be undone, and the mutations that success guards happen after that point, never before. A check that runs after a guarded write can only report the problem.

**Why.** In #1249's rounds 2 and 3, the join answered success from `bind` while the session wasn't yet ready to receive frames, and the readiness predicate on main (`consumed && transportRegistered && !failed`) had no owner. The fix put success at the flip and gave the readiness transition the request for a sync turn. In #1248, a failure posted between the admission and its reply made the success point the failure mailbox's re-read after the admission.

**Prior art.** A transaction's commit point; a linearization point.

**Enforced by.** Review. A case holds the flow between its success point and the guarded write, and checks that a failure there is reported with no write.

## 8. A failure stops every exit and every commit, and the first cause wins

Once the host has failed, no exit body runs and no step commits. The engine reads the host's check before an exit body (`onDrain`, `onSuperseded`, `onCancelled`, `onFailure`) and before each commit decision, and records what it finds. When two failures race, the first one recorded is the land's cause, and a later post doesn't replace it.

- Link bodies may still run on a failed host until the step's final check. Under rule 1 they are turn-pure: they write the model and stage outputs, and make no port call (`callOut` traps while the frame is lent). The check then settles the step and drops what they staged, and a failed land publishes no model state. Exit bodies are different: they decide the caller's answer and its cause.
- Read the record again after any part of a step that can record a failure, such as the supersede walk, whose exits read the host's check. A snapshot taken before that part lets a host whose check reads nil again commit the step.
- Read set-once sources in the order they are set. The drain flag holds the cause the land failed with, so it comes before a mailbox that a transport may still post to.

**Why.** #1263's round 0: `endCore` ended through `flowEndAll`, whose walk gave each parked flow its `.drain` exit and so ran its `onDrain`, on a keeper that had failed outside any flow entry. The engine records a failure only from its own final check at a step's end, so it had recorded nothing. That check also read the mailbox before the drain flag, so a later post could replace the land's cause in a caller's reply. Round 1 read the host's check before the walk, and a flow result that arrived during the failed keeper's teardown still ran `onDrain`. Round 2 put the read at the exit, for every host. A read at every entry would have broken the engine's contract that an entry on a failed host runs its links and the final check settles them (#1089). The supersede walk's exits could then record a failure that `finishStep`'s earlier snapshot missed.

**Prior art.** Fail-stop processors (Schlichting and Schneider, 1983): a failed processor halts before any further state change, and every other part can detect its failure. First error wins: Go's `errgroup.Group` keeps the first non-nil error.

**Enforced by.** The engine's `failStop` rule cases (`FlowEngineRuleTests`) and their mutants (`FlowProbeActor`); with #1263, the exit's read of the host's check (`resultDuringFailedTeardownSkipsOnDrain`). A case per exit kind, and one per host whose check recovers, is a review check.

## 9. Machines change each other only through inputs, and read each other through queries

A machine's state is changed only by its own turns. Another machine that wants a change sends it an input; the input usually comes from that machine's own commit, as an owed command. The receiving machine's turn validates it (a generation, an owner) and applies it. If the answer matters to the sender, it comes back as an input in the sender's own turn. Another machine reads that state through `read`, or through a query whose step changes nothing (a core `query` can change state: it is an entry with an answer, and counts as an input). No await happens inside the read. A read that a decision needs synchronously is served by an explicit published read model: a snapshot that only the owner's turns write, documented as possibly stale by the time the next input arrives. Readers may decide from it, but the owner re-validates whatever input they send back; that is what keeps a stale snapshot safe. A machine on the turn core has no public method that changes its state outside a turn. Any mutating entry point to host state is to be reachable only through its turn path, by a token only that path can construct (#1428, open).

**Why.** A mutating method that anyone can await means no turn decides when the state changes, in what order, or for whom. Every await between two callers becomes a reentrancy window. Owners, generation compares and undo-on-failure paths then grow as patches over it. `WebSocketTransport.mapSession` (which takes a hold) is today's case, and #1685 moves it.

**Prior art.** Erlang's `gen_server`: `cast` and `call` go in as messages, and only the server's callbacks touch its state. CQRS, for the split between commands and queries. Elm, where outside code never writes the model.

**Enforced by.** The turn core's entries: a model is reachable only as `inout` inside a step. From outside, it is reachable only through the entries (`send`, `query`, and the core's own job entries) and through `read`, a borrowing read between steps. Until #1685, a review checks host-actor APIs (the transport). Once the link-worker await lint lands, it freezes today's direct calls.

## The ownership table

A plan for a flow across machines fills in one row per point the flow decides, waits on, releases or cleans up. A review checks each row. Every cell is filled: a column that doesn't apply to a row says `none — <reason>` (a lane's handoff has no success point of its own), as a Probes line does. An empty cell is a finding.

| column | what it says | rule |
|---|---|---|
| point | what is decided, held or released (a lane, an admission, a registration, a cleanup) | — |
| owner and step | the machine, and the step (hook, link) that acts | 1, 2 |
| fence | the generation or number compared, and where (before which write) | 3, 4 |
| success point | the point after which it can't be undone; what it guards | 7 |
| release and wakeup | every exit that frees it, and where the waiters are woken | 5 |
| cleanup owner | who undoes it, on each path (live, deadline, teardown) | 6 |
| main's behavior | kept, or a named differential with its expected outcome | — |
| red-first case | its name, its expected outcome, and the pull request it lands in | — |

The "main's behavior" column comes from #1248's rounds 6–8: a behavior the plan changes without naming it is the finding that needed the most rounds to settle.

**When a plan is ready.** Every row's owner and fence are fixed. What a review then finds at a finer grain than a row's owner or fence becomes a named red-first case in the implementation's pull request, not another plan revision (#1248 rev 0.5.17 onward, #1249 rev 4).

## What a tool can check

| rule | checked by a tool today | candidate |
|---|---|---|
| 1 | `FlowNoWaits` (compile); with #1260: `buildRefusal` (add and begin), the lent-frame `callOut` check (release builds too), `FlowLinkCallOutLintTests` (`callOut` and `flush` in a link body) | — |
| 2 | `FlowDecision`'s synchronous stages (the types); `TurnRulesLintTests`' machine-file rule | — |
| 3 | `ifCurrent`'s non-async closure | a lint for an async result handler that writes before a generation compare, or the fenced act as a framework type (#1266) |
| 4 | — | a harness helper that delivers two hops in reverse order |
| 5 | `FlowTable.lostWaits` | the drain epilogue's debug trap (B3-1) |
| 6 | — | a harness counter for effect applications per entry generation |
| 7 | — | — |
| 8 | `FlowEngineRuleTests`' `failStop` cases and their mutants (`FlowProbeActor`); with #1263, the exit's read of the host's check | a table-driven rule case: fail the host outside a check, then drive each exit kind, with a host whose check recovers, and count exit bodies run and steps committed |
| 9 | the turn core's entries (send, query, job entries, `read`; `inout` model only in a step) | the link-worker await lint (frozen interim calls, once it lands); a token on host-actor mutating methods (#1428); #1685 for the transport |

The rest is the ownership table's review.
