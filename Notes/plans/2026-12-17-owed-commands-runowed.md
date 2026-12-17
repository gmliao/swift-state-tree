# Owed commands: one core list, one host hook at every entry's end (#546 B3-1c step 0a)

Status: open · revision 0.1 (draft for Review) · design baseline `7d3cf8020` (#1671, #1625 PR B's head). This plan changes documentation only. Implementation starts after #1671 merges. Rebase the line references below onto that merge before the first commit. The line numbers are PR B head's: `TA` = `Sources/SwiftStateTurns/TurnActor.swift`, `TC` = `TurnCore.swift`, `FL` = `Flow.swift`, `TD` = `TurnDomain.swift`.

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
- A recorded or replayed core never needs the list in its record: the list is empty at each boundary the record cuts at.
- Deleted: `FlowTable.owed` (FL:1126) with its `PlainDataCheck` line (FL:3576), and `flowTakeOwed` (FL:1635).

**O2 (for Review):** the spec said "model state". This plan puts the list on the core instead. A non-flow machine then needs no protocol field, and because the list is empty at every boundary, the choice has no effect on replay. If Review wants it in the model, the change is one stored property behind a `TurnMachine` requirement with a default.

### H1/H2. One hand-off per entry
- `TurnActor` gains `func runOwed(_ owed: [M.Owed])`. Its default implementation, for `M.Owed == Never`, is never called (C10).
- Every entry ends through one new inlinable `endEntry()`. It runs today's epilogue (`if core.rt.dirty { runSegment() }`), then the hand-off: swap the list out, set `core.runningOwed`, call `runOwed(taken)`, clear the flag.
- The take is swap-then-invoke, so a take from inside the hook would see `[]`; the C5 trap forbids that call anyway.
- The hook runs once per entry, even with `[]`: a refused send, a stale completion, an empty mailbox wake. One call carries everything committed in the entry's segment, including mail stepped by `takeMailBeforeStep` and queued resumes released in the segment.
- The 11 entry functions (P2):
  - `query` (TA:121);
  - `receiveAndQuery` (TA:159);
  - `mailboxWoke` (TA:300);
  - `finishReplay` (TA:397);
  - `callerCancelled` (TA:417, two exits);
  - `submit` (TA:458);
  - `complete` (TA:539, two begins);
  - `timerWoke` (TA:641);
  - `fireDeadline` (TA:746, two exits);
  - `continueBatch` (TA:872, two begins);
  - `gateReturned` (TA:952).
- Their epilogues come in three shapes: conditional, unconditional `runSegment()` (TA:615, 801, 898, 986), and the query's `!core.inSegment` form (TA:125). All three become `endEntry()`. The query's in-segment case (a collaborator's query from a `flush`) is not an entry: its commands stay in the list for the enclosing entry's hand-off.
- Pairing:
  - `scripts/lint-turns.sh` gains a rule: in `TurnActor.swift`, every function that calls `beginEntry(` reaches `endEntry(` on every return. Checked as: each `beginEntry(` site has an `endEntry(` in the same function body, and no `return` follows a `beginEntry(` without one (allowlist with reasons).
  - A DEBUG `entryOpen` flag: `beginEntry` asserts it is clear and sets it; `endEntry` clears it.

### H3. Nested sends can't owe
A `submit` on a core whose binding is nested (`binding.nested`) has its step's products deferred to the domain FIFO. Its commands would run before outputs that a later batch publishes, and no row can pin that order. So:
- if the list is non-empty when such an entry ends, a DEBUG build asserts;
- every build then drops the commands, counts them (`counters.owedRefused`), and calls `TurnActor.refusedOwed(_ dropped: [M.Owed])`.

The default `refusedOwed` is a `preconditionFailure`. A host that owes overrides it, and the adapter (0b) fails its land there. All of B3-1c's nested writes are checked queries (`checkedQuery`, TA:153), which do hand off (H4).

### H4. A nested entry hands off at its own end
A nested `query`/`checkedQuery` runs its own `endEntry()`, so its commands run before the call returns to the outer core's step. An outer step that later refuses or settles can't drop them. A refused `checkedQuery` (`acceptsEntry` false, TA:132–151) is not an entry: no `beginEntry`, and no hand-off.

### H5/C8. Order
- **Non-nested entry:** the hand-off runs after `runSegment` returns. The segment's outputs are flushed, replies published and effects launched (`drainProducts`, not deferred) before any command runs.
- **Nested entry:** the products went to the domain FIFO (`binding.delivery.append`, TA:1353), so the hand-off runs before they are published, and outside any batch. Only o1's close (0b) may rely on "before the outputs". Every other command type, in its own PR, declares the host state it touches, and that state must be disjoint from its step's outputs.
- In every case the hand-off runs before the entry returns. So it runs before the caller's next decision, before any actor hop, and before any resumed continuation (continuations resume in `drainProducts`, or in the deferred batch after it).

**O1 (for Review):** a deferred batch closure reruns a segment: TA:1358, `if !inside && core.rt.dirty { self.runSegment(skipReceive: true) }`, inside the domain's drain. Steps there (queued sends that the batch's publishes made) can commit commands outside any entry. Then the next `beginEntry` precondition fires.

Recommendation: treat that closure as an entry for H1/H2. Replace its rerun with `endEntry()` minus the mailbox part, so it hands off at the closure's end, after the batch's publishes and the rerun.

That runs the hook inside a DomainDelivery drain. H1's "outside any batch" then means only "never appended to the FIFO". The alternative is a DEBUG trap plus a refusal for owes committed there (as H3). That forbids a path B3-1c may need: a membership step reached through a deferred reply. Status: assumption from the code read (P2), so row R13 pins it either way.

### C5. A command decides nothing
- The hook runs host code only.
- A DEBUG check in `beginEntry` (`!core.runningOwed`) traps a command that enters its own core.
- A DEBUG domain check (the binding's `top`, TD:59) traps a command that enters the active or the outer core.
- A command may enqueue writer elements. It must not await (`runOwed` is synchronous, and the type checker enforces it).

### C6. Refusal and failure
- A refused entry runs no step, so its hand-off gets `[]`.
- A step on a failed land commits nothing in the engine (fail-stop), so its commands are dropped. Failure work belongs to the failure path, not to commands.

### C7. Replay
The list stages the same way on replay. The replay keeper's actor implements its own `runOwed`: headless, it records or ignores the commands and makes no transport call. A mail replay's wake makes no entry (`mailboxWoke` returns before `beginEntry`, TA:304–308), so it makes no hand-off either.

### C10. Cost
- `TurnCore<M>.owes` is `M.Owed.self != Never.self`, a constant after specialization, the same form as `usesMailbox` (TC:104).
- With `Never`, `turn.owe` can't be called, the list is never touched, and `endEntry()` folds to today's epilogue: the hook is never called, and the precondition is folded away.
- Checks:
  - the release allocation test is unchanged;
  - the PR shows the specialized `endEntry` folding;
  - a KeeperStepBench clean-answer A/B (the #1675 workload) on the measurement host.

### 0b outline (not in this PR)
`AdapterMachine.Owed` is a plain enum of B3-1c's command types. `TransportAdapter.runOwed` switches over them. `refusedOwed` posts the land failure. The first case is o1's close, a JOIN_DENIED plus 4017 writer element, with spec v5.2 §3's conditions. Each later case ships with the B3-1c PR that needs it, with its C8 declaration.

## Rows

All rows are in `Tests/SwiftStateTurnsTests/OwedCommandTests.swift` unless named otherwise. The probe actor records `runOwed` calls as `(entryKind, [Owed])`.

| Row | Observation |
|---|---|
| R1 `handOffOncePerEntry` (parameterized over the 11 entry kinds) | Exactly one `runOwed` call per entry, `[]` included: query, receiveAndQuery, send, refused send, mailbox wake, remainder wake, completion, timer, deadline, continuation, gate return, caller cancel, finishReplay |
| R2 `secondTakeIsEmpty` | A command that reads the list in its hook sees `[]` (the read is debug-only; the self-entry trap is R9) |
| R3 `oneReleaseResumesInOrder` | One `flowRelease` frees N parked instances. The N resumes run in N steps (P1). Within `maxReleasesPerBatch` they all run in the release entry's segment, and that entry's one `runOwed` carries all N in commit order (oldest caller first). With the budget set to 1 and N = 3, the release entry carries one, and each continuation entry carries the next, in order |
| R4 `settledAndFailStoppedDrop` | A step round whose final check fails, a settled step and a fail-stopped step: their owes never reach the hook |
| R5 `refusedEntryGetsEmpty` | A send refused `.closed`, `.withdrawn` or `.queueFull`: one hook call with `[]` |
| R6 `nestedSendRefused` | A nested-bound send that owes, with the delivery limit set to 1: the DEBUG trap is an exit test (cloud worker or CI); in release, the commands are dropped, `owedRefused` is counted, and `refusedOwed` is called once |
| R7 `nestedQueryBeforeBatches` | Delivery limit 1, FIFO prefilled. A nested checked query's commands run before any batch or other job (the hook's record precedes the FIFO's next publish) |
| R8 `checkedQueryRefusalNoHandOff` | `acceptsEntry` false: no `beginEntry`, no hook call |
| R9 `selfEntryTraps` | A command that calls `send` or `query` on its own core: a DEBUG exit test |
| R10 `orderNonNested` / `orderNested` | C8's two orders. Non-nested: the hook sees the step's outputs already flushed (a recording `flush`). Nested: the hook runs before the FIFO publishes them |
| R11 `replayStagesSame` | A recorded flow core replayed: the replay actor's `runOwed` receives the same lists in the same entries, and no transport call is made |
| R12 `preconditionAtEntry` | An entry begun with a non-empty list (forced by mutant M1) stops at `beginEntry`'s precondition. Release exit row on the cloud worker or CI |
| R13 `deferredBatchRerunHandsOff` | O1: a deferred batch whose publish wakes a queued send that owes. With the recommendation, the closure's hand-off carries it, after the publishes. With the alternative, R6's refusal applies. Pinned either way |
| R14 `neverCoreUnchanged` | A `Never` core: the hook is never called. `SwiftStateTreeAllocationTests` (release, Linux) is unchanged |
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
- Assumption, pinned by rows rather than probed: that a delivery batch's rerun can commit owes (O1, R13).
