# Plan: actions and client events on the adapter's core (#1312 M2, B2 rows A18, A19)

Rev 1 (draft), plan only. Base: main at b768e95c.

**Rev 1** folds in two reviews of rev 0 (f855eb575).

From Review's GO notes:
- should: what the intake's caller gets when `.actionSubmitted` never steps (§2.6);
- nit: a nil captured generation is never dropped (§2.3).

From the Codex track (5 must, 4 should, 1 nit):
- M1: the answer's key is started explicitly; a refused request gets exactly one consume; the key ends on completion (§2.1);
- M2: a pre-cancelled worker still reads first; a `.waiting` entry's terminal owner is the key's end, not a result that may never step (§2.1);
- M3: the intake's caller is owned (§2.1);
- M4: the session-end bridges (§2.4);
- M5: executable probes P4 (Probes);
- S1: the counter stays pending-only (§2.5);
- S2: o1 through the real chain, both ways (§4);
- S3: f1 extended (§4);
- S4: x1 asserts the application state and a read count (§4);
- N1: q2's assertions (§4).

This is M2 of the move plan (`2026-12-14-action-reply-fence.md`, #1531, rev 2.1). That plan details M1 (the inbound drain) and outlines M2 with its open questions, taken from the Codex track on #1531 rev 1:
- M3: the pending sequence's consumer, exactly once;
- M4: separate lifetimes for the intake and the answer, and a disconnect while the intake is held;
- M5: which identity guards an answer: the connection, the membership or the admission;
- M6: q2's connection generation across the router;
- S1, S3, S4, S5 and S6.

This plan answers each of them from the probes P1–P3, then gives M2 in full. Order: after M1's pull request, which comes after B3-3d PR 1c and #1522's implementation.

## 1. Today (P1–P3)

**The action path.**
- The router calls `handlePlayerMessage`, which checks the frame's membership stamp (TA:3986), then `handleActionRequest`.
- That gets or issues the session's `actionResponseTickets` ticket (TA:7082) and awaits `keeper.submitAction` with the frame's sender ticket (TA:7092–7097). The keeper's intake checks that ticket (#1055).
- A `.completed` outcome or an error is answered in that segment, by `ifCurrent` on the ticket.
- A `.pending(sequence)` outcome starts a task (`trackActionResponse`, TA:7145). The task awaits `keeper.awaitActionResult(sequence)` and answers if the ticket is still current.

**The consumer.**
- The keeper's slot read ignores cancellation, and a caller's cancel cancels the job (`KeeperOwner.swift:340–345`).
- Today the task is started **even if the session ended during the submit**, and is then cancelled at once (TA:7173–7174).
- A disconnect cancels every tracked task (TA:1593–1595).
- So in both cases the job is cancelled (its action isn't applied) and the slot is read exactly once. `TransportAdapterActionJobTests:326–344` pins the first case: `slots: 0, started: 1`.

**What an intake waits on.** The keeper's initialization (`ensureInitialized`, KeeperOwner:308) and, on a tickless land, its input turn: a freeze holds it, and a drain closes it (P1).

**Identities.**
- The answer's ticket is per `SessionID`, and the disconnect ends it. A same-connection keeper-only leave and rejoin doesn't end it, so q1's answer is delivered.
- The event's error reply re-reads the membership stamp after its await (TA:4129, #1039).
- An outbound frame is stamped with the session's **current** generation at enqueue (`TransportAdapter+Outbound.swift:169`).
- The transport drops a frame stamped for another connection (`WebSocketTransport.swift:955`).
- The inbound delegate call carries no generation (`TransportAdapter+MessageHandling.swift:5`).

**An answer that doesn't encode.** The output gate closes and the failure is noted, both in the segment (`closeAndNoteOutsideTurn`, TA:7360–7362). Then the keeper is woken with an await (TA:7370).

**The finished counter.** `noteActionResponseFinished` (TA:7228) counts each answer that is sent or dropped. A test waits on it (TA:7245).

## 2. Design

### 2.1 The two lifetimes (M3, M4)

An action is two pieces of work with different owners. Each is a machine-level request (or untracked work), not a flow:
- Flow holds are released only when an instance exits (#1531 §2).
- Both pieces must outlive or end with the connection in ways a flow instance doesn't express.

**The intake: `turn.run(.actionSubmit(token, …))`, untracked and never cancelled** (`Turn.swift:205–207`, P1).
- Today the actor awaits `submitAction` whatever happens to the session meanwhile. So an intake that started runs to its end, as today: an action sent just before a disconnect is submitted, as today.
- Its result comes back as a control input, `.actionSubmitted(token, result)`, with no caller.
- The intake holds no lane and no key, so a disconnect, leave or register of that session never waits behind a held intake (initialization, freeze, tickless turn). Row d1 pins it.
- **The change in cancellation** (Codex M3). Today a caller's cancel reaches the keeper's intake: the `cancelled` flag read at the intake, and a tickless land's flag set in `onCancel` (`KeeperOwner.swift:305–323`). Untracked work is never cancelled, so a cancelled inbound task no longer reaches the intake. The connection's end is what ends the answer (§2.4). Row k1 pins it.

**The intake's caller is owned** (Codex M3). `handleActionRequest` calls `sendAndWait(.actionIntake(…), cancellation: .ignoresCancel)`.
- `.actionIntake` is a **normal** input (`.normal(waitsFor: nil, belongsTo: nil)`), not `.control` (the adapter's default, AdapterMachine:239–243). So a closed core refuses it with `TurnError`, handled in §2.6.
- Its step stores the caller (`turn.input`) in the entry. The untracked result's step replies to that stored caller, exactly once:
  - on `.completed`, an error or `.pending`;
  - if the entry was ended meanwhile, with the ended answer.
- The teardown's step answers a still-held caller first (§2.6) and marks it answered, so the later result doesn't reply again.
- P4's m2-c and m2-d probe the two paths: a reply from a run's result, and a held caller that `endAll` leaves to the machine.

**The answer's wait: a tracked request on a host key of its own** (Codex M1).
- The step that handles `.pending(sequence)` calls `turn.start(.actionAnswer(token))` and checks that it returned true. It then calls `turn.request(.actionAwait(token, sequence), for: .actionAnswer(token))` and checks that the result isn't nil.
- **If either is refused** (after `endAll`, P4 m2-a), that step issues exactly one `turn.run(.actionConsume(sequence))` instead.
- The key is **ended when the answer's result steps**. The result closes the request but not its key (`TurnActor.swift:514–520`), so the step ends the key itself.
- The connection's end also ends the key (§2.4). The core cancels the work of an abandoned request (`TurnActor.swift:25`, P1).

**`perform`'s `.actionAwait` reads first, always** (Codex M2).
- A worker can already be cancelled when `perform` starts: a request abandoned in its own step still launches, pre-cancelled (P4 m2-b; `AbandonedWorkerCancellationTests.abandonedBeforeTheLaunch`). So `perform` never returns early: it calls `keeper.awaitActionResult(sequence)` first in every case.
- For a cancelled caller, the keeper's `onCancel` cancels the job at once, and the call, which ignores cancellation, reads the slot (`KeeperOwner.swift:332–346`). The point that is safe to cancel at is after the read.
- After the read, a cancelled worker bumps the finished counter (§2.5) and returns nil, the core's contract for a cancelled `perform`. A live one returns `.actionAwaited(token, result)`.

**A `.waiting` entry's terminal owner is the key's end, not its result** (Codex M2). A cancelled worker's nil never steps (P4 m2-b). So:
- the step that ends `.actionAnswer(token)` (the connection's end, §2.4) removes the entry;
- a late real result goes to `handleLateResult`, which finds no entry and drops it.

**The token's table on the model.** `pendingActions[token]` holds:
- the session, its connection generation (§2.3), the request ID and the action type;
- the stored intake caller, until it is answered;
- the state: `.submitting`, then `.waiting(sequence)`;
- `ended: Bool`.

**Exactly once.** A sequence is read by exactly one keeper call, issued in exactly one step: the step that handles `.actionSubmitted(token, .pending(sequence))`. That step issues one of two calls:
- `.actionAwait` on its started key, when the entry isn't ended and both the start and the request are accepted;
- otherwise `turn.run(.actionConsume(sequence))`. Its `perform` starts the keeper's read in a child task, cancels the task at once, awaits it and bumps the counter. That is today's TA:7173–7174 pattern: the job is cancelled and the slot is read.

No other step issues a read for that sequence, so the slot can't be read twice. Every `.pending` result reaches that step: it is a control input from untracked work, which steps even after `endAll` (`Turn.swift:115–117`). So no read is missed.

Rows:
- **x1** extends `disconnectDuringSubmitReturn`: the disconnect lands between the intake's return and its result's step.
- **x2** checks the same during the answer's wait.
- **x3**: a pre-cancelled `.actionAwait` (its key ended in the step that issued it).
- **x4**: an answer requested after the core's `endAll` takes the consume.

### 2.2 The steps

1. **`handleActionRequest` (actor code) keeps:**
   - the routing's membership check (`handlePlayerMessage`);
   - the sender ticket (A17 stays on its ticket, #1531 §1).

   It then `sendAndWait`s `.actionIntake(token, frame data, sender ticket, connection generation)`. The reply comes in the step that handles `.actionSubmitted`, so `handlePlayerMessage` returns after the keeper's intake, as it does today after `submitAction` (A14, §3).
2. **`.actionIntake`'s step** records the entry and runs `.actionSubmit`.
3. **`.actionSubmitted(token, result)`'s step:**
   - **`.completed(outcome)` or an error:** if the entry isn't ended, it emits the output `.actionAnswer(entry, result)`. Either way it counts one finished answer, removes the entry and replies to the intake's caller.
   - **`.pending(sequence)`:** it issues the read (§2.1) and replies to the caller.
4. **`.actionAwaited(token, result)`'s step:** emits `.actionAnswer` if the entry isn't ended, counts one finished answer and removes the entry.
5. **The flush of `.actionAnswer`** (actor code, synchronous) encodes the answer and enqueues it, stamped with the **entry's** connection generation, not the current one (§2.3). An encoding failure closes the gate and notes the failure in that segment, as today. The keeper's wake, today awaited, becomes `send(.landFailureNoted(failure))`. That input's step runs `turn.run(.submitLandFailure(failure))`, so no await sits in the flush (Codex M9's encode-failure row).

**Events.** The same shape, without the second half:
- the intake is `turn.run(.eventSubmit(token, …))`, whose caller is replied to at its result;
- an error result emits `.eventErrorReply(entry, error)`;
- its flush keeps today's membership guard: the stamp the frame came in under must still be current (#1039, Codex M5). It also stamps the frame with the entry's generation.

### 2.3 Identities (M5, M6)

- **An action's answer is the connection's, not the membership's.** q1: a keeper-only leave and rejoin on the same connection deliver the answer, as today. The guard is the connection generation captured with the frame:
  - **Where it is captured:** in `dispatchInbound`'s segment, where the frame's `InboundSender` stamp and ticket are built today (TA:3901–3917). `InboundSender` gains `connectionGeneration: UInt64?`, read from `connectionGenerations[sessionID]` in that segment.
  - **Where it is checked:** by the transport, at its send (WebSocketTransport:955). The answer's frame carries the captured generation instead of the current one, so a frame for a replaced connection is dropped there. A disconnect ends the answer earlier, through the entry's `ended`.
  - q2: a pending answer captured under generation 1, then generation 2 registers, then the answer is emitted. It carries 1, and the transport drops it.
  - **A nil generation is never dropped** (rev 1, Review's nit). The transport's check runs only on a non-nil stamp (WebSocketTransport:955). A frame captured with no recorded generation (a session registered without one: the direct API, and transports that don't pass one, #240's defaults) is sent by `SessionID`, as today. q2's guard needs a generation on both sides; its row registers both connections with one.
- **The event's error reply keeps the membership guard** and gains the same generation stamp.
- **Out of reach today: the frame's own generation.** A frame of generation 1 that reaches `_onMessageImpl` after generation 2's registration gets stamped 2 at its capture. Closing that needs the transport to pass the generation with the frame. That is an additive delegate change in the family of B3-4's D2 stamp and #240's defaults. It is unreachable while NIO mints a fresh `SessionID` per connection, the contract `handleConnection` states. It is left to #652, which owns `SessionID` reuse. q2's row is built in the order the capture covers, and its doc names the uncovered order.

### 2.4 The connection's end

**Every end of a session's state is a bridge** (rev 1, Codex M4). Today only `endSessionOwnState` ends the answers. Each place below calls `send(.actionSessionEnded(sessionID, generation))` in the segment that ends the session's state. That is a synchronous submit, and `TurnActor.send`'s contract orders it (#1531 §2.2). The bridges:

| Bridge | Where | Today ends the answers? |
|---|---|---|
| the disconnect, and the join end's undo of a closed connection | `endSessionOwnState` (TA:1574–1595), called from the disconnect and from `joinEndUndoClosed` (TA:3692–3696) | yes |
| a final frame and close (an overflow, a refused join) | `sendFinalFrameAndClose` (`TransportAdapter+Outbound.swift:132`) | no: only a later disconnect does |
| the lag close | `endAndCloseSession` (TA:5216) | no |
| the land failure's direct close | `closeSessionsForLandFailure` (TA:5176), per session, before its await | no |
| the teardown | `endSessionTicketsForTeardown` (TA:2177), for every session | no |

`.actionSessionEnded`'s step does three things:
- it marks every entry of that session ended, for that generation, or for every generation if it is nil (the router's leave-and-close, as today's ID-only end);
- it ends each `.actionAnswer(token)` key of a `.waiting` entry, and removes those entries (§2.1's terminal owner);
- the teardown's bridge also answers every held intake caller (§2.6).

**What changes for a close without a disconnect:** its pending answers end at the close's decision instead of at a later disconnect. Nothing could reach the session after that decision anyway: `endedSessions` drops its frames.

Rows, each for an entry in `.submitting` and in `.waiting`:
- **b1**: a close without a disconnect;
- **b2**: a land failure on its own, with no host;
- **b3**: the land's destruction.

This replaces `actionResponseTickets`, `actionResponseTasks`, `trackActionResponse` and `finishActionResponse`.

### 2.5 Order (S3, S5) and the counter (S6)

- **A14.** `handlePlayerMessage` returns at the intake's result, so NIO's chain decodes frame N+1 only after frame N's intake, as today. The routing table's async call (S3) sits before the intake and is unchanged: N is routed and taken in before N+1 is decoded.
- **A19.** Answers of two pending actions are emitted in the order their results step. No order between them is promised (B2 plan:47, Codex S5).
- **The counter stays pending-only** (rev 1, Codex S1). Today `noteActionResponseFinished` counts only pending answers, after their read (TA:7191–7193, 7228–7234), and tests wait on absolute counts (`TransportAdapterActionJobTests:312–318`). M2 keeps that meaning: one count per `.pending` sequence, after its slot was read, whether the answer was sent or dropped. A `.waiting` entry's read can end in a cancelled worker whose nil never steps (§2.1), so the counter can't live only on the model. It becomes a nonisolated, lock-protected test counter with today's waiter API. It is bumped by `.actionAwaited`'s step for a live answer, and by `perform` after the read for a cancelled `.actionAwait` or an `.actionConsume`. It is not the core's idle barrier (Codex S6).

### 2.6 When `.actionSubmitted` never steps for its caller (rev 1, Review's should)

- **The caller's policy is `.ignoresCancel`.** Today `handleActionRequest` awaits the submit to its end, so a cancelled inbound task doesn't withdraw an intake that already started.
- **The adapter's teardown with `.submitting` entries.**
  - `TurnActor`'s contract (`TurnActor.swift:9–10`): a `sendAndWait` still waiting when the core is released is a bug, so the adopter answers its callers first. The teardown's bridge (§2.4) therefore replies to every `.submitting` entry's caller with `.landClosed`, marks the caller answered and the entry ended.
  - At this base the teardown doesn't call the adapter core's `endAll` (Codex M4; only `sessionTickets.endAll`, TA:2179). Rev 0's "before `endAll`" was wrong.
  - The intake's work keeps running: an effect's task keeps the actor alive until its result has been handled (`TurnActor.swift:6–7`).
  - A late `.pending` still gets its consume, from its own step:
    - the result is a control input from untracked work, which steps even after an `endAll` (`Turn.swift:115–117`);
    - its entry is ended, so the step issues `.actionConsume` through `run`, which `endAll` doesn't refuse;
    - if a later change adds an `endAll` and the entry somehow isn't ended, the refused start or request takes the same consume (§2.1, P4 m2-a).
  - **Row t1:** an adapter torn down with a held intake answers the caller at the teardown, and the late `.pending` leaves `slots: 0`.
- **A refused intake** (the adapter's core is closed, so `sendAndWait` throws `TurnError`). `handleActionRequest` answers the client in that catch segment with the error frame today's refused intake gives (`LandInputRejection.landClosed`, the same `handleActionError` mapping). If the writer has already finished, the frame is dropped, as any frame is today after destruction. Events: no reply, as today for a closed land's queued event. Row t2.

## 3. Hot path (S4)

Per action, compared with today's `await keeper.submitAction`, M2 adds:
- one `sendAndWait`: a continuation and an input (`TurnActor.swift:58–67`);
- the intake's step;
- `perform`'s hop off the adapter's executor and back (`@concurrent`);
- the result's step;
- the reply to the caller;
- the answer's flush.

A pending action adds one tracked request and its step.

It removes:
- the ticket's issue and `ifCurrent`;
- the task per pending action;
- the second `recordProfiling` await.

**Measurement:** an A/B on the measurement host after merge, on the merged SHA, not a gate. `ServerLoadTest` (release), action-heavy and event-heavy, plus the ws-loadtest report. A regression opens an issue.

The synchronous-intake fallback, if the hop shows up, would be an in-step cross-actor call. So it waits for #1534's PR 2, the domain's declared call.

## 4. Rows

Each row is red first where today's code allows. Each is an **assumption** until its run in M2's pull request.

| Row | What it pins |
|---|---|
| x1 | `disconnectDuringSubmitReturn`, extended: the disconnect lands between the intake's return and its result's step. `slots: 0, started: 1`, and nothing is sent. Rev 1 (Codex S4) adds two checks, because cancellation can't undo an action already applied: the test land's state shows the action **not applied**, and a test count of the keeper's slot reads for that sequence is **exactly 1** (the count is added if the keeper has none) |
| x2 | A disconnect while the answer waits: the job is cancelled, its slot is read once (the read count), the action isn't applied (the land's state), and nothing is sent |
| x3 | A pre-cancelled `.actionAwait` (its key ended in the step that issued it): the read happens before the nil, and the read count is 1 (rev 1, Codex M2) |
| x4 | An answer requested after the core's `endAll`: the start or the request is refused, and the one consume reads the slot (rev 1, Codex M1) |
| k1 | A cancelled inbound task doesn't cancel an intake that started: the action is submitted, as today's awaited submit (rev 1, Codex M3) |
| b1–b3 | §2.4's bridges: a close without a disconnect, a land failure on its own, and the destruction, each with an entry in `.submitting` and in `.waiting` (rev 1, Codex M4) |
| d1 | A disconnect while the intake is held, by a freeze and by a held initialization: the disconnect runs at once, and the intake's eventual result sends nothing |
| q1 | An ACK held at `.actionSubmitted` across a same-connection keeper-only leave and rejoin is delivered |
| q2 | A pending answer under generation 1, a registration under generation 2 before the old disconnect: the answer isn't delivered to generation 2. Rev 1 (Codex N1) asserts the mechanism: the answer's `SessionFrame` carried generation 1 (`noteOutboundInputForTesting`, TA+Outbound:167–174), and the transport's stale-generation drop counter rose by one (`framesDroppedStaleGeneration`, WebSocketTransport:955–964) |
| e1 | An event's error reply across a leave and a rejoin as another player is dropped (today's #1039 row, on the core) |
| o1 | Through the real per-connection chain (`InboundTaskChain`, `WebSocketSessionHandler.swift:568–579`), both ways (rev 1, Codex S2): (a) N held in its submit blocks N+1's intake; (b) N `.pending` with its answer held lets N+1's intake in |
| f1 | An answer that doesn't encode fails the land, through `.landFailureNoted` (today's #691 rows, on the core). Rev 1 (Codex S3) extends it: the output gate is closed before the caller resumes; the wake reaches a keeper with no turn due; the first failure wins over a second; both encoders (the answer's and the error reply's). `.landFailureNoted` is a control input, so it steps after a close and after an `endAll` (`TurnActor.swift:399–406, 429–435`). The intake no longer waits for `submitNotedFailure`: the wake is untracked work |
| c1 | The counter counts a dropped answer |
| t1 | The adapter torn down with an intake held: the caller is answered `.landClosed` at the teardown, and the late `.pending` is consumed (`slots: 0`) (rev 1) |
| t2 | An action after the adapter's core closed: the client gets today's `landClosed` error frame, or nothing once the writer finished (rev 1) |

**Mutants, for the cloud:**
- the `.actionConsume` branch removed: x1 goes red (a slot is left);
- the key's end at the disconnect removed: x2 goes red (the job is applied, or answered);
- the captured generation replaced by the current one at the flush: q2 goes red;
- the membership guard removed from the event's reply: e1 goes red;
- the reply to the intake's caller moved to `.actionIntake`'s step: o1(a) goes red;
- `.actionAwait`'s `perform` returning nil before the read when cancelled: x3 goes red (read count 0);
- the refused request's consume removed: x4 goes red;
- one bridge's `send` removed (each in turn): its b-row goes red.

## 5. Replay

Under the replay lens (#612; #1531 §5's table), M2 adds no in-step cross-actor call:
- the keeper calls are asynchronous work through `perform`, and the keeper records them as its entries, as today;
- the encode failure's wake is an untracked keeper call, not an in-step one;
- the adapter isn't replayed.

## 6. Overlap

- **M1** owns the inbound drain and the ingress. M2 starts at `handlePlayerMessage`.
- **M1's `dispatchInbound` entry check and M2's capture of the generation share one segment.** M2 rebases on M1.
- **1c and #1522** don't touch the action or event paths.
- **#652** owns the frame's own generation (§2.3).

## Probes

- `Notes/plans/probes/2026-12-14-m2-actions-events/P1-consumer-and-lifetimes.sh` (`.out`) at b768e95c. Answers §1 and §2.1:
  - today's consumer, in both cases;
  - the keeper's read and its cancel;
  - what an intake waits on;
  - the core's tracked requests and untracked `run`;
  - the adapter's `handleLateResult`;
  - the row x1 extends.
- `Notes/plans/probes/2026-12-14-m2-actions-events/P2-identities.sh` (`.out`). Answers §2.3:
  - the frame's stamp and sender ticket;
  - the event reply's guard and today's answer ticket;
  - the enqueue's current-generation stamp and the transport's drop;
  - the inbound call without a generation;
  - where generations are recorded.
- `Notes/plans/probes/2026-12-14-m2-actions-events/P3-failure-counter-cost.sh` (`.out`). Answers §2.2's step 5, §2.5's counter and §3:
  - the encode failure's segment and its await;
  - the counter;
  - `sendAndWait`;
  - `perform`;
  - today's awaits.

- `Notes/plans/probes/2026-12-14-m2-actions-events/P4-core-contracts.sh` (`.swift`), rev 1 (Codex r0 M5): **run at 0d0e9bd1f on the cloud worker (x86_64 Linux, Swift 6.4.3); all four tests passed, each matching the plan's reading.** Executable probes of the turn core's contracts (a throwaway suite, `ProbeM2CoreContracts`, in `SwiftStateTurnsTests`):
  - m2-a: after `endAll`, `start` returns false and `request` returns nil (`start(k)=false request=nil`). This answers §2.1's refusal and its consume, and row x4;
  - m2-b: a request ended in its own step launches a pre-cancelled worker (`enteredCancelled=true`, both cases). A real result steps late (`late r`); a nil doesn't step (no `late n`). This answers §2.1's read-first rule and the `.waiting` entry's terminal owner, and row x3;
  - m2-c: a held caller is answered from a run's result (`success(7)`). This answers §2.1's stored caller;
  - m2-d: `endAll` leaves a held caller to the machine (`endAll held=true`), and a later control input still answers it (`success(9)`). This answers §2.6.

P1–P3 are source probes, and P4 ran (above). The design's remaining behavioral claims are **assumptions**, settled by §4's rows and mutants. No build ran on the dev Mac for this plan: P4 ran on the cloud worker.

## Pull requests

- **M2, one PR: "Run actions and client events on the adapter's core (#1312 M2)."** It comes after M1 merges. It contains:
  - §2's inputs, effects, the `.actionAnswer` key, the table and the flush;
  - `InboundSender.connectionGeneration`;
  - the removal of `actionResponseTickets`, `actionResponseTasks` and the event reply's await-then-recheck;
  - §4's rows and mutants (the mutants for the cloud).

  It doesn't close #1312: M3 and M4 remain.
