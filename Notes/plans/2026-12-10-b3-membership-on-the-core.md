# B3: membership, join, inbound and the initial sync on the adapter's core (#546)

**Status:** rev 0, plan only; no code before Review's GO. Read at main `b4acf677`, after #1241 (the flow engine's D27 tripwires). B2 ends with B2-3 (#1246). This plan builds on the B3 outline in `2026-11-19-adapter-turn-core-rewrite.md` §4 and on the B2 plan's "Design inputs for B3" and its item 5, `2026-12-09-b2-adapter-chains.md`. Where the outline and the B2 plan disagree (one land-wide membership domain against per-session and per-player lanes), question Q1 decides.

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

### 2.3 Gaps the move must close or keep (rev 0 reading)

Rows marked "checked" in §2.1 were read twice at this commit. The rest come from one reading. Each becomes a red test in its pull request, or a row Review rules out.

- **G1 (A1, A31).** Teardown doesn't withdraw queued membership items. A disconnect queued before the teardown still calls `keeper.leave` on a destroyed land, and `startJoinQueued` checks no teardown. §3.3's epoch withdraws them.
- **G2 (A5).** The join's completion writes `keeperReturned` by session ID (TA:2775). The flow's result input carries the instance, which closes this.
- **G3 (A10).** `.registered` is answered after the transport's await without a re-check (TA:1874), and the transport's player map is written with no generation compare (TA:1863, D2 and #240).
- **G4 (A11).** The flip timeout checks the ticket and `inTurn`, not the attempt or the binding; the outline lists it.
- **G5 (A20).** The initial-sync handover compares the player ID, not a ticket (TA:1944–1958).
- **G6 (A2, A7).** The player clear after a keeper leave re-reads membership with no ticket (TA:1539, :3029).
- **G7 (A13).** A nil-generation disconnect, and `onConnect`, act by ID.

### 2.4 State that leaves the actor

`joinAttempts`, `memberJoinAttempts`, `joiningSessions`, `joinWaiters`, `sessionTickets`, `registrationTicketHolders`, `connectionGenerations`, `endedSessions`, `inboundAfterFlip`, `inboundClosedSessions`, `inboundDrainsRunning`, `initialSyncingPlayers`, `membershipWaiting` (removed), `membershipTurnWaiters` (removed), and `MembershipCoordinator`'s maps (as a value type).

Q4 asks about the out-of-core writes the chains make:
- the transport's player map (`registerSession`);
- the router's admission (`LandRouter`);
- the keeper's join intake.

## 3. Design

### 3.1 Lanes, not one land-wide queue (Q1)

Today's queue serializes every membership item of the land (A1). Only per-session and per-player order is needed. The land-wide order is head-of-line blocking: a join's CanJoin resolvers hold every other session's disconnect (A3, A4). #1190 softened it by letting a join's end pass other sessions' starts.

B3 gives each chain the keys it must order against:
- `.session(SessionID)` for a connection's own items (A2, A3, A5, A8, A11, A13, A15);
- `.player(PlayerID)` for a player's items across sessions (A4, A6, A7, the takeover).

An item waits only behind those keys.

A chain holds its keys from its first link to its last. This needs P-B3-1's engine change (a): a flow link's request takes a `Hold`, and the completion step passes the hold to the next link's request. That's the outline's "the hold passes between links through each completion step", which the flow engine doesn't do yet.

A9's invariant (register's entry read and its bind in one segment) becomes structural: both are one link's validate and apply. Handler rule 2: no await between them.

### 3.2 Port calls (per #1248, pending)

Per Code-1's proposal for #1248's must-fix 1, pending the maintainer, a link body never makes a port call:
- **A call whose answer the chain needs** is a request link: a `.prepare` link, or a gate `.request`. Its `run` makes the call on the worker, and the result comes back as a turn input. In B3 these are the keeper join, the keeper leave, the entry read and `registerSession`. The keeper join's admission answer feeds the join's reply, so on the keeper side admission may itself become a request link; #1248 leaves that open.
- **A fire-and-forget call** (`closeSession`, a notify) is recorded in an outbox in the machine's model. The host drains the outbox right after the engine entry returns, in the same segment, only when the entry didn't settle. A settled entry's outbox is dropped.

The adapter is a frameless host. The outbox lives in the model, so B3 needs no frame. Q4 asks whether any link must write out-of-core state in place.

### 3.3 Epochs and withdrawal

Queued membership inputs carry `.normal(waitsFor:, belongsTo: .membershipEpoch(n), withdrawnBy: token)`. The recoverable teardown ends the epoch, which withdraws its parked inputs. The host registration carries its own `WithdrawToken`. A disconnect is a control step (a control input is never refused, Values.swift), which queues the leave behind the session's key with `Turn.queue(_:behind:)`, so no disconnect is lost to `queueFull`. That's the outline's answer on overflow.

### 3.4 The queue limit (Q2)

P3 (B2 plan) and P-B3-1 show the refusal reads one land-wide `parkedCount`. With per-session lanes, one session's backlog can refuse another session's input. That's a core gap in SwiftStateTurns, not the keeper's or the adapter's.

## Pull requests

To be set by rev 1, after Q1–Q4. Tentatively:
1. **SwiftStateTurns:** a flow link's request with a `Hold`, passed across links (P-B3-1 (a)); the per-key cap if Q2 takes it. Its own pull request, because it is a turn-core change.
2. **B3-1:** the lanes and the disconnect and register chains.
3. **B3-2:** the join chain, the flip into the commit, and the bridges removed.
4. **B3-3:** inbound and the initial sync.
5. **B3-4:** the public changes (`WithdrawToken`, #240's defaults, `JoinAdmission.refused`, the D2 stamp).

Each opens after its base merges.

## Probes

Probes: rev 0 — `Notes/plans/probes/2026-12-10-b3-membership-on-the-core/P-B3-1-flow-request-hold.md`: the flow engine files link requests without a `Hold` (Flow.swift:2043), the core has the holding form (Turn.swift:151), and `acquires:` parks nothing, so a flow can't hold a lane across links today.

## Questions

- **Q1. Lanes or one domain?** *Recommended: per-session and per-player lanes (§3.1).* The outline's one land-wide domain keeps A1's head-of-line blocking; the B2 plan's item 5 already records lanes as B3's precondition.
- **Q2. The queue limit with lanes.** *Recommended: a per-key cap in the core plus the land-wide limit as a backstop.* The alternative is one land-wide limit sized for the worst case. This is a core change, in pull request 1.
- **Q3. The flow request with a `Hold`.** *Recommended: engine change (a), designed with Code-1, the engine's owner.* The alternative, (b), is a host-side second request.
- **Q4. Out-of-core state in links.** *Open; to be answered by §2's inventory.* Does any B3 link need to write state outside the core's model in place (the transport's player map, the router's admission)? If one does, B3 needs a frame, which this plan doesn't design (per Main: raise it, don't design one).
