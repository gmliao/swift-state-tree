# Plan: actions and client events on the adapter's core (#1312 M2, B2 rows A18, A19)

Rev 2.2.1, plan only. Base: main at b768e95c. Rev 2.2.1 replaces §2.4.1's rule (Codex's confirm on 06ee091e2: M2 GO, M1 still a must). Line references added in rev 2.2 are at main a0a69800, the branch's merge.

**Rev 2.2, the last prose round.** It folds in the Codex delta on rev 2.1 (72422dd84): 3 must, 3 should and 2 nit. Review had no must or should, and verified P4-b's barrier as valid.

Rev 2.2 decides Codex's two design questions in the text:
- **M1:** a durable, generation-aware admission rule (§2.4.1);
- **M2:** the teardown emits the held action's frame in its own flush (§2.6).

The rest become red-first rows with expected outcomes (§4), reviewed as code:
- M3: b7 faults the overflow encoder itself;
- S1: b7's generation, and the double bridge;
- S2: teardown follows f1b; t5 is extended;
- S3: covered by M1's rule;
- the nits: the matrix rows, and the line references.

**Rev 2.1** folds in Review's round and the Codex delta on rev 2 (166d888bb):
- **Codex M1: P4-b's barrier.** A request ended in its own step never gets a worker handle, so rev 2's handle count was no barrier. m2-b now holds "db" until its worker returns, and a `.behind` input that waits on "db" steps only after the completion ran. Rerun at 7e8a31e6: all four tests match (Probes).
- **Codex M2: a same-connection registration refusal is a bridge.** Both refusal sites send it under `!isAnotherConnection`. Row b6 is split into three cases (§2.4).
- **Codex M3: the post-join inbound overflow is a bridge at its decision**, whether its error frame encodes or not. New row b7 (§2.4).
- **Codex S1: replay.** The caller-cancelled box isn't a keeper input; it is marked as a #612 dependency. `.landFailure` and `.landFailureSubmitted` are told apart (§5).
- **Codex S2: the teardown's reply to a held action.** It is today's `landClosed` error frame, with the entry's generation and the encoder's failure handling. A14's exception is stated. New row t5 (§2.6).
- **Codex S3: an ended `.submitting` entry's immediate answer** is still encoded, then dropped, so an encode failure still ends the land, as today. New row f1b (§2.2).
- **Review's should: no host name** in the plan or the `.out`.
- **Nits:** P4's location; the hot-path note; the excluded direct closes (§2.4).
- The branch is merged with main, which fixes the README conflict.

Rev 2 is described below.

**Rev 2** folds in the Codex delta on rev 1 (4 must, 4 should, 2 nit) and Review's round on rev 1 (d00b86021):
- **Codex M1 and Review's M1: the fallback's remover.** The step that ends a `.pending` or `.submitting` entry without an answer key takes the entry and removes it. It replies only to a caller still outstanding, and its consume carries no model entry. x1, x4 and t1 assert zero entries (§2.1, §2.2).
- **Codex M2 and Review: two missed bridges**, `endSupersededSession` and the writer-ceiling close. The registration refusals are audited and are not bridges. Each bridge has its own mutant (§2.4, P5).
- **Codex M3: a persistent teardown transition**, `.actionTeardown`, beside `.membershipTeardown`. It closes action and event admission, sweeps the table, answers each held caller once and refuses later intakes. Rows t3 (an intake held between routing and intake across the teardown) and t4 (a repeated teardown) (§2.6).
- **Codex M4: P4-b's completion barrier.** It waits for the worker's handle to leave. Rerun at 12f65bb05: all four tests match (Probes).
- **Codex S1 and Review's should: the counter counts once per read**, in `perform` right after the read, on every path. That includes a late real result that `handleLateResult` drops (§2.5).
- **Codex S2: events get their own owner** (`.eventIntake`, a stored caller, a teardown reply). A `LandInputRejection` sends no frame, as today (§2.2).
- **Codex S3: cancellation prevents application only if it reaches the job first.** x1 and x2 hold the resolver. Row x5 is the already-applied case. k1 is a direct-caller contract row, because NIO's chain never cancels (Review's nit, P5) (§4).
- **Codex S4: replay.** Each winning decision is named with the keeper entry that records it (§5).
- **Nits:** q2's observation site; P4 in the inventory.

Rev 1 was the first revision.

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

## 1. Today (P1–P3, P5; P4 probes the core)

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

**Who removes the entry** (rev 2, Codex M1 and Review). Every path that reads, or ends an entry without an answer key, removes it in the same step:
- **The `.pending` step's fallback** (the entry was ended, or the start or the request was refused) takes the entry and removes it. It replies to the intake's caller only if that caller is still outstanding (not answered by the teardown). The consume is `run` work with no model entry behind it.
- **A `.submitting` entry's own result** (`.completed`, an error or `.pending`) removes it in that result's step, ended or not. The bridge only marks it ended (§2.4).
- **A `.waiting` entry** is removed by the step that ends its key: the bridge, the teardown, or `.actionAwaited`'s step.

So no entry outlives its read. Rows x1, x4 and t1 assert `pendingActions` is empty after the run.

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
   - **`.completed(outcome)` or an error:** it emits the output `.actionAnswer(entry, result)`, flagged `ended` when the entry was ended. It removes the entry, and replies to the intake's caller if that caller is still outstanding. Nothing is counted: the counter counts reads only (§2.5).
   - **An ended entry's answer is still encoded** (rev 2.1, Codex S3). Today a stale immediate answer or error is encoded before its ticket is checked, and an encode failure still ends the land (TA:7117–7137, 7373–7380). M2 keeps that: the flush of an `ended` answer encodes it, then drops it instead of enqueueing. An encode failure closes the gate and fails the land, as for a live answer. Row f1b pins it: a bridge between the submit and its completion, then a forced encode failure, for both encoders (the answer's and the error reply's).
   - **`.pending(sequence)`:** it issues the read, or its fallback (§2.1), and replies to the caller if that caller is still outstanding.
4. **`.actionAwaited(token, result)`'s step:** emits `.actionAnswer` if the entry isn't ended, ends the key and removes the entry. The read was already counted in `perform`.
5. **The flush of `.actionAnswer`** (actor code, synchronous) encodes the answer and enqueues it, stamped with the **entry's** connection generation, not the current one (§2.3). An encoding failure closes the gate and notes the failure in that segment, as today. The keeper's wake, today awaited, becomes `send(.landFailureNoted(failure))`. That input's step runs `turn.run(.submitLandFailure(failure))`, so no await sits in the flush (Codex M9's encode-failure row).

**Events** (rev 2, Codex S2: their own owner). An event follows the action's intake half and has no answer half:
- `handleClientEvent`'s path `sendAndWait`s `.eventIntake(token, …)` with `.ignoresCancel`. It is a normal input, and a closed core refuses it with `TurnError`, so nothing is sent, as today for a closed land.
- `.eventIntake`'s step records `pendingEvents[token]` with the stored caller, the frame's membership stamp and its generation. It refuses at once, replying to the caller, once `.actionTeardown` has run (§2.6). Otherwise it runs `turn.run(.eventSubmit(token, …))`.
- `.eventSubmitted(token, result)`'s step removes the entry and replies to the caller if it is still outstanding:
  - success: nothing is emitted;
  - a `LandInputRejection`: nothing is emitted, as today (TA:4079–4088, P5). It is expected, not a handler error;
  - any other error: it emits `.eventErrorReply(entry, error)`.
- `.eventErrorReply`'s flush keeps today's membership guard: the stamp the frame came in under must still be current (#1039, Codex M5). It also stamps the frame with the entry's generation.
- The bridges mark `pendingEvents` entries ended, and an ended entry emits nothing. The teardown answers their held callers.

### 2.3 Identities (M5, M6)

- **An action's answer is the connection's, not the membership's.** q1: a keeper-only leave and rejoin on the same connection deliver the answer, as today. The guard is the connection generation captured with the frame:
  - **Where it is captured:** in `dispatchInbound`'s segment, where the frame's `InboundSender` stamp and ticket are built today (TA:3901–3917). `InboundSender` gains `connectionGeneration: UInt64?`, read from `connectionGenerations[sessionID]` in that segment.
  - **Where it is checked:** by the transport, at its send (WebSocketTransport:955). The answer's frame carries the captured generation instead of the current one, so a frame for a replaced connection is dropped there. A disconnect ends the answer earlier, through the entry's `ended`.
  - q2: a pending answer captured under generation 1, then generation 2 registers, then the answer is emitted. It carries 1, and the transport drops it.
  - **A nil generation is never dropped** (rev 1, Review's nit). The transport's check runs only on a non-nil stamp (WebSocketTransport:955). A frame captured with no recorded generation (a session registered without one: the direct API, and transports that don't pass one, #240's defaults) is sent by `SessionID`, as today. q2's guard needs a generation on both sides; its row registers both connections with one.
- **The event's error reply keeps the membership guard** and gains the same generation stamp.
- **Out of reach today: the frame's own generation.** A frame of generation 1 that reaches `_onMessageImpl` after generation 2's registration gets stamped 2 at its capture. Closing that needs the transport to pass the generation with the frame. That is an additive delegate change in the family of B3-4's D2 stamp and #240's defaults. It is unreachable while NIO mints a fresh `SessionID` per connection, the contract `handleConnection` states. It is left to #652, which owns `SessionID` reuse. q2's row is built in the order the capture covers, and its doc names the uncovered order.

### 2.4 The connection's end

**Every end of a session's state is a bridge** (rev 1, Codex M4; rev 2 adds two that rev 1 missed, Codex M2, P5). Today only `endSessionOwnState` ends the answers. Each place below calls `send(.actionSessionEnded(sessionID, generation))` in the segment that ends the session's state. That is a synchronous submit, and `TurnActor.send`'s contract orders it (#1531 §2.2). The bridges:

| Bridge | Where | Today ends the answers? |
|---|---|---|
| the disconnect, and the join end's undo of a closed connection | `endSessionOwnState` (TA:1574–1595), called from the disconnect and from `joinEndUndoClosed` (TA:3692–3696) | yes |
| a final frame and close (an overflow, a refused join) | `sendFinalFrameAndClose` (`TransportAdapter+Outbound.swift:132`) | no: only a later disconnect does |
| the lag close | `endAndCloseSession` (TA:5216) | no |
| the land failure's direct close | `closeSessionsForLandFailure` (TA:5176), per session, before its await | no |
| the supersede (rev 2) | `endSupersededSession` (TA:2611), which closes behind queued frames, not through `sendFinalFrameAndClose` (:2635) | no |
| the writer-ceiling close (rev 2) | the outbound ceiling's loop over `addressed` sessions (`TransportAdapter+Outbound.swift:102–110`), whose close is by ID, so the connection can stay open on a transport that can't close | no |
| the teardown | `endSessionTicketsForTeardown` (TA:2177): the persistent `.actionTeardown`, not a per-session bridge (§2.6) | no |

**The registration refusals on the same connection are bridges** (rev 2.1, Codex M2; rev 2 had wrongly excluded them). At a0a69800 the sites are TA:1767 and 1919; the overflow is TA:3776–3794, and the teardown TA:2163–2167.
- Both refusal sites (TA:1781, 1933) insert the session into `endedSessions` when `!isAnotherConnection(sessionID, generation: acceptedConnectionGeneration)`. That includes a re-registration on an already-bound connection, which can have an action waiting.
- With no disconnect delivered, the answer's key would stay live, and the cancel would never reach the job.
- So both sites send `.actionSessionEnded(sessionID, acceptedConnectionGeneration)` under the same condition. A refusal for another connection sends nothing, which leaves the live connection alone.

**The post-join inbound overflow is a bridge at its decision** (rev 2.1, Codex M3). A flipped session over its bound behind its drain is closed, and that decision is terminal (TA:3802–3824):
- if its error frame encodes, it goes through `sendFinalFrameAndClose`, which is already a bridge;
- if it doesn't, the close is `closeSessionDetached(sessionID, generation: nil)`, which bypasses every bridge and never inserts into `endedSessions`.

So the bridge's `send` goes at the decision, before the encoding: an answer drained earlier and still `.pending` ends either way. After M1 this decision is the ingress's step 4 (#1531 §2.3).

**Direct closes that aren't bridges** (rev 2.1 nit, each with its reason):
- **The join budget's close** (TA:2440–2446). It runs only when the session has no membership (`membershipCoordinator.playerID(for:) == nil`, TA:2431), so no frame of it was admitted and it has no entry.
- **The first sync's stale-ticket return** (TA:6886–6904). It closes nothing new: the session's state was already ended by its own end (a disconnect or a supersede), which is a bridge. **Assumption**, settled by b1 and b4 with an initial sync in flight.

`.actionSessionEnded`'s step does two things:
- it marks every action and event entry of that session ended, for that generation, or for every generation if it is nil (the router's leave-and-close, as today's ID-only end). A `.submitting` entry is removed later, by its result's step (§2.1);
- it ends each `.actionAnswer(token)` key of a `.waiting` entry, and removes those entries (§2.1's terminal owner).

**What changes for a close without a disconnect:** its pending answers end at the close's decision instead of at a later disconnect. Nothing could reach the session after that decision anyway: `endedSessions` drops its frames.

Rows, each for an entry in `.submitting` and in `.waiting`:
- **b1**: a close without a disconnect (a final frame and close, and the lag close);
- **b2**: a land failure on its own, with no host;
- **b3**: the land's destruction;
- **b4** (rev 2): a supersede;
- **b5** (rev 2): a writer-ceiling close, on a transport that keeps the connection open;
- **b6** (rev 2.1, split): a refused re-registration:
  - **b6a:** on the same connection, with an action waiting: its entry ends, its job is cancelled and its slot is read once;
  - **b6b:** under another generation: the live connection's entry is untouched;
  - **b6c:** with a nil generation: ends by ID, as the refusal's close does;
- **b7** (rev 2.1): a post-join inbound overflow whose error frame is forced not to encode (`errorReplyEncodingFaultForTesting`), with an action outstanding and no disconnect: its entry ends.

This replaces `actionResponseTickets`, `actionResponseTasks`, `trackActionResponse` and `finishActionResponse`.

### 2.4.1 The admission rule (rev 2.2, Codex M1, S3)

**The gap.** A bridge sweeps only the entries that exist. Take a frame parked at `.inboundRouteCall` (TA:3887), with its membership and generation already captured. It can resume after any of these:
- a same-connection registration refusal;
- a post-join overflow;
- a writer-ceiling close.

It then creates a fresh entry whose `.pending` lives on with no disconnect. Neither guard stops it:
- `inboundClosedSessions` is checked before the routing;
- `endedSessions` doesn't remove the membership, and it is bounded (it evicts).

Events have the same gap.

**The rule** (rev 2.2.1: Main's candidate, checked against the code; it replaces rev 2.2's `connectionEnds`, which Codex's confirm found unsound and unbounded). No ended generation is remembered.

**An intake is admitted iff the frame's captured generation equals the session's current registered generation, and that registration isn't ended.**

**The facts it rests on** (P7), Main's three premises:
- (1) generations per session only increase;
- (2) every bridge removes or ends the live registration in its own segment: the disconnect and the supersede remove `connectionGenerations[sessionID]` (TA:1563, 2618), and every other bridge inserts into `endedRegistrations` in the segment that sends `.actionSessionEnded`;
- (3) the intake reads the registration in the segment that submits.

The detail:
- **Generations only increase.** `WebSocketTransport` mints each connection's generation from one counter, `lastConnectionGeneration += 1` (WebSocketTransport:549–550), so a session's later connection always has a larger generation.
- **The current one is stored.** `connectionGenerations[sessionID]` is written at the registration's commit and at the in-turn bind (TA:2019, 3633–3635). It is removed by the disconnect's `endSessionOwnState` and by the supersede (TA:1563, 2618).

**Where it is checked.** The intake's step can't read actor state, so the check runs in actor code: in `handleActionRequest`, and in the event path, in the segment that calls `sendAndWait(.actionIntake …)`. `sendAndWait` submits synchronously inside that segment, before its first suspension (`TurnActor.swift:58–67`). So the check and the submit are one segment:
- a bridge that ran earlier has already changed what the check reads;
- a bridge that runs later is ordered behind the intake's input by `send`'s FIFO, and sweeps the entry the intake created.

**What "ended" is.** `endedRegistrations: Set<SessionID>` on the actor.
- **Inserted** by every bridge that ends a session's state without removing its registration: the same-connection refusals, the post-join overflow, the writer-ceiling close, a final frame and close, the lag close, and the land failure's direct close.
- **Inserted only when a matching live registration exists** (rev 2.2.1, Codex's confirm). A registration refusal can run with no registration at all: `isAnotherConnection` returns false when neither a registration nor an attempt exists (TA:2690–2696, P8). An unconditional insert would then leave one entry per fresh refused ID when no disconnect follows. So a bridge inserts only if one of these holds:
  - `connectionGenerations[sessionID]` equals the generation it ends (or the bridge's generation is nil and an entry exists);
  - for a nil-generation transport, the session is still registered (`membershipCoordinator` knows its client).

  With neither, there is nothing to admit against, so no record is needed: an intake under that `SessionID` finds no registration and is refused by absence.
- **Removed** whenever `connectionGenerations[sessionID]` is written or removed, that is, when a new registration binds or the connection ends.
- So it is **bounded by live registrations**, and there is nothing to reclaim: a session ID that never registers again leaves nothing behind once its connection ends.

**What follows:**
- **An older captured generation is always refused.** After a newer registration, the current generation is larger, so the old one doesn't equal it. A frame parked at `.inboundRouteCall` can't outlive its generation (Codex's confirm, row a6).
- **q1 holds.** A keeper-only leave and rejoin on the same connection changes neither the generation nor the flag.
- **A newer generation's own frames are admitted.**

**Nil generations.** A transport that passes none (#240's defaults) gives a nil captured generation and no `connectionGenerations` entry. For those, the rule falls back to "the session is still registered here (`membershipCoordinator` knows its client) and not ended". A nil-generation `SessionID` reuse is outside `handleConnection`'s contract and is #652's.

**A refused intake.** Its caller sends nothing (the connection is gone), creates no entry and runs no submit.

**Rows:**
- **a1:** a frame held at `.inboundRouteCall` across a same-connection refusal (b6a's order), with no disconnect: refused at its intake; no entry, no submit, no read.
- **a2:** the same across a post-join overflow (b7's order).
- **a3:** the same across a writer-ceiling close.
- **a4:** the same for an event.
- **a5:** q1's order with a hold at `.inboundRouteCall`: delivered.
- **a6** (rev 2.2.1): a frame of generation 1 held at `.inboundRouteCall` across generation 1's disconnect and generation 2's registration of the same `SessionID`: refused at its intake. Generation 2's own frame is admitted. After generation 2's disconnect, `endedRegistrations` and `connectionGenerations` hold nothing for the session.
- **a7** (rev 2.2.1, Review): N sessions, each a fresh `SessionID` as NIO mints them, connect, send, and disconnect, some after a same-connection refusal or an overflow. Afterwards `connectionGenerations`, `endedRegistrations`, `pendingActions` and `pendingEvents` are all empty. A second batch runs N registration refusals of fresh, never-registered IDs, with no disconnects, and the tables stay empty (rev 2.2.1, Codex's confirm). Refusal is by **absence**: a disconnect removes the registration in the bridge's own segment, so no record is kept to refuse a parked frame, and nothing grows. This answers Review's growth finding on rev 2.2's `connectionEnds`.

With this rule, the guarantee no longer rests on `endedSessions` (Codex S3).

### 2.5 Order (S3, S5) and the counter (S6)

- **A14.** `handlePlayerMessage` returns at the intake's result, so NIO's chain decodes frame N+1 only after frame N's intake, as today. The routing table's async call (S3) sits before the intake and is unchanged: N is routed and taken in before N+1 is decoded.
- **A19.** Answers of two pending actions are emitted in the order their results step. No order between them is promised (B2 plan:47, Codex S5).
- **The counter: once per read** (rev 1 Codex S1; rev 2 Codex S1 and Review's should). Today `noteActionResponseFinished` counts only pending answers, after their read (TA:7191–7193, 7228–7234), and tests wait on absolute counts (`TransportAdapterActionJobTests:312–318`). M2 keeps that meaning: one count per `.pending` sequence, once its slot was read.
  - It is a nonisolated, lock-protected test counter with today's waiter API.
  - **It is bumped in `perform`, right after the keeper's read returns, on every path:** a live `.actionAwait`, a cancelled one, and an `.actionConsume`.
  - So a read whose result then never steps still counts: a cancelled worker's nil, or a real result that a bridge made late and `handleLateResult` dropped.
  - No step counts, and immediate outcomes (`.completed`, errors) never count. Rev 1's "counts one finished answer" in the `.actionSubmitted` step contradicted that and is gone.
  - It is not the core's idle barrier (Codex S6). Row c1 covers a dropped answer; row c2 covers a late real result dropped after a bridge.

### 2.6 When `.actionSubmitted` never steps for its caller (rev 1, Review's should; rev 2, Codex M3)

**The teardown is a persistent transition** (rev 2, Codex M3). At this base the teardown doesn't close the adapter's core: `endSessionTicketsForTeardown` ends the session tickets and sends `.membershipTeardown`, with no `endAll` and no close (TA:2177–2181, P5). So an intake that arrives after a one-off sweep would create a held caller that the sweep never sees, and a per-session `.actionSessionEnded` can't tell the teardown from a disconnect.
- **The transition.** `endSessionTicketsForTeardown` sends `.actionTeardown` next to `.membershipTeardown`. Its step sets `actionsTornDown = true` on the model, which is never reset.
- **The sweep.** The step:
  - marks every action and event entry ended;
  - ends every `.actionAnswer` key and removes the `.waiting` entries;
  - answers each held intake caller once with `.landClosed` and marks it answered, so the entry's later result doesn't reply again.
- **Later intakes are refused.** Once the flag is set, `.actionIntake`'s and `.eventIntake`'s steps reply `.landClosed` at once and run nothing. An action gets today's `landClosed` error frame through `handleActionError`'s mapping; an event gets nothing.
- **The sweep emits the frame itself, before the caller resumes** (rev 2.2, Codex M2). `onLandDestroyed` calls `endSessionTicketsForTeardown`, then `outboundWriter.finish` (`TransportAdapter+LandKeeperTransport.swift:131–134`). A resumed caller's own send could run after `finish` and be dropped, so rev 2.1's "exactly one wire reply" couldn't be guaranteed. Instead:
  - `.actionTeardown`'s step emits `.actionAnswer(entry, .landClosed)` for each held action whose connection is still live;
  - `send` steps the input inline on an idle core, and the step's flush enqueues the frame. So the frame is in the writer before `endSessionTicketsForTeardown` returns, before `finish` (#1531 §2.2: `TurnActor.send`'s contract);
  - the caller is then answered `.swept`, which tells `handleActionRequest` to send nothing.

  A held action whose connection already ended (a bridge ran first) gets no frame, only `.swept`. The bullet below is rev 2.1's version, kept for its other points: the generation, the encoder failure and A14.
- **What a held action's caller sends at the sweep** (rev 2.1, Codex S2). The caller is answered `.landClosed`, and `handleActionRequest` sends today's `landClosed` error frame through `handleActionError`'s mapping:
  - stamped with the entry's original generation;
  - with that path's encode-failure handling: the gate closes and the land's failure is noted.

  The entry's later result is then dropped: the caller was already answered, and the entry is ended. So there is one wire reply, never two. An event's caller gets nothing, as today.
- **Teardown follows f1b** (rev 2.2, Codex S2: decided). One rule: every immediate result of an entry is encoded, and the entry's state decides only delivery. A swept entry's late immediate result is encoded, then dropped. An encode failure closes the gate and notes the failure, harmless on a destroying land. The flush sends no frame and no second reply. Row t5 is extended with this case.
- **A14's exception** (rev 2.1, Codex S2). Answering a held caller at the sweep resumes it before its intake has finished. NIO's chain may then decode frame N+1 while N's intake still runs at the keeper. N+1 can't overtake N at the keeper, because N+1's intake step finds the flag set and is refused without a submit.
- **A repeated teardown is a no-op.** Nothing is left to sweep, and no caller is answered twice.
- **Rows:**
  - **t3:** an action held between its routing and its intake (a hold before `sendAndWait`) across the teardown is refused at its intake;
  - **t4:** a repeated teardown answers no caller twice and leaves no entry;
  - **t5** (rev 2.1, Codex S2): an action and an event, each held in its intake across the teardown, run separately, and again with two teardowns. Each row checks:
    - no second keeper submit;
    - one completion per intake;
    - exactly one wire reply for the action (the `landClosed` frame) and none for the event;
    - both tables empty at the end.

  P4's m2-d probes only the core's rule that a held caller is the machine's to answer. The teardown doesn't call `endAll`; it is this transition that answers.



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

A pending action adds one tracked request and its step. Rev 2.1 (nit): that request still launches a task (the core's worker), so the per-action task stays; it moves from the actor's tracked task to the core's worker.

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
| x5 | Already applied (rev 2, Codex S3): the resolver finishes and the action is applied before the disconnect's cancel reaches the job. The answer is dropped, the land's state shows the action applied, and the read count is 1. x1 and x2 hold the resolver, so the cancel reaches the job first: cancellation prevents application only then |
| k1 | A direct caller's cancelled task doesn't cancel an intake that started: the action is submitted (rev 1, Codex M3). Unreachable from production: NIO's inbound chain never cancels (P5, Review's nit). It pins the contract for direct callers of the adapter |
| c2 | A late real result after a bridge ended its key: `handleLateResult` drops it, and the counter still counted its read (rev 2) |
| t3, t4 | §2.6's teardown transition: an intake held across the teardown is refused; a repeated teardown answers nothing twice (rev 2) |
| t5 | An action and an event, each held in its intake across the teardown, separately and with two teardowns. Expected: no second keeper submit; one completion each; exactly one wire reply for the action (the `landClosed` frame, from the sweep's flush) and none for the event; both tables empty. Rev 2.2 adds a forced encode failure of the action's late immediate result: the gate closes, and no frame and no second reply are sent (rev 2.1 and rev 2.2) |
| t6 | A real destroy (`onLandDestroyed`) with an open writer and an action held in its intake. Expected: the `landClosed` frame is in the writer before `finish` and reaches the transport. In a variant whose connection already ended, no frame is sent and the caller gets `.swept` (rev 2.2, Codex M2) |
| a1–a7 | §2.4.1's admission rule. Expected: a frame held at `.inboundRouteCall` across a same-connection refusal, a post-join overflow or a writer-ceiling close, or as an event, is refused at its intake, with no entry, no submit and no read. q1's order with the same hold is delivered. An old-generation frame parked across a newer registration is refused, and nothing is left for the session after its last disconnect (a6). N disconnected sessions leave every table empty (a7) (rev 2.2 and rev 2.2.1, Codex M1 and Review) |
| b6a–c | A refused re-registration. Expected: on the same connection, with an action waiting, its entry ends, its job is cancelled and its slot is read once (a); under another generation, the live entry is untouched (b); with a nil generation, it ends by ID (c) (rev 2.1) |
| b7 | A post-join inbound overflow whose error frame fails to encode, with an action outstanding and no disconnect. Rev 2.2 (Codex M3) faults **the overflow encoder itself**: a new test hook on the overflow path's encode (TA:3776–3794), since `errorReplyEncodingFaultForTesting` reaches only the action-error encoder (TA:7397–7403). Expected: a detached close, no final frame, no disconnect, the entry ended, and its slot read once. The bridge sends the **current** generation (`closeGeneration(of:)`, the one the success path's `sendFinalFrameAndClose` resolves), not nil (Codex S1). On the success path, two bridges send the same generation. That is intended and idempotent: the second finds nothing to sweep. A variant asserts no extra read or reply (rev 2.1 and rev 2.2) |
| f1b | A bridge between the submit and its completion, then a forced encode failure of the ended entry's immediate answer, for both encoders. Expected: the gate closes and the land fails; no frame is sent (rev 2.1) |
| b1–b5 | §2.4's bridges: a close without a disconnect, a land failure on its own, the destruction, a supersede and a writer-ceiling close, each with an entry in `.submitting` and in `.waiting` (rev 1 and rev 2). b6 and b7 have their own rows |
| d1 | A disconnect while the intake is held, by a freeze and by a held initialization: the disconnect runs at once, and the intake's eventual result sends nothing |
| q1 | An ACK held at `.actionSubmitted` across a same-connection keeper-only leave and rejoin is delivered |
| q2 | A pending answer under generation 1, a registration under generation 2 before the old disconnect: the answer isn't delivered to generation 2. Rev 1 (Codex N1) asserts the mechanism: the answer's `SessionFrame` carried generation 1, and the transport's stale-generation drop counter rose by one. Rev 2 (nit) names the site where both are observed: the transport's `sendSessionFrames` (WebSocketTransport:947–964), where the frame's generation is compared and `framesDroppedStaleGeneration` is bumped |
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
- one bridge's `send` removed, each in turn, as its own mutant (rev 2): `endSessionOwnState`'s (b1 via the disconnect rows), `sendFinalFrameAndClose`'s (b1), `endAndCloseSession`'s (b1), `closeSessionsForLandFailure`'s (b2), `endSupersededSession`'s (b4), the ceiling close's (b5): its row goes red;
- `.actionTeardown`'s flag not checked at `.actionIntake`: t3 goes red;
- the fallback's entry removal dropped: x1, x4 and t1 go red (an entry is left);
- the counter's bump moved into `.actionAwaited`'s step: c2 goes red.

## 5. Replay

Under the replay lens (#612; #1531 §5's table), M2 adds no in-step cross-actor call:
- the keeper calls are asynchronous work through `perform`, and the keeper records them as its entries, as today;
- the encode failure's wake is an untracked keeper call, not an in-step one;
- the adapter isn't replayed.

**Which keeper entry records each winning decision** (rev 2, Codex S4; `LandKeeper.swift:398–405`). These are **assumptions**, checked against #612's replay table when M2's PR runs:
- **An uncancelled intake:** the keeper's action intake (`.admitAction` on a tick land, `.action` on a tickless one) records it with `cancelled: false`, since untracked work is never cancelled. A replay reads the same flag.
- **A cancel vs a commit** (rev 2.1, Codex S1: corrected). The caller-cancelled box isn't a keeper input. `awaitActionResult`'s `onCancel` sets it (`KeeperOwner.swift:340–347`), and the keeper reads it when the job's resolver result steps (KM:247, 941; LK:5060). A successful resolver result with the box set is a rejection. A replay that records only the result can't reproduce that. **Dependency on #612:** the replay must record the box's observation at that step, or the job's final outcome. M2 adds no new path to this decision: today's disconnect sets the same box through the task's cancel. Replay is out of M2's scope.
- **The note vs its wake** (rev 2.1, Codex S1: the two kinds of mail). `notePendingFailure` posts the keeper's `.landFailure` mail and claims the note credit (LK:399–410). `submitLandFailure` posts `.landFailureSubmitted` and claims the submit credit (LK:2924–2931). Both are mail that the keeper's mailbox records when it takes them. The first failure wins on either kind, so the order of the note and its wake doesn't change the recorded failure.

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

- `Notes/plans/probes/2026-12-14-m2-actions-events/P4-core-contracts.sh` (`.swift`), rev 1 (Codex r0 M5). Rev 2 (Codex r1 M4) gave m2-b a barrier on the worker's handle. Rev 2.1 (Codex r2 M1) found it invalid: a request ended in its own step never gets a handle, so the count is 0 throughout. m2-b now holds "db" until its worker returns. `complete` retires that hold, so `.behind`, which waits on "db", steps only after the completion ran, in both cases. **Rerun at 7e8a31e6 on a macOS arm64 dev machine (Apple Swift 6.4.2, the dev toolchain, not the pinned 6.4.3): all four passed.** In both m2-b cases, `completed=true` and the log ends at `behind`. The nil case has no `late n`; the real case has `late r` before `behind r`. So a nil completion doesn't step, now with a barrier that proves it.

The earlier runs are superseded by that change:
- at 12f65bb05, on a macOS arm64 dev machine (Swift 6.4.2);
- at 0d0e9bd1f, on the cloud (Swift 6.4.3).

Both matched in all four tests, but m2-b's nil case wasn't proven by either. Executable probes of the turn core's contracts (a throwaway suite, `ProbeM2CoreContracts`, in `SwiftStateTurnsTests`):
  - m2-a: after `endAll`, `start` returns false and `request` returns nil (`start(k)=false request=nil`). This answers §2.1's refusal and its consume, and row x4;
  - m2-b: a request ended in its own step launches a pre-cancelled worker (`enteredCancelled=true`, both cases). A real result steps late (`late r`); a nil doesn't step (no `late n`). This answers §2.1's read-first rule and the `.waiting` entry's terminal owner, and row x3;
  - m2-c: a held caller is answered from a run's result (`success(7)`). This answers §2.1's stored caller;
  - m2-d: `endAll` leaves a held caller to the machine (`endAll held=true`), and a later control input still answers it (`success(9)`). This answers §2.6.

- `Notes/plans/probes/2026-12-14-m2-actions-events/P5-bridges-teardown-events.sh` (`.out`), rev 2, at b768e95c. Answers §2.4 and §2.6 and the events:
  - the supersede and the writer-ceiling close end a session's state outside the rev-1 bridges;
  - the registration refusals end only the refused connection;
  - the teardown has no core close and no `endAll`;
  - the event intake's rejection sends no frame;
  - NIO's inbound chain never cancels.

- `Notes/plans/probes/2026-12-14-m2-actions-events/P7-generations.sh` (`.out`), rev 2.2.1, at a0a69800. Answers §2.4.1's rule:
  - the transport's one generation counter;
  - where `connectionGenerations` is written and removed;
  - `sendAndWait`'s synchronous submit.
- `Notes/plans/probes/2026-12-14-m2-actions-events/P6-admission-and-destroy.sh` (`.out`), rev 2.2, at a0a69800. Answers §2.4.1, §2.6's sweep and row b7:
  - the `.inboundRouteCall` park after the capture;
  - the same-connection refusals;
  - the overflow's encode and its failed branch's close by ID;
  - the action-error encoder's fault hook, which the overflow path doesn't reach;
  - the destroy's teardown before the writer's `finish`.

Probes: none — rev 2.2.1's second push (row a7, Main's three premises spelled out) cites only facts P7 already printed.

- `Notes/plans/probes/2026-12-14-m2-actions-events/P8-refusal-without-registration.sh` (`.out`), rev 2.2.1's third push, at a0a69800. Answers §2.4.1's insert condition: `isAnotherConnection` is false when no registration or attempt exists.

**For the code PRs** (Codex's confirm): verify, with a row each, a rebind under the same generation (the in-turn bind's write, TA:3633–3635) and the nil-generation fallback's cleanup.

P1–P3 and P5–P7 are source probes, and P4 is executable. The design's remaining behavioral claims are **assumptions**, settled by §4's rows and mutants. No build ran on the dev Mac for this plan: P4 ran on the cloud worker.

## Pull requests

- **M2, one PR: "Run actions and client events on the adapter's core (#1312 M2)."** It comes after M1 merges. It contains:
  - §2's inputs, effects, the `.actionAnswer` key, the table and the flush;
  - `InboundSender.connectionGeneration`;
  - the removal of `actionResponseTickets`, `actionResponseTasks` and the event reply's await-then-recheck;
  - §4's rows and mutants (the mutants for the cloud).

  It doesn't close #1312: M3 and M4 remain.
