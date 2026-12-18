# B3-1c PR 3: the join start decides in its commit link and owes `.startJoin` (#546)

Status: open · rev 0.1 · plan only. Rev 0.1 records Main's approval of Q1 and its conditions (see Rev 0.1 below).

- **Base:** main `66b52bfec`.
- **Spec:** v6.14 §2 "joinStart (PR 3)", H1–H8, DI-4, DI-5 and DI-7 (`origin/plan/b31c-v6` @ `c5748d0a8`), and #546's design inputs D4, D5, D7 and D11 (issuecomment-7826691206).
- **Built on:** PR 1's plan (#1698, rev 0.2, merged) and PR 2's (#1699, rev 0.2, merged).
- **Line references:** at `66b52bfec` (P1) unless marked. `TA` = `Sources/SwiftStateTreeTransport/TransportAdapter.swift`, `F` = `TransportAdapter+Flows.swift`, `WST` = `WebSocketTransport.swift`, `OW` = `OutboundWriter.swift`; `0b:` marks 0b's PR head `129e13ed3` (#1700).

The spec fixes the shape:
- a `ledger` prepare, then `run` as the commit link;
- the start checks and the bound in the validate;
- one owed `.startJoin(startKey, mapping)`, whose body does the advance, then the keeper join, then the mapping element, then one task to the `joinAnswered` answered entry;
- no mail credit.

This plan settles for Review:
- the order of the validate's checks against today's act;
- the refusal type and where its counters move;
- what the apply writes;
- the command's exact body, D11's branch on the mapping's enqueue included;
- how `admitJoin` gets its answer without a rendezvous;
- what replaces today's two-phase mapping, including the rejected answer (DI-7);
- the host-work identity on both task arms (DI-4, DI-5);
- the sites, seams, rows and mutants.

## Dependencies

| Dependency | What PR 3 uses | State |
|---|---|---|
| 0a (#1694) | `Turn.owe`, `runOwed` at an entry's end, C5 | in review |
| 0b (#1700) | `AdapterMachine.Owed`, `runOwed` (0b:225), `OutboundWriter.enqueueMapping(_:for:generation:) -> OutboundEnqueueResult` (0b OW:318, `.droppedAfterFinish` after `finish`, OW:335), the mapping writer element, the hold at the `runOwed` hand-off | in review |
| flow-commit-owes (#1701) | the frameless owing `.validate(… commits:)` overload | draft, stacked on #1694 |
| PR 1 (#1698 rev 0.2) | in the model: `sessions.joinStarts`/`nextJoinStartKey`, `sessions.joinAttempts`, `memberJoinAttempts`, `ended`, `connectionGenerations` and membership; on the host: `joinStartHosts[startKey]` (session, auth, builder, deadline, `attemptEnd`, completion) and `joinAttemptHosts[startKey]` (handle, …); §2.4's `joinStartAct` site | plan merged |
| PR 2 (#1699 rev 0.2) | the commit link's owing pattern; `pendingChainRendezvousCountForTesting` reading the engine's records | plan merged |
| #1692 (merged) | `HostWork` / `HostWorkCategory` (Sources/SwiftStateTurns/HostWork.swift): host work counted by identity in the core's settle | on main |

## D1. The links

`sessionLaneLinks` → `.prepare("ledger")` → `.validate("run", … commits: .cancelContract)` (owing) → exits. The `start` link (F:293–322) is deleted, with:
- its worker;
- its three hold points (`.joinStartEntry`, `.joinMapRequested`, `.joinMapAnswered`);
- its `mapSession` await;
- its act (`joinStartAct`);
- its undo (`unregisterSession`).

### The `ledger` prepare
- **What it carries in:** its ask is the item.
- **What its run reads,** synchronously, with no await and no act:
  - the connection: for an accepted generation `g`, `transport.isLiveConnection(session, generation: g)` (Transport.swift:108), mapped `nil` → `.unknown`, `true` → `.live(g)`, `false` → `.none`; for a direct start with no generation, the new `transport.liveConnection(of: session)`;
  - `attemptEnded`: the start's `JoinAttemptEnd.isEnded`, from `joinStartHosts[item.key]` (H1).
- **What it resolves to:** `StartReads { connection: LiveConnection, attemptEnded: Bool }` (`@PlainData`, `FlowValue`).
- A row pins that the run has no await (the LinkWorkerAwaitLint fixture: an `await` added there is a finding).

### `Transport.liveConnection(of:)`
- **The requirement:** `nonisolated func liveConnection(of sessionID: SessionID) -> LiveConnection`, with a default extension answering `.unknown`. It sits beside `isLiveConnection` (Transport.swift:100–108, default at :156).
- **Who answers:** WebSocketTransport answers from its ledger under the same lock as `isLiveConnection` (WST:774).
- **The enum:** `LiveConnection` is public, `@PlainData`.
- **Public API:** both are additive, approved by Main under the standing rule (Q1). The conditions:
  - **Source compatibility:** the default extension answering `.unknown` keeps every third-party `Transport` conformer compiling unchanged.
  - **Not `@frozen`:** `LiveConnection` stays non-frozen, so a later case is allowed by the public-enum rule.
  - **Docs:** a `///` doc on both the requirement and the enum says that `.unknown` means "this transport keeps no connection ledger". The code PR's "Public API" section lists both, with the `docs/` entry it needs.

## D2. The validate: today's checks, in today's order

Today the act (`makeJoinStart`, TA:3149–3233) checks, in order:

| # | Today (TA) | Validate reads | Refusal (`JoinStartRefusal`) | Counter, moved to `admitJoin` |
|---|---|---|---|---|
| 1 | `attemptEnd?.isEnded` (3166) | `reads.attemptEnded` (H1) | `.stale` | `staleJoinAttemptsRefused` |
| 2 | ended direct start or an unmapped accepted generation (3173–3177) | `reads.connection`, `ended`, the item's generation and attempt (rule below) | `.unmapped` | `joinStartsUnmapped` |
| 3 | another connection's member under this ID (3184–3187) | `connectionGenerations`, membership | `.stale` | `staleJoinAttemptsRefused` |
| 4 | `staleJoinAttempt` (3189) | `memberJoinAttempts`, membership (PR 1 moves both) | `.stale` | `staleJoinAttemptsRefused` |
| 5 | one attempt per session (3197) | `joinAttempts[session]` | `.stale` | `staleJoinAttemptsRefused` |
| 6 | joined as another player (3205–3212) | membership | `.alreadyJoined(bound: PlayerID)` | none; `admitJoin` logs #1469's warning and throws `JoinError.alreadyJoined` |
| 7 | the mail credit (3218–3220) | `joinStarts`' started count | `.queueFull` | none; `admitJoin` throws `TurnError.queueFull` |

- **Check 2's rule.** Today a direct start (no attempt, no generation) whose `mapSession` was asked and answered nothing, or wasn't asked, is refused when `endedSessions` holds the session (#1178). An accepted generation whose map answered nothing is refused when the ledger says it ended (r19).
  - The validate keeps both: a direct start refuses when `reads.connection == .none`, or when it is `.unknown` and `ended` holds the session; an accepted generation refuses when `reads.connection == .none`.
  - `.unknown` with an accepted generation passes, as `isLiveConnection`'s `nil` does today.
  - Mutant: treat `.unknown` as `.none` → J1 red.
- **Check 7, the bound:** fewer than `LandTurnCoreLimits.queueLimit` (1024) start records in the `started` state; the count follows the records (spec: `removeStartRecord`, no separate counter). It replaces today's credit (row r21).
- **The refusal reaches `admitJoin` unchanged** (J11): validate `.refuse(JoinStartRefusal…)` → `exit(.failure)` → `onFailure { _, _, error in .failed(error) }` (unchanged) → `sendAndWait` throws it. `admitJoin` switches on the case, moves its counter once, and returns `nil` or throws as today.
- **Today's `refusedByCheck` and `refusal` fields go** (TA:3115–3117, 3143, 3211, 3219), with `pendingJoinStarts`' plain part (PR 1's `joinStarts` projection keeps only what a decision reads).

## D3. The apply

In the commit's step, with no `Turn`, through PR 1's model functions:
- **`joinStarts[key]`'s state** becomes `.started`, recording `memberJoinAttempts[session]`'s value before this start (H2) and the attempt's identity.
- **`joinAttempts[session]`** becomes this attempt's projection:
  - attempt, connection generation, requested player;
  - `mappingRequested: UInt64?? = .some(generation)`, which replaces today's `transportAsked`/`mappedGeneration`/`mappingOwner` (D5).
  
  The handle isn't in the model; `joinAttemptHosts[key]` gets it from the command. H5: until then the record has no handle, and both readers use `handle?.cancel()` (TA:1632, 2540, at `7f465b162`).
- **`memberJoinAttempts[session] = attempt`**, when the start has one (today 3232, after the advance; now before it, as H2 says).
- **Owes one `.startJoin(StartJoin { key, session, player, generation: UInt64? })`.** The mapping's parameters ride in it; the command decides nothing.

## D4. The command `.startJoin`

A new `AdapterMachine.Owed` case; `runOwed`'s arm runs synchronously. It enters no core: C5, 0a's trap and 0b's lint.
1. **Identity first** (DI-4, DI-5): it opens one `HostWork` identity for this start's answer (category `joinAnswer`), held by the task launched below and closed after the `joinAnswered` entry returns. `settle()` waits on it (J13).
2. **The advance** (spec step 1): `joinStartHosts[key].attemptEnd?.advance(to: .keeperStarted)`. A direct start (no `attemptEnd`) skips this step.
3. **Lost:**
   - launch the task: `await adapter.joinAnswered(key, .staleRefused)`;
   - no keeper join, no mapping element.
4. **Won:**
   - `let handle = keeper.makeJoin(…)`: the same arguments as TA:3248–3257, from `joinStartHosts[key]` and the payload. It is nonisolated and synchronous, launches its task and enters no core (LandKeeper.swift:1642). Then `joinAttemptHosts[key].handle = handle`.
   - **D11:** `let mapping = outboundWriter.enqueueMapping(session, for: player, generation: generation)`.
     - `.accepted`: the element will register when the writer reaches it.
     - `.droppedAfterFinish`: the writer is finished (the adapter's teardown); the mapping will never register.
     - The task carries `mapping` into its answer (`JoinAnswer.mappingQueued: Bool`), so the decision never counts a refused marker as a mapping. 0b's harness arm ignores the result; this arm doesn't.
   - Launch the task: `let outcome = try await handle.outcome()` → `attemptEnd?.advance(to: .outcomeReceived)` → `await adapter.joinAnswered(key, answer)`.

**C8:**
- a loss has one await (the entry);
- a win has two, in order: the outcome, then the entry;
- the arm's host writes are `joinAttemptHosts[key].handle`, the writer queue (under its lock), and the `HostWork` table;
- the launchers are the arm's own `Task` and `makeJoin`'s (a callee), listed in 0b's launcher list with their reasons.

## D5. The answer and the mapping

### The answer: one answered entry
- `joinAnswered(key, answer)` becomes an adapter method that makes one answered entry: `query(.joinAnswered(key, answer))` on the adapter's core. It isn't credited mail.
- **Its step:**
  - removes the start's record through `removeStartRecord(key)`;
  - for `.staleRefused`, restores `memberJoinAttempts[session]` when it still holds this attempt (H2), and counts `staleJoinAttemptsRefused`;
  - otherwise decides as today's `.joinAnswered` mail step does, with `mappingQueued` in its flags.
- **The decision's result** (`Result<JoinResult?, Error>`) is the query's answer, which the task returns.
- **Deleted:**
  - `reserveMail()` at the start;
  - `awaitJoinAnswer` (TA:3324–3332) and its credit post;
  - the `joinAnswerCallers` continuation table;
  - `joinAnswerPostOwed` (now the `HostWork` identity: #1665 A's continuous ownership on both arms).
- `joinAnswerThrown` stays: a user-thrown error object is host state, keyed by identity.

### `admitJoin`
- After `sendAndWait` returns the commit's value, `admitJoin` reads `joinStartHosts[key].completion` and awaits it.
- The command created it at the commit entry's hand-off. `admitJoin` runs on the adapter's actor, so it resumes only after that entry ended, hand-off included (0b's C8: the hand-off follows the entry's replies). So the completion exists when it looks.
- Mutant: create the completion in the task instead of the arm → `admitJoin` finds none (J6 red).
- The early `isEnded` refusal before `sendAndWait` (TA:3076–3079) stays.

### The mapping: one phase
- **Today it has two phases:**
  - the start's worker holds a mapping (`mapSession`, WST:717), before the keeper join;
  - the answer's owed calls commit it (`commitMapping`, TA:3646) or undo it (`unregisterSession(owner:)`, TA:3643, 3662).
- **Under (C):** the writer's mapping element registers it once (`registerSession(_:for:connectionGeneration:)`, WST:704), after the keeper join started, in FIFO order with the session's frames.
  - So `mapSession`, the owner and `commitMapping` leave the join path.
  - The `.registrationBound` hold (TA:3645) moves to the writer's before-mapping hold.
- **DI-7, the rejected answer.** Today a decision that binds nothing (a deny, a stale answer, a closed admission: `followUp.undoMapping`, or no follow-up) removes the held mapping by its owner (TA:3640–3663, r18).
  - Under (C) the element may already have registered it, so the decision's owed calls enqueue a second writer element, `.unmapping(session, player, generation)`, which removes the mapping only if it is still this generation's.
  - FIFO puts it after the registering element, so the two never race (J14). Q3 asks Review to confirm the element against WST's API (an owner-free remove by generation is new).
  - With `mappingQueued == false` there is nothing to remove, and no element is enqueued.

## D6. Sites that change

| Site | Today | After PR 3 |
|---|---|---|
| F:285–326 `joinStart` | `run` (accept) + `start` (worker: holds, map, act, undo) | `ledger` + `run` (validate D2, apply D3, owes D4) |
| F:63 + TA:3132–3147 `joinStartAct` (ACT, PR 1's §2.4 site, one query first in its segment) | the checks, the record, the keeper join, the completion | deleted: checks → validate, writes → apply, host work → the command. One mailbox-taking act site fewer; the commit step is an entry of the flow's own |
| TA:3149–3313 `makeJoinStart` | all of it | split as above |
| TA:3017–3102 `admitJoin` | rendezvous table, reads `completion`/`refusal`/`refusedByCheck` | `JoinStartRefusal` switch; reads `joinStartHosts[key].completion` |
| TA:3324–3332 `awaitJoinAnswer`, the credit | credited post | deleted (answered entry) |
| TA:3630–3700 `runJoinAnswerOwed` | commit or undo of a held mapping | the `.unmapping` element on a rejected answer; the rest unchanged (DI-6's cut is its own change) |
| WST:717, 749 `mapSession`, `commitMapping` | join path | no join caller left (deleted if nothing else calls them; P1 lists none) |
| `Transport` | `isLiveConnection` | + `liveConnection(of:)`, `LiveConnection` (Q1) |
| `AdapterMachine.Owed` | 0b's two | + `.startJoin` |
| LinkWorkerAwaitLint `interim` | six `start` entries (P1 (i)) | removed (14 → 8) |
| ActFreezeLint | `== 5` (after PR 2) | `== 4` |

## D7. Test seams (H7) and the implicit-order sweep

- **Moved seams:** `.joinStartEntry` (11 uses in 3 files), `.joinMapRequested` (3) and `.joinMapAnswered` (3) (P1 (j)) move to:
  - 0b's hold at the `runOwed` hand-off, before `.startJoin` runs;
  - the writer's hold before the mapping element.
  
  The code PR lists each moved use.
- **The implicit-order sweep** (spec "expected fallout"): a row that reads "mapped" right after the join returns now waits for the writer to reach the element. The code PR lists every such row it changes, and runs the sweep (`sst-core-change` step 4): the touched targets `--no-parallel`, and a 100 ms delay before the mapping element over the whole Transport module.

## Rows

Spec rows J1–J14 and K4, each with its mutant as the spec words it, plus:

| Row | Observation | Mutant (red) |
|---|---|---|
| J11 | each `JoinStartRefusal` case reaches `admitJoin` itself; its counter moves once; `.alreadyJoined` logs once | wrap in `onFailure` |
| J15 (D11) | with the writer finished before the command (teardown), the win arm's `enqueueMapping` returns `.droppedAfterFinish`; the answer's decision binds no mapping; no `.unmapping` element; the caller's answer is today's for an unmapped start | ignore the result (count it as queued) → an `.unmapping` element is enqueued, or the decision binds |
| J16 (D5) | the completion exists when `admitJoin` resumes (a hold at the hand-off, then `admitJoin` resumes) | create the completion inside the task |
| J17 | the `ledger` prepare's run has no await (lint fixture) | add `await Task.yield()` → lint red |
| F1 | the FIFO row: a public `.player` send enqueued after the mapping element reaches the session; one before it is dropped (spec) | enqueue the element before the keeper join |
| #1666 | its rows go red on the base first, then green here (DI-4) | — |
| X1 | ActFreezeLint 4; LinkWorkerAwaitLint 8; 0b's lint lists `.startJoin`, its task and `makeJoin` | the lints' own |

Mutants are source mutants for the cloud kit, listed in the code PR's body; exit tests run in CI and the cloud.

## MUST NOT

- No transport read in the validate; only `StartReads`.
- No core entry from `.startJoin`: no `send`, `query` or `coreSend`. The task's `joinAnswered` is after the hand-off.
- No mail credit anywhere on the join.
- No owner-keyed unmapping from the decision's owed calls once the element exists; only the `.unmapping` element.
- No change to `runJoinAnswerOwed`'s leaves, follow-ups or idle waiter beyond the mapping branch (DI-6 is its own change before PR 4).

## Pull requests

| PR | Carries | Exit |
|---|---|---|
| B3-1c PR 3 (one PR; commits: D1 + `liveConnection`, D2, D3 + D4, D5, D6's pins, D7's seams and the sweep) | D1–D7; rows J1–J17, K4, F1, #1666's rows, X1 | rows green on the Mac and in CI; mutants red in the cloud; ActFreezeLint 4, LinkWorkerAwaitLint 8; #1666 red-first then green |

One PR: the spec has one per flow. `parkTestHold`'s fixture change (DI-6) goes in this PR's first commit if it isn't on main by then. It opens after 0a, 0b, PR 1, PR 2 and #1701 merge.

## Open questions

- **Q1: approved by Main (standing rule).** `Transport.liveConnection(of:)`, with a default answering `.unknown`, and the public, non-`@frozen` `LiveConnection`, under D1's conditions.
- **Q2 (Review):** D11's branch: a refused mapping marker makes the decision treat the join as today's unmapped start, which joins with no mapping (TA:3176's refusal only covers an ended connection). Or should a refused marker refuse the join? The writer is finished only in a teardown, where the answer is `landClosed` anyway.
- **Q3 (Review):** DI-7: the `.unmapping(session, player, generation)` writer element, which removes a mapping only if it is still this generation's. WST has no owner-free remove by generation today (P1 (e): `unregisterSession(…, owner:)`). Add one, or have the registering element keep the owner for the decision to pass?
- **Q4 (Review):** one `HostWork` category for the join answer (`joinAnswer`), or reuse #1692's existing category?

## Probes

- `Notes/plans/probes/2026-12-18-b3-1c-pr3-join-start/P1-join-start-sites.sh` (`.out`), `git grep` at main `66b52bfec` and 0b's head `129e13ed3`, no build. Its sections:
  - (a) the flow and its worker;
  - (b) `admitJoin`'s rendezvous and reads;
  - (c) the act's checks in order, with their counters and refusals (D2's table);
  - (d) the credited answer and the owed calls' mapping branch;
  - (e) the two-phase mapping API on WST, and `isLiveConnection`;
  - (f) `makeJoin`;
  - (g) `HostWork`;
  - (h) 0b's `Owed`, `runOwed`'s mapping arm ignoring `enqueueMapping`'s result, `.droppedAfterFinish`, `JoinWaiter.prepare`;
  - (i) the pins: 6 `interimAct` sites, the six `start` lint entries;
  - (j) the seams' users.
- **Verified by P1:** D2's order and counters; D5's deleted sites; D6's table; the D11 gap (0b's arm ignores the result).
- **Assumptions**, each with the row or question that checks it:
  - PR 1's names (`joinStarts`, `joinStartHosts`, `joinAttemptHosts`) follow #1698 rev 0.2; the code PR follows PR 1 as merged.
  - The completion exists when `admitJoin` resumes (J16).
  - WST can remove a mapping by generation (Q3).
  - The answer's decision treats `mappingQueued == false` as today's unmapped start (Q2, J15).
  - `mapSession` and `commitMapping` have no other caller (P1 (e) shows the declarations; the code PR's first commit checks the callers with LSP).

Probes: P1 — rev 0: a git grep census at main `66b52bfec` and 0b's head `129e13ed3` (`P1-join-start-sites.sh`, output `P1-join-start-sites.out`); no build (the plan changes documentation only).

Probes: none — rev 0.1 records Main's answer to Q1 and its conditions; no new source fact.

## Rev 0.1 (Main on Q1)

| Point | Change |
|---|---|
| Q1 | Approved by Main (standing rule for source-compatible public additions). The conditions:<br>• the default `.unknown` keeps third-party conformers compiling;<br>• `LiveConnection` is not `@frozen`;<br>• a `///` doc on both says `.unknown` means no ledger;<br>• the code PR's Public API section lists both, with the docs entry (D1) |

