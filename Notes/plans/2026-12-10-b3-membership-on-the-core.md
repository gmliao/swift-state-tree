# B3: membership, join, inbound and the initial sync on the adapter's core (#546)

**Status:** rev 1, plan only. Rev 1 folds Review's round 0 on #1249: lanes as instance-owned locks (§3.1); the disconnect waits and the held links' deadlines (§3.3, S1); probe P-B3-2 (S2); the G table with red tests. Rev 0: no code before Review's GO. Read at main `b4acf677`, after #1241 (the flow engine's D27 tripwires). B2 ends with B2-3 (#1246). This plan builds on the B3 outline in `2026-11-19-adapter-turn-core-rewrite.md` §4 and on the B2 plan's "Design inputs for B3" and its item 5, `2026-12-09-b2-adapter-chains.md`. Where the outline and the B2 plan disagree (one land-wide membership domain against per-session and per-player lanes), question Q1 decides.

## 1. What B3 does

At the end of B3 the adapter machine owns membership, join, inbound and the initial sync. That covers rows A1–A13, A15–A17 and A20–A23 of the B2 plan's inventory, re-anchored at main in §2. Every chain in these rows runs as a flow on the adapter's core:
- join: keeper join → entry read → transport registration → join-sync request;
- register: entry read → transport registration;
- leave: keeper leave → its tail.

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

### 3.1 Lanes, not one land-wide queue (Q1, rev 1)

Today's queue serializes every membership item of the land (A1). Only per-session and per-player order is needed. The land-wide order is head-of-line blocking: a join's CanJoin resolvers hold every other session's disconnect (A3, A4). #1190 softened it by letting a join's end pass other sessions' starts.

B3 orders each chain against two lanes:
- `.session(SessionID)`, a connection's own operations (A2, A3, A5, A8, A11, A13, A15);
- `.player(PlayerID)`, a player's operations across sessions (A4, A6, A7, the takeover).

**A lane is a lock its flow instance owns, not a turn-core hold.** Rev 0 built lanes on `Hold`, and Review's round 0 showed why that fails:
- A hold is a count, not an owner. P-B3-2 (a): two requests hold `.k(1)` at once, and a parked input waits for both. So a join on s1 and a takeover on s2 could both "hold" `.player(P)` and interleave.
- A hold ends with its request. P-B3-2 (c): when the next link's request is filed in a later step than the completion, a parked input steps in between. A join's non-request waits (the flip, its timeout, gates) leave the key free.

The lock is built from what the engine already has (Code-1's reading of Flow.swift at `b4acf677`):
- **Ownership and release.** A link's `acquires: "session"` or `acquires: "player"` is recorded on the instance, provisional until the step commits. The engine releases it at every exit: done, refusal, supersede, cancel, drain, failure and end-all, each through the host's `flowReleaseAcquired(_:of:)`.
- **The lane's value.** An acquire's name is static per link, so the lane's value lives in the machine's model. The same apply that acquires writes `lanes[.session(s)] = instance` (or `.player(p)`). The engine stages that apply and commits it with the acquire. On release the host removes the instance's entries.
- **Waiting.** A chain's lane link is a gate. Its validate reads `lanes[l]`; a free lane goes to its apply, which acquires. An owned lane makes the gate `.wait(.lane(l), timeout:)`. The host's release calls `flowRelease(where:)` for that key, and the woken gate validates again. A waiter that loses the race waits again.
- **Fixed order** (Havender's lock ordering; strict two-phase locking per chain):
  - the session lane is taken at a chain's begin;
  - the player lane is taken at the link where the player is known (for a join, after the entry read);
  - no chain takes a session lane while it holds a player lane, and each chain holds at most one of each.

  So no wait cycle can form.
- **Both are released only at the chain's exit,** never between links. The non-request waits are therefore covered: the flip, its timeout and the gates all run while the instance still owns its lanes.

No engine API is needed. The two missing pieces, an acquire keyed by a value and a built-in "acquire or wait", live host-side over the existing parts, as the keeper's join reservation does (a `GenerationTable` keyed by the player). If Review wants them in the engine, they become a #954 ask (Q3).

A9's invariant (register's entry read and its bind in one segment) becomes structural: both are in one link, read in validate (a `peek`, §3.2) and bound in apply. Handler rule 2: no await between them.

### 3.2 Port calls (per #1248 rev 0.5.12 §7.5, pending the maintainer)

A link never makes an effectful port call (`callOut` traps while a frame is lent).

| call | form | why |
|---|---|---|
| keeper join | request (`.prepare` or gate `.request`; `run` calls through `worker.act`, the result comes back as a turn input) | the chain reads its outcome |
| keeper leave | request | the chain's tail reads that it ended |
| entry read (`entrySession`) | `peek`: non-flushing, keeper re-entry refused, only in validate, prepare or gate bodies | read-only |
| `registerSession` on the transport | request | the chain reads the generation it returns |
| in-step admission (the keeper's join step records it) | outbox entry plus a gate: the link records the call with a ticket and waits on a key; the host's drain checks the ticket, makes the call, writes the answer to the model and releases the key | it must run in the host's step |
| `closeSession`, notifications | outbox | fire-and-forget |

The outbox lives in the machine's model. The host drains it right after the engine entry returns, in its own step, and only when `!flows.stepSettled`; a settled entry's outbox is dropped. The adapter is a frameless host and needs no frame for any of this. The outbox's name, `peek` and the keeper frame's names are still moving in #1248.

### 3.3 Disconnects, epochs and withdrawal (S1)

**A disconnect ends the session first, then waits behind the session's running chain.** It doesn't cancel the chain.
- The disconnect is a control step, never refused (Values.swift). It marks the session ended in the model (today's `record.left` and `endedSessions`) and begins the leave chain. The leave chain waits at its session-lane gate.
- The running chain reads the mark at its next link's validate and exits. Its exit releases its lanes and compensates: a keeper join that inserted is undone by a keeper leave, as #548 needs.
- Cancelling the chain instead would drop a keeper join that has already inserted (its OnJoin ran) without the compensating leave. Waiting keeps the order the keeper saw.

The leave chain itself:
- with no entry: an immediate exit;
- otherwise: keeper leave, then the player clear (A4).

The player clear runs in the apply of the leave's result, which re-reads membership in the same segment. That re-read, today's G6, is the right guard: a newer session of the player keeps the player's state.

**Epochs.** Every lane waiter and every membership begin carries `belongsTo: .membershipEpoch(n)` and the host registration's `WithdrawToken`. The recoverable teardown:
- ends the epoch, which withdraws the queued begins;
- ends every lane-owning instance (`endAll` on the epoch's keys), whose exits release the lanes;
- wakes the gates, which see the ended epoch and exit.

That closes G1. A queued join or disconnect doesn't run after the teardown.

**Each held link's deadline.** A chain's lanes are bounded by its links' deadlines:

| chain | link | deadline | today |
|---|---|---|---|
| join | session lane gate | the join's budget (`JoinTimeoutConfig.budget`, or the router's `joinDeadline`) | none: the membership queue waits unbounded |
| join | keeper join request (CanJoin resolvers, intake) | the same budget; on expiry the instance fails, and its exit compensates | the router's budget (`answerJoinBudget`, A12) |
| join | player lane gate | the same budget | none |
| join | `registerSession` request | the remaining budget | none (an actor hop) |
| join | the flip's gate (`.wait(.flip(s))`) | `joinFlipTimeout`; the gate's timeout replaces today's flip-timeout `Task` (A11, G4) | the flip-timeout `Task` |
| register | session lane, entry `peek`, `registerSession` request | a registration budget (Q5) | none |
| leave | session lane gate, then player lane gate | none needed: every owner ahead is bounded by its own deadline, and the leave can't be refused | the queue, held across OnLeave |
| leave | keeper leave request (OnLeave resolvers) | a leave budget (Q5) | none |

### 3.4 The queue limit (Q2, rev 1)

Lane waiters are flow gate waits on barrier keys. They are not core parking, so the core's `queueLimit` (`parkedCount`) doesn't count them. A barrier wait's `WaitLimit` bounds time, not count. The lane's own bounds are host-side:
- one chain per session at a time: today's "one attempt per session" refusal, kept;
- per player, the session lane is held first, so a player lane's waiters number at most that player's live sessions, which `MembershipCoordinator`'s per-player policy bounds.

P-B3-2 (b) still matters for what B3 leaves on core parking: a pinned `Turn.queue(_:behind:)` is never refused, even past the limit (3 queued with a limit of 2), yet it counts in `parkedCount`. In the run, another key's normal input was then refused `queueFull`. B3 uses no pinned queue for membership, so a disconnect can't crowd out another session's input. The core's per-key cap that rev 0 recommended (Review accepted it) remains the guard for the inputs that do park, and stays a SwiftStateTurns change.

### 3.5 Out-of-core state in links (Q4)

Review accepted rev 0's recommendation: raise it, don't design a frame.
- The transport's player map and the router's admission are reached through requests and outbox entries (§3.2), never written in place by a link.
- The keeper's in-step admission is the one call that must run in the host's step. It uses the outbox plus gate form, and needs no frame on the adapter.

## Pull requests

Tentative until Q1, Q3 and Q5 are answered. Each opens after its base merges.
1. **SwiftStateTurns, only if Q2's per-key cap is taken:** the per-key cap on parked inputs. It is its own pull request, because it is a turn-core change. No flow-engine change: the lanes are host-side (§3.1).
2. **B3-1 (Transport):**
   - the lane table and its gates;
   - the epoch and withdrawal;
   - the disconnect, leave and register chains (A2, A4, A7, A8–A10, A13).

   Red first: G1 and G3 (`wip/546-b3-gaps`), plus a two-chains-on-one-player test (Review's interleaving).
3. **B3-2:** the join chain (A3, A5, A6, A11, A12):
   - the flip into the commit, the flip timeout as the gate's timeout;
   - B2's flip and held-event bridges removed;
   - the #548 compensation.
4. **B3-3:** inbound (A15–A17) and the initial sync (A20–A23).
5. **B3-4:** the public changes (`WithdrawToken`, #240's defaults, `JoinAdmission.refused`, the D2 stamp), with G5 and G7's reused-ID rows.

## Probes

Probes: rev 1 — `Notes/plans/probes/2026-12-10-b3-membership-on-the-core/P-B3-2-holds-and-lanes.swift` (Review's S2), run as a throwaway test at c7a9498f:
- (a) two requests hold one key at once, and a parked input waits for both: a hold is a count, not an owner;
- (b) a pinned `queue(behind:)` is never refused (3 queued with a limit of 2), yet counts, and another key's parked input was then refused `queueFull`;
- (c) a hold carries across links only when the next request is filed in the completion step; filed a step later, a parked input steps in between.

The red tests on `wip/546-b3-gaps` @c7a9498f (G1, G3) are quoted in §2.3.

Probes: rev 0 — `Notes/plans/probes/2026-12-10-b3-membership-on-the-core/P-B3-1-flow-request-hold.md`: the flow engine files link requests without a `Hold` (Flow.swift:2043), the core has the holding form (Turn.swift:151), and `acquires:` parks nothing, so a flow can't hold a lane across links today.

## Questions

- **Q1. Lanes or one domain?** *Recommended: per-session and per-player lanes as instance-owned locks (§3.1, rev 1).* The outline's single land-wide domain keeps A1's head-of-line blocking.
- **Q2. The queue limit.** Review accepted rev 0's recommendation: a per-key cap in the core plus the land-wide backstop. Rev 1 narrows what it guards: lanes aren't core parking (§3.4).
- **Q3. Host-side lock, or an engine API?** *Recommended: host-side* (acquires plus the lane table plus a gate wait, §3.1). The alternative is a #954 ask for an acquire keyed by a value with a built-in "acquire or wait". Code-1 can scope that ask if Review prefers it.
- **Q4. Out-of-core state in links.** Accepted (§3.5): no frame.
- **Q5. Budgets for the register chain and the keeper leave** (§3.3's table). *Recommended:*
  - registration: the join budget's default;
  - leave: none on the lane (it can't be refused), and a deadline on the keeper leave request equal to the land's OnLeave budget, if one exists. If none exists, the leave runs to completion, as today.
