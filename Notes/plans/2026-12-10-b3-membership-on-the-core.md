# B3: membership, join, inbound and the initial sync on the adapter's core (#546)

**Status:** rev 2, plan only. Rev 2 folds Review's round 1 on #1249 (review 6275893646) after a talk with Code-1: the lane's wake path and FIFO handoff, probed (§3.1.1, P-B3-3, MF1); every wait before each chain's commit point, the flip folded into the keeper join's request, `registerSession` out of the chain (§3.1.2, MF2); no player lane (§3.1.3); the port calls re-anchored on #1248 rev 0.5.17 (§3.2, MF3); the compensation as a link that holds the lane (§3.3, S). Rev 1 folded Review's round 0 on #1249: lanes as instance-owned locks (§3.1); the disconnect waits and the held links' deadlines (§3.3, S1); probe P-B3-2 (S2); the G table with red tests. Rev 0: no code before Review's GO. Read at main `b4acf677`, after #1241 (the flow engine's D27 tripwires). B2 ends with B2-3 (#1246). This plan builds on the B3 outline in `2026-11-19-adapter-turn-core-rewrite.md` §4 and on the B2 plan's "Design inputs for B3" and its item 5, `2026-12-09-b2-adapter-chains.md`. Where the outline and the B2 plan disagree (one land-wide membership domain against per-session and per-player lanes), question Q1 decides.

## 1. What B3 does

At the end of B3 the adapter machine owns membership, join, inbound and the initial sync. That covers rows A1–A13, A15–A17 and A20–A23 of the B2 plan's inventory, re-anchored at main in §2. Every chain in these rows runs as a flow on the adapter's core:
- join: session lane → keeper join (the keeper's commit, admission and OnJoin inside it) → compensation if the session ended → the commit (`bind`), whose outbox registers with the transport and starts the initial sync;
- register: session lane → keeper entry read → the commit;
- leave: session lane → keeper leave → its tail.

What goes away:
- the actor's membership queue (`enqueueMembership` / `membershipTurn`);
- B2's flip and held-event bridges;
- the legacy driver's queries.

`MembershipCoordinator` becomes a value type on the machine. The outline's public changes land here:
- the required `WithdrawToken`;
- `Transport` defaults that ignore the connection generation (#240);
- `JoinAdmission.refused`;
- the D2 stamp.

What stays out of B3:
- actions (B4);
- the freeze's control (A29, B5);
- the sync commit (B2's), the outbound writer (A26–A28) and land destruction (A32).

## 2. Inventory at `b4acf677`

TA is `TransportAdapter.swift`, LKT `TransportAdapter+LandKeeperTransport.swift`, MC `MembershipCoordinator.swift`, Mem `TransportAdapter+Membership.swift` and Out `TransportAdapter+Outbound.swift`. The B2 plan's rows were re-anchored here by reading the code; its classes (W, M, X) are kept. The LSP's call hierarchy returned nothing at this commit (an unbuilt index), so the chains come from reading and grep.

### 2.1 The rows B3 moves

| # | current anchor | chain (awaits in order) | guard after the await, today |
|---|---|---|---|
| A1 | TA:3822–3904 | `enqueueMembership` → item `Task` (TA:3869) → `membershipTurn` continuation (TA:3892) → operation → `endMembershipItem` | none needed (FIFO, except a join's end passes other sessions' starts); **no epoch, and teardown doesn't withdraw queued items** |
| A2, A4 | TA:1453–1539 | disconnect item → `keeper.leaveEntry` or `keeper.leave` (TA:1511/1513, the queue held across OnLeave) → player clear (TA:1539 → :1441) | generation only when one is passed (TA:1456–1465); the clear re-reads membership, with no ticket |
| A3 | TA:2694–2784 | join start item → `keeper.makeJoin` (synchronous) → `handle.waitForIntake()` (TA:2782) | in-queue checks; the record is written before the await |
| A5, A6 | TA:2865–2909, 2354–2412 | completion `Task` (TA:2771): `handle.outcome()` → `keeperReturned` write (TA:2775) → join end item → `keeper.entrySession` (TA:2892) → admit | `admittedTicket == senderTicket`; entry generation; **TA:2775 writes by session ID with no attempt identity** (checked) |
| A7 | TA:3013–3031 | `undoClosedAdmission` → `keeper.leaveEntry(generation)` (TA:3027) → player clear (TA:3029) | entry `Epoch`; the clear re-reads membership |
| A8, A9 | TA:1580–1727 | ticket at enqueue → register item → `keeper.entrySession` (TA:1666) → `_registerSessionImpl` | `sessionTickets.resolve` plus a re-read of `joinAttempts`; A9's read and bind share the executor |
| A10 | TA:1856–1874 | `webSocketTransport.registerSession` (TA:1863) → `connectionGenerations` | `ifCurrent` on the write; **the answer `.registered` (TA:1874) isn't re-checked after the await** (checked) |
| A11 | TA:2034–2046, 2118–2121 | flip-timeout `Task` (TA:2040): `safeTaskSleep` → membership item → `timeOutJoin` | **ticket and `inTurn` only, no attempt or binding** (checked); teardown doesn't withdraw it |
| A12 | TA:2082–2116 | router budget → `answerJoinBudget`, one segment | `attemptEnd ===`, record `.started`, `isLive`, `!keeperReturned` |
| A13 | TA:1385–1396, 1453–1465 | `onConnect` overwrites by ID (MC:69–72); a nil-generation disconnect acts by ID | none (NIO mints fresh IDs) |
| A15, A16 | TA:3082–3160, 589–603 | deferral → `InboundDrain` at the flip (TA:5135–5141) → drain `Task` (TA:595) → `dispatchInbound` | drain ticket (TA:3142) plus `sessionTickets.isCurrent` (TA:3153) |
| A17 | TA:3164–3217 | `routingTable.route(…, admittedAs:)` (TA:3217) | `InboundSender` stamp and ticket |
| A20 | TA:6917–6935, 1938–1974 | legacy join → `withInitialSync` → `sendJoinResponse` → `_syncStateForNewPlayer` | sequential code; **the handover compares the player ID, not a ticket** (TA:1944–1958) |
| A21, A22 | TA:6116–6183 | `keeper.currentStateLocatedErased()` (TA:6135) → guards → `runSyncPhase` | ticket, membership re-read, `outputGate`, `syncPhaseCommits ==` |
| A23 | TA:1967–1972 | the `initialSyncingPlayers` mark | the ticket in the map (`defer`) |
| A31 | TA:1882–1895 | `endSessionTicketsForTeardown`: `endAll`, the lag's `.lagEndAll`, drains removed, `failInTurnJoin(.landClosed)` | **doesn't touch `joinAttempts`, the coordinator, the membership queue, `initialSyncingPlayers` or `registrationTicketHolders`** |

### 2.2 What else runs off the actor

- **`Task {}` on these paths:**
  - TA:595: the drain;
  - TA:1738 and :1745: `closeSessionDetached`;
  - TA:2040: the flip timeout;
  - TA:2771: the join's completion;
  - TA:3122: the inbound-overflow close;
  - TA:3869: the membership item;
  - TA:4544 and :4572: the land-failure close and the lag close;
  - Out:92: the ceiling close;
  - in the router, LandRouter.swift:397 (the disconnect forward) and :1179 (`awaitFlip`).
- **Continuations:**
  - `membershipTurnWaiters` (TA:929);
  - `joinWaiters` (TA:663, `withCheckedThrowingContinuation` at TA:2167);
  - `KeeperJoinIntake.waiters` (`KeeperJoinTypes.swift:88`, :101).

### 2.3 Gaps the move must close or keep (rev 1: red tests)

The red tests are on `wip/546-b3-gaps` @c7a9498f (main `b4acf677` plus the tests, no Sources change). They are B3's inputs, not fixes.

| gap | rows | result on main | why, or the raw line |
|---|---|---|---|
| G1 | A1, A31 | **red** | A join queued behind a held item starts after the teardown, and the keeper runs it: `✘ … recorded an issue at TransportAdapterRegisterSessionTests.swift:608:9: Expectation failed: result == nil` and `:609:9: Expectation failed: await f.keeper.currentState().joins == 1`. Closed by §3.3's epoch. |
| G2 | A5 | not red: guarded | `joinAttempts` is removed only by `finishJoinQueued`'s defer (TA:2799), after the `keeperReturned` write, and `startJoinQueued` refuses a second attempt while the record exists (TA:2731). So no other attempt's record can be there. Review confirmed the reading. |
| G3 | A10 | **red** | A teardown during the join's transport registration still answers a join result: `✘ … recorded an issue at TransportAdapterRegisterSessionTests.swift:581:9: Expectation failed: result == nil`. The hold stands in for `WebSocketTransport.registerSession`'s await; another transport has no real await there. Closed by the request's result step re-reading the epoch. |
| G4 | A11 | not red: guarded | `admitJoining` issues a fresh session ticket per admission (TA:2001), so the ticket identifies the attempt. The flip gate's timeout (§3.3) replaces the `Task`. |
| G5 | A20 | not red: unreachable today | The handover compares the player ID; a wrong match needs the same session ID re-admitted for the same player. NIO mints a fresh `SessionID` per connection. Kept for the D2 stamp's reused-ID rows (B3-4). |
| G6 | A2, A7 | not a gap | The player clear re-reads membership in its segment, which is the right check: a newer session of the player keeps its state (§3.3). |
| G7 | A13 | not red: unreachable today | A nil-generation disconnect (the router's leave-and-close, `LandRouter.swift:581`) acts by ID; a wrong target needs a reused `SessionID`, as G5. Kept for B3-4. |

**In production today.** G1 and G3 appear only during a teardown: a land's destroy or the host's shutdown, whose next steps close every connection. The worst case seen is a JoinResponse just before the close. They belong to #548's class (a teardown during a join), so no new issue.

### 2.4 State that leaves the actor

`joinAttempts`, `memberJoinAttempts`, `joiningSessions`, `joinWaiters`, `sessionTickets`, `registrationTicketHolders`, `connectionGenerations`, `endedSessions`, `inboundAfterFlip`, `inboundClosedSessions`, `inboundDrainsRunning`, `initialSyncingPlayers`, `membershipWaiting` (removed), `membershipTurnWaiters` (removed), and `MembershipCoordinator`'s maps (as a value type).

Q4 asks about the out-of-core writes the chains make:
- the transport's player map (`registerSession`);
- the router's admission (`LandRouter`);
- the keeper's join intake.

## 3. Design

### 3.1 Session lanes as instance-owned locks (Q1; rev 2: the wake path, FIFO, no player lane)

Today's queue serializes every membership item of the land (A1). Only per-session order is needed. The land-wide order is head-of-line blocking: a join's CanJoin resolvers hold every other session's disconnect (A3, A4). #1190 softened it by letting a join's end pass other sessions' starts.

**B3 orders each chain on its session's lane, `.session(SessionID)`:** a connection's own operations (A2, A3, A5, A8, A11, A13, A15). Rev 1's player lane is gone (§3.1.3).

**A lane is a lock its flow instance owns, not a turn-core hold.** Rev 0 built lanes on `Hold`, and Review's round 0 showed why that fails:
- A hold is a count, not an owner. P-B3-2 (a): two requests hold `.k(1)` at once, and a parked input waits for both.
- A hold ends with its request. P-B3-2 (c): when the next link's request is filed in a later step than the completion, a parked input steps in between.

#### 3.1.1 The lock (verified by P-B3-3, with no engine change)

The shape is Code-1's (2026-12-10). It is built on what the engine has at `b4acf677`:
- **Take or queue.** The chain's first link is `.validate("lane", acquires: "session")`. Its apply either takes the lane (`lanes[s].owner = ticket`) or appends the ticket to the lane's FIFO queue (`lanes[s].queue`). Either way the instance holds the acquire: the queue slot is acquired too.
- **Park.** The next link is a gate: `owner == ticket ? .open : .wait(.lane(s, ticket))`. Each waiter parks on its own key, so a release wakes exactly one instance.
- **Release, as plain data.** The engine calls `flowReleaseAcquired(_:of:)` at every exit (done, refusal, supersede, cancel, drain, failure, end-all). The adapter's forward gets no turn, so it only writes the model:
  - if the instance owns the lane: `owner = nil` and the lane goes into the outbox's `freed` list;
  - if it is queued: its ticket leaves the queue.

  So a waiter cancelled, superseded or ended while queued leaves the queue through the same forward (P-B3-3 (C)).
- **Hand off, in the host's drain.** After every engine entry (`flowBegin`, `flowResult`, `flowResume`, `flowTimer`, `flowCallerWake`, `flowRelease`, `flowEndAll`, and `handleWaitEnded`'s `flowWaitEnded`), the host drains `freed` with the turn it already holds. For each freed lane with a waiter:
  1. the oldest queued ticket becomes the owner;
  2. then its key alone is released with `flowRelease(where: { $0 == .lane(s, oldest) })`.

  The call is sequential, after the entry returned, never nested in the exit (MF1). The woken gate re-checks `owner == ticket`. A stale wake (a release of its key without a handoff) re-parks (P-B3-3 (D)).
- **Fairness: FIFO handoff, not wake-all.** The lane goes to the oldest waiter before it wakes (Hoare-style handoff, as a ticket lock hands the lock to the next ticket). Wake-all plus re-validate (Mesa) would let any waiter win and can starve the oldest. FIFO matches today's membership queue for one session.

P-B3-3 ran it:
- three joins contend;
- the first commits and exits, and the drain hands the lane to the second, which resumes;
- the third, cancelled while queued, leaves the queue;
- the second's exit frees the lane with nobody waiting.

**What the probe also found.** A link can't name its own instance (`FlowInstanceID`), while the forward gets only the instance. The probe bound the two by predicting the ID at the begin (`flows.nextInstance + 1`, which `flowBegin` then assigns, Flow.swift:1064). That works, but it relies on the engine's numbering. Q3 asks for the narrow engine fix.

**Fixed order.** A chain holds one lane, taken at its first link and released only at its exit. So no wait cycle can form. The non-request waits are covered too: every wait in the chain runs while the instance owns the lane.

#### 3.1.2 Each chain's commit point (MF2, #161, handler rule 6)

Every wait comes before the chain's commit point. After it nothing waits: P9's `FlowNoWaits` types it (FlowBuilder.swift:20–24: past `commits:` a gate's wait key is `Never`). Effects after the commit are outbox entries drained in the commit's own step, or host state that a later input updates under a ticket. They are never flow waits.

**Join**, in links:
1. `lane` (take or queue);
2. the lane gate;
3. `keeperJoin`, a `.prepare` request, not the commit. It runs the keeper's join: CanJoin and its resolvers, then the keeper's commit in its own input turn. In #1248 rev 0.5.17 that commit inserts, admits and runs OnJoin in one keeper step, then replies through its handoff (§7.5, the order of one join item). **So the request's result arrives after the keeper's flip.** Rev 1's flip gate (`.wait(.flip(s))`) disappears, and so do the router's `awaitFlip` wait and the flip-timeout `Task` (A11, G4). The remaining flip cap (`JoinTimeout.flipWait`) folds into this request's deadline.
4. `compensate`, a gate that runs at once in the result's step:
   - it opens unless the keeper inserted and the session has ended meanwhile (the disconnect's mark, §3.3);
   - in that case it files the keeper leave (`.request`) and opens on its result.
5. `bind`, `.validate(commits: .cancelContract)`, the commit point:
   - validate refuses an ended session (after its compensation), an ended epoch, or a keeper refusal;
   - apply binds the session (membership, `sessionTickets`, the coordinator's client) and writes the commit's outbox: the join response, the inbound drain (A15), the initial sync's start (A20–A23), and the transport's `registerSession`.

With no compensation, links 3–5 run in the keeper join's result step: one segment from the decision to its effects.

**`registerSession` leaves the chain.** It needs the resolved player (TA:1863), so it can't come before the keeper join, and nothing in the chain reads its answer: the generation only fills `connectionGenerations`. It goes out from the commit's outbox. Its answer comes back as a host input carrying the session's ticket and is written only if the ticket is current, as `ifCurrent` does today (TA:1864). It is not a wait.

**Register (A8, A9).** The chain is `lane`, the lane gate, then the keeper's entry read as a request (`entrySession`, through `worker.act`). Its result reaches `bind`, the commit, in one segment.
- 0.5.17 drops `peek`, so the read can't share the bind's segment, as A9's invariant does today.
- The answer therefore carries the entry's generation (`Epoch`). `bind` checks it against what the adapter knows: no newer join's ticket for the session.
- A keeper entry that changes after the read is fenced where it matters: `leaveEntry(generation)` (A7) refuses a stale generation. *Assumption*, checked by B3-1's red test for A9 (a leave between the read and the bind).

**Leave**: `lane`, the lane gate, then `keeperLeave`, a request that leaves if an entry exists (`leaveEntry` semantics) and is the commit. Its result's apply does the player clear, which re-reads membership in the same segment (G6's guard: a newer session of the player keeps the player's state).

#### 3.1.3 No player lane

Rev 1's player lane serialized player-level work across sessions: the takeover, the leave's player clear (A4) and A7's undo. Under #161 a join learns its player only from the keeper join's result, at the commit. A player lane taken there would be a post-commit wait. Taken earlier, it could only key on the player the client claims, which CanJoin may change.

None of that work needs a lane on the adapter:
- **Player state's order is the keeper's.** Its turns serialize join, takeover and leave. A takeover retires the old session at the kick (#1097 step 6), and the adapter learns it as an input.
- **Each adapter write to player state is one segment that re-reads what it depends on:**
  - the join's `bind`;
  - the leave's clear (G6);
  - the retire input.

So two chains on one player interleave only at segment boundaries, each re-reading. B3-1 keeps Review's two-chains-on-one-player test as a red-first case: a join on s2 committing while s1's keeper leave is in flight.

### 3.2 Port calls (re-anchored on #1248 rev 0.5.17 §7.5, MF3)

A link never makes an effectful port call (`callOut` traps while a frame is lent). Rev 1's in-step admission row was #159 甲's gate after the commit, which #161 retired. In 0.5.17 the admission is the keeper's: its host drain admits through `callOutReporting` in its own commit step, after the final check (§7.5 item 4). The adapter sees the outcome only in the keeper join's result. Rev 1's `peek` row goes too: 0.5.17 drops `peek`.

| call | form | why |
|---|---|---|
| keeper join | `.prepare` request, before the commit (§3.1.2) | the chain reads its outcome; the keeper's admission and OnJoin are inside it |
| keeper leave | request: the leave chain's commit, or the join's compensation before its commit | the chain reads that it ended |
| keeper entry read (register) | request; the answer carries the entry's generation | read-only, but not in the bind's segment (§3.1.2) |
| `registerSession` on the transport | the join commit's outbox; the answer comes back as a ticketed host input | nothing in the chain reads it |
| `closeSession`, the join response, notifications, the inbound drain, the initial sync's start | the commit's outbox | effects of the commit |

**The outbox.**
- It lives in the machine's model, beside the lanes' `freed` list.
- The host drains it right after the engine entry returns, in its own step, only when the entry committed (`!flows.stepSettled`). A settled entry's outbox is dropped.
- The adapter is a frameless host, so it needs no frame.
- The lane drain (§3.1.1) is the same drain: lanes freed by an exit are handed off after the entry, whether it committed or settled. An exit releases its acquires in either case.

### 3.3 Disconnects, epochs and withdrawal (S1; rev 2: compensation before the exit)

**A disconnect ends the session first, then queues behind the session's running chain.** It doesn't cancel the chain.
- The disconnect is a control step, never refused (Values.swift). It marks the session ended in the model (today's `record.left` and `endedSessions`) and begins the leave chain. The leave chain queues on the session lane.
- The running join reads the mark at its `compensate` gate. If the keeper inserted, it files the keeper leave and keeps the lane until the leave returns. Then `bind` refuses, and the exit frees the lane.

**Review's S, closed:** the lane is held until the compensation returns, so the leave chain can't run while the compensating leave is still in flight.
- The engine can't defer an acquire's release past the exit: a result that comes after it is unmatched. So the compensation is a link before the exit, not an exit body (Code-1).
- The leave chain then gets the lane, and its keeper leave finds no entry, so it does nothing. No second leave reaches the keeper.
- A join that hadn't reached the keeper's insert exits with nothing to undo.

**Cancellation.**
- The router's join callers are `.ignoresCancel`, and a disconnect is a mark, not a cancel, so no caller cancel ends a join mid-request.
- The other exits that can end an instance during its keeper join, drain and end-all, are the teardown's (below).

**Epochs.** Every lane begin carries `belongsTo: .membershipEpoch(n)` and the host registration's `WithdrawToken`. The recoverable teardown:
1. ends the epoch, which withdraws the queued begins;
2. ends every lane-owning instance (`flowEnd(where:)` on the epoch's instances). Their exits release the lanes, and their forwards empty the queues.

That closes G1: a queued join or disconnect doesn't run after the teardown.

**A keeper join in flight at the teardown** retires with its instance. Its late result reaches the machine's `handleLateResult` (Machine.swift:60) with a turn. If the result says the keeper inserted, the host files the keeper leave from its outbox. That is the #548 compensation for the teardown path, outside any flow. *Assumption*, checked by B3-2's red test: a teardown with a keeper join held after its insert.

**Each held link's deadline.** A chain's lane is bounded by its links' deadlines:

| chain | link | deadline | today |
|---|---|---|---|
| join | lane gate | the join's budget (`JoinTimeoutConfig.budget`, or the router's `joinDeadline`) | none: the membership queue waits unbounded |
| join | `keeperJoin` request (CanJoin resolvers, the keeper's commit and OnJoin) | the remaining budget, capped by `JoinTimeout.flipWait`'s cap. On expiry the instance fails; a late result that inserted is compensated as at the teardown | the router's budget (`answerJoinBudget`, A12), then the flip-timeout `Task` (A11) |
| join | `compensate`'s keeper leave | the leave budget (Q5) | none (#548) |
| register | lane gate, entry read request | a registration budget (Q5) | none |
| leave | lane gate | none needed: every owner ahead is bounded by its own deadline, and the leave can't be refused | the queue, held across OnLeave |
| leave | `keeperLeave` request (OnLeave resolvers) | a leave budget (Q5) | none |

`registerSession`'s answer isn't a chain link, so it has no row. A missing answer leaves `connectionGenerations` unset, as a failed hop does today.

### 3.4 The queue limit (Q2, rev 1)

Lane waiters are flow gate waits on barrier keys. They are not core parking, so the core's `queueLimit` (`parkedCount`) doesn't count them. A barrier wait's `WaitLimit` bounds time, not count. The lane's own bounds are host-side:
- one chain per session at a time: today's "one attempt per session" refusal, kept;
- there is no player lane (§3.1.3), so no per-player waiter count to bound.

P-B3-2 (b) still matters for what B3 leaves on core parking: a pinned `Turn.queue(_:behind:)` is never refused, even past the limit (3 queued with a limit of 2), yet it counts in `parkedCount`. In the run, another key's normal input was then refused `queueFull`. B3 uses no pinned queue for membership, so a disconnect can't crowd out another session's input. The core's per-key cap that rev 0 recommended (Review accepted it) remains the guard for the inputs that do park, and stays a SwiftStateTurns change.

### 3.5 Out-of-core state in links (Q4)

Review accepted rev 0's recommendation: raise it, don't design a frame.
- The transport's player map and the router's admission are reached through requests and outbox entries (§3.2), never written in place by a link.
- The keeper's in-step admission is the keeper's own, in its commit step (#1248 rev 0.5.17 §7.5); the adapter needs no frame for it (§3.2).

## Pull requests

Tentative until Q1, Q3 and Q5 are answered. Each opens after its base merges.
1. **SwiftStateTurns, only if Q2's per-key cap is taken:** the per-key cap on parked inputs. It is its own pull request, because it is a turn-core change.
2. **SwiftStateTurns, only if Q3's ask is taken:** a link's or a forward's instance identity (Q3). Without it, B3-1 binds the ticket by the predicted ID, as P-B3-3 did.
3. **B3-1 (Transport):**
   - the session lanes (§3.1.1) and their drain;
   - the epoch and withdrawal;
   - the disconnect, leave and register chains (A2, A4, A7, A8–A10, A13).

   Red first:
   - G1 and G3 (`wip/546-b3-gaps`);
   - the two-chains-on-one-player test (Review's interleaving, §3.1.3);
   - A9's leave between the register's read and its bind (§3.1.2).
4. **B3-2:** the join chain (A3, A5, A6, A11, A12):
   - the flip folded into the keeper join's request (on #1248's frame pull request and 5b-2), with the flip timeout as that request's deadline;
   - B2's flip and held-event bridges removed, and the router's `awaitFlip`;
   - the #548 compensation: the `compensate` link, and the late result at the teardown.

   Red first: the disconnect during the keeper join after its insert (one keeper leave, not two), and the teardown with a keeper join held after its insert.
5. **B3-3:** inbound (A15–A17) and the initial sync (A20–A23).
6. **B3-4:** the public changes (`WithdrawToken`, #240's defaults, `JoinAdmission.refused`, the D2 stamp), with G5 and G7's reused-ID rows.

## Probes

Probes: rev 2 — `Notes/plans/probes/2026-12-10-b3-membership-on-the-core/P-B3-3-lane-lock.swift` (Review's MF1), run as a throwaway test in SwiftStateTurnsTests at 6c9ae6f2 (the `.out` has the environment and the run):
- (A) three joins contend: the first owns the lane, the other two queue and park on their own keys;
- (B) the owner's exit frees the lane through the forward, and the host's drain, after the entry and not nested in it, hands the lane to the oldest waiter, which resumes;
- (C) a waiter cancelled while queued leaves the queue through its acquire's release;
- (D) a stale wake re-parks;
- (E) the flow builds with every wait before `commits: .cancelContract`.

The refusal of a wait after the commit is read, not compiled here: FlowBuilder.swift:20–24 (`FlowNoWaits`, the key `Never`). A must-not-compile case for it isn't run on the Mac; the type has carried P9 since #954 step 3. The late-result hook the teardown's compensation uses is read too: Machine.swift:60 (`handleLateResult`) and Flow.swift:1451 (`flowLateResult`).

Probes: rev 1 — `Notes/plans/probes/2026-12-10-b3-membership-on-the-core/P-B3-2-holds-and-lanes.swift` (Review's S2), run as a throwaway test at c7a9498f:
- (a) two requests hold one key at once, and a parked input waits for both: a hold is a count, not an owner;
- (b) a pinned `queue(behind:)` is never refused (3 queued with a limit of 2), yet counts, and another key's parked input was then refused `queueFull`;
- (c) a hold carries across links only when the next request is filed in the completion step; filed a step later, a parked input steps in between.

The red tests on `wip/546-b3-gaps` @c7a9498f (G1, G3) are quoted in §2.3.

Probes: rev 0 — `Notes/plans/probes/2026-12-10-b3-membership-on-the-core/P-B3-1-flow-request-hold.md`: the flow engine files link requests without a `Hold` (Flow.swift:2043), the core has the holding form (Turn.swift:151), and `acquires:` parks nothing, so a flow can't hold a lane across links today.

## Questions

- **Q1. Lanes or one domain?** *Recommended: per-session lanes as instance-owned locks with a FIFO handoff (§3.1.1), and no player lane (§3.1.3).* The outline's single land-wide domain keeps A1's head-of-line blocking.
- **Q2. The queue limit.** Review accepted rev 0's recommendation: a per-key cap in the core plus the land-wide backstop. Rev 1 narrows what it guards: lanes aren't core parking (§3.4).
- **Q3. Host-side lock, plus one narrow engine ask?** *Recommended: the lock host-side, as P-B3-3 ran it (§3.1.1), and one small #954 ask:* the instance's identity where the host needs it. Either `flowBegin` returns the `FlowInstanceID` it assigns, or the lane link gets it. Without it the host predicts the ID (`flows.nextInstance + 1`), which ties B3 to the engine's numbering. Code-1 (2026-12-10) prefers no engine-owned lanes; the full "acquire keyed by a value, or wait" API stays parked.
- **Q4. Out-of-core state in links.** Accepted (§3.5): no frame.
- **Q5. Budgets for the register chain and the keeper leave** (§3.3's table). *Recommended:*
  - registration: the join budget's default;
  - leave: none on the lane (it can't be refused), and a deadline on the keeper leave request equal to the land's OnLeave budget, if one exists. If none exists, the leave runs to completion, as today.
