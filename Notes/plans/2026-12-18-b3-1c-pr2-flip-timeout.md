# B3-1c PR 2: the flip timeout decides in its commit link and owes one command (#546)

Status: open · rev 0.2 · plan only. Rev 0.2 folds Review's GO on rev 0.1 (review 6404164382): Q1 and Q2 settled (see Rev 0.2 below). Rev 0.1 follows #1698's rev 0.2 (`7eb366fe9`): PR 1 is one PR, and its §2.4 takes the mailbox at each host and act query (see Rev 0.1 below).

- **Base:** main `930ba822b`.
- **Spec:** v6.14 §2 "flipTimeout (PR 2)", §0 and §3 (`origin/plan/b31c-v6` @ `c5748d0a8`).
- **Line references:** at `930ba822b` (P1) unless marked. `TA` = `Sources/SwiftStateTreeTransport/TransportAdapter.swift`, `F` = `TransportAdapter+Flows.swift`, `AM` = `AdapterMachine.swift`, `MI` = `AdapterMachine+Membership.swift`.

The spec fixes the shape:
- `run` stays the definition's commit link;
- its validate reads the item's ticket (E1, E2);
- its apply writes `inTurn.failed` (E3) and owes one command (E4–E7);
- `JoinWaiter.resolve` splits a host-only `settle` (G1);
- `pendingFlipTimeouts` is deleted (G2);
- the timer's task hop stays before the decision (G4);
- the command's log goes through `logAfterCommit` (G3).

This plan settles for Review what the spec leaves open:
- the names and types;
- which helper each step calls;
- the sites that change;
- what the command checks;
- the rows and mutants.

## Dependencies

| Dependency | What PR 2 uses from it | State |
|---|---|---|
| 0a (#1694) | `Turn.owe`, the one `runOwed` hand-off at an entry's end, C5 (no entry from inside `runOwed`) | in review (r4) |
| 0b | `AdapterMachine.Owed` and `TransportAdapter.runOwed`, its arm list and C8/launcher lint (`LinkWorkerAwaitLintTests`' command-task rows, astra's 0b) | implementing |
| flow-commit-owes (`feat/flow-commit-owes` @ `7d86f4d14`, plan GO) | the frameless owing `.validate(_:yields:commits:…)` overload: an apply that returns `FlowOwing<Next, M.Owed>`; the engine stages the owes with the step, so a refused or settled step drops them | code done locally, PR after 0a merges |
| PR 1 (#1698's plan, rev 0.2, `plan/b31c-pr1-model-move` @ `7eb366fe9`; one PR) | `AdapterMachine.sessions.joining: SortedMap<SessionID, JoiningDecision>` (`ticket`, `inTurn.failed`), the model function behind `.sessions(.failJoin(session, ticket, reason))`, and the host table `joiningHosts[SessionID]` (held events, deferred inbound), checked against the ticket | plan in review |

PR 2 stacks on PR 1's code and on flow-commit-owes. Nothing in it needs 0b's two existing commands; it adds a third arm beside them.

## D1. The item carries the ticket (G2)

- `MembershipItem` (MI:23, `@PlainData`, `FlowValue`) gains `flipTicket: SessionTicket?`. `SessionTicket` is `Ticket<SessionLifeKey>` (AdapterTicketKeys.swift:50), plain (spec rev 6.10, `Generations.swift`).
- `runFlipTimeout` (TA:2070–2079) sets `item.flipTimeout = true` and `item.flipTicket = ticket`, then `sendAndWait(.membership(item), cancellation: .ignoresCancel)` as today.
- **Deleted:** `PendingFlipTimeout`, `pendingFlipTimeouts` and `nextFlipTimeoutKey` (TA:3779–3784), the insert and the `defer` remove (TA:2071–2074), and `item.key` for this chain (TA:2077). `item.key` stays for the join start (TA:3033).
- `pendingChainRendezvousCountForTesting` (TA:5001) becomes `pendingJoinStarts.count` (PR 1's `joinStarts.count`) plus the engine's live `flipTimeout` instances. The engine count is read with `core.read`, as a count of `flows.records` whose `definition` is the flip timeout's index (`flipTimeoutIndex`, F:165), the engine's existing pattern for live instances by definition (`flowInstances(definition:group:_:)`, Flow.swift:1993 at main `0087a0bdd`, filters the same records by `record.definition`). No dedicated engine counter (Review, Q2). The function's name and meaning ("chains that haven't answered") stay. Its 4 uses in 3 test files keep working (P1 (i)).

## D2. The decision: `run`, the commit link

```swift
.validate("run", yields: MembershipItem.self, commits: .cancelContract) { model, gated -> FlowVerdict<Void> in
    model.flipTimeoutVerdict(gated.value)                 // E1, E2
} apply: { model, gated, _ in
    model.sessions.failJoin(gated.value.session, ...)      // E3: inTurn.failed = true (PR 1's model function)
    return FlowOwing(gated.value, owes: [.flipTimedOut(session:, ticket:)])  // E4–E7
}
```

- **E1, E2 (validate):** `sessions.joining[item.session]?.ticket == item.flipTicket`. A ticket that is nil, or not the record's, refuses with `FlipTimeoutRefusal.stale`. A missing record (the session flipped, was removed by a disconnect, or a newer admission replaced it) refuses the same way.
  - The refusal reaches `onFailure` → `.failed(error)` (spec J11's path), and `runFlipTimeout` ignores the answer as today (`try?`).
  - A refused round stages nothing (flow-commit-owes A2).
- **An already-failed record is accepted, as today.** `timeOutJoin` (TA:2187–2189) checks the ticket only. `failInTurnJoin` then re-marks `failed`, repeats the discards (no-ops by then) and returns at the resolved waiter, so no second count or log. Keeping the validate to the ticket keeps that; the command's waiter check (D3) keeps "no second count". Settled (Review, Q1): accepted, as today. The `failed` write is idempotent, the discards find nothing, and the command's `waiter.result == nil` guard returns before the count and the log; T8 pins it.
- **E3 (apply):** the same model write `failInTurnJoin` makes for this reason (TA:2211, `removeRecord: false`), through PR 1's model function, inside the commit's step. No query: the apply runs in an adapter step and writes `self`.
- **E4–E7 (apply's owes):** one `.flipTimedOut(session: SessionID, ticket: SessionTicket)` (D3), through the owing overload, so it is staged with the step and handed to `runOwed` at that entry's end only if the step commits.
- **The `timeout` link is deleted** (F:225–227): its prepare, its worker and its `interimAct` (ActFreezeLint 6 → 5). The flow's reply type becomes `MembershipItem` (the commit's value) instead of `Bool`. Its only reader, `runFlipTimeout`, ignores it.
- **Deleted with it:**
  - `flipTimeoutAct` on the access (F:56–59) and on the adapter (TA:2091–2093);
  - `timeOutJoin` (TA:2187–2190);
  - PR 1's act query `.sessions(.failJoin(session, ticket, .timeout))`, the first statement of the act's segment, whose step takes the adapter's mailbox and checks the ticket (#1698 rev 0.2 §2.4's `flipTimeoutAct` row, §4's FT row). Its ticket check is now the validate's and its write the apply's, both in the commit's step, so PR 2 removes one of §2.4's mailbox-taking act sites and adds none: the commit's step is already an entry of the flow's own (see D5).

## D3. The command `.flipTimedOut(session, ticket)`

`runOwed`'s arm, synchronous host work only. It runs at the hand-off of the entry whose step committed `run`:
1. **Held and deferred (E4).** If `joiningHosts[session]` matches `ticket`, discard its held events (not the queued ones: `includingQueued: false`, as TA:2206 for this reason) and its deferred inbound, with today's counters. The helpers are today's `discardHeldEvents(of:includingQueued:)` and `discardDeferredInbound(of:)`, on PR 1's host table.
2. **The waiter (E5–E7).** `guard let waiter = joinWaiters[session], waiter.ticket == ticket, waiter.result == nil else { return }`, then:
   - `inTurnJoinFailures[.timeout] += 1` (E5);
   - the log through `logAfterCommit` (E6, G3);
   - `waiter.settle(.failure(.timeout))` (E7, G1).
   
   `waiter.ticket == ticket` is new: today the act checks the joining record's ticket only, and the waiter of the same session is the same admission's. Within one entry nothing can replace it, so the check changes nothing on a correct run; it stops a command from settling a newer admission's waiter if that ever stops being true.

**G1, the split** (TA:747–762):
- `settle(_ outcome:)` is host-only:
  - `guard result == nil`;
  - set `result`;
  - `timeoutArm = nil`, with no core send;
  - `attemptEnd?.endFlip(outcome)`;
  - resume the continuation.
- `resolve(_:on:)` becomes `settle`, plus the `.cancelFlipTimeout` send when an arm was set.
- The other four callers keep `resolve`: supersede TA:2040, `failInTurnJoin` TA:2222, disconnect TA:2725, flip TA:5945. Here no cancel is needed: the timer fired, which is why this chain runs.
- `failInTurnJoin` keeps calling `resolve` for its other reasons; only the timeout path left it.

**C8 declaration (0a H5, 0b's lint):**

| Host state touched | Non-isolated? | Who may observe it first |
|---|---|---|
| `joiningHosts[session]` held events and deferred inbound, their counters | no (actor state) | nothing: the hand-off runs before any later entry or segment of the adapter |
| `inTurnJoinFailures` | no | diagnostics readers only |
| `commitLogs` (append, when nested in a sync commit; G3) | no | the sync commit's end, which flushes them |
| the waiter: `result`, `timeoutArm`, the continuation | no | `awaitJoined`'s caller, resumed by `settle` |
| `attemptEnd.endFlip` → the router launches its own `Task` (LandRouter:1255) | `JoinAttemptEnd`'s lock | the router's task, after the hand-off |

- **Launchers:** the arm launches no task itself. `endFlip` reaches a callee that launches one (the router's), so the arm's entry in 0b's launcher list names `(TA, flipTimedOut, attemptEnd.endFlip)` with that reason.
- **No helper the arm calls reaches `coreSend`, `lagQuery`, `query` or `send`.** `settle` is the split that makes this true; 0a's C5 trap checks it on every row run.

## D4. What the commit changes before the command runs

The apply marks `failed` in the commit's step; the command runs at that entry's end. Between them, in the same entry (a nested or batched entry can run other work first):
- a targeted event for the session isn't held: `holdsEvents` reads `failed` (TA:5658–5660), so it is dropped and counted;
- a frame from it isn't deferred: `deferInbound`'s `joinFailed` guard (TA:3857, 3872);
- the join can't flip: `isReadyToFlip` requires `!failed` (TA:722).

Today the same three hold from the act's segment on; the act runs in a later step than the commit (the `timeout` link's worker), so the window between the decision and the host work shrinks. Row T5 pins the three.

## D5. Sites that change, by kind

| Site | Today | After PR 2 |
|---|---|---|
| F:222–224 `run` | accept, pass the item on | validate E1–E2 on the model; apply E3 and owes `.flipTimedOut` |
| F:225–227 `timeout` | prepare + worker `interimAct` → `flipTimeoutAct` | deleted |
| F:56–59, TA:2091–2093 `flipTimeoutAct` | act; after PR 1, `.sessions(.failJoin(…, .timeout))` first in its segment (a top-level query: it takes the mailbox, and its step checks the ticket, #1698 §2.4), then host work | deleted: the ticket check moves to `run`'s validate and the write to its apply, in the commit's step (no extra entry, no extra take); the host work moves to the command |
| TA:2187–2190 `timeOutJoin` | ticket check, `failInTurnJoin(.timeout)` | deleted (validate + apply + command) |
| TA:2070–2079 `runFlipTimeout` | rendezvous insert/remove, `item.key` | `item.flipTicket`; no table |
| TA:3779–3784 | `PendingFlipTimeout`, the table, its key counter | deleted |
| TA:5001 | `pendingJoinStarts.count + pendingFlipTimeouts.count` | `joinStarts.count` + the engine's live flipTimeout instances |
| TA:747–762 `JoinWaiter` | `resolve` only | `settle` (host-only) + `resolve` (= settle + cancel send) |
| MI:23 `MembershipItem` | `key` hands the ticket over | `flipTicket: SessionTicket?` |
| 0b's `Owed`, `runOwed` | two arms | a third, `.flipTimedOut`, with its C8 and launcher entries |
| `LinkWorkerAwaitLintTests.interim` (`link: "timeout"`, P1 (h)) | listed, `removedBy: "B3-1c PR 2"` | removed (15 → 14) |
| `ActFreezeLintTests` | `== 6` | `== 5` |

The timer side doesn't change: `.armFlipTimeout`, the fire's emit and `startFlipTimeout` (AM:34–39, 438–442; TA+TurnActor:45; G4).

## Rows

All in `Tests/SwiftStateTreeTransportTests/`; the flip-timeout rows of `TransportAdapterJoinFlipTests`, `RoutedJoinSupersededTests` and `TransportAdapterJoinHeldEventsTests` (the 6 `flipTimeoutForTesting` uses, P1 (i)) are carried and must stay green unchanged.

| Row | Observation | Mutant (red) |
|---|---|---|
| T1 timeout | A joining session whose timer fires with its current ticket: `awaitJoined` throws `.timeout` once; its held events and deferred inbound are discarded and counted; `inTurnJoinFailures[.timeout] == 1`; one log; the record stays, marked failed (`isJoinFailedForTesting`) | the apply owes nothing (`FlowOwing(…, owes: [])`) → the caller hangs to the bound |
| T2 stale ticket | `flipTimeoutForTesting` captured before a newer admission of the same session, run after it: the round refuses, nothing is owed, the newer join flips | validate skips the ticket check → the newer join fails `.timeout` |
| T3 no record | the timer's chain after the session flipped, and after it disconnected: refused, no command, no count | validate accepts a missing record → a command runs (count 1) |
| T4 settled | the timeout's commit step whose final check fails (the land failed during the step): nothing reaches `runOwed`, the waiter stays unresolved until the land's end answers it, `failed` isn't committed | stage the apply's owes before the final check (flow-commit-owes O1, at the adapter) → a `.flipTimedOut` reaches `runOwed` |
| Rev 0.3 | T4 corrected (Review/Code-2): settlement keeps model writes and drops staging (Flow.swift settle doc); the adapter's final check is nil, so the row is dropped, covered by #1701 A3 | — |
| T5 window | between the commit and the command (a hold at the adapter's `runOwed` hand-off, 0b's seam): a targeted event is dropped and counted, not held; an inbound frame is dropped, not deferred; the session doesn't flip although its join became ready | the apply doesn't write `failed` (the command does) → the event is held, or the join flips |
| T6 settle | the command makes no core send: `.cancelFlipTimeout` isn't stepped (a recording of the adapter's inputs), and `timeoutArm` is nil after | the command calls `resolve` → 0a's C5 trap (a debug exit test: CI, not on the Mac) |
| T7 rendezvous | a chain parked on its lanes counts 1 in `pendingChainRendezvousCountForTesting`, 0 after it ends; the adapter has no rendezvous table (a grep row: no `pendingFlipTimeouts` in Sources) | the count ignores the engine's instances → T7 and the 3 files' existing rows red |
| T8 twice | the same ticket's timeout run twice: the second round is accepted (already failed) and its command finds the waiter resolved: count stays 1, one log | the command counts before its waiter check → count 2 |
| T9 router | a routed join's timeout: `attemptEnd.endFlip(.failure(.timeout))` once, the router answers once (the carried `RoutedJoinSupersededTests` rows) | — (carried rows) |
| X1 pins | ActFreezeLint `== 5`; LinkWorkerAwaitLint's interim list 14; FlowLinkCallOutLint extended (spec §3); 0b's command-task lint lists `.flipTimedOut` and its launcher | the lint rows' own mutants |

Mutants T1–T8 are source mutants, listed in the code PR's body for the cloud kit. The T6 mutant is an exit test; it runs in CI and the cloud, never on the Mac.

## MUST NOT

- No write of `joining` (or any moved field) outside the apply or PR 1's model functions; the command writes host tables only.
- No core entry from the command: no `resolve`, `coreSend`, `lagQuery`, `query`, `send` (C5).
- No owe from the validate, the lane links or the gate.
- No change to the other four `resolve` callers or to `failInTurnJoin`'s other reasons (their PRs).
- No change to the timer (`.armFlipTimeout`, the fire, `startFlipTimeout`).

## Verification

- **Mac** (the slot, debug):
  - `TransportAdapterJoinFlipTests`, `RoutedJoinSupersededTests`, `TransportAdapterJoinHeldEventsTests`, `JoinEndChainTests`, `TransportAdapterRegisterSessionTests` and the new rows, with `--skip` for each file's exit tests;
  - the lint filter (`ModelHoldsLintTests|TurnRulesLintTests|LinkWorkerAwaitLintTests|PlainDataLintTests|ActFreezeLintTests`).
- **CI:** the full suite, T6's exit test, E2E.
- **Cloud:** T1–T8's mutants.
- The implicit-order sweep (`sst-core-change` step 4): PR 2 moves the host work from a later step's act to the commit entry's hand-off, which removes a step between them, so the touched targets run `--no-parallel` once and with a 100 ms delay at the hand-off over the whole Transport module.

## Pull requests

| PR | Carries | Exit |
|---|---|---|
| B3-1c PR 2 (one PR, one commit per step: D1, D2, D3, D5's pins and seams) | D1–D5; rows T1–T9, X1 | T1–T9 green on the Mac and in CI; their mutants red in the cloud; ActFreezeLint 5; LinkWorkerAwaitLint 14; the implicit-order sweep |

One PR: the spec has one per flow, and every step here changes the one flow. It opens after 0a, 0b, PR 1 and flow-commit-owes merge.

## Open questions

- **Q1 (settled, rev 0.2):** an already-failed record is accepted, as today (D2); T8 pins it.
- **Q2 (settled, rev 0.2):** the rendezvous count reads `flows.records` by definition index through `core.read`, the engine's existing pattern (D1); no dedicated counter.

## Probes

- `Notes/plans/probes/2026-12-18-b3-1c-pr2-flip-timeout/P1-flip-timeout-sites.sh` (`.out`), `git grep` at main `930ba822b`, no build. Its sections:
  - (a) the flow's links;
  - (b) the chain's start and rendezvous table;
  - (c) the act, `timeOutJoin` and `failInTurnJoin`'s 8 callers;
  - (d) `resolve`'s core send and its 4 callers;
  - (e) the failed mark's effect on holding and deferring;
  - (f) `MembershipItem` and `SessionTicket`;
  - (g) the core timer;
  - (h) the pins: 6 `interimAct` sites, the `timeout` lint entry;
  - (i) the test seams' users.
- **Verified by P1:**
  - D1's deletions and their only users;
  - D2's sites;
  - G1's callers;
  - D4's three guards;
  - D5's table.
- **Assumptions**, each with the row that checks it:
  - PR 1's names (`sessions.joining`, `failJoin`, `joiningHosts`) are #1698's plan as of rev 0.2 `7eb366fe9` (unchanged from rev 0); the code PR follows PR 1 as merged.
  - The adapter's final check can be failed during the timeout's commit step for T4: assumed from the engine's settlement rule (flow-commit-owes A3); T4 is written red-first.
  - 0b's hold at the `runOwed` hand-off exists for T5 (spec H7); if it doesn't, T5 adds it as a test seam.
  - (Settled in rev 0.2: the engine's records carry `definition`, and `flowInstances` already filters them by it, Flow.swift:1993 at main `0087a0bdd`; D1 counts them the same way.)

Probes: P1 — rev 0: a git grep census at main `930ba822b` (`P1-flip-timeout-sites.sh`, output `P1-flip-timeout-sites.out`); no build (the plan changes documentation only).

Probes: none — rev 0.1 re-reads #1698's rev 0.2 at `7eb366fe9` (§1.2's names, §2.4's `flipTimeoutAct` row, §6's one PR); no new source fact.

## Rev 0.1 (#1698 moved to rev 0.2)

| Point | Change |
|---|---|
| Dependency | PR 1 is one PR (#1698 rev 0.2 @ `7eb366fe9`), not 1b; every "1b" reads "PR 1" |
| Names | `sessions.joining`, `failJoin`, `joiningHosts` are unchanged in rev 0.2 (its §1.2) |
| The `flipTimeoutAct` site | It is one of §2.4's act sites: PR 1 makes its `.failJoin(…, .timeout)` query the first statement of the act's segment, taking the mailbox, with the ticket check in its step. PR 2 deletes that site: the check and the write move into `run`'s commit step, which is already an entry, so PR 2 adds no mailbox take (D2, D5) |

Probes: none — rev 0.2 folds Review's answers to Q1 and Q2; the one source fact (`flowInstances` filters `flows.records` by `record.definition`) was read at main `0087a0bdd` (Flow.swift:1990–2002), as Review cited it.

## Rev 0.2 (Review's GO on rev 0.1, review 6404164382)

| Point | Change |
|---|---|
| Q1 | Settled: an already-failed record is accepted, as today; idempotent write, empty discards, the waiter guard before the count and the log; T8 unchanged |
| Q2 | Settled (a should): the rendezvous count is `flows.records` filtered by the flip timeout's definition index, through `core.read`, as `flowInstances` (Flow.swift:1993) does; no dedicated counter. This settles rev 0's unverified assumption |
| Rev 0.3 | T4 corrected (Review/Code-2): settlement keeps model writes and drops staging (Flow.swift settle doc); the adapter's final check is nil, so the row is dropped, covered by #1701 A3 |


Probes: none — rev 0.3 drops an unreachable row under the existing settlement contract tested in #1701 A3.
