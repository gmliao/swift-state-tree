# B3-1c PR 4 · Disconnect ownership through leave completion (#546)

## Rev 0.4.2 · What the code changed (#1679 endingKeys, D6, D1)

The code PR found four places where rev 0.4.1 can't hold as written. Each is pinned by a row, and the row names its mutant.

- **#1679 `endingKeys`.** The maintainer chose to build the engine first. The detach apply now returns the flip arm and the awaiting actions' keys, and the commit ends them in its own step. Consequences for the rows:
  - D10's post-commit gap no longer exists. Its assertion moves to a D6 row: at the keeper's leave, the old awaiting action keys are already ended.
  - D11 stays. A submission pending at the decision retires its action when it arrives; the `connectionEnded` mark is kept for submitting actions only.
  - D19's arm ends through `endingKeys`.
  - `.disconnectEnds` only acknowledges the transfer.
- **D6, a disconnect after the latch.** It is refused before any lane and answered `.ended`, but it still ends its session's own state, in the model and through the owed `.endSessionKeys`, with no keeper call. "Reject later admissions" alone leaves a destroyed land's session joined, which breaks the existing contract `destroyBeforeTheForward` / `routerJoinHeldPastDestroy`.
- **D6, the player clears of leaves in flight.** `.landEnded`'s step emits them for players with no other session left, because a late `.leaveCompleted` is a no-op under the latch. The step's "no start" is narrowed: no lane is released and no membership flow starts, but the `.joinAnswers` key may start to carry the clears.
- **D3.4, the prepared waiter failure.** It is notified once by `disconnectEnds`, whatever happened to the transfer: the permanent end can take the transfer between the commit and the task's first entry. The hold point `.disconnectEndsEntry` pins that window.
- **D7, the queued hold is removed, and change 4 is conditional (maintainer's option 甲 on #546).** A disconnect queued behind a join start on the same session voids the join (no OnJoin, no OnLeave) when it decides before the join's keeper call lands, that is, whenever the land lane is free at the start's exit (R2-h: one OnJoin where main has two). If another session's leave holds the land lane, the join completes first and the disconnect leaves normally, OnJoin then OnLeave as on main (`contendedStartThenDisconnectJoinsThenLeaves`). The land always sees a consistent pair. No new mechanism: making it unconditional belongs to cut 1 (a disconnect without `.membership`, `.leaving` gone).
- **D6, join starts after the latch (#1740 F1).** A join start admitted after the permanent end is refused before any lane, answered `JoinError.landShuttingDown` (the keeper's answer on a destroyed land, so a router still tells the client to retry; `.ended` turned `LandRouterJoinAttemptTests` red with "Join denied"). Without it a second start queued behind the first on one session was stranded under the latched drain. Starts admitted before the permanent end stay the epoch sweep's.
- **D6, the latched drain drops emptied lanes (#1740 F3).** A start the epoch sweep ends writes its emptied lane back; the latched branch removes every free session-lane entry. The D18 rows assert `sessions.isEmpty`, not only `allFree`.
- **D6, one step.** The permanent end is the first part of the teardown's own step, `.teardownEnds(failing:permanent: true)`, not a separate `.landEnded` input: same order, and `onLandDestroyed` adds no core entry (SiteShapeLint's pin of 2, #1727). Below, "`.landEnded`'s step" means that part.
- **D6, a joined disconnect after the latch clears its player (#1740 s1)** when no other session is left: it owes no keeper leave, so no completion would emit the clear.
- **Shutdown progress.** A leave the permanent end cut now returns to its caller (answered `.ended`), so the router's shutdown counts it cut, not finished (`disconnectRanToResult`; `GracefulShutdownTests` leavesCut).
- **D1, the same session ID can't be used.** A reused session ID is refused while its tombstone lives (`EndedSessionSet`, minimum capacity 1). The only way to evict it is another session's end, which needs `.membership` and so waits behind the held leave. D1 is therefore the same player on a new session, while the old session's leave is held. It ends bound to the new session alone, with its entry there (D1/D3). D19's ID reuse evicts the tombstone explicitly before it reconnects.
- **Row D7 is dropped.** `.leaveCompleted` is a query on the adapter's core, not mail, and the adapter reserves no mail credit, so no credit limit can stall it.
- **Row D13 has no `onSettleEvaluationForTesting` hook.** It observes every settle evaluation through a settle waiter, `AdapterTestPort.observeLeaveSettle`, and reads the harness's own check with `settleNow`. `harnessSettle` counts the leave's host work too: the flow ends at the commit, so no live key stands for the keeper's leave.
- **D18e's mutant is equivalent by construction.** A late `leaveCompleted` is refused three ways: the transfer is gone (the ticket check), the owners were cleared, and `drainLanes` is latched with nothing queued. The code PR names this redundancy rather than retargeting the mutant.

Probes: none — this section records the code PR's rows and mutants, run at the PR head.
Probes: none — the #1740 r1 additions record the fix round's rows (each red first at the old code) and the kit 1 R0 results, run at the PR head.

Probes: none — the #1740 r3 additions record that D7 is dropped, D13's seam and the settle's guard, each pinned by the code PR's rows.

## Rev 0.4.1 · Reconcile at the PR 3 merge (5cb39bdcc) and the teardown step

P9 reran the pins, queued uses, task and launcher lists and every cited anchor at 5cb39bdcc. The pins, the queued uses and option B are unchanged. The code PR body records the anchor and wording updates. This section settles the one design point the rerun found.

**What changed.** At b94159e4d the teardown sent `.membershipTeardown` and then made separate lag and inbound queries. At 5cb39bdcc `endSessionTicketsForTeardown` (TA:2083–2100) makes one query, `.teardownEnds` (AM:708–719). Its step ends every ticket, ends the membership epoch, removes lag and inbound queues, and marks failed joins. It then runs the epilogue `drainLanes` + `releaseSettledWaits` (AM:716–717). It has two callers: the permanent end (TransportAdapter+LandKeeperTransport.swift:132, inside `onLandDestroyed`) and the epoch-only abandonment (NIOLandServer.swift:425). `Input.membershipTeardown` (AM:69,515) has no sender left. Code-2's cleanup removes it; PR 4 doesn't touch it.

**(a) Which step clears `.leaving` owners.** Only `.landEnded`'s step. `.teardownEnds` never clears or frees a `.leaving` owner, on either caller. Its epoch end fences join starts only (TransportAdapter+Flows.swift:318). D6's "clear … orphan .item and .leaving owners" and "Epoch-only behaviour stays unchanged" describe two different steps, `.landEnded` and `.teardownEnds`. In this plan, "teardown" never means the clearing step.

**(b) What `.teardownEnds`' drainLanes grants after the latch.** Nothing. On the permanent path `.landEnded` runs first (D6: before the ticket sweep). In that one step it decides `.ended` for every outstanding disconnect key, ends the parked flows, and empties every lane queue, both owners and both outboxes. When `.teardownEnds` follows, its `drainLanes` finds empty outboxes and queues. Under the latch it returns before any `flowRelease`, and asserts in DEBUG that nothing was left to grant. Without the latch (the epoch-only caller) it grants exactly as today. A disconnect parked behind a `.leaving` owner keeps its place. That owner's own completion frees it, and the parked item then runs (D18's epoch-only control).

**(c) No parked caller.** Every disconnect that exists when the latch is set gets exactly one answer in `.landEnded`'s step, delivered through its D5 slot before the step ends. That covers parked on either lane, owning, transferred to `.leaving`, and key-only. A disconnect admitted after the latch is refused before lane acquisition (D6 first bullet) and answered `.ended` in its own entry. So no caller waits on `.membership` after a permanent end, and the router's forward (LandRouter.swift:404–412) reaches `disconnectForwardEnded`. On the epoch-only path nothing is answered early, but nothing is stranded either: the `.leaving` owner's completion (D2: every outcome reaches `leaveCompleted` once) frees the lane. If destruction then reaches the permanent end first, `.landEnded` answers the rest.

**(d) Row D18e and its mutant.** Session A's joined disconnect is held at keeper leave (KeeperOwner.swift:282), so `.leaving(t)` owns A's lane and `.membership`. Session B's disconnect is queued behind it on `.membership`. Force the permanent end (`onLandDestroyed`). At the completed `.landEnded` handoff, still holding A:
- B's slot has `.ended` and B's caller returns once;
- A's caller returns once;
- both lanes have no owner and no queue;
- `.teardownEnds` grants zero (`flowRelease` count unchanged).

Then release A. t's `leaveCompleted` releases nothing: no owner change, no outbox entry, no grant, no staged clear and no second answer. A's work closes once. Epoch-only control: the same setup through `endSessions(ofAbandoned:)`. B stays parked until A is released, then runs, and its caller gets its ordinary answer. Mutant: drop `leaveCompleted`'s ended-latch check, keeping the ticket check. The late completion then stages a clear (or frees a lane into the outbox) after the latch, and D18e goes red before any caller is awaited. D18's parked-delivery mutant also turns D18e red (B's slot stays empty at the handoff).

Probes: P9 — rev 0.4.1: `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P9-rerun.sh` (output `P9-rerun.out`, anchors `P9-anchors.txt`, mapper `P9-anchor-map.py`) at 5cb39bdcc. P6 and P8 rerun there; every W, B and b94159e4d anchor the plan, P5 and P7 cite is mapped to 5cb39bdcc, with `changed` counting cited lines whose text differs. Its rows `D6b TA teardown` (10/18 changed) and the P8 line `AdapterMachine.swift:710 endMembershipEpoch` show the single `.teardownEnds` step. No build.

## Rev 0.4 · R4 · Make the implicit terminal contract explicit

The maintainer chose option A (#546, comment 7834789228). D6 and D18 distinguish permanent destruction from the ordinary epoch sweep. No implementation before PR 3 merges. At that merge SHA rerun and record the pins, queued uses, task and launcher lists and mapping probes below. Reconcile differences before editing code, including #1711 r1.

- MF1 moves endActions into the .endSession step. Use that step's result in D3.2. Each site has exactly one owner of the action end.
- MF2 guards the host removal's end by (player, entry). Preserve that guard when sharing the D2 generation predicate.
- If inboundClosed becomes a flag, D3.1 still clears it on disconnect.

B = main c38d982bc5ce7b2390be875fd6172254f1b95256. W = PR 3 70a667ed0935f978339460b1f243eb2807989528. Unless marked B, references are W. Under Sources/SwiftStateTreeTransport, TA is TransportAdapter.swift, F TransportAdapter+Flows.swift, AM AdapterMachine.swift, S/M/A AdapterMachine+Sessions/Membership/Actions.swift respectively. Turn engine files are under Sources/SwiftStateTurns. Tests below use their Swift filename stems.

## D1. Flow and contract

Replace F:260–282 with the session and land gates followed by one owing validate link detach committing under cancelContract. Keep onDrain, unsuperseded, onCancelled, onFailure and both acquisitions. Delete both prepare workers, both interim acts, disconnectBeforeDetach and the shared queued worker (D7). No wait between validation and apply. The flow ends at commit. The caller still waits through the leave and ordered clear when owed (Q1). Keep PR 3 option B at TA:3427,3592,3642–3646. Only a bound decision queues mapping. Disconnect emits no mapping undo.

## D2. The deciding take and R4

The ordinary begin takes mail on the free path. Under R2, when blocked, the entry freeing the last required lane takes mail before its drainLanes → flowRelease (M:264–287). No extra entry before commit. Validate from that state. Share S:640–647's predicate with endSession without weakening the host removal's (player, entry) guard (MF2). Nil generation is unfenced.

| Verdict | Effects |
|---|---|
| Missing client on item, registered generation differs, or no registration and a known attempt generation differs while live or is newer while dead | Ignore. No writes to session state, counters, logs, key work or leave. Ordinary exit releases both acquisitions. |
| Valid end without player | End once, count once, one not-joined log, complete old keys even when membership was already removed. Ordinary lane exit. |
| Valid end with player | End once, count once, transfer both lanes and owe keeperLeave. |

The old .none means only no keeper leave. Removal mail can consume membership before a valid end. Preserve the removal's single close, answer and leave. The disconnect must independently pass the generation check. Exercise mail before both takes and a post-take control.

## D3. Model and host

1. In apply call S:640–675 with marksAttemptLeft true once. Preserve the request client for the keeper and the old registered client for cleanup. Capture closeGeneration, both old versions, player, memberEntry, attempt presence, startedAttemptKey, joining decision and ticket, owedKey. Mark the matching attempt left, remove its start, invalidate and unregister, end life, clear connection, member attempt and inboundClosed. Include AM:676–681 lag and inbound end with its dropped count. Preserve other endSession callers. Use plain projections in AM.Owed. No handle, logger, closure, task or error object enters the machine.
2. Use MF1's .endSession result for the exact old action cohort marked connectionEnded (A:48–104). Never call endActions twice. Save IDs and decision count. A pending submission still requests its slot and retires on arrival at A:59. Gap results cannot answer. Never rescan by session after reuse.
3. Before launch the host arm accounts for every valid end including playerless and zero-key ends (TA:1755–1774 and finishSessionEnd). Count queued .player and .players for the old player at the captured version before consumption (PendingEventManager.swift:44–55). Supply old stamps for held targets. No core.read fallback. Cancel the matching start, match joining identity before removal, discard its held and queued events and deferred inbound, update held totals, failure and inbound counters exactly once, remove old router answer by owedKey and matching auth state. Keep unrelated/new state.
4. Match the old waiter on host, prepare failure disconnected once and notify once after cleanup. Pass the returned arm by value into the task (Q2). An already settled waiter supplies no new arm. Preserve its consumer's result. Never read the current timeout arm later. No core entry or logging, including through helpers, from apply, step or runOwed.

## D4. Work and answers

Publish the caller slot before begin and acquire host work before launching. Every end owes cleanup. The playerless task awaits disconnectEnds and finishes without a keeper call or lane transfer. The joined task awaits disconnectEnds, keeperLeave and leaveCompleted in order. Both entries use answered sends without mail credits. The first ends only the exact still-live flip arm and still-marked old awaiting actions. Capture physical retire count separately. A fired arm, already retired ID or reused session cannot consume replacement work.

Preserve TA:1791–1811. With an entry and attempt leave by generation only. With entry alone use leaveEntryOrIdentity. With attempt alone skip the identity call. With neither leave by identity. Catch every result including landClosed, other port errors and cancellation. Even a skipped or failed keeper call reaches leaveCompleted once. No throw escapes the wrapper. Preserve diagnostic distinctions. After answers log plain snapshots (R1 until M1a) on task or caller before resolving the caller, including counts and failure details. Close host work once in defer.

## D5. Completion, G6 and R1

Generalize PR 3's JoinAnswerSlot (TA:3296–3308,3638–3654, answerAfterLeave) over result type and reuse it for disconnect. Allocate an unambiguous caller key before the item gets its lane ID (M:33–34,158–163). Retain result until consumption even if completion beats lookup. Keep AM:329,760–765 Bool. After sendAndWait, ignored/refused before transfer finishes directly and releases registration. For a real end publish ownership of the slot at handoff before the caller can inspect it. Await the same slot through key-only or joined work. A duplicate or stale answer never resolves a newer caller. TA:1692–1706 keeps ignoring caller cancellation. No resumed caller edits membership.

In leaveCompleted verify the ticket and both owners before any write. Re-read current sessions for the player. A remaining session keeps caches and slot. If empty, release the model slot subject to live naming attempts (S:487–490, endingAttemptOf nil). Stage ordered output clearing sync cache, perPlayerTables and initialSyncingPlayers and recording the outsideTurn clear as at TA:1721–1730. Stage before draining successors. Release both owners together and drain FIFO. Deliver the clear before replacement effects and caller resolution. No query from the arm. Stale/duplicate inputs do nothing to current owners, caches, keys or slot.

R1 sink pattern (#327). Drafts travel as data on the input. The ordered adapter flush submits the clear to the keeper after the borrow ends and outside C5. No callable draft and no submission inside runOwed. P5 establishes parity for ordinary answered delivery. Tickless with OnLeave, the clear follows the leave record. On a tick land the clear lands in the current tick before the next tick's OnLeave. Without OnLeave there is no leave record. Keep existing recorder and failure guards. Stop for maintainer review if delivery moves inside a borrow/handoff or the record boundary changes.

### Settlement reachability (M4b)

| Candidate loss | Reachability and disposition |
|---|---|
| Flow.swift:3013,3024 stale answers | Only the step sequence (2754,2870,2946). Detach uses validate/decide (2640–2677,2716–2740). Neither stale answer can discard this transfer. No mutant row. |
| Refused verdict, cancellation or admission refusal | Prior to apply there is no transfer. Keep ordinary refused exit, clean caller slot and hold no work. Ignored and caller cancellation controls D14/D17. AM:763–765 supplies neither a draining nor a caller flag. |
| Nested handoff refusal | TurnActor.swift:329–350,592–615 excludes entry under C5. Neither ordinary begin nor normal releasing entry runs from an arm. The teardown query AM:665–674 sweeps starts, not disconnect owners. No nested command in this design. Preserve TA:340–345 fail-closed diagnostic. No manufactured nested handoff row. |
| Final check or adapter land failure discards decisions | Flow.swift:1615,1688–1689,1722,3244–3285,3633–3636,3699. No adapter before-final-check mail override, AM:764 returns nil. No current route to record this failure on detach. No injected final-check row. |
| Real keeper failure after transfer or adapter epoch advance | Reachable. Fail closed on the old cohort, complete with the observed outcome, fence replacements and balance work (D2,D12,D13b,D18). Neither is a discarded detach transfer. Permanent end supersedes outstanding work under D6. |

Repeat this gate at merge. Any newly reachable discarded transfer requires a real-route test and fail-closed settlement of its own caller, owners and work before implementation proceeds.

## D6. Lane ownership and terminal boundary

Tag owners .item(UInt64) or .leaving(ticket). Queues retain item IDs. Update M:120–136,208–259,264–300 including both take assertions, free checks, snapshots, both FIFO assignments, outbox checks and pruning. Exit frees only its own .item. Joined apply changes both owners together. Only the matching completion frees .leaving. Adapt JoinEndChainTests:641–643 and TransportAdapterRegisterSessionTests owner comparisons.

### Permanent end (R4, option A)

**Behaviour change.** At main b94159e4d (all D6 census references), TA:1586–1603 awaits the disconnect flow ignoring cancellation. F:245–265 keeps the worker and its clear alive across teardown. TransportAdapter+LandKeeperTransport.swift:131–139 calls TA:1954–1971, AM:448–449 and M:176–200. Only precommit join starts are swept. A held disconnect remains pending and a queued one can still run after destruction when its predecessor releases. The writer finish does not answer either. Rev 0.4 returns both callers at permanent end with internal .ended (public onDisconnect still returns Void), suppressing later grants and clears. Epoch-only behaviour stays unchanged.

Send a distinct synchronous core input .landEnded from TransportAdapter+LandKeeperTransport.swift:131 **before** the existing ticket sweep, timer stop and first await (writer finish at :134). Set the host closing latch before entry as at TA:1956–1959. Keep the existing ticket and waiter cleanup. The shared epoch helper never sends .landEnded. This is a membership end on a still-callable core, so late answered entries can return stale.

- In the step guard the model's irreversible membershipEnded latch and set it first. Duplicate inputs have no effects. Reject later admissions before lane acquisition. Disable drainLanes grants including the exit epilogue (AM:477) before ending any flow.
- Claim all outstanding disconnect keys in admission order, including parked items, transferred leaves and key-only tasks. Decide .ended once per key in this step. End parked membership flows via flowEnd, settle their engine waits through refused exits and clear queues, freed-lane outboxes, orphan .item and .leaving owners, tickets and pending transfer markers together. No flowRelease or start. Committed joins keep their existing closed-land cleanup.
- Deliver each decision synchronously through D5's own keyed slot in the entry handoff. Keep only keys in the model. The engine reply unblocks sendAndWait and cannot answer the slot twice. A terminal result takes precedence over an ordinary refused exit. Guard normal host delivery by the original unresolved slot identity, including the gap after an answered entry and before task resumption. A result already delivered stays final. No wait for caller consumption.
- Both disconnectEnds and leaveCompleted check ended state and their own ticket before mutation, and leaveCompleted also checks both owners. A stale first answer skips the keeper call. A late task only closes its own D9 identity in defer. No second reply, log, clear, grant or replacement mutation. Never wait for that task to finish in the terminal step.

### P8 production census at b94159e4d

Paths below use Sources/SwiftStateTree/Runtime for keeper files, Sources/SwiftStateTreeNIO for NIO files and Sources/SwiftStateTreeTransport otherwise. Each decision concerns the proposed input.

| Site | Sends .landEnded? |
|---|---|
| TransportAdapter+LandKeeperTransport.swift:131–139 | Yes, once per destroyed attached instance before writer finish. Callback and delegate release follow finish. |
| KeeperMachine.swift:3271–3303,3346–3362,1132–1145,2040–2080 | No direct send. Idle, forced and failed-initialization drains share the request guard with failure. Only .notStarted starts, immediately or after the tick. |
| KeeperDrainFlow.swift:157–166,120–142,228–233,286 | No direct send. One captured port, one notify link, uncancellable teardown. Resolver failure is data. KeeperMachine.swift:2153–2161 can finish without notify on injected failure, whose only assignment is KeeperJoinFlowTests.swift:1528. |
| LandKeeper+ReplayLegacy.swift:963–981,1023–1034 | No direct send. Replay reuses one drainTask and notifies the attached port once before detach. Headless replay has no adapter to end. |
| LandManager.swift:709–722, LandKeeper.swift:258–281 | No send on refused attachment or explicit detach. A refused adapter was never published or delegated. Detach alone does not destroy a land. |
| TransportAdapter+LandKeeperTransport.swift:123–126, KeeperDrainFlow.swift:82–89 | No. landDidFail awaits host close or local close before destroy handlers and notify. |
| NIOLandServer.swift:240–261,290–329 | No. Admin and failure stops detach, close sessions, signal the latch and join keeper destruction. |
| NIOLandServer.swift:147–151,392–415 and LandManager.swift:973–985 | No. Server and manager shutdown force shutdown of listed and late lands through the same drain. |
| NIOLandHost.swift:872–905, NIOLandServer.swift:421–429 | Epoch only. Deadline abandonment leaves destruction running. Its later notify is the terminal site. A hung destroy has yet to reach permanent end. |
| LandManager.swift:773–795,834,870–895 | No. Detach removes storage while the instance can still run. The callback at :636–640 drops only the destroyed epoch after writer finish. |
| LandRouter.swift:426,639–664 | No. Removing session bindings and later clearing the closing epoch do not destroy an adapter. |

### Router wait edges

LandRouter.swift:404–412 awaits onDisconnect then disconnectForwardEnded. Shutdown awaits the group at :562–573 including waitForDisconnectForwards (:498–513) and leaveAndClose (:593–600), which awaits beforeLeave, onDisconnect, afterLeave and transport.closeSession in order. Stop uses the same body at :644–656. Undo and failure cleanup at :1213,1712 also await onDisconnect.

Ordinary disconnect waits for its flow reply and D5 slot. The task awaits disconnectEnds, keeper leave and leaveCompleted independently of permanent end. KeeperOwner.swift:276–295 awaits initialization and the leave input, returns on closed intake and maps failed/closed flow to landClosed. It never joins destruction. NIOLandServer.swift:252–258 signals sessions closed **before** awaiting forceShutdown. The failure hook waits for that latch (:299–318), so the keeper's failure notice need not await its own destroy. A sequential stop can wait for normal leaves without requiring a future terminal reply.

When destruction overlaps a forward, notify awaits onLandDestroyed. The terminal step and slot delivery await nothing on the router, keeper, writer or tasks. Only afterwards does the adapter await writer finish, manager callback and delegate release. No edge back to the router's wait.

## D7. Remove queued across all three flows (Q3)

F:334–385 serves disconnect, flip timeout and session-only join start. Retain the gates. Remove the production queued prepare and both old holds. No new seam. Existing DEBUG beforeRun applies to prepare workers (FlowBuilder.swift:1329–1346), including joinStartEntry at F:290. A validate link has no such worker. Use event-driven waitForSettle with an item-specific lane snapshot while a predecessor keeps it stable. When an item can vanish, use an existing durable effect or enforce predecessor order. Bounds guard hangs only.

W has 24 membershipQueued hits across ten files (21 executable, three comments) and four disconnectBeforeDetach hits across two. Full lines in P6.

- Differential/DiffScenarios:174,176,223,225,432,438,442,444 replace observe/reach pairs by ordered predecessor or durable completion for the intended operation, including second arrival. DifferentialHarnessHooksTests:257 establish B before releasing A.
- FlipTimeoutCommitTests:234 hold another session's land owner at leave. Inspect one pending timeout then zero. TransportAdapterDisconnectOwnershipTests:124 hold S2 at joinStartEntry before bind for the clear-first case. A different session's start has no land gate. Separately allow S2 to bind for D3/D4.
- TransportAdapterRegisterSessionTests:359,647 hold a same-ID predecessor at keeper leave and observe the queued start before sweep. Replace helper :147–150 and callers :282,310,418,453,524,550,588,739 with stable placement or completed effect. Replace :435,441,475 by decision witnesses including playerless ends and :919 by ordered start placement. Update comments :145,352 and HeldLeaveResolverLaneTests:78.
- HeldLeaveResolverLaneTests:104, InitializeResolversLandFailureHostedTests:66, JoinEndChainTests:495,621, LandRouterJoinTimeoutTests:520 and TakeoverRetiresOldSessionTests:683 observe the specific blocked item behind its predecessor or its durable outcome.
- KeeperOnlyLeaveRetireTests:609 hold another session's prior leave, queue disconnect, append removal, release and verify the taking entry. Also post before free begin. Preserve :622–626 and SupersedeCloseOrderTests:789. Posting after commit is the negative control.

## D8. Sites and pins

Update F, TA, AM, S/M/A, adapter output delivery (TransportAdapter+TurnActor.swift:57), AdapterTestPort.swift and SettleWait.swift. Preserve non-disconnect ends. ActFreezeLintTests:16 goes 4 → 2 (F:194,197 stay). LinkWorkerAwaitLintTests:215–222 goes 8 → 3. TurnRulesLintTests:148 goes 5 → 3 retaining DEBUG access. Recount C8 command tasks and ordered awaits at :651–658 and launchers :666–675. Retain startJoin, flipTimedOut, registerMapping and supersedeClose. List the joined task's three awaits and key-only task's single await and any actual launcher calls. Verify changed source against the lists at merge and in the code PR.

## D9. First commit and settlement (K7, Q4)

ForTesting additions include the DEBUG-only onSettleEvaluationForTesting hook for D13. At each evaluation capture pending, host count and waiter status synchronously without reentry or suspension. This observes settlement only. D7 adds no scheduling seam.

Add .leave beside AdapterTestPort.swift:151. Count pending transfer in the model from commit. Include it in the settle predicate before the entry-end handoff (TurnActor.swift:1310–1324,311–320). Acquire a HostWork identity before launch and keep pending visible until that identity exists. Acknowledge pending in the first answered entry. Hold host work through the last answer, logging and completion, ending once on actual task exit. Apply both phases to key-only work. Use SettleWait.swift:17–34,81–91,110–136 for joint observation. AM:548 and harnessSettle alone cannot prove it. AdapterTestPort.swift:27–45 permits live flip timers.

## Rows and red controls

The source mutants below are self-contained. Spell out the behavior and mutant in any code comment that cites the commands spec. Use real entry/port outcomes and existing holds. No timing polls.

| Row | Required witness and red control |
|---|---|
| D1 | Same-ID reconnect with/without takeover sees leave before join and stays bound. Early release breaks ordering. |
| D2 | Success, keeper port error, landClosed and task cancellation all reach completion once and free lanes. Success-only completion strands the reconnect. |
| D3/D4 | Rejoin on another session matches main in both orders. A bound survivor keeps state. Unconditional clear loses it. Verify ordered flush before later replacement and caller. Run the real record split with OnLeave. Tickless clear follows the leave record. Tick land clear lands in the current tick before the next tick's OnLeave. Submitting the clear before the keeper leave must turn this row red. |
| D5/D9 | Wrong ticket then duplicate valid completion cannot release replacement, clear twice or resolve twice. Remove owner/ticket check. |
| D6 | At keeper leave the old awaiting action key is gone. Reversing the calls leaves it live. |
| D7 | Exhaust mail credits and fill ordinary mailbox. Leave and reconnect finish. Credited completion stalls. |
| D8 | After sync sweep the last session clears cache, unprotected slot, lanes and caller. A live naming attempt protects its slot. |
| D10/D11 | Pending and awaiting at decision, gap result, pending submission arriving in gap and reused ID. No old answer or live old key at leave. Dropping connectionEnded or rescanning by ID breaks isolation. |
| D12 | A genuinely retired owner cannot clear or release on late completion. Do not simulate retirement with an epoch bump. Use D18a/b. |
| D13 | Register settle waiter before commit. At every settle evaluation from commit through outstanding work require pending or host identity. Check at pre-handoff evaluation, held leave and final exit, including key-only path. Dropping pending exposes the gap. |
| D13b | Each D2 outcome and key-only exit balances one begin/end. Duplicate answer cannot double-end. |
| D14 | Fast result before lookup, held leave, delayed key-only cleanup and caller cancellation. Caller waits for all owed answers and logs. A reentrant logger observes completed state outside the core. Early answer or early slot deletion fails. |
| D15 | Queue player-targeted events with a surviving member. Count at the captured version before consumption. If supersession rules prevent setup construct the state in a pure AdapterSessions.endSession unit case and compare old and invalidated stamps against the queue fixture. |
| D16 | Both valid ends increment disconnect once and add exactly the inbound and deferred drops. Include zero keys. Dropping counters fails. |
| D17 | Both D-mail takes and late control. Valid playerless end gives +1 and one not-joined log, no duplicate removal effects. Missing client and stale generations give zero, no task and free lanes. |
| D18 | Epoch advances preserve held and queued disconnects and sweep precommit starts. Keep TransportAdapterRegisterSessionTests:484–502,557–593 as epoch-only controls. |
| D18a | Hold a joined disconnect at KeeperOwner.swift:280 before keeper submission. Independently force destruction. At terminal delivery, while held, assert one .ended result and caller return, empty owners and no fresh grant. Release and verify unchanged state and one work close. |
| D18b | Queue a second disconnect behind that owner and a start behind the session gate. At the completed terminal handoff inspect both keyed results and delivery counts before opening the hold. Both callers return once, all owners and queues are empty, no start runs and late completion changes nothing. |
| D18c | Drive teardown then destroy with two deliveries of .landEnded (explicit duplicate of the production input). Assert one latch transition, one set of terminal effects and one delivery per caller. The epoch-only sweep by itself produces zero terminal effects. |
| D18d | Hold an actual forwarded disconnect at keeper leave and router shutdown at .waitingForDisconnectForwards (:509). Independently force keeper shutdown. Observe terminal handoff, forwarded caller return and .disconnectForwarded (:411) before releasing either hold. Then release the router and verify its group finishes while the old task remains held. Finally release the old task. No timeout drives progress. |
| D18e | Rev 0.4.1 (d): permanent end while `.leaving(t)` owns `.membership` and another session's disconnect is queued. That caller returns once with `.ended`, `.teardownEnds` grants nothing, and t's late completion releases nothing. Epoch-only control: the queued item runs after t. Mutant: drop `leaveCompleted`'s ended-latch check. |
| D19 | Joined and playerless, fired arm and ID reuse. Inspect exact old flip key absence before deadline and replacement survival independently of settle. Use constructed pure end facts if supersession blocks setup, plus live key checks on reachable paths. Reading current arm fails. |
| X1 | Lints enforce D8 and C8. At the code PR rerun all PR 2 T-rows and PR 3 J-rows, including D7 seam rows for both, disconnect rows and bound-only mapping tests. SyncStreamLeaveReplayTests:334–349 must stay green. |

### Source mutants carried from the commands spec

- D1 releases both lanes at flow exit, letting a same-ID join overtake leave.
- D2 sends leaveCompleted only on success, stranding reconnect after failure or cancellation.
- D3 lets the old leave remove a different session's replacement entry.
- D4 clears the player's state without re-reading live membership.
- D3/D4 submits the stream clear before the keeper leave, reversing tickless record order.
- D5 skips the ticket comparison and releases another owner's lanes.
- D6 calls keeper leave before disconnectEnds, leaving an action key live at OnLeave.
- D7 returns leaveCompleted as credited mail, stalling when all credits are held.
- D8 skips disconnect cleanup after the sync sweep and leaves stale state.
- D9 applies a second completion for the same ticket twice.
- D10 delays the connectionEnded mark until physical cancellation, allowing a gap answer.
- D11 removes the connectionEnded check at A:59, letting a late pending submission survive.
- D12 accepts a retired owner's completion and clears replacement state.
- D13 omits host work while leave is held, allowing early settlement.

- D18 skips parked caller delivery. At the completed handoff under the hold D18b sees the queued slot still empty. Assert this before awaiting callers so the failure is independent of the hang bound.

## Pull requests

One PR after PR 3 merges. D7 also removes queued from PR 2's flip-timeout flow and PR 3's join-start flow. Commit D9 with accounting rows first, then D6, D2/D3/D1, D4/D5, D7, D8 and sweep coverage. Include D1–D19, D13b and X1. Record Mac and CI results and cloud source mutants in the code PR. Include D18a–e on the production paths below.

## Probes

- `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P8-terminal.sh` (`P8-terminal.out`) — rev 0.4 at b94159e4d. Only the attached port's destruction callback precedes writer finish on both drain paths. D6 records the source trace and current parked-caller behaviour.

Rev 0.3 used static source probes at B and W. Each script prints numbered source excerpts or matching lines. Run from the repository root with both commits available.

- `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P5-clear-order.sh` (`P5-clear-order.out`) — static B/W delivery and #327 ordering. TurnCore.swift:751–755,770–774 pops the borrow. TurnDomain.swift:189–207 defers nested delivery. TurnActor.swift:1358–1384 flushes outputs before replies outside the C5 arm (:282–286,345–349). TA:5600–5626 → LandKeeper.swift:2797–2808 → KeeperOwner.swift:48–56,761–763,847–853 → LiveLandTurns.swift:391–394 → KeeperMachine.swift:1105–1113 accepts ordinary draft input. B TA:1649,5613–5626 and LandKeeper.swift:5467–5478, W LandKeeper.swift:5442–5450,5466–5483,5808–5817 and KeeperMachine.swift:3798–3830 explain the split. B SyncStreamLeaveReplayTests:334–349 and RecordTurnBoundaryLiveTests:171–178 pin it.
- `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P6-migration.sh` (`P6-migration.out`) — W static census of holds, pins, mapping and launchers. Repeat against PR 3 merge SHA.
- `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P7-parked-caller.sh` (`P7-parked-caller.out`) — static B destruction and parked callers. TransportAdapterRegisterSessionTests:484–502,557–593 cover epoch survival. LandFailureCloseContractTests:600–623 destroys before router forwarding. MembershipModelTests:504–527 explicitly ends a model. No exact live destruction row found to run. No build requested.

## Historical evidence and revision notes through rev 0.2

These earlier assumptions and counts are retained for history. Rev 0.4 above governs implementation.

- `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P1-disconnect-sites.sh` (`.out`), `git grep` at main `66b52bfec`, no build. Its sections:
  - (a) the flow's links, the hold, the acts and the keeper leave;
  - (b) the caller and the acts;
  - (c) `detach`'s guards and writes, each line D3's table cites;
  - (d) the session's ends on the core, and which needs a `Turn`;
  - (e) the lanes: the owner, the exit's release, the handoff, the prune, the epoch;
  - (f) `LeavePlan` and the keeper port's leaves;
  - (g) the waiter's resolve;
  - (h) the pins and the lint entries;
  - (i) the seams' users;
  - (j) the callers that await `onDisconnect`;
  - (k) the lint entries by PR.
- **Verified by P1:**
  - D2's checks;
  - D3's table rows and their lines;
  - D6's readers of `owner`;
  - D7's counts (4 and 23 uses);
  - D8's pins: 4 LinkWorkerAwaitLint entries name PR 4, plus the shared `queued` one, which makes 8 → 3;
  - D5's caller list.
- **Assumptions**, each with the row or question that checks it:
  - PR 1's model functions `sessions.detach` and `sessions.releaseSlotIfLast` exist as #1698 rev 0.2 names them;
  - the completion exists when the caller resumes (D14);
  - 0b's waiter split takes `.disconnected` (Q2).

Probes: P1 — rev 0: a git grep census at main `66b52bfec` (`P1-disconnect-sites.sh`, output `P1-disconnect-sites.out`); no build (the plan changes documentation only).

Probes: none — rev 0.1 records Main's answer to Q4 and places K7's wiring (D9); no new source fact.

## Rev 0.1 (Main on Q4)

| Point | Change |
|---|---|
| Q4 | Answered by Main: K7's `HostWork` wiring is PR 4's first commit, with its own rows (D9: D13b on a stub task; D13 turns on with D4). Not a #1665 slice: it touches no code that exists before PR 4 |

Probes: P2 — rev 0.2: the `.membershipQueued` uses at main `66b52bfec` (`Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P2-queued-hold-uses.sh`, output `Notes/plans/probes/2026-12-18-b3-1c-pr4-disconnect/P2-queued-hold-uses.out`: each use, and whether its gate is opened just before; :78, :145 and :350 are doc comments; DiffScenarios' `.observe` installs a counting gate) to sort them into stops (a closed gate) and observations (an open gate); D7's tables. Review's facts (TA:789–795, 0b's `.endSuperseded`, AdapterTestPort.swift:40–47) are cited by line.

## Rev 0.2 (Review's NOT YET)

| Point | Change |
|---|---|
| Must-fix: the flip timer arm (Review :74) | `prepare` returns the arm. The plan carries it (`plan.flipArm`), and `disconnectEnds`' step ends `.flipTimer(arm)` while live, as 0b's `.endSuperseded(…, arm:)` does. A session that wasn't joined but has keys to end owes `.endSessionKeys`, whose task makes the same entry (D3, D4). Row D19: the timers at baseline, the settle before the deadline; mutant: drop the arm |
| Q1 | Keep the contract (like `landDidFail`, #1696); `_onDisconnectImpl` writes nothing after the await (D5) |
| Q2 | Reuse `prepare`/`notify` with the arm (D3) |
| Q3 | An event-driven `waitForSettle` on the lane snapshot. The 4 stopping uses each get their own hold or none; the rest are observations (D7) |

Probes: none — rev 0.2's nit names the seam that holds the predecessor's leave (`.leaveTaskStarted`, already D7's); no new source fact.
