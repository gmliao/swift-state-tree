# Plan: the adapter's remaining actor paths onto its core (#1312, B2 rows A15–A18, A29, A30)

**Rev 6.2 (status, no design change):** M1 (#1609), M2 (#1632) and M4 (#1567) are merged. §5's **pending sequence's consumer, exactly once** is answered by M2 by construction: a pending answer's await is requested and its key ended in one step, and the cancelled worker still reads the keeper's slot (`AdapterMachine+Actions.swift:58–59` at `ccebdb6ed`; rows `AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch` and `TransportAdapterActionJobTests`' "A disconnect while submitAction returns a pending job: … the slot is read", :335). **M3 (A30)** has its own plan, `2026-12-14-m3-land-failure-on-core.md`: rev 2 settles its step 2 under B3-1c (one answered entry and one owed command; the keeper's wait is a request's, before any keeper decision, and Codex M7's completion is the command's task). Evidence: that plan's P8 (g).

**Rev 6.1 (M2 step 2, client events, §5.4):** client events stay off the adapter's core; rev 6 moved them as a call on the action's pattern. After its await the event path changes no adapter state except the error reply's enqueue, and that enqueue is guarded by the membership stamp captured before the await and compared in the enqueue's segment (#1039): the reentrancy rule's helper for code outside turns. Step 2 owes only the order across kinds. Since step 1 a session's actions are core calls and its events a direct await, both awaited on the same frame chain, so they reach the keeper in arrival order; row m2-1 on step 1's branch pins it (P25, green ×3 at #1632's head). P24: today's event error reply across a rejoin, run as it is, green ×3.

**Rev 6 (M2's shape, §5.3):** actions and client events move onto the adapter's core as two machine-level requests per action, keyed per instance (the intake on the frame chain as a call answered in its result's step; the pending answer as a second request). The answer is emitted from the result's step, checked before its encode. The end marks a session's instances and cancels the awaits in flight; an abandoned pending job's slot is read by an await requested and ended in one step. P20: a request ended in the step that made it still launches its worker, cancelled, so an abandoned pending job's slot is read. P21: today a disconnect doesn't wait behind an intake held in the keeper.

**Rev 5.3 (q2g's lint):** §5.2's "a lint that refuses a production caller may follow" is done: `scripts/check-register-session-callers.py` (pre-push and CI) refuses a call of the adapter's `registerSession(sessionID:...)` outside `Tests/` and `Notes/`, baseline zero. P19 checked the other public path that writes a session's connection generation: a same-player `performJoin` with a newer generation on a joined session (the in-step admission's bind) doesn't replace it, so `registerSession` stays q2g's only replacing writer.

**Rev 5.2 (M1's pull request): §2.2's drain is not a flow of the engine; M1 takes §2.2's fallback**, a machine-level request keyed per drain, whose result moves the queue only while the queue's entry still names that drain (the debug freeze's shape, M4). The primary shape needs a link that pops (a model write) and then files the dispatch, and a loop back to that pop after each result. The engine has neither (P18): a gate's body gets the model by value, read-only (`Flow.swift:463–464`; only `.apply` and `.validate` write it, `:440`), and a record's link index only moves forward (`record.link += 1`, eight sites, no other write). The other half of §2.2's assumption holds: a host maps every flow request to its effect (`flowEffect`, `Flow.swift:1217`), so a host-performed dispatch was possible; the pop loop is what isn't. So `InboundHolds.drain` and the ends by `flowEnd(where:)` become the queue entry's drain ID and the entry's removal.

Rev 5.1, plan only (5.1: Review's F1 and F2 on #1601 folded, P17's m1-end held at the last pop; 5: M1's prep, §2.5, P17; 4.2: Review's P16 cited in §5.2). Base: main at 0b6df54df for §2.5; e8d26866f and 18830704a for §5.2; 7d11329f6 for §5.1; rev 2.1's base (2089e502) for the rest.

**Rev 4** adds §5.2: the action reply fence has a gap on main, found by P14 (red ×3 at e8d26866f). When a newer connection registers under a `SessionID` before the old connection's disconnect lands, that disconnect, by its generation, changes nothing (#911), so nothing ends the old connection's action ticket, and the old connection's pending answer reaches the newer one. §5.2 proposes the fix's shape and the rows it owes; it settles no code.

**Rev 4.1** (the reachability gate, P15): through the router and the transport, the gap isn't reachable. A same-player rejoin on the same `SessionID` while the old connection's disconnect is on its way is refused (`JOIN_DENIED`); the adapter keeps the old generation, and the old disconnect then ends everything, the action ticket included (P15, green ×3 at main 18830704a and at 1c-2d's head 5698d7182, both arguments). P14's red path needs `registerSession`, which has no production caller. So q2g guards a test-only path: the fix (a) is not scheduled, and the protection is to keep `registerSession` test-only (its doc says so; a lint may follow). The rest of #1312 continues.

**Rev 3** starts M2's revision (§5): §5.1 reads today's action reply fence at 7d11329f6 (P11) and pins which of its layers stops which race, by mutants on the rows that pin it (P12). It settles nothing of M2's open questions yet; it is the base M2's shape is checked against.

Rev 2.1, plan only. Base: main at 2089e502.

**Rev 2.1** folds in Review's NOT GO on rev 2 (a7d663741):
- **must:** the drain's dispatch is an adapter effect that `perform` runs, not a flow worker's call. A worker holds only the keeper and transport ports. The dispatch re-checks its drain instance with `core.read` at `dispatchInbound`'s entry, which closes the window between the pop and the dispatch that the hop opens. Row m2 pins it with a hold before the entry and a mutant (§2.2).
- **should:** m4's ordering argument is `TurnActor.send`'s contract (§2.2).

**Rev 2 narrows the plan.** It folds in two NOT GO verdicts on rev 1 (61c48426d): Review's, and the Codex track's (9 must, 6 should, 5 nit). Both found that rev 1's common shape didn't hold. The probes P7–P9 confirm three reasons:
- **The join doesn't hold the session lane until its flip.** `joinStart` holds it only through the keeper join's intake (P7). "The deferral is the lane" was wrong. The gate is the joining record, per attempt.
- **A host can't end a flow instance's requests by ending a key of its own.** The requests sit on the engine's keys, and a host-ended key asserts (P8). The host ends instances with `flowEnd(where:)`.
- **A flow's acquired holds are released only when the instance exits** (Codex M4). A frame can't release its lane once its request is out.

So rev 2 does two things:
- It details **M1 (the inbound deferral and its drain: A15, A16, and A31's drain half)**, whose design the probes settle (§2–§4).
- It keeps **M2 (actions and events, A18), M3 (land-failure closes, A30) and M4 (the debug freeze, A29) as an outline** with their open questions and the probes each owes (§5). Each gets its own plan revision, with probes, before its pull request.

Rev 1's per-connection `.session` key (Review's must) is dropped along with the shape. q1 and q2 stay M2's acceptance rows.

Rev 1 replaced rev 0.1's ticket fence, after the maintainer's decision: **move, not (b)** ([#1312, latest comment](https://github.com/gmliao/swift-state-tree/issues/1312)). The whole pass comes after B3-3d PR 1c and the attach-once change (#1522), and before `AdapterMachine`'s sub-structs. Rev 0's and rev 0.1's reading of today's answer paths still describes today (probes P1–P4).

## 1. Audit: the B2 inventory at main 2089e502 (P5, P7, P9)

The B2 plan (`Notes/plans/2026-12-09-b2-adapter-chains.md`) has rows A1–A32. Its line cites come from its own base. P5 re-reads each row's mechanism at 2089e502; these are source locations, and the status is read from them.

The status column uses four values:
- **done:** the row runs as a flow or an input of the adapter's core;
- **in flight:** an open plan or PR owns the row;
- **stays outside:** §1.1 gives the reason;
- **open:** this plan moves the row.

| Row | What | Status | Where |
|---|---|---|---|
| A1 | the land's membership queue | done | B3-1 #1262 (session lanes); B3-2c-2 #1325 deleted `enqueueMembership` |
| A2 | disconnect vs a join in flight | done | B3-1b #1267, the `disconnect` flow (`TransportAdapter+Flows.swift:334`) |
| A3 | join intake holds the queue | done | B3-2 #1320, `joinStart` (:529). It holds both lanes through the keeper join's intake only (:540, P7) |
| A4 | the disconnect's leave across OnLeave | done | #1267 |
| A5–A7 | join end, admission, closed admission | done | #1320, `joinEnd` (:447) |
| A8–A10 | registrations, the entry read, the transport's registration | done | B3-1 #1269 (`register`, :375); B3-4 #1459 |
| A11 | flip timeout | **in flight** | The chain is on the core (#1324, `flipTimeout`, :304). Its sleep is still a `Task` (TA:2354–2356). B3-3d PR 1c moves the budget's lifecycle |
| A12 | the router's join budget | **in flight** | B3-3d 1b (#1497, merged) and 1c |
| A13 | `onConnect` vs an older queued disconnect | open, **#652's** | `MembershipCoordinator.swift:70, 78` |
| A14 | inbound frame N vs N+1 | stays outside | NIO's per-connection chain (§3) |
| A15, A16 | frames deferred during an in-turn join, and their drain | **done: M1** (#1609; this row's text is the audit at its base, superseded by §2.2) | The gate is the joining record (TA:3770–3771). The drain is a `Task` (TA:691–697), started from the sync commit (TA:5938) |
| A17 | a frame's admitted stamp vs a leave and rejoin during routing | **stays on its ticket** (rev 2) | `InboundSender`'s stamp and ticket (TA:3901–3917). A keeper-side leave and rejoin can run between the routing call and the keeper's intake; only a ticket read at the intake can tell them apart (Codex M5). A W row at a cross-actor boundary, which B2 §1 keeps on tickets |
| A18 | a pending action's answer, and the client event's error reply | **open: M2, shape in §5.3** (rev 6) | `actionResponseTickets` (TA:613); the event reply's membership stamp (TA:4128) |
| A19 | answer order of two pending actions | stays (decided) | B2 promises **no** order between two pending answers (B2 plan:47). Nothing here promises the keeper's result order (Codex S5) |
| A20 | the legacy join | done (removed) | #1487 |
| A21–A23 | the not-in-turn initial sync | **still live at this base**, retired by #1333 | The callers TA:7059, `TransportAdapterBenchmarkHandle.swift:129` and `LandRouter.swift:1272`. Not moved |
| A24, A25 | repair, lag timer | done | B2-1 #1229, B2-2 #1236 |
| A26 | a close behind queued frames | stays outside | There are two kinds of close (Codex audit). **The writer's closes** are elements of the writer's FIFO and queue behind the frames (`OutboundWriter.swift:70–81, 215, 293–297`). **Detached closes** call the transport from a `Task` (TA:2089–2101, 5240–5242) after the session's state was ended in that segment |
| A27 | one FIFO writer | stays outside | `OutboundWriter` (:180), a locked class; its enqueue is synchronous |
| A28 | the in-turn sync's writer-drain wait | done, **on the keeper's core** | The keeper core's follow-up worker (`LiveLandTurns.swift:447`) |
| A29 | debug freeze | **open: M4, outline** | `debugFreezeTickets`, the settle and auto-resume `Task`s (TA:7520, 7840) |
| A30 | land-failure closes | **open: M3, outline** | `landDidFail` (`+LandKeeperTransport.swift:123`) has two branches. **The host branch** is `landFailureHook` (:124). **The direct branch** is `closeSessionsForLandFailure` (TA:5176), which ends each session's state, then awaits the closes. The keeper awaits `landDidFail` before it destroys the land (Codex M7) |
| A31 | teardown | **partial** | `membershipTeardown` is on the core (#1262). `endSessionTicketsForTeardown` (TA:2175–2191) still ends `inboundAfterFlip` and the join waiters from actor code. M1 moves the drain half |
| A32 | land destruction | stays outside | `onLandDestroyed` (:131) runs once, after the keeper's end |

### 1.1 Rows that stay outside

- **A14:** NIO's chain is the outer order (§3).
- **A17:** stays on its ticket (above).
- **A26, A27:** the writer is a synchronous FIFO. A producer's enqueue is one call with no await.
- **A28:** already a request on the keeper's core.
- **A32:** runs once after the keeper's end.
- **Owned elsewhere:** A11 and A12 (B3-3d 1c), A13 (#652), A21–A23 (#1333).

## 2. M1: the deferral's drain as a flow on the adapter's core

### 2.1 What changes, and what doesn't

The ingress (`_onMessageImpl`, TA:3757) stays actor code. Its order of checks stays as it is:
1. the sync ACK bypass (TA:3763);
2. a closed session's drop;
3. the joining record's deferral (TA:3770–3771): the per-attempt gate, unchanged;
4. a frame behind a running drain (`queueBehindDrain`);
5. the direct dispatch.

Steps 1–3 and 5 have no await before their act, so they need no move. A frame of a session with no drain takes the same path as today, which keeps the hot path unchanged (§4).

The parts that move are the ones that await and then act:
- the drain `Task` (`startInboundDrain`, TA:691–697);
- its loop (`drainInbound`), with its replacement guard (#1033) and its ticket check before each dispatch (TA:3842, 3853);
- the teardown's drain half (TA:2185–2188).

### 2.2 The drain flow

- **Start.** The sync commit starts the drain today, after the flip element's enqueue (TA:5938). That code runs in the keeper's step through the in-step port call. It becomes `send(.inboundDrainStart(sessionID, attempt))`: a synchronous, isolated submit, with no await and no cross-actor call.

  **Why this is ordered** (rev 2.1, Review): `TurnActor.send`'s contract (`TurnActor.swift:50`, P10) is "steps now when the core is idle; queued when a step or batch runs".
  - If the adapter's core is idle, the start steps inline, before `send` returns.
  - If the call comes through a chain the adapter's core is already running (`syncTurnNow` from an adapter step), the input is queued to the end of that segment, in the same job.

  Either way the drain begins before any later input of the adapter's core, and nothing steps the core re-entrantly. Row m4 pins both cases.
- **The queue lives on the model.** It holds the deferred frames, their count and their bytes. It is keyed by session, and each entry carries the **instance ID** of the drain that owns it.
- **One instance per drain.** Its links:
  - `pop` (validate/apply): takes the oldest frame. If the queue is empty, it removes the entry and the instance ends.
  - `dispatch`: its request is an **adapter effect**, `Effect.inboundDispatch(seam, sessionID, instance, frame)` (rev 2.1, Review's must). A flow worker can't make this call: workers hold only the keeper and transport ports (`TransportAdapter+Flows.swift:204`, P10), and their `AdapterAccess` acts are synchronous. `perform` (`TransportAdapter+TurnActor.swift:11`) runs the effect on the adapter: `await dispatchInbound(frame, from: sessionID, drain: instance)`. It returns `.result(seam, …)`, the same route `.flow`'s results take (:13), so the instance resumes at that seam. **Assumption**, settled by M1's PR: the engine accepts a link whose request the host performs under its own effect case. If it doesn't, the dispatch becomes a machine-level request outside the engine, whose result input is dropped unless the queue entry still names that instance.
  - **The re-check at the entry** (rev 2.1). `perform` hops off the adapter's executor and back, so there is a window between the pop's step and the dispatch's start. Today there is none: the ticket check and the dispatch's start share one segment (TA:3853–3857), and `dispatchInbound` (TA:3864) has no check of its own. So `dispatchInbound`'s new `drain:` parameter is checked first, in the segment that starts the dispatch, before any await: `core.read { $0.inboundQueues[sessionID]?.instance == instance }`. A mismatch (the session ended, or a rejoin replaced the queue) drops the frame, counts it in `inboundDroppedForJoiningSessions` as today, and returns. Direct dispatches from the ingress pass no `drain:` and are checked as today, in their own segment.
  - A gate back to `pop`, bounded by the queue limit plus one.

  The next frame is popped only after the previous dispatch's result has stepped, so the drain keeps today's one-at-a-time order (Codex S3).
- **The holds.** It acquires a new hold, `InboundHolds.drain(sessionID)`. It never takes the membership lanes (`MembershipHolds.session` / `.land`, P7). So a drain doesn't block that session's membership chains or another session's, and they don't block it (Codex S1). The hold is released when the instance exits (P8); that is the drain's end, which is what the ingress reads in its step 4.
- **The end by the session.** A disconnect, a supersede, a close, the land failure's close and the teardown each end the drain with `flowEnd(where: { id, _ in id == queue[sessionID]?.instance })` (P8). That replaces both today's ticket check and the #1033 guard:
  - a later join under the same `SessionID` starts its own instance and replaces the entry;
  - an end that matches by instance ID can't touch the new entry.

  A frame whose `dispatch` has passed the entry check finishes its routing, as today, because today's ticket check also runs before the dispatch, not during it. A frame popped but not yet past the entry check is dropped there and counted, as today's popped frame is.

### 2.3 What is kept exactly (Codex S2)

- **Both bounds:** count and bytes (`deferredInboundLimit`, TA:711).
- **Both overflow policies.**
  - A joining session over the bound: its join fails with `.inboundOverflow` (TA:3791). This stays in the ingress, since the joining record isn't moved.
  - A flipped session over the bound, behind its drain: the session is closed with the `.inboundOverflow` error frame (TA:3810). This becomes the ingress's step 4 with the same accounting, applied to the model's queue through `core.send`.
- **The ACK bypass** before every queue (TA:3763).
- **The replacement guard:** the match by instance ID (§2.2).
- **Decoding:** frames are queued as bytes and decoded at dispatch, as today. The plan doesn't decode before parking.

### 2.4 The ingress's step 4

Today, step 4 checks `inboundAfterFlip[sessionID] != nil`. After M1 it reads the model with `core.read` (TA:4630), a synchronous closure on the same executor, and appends with `core.send(.inboundQueued(…))`.

Order holds for two reasons:
- the append and the drain's pop are both steps of the same core, so they run in FIFO order;
- NIO awaits `_onMessageImpl` before the next frame.

**Assumption, row m1:** a `send`'s step runs before the next `_onMessageImpl` call can read the model. If it doesn't, step 4 uses `sendAndWait`, which replies once the append has stepped, at the cost of one await for frames behind a drain only.

### 2.5 M1's prep (rev 5.1, P17 at main 0b6df54df and at 1c-2d's head 5698d7182)

Line numbers in §2.1–§2.4 are rev 2.1's base. On main 18830704a the drain is `InboundDrain` (TA:662), `inboundAfterFlip` (:669), `inboundDrainsRunning` and its token (:693), `startInboundDrain` (:709), the ingress `_onMessageImpl` (:4280), `queueBehindDrain` (:4326), `drainInbound` (:4364), `dispatchInbound` (:4388), and the start from the sync commit's `drainsToStart` (:6388, :6420, :6474).

**M1's rows against today's drain** (P17, rerun for rev 5.1; green ×3 at both commits, 19 tests in the two pending-inbound suites):

| Row | Today's row (JoinPendingInboundTests) | Today |
|---|---|---|
| m1, order across the deferral, the drain and its end | :315 (in order after OnJoin), :403 (a frame during the drain queues behind), and P17's m1-end: a frame sent while the drain holds its last frame popped but not yet dispatched (`.inboundDrainDispatch`, arrival 2: the queue is empty, the drain still runs) is queued (`inboundAfterFlipCount == 1`) and applied last (`log=["joined", "a", "b", "late"]`) | green: an invariant M1 keeps; m1-end is the only row that pins it (below) |
| m2, a disconnect during the drain | :538 (a disconnect while the drain is held before its dispatch), :918 (a teardown) | green |
| m3, a rejoin under the same ID during an old drain | :578 (#610), :813 (#1033) | green |
| m4, the drain's start against the core's next input | **none possible today**: the start is a Task (`startInboundDrain`) whose first pop is a later actor job, with no hold point between the Task's creation and its first pop, so today's order there is the actor's job order, unspecified. M1 makes it a contract (`TurnActor.send`'s two cases, §2.2), so m4 is a new row of M1's PR | — |
| m5, both overflow policies | :422, :432 (before the flip), :465 (after it, both arguments) | green |

**m1-end is the row that pins step 4** (Review F1 on #1601, review 6352858218). A mutant that queues behind a drain only when its queue is non-empty dispatches a frame that arrives while the last popped frame is still undispatched, ahead of it: held at the last pop, m1-end goes red under it (`log=["joined","a","late","b"]`, ×3), and green on main (`queuedAfter=1`). `orderAcrossTheFlip` (:403) and `boundAfterFlip` (:465) stay green under the mutant, and rev 5's m1-end, held after the last dispatch, did too. So nothing on main pinned "queued behind a running drain whose queue is empty"; m1-end, held at the last pop with both checks, moves into M1's PR, and M1's step 4 must read "a drain instance runs", not "its queue has frames".

**Nothing is red today.** M1 fixes no observed bug: it moves the drain, actor code that awaits a dispatch and then mutates the queue, onto the core, per the reentrancy rule. Its rows are invariants to keep, plus m4's new contract.

**The drain's lane against 1c-2d's per-session lanes.** §2.2 claims the drain takes no membership lane, so it doesn't hold another session's membership chains. P17's lanes row: with s1's drain held before its dispatch (`drainsRunning=1`), s2's routed join returns and s2 is p2's member (`joinReturned=true p2members=[s-other]`), at main and at 5698d7182 alike. Today's drain holds no lane at all (a Task); M1's `InboundHolds.drain` must keep that, and the row moves into M1's PR as the check.

**The implicit-order sweep's first suspects.** M1 removes `inboundDrainsRunning`, its token and `waitForInboundDrainForTesting`, so every row that waits on the drain through them, or reads the queue right after an await, changes its anchor (to the drain instance's end) and is the sweep's first target:
- JoinPendingInboundTests :335/:337, :414, :496, :560–:573, :624–:638, :765, :868, :889–:892, :929–:934;
- TransportAdapterOpcodeDecodingTests :87, :141, :189, :210;
- LandFailureCloseContractTests :694, :710;
- `boundAfterFlip`'s overflow accounting, read right after a `send` (JoinPendingInboundTests :492 `inboundOverflowClosures`, :499/:502 `droppedAtOverflow` and the drop of "e"; Review F2): §2.3 moves that accounting into `core.send`, so these reads move to after the core input has stepped;
- the differential harness (`DiffRunner.swift:901`).
The rows holding `.inboundDrainDispatch`, `.inboundDrainDispatched` or `.inboundDrainEnded` (JoinPendingInboundTests, 10 uses; LandFailureCloseContractTests, 1) re-anchor on the flow's links. M1's PR then runs the sweep: serial, an owed delay at the drain's dispatch request and at its result's step, and a loaded run.

## 3. Ordering: A14 under M1

**Today:**
- NIO's `InboundTaskChain` awaits each frame's handling before the next (P6).
- The deferral keeps arrival order in `joiningSessions[…].deferredInbound`.
- The drain dispatches one at a time.
- A frame that arrives during the drain queues behind it.

**Under M1**, the order is the same: the same ingress checks, one queue on the model in arrival order, and a pop only after the previous dispatch's result has stepped. Row m1 pins it: frames that arrive during a held join, during the drain, and right after the drain ends reach the routing table in arrival order.

## 4. Hot path

**A frame of a session with no drain: no change.** It takes today's direct path. The only addition is step 4's model read, which is one `core.read` closure per frame (Codex S4: counted). **Assumption:** that read costs about as much as today's dictionary lookup. Row m1's A/B settles it.

**A frame behind a drain** (only during a join's flip window) costs one core input and one drain step per frame. The routing's cost is unchanged.

**Measurement:** an A/B on the measurement host after merge, on the merged SHA, not a gate (the A/B rule): `ServerLoadTest` (release), with the join-heavy scenario for the drain and the action scenario for the read. A regression opens an issue.

## 5. M2–M4: outline and open questions

Each needs its own plan revision, with probes, before its pull request. Each open question is a Codex r1 finding that the outline doesn't settle yet.

**M2: actions and events (A18, A19).** Superseded by §5.3 (rev 6): M2 is machine-level requests per action, not a flow; the questions below are answered there.
- **Shape** (rev 2's outline):
  - a flow per action and per event;
  - the keeper calls as requests;
  - the answer emitted from the step;
  - the instance ended by `flowEnd(where:)` at the connection's end;
  - **the fence in the result's step** (rev 3, §5.1): the answer spans two turns, the request out and the result in. So the step that takes the result checks the connection's fence **before** it counts the answer and encodes it, not only before the enqueue (P13: an encode failure of an ended connection's answer would fail the land). The same holds for the intake's ACK and error, which come back after `submitAction`'s await.
- **Open questions:**
  - **Two lifetimes, kept apart** (M4). The intake (submit, then the sequence) and the pending answer have different lifetimes. Holds release only when an instance exits, so the intake and the answer can't share one instance's hold. Two instances, or an answer that holds nothing?
  - **The pending sequence's consumer, exactly once** (M3). *Answered by M2 (rev 6.2).* Today `awaitActionResult` is started even after the connection ended (TA:7141–7177; `KeeperOwner.swift:273–285, 329–344`), so the keeper's result is consumed. An abandoned instance must not leave it unconsumed. Extend `TransportAdapterActionJobTests:326–344` with an abandonment before the result.
  - **Identities** (M5). Which identity guards the answer: the connection, the membership, or the admission? A17's sender ticket stays. The event error reply keeps a membership guard (#1039).
  - **q2's generation** (M6). Where does the originating connection's generation cross the router (`WebSocketTransport.swift:625–631, 947–955`; `LandRouter.swift:784–785, 1842–1879`)? A supersede at registration misses the replacement window.
  - **A disconnect while the intake is held** (Review's should, Codex S1). The intake can wait on initialization, a freeze, or a tickless turn and drain (`KeeperOwner.swift:304–317, 353–364`). The disconnect must not wait behind it (row d1).
  - **The idle barrier** (S6). It isn't the action-finished counter (AdapterMachine:326–330; TA:7229–7267).
  - **The hot-path cost list** (S4). It covers `sendAndWait`'s cost (`TurnActor.swift:58–67`), the flow's begin and lane links, and the second request for a pending action. "One extra hop" is unprobed.
  - **The synchronous-intake fallback** (Review's should). It would be an in-step cross-actor call, so it depends on #1534's PR 2 (the domain's declared call).
- **Probes owed:** the pending-sequence consumer; a disconnect while the intake is held; q1's and q2's identities across the router.
- **Acceptance rows q1 and q2:**
  - **q1:** an ACK held across a same-connection keeper-only leave and rejoin is delivered;
  - **q2:** an old connection's pending answer isn't sent after a new connection took its `SessionID` before the old disconnect ran.

### 5.1 M2: the action reply's fence today (rev 3, P11 at 7d11329f6)

**What it guards.** A client's action gets its answer (an ACK, a response or an error) from the adapter. An action with resolvers on a tick land comes back pending, and a task answers it later. The fence: no answer of an old connection reaches a later connection that took the same `SessionID`, also though the ID contract (#652) says a transport never reuses one.

**The ticket** (`actionResponseTickets`, a `GenerationTable<ActionResponseKey>`, TA:623):
- **issued** per request, at `handleActionRequest`'s entry, reusing the session's live ticket or issuing one (TA:7385);
- **ended** in `endSessionOwnState` (TA:1630), which also cancels and drops the session's pending tasks (:1631). Two callers: the disconnect's act (TA:1688) and a join end that found its connection closed (`joinEndUndoClosed`, TA:3986);
- **checked** in three layers:
  1. the pending task's registration, in the segment `submitAction` returned in (TA:7476): a disconnect during that await means no task is tracked;
  2. the pending answer, after its hold `.actionResponse` (TA:7494, 7496): a stale task answers nothing and untracks nothing;
  3. each send, in the send's own segment (`ifCurrent`, TA:7629 for a response, TA:7736 for an error), so a send after an await is still fenced.

**The rows that pin it** (TransportAdapterActionJobTests): `disconnectDropsPendingResponses` (:260), `staleAnswerAfterReconnect` (:283, M2's q2), `disconnectDuringSubmitReturn` (:325), `staleIntakeAnswer` (:347, both arguments).

**Which layer stops which race** (P12 at main 7d11329f6, macOS debug; each mutant built and run on the four rows, then reverted):

| Mutant | `disconnectDropsPendingResponses` | `staleAnswerAfterReconnect` (q2) | `disconnectDuringSubmitReturn` | `staleIntakeAnswer` (both) |
|---|---|---|---|---|
| none (control) | ✔ | ✔ | ✔ | ✔ |
| M2-e: the end not called | ✔ | ✘ :313, :318 (A's answer reaches the new connection) | ✘ :339 (a task is tracked for the ended connection) | ✘ :369 ×2 |
| M2-f: layer 2 removed | ✔ | ✔ | ✔ | ✔ |
| M2-s: layer 3 removed | ✔ | ✔ | ✔ | ✘ :369 ×2 |
| M2-fs: layers 2 and 3 removed | ✔ | ✘ :313, :318 | ✔ | ✘ :369 ×2 |

What it says:
- **The end is the one load-bearing write.** Without it the old request's ticket stays current, and the new connection's request reuses it (`ticket(for:) ?? issue`), so every check passes for the old answer.
- **Layers 2 and 3 back each other up for a pending answer's send**: either one alone drops it (M2-f and M2-s green on q2; M2-fs red). **An intake's answer has only layer 3**: it is sent from `handleActionRequest` after `submitAction`'s await, with no task, so M2-s alone turns `staleIntakeAnswer` red.
- **Layer 2's own case is the work before the send.** Past the guard, a stale answer is still counted (`incrementActions`, `incrementErrors`) and encoded, and an encode failure ends the land (`submitNotedFailure`): a stale answer of an ended connection would fail a land that every live session still uses. Layer 3 checks only the send. No row pinned this. P13 adds one: a stale failed answer, held at `.actionResponse` across the disconnect, with the error reply's encode faulted; the output gate must stay open. At main 7d11329f6 it is green as is and red under M2-f (`TransportAdapterActionJobTests.swift:391`, `!f.adapter.outputGate.isClosed`). So layer 2 is necessary, and M2's core shape keeps a check before the answer's encode, not only at the send. M2's PR adds P13's row to the suite.
- **Layer 1** (the registration check) has no row of its own: under M2-e, `disconnectDuringSubmitReturn` goes red at the task count, which is layer 1's effect, but no mutant removes layer 1 alone. M2's revision either adds that mutant or folds the layer into the core's shape.

For M2's shape: a core fence must end at the same two sites (the disconnect's act and `joinEndUndoClosed`), and it must check in the send's own segment, because both the pending answer and the intake's answer reach the send after an await. Note: under #546 B3-3d 1c-2c and 1c-2d, `joinEndUndoClosed`'s end moves into the join answer's decision; M2's revision re-reads that end site by meaning on the code after them, not by this line.

### 5.2 M2: the fence by connection, not only by ID (rev 4, P14 at e8d26866f)

**Where the ticket's end is now** (a grep survey at 5698d7182, 1c-2d's head; the LSP returned no references for the table there, so this survey is grep-based): `actionResponseTickets` (TA:631) has one writer that ends it, `endSessionOwnState` (TA:1641), with two callers: the disconnect's act (TA:1699) and `joinEndUndoClosed` (TA:4237). Since 1c-2c the second runs synchronously in the join answer's decision (`decideJoinAnswer`), not as a lane item; the end itself is unchanged. The issue (TA:7652) and the three checks (TA:7743, 7763; 7896, 8003) are as in §5.1.

**The gap.** The disconnect's act checks its connection's generation first (#911): when the adapter has registered another connection under the ID since, it changes nothing, and so it doesn't reach `endSessionOwnState`. The old connection's action ticket then stays current. A request of the newer connection reuses it (`ticket(for:) ?? issue`), and the old connection's pending answer passes all three checks. Its send is stamped with the newer connection's generation, so even a transport that tells connections apart delivers it there.

**P14** (red ×3 at e8d26866f, macOS debug): S1 joins at generation 1; its held action A's answer is held at `.actionResponse`; a newer connection registers under S1 at generation 2; the old disconnect, by generation 1, is a no-op (S1 stays joined); A's answer is released. `TransportAdapterActionJobTests.swift:315`: `f.answers(for: s1) == baseline` fails, A's answer reached the newer connection.

**Reach.** P14 models the newer connection with `registerSession` (package API, no production caller). Through the router, the same window refuses the newer connection's join while the old membership stands (#1159, #1469: `ReusedIDWhileTheOldDisconnectIsInFlightTests`), so the old disconnect then ends the ticket. Whether a router path can register a newer connection of the **same** player under the same ID before the old forward lands is P15 (rev 4.1): it can't. The rejoin, authenticated as the same player or naming it, is answered `JOIN_DENIED` while the old membership stands; the adapter's generation for the ID stays the old one (`adapterBeforeForward=Optional(1)` while the transport's is 2); the old forward then ends the membership and the generation (`adapter=nil joined=false members=[]`). Green ×3 at main 18830704a and at 5698d7182 (1c-2d doesn't change the window: the session's own lane still orders its items, and the refusal is the same). **So the gap has no production reach**: P14's newer connection is `registerSession`'s, which no production code calls.

**A takeover by another session ID** (Review's P16 on rev 4.1, review 6352601308). P15 covered only the same ID. Review probed the other case: s1's action A held at `.actionResponse`; s2 takes p1 over through `performJoin` with a verified session and sends B; then A is released. Result, ×3, with and without s1's disconnect landing first: `end: s1=[] s2=["B"]`. A's old answer reaches no one, and since the ticket is keyed by session ID, s2's requests never share s1's. Its limits: the run went through the adapter's join (the router's call), not through the router itself, and it doesn't say which layer drops A.

**The fix's shape, if the gap ever gets a production caller: one more end, where the connection changes.** Not scheduled (rev 4.1). P12 showed the end is the load-bearing write. The gap is a missing trigger for it, not a missing check. So:
- **(a), proposed:** wherever the adapter writes a session's connection generation to a different value (a newer connection's registration or bind under the same ID), it first ends the old connection's own state (`endSessionOwnState`'s per-connection part: the action ticket and pending tasks, the session ticket, the inbound drain, the lag state), in that same segment. The later no-op disconnect then has nothing left to end. This covers every per-connection fence at once, not only actions.
- **(b), not proposed:** key the action ticket by connection (`ActionResponseKey(sessionID, generation)`) and compare generations at each send. It fences actions only, and leaves the session ticket, the drain and the lag state of the old connection standing in the same window.
- **Acceptance:** P14's row, kept (`q2g`), green under (a) and red under a mutant that skips the new end. Plus §5's q2, unchanged.
- **What protects it now:** `registerSession` stays test-only (no production caller; its doc marks it so). A production caller would reopen the gap, so adding one takes (a) and q2g with it. `scripts/check-register-session-callers.py` refuses such a caller (rev 5.3). The public `performJoin(connectionGeneration:)` of the same player on a joined session doesn't replace the generation (P19).
- **Owed only if (a) is ever scheduled:** the sites that write a session's generation (`connectionGenerations[...] =`), listed by meaning, with which of them can replace a live connection's value.

### 5.3 M2's shape (rev 6, read at main ca33e7d64)

Rev 6 picks M2's shape for actions (A18) and client events (A19) and answers §5's open questions where the code settles them. The others rest on probes (P20, P21) or are marked as assumptions. Line numbers are from main ca33e7d64.

**What runs today** (TA = `TransportAdapter.swift`):
- **The frame chain awaits the intake.** NIO's inbound chain awaits `onMessage`, which goes through `dispatchInbound` (TA:4237), the routing table and `handlePlayerMessage` (TA:4350), to `handleActionRequest` (TA:7461). That function awaits `keeper.submitAction` (TA:7482), so a session's next frame isn't routed until this action's intake has returned. An event awaits `keeper.handleClientEvent` the same way. A14's per-session order rests on this await.
- **The intake's answer** (`.completed`) is counted, profiled (an `await`), encoded and sent from actor code after that await. The ID ticket is checked in the send's segment (`ifCurrent`, layer 3).
- **A pending answer** (`.pending(sequence)`) gets a `Task` (`trackActionResponse`, TA:7534). The task awaits `awaitActionResult`, then hops back to `finishActionResponse` (TA:7573), which mutates `actionResponseTasks` after its awaits. That mutation is the reentrancy rule's case M2 exists for.
- **The end.** `endSessionOwnState` (TA:1607) ends the ID ticket and cancels the session's tasks. Cancelling a task cancels its `awaitActionResult`, whose `onCancel` cancels the job (#1004): the action isn't applied, and the `.ignoresCancel` call still reads the slot (`KeeperOwner.swift:370`). Today `endSessionOwnState` has two callers: the disconnect's act and `joinEndUndoClosed`. Since 2e the second runs inside the join answer's decision.
- **Events.** A tick land queues the event (`.admitClientEvent`, a query); a tickless land returns after its input turn. An error reply is sent only while the membership stamp is still the one the event came in under, checked in the reply's segment after the hold `.clientEventErrorReply` (#1039). An event has no pending phase.

**The shape.** Two machine-level requests per action, keyed per action instance, as M1's drain is (§2.2, P18). Not a flow: the instance's state (the sequence, whether its connection ended) is written by the steps between its requests, and a flow's gate reads the model read-only (P18). The pieces:
- **Key `.action(UInt64)`**, one per action request. The model holds `actions[UInt64]: ActionInstance{sessionID, requestID, envelope's type, handleStart, phase, connectionEnded: Bool}` and an index `actionsBySession[SessionID]: Set<UInt64>`. `phase` is `submitting` or `awaiting(sequence)` (Codex F1 on #1621). Two different ends, named apart from here on: **marking** an instance (`connectionEnded = true`, the connection ended; the instance stays until its result) and **ending its key** (`turn.end(.action(id))`, which cancels a worker in flight and makes its result late).
- **The intake stays on the frame chain.** `handleActionRequest` becomes a call, `coreSendAndWait(.actionReceived(...), cancellation: .ignoresCancel)` (a `.cancelsCall` call would be withdrawn or answered early, `TurnActor.swift:58–88`; Codex Q1). Its step starts the key and requests `.actionSubmit(id, envelope, caller)`. The step answers the call with `reply(to:_:after:)` naming the submit request, so the reply is published once that request's completion step (`.actionSubmitted(id, Result<ActionSubmission, Error>)`) has ended, or the request was abandoned (**verified**, by reading: `Turn.swift:332–343`). The chain waits exactly as long as it does today, and row m2-1 pins it.
- **The intake's answer is emitted from the result's step.** That step checks the instance (not `ended`, and its key live) **before** it counts and encodes. This is layer 2's job, and the reason is P13: a stale answer whose encode fails must not end the land. The step then emits an output `.sendActionAnswer(...)`. `flush` encodes and enqueues it in the step's own segment, so layer 3 becomes the same segment as the check. An encode failure closes the output gate and notes the failure there (`closeAndNoteOutsideTurn` is synchronous). The submit that wakes the keeper becomes an untracked `run(.landFailureSubmit)`: the encode runs in `flush`, so `flush` posts `.actionEncodingFailed` (a `send` inside the segment), and that input's step runs it (rev 6.1, as step 1 built it). Profiling becomes an untracked `run` too; it never gates the answer. `closeAndNoteOutsideTurn` is legal in `flush`: it closes the gate and calls the keeper's nonisolated `notePendingFailure`, and neither is an adapter-core entry (Codex Q3). **A deliberate behavior change for the intake's answer** (Codex F2): today a stale intake answer is encoded before its ticket is checked (TA:7671–7674, 7768–7770), so a stale answer whose encode fails ends the land. M2 checks first and drops a stale intake answer unencoded, as P13 requires for a pending one. Row m2-7 pins both intake outcomes with the encode faulted: the output gate stays open.
- **A pending answer is a second request** on the same key, requested in the intake's result step: `.actionAwait(id, sequence)`. Its result, `.actionResult(id, Result<InputOutcome, Error>)`, is answered like the intake's, then the key ends. The answer's output is emitted before that end: `emit(_:for:)` drops an output whose key isn't live (`Turn.swift:321–329`). There is no `Task` and no `actionResponseTasks`. `pendingActionCountForTesting` counts the session's instances in `awaiting` only, read through `actionsBySession`. Today it counts the tracked pending tasks (TA:5320–5323), and a `submitting` instance has no such task (Review's D3 on #1621).
- **The end, by meaning.** One query, `.actionsEnd(SessionID)`, run where `endSessionOwnState` runs today (the disconnect's act, and the join decision's undo). It marks the session's instances. For each instance in `awaiting` it also ends the key and retires the instance, and that end cancels the `perform` (structured cancellation, `TurnActor.swift:25–36`). The cancelled `awaitActionResult` then cancels the job and reads the slot, as today's `task.cancel()` does. **An instance in `submitting` is marked, its key kept**: today the intake isn't cancelled by a disconnect (it runs on the chain, uncancelled), and M2 keeps that. Its result step finds it marked. For `.completed` it drops the answer. For `.pending(sequence)` it requests `.actionAwait(id, sequence)` and ends the key in the same step. The worker is still launched, already cancelled (P20), so `awaitActionResult` cancels the job and reads the slot. That is today's `trackActionResponse` path for a stale ticket (`task.cancel()` right after the task starts). This answers §5's **pending-sequence consumer** question (M3) by construction.
- **The lifetime invariants** (Codex Q2, must-fix on #1621):
  1. every instance has a phase, `submitting` or `awaiting(sequence)`, besides its mark;
  2. a terminal intake result (`.completed` or a failure) always retires the instance: it is removed from both indexes and its key ends exactly once, whether its answer was emitted or dropped;
  3. every pending sequence gets exactly one consumer. A marked instance with a live key uses P20's request-and-end;
  4. a late result (its key already ended) never sends, encodes, ends a key or retires an instance: whatever ended its key retired the instance in that step. It only does the completion accounting, which is keyed by the await and needs no instance.

  | Result, in its step | not marked | marked |
  |---|---|---|
  | intake `.completed` | answer emitted, retired, key ended (1 answer, 0 slots) | dropped, retired, key ended (0, 0) |
  | intake failure | error emitted, retired, key ended (1, 0) | dropped, retired, key ended (0, 0): a failed submit after a disconnect (row m2-8) |
  | intake `.pending(seq)` | `awaiting(seq)`, `.actionAwait` requested on the key (0 now; 1 slot later) | `.actionAwait` requested, the key ended and the instance retired in this step (0, 1 slot: P20) |
  | await success or failure | answer emitted, retired, key ended (1, 1) | not reachable: marking an `awaiting` instance ends its key, so its result is late |
  | any result, key already ended (late, `handleLateResult`) | completion accounting only (0 answers; the slot was read by the worker). It needs no instance: the count is keyed by the await, and the instance was retired when its key ended | the same |

  An await's result is never `.pending`: it carries `InputOutcome`. A late intake result (`.completed` or a failure) can't arise from the two end sites: neither ends a `submitting` key. It would only arise from a global stop, below.
- **Identities** (M5). The answer's guard stays the connection's, by `SessionID`, ended at the same two sites; A17's sender ticket stays the keeper's intake fence. q2g's connection-generation gap stays out of scope: rev 5.3's lint (#1619) keeps its only replacing writer in tests. The event error reply keeps the membership-stamp check (#1039) where it is today, in the enqueue's segment (rev 6.1, §5.4). A `LandInputRejection` still produces no reply (TA:4453–4461).
- **q1 and q2.** q2 (`staleAnswerAfterReconnect`) holds by the end above. q1 (an ACK held across a same-connection keeper-only leave and rejoin is delivered) holds because the guard is the connection's, not the membership's, and a keeper-only leave doesn't reach the adapter. **q2's generation across the router (M6)** isn't needed for M2: the fence stays by ID, ended at the disconnect. The router's generation question belongs to q2g's (a), which isn't scheduled.
- **Events.** Superseded by rev 6.1 (§5.4): events stay as they are, and step 1 changes no event code. Rev 6 had `.clientEventReceived` as a call on the action's pattern; §5.4 keeps it as the alternative not taken.
- **A disconnect while the intake is held** (row d1). Today the adapter awaits the keeper for the intake, so the adapter's executor is free, and a disconnect runs while the intake is held. P21 shows this with the existing row `disconnectDuringSubmitReturn` (the submit held at `.actionSubmitted`, inside the keeper facade). A hold before the keeper's intake (its initialization wait, a freeze, a tickless turn) has the same shape on the adapter's side, an await on another actor, but no hold point sits there. That case is an **assumption** argued from this shape, not probed. Under M2 the intake is a request, the core is free while it is out, and the disconnect steps; row d1 is P21's case on the core.
- **The completion count** (S6; Codex Q5, must-fix on #1621). Today's `actionResponsesFinished` counts **pending answers only**, sent or dropped, and is bumped after the `.actionResponse` hold, before the stale check (TA:7581–7583). Immediate intake answers aren't counted: `outOfOrderResponses` waits for count 1 to see B while C has already answered. M2 keeps that contract exactly. The count is bumped once per `.actionAwait` whose worker has returned, after the hold, wherever its result steps: in the await's result step, or in `handleLateResult` for an await whose key had ended. It is never bumped at a key's end, and never for an intake. The count reaches the actor's waiter table, which keeps its registration callback and cancellation contract (TA:7618–7659), through an output under a key started once and never ended (as `.joinAnswers` is): a late result can't emit under its own ended key. The reason it isn't a core barrier: the prototype's barrier broke `DifferentialHarnessHooksTests:302`, since a cancelled waiter must not report its registration (P23). It is not the core's idle state.
- **The hot path** (S4), per action: one `sendAndWait` hop onto the core, one request out and one result in, plus a second request for a pending action. That replaces today's direct `await submitAction` and, for a pending action, the `Task`. **Assumption:** the overhead is of the order of M1's step-4 read per frame. It is measured after merge (the A/B rule), not gated.
- **The synchronous-intake fallback** (Review's should): not taken. The intake stays an awaited request, so M2 doesn't depend on #1534's declared call.

**The hold windows under M2** (Review's S1 on #1621). A step is synchronous, so a hold that sits after an await today moves to the worker side: after the worker's await, before its result is filed. Census at main ca33e7d64 (`grep -rnE '(on|at)\(\.<hold>'` over `Tests/`, plus the differential harness's `.adapter(...)` steps). Most of the 47 `.actionResponse` matches are the message kind (`TransportMessage`, `case .actionResponse`) or the failure stage (`LandFailurePosition.Stage.actionResponse`); M2 changes neither.

| Hold or hook | Window today | Window under M2 | Uses (file: count) |
|---|---|---|---|
| `.actionResponse` | `finishActionResponse`, after `awaitActionResult` hopped back, before the ticket check and the send | the await's worker, after `awaitActionResult` returns, before `.actionResult` is filed. A disconnect in the window ends the key, so the result comes back late and is dropped: today's stale check, by the key. The hold is reached also by a cancelled worker: the worker never returns early on `Task.isCancelled`, which would skip the slot's read and the stale-answer rows (Codex Q5) | `TransportAdapterActionJobTests`: 1, `ClosedGatePendingFailureTests`: 1, `DiffScenarios` (`.adapter(.actionResponse)`, arm, reach, release): 4 |
| `.actionSubmitted` | the keeper facade (`KeeperOwner.submitAction`), after the intake, before it returns | unchanged: it is the keeper's, inside the intake request's worker | `TransportAdapterActionJobTests`: 2 |
| `.clientEventErrorReply` | after `handleClientEvent` threw, before the stamp check and the reply | unchanged (rev 6.1, §5.4): actor code, after `handleClientEvent` threw an error that gets a reply (not a `LandInputRejection`), before the stamp check and the enqueue | `JoinPendingInboundTests`: 1 |
| `waitForActionResponsesFinishedForTesting` | an actor-side counter, bumped in `finishActionResponse`'s `defer`, with waiters that report their registration | the count is bumped in the result's step and in `handleLateResult` (an await whose key ended), and fed to the actor's waiter table by an output under a key that never ends, as `.joinAnswers` is. The waiter keeps its contract (registration callback, cancellation) | `TransportAdapterActionJobTests`: 6, `DifferentialHarnessHooksTests`: 7, `DiffRunner`: 2, `ActionJobReplayOrderTests`: 1, `ClosedGatePendingFailureTests`: 1, `JoinPendingInboundTests`: 1 |

A prototype checked the first row (P23). It is a patch at main ca33e7d64 that builds §5.3's pending half: the await as a request keyed per await, `.actionsEnd` ending those keys, and the hold in the worker. The intake stayed actor code. The patch is attached with its script and output. Run on the development Mac (macOS debug), `TransportAdapterActionJobTests`, `ActionJobReplayOrderTests`, `ClosedGatePendingFailureTests`, `JoinPendingInboundTests` and the lint suites stayed green unchanged, with `.actionResponse` moved into the worker: `disconnectDropsPendingResponses`, `staleAnswerAfterReconnect`, `disconnectDuringSubmitReturn` (the abandoned path, P20) and JoinPendingInbound's "a drained action waits in its resolver … never applied", where the key end's cancel is what stops the action. A barrier in place of the waiter table broke `DifferentialHarnessHooksTests:302` (a cancelled waiter must not report registration), which is why the table keeps the actor's waiters.

> 2026-12-16, #1630: The maintainer confirmed that delivery at teardown is not a contract. P22 and m2-5 pin eligibility only. The action ends, its slot is consumed, and its key ends once.

**Teardown and the core's stop** (S2: a third ender). Today the land's teardown (`endSessionTicketsForTeardown`, TA:2279) ends the session tickets and the inbound queues, but no action ticket and no action task. A pending job is then rejected by the keeper's drain, and its task answers, while the session's connection is still open. P22 verifies it (below), and row m2-5 pins it. M2 keeps today's behavior: the teardown ends no `.action` key, and the session's disconnect, when the transport closes it, ends them (`.actionsEnd`). The adapter's core has no stop: no `endAll` call exists in `SwiftStateTreeTransport`. A worker in flight keeps the adapter alive until its result has stepped (`TurnActor.swift:5–10`), and the keeper's teardown returns every await (the rejection), so nothing is left waiting. P22 settles it (×3 at ca33e7d64): today a pending action is answered at teardown. After `forceShutdown` the adapter's teardown has run, the session still gets A's error reply (`error:A`), and the slot is read. M2 keeps it, since the teardown ends no `.action` key; row m2-5 pins that answer. **A global stop** (Codex Q4 and F5): `Turn.endAll()` abandons every request and refuses new keys (`Turn.swift:106–137`), so an intake still out at that point would publish its deferred reply on abandonment (`Runtime.swift:322–325`), and a `.pending` sequence returned after it could start no consumer. The adapter calls no `endAll` today. M2's rule: any future global stop first retires the outstanding intakes, by awaiting them or by a consumer that needs no key, and that change brings its own row. M2 adds none.

**The dispatch checklist's rows** (S3):
- **Sources read:**
  - this plan's §5, §5.1 and §5.2;
  - `Notes/solutions/2026-11-28-an-abandoned-request-whose-worker-isnt-cancelled-keeps-its-actor.md`: the key end cancels the await's worker, which M2's end rests on;
  - `…/2026-11-27-a-core-step-reads-the-drivers-task-not-the-callers.md`: cancellation is read in the worker, never in a step;
  - `…/2026-11-04-same-session-frames-overtake-each-other.md`: the answer now enqueues from `flush`, so its order against the session's sync frames is a row (m2-6: an action's answer comes after the state it reports);
  - `…/2026-12-16-a-loop-that-writes-between-requests-is-not-a-flow.md` (P18);
  - `AbandonedWorkerCancellationTests.swift:192` (P20);
  - #1004 (the await's `onCancel` cancels the job), #1039 (the event reply's stamp), and M1 1c1332c93 and M4 566ff8eee as the precedent for per-instance keys and barriers.
- **Reach:**
  - The adapter has one entry for each: an action reaches `handleActionRequest` and an event `handleClientEvent`'s call, both only through `handlePlayerMessage` (`MessageRoutingTable.swift:44`). Every frame source reaches that by `dispatchInbound`: the direct path, M1's drain, the router's `onRoutedMessage` and the benchmark handle's `onMessage`.
  - Untouched, because they call the keeper, not the adapter:
    - `KeeperTestHarness` (`KeeperTestHarness.swift:381`);
    - `DeterminismCheck` (`:431`, `:440`);
    - the benchmarks' `handleActionEnvelope` (`TransportAdapterSyncBenchmarkRunner`, `TransportAdapterConcurrentStabilityBenchmarkRunner`, `KeeperStepBench`).
- **`actionResponseTickets`:** removed by M2. The instance in the model and its key replace it: the intake's result step reads the instance, and `flush` sends in that step's segment. So today's three layers (the registration, the pending answer, the send) become one check in the step. The failure stage `.actionResponse` stays.

**Rows** (M2's PR; red first where today's code allows):
- m2-1: the intake call answered in its result's step. Two actions and an event from one session reach the keeper in arrival order, also across M1's drain: an action held inside a drain, an event arriving during that hold, and an action arriving after the final pop (Codex Q1). A14 rests on this.
- m2-2 = P13's row, kept: a stale failed answer with its encode faulted leaves the output gate open.
- m2-3: an intake held at `.actionSubmitted` across a disconnect returns `.pending`. The job is cancelled and its slot read, with no instance left: `disconnectDuringSubmitReturn`, extended with `actionsBySession` empty.
- m2-4: a disconnect with two awaits in flight. Both perform tasks are cancelled, both slots read, nothing sent: `disconnectDropsPendingResponses`.
- q1, q2: as above.
- d1: P21's case as a row.
- m2-5: a pending action at the land's teardown (P22's case): its session gets the answer (the keeper's rejection), and the slot is read.
- m2-6: an action's answer comes after the state frames it reports, per session (2026-11-04's class).
- m2-7: a stale intake answer, success and failure, with its encode faulted: the output gate stays open (F2's change).
- m2-8: a failed submit after a disconnect: the instance is retired, its key ended once, nothing sent (Q2).
- m2-9: the completion count's contract: `outOfOrderResponses` (an immediate answer isn't counted), a dropped stale await counted after its hold, and `DifferentialHarnessHooksTests`' registration rows, all unchanged (Q5).

**Mutants for the cloud:**
- the result step's check moved after the encode (m2-2 red);
- the end not marking intake-out instances (m2-3 sends or leaks a slot);
- the abandoned job's await not requested (m2-3: the keeper's slot isn't read, `slots == 1`).

**M3: land-failure closes (A30).** *Superseded by `2026-12-14-m3-land-failure-on-core.md` (rev 1: step 1's rows, merged as #1566; rev 2: step 2 under B3-1c).*
- **Shape:** the per-session state ends in a core step.
- **Open questions:**
  - **Completion, not acceptance** (M7). The keeper awaits `landDidFail`, then destroys the land (`KeeperDrainFlow.swift:88, 97–126`). The call must return when the closes complete, not when an input is accepted.
  - **Both branches.** The host branch (`landFailureHook`) and the direct branch.
- **Probe owed:** a held close against the destruction, on the host path and on the direct path.

**M4: the debug freeze (A29).**
- **Shape:** a core key for the freeze, with the settle as a request.
- **Open questions** (M8):
  - The freeze is reference-counted, with a shared settle and a restartable timer (TA:7497–7554, 7622–7687, 7744, 7774–7855).
  - One generation of the freeze key can't tell an old timer from a new one within the same freeze.
  - To specify: the timer's identity, the settle's waiters, a release during the settle, and a refreeze across a resume.
- **Probe owed:** the freeze's timer and settle orders.

**The replay table** (M9, for M2–M4 and the in-step calls M1 touches). Under the replay lens (#612), every in-step cross-machine call needs a row:
- the sync and settle port calls (`+LandKeeperTransport.swift:86–108`);
- admission and retirement (`LandKeeperTransport.swift:97–156`);
- the flip-started drain (M1's `core.send`, §2.2);
- the encode failure that posts the keeper's failure (TA:7331–7343, 7356–7370, 7438–7450).

**M1's row:** its `send` from the keeper's step is a host-side enqueue, not a keeper entry, and the replayed keeper doesn't need it. That is an **assumption**, which M1's PR settles against #1534's rule for the in-step calls.

### 5.4 M2 step 2: client events (rev 6.1, read at main 4dfad41bb)

**Decision first.**
- **Q-E1: do client events move onto the core?** Recommendation: **no.** Step 1 moved actions because a pending answer's `Task` changed `actionResponseTasks` after its awaits. The event path has no such write. After `handleClientEvent`'s await it reads the membership stamp and, on a match, enqueues the error reply, in one segment. That is the rule's helper for code outside turns: a stamp captured before the await, checked in the act's segment. Moving events would cost a hop, a request and a result per event on the hot path, and would add no fence the event lacks.
- **Q-E2: what does step 2 still owe?** The order across kinds. Since step 1, an action's intake is a core call that the frame chain awaits until the call's reply, which `reply(to:_:after:)` publishes after the submit's result step. An event is a direct `await keeper.handleClientEvent`. Both are awaited on the same chain, so a session's next frame is routed only after the previous one's await has returned. Row m2-1, on step 1's branch, pins it across M1's drain (P25).
- **Q-E3 (for the owner, not M2): the event reply's encode failure is silent.** `try?` drops the reply (TA:4520–4522), while an action's error reply that fails to encode ends the land (#691). Recorded here; M2 doesn't change it. That silence is also what keeps a server-ended session's event reply harmless (the server-end paths under "Existing mechanisms"). If the owner makes the event reply's encode failure end the land, the same change needs a fence before the encode that covers every server-side end in the table below. Otherwise an unencodable reply to, for example, a lag-closed session would fail the land. `endedSessions` alone isn't that fence: it misses the overflow close's fallback, and an evicted tombstone. #1632's own check is different. At f439a6973 it is the instance's `connectionEnded` and its key's liveness (`AdapterMachine+Actions.swift:81–90`), which a lag close doesn't set. Review's F2 fold on #1632 adds an `endedSessions` check in `flushActionAnswer`. The probe belongs to the change that answers Q-E3.

**What runs today** (TA = `TransportAdapter.swift` at 4dfad41bb; the lines are the same as at 92d9d9ca3):
- `handlePlayerMessage` → `.event` (TA:4424) → `try await keeper.handleClientEvent(..., ticket: admitted.ticket)` (TA:4446). A tick land queues the event (`.admitClientEvent`, a query). A tickless land returns after its input turn, or throws the handler's error (`KeeperOwner.swift:386–400`).
- A `LandInputRejection` is logged at debug and gets no reply (TA:4453–4467).
- Any other error is classified (`.eventInvalidPayload`, `.eventHandlerError`). Then the hold `.clientEventErrorReply` (TA:4502); the membership stamp compared with the admitted one (TA:4503, `MembershipCoordinator.swift:182`); on a match the reply is encoded with `try?` and enqueued (TA:4520–4522).

**The checklist's rows.**
- **Sources read:**
  - TA:4424–4527; `KeeperOwner.swift:386–400`; `MembershipCoordinator.swift:177–196`;
  - #1039 (773bd6cbc), the stamp check;
  - `JoinPendingInboundTests.swift:1029` (`clientEventErrorReplyAcrossRejoin`, both arguments);
  - §5.3, whose "Events" bullet this revision supersedes;
  - step 1's branch `feat/1312-m2-actions` at f439a6973: `handleActionRequest` awaits `sendAndWait(.actionReceived(...), cancellation: .ignoresCancel)`, and its row "M2-1 and M2-6: intake orders a drained action, queued event and direct action, with sync before ACK" (`JoinPendingInboundTests.intakeAcrossDrain`) is m2-1. The branch changes no event code;
  - `Notes/solutions/2026-11-04-same-session-frames-overtake-each-other.md`: the per-session order the chain's await keeps.
- **Reach:** every event reaches `handlePlayerMessage` through `MessageRoutingTable.swift:44`, from `dispatchInbound`: the direct path, M1's drain, the router's `onRoutedMessage` and the benchmark handle. `DeterminismCheck` (`:440`) calls the keeper directly and is untouched.
- **Precedent:** an enqueue from actor code after an await, guarded by a ticket or stamp captured before it, is how the adapter's outside-turn replies work (#1039; `enqueueOutbound` has 11 call sites in `SwiftStateTreeTransport` at 4dfad41bb). Step 1's action answer moved to `flush` because its pending phase needed a `Task`. An event has no pending phase.
- **Who can trigger it:** a network client. It sends an event whose handler throws, or one with an invalid payload, then leaves and joins again while the reply is held. That is `clientEventErrorReplyAcrossRejoin`'s case (P24).
- **Existing mechanisms:** two guards already exist and M2 adds none. The keeper's intake fence (A17's sender ticket, `admitted.ticket`) refuses an event from an ended membership before a handler runs. The membership stamp fences the reply.
- **The reply after a server-side end** (Review's E1 on #1633, read at 4dfad41bb; #1632's G3 is the same question for actions). Each path that ends a session from the server's side:
  - **Supersede** (`endSupersededSession`, TA:2742): `invalidateMembership` and `unregisterSession` (TA:2757–2758) leave `currentMembershipStamp(for:)` nil, so the reply is dropped before its encode.
  - **Lag close** (`endAndCloseSession`, TA:5602): the membership is untouched, so the stamp still matches. The reply is encoded with `try?`, then `enqueueFrames` drops it by `endedSessions` (TA:5615 inserts it; `TransportAdapter+Outbound.swift:56` filters). That costs one wasted encode. An encode failure is silent (Q-E3).
  - **Land-failure close:** if the stamp still matches, the reply is encoded, then blocked by the output gate, which closed first (`enqueueFrames` returns at `TransportAdapter+Outbound.swift:41`).
  - **Outbound writer ceiling** (`TransportAdapter+Outbound.swift:76–110`; Codex Q3 on #1633): the sessions the dropped frames addressed go into `endedSessions` and get a detached close, and their membership is kept. The reply is encoded, then dropped by `endedSessions`, as for the lag close.
  - **Inbound overflow during the post-join drain** (`queueBehindDrain`, TA:4195–4215; Codex Q3): an event can be in the drain's awaited dispatch when a later frame goes over the bound. If the overflow error encodes, `sendFinalFrameAndClose` puts the session in `endedSessions` (`TransportAdapter+Outbound.swift:146–163`), and the reply is encoded, then dropped. If it doesn't encode, the fallback sets only `inboundClosedSessions` and closes detached (TA:4199–4215). The reply then passes the stamp check and the enqueue's filter, and is enqueued before the disconnect's leave act. Whether it reaches the client is **unprobed**.
  - **A close that reaches the adapter as a disconnect** (the router's leave worker, `LandRouter.swift:575–591`; a transport close such as NIO's pong timeout): once the leave act has run (TA:1683–1698), the stamp is gone, and the reply is dropped before its encode. A reply that resumes before the leave act passes the check, as any outbound frame to a closing connection does.
  - **Any of the `endedSessions` paths after the tombstone's eviction** (the set is bounded, `TransportAdapter+Outbound.swift:372–392`): the reply is encoded and enqueued, as in the overflow's fallback.

  So events don't have #1632's G3 harm (an unencodable answer for a server-ended session failing the land) only because Q-E3's failure is silent. The answer to Q-E3 has to carry with it a fence that covers every row above, not only `endedSessions`. A reply that reaches a closing connection is today's behaviour for every outbound frame; the stamp exists to keep a reply from a *new* membership (#1039), and M2 doesn't change that.
- **Claims need evidence:**
  - "Today's event error reply is dropped across a rejoin, and sent without one": **verified**, P24.
  - "A session's actions and events reach the keeper in arrival order on step 1's branch": **verified**, P25 (m2-1 at #1632's head).
  - "After its await the event path writes no adapter state except the guarded enqueue": by reading TA:4446–4523. The lint below would make it a check.

**Alternatives.**
- **Move** (rev 6's shape): `.clientEventReceived` as an `.ignoresCancel` call answered by `reply(to:after:)`, with one request `.clientEventSubmit` per event and its key ended at its result. `.clientEventErrorReply` would move to the worker and the stamp check to `flush`. No end site is needed: ending the key at a disconnect would make the result late and drop the reply, which the stamp check already does. Not taken, because of the per-event cost and because it adds no fence.
- **A lint** that refuses an adapter state write after an `await` in the event branch would keep "stay" honest. Not taken in M2: the branch has one write, guarded by the stamp, and a lint over a function body needs a Swift parse that the repository's lints (line and lexeme matches) don't do. No compile-time form exists, because actor isolation allows the write.

**Testing the design.** There is no code change, so there is no new row. The two probes run existing rows as they are: P24 at main and P25 at step 1's head. Both are `#expect` rows; nothing here needs an exit test or a cloud run. Kept rows: m2-1 (step 1's PR), and `clientEventErrorReplyAcrossRejoin` (both arguments).

## 6. Pull requests

- **M1** comes after B3-3d PR 1c and #1522 merge. It rebases on 1c's joining record and its flip, which is where 1c moves the attempt's lifecycle and where the drain starts. M1 contains:
  - the drain flow, the model's queue, `InboundHolds.drain`, and the ends by `flowEnd(where:)`;
  - the removal of `inboundAfterFlip`, `startInboundDrain`, `inboundDrainsRunning`, the drain token, and the teardown's drain half.

  Its rows, red first where today's code allows:
  - m1: order across the deferral, the drain and its end, plus the read's A/B;
  - m2: a disconnect during the drain ends it. A hold sits between `perform`'s hop and `dispatchInbound`'s entry check, and the disconnect runs while the frame is held there. The frame isn't routed, and it is counted as dropped. Mutant: the entry check removed, so the frame routes for the ended session and m2 goes red;
  - m3: a rejoin under the same `SessionID` during an old drain; the old end doesn't touch the new queue (#1033's case);
  - m4: the drain started from the sync commit's in-step `send`, in both of `send`'s cases (the adapter's core idle, and inside its running segment). The drain's first pop comes before the adapter core's next input;
  - m5: both overflow policies;
  - B3-3's inbound rows, kept.

  Mutants for the cloud: the end by session instead of by instance ID (m3 goes red); the pop before the previous result (m1 goes red); the membership lane taken instead of `InboundHolds.drain` (a row with a held membership chain shows the drain blocked).
- **M2, M3 and M4** each get a plan revision first (§5). Then they follow in that order, before the `AdapterMachine` sub-structs.

## 7. Overlap with B3-3d PR 1c and #1522, by meaning

- **1c** owns the join attempt's lifecycle:
  - the joining record, which is M1's gate;
  - the flip, where M1's drain starts;
  - `failInTurnJoin` in `endSessionOwnState`'s disconnect segment, which is one of M1's ends.

  M1 rebases on 1c and re-reads those three places by meaning, not by line.
- **#1522** attaches a keeper's transport once. M1's in-step `send` happens inside the attached port's sync commit. With attach-once there is one adapter per keeper, so the drain's core is never ambiguous.
- **Neither touches** the ingress's checks or the routing table.

## Probes

Probes: none — rev 3's fold of Review on #1587 (s1, n1) moves §5.1's conclusion into M2's Shape bullets and adds a re-read note; P12 and P13 are its evidence.

Probes: P11 — `Notes/plans/probes/2026-12-14-action-reply-fence/P11-reply-fence-sites.sh`, output `P11-reply-fence-sites.out`, git grep at main 7d11329f6, no build (rev 3): §5.1's sites and rows. P12 — `Notes/plans/probes/2026-12-14-action-reply-fence/P12-reply-fence-mutants.sh`, output `P12-reply-fence-mutants.out`, at main 7d11329f6, built and run (macOS debug, Swift 6.4.2): §5.1's layer table. P13 — `Notes/plans/probes/2026-12-14-action-reply-fence/P13-answer-guard-row.sh`, output `P13-answer-guard-row.out`, at main 7d11329f6, built and run on another macOS machine (debug), relayed: layer 2's own case, M2-f red.

- `Notes/plans/probes/2026-12-14-action-reply-fence/P1-answer-sites.sh` through `P4-connection-scope.sh` (`.out`), rev 0 and rev 0.1: today's answer sites and fences.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P5-a-table-audit.sh` (`.out`), rev 1 at 2089e502: the source locations for §1.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P6-order-and-hot-path.sh` (`.out`), rev 1: NIO's chain, and the awaits an action and an event take.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P7-lanes-and-holds.sh` (`.out`), rev 2 at 2089e502. Answers §2.2's holds and §1's A3:
  - `joinStart` holds both lanes only through the keeper join's intake;
  - every membership item takes the session and land lanes;
  - the joining record is the per-attempt gate.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P8-flow-keys.sh` (`.out`), rev 2. Answers §2.2's end:
  - a host-ended flow key asserts;
  - `flowEnd(where:)` and `flowRelease(where:)` are the host's tools.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P10-dispatch-reach.sh` (`.out`), rev 2.1. Answers §2.2's dispatch and start:
  - the flows are built with only the keeper and transport ports;
  - `perform` runs the adapter's effects and routes a link's result by its seam;
  - `send`'s contract;
  - today's ticket check and dispatch start share one segment, and `dispatchInbound` has no check of its own.
- `Notes/plans/probes/2026-12-14-action-reply-fence/P9-inbound-path.sh` (`.out`), rev 2. Answers §2.1 and §2.3:
  - the ingress and its ACK bypass;
  - both overflow policies;
  - the drain's start from the sync commit;
  - the replacement guard and the ticket check;
  - the routing call;
  - the teardown's drain half;
  - the land failure's host branch;
  - `core.read`.

These are source-location probes (Codex nit). M1's behavioral claims are **assumptions**, each with the row that settles it (m1–m5). The behavioral probes Codex asked for (its P7–P14) belong to M2–M4's revisions (§5), except the lane and key questions, which P7 and P8 answer from the source. No build ran for this plan (plan only, by dispatch).

Probes: P14 — `Notes/plans/probes/2026-12-14-action-reply-fence/P14-q2-by-generation.sh`, output `P14-q2-by-generation.out`, at main e8d26866f, built and run on the development Mac (macOS debug, Swift 6.4.2): §5.2's gap, red ×3. The survey of the ticket's sites in §5.2 is a grep at 5698d7182, quoted inline.

Probes: P15 — `Notes/plans/probes/2026-12-14-action-reply-fence/P15-router-same-player-reach.sh`, output `P15-router-same-player-reach.out`, at main 18830704a and at 5698d7182, built and run on the development Mac (macOS debug, Swift 6.4.2): §5.2's reach through the router, green ×3 at both (no production reach).

Probes: none — rev 4.2 cites Review's P16 (review 6352601308 on #1599) in §5.2, with its limits; no new probe of this plan.

Probes: P17 — `Notes/plans/probes/2026-12-14-action-reply-fence/P17-m1-drain-rows.sh`, output `P17-m1-drain-rows.out`, at main 18830704a and at 5698d7182, built and run on the development Mac (macOS debug, Swift 6.4.2): §2.5's rows, green ×3 at both. The line numbers and the sweep's suspect list in §2.5 are a grep at 18830704a, quoted inline.

Probes: P17 — rerun for rev 5.1 with m1-end held at the last pop: `Notes/plans/probes/2026-12-14-action-reply-fence/P17-m1-drain-rows.sh`, output `P17-m1-drain-rows.out`, at main 0b6df54df and at 5698d7182, built and run on the development Mac (macOS debug, Swift 6.4.2), green ×3 at both. F1's mutant result is Review's (review 6352858218), quoted.

Probes: P18 — `Notes/plans/probes/2026-12-14-action-reply-fence/P18-drain-not-a-flow.sh`, output `P18-drain-not-a-flow.out`, at main 96b078601 (M1's base; the engine files are unchanged on M1's branch), git grep, no build (rev 5.2): why §2.2's drain isn't a flow of the engine.

Probes: P19 — `Notes/plans/probes/2026-12-14-action-reply-fence/P19-same-player-join-newer-generation.sh`, output `P19-same-player-join-newer-generation.out`, at main 55a2570a0, built and run on the development Mac (macOS debug, Swift 6.4.2), ×3 (rev 5.3): a joined session's same-player `performJoin` with generation 2 while its action's answer is held returns nil and leaves the generation at 1 (`generation before=Optional(1) after=Optional(1)`); the old disconnect then ends it (`joined=false generation=nil`), and the held answer doesn't reach the session (`answer A reached the session after the second join: false`). The lint itself, at this branch's head off main 1c1332c93: `check-register-session-callers: self-test passed`, then `check-register-session-callers: no caller outside Tests/`; before `Notes/` was excluded it listed six calls, all in plan probe sources (`2026-11-26-911-probe.swift`, the 2026-12-11 lane-deadline probes).

Probes: P20, P21 — `Notes/plans/probes/2026-12-14-action-reply-fence/P20-P21-m2-shape-rows.sh`, output `P20-P21-m2-shape-rows.out`, at main ca33e7d64, built and run on the development Mac (macOS debug, Swift 6.4.2), two existing rows run as they are, ×3, all green (rev 6). P20: `AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch` (both arguments, `cancel` and `end`): a request abandoned in the step that made it has its worker launched, cancelled (the row waits for its log line `returned b cancelled=true`, then `late b`, and expects no handle or open request left), so §5.3's abandoned pending job reads its slot. P21: `TransportAdapterActionJobTests.disconnectDuringSubmitReturn`: `onDisconnect` returns while the action's submit is held at `.actionSubmitted`, no task is tracked, and the keeper's counts end `(jobs: 0, slots: 0, started: 1)`. By reading, no build: `reply(to:_:after:)` (`Turn.swift:332–343`) publishes a call's reply once the named request's completion step ends, which §5.3's intake call uses.

Probes: P22, P23 — round 2 on #1621 (Review's S1–S3, Codex's Q1–Q6 and F1–F5), rev 6.
- **P22**: `Notes/plans/probes/2026-12-14-action-reply-fence/P22-pending-action-at-teardown.sh`, output `P22-pending-action-at-teardown.out`. Run at main ca33e7d64, built on the development Mac (macOS debug, Swift 6.4.2), ×3, all green. A throwaway row: a joined session's held action comes back pending, then the keeper's `forceShutdown` runs while the resolver is held. Every run printed `forceShutdown returned within 3 s while A's resolver was held: true`, `teardownTicketEnds=1 new answers=["error:A"]` and `keeper jobs=(jobs: 0, slots: 0, started: 1)`. It settles the claim **today a pending action is answered at teardown; M2 keeps it, since teardown ends no `.action` key** (§5.3, row m2-5).
- **P23**: `Notes/plans/probes/2026-12-14-action-reply-fence/P23-m2-prototype.sh` with `P23-m2-prototype.patch`, output `P23-m2-prototype.out`. The pending half of §5.3, applied at main ca33e7d64, built and run once on the development Mac (macOS debug, Swift 6.4.2).
  - Green with `.actionResponse` moved into the await's worker:
    - `TransportAdapterActionJobTests`, every row: `disconnectDropsPendingResponses`, `staleAnswerAfterReconnect`, `disconnectDuringSubmitReturn`, `staleIntakeAnswer` ×2 and `outOfOrderResponses`;
    - `ActionJobReplayOrderTests`, `ClosedGatePendingFailureTests`;
    - `JoinPendingInboundTests`, including "a drained action waits in its resolver … never applied", where ending the key is what stops the action;
    - the TurnRules and ModelHolds lint suites (`59 tests in 6 suites passed`).
  - Red: one issue, `DifferentialHarnessHooksTests` "The action-response waiter returns on a real completion after it registered, and on cancellation, registered or not yet" (`:302`). A core barrier can't keep the waiter's registration contract, which is why §5.3 keeps the actor's waiter table, fed by an output.

Probes: none — wording only (Review's nit on #1621 round 2): §5.3's teardown paragraph no longer calls P22 owed; P22 is the entry above.

Probes: none — Review's delta read on #1621 round 2 (D1, D3): plan text only. The marked `.pending` cell retires its instance, invariant 4 agrees, and `pendingActionCountForTesting` counts `awaiting` only.

Probes: P24, P25 — rev 6.1 (M2 step 2: client events stay off the core, §5.4).
- **P24**: `Notes/plans/probes/2026-12-14-action-reply-fence/P24-event-reply-across-rejoin.sh`, output `P24-event-reply-across-rejoin.out`. At main 4dfad41bb, built and run on the development Mac (macOS debug, Swift 6.4.2), ×3, all green: `JoinPendingInboundTests.clientEventErrorReplyAcrossRejoin`, both arguments (`with 2 test cases passed` each run). Today's event error reply reaches the session that sent the event and is dropped after a leave and a join under the same session ID; rev 6.1 keeps that check in the enqueue's segment.
- **P25**: `Notes/plans/probes/2026-12-14-action-reply-fence/P25-m2-mixed-kind-order.sh`, output `P25-m2-mixed-kind-order.out`. At #1632's head f439a6973 (step 1, a draft), built and run on the development Mac (macOS debug, Swift 6.4.2), ×3, all green: `JoinPendingInboundTests.intakeAcrossDrain` (m2-1 and m2-6). A drained action, an event arriving during its hold and a direct action reach the keeper in arrival order with the action intake on the core and the event a direct await, which §5.4's Q-E2 rests on. A squash of #1632 rewrites that commit; the row stays on step 1's branch and in its merge.

Probes: none — rev 6.1's fold of Review's E1 and E2 on #1633: §5.4's server-end paths are a reading at main 4dfad41bb, quoted with path:line (`endSupersededSession` TA:2742–2758, `endAndCloseSession` TA:5602–5615, `enqueueFrames` `TransportAdapter+Outbound.swift:41, 56`); Review defers the probe to the change that answers Q-E3.

Probes: none — rev 6.1's fold of Codex's Q3 and Q4 on #1633 (second track at 9933f2651): §5.4's server-end table gains the writer ceiling, the post-join overflow (with its fallback), the disconnect-driven closes and the tombstone's eviction. These were read at main 4dfad41bb and are quoted with path:line. Q-E3 names #1632's check at f439a6973 (`AdapterMachine+Actions.swift:81–90`). The overflow fallback's delivery is marked unprobed; its probe belongs to the change that answers Q-E3.

Probes: none — status update for #1630.

Probes: none — rev 6.2 is a status note; its evidence is the M3 plan's P8 (g), a git grep at main `ccebdb6ed`.
