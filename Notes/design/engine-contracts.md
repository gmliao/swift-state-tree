# Engine contracts: what the turn core and the flow engine do (an index)

This index answers "what does the engine do if X?" with the line that does it and the row that pins it. A plan that says what the engine does cites a line from here, or the source line, instead of stating it from memory (`AGENTS.md`, plans).

It doesn't restate the design. The rules are in `handler-principles.md` (one machine) and `cross-actor-turn-principles.md` (across machines). This file lists behaviors a design leans on, including ones that surprised a plan.

<!-- citations: checked -->

Citations are checked by `scripts/check-citations.py`; `--lines` shows where they are now. A citation names a file (or its abbreviation), a colon, and a backticked token that occurs once in that file's code, or a backticked declaration, `›` and a token that occurs once inside it; `(comment)` after it marks a citation of a comment. A row cites no line numbers. Abbreviations:
- **Flow** `Sources/SwiftStateTurns/Flow.swift`
- **TA** `Sources/SwiftStateTurns/TurnActor.swift`
- **Turn** `Sources/SwiftStateTurns/Turn.swift`
- **Adapter** `Sources/SwiftStateTreeTransport/TransportAdapter.swift`
- **SettleWait** `Sources/SwiftStateTurns/SettleWait.swift`
- **FlowRules** `Tests/SwiftStateTurnsTests/FlowEngineRuleTests.swift`
- **FlowStepLink** `Tests/SwiftStateTurnsTests/FlowStepLinkTests.swift`

## Contracts plans got wrong this week

Each row is a claim a 2026-12-18 plan or design made about the engine, the line that shows the opposite, and how it was found.

| Claim a plan made | What the engine does | Source | Found by |
|---|---|---|---|
| A commit step settled by its final check leaves the apply's model write uncommitted (B3-1c PR 2's row T4) | **Settle keeps the model writes.** It drops only the step's staging: owes, handoffs, claims and replies. Nothing rolls back. | Flow: `func settle` › `staging.handoffs.removeAll()` (what `settle` clears itself); Flow: `a link body's writes to the model stay` (comment); also the stale and wrong-instance answers, Flow: `flows.staleAnswers += 1`; Flow: `a step's answer names instance` | astra's PR 2 A0, confirmed by Code-2 and Review |
| An adapter flow can be settled by a failed final check | **The adapter's final check never fails**, so an adapter flow never settles. Only the keeper's can. | `Sources/SwiftStateTreeTransport/AdapterMachine.swift`: `func flowFinalCheck(_: AdapterFlowBehavior) -> String? { nil }`; the keeper's is `Sources/SwiftStateTree/Runtime/KeeperFlows.swift`: `func flowFinalCheck(_ behavior: KeeperBehavior)` | #1715 R4 |
| A refused nested query fails the land | **`checkedQuery` answers `nil` and fails nothing** when the entry is refused: a foreign domain, a nested replay, or a recording made invalid. | TA: `checkedQuery` › `guard acceptsEntry(in: domain) else { return nil }`; TA: `func acceptsEntry(in domain: TurnDomain` | B3-1c PR 1 4c |
| `lagQuery`'s refusal is visible to its caller | **`lagQuery` passes `checkedQuery`'s `nil` on.** It fails the land only when `refusesNestedCoreEntry` stopped the call; otherwise the nil is silent. `coreSend` is `@discardableResult`. | Adapter: `lagQuery` › `guard !refusesNestedCoreEntry(entry, .query) else { return nil }`; Adapter: `func refusesNestedCoreEntry(`; Adapter: `func coreSend(` | B3-1c PR 1 4c: fixed for the moved queries by `modelQuery` (fails the land on a refusal); #1715 M4a makes that the default |

## Flow engine

| # | Contract | Source | Pinned by |
|---|---|---|---|
| F1 | A failed final check settles the step: nothing in staging commits and no exit body runs from there on. The model writes made by the step's link bodies stay; the host drops the work a link owed it (rule 6). | Flow: `func settle` › `staging.handoffs.removeAll()`; Flow: `func settle` › `recordFailure(failure)` | `FlowCommitOwesTests` A3; `FlowEngineRuleTests` (FlowRules: `the step committed with a failure recorded`; FlowRules: `the wake stepped on the failed land`) |
| F2 | Owed commands (`owes:`) are staged with the step and reach `turn.owe` only after the final check, in commit order. A settled or fail-stopped step drops them. | Flow: `for command in staging.owes { turn.owe(command) }`; the `.apply` case: Flow: `func advance` › `staging.owes.append(contentsOf: applied.owes)` | `FlowCommitOwesTests` A1, A3, A4, A5 |
| F3 | Only the commit link owes. The typed builder offers owing overloads on the commit link alone. A hand-built definition whose non-commit link owes ends with the framework's answer `FlowError.owesOutsideCommit`, its owes are never staged, and its model writes stay. | Flow: `func owesOutsideCommit(`; Flow: `case owesOutsideCommit(link: Int)`; `refuse` routes it to `.framework`: Flow: `func refuse` › `case .owesOutsideCommit, .endingKeysOutsideCommit` | `FlowCommitOwesTests` A8 (must-not-compile, CI) and A9; mutant `owesOutsideCommitStaged` |
| F4 | A stale step answer, or one that names another instance, ends the instance with the framework's answer. Its owes and `then` are dropped, and its model and frame writes stay. | Flow: `flows.staleAnswers += 1`; Flow: `a step's answer names instance` | `FlowStepLinkTests` (FlowStepLink: `backstop: a reply from a token kept past its round is refused`; mutants `staleAnswerRunsOwes`, `staleAnswerKeepsThen`) |
| F5 | A decision's refusal exits through `onFailure` (`.failure`). A refusal in the commit's step is the one a `repliesThroughHost` flow hands to its host. | Flow: `mutating func refuse(` | `FlowCommitOwesTests` A2 |
| F6 | A step link after a `.cancelContract` commit link is refused for every flow (C4). A flow that replies through its host has no link after its commit (rule 6). | Flow: `package var stepAfterCommitRefusal: String?`; Flow: `replies through its host, but link` | `FlowStepAfterCommitTests` |
| F7 | Before each link up to the commit, the instance's generation is checked (#1266). A stale instance ends with the framework's answer. | Flow: `func advance` › `if let stale = staleGeneration(record, turn.behavior)` | `FlowGenerationTests` |
| F8 | The seams (drain, supersede, cancel, recorded failure) are read at the entry that woke the instance. Links opened in one segment share that entry's seams; only the generation is read per link (#1683). | Flow: `The seams (the drain, the supersede, the caller's cancel, a recorded failure) are read at` (comment) | `FlowSameSegmentTests` |
| F9 | The deciding tripwire: nothing is requested, armed, queued or answered between a link's validate and its apply. In DEBUG, user code (a log handler included) entered in a commit's part 3 traps. | `Sources/SwiftStateTurns/FlowTripwire.swift`: `package static func userCode(`; `Sources/SwiftStateTurns/FlowTripwire.swift`: `userCode` › `if isCommitting {` | `FlowDecidingTripwireTests`, `FlowTripwireTests` (exit tests, CI) |

## Turn core

| # | Contract | Source | Pinned by |
|---|---|---|---|
| T1 | Every top-level entry takes the mailbox before its own step (`beginEntry` → `takeMailBeforeStep`), so the entry's checks read the state after the mail. A nested entry doesn't take, and a query made inside a segment is no entry. **So each entry a host segment makes is a take: mail steps between two entries of one host segment** (#1715 R2). | TA: `if began { beginEntry(entry) }`; TA: `func beginEntry(`; TA: `func takeMailBeforeStep()` | `MailCreditTests`; B3-1c PR 1's per-site take rows |
| T2 | A query from inside a step stops the process: its step can't be entered while one runs. A send from inside a step or a segment is queued, not stepped. | `query`'s contract: TA: `A synchronous collaborator's question, answered as a step` (comment); TA: `let answer = core.stepAnswer(query)`; `enterStep`'s stop: `Sources/SwiftStateTurns/TurnCore.swift`: `a step was entered from inside a step`; the send's queue: TA: `core.queued.push((input, caller, core.scopeEndClock))` | — (a stop is an exit test; none listed here) |
| T3 | `Turn.owe` appends to the core's owed list and marks the step dirty, so a segment runs. | Turn: `owe` › `core.owed.append(command)`; Turn: `owe` › `core.rt.dirty = true` | `OwedDomainTests` |
| T4 | At the end of every entry, `runOwed` is called once with the entry's owed list, `[]` included. It runs host code only: no core entry of its domain (C5). **C5 is checked in DEBUG builds only.** | the requirement: TA: `func runOwed(_ owed: [M.Owed])`; TA: `func endEntryIfOpen(`; TA: `no release-build code reads the flag (C5 is a debug check)` (comment); TA: `assert(!core.runningOwed,` (debug only) | `OwedDomainTests` R7, R10, R13 |
| T5 | A nested send's owed commands are refused, dropped and counted, then given to `refusedOwed` (H3). Its default is `preconditionFailure` in every build. | TA: `Commands a nested send owed (0a H3)` (comment); TA: `core.counters.owedRefused += taken.count`; TA: `must override refusedOwed` | `OwedDomainTests` R6 (exit test, CI), R6 release |
| T6 | `checkedQuery` answers `nil` when the entry is refused, and fails nothing (see the table above). | TA: `checkedQuery` › `guard acceptsEntry(in: domain) else { return nil }` | B3-1c PR 1's `modelQuery` rows |
| T7 | Host work (`beginHostWork`/`endHostWork`) is counted by category identity. Its change only schedules a settle-waiter check after delivery and enters no core. | SettleWait: `func beginHostWork(category:`; SettleWait: `func endHostWork(`; SettleWait: `private func hostWorkChanged()` | `SettleWaitTests` (#1692) |

## Adapter host (transport)

| # | Contract | Source | Pinned by |
|---|---|---|---|
| H1 | `logAfterCommit` defers a log line only while a sync commit is in progress; otherwise the line is emitted at once. **A user log handler runs synchronously in its caller** (swift-log calls the handler inline once the level passes). | Adapter: `func logAfterCommit(` | #1705's row (B3-1c PR 1); #1715 R1 |
| H2 | In DEBUG, the adapter's logger traps a line emitted in a commit's part 3. It doesn't trap inside `runOwed` or a step. | `Sources/SwiftStateTreeTransport/CommitTripwireLogHandler.swift`: `FlowTripwire.userCode("the transport adapter's log handler` → F9 | #1715 P2 (the census of lines in those windows) |
| H3 | The adapter's flows never settle (see the table above). | `Sources/SwiftStateTreeTransport/AdapterMachine.swift`: `func flowFinalCheck(_: AdapterFlowBehavior) -> String? { nil }` | — |

## Adding a row

- Add a contract when a plan relies on it, or when a review finds a plan assumed the opposite.
- A row needs a source citation (a file and a token, never a line number) and either a pinning test or `—`, with the gap said in the row. `scripts/check-citations.py` checks each citation; a token that is no longer unique gets a scope or a longer token.
- A claim with no line isn't a contract: probe it and file the result with the plan.
