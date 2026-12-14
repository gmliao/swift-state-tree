# Plan: the adapter's remaining actor paths onto its core (#1312, B2 rows A15–A18, A29, A30)

Rev 2 (draft, local), plan only. Base: main at 2089e502.

**Rev 2** folds in Review's NOT GO on rev 1 (61c48426d):
- must: the key is per **connection**, `.connection(SessionID)`, started at the connection's registration with its generation; a rejoin never restarts it (§2);
- should: a frame holds its session lane only for its routing step, not through the keeper's intake. It takes only the session lane, never the land-wide `.membership` lane. Row d1 (§2, §3, §4);
- should: the domain API. M1–M4 add no in-step cross-actor call, and the synchronous-intake fallback depends on #1534's PR 2 (§4);
- nit: no host name in prose.

**Rev 1 replaces rev 0.1.** The maintainer decided **move, not (b)** ([#1312, latest comment](https://github.com/gmliao/swift-state-tree/issues/1312)). The adapter's remaining actor-code paths go onto the adapter's core in one planned pass:
- action and client-event dispatch, with their replies and the pending-action tracking (A18);
- the other B2 inventory rows still outside the core: land-failure closes, the in-turn sync's writer-drain wait, the debug freeze, and any row the audit finds open.

The pass comes after B3-3d PR 1c and the attach-once change (#1522), and before `AdapterMachine`'s sub-structs.

What carries over and what is dropped:
- Rev 0.1's fence (`ActionAnswerFence`: a ticket plus the connection generation) is dropped. The move removes the ticket.
- The reuse finding from #1531's review is not patched separately.
- Rev 0.1's rows q1 and q2 carry over as acceptance rows (§6).
- Rev 0's and 0.1's reading of the answer paths (their §2–§4, probes P1–P4) still describes today. This rev keeps only what the move needs.

## 1. Audit: the B2 inventory at main 2089e502 (P5)

The B2 plan (`Notes/plans/2026-12-09-b2-adapter-chains.md`) has rows A1–A32. Its line cites are from its own base; P5 re-reads each row's mechanism at 2089e502.

How to read the Status column:
- **done:** the row runs as a flow or an input of the adapter's core;
- **in flight:** an open plan or PR owns the row;
- **stays outside:** the row is not moved, and §2.2 says why.

| Row | What | Status | Where |
|---|---|---|---|
| A1 | the land's membership queue | done | B3-1 #1262 (session lanes, `.lane(UInt64)`); B3-2c-2 #1325 deleted `enqueueMembership` (P5: 0 hits) |
| A2 | disconnect vs a join in flight | done | B3-1b #1267, the `disconnect` flow (`TransportAdapter+Flows.swift:334`) |
| A3 | the join's intake holds the queue | done | B3-2 #1320, `joinStart` (:529) |
| A4 | the disconnect's leave across OnLeave | done | #1267, the `disconnect` flow's keeper leave request |
| A5 | the join's end vs admission | done | #1320, `joinEnd` (:447) |
| A6 | `entrySession`, then admit | done | #1320 |
| A7 | a closed admission's `leaveEntry` | done | #1320 |
| A8 | `registerSession`s | done | B3-1 #1269, `register` (:375) |
| A9 | the register's `entrySession` read | done | #1269, fenced by the keeper's entry notices |
| A10 | the transport's registration, then `connectionGenerations` | done | #1269; B3-4 #1459, the bind's liveness ledger |
| A11 | the flip timeout | **in flight** | The chain is on the core: B3-2c-1 #1324, `flipTimeout` (:304). Its sleep is still a `Task` that submits it (TA:2354–2356). B3-3d PR 1c moves the join budget's lifecycle |
| A12 | the router's join budget vs admission | **in flight** | B3-3d PR 1b (#1497, merged) gave the answer one owner; 1c moves the budget's lifecycle |
| A13 | `onConnect` vs an older queued disconnect | open, **owned by #652** | `MembershipCoordinator.swift:70, 78` write by ID. Unreachable while NIO mints fresh IDs (B3 G7). #652's C, E and G steps own it |
| A14 | inbound frame N vs N+1 | stays outside | NIO's per-connection `InboundTaskChain` (§3) |
| A15, A16 | frames deferred during an in-turn join, and their drain | **open** | `inboundAfterFlip`. `startInboundDrain` (TA:691) runs a `Task` (TA:697) with a drain ticket. B3-3 rev 0.4 left inbound for "the routing-onto-core slice", which is this plan |
| A17 | a frame's admitted stamp vs a leave and rejoin during routing | **open** | `routingTable.route(…, admittedAs:)` runs from actor code (TA:3917), stamped and ticketed |
| A18 | a pending action's answer vs disconnect and reconnect | **open** | `actionResponseTickets` (TA:613). The client event's error reply sits behind a membership stamp (TA:4128) |
| A19 | the answer order of two pending actions | decided, no change | B2 decided no FIFO between answers; the core keeps that (§2.1) |
| A20 | the legacy join's JoinResponse before the first sync | done (removed) | #1487 removed the legacy join (P5: `enableLegacyJoin` 0 hits) |
| A21–A23 | the not-in-turn initial sync | **retired by #1333** (open) | Three callers remain: TA:7059, `TransportAdapterBenchmarkHandle.swift:129` and `LandRouter.swift:1272`. #1333's step 3 removes them. Not moved here |
| A24 | the behind-commit repair | done | B2-1 #1229, the `repair` flow (:252) |
| A25 | the lag timer | done | B2-2 #1236: the `lagSync` flow (:272) and the `lagTimer` key |
| A26 | a close behind queued frames | stays outside | The decision is made in a core step, or in the land-failure close (A30). The close itself is a transport call in a `Task` (TA:2100, 5241), made after the session's state was ended in that segment |
| A27 | all outbound frames through one FIFO writer | stays outside | `OutboundWriter` (`OutboundWriter.swift:180`) is a locked class. Its enqueue is synchronous, with no await in the producer |
| A28 | the in-turn sync waits for the writer to drain | **done, on the keeper's core** (correction) | The wait is the keeper core's sync follow-up worker (`LiveLandTurns.swift:447`, `.writerDrain`). Its result comes back as `.syncFollowUpDue`. The adapter's `waitForWriterDrainForInTurnSync` is a port method the worker awaits, and it changes no adapter state |
| A29 | the debug freeze: settle vs release, refreeze and auto-resume | **open** | `debugFreezeTickets`, a settle `Task` (TA:7520) and an auto-resume `Task` (TA:7840) |
| A30 | the land-failure closes vs sessions | **open** | `landDidFail` (`+LandKeeperTransport.swift:123`) calls `closeSessionsForLandFailure` (TA:5176). That is actor code: it ends each session's state, then awaits a task group of closes |
| A31 | the teardown vs registration, initial sync and drain | done | B3-1 #1262, `membershipTeardown`. Its drain half moves with A15 and A16 |
| A32 | the land's destruction: the writer's finish, then the callback | stays outside | `onLandDestroyed` (`+LandKeeperTransport.swift:131`) runs once, after the keeper's end. Only A30 could race it, and the keeper orders A30 first |

**Where the code corrects the guess:**
- **A26 and A27 don't move.** The writer is a synchronous FIFO. There is no await between a producer's decision and its enqueue, and the core's step already enqueues from inside the step.
- **A28 is already a core request**, on the keeper's core (K2-2 commit 3c). Its adapter half is a port with no state.
- **A11 and A12 are in flight** in B3-3d PR 1c, not open here.
- **A15–A17 are open.**
- **A20 is done.**
- **A21–A23 are retired by #1333**, not moved.
- **A13 belongs to #652.**

**The open rows this plan moves:** A15, A16, A17, A18 (with the client event's error reply), A29 and A30.

## 2. The target shape on the adapter's core

Every open row takes the same shape:
- **An inbound frame is an input** on its session's lane: `.inbound(SessionID, connectionGeneration, frame)`. `handleIncomingMessage` decodes the frame, then `sendAndWait`s the input. The reply comes when the frame is **accepted** (§3).
- **Keeper calls are requests** made from the step's outbox. Their results come back as inputs to the flow instance that made them. The step that receives a result re-reads the session's state; nothing carries a ticket.
- **Replies are emitted from the step that decided them.** The reply's enqueue to the writer is an output of that step.
- **A connection's key ending abandons its requests.** M1 adds a key per **connection** (rev 2, Review's must), `.connection(SessionID)`:
  - it starts at the connection's registration (`onConnect`, carrying the connection generation), before any frame can arrive, so a frame parked before its session's first admission (A15's deferral) belongs to it too;
  - an admission, a keeper-only leave or a rejoin on the same connection never starts it again. Rev 1's "started by the session's admission" would restart it at a rejoin and abandon q1's held ACK;
  - it ends at that connection's disconnect, the teardown or a close. A new connection's registration of the same `SessionID` supersedes it (q2);
  - a frame's flow instance belongs to that key while it waits; ending the key abandons the instance and its pending requests;
  - a late result is dropped by the core (`handleLateResult`) before any body runs, so no ticket compare is needed.
- **A frame holds its session lane for one step only** (rev 2, Review's should). The frame's first link takes the session's lane, routes the frame, reads the membership and issues the keeper request, then releases the lane in that same step. The request's wait (the keeper's intake, which can wait on its initialization, `ensureInitialized` while OnInitialize's resolvers run, or on a debug freeze that holds intakes) is not on the lane. So that session's disconnect, leave or register doesn't wait behind a held intake, as today. A disconnect ends the connection's key, which abandons the held request. Row d1 pins it.
- **A frame takes only its session's lane.** Membership items take two lanes, their session's and the land-wide `.membership` lane, and wait per item on `.lane(itemID)` (AdapterMachine:155–159). A frame never takes `.membership`, so different sessions' frames don't serialize on one land-wide lane.

### 2.1 Each open row

| Row | Target | What goes |
|---|---|---|
| A18, action | Flow `action`. Link `submit` makes the request `keeper.submitAction`. On `.completed` or an error, the answer is emitted in that result's step. On `.pending(sequence)`, link `await` makes the request `keeper.awaitActionResult`, and the answer is emitted in its result's step. The instance belongs to `.connection(sessionID)` | `actionResponseTickets`; `actionResponseTasks`; the untracked task (TA:7155); `actionResponsesFinished*`, whose idle wait becomes the core's idle barrier |
| A18, event | Flow `clientEvent`. Link `submit` makes the request `keeper.handleClientEvent`. On an error, the error reply is emitted in its result's step | the membership-stamp re-read at TA:4128 and its hold point. The stamp check becomes the key's liveness |
| A19 | Unchanged. Two pending actions are two instances, and each answer is emitted in its own result's step, in the keeper's result order | nothing |
| A15, A16 | The deferral becomes the session lane. A frame that arrives while the session's join holds the lane parks there, in arrival order, bounded by today's limit (`deferredInboundLimit`, TA:711; overflow still closes, TA:3810). The flip's step releases the lane, and the parked frames run in order | `inboundAfterFlip`; `startInboundDrain` and its `Task`; `inboundDrainsRunning`; the drain token |
| A17 | The routing (`routingTable.route`) runs in the frame's first link, inside the step, with the session's membership read in that same step. A leave and rejoin can't interleave with it: all three are chains on the same lane | `InboundSender`'s stamp and ticket for frames from the core. The router-facing `admittedAs:` stamp stays for the router's own sends |
| A29 | Key `.debugFreeze`. A freeze is a step that starts the key and makes the settle a request. Release, refreeze and auto-resume are inputs, and auto-resume is a timer on the key. A refreeze supersedes the key, so a late settle result and a superseded auto-resume are dropped | `debugFreezeTickets`, `settleTask`, `autoResumeTask` |
| A30 | `landDidFail` becomes an input, `.landFailed(failure)`. Its step ends every session's key, which abandons their frames' requests, and emits the closes as outputs. The keeper's call returns once the input is accepted | the actor loop in `closeSessionsForLandFailure`; its per-session state writes move into the step |

### 2.2 Rows that don't move, and why

- **A14:** NIO's chain is the outer order, and it stays (§3).
- **A26, A27:** the writer is a synchronous FIFO. A producer's enqueue is one call with no await, made inside the step that decided it. Moving the writer onto the core would add a hop per frame and remove no interleaving.
- **A28:** already a request on the keeper's core. The adapter's port holds no state.
- **A32:** runs once, after the keeper's end. The only row it could interleave with is A30, which the keeper orders before it.
- **A11, A12, A13, A21–A23:** owned by B3-3d 1c (A11, A12), #652 (A13) and #1333 (A21–A23).

## 3. Ordering: A14 under the core

**Today (P6):**
- NIO's `InboundTaskChain` awaits the previous operation before running the next (`InboundTaskChain.swift:23–24`).
- Each operation awaits `handleIncomingMessage` (`WebSocketSessionHandler.swift:574`).
- For an action, `handleIncomingMessage` returns after `keeper.submitAction` (TA:7092), which assigns the keeper's sequence. The wait for the answer is a separate task.
- For an event, it returns after `keeper.handleClientEvent` (TA:4072).
- So the keeper sees each connection's frames in arrival order.
- A frame deferred during a join returns at once: it is queued in `inboundAfterFlip`, and the drain keeps the order.

**On the core, three things keep the order:**
1. **NIO's chain is unchanged.** The `.inbound` input's reply comes when the frame is accepted:
   - either its `submit` request's result has stepped (the keeper took the intake and assigned the sequence), as today;
   - or the frame has parked on its session's lane behind a chain, as today's deferral returns at once.

   The next frame isn't decoded until that reply. This, not the lane, orders a frame's intake against the next frame's: the lane is released once the request is issued (§2), and frame N+1's request can't be issued before frame N's intake result has stepped.
2. **The lane is FIFO.** A frame that arrives after the flip, while earlier frames are still parked, parks behind them. Frames arrive in NIO order and park in that order, so the keeper's intake order is the arrival order, the deferral included.
3. **The lane orders a frame against the session's membership chains** (join, leave, disconnect, register), which today the stamp guards.

Neither the intake's wait nor the pending answer's `await` link is on the lane: each waits on its instance's own request. A held intake therefore doesn't block that session's membership chains, and a slow answer doesn't block the next frame, as today.

**Row d1** (rev 2): an action's intake is held at the keeper (a debug freeze, and once with the keeper's initialization held). The session's disconnect runs without waiting for it, ends `.connection(sessionID)`, and the held frame's request is abandoned: when the intake is released, no answer is sent. The keeper's own job for the action follows its job rule, as today.

**Row o1 pins this:**
- frames 1..N from one connection, with a hold on the keeper's submit;
- the keeper's intake order is 1..N;
- an answer pending at the keeper doesn't block frame N+1;
- frames that arrive during a held join, and the one that arrives right after the flip, reach the keeper in arrival order.

## 4. Hot path

Actions and events are the busiest path.

**What the move adds per frame:**
- one `sendAndWait` into the core. It runs on the adapter's own executor, where `handleIncomingMessage` already runs, so there is no executor hop.
- one session-lane take and release per frame, in the same step when the lane is free (no handoff wait); a handoff to the next waiter only when a membership chain or a parked frame holds it.
- one step for the intake, and one for each result;
- one request through the core's `perform` (`TransportAdapter+TurnActor.swift:11`, `@concurrent`), where today the code calls `await keeper.submitAction` directly. **This is the one added hop per keeper call, and the cost to watch.**
- one flow-instance record per frame, removed at its end.

**What it removes:**
- the ticket's issue and `ifCurrent` per answer;
- the untracked task per pending action;
- the stamp re-read on the event's error reply.

**Measurement:**
- an A/B on the measurement host after merge, on the merged SHA, not a gate (the A/B rule);
- `ServerLoadTest` (release) on the action-heavy and event-heavy scenarios, plus the ws-loadtest report;
- a regression opens an issue.

If the hop shows up, the fallback is to make the keeper's intake a synchronous request, since both run on the shared executor. That is decided from the numbers, not before. **Dependency** (rev 2): a synchronous keeper intake from the adapter's step is an in-step cross-actor call, so it goes through the domain's declared call (a keeper entry, #1534's PR 2), never a new `assumeIsolated`; it can't land ahead of #1534's PR 2.

**The replay lens** (#612; rev 2): M1–M4 add no `assumeIsolated`. Their keeper calls are asynchronous requests through `perform`, which the keeper records as entries (inputs), as today; the adapter isn't replayed; A30's port call is a keeper output. So M1–M4 need no domain API.

## 5. Pull requests

They come after B3-3d PR 1c and #1522 merge, and before the `AdapterMachine` sub-structs. Each opens after its base merges.

1. **M1: inbound as an input (A15–A17).**
   - Adds the `.inbound` input on the session lane, routing in the step, the deferral as the lane, and the `.connection(SessionID)` key.
   - Removes `inboundAfterFlip` and the drain `Task`.
   - Rows: o1, d1, and B3-3's inbound rows.
2. **M2: actions and events (A18, A19).**
   - Adds the `action` and `clientEvent` flows, with answers emitted from the step.
   - Removes `actionResponseTickets` and its tasks, and the event reply's stamp re-read.
   - Rows: **acceptance rows q1 and q2** (§6), plus today's A18 rows.
3. **M3: the land failure's closes (A30).** `.landFailed` as an input. Row a1.
4. **M4: the debug freeze (A29).** The `.debugFreeze` key. It comes last because it is debug-only. Row f1.

Each PR's mutants are listed in its body for the cloud, not run here.

## 6. Acceptance rows

**q1 and q2** carry over from rev 0.1. Their intent is unchanged:
- **q1.** An ACK is held on its way back at `.actionSubmitted`. Meanwhile, the same connection runs a keeper-only leave and a rejoin, with no `onDisconnect` and no `onConnect`. The ACK is delivered. On the core this pins the key that abandons requests: it is the connection, not the membership. Neither the leave nor the rejoin's admission starts or ends `.connection(sessionID)`.
- **q2.** A new connection takes an old connection's `SessionID` before the old disconnect has run. The old connection's pending answer isn't sent. On the core, the new connection's registration supersedes `.connection(sessionID)` with its generation, which abandons the old instance. If #652's G step refuses the new registration first, q2 becomes a G row.

**New rows:**
- **o1:** the order (§3).
- **d1:** a disconnect while an action's intake is held (freeze, initialization) runs at once and abandons the request (§3).
- **a1:** a land failure ends a frame's pending request; no answer is sent after the 4016 close.
- **f1:** a refreeze drops the first settle's late result.

## 7. Overlap with B3-3d PR 1c and #1522, by meaning

- **1c** owns the join attempt's lifecycle: `JoinAttemptEnd.markEnded`, the keeper's mail wake, `routerAnswerOwed`, and `failInTurnJoin` in `endSessionOwnState`'s disconnect segment. 1c's join chain holds and releases the session lane. M1's deferral depends on that release point (the flip's step), so M1 rebases on 1c and re-reads where the lane is released.
- **#1522** attaches a keeper's transport once. A30's `landDidFail` and A28's writer-drain wait are port calls on that attached transport. With attach-once there is one adapter per keeper, so M3's `.landFailed` input has one target, and no port identity is compared.
- **Neither touches** the action path, the event path or the freeze.

## Probes

- `Notes/plans/probes/2026-12-14-action-reply-fence/P1-answer-sites.sh` through `P4-connection-scope.sh` (`.out`), rev 0 and 0.1: today's answer sites and fences. They still describe today.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P5-a-table-audit.sh` (`.out`), rev 1, at 2089e502: each A-row's mechanism. Answers §1.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P6-order-and-hot-path.sh` (`.out`), rev 1, at 2089e502: NIO's per-connection chain, and the awaits an action and an event take on the adapter. Answers §3 and §4.

The design's behavioral claims are **assumptions**. They are settled by their PRs' rows (o1, d1, q1, q2, a1, f1) and by the post-merge A/B. No build ran for this plan (plan only, by dispatch).
