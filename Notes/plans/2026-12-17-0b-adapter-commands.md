# B3-1c 0b — adapter commands for two writer elements

Open, revision 0.1. Design dependencies are `2026-12-17-owed-commands-runowed.md` rev 0.5 at `c5c814b5d` (0a) and `2026-12-17-b3-1c-commands-spec-v6.md` rev 6.2 at `a1f7f03a9` (§0, §2 and the PR table). Source anchors and probes use main `1a9e8634e`. PR B `9493d490a` supplies the checked entry API before 0a. Recheck anchors after both land.

Paths below are relative to `Sources/SwiftStateTreeTransport`. TA is `TransportAdapter.swift`, AM is `AdapterMachine.swift`, OW is `OutboundWriter.swift`, WST is `WebSocketTransport.swift`. The two decisions for §2 are visibility **after the writer processes the marker** and **both gates before either command commits**.

## Pull requests

One implementation PR after 0a. Add the adapter hook, migrate the supersede close and exercise the mapping element with a test-only deciding entry. Keep production joinStart on its existing provisional owner until PR 3 replaces that path as a unit. PR 1 owns the state move. Keep the six interim acts and the 4018 host removal path intact. No new flow API in 0b.

## Entry contract

`AdapterMachine.Owed` is a plain, sendable enum. Carry either `registerMapping(session, player, generation: UInt64?)` or `supersedeClose(session, generation: UInt64?, denial: Data?)`. Data already conforms in `Sources/SwiftStateTurns/PlainData.swift:95`. Keep waiters, transports, closures, tasks, attempt objects and credits on the host. Stage in decision order after all guards. Plain steps have no rollback. Flow owes only survive successful commit (0a:33–46).

`TransportAdapter.runOwed` walks the taken list once in order. Its complete synchronous helper list is the following.

| Command | Host work | Later work |
| --- | --- | --- |
| registerMapping | OW.enqueueMapping under the writer lock, update counters and yield one marker | The consumer awaits one registration |
| supersedeClose | Construct the stamped element, call OW.enqueue or OW.enqueueClose with the fixed refusal policy below, record enqueue diagnostics | The consumer sends and closes, or the refusal worker closes without a frame |

These paths touch the nonisolated writer queue and counters. Neither may reach a core. TA:4664–4696 wraps sends, queries and reads. Even refusal can reach the keeper. Forbid `coreSend`, `lagQuery`, `lagRead`, `send`, `query`, `receiveAndQuery`, synchronous keeper calls and adapter callbacks in the hook. C5 also covers a drain with no top binding. An independent result uses a nonisolated post, with any required credit reserved by the decision.

**C8.** Direct handoff follows output flush, replies and worker launch. With deferred delivery (nested, backlog, drain or batch rerun) the handoff precedes publication. Only o1 uses that precedence. The mapping producer must have no output touching the writer or transport mapping. Same-executor actor work waits for return. A consumer, outside caller or already launched worker may observe or enqueue first. Assert actual FIFO insertion and consumption order, never global ordering of tasks or arrival on different connections.

**Refusal.** Nested submit/send cannot owe (0a H3). Keep the DEBUG assertion, count and drop the refused list, and implement `refusedOwed` by calling `closeAndNoteOutsideTurn` once with the lost-decision failure. TA:7133–7136 closes the first-failure gate and calls nonisolated `notePendingFailure`. P2 follows the note credit, ordinary post and pre-start note. The wake runs in another job. Exclude `submitNotedFailure` (TA:7141–7144). In a release test force nested submit with one owed element, a full ordinary mailbox and an unclaimed note credit. Assert one refusal, closed gate, no writer item and failure on the keeper's next check. In DEBUG exercise 0a's trap separately.

## o1 — one checked cleanup entry

An entry here steps an input with an answer (PR B API `checkedQuery`). One outer-operations row for #1625. Keeper kick → `TransportAdapter+LandKeeperTransport.swift:36–43` → TA:2591–2607 → TA:2337–2349 → the supersede branch of TA:2465–2517 → one checked adapter entry per retired session. Admission's sorted supersedes (`TransportAdapter+LandKeeperTransport.swift:22–29`, TA:1888–1896,2323–2337) share that branch. Keep the clear sink and keeper step depth. No sibling receive. An accepted nested checked entry hands off before returning to the keeper, even if the outer step subsequently settles (0a H4). Require a distinct adapter entry here. An already in-segment entry would share the enclosing handoff (PR B `Sources/SwiftStateTurns/TurnActor.swift:132–137`).

1. **Host prefix on the shared executor.** Validate player and admitted entry generation. Before destructive work check the adapter recursion guard and PR B's `acceptsEntry(in:)` (TurnActor.swift:141–166). Refusal aborts the operation through the existing failure path with no take or enqueue. Keep the prefix synchronous with no intervening entry. The checked entry still checks admission. Treat any unexpected second refusal after consumption as a lost decision and close and note failure. Never retry by ID.
2. Capture TA:2548's connection generation before invalidation. Take the router obligation once by object identity (TA:2027,2471–2478), even with a resolved waiter. Copy its prebuilt JOIN_DENIED if present. Count held and stamped queued targeted events while membership matches, discard deferred inbound, remove joining state and record a pending waiter's failure once (TA:2208–2225,5696,5716). Split waiter resolution at TA:752–762. Detach the timer arm, result and continuation without the current pre-unbind `coreSend(.cancelFlipTimeout)`. Save the notification for after cleanup.
3. Unbind, unregister and end session tickets before mailbox intake (TA:2482–2488). Remove the old generation and member attempt and mark ended before handing off. Immutable bytes bypass the ordinary ended-session filter. Pass only session, generation, bytes and optional arm to the checked entry. Host tables stay isolated through this prefix until PR 1.
4. **One AM.answer case** with the current turn (AM:566). End the live flip timer if armed (AM:439–440). Inline the three operations from TA:690–693,2488–2491 in order. Retain the dropped count from `endInboundQueue` (`AdapterMachine+Inbound.swift:141–143`), remove the lag entry (`AdapterMachine+Lag.swift:92–94`), call `endActions(session, &turn)` (`AdapterMachine+Actions.swift:97–104`). Stage `turn.owe(.supersedeClose(...))` last and return the count. P1 extracts these primitives. No deferred end by session ID can hit a replacement.
5. **After return**, add the drop count, complete the saved waiter and update the caller's counters and caches. Preserve the player slot and return clear drafts in the sink. TA:5567–5580 without a sink can re-enter the keeper. `JoinTimeout.swift:289–296` invokes the router callback inline. `LandRouter.swift:1255–1256,1606–1624,1663–1666` schedules the later flip result, forgets the waiter and leaves the supersede answer with the close. Keep all this outside the hook.

**Writer policy.** Queue one text SessionFrame with ClosingSession(.superseded, 4017) as a single element, or one close-only element when denial is absent. Preserve DEBUG input and accepted-close tracking. Avoid `TransportAdapter+Outbound.swift:37–58,68–111,132–161`. Those paths filter ended sessions, change membership on ceiling or mark the attempt closed and alter undo. Use OW:240–293,302–316. Close-only bypasses the frame ceiling. On finished writer or frame ceiling the supersedeClose arm runs a predetermined fallback on that enqueue result. It launches only the captured close without a frame, with no second answer. Keep the synchronous in-flight increment and task tracking of TA:1790–1809. Put the actor-isolated Task literal directly in the arm. It starts after handoff, awaits the nonthrowing generation-scoped port once and finishes host-only bookkeeping synchronously on the inherited actor. Do not reuse the old pair of task literals with awaited callbacks. Any machine completion needed returns by post. No callback into the adapter on the enqueue stack.

OW:210–226 sends before requesting ordered close. WST:866–914,960–967,992–994 checks generation and handles the marker or bound. Disconnection (WST:639–668) later reaches `LandRouter.swift:381` or `TransportAdapter+Membership.swift:12–20` and TA:1544. Preserve ordinary disconnect processing.

## Mapping FIFO and the PR 3 boundary

**Visibility.** Interpret v6.2:89–93's after as after registration executes. A public `send(_:to: .player)` reads WST:512–516 independently of OW. Enqueue-time visibility would require serializing that API with the writer. The spec's P1 found no production transport-level player sender. `TransportAdapter+Outbound.swift:185–196` expands through adapter membership. Use the public transport API in the row (P3).

Give OW:67–74 an explicit marker payload. Empty frame enqueue succeeds without inserting (OW:244). Mirror OW:302–316 under the same lock. Count one pending element with zero bytes, zero frame elements and no sync pressure. Track close-only separately (OW:320–324 currently subtracts frame elements). Balance sent, idle, cancellation and finish (OW:112–137,221–227,388,425–443). Skip frame-send profiling for markers. Refusal after finish counts as droppedAfterFinish. Never report a processed mapping for a refused marker.

The single consumer awaits WST:704–707 before advancing. Its actor checks generation and commits the owner synchronously (WST:717–724,749–759). A stale registration writes nothing. Ordinary disconnect handles removal. No per-marker task, keeper call or join undo. For ledgerless transports preserve the optional generation and provide a test registration sink at consumption to observe J1. The existing production map is WebSocket-specific (`TransportAdapter+Flows.swift:303–310`). A transport without a mapping facility needs no synthetic WebSocket state.

**PR 3 gates.** Refine v6.2:83–89. Keep TA:3138–3180's attempt, membership, liveness and ended checks. With no accepted generation, use the v6.2:94–103 three-way ledger. Unknown carries nil. None refuses before either command. Live carries the observed generation. Recheck an accepted generation against the ledger. Use the following order.

1. Reserve answer mail in the deciding round through the host's nonisolated reservation (TA:3184, PR B:3185). Failure refuses before advancing. Keep the credit in host storage keyed by start identity.
2. After the last fallible validation, atomically advance an existing attempt to keeperStarted (TA:3192, PR B:3193, `JoinTimeout.swift:218–225`). A lost race drops the credit and commits neither command. A direct start without an attempt skips this transition. Place the transition at the irrevocable commit boundary. No possible settle or fail-stop may follow a successful advance before staging. Under v6.2:31–35 apply produces tentative owes. Keep advance out of speculative apply. Use a synchronous host commit gate after the final check and before releasing the pair. If the engine cannot provide that gate, PR 3 must add it before removing the worker. Test a refused final check for no advance, released reservation and zero commands.
3. Commit startKeeperJoin then registerMapping together. The first consumes the prepared host record and calls keeper.makeJoin. Its answer returns by identity-bearing credited post (TA:3214,3290–3297). Neither command rechecks or vetoes the other. P4 covers the decision matrix. Race expiry before advance and after winning it. The latter follows the existing void path.

Replace the provisional hold, interimAct and unregister together (`TransportAdapter+Flows.swift:285–321`, TA:3098). Keep TA:3320's answer entry and TA:3596–3665's leave, sync request, completion send and mailbox receive out of both writer commands.

## Command task await lint — 0b requirement

Coordinate with Code-2 on #1686 before implementing 0b. Extend `Tests/SwiftStateTurnsMacrosTests/LinkWorkerAwaitLintTests.swift` (reviewed at `aaab3e8a0`) in the same SwiftSyntax pass. Keep its worker checks. Add a visitor for each adapter `runOwed` switch arm and collect the ordered awaits of every Task body, including nested closures. Key by repository-relative source path and command case. Require explicit case attribution. Reject unclassified arms, opaque task factories, detached or nested tasks that escape accounting. Keep task creation visible at the arm. The pre-existing OW consumer is independent of command launches.

Use separate sanctioned and interim lists with exact equality (`==`) per key, including task boundaries, order, callee and multiplicity. Every exception needs a reason. Extra, absent and stale sites fail. Start 0b with no interim command awaits. Sanction only an entry into the adapter's own core whose step validates the command ticket, or the single port the command exists for wrapped so it cannot throw. Review the wrapper and ticket guard at each addition. A syntax match alone cannot establish those semantics. Keep decisions in turns.

| C8 declaration in TA.runOwed | Task awaits in order | Observers and state |
| --- | --- | --- |
| registerMapping | No task, no awaits | Shared queue and counters, then WST index. Public routing can read first. |
| supersedeClose | On refusal only, one `closeWithoutThrowing` transport call | Shared queue and counters, actor-owned tracking. A reconnect can precede the call, so carry the generation. |
| keeperLeave (PR 4 fixture, add to production list only with that arm) | `disconnectEnds(ticket)`, `leaveWithoutThrowing(plan)`, `leaveCompleted(ticket,outcome)` | Own entry checks the ticket and retires actions before the keeper can observe OnLeave. The final entry checks the ticket before releasing lanes. Cancellation, land close and failure become outcomes. No completion credit (v6.2:119–130). |

Require this ordered C8 list for every later command. Add SwiftSyntax fixture rows for zero awaits, the one-port fallback and the three-call disconnect sequence. Insert `await extra()` inside a sanctioned task and require a finding naming path and command. Duplicate a sanctioned call, swap the leave and first entry, move a task to another arm or file and delete a listed call. Each must fail. P5 exercises the comparison independently. Run the repository lint and its negative fixtures in the implementation PR.

## Acceptance rows and mutants

Use deterministic holds, entry tracing and writer drains. v6.2:193–195,214 names K1–K3 and FIFO. The checks below specify the fixtures for those rows.

| Row | Observation | Mutant that must fail |
| --- | --- | --- |
| K1 | Hold consumption and a pending removal through kick. With an armed waiter, held events and an outstanding action, observe one checked entry, all three cleanups and timer end before enqueue. One denial and 4017 precede the replacement flip. Release the router and old action after marker eviction. No second answer, 4018 or replacement damage. | Restore waiter send, delay action cleanup or enqueue past flip |
| K2 | Replay a duplicate retirement and require one 4017 and one denial in the K1 fixture. Repeat with resolved waiter and owed answer, then with obligation taken. Expect paired element then close-only respectively. Force ceiling and finish separately. Verify single targeted fallback, no frame retry, no close of a reused generation. | Use waiter result as ownership, split the element or re-read generation |
| K3 | Hold a FIFO retirement posted during own leave. Keep `ownEntryLeaves` marked through the retirement flush (TA:2424, PR B TA:3650–3667). On delivery the marked removal skips retirement, then afterDelivery removes the mark and transfers failed-session protection. Verify an unrelated generation still retires. | Remove the mark before delivery |
| FIFO | Hold consumer before marker on an unmapped session. Public send while queued misses. Process marker and hold before next element. Public send now reaches the session. Verify counters and idle across finish. | Bind at insertion, skip marker or run registration in a separate held task |
| J1, J2, J3 (PR 3) | Ledgerless joins and emits nil-generation mapping. Absent connection produces neither OnJoin nor marker. Same-ID reconnect rejects the captured old generation and processes its disconnect. | Collapse unknown into none or pass nil for live |

Cover J4 and J5 in PR 3 with the credit and attempt races above and a synchronous keeper start. Mutate by launching makeJoin in a task and let void win first.

Run both commands under direct and deferred delivery, including a draining domain with nil top. Assert zero synchronous core entries during each hook. Force checked refusal before prefix and verify untouched obligations. Compare with `SupersedeCloseOrderTests.swift` and #1625's S and X controls. Require Swift tests, E2E and pre-push checks on implementation.

## Probes

Static source checks plus executable Python models at the recorded base. They establish the existing operations and test the proposed ordering against mutants. The acceptance rows verify the integrated Swift implementation.

- [`Notes/plans/probes/2026-12-17-0b-adapter-commands/P1-cleanup.md`](probes/2026-12-17-0b-adapter-commands/P1-cleanup.md) · [output](probes/2026-12-17-0b-adapter-commands/P1-cleanup.out) — the waiter can send before unbind and one answer can express the three cleanups followed by the close.
- [`Notes/plans/probes/2026-12-17-0b-adapter-commands/P2-refusal.md`](probes/2026-12-17-0b-adapter-commands/P2-refusal.md) · [output](probes/2026-12-17-0b-adapter-commands/P2-refusal.out) — the gate and failure note post synchronously, with any awaited wake in a separate task.
- [`Notes/plans/probes/2026-12-17-0b-adapter-commands/P3-mapping.md`](probes/2026-12-17-0b-adapter-commands/P3-mapping.md) · [output](probes/2026-12-17-0b-adapter-commands/P3-mapping.out) — public routing reads the committed index and a stale generation rejects a replacement.
- [`Notes/plans/probes/2026-12-17-0b-adapter-commands/P4-start.md`](probes/2026-12-17-0b-adapter-commands/P4-start.md) · [output](probes/2026-12-17-0b-adapter-commands/P4-start.out) — the ledger, credit and advance matrix yields both commands or neither.
- [`Notes/plans/probes/2026-12-17-0b-adapter-commands/P5-command-awaits.md`](probes/2026-12-17-0b-adapter-commands/P5-command-awaits.md) · [output](probes/2026-12-17-0b-adapter-commands/P5-command-awaits.out) — exact command traces reject extra awaits, stale entries, wrong scope and reordered tasks.
