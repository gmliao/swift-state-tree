# Nested entries take no mail by default (#1625)

Status: open · rev 3 · 2026-12-17. Design and serial probe results. Implementation and stress checks remain open.

## Problem and decision

In #1623's H2 case the keeper was kicking a session. While the keeper still held its machine for writing, the kick called the adapter synchronously. The adapter unbound the old session and called `endInboundQueue` before `lagEnd` (`Sources/SwiftStateTreeTransport/TransportAdapter.swift:2440–2448`). Asking for the dropped count also processed a pending `.entryRemoved`. Its retire output reached the adapter's flush, which sent a stream clear back into the borrowed keeper. The keeper refused reentry and the land shut down. The unrelated removal had acquired a way to run effects inside another machine's decision.

The local repair tracks keeper depth in seven adapter wrappers and postpones retires. That protects one output. A new output or a caller that misses the wrappers can recreate the same failure.

The [maintainer chose option b](https://github.com/gmliao/swift-state-tree/issues/1625#issuecomment-7772826544). When A is inside a machine step, a synchronous entry into sibling B in the same turn domain runs the requested operation and returns its answer immediately. By default it leaves B's mail for B's next own entry, including an edge or remainder wake. This applies throughout the nested entry, including its segment loop and epilogue. A skipped receive leaves the check, budget and remainder flag untouched.

Even the requested operation can produce effects. After A commits, flush A first, then deferred batches in encounter order, preserving FIFO within each core and bounding recursive drains. Machine code must make no effectful port calls. The recovery call in `Sources/SwiftStateTreeTransport/AdapterMachine.swift:571` must move to the flush or become a pure read.

The price is that B can answer before a previously accepted notice changes its state. A caller that requires that change must ask explicitly, as with `query(.takeMailbox)`. Taking mail does not grant permission to flush inside A. The in-step `Turn.takeMail` remains unconditional so a keeper failure visible at the final check can still stop the commit.

The decision cites 2,232 nested `lagQuery` calls that found mail pending. That count measures exposure, not how many answers would change. The same investigation observed no nested keeper entries and found no production core recording mail. RP3 nevertheless showed how replay could attach an own wake's mail to a later nested call. The decision gives the wake its own ordinal and requires recorded and replayed entry kinds to agree.

## Execution order

Line references below use 76f52f67d. T is Sources/SwiftStateTurns, K is Sources/SwiftStateTree/Runtime, A is Sources/SwiftStateTreeTransport and TA is A/TransportAdapter.swift. The steps describe the proposed changes at today's sites.

1. The keeper enters a write step (T/TurnCore.swift:676–689). Push its identity on the shared domain's synchronous stack. Include clean answers, mail, barrier and mail-less steps. Keep the marker for the borrow only. Preserve self-send queuing, self-query refusal and the between-step same-core query. A standalone flush has no active machine step.
2. K/KeeperMachine.swift:2256 calls A/TransportAdapter+LandKeeperTransport.swift:36–43. TA:2548–2562 and 2440–2448 unbind the old ticket and end inbound work. TA:688–689 calls lagQuery at TA:4633–4636. B sees another active core in its domain.
3. Latch nested mode through B's entire entry. At T/TurnActor.swift:121–146 bypass the budget reset and automatic take at 265–283. At 1013–14 skip live and staged checks, and at 1079–1102 skip the entire close and remainder block, hooks included. No peek, check ownership change, budget write or wake scheduling. Reset entry time normally. Explicit takes use a real receive span with its matching close.
4. B runs stepAnswer (T/TurnCore.swift:744–752), removes the queue and returns the count (A/AdapterMachine.swift:549–550). Keep decisions synchronous. In T/TurnActor.swift intercept per-mail delivery at 302 for explicit takes and the segment drain at 1010. Defer the entire drainProducts loop (1113–1213), including outputs, replies, timer arms, gates and launches. Cover the entire abandonment branch (1019–22), keeping cancellation before stepAbandoned at 1020. At the release cap (1038), reserve the coalesced continuation synchronously but defer the Task launch in scheduleContinuation (835–40). For a withdrawn parked caller (1048–51), keep entryBoundary and the refusal decision in place. Detach the waiter once and enqueue the resume from refuse (465–67) as a reply in B's batch. Also intercept continuation and eligible remainder jobs at 1070–1102 and quiescence and settle releases at 1106–07. Skipped receives never enter remainder bookkeeping. Queue dependent work behind the delivery it needs. Even a clean outer answer needs a drain point.
5. A finishes its failure take and final check, commits or refuses, and releases its borrow. After A's own products, drain B's batches in encounter order before the next ordinary step. An outer refusal still owes already committed B products. A→B→C uses one outer drain. Preserve each batch's output-before-reply order and each core's FIFO. Append callback-generated batches to the tail, including fresh B work from A's flush. Use an iterative drain with a finite batch limit and one continuation for excess, fencing later work from overtaking the backlog. Never retain an inout borrow across the drain.
6. A post owns an edge on empty outside checking (T/TurnMailbox.swift:87–95), otherwise the checking span closes at 173–192 or a remainder is already owed. Under job progress, B's own job (T/TurnActor.swift:174–178,205–207,237–251) takes to the watermark at 290–309. Only a remainder job clears its flag. An earlier eligible own entry or explicit take may win. The wake then finds no duplicate. A removal finally emits retirement at A/AdapterMachine.swift:573–577 and A/TransportAdapter+TurnActor.swift:52. The clear at TA:5524 can now reach K/KeeperOwner.swift:744–747 outside A's borrow.

**Exemption.** Turn.endAll calls stopDeadlines (T/Turn.swift:138, T/TurnCore.swift:560–63) in step. It cancels only that core's sleeper, advances the generation to discard stale wakes and runs no other core's code. No adapter query calls endAll today.

Attach the stack and drain to the checked executor domain (T/TurnDomain.swift:13–42). Bind each member's core before its first entry. Check domain identity and executor at crossings. TurnActor alone requires only Actor, so preserve isolated drivers without siblings and audit member construction for missing bindings. A process-wide, thread or inherited task flag cannot establish production membership.

## Alternatives and cost

| Choice | Reason to decline |
|---|---|
| a, including the port lint | Taking mail still lets an unrelated question advance B and change the result according to the caller's timing. |
| e, reads only | Posting mutations cannot return five immediate results or ordering guarantees (B1, B3, B11–13). Lag start and end would also need generation guards. |
| d / phase A 5 | Seven local depth wrappers cover retirement alone. |
| 1, skip only | The requested operation itself can still flush into A. |
| 2, skip and schedule | Adds pending detection and duplicate wake ownership while leaving requested effects exposed. |
| 3, opt-in deferral | Every new caller has to identify every hazardous product. |
| 4, diagnostic | Flags legal pending mail and offers no release protection. |
| 6, step now and flush later | Retains fresh machine marks but changes when bindings catch up. A machine port can still run inside A. Option a adds the lint yet retains incidental receives. |

The benefit is one enforceable receive and effect order across future mail kinds while preserving synchronous decisions. The cost is stack traffic even for clean steps, queue storage on deferral, later effects and a replay format migration. Measure clean and dirty entry overhead, maximum queued batches and tail latency before deleting the local guard. The skip needs no extra mailbox lock or drain job. Keep transport queue design and reevaluation out of scope.

## Products and freshness

Implementation requires #1648, merged in 76f52f67d. No remaining question in the table needs an automatic receive. This is a design judgment to verify with the controls below. Every formerly mail-taking question could incidentally process either removal (retire output to adapter cleanup) or joinAnswered (store the answer and emit a decision to the adapter). Either can run recovery today. PR A moves recovery to an output before those effects. PR B leaves these incidental effects for the next own receive. The table separates them from what the requested operation itself produces.

### Fifteen core operations

Lines are TA unless prefixed. B5–B8 are borrows, B10 and B13 are sends. Keep all decision state synchronous. Count products of both the requested operation and follow-up steps run by its own segment loop. Host code after the answer returns runs in place under b, including B9's later timer start (TA:5800–03), B12's counters, log, owed-answer removal and detached close (TA:5162–77,5242–61) and the count discarded at TA:2448. The .decideJoinAnswer output (A/AdapterMachine.swift:584) follows its originating batch into the deferred flush (A/TransportAdapter+TurnActor.swift:50). Only inside that flush does the handler query takeJoinAnswer and continue its host work in place (TA:3280–3562).

| Site | Current product and consumer | Effect of moving delivery |
|---|---|---|
| B1 inboundQueueEnd 688, 1961, 2445, 5208, 5249, 5933 | Removes buffered frames and returns count to drop accounting. No output. | Removal precedes the next ticket or drain. Unchanged. |
| B2 lagEnd 2446 | Deletes lag state for the old session. Caller ignores done. | No delayed delete against a newer binding. Unchanged. |
| B3 freezeDeferSync 4344, 7298 | Sets a deferred flag when frozen and answers the sync planner. | The planner still skips immediately. Unchanged. |
| B4 freezeIsCurrent 7488, 7303 | Generation comparison for settle. | No products. Unchanged. |
| B5 withoutPendingSyncLag 4388 | Pending set filters sync recipients. | No products. Unchanged. |
| B6 classifySyncLag 4742 | Tracking snapshot for lag classification. | No products. Unchanged. |
| B7 syncLagPolicy 1008 | Policy for timer and grace decisions. | No products. Unchanged. |
| B8 syncStreamDetail 5371 | Detail selection for digest recording. | No products. Unchanged. |
| B9 lagStart 4819 | Stores initial sequence and time for ACK processing. | Tracking is visible before an ACK. Unchanged. |
| B10 lagTimerStart 4832, A/AdapterMachine.swift:401–408 | Starts the key, ends old lag work and stages a timer. T/TurnActor.swift:1178–81 calls armDeadline, which can cancel or launch the sleeper (760–69). | Acceptable because the epoch and absolute due time stay fixed. Recheck timer ownership before arming and reject stale wakes. |
| B11 lagCommit 5136–54 | Returns tracking and counts to profiling, timer start and planned closes. | No direct output. Counts stay synchronous. Close ordering follows B12. Unchanged. |
| B12 lagClose 5158–77, 5240–60 | Winner sets closing state. Host ends both directions and starts a generation-bound transport close. | A later task must never allow a state frame past the end decision. Needs fence L. |
| B13 inboundDrainStart 5933–34 | With runs true, installs a drain and requests first-frame dispatch. With runs false, only parks frames (A/AdapterMachine+Inbound.swift:86–110). | Parked storage is unchanged. Deferred dispatch is acceptable because the flip is enqueued, arrivals queue behind the drain and dispatch validates identity. |
| B10 and B13 send tail | Every send, including a parked B13, ends with drainLanes and releaseSettledWaits (A/AdapterMachine.swift:451–52). Newly settled host callers can receive replies. | Acceptable because lane decisions stay synchronous and replies resume only after A's products, in batch order. Include these replies in the settle count. |
| actionsEnd 2448, A/AdapterMachine+Actions.swift:97–104 | Marks IDs ended, retires awaiting actions and ends keys. Returns count. Cancellation reaches workers. | Late answers must see invalidation before cancellation runs. Needs fence X. |
| actionsEnd abandonment | Retiring an awaiting ID (A/AdapterMachine+Actions.swift:87–104) abandons its request. T/TurnActor.swift:1017–20 cancels the worker outside drainProducts and steps handleAbandoned (A/AdapterMachine.swift:588–92). flowAbandoned, drainLanes and releaseSettledWaits can produce host replies. | Preserve cancel before abandonment and subsequent replies. Late actionFinished belongs to a separate input. Needs fence X. |
| takeJoinAnswer 3280–84 | Removes the stored answer for the decision handler. No second receive within that segment. | Decision moves with the originating mail. Needs deadline fence J. |

### Twelve outer operations

Lines in A/TransportAdapter+LandKeeperTransport.swift. These are direct host operations. The FIFO does not automatically capture writer calls, gate changes, profiling or returned drafts. Keep the host's synchronous commit ordering and audit these separately from machine effects.

| Port | Current product and consumer | Ordering verdict |
|---|---|---|
| runsSyncPhaseInTurn 16 | Identity check for keeper routing. | No products. Unchanged. |
| admitJoiningSessionInStep 22 | Admission hook and attempt advance, response builder, failure gate and post, prior waiter resolution, timeout and possible supersede (TA:2597–98,1950–72,7078–80,2027–35). Keeper consumes admission and clear drafts. | Keep bind and timeout arm ahead of flip. Needs fences S and J. |
| retireSessionInStep 36 | Ends old ticket, logs, may fail the joining waiter, cancel timeout, notify attempt and resume caller. Ends queues, lag and actions, queues close or falls back to detached close and returns clear drafts (TA:2551,2308–14,2438–65,2189–95,743–51). | Preserve old generation and enqueue order. Needs fence S. |
| noteJoinInputsConsumed 58 | Marks inputs consumed for the next flip. | No frame emitted. Unchanged. |
| hasJoinsAwaitingSync 68 | Boolean for keeper sync scheduling. | No products. Unchanged. |
| recordsInTurnSyncFolds 80 | Configuration for profiler selection. | No products. Unchanged. |
| noteInTurnSyncFold 82 | Fold measurement to counters. | Direct counter write remains in host order. Unchanged. |
| noteInTurnJoinSyncTick 86 | Tick increment to counters. | No wire effect. Unchanged. |
| runSyncPhaseInTurn 103 | Keeper result, drafts, event hint and failure gate, policy callbacks, profiling, logs, lag close, overflow, writer frames and drains (TA:4300–06,4327,5291–96,5752–58,5907–10,5938–39). Before writer enqueue at TA:5922 the host calls markFlipped and resolves the waiter (TA:5881–82), cancelling the timeout, calling endFlip and resuming the continuation (TA:743–51). | Enqueue must precede dispatch and exclude ended sessions. Needs fences J and L. |
| runSettlePhaseInTurn 119 | Settle refusal or result and drafts to keeper, failure log and shared sync callbacks, lag, profiling and writer on success. No joiners by default (TA:7472–80,7497–7502,5337–43). | Keep generation check before sync and include deferred work in settle. Needs fences J and L. |
| closeOutputs 133 | Closes gate read by writer and sync commit. | Keep immediate failure cut-off and recheck before deferred sends. Needs fence G. |
| keeperAttached 172 | Installs attachment read by later port calls. | No queued effect. Unchanged. |

The additional declared refusesStaleJoin (48) only reads attempt validity. No separate receive. Keep disconnect cleanup (1568–72) outside the sibling rule.

### PR B ordering controls

- **S, supersede.** Hold writer consumption. At TA:2440–73 unbind and enqueue the old generation's 4017 close (with any final denial) before admitting the replacement's flip. TA:1949–85 stages the new response and starts its waiter. It cannot send a second response. Verify a single new writer element ordered JoinResponse, firstSync, held events at TA:5910–34 before inbound dispatch. In the detached fallback check targeting and decision order only. Different connections have no network arrival order guarantee. Mutate by moving old enqueue past flip or sending from admission.
- **J, join.** Pin the original deadline at admission and compare the sole successful frame pair with and without a held answer. Reject an extra admission frame or early dispatch. P11 adds the timeout races.
- **L, lag.** Force a lag close in the same plan as state output. At TA:5900–5934 apply lag before enqueue. Hold the close task. The ended generation must get no new state frame while a live peer gets its update. Reverse end and enqueue as the mutant.
- **X, actions.** Hold a completion past synchronous key invalidation, then deliver it before cancellation finishes. Suppress the old answer even after marker eviction. Move invalidation to the asynchronous cleanup to turn this red.
- **G, failure.** Close the gate after staging and before drain. Reject any new send, including one from a deferred callback. Remove the delivery check as the mutant.

**Explicit sites and reverse direction.** TA:3613 must keep the own leave fence. Make takeMailbox a typed explicit entry. Its answer at A/AdapterMachine.swift:553 is just done. Consume the retirement before dropping the mark. For a nested explicit take keep the mark until delivery. Entry removals and join answers are already posts.

Freeze reads and requests from workers run after a hop. In-step clears return drafts, while ordinary recording submits from outside the borrow (TA:5523–24). Keep diagnostic refusal and posted land failures. A genuine nested keeper admission must take failure explicitly before any failure-sensitive gate, including pre-machine checks. Preserve Turn.takeMail (T/Turn.swift:35–47) and the final flow check even on the reverse path. A note after that watermark belongs to the next decision.

## Probes

Probes: none — rev 3 clarifies delivery sites and defines two red-first P7 cases for PR B. The existing runs measure receive suppression. The new witnesses are acceptance criteria for the implementation PRs.

Probes: none — PR C's revision rewords P12's count requirement to match what its tests pin (one effective actionsEnd per old session; the connection's later end returns 0). The P12 rows in PR C and their mutants are the evidence; no new probe files.

Probes: none — the round-2 revision rewords P6c's mark sentence to match the code (TA:2458 traces the retire's find-and-skip; the fallback removes the mark); PR C's P6c row is the evidence.

The following files include the temporary patches and raw marker lines. Probe file numbers are separate from the test scenario IDs.

- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P1-control.md`](probes/2026-12-16-1625-nested-entry-no-mail/P1-control.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P1-control.out) record 3,664 pending calls on pre-C-3 main 23aa08917, including 1,048 in the broadcast suite.
- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P2-skip.md`](probes/2026-12-16-1625-nested-entry-no-mail/P2-skip.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P2-skip.out) record 7,148 pending calls with both automatic checks and mailbox bookkeeping bypassed. All 1,510 Transport tests passed in each serial run with the same known issue (#363). The separate byte filter passed 10 tests. There were no failure lines to classify.
- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P3-wakes.md`](probes/2026-12-16-1625-nested-entry-no-mail/P3-wakes.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P3-wakes.out) show one target delivery in each of four held-wake runs. The edge budget stayed at two and the remainder budget stayed at zero with the flag set. The first environment-controlled attempt still took mail and failed the before-release checks. The recorded treatment uses an explicit file switch and reports its mode.
- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P4-after-C3.md`](probes/2026-12-16-1625-nested-entry-no-mail/P4-after-C3.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P4-after-C3.out) repeat the serial treatment on merged main 76f52f67d with a per-mailbox repeated-head check.

**Merged-main inventory.** The serial P4 rerun on 76f52f67d found 863 pending observations. By query, removal / join answer counts were freezeDeferSync 522 / 4, inboundQueueEnd 119 / 4, actionsEnd 105 / 0, lagEnd 105 / 0, lagStart 2 / 0 and lagCommit 2 / 0. No sampled question reads the stored join answer. Its decision can still move relative to a deadline (P11). Removal can still race action cleanup (P12). The controls below distinguish changed effects from a changed synchronous answer.

### Historical comparison before #1648

**The #1291-only attribution was wrong.** The older 2,232 observations lack case and test labels. Their exact attribution cannot be recovered from suite proximity in a parallel run. The new serial control found just 13 in #1291. The following counts group by last suite start. The first five are the largest in both runs. Columns I, R, T and J are insertion, removal, takeover and join answer at the queue head in the skip run. Lag and inbound are queries here, not mail variants.

| Suite | Control | Skip | I | R | T | J | Skip verdict |
|---|---:|---:|---:|---:|---:|---:|---|
| SyncTablesByteIdentityTests | 1,048 | 1,800 | 1,504 | 296 | 0 | 0 | pass |
| PerPlayerSyncTablesScenarioTests | 564 | 1,206 | 990 | 36 | 180 | 0 | pass |
| SyncOutputVerifierTests | 162 | 336 | 336 | 0 | 0 | 0 | pass |
| SyncOutputGoldenTests | 96 | 288 | 288 | 0 | 0 | 0 | pass |
| TransportAdapterDebugFreezeTests | 125 | 246 | 238 | 4 | 4 | 0 | pass |
| RegistrationLaneDeadlineTests | 13 | 26 | 26 | 0 | 0 | 0 | pass |
| All suites | 3,664 | 7,148 | 6,277 | 453 | 410 | 8 | pass with #363 |

**Why the count rises.** A control inboundQueueEnd can consume entryInserted. Skipping leaves it visible to freezeDeferSync, lagStart and lagCommit until an own take. Likewise lagEnd and actionsEnd follow inboundQueueEnd during supersede. Each query contributes a sample. By query the change is exactly +2 inboundQueueEnd (3,212 → 3,214), +2,898 freezeDeferSync (448 → 3,346), +184 lagStart, +188 lagCommit, +108 lagEnd, +108 actionsEnd and −4 takeJoinAnswer, totaling +3,484. No takeJoinAnswer ran with a pending head inside the sampled outer step under skip. Its triggering mail waits instead. Scheduling can vary across runs. These are exposures, never a count of extra posts.

All pending inbound endings returned zero drops. Freeze returned both decisions under both policies. Tracking started, lag commits returned committed and action cleanup included one pending error at takeover. Together with the byte and retirement assertions this supports the table's provisional no-extra-take choices. It does not establish equality of all answers. The byte suite compares configurations within a run. These runs isolate receive suppression and retain the existing local retirement guard. They do not exercise the proposed general deferred flush.

### After #1648

**C-3.** #1648 removes registration, insertion notices and the distinct takeover kind. A kick now posts removed, exposed as entryRemoved (TA:1425 on merged main). Never subtract a fixed number of takeover samples or assume each becomes one new removal. The same letter can be seen at multiple queries. P4 observed 863 pending calls (855 removal and eight join-answer heads) in 1,459 passing tests with #363. Of these, 310 saw the same head sequence as the previous observation on that mailbox, including all 105 lagEnd and all 105 actionsEnd calls. This directly demonstrates repeated exposure. The test population also changed.

**Before implementation is ready**, repeat the serial suite with the full rule, run the implicit-order sweep with a legal 100 ms delay at owed task start and after each hold across Transport and NIO in parallel and serial, then run under load on the dedicated load runner. The delay and loaded runs are owed. Compare frame bytes across revisions, close counts, late answers and retirement generations. Stop on changed bytes or stale decisions. For a test that relied on incidental delivery, wait on the actual completion and retain its business assertion. A stale answer requires an explicit fence and a new control, with added receive and replay cost.

## Replay boundary and #612 handoff

PR B refuses nested mailbox recording and replay. Own-only traces retain their existing format. The remainder of this section sketches v2 for #612 when the first production recorder lands.

Today T/TurnActor.swift:241–251 takes mail at a live wake without advancing the boundary. T/TurnCore.swift:637–659 rejects unserved before keys at dispatch. In RP3, a live B wake changes B before A asks B a question. Without that wake in replay, the staged mail can land on the question. Skipping it there loses the change and taking it there recreates the nested receive.

Use a versioned v2 envelope per core. Record every boundary, even with no mail, with ordinal, own or nested kind, source (including edge and remainder), explicit-take bit, logical time and ordered takes. Preserve inside keys and per-take time. Record the boundary's place in domain order so replay can distinguish a wake before A starts from one after A returns. A nested call cannot synthesize an own wake inside A.

* Live own wakes that take mail call entryBoundary() at T/TurnActor.swift:157 after the take and before returning, even without another input. Reserve the wake's ordinal before draining products so a flush-generated dispatch cannot steal it. Split the take from product dispatch for this purpose, preserving products before the next mail. Empty diagnostic wakes remain invisible. A before key always belongs to an own boundary. Encode deliberate nested receives as explicit takes within their nested boundary.
* Replay drives recorded own wakes in order at safe points, including trailing wakes at finish. Ignore physical wakes. Check source, kind, ordinal and explicit mode before mutation or staged consumption. Refuse mismatches in either direction, missing or extra entries, unconsumed keys and impossible inside positions via the divergence hook. Never repair a mismatch by moving mail to the next question.
* Compare outputs and ordered batches without repeating external writes. Feed recorded callback inputs once, including sends generated by a flush. Preserve time across wake products. The current replay driver can invoke flush, so isolate comparison from live ports.
* Refuse v1 and unversioned mailbox recordings before installing them. They cannot distinguish the two histories. Regenerate fixtures from live runs. Keep unrelated land replay formats unchanged. The earlier census found no production mailbox recorder and no turn core on the replayed keeper.

| Existing coverage in Tests/SwiftStateTurnsTests | Migration |
|---|---|
| MailReplayTests.trailingMail, wakeMailWithASend, wakeProductsReadTheWakesNow | Assert separate wake ordinals, trailing delivery and the original clock and send order. |
| wakeNowAcrossALaterStagedMail, wakeNowInAPreviousSegment, mixedWake | Record and drive wake positions explicitly. Keep product timestamps. |
| takeInInput, takeInFollowUp, takeInAnswer, mailBetweenReleases | Convert fixture builder to v2 and preserve inside order and entry kind. |
| divergences, replayWakeTakesNothing, staleDeadlineLeavesPendingMail, staleTimerLeavesPendingMail | Add kind reversals and legacy refusal. Physical replay wakes and stale arrivals still contribute no boundary. |
| MailCreditTests.creditedMailReplays and MailboxCloseCheckTests.replayStartsNoRemainderWake | Use the same envelope for credits and keep physical wake suppression. |

## Premises other PRs relied on

| Premise | Under b |
|---|---|
| #1623 Q3, M11 | False for in-step supersede. The first query no longer consumes the pending removal. Keep unbind first for ordinary entries and explicit receives. |
| #1623 M13 | Still true. Disconnect detaches in its own act, so its first query can still take the notice. |
| #1648 and #1634 M1/T3b | C-3 deleted entryReadBinds, the registration fence, insertion marks and the old registration scenarios. A held removal could change that old answer. No registration take or listed-mark test remains. Keep newer binding protection by entry generation. |
| #1632 F1 | Keep actionsEnd after unbind on disconnect and supersede. The immediate nested retirement rationale becomes moot, while action invalidation must still precede a late answer. |
| leaveForJoinAnswer | Still an explicit own receive after await. A nested receive alone cannot establish flush completion. |

## Red-first tests

Run each mutation separately, restore the original and require the matched control to pass. Use holds and traces, never a delay. P numbers here identify test scenarios.

| Row | Interleaving and observable control | Mutation that must turn it red |
|---|---|---|
| P1 | In one checked domain, clean query and dirty send from A to pending B, then C. Include mail-less A and a barrier. Trace no sibling mail until borrow exit. Outside A, B takes first. Same-core flush asks in place. | Bypass the beginEntry guard, then separately the segment-loop guard. Also omit the clean-step marker. |
| P2 / Q2 | Hold an edge and then a remainder in separate runs. Compare budget, checking, wake flag and one delivery against no nested call. Count onBeforeCloseCheckForTesting calls between entry and return. Expect zero even for dirty B and a positive count on an own dirty control. Repeat with a credit. Observe after release without another send. | Reset the budget, run the skip epilogue hook or clear the pending flag, one change per run. |
| P3 | Inject failure during B before A's final check, then into a nested keeper before admission. Both must refuse. No-note and post-watermark controls allow the current commit. | Suppress Turn.takeMail or remove the reverse explicit gate. |
| P4 (#612) | Record a wake before a nested question, a wake after it and an own question. Replay without physical wakes, including a trailing wake. Compare answer, time, outputs and ordinals. | Omit the wake boundary or consume its mail at the nested question. |
| P5 | Hold H2's removal append and observe no handleMail or retirement inside the kick. Compare no removal. Require one clear and 4018 after receipt. Keep supersedeRacedByAPendingRemoval at 4017 and removalPendingInTheDetachGap at one end. | Apply the revised M10, paired M11 and independent M13 below. |
| P6a generation | Hold g1 removal, disconnect s1, bind g2 on s2, release g1. As in KeeperOnlyLeaveRetireTests.swift:284–303, s2 survives with or without that notice. | Drop the generation match at TA:2397. |
| P6b stale action | Seed awaiting x on s1 and hold its answer across disconnect. Immediately after TA:1572 require x absent from both indexes. Evict the end marker, release the answer and require no frame for x. A fresh s2 action succeeds. | Retain x across invalidation. The intermediate snapshot must fail even if later cleanup hides it. |
| P6c own mark | Force an owed join-answer leave at TA:3601–14. Hold the accepted notice's wake through the explicit take. Record that the notice's retirement finds the mark and skips without removing it (TA:2382), and that the fallback after delivery (3614) then removes it. With no notice only fallback removes it. | Discard the mark before the take. The successful removal disappears even if wire output agrees. |
| P7 | Clean and dirty A, two B batches with the second invalidating the first key, then callback, send, reply, effect and wake. Compare outside A and force one-batch drain turns. Check A first, B FIFO, cancellation and eventual bounded handoff. | Flush B inline, let fresh work pass queued B, reverse batches or bypass the drain limit. |
| P7a capped release | Set maxReleasesPerBatch to 1. During A, have B queue two inputs for a free key. After the first release, trace actual continuation creation at the launch site. Require zero jobs created inside A, exactly one after A's products and one remaining input processed by that job. A single input needs no job. | Launch inline at the cap. Counting only when the job runs misses the early creation. |
| P7b withdrawn caller | Adapt Tests/SwiftStateTurnsTests/OrderedChecksTests.swift:273–81. Park a guarded sendAndWait behind a hold, withdraw its token upstream and verify it stays queued. Release the key in B's nested segment while A owes a reply. Trace the resume site. Require zero resumes inside A, then A's replies followed by exactly one withdrawn refusal and no guarded input step. Keep the token live for the success control. | Resume inline in refuse. Observe publication order independently of when the callers run. |
| P8 | Compare isolated and shared clean entries, mailbox and mail-less members, including a different domain. | Share a context across unrelated domains. |
| P9 | Fill the notice sink, take and trace recovery after commit exactly once. Compile lint fixtures with an indirect effectful port and a pure getter. | Restore inline recovery or route it through a helper the lint misses. |
| P10 (#612) | Enumerate admission, query, barrier, completion, cancellation, timer, deadline, gate, edge and remainder boundaries. Flip each recorded kind and reject before state changes. Check legacy and missing entries too. | Omit a boundary class or skip comparison on empty takes. |

### Two client-visible ordering tests

**P11, pending join decision.** In P4 the eight joinAnswered samples split as follows. The last serial test start identifies the scenario. These counts measure exposure, not a trace of the client's deadline.

| Test | freezeDeferSync | inboundQueueEnd |
|---|---:|---:|
| JoinEndChainTests.everyEndSettlesTheMappingHold (r18) | 1 | 0 |
| JoinEndChainTests.duringTheMapSettlesTheHoldOnce (X2) | 1 | 0 |
| AdapterTestHarnessTests.twoJoinsBegunTogether | 1 | 1 |
| TransportAdapterJoinFlipTests.ticklessLeftoversFlip | 1 | 3 |

Today the receive stores the answer and emits the decision during the keeper step (A/AdapterMachine.swift:578–584). Under b, the adapter's next own take does both. The client contract stays the same. A successful flip enqueues one JoinResponse, then firstSync, then held events in one element (TA:5910–5934). Delaying the caller's answer grants no new budget. Keep the original absolute deadline and current ticket (TA:2020–2036).

Hold the answer wake after posting and trace the decision relative to keeper borrow exit at both query sites. Keep unrelated own entries gated. Require no decision in the borrow and exactly one at the released own take. Capture the timeout before the flip. In one order commit the flip first and deliver the stale timeout, requiring one success pair. In the other let timeout win on a still-joining ticket before the flip, requiring denial and close without a late success pair. Compare to the no-hold trace. Restore implicit receive to fail the intermediate trace, then reset the deadline on receipt to fail the timeout order.

**P11 controlled deadline (PR C).** TA:2057–59 captures only the ticket. Hand-firing that closure cannot distinguish a reset in the outcome. At TA:2022–35 inject now and cancellable sleep-until on the same controlled clock. Register the effective absolute due instant synchronously at arm time, including any cap or override. Record (ticket, unique arm ID, due instant) and cancellations. A replacement arm gets a new ID even for the same ticket. Starting a live sleeper after due fires immediately. Deliver through the actual membership chain and ticket check (TA:2043–66,2160–62).

Use a routed join, gate the flip before admission and hold unrelated takes. Arm at tick 10 for 20. Release the answer at 16 while still joining. Require one unchanged arm and no cancellation through receipt. Advance to 20, await the timeout act, then release flip at 21. Require denial and close without a success pair. A flip at 19 cancels the arm and wins. Rearming the same ticket for 26 on receipt must fail both the trace and the timeout-first outcome.

**P12 action observations.** Use the existing held action-response seam with an awaiting action x. At each checkpoint record the sorted IDs and count from the old session index and the matching action records, the actionsEnd return count, close codes and emitted answer IDs. Hold delivery of the removal separately from the action. In PR C add a DEBUG synchronous recorder immediately after TA:2448. Retain the returned count and read both indexes through TA:4639–41 after the answer borrow ends and before close enqueue or fallback. Append immutable snapshots with session, cause and invocation ordinal. Require exactly one effective actionsEnd per old session (the server's end); the connection's later end returns 0 and changes nothing. Inject a second invocation returning zero to prove that final emptiness alone misses it. Record wire events outside the borrow with delivery held.

| Case | Before retirement delivery | Immediately after cleanup | After delivery and late answer release |
|---|---|---|---|
| Host removal, keeperRemovalDropsHeldActionAnswer | With removal held, [x], 1 | Inside retirement, actionsEnd returns 1, then [], 0 | [], 0, single 4018 and no answer for x |
| Supersede, serverEndTakeover | [x], 1 before kick. Hold the removal through the kick. | Kick's actionsEnd returns 1, then [], 0 while removal remains pending | [], 0, single 4017, no 4018 and no answer for x |

P4's 105 actionsEnd observations with a pending removal include one count of one. Test both orders with marker eviction and an unaffected replacement action. Mutate by retaining x until delivery, skipping cleanup entirely or allowing a second retirement. The intermediate snapshots catch delayed cleanup even when the final state agrees. Reverse the hold to allow a completed reply before the end. For teardown alone (#1630, #1644), a pending reply may arrive or be lost. Close answers the client if the reply did not arrive.

## Pull requests

Each head must be safe to release separately. Start only with #1648 on main.

1. **PR A — ports.** Replace A/AdapterMachine.swift:571 with an output before retirement or answer delivery. In the flush, recover the corresponding sink if still overflowed (K/KeeperEntryNotices.swift:90–97). Emit recovery on a live key for both mail kinds without filtering it through teardown or the output gate. Report recovery once. Keep the overflow transition and .overflowed report inline at TA:1428–31. P9's recording reporter must observe the keeper borrow on overflow and no adapter write borrow on .recovered. PR A alone still permits an outer keeper borrow during recovery. PR B must eliminate that overlap. Compare a non-full mailbox and reject duplicate reports. Lint reachable machine helpers, aliases and extensions against effectful port calls, allowing explicit pure reads. Land P9 before changing any receive semantics.
2. **PR B — receive and delivery together.** Add checked domain binding, explicit receives, skip both automatic checks and the epilogue, and replace inline product delivery with the bounded FIFO in the same change. Keep the local retirement guard. Include P1–P3, P7–P8, S/J/L/X/G, the refusal, settle, unbound and replay controls below, and the performance gate. No intermediate release may take explicitly while delivering inline.
3. **PR C — retirement.** Delete the seven wrapper depth pairs in A/TransportAdapter+LandKeeperTransport.swift, keeperStepDepth, deferredRetires, runDeferredRetires, the branch at TA:2388 and DEBUG assert at TA:5523. Retain the ports, closing, generation and own-leave checks. Once the domain count covers retirement, delete idle waiters and the count and wait at TA:2343–60, A/AdapterTestPort.swift:101–107 and the constructor arguments, field, idle check and wait in Tests/SwiftStateTreeTestSupport/FixtureSettle.swift:35,42,60–62,114. Land P5, post-C-3 P6, P11, P12 and the revised mutant kit together.

The v2 envelope and P4/P10 replay scenarios belong to #612. Keep PR B's refusal until the complete migration is available.

### PR B release gates

**Recording refusal.** For a mailbox core with recording or replay enabled, refuse a nested boundary before consuming mail, changing an ordinal, executing a query or publishing any partial trace. Mark the entire recording invalid or report replay divergence. Exercise empty and pending nested calls in both modes, including explicit receives. Assert zero state changes, no installed partial result and an unchanged own-only round trip. Remove each mode check independently. In-step Turn.takeMail on an admitted own step remains unconditional.

**Outer refusal.** Have B commit one output and one reply during A. Inject failure before A's final check and require refusal. Log zero B deliveries during A, then exactly one output followed by exactly one reply after borrow exit, and no stranded batch. Compare a successful A. Discard B's batch on A's settle to turn the refusal case red.

**Settle.** Extend Tests/SwiftStateTreeTestSupport/FixtureSettle.swift:31–63,106–130 with a domain wait and deferred-batch count in both final inFlight reads. Count queued, currently delivering and continuation-owned batches without a zero gap. Recheck the domain work generation across the final pass so a drain that launched other work forces another pass. Hold the last batch after dequeue while both cores look idle. A bounded settle must name deferred work, never return settled. Release, await its downstream send and require a quiet pass. Mutate by omitting the final count and inject a batch after the initial wait.

**Unbound member.** Bind during member initialization and verify identity and executor before entry. A missing binding at a sibling crossing triggers a debug assertion and a release refusal before any take or mutation. Exercise the precondition predicate through a non-trapping diagnostic seam with an unbound test member. Assert refusal, empty trace and unchanged pending head. Bind the same fixture for the successful control. Mutate by silently using standalone mode.

**Performance.** Use the small A/B tier on the measurement host. Compare release builds of PR A and PR B with identical inputs and optimization, warm up, then alternate seven paired runs of equal step counts. Measure retired instructions per completed keeper step separately for clean answers and dirty output steps. Require the median paired increase in each to be at most 3% and zero allocations per stack push, including first use after binding. Preallocate stack storage at binding. Check the allocation counter with an allocating control. Block PR B on either regression. These are proposed gates, not measurements.

### PR C mutant kit

- **M10 entry.** Hold a pending removal in H2 through the kick. Record handleMail calls between entry and exit of the keeper borrow. Require zero inside and one for that notice on the next own take. Restore only the entry take with delivery still deferred. The in-kick count must fail even though final retirement agrees.
- **M10 dirty loop.** First run an own entry leaving a positive mail budget. Post and hold an edge, verify pending mail and budget, then ask an output-producing nested query. Require a dirty loop iteration and zero handleMail calls inside A, then one receipt after release. Restore only T/TurnActor.swift:1013–14's take. Keep entry suppression and deferred delivery intact.
- **M10 delivery.** With both receives suppressed the kick produces no retirement batch. Use the output-producing question and require zero callbacks in A and exactly one after exit. Restore immediate delivery alone.
- **M11 paired control.** Use supersedeRacedByAPendingRemoval in RoutedJoinSupersededTests.swift:1967–85. Hold the same player's old-generation removal and release it at replacement admission. H2's other player cannot exercise this match. Restore receipt and inline delivery in both arms after the depth guard is gone. Record matching retirements immediately before TA:2401 and intercept before clear or reentry. Correct unbind first gives zero matches and one 4017, as does no removal. Move the query before unbind and require the witness to catch a match. Counting retireSessions calls cannot distinguish the arms.
- **M13.** Reverse disconnect unbind alone. D3 must still catch it on an own take. Label the row M13. Keep the old kit tied to the pre-removal revision.
