# Plan: a failed land's session closes on the adapter's core (#1312 M3, B2 row A30)

Rev 0, plan only. Base: main at bf4d4d797. Read against #1556's head (471499d4b, #1522's attach-once, four commits) for the overlap (§4).

This is M3 of the move plan (`2026-12-14-action-reply-fence.md`, #1531, rev 2.1, §5 "M3"). That plan outlines it: `landDidFail` has two branches, the host's hook and the adapter's own close; the per-session state should end in a core step; the keeper awaits the call before it destroys the land (Codex M7: completion, not acceptance); a probe is owed, a held close against the destruction on both paths. This plan does the reachability census first (§1), then the design (§2), the rows and mutants (§3), the overlap (§4) and the open questions (§5).

Lessons applied, from the coordinator's brief:
- **A reachability census first.** §1 says which branch each caller reaches, and §3 writes no row for a path §1 shows unreachable.
- **Every session-end bridge needs a remover.** §2.3 lists each record the close writes and who removes it. M3 adds no new record.
- **Refusal by absence beats remembered ended state.** §2.3 and Q1 say where it applies and where it doesn't.

## 1. Today (P1, P2, P5)

**Who calls it.**
- One caller in `Sources`: the keeper's drain flow, `failureNotice` link (`KeeperDrainFlow.swift:88`), which tells the port the begin captured (`teardownPort`).
- The drain flow is `.uncancellable()` (KDF:143), so the caller is never cancelled.
- A keeper drains once and an adapter has one keeper, so **an adapter gets at most one `landDidFail`**. That holds at main (`failureClosedPort ?? attachedTransport`, KM:3266) and at #1556's head (`attachedTransport`, KDF:166) alike (P4).

**The call** (`TransportAdapter+LandKeeperTransport.swift:123`):
```
if let landFailureHook, await landFailureHook() { return }
await closeSessionsForLandFailure(failure)
```
The keeper awaits it, then runs its destroy handlers, then `onLandDestroyed` (which sends `.membershipTeardown`). So the closes finish before the destroy.

**The host branch.**
- `LandManager` installs the hook (LandManager:651) only `if let stop = landFailureStop.current`: the one production setter, set once at creation.
- The hook is the host's `stopForFailure` (`NIOLandServer.swift:266`). It returns true once the router closed the instance's sessions with 4016, and false when no stop will close them: its own stop found no instance (:322), or the epoch is no longer stored (:326).
- On true the adapter closes nothing and writes nothing. The router's closes end each session through its disconnect (the disconnect's own-state end, TA:1560).

**The direct branch** (`closeSessionsForLandFailure`, TA:5153; the move plan's TA:5176 is stale) is reached when there is no hook, or the hook says false. It is reachable in production in both cases: a `LandManager` whose host never installed a stop, and the two false answers above. In one actor segment it reads the close set (`connectedSessions ∪ joinedSessions`), writes five things per session, then awaits the closes in a task group:

| Write, per session | Reader | Remover |
|---|---|---|
| `routerAnswerOwed.removeValue` | the router's answer for a join attempt | it removes the obligation itself |
| `markJoinAttemptClosed` | a join's end finds its attempt closed | the join's end, or the disconnect |
| `endedSessions.insert` | outbound filter, stale-join check, lag, a join's end (`joinEndStateForTesting`) | bounded set that evicts; re-registration removes (TA:2017, 3637) |
| `inboundClosedSessions.insert` | ingress drops and counts the frame (TA:3743) | the disconnect (TA:1575) |
| `inboundAfterFlip.removeValue` | the drain's frames, counted as dropped | it removes the drain itself |

(P2 lists every site.) The close set excludes a routed attempt with no admission yet (test `failureCloseSet`, TakeoverRetiresOldSessionTests:667).

**What a close does.** `WebSocketTransport.closeSession` runs `handleDisconnection` first, and that awaits the delegate's `onDisconnect` (WebSocketTransport:877, 615), before it closes the connection (P5). With the adapter or the router as delegate, each close therefore waits for the session's disconnect chain, which takes the session lane and `.membership` (TA+Flows:354).

**The output gate** is closed in the failing segment (`closeOutputs(for:)`, +LandKeeperTransport:112), so no frame enqueues after a failure whatever `endedSessions` holds (Outbound:41).

**Who else reaches the adapter's teardown.** The keeper's own `onLandDestroyed` follows `landDidFail`'s return, so it can't overlap the call. One other path can: the host's abandoned-destroy step (`NIOLandServer.swift:425`, `endSessions(ofAbandoned:)`) calls `endSessionTicketsForTeardown` for a destroy the host gave up on.

**Who calls the direct close besides the call.** Only tests (4 sites in 3 files). The benchmark and step-bench adapters have no hook but never fail a land.

**What is not a bug today.** Reading the close set after the hook's await is not a stale read: the set is read in the segment after the await, so a session that connects while the hook is held is in it (P3 m3-e). M3 is a conformance move and a preparation for M2's bridge, not a fix for a known bug. It should say so in its PR.

## 2. Design

### 2.1 The shape

```
landDidFail(failure):
    if let hook = landFailureHook, await hook() { return }     // actor code, no state read or written
    _ = try? await sendAndWait(.landFailureClose(failure), cancellation: .ignoresCancel)
```

**The host branch stays in actor code, on purpose.** The hook is a host request whose answer is a Bool. Nothing in the adapter is read before it or written after it by this function; the only consequence of `false` is to submit an input, whose step re-reads everything. That is the rule's shape (an async request whose result comes back as an input), so the branch needs no flow link. The census shows no other write (P1: `landFailureHook` is written once, at creation).

**The direct branch is one flow**, `landFailure`, begun by the new input `.landFailureClose(failure)` with the call's caller held:
- **`end`**, a fenced act (`worker.interimAct`), the same interim exception as the disconnect's `detach`: the five writes of §1 for every session in the close set, and the log line. It returns the list of `(session, generation)` to close. Today's order is kept: every session's state ends in this one segment, before the first close starts (row f8).
- **`close`**: its worker awaits `transport.closeSession(session, with: .landFailed, generation:)` for all of them in a task group, as today. The flow ends after it, and that end answers the held caller. **The call returns when the closes complete, not when the input is accepted** (Codex M7). `sendAndWait` returns at the flow's end, as the disconnect's caller does (P5).

Both links are `prepare`/`run`/`validate`/`apply` with `.accept` validate, like the disconnect's. No effectful call sits in a link body except the close itself, which is the link's `run`, as the keeper's own drain-flow notice link does.

### 2.2 What the flow does not do

- **It holds no lane.** Each close runs the session's disconnect (§1, P5), which takes the session lane and `.membership`. A flow that held `.membership` across its closes would wait on a disconnect that waits on it. Row f4 holds the transport's delegate wired to the adapter and expects the call to return; mutant MM5 makes the flow take `.membership`.
- **It isn't bound to the membership epoch.** `.membershipTeardown` (`endMembershipEpoch`, which bumps the epoch and sweeps flows begun under the old one) must not end it. A teardown that arrives during the closes is the host's abandoned destroy (§1), and today the closes go on, the call returns when they finish and the keeper's destroy follows. Row f5 pins that, and MM6 binds the flow to the epoch.
- **It keeps no failure flag and no "already failed" row.** An adapter gets one call (§1), and the output gate, not the flow, carries "the land failed" for every reader.

### 2.3 The records (the bridge's removers) and refusal by absence

**M3 adds no record.** The flow instance is the only new state, and its last link removes it. The five writes are the same writes, in the same segment, with the same removers as the table in §1. The bridge this step is for M2 (§4): M2's `.actionSessionEnded` send and its `endedRegistrations` insert go in `end`, next to these, with M2's remover (the connection's write or removal).

**Where absence could replace a remembered record, and why M3 doesn't:**
- `endedSessions` for a failed land. The output gate already refuses every outbound frame, but a join whose end runs after the failure reads `endedSessions` to find its admission ended and undo it (`finalFrameClose`'s "failure" site, TakeoverRetiresOldSessionTests:880). Replacing it means every reader of `endedSessions` also reads the gate. That is a behavior change in six readers for a failure that happens once per land, so M3 keeps the record (the set is bounded and evicts).
- `inboundClosedSessions`. Dropping it would send the frames to a keeper that answers `landClosed`, and change a counter (`inboundDroppedForJoiningSessions`). It lives no longer than the adapter, and the adapter ends at the destroy that follows.

Q1 (§5) names the one place absence would fix a gap, a session that connects after the close set was read.

### 2.4 The call's callers

The tests that call `closeSessionsForLandFailure` directly (4 sites) call `landDidFail` on an adapter with no hook instead; the keeper isn't needed for the direct branch. The method is removed, so nothing but `landDidFail` can reach `end` and `close`.

## 3. Rows and mutants

Each row goes red first in the code PR. Rows f1–f6 run through a real keeper whose transport is the adapter (the P3 fixture); the held thing is the connection's close.

| Row | What it checks | Claim |
|---|---|---|
| f1 | Direct branch: the close is held; `landDidFail` hasn't returned; `teardownTicketEnds` is 0. Release: it returns, then the destroy runs (`teardownTicketEnds` 1) | completion, not acceptance (P3 m3-a) |
| f2 | Hook true, held: the adapter has closed nothing, the destroy hasn't run; release: the destroy runs, the adapter's connection never got a close | the host branch (P3 m3-b) |
| f3 | Hook false: the fallback's close starts only after the hook returned, then the destroy waits for it | the fallthrough (P3 m3-c) |
| f3b | Hook false, a session connects while the hook is held: it is closed by the fallback | the set is read in the step, after the hook (P3 m3-e) |
| f4 | The transport's delegate is the adapter: the call returns, and the session's disconnect ran while the close was held | no lane held (P3 m3-f) |
| f5 | `endSessionTicketsForTeardown` while a close is held: the close goes on, the call returns after it, the destroy follows | not epoch-bound (P3 m3-d) |
| f6 | An empty close set: the call returns at once and the destroy follows | zero targets |
| f7 | The four existing direct-close tests, changed to `landDidFail`, with the same expectations | no behavior change |
| f8 | At the first close's hold, every session in the set is already ended (`joinEndStateForTesting(id).ended`) and its drain is gone | the state ends in one segment before any close |

**No rows for** (§1's census): a second `landDidFail` on one adapter; the flow's `onDrain` and `onCancelled` (the adapter's core never drains; the caller ignores cancellation and the keeper's flow is uncancellable); `onFailure` (the act returns nil only if the core ended); a land that fails before an attach (the keeper has no port to call); the benchmark and step-bench adapters.

**Mutants** (to run in the cloud, with the code PR):
- **MM1:** the `close` link doesn't await its group. f1 goes red.
- **MM2:** a true hook still runs the direct close. f2 goes red.
- **MM3:** a false hook returns without closing. f3 goes red.
- **MM4:** the close set is read before the hook and passed in. f3b goes red.
- **MM5:** the flow acquires `.membership`. f4 times out.
- **MM6:** the flow is bound to the membership epoch. f5 goes red.
- **MM7:** `end` skips one of the five writes, each in turn. The existing rows of f7, and f8, are expected to kill all five; the code PR checks which row kills which, and adds a row for any that survives.

## 4. Overlap

**#1556 (#1522, attach-once), head 471499d4b.**
- **Code:** none. It changes no adapter file and doesn't touch `landDidFail` or `closeSessionsForLandFailure` (P4: the diff of `Sources/SwiftStateTreeTransport` has no match). Its keeper-side changes are `failureClosedPort` (deleted), the notify payload's `later` (deleted) and `teardownPort`'s capture (`attachedTransport` only).
- **A fact M3 uses that it keeps true:** the keeper tells one port, once. At main that is `failureClosedPort ?? attachedTransport`; after #1556 it is `attachedTransport`. Either way an adapter's `landDidFail` runs at most once, which is why §3 has no second-call row.
- **Order:** none required. If #1556 merges first, nothing here changes. If M3 merges first, #1556 rebases over nothing of this plan's.
- Its D3 (`failureClosedPort` deleted) matters to M3 in one way only: after it, a port bound after a failure is refused, so the adapter that gets the call is the attached one. The port told is not M3's concern.

**Move plan, M1 and M2.**
- M3 waits for neither (the move plan says M3 can be planned now). Textual conflicts only: M1 and M2 add inputs to `AdapterMachine.Input` and flows to `AdapterFlowBehavior`. The new definition goes last, so the membership starts' indices (2 to 6, checked by a `precondition`) don't move.
- **M2's bridge.** M2's row b2 and its mutant name `closeSessionsForLandFailure`'s `send`. If M3 lands first, M2 puts the `send(.actionSessionEnded)` and the `endedRegistrations` insert in `end`, and b2's mutant names the step. If M2 lands first, M3 moves the same lines into `end`. One line either way.
- **M2's rule that a close without a disconnect needs a bridge** doesn't reach the host branch: the router's closes end each session through its disconnect, which is a bridge already.

**B3-3d PR 1c.** It edits the same `TransportAdapter.swift` regions as the membership flows, not the failure path. Textual only.

## 5. Open questions

- **Q1 (for Review and the coordinator): a session that connects after the close set is read.** In the direct branch it is never closed with 4016: the keeper's destroy follows and the adapter ends with its connection open. The host branch has the router for it. Reached in production only after a false hook or with no stop installed, so it is rare, and it is today's behavior. **By absence it is a small fix:** `onConnect` and the registration on an adapter whose `outputGate.isClosed` close the connection with 4016 themselves, and no record is needed. M3 doesn't include it (a behavior change, with its own rows). Recommend a follow-up issue if Review agrees.
- **Q2: should the `end` act be the model's own step?** Today the adapter's state is on the actor (B3's interim exception, the disconnect's `detach` does the same). M3 uses the same exception and moves with B3-1c when the state moves into the model. No decision needed unless Review wants the move first.
- **Q3: the hook's await in actor code.** §2.1 argues that it needs no core path. If Review reads rule 6 more strictly (a request goes out as a link's `run`), the alternative is a first link `host` (resolving Bool) whose `run` awaits the hook, and `end`/`close` pass on when it said true. It costs one link and one `passingOn`; f2 and f3 hold for either. This plan chose the smaller shape.

## Probes

- `Notes/plans/probes/2026-12-14-m3-land-failure/P1-reachability-census.sh` (`.out`), at bf4d4d797. Answers §1's census:
  - the one caller, the one setter, the false answers of `stopForFailure`;
  - every `TransportAdapter(` construction, and the abandoned-destroy path;
  - the callers of `closeSessionsForLandFailure`, which are tests.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P2-session-end-records.sh` (`.out`). Answers §1's table and §2.3:
  - the body of `closeSessionsForLandFailure`;
  - every site of the five records, and the disconnect's own-state end;
  - the output gate's close and reads.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P3-held-close-vs-destroy.sh` (`.swift`, `.out`), the probe the move plan owes. A throwaway suite, `ProbeM3HeldClose`, in `SwiftStateTreeTransportTests`, run on Swift 6.4.3 in the pinned container. It records today's behavior, which M3 keeps:
  - m3-a: the direct branch, a held close against the destroy;
  - m3-b: the host branch, a held hook against the destroy;
  - m3-c: a false hook falls through to the close;
  - m3-d: the adapter's teardown during a held close;
  - m3-e: a session that connects while the hook is held is closed by the fallback;
  - m3-f: with the delegate wired, each close runs the session's disconnect while the call waits.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P4-overlap-with-1556.sh` (`.out`). Answers §4: what #1556's head changes on the failure path, and that it doesn't touch the adapter's.
- `Notes/plans/probes/2026-12-14-m3-land-failure/P5-close-awaits-the-disconnect.sh` (`.out`). Answers §2.2: the close runs the disconnect before it closes the connection, the disconnect takes the lanes, and the keeper's flow is uncancellable.

P1, P2, P4 and P5 are source probes; P3 is executable. The claims about the new flow itself (a caller answered at the flow's end after a run link; a flow not bound to the epoch survives `.membershipTeardown`) are **assumptions** for now: the disconnect's caller (TA:1547) and the repair flow show the first, and `flowEndStale` ends only instances whose generation moved (Flow.swift:2165) shows the second. Rows f1 and f5 settle them in the code PR.

## Pull requests

- **M3, one PR: "Close a failed land's sessions on the adapter's core (#1312 M3)."** It contains:
  - the input `.landFailureClose`, the flow `landFailure` (`end`, `close`), and `landDidFail`'s new body;
  - the removal of `closeSessionsForLandFailure`, and the four tests' change to `landDidFail`;
  - §3's rows and mutants (the mutants for the cloud);
  - a solutions entry if a row finds a trap (none expected).

  It comes after neither M1 nor M2. It doesn't close #1312: M2 and M4 remain.
