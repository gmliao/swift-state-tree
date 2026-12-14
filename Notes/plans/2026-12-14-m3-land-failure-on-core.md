# Plan: a failed land's session closes on the adapter's core (#1312 M3, B2 row A30)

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

## 4. Step 2, deferred: the flow (design notes)

**Gate.** The flow lands when its five records are model state, so its decision can be an apply and no `interimAct` is added (#1427, Codex M1). The records:
- `routerAnswerOwed` and the join record: B3-3d PR 1c ("the join attempt lifecycle and the owed answer", #1541 merged as 1c-1) is where the join half moves;
- `inboundAfterFlip`: M1 of the move plan, which takes the drain half;
- `endedSessions` and `inboundClosedSessions`: B3 §2.4 lists both as state leaving the actor, and §3.3 has the disconnect mark the session ended in the model, but no B3 PR names their move (Main recorded the gap at #546, comment 7690892287). Until a step claims them they ride with the step that moves the disconnect's ended mark into the model.

So step 2's gate is: **`endedSessions` and `inboundClosedSessions` in the adapter's model (B3 §2.4; the gap recorded at #546 comment 7690892287), plus M1's `inboundAfterFlip` and 1c's join records.**

**Design, as notes for that plan revision:**
- **Who decides and who does.** The step decides the close set in the model; the host issues the close work as a request from the commit's step; completion comes back as an input that ends the flow and answers the keeper's held call. No effect is issued inside a link body (Codex M1).
- **The host branch stays outside the flow.** The hook's await is a request whose answer is a Bool and nothing is read before it or written after it; its `false` becomes the input that re-reads (Codex Q3; Main's). Creation-only installation is the invariant.
- **A named plain-data target.** The close list is a named `FlowValue` struct (like `LeavePlan`), not a `[(SessionID, UInt64?)]` tuple array, which isn't one (Codex M5, Flow.swift:1124). The input's payload type is named, and that plan's probes include a compile probe.
- **No lane held.** On the adapter-delegate path a close waits for the disconnect chain that takes `.membership` (§1.3), so a flow holding it deadlocks (f4a, which a lane mutant must kill). With a router the forward isn't awaited, so f4b doesn't show the hazard. That's why f4a stays.
- **Epoch binding depends on the commit seam** (Codex S4): `flowEndStale` sweeps only instances before their commit (Flow.swift:2160-2177), so "not bound to the membership epoch" holds once the close is past the commit. That plan picks the commit and states it; f5 pins the outcome.
- **The caller's policy** (Codex S5). `try? await sendAndWait` hides a flow failure while the keeper moves on to its destroy. That plan specifies it: the flow's only failure is the core's end, so the call logs once and returns, which is today's outcome when a close can't run; or it proves every exit.
- **Rows f1–f11 stay as they are** and must stay green.

## 5. Overlap

**#1556 (#1522, attach-once), head 471499d4b, four commits.**
- **Code:** none. It changes no adapter file and doesn't touch `landDidFail` or `closeSessionsForLandFailure` (P4). Step 1 changes no source at all.
- **A fact M3 uses that it keeps true:** the keeper tells one port, once. At main the port is `failureClosedPort ?? attachedTransport ?? sharedBoundRequester.port` (KM:3251); after #1556, `attachedTransport` (KDF:166). Either way, at most one call per adapter (§1.1).
- **Order:** none. Step 1 adds tests only; a rebase over #1556 touches none of them.

**Move plan, M1 and M2, and B3-3d PR 1c.** Step 1 touches test files only; textual conflicts are the tests' (the four sites keep their names). For step 2: M2's bridge (`.actionSessionEnded`, its admission record) goes into the model's decision next to these writes; if M2 lands first, its row b2 and its mutant name today's `closeSessionsForLandFailure`'s send, and step 2 moves the line.

## 6. Open questions

- **Q1 (answered by Main): which step moves `endedSessions` and `inboundClosedSessions`?** None is named; they ride with the step that moves the disconnect's ended mark into the model (#546, comment 7690892287). §4 states step 2's gate from it.
- **Q2 (closed): a new interim act.** Not proposed (#1427; Review's must).
- **Q3 (closed): the hook's await stays in actor code.** Creation-only installation is documented in the code PR.
- **#1563 (filed): a late connection on a failed adapter.** The check goes in the same actor segment as the write that makes the session reachable, at connect, at bind (including a registration in progress) and for the nil-generation case.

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

## Pull requests

- **Step 1, one PR: "Pin the land-failure close's contract with rows (#1312 M3, step 1)."** Tests only, no source change:
  - §2's rows f1–f11 and their fixtures, each gate opened in a `defer`;
  - the mutants MC1–MC6, run in the cloud, with the killing row of each recorded;
  - no `Sources/` line, so `ActFreezeLintTests` and the keeper-entry lint are untouched.

  It comes after neither M1 nor M2, and #1556 doesn't affect it.
- **Step 2, one PR, after Q1's step:** the flow (§4), with its own plan revision first. It doesn't close #1312: M2 and M4 remain.
