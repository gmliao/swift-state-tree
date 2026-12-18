# B3-1c spec v6: every adapter flow's post-commit work becomes owed commands (#546)

Status: open · spec v6.14 (#546's design inputs DI-1–DI-8: Code-1's PR 1 census and the #1665/#1666 survey; see Rev 6.14 below) · design baseline `a63677697` (main). This plan changes documentation only.

Basis: the maintainer's decision on #546 (issuecomment-7802691241). Rule 6 (`Notes/design/handler-principles.md`) stays as written. Every adapter flow's post-commit work becomes owed commands run by the host, and their outcomes return as independent inputs. 0c and #1679 (0d) are parked. Review's adversarial read of the (C) shape is folded in. Earlier B3-1c specs were never committed; this one stands alone (§4 restates the rows it keeps).

Line references, at `a63677697`:
- F = `Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift`
- TA = `TransportAdapter.swift`
- WST = `WebSocketTransport.swift`
- OW = `OutboundWriter.swift`
- M = `AdapterMachine+Membership.swift`
- AM = `AdapterMachine.swift`

## 0. Core steps

- **0a:** `Notes/plans/2026-12-17-owed-commands-runowed.md` (branch `plan/0a-owed-commands`, rev 0.5 @ `c5c814b5d`, Review's plan GO). One core-owned owed list, and one `runOwed` hand-off at every entry's end. C5:
  - a command may `post` to its own core (0a C5 also allows a credited post; B3-1c uses none, §2), and may post to another member's mailbox (nonisolated, no entry; it steps at that member's next entry);
  - it may launch a task that submits after the hand-off;
  - it never enters a core of its domain: `send` is an entry, so no `send` either;
  - it never runs another member's turn.
- **0b:** the adapter's `Owed` and `runOwed`. Its first command kinds are:
  1. the mapping writer element, `.registerMapping` (§2, joinStart). In 0b a test-only deciding entry exercises it; PR 3 makes it the last part of `.startJoin`;
  2. **o1, the kick's close.** A takeover kicks the old session with a JOIN_DENIED frame plus a 4017 close, as one writer element.
     - In a nested entry (the kick decided inside the outer keeper step) the hook runs it at the nested entry's end: before the outer keeper step's flip, outside the domain's FIFO. Its order against the replacement session's frames is the property (row K1, §4). It is the one command that relies on running before its step's outputs.
     - The apply decides the close. The command only enqueues what was decided, and the apply does not also owe a second close.
     - It has one entry in #1625's outer-operations table.
     - Exactly once per path: the prebuilt denial combined with the close (TA:2474–2491); the close alone (no claim, or a missing frame); and a rejected enqueue that takes the detached close with no guaranteed denial.
  
  Each later kind ships with its PR, with its C8 declaration (0a H5): the host state it touches, whether that state is non-isolated, and which case-2 work could observe it first.
- **Naming: an answered entry.** `disconnectEnds`, `leaveCompleted` and `claimLagSync` are *answered entries*: an input stepped with an answer, through the core's `query` API. Their steps change model state. In the design principles, a "query" is a read whose step changes nothing, so this spec doesn't call these queries.
- **How a flow's deciding round owes: (b), the apply owes** (Review on v6.1).
  - Today only a step link's round can owe (`FlowStepNext.owes`, #1637 1a, FlowStep.swift:191–241), staged by the engine at its commit. 0a moves that staging onto `turn.owe`.
  - The engine gains an `owes` result on an APPLY round (never on a validate), staged at the same commit point. So a refused or settled step drops it, as 0a R4 does for a step round. Code-2 is likely to implement the engine side, before PR 2.
  - Row: an apply that owes, then a final check that refuses after it → nothing reaches `runOwed`. Mutant: stage the apply's owes before the final check → red.
  - **Only the definition's COMMIT link may owe.** This is Code-2's flow-commit-owes plan (Review GO): typed by `FlowOwing` overloads, so only the link declared `commits:` gets an apply that owes. So in each flow below, the link whose apply owes IS the definition's commit link, and links after it lose their workers or are deleted:

| Flow | Today's commit link (at `a63677697`) | Under (C) | Links deleted |
|---|---|---|---|
| flipTimeout | `run` (validate, `commits: .cancelContract`) | `run` stays the commit link; its apply decides and owes | `timeout` (prepare plus worker) |
| joinStart | `run` (validate, `commits: .cancelContract`) | a new `ledger` prepare before it reads the connection ledger; `run` stays the commit link: its validate takes the start checks, the bound and the ledger's answer (as its resolved value); its apply owes `.startJoin` | `start` (prepare plus worker) |
| disconnect | `keeperLeave` (prepare, `commits: .cancelContract`), after a plain `detach` prepare | `detach` BECOMES the commit link (validate/apply, `commits:`); its apply owes `.keeperLeave` | `keeperLeave` |
| lagSync | none (a trigger flow without a commit) | no flow: the lag pass's machine step owes with `turn.owe` | the whole `lagSync` definition |

  - Why not (a): step links are `commits: false`, and #1684 refuses a step after a commit, so a deciding round can't be a step link.
  - The lag pass is a machine step that calls `turn.owe` directly, with no engine dependency. Flow signals (#1637 1b) are not used anywhere in B3-1c.
- **Hidden entries in today's helpers.** A command calls no helper that enters a core. Today several do:
  - `JoinWaiter.resolve` sends `.cancelFlipTimeout` through `coreSend` (PR B's TA:752);
  - a session's close runs `lagQuery(.lagEnd)` and `lagQuery(.actionsEnd)` (TA:2489–2491), and so does `endSessionOwnState` (TA:1584–1585).
  
  Each such helper is split when its flow's PR converts it:
  - its synchronous host part becomes the command;
  - its core part becomes the deciding round's own model write. A flow apply writes the model, but has no `Turn`, so a core part that needs one (ending a key) runs in a later answered entry on the own core, made by the command's task before the task's port call, as disconnect's actions end does (§2);
  - a cancel that only ends a timer key becomes a model write that the timer's own fire validates: the fire finds no pending entry and ends its key.
  
  Two things check it: 0a's C5 trap (an entry while `runOwed` runs stops a debug build, in every row run), and each PR's command list, which names, for each command, the helpers it calls and that none of them reaches `coreSend`, `lagQuery`, `query` or `send`.
  
  0b owes writer elements only (the mapping element and o1's close), so it calls none of these helpers.
- **0c and 0d:** not needed by B3-1c.

## 1. The model move (PR 1)

- Decision state moves into the model: the membership set (see below), `joinAttempts`, `memberJoinAttempts` (PR 3's H2), `joiningSessions` (its decision fields, below), `pendingJoinStarts` (a projection), `routerAnswerOwed` (a projection), `endedSessions`, `connectionGenerations`, `sessionTickets` and `inboundClosedSessions` (PR 4's K4). The membership set moves as the one copy, not a projection: `MembershipCoordinator`'s writers become model functions (PR 4's K1). `pendingFlipTimeouts` does not move: PR 2 deletes it (§2, flipTimeout, G2).
- Non-plain values stay in host tables keyed by the start key: callbacks, tasks, the `KeeperJoinHandle`, the `JoinAttemptEnd` object.
- **The start key (Code-1's Q3).** PR 1 does not merge two keys into one. They name different things:
  - `pendingJoinStarts`' `UInt64` key names one start, one per `performJoin` call; a session can have several over time. It keys the host tables above, the start's record, and `startedUnanswered` (J10).
  - `joinAttempts`' `SessionID` key names a session's current attempt; its record carries the attempt's identity.
  
  A start's record carries both the start key and the session. "The start key" in this spec always means the `UInt64`.
- **`JoiningSession` splits (Code-1's Q2).** The model keeps the decision fields: `playerID`, the slot, the ticket and `inTurn`. The held events and the deferred inbound stay on the host, keyed by session and ticket. They are per-player sync data (see the next item), and only commands clear them (PR 2's `timeOutJoin` clears, PR 4's last-session clears), each command checking the ticket it carries. No mail credit is held for a join or a disconnect (§2).
- **Per-player sync state does not move in B3-1c:** slots' host side, caches, `perPlayerTables`, `initialSyncing`, the sync stream, the pending events. Its writers are of two kinds.
  - The sync phase's own writes, in the keeper's turn through `runSyncPhaseInTurn`, and the adapter's flushes: untouched by B3-1c.
  - The flows' post-commit writes, which move flow by flow, each in its own PR, into that flow's owed commands:
    - PR 2: `timeOutJoin`'s held and deferred clears;
    - PR 3: the join start's host writes after the commit;
    - PR 4: `disconnectClear`'s last-session clears;
    - PR 5: none, because the sync turn writes its own.
  
  PR 1 moves decision state only; nothing about sync state changes in it.
- **The move's touch points** (astra's read):
  - **Two membership epochs:** the coordinator's `membershipEpoch` (MembershipCoordinator.swift:53, a counter of membership changes) and `AdapterMachine.membershipEpoch` (AM:340, the teardown epoch). They stay distinct. The projection names the coordinator's one `membershipChangeCount` in the model, so no reader confuses them.
  - **A direct join may have no join attempt:** `joinAttempts` keeps an optional entry, as today.
  - `connectionGenerations`, `sessionTickets` and `endedSessions` move in one step: a session's end and a join's checks read them together.
  - **The outbound stamping** (TA+Outbound:56–169) reads `endedSessions` to filter frames. After the move it reads the model through `core.read`, which is a read, not an entry, and so is legal in a command too.
  - **The outbound path also WRITES moved fields (Code-1's Q1).** Two helpers do:
    - the writer-drop handler in `writeElement` (TA+Outbound:68–113): `routerAnswerOwed` removal, the `joinAttempts` closed mark, the `endedSessions` insert;
    - `sendFinalFrameAndClose` (TA+Outbound:132–166): the generation checks against `connectionGenerations` and `joinAttempts`, the router-answer take, the closed mark, the `endedSessions` insert.
    
    After the move those writes are model writes. Each helper splits as §0's helper rule says:
    - **Its model part becomes AdapterMachine functions:** `finalClose(session, generation, close, attempt) -> FinalCloseDecision` (checks, takes, marks; returns the element to enqueue, the close behind queued frames, or nothing) and `writersDropped(sessions)` (the three writes).
    - **Its host part stays on the host:** building the stamped frame, the writer enqueue, the detached close on a refused enqueue, and the logs.
    
    How a caller reaches the model part depends on where it runs. Code-1's PR 1 census (#546 issuecomment-7826691206, grep-based at #1693's `9e41c40ef`, to be rechecked with LSP `incomingCalls`) classed every site; its line numbers are at that commit:

| Caller's context | How it reaches the model part | Sites at `9b0e2ca92` (to classify in PR 1) |
|---|---|---|
| (1) Outside any adapter entry and outside `runOwed`: host code on the adapter's actor that no adapter entry encloses. Another actor calling an adapter method, or the adapter's own effect worker after its hop back to the adapter (the `.inboundDispatch` effect's perform worker → `dispatchDrainedInbound` → `dispatchInbound`, TA:4055; DI-1). That worker's hop is no completion entry and no command: its result, if any, comes back later as the effect's completion | One answered entry on the adapter core (`.finalClose(...)`, or `.writersDropped(sessions)` after its own enqueue): the step checks and writes, and owes the writer element; the command enqueues it, and on a refused enqueue launches the detached close | LandRouter:1540, 1585, 1700 (`sendFinalFrameAndClose`); LandRouter:1969, 1973 (`enqueueOutbound`, whose drop reaches `writeElement`); TA:2236, 3953, 4055, 4262; the public `sendEvent` (TA:4292, DI-2) into TA:4558/4599; TA+Outbound:58 (also (2)) |
| (2) Between the adapter's steps (its `flush`), or nested under another member's step (the keeper's sync phase, `runSyncPhaseInTurn`) | The same answer cases through an in-segment query (from `flush`), or a nested `checkedQuery` / `receiveAndQuery` with an answer case (from the keeper's step); the owes join that entry's hand-off. Never `checkedSend`: a nested send refuses its owes (0a H3, `refusedOwed`, which fail-stops by default), so the writer element would be lost | TA:4558/4599 (nested, from the keeper's sync phase; the sync commit's part 3 at TA:6026); TA:7151, 7247 (from `flush`); TA+Outbound:58 (also (1)) |
| (3) Inside `runOwed` (a command) | Never through these helpers: a command enqueues through the outbound writer directly (0b's writer policy) and carries a decided fallback. A drop that needs model writes launches a task making the `.writersDropped` answered entry. None exists at PR 1; 0a's C5 trap catches one | none |
| (4) Inside an adapter step | Calls the machine functions directly | none expected |

    - **`writeElement`'s drop handler runs under (1) and (2) (DI-3).** `enqueueFrames` (TA+Outbound:58) calls it from both, so the handler can't pick a form statically. It makes one call, `checkedQuery(.writersDropped(sessions), in: domain)`, and that call's own branches pick the form from the core's state at the drop (TurnActor.swift:132–167 at main `ccebdb6ed`, with 0a's entry tracking on top):
      - **the core is in its segment** (`inSegment`: the adapter's `flush`, class (2)): no entry; the answer steps in the segment, and its owes join that segment's entry's hand-off;
      - **its binding is nested** (another member's step is on the domain's stack: the keeper's sync phase, class (2)): a nested entry, whose end hands its owes off before the keeper's step returns;
      - **otherwise** (class (1)): an answered entry.
      
      `acceptsEntry` refuses a nested entry into a core whose mailbox is replayed or recorded, and `checkedQuery` then returns nil. The handler never drops that: on nil it launches a task making the `.writersDropped` answered entry, as class (3) does; the close is already issued. Class (3) can't reach this call: 0a's C5 check (`assertNoOwedHandOff`, at the top of `query`) stops it in a debug build, and PR 1 adds no such site. Class (4) can't either: a step has no writer. That every production adapter core is bound to its keeper's domain (`acceptsEntry`'s first guard) is an assumption PR 1's census checks.
      - Rows (PR 1): O2 (the nested arm, below), O4 (the flush arm: a drop during the adapter's `flush` hands the three writes' owed element off once, with the flush's entry), O5 (the class (1) arm: a public `sendEvent` whose enqueue is dropped makes one answered entry). O6: a refused nested entry (a recorded core) still marks the three fields, through the task. Mutants: the handler calls `checkedSend` (O2, as before); the handler ignores nil (O6: the fields stay unmarked).
    - **The public `sendEvent` (TA:4292) has no production caller (DI-2).** `LandKeeperTransport.sendEventToTransport` (a public protocol requirement with no default, SwiftStateTree/Runtime/LandKeeperTransport.swift:50 at main) forwards to it, and nothing in `Sources` calls either; tests do. Recommendation: keep it in B3-1c, as class (1): its writes go through the same drop handler, so it needs no design of its own, only row O5. Removing it removes a public method and a public protocol requirement, which is the maintainer's call; if wanted, it is its own change after B3-1c, not part of PR 1.
    - **A delayed write in class 3** would leave the fields unmarked between the drop and the entry. The close is already issued, so the end state is the same (the session is closed, and a late answer or frame meets a closing connection). Class 3 has no site, so this is noted, not designed.
    - **Rows (PR 1):**
      - O1: a router-side `sendFinalFrameAndClose` after the move: one answered entry; the generation checks refuse an older connection's close; the router answer is taken once; then the element is enqueued.
      - O2: a writer drop from the sync phase (nested) goes through a nested `checkedQuery` (`.writersDropped`): all three fields are marked, and its owed element handed off, before the keeper's step returns. Mutant: the nested path uses `checkedSend` → the owes are refused (`owedRefused` 1, the land fails).
      - O4–O6: the drop handler's three arms and its refused-nested fallback (DI-3, above).
      - O3: the census is complete. A lint, or a row per site, lists each caller with its class. Mutant: call the helper from a command → 0a's C5 trap.
- **"Both readers"** (the exit criterion): while the six interim acts still run (PR 1 to PR 5), every decision point has two kinds of reader, the acts (host code inside a worker act) and the model's own readers (validates, applies, steps). Both read ONE copy, the model's: an act reads it through its access in the act's segment. The host keeps no writable mirror of a moved field. PR 1's row reads one field per moved table from both sides at the same decision point and compares; its mutant keeps a host mirror and writes only one side.
- PR 1 comes after 0b (and so after 0a), keeps ActFreezeLint at `== 6`, and gets its own release A/B against its pre-move parent (#621).
- **Membership as the model's one copy: four conditions on PR 1** (Review on v6.12; K1 is the architecture call).
  1. **Each reader by its context.** `core.read` traps inside a step (TurnCore's borrow rule), so PR 1's census classes every reader of moved state:
     - **inside an adapter step:** a machine function on `self`;
     - **between the adapter's steps, or in its `flush`:** `core.read`;
     - **off the adapter's actor:** not allowed.
     
     `EventSendingPipeline` (11 coordinator uses) and the outbound expansion run under the keeper's sync phase (`runSyncPhaseInTurn` → `runSyncPhaseInTurnIsolated`). For each call the census says whether the adapter is then inside one of its own steps or in host code between steps. The expected answer is host code between steps:
     - the keeper's turn is entered from the keeper's tick, from `runLagSync` after its claim returned (PR 5), or from an interim act (fenced host code, not a step);
     - no adapter step calls into the keeper, and 0a's C5 forbids a command from doing so.
     
     Any call found inside an adapter step uses the machine function instead. Row M1′ drives a sync phase with a targeted event through the outbound expansion under DEBUG: no trap, and the frames reach the expected sessions.
  2. **Interim acts that write moved state.** Until PRs 2–5 delete them, an act that writes moved fields makes an answered entry on its own core from the act's segment; never a host write. Example: `endSessionOwnState`'s unbind inside `disconnectDetach`'s act (TA:1568–1586). PR 1 lists, for each of the six acts, its writes to moved fields and the entry that makes them:
     - `disconnectDetach`: the unbind, `connectionGenerations`, `endedSessions`, `memberJoinAttempts`, `routerAnswerOwed`, `joiningSessions`;
     - `disconnectClear`: membership's last-session state;
     - `joinStartAct`: `pendingJoinStarts`, `joinAttempts`, `memberJoinAttempts`;
     - `flipTimeoutAct` (via `timeOutJoin`): `joiningSessions`;
     - the two lagSync acts: reads only.
     
     Row M2′: an act's unbind is visible to a validate in the next step.
  3. **Hash order.** The coordinator keeps everything in `Dictionary`s (MembershipCoordinator.swift:39–56: `sessionToPlayer`, `sessionToClient`, `sessionToAuthInfo`, `admittedTickets`, `membershipVersionByPlayer`, `membershipVersionBySession`, `slotToPlayer`, `playerToSlot`), and `reconcileEntries` iterates `allJoinedEntries()` "in membership order" (TA:2429–2433).
     - Every model field that a step or a reader iterates becomes order-stable: `SortedMap` (#1580, SwiftStateTurns/SortedMap.swift) or a sorted set. PR 1 names each iterated field.
     - The model's membership comes under #1580's hash-order lint scope (`scripts/check-unordered-iteration.py`, `check-order-proxies.py`).
     - A field only looked up by key may stay a `Dictionary`, and the census says so.
  4. **`AuthenticatedInfo` isn't `PlainData`** (`sessionToAuthInfo`; public, Transport.swift:7–17).
     - Main's call: auth stays on the host, keyed by session, unless a decision (a validate or an apply) reads it. PR 1's census checks for such a reader.
     - If none exists, auth stays host-side, with its own cleanup in the commands that end a session.
     - If one does, `AuthenticatedInfo` gains a `PlainData` conformance. That is an additive public conformance, which Main approves under the public-API rule, and PR 1's description says which case held.
- **Performance:** PR 1's release A/B against its pre-move parent names the outbound expansion through `core.read` (one read per targeted frame on the sync path) as a measured point, beside the overall numbers.

## 2. The four flows

### flipTimeout (PR 2)
- **Today:** #1673 arms the timeout as a core timer (`.armFlipTimeout`, `.flipTimer(arm)`). Its fire emits `.flipTimeoutDue`, whose `flush` starts the chain (`runFlipTimeout`, TA:2073). The chain is lane links, then `run` commits (F:222), then the `timeout` worker's interimAct runs `flipTimeoutAct` → `timeOutJoin` (TA:2094, 2190): re-check the admission ticket and the joining state, resolve the joinWaiter, clear held and deferred data, mark the join failed. Nothing external is awaited after the commit.
- **(C), from Code-1's PR 2 prep (inventory E1–E7):**
  - **G4, before the decision:** the timer fires, its `flush` launches the task, and the task's `sendAndWait(.membership(item))` begins the chain. This hop stays: it comes before the decision. The lane links stay too: they are a pre-decision wait.
  - **G2, the ticket on the item:** `pendingFlipTimeouts` exists only to hand the ticket from `runFlipTimeout` to the act. `runFlipTimeout` inserts into it before its `sendAndWait` and removes in a `defer` (TA:2070–2079 at `9b0e2ca92`), which after a move would be host writes to the model outside any entry. So the table is DELETED, with its key counter, and PR 1 does not move it.
    - The ticket rides on `MembershipItem` (a new `flipTicket: SessionTicket?`; `Ticket` is `@PlainData`).
    - `pendingChainRendezvousCountForTesting` (TA:5001) counts the engine's live flip-timeout instances instead.
  - **The decision:** `run`, the definition's commit link. Its validate reads the item's ticket against `joiningSessions` (E1, E2: the ticket is current, and the session is still joining). Its apply writes `inTurn.failed = true` (E3) and owes one command (E4–E7).
  - **The command (`.flipTimedOut(session, ticket)`):** host work only, checking the ticket it carries:
    - clears the held events and the deferred inbound (host, §1's split) and their counters;
    - bumps the failure counter (host state);
    - logs;
    - settles the waiter: its result, `attemptEnd.endFlip`, and the continuation's resume. `endFlip` reaches the router, which launches its own `Task` (LandRouter:1255); C5 allows launching a task.
  - **G1, a hidden entry:** `JoinWaiter.resolve` always sends `.cancelFlipTimeout` through `coreSend` (PR B's TA:752), and flip, supersede, disconnect and timeout all share it. PR 2 splits a host-only `settle` (result, `endFlip`, resume) out of `resolve`, and the command calls `settle`.
    - Here the cancel isn't needed at all: the timer has fired, which is why this flow runs.
    - The other callers keep `resolve` and its cancel until their own PRs, where §0's rule turns the cancel into a model write that the timer's fire validates.
    - Mutant: the command calls today's `resolve` → 0a's C5 trap.
  - **G3, logs in a nested commit:** `logAfterCommit` inside a command appends to `commitLogs` when the command runs nested in the sync commit (TA:983), and they are flushed at that commit's end; otherwise it logs at once. This is correct, and the command's C8 declaration lists it: host state `commitLogs` (append only), observed by the sync commit's end.
- **Needs an outcome first:** nothing.
- **Window contracts after the commit:** 0.
- **Pin:** ActFreezeLint `== 5`.

### joinStart (PR 3)
- **One deciding round: `run`, the definition's commit link,** whose validate takes the checks below and whose apply owes `.startJoin`; the `start` link and its worker are deleted. No map task, no signal, no `.committing()`. It reads:
  - the start checks (unchanged);
  - the connection ledger's answer, **as `run`'s resolved value** (not a read in the validate): a validate is a pure `(M, Frame, Resolved) -> FlowVerdict`, and a host read there would be invisible to a replay. A pre-decision `.prepare("ledger")`, between the lane links and `run`, has a run that reads the ledger synchronously, with no await: `isLiveConnection` (WST:774) for an accepted generation, or `liveConnection(of:)` (below) for a direct start. It carries the plain `LiveConnection` (`.unknown`, `.none` or `.live(g)`) as its resolved value; for an accepted generation `g` it maps `isLiveConnection`'s `Bool?` explicitly (`nil` → `.unknown`, `true` → `.live(g)`, `false` → `.none`), so accepted and direct starts give the validate one type. The prepare's `run:` is its worker, launched off the step, and its result returns as an input; it makes no await and no act. A ledger change between that read and the command is already fenced: the mapping element's generation compare refuses a stale mapping, and the disconnect arrives as its own input (J3). The bound and the start checks are model state, and stay in the validate;
  - `isEnded`: carried in the `ledger` prepare's value (H1, below), not read in the validate;
  - the bound: fewer than `LandTurnCoreLimits.queueLimit` (1024) started records, else refused `queueFull` (validate).
- **No mail credit on the join (Review's must-fix on v6.4, the same move as S4).**
  - A credit can't be carried in the flow: a resolved value is a `FlowValue` (`PlainData & Sendable`; FlowBuilder.swift:329, 341, 382; Flow.swift:1295), and `MailCredit` is a final class (TurnMailbox.swift:261). A model holding an unspent credit would also hold its actor (TurnActor:186), and a replay would record a reference.
  - A host slot reserved by a prepare worker isn't an option either: a refused or settled round owes nothing, so nothing would release the slot. That is the reservation-with-compensation that rule 7 warns against.
  - **The bound stays, as plain model state, tied to the start's RECORD** (Review on v6.5). `startedUnanswered` is the number of start records the model holds with their keeper join started and unanswered.
    - +1 where the start's apply writes the record; −1 exactly once where the record is removed.
    - Every removal goes through one model helper, `removeStartRecord(key)`: the `.joinAnswered` step, the disconnect's `failInTurnJoin(removeRecord: true)` (TA:1577 → TA:2208), the adapter's teardown, and any later remover.
    - A record can go without its answer (a disconnect, a teardown), so a decrement only in `.joinAnswered` would leak one slot per disconnected start, and `queueFull` would stick after 1024. A `.joinAnswered` that finds no record (stale, or the record already removed) decrements nothing, so nothing is counted twice.
    - PR 3 may instead keep no counter and read the record table's count, as long as the same rule holds: the count follows the records.
    - The validate refuses `queueFull` at `LandTurnCoreLimits.queueLimit`. This keeps today's backpressure and row r21 (TA:3180–3187, where the credit limit was the bound).
- It owes ONE command, `.startJoin(startKey, mapping)`, so that the keeper join and the mapping happen both or neither (Review on 0b rev 0.1). Its body, in order:
  1. **The atomic `advance(to: .keeperStarted)`**, done synchronously (TA:3192, `JoinTimeout.swift:218–225`). It reads the decision of an ender off the actor (a LandRouter ender, or `expire()`); the command itself decides nothing. A direct start with no attempt skips this step.
  2. **Lost:** the command launches one task, which makes the answered entry `await adapter.joinAnswered(attempt, .staleRefused)`. Nothing else happens: no keeper join, no element.
     - The model's `.joinAnswered` step removes the start's record through `removeStartRecord` (which decrements the bound), answers the caller, and counts `staleJoinAttemptsRefused` (counted at TA:3193 today).
     - The loss can't be left to the ender's disconnect: several LandRouter enders and `expire()` answer the caller with no adapter input, which would leave a stale started record.
  3. **Won:**
     - `keeper.makeJoin` (nonisolated, synchronous, LandKeeper.swift:1642; it launches its task and enters no core);
     - then the mapping element (below);
     - then one task, which awaits the keeper join's outcome and makes the same answered entry, `await adapter.joinAnswered(attempt, outcome)`.
     
     PR 3 converts today's credited `awaitJoinAnswer` (TA:3290) to this.
  4. **C8 of `.startJoin`:** a loss has one await (the `joinAnswered` entry); a win has two, in order (the keeper join's outcome, then the `joinAnswered` entry).
  
  **The mapping element:** **a writer element only.** It is a new `OutboundElement` case (OW:67) that the writer's single consumer task performs in FIFO order (OW:210–219), by calling the atomic `registerSession(_:for:connectionGeneration:)` (WST:704–706). WebSocketTransport is its own actor, so a synchronous command can't call it. The mapping becomes active when the writer reaches the element: after every element enqueued before it, and before every element enqueued after it.
- **Who reads the mapping** (P1): no non-test code sends `.player` to the transport.
  - The adapter expands `.player` through its own membership (TA+Outbound:185–195; TA:4508, 4549), and so does the event pipeline's `.player` target (Pipeline/EventSendingPipeline.swift:116 → TA:4549).
  - Transport-level `.player` routing (WST:512–513) serves only external callers of the public `WebSocketTransport.send(_:to:)`, and already starts at the join end's commit today (TA:2898).
  - So no in-repo send is join-ordered against the mapping. The pinned row is the public API's: a `.player` send enqueued after the mapping element reaches the session, and one before it is dropped as today.
- **A direct `performJoin` with no connection generation** (P2, P4) reads one in the `ledger` prepare, before its deciding round, through a new `Transport` requirement that joins the protocol the way `isLiveConnection` does (Transport.swift:100–108). It is `nonisolated func liveConnection(of sessionID:) -> LiveConnection`, where `LiveConnection` is `.unknown`, `.none` or `.live(generation)`, and the default answers `.unknown`. WebSocketTransport answers from its ledger, under the same lock (WST:255, 774–775). Only WebSocketTransport keeps a ledger (P4): every test transport keeps the default.
  - **`.unknown`** (no ledger): today's direct join. No generation is captured; the mapping element carries `nil`, and maps whatever connection is live when the writer reaches it, as `mapSession` does today with nil (WST:717–719).
  - **`.none`** (the ledger says no live connection): refused at the decision, as today's ended direct start is (TA:3139–3141). No keeper join, no mapping element.
  - **`.live(g)`:** `g` goes to the mapping element. After a same-ID reconnect, `registerSession`'s compare refuses the new connection, and the old connection's disconnect arrives as its own input. Keeping today's map before the commit would instead map the NEW connection, because a nil generation binds whatever is live at the call.
  - **Rows:**
    - **J1:** on a ledgerless test transport, a direct join joins and maps, as on main.
    - **J2:** with a ledger that answers `.none`, the join is refused, with no `OnJoin` and no element.
    - **J9, a lost advance answers through the model (an answered entry, no credit):** an ender off the actor ends the attempt between the decision and the command (a hold at the hand-off, then the router's expiry). Then: one `.joinAnswered(.staleRefused)` entry; the caller is answered once; the start's model record is gone; `staleJoinAttemptsRefused` is 1; no `OnJoin`; no element. Mutant: drop the loss entry → the caller hangs and the started record stays (red, caught by the row's bound).
    - **J3:** with `.live(g)` and a same-ID reconnect before the writer reaches the element, the new connection is not mapped, and the old one's disconnect runs.
    - Mutant: treat `.unknown` as `.none` → J1 red.
- **From Code-1's PR 3 prep (H1–H8):**
  - **H1, `isEnded`:** this is `JoinAttemptEnd`'s lock state, written off the actor, so a pure validate can't read it.
    - The `ledger` prepare's worker reads it synchronously beside the ledger, and its value becomes `StartReads { connection: LiveConnection, attemptEnded: Bool }`. The validate refuses an ended attempt early, as today.
    - An attempt that ends after the read is the command's lost advance (J9).
  - **H2, `memberJoinAttempts`** (TA:246): the start checks read it (`staleJoinAttempt`) and the start writes it, so PR 1 moves it, and it joins §1's list.
    - Under (C) the apply writes it BEFORE the command's advance, so the start's record keeps the value it replaced.
    - The `.joinAnswered(.staleRefused)` step restores that value if the field still holds this attempt's.
    - J9 gains: after a lost advance, `memberJoinAttempts[session]` is the earlier value. Mutant: skip the restore → a later start of the older attempt is refused as stale (red).
  - **H3/H4, the refusal's reason:** today the act writes `refusedByCheck`/`refusal` into the host's `pendingJoinStarts`, and `admitJoin` reads them. A refused validate has no apply, so the verdict carries the reason: `FlowVerdict.refuse(any Error)` (Flow.swift:169–171) with a `JoinStartRefusal` error naming it.
    - `admitJoin`, the `sendAndWait` caller, updates the counters (`staleJoinAttemptsRefused` for a refusal at the check, `joinStartsUnmapped`) and logs #1469's warning.
    - Row J11: each refusal reason reaches `admitJoin` as its `JoinStartRefusal` case itself, not a wrapper, and its counter moves once. Settled at main, so no engine change: a refusing validate → `refuse` → `exit(record, id, .failure(refusal))` (Flow.swift:3114–3119) → the definition's `onFailure` → `.failed(error)` reaches the caller as `.failure(error)` (Flow.swift:3182). The condition, pinned by J11: joinStart's `onFailure` forwards the error unchanged (today's `.onFailure { _, _, error in .failed(error) }`). Mutant: wrap the error in `onFailure` → J11 red.
  - **H5, a record with no handle:** after a lost advance, the start's record sits without a `KeeperJoinHandle` until `.joinAnswered`. Both readers of the handle (TA:1632, 2540) use `handle?.cancel()`, which is safe. Row J12: a disconnect and a teardown in that gap cancel nothing and settle once.
  - **H6, #1692** (#1665 cut 1): #1692 lands first. PR 3 then moves its hold points into `.startJoin`'s task.
  - **H7, test seams:** tests on `.joinStartEntry`, `.joinMapRequested` and `.joinMapAnswered` move to two new hold points: one at the adapter's `runOwed` hand-off (before `.startJoin` runs), and one in the writer before the mapping element.
  - **H8, a teardown:** the win's task can outlive the adapter's teardown. J7 names that case: the task's `joinAnswered` entry, made after the teardown, finds no record and settles nothing twice.
- **From the #1665/#1666 survey (#546 design inputs D4, D5, D7; here DI-4, DI-5, DI-7, since D1–D13 name PR 4's rows):**
  - **DI-4, the answer counted on both arms.** #1665 A's continuous ownership and #1666's red-first rows are PR 3's acceptance criteria for BOTH `.startJoin` task arms, the win and the loss: the join answer is counted from the command's launch to its `joinAnswered` entry, with no window where neither core nor anyone counts it (#1666's transit today: TA:3255–3265, KeeperJoinFlow.swift:298–320, LandKeeper.swift:1642–1659; lines at #1693's `9e41c40ef`). #1666 is not closed on the answered entry alone: its rows must go red first on the base and green on PR 3.
  - **DI-5, `startedUnanswered` is no at-rest proof.** It counts start records, and a disconnect can remove the record before the answer arrives (TA:3181–3297, AM:608–615). So the answer in flight has its own count: the `.startJoin` task holds a #1692 host-work identity from its launch until its `joinAnswered` entry returns (as K7 does for the leave), and `settle()` waits on it. Row J13: a disconnect removes the start's record while its answer is held in flight; `settle()` doesn't return until the answer's entry has run. Mutant: release the identity when the record is removed → `settle()` returns early (red).
  - **DI-7, the rejected answer.** `runJoinAnswerOwed`'s mapping branch has a rejected-answer case (TA:3608–3630). When the FIFO writer's mapping element replaces that branch, PR 3 states what the case does today and keeps it; row J14 pins it on the new shape.
  - **Expected fallout (an implicit-order sweep):** rows that read "mapped" right after the join returns must wait for the writer to reach the mapping element (the FIFO row's seam). PR 3 lists every such row it changes.
- **A mapping that fails after the commit** (`registerSession` writes nothing): nothing join-specific is undone. The connection's removal is the ordinary disconnect input.
- **Window contracts after the commit:** 0. The attempt fences (#548) and one-attempt-per-session stay start checks.
- **Pin:** `== 4`.

### disconnect (PR 4)
- **Today** (F:250–272):
  - `detach` is a pre-commit interimAct: `disconnectDetach`, synchronous adapter state, including the sync-lag and actions ends (TA:1568–1586);
  - `keeperLeave` commits (F:261), and its worker awaits the keeper port (TA:1676);
  - then an interimAct runs `disconnectClear` (TA:1701): G6's re-read of membership and the last-session clear;
  - both lanes are held across the leave (F:271).
- **(C), with the lanes held as model state** (P3 arm 2):
  - The deciding round is `detach`, which BECOMES the definition's commit link (today a plain `.prepare`, with `keeperLeave` committing, F:252–264): a validate/apply with `commits:`, whose apply is over the model and owes `.keeperLeave`. PR 4 deletes the `keeperLeave` link; the keeper's leave runs in `.keeperLeave`'s task.
  - Its apply moves its session and land lanes' ownership to a "leaving" owner keyed by the leave's ticket: `MembershipLane.owner` (M:120), which the engine today releases at the instance's exit (AM:675 → `releaseMembershipLane`, M:239).
  - **The session's own ends (S2, P4).** Today `endSessionOwnState` (TA:1568–1586) runs the inbound, lag and actions ends synchronously in `detach`, before the keeper leave starts.
    - The inbound end (`endInboundQueue`, AdapterMachine+Inbound.swift:141) and the lag end (`lag.removeValue`, AdapterMachine+Lag.swift:92–93) are model-only, so they run in the deciding round's apply, at the same point as today. After them no new action of the session can be made: its inbound queue and its generation are gone.
    - The actions end retires an awaiting action by ending its key (`turn.end(.action(id))`, AdapterMachine+Actions.swift:87–104). A flow apply has the model and the frame, but no `Turn` (FlowBuilder.swift:313–509).
    - So the apply marks the session's actions `connectionEnded` (model). The deciding round owes the handle cancel, `.discardHeld` and `.keeperLeave(plan, ticket)`.
  - **`.keeperLeave(plan, ticket)`** launches one task, which does three things in order:
    1. `await adapter.disconnectEnds(ticket)`: an adapter-isolated function making an answered entry, `.retireSessionActions(ticket)`, on the own core. That step retires the session's awaiting actions (`turn.end(.action(id))`), or does nothing on a stale ticket.
    2. The keeper port's leave, wrapped so that it never throws: a keeper failure, a land drain (`landClosed`) and the task's cancellation all become a `LeaveOutcome`.
    3. `await adapter.leaveCompleted(ticket, outcome)`, which makes an answered entry, `.leaveCompleted(ticket, outcome)`, on the own core.
  - The keeper's `OnLeave` starts only after the actions end, as on main: the task runs 1 before 2. The cost is one hop to the adapter before the leave.
  - **A wider window, the same behaviour.** An AWAITING action's key now stays live from the decision until step 1, not only until the end of `detach`. The keeper can run the action's job in that window. On main it could too: a job already handed to the keeper runs whatever the key does. Its answer still can't reach the session, because the apply marked it `connectionEnded` and the session's generation is gone. D10 and D11 pin it.
  - **The C8 declaration of `.keeperLeave`** lists its task's awaits in order: (1) the adapter entry `disconnectEnds`, (2) the keeper port's leave, (3) the adapter entry `leaveCompleted`. `.requestLagSync`'s lists one, the adapter entry `runLagSync`. Every command's declaration lists its task's awaits the same way; 0b adds a lint for command tasks (astra's 0b plan).
  - **No mail credits (S4).** Both completions come back as answered entries from the task, a fresh entry on the adapter after the hand-off (0a C5), not as mail.
    - An answered entry steps at once; no mailbox capacity or `mailCreditLimit` bounds it, so it can't be refused. The credit path was the only refusable part: `reserveMail()` returns nil once `mailCreditLimit` (1024, shared with join attempts; TA:1185–1193, TurnActor:180–190) credits are outstanding.
    - Review's three options all keep a bounded resource on a path that must not refuse:
      - sizing the limit needs a bound on live sessions, which the adapter doesn't have;
      - a credit wait at the lane needs a credit-freed wake, and holds the lane on an unrelated resource;
      - taking the leave's credit in the mail step still refuses there.
    - The answered-entry path holds none, and it is the path `runLagSync` (§2, lagSync) and today's worker acts already use.
  - The flow ends at the commit.
  - The `.leaveCompleted` entry's own step:
    - logs the failure;
    - re-reads membership (G6) and owes the last-session clears;
    - releases the leaving owner and hands the lanes on (`drainLanes`, M:265).
  - A rejoin's chain waits at its lane gate before its validate. That is a pre-decision wait, legal under rule 6.
- **P3** (main plus a probe-only prototype; 2 runs, identical):

| Rejoin during the held leave | Arm 0: main | Arm 1: (C), lanes released at the flow's exit | Arm 2: (C), lanes held until `.leaveCompleted` |
|---|---|---|---|
| s2, another session, no takeover | `alreadyJoined`; log `OnJoin(s1)`, `OnLeave(s1)`; no member | same | same |
| s2, another session, takeover | the kick: `OnLeave(s1)`, `OnJoin(s2)`; member s2 | same | same |
| s1 reconnects (generation 2), with or without takeover | waits at its lane; `OnLeave(s1)`, `OnJoin(s1)`; member s1 | `alreadyJoined`; no member | same as main |

  - The lanes never ordered a rejoin from another session: a join start takes only its own session's lane (#546 B3-3d D1).
  - Arm 1 would change what land authors and clients see. Arm 2 keeps main's behaviour exactly, with no wait after the commit. Arm 2 is the shape.
- **The lane mechanism:**
  - `owner` becomes an enum: an item, or `leaving(ticket)`, instead of the prototype's sentinel ID.
  - The lost-handoff check and `pruneMembershipInstances` accept a leaving owner.
  - The adapter core's end (land failure, the adapter's teardown) clears every leaving owner in its end step, and the waiters' chains end there as today.
  - The membership epoch's teardown doesn't end disconnects (M:197), so a leaving owner outlives an epoch move and is released by its completion.
- **Rows:**
  - **D1, a same-ID reconnect during the leave:** `OnLeave(s1)` before `OnJoin(s1)`, and the player stays, a member on s1. P3's case as a permanent row, with and without takeover. Mutant: release the lanes at the flow's exit → red, `alreadyJoined`.
  - **D2, the leave task completes on every exit:** the task calls `leaveCompleted` on success, on a keeper failure (OnLeave throws), on a land drain (`landClosed`) and on a cancelled task (the wrapper turns each into an outcome). Each case releases the lane, so a queued same-ID reconnect then proceeds. Mutant: complete on success only (a throwing leave skips the call) → on the failure and cancel exits the lane is never released, and the reconnect's chain hangs at its gate, caught by the row's bound.
  - **D3:** a rejoin from another session during the leave behaves as on main (P3's first two rows).
  - **D4:** G6's re-read in `.leaveCompleted`'s turn keeps the player's state when another session of the player joined meanwhile.
  - **D5:** a stale `.leaveCompleted` (another ticket) releases nothing.
  - **D12 (K8):** a `.leaveCompleted` that arrives after the adapter's teardown owes no last-session clears and releases nothing (the teardown cleared the leaving owners).
- **From Code-1's PR 4 prep:**
  - **K1, who owns membership (settled in PR 1):** the model is the one copy. `MembershipCoordinator`'s state moves into the model, and its writers become model functions that steps call. `detach`'s apply writes the unbind (invalidate and unregister) itself.
    - #1069 r1's order (the unbind before the first core query, so a removal notice stepped from the mailbox finds the session unbound) holds by construction: the unbind and the rest of the decision are one step, and no query or mailbox take comes between them.
    - Readers outside the core (`EventSendingPipeline`, the outbound expansion) read the model through `core.read`, from outside any adapter step. PR 1's census lists each reader and its context.
    - The other choice (the coordinator stays the writer, and the unbind becomes a command) is rejected: it would put the unbind after the commit and break that order (PR C's M13).
  - **K2:** `droppedPlayerEvents` needs the player's version before the apply's invalidate. The apply records it in the `LeavePlan`, and the command logs it, so the log is kept.
  - **K3:** counters an apply produces (the inbound end's dropped count) go back in the plan, and the command adds them to the host counters.
  - **K4:** `inboundClosedSessions` joins PR 1's move list.
  - **K5:** `.disconnectBeforeDetach` goes with the worker. Its users (`KeeperOnlyLeaveRetire`, `TransportAdapterRegisterSession`) move to the hold at the `runOwed` hand-off, or to a hold before the leave task's first entry; PR 4 lists each.
  - **K6:** the `queued` lane link's hold is shared by every membership chain, so its census spans the join and flip-timeout suites, not only the disconnect's.
  - **K7:** the `.keeperLeave` task holds a #1692 host-work identity from its launch until the `.leaveCompleted` entry returns; otherwise `settle()` returns early. Row D13: `settle()` waits for a held leave.
  - **D6, the actions end before OnLeave:** an s1 action awaiting its slot when s1 disconnects has its key ended (its worker is cancelled, and the action never reaches the keeper) before the keeper's `OnLeave(s1)`. A hold at the keeper's leave entry reads the action's key, and finds it not live. Mutant: the task calls the keeper's leave before `disconnectEnds` → red (the key is live at `OnLeave`).
  - **D7, a disconnect with the mailbox and its credits exhausted still ends and leaves:** the test holds every mail credit (`reserveMail()` until it returns nil), and the mailbox is filled with ordinary mail; then s1 disconnects. It still gets `OnLeave(s1)`, the lanes are released, and a same-ID reconnect afterwards joins. Mutant: return `.leaveCompleted` as credited mail (the v6.1 shape) → the reservation fails, and the lanes are never released (red, the reconnect hangs at its gate).
- **DI-8 (#546 design input D8): PR 4 replaces only its own worker** (TA:1605–1698 at `9e41c40ef`). K7's host-work accounting for the leave task (row D13) is #1692-style work of its own: it lands as its own change before PR 4, as H6's #1692 does before PR 3, and PR 4 uses it.
- **Window contracts after the commit:** G6's re-read, now in the completion's turn, and the completion's ticket.
- **Pin:** `== 2`.

### lagSync (PR 5)
- **Today:** a trigger flow with no commit. The `sync` worker runs interimAct `syncTurnTicket`, then interimAct `syncTurnNow` (F:191–194), a synchronous nested keeper turn (TA:4727–4736).
- **No flow under (C):** the lag pass is a machine step, which owes with `turn.owe`; PR 5 deletes the `lagSync` definition, so there is no commit link to name.
- **(C), the task path (S3, P4).** The keeper has no nonisolated post for a sync request (only `requestEntryRelist`, LandKeeper.swift:459), and a new keeper mailbox API isn't needed.
  - The lag pass's step decides, as today (AM:411: `epoch == lagTimerEpoch` and none in flight). In the model it records `lagSyncRequested = epoch`, replacing the flow record's "in flight", and owes `.requestLagSync(epoch)`.
  - The command launches a task. The task awaits one adapter-isolated function, `runLagSync(epoch:)`, a fresh entry made after the hand-off (0a C5 allows launching such a task).
  - In ONE synchronous segment, with no await, `runLagSync`:
    1. makes an answered entry, `.claimLagSync(epoch)`, on the adapter core. Its step answers go only when `epoch == lagTimerEpoch` and `lagSyncRequested == epoch`, and clears the flag ONLY when `lagSyncRequested == epoch` (L-G6). Clearing it on every claim lost a sync: after a stop and restart (e → e+2), e's late claim would clear e+2's request, and e+2's claim would find it cleared.
    2. on go, runs the keeper's immediate sync turn: `keeperSyncTurnNow(reason: .lagTimer, ticket: nil)` with the adapter's attachment, which the keeper validates, as `requestSyncTurn` does (TA:4739–4741). The adapter and the keeper share an executor, which is how today's act reaches it (TA:4733–4736).
  - The ticket dance goes: claim and turn are in one segment, so no reattach can come between them.
  - An epoch change (`.lagTimerStart`, `.lagTimerStop`, `.endLagSyncs`; AM:418–431) clears `lagSyncRequested`.
- **Where L1's epoch check runs:** in `.claimLagSync`'s step, in the same segment as the keeper's turn.
- **Row L2 (L-G6):** stop and restart the lag timer while epoch e's task is held before its claim, then let e+2's pass request a sync. e's claim answers no-go and leaves `lagSyncRequested == e+2`, and e+2's claim runs exactly one keeper sync turn. Mutant: clear the flag on every claim → e+2's sync is lost (red).
- **From Code-1's PR 5 prep:**
  - **L-G1, a split decision:** today the host checks `keeper.hasPeriodicSync` and `lagSyncLive` after `.lagTick` answers. For the step to decide and owe, `hasPeriodicSync` becomes model state, written in the keeper's attach step (`keeperAttached`), and `lagSyncLive` is `lagSyncRequested`.
    - The pass's closes keep today's close-then-sync order: the step owes `.lagCloses(list)` and then `.requestLagSync(epoch)`, and `runOwed` walks them in order. The closes run before the sync's task is even launched.
    - Row L3 pins the order. Mutant: owe the sync first → a closing session is in the sync's recipients (red).
  - **L-G2:** `.lagTick`'s `ended` parameter goes.
  - **L-G3:** `keeperSyncTurnNow` gains its immediate path: `ticket: nil` under `assumeIsolated`, as `requestSyncTurn`'s call does.
  - **L-G4:** `hasBackgroundWork` and `.awaitIdle` count `lagSyncRequested` and the task, which holds a #1692 host-work identity from its launch until `runLagSync` returns.
  - **L-G5:** test seams. A hold before the claim replaces `beginBackgroundSyncForTesting` and `noteLagSyncDrain`; PR 5 lists each user it moves.
- **Row L1 (P-d):** one lag timer fire produces exactly one keeper sync turn, counted per fire; two fires produce two; an epoch end between the pass and the task's claim produces none (a hold before the claim, then `.lagTimerStop`). Mutant: skip the claim's epoch compare → red. Anchors: `TransportAdapterSyncLagTests` and the `.syncLagTimerSync` holds in `AdapterNestedEntryTests` (the hold moves to before the claim).
- **Pin:** `== 0`. ActFreezeLint is deleted in this PR.

## 3. Order and pins

- 0a, then 0b, then PR 1 to PR 5 as above.
- **ActFreezeLint** uses `==` in every PR: PR 1 keeps 6, then 6 → 5 (PR 2) → 4 (PR 3) → 2 (PR 4) → 0 (PR 5), deleted in PR 5.
- **The engine's apply owes ((b), §0)** lands before PR 2, in Code-2's flow-commit-owes PR: only a definition's commit link owes.
- **The pins are unaffected by which link commits.** ActFreezeLint counts worker-act sites, and LinkWorkerAwaitLint counts awaits in link workers, so their per-PR numbers above stand:
  - in PR 4, `detach`'s two entries and `keeperLeave`'s two go because both links lose their workers: `detach` becomes a worker-less commit link, and `keeperLeave` is deleted;
  - in PR 2 and PR 3, the `timeout` and `start` entries go with their links.
  - joinStart's new `ledger` prepare adds neither: its run makes no worker act (no `interimAct`) and no await, so it adds no ActFreezeLint site and no LinkWorkerAwaitLint entry. PR 3's numbers (4 and 8) stand. A row in PR 3 pins that the prepare's run has no await (the lint's fixture: an `await` added there is a finding).
- **#1686's LinkWorkerAwaitLint** interim list (`LinkWorkerAwaitLintTests.interim`; each entry already names its PR) moves with it, `==` per PR: 15 → 14 (PR 2: `timeout`'s act) → 8 (PR 3: `start`'s six) → 3 (PR 4: `detach`'s two, `keeperLeave`'s two, and `queued`'s hold) → 0 (PR 5: `sync`'s three).
  - The lane links stay under (C) as pre-decision waits. So the `queued` link's hold either goes (no test still needs it) or moves to the lint's sanctioned list as a pre-decision await; PR 4 decides, and says which.
- FlowLinkCallOutLint is extended: no effectful port call in a link body after a commit.
- Each PR carries the rows of §4 that its flow keeps.

## 4. Rows carried from the earlier B3-1c spec

The earlier spec, v5.2, was never committed. These are its rows that (C) keeps, restated with new names. Its rows on the map wait (an expiry at the join start's entry, a teardown between the commit and the map result, three expiry points around the launch, a held undo) are gone with the map wait. So are the map parts of its gone-start row.

| Row | Where | Check |
|---|---|---|
| K1 | 0b | A takeover's close (o1) precedes the replacement session's frames. Mutant: defer the close past the keeper step in a nested entry → red at the close-before-replacement check (the earlier probe: control green 3/3, mutant red 3/3, on PR B `7a820203e`, `SupersedeCloseOrderTests`) |
| K2 | 0b | o1's three paths, a duplicate retirement and a generation reuse: exactly one 4017 and one JOIN_DENIED in K1's fixture |
| K3 | 0b | The membership mark order (`ownEntryLeaves`) under a FIFO retire |
| K4 | PR 3 | Kick, rebind, the same step's sync, then a drain, cache and slot included, for two kicks in a row |
| J4 | PR 3 | The bound: with 1024 started records, a start is refused `queueFull` in its validate, with no command (r21). A refused or settled round wrote no record, so it holds nothing. A lost advance is J9 |
| J10 | PR 3 | The bound follows the records: 1024 starts, each disconnected before its keeper answer (the record removed by the disconnect), then a new start is accepted; their late answers find no record and change nothing. Mutant: decrement only in `.joinAnswered` → the new start is refused `queueFull` (red) |
| J5 | PR 3 | The keeper join starts inside the command's synchronous body. Mutant: launch it in a `Task` → a voided join starts (red) |
| J6 | PR 3 | Two direct joins of one session ID in sequence |
| J7 | PR 3 | A join outcome for a start that is gone settles everything once, including a start gone by the adapter's teardown while its win task runs (H8) |
| J8 | PR 3 | An old outcome after a fresh same-ID start resolves the old caller once and removes no handle of the new one |
| D8 | PR 4 | A disconnect after the sync sweep still clears the slot, the cache, the lane and the caller |
| D9 | PR 4 | A leave's result is applied once (`.leaveCompleted` with its ticket, D5's twin for a duplicate) |
| D10 | PR 4 | The action scope at the decision: a pending submission, plus an awaiting action whose result arrives before the physical cancel; the late result routes as stale |
| D11 | PR 4 | An s1 action submitted just before the disconnect, whose `.actionSubmitted(.pending)` arrives in the gap (a hold before step 1's entry), is retired in that step (`connectionEnded`, AdapterMachine+Actions.swift:59) and sends no answer. Mutant: drop that `connectionEnded` check → an answer escapes, or the key is live at `OnLeave` (red) |
| X1 | each PR | The pins (§3) and the FlowLinkCallOutLint extension (§3) |

A rejoin from another session during a held leave (the earlier spec's (b')) is D3.

## Pull requests

| Order | Change | Exit criterion |
|---|---|---|
| 0a | SwiftStateTurns owed commands (its own plan) | Its rows and mutants; the KeeperStepBench A/B on the measurement host |
| 0b | The adapter's `Owed`/`runOwed`: the mapping writer element and o1's close | K1–K3; the mapping element's FIFO row |
| 1 | The model move (after 0b; ActFreezeLint stays 6) | Both readers read one copy (§1); the reader census by context, M1′ and M2′; order-stable iterated fields under #1580's lint; auth's census and its case named; the expansion's `core.read` measured; the epochs stay distinct; `connectionGenerations`, `sessionTickets` and `endedSessions` move together; the outbound stamping reads the model; a release A/B against its pre-move parent (#621) |
| 2 | flipTimeout (after the engine's apply owes, (b)) | Pin 5; the timer row with #1673; the apply-owes row and its mutant |
| 3 | joinStart | Pin 4; the mapping element's row; J1–J14, K4; #1666's rows red first then green (DI-4) |
| 3→4 | #1665's reduced cut (DI-6) | What survives PR 3 of `runJoinAnswerOwed` (TA:3597–3697: the decision leaves, H1's refusal resume, the follow-up and closed cleanup, the sync to a replacement), `joinAnswerOwedInFlight` (AM:450–452) and the B-only idle waiter (TA:3690–3697, 3756–3759; about 50 test call sites) is cut before PR 4. `parkTestHold`'s fixture change (TA:3265–3272, 3712–3739; AdapterTestPort.swift:81–90) goes in PR 3 or just before it |
| 4 | disconnect (after K7's host-work accounting, DI-8) | Pin 2; D1–D13 |
| 5 | lagSync | Pin 0, the lint deleted; L1–L3 |

One PR per flow: each changes one flow's shape, and its pin moves by its own sites. PR 1 is its own because it needs a host A/B.

## Probes

- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P1-mapping-census.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P1-mapping-census.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P1-mapping-census.out): no non-test `.player` send reaches the transport; transport routing starts at the mapping's commit; the writer is one FIFO consumer. Source census at `a63677697`.
- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P2-direct-join-generation.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P2-direct-join-generation.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P2-direct-join-generation.out): the ledger is a lock-protected nonisolated read; a nil-generation `mapSession` maps whatever connection is live at the call. Source census at `a63677697`.
- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P3-disconnect-arms.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P3-disconnect-arms.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P3-disconnect-arms.out): three disconnect arms, run (debug, pinned image, 2 runs). Only the arm that releases the lanes at the flow's exit changes behaviour, by losing a same-ID reconnect. The model-held lane equals main.
- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P4-review-s1-s3-census.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P4-review-s1-s3-census.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P4-review-s1-s3-census.out): only WebSocketTransport keeps a connection ledger; a flow apply has no `Turn`; the lag and inbound ends are model-only, and the actions end ends keys; a mail step can end a key; the keeper has no nonisolated sync post, and the adapter's task path exists; the lag epoch is model state. Source census at `a63677697`.
Probes: none — rev 6.14 takes astra-2's #1665/#1666 survey (DI-4–DI-8; its line references, at `9e41c40ef`, are the survey's) and Code-1's PR 1 census (#546 issuecomment-7826691206, grep-based at `9e41c40ef`); the drop handler's run-time rule rests on `checkedQuery`/`query`/`acceptsEntry`'s branches, read at main `ccebdb6ed` (SwiftStateTurns/TurnActor.swift:132–167), and on `sendEventToTransport`'s declaration (SwiftStateTree/Runtime/LandKeeperTransport.swift:50) and its one forwarder (TransportAdapter+LandKeeperTransport.swift:9–13); rows O4–O6 pin the rule. Rev 6.13 writes Review's conditions into PR 1; the coordinator's fields are read at main (MembershipCoordinator.swift:39–56), and the reader census is PR 1's. Rev 6.12 takes Code-1's PR 4/5 inventories and Review's reading of the engine's refusal path (Flow.swift:3114–3119, 3182 at main) and of 0a's nested-send refusal (#1694). Rev 6.11 takes Code-1's PR 3 inventory and reads `FlowVerdict` (Flow.swift:169–171 at `9b0e2ca92`); J11 checks that the refusal reaches the caller. Rev 6.10 takes Code-1's PR 2 inventory and reads `runFlipTimeout` and the table's users at `9b0e2ca92` (TA:2070–2094, 5001), and `Ticket`'s `@PlainData` (Generations.swift:56–58). Rev 6.9 answers Code-1's PR 1 prep from the helpers' source at `9b0e2ca92` (TA+Outbound:56–166; the caller list by `git grep` at that commit, in the table); the per-caller classification is PR 1's census. Rev 6.8 moves the ledger read into a prepare's run from Review's reading of the validate's signature (FlowBuilder.swift:313–509, a pure function of the model, the frame and the resolved value). Rev 6.7 names each flow's commit link from the definitions at `a63677697` (TransportAdapter+Flows.swift:222, 252–264, 290; lagSync at 188 has none). Rev 6.6 ties the bound to the start's record, from Review's reading of the record's removers (`failInTurnJoin(removeRecord: true)`, TA:1577 → TA:2208 at `a63677697`). Rev 6.5 takes Review's probed must-fix (the `FlowValue` and `MailCredit` types and the retaining credit, at the cited lines); no new probe. Rev 6.4 moves PR 3's start into one command and adds J9, from Review's ruling on 0b and today's lost-advance path (TA:3190–3195, read at `1a9e8634e`). Rev 6.3 is text and one row: the `connectionEnded` check D11 rests on is read at `a63677697` (AdapterMachine+Actions.swift:52–59). Rev 6.2 added no probe: the owe-path choice rests on the engine facts Review cited (step links are `commits: false`; #1684), and S4's answer on `reserveMail`'s documented limit (TurnActor:180–190) and the adapter's `mailCreditLimit` (TA:1185–1193), both read in P4's census commit.
- P-d is a row (L1), not a probe: the lag sync's count per fire is pinned on the new shape in PR 5.

## Rev 6.1 (Review's plan GO on v6, S1–S3 and a nit; astra's PR 1 read)

| Point | Change |
|---|---|
| S1 | `liveConnection(of:)` joins `Transport` with an `.unknown` default; `.unknown` keeps today's direct join; `.none` refuses; rows J1–J3 |
| S2 | The inbound and lag ends stay in the deciding round (model-only); the actions end, which ends keys, steps in a credited mail to the own core, whose step owes the leave; row D6 (v6.2: a query from the leave task instead, before the leave) |
| S3 | The task path, with no new keeper API; `.claimLagSync` checks the epoch in the keeper turn's segment; L1 gains its mutant |
| Nit | LinkWorkerAwaitLint's interim list, 15 → 14 → 8 → 3 → 0, beside ActFreezeLint's pins |
| astra Q1 | §1: per-player sync state doesn't move; the flows' post-commit writes move flow by flow |
| astra Q2 | §1: "both readers" defined, one copy, no writable mirror |
| Helpers | §0: hidden entries in today's helpers are split per PR; 0b owes writer elements only |
| PR 1 | After 0b, ActFreezeLint at 6, its own release A/B; astra's touch points in §1 and the PR table |

## Rev 6.2 (Review's plan GO on v6.1; the owe path; S4)

| Point | Change |
|---|---|
| Owe path | (b): an `owes` result on an apply round only, staged at the commit point; a refused-after-apply row and its mutant; (a) dropped (step links are `commits: false`; #1684) |
| S4 | No credits on the disconnect: the leave task's two returns (`disconnectEnds`, `leaveCompleted`) are answered entries on the adapter, never refused; row D7 (mailbox and credits exhausted) with the credited-mail mutant |
| D2, D6 | Reworded for the task's answered entries: completion on every exit through a non-throwing wrapper; the actions end before the port call |
| Self-contained | o1 defined in §0; the earlier spec's kept rows restated as K1–K4, J4–J8, D8–D10, X1 (§4); nothing depends on an unpublished spec |

## Rev 6.3 (Review's plan GO on v6.2; text)

| Point | Change |
|---|---|
| Naming | `disconnectEnds`, `leaveCompleted` and `claimLagSync` are answered entries (an input stepped with an answer, through the core's `query`), not queries; defined in §0 |
| D11 | An action whose pending submission arrives between the decision and step 1 is retired there and sends no answer; mutant on Actions:59's `connectionEnded` check |
| Window | The note on an awaiting action's key staying live until step 1: a wider window, the same behaviour |
| C8 | Each command's declaration lists its task's awaits in order; 0b's lint for command tasks |

## Rev 6.4 (Review on 0b rev 0.1; PR 3's start)

| Point | Change |
|---|---|
| One command | `.startJoin(startKey, mapping)`: advance first; on a win, `makeJoin`, then the mapping element; both or neither, with no engine commit gate |
| The loss | A lost advance posts `.joinAnswered(attempt, .staleRefused)` on the start's own credit; the model's step clears the record and answers the caller; `staleJoinAttemptsRefused` moves there; row J9 with the drop-the-post mutant |
| The credit | Reserved in a pre-decision `prepare` link, carried as its value, released by the engine if the round refuses or settles; J4 restated |

## Rev 6.5 (Review's must-fix on v6.4)

| Point | Change |
|---|---|
| No join credit | A credit can't be a flow value (a class, which retains its actor), and a host slot reserved before the decision leaks on refused rounds. The bound becomes the model's `startedUnanswered` (validate refuses `queueFull` at 1024, keeping r21) |
| Returns | `.startJoin`'s loss and its win's outcome both return through the answered entry `joinAnswered`, from one task; PR 3 converts today's credited `awaitJoinAnswer` (TA:3290); C8 lists the awaits |
| Rows | J4 restated for the model bound; J9's mutant drops the loss entry; D7's fixture holds the credits directly |

## Rev 6.6 (Review's plan GO on v6.5; J4)

| Point | Change |
|---|---|
| The bound | `startedUnanswered` follows the start's record: +1 where the record is written, −1 exactly once where it is removed, every removal through one helper; a stale `.joinAnswered` decrements nothing |
| Rows | J4 restated; new J10 (1024 starts disconnected before their answers, then a start is accepted) with the decrement-only-in-`.joinAnswered` mutant |

## Rev 6.7 (Code-2's flow-commit-owes plan: only the commit link owes)

| Point | Change |
|---|---|
| Commit link | §0's table names, per flow, the commit link whose apply owes: flipTimeout and joinStart keep `run`; disconnect's `detach` becomes the commit link and PR 4 deletes `keeperLeave`; lagSync has no flow |
| §2 | Each flow's deciding round is named as its definition's commit link |
| Pins | Unaffected: they count worker sites and link-worker awaits, which go with the deleted or worker-less links as already listed |

## Rev 6.8 (Review's GO on v6.7, a should)

| Point | Change |
|---|---|
| Ledger read | joinStart reads the connection ledger in a new `.prepare("ledger")` before `run`, whose worker makes no await and no act; `run`'s validate reads the plain `LiveConnection` from its resolved value, so a replay sees it; J3 covers a change after the read |
| Pins | Unchanged (6 → 5 → 4 → 2 → 0; 15 → 14 → 8 → 3 → 0): the prepare makes no act and no await; a PR 3 row pins that |

## Rev 6.9 (Code-1's PR 1 prep)

| Point | Change |
|---|---|
| Q1 | The outbound helpers' writes to moved fields split into machine functions plus a host part; a caller reaches the model part by its context (answered entry, in-segment query or nested entry, never from a command); the caller list at `9b0e2ca92`; rows O1–O3; the census is a PR 1 deliverable |
| Q2 | `JoiningSession` splits: the model keeps `playerID`, the slot, the ticket and `inTurn`; the held events and the deferred inbound stay host-side, keyed by session and ticket, and are cleared by commands |
| Q3 | No merged key: the `UInt64` start key names a start; `joinAttempts`' `SessionID` key names a session's current attempt |
| Nits | Review's v6.8 nits (the ledger prepare's worker; `isLiveConnection`'s `Bool?` mapped) |

## Rev 6.10 (Code-1's PR 2 prep)

| Point | Change |
|---|---|
| G2 | `pendingFlipTimeouts` and its key counter are deleted in PR 2, not moved in PR 1; the ticket rides on `MembershipItem`; the test count reads the engine's instances |
| G1 | `JoinWaiter.resolve` splits a host-only `settle`; the flip timeout's command calls it (no cancel needed, since the timer fired); other callers keep the cancel until their PRs; the C5 mutant |
| G3 | `logAfterCommit`'s `commitLogs` append is in the command's C8 declaration |
| G4, E1–E7 | The timer's task hop stays before the decision; validate, apply and the one command `.flipTimedOut` are listed |

## Rev 6.11 (Code-1's PR 3 prep)

| Point | Change |
|---|---|
| H1 | `isEnded` rides in the `ledger` prepare's value (`StartReads`); the early refusal stays; a later end is J9 |
| H2 | `memberJoinAttempts` moves in PR 1; the start's record keeps the replaced value; a lost advance restores it; J9 gains the check and a mutant |
| H3/H4 | The refusal's reason rides on `FlowVerdict.refuse` as `JoinStartRefusal`; `admitJoin` updates the counters and logs the warning; J11 |
| H5 | A record with no handle in the loss gap; J12 |
| H6–H8 | #1692 first; two new hold points; J7 names the teardown case |
| Fallout | The implicit-order sweep for rows that read "mapped" at once |

## Rev 6.12 (Code-1's PR 4 and PR 5 prep; Review on v6.9–6.11)

| Point | Change |
|---|---|
| L-G6 (a bug) | The lag claim clears `lagSyncRequested` only when it equals the claim's epoch; row L2 with the clear-always mutant |
| L-G1–G5 | `hasPeriodicSync` becomes model state; the closes are owed before the sync (row L3); `.lagTick`'s `ended` goes; the nil-ticket path; background-work identity; seams |
| K1 | Membership: the model is the one copy; `detach`'s apply unbinds; #1069 r1's order holds by construction; the coordinator-as-writer option rejected |
| K2–K8 | The version in `LeavePlan`; counters in the plan; `inboundClosedSessions` moves; seams for `.disconnectBeforeDetach`; the `queued` census spans suites; the leave task's #1692 identity (D13); a late completion after a teardown (D12) |
| Review (1) | Class (2) callers use a nested query form, never `checkedSend`; O2 uses the query, with a send mutant |
| Review (2) | J11 pins that joinStart's `onFailure` forwards the `JoinStartRefusal` unchanged; no engine change |

## Rev 6.13 (Review's conditions on K1)

| Point | Change |
|---|---|
| Readers | PR 1's census classes each reader of moved state by context (in a step: machine function; between steps: `core.read`; off the actor: none); the sync phase's calls are classed per call; row M1′ |
| Acts | An interim act writes moved fields through an answered entry on its own core; each act's writes are listed; row M2′ |
| Order | Iterated model fields become order-stable (`SortedMap`); membership joins #1580's lint scope; the coordinator's maps named |
| Auth | `AuthenticatedInfo` stays host-side unless a decision reads it; otherwise an additive `PlainData` conformance, Main's approval |
| Perf | The expansion's `core.read` per targeted frame is a named point in PR 1's release A/B |

## Rev 6.14 (#546's design inputs: Code-1's PR 1 census, D1–D3; astra-2's #1665/#1666 survey, D4–D8)

The issue's D1–D8 are DI-1–DI-8 here: the spec's D1–D13 are PR 4's rows.


| Point | Change |
|---|---|
| DI-1 | Class (1) covers host code on the adapter's actor that no adapter entry encloses, not only another actor: the adapter's own effect worker after its hop back (`.inboundDispatch` → `dispatchDrainedInbound` → `dispatchInbound`, TA:4055) is class (1), not `runOwed` |
| DI-2 | The public `sendEvent` (TA:4292) has no production caller. Recommended: keep it as class (1) in B3-1c (row O5); removing it and `sendEventToTransport` is a public-API change for the maintainer, its own change after B3-1c |
| DI-3 | `writeElement`'s drop handler runs under (1) and (2): one `checkedQuery(.writersDropped)`, whose branches pick at run time (in segment: joins it; nested: nested entry; otherwise: answered entry); a nil (refused nested entry) falls back to a task's answered entry. Rows O4–O6 |
| DI-4 | PR 3's acceptance: the join answer counted from `.startJoin`'s launch to its `joinAnswered` entry on both arms (#1665 A, #1666 red first); #1666 not closed on the answered entry alone |
| DI-5 | The answer in flight gets its own count (a #1692 identity held by the `.startJoin` task), since a disconnect can remove the record first; row J13 |
| DI-6 | #1665's reduced cut between PR 3 and PR 4 (what survives of `runJoinAnswerOwed`, `joinAnswerOwedInFlight`, the B-only idle waiter); `parkTestHold`'s change in or just before PR 3 |
| DI-7 | The mapping branch's rejected-answer case kept on the writer's shape; row J14 |
| DI-8 | PR 4 replaces only its own worker; K7's accounting is its own change before PR 4 |
| Census | The site columns of the class table take the census's result: no (3) or (4) |
