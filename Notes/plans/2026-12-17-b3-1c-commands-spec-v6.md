# B3-1c spec v6: every adapter flow's post-commit work becomes owed commands (#546)

Status: open · spec v6 (draft for Review) · design baseline `a63677697` (main). This plan changes documentation only.

Basis: the maintainer's decision on #546 (issuecomment-7802691241). Rule 6 (`Notes/design/handler-principles.md`) stays as written. Every adapter flow's post-commit work becomes owed commands run by the host, and their outcomes return as independent inputs. 0c and #1679 (0d) are parked. Review's adversarial read of the (C) shape is folded in. This supersedes spec v5.2's §3, which was never committed. §1's model move is unchanged.

Line references, at `a63677697`:
- F = `Sources/SwiftStateTreeTransport/TransportAdapter+Flows.swift`
- TA = `TransportAdapter.swift`
- WST = `WebSocketTransport.swift`
- OW = `OutboundWriter.swift`
- M = `AdapterMachine+Membership.swift`
- AM = `AdapterMachine.swift`

## 0. Core steps

- **0a:** `Notes/plans/2026-12-17-owed-commands-runowed.md` (branch `plan/0a-owed-commands`, rev 0.4; Review's GO with one wording fix, carried in rev 0.5). One core-owned owed list, and one `runOwed` hand-off at every entry's end. C5:
  - a command may `post` to its own core, including a credited post reserved in the deciding step, and may post to another member's mailbox (nonisolated, no entry; it steps at that member's next entry);
  - it may launch a task that submits after the hand-off;
  - it never enters a core of its domain: `send` is an entry, so no `send` either;
  - it never runs another member's turn.
- **0b:** the adapter's `Owed` and `runOwed`. Its first command kinds are:
  1. the mapping writer element, `.registerMapping` (§2, joinStart);
  2. o1's close, the JOIN_DENIED plus 4017 writer element: the apply decides it, the command only enqueues it, and it has one entry in #1625's outer-operations table.
  
  Each later kind ships with its PR, with its C8 declaration (0a H5): the host state it touches, whether that state is non-isolated, and which case-2 work could observe it first.
- **0c and 0d:** not needed by B3-1c.

## 1. The model move (PR 1)

- Decision state moves into the model: the membership set (a plain projection of `MembershipCoordinator`), `joinAttempts`, `joiningSessions`, `pendingFlipTimeouts`, `pendingJoinStarts` (a projection), `routerAnswerOwed` (a projection), `endedSessions`, `connectionGenerations` and `sessionTickets`.
- Non-plain values stay in host tables keyed by the unique local start key: callbacks, tasks, the `KeeperJoinHandle`, the `JoinAttemptEnd` object, mail credits.
- Per-player sync state stays on the actor and is touched only by owed commands: slots' host side, caches, `perPlayerTables`, `initialSyncing`, the sync stream, the pending events.
- A release A/B for the model move only (#621).

## 2. The four flows

### flipTimeout (PR 2)
- **Today:** #1673 arms the timeout as a core timer (`.armFlipTimeout`, `.flipTimer(arm)`). Its fire emits `.flipTimeoutDue`, whose `flush` starts the chain (`runFlipTimeout`, TA:2073). The chain is lane links, then `run` commits (F:222), then the `timeout` worker's interimAct runs `flipTimeoutAct` → `timeOutJoin` (TA:2094, 2190): re-check the admission ticket and the joining state, resolve the joinWaiter, clear held and deferred data, mark the join failed. Nothing external is awaited after the commit.
- **(C):** the lane links stay; they are a pre-decision wait. `run`'s round is the decision: it reads `pendingFlipTimeouts`, the ticket and the joining state (model, after PR 1), and owes the host effects: the waiter's resolution, plus the actor-side table clears. The `timeout` worker goes.
- **Needs an outcome first:** nothing.
- **Window contracts after the commit:** 0.
- **Pin:** ActFreezeLint `== 5`.

### joinStart (PR 3)
- **One deciding round.** No map task, no signal, no `.committing()`. It reads:
  - the start checks (unchanged);
  - the connection ledger, synchronously: `isLiveConnection` (WST:774) for the accepted generation, or for the generation captured below;
  - `isEnded`;
  - the credit.
- It owes, in order:
  1. `.startKeeperJoin(startKey)`: `reserveMail` (TA:3184), the atomic `advance(to: .keeperStarted)` (TA:3192), `keeper.makeJoin` (nonisolated, synchronous, LandKeeper.swift:1642). The keeper's outcome comes back as the credited `.joinAnswered` post with the attempt's identity (TA:1190): the existing pattern, not a flow wait.
  2. `.registerMapping(session, player, generation)`: **a writer element only.** It is a new `OutboundElement` case (OW:67) that the writer's single consumer task performs in FIFO order (OW:210–219), by calling the atomic `registerSession(_:for:connectionGeneration:)` (WST:704–706). WebSocketTransport is its own actor, so a synchronous command can't call it. The mapping becomes active when the writer reaches the element: after every element enqueued before it, and before every element enqueued after it.
- **Who reads the mapping** (P1): no non-test code sends `.player` to the transport.
  - The adapter expands `.player` through its own membership (TA+Outbound:185–195; TA:4508, 4549), and so does the event pipeline's `.player` target (Pipeline/EventSendingPipeline.swift:116 → TA:4549).
  - Transport-level `.player` routing (WST:512–513) serves only external callers of the public `WebSocketTransport.send(_:to:)`, and already starts at the join end's commit today (TA:2898).
  - So no in-repo send is join-ordered against the mapping. The pinned row is the public API's: a `.player` send enqueued after the mapping element reaches the session, and one before it is dropped as today.
- **A direct `performJoin` with no connection generation** (P2) captures one at its deciding round. That is a new nonisolated ledger read, `liveGeneration(of:)`, under the same lock as `isLiveConnection` (WST:255, 774–775). It is passed to `.registerMapping`.
  - Why not keep today's map-before-commit: with a nil generation, `mapSession` maps whatever connection is live at the call (WST:717–719), which after a same-ID reconnect is the NEW one. With the captured generation, `registerSession`'s compare refuses it, and the old connection's disconnect arrives as its own input.
  - A start with no live connection at its decision is refused, as today's ended direct start is (TA:3139–3141).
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
  - The deciding round is `detach` as an apply over the model. It moves its session and land lanes' ownership to a "leaving" owner keyed by the leave's ticket: `MembershipLane.owner` (M:120), which the engine today releases at the instance's exit (AM:675 → `releaseMembershipLane`, M:239).
  - It owes:
    - the handle cancel;
    - `.discardHeld`;
    - a post of the session-scope ends to its own core: the actions, inbound and lag ends, in that mail's turn (0a C5);
    - `.keeperLeave(plan, ticket)`: a task that awaits the keeper port and then makes a credited post of `.leaveCompleted(ticket, failure)`, with the credit reserved in the deciding round.
  - The flow ends at the commit.
  - `.leaveCompleted`'s own turn:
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
  - **D2, the leave task posts on every exit:** a `defer` posts `.leaveCompleted` on success, on a keeper failure (OnLeave throws), on a land drain (`landClosed`) and on a cancelled task. Each case releases the lane, so a queued same-ID reconnect then proceeds. Mutant: drop the `defer` (post on success only) → on the failure and cancel exits the lane is never released, and the reconnect's chain hangs at its gate, caught by the row's bound.
  - **D3:** a rejoin from another session during the leave behaves as on main (P3's first two rows).
  - **D4:** G6's re-read in `.leaveCompleted`'s turn keeps the player's state when another session of the player joined meanwhile.
  - **D5:** a stale `.leaveCompleted` (another ticket) releases nothing.
- **Window contracts after the commit:** G6's re-read, now in the completion's turn, and the completion's ticket.
- **Pin:** `== 2`.

### lagSync (PR 5)
- **Today:** a trigger flow with no commit. The `sync` worker runs interimAct `syncTurnTicket`, then interimAct `syncTurnNow` (F:191–194), a synchronous nested keeper turn (TA:4727–4736).
- **(C):** the lag pass's step owes a command that **posts** a sync request to the keeper's mailbox: nonisolated, no entry, stepped at the keeper's next entry. Alternatively it launches a task that submits the request after the hand-off (`requestSyncTurn`, TA:4739). A command can't run the keeper's turn itself, because the keeper's sync phase calls back into the adapter (`runSyncPhaseInTurn`); and it can't `send`, because a send is an entry (0a C5). The keeper's own turn decides and validates (attachment, epoch), and the ticket dance goes away.
- **Row L1 (P-d):** one lag timer fire produces exactly one keeper sync turn, counted per fire; two fires produce two; an epoch end before the keeper's turn produces none. Anchors: `TransportAdapterSyncLagTests` and the `.syncLagTimerSync` holds in `AdapterNestedEntryTests`.
- **Pin:** `== 0`. ActFreezeLint is deleted in this PR.

## 3. Order and pins

- 0a, then 0b, then PR 1 to PR 5 as above.
- ActFreezeLint uses `==` in every PR: 6 → 5 → 4 → 2 → 0, deleted in PR 5.
- FlowLinkCallOutLint is extended: no effectful port call in a link body after a commit.
- Each PR's B3-1c rows from spec v5.2 §5 that its flow's shape keeps carry over. Rows (d1)–(d3), (m), and the map parts of (f') are gone with the map wait.

## Pull requests

| Order | Change | Exit criterion |
|---|---|---|
| 0a | SwiftStateTurns owed commands (its own plan) | Its rows and mutants; the KeeperStepBench A/B on the measurement host |
| 0b | The adapter's `Owed`/`runOwed`: the mapping writer element and o1's close | o1's rows (a), (a'); the mapping element's FIFO row |
| 1 | The model move | Both readers while the six acts run; a release A/B for the move (#621) |
| 2 | flipTimeout | Pin 5; the timer row with #1673 |
| 3 | joinStart | Pin 4; the mapping and direct-generation rows |
| 4 | disconnect | Pin 2; D1–D5 |
| 5 | lagSync | Pin 0, the lint deleted; L1 |

One PR per flow: each changes one flow's shape, and its pin moves by its own sites. PR 1 is its own because it needs a host A/B.

## Probes

- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P1-mapping-census.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P1-mapping-census.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P1-mapping-census.out): no non-test `.player` send reaches the transport; transport routing starts at the mapping's commit; the writer is one FIFO consumer. Source census at `a63677697`.
- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P2-direct-join-generation.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P2-direct-join-generation.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P2-direct-join-generation.out): the ledger is a lock-protected nonisolated read; a nil-generation `mapSession` maps whatever connection is live at the call. Source census at `a63677697`.
- [`Notes/plans/probes/2026-12-17-b3-1c-commands-spec-v6/P3-disconnect-arms.md`](probes/2026-12-17-b3-1c-commands-spec-v6/P3-disconnect-arms.md) and [output](probes/2026-12-17-b3-1c-commands-spec-v6/P3-disconnect-arms.out): three disconnect arms, run (debug, pinned image, 2 runs). Only the arm that releases the lanes at the flow's exit changes behaviour, by losing a same-ID reconnect. The model-held lane equals main.
- P-d is a row (L1), not a probe: the lag sync's count per fire is pinned on the new shape in PR 5.
