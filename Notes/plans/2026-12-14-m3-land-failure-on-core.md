# Plan: a failed land's session closes on the adapter's core (#1312 M3, B2 row A30)

**Rev 2.3 (step 2 as built).** What the code does differently from rev 2's text:
- the order in `landDidFail` is the hook, then the `.landFailureClose` hold, then the decision, as on main (§4.1 had the hold first);
- the command only launches the closes. The dropped-frame count, the joins' cancel and the 4016 log line stay in the caller, after the query (`finishCloseEnd`), so the plan carries no count and rev 2's g5 is dropped (f8 has the count);
- `closeSessionsForLandFailure` stays as the query's caller: the hold and rows outside this file use it;
- g2 has a deterministic killer (a call made on the adapter's own actor), and a new g5 settles the adapter while a close is held.

**Rev 2.2 (#1763; §7's PR 4 row only):** the membership's end moves to the start of `landDidFail`, in its own pull request, before step 2. The row said step 2 would clear the leaving owner in `.landFailed`'s step; that step runs after the host's hook, which is too late when a stop already waits for the held leave.

**Rev 2.1 (Review's GO on rev 2, folded):** §4.2 cites rule 6 and §7 for the keeper's wait and says it is today's wait, kept; §4.4 names `landDidFail`'s `take` as the close-task table's second writer and why it isn't a frozen site; g2 gets a deterministic killer to try first; Q4 is answered (no C5 sentence).

**Rev 2 (step 2 under B3-1c, plan only; §4 rewritten, §7 new).** Base for §4 and §7: main at `ccebdb6ed`, 0a's head `c52b6b9bf` (#1694), the B3-1c spec v6.13 (`origin/plan/b31c-v6` @ `66dc38125`) and the 0b plan (`origin/plan/0b-adapter-commands` @ `17d0d2c5a`). Step 1 merged as #1566 (rows f1–f11, `LandFailureCloseContractTests`).
- **Not a flow.** Rev 1's step 2 was a flow with a `FlowValue` close list. Under B3-1c's (C) decision, a caller from outside the adapter reaches a model decision through one answered entry (spec v6 §1, class (1)). So step 2 is **one answered entry, `.landFailed`, whose step makes the five ends in the model and owes one command, `.landFailureClose(plan)`**. The command launches the closes; the call awaits the command's task. No flow, no lane, no `interimAct` (§4.1).
- **Completion, not acceptance (Codex M7), answered.** The keeper's caller is the drain flow's `failureNotice` prepare link, whose run awaits the port. The drain flow has no `commits:` link and is uncancellable (P8 (a)). So the keeper's wait is a request's wait before any decision of the keeper's, as rule 2 allows, and not a wait after a commit. On the adapter, the decision and every model write happen in one step; the closes are issued by the hand-off at that entry's end (0a H1/H2, P8 (e)); `landDidFail` then awaits the task the hand-off launched, and writes nothing after it (§4.2).
- **Gate:** B3-1c PR 1 (the five records and membership in the model) and 0b (the adapter's `runOwed`, `refusedOwed` and the command-task lint). It lands after PR 1, as its own PR, before PR 4 (§7).
- **0b's hook covers the hand-off, not the close's kind.** The 4016 closes stay direct transport closes in a task, not 0b's writer elements: a writer close would wait behind the session's queued frames, which changes f9's and `CloseDecisionOrderTests`' orders (§4.3).
- **The action-reply-fence plan's "pending sequence's consumer, exactly once" (its :205) is answered by M2** (#1632), by construction; that plan's rev 6.2 records it (P8 (g)).

Rev 1, plan only. Base: main at bf4d4d797; line references are at that base (main has since moved: #1541 merged). Read against #1556's head (471499d4b, #1522's attach-once) for the overlap (§5).

**Rev 1 folds in two reviews of rev 0** (719e7dccd): Review (NOT YET, 1 must) and the Codex track (5 must, 5 should, 5 nit; probes read, not rerun).

**The scope changes.** Rev 0 put the move in one pull request. Review's must: its `end` link was a new `worker.interimAct`, and `ActFreezeLintTests` pins `TransportAdapter+Flows.swift` at 17 call sites, "never raise one" (#1427). Codex M1 says the same, and adds that a fenced act runs outside the model's turns and decides before an async close (rule 6). The five writes are actor state, so they can't go into an apply until B3 moves them. Raising the freeze isn't proposed. Rev 1 splits M3:
- **Step 1, now: characterization rows of today's code, no source change.** `landDidFail`'s contract is pinned by rows that pass today, so the later move can't change it unseen. M3 fixes no known bug (§1), so waiting costs nothing.
- **Step 2, deferred: the flow**, when the five records are model state (§4). Rev 0's design survives as notes there, corrected by Codex's M1 and M5, S4 and S5.

What the two reviews fixed in the text:
- **Codex M2:** the "no lane" proof covered one delegate path. §1.3 and row f4 cover three, with the router's (P6).
- **Codex M3:** the output gate isn't a universal fence. §1.4 separates the gate, the join record's closed mark, `endedSessions` and the registration (P7).
- **Codex M4:** rev 0's witness (`teardownTicketEnds`) fires in `onLandDestroyed`, so it didn't show that the call hadn't returned. The witness is now the land's own `OnFinalize` handler, logged in order with the held close's and the hook's ends (P3).
- **Codex S1, S3 and the rows:** the census is complete (§1.1), the close precedence is characterized (f9), the rows have witnesses and cleanup, and the mutants have a kill matrix (§3).
- **S2** is scoped out with its reason (§3).
- **Q1** is filed as #1563.

Lessons applied, from the coordinator's brief:
- **A reachability census first** (§1.1); no row for a path it shows unreachable (§3).
- **Every session-end bridge needs a remover** (§1.2).
- **Refusal by absence beats remembered ended state** (§1.2, #1563).

This is M3 of the move plan (`2026-12-14-action-reply-fence.md`, #1531, rev 2.1, §5 "M3"). It outlines the same shape and owes a probe, a held close against the destruction, on both branches (P3).

## 1. Today (P1, P2, P3, P5, P6, P7)

### 1.1 The census: who reaches the call, and how often

**The caller.** One, in `Sources`: the keeper's drain flow, `failureNotice` link (`KeeperDrainFlow.swift:88`), which tells the port the begin captured (`teardownPort`). The drain flow is `.uncancellable()` (KDF:143), so the caller is never cancelled.

**Zero or one call per adapter.** A keeper drains once, and an adapter has one keeper. The call is missed (zero) when:
- the drain was already requested before the failure's start (`guard !drainRequested`, KM:3250), or the land failed during an ordinary drain (`teardownStartsOnFailure` false, KeeperModel.swift:220: "makes no `landDidFail` call");
- the keeper has no port to tell (the capture is `failureClosedPort ?? attachedTransport ?? sharedBoundRequester.port`, KM:3251; #1556 removes the first and last).

So **an adapter gets at most one call**, and a row that calls it twice is on no path.

**The call** (`TransportAdapter+LandKeeperTransport.swift:123`):
```
if let landFailureHook, await landFailureHook() { return }
await closeSessionsForLandFailure(failure)
```
The keeper awaits it, then runs its destroy handlers, then `onLandDestroyed` (which sends `.membershipTeardown`).

**The hook.** `LandManager` installs it (LandManager:651), once, at creation and before the keeper attaches (:704), only `if let stop = landFailureStop.current`. That makes it a **creation-only installation**, and the code PR documents that as an invariant (Codex Q3). It is the host's `stopForFailure` (`NIOLandServer.swift:266`):
- **True** (:301, :318, :320): the router closed the instance's sessions, through each session's leave and close (`leaveAndClose`, LandRouter:566). On true the adapter closes nothing and writes nothing.
- **False:** the server is gone (the weak capture, :126), its own stop found no instance (:322), or the epoch is no longer stored (:326).
- **No hook:** a `LandManager` no host installed a stop in.
- A host shutdown closes with 1001 (:433) and an admin stop picks `.landFailed` by the land's cause (:253). Neither goes through `landDidFail`.

**The direct branch is reachable in production** on no hook and on a false answer. Its other callers are the tests (4 sites in 3 files). The benchmark and step-bench adapters have no hook but never fail a land.

**One path reaches the adapter's teardown without the keeper:** the host's abandoned-destroy step (`NIOLandServer.swift:425`). The keeper's own `onLandDestroyed` follows the call's return.

**What is not a bug today.** The close set is read in the segment after the hook's await, so a session that connects while the hook is held is in it (m3-e). M3 is a conformance move, and it fixes no known bug. It should say so.

### 1.2 The direct branch's records, and their removers

`closeSessionsForLandFailure` (TA:5153; the move plan's TA:5176 is stale) reads `connectedSessions ∪ joinedSessions` and, in one actor segment, writes five things per session; then it awaits the closes in a task group.

| Write, per session | Reader | Remover |
|---|---|---|
| `routerAnswerOwed.removeValue` | the router's answer for a join attempt | it removes the obligation itself |
| `markJoinAttemptClosed` | a join's end finds its attempt closed (TA:3581) | the join's end, or the disconnect |
| `endedSessions.insert` | `sendFinalFrameAndClose` (Outbound:150), the stale-join check, lag, a join's end | bounded set (4096) that evicts; a registration clears it (TA:2017, 3637) |
| `inboundClosedSessions.insert` | ingress drops and counts the frame (TA:3743) | the disconnect (TA:1575) |
| `inboundAfterFlip.removeValue` | the drain's frames, counted as dropped | it removes the drain itself |

The close set excludes a routed attempt with no admission yet (test `failureCloseSet`). **Nothing here is a new record**, so no new remover. Where absence could replace a record, and why step 1 keeps them: `endedSessions` is read by `sendFinalFrameAndClose`, which the output gate doesn't guard (§1.4); `inboundClosedSessions` changes a counter and the keeper's answer to a frame. Replacing them is a behavior change, not a characterization. #1563 is the one place absence fixes a gap.

### 1.3 What a close waits for: three delegate paths (P5, P3 m3-f, P6)

`WebSocketTransport.closeSession` runs `handleDisconnection` first (WebSocketTransport:877), and that awaits the delegate's `onDisconnect` (:615). What the delegate is decides what the close waits for:

| Path | The close waits for the adapter's disconnect? | Evidence |
|---|---|---|
| **The adapter is the delegate** (direct tests, no router) | yes: the disconnect chain takes the session lane and `.membership` (TA+Flows:354) and runs before the connection closes | m3-f: while the close is held, the session is already disconnected |
| **A router is the delegate** (`LandRouter.forwardDisconnect`, LR:397-402) | **no**: the router forwards in its own `Task`, after the close | m3-r: with the forward held, the call returned, the destroy handler ran, the session was still joined, then the forward ended and it was cleared; one close in all |
| **The host's stop** (`leaveAndClose`, LR:566-583) | the router awaits the leave first, then closes; the adapter closes nothing (hook true) | source (P5) |

**Destroy before the forward is today's behavior behind a router with no hook.** The forward isn't ordered against the close (it is a `Task` started in the removal's segment, so it can run before, during or after it); m3-r holds it, so the order there is by construction. In m3-r:
- the call returned and the destroy handler ran while the forward was held;
- after the forward: one close in all (`closeCountAfterForward=1`), the session cleared, nothing hung;
- **the land's user code**: the land declares an `OnLeave` that logs, and it never ran, before or after `OnFinalize` (`landLogAfterForward=[finalize]`). The keeper refuses the forwarded leave (`landClosed`: a failed land runs no `OnLeave`, KeeperOwner:239-259), and the forward only detaches the adapter's session (TA:1645-1662).

So "harmless" covers the adapter's state and the land's user code. No issue is filed. `landDidFail`'s return doesn't imply "every session's disconnect has run", and the rows must not assert it.

### 1.4 The output gate is not a universal fence (P7)

The gate closes in the failing segment (`closeOutputs(for:)`, +LandKeeperTransport:112). It stops what goes through `enqueueFrames` (Outbound:41): answers, errors, join replies, router frames. It doesn't stop:
- `sendFinalFrameAndClose`, which enqueues directly (Outbound:158). `endedSessions` is what refuses it (:150): its close then goes behind the queued frames.
- the failure's own closes, which are meant to go out.
- a join's admission, which `joinAttempts[..].closed` refuses (TA:3581), not the gate.
- a **registration in progress**: a standalone `registerSession` (TA+Membership:52-68, package API, no caller in `Sources` or `Examples`, P1) paused before its bind can resume after the close set was read, bind (its ticket isn't ended) and clear `endedSessions` (TA:2017). It's out of scope here and in #1563's scope, not a row.

## 2. Step 1: the rows (characterization; no source change)

All pass on today's code. They run through a real keeper whose transport is the adapter, and the held thing is named in each row. **A held gate is opened in a `defer`** so a failing row doesn't park the suite. The witness for "the destroy hasn't run" is the land's `OnFinalize` handler, appended to a log in order with the held close's end (`close-end`) and the hook's end (`hook-end`) (P3, Codex M4).

| Row | What it checks | Probe |
|---|---|---|
| f1 | Direct branch, close held: the log is `[close-start]` (no `finalize`) while held; after release `[close-start, close-end, finalize]` | m3-a |
| f2 | Hook true, held (the hook, not a close). The connection's gate is open from the start, so a close a mutant starts can't park the drain: the log is `[]` while held and `[hook-end, finalize]` after, and **the connection started zero closes after the drain** | m3-b |
| f3 | Hook false: the log is `[hook-end, close-start, close-end, finalize]`, so the close starts after the hook ended and the destroy after the close ended; `close-start` is logged before the connection suspends | m3-c |
| f3b | Hook false, a session connects while the hook is held: it is closed by the fallback | m3-e |
| f4a | The adapter is the delegate: while the close is held, the session's disconnect has run and no destroy handler has | m3-f |
| f4b | A router is the delegate, its forward held: the call returned and the destroy handler ran while the session was still joined; the land's `OnLeave` never ran. After the forward: one close in all, the session cleared, **no session ticket, flip waiter or join bookkeeping left** (the row reads `hasSessionTicketForTesting`, `joinEndStateForTesting(id).waiter` and `joinBookkeepingForTesting`; m3-r observes all of them) | m3-r |
| f5 | The adapter's teardown while a close is held: the close goes on; after release both teardowns ran (count 2) and the log is `[close-end, finalize]` | m3-d |
| f6 | An empty close set: the call returns, one destroy, no close started. Limit: it can't see a close attempt on an unknown ID (the transport returns at once, WebSocketTransport:875) | m3-g |
| f7 | The four existing direct-close rows, unchanged | existing |
| f8 | At the first close's hold, every session in the set is already ended (`joinEndStateForTesting(id).ended`), and a populated deferred-inbound drain is gone with its frames counted as dropped. **Fixture:** the drain is held at `.inboundDrainDispatch` with frames left (TA:3858-3871), so the frames exist when the failure close runs (TA:5203-5207) | source (P2); the row runs it |
| f9 | One physical close per connection, and the first to reach the transport sets the code: failure first, then a lag close: `[4016]`; lag close first, then the failure: `[4010]`, the land's 4016 is not sent. **The lag close is awaited through its own Task's `.syncLagClosed` hold** (`waitForDetachedClosesForTesting` doesn't track it), before the next step | m3-h, m3-i |
| f10 | A join attempt with an owed router answer: the failure close takes it, no frame is sent. **Fixture:** the owed answer is present before the failure and absent before any disconnect or teardown runs (TA:1574, 2350, 5201), so the failure close, not a later step, is what took it | source (P2) |
| f11 | An inbound frame after the failure close is dropped and counted, not dispatched. **Fixture:** a non-ack frame is injected before the disconnect (an ack is handled before the check, TA:3778-3794; the disconnect removes the mark, TA:1582) | source (P2) |

Rows f8, f10 and f11 assert today's behavior from the source (P2); the code PR runs them, and a row that doesn't pass on main is a finding, not a pin.

**Mutants of today's code** (to run in the cloud, with the code PR), each with the row expected to kill it:

| Mutant | Killed by |
|---|---|
| MC1: the close group's awaits are dropped (a fire-and-forget `Task`) | f1, f3 (ordering; see below) |
| MC2: a true hook still runs the direct close | f2 |
| MC3: a false hook returns without closing | f3 |
| MC4: the close set is captured before the hook's await | f3b |
| MC5a: skip `routerAnswerOwed.removeValue` | f10 |
| MC5b: skip `markJoinAttemptClosed` | f7 (`finalFrameClose`'s failure site) |
| MC5c: skip `endedSessions.insert` | f8 (f9 is not a killer: the transport's one-close rule, WebSocketTransport:875-877, and the lag path's own ended mark, TA:5245, already prevent a second close) |
| MC5d: skip `inboundClosedSessions.insert` | f11 |
| MC5e: skip `inboundAfterFlip.removeValue` | f8's populated drain |
| MC6: skip only the dropped-frame increment (`inboundDroppedForJoiningSessions += …`) | f8's counter |

The code PR runs each and records the killer; a mutant no row kills adds a row first.

**MC1 is scheduling-dependent.** Under a fire-and-forget close the destroy handler can run before or after the held close ends, so one observed `[close-start, close-end, finalize]` doesn't rule it out. The plan's completion claim rests on the source (the group's await, P2) and on m3-a's observation, and f1 pins the order that the code produces. The cloud runs MC1 ten times and records how often f1 or f3 goes red; a rate below ten of ten is stated in the code PR, not hidden. If it is below that, the claim is narrowed to "the order is pinned" and not "completion is proved".

**No rows for** (§1): a second `landDidFail` on one adapter; a land that fails before an attach; the benchmark and step-bench adapters; a standalone registration across the close (#1563's); a session ID reused across connections. The last is outside the adapter's contract (`_onConnectImpl`: "a host or transport passes a fresh ID for every connection"), so Codex S2's nil-generation close of a reused ID has no row. The existing test that reuses an ID before the snapshot (TakeoverRetiresOldSessionTests:1442) stays as defense in depth.

## 3. What the rows don't claim

- They don't assert that every session's disconnect ran when the call returned (§1.3, m3-r).
- They don't assert that the failed land sends nothing after the failure (§1.4); they assert what P7 shows.
- They don't pin the winning close code beyond f9's two orders.

## 4. Step 2: one answered entry and one owed command (rev 2)

Rev 1's flow design is replaced. Its constraints still apply: no new `interimAct` (#1427), no lane held (f4a), the hook's await before the decision, creation-only installation, and rows f1–f11 kept as they are.

### 4.1 The shape

```
landDidFail(failure)                      // adapter-isolated; the keeper's failureNotice run awaits it
  query(.landFailedEndsMembership)        // #1763, a step of its own
  if let hook, await hook() { return }    // unchanged: the host branch, a request before the decision
  await closeSessionsForLandFailure(failure):
    await holds.at(.landFailureClose)     // unchanged: before the decision (ClosedGatePendingFailureTests:232, :550)
    let (ends, ticket) = query(.landFailed)   // ONE answered entry; its step decides and writes the model
                                          // the entry's end runs runOwed: .landFailureClose launches the close task
    finishCloseEnd(each end); log         // the host parts, in this segment, before the task can start
    await closeTasks.take(ticket)?.value  // completion; nothing is written after it
```

- **The step (`.landFailed`, an answered query, AdapterMachine).** After PR 1 every record it touches is model state. It reads the close set from the model's membership, `connected ∪ joined`, ordered (PR 1's sorted maps, #1580). For each session, in that order, it makes today's five ends as model functions:
  - the close generation (`connectionGenerations`, else the live join record's, today's `closeGeneration(of:)`, P8 (c));
  - `routerAnswerOwed` removal;
  - the join record's closed mark;
  - `endedSessions` insert;
  - `inboundClosedSessions` insert (PR 1's K4) and the inbound queue's end. Today that end is a core query from actor code (`endInboundQueue` → `lagQuery(.inboundQueueEnd)`, P8 (c)), a hidden entry under spec v6 §0's helper rule; in the step it is the model function itself (`AdapterMachine+Inbound.swift:141`), and its dropped count goes back in the answer (`CloseEndFacts.inboundDropped`).
  
  It owes `.landFailureClose(plan)` only when the set is non-empty (f6: an empty set starts no close). Its answer is the plan's ticket, or none.
- **The plan.** `LandFailureClosePlan`, a named `@PlainData` struct: a ticket (`UInt64`, the model's count of failure closes) and the closes in order (`[Close]`, each a `SessionID` and a `UInt64?` generation). Plain by its parts: the model already holds `SessionID`-keyed `@PlainData` values (`InboundQueue`, P8 (h)). Rev 1's tuple array (Codex M5) is gone.
- **The command (`runOwed`, host code, 0a C5).** It launches ONE task that closes every session in the plan with `.landFailed` in a task group and awaits them all (today's group, TA:5279–5285 at `ccebdb6ed`). It stores the task in a host table keyed by the plan's ticket. It enters no core and awaits nothing (C5; 0a's trap checks it in every row run). The `Task` literal sits directly in the actor-isolated `runOwed` arm, as 0b's fallback does, so it keeps the adapter's isolation and starts only after the caller's segment: the joins' cancels, the count and the log line, which the caller does after the query, still come before the first close. The task isn't counted as host work: the keeper's drain already waits for it (`Notes/solutions/2026-11-26-a-task-created-outside-the-actor-loses-the-actors-isolation-keep-its-first-step-an-actor-call.md`).
- **Every reader sees the close at once.** The ends are written in the deciding step, so the outbound filter, `sendFinalFrameAndClose` and the ingress, which read the model after PR 1, see them before any other entry runs (`Notes/solutions/2026-11-26-a-close-decided-in-one-component-must-be-seen-by-the-others-in-its-segment.md`).
- **The entry is checked.** It goes through the adapter's checked query (`lagQuery`, TA:4696–4699 at `ccebdb6ed`), whose only refusal is a nested entry (`refusesNestedCoreEntry`). This caller is the keeper's link worker, never nested (P8 (a)), so a refusal is unreachable; the code PR asserts on it and adds no fallback that could decide twice.
- **The completion.** `landDidFail` reads the table after its `query` returned. The hand-off ran before `query` returned (P8 (e): the `defer` that ends the entry runs before the return), so the task is in the table. It awaits the task's value and returns. This is the same completion as today's: the call returns when every close has returned.
- **The host branch** is unchanged (rev 1 Q3): on a true hook no entry is made and the model is untouched (MC2's row f2 still kills a close started anyway); on false, the entry runs after the hook's await, so a session that connected meanwhile is in the set (f3b, MC4).

### 4.2 Rule 6 and the keeper's wait (Codex M7)

- **The adapter side.** The decision and its writes are one step; the effects the decision needs (the closes) are issued by the host in that entry's hand-off, after the step and before the entry returns. Nothing after the commit point waits inside a turn, and no later step re-decides. `landDidFail`'s await of the close task is host code that owns no state: the five ends are already written, and it writes nothing when it resumes.
- **The keeper side.** `failureNotice` is a `.prepare` link; its `run` awaits `landDidFail`, and its `apply` passes the progress on unchanged. The drain flow declares no `commits:` link at all, and it is `.uncancellable()` (P8 (a)). So the keeper's destroy handlers wait behind a request, not behind a commit, and FlowLinkCallOutLint's post-commit rule doesn't apply. The rule that permits it is rule 6's "If it does need the result, it's a request, filed before validate" (`Notes/design/handler-principles.md`, the paragraph "A wait after the commit is a window", :125), with §7's "a link's request … asks another machine for its decision … the answering machine changes its own state, in its own commit" (:174).
- **Not a post-commit wait on either side** (the 2026-12-17 decision on rule 6, #546 issuecomment-7802691241). On the adapter, the commit's decision and writes are done before the wait, and the resumed host code writes nothing any decision reads. On the keeper, no commit has happened: the drain flow has no `commits:` link. **The wait is today's, kept unchanged:** the keeper awaits `landDidFail` before its destroy on main (P8 (a)); step 2 moves where the adapter decides, not who waits. The keeper needs completion, not acceptance, because its destroy must follow the closes (rev 1 f1, f3); a call that returned at the entry's answer would let `OnFinalize` run before the closes end (MC1′, §4.5).
- **Why not complete through an input.** A second answered entry (`.landFailureClosed(ticket)`) made by the task would change no model state: the closes' outcome is not a fact the adapter decides on (each close's disconnect comes back through the transport on its own, §1.3). An input that decides nothing is the wrong tool; the task's value is the completion.

### 4.3 The command's kind: why not 0b's writer element

0b's writer policy queues o1's 4017 close as a writer element (`OW.enqueueClose`), behind the session's queued frames. The 4016 closes don't go through the writer today (`TransportAdapter+Outbound.swift:35`: "the failure's 4016 closes don't come through here"), and they close at once. As a writer element they would:
- wait behind queued frames, which changes f9 (the first close to reach the transport sets the code) and `CloseDecisionOrderTests.atOnceCloseDropsFramesAlreadyInTheSessionQueue`;
- need a writer marker for completion, and the writer is finished only later, at `onLandDestroyed`.

So the kind is a task launch, which C5 allows ("may launch a task"). What 0b provides that M3 uses: the adapter's `Owed` enum and `runOwed` switch (one new case), `refusedOwed` (unreachable here, §4.4) and the command-task await lint (one launcher entry, §4.4).

### 4.4 C8 declaration (0a H5) and the lint entry

| Command | Host state it touches | Non-isolated? | Case-2 observers | Task's awaits, in order |
|---|---|---|---|---|
| `.landFailureClose(plan)` | the close-task table (inserted here; removed by the caller's `take`, keyed by the unique ticket, once: see below) | no (actor-isolated) | none: no writer element, no lock-protected table | `transport.closeSession(_, with: .landFailed, generation:)`, once per close, in one task group |

- **The table's second writer** (Review's should on rev 2). `closeSessionsForLandFailure`, which `landDidFail` awaits, removes its own entry in actor code (`closeTasks.take(ticket)`, §4.1), outside any command. It isn't a frozen site: the freezes count `worker.interimAct` sites (ActFreezeLint) and awaits in link workers (LinkWorkerAwaitLint), and `landDidFail` is neither. It isn't land or session state either: the entry is a task handle that belongs to the one call that awaits it, written once by the command and taken once by that call; no step, validate or other reader reads it, and the ticket is unique per plan, so there is no race. The code PR names the take in its body's host-state list, and a row checks that the table is empty after the call returns (no handle leaks).
- **Order class.** Either of 0a H5's classes is fine: the step has no outputs, and the command's host state is disjoint from any. The entry is a query from the keeper's link worker, never a nested send, so `refusedOwed` can't see this kind. No row for it (rev 1's lesson: no row for an unreachable path); the code PR keeps 0b's `refusedOwed` as it is.
- **The task's awaits** go on 0b's launcher list as one entry: the task group of `closeSession` calls, then nothing, with the reason "today's direct close, M3 §4.3".

### 4.5 Rows and mutants

Rows f1–f11 stay as they are and must stay green; they pin the contract the move keeps. New rows:

| Row | Check | Mutant it kills |
|---|---|---|
| g1 | At the first close's hold (the transport's close held, as f8), every session of the set shows all five ends in the model, read through `core.read`, and the adapter made exactly one `.landFailed` entry | MC7: owe one command per session and write each session's ends in a later entry (`core.read` at the hold shows the second session unended) |
| g2 | The call, made on the adapter's own actor, returns only after the held close returned, and leaves no task in the table. The close's task needs that actor to start, so a call that doesn't wait always logs its return before "close-start" | MC1′: `landDidFail` returns after the query without awaiting the task; and a take that leaves the entry in the table |
| g3 | Hook true: no `.landFailed` entry (the entry counter is 0), the model's ends are unwritten | MC2′: the entry runs before the hook's await (f2 and g3 red) |
| g4 | Empty set: no command owed (the entry's owed list is `[]`) and f6's outcome | MC8: owe a command for an empty plan (f6's "zero closes" holds, so only g4 kills it) |
| g5 | The adapter settles while a close is held: the close is not its work | the close task counted as host work |

MC5a–MC5e of rev 1 move with their writes into the step and keep their killers (f10, f7, f8, f11, f8).

### 4.6 What step 2 doesn't change

- **The actions of a failed land's sessions** aren't ended by the failure close today (P8 (b): no `.actionsEnd` in the body); the land's teardown answers a pending action (the move plan's P22). Step 2 adds no end.
- **The lag state** stays as it is; the failure close doesn't end it today.
- **The router-delegate path** (§1.3, f4b) and the hook path stay outside the adapter's step.

## 5. Overlap

**#1556 (#1522, attach-once), head 471499d4b, four commits.**
- **Code:** none. It changes no adapter file and doesn't touch `landDidFail` or `closeSessionsForLandFailure` (P4). Step 1 changes no source at all.
- **A fact M3 uses that it keeps true:** the keeper tells one port, once. At main the port is `failureClosedPort ?? attachedTransport ?? sharedBoundRequester.port` (KM:3251); after #1556, `attachedTransport` (KDF:166). Either way, at most one call per adapter (§1.1).
- **Order:** none. Step 1 adds tests only; a rebase over #1556 touches none of them.

**Move plan, M1 and M2, and B3-3d PR 1c.** Step 1 touches test files only; textual conflicts are the tests' (the four sites keep their names). For step 2: M2's bridge (`.actionSessionEnded`, its admission record) goes into the model's decision next to these writes; if M2 lands first, its row b2 and its mutant name today's `closeSessionsForLandFailure`'s send, and step 2 moves the line.

## 6. Open questions

- **Q1 (answered by Main): which step moves `endedSessions` and `inboundClosedSessions`?** None is named; they ride with the step that moves the disconnect's ended mark into the model (#546, comment 7690892287). §4 states step 2's gate from it. **Rev 2:** B3-1c PR 1 now names both: `endedSessions` moves with `connectionGenerations` and `sessionTickets` (spec v6's PR table), and `inboundClosedSessions` joins its move list (spec v6 K4). So the gate is PR 1.
- **Q2 (closed): a new interim act.** Not proposed (#1427; Review's must).
- **Q3 (closed): the hook's await stays in actor code.** Creation-only installation is documented in the code PR.
- **Q4 (answered by Review on rev 2: no C5 sentence): the completion as a host task's value.** C5 governs what a command does to cores and how an outcome reaches its core; this task enters no core and no core reads its outcome, so C5 has nothing to say. The wait belongs to rule 6 (§4.2). The question was: §4.2 has `landDidFail` await the task the command launched, read from a host table keyed by the plan's ticket. 0a C5 says a command's task returns results "only as a post" to its core; this task returns nothing to the core and completes only the call's own wait. Is that inside C5, or does C5 need one sentence for a completion the caller awaits (and no core reads)?
- **#1563 (filed): a late connection on a failed adapter.** The check goes in the same actor segment as the write that makes the session reachable, at connect, at bind (including a registration in progress) and for the nil-generation case.

## 7. Where step 2 lands in B3-1c (rev 2)

| B3-1c step | What step 2 needs from it | Order |
|---|---|---|
| 0a (#1694) | the owed list and the hand-off at every entry's end; C5 | before |
| 0b | the adapter's `Owed`/`runOwed`, `refusedOwed`, the command-task await lint | before |
| PR 1 (the model move) | membership, `connectionGenerations`, the join record's projection, `routerAnswerOwed`, `endedSessions` and `inboundClosedSessions` (K4) in the model; the outbound filter reads `endedSessions` from the model | **after PR 1**: its own PR, not folded into PR 1 (PR 1 carries its own release A/B, #621) |
| PR 2, PR 3, PR 5 | nothing | any order |
| PR 4 (disconnect, #1740) | PR 4 landed first. Its permanent end (`endMembershipForLand`) answers every outstanding disconnect and frees every lane, but it ran only in the teardown's step, which waits for `landDidFail`: too late for a leave held in its resolver (#1763) | **after #1763**, which runs the permanent end in a step of its own at the start of `landDidFail`, before the host's hook. Step 2 adds no leaving-owner clear and no row for one: the rows are #1763's (`FailedLandHeldLeaveTests`, `LandFailureCloseHeldLeaveTests`). Step 2's `.landFailed` step comes after the hook, so it can't take this over: a stop the hook waits for may itself wait for the leave |

Rule 6 and the spec's helper rule are met by construction (§4.2, "Not a post-commit wait on either side"): no `interimAct`, no lane, no await between the decision and its writes, one hand-off; the keeper's wait is today's request, kept.

## Probes

- `Notes/plans/probes/2026-12-14-m3-land-failure/P1-reachability-census.sh` (`.out`), at 719e7dccd (source unchanged since bf4d4d797). Answers §1.1:
  - the one caller, the guards before it, the one setter, the hook's installation closure and every answer of `stopForFailure` (the whole function, not a window);
  - the host shutdown's code and the admin stop's cause;
  - every `TransportAdapter(` construction, the abandoned-destroy path, the direct-close callers, and the public registration API's callers (none).
- `Notes/plans/probes/2026-12-14-m3-land-failure/P2-session-end-records.sh` (`.out`). Answers §1.2: the body of `closeSessionsForLandFailure`, every site of the five records, the disconnect's own-state end, the gate's reads.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P3-held-close-vs-destroy.sh` (`.swift`, `.out`), the probe the move plan owes. Rev 1 replaces rev 0's counter witness with the destroy handler's log. A throwaway suite, `ProbeM3HeldClose`, on Swift 6.4.3 in the pinned container, ten tests with P6:
  - m3-a direct, m3-b hook true, m3-c hook false, m3-d teardown during a held close (both teardowns ran), m3-e a session that connects while the hook is held, m3-f the adapter as delegate, m3-g an empty set;
  - m3-h and m3-i: the failure and a lag close in both orders (one physical close; the first to reach the transport sets the code), the lag close awaited through its own Task's `.syncLagClosed` hold;
- rev 1's changes (Codex's musts): `close-start` is logged before the connection suspends; m3-b opens the connection's gate first and counts the closes started after the drain; m3-c, m3-h and m3-i as above.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P4-overlap-with-1556.sh` (`.out`). Answers §5: #1556's head changes no adapter file. Run at its head 471499d4b, which is unchanged since rev 0.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P5-close-awaits-the-disconnect.sh` (`.out`). Answers §1.3: the close runs `handleDisconnection`, which awaits the delegate; the disconnect takes both lanes; the keeper's flow is uncancellable.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P6-router-delegate-forward.swift` (`.out`), run by P3's script. Answers §1.3's router row: m3-r, behind a router with `.disconnectForwarding` held, the call returns and the destroy handler runs while the session is still joined; the forward then clears it, with one close in all, no `OnLeave` of the land's, and no session ticket, flip waiter or join record left. The ticket is already gone while the forward is held: the destroy's teardown ended every ticket (`sessionTickets.endAll()`, TA:2165), so the forward finds none to end.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P7-gate-and-final-frame.sh` (`.out`). Its `.out` was regenerated at the merge with main (310920fe5), so its line numbers are about 24 later than this plan's references at bf4d4d797. Answers §1.4: which sends the gate guards, `sendFinalFrameAndClose`'s own guard, the join record's closed mark, the registration's clear of `endedSessions`, the set's 4096 bound.

P1, P2, P4, P5 and P7 are source probes; P3 and P6 are executable. The claims left as **assumptions**, settled by §2's rows in the code PR: f8, f10 and f11 (today's behavior, read from P2), and the kill matrix. Step 2's claims (the commit seam, the compile of the named target) are the deferred plan's probes.

- `Notes/plans/probes/2026-12-14-m3-land-failure/P8-step2-source-facts.sh` (`.out`), rev 2, git grep at main `ccebdb6ed` and 0a's head `c52b6b9bf`, no build. Answers §4: (a) the keeper's caller is a `.prepare` link whose run awaits the port, in a drain flow with no `commits:` link, `.uncancellable()`; (b) today's call and body; (c) `endInboundQueue` is a core query and `closeGeneration(of:)`'s two sources; (d) the `.landFailureClose` hold and its two test users; (e) 0a's `query` ends its entry, and so hands off, before it returns; (f) C5's text on the hook; (g) M2's rows for the pending sequence's consumer; (h) the model's `SessionID`-keyed `@PlainData` values.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P9-step1-rows-at-main.sh` (`.out`), rev 2: rows f1–f11 (`LandFailureCloseContractTests`) and the two `.landFailureClose` hold users at main `ccebdb6ed`, built and run ×3 (macOS debug), the baseline step 2 must keep.

Probes: none — rev 2.1 folds Review's GO on rev 2 (two shoulds, a nit, the answer to Q4): citations and text only; rule 6 and §7 are cited from `Notes/design/handler-principles.md` (:125, :174) at main.

Probes: P8, P9 — rev 2 (step 2 as one answered entry and one owed command, under B3-1c spec v6.13 and 0a). P8 is a source probe (git grep at `ccebdb6ed` and `c52b6b9bf`, quoted in §4); P9 runs step 1's rows at `ccebdb6ed` on the development Mac. Assumptions left for the code PR: g1–g5 and MC7, MC8, MC1′, MC2′ (unbuilt); the plan struct's `@PlainData` compile (by its parts, P8 (h)).

Probes: none — rev 2.2 changes §7's PR 4 row and its note only; the evidence is #1763's rows and its table of main against the change.

Probes: none — rev 2.3 records what the code of step 2 does; its evidence is the rows and mutants in that pull request.

## Pull requests

- **Step 1, one PR: "Pin the land-failure close's contract with rows (#1312 M3, step 1)."** Tests only, no source change:
  - §2's rows f1–f11 and their fixtures, each gate opened in a `defer`;
  - the mutants MC1–MC6, run in the cloud, with the killing row of each recorded;
  - no `Sources/` line, so `ActFreezeLintTests` and the keeper-entry lint are untouched.

  It comes after neither M1 nor M2, and #1556 doesn't affect it.
- **Step 2, one PR, after #1763 (§7): "Decide a failed land's closes in one adapter step (#1312 M3, step 2)."**
  - the `.landFailed` answered query and its step's model writes; the `.landFailureClose` command, its task and the close-task table; `closeSessionsForLandFailure` kept as the query's caller;
  - rows g1–g5 and f1–f11 unchanged; mutants MC7, MC8, MC1′, MC2′ and rev 1's MC5a–MC5e, MC6 in their new places, run in the cloud;
  - 0b's launcher list gains the command's entry; the C8 declaration (§4.4) is in the PR body.
  
  With M1, M2 (#1632) and M4 (#1567) merged, it is #1312's last open row (A30).
