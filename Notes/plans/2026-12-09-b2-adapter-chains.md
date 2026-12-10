# B2: the adapter's repair and lag chains on the chain API, with #1097's step 8 (#546, #954 step 4)

**Status:** rev 0.5. Rev 0.5 designs B2-3 (§3.4): the sync stream's detail on the machine, the D27 tripwire on the sync commit through the engine's flag (#1239), and the unspecialized-step check on the adapter's core; B2-3's D9 waits on #1239's merge. B2-2 merged in #1236 (36e62553). Rev 0.4 designs B2-2 (§3.3): the lag timer on the core, its pass from `flush`, the lag decisions on the core's clock, and the nested-entry guard narrowed to the cells the core stops on (probe P-B22-1). B2-1 merged in #1229 (36e55087). Rev 0.3 cuts B2 into B2-1 and B2-2 (§ Pull requests) and records B2-1's three deviations from rev 0.2 (§3.2). Rev 0.2, plan only. Rev 0 (6f8c3025) and rev 0.1 (e359a4f9) got Review's GO and merged in #1217 (a53aca89). Rev 0.2 records the maintainer's answer to question 1: the adapter actor's erasure (#1097 step 8) ships first, in its own pull request, ahead of B2's flow move, with no generic alias (§4). Question 2 (A19) is still with the maintainer. No code before Review's GO on this revision.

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
| A19 | request×request | answer order of two pending actions of one session | TA:6376–6405 | one Task per sequence | none: **decided, no FIFO** (the maintainer, 2026-12-10) | answers settle in no guaranteed order, matched by request ID; documented in `docs/sdk/README.md` (#1097 step 8's PR) |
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
- **`KeeperKey.entry` and `.initialization` are declared and never used** (`.syncBinding` was removed in #1225; the other two are kept for #700 K5/K6); only `.land` is named, and nothing calls `turn.generation(of:)`. The who-wins fences are hand-kept model maps (KeeperModel.swift:24–45).
- **Off-core sites** (re-evaluation keeper, #612): the join loop's J2c re-check (LK:1504–1590), the leave (LK:2058–2085), `forceShutdown`'s `SingleFlight` (LK:2114–2129), `shutdownIfIdle`'s drain task, `debugDrain`'s waiter map (LK:1287–1328), `initializationTask`, `destroyTimerFired`.
- The sync binding's retry can outlive a teardown (KeeperModel.swift:96–101, #702).

### 2.4 Totals

| | W | M | of which X | GAP?/fragile |
|---|---|---|---|---|
| adapter (32) | 21 | 11 (A19 decided: neither) | 9 | 2 |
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

### 3.2 B2-1's decisions (rev 0.3)

B2-1 is the chains' first adopter, which 5b needs; it doesn't move all of the adapter's state onto the core. Each row is a deviation from rev 0.2 that Review judges in B2-1's pull request.

| # | Decision | Why | What it means | Where the rest lands |
|---|---|---|---|---|
| B2-D1 | **Lag epochs end by name, not by supersede.** Each epoch bump (the timer starts or stops) sends `.endLagSyncs`, which runs `flowEnd(where:)` on every live `lagSync` flow. | `flowEnd(where:)` (#1227) ends the older instances in one step and fences their acts; a supersede would need a key per epoch and its own retirement. | "One request in flight per epoch" now means one `lagSync` instance of that epoch that is live, or ended with its worker still out (`AdapterMachine.lagSyncEpochs`, kept until the request retires). `.lagSyncRetired(epoch)` and `.backgroundIdle` count those workers too, so the test waits keep main's "the callback returned" contract (Review r0 S2 on #1229). It replaces `syncLagTimerSyncRequestedEpoch`. A pass of a newer epoch requests while an older epoch's worker is still held, as before. | Kept in B2-2. |
| B2-D2 | **The lag clock's instant goes into each lag query; the machine reads no clock.** | Every lag test keeps its manual clock (`setSyncLagClockForTesting`) and its fixture; a recorded query replays with the instant it had. | The lag decisions read the instant the actor took in the same segment, as before the move. | B2-2: the lag timer on the core reads `turn.now`; the fixture clock changes of #546 §4.7 move there. |
| B2-D3 | **The lag timer's loop stays an actor `Task`;** each pass is one `.lagTick` query, whose closes the actor applies with no `await` in between. | The core timer and `.lagViewNeeded` need B2-D2's clock change. | The timer's period, epoch and stop stay on the actor (`syncLagTimer`, `syncLagTimerEpoch`). | B2-2: the core timer (`.lagTimer` key) and the `.lagViewNeeded` output. |

**The nested-entry guard.** Every entry into the adapter's core from the actor goes through `TransportAdapter.refusesNestedCoreEntry`: the lag queries and reads, and the sends that begin and end the flows (`.repair`, `.lagSync`, `.endLagSyncs`; Review r0 S1 on #1229). A refusal isn't counted as a lag outcome (a dropped ack, dropped events), and a path refuses at most once. A call made while the core is in its segment, a step or a `read` (`isInSegment`, `isStepping`, `isReading`) would stop the process in the core (until B2-2; §3.3 B2-D7 narrows the refusal to the cells that do). The guard refuses it through the keeper (`refuseNestedQuery(through:)` on `AdapterKeeperPort`, witnessed by `LandKeeper` and `LiveLandTurns`, modelled on `refusesDuringStep`): a re-entry counted, the failure noted for the keeper's mailbox, the refusing adapter's gate closed at once (also before the keeper is attached), so the land ends. No production path reaches it in B2-1 (the core's steps call nothing out, and `flush` has no output); a debug probe drives each of the three states (`AdapterNestedEntryTests`).

### 3.3 B2-2's design (rev 0.4)

B2-2 finishes what §3.2's rows deferred: the lag timer runs on the core's timer, and the lag decisions read the core's clock. Each row is a decision Review judges on this revision; no B2-2 pull request before its GO.

| # | Decision | Why | What it means |
|---|---|---|---|
| B2-D4 | **The lag timer is a core timer on a `.lagTimer` key.** Start: `turn.start(.lagTimer)`, then `turn.timer(at: now + interval, for: .lagTimer, .lagWake)`. Stop: `turn.end(.lagTimer)`. A `.lagWake` emits `.lagViewNeeded`; after the pass, `.lagTimerAfterPass(epoch:goesOn:at:)` re-arms at `at + interval`, where `at` is the core clock's instant the actor samples after the pass ran: fixed delay, as the loop slept after each pass, not fixed rate from the wake, whose segment sample `turn.now` still is (Review's must-fix on #1236). A `.lagSync` of an older epoch begins no flow, as the tick and the after-pass ignore one or lets the timer lapse (the loop's `false`). | A key's end drops its timer, a fire already on its way included (`Turn.timer`'s contract). It doesn't reach an output already emitted, nor an input it doesn't scope: a `.lagViewNeeded` flushed after a stop in the same segment, or a stale after-pass after a stop and a start (Review on #1231). So the actor loop's epoch check stays, kept on the machine: `.lagViewNeeded(epoch:)`, `.lagTick(epoch:ended:)` and `.lagTimerAfterPass(epoch:goesOn:)` carry the epoch of the wake, and a stale one answers `.stopped` (the tick) or arms nothing (the after-pass). | `syncLagTimer` and `syncLagTimerEpoch` leave the actor. The epoch becomes a machine counter, bumped by the start and stop steps, which end the older lag syncs by name in the same step (B2-D1 kept, no separate `.endLagSyncs` send). The interval comes with `.lagTimerStart(interval:)` and is machine state while the timer runs (as today: "applies to a timer started after it"). `syncLagTimerRunningForTesting` reads the machine (`lagTimerInterval != nil`). |
| B2-D5 | **`flush` answers `.lagViewNeeded` with one `.lagTick(view)` query, in the same segment (option (a)).** The view carries the actor's facts the pass needs: the ended sessions, whether the writer finished, whether the keeper syncs periodically. | P-B22-1: a query from `flush` steps at once and returns its answer; its outputs drain in the same segment, after the rest of that flush. A send from `flush` (option (b)) steps only after the rest of that flush, so the view it carried could be stale by the time it steps (an output later in the same flush may end a session). | The closes the answer names run on the actor in the same flush, with no `await`, as B2-D3's pass did. `syncLagTimerPassForTesting()` keeps its signature: it runs the same query from outside a segment. |
| B2-D6 | **The lag decisions read `turn.now`; the queries lose their `at:` instants (B2-D2 reversed).** The adapter's `init(clock:)` is the only lag clock: `setSyncLagClockForTesting` and `syncLagNowForTesting` go. | One clock for the core's timer and its decisions; a recorded query replays with its step's `now`. The plan's classification and its commit share one sample: the classification reads the core's clock on the actor and records the instant in the plan, and the commit's lag step stamps with it (`SyncLagCommit.at`, a query input), so a replay rebuilds both from the commit (Review on #1236; on main they read the lag clock twice). The queries that stamp nothing (`.lagPolicy`, `.lagEnd`, `.lagEndAll`) read no clock. | The lag tests build their adapter with a held `TurnClock`. `HeldTurnClock` (#1229's rebind test) is in test support (moved with B2-D4). Hook calls to replace: `TransportAdapterSyncLagTests` 16; `PerPlayerSyncTablesRowsTests`, `PerPlayerSyncTablesScenarioTests`, `RowAddressingAdapterTests`, `SyncLagCloseDecidedLogTests`, `SyncLagReplayTests` 2 each; `SyncOutputVerifierTests`, `SyncStreamProducerTests` 1 each. A fixture that builds through `LandManager` gets a clock parameter passed through (check per file before the commit). |
| B2-D7 | **The nested-entry guard refuses only the cells that stop the process.** Query: refused when `isStepping` or `isReading`. Send: refused when `isReading` outside a segment. Read: refused when `isStepping`. | P-B22-1: these are the cells the core stops on (source lines below); every other cell queues or steps. With B2-D5, `flush` is a production caller of a query inside a segment, so B2-1's `isInSegment` refusal would refuse the timer's own pass. | The guard takes the entry's kind. `AdapterNestedEntryTests` runs every place × kind cell on its own land: the four stopping cells end the land, as before; the other five leave the gate open, count nothing and keep the land running. The guard is now reachable from production code. |

### The cells (P-B22-1)

| entry ↓ / where → | in a segment (`flush`) | in a step | in a read |
|---|---|---|---|
| send | queues; steps later in the same segment (probe) | queues; steps after the step (probe) | inside a segment: queues (probe). Outside: stops ("a step was entered while a read is open", `TurnCore.enterStep`) |
| query | steps at once, answer returned; its outputs drain in the same segment (probe) | stops ("query was called from inside a step", `TurnCore.stepAnswer`) | stops ("a step was entered while a read is open", `stepAnswer`) |
| read | allowed (probe) | stops ("the machine was read from inside its own step", `TurnCore.read`) | allowed, nested (probe) |

The stopping cells are read from the source, not run: crash probes don't run on the Mac (`fatalError`). They are listed for the cloud below.

### 3.4 B2-3's design (rev 0.5)

B2-3 is the three items §3.3 moved out of B2-2. Each row is a decision Review judges on this revision; no B2-3 pull request before its GO, #1236's merge and #1239's (the engine's D27 flag, #1241).

| # | Decision | Why | What it means |
|---|---|---|---|
| B2-D8 | **The sync stream's detail moves to the machine, and the plan carries it to the commit.** `SyncStreamRecordingDetail` (ReevaluationSyncStream.swift:339) gets `@PlainData` in place; `AdapterMachine` holds `syncStreamDetail`; `setSyncStreamDetail` (TA:242) becomes a send of `.setSyncStreamDetail(_:)`. The plan reads it once (`lagRead`) and records it in `SyncPhasePlan`; `recordSyncStream` reads the plan's copy. | §4.1 of #546 lists the field as the machine's (MF-D, P11: `@PlainData` compiles on this `OptionSet` over `let rawValue`). The type is unchanged since #140, so P11's copy is still member for member. Today the field is read only in `recordSyncStream` (TA:4728, :4738, :4741), which runs in the commit's part 3. Part 3 reading a plan value, not the machine, is B2-2's shape for the classification's instant (`SyncLagPlanned.at`). | A setter between a plan and its commit applies to the next plan; plan and commit are one synchronous segment, so nothing lands between them today either. The existing detail cases of the sync stream suites pass unchanged. Red test (commit 1, debug): a hook between the plan and the commit sends `.setSyncStreamDetail(.patches)` (the commit isn't a core step, so the send steps at once); the recorded marker must carry no patches, the plan's empty detail. Its mutant, `recordSyncStream` reading the machine's copy, is red there (`SyncOutputVerifierTests.commitRecordsWithThePlansDetail`, built and run locally on B2-3's branch: green, and red at `after[before] == nil` under the mutant). It can't be a probe before this commit: at 1e60b8f3 the detail is one actor field, with no plan copy to differ from. |
| B2-D9 | **The sync commit's part 3 runs under the engine's D27 flag (#1239), and the adapter's user-code entries check it.** `commitSyncPhase` (TA:5057) wraps everything after its gate check (TA:5076) in `FlowTripwire.committing { … }`, up to the end of its body, before its `defer` emits the buffered logs. The entries that run user code call `FlowTripwire.userCode("…")` first: the keeper port's behavior entries (every `AdapterKeeperPort` call but `submitSyncStream`, which is framework bookkeeping, §4.8's host rule), and, in debug builds, the emission of the adapter's two loggers (`logger`, `outboundLogger`) through a wrapping `LogHandler` built at init. The commit's one wall-clock read in part 3 (`noteEventsDroppedForJoiningSessions`, TA:4866, the drop log's 10 s rate limit) moves into its deferred log closure. Round 1 on #1246 adds four more: the lag start and close stamp with the commit's instant (a `TurnClock` is public); the closed-gate frame-drop log, its level read included, is deferred; a standalone initial sync's stream drafts are submitted to the keeper after part 3; the lag commit's fallback instant is sampled just before the final check, not when the plan begins. B2-D10's bench alternates the lag timer's start and stop, which dirty the core, and its detector build counts the segments entered (`segments=2000`): round 1 found round 0's `.setSyncStreamDetail` steps left the core clean, so no segment ran. Round 0 on #1246 adds four moves out of part 3: a lag timer start asked for there (a lapsed timer restarted by a firstSync's tracking start ends the older epoch's lag syncs through their `onDrain`, an exit body) waits for the commit's end; a custom transport's `supportsCloseSession` is read once at init; the stream's digest, its test fault included, is completed before the check; the lag commit's fallback instant is sampled when the plan begins. | #954 §4.8 (D27): each output commit runs no user code after its final fail-stop check; B2's acceptance includes the tripwire on the sync commit. The engine's flag is one flag for every commit (Main, 12-10: not a second adapter flag): #1239 adds `FlowTripwire.userCode(_:)`, `isCommitting` and `package static func committing<R>(_:) rethrows -> R` (debug: set, run, restore; release: the body only). The sync commit isn't a flow step: it runs on the adapter's actor, outside `finishStep`, so the adapter arms the flag itself. P-B23-1 (widened after round 0 on #1246, whose first version grepped for loggers only and missed the transport getter and the digest fault): the commit is the only one (`runSyncPhase`); every call form part 3 reaches that could run code the framework doesn't own is listed and read by hand. No part-3 callee logs directly, every line goes through `logAfterCommit`, so the trap goes on emission, not on reading `self.logger`; `TransportProfilerCounters` is the framework's final class over atomics, not user code. | A log line emitted, or a keeper behavior entry made, from part 3 traps in debug, naming the entry; release is unchanged. Tests: `lapsedTimerRestartsAfterPartThree` (Review's scenario: each lag sync's `onDrain` must run outside part 3; without the deferral the engine's own D27 trap stops the process) and `digestFaultBeforePartThree`; a debug hook that runs a given entry from part 3; on the Mac each case checks `FlowTripwire.isCommitting` and the entry's check without trapping; the trapping cases are exit tests on Linux (the cloud: crash probes don't run on the Mac). Mutants (cloud): a direct log call moved into part 3; a keeper behavior call moved after the check; `recordSyncStream` reading the machine's detail instead of the plan's is B2-D8's mutant, caught by `commitRecordsWithThePlansDetail`. The wall-clock read isn't trapped: it isn't user code and has no replay effect (Main, 12-10). |
| B2-D10 | **The adapter's core gets `scripts/check-turns-inlinable.sh`'s two keeper legs.** `KeeperStepBench` gets an `adapter` mode (it then depends on `SwiftStateTreeTransport`) that steps the adapter's core through a non-test entry: `setSyncStreamDetail`, one send per step, each running a segment that steps the core. The bench prints the machine's final detail, which only a step can have set, and the script checks it. A query wouldn't do: it answers through `stepAnswer` and runs a segment only when its answer dirtied the core, so P-B23-3's `.lagPolicy` queries never entered `TurnCore.step` or `runSegment` (Review on #1246, 1 query, 0 steps, 0 segments); the specializations P-B23-3 found are the Transport module's own, compiled with it, not proof that the bench ran them. The symbol leg: the plain release binary holds `TurnCore.step(` and `TurnActor.runSegment(` specialized on `TransportAdapter` or `AdapterMachine` (full demangling, the script's `missing_in`). The detector leg: the detector's build (`-assert-config Debug`, mode `.fatal`) runs `adapter 2000` with no report. | #546 §4.3 asks for the check once the adapter's core steps, which B2-2's timer and queries make it do. The detector sees only a generic actor (TurnDiagnostics.swift:14); `TransportAdapter` is non-generic, so `_isConcrete` holds whichever copy runs, and the detector leg only guards against the adapter becoming generic again. The symbol leg is the evidence. P-B23-3 v1: the mode builds and runs in both builds (`run-rel=0`, `run-det=0`, the canary reported). P-B23-3 v2 (full demangling): the release binary holds `TurnCore.step` specialized on `AdapterMachine` and `TurnActor.runSegment` specialized on `TransportAdapter`, beside the keeper's on `KeeperModel` and `LiveLandTurns` (v1's `--simplified` had dropped the type arguments). | One mode in the existing bench, not a new target: the script's cost is its release builds, and the keeper's measurement modes are untouched. Red first: the new legs fail at main (no `adapter` mode). Mutant (cloud): the adapter's machine stepped through a generic wrapper, so the symbol leg goes red. Runs in CI only. |

B2-3's commits, each red first: B2-D8, B2-D10, then B2-D9 once #1239 merged (its API). One pull request (Transport, the bench and the script), opened as a draft with B2-D8 and B2-D10; B2-D9 joins it after #1239's merge.

## 4. The adapter actor's erasure, first (#1097 step 8)

The maintainer's answer to question 1 (2026-12-10): the erasure is its own pull request and merges before B2's flow move, so its A/B is attributable. `TransportAdapter` loses `<State>` completely: **no generic typealias**. A type parameter the compiler doesn't check would mislead (P-E1: through an alias, `TransportAdapter<S1>` and `TransportAdapter<S2>` are one type, and an adapter annotated `<S1>` takes a `LandKeeper<S2>`). `LandManager`, `LandRouter` and `LandTypeRegistry` keep `<State>`: they take the user's `LandDefinition<State>`.

### 4.1 What `State` reaches in the adapter (read at f8fc9f3a)

The concrete-keeper plan's §5 audit (`2026-12-05-concrete-keeper-actor.md`, at 51ed25b4) names four sites; all four are still there. It doesn't list a fifth, the keeper reference.

| # | Site | Lines at f8fc9f3a (TA) | Erased to |
|---|---|---|---|
| 1 | the sync-table classes `SyncTableBroadcastDiff<State>`, `SyncTablePerPlayerDiff<State>` | :429, :433; built at :1189, :1207; passed at :5922 | an erased box from a LandOps factory (concrete-keeper plan §5) |
| 2 | the layout and order tables: `SyncEngine(for: State.self)`, `AtomicLayoutTable.forState(State.self)`, the fallback log's `State.self` | :425, :1143, :1194–1198, :7143 | built once by LandOps |
| 3 | two downcasts `state as? State`; the port witnesses `runSyncPhaseInTurn<S>`, `runSettlePhaseInTurn<S>` | :3670, :7327; `TransportAdapter+LandKeeperTransport.swift`:88, :101 | gone: the existential goes on, opened at the `SyncEngine` calls (SE-0352) |
| 4 | the freeze's settled state `DebugFreezeState<State>.Settled` | :940, :7110, :7210–7257 | `any StateNodeProtocol` |
| 5 | **the keeper reference** `private let keeper: LandKeeper<State>` | :112; the inits at :1027, :1066 | `any AdapterKeeperPort` (§4.2) |

Twelve private functions take `state: State` (TA:4661, 4864, 4869, 5225, 5474, 5509, 5726, 5732, 5739, 5750, 5923, 6216); they take `any StateNodeProtocol`.

### 4.2 The keeper seam

The adapter calls 25 keeper members at about 48 sites (and the standard library's `assumeIsolated`), plus `recordsSyncStream` and `submitSyncStream` inside its three `assumeIsolated` closures (TA:4687, :4715, :4853). It runs on the keeper's executor (`unownedExecutor`, TA:137). Two of the members depend on `State`:
- `currentStateLocated()` returns `State` (LandKeeper.swift:1200);
- `settleTurn(via:fence:)` returns `LandSettleTurnOutcome<State>` (:1379).

The live owner already has erased twins of both: `(state: (any StateNodeProtocol)?, position: SyncReadPosition, recordsSyncStream: Bool)` (KeeperOwner.swift:664) and `KeeperSettleTurnOutcome` (:93). They are unwired until #700's cutover.

**Choice: (ii), `LandKeeperProtocol` reshaped, refined by a package protocol.** The maintainer leans to it so the public protocol gets a real use, and approved changing it: it is unreleased, and only `LandKeeper` conforms.
- **`public protocol LandKeeperProtocol: Actor`**, with no `associatedtype`: the land's endpoint surface. Every member is async and takes and returns `Sendable` values, so an implementation other than `LandKeeper` can conform. Its members:
  - `join(session:clientID:sessionID:services:) async throws -> JoinDecision`;
  - `leave(playerID:clientID:) async throws`;
  - `handleActionEnvelope(_:playerID:clientID:sessionID:) async throws -> AnyCodable`;
  - `handleClientEvent(_:playerID:clientID:sessionID:) async throws`;
  - `stateSnapshot() async throws -> StateSnapshot`, the erased state read, which replaces the `currentState() -> State` requirement. It needs a new name: `LandKeeper`'s typed `currentState() -> State` can't witness an erased return, and it keeps its 566 call sites as a plain method. `StateSnapshot` is public, `Codable` and `Sendable`.
  - Limit: `join` takes `LandServices`, which isn't `Codable`. That is true today too; an implementation that isn't local would need a services token. Not fixed here.
- **`package protocol AdapterKeeperPort: LandKeeperProtocol`**: the adapter's local-only members, which can't cross a process. The adapter holds one `any AdapterKeeperPort`. Its members, from the 25 the adapter calls:
  - the executor: `unownedExecutor`, and `recordsSyncStream` and `submitSyncStream`, which the adapter calls inside `assumeIsolated`;
  - the turn: `settleTurnErased(via:fence:) -> KeeperSettleTurnOutcome` and `currentStateLocatedErased() -> (state: (any StateNodeProtocol)?, position: SyncReadPosition, recordsSyncStream: Bool)`, the live owner's types, under names of their own (below); `syncTurnNow`, `syncTurnTicket`, `requestJoinSyncTurn`;
  - membership: `joinReportingAdmission`, `makeJoin`, `leaveEntry`, `entrySession`;
  - actions and the freeze: `submitAction`, `awaitActionResult`, `debugDrain`, `debugResume`;
  - failure and mode: `submitLandFailure`, `notePendingFailure`, `failure`, `isDraining`, `isLive`, `hasPeriodicSync`;
  - tests: `hasRequestedSyncWorkForTesting`, `waitForRequestedSyncTurnsForTesting`.
  Of the adapter's calls, three are in the public protocol (`join`, `leave`, `handleClientEvent`); the other 22 and the two in-closure members are in the package one.
- **The two erased port members get names of their own.** `LandKeeper` keeps its typed `settleTurn(via:fence:) -> LandSettleTurnOutcome<State>` and `currentStateLocated() -> (state: State, …)`, which tests call. A requirement under the same name with the erased type doesn't work either way (Review's probe, swiftc 6.4.2 `-typecheck`):
  - with the typed method alone, `LandKeeper` "does not conform";
  - with an erased overload added beside it, the untyped call sites become "ambiguous use". There are such sites in KeeperCorePathTests, SyncStreamProducerTests, SettleFenceBindingTests, KeeperTurnSkeletonTests and TickLandFailureBeforeFirstTickTests.

  So the requirements are `settleTurnErased(via:fence:)` and `currentStateLocatedErased()`, as `stateSnapshot()` is for `currentState()`. Their witnesses on `LandKeeper` erase the typed result, and the adapter calls only these.
- **`stateSnapshot()`'s contract.**
  - **Broadcast fields only:** the state as any client sees it, from `extractBroadcastSnapshot`. It holds no per-player fields and no `serverOnly` fields. A full read would hand `serverOnly` fields to anything holding the public protocol. The adapter needs none: it reads the state itself through `currentStateLocatedErased()`, on the package port.
  - **It throws** what the broadcast builder throws (`SyncError` when a value can't be converted), as all three snapshot builders do.
  - **During a step it throws, and never returns an empty snapshot.** The typed `currentState()` answers a read refused during a core step with the facade's empty state (LandKeeper.swift:1192–1194). An empty snapshot from the public protocol would look like a real, empty land. So `stateSnapshot()` throws a refusal there; the error's type and name are fixed in the erasure PR. Only a caller on the keeper's executor, inside a step (a port's callback), can make that call; no production caller does.
- **What breaks.** Nothing in Sources, Tests, Examples or Benchmarks names `LandKeeperProtocol` or its `State`; `LandKeeper` is its only conformer. The public changes are: the `associatedtype State` is dropped, and the `currentState()` requirement becomes `stateSnapshot()`. `LandKeeper.currentState()` stays. The PR quotes `diagnose-api-breaking-changes`. Two design notes describe the old shape; they are marked stale in this revision: `Notes/design/DESIGN_SYSTEM_ARCHITECTURE.md` §2, and `Notes/design/DESIGN_DISTRIBUTED_ACTORS.md`'s `DistributedLandKeeper<State>` sketch. The protocol's doc comment, which today names future distributed-actor support, is reworded neutrally in the erasure PR: "The land's endpoint surface. Its members stay async and Sendable, so an implementation other than `LandKeeper` can conform."

Options rejected:
- **(i) A new package protocol alone.** It works (P-E2), but it leaves the public `LandKeeperProtocol` unused, with an `associatedtype` nothing reads.
- **(iii) Folding the seam into `LandKeeperTransport` / `LandKeeperSettlePort`** (LandKeeperTransport.swift:44, :347). Those run the other way: the keeper holds the adapter as `any LandKeeperTransport`, and the adapter implements them. A conformer implements every requirement, so one protocol can't carry both directions.

**The split costs no hop** (P-E3, -O, the same layout as P-E2, 2,000,000 calls per arm). The adapter holds one existential. A call to an inherited requirement goes through the refined protocol's witness table to the base's: a pointer load, not an actor hop. Across rounds 2 and 3, the split and a single protocol are equal within noise for a base requirement's await, a refined one's await, and `assumeIsolated`. Round 1's base-await gap (52 against 37 ns) is the first loop's warm-up.

Evidence that the seam works at all (P-E2):
- the existential keeps the shared executor;
- `assumeIsolated` opens through it, in both directions;
- an awaited call stays one actor call, at about +1.5 ns against a specialized generic call (+33 ns per `assumeIsolated`), in P-E2's re-record on the Mac mini (Apple Swift 6.4.3, `-swift-version 6 -O`, #1244 @a15dc923; the first record, dev Mac, Swift 6.4.2, read +12 ns and +50 ns, the same direction);
- the seam outlives #700: after the cutover the facade's witnesses forward to `LiveLandTurns`, which can also conform directly, and the adapter's side doesn't change.

### 4.3 The pull request's commits

1. **Golden pins at main.** A scripted land (a join, three ticks with broadcast and per-player changes and a sync-table field, a leave), run through the adapter in each of the three encodings. Its sync-stream digests and its first-sync bytes are committed as a golden. It is green at main by construction; it is there so the erasure can't change output. A cloud mutant that swaps the per-player table box's diff for the broadcast one must turn it red.
2. **The erasure plus the keeper seam.** §4.1's five sites; §4.2's reshaped `LandKeeperProtocol` and its package refinement `AdapterKeeperPort`, with `LandKeeper<State>` conforming to both. The `TransportAdapter+TurnActor.swift` entry in `scripts/check-turns-generic-machines.py`'s `ALLOWED` is removed. That is the static red/green: the lint fails on a stale entry, so without the entry it is red at main and green after. The golden matches byte for byte, and the existing hold-point, in-turn-sync, sync-stream and freeze suites pass without edits.
3. **The mechanical rename.** The ~120 `TransportAdapter<…>` sites in 111 files become `TransportAdapter`, the type inferred from the keeper (`TransportAdapter(keeper: k, …)`). The R1 rule of `scripts/check-variant-test-selection.sh` (`TransportAdapter(?:BenchmarkHandle)?\s*<`, `: TransportAdapter<…> = .init(`) is updated in the same commit, with its self-test cases. `TransportAdapterBenchmarkHandle<State>` keeps its parameter: it is built from a `LandManager<State>.Container`.

The unspecialized-step detector can't be this PR's red. It reports on a core's first batch (TurnActor.swift:959), and the adapter's core doesn't step before B2, whose machine gives it inputs. B2's PR adds that check (an optimized build with the Debug assert configuration, on the cloud).

Public API: the adapter is `package`, so `swift package diagnose-api-breaking-changes` against main should report nothing; the PR quotes it.

## Pull requests

One PR per area; small same-area items batched, one commit each; the next opens after its base merged.

1. **The adapter actor's erasure (Transport, #1097 step 8), first.** Its own pull request, because the maintainer chose to measure it alone (question 1). Commits as §4.3: the golden pins, the erasure with the keeper seam, the rename.
   A/B, after the merge, on the merged SHA against its parent; it never gates the GO or the merge, and a regression becomes an issue:
   - the host EncodingBenchmark, all three encodings;
   - ServerLoadTest's sync-heavy scenario, for the seam's per-call cost.

   The erasure leaves the turn step path alone (the adapter's core doesn't step yet). It moves the sync path, from unspecialized generic code to opened existentials, so `KeeperStepBench`'s gate, which measures the keeper's action path, doesn't apply.
   Mutants (cloud): the golden's per-player/broadcast swap (§4.3).
2. **B2, cut in two (rev 0.3).** B2-1 carries the chains' first adopter (5b needs it) and the lag state's move; B2-2 opens after B2-1 merged.
   - **B2-1** (Transport, #546): the repair and lag-sync flows on #1227's API (`AdapterAccess`, D64), with `.backgroundIdle` / `.lagSyncRetired` and `completesCancelling(by:)`; the lag sessions, policy and counters on the machine behind the nested-entry guard; `@PlainData` on `SyncLagPolicy`; §3.2's decisions. The sync commit stays on the actor, with one `.lagCommit` query per phase. Mutants (cloud): each of the guard's three conditions dropped (the core stops the process); `refuseNestedQuery` without the mailbox note (the landClosed check goes red); `completesCancelling` without the await (a race, checked in review, §4.6 of the B1/B2 plan); the repair's ticket taken after the delay.
   - **B2-2** (Transport, #546): the lag timer on the core's timer with `.lagViewNeeded` (B2-D3), the fixture clock (B2-D2, #546 §4.7), `@PlainData` on `SyncStreamRecordingDetail` with the rest of the sync state, the D27 tripwire on the commit, and the unspecialized-step check on the adapter's core (§4.3). Rev 0.4 designs its first two items in §3.3 (the timer, B2-D4 and B2-D5; the clock, B2-D6) and adds the nested-entry guard narrowed (B2-D7); the other three (`@PlainData` on `SyncStreamRecordingDetail`, the D27 tripwire, the unspecialized-step check) move to **B2-3**, designed in §3.4 (rev 0.5): it opens after #1236 and #1239 merged. B2-2's commits, each red first:
     1. the guard narrowed, with the 9-cell `AdapterNestedEntryTests` (B2-D7);
     2. the timer and its pass from `flush` (B2-D4, B2-D5), the actor's lag clock still in place: its test is red on the actor's `Task` timer, which never sleeps on the core's clock;
     3. the clock (B2-D6): mechanical, the 27 hook calls in 8 test files moved to the core's clock through each fixture's `init(clock:)` (none builds through `LandManager`), and the ForTesting baseline lowered;
     4. the epoch on `.lagTick` and its `.stopped` answer, with the stale-wake tests (a pass after a stop in one segment, a stale after-pass after a stop and a start).

     The timer goes before the clock, not after: its commit adds the core clock to one fixture only, so its diff stays the timer's; the clock commit then touches only the tests' fixtures and the queries' `at:`. The clock is one commit, not its own pull request: it changes no behaviour a test sees.

   Rev 0.2's commit list, which the two together cover:
   1. `AdapterMachine` state and queries (§4.1 of #546, §4.3's bridges; `@PlainData` on `SyncLagPolicy`, `SyncStreamRecordingDetail`).
   2. The repair flow (`.followUp(n)`), its fence and retirement tests.
   3. The lag flow (`.lagTimer`), the manual pass, its fence and retirement tests.
   4. `.backgroundIdle` / `.lagSyncRetired` waits and `completesCancelling(by:)`; `waitForBackgroundSyncsForTesting` unchanged for its callers. The unspecialized-step check on the adapter's core (§4.3).
   5. Plan and docs.

   A/B (after the merge, never gating): commits 2–4 touch the sync commit, the lag timer's passes and the background sync's waits, so they get the small host A/B on the sync path. Commits 1 and 5 get none.
   Mutants (cloud): #546 §4.5's three (retire in `handleAbandoned`; nil `perform` when cancelled; count a nil filing), the fence removed, the tripwire's moved log call.
3. **Router/host gaps: shipped.** R8, R12, R24, R26 and R27 shipped in #1216 (#1215), outside B2.
4. **Keeper small items: #1219.** Delete or use the unused `KeeperKey` cases. Not a B2 dependency.
5. **B3's precondition, recorded for B3's plan** (no PR here): leave-before-insert (K-GAP 1) becomes a wait; the land-wide membership queue (A1) becomes per-session/per-player `Hold`s on the core, which removes the head-of-line of A3/A4; A9's one-segment invariant is pinned; A13 is decided (A19 is: no FIFO).

## Design inputs for B3

| Input | Source | What holds today | The gap | Where it belongs |
|---|---|---|---|---|
| Per-session lane on the core's `Hold` (P3) | P3 (§ Probes), a throwaway machine: Key `.session(Int)`, a request holding `.untilWorkerReturns(.session(1))`, `.work(s,n)` = `.normal(waitsFor: .session(s))`, queueLimit 2 | **Per-key FIFO**: work(1,1), work(1,2) parked and stepped in send order right after the worker's result released the hold. **Other keys pass**: work(2,1) stepped while session 1 was held. **`.control` bypasses**: ctl(1,9) stepped and answered while held. **queueFull**: the third parked input was refused with `TurnError.queueFull`. | **queueLimit is land-wide**: the refusal reads `rt.parkedCount >= queueLimit` (`TurnActor.swift`:430–431), and `parkedCount` is one total across all keys (`Runtime.swift`:158 at f8fc9f3a, :174 at 08a2b019). P3 shows a key's own third input refused; the cross-key refusal is this code reading, not shown by the probe. One session's backlog can refuse another session's held input. An input whose key isn't held is never checked. | **Core gap (SwiftStateTurns), not the keeper's:** B3 decides between a per-key cap in the core and a land-wide limit sized for the worst case. It also picks the hold deadline that bounds a held CanJoin (the request's deadline ends the hold). |

## Probes

Probes: Review r1 on #1246 — `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-B23-1-commit-part3.md` rerun at round 1's code commit, widened to the lag machine, the outbound writer and the outbound logger; every hit read by hand in the `.out` (the writer's system-clock rate limit stays, with its reason). B2-D10: `KeeperStepBench adapter 2000` printed `segments=2000` (debug), and `segments=0` with the old `.setSyncStreamDetail` steps.

Probes: Review r0 on #1246 — `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-B23-1-commit-part3.md`, rerun widened at 7d9ed1a1 (every call form part 3 reaches, read by hand; round 0's four moves out of part 3 recorded in B2-D9); B2-D10's bench now steps with sends, checked by its printed detail (`detail=3 expected=3`); B2-D8's red test holds one output per tick, its mutant still red.

Probes: rev 0.5 (B2-3, §3.4):
- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-B23-1-commit-part3.md`: read-only, dev Mac. The sync commit is the only one; the final check is TA:5076 (TA:4618 is the pre-check in `runSyncPhase`); no part-3 callee logs outside `logAfterCommit`; one wall-clock read in part 3 (TA:4866); `TransportProfilerCounters` is a framework final class; no engine flag in `Sources/SwiftStateTurns` at 1e60b8f3 (#1239 adds it).
- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-B23-3-adapter-step-specialized.md`: cloud3, Linux x86_64, Swift 6.4.3, release. v1: the `adapter` mode builds and runs in the plain and the detector builds, the canary reports; its symbol grep was inconclusive (`--simplified`). v2 (the symbol leg, full demangling): all four specializations present, the adapter's (`AdapterMachine`'s step, `TransportAdapter`'s runSegment) and the keeper's.
- Read, not probed: `SyncStreamRecordingDetail` unchanged since #140 (`git log -L339,362`), so P11 still holds; #1239's API as Code-1 gave it (draft PR #1241 @99115fe8), re-read when it merges.

Probes: none — Review r0 on #1236 folds into B2-D4 and B2-D6 (the re-arm's instant, the stale `.lagSync`, the shared classification sample): each is pinned by #1236's tests (`lagTimerRearmsAfterThePassEnds`, `staleEpochBeginsNothing`, `lapsedTimerStartsAgainOnTracking`), not by a throwaway probe; the shared sample is one by construction (the commit reads no clock).

Probes: none — B2-2's pull request fixes the wording of its § Pull requests line (Review's note on #1231); no design point changes.

Probes: none — Review on #1231 folds into §3.3 and § Pull requests: the stale-wake gap is read from `Turn.end`'s and `Turn.emit`'s contracts and is pinned by B2-2's fourth commit's tests, not by a throwaway probe; the cut and the commit order are decisions.

Probes: P-B22-1 (`Notes/plans/probes/2026-12-09-b2-adapter-chains/P-B22-1-guard-cells.swift`), run as a throwaway test in `SwiftStateTurnsTests`, dev Mac, Apple Swift 6.4.2 (swiftlang-6.4.2.1.9), debug. One machine, one actor; `flush` makes each call when it sees its trigger line; a behavior hook sends from inside a step. Raw log (each line is a flushed output or a mark the probe wrote):

```
["trigger-send", "send returned; stepped during send: false", "sent-from-flush",
 "trigger-query", "query answered 5; inSegment true", "answered",
 "trigger-read", "read in flush: 6; reading after: false",
 "trigger-send-in-read", "send inside read inside flush returned", "sent-from-read-in-flush",
 "send from step returned; isStepping true", "after-send-from-step", "sent-from-step"]
P-B22-1 [nested read] 10
✔ Test run with 1 test in 1 suite passed after 0.002 seconds.
```

- Verified: send from `flush` doesn't step during the call; it steps later in the same segment. Query from `flush` steps during the call, and its output flushes after the current flush. Read in `flush`, a send inside a read inside `flush`, a send from a step (queued, stepped after the step), and nested reads.
- Read from the source, not run (cloud, crash class): query from a step; query from a read; read from a step; send from a read outside a segment.
- Assumption, pinned by B2-2's tests, not probed: a key's end drops a timer fire already on its way (`Turn.timer`'s doc); a held `TurnClock`'s advance fires the core's timer at that instant (`CoreDiffClock` does this for the keeper's freeze cases).

Probes: none — Review r0 on #1229 folds into §3.2's wording (the guard's reach, the waits' contract); each point is pinned by B2-1's tests (`AdapterNestedEntryTests`, `AdapterBackgroundWaitBoundTests`, the repair rebind test), not by a throwaway probe.

Probes: none — rev 0.3 records B2-1's cut and its decisions (§3.2); each is checked by B2-1's own tests (the lag and sync suites unchanged, `AdapterNestedEntryTests` for the guard's three states and the bounded wait), not by a design point a throwaway probe settles.

Probes: none — #1225's correction of the KeeperKey line in the background section is a fact read from the code; it changes no design point.

Probes: none — Review S5 on #1221: A19's wording; the order it names rests on Review's probe, not on one of this plan's.

Probes: none — the erasure PR's touch records the maintainer's answer to question 2 (A19); it changes no design point.

Probes: none — Review's round on rev 0.2: the renaming rests on Review's own `-typecheck` probe (quoted in §4.2), and `stateSnapshot()`'s contract is a decision, read from the snapshot builders and the facade's code.

Probes: none — rev 0.2's wording fix of the protocol's doc line (§4.2) changes no design point.

- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-E1-generic-alias-facade.swift`: a generic typealias over a non-generic actor compiles for every spelling the callers use, but leaves `State` unchecked (its variant `P-E1b-alias-state-unchecked.swift` builds a `TransportAdapter<S1>` from a `LandKeeper<S2>`). That is why there is no alias (§4).
- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-E2-keeper-seam.swift`: an `any` Actor-protocol keeper seam keeps the shared executor, opens `assumeIsolated` both ways, and stays one actor call (about +1.5 ns per await and +33 ns per `assumeIsolated`, against a specialized generic call, in #1244's re-record on the Mac mini, Swift 6.4.3; the first record read +12 ns and +50 ns) (§4.2).
- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P-E3-split-seam.swift`: the seam split into a base protocol and a refining one, held as one `any`, costs the same as a single protocol, for a base requirement, a refined one and `assumeIsolated` (§4.2).
Probes: none — rev 0.1 folds the review: the engine names and #1213's items are read from the code (§3.1), and the A/B tier is a measurement plan, not a design point a probe settles.

- `Notes/plans/probes/2026-12-09-b2-adapter-chains/P3-per-key-lane-on-the-core.md`: yes, the core's `Hold` is a per-session lane today. Parked inputs of one key step in send order once the hold ends, other keys pass, `.control` passes the hold, and a parked input past `queueLimit` is refused with `queueFull`. The gap is that the limit is land-wide (§ Design inputs for B3).
- The inventory (§2) is a reading of the code at 08a2b019, not a probe: each row names its lines, and the PR that touches a row re-reads it.
- R12's red-on-main question (draft 0's P2) was settled by #1216: its red run showed a join that names a draining instance refused with `landShuttingDown`; it is fixed there.

## Questions

1. **Answered (the maintainer, 2026-12-10):** the erasure ships first, in its own PR, with no generic alias (§4).
2. **Answered (the maintainer, 2026-12-10):** A19, no FIFO promise. One session's action answers settle in no guaranteed order (not promised to follow completion either: Review S5 on #1221 showed a held answer overtaken), matched by request ID, and the SDK docs say so. A19 leaves the GAP list: no M row and no mechanism to add.
