# Owed commands: one core list, one host hook at every entry's end (#546 B3-1c step 0a)

Status: open · revision 0.8 (#1694's fix round: a step that owes runs a segment, an entry opened from a clean step's queue hands the open one off first, C5 is checked at every entry API of every bound core, and C6's teardown exception; see Rev 0.8 below) · design baseline `7d3cf8020` (#1671, #1625 PR B's head). This plan changes documentation only. Implementation starts after #1671 merges. Rebase the line references below onto that merge before the first commit. The line numbers are PR B head's: `TA` = `Sources/SwiftStateTurns/TurnActor.swift`, `TC` = `TurnCore.swift`, `FL` = `Flow.swift`, `TD` = `TurnDomain.swift`.

## Decision and scope

A step can decide that the host owes a command: an operation on the host's own state that the decision implies, such as a mapping, a cancel, a writer element or a clear. Handler rule 6 forbids doing it inside the step (no effectful port call after the commit point; `Notes/design/handler-principles.md`). Today only flow step rounds can owe (`FlowStepNext.owes`, #1637). The engine appends them to `flows.owed` at the step's commit (FL:3310). The only reader is `flowTakeOwed()` (FL:1635), and no code in `Sources` calls it (P2). An owed command can therefore be staged but never run.

0a makes owing a core facility for every machine:
- **Stage:** any step stages `turn.owe(_:)`.
- **Commit:** a committed step's commands go into one core-owned list, in commit order.
- **Hand-off:** the host's hook `runOwed(_:)` takes the whole list once, synchronously, at the end of every entry, before the entry returns.

B3-1c's adapter (0b) is the first real consumer. 0a ships the core facility, its rows, and the flow engine's move onto it; no adapter command type changes.

Out of scope:
- staged key ends (#1679, formerly 0d);
- the explicit commit mark (0c, Code-2, `.committing()` on a round's result);
- every adapter command (0b and B3-1c PRs 1–4).

## Pull requests

| Order | Change | Exit criterion |
|---|---|---|
| 0a (this plan) | SwiftStateTurns: `TurnMachine.Owed`, `Turn.owe`/`MailTurn.owe`, the core list, `endEntry()` with the hand-off at all 11 entry functions, `TurnActor.runOwed`/`refusedOwed`, nested-send refusal, the flow engine's move onto `turn.owe`, deletion of `flows.owed` and `flowTakeOwed`; SwiftStateTurnsTests rows below; lint-turns pairing rule | Rows green in debug and release; mutants red; release allocation test unchanged; KeeperStepBench clean-answer A/B (#1675 workload) within noise, run by the measurement host |
| 0b (outline below; its own plan section after 0a merges) | SwiftStateTreeTransport: the adapter's `Owed` type and `runOwed` | First command type (o1, the kick's close) lands with B3-1c's rows (a), (a') |

One PR for 0a: everything in it is one core facility, and the parts can't be reviewed separately (the engine move needs the list, and the list needs the hand-off). The A/B is a host A/B. The PR body names it, and 7600x-windows runs it under `MEASURING.lock`.

## Design

### C1. Staging
- `TurnMachine` gains `associatedtype Owed: PlainData & Sendable = Never`.
- `FlowHost.FlowOwed` is removed. Every `owes: [M.FlowOwed]` in `FlowStep.swift` and `FlowStepBuilder.swift` becomes `[M.Owed]`.
- `Turn.owe(_ command: M.Owed)` appends to the core list (C2). `MailTurn` gets the same, because a mail step is part of an own job's entry.
- A plain machine step commits whatever it stages: the core has no step rollback.
- The flow engine stages through `turn.owe` only at its commit point. FL:3310's `flows.owed.append(contentsOf: staging.owes)` becomes `for command in staging.owes { turn.owe(command) }`. So:
  - a settled step drops its round's owes (the engine never reaches FL:3310 for it);
  - a fail-stopped step drops them too (`rule(.failStop)` returns before the commit: FL:1594, 1778, 1869, 2288, 2316, 2337);
  - a refused round drops its owes, and with 0c also its commit mark.

### C2. Storage
- One list, `TurnCore.owed: [M.Owed]`, in commit order.
- It is empty at every entry boundary. `beginEntry` (TA:190) checks this with an unconditional precondition, and a DEBUG build first prints the list and the entry kind.
- `owed`, `runningOwed` and `entryOpen` are stored vars of `TurnCore` with the core's exclusivity guard (`#if !DEBUG && !TURNS_EXCLUSIVITY_CHECKED` `@exclusivity(unchecked)`, TC:116–119; P5), like every other stored var there. PR B r5's lint-turns rule for unchecked state already covers `TurnCore`'s stored vars.
- A recorded or replayed core never needs the list in its record: the list is empty at each boundary the record cuts at.
- Deleted: `FlowTable.owed` (FL:1126) with its `PlainDataCheck` line (FL:3576), and `flowTakeOwed` (FL:1635).

**O2 (decided, Review on rev 0.1):** the list lives on the core, not in the model as the spec had it. A non-flow machine needs no protocol field, and because the list is empty at every boundary, the choice has no effect on replay.

### H1/H2. One hand-off per entry
- `TurnActor` gains `func runOwed(_ owed: [M.Owed])`. Its default implementation, for `M.Owed == Never`, is never called (C10).
- Every entry ends through one new inlinable `endEntry()`. It runs today's epilogue (`if core.rt.dirty { runSegment() }`), then the hand-off: swap the list out, set `core.runningOwed`, call `runOwed(taken)`, clear the flag.
- The take is swap-then-invoke, so a take from inside the hook would see `[]`; the C5 trap forbids that call anyway.
- The hook runs once per entry, even with `[]`: a refused send, a stale completion, an empty mailbox wake. One call carries everything committed in the entry's segment, including mail stepped by `takeMailBeforeStep` and queued resumes released in the segment.
- An entry is a span from `beginEntry` to its hand-off. Entries are not functions: `timerWoke` (TA:641) begins the entry of its first due deadline, by taking the mailbox for it (TA:686), and `fireDeadline(taken: true)` (TA:705, 746–748) continues that entry without a `beginEntry` of its own (P5). The 11 functions that begin entries (P2) and the entries they make:

| Function | Entries | R1 kinds |
|---|---|---|
| `query` (TA:121) | one, only when not in a segment (`!core.inSegment`) | query |
| `receiveAndQuery` (TA:159) | one | receiveAndQuery |
| `mailboxWoke` (TA:300) | one | mailbox wake (a post's, `remainder: false`), remainder wake (`remainder: true`) |
| `finishReplay` (TA:397) | one | finishReplay |
| `callerCancelled` (TA:417) | one | caller cancel |
| `submit` (TA:458) | one | send, refused send (`admit` → `refuse`, TA:480–512) |
| `complete` (TA:539) | one | completion (live or stale) |
| `timerWoke` (TA:641) | begins the first due deadline's entry; ends it itself when no due deadline consumes the take | timer wake with no live head left after the take |
| `fireDeadline` (TA:746) | one per due deadline (continuing the take for the first) | timer, deadline |
| `continueBatch` (TA:872) | one | continuation |
| `gateReturned` (TA:952) | one | gate return |

- Their epilogues come in three shapes: conditional, unconditional `runSegment()` (TA:615, 801, 898, 986), and the query's `!core.inSegment` form (TA:125). All three become `endEntry()`. The query's in-segment case (a collaborator's query from a `flush`) is not an entry: its commands stay in the list for the enclosing entry's hand-off.
- **Pairing is structural** (Review's should 2, adopted with a change):
  - `beginEntry` sets `core.entryOpen`, and `endEntry` clears it. A DEBUG assert in `beginEntry` checks it was clear.
  - Every entry function's first statement after `let core = self.core` is `defer { endEntryIfOpen() }`. This runs `endEntry()` only when `core.entryOpen` is set.
  - A plain function-scope `defer { endEntry() }` would be wrong in two places:
    - `beginEntry` sits inside a branch in `complete`, `fireDeadline`, `callerCancelled` and `continueBatch`;
    - `timerWoke` opens the entry that `fireDeadline(taken: true)` closes (P5).
  - `query` and `receiveAndQuery` use a local flag instead (`let began = !core.inSegment`), because a query can run inside its own core's segment while that core's entry is open. There, `endEntryIfOpen` would end the enclosing entry early.
  - `timerWoke` ends an unconsumed take before calling a `fireDeadline(taken: false)` that will begin its own entry. This happens when the mail the take stepped closed the head it was taken for (TA:705's `entry.order == takenFor` is false), and the `entryOpen` assert enforces it. Its own `defer` ends a take that no due deadline consumed.
  - Order against the existing `defer`s is kept. `callerCancelled` removes its cancel flag in a `defer` (TA:420). The new `defer` is declared after it, so it runs first, as today's `runSegment` does, before the flag goes.
  - Return values: no entry function computes its return value from state that the moved epilogue writes:
    - `query`/`receiveAndQuery` compute the answer before the epilogue, as today;
    - `timerWoke`'s return (TA:707–728) reads the deadline heap after its `fireDeadline` entries have already ended, and a command can't arm a deadline (C5).
  - `callerCancelled`'s last path (TA:449–453) gains an epilogue it lacks today: `if dirty { runSegment() }` after the resume, then the hand-off. A row covers it (R1, caller cancel).
  - Lint: `scripts/lint-turns.sh` checks that every function in `TurnActor.swift` that calls `beginEntry(` starts with `defer { endEntryIfOpen() }`, or, for the two queries, with the `began` form.

### H3. Nested sends can't owe
A `submit` on a core whose binding is nested (`binding.nested`) has its step's products deferred to the domain FIFO. Its commands would run before outputs that a later batch publishes, and no row can pin that order. So:
- if the list is non-empty when such an entry ends, a DEBUG build asserts;
- every build then drops the commands, counts them (`counters.owedRefused`), and calls `TurnActor.refusedOwed(_ dropped: [M.Owed])`.

The default `refusedOwed` is a `preconditionFailure`, in release builds too: a host that owes and forgot to override it crashes, by design. A dropped command is a lost decision, and silence would hide it. A host that owes overrides it, and the adapter (0b) fails its land there. All of B3-1c's nested writes are checked queries (`checkedQuery`, TA:153), which do hand off (H4).

### H4. A nested entry hands off at its own end
A nested `query`/`checkedQuery` runs its own `endEntry()`, so its commands run before the call returns to the outer core's step. An outer step that later refuses or settles can't drop them. A refused `checkedQuery` (`acceptsEntry` false, TA:132–151) is not an entry: no `beginEntry`, and no hand-off.

### H5/C8. Order
The order class goes with the segment that produced the products: what `binding.defersDelivery` read when that segment ran, not `nested`. At every hand-off but one it reads the same at the hand-off. The exception is a preemption (#1694 H-A): an entry begun in a clean step's drain hands the open outer entry's list off inside that drain, where `defersDelivery` reads true (`draining`), but the outer entry's earlier products came from its own segments. Those ran before the drain could start, and a drain starts only on an empty FIFO with none active or scheduled (TD:198–202), so they were published direct, and the commands run after them: the direct order. A preemption splits the entry, and each part takes its own segment's class (row H5 preempted: `flush n` → `owed [mail earlyNote]` → `owed [inner]`; Review on round 3). `nested` is false during a drain: the drain starts only with `top == nil` (TD:97), and `nested` reads `top` (TD:148–149). `defersDelivery` is true then (TD:153–154: `draining`) (P5).
- **Direct** (no binding, or `defersDelivery` false): the hand-off runs after `runSegment` returns. The segment's outputs are flushed, replies resumed and effects launched (`drainProducts`, TA:1208) before any command runs.
- **Deferred** (`defersDelivery` true): the segment's products went to the domain FIFO (TA:1353), so the hand-off runs before they are published. This covers:
  - nested entries;
  - entries made while the domain drains or has a drain scheduled;
  - O1's batch rerun (TA:1358).

  Only o1's close (0b) may rely on "before the outputs". Every other command type, in its own PR, declares the host state it touches, and that state must be disjoint from its step's outputs.
- **What can observe host state before the hook** (Review's should 1 on rev 0.1, reworded after P3; Review's should on rev 0.2, probed by P3 case 3 and P6):
  - **Case 1: callers awaiting the host's isolated methods, from any executor, wait for the hook.** A continuation created inside an actor-isolated method resumes there, so the resumed task first finishes that method on the host's executor, after the entry and its hook, and only then returns to its caller. This holds for a caller on the domain's shared executor (P3 case 1), and equally for a caller isolated to an actor outside the domain: a router, NIO, a test task (P3 case 3). `sendAndWait`'s continuation is made inside the isolated method (TA:58–64, P5). P6 finds the same for every waiter in `TurnActor` and `TransportAdapter`:
    - `waitForQuiescence`, `awaitJoined`;
    - the adapter's idle and at-rest waiters;
    - the join completion's answer continuation, in a `Task {}` that inherits the adapter's isolation.
    
    Waiters created outside isolation but resumed only after an isolated continuation also land after the hook: `TransportAdapter.completes(by:)`, `admitJoin`'s `completion.value`, `KeeperJoinHandle.outcome()`.
  - **Case 2: work that resumes on its own executor while the hook waits.** It can observe non-isolated host state first (the outbound writer's queue, lock-protected tables), never actor-isolated host state:
    - a worker that `drainProducts` launched onto the global executor: an effect's `@concurrent` work, a gate (P3 case 2);
    - a waiter whose continuation is created OUTSIDE the host's isolation and resumed from inside an entry. P6 finds one: `KeeperJoinIntake` (`KeeperJoinHandle.waitForIntake()`). Its continuation is created in nonisolated `wait()` and resumed by `call.intake?.fire()` inside the keeper's `.join` step (KeeperMachine.swift:3932). Its awaiters are tests only, and the keeper's core owes nothing (`Owed == Never`), so no hook runs there today.
    
    A new host API with such a waiter belongs in this class, and its PR says so.
  - So each 0b command type declares whether it touches non-isolated host state, and if it does, which case-2 work could observe it first. o1's close is a writer enqueue, and 0b names its observer order.
- In every case the hand-off runs before the entry returns, so before the caller's next decision and before anything that needs the actor.

**O1 (decided, Review on rev 0.1):** a deferred batch closure reruns a segment, inside the domain's drain: TA:1358, `if !inside && core.rt.dirty { self.runSegment(skipReceive: true) }`. Steps there can commit commands outside any entry. The closure is treated as an entry for H1/H2: its rerun becomes `endEntry()` without the mailbox part, so it hands off at the closure's end, after the batch's publishes and the rerun. Its class is deferred (`draining` is true, P5): the rerun's own products go back to the FIFO, and the hook runs before they are published. R13 checks this as R7 does. The hook runs inside the drain with `top == nil` (P5), which C5's domain check must allow for.

### C5. A command decides nothing
- The hook runs host code only.
- **It may `post` mail to its own core.** `post` is nonisolated and appends to the mailbox without an entry (TA:233). The mail steps at that core's next entry, before that entry's own work (`takeMailBeforeStep`). An outcome a command produces later comes back this way, or as an answered entry made by a task the command launched (B3-1c's pattern, spec v6.5), as an independent input that its own turn decides. **A command may reserve and spend a credit within its own body (`reserveMail`, TA:249); a deciding step reserves none.** A step can't hold a credit: the model holds plain values only, and an unspent credit is a class that retains its actor. A credit stashed by a step in a host table would leak on a refused or settled step, which owes nothing to release it.
  - **The nil arm.** `reserveMail()` returns nil inside a command body too, once `mailCreditLimit` credits are outstanding. A command whose outcome must reach its core then does one of two things:
    - launches a task that makes an answered entry instead (never refused; the preferred path);
    - or, when the outcome can't wait for a task, fail-stops through the same path as `refusedOwed`: it closes and notes the lost decision as a land failure.
    
    It never drops the outcome silently. A command whose post may be lost (a wake whose absence the core tolerates) may post plainly and ignore a refusal, and its C8 declaration says so.
  - **What a credit buys here.** A credit reserved and spent within one synchronous body buys only the slot past the mailbox's ordinary capacity; nothing waits in between. So a command reaches for one only when its mail must reach the core and a task's answered entry doesn't fit: an outcome needed at the core's next entry, before any task could run. Where an answered entry fits, that is the path.
- **It may not enter any core of its domain:** no `send`, `query`, `checkedQuery` or `receiveAndQuery`, and no keeper port call that runs a keeper turn synchronously (`assumeIsolated` into `syncTurnNow`, for example).
  - The hand-off sets a domain-level `runningOwed` (a field of `DomainDelivery`, set and cleared around `runOwed`). For a core with no binding, the core's own `runningOwed` is used. Every member's `beginEntry` and `submit` check it in DEBUG.
  - The check doesn't read `top`. During O1's hand-off `top` is nil (P5), so a `top`-based check would miss a command entering the core that drains.
  - R9 covers: its own core, an outer core, another member, and the drain case.
- **Why another member's turn is excluded too:** a keeper turn calls back into the adapter through nested checked entries (the in-turn sync phase, `runSyncPhaseInTurn`). From a command, that would re-enter the adapter while its hook runs. Work that needs another member's turn either **posts** a request to that member's mailbox (nonisolated, no entry: it steps at that member's next entry), or launches a task that submits the request after the hand-off. That member's own turn decides it. It never `send`s, because a `send` is an entry that steps the member's core synchronously, which the bullet above forbids. B3-1c's lag sync is the first case.
- A command may enqueue writer elements, and may launch a task, whose result comes back only as a post. It must not await (`runOwed` is synchronous, and the type checker enforces it).

### C6. Refusal and failure
- A refused entry runs no step, so its hand-off gets `[]`.
- A step on a failed land commits nothing in the engine (fail-stop), so its commands are dropped, except the teardown-only exception (F5-core, `Flow.swift` `teardownStepCommits`), which commits on a failed land: its commit link's commands reach `runOwed`. The builder declares `.teardown()` only on validate-link flows, which owe nothing; a package-level definition can put a step link there, and row C6 (#1694, `FlowStepLinkTests`) pins that its commands reach `runOwed` and nothing else on that land does. Failure work belongs to the failure path, not to commands.

### C7. Replay
The list stages the same way on replay. The replay keeper's actor implements its own `runOwed`: headless, it records or ignores the commands and makes no transport call. A mail replay's wake makes no entry (`mailboxWoke` returns before `beginEntry`, TA:304–308), so it makes no hand-off either.

### C10. Cost
- `TurnCore<M>.owes` is `M.Owed.self != Never.self`, a constant after specialization, the same form as `usesMailbox` (TC:104).
- With `Never`, `turn.owe` can't be called, the list is never touched, and `endEntry()` folds to today's epilogue: the hook is never called, and the precondition is folded away.
- Checks:
  - the release allocation test is unchanged;
  - the PR shows the specialized `endEntry` folding;
  - a KeeperStepBench clean-answer A/B (the #1675 workload) on the measurement host.
- An owing core pays one `runOwed` call per entry, `[]` included. With nothing owed, the hand-off swaps in `[]` and passes the taken `[]`. Both use Swift's static empty-array storage, so this allocates nothing (P4, 1M entries). R15 pins it on an owing core in `SwiftStateTreeAllocationTests`. The per-entry call's time is measured by 0b's A/B, the join-churn workload of #1675, because the adapter is the first owing core.

### 0b outline (not in this PR)
`AdapterMachine.Owed` is a plain enum of B3-1c's command types. `TransportAdapter.runOwed` switches over them. `refusedOwed` posts the land failure. The first case is o1's close, a JOIN_DENIED plus 4017 writer element, with spec v5.2 §3's conditions. Each later case ships with the B3-1c PR that needs it, with its C8 declaration.

## Rows

All rows are in `Tests/SwiftStateTurnsTests/OwedCommandTests.swift` unless named otherwise. The probe actor records `runOwed` calls as `(entryKind, [Owed])`.

| Row | Observation |
|---|---|
| R1 `handOffOncePerEntry` (parameterized over the kinds in H1's table) | Exactly one `runOwed` call per entry, `[]` included, for each kind mapped to its function in H1's table: query, receiveAndQuery, send, refused send (`.closed`/`.withdrawn`/`.queueFull`), mailbox wake, remainder wake, completion (live and stale), timer, deadline, a timer wake whose take no deadline consumes, continuation, gate return, caller cancel (each exit, the new epilogue included), finishReplay |
| R2 `secondTakeIsEmpty` | A command that reads the list in its hook sees `[]` (the read is debug-only; the self-entry trap is R9) |
| R3 `oneReleaseResumesInOrder` | One `flowRelease` frees N parked instances. The N resumes run in N steps (P1). Within `maxReleasesPerBatch` they all run in the release entry's segment, and that entry's one `runOwed` carries all N in commit order (oldest caller first). With the budget set to 1 and N = 3, the release entry carries one, and each continuation entry carries the next, in order |
| R4 `settledAndFailStoppedDrop` | A step round whose final check fails, a settled step and a fail-stopped step: their owes never reach the hook |
| R5 `refusedEntryGetsEmpty` | A send refused `.closed`, `.withdrawn` or `.queueFull`: one hook call with `[]` |
| R6 `nestedSendRefused` | A nested-bound send that owes, with the delivery limit set to 1: the DEBUG trap is an exit test (cloud worker or CI); in release, the commands are dropped, `owedRefused` is counted, and `refusedOwed` is called once |
| R7 `nestedQueryBeforeBatches` | Delivery limit 1, FIFO prefilled. A nested checked query's commands run before any batch or other job (the hook's record precedes the FIFO's next publish) |
| R8 `checkedQueryRefusalNoHandOff` | `acceptsEntry` false: no `beginEntry`, no hook call |
| R9 `commandEntryTraps` | DEBUG exit tests: a command that calls `send` or `query` on (a) its own core, (b) the outer core of a nested entry, (c) another member of its domain, (d) the core whose drain is running O1's hand-off (`top == nil`); (e) a `send` from a command to another member traps, while a `post` to that member's mailbox doesn't, and steps at that member's next entry |
| R17 `commandPostsOwnCore` | A command posts mail to its own core: no trap. The mail steps at the core's next entry before that entry's own work, and a credited post reserved by the command is never refused |
| R10 `orderDirect` / `orderDeferred` | C8's two classes. Direct: the hook sees the step's outputs already flushed (a recording `flush`). Deferred (nested, and a send made during a drain): the hook runs before the FIFO publishes them. Plus P3's observers: a resumed `sendAndWait` caller's first read sees the hook's write, both from the domain's executor and from an actor outside the domain; a launched `@concurrent` worker may read before it (the row asserts only the first two) |
| R11 `replayStagesSame` | A recorded flow core replayed: the replay actor's `runOwed` receives the same lists in the same entries, and no transport call is made |
| R12 `preconditionAtEntry` | An entry begun with a non-empty list (forced by mutant M1) stops at `beginEntry`'s precondition. Release exit row on the cloud worker or CI |
| R13 `deferredBatchRerunHandsOff` | O1: a deferred batch whose publish wakes a queued send that owes. The closure's hand-off carries it, after the batch's publishes. As R7 does, the hook's record precedes the FIFO's next publish, which carries the rerun's own outputs |
| R14 `neverCoreUnchanged` | A `Never` core: the hook is never called. `SwiftStateTreeAllocationTests` (release, Linux) is unchanged |
| R15 `emptyHandOffAllocatesNothing` (`SwiftStateTreeAllocationTests`, release, Linux) | An owing core's entry with nothing owed: exact allocation count equal to the same entry on a `Never` core (P4) |
| R16 `timerTakeUnconsumed` | Mail stepped by `timerWoke`'s take closes the head it was taken for: the take's entry hands off once, before the next deadline's own entry begins. With no due deadline left, `timerWoke`'s `defer` hands it off |
| Existing | The `FlowStepLinkTests` rows that read `flows.owed` (`keep owe`, `round 2/3 owe`, `wait owe`, `owe 1`/`owe <value>`) move to the probe actor's recorded hand-offs, with the same expectations |

## Mutants (source mutants, listed in the PR body with their red rows)

| Mutant | Red rows |
|---|---|
| M1 the engine appends owes before the final check | R4 |
| M2 `endEntry` skips the hand-off when the list is empty | R1, R5 |
| M3 the hand-off is appended to the domain FIFO instead of run | R7, R10-nested |
| M4 the hand-off before `runSegment` in the non-nested case | R10-non-nested |
| M5 one entry function keeps the old epilogue (each of the 11, one at a time) | R1 for that kind, and the lint |
| M6 a nested send hands off instead of refusing | R6 |
| M7 the take reads without clearing | R2, R12 |
| M8 the deferred batch's rerun keeps the old form | R13 |
| M9 the continuation's hand-off merged into the release entry | R3 (budget 1) |
| M10 the order class read from `nested` instead of `defersDelivery` | R13, R10-deferred (drain send) |
| M11 C5's check reads `top` instead of the domain's `runningOwed` | R9 (d) |
| M12 `timerWoke` doesn't end an unconsumed take | R16 (the `entryOpen` assert) |
| M13 `callerCancelled`'s new `defer` declared before the flag's | R1, caller cancel (the flag is gone at the hand-off) |

## MUST NOT

- No await in `runOwed`, and no entry into the active or the outer core from a command.
- No command that decides. A command performs what its step decided and reads no state to choose between outcomes (rule 6).
- No hand-off appended to `DomainDelivery`, and no command run inside another entry's segment.
- No owed list carried across an entry boundary, and no `flowTakeOwed` or any second take path.
- No owes from a nested send; no answer-carried commands (ordinary queries do not return commands in their `Answer`).
- No test hook in `Sources` for these rows: the rows drive real entries; the exit rows use Swift Testing's `#expect(processExitsWith:)`, as `KeeperDomainTests` does.
- No adapter change in this PR (0b).

## Verification

- `swift build` and `swift test --filter SwiftStateTurnsTests` in debug and release, with `-Xswiftc -enable-testing` for release.
- The mutants M1–M9, each red on its rows.
- `scripts/lint-turns.sh`, including the new pairing rule.
- `SwiftStateTreeAllocationTests` (release, Linux), and a check of the specialized `Never` epilogue.
- The KeeperStepBench clean-answer A/B, run by the measurement host.
- Full CI after Review's GO.

## Probes

- [`Notes/plans/probes/2026-12-17-owed-commands-runowed/P1-two-flow-releases.md`](probes/2026-12-17-owed-commands-runowed/P1-two-flow-releases.md) and [output](probes/2026-12-17-owed-commands-runowed/P1-two-flow-releases.out): one release frees N instances. The owed list is in commit order (oldest caller first), and each resume is its own step. Verified at `c272b9698`, 3 runs. That the N steps share the release entry's segment is a code read (TA:1108–1135: a released queued input steps in the same `runSegment` up to `maxReleasesPerBatch`, and the rest in a continuation); R3 pins it.
- [`Notes/plans/probes/2026-12-17-owed-commands-runowed/P2-entry-census.md`](probes/2026-12-17-owed-commands-runowed/P2-entry-census.md) and [output](probes/2026-12-17-owed-commands-runowed/P2-entry-census.out): the 11 entry functions and their epilogue shapes, the deferred batch rerun (TA:1358, O1), and that `flowTakeOwed` has no `Sources` caller. Verified at `7d3cf8020` (source census).
- [`Notes/plans/probes/2026-12-17-owed-commands-runowed/P3-continuation-before-hook.swift`](probes/2026-12-17-owed-commands-runowed/P3-continuation-before-hook.swift) and [output](probes/2026-12-17-owed-commands-runowed/P3-continuation-before-hook.out) (rev 0.3 adds case 3), within one actor entry:
  - a caller resumed from an actor-isolated `withCheckedContinuation` doesn't run before the entry ends: the 5 s bound passes, and its read sees "after hook";
  - so does a caller isolated to a separate actor (case 3);
  - a `Task.detached` worker launched in the entry reads the non-isolated marker before the stand-in hook.

  A standalone model of the shapes; R10 checks the core.
- [`Notes/plans/probes/2026-12-17-owed-commands-runowed/P6-waiter-isolation-census.md`](probes/2026-12-17-owed-commands-runowed/P6-waiter-isolation-census.md) and [output](probes/2026-12-17-owed-commands-runowed/P6-waiter-isolation-census.out): every continuation site and `Task` value await in `TurnActor`, `LiveLandTurns` and `TransportAdapter*`, with its enclosing declaration, plus the keeper's join-intake signal. One waiter is created outside isolation and resumed mid-entry: `KeeperJoinIntake`, whose awaiters are tests only. Source census at `7d3cf8020`.
- [`Notes/plans/probes/2026-12-17-owed-commands-runowed/P4-empty-handoff-storage.swift`](probes/2026-12-17-owed-commands-runowed/P4-empty-handoff-storage.swift) and [output](probes/2026-12-17-owed-commands-runowed/P4-empty-handoff-storage.out): over 1M hand-offs with nothing owed, the swapped-in `[]`, the taken list and a fresh `[]` share Swift's static empty storage; a non-empty take has its own (control). Storage identity, not an allocation count: R15 counts.
- [`Notes/plans/probes/2026-12-17-owed-commands-runowed/P5-drain-and-entry-census.md`](probes/2026-12-17-owed-commands-runowed/P5-drain-and-entry-census.md) and [output](probes/2026-12-17-owed-commands-runowed/P5-drain-and-entry-census.out), source census at `7d3cf8020`:
  - the drain starts only with `top == nil`, and sets `draining`;
  - `nested` reads `top`, while `defersDelivery` includes `draining`;
  - `drainProducts` defers on `defersDelivery`, and the batch rerun is at TA:1358;
  - `timerWoke`'s take is consumed by `fireDeadline(taken:)`;
  - `sendAndWait`'s continuation is made in the isolated method;
  - `TurnCore`'s stored vars carry the exclusivity guard.
- Assumption, pinned by R13 rather than probed by execution: that a step in the batch rerun can commit an owed command.
Probes: none — rev 0.4 adds no probe: C5's narrowing restates P5's and P6's facts (the keeper's nested callbacks into the adapter, and `post` making no entry); rows R9 and R17 pin it.
Probes: none — rev 0.5 is a wording fix to C5 and one more R9 case; nothing new to establish.
Probes: none — rev 0.8 records #1694's fix round; its facts are the rows it adds (MF1's two rows, R9 (b), (f), (g), R13 empty, R16's closed head, C6, R10's observers), run at the PR's head, not probes.
Probes: none — rev 0.8's round-2 sentence (the re-open) is pinned by its row, H1 re-open, run at the PR's head with its mutant (no re-open) red; that a mail take runs in segment mode is TA:453–470, a code read.
Probes: none — H-A was probed by execution before its fix (Review's probe, a printing row on a local branch, never pushed): in a clean taken deadline's drain after the take stepped an owing mail, `owed=["mail early"] entryOpen=true inSegment=false dirty=false`; without the mail, `owed=[]`. Debug, pinned 6.4.3 image. Its rows now pin it.
Probes: none — H5's preemption clause is Review's reading on round 3 (TD:198–202: a drain starts only on an empty FIFO, none active or scheduled); row H5 preempted pins the order by trace.
Probes: none — rev 0.7 is text: the nil arm is `reserveMail`'s documented return (TurnActor:180–190). Rev 0.6 is text: where a credit may be reserved follows from Review's probed must-fix on spec v6.4 (`FlowValue` is `PlainData & Sendable`, `MailCredit` is a final class that retains its actor).

## Rev 0.2 (Review on rev 0.1, each ruling probed)

| Ruling | Probe | Result |
|---|---|---|
| O1 (a): the batch rerun's order is that of a nested entry | P5 | Confirmed: `draining` makes `defersDelivery` true, so the rerun's outputs go back to the FIFO. Rev 0.2 generalizes this: the order class is `defersDelivery` at the hand-off, because `nested` is false during a drain, so a send made during a drain is in the same class (M10) |
| O1 (b): the hook runs inside a drain with `top == nil` | P5 | Confirmed. C5 uses a domain-level `runningOwed`, and R9 (d) covers the drain case |
| O2: the list on the core, with the exclusivity guard | P5 | Confirmed: TC:116–119's guard applies to every stored var, and PR B r5's lint covers `TurnCore`'s |
| Should 1: a continuation on another executor can run concurrently with the hook | P3 | Partly refuted. A `sendAndWait` caller's continuation resumes on the actor, after the hook. A launched worker can run concurrently and read non-isolated state first. H5 is reworded on that basis, and 0b declares per command |
| Should 2: structural pairing with `defer` | P5 (code) | Adopted with a change. Entries aren't functions (`timerWoke` opens the entry that `fireDeadline(taken: true)` ends), and four functions begin entries inside a branch. So the `defer` reads `core.entryOpen`, the queries use a local `began`, `timerWoke` ends an unconsumed take (R16, M12), and the existing `defer` order is kept (M13) |
| Should 3: an owing core's cost, and `[]` must not allocate | P4 | Confirmed for storage identity; R15 counts allocations. 0b's join-churn A/B measures the per-entry hook |
| Small: R1's kinds vs the 11 functions | — | H1's table maps each kind to its function |
| Small: `refusedOwed`'s release crash | — | Named as intended in H3 |
| Deferred: o1's observer order | — | Left to 0b, which H5 requires |

## Rev 0.3 (Review's GO on rev 0.2, one should)

| Should | Probe | Result |
|---|---|---|
| Case 1 is "callers on the domain's executor"; a caller isolated to an actor outside the domain resumes on its own executor and belongs in case 2 | P3 case 3 | Refuted, as Code-3 predicted and Review then expected. The out-of-domain caller's continuation is made inside the host's isolated method, so it resumes through the host's executor, after the hook (P3 case 3: false, and its read sees "after hook"). Case 1 now reads "callers awaiting the host's isolated methods, from any executor" |
| The exception is a waiter whose continuation is created outside the host's isolation; census the host APIs | P6 | One found: `KeeperJoinIntake` (`waitForIntake()`), resumed inside the keeper's `.join` step; its awaiters are tests only. Named in H5's case 2, with the rule for new host APIs |

## Rev 0.4 (the maintainer's (C) decision on #546)

The maintainer decided that every adapter flow's post-commit work becomes owed commands run by the host, and that their outcomes return as independent inputs (#546, issuecomment-7802691241). That makes C5's boundary load-bearing. It now states:
- a command may `post` to its own core, including a credited post that the command reserves and spends in its own body (a deciding step reserves none);
- it may not enter any core of its domain;
- it never runs another member's turn, because a keeper turn calls back into the adapter. Such work is a request posted to that member, or submitted by a task the command launched.

New row: R17. No probe: C5's text is narrowed using facts P5 and P6 already established (the nested callbacks, `post` making no entry), and R9/R17 pin them.

## Rev 0.5 (Review's GO on rev 0.4, one fix)

C5's "why another member's turn is excluded" said such work "sends or posts" a request. A `send` is an entry, which the bullet above it forbids. It now says the command posts to the member's mailbox, or launches a task that submits after the hand-off, and never sends. R9 gains case (e): a `send` to another member traps, and a `post` doesn't.

## Rev 0.6 (credits)

C5 said a credited post is reserved in the deciding step. A step can't hold a credit (the model holds plain values, and a credit retains its actor), and a credit a step stashed in a host table would leak on a refused or settled step. C5 now says a command may reserve and spend a credit within its own body, and a deciding step reserves none; R17 reads "a credited post reserved by the command". B3-1c itself uses no credit (spec v6.5).

## Rev 0.7 (Review's GO on rev 0.6, a nit)

C5 names the nil arm of a command's own `reserveMail()`: launch a task making an answered entry, or fail-stop through `refusedOwed`'s path; never a silent drop, unless the post is one the core tolerates losing and the C8 declaration says so. It also notes that a credit reserved and spent in one synchronous body buys only the past-capacity slot, so a command reaches for one only where a task's answered entry doesn't fit.

## Rev 0.8 (#1694's fix round: Codex's Q1 and Q3, Review's NOT GO at 278c26edc)

- **MF1, a clean root's queue.** A clean step's `leaveStep` runs its domain's queue (`finish()`) before its entry ends. An entry made there into the same core began with the step's commands still owed: the C2 trap, in release too. Two changes:
  - `Turn.owe` marks the segment dirty, so a step that owes runs a segment, where such an entry queues and its commands join the outer entry's one hand-off.
  - A clean step can still run that queue. An entry made there into the same core begins while the outer one is open: `noteEntryBegan` hands the outer one's list off first, in commit order, then checks C2 for the inner one. The list need not be empty: a clean step owes nothing, but an earlier step of the same entry may have (a mail its take stepped, before a clean taken deadline or a clean completion: Review's H-A on round 2, probed; rows H-A timer and H-A completion, exit tests, the C2 trap before the fix). This replaces H1's debug assertion that no entry begins inside an open one; it is the only path where that happens. The inner entry's end re-opens the preempted one (`preemptedEntries`), so the outer entry's later steps hand off at its own end: a completion entry steps its clean result outside a segment, then runs its segment, which takes mail the callback posted (Review on round 2; row H1 re-open, mutant: no re-open → C2). A mail step can't be that clean step: an entry's mail take runs in segment mode, where the callback's send queues.
  - Rows: MF1 (owing: one hand-off, `["root", "callback"]`) and MF1 (owing nothing: `[]`, then the callback's). Mutant: `owe` leaves the step clean; the root's list is handed off before the callback's entry, `[["root"], ["callback"], []]`. The kit's first form of this mutant (`return` after the append) was equivalent: Swift reads `return` followed by `core.rt.dirty = true` on a later line as one statement, so the mark still ran and the row passed (r2's survivor); the mutant now deletes the line.
- **MF2, C5 everywhere.** C5 was checked only in `noteEntryBegan`, so a core whose `Owed` is `Never`, `submit`'s queued path and an in-segment `query` skipped it. A debug check, `assertNoOwedHandOff()`, now runs at the top of `submit`, `query(_:entry:)` and `receiveAndQuery`, before any fast path, for every bound core. It reads the domain's flag; an unbound owing core reads its own. The flag is saved and restored around the hand-off, not cleared. Rows: R9 (b) the borrowed outer core, (f) a member whose machine owes nothing, (g) a query of a core in its segment. Mutant: the check moved back inside `if owes` in `beginEntry`.
- **O1's empty rerun.** The batch closure hands off once per rerun, `[]` included (R13 empty).
- **C6.** The teardown-only exception commits on a failed land, so its commit link's commands reach `runOwed` (row C6).
- **Lint.** `lint-turns.sh` gains `entry-pairing`, the rule promised under H1.
- **Rows added for Review's shoulds:** R4 asserts `committed == [1]`; R10's observers (a resumed caller's first read, in the domain and outside it); R16's take that closes its head.
