# B2: the adapter's repair and lag chains on the chain API, with #1097's step 8 (#546, #954 step 4)

**Status:** rev 0.1, plan only. Rev 0 at 6f8c3025 got Review's GO (review 6261654139); rev 0.1 folds its two shoulds (§3 in the built engine's names; an A/B tier per commit) and its nits. Questions 1 and 2 are with the maintainer; § Pull requests keeps its cut until they are answered. Inventory read at origin/main 08a2b019 (grep/sed reads by three read-only subagents, one per area; the rows marked ✓ were re-read by Code-2). Line references are at 08a2b019. Since then #1216 (f8fc9f3a) fixed the five router/host gaps R8, R12, R24, R26 and R27 (#1215, closed); their rows keep the 08a2b019 reading and are marked fixed. Design input: #546 plan rev 16.4 (`Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §4.1, §4.3–§4.7) and #954 plan rev 0.4.3 (#1213 brings rev 0.4.4 and its later fix rounds; §3 names what B2 takes from them) (§2.3, §5.3, §7.3).

**Order:** 5a (#1213: #1208, #1207, #1200) → **this** → 5b. B2 doesn't open before #1097's PR C merged (#546 rev 16.4).

## 1. The question: per-key lanes, or GenerationTable + barrier?

Prior art for lanes: an Orleans grain (one turn at a time per grain ID), Akka cluster sharding (one entity actor per ID), Kafka partitions (one consumer per partition, repartition to re-key). A lane pays off when many independent keys must each be ordered at high throughput, and work on one key must not wait behind another.

**Answer: B2 needs no lanes. The adapter, router and keeper need no new lane primitive either.**
- Of about 90 ordering sites (§2), about 54 are "who wins": a stale continuation is dropped by a ticket, an epoch or a generation.
- About 37 are "must wait". All but one are rare lifecycle events on one land or one (player, generation): initialization, stop, drain, freeze, tick, create, destroy, shutdown, join-after-leave. Each is already one barrier wait (the keeper's nine `KeeperBarrierKey` cases), a `SingleFlight`, or a drain counter.
- The one high-throughput many-key order is inbound frames per connection. It already has a lane outside the adapter: NIO's per-connection `InboundTaskChain` (`SwiftStateTreeNIO/InboundTaskChain.swift:8–36`). The writer is one synchronous FIFO per land (`TransportAdapter+Outbound.swift:37–62`).
- **The turn core already has a per-key lane, unused.** An input whose `inputPolicy` names a held key parks in that key's FIFO (`TurnActor.swift:429–437` ✓, `Hold` in `Values.swift:62–82` ✓). The keeper turns it off: every input is `.normal(waitsFor: nil, belongsTo: nil)` (`KeeperMachine.swift`:777, in `inputPolicy` at :774 ✓, the protocol default at `Machine.swift:82` ✓). So "a lane per session" is a policy choice on the existing core, not a new primitive.

**Where a lane would matter: the adapter's membership queue (B3, not B2).** It is one queue per land (`TransportAdapter.swift:3821–3901` ✓). A join's start item holds it until the keeper's intake, after the CanJoin resolvers (row A3). A disconnect holds it through OnLeave (row A4, `TransportAdapter.swift:1500–1528` ✓). So one slow resolver delays every session of the land (head-of-line; #1190 only lets a join's end pass other sessions' starts). That is a holding problem: once keeper calls are requests whose results come back as inputs, no step holds anything across a resolver. What is left is per-session order (start → end → disconnect of one session), which is the core's `Hold` keyed `.session(id)` (and `.player(id)` for the leave-then-clear, A4). That design belongs to B3 (membership), with its own plan; B2 doesn't touch the queue.

**B2's own ordering is all on the existing tools** (#546 §4.5): the repair and the lag sync are trigger flows under keys `.followUp(n)` and `.lagTimer`. A restart or a teardown ends the key; each act is fenced at the act against the key's generation (who wins). The quiescence wait is a barrier, `.backgroundIdle`, released when `openRepairChains` and `openLagChains` are both empty (must wait). No B2 path needs one key's work to wait for another key's.

## 2. Inventory

Class: **W** = who wins (ticket/generation/epoch/SingleFlight dedupe; stale work dropped), **M** = must wait (barrier/flow wait, a queue, or a drain). **X** = spans two actors. **GAP?** = protection missing or fragile today.

### 2.1 Adapter (`Sources/SwiftStateTreeTransport/`, TA = `TransportAdapter.swift`)

| # | key | A vs B | file:line | today | class | note |
|---|---|---|---|---|---|---|
| A1 | land | every membership item, any session | TA:3821–3901 ✓ | one queue per land; a join's end may pass other sessions' starts (#1190) | M | only same-session/player order is needed; land-wide = head-of-line (B3) |
| A2 | conn | disconnect vs the session's join in flight | TA:1451–1475, 2788–2850 | queue + `joinAttempts` mark + cancel | W | |
| A3 | conn ↔ keeper | join's keeper intake vs a later item of that session | TA:2692–2782 (`waitForIntake` :2780) | start item holds the queue until intake | M, X | |
| A4 | player ↔ keeper | disconnect: `leave`/`leaveEntry`, then the player clear | TA:1500–1528 ✓, :1542 | queue held across OnLeave | M, X | head-of-line |
| A5 | conn | join end vs in-step admission / kick retirement | TA:2862–2880, 2352–2366, 2395–2410 | `admittedTicket == senderTicket`, record re-read | W | |
| A6 | player ↔ keeper | join end without in-step admission: `entrySession`, then admit | TA:2888–2900 | entry-generation compare | W, X | |
| A7 | conn ↔ keeper | closed admission: `leaveEntry(generation)`, then clear | TA:3011–3027 | in the item, entry `Epoch` | M, X | |
| A8 | conn | two `registerSession`s; register vs disconnect/teardown | TA:1578–1725 | ticket at enqueue, queue order | W | |
| A9 | player ↔ keeper | register's `entrySession` read vs a keeper join outside the queue | TA:1664–1720 | shared executor: read and bind in one segment | W, **GAP? fragile** | must stay an invariant through #700 |
| A10 | conn ↔ transport | `await registerSession`, then `connectionGenerations` | TA:1855–1868 | `sessionTickets.ifCurrent` | W | |
| A11 | conn | flip-timeout Task vs the flip | TA:2032–2044, 2116–2119 | Task → queue → ticket | W | |
| A12 | conn | router join budget vs admission | TA:2080–2110 | one segment | W | |
| A13 | conn | `onConnect` vs a queued disconnect of an older connection, same ID | TA:1383–1394, 1451–1460 | generation check only when one is passed | W, **GAP?** | nil generation acts by ID; NIO mints fresh IDs |
| A14 | conn | inbound frame N vs N+1 | TA:3054–3077; NIO `WebSocketSessionHandler.swift:559–579` | NIO per-connection chain | M | the existing lane |
| A15 | conn | frames deferred during an in-turn join: drain vs new frames | TA:3080–3160 | per-session `inboundAfterFlip` + drain Task | M | a bounded per-session lane today |
| A16 | conn | drain step vs session end / rejoin | TA:3138–3158 | ticket (#1033) | W | |
| A17 | conn ↔ keeper | frame's admitted-under stamp vs leave+join during routing | TA:3197–3215 | `InboundSender` ticket | W, X | |
| A18 | request | pending action answer vs disconnect/reconnect | TA:6302–6440 | `actionResponseTickets` | W | |
| A19 | request×request | answer order of two pending actions of one session | TA:6376–6405 | one Task per sequence | **GAP?** (M only if FIFO answers are promised) | decision, not B2 |
| A20 | conn | legacy join: JoinResponse before firstSync | TA:6927–6942, 1936–1972 | continuation + `initialSyncingPlayers` | M | sequential code |
| A21 | player | initial-sync read vs disconnect/supersede/rebind | TA:6147–6165 | ticket + membership re-check | W | |
| A22 | land | initial-sync read vs a phase commit | TA:6148, 6182–6193 | `syncPhaseCommits` | W | → B2's `.initialSyncCommit` answer |
| A23 | player | older session's initial-sync mark vs newer | TA:1966–1971 | ticket in the map | W | |
| A24 | land ↔ keeper | behind-commit repair | TA:4034–4044 | keeper ticket before the delay | W | **B2: `.followUp(n)` flow** |
| A25 | land | lag timer passes and their syncs | TA:4174–4185, 4310–4362 | `syncLagTimerEpoch`, requested epoch, keeper ticket | W | **B2: `.lagTimer` flow** |
| A26 | conn | close behind queued frames; close vs a later connection | TA:1733–1770, 2248–2283, 4564–4592; Outbound:114–139 | writer FIFO + generation | M (sync) / W | no await |
| A27 | land | all outbound frames | Outbound:37–62 | one FIFO writer | M (sync) | |
| A28 | land ↔ keeper | in-turn sync waits for the writer to drain | `+LandKeeperTransport.swift:79–84` | await | M, X | |
| A29 | land ↔ keeper | freeze settle vs release/refreeze/auto-resume | TA:7092–7444 | `debugFreezeTickets` + keeper generation | W, X | B5 |
| A30 | land | land-failure closes vs sessions | TA:4534–4561 | per-close generation | W | |
| A31 | land | teardown vs registration / initial sync / drain | TA:1880–1895 | `sessionTickets.endAll` | W | B2's `.teardown` ends `.followUp(n)` |
| A32 | land | `onLandDestroyed`: writer finish, then destroy callback | `+LandKeeperTransport.swift:131–139` | sequential awaits | M | once per land |

### 2.2 Router, manager, transport, NIO host (`Sources/SwiftStateTreeTransport/`, `Sources/SwiftStateTreeNIO/`)

LM = `LandManager.swift`, LR = `LandRouter.swift`, WST = `WebSocketTransport.swift`, Host = `NIOLandHost.swift`, LS = `NIOLandServer.swift`.

| # | key | A vs B | file:line | today | class | note |
|---|---|---|---|---|---|---|
| R1 | land | concurrent `getOrCreateLand` | LM:117, 396–527 | `SingleFlight creations` | M | |
| R2 | land | new creation vs previous instance's finalize | LM:480–484, 544–600 | bounded drain wait | M, X | |
| R3 | land | creation vs a stop-detached instance not destroyed | LM:776–905 | per-(land, epoch) `dropWaiters` | M, X | hand-built waiter |
| R4 | land+epoch | `onLandDestroyed` → `removeLand` vs newer instance | LM:640–645, 855–873 | epoch | W | |
| R5 | land | publish vs failed initialization | LM:495–509 | `isDraining` in the segment | W | |
| R6 | server | shutdown vs creations in flight | LM:176, 405, 989–1046 | flag + `cancelAll` + wait | M | |
| R7 | epoch | failed-land stop vs newer instance | LM:776–786 | epoch | W | |
| R8 | session | `onConnect`'s await vs close/shutdown | LR:327–343 | written after the await | W, fixed by #1216 (was **GAP?**) | stale map entry (leak) |
| R9 | session | join attempt vs disconnect/refusal/stop | LR:872–1250 | attempt number + `JoinAttemptEnd` | W, X | |
| R10 | session | second join vs join in progress | LR:899–930 | phase check | W | |
| R11 | session | join budget timer vs join handler | LR:973–977, 1358–1475 | attempt number + three flags | W, X, **fragile** | |
| R12 | land | join lookup vs creation in flight / draining instance | LR:1264–1290 ✓ (`getLand` LM:737–739 ✓) | none | M, fixed by #1216 (was **GAP?**) | Case A's `getLand` returns a draining land and skips the single-flight, against `getOrCreateLand`'s promise (LM:380–384 ✓) |
| R13 | epoch | join bind vs land stop | LR:1024–1058, 594–628 | `closingEpochs` | W | |
| R14 | server | join bind vs host shutdown | LR:1016–1021, 495–497 | `isShuttingDown` | W | |
| R15 | session | disconnect-forward Task vs later join on same ID | LR:374–395 | connection generation (#1159) | W, X | |
| R16 | server | shutdown close vs disconnect forwards in flight | LR:466–543 | counter + waiters | M | hand-built barrier |
| R17 | epoch | land stop's leaves vs host shutdown | LR:604–624 | counted in the same counter | M | |
| R18 | session | frame/ack forward vs land end or rebind | LR:1697–1745 | epoch | W | |
| R19 | session | `deliver` after `liveAdapter` await | LR:1896–1912 | unstamped | W, **GAP?** minor | |
| R20 | session | connect → frames → disconnect | `InboundTaskChain.swift:8–36` | per-connection serial chain | M | = A14 |
| R21 | session | `handleConnection` vs an ID still held | WST:472–511 | `isHeld` | W | |
| R22 | session | delayed close vs newer connection | WST:635–678 | generation | W | |
| R23 | session | `closeSession` vs its own disconnect callback | WST:513–537, 717–734 | `serverClosedSessions` | W | |
| R24 | server | `transport.stop` vs late `handleConnection` | WST:304–320 | snapshot + awaits + `removeAll` | W, fixed by #1216 (was **GAP?**) narrow | |
| R25 | server | host start/stop | Host:322, 553–571, 728–762 | `Lifecycle` | M | |
| R26 | land type | `register` vs host start/shutdown | Host:411–466 (snapshots 593–599, 794) | none | M, fixed by #1216 (was **GAP?**) | a late register isn't served / isn't shut down |
| R27 | land type | monitor `isRegistered` then `await register` | `ReevaluationFeature.swift:184–195` | realm duplicate check | W, fixed by #1216 (was **GAP?**) | second throws instead of no-op |
| R28 | land | admin stop vs admin stop | LS:183–229, 528–565 | hand-written `LandStopFlights` | M | a SingleFlight by hand |
| R29 | epoch | failed-land stop vs admin stop | LS:291–333 | per-epoch latch + loop | M, X | |
| R30 | epoch | close sessions → `forceShutdown` → `endClosing` | LS:232–275 | sequential | M | |
| R31 | server | `NIOWebSocketServer` start/shutdown re-entry | `NIOWebSocketServer.swift:389–393, 523–611` | `isRunning` set after an await | W, **fragile** | only the host's `Lifecycle` covers it |
| R32 | server | shutdown destroy vs late-created lands | LS:393–407 | stream of creations | M | |
| R33 | replay land | admin replay start vs creation | `NIOAdminRoutes.swift:475–533` | signed ticket | W | |
| R34 | land | debug freeze vs resume | LS:346–358 | token + keeper generation | W | |

No router row is keyed by player: per-player order (supersede, #860) is in each land's adapter (A1).

### 2.3 Keeper (`Sources/SwiftStateTree/Runtime/`, LK = `LandKeeper.swift`, KM = `KeeperMachine.swift`)

Live keepers forward through `liveTurns` (LK:161); the off-core paths are the re-evaluation keeper's (#612).

| # | key | A vs B | file:line | today | class |
|---|---|---|---|---|---|
| K1 | player | join vs the player's leave in flight | LK:5231–5280; KM:2803–2830, 3070–3100 | barrier `.leaveEnd(player, generation:)` | M |
| K2 | player | join caller cancelled while parked on `.leaveEnd` | KM:1566–1590 | release all, void cancelled, re-wait | W |
| K3 | player | verified join A vs join B | LK:7737, 5227, 5271 | `latestJoinArrivals` | W |
| K4 | player | unverified second join vs first | LK:7751–7808 | same map, as a claim | W (first) |
| K5 | player | kicking join vs the entry it kicks | LK:5237–5240, 5048–5053; KM:2833–2849 | `entryGeneration` | W |
| K6 | player | reconnect vs newcomer, for the cap | LK:7708–7736 | `rejoinReservations` | W |
| K7 | entry | leave vs the join's OnJoin resolvers | KeeperModel.swift:483–487; LK:5435, 5479 | `onJoinPending` + generation | W |
| K8 | entry | action resolvers vs leave/rejoin | LK:4281–4300, 4765–4773, 5082 | `KeeperActionTicket.entryGeneration` | W |
| K9 | session | intake vs membership change | LK:4003–4040 | `SenderTicket` | W, X |
| K10 | session | stale join vs newer session (#234) | LK:7679–7697 | in-step `callOut` | W |
| K11 | land | destroy timer vs join/leave/reservation | LK:2961–2971, 4982–4990; KM:827–860 | `DestroyTicket` | W |
| K12 | land | intake/join/delivery vs drain start | LK:1606, 5226, 5268 | drain flag in the segment | W |
| K13 | land | any caller vs initialization | KM:1010, 1979 | barrier `.initialized` | M |
| K14 | land | stop vs initialization | KM:1168, 2000 | `.stopAfterInitialization`, then `.drained` | M |
| K15 | land | second stop vs first | KM:2017, 1620, 2619 | `.drained` | M |
| K16 | land | `waitUntilDrained` / timer vs running drain | KM:857, 1056, 1137, 1622 | `.drainEnded` | M |
| K17 | tick | `stepTickOnce` vs the tick's work | KM:2426–2694 | `.tick(id?)` | M |
| K18 | freeze | freeze caller vs in-flight work | KM:1456, 1715, 3131–3145 | `.freeze` + generation | M + W |
| K19 | freeze | tickless intake vs active freeze | KM:2890–3001 | `heldWhileFrozen` list | M |
| K20 | land | tick/sync due from a replaced loop | KM:797, 920 | `loopEpoch` | W |
| K21 | request | `waitForActionJobs` vs jobs ≤ N | KM:1045, 1706–1712 | `.actionJobs(through:)` | M |
| K22 | request | `awaitActionResult` vs slot fill | KM:527–530 | side table | M |
| K23 | request | join J4 / leave L2 / tickless input vs its record | KM:497–517, 3274 | side table | M |
| K24 | sync binding | follow-up armed under an old binding vs rebind | KeeperModel.swift:91–110, 504–515; KM:2105 | `GenerationTable<SyncBindingKey>` | W |
| K25 | test | harness waits | KM:1275 | `.test(...)` | M |

Keeper GAP? items:
- **A leave that runs before the join inserts is dropped silently** (`leaveBegin` returns `.done` with no entry, LK:5036–5041). Only the adapter's order (A3, A7) keeps it correct. When B3 drops the land-wide queue, this must become a real wait (a `.joinEnd(player, arrival)` barrier key, or a leave intent on the arrival token). It is a B3 precondition, not a B2 one.
- **`KeeperKey.entry`, `.syncBinding` and `.initialization` are declared and never used;** only `.land` is named, and nothing calls `turn.generation(of:)`. The who-wins fences are hand-kept model maps (KeeperModel.swift:24–45).
- **Off-core sites** (re-evaluation keeper, #612): the join loop's J2c re-check (LK:1504–1590), the leave (LK:2058–2085), `forceShutdown`'s `SingleFlight` (LK:2114–2129), `shutdownIfIdle`'s drain task, `debugDrain`'s waiter map (LK:1287–1328), `initializationTask`, `destroyTimerFired`.
- The sync binding's retry can outlive a teardown (KeeperModel.swift:96–101, #702).

### 2.4 Totals

| | W | M | of which X | GAP?/fragile |
|---|---|---|---|---|
| adapter (32) | 21 | 11 (+A19 undecided) | 9 | 3 |
| router/host (34) | 20 | 14 | 7 | 9 at 08a2b019; 4 after #1216 |
| keeper (25) | 13 | 12 (K18 both) | 1 (the membership queue) | 4 |

Every M row with a high rate and many keys (A14 = R20) already has a lane (NIO's chain). Every other M row is a lifecycle event of one land, one epoch or one (player, generation).

## 3. What B2 does (#546 §4.1, §4.3–§4.7, on #954's engine as built)

- The machine owns the sync and lag state (#546 §4.1's table), `AdapterMachine` non-generic on `LandOps` (#954 §5.3).
- The repair (A24) and the lag sync (A25) are two trigger flows, `.uncancellable()`, under `.followUp(n)` and `.lagTimer`. Every keeper act goes through `flowAct(_:_:)` (`Flow.swift`), fenced at the act. Every `perform` returns its result input, also after a refused act (the worker's contract, #1207).
- `.backgroundIdle` and `.lagSyncRetired(generation)` barrier waits replace `backgroundSyncTasks`; `completesCancelling(by:)` for the bounded waits.
- The sync commit is #1099's site: the D27 tripwire on it (#954 §4.8).
- #1097 step 8: `TransportAdapter` non-generic on `LandOps`' factories; its allow-list entry is removed; the inlinable check passes with no adapter entry.
- Membership (A1–A13), the freeze's control (A29) and the inbound deferral (A15) stay on the actor (B3, B5).

### 3.1 The engine items B2 relies on

Read at #1213's head 54d1fe0f (step 5a, in CI); B2 opens after it merges, and its code PR re-reads each row there.

| Engine item | Where | What B2 needs | B2's use |
|---|---|---|---|
| The act: `flowAct(_ seam:, _ body:)` | `Flow.swift`, `TurnActor where M: FlowHost` | each keeper act of the repair and the lag pass, fenced at the act | as built |
| The act's refusals | `flowAct`'s doc (#1181, #1213) | it refuses on the caller's cancel before the commit link, a superseded scope or a recorded failure, each leaving the open request open; a stale act can also find its request already closed (a deadline, the key's end). On a refusal the worker doesn't act or retry, and returns its result input | as built: the repair and the lag workers keep this contract |
| A trigger refused on a draining land (D58) | `refusesDuringDrain` (default nil: a flow begun with no caller is refused at `flowBegin`, #1208) | the repair and lag triggers begin with no caller, so a drain refuses them before link 0 | as built: the default; no `runsDuringDrain()` |
| A worker that returns no input (D60) | `FlowError.noResult(link:)`; a closed request's late nil leaves `retiring` (#1207, #1213) | a broken worker ends its instance through `onFailure` instead of waiting until the land ends | as built: the backstop; B2's tests pin that its workers never return nil |
| `completesCancelling(by:)` | B2's own (#546 §4.6) | the bounded `.backgroundIdle` / `.lagSyncRetired` waits | **new in B2** |

## Pull requests

One PR per area; small same-area items batched, one commit each; the next opens after its base merged.

1. **B2 (Transport, #546 + #1097 step 8).** One PR, because rev 16.4 forbids the generic actor with adapter work on the core. Commits:
   1. `AdapterMachine` state and queries (§4.1, §4.3's bridges; `@PlainData` on `SyncLagPolicy`, `SyncStreamRecordingDetail`).
   2. The repair flow (`.followUp(n)`), its fence and retirement tests.
   3. The lag flow (`.lagTimer`), the manual pass, its fence and retirement tests.
   4. `.backgroundIdle` / `.lagSyncRetired` waits and `completesCancelling(by:)`; `waitForBackgroundSyncsForTesting` unchanged for its callers.
   5. The actor erased on `LandOps`; the allow-list entry removed.
   6. Plan and docs.
   A/B (after the merge, on the merged SHA; never gates the GO or the merge; a regression is an issue):
   - commits 2–4 (the repair flow, the lag flow, the barrier waits) touch the sync commit, the lag timer's passes and the background sync's waits: the small host A/B on the sync path;
   - commit 5 (the erasure on `LandOps`) moves the adapter's calls behind an existential, the cost #1097 exists for: its own isolated A/B, so its number is attributable. If question 1 splits it into its own PR, that A/B goes with it;
   - commits 1 and 6 (state and queries; plan and docs): none.
   Mutants (cloud): #546 §4.5's three (retire in `handleAbandoned`; nil `perform` when cancelled; count a nil filing), the fence removed, the tripwire's moved log call.
2. **Router/host gaps: shipped.** R8, R12, R24, R26 and R27 shipped in #1216 (#1215), outside B2.
3. **Keeper small items: #1219.** Delete or use the unused `KeeperKey` cases. Not a B2 dependency.
4. **B3's precondition, recorded for B3's plan** (no PR here): leave-before-insert (K-GAP 1) becomes a wait; the land-wide membership queue (A1) becomes per-session/per-player `Hold`s on the core, which removes the head-of-line of A3/A4; A9's one-segment invariant is pinned; A13 and A19 are decided.

## Design inputs for B3

| Input | Source | What holds today | The gap | Where it belongs |
|---|---|---|---|---|
| Per-session lane on the core's `Hold` (P3) | P3 (§ Probes), a throwaway machine: Key `.session(Int)`, a request holding `.untilWorkerReturns(.session(1))`, `.work(s,n)` = `.normal(waitsFor: .session(s))`, queueLimit 2 | **Per-key FIFO**: work(1,1), work(1,2) parked and stepped in send order right after the worker's result released the hold. **Other keys pass**: work(2,1) stepped while session 1 was held. **`.control` bypasses**: ctl(1,9) stepped and answered while held. **queueFull**: the third parked input was refused with `TurnError.queueFull`. | **queueLimit is land-wide**: the refusal reads `rt.parkedCount >= queueLimit` (`TurnActor.swift`:430–431), and `parkedCount` is one total across all keys (`Runtime.swift`:158 at f8fc9f3a, :174 at 08a2b019). P3 shows a key's own third input refused; the cross-key refusal is this code reading, not shown by the probe. One session's backlog can refuse another session's held input. An input whose key isn't held is never checked. | **Core gap (SwiftStateTurns), not the keeper's:** B3 decides between a per-key cap in the core and a land-wide limit sized for the worst case. It also picks the hold deadline that bounds a held CanJoin (the request's deadline ends the hold). |

## Probes

Probes: none — rev 0.1 folds the review: the engine names and #1213's items are read from the code (§3.1), and the A/B tier is a measurement plan, not a design point a probe settles.

- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P3-per-key-lane-on-the-core.md`: yes, the core's `Hold` is a per-session lane today. Parked inputs of one key step in send order once the hold ends, other keys pass, `.control` passes the hold, and a parked input past `queueLimit` is refused with `queueFull`. The gap is that the limit is land-wide (§ Design inputs for B3).
- The inventory (§2) is a reading of the code at 08a2b019, not a probe: each row names its lines, and the PR that touches a row re-reads it.
- R12's red-on-main question (draft 0's P2) was settled by #1216: its red run showed a join that names a draining instance refused with `landShuttingDown`; it is fixed there.

## Questions

1. Erase the actor in its own PR ahead of the work move (stricter than rev 16.4: no adapter work on the core while it's generic either way), or keep both in B2 as rev 16.4 says? Draft keeps rev 16.4.
2. A19: are action answers of one session promised in request order? (If yes, an M row with no mechanism today.)
