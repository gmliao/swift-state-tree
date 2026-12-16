# Nested entries take no mail by default (#1625)

Status: open · rev 0 · 2026-12-16. Design and serial probe results. Implementation and stress checks remain open.

## Problem and decision

In #1623's H2 case the keeper was kicking a session. While the keeper still held its machine for writing, the kick called the adapter synchronously. The adapter unbound the old session and called `endInboundQueue` before `lagEnd` (`Sources/SwiftStateTreeTransport/TransportAdapter.swift:2897–2903`). Asking for the dropped count also processed a pending `.entryRemoved`. Its retire output reached the adapter's flush, which sent a stream clear back into the borrowed keeper. The keeper refused reentry and the land shut down. The unrelated removal had acquired a way to run effects inside another machine's decision.

The local repair tracks keeper depth in seven adapter wrappers and postpones retires. That protects one output. A new output or a caller that misses the wrappers can recreate the same failure.

The [maintainer chose option b](https://github.com/gmliao/swift-state-tree/issues/1625#issuecomment-7772826544). When A is inside a machine step, a synchronous entry into sibling B in the same turn domain runs the requested operation and returns its answer immediately. By default it leaves B's mail for B's next own entry, including an edge or remainder wake. This applies throughout the nested entry, including its segment loop and epilogue. A skipped receive leaves the check, budget and remainder flag untouched.

Even the requested operation can produce effects. After A commits, flush A first, then deferred batches in encounter order, preserving FIFO within each core and bounding recursive drains. Machine code must make no effectful port calls. The recovery call in `Sources/SwiftStateTreeTransport/AdapterMachine.swift:604` must move to the flush or become a pure read.

The price is that B can answer before a previously accepted notice changes its state. A caller that requires that change must ask explicitly, as with `query(.takeMailbox)`. Taking mail does not grant permission to flush inside A. The in-step `Turn.takeMail` remains unconditional so a keeper failure visible at the final check can still stop the commit.

The decision cites 2,232 nested `lagQuery` calls that found mail pending. That count measures exposure, not how many answers would change. The same investigation observed no nested keeper entries and found no production core recording mail. RP3 nevertheless showed how replay could attach an own wake's mail to a later nested call. The decision gives the wake its own ordinal and requires recorded and replayed entry kinds to agree.

## Execution order

Line references below use 23aa08917. T is Sources/SwiftStateTurns, K is Sources/SwiftStateTree/Runtime, A is Sources/SwiftStateTreeTransport and TA is A/TransportAdapter.swift. The steps describe the proposed changes at today's sites.

1. The keeper enters a write step (T/TurnCore.swift:676–689). Push its identity on the shared domain's synchronous stack. Include clean answers, mail, barrier and mail-less steps. Keep the marker for the borrow only. Preserve self-send queuing, self-query refusal and the between-step same-core query. A standalone flush has no active machine step.
2. K/KeeperMachine.swift:2259 calls A/TransportAdapter+LandKeeperTransport.swift:36–43. TA:3018–3032 and 2896–2903 unbind the old ticket and end inbound work. TA:719–720 calls lagQuery at TA:5154–5157. B sees another active core in its domain.
3. Latch nested mode through B's entire entry. At T/TurnActor.swift:121–146 bypass the budget reset and automatic take at 265–283. At 1013–14 skip live and staged checks, and at 1079–1102 skip the entire close and remainder block, hooks included. No peek, check ownership change, budget write or wake scheduling. Reset entry time normally. Explicit takes use a real receive span with its matching close.
4. B runs stepAnswer (T/TurnCore.swift:744–752), removes the queue and returns the count (A/AdapterMachine.swift:576–581). Keep synchronous state transitions. At T/TurnActor.swift:1009,1113–1154 detach products into a domain FIFO. Hold outputs, replies, waiter releases, effect launches, cancellation and wake requests. Stop before dependent queued work that requires those products. Even a clean outer answer needs a drain point.
5. A finishes its failure take and final check, commits or refuses, and releases its borrow. After A's own products, drain B's batches in encounter order before the next ordinary step. An outer refusal still owes already committed B products. A→B→C uses one outer drain. Preserve each batch's output-before-reply order and each core's FIFO. Append callback-generated batches to the tail, including fresh B work from A's flush. Use an iterative drain with a finite batch limit and one continuation for excess, fencing later work from overtaking the backlog. Never retain an inout borrow across the drain.
6. A post owns an edge on empty outside checking (T/TurnMailbox.swift:87–95), otherwise the checking span closes at 173–192 or a remainder is already owed. Under job progress, B's own job (T/TurnActor.swift:174–178,205–207,237–251) takes to the watermark at 290–309. Only a remainder job clears its flag. An earlier eligible own entry or explicit take may win. The wake then finds no duplicate. A removal finally emits retirement at A/AdapterMachine.swift:608 and A/TransportAdapter+TurnActor.swift:52. The clear at TA:6074 can now reach K/KeeperOwner.swift:744–747 outside A's borrow.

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

## Which calls need a take?

Keep the decision and state update synchronous at each of these TA sites. “No” means no additional take of earlier unrelated mail. A pending query is one observation of a nonempty queue, not one unique letter. A skip can expose the same head several times.

| Site on main | Needs fresh mail? | Evidence and action |
|---|---|---|
| B1 endInboundQueue 2429, 2900, 5735, 5776, 6490 → 719 | No | P1 and P2. End the old queue now and return the drop count before installing the next drain. |
| B2 lagEnd 2901 | No | End by session in the same segment. A delayed end could hit the next binding. |
| B3 freezeDeferSync 4865 → 8042 | No | P1 and P2. Freeze state determines the mark and immediate skip. Entry notices do not set the freeze generation. |
| B4 freezeIsCurrent 8232 → 8047 | No | Compare settle generation synchronously. A typed borrow would suffice. |
| B5 recipient filter 4909 | No | Already borrows pending lag. |
| B6 classification 5270 | No | Already borrows tracking and policy. |
| B7 timer and grace 1065 | No | Borrow policy as today. |
| B8 stream detail 5898 | No | Borrow plan detail as today. |
| B9 lagStart 6420 → 5347 | No | Start tracking before any ACK can overtake the first sequence. |
| B10 lagTimerStart 5360 | No | Keep the input paired with start and defer timer launch. |
| B11 lagCommit 6467 → 5663 | No | Apply the plan now for counters, tracking and close decisions. |
| B12 lagClose 5685 | No | Preserve the single winner before closing. |
| B13 inboundDrainStart 6491 | No | Install frames before another arrival, defer dispatch. |
| #1632 actionsEnd 2903 | No | End the old session's action state after unbinding. Keep the disconnect counterpart at 1640. |
| takeJoinAnswer 3802–06 | No second take | A/AdapterMachine.swift:572 consumes the identity already stored by the triggering mail. The decision runs in the same core's flush. |

The twelve outer operations in A/TransportAdapter+LandKeeperTransport.swift group into admission, retirement, marking a joining session, checking waiting joins, sync and settle (22–128), attachment check, profiler check, binding, two profiling writes and gate closure (16–17, 80–87, 133–134, 172–173). They add no receive beyond the table. Return admission, retirement drafts and sync decisions immediately. Keep direct gate closure synchronous. Distinguish a host applying a committed decision from a machine calling an effectful port.

**Explicit sites and reverse direction.** TA:4182 must keep the own leave fence. Make takeMailbox a typed explicit entry, since its current answer at A/AdapterMachine.swift:580 is just done. Its own resume must consume the retirement before dropping the mark. For a nested explicit take keep the mark until the deferred flush. TA:1940 uses fresh retirement marks at registration check after an actor hop. Keep it own-only or take explicitly if nested until #1648 removes it. Registration bind, disconnect detach and the old join-end renewal are actor work outside the sibling borrow. The keeper entry notices and join answers are already posts.

Freeze reads and requests from workers run after a hop. In-step clears return drafts, while ordinary recording submits from outside the borrow (TA:6074–75). Keep diagnostic refusal and posted land failures. A genuine nested keeper admission must take failure explicitly before any failure-sensitive gate, including pre-machine checks. Preserve Turn.takeMail (T/Turn.swift:35–47) and the final flow check even on the reverse path. A note after that watermark belongs to the next decision.

## Probes

The following files include the temporary patches and raw marker lines. Probe file numbers are separate from the test scenario IDs.

- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P1-control.md`](probes/2026-12-16-1625-nested-entry-no-mail/P1-control.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P1-control.out) record 3,664 pending calls on main, including 1,048 in the broadcast suite.
- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P2-skip.md`](probes/2026-12-16-1625-nested-entry-no-mail/P2-skip.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P2-skip.out) record 7,148 pending calls with both automatic checks and mailbox bookkeeping bypassed. All 1,510 Transport tests passed in each serial run with the same known issue (#363). The separate byte filter passed 10 tests. There were no failure lines to classify.
- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P3-wakes.md`](probes/2026-12-16-1625-nested-entry-no-mail/P3-wakes.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P3-wakes.out) show one target delivery in each of four held-wake runs. The edge budget stayed at two and the remainder budget stayed at zero with the flag set. The first environment-controlled attempt still took mail and failed the before-release checks. The recorded treatment uses an explicit file switch and reports its mode.
- [`Notes/plans/probes/2026-12-16-1625-nested-entry-no-mail/P4-after-C3.md`](probes/2026-12-16-1625-nested-entry-no-mail/P4-after-C3.md) and [output](probes/2026-12-16-1625-nested-entry-no-mail/P4-after-C3.out) repeat the serial treatment on 88dca13fa with a per-mailbox repeated-head check.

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

**C-3.** #1648 removes registration, insertion notices and the distinct takeover kind. A kick now posts removed, exposed as entryRemoved (TA:1425 on that head). Never subtract a fixed number of takeover samples or assume each becomes one new removal. The same letter can be seen at multiple queries. P4 observed 863 pending calls (855 removal and eight join-answer heads) in 1,451 passing tests with #363. Of these, 310 saw the same head sequence as the previous observation on that mailbox, including all 105 lagEnd and all 105 actionsEnd calls. This directly demonstrates repeated exposure. The test population also changed.

**Before implementation is ready**, repeat the serial suite with the full rule, run the implicit-order sweep with a legal 100 ms delay at owed task start and after each hold across Transport and NIO in parallel and serial, then run under load on the dedicated load runner. The delay and loaded runs are owed. Compare frame bytes across revisions, close counts, late answers and retirement generations. Stop on changed bytes or stale decisions. For a test that relied on incidental delivery, wait on the actual completion and retain its business assertion. A stale answer requires an explicit fence and a new control, with added receive and replay cost.

## Replay contract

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
| #1634 M1 | An in-step endInboundQueue no longer advances a pending listed mark before binding. Remove that timing premise from the relist proof. |
| #1634 T3b | The parked notice outside the mailbox still arrives after binding. Keep MR5's newer-generation guard and check T8 at deferred delivery. |
| #1632 F1 | Keep actionsEnd after unbind on disconnect and supersede. The immediate nested retirement rationale becomes moot, while action invalidation must still precede a late answer. |
| leaveForJoinAnswer | Still an explicit own receive after await. A nested receive alone cannot establish flush completion. |

## Red-first tests

Run each mutation separately, restore the original and require the matched control to pass. Use holds and traces, never a delay. P numbers here identify test scenarios.

| Row | Interleaving and observable control | Mutation that must turn it red |
|---|---|---|
| P1 | In one checked domain, clean query and dirty send from A to pending B, then C. Include mail-less A and a barrier. Trace no sibling mail until borrow exit. Outside A, B takes first. Same-core flush asks in place. | Bypass the beginEntry guard, then separately the segment-loop guard. Also omit the clean-step marker. |
| P2 / Q2 | Hold an edge and then a remainder in separate runs. Compare budget, checking, wake flag and one delivery against no nested call. Repeat with a credit. Observe after release without another send. | Reset the budget, run the skip epilogue hook or clear the pending flag, one change per run. |
| P3 | Inject failure during B before A's final check, then into a nested keeper before admission. Both must refuse. No-note and post-watermark controls allow the current commit. | Suppress Turn.takeMail or remove the reverse explicit gate. |
| P4 | Record a wake before a nested question, a wake after it and an own question. Replay without physical wakes, including a trailing wake. Compare answer, time, outputs and ordinals. | Omit the wake boundary or consume its mail at the nested question. |
| P5 | Hold H2's removal append and observe no retirement inside the kick. Compare no removal. Require one clear and 4018 after receipt. Keep supersedeRacedByAPendingRemoval at 4017 and removalPendingInTheDetachGap at one end. | Apply the revised M10, paired M11 and independent M13 below. |
| P6 | Compare pending listed at bind, parked T3b and absent notice. Check MR5, T8, action invalidation and own-leave mark consumption. | Drop the generation check, retain a stale action or discard the mark before retirement. |
| P7 | Clean and dirty A, two B batches with the second invalidating the first key, then callback, send, reply, effect and wake. Compare outside A and force one-batch drain turns. Check A first, B FIFO, cancellation and eventual bounded handoff. | Flush B inline, let fresh work pass queued B, reverse batches or bypass the drain limit. |
| P8 | Compare isolated and shared clean entries, mailbox and mail-less members, including a different domain. | Share a context across unrelated domains. |
| P9 | Fill the notice sink, take and trace recovery after commit exactly once. Compile lint fixtures with an indirect effectful port and a pure getter. | Restore inline recovery or route it through a helper the lint misses. |
| P10 | Enumerate admission, query, barrier, completion, cancellation, timer, deadline, gate, edge and remainder boundaries. Flip each recorded kind and reject before state changes. Check legacy and missing entries too. | Omit a boundary class or skip comparison on empty takes. |

### Two client-visible ordering tests

**P11, pending join decision.** In P4 the eight joinAnswered samples split as follows. The last serial test start identifies the scenario. These counts measure exposure, not a trace of the client's deadline.

| Test | freezeDeferSync | inboundQueueEnd |
|---|---:|---:|
| JoinEndChainTests.everyEndSettlesTheMappingHold (r18) | 1 | 0 |
| JoinEndChainTests.duringTheMapSettlesTheHoldOnce (X2) | 1 | 0 |
| AdapterTestHarnessTests.twoJoinsBegunTogether | 1 | 1 |
| TransportAdapterJoinFlipTests.ticklessLeftoversFlip | 1 | 3 |

Today the receive stores the answer and emits the decision during the keeper step (A/AdapterMachine.swift:620–625). Under b, the adapter's next own take does both. The client contract stays the same. A successful flip enqueues one JoinResponse, then firstSync, then held events in one element (TA on 88dca13fa:5814–5826). Delaying the caller's answer grants no new budget. Keep the original absolute deadline and current ticket (1995–2005, 2027–2037).

Hold the answer wake after posting and trace the decision relative to keeper borrow exit at both query sites. Keep unrelated own entries gated. Require no decision in the borrow and exactly one at the released own take. Capture the timeout before the flip. In one order commit the flip first and deliver the stale timeout, requiring one success pair. In the other let timeout win on a still-joining ticket before the flip, requiring denial and close without a late success pair. Compare to the no-hold trace. Restore implicit receive to fail the intermediate trace, then reset the deadline on receipt to fail the timeout order.

**P12, removal versus pending action.** P4 saw entryRemoved at all 105 actionsEnd calls, including serverEndTakeover in TransportAdapterActionJobTests (one pending action cancelled). That takeover already unbound the old ticket and owns 4017. A later removal must never add 4018. For a true host removal use keeperRemovalDropsHeldActionAnswer in KeeperOnlyLeaveRetireTests. Hold the action response, let the retirement invalidate its ticket and observe one 4018, then release the response after marker eviction. No stale answer may reach a replacement. In the reverse order allow an already delivered answer before close. Mutate by retaining the old action across actionsEnd or ignoring its ticket, and separately retire a superseded generation twice. Check both close codes and frame order. Land teardown is a separate control under #1630 and #1644. A pending reply may arrive or be lost. The close answers the client if the reply did not arrive. Do not require delivery or forbid an earlier valid reply.

## Pull requests

1. **Core receive rule.** Replace unconditional entry and segment receives with a checked domain scope and explicit API. Delete the assumption that any query is a fence. Keep the adapter workaround. Land P1–3 and P8. Until v2 lands, reject recording or replay of a nested mailbox trace before it can silently diverge.
2. **Products.** Remove inline nested delivery and recursive draining. Implement the ordered queue and bounded continuation, with P7 and an intermediate H2 trace. Keep the local guard until the machine port audit lands.
3. **Record.** Remove wake folding into the next dispatch, the temporary trace restriction and legacy mailbox reader. Land v2, P4, P10 and the fixture migrations together.
4. **Ports.** Replace the direct recovery call at A/AdapterMachine.swift:604 with a recovery output before retirement. K/KeeperEntryNotices.swift:130–137 changes generation and reports overflow recovery. Recheck overflow at delivery and reject a stale sink generation. Lint machine bodies and reachable helpers with explicit pure reads allowed, including aliases and extensions. Keep effectful calls in the host flush. Land P9.
5. **Retirement.** Delete all seven depth increments and decrements, keeperStepDepth, deferredRetires, runDeferredRetires, the branch at TA:2846 and the DEBUG assert at TA:6074. Retain generation, own-leave and closing checks. Replace the assertion with a domain borrow check at the clear boundary. Land P5–6 and P11–12 and update the kit.

M10 used to disable the local queue. Split it into automatic receive restored (entry and dirty-loop variants) and immediate product delivery. Use intermediate traces so each fails independently without relying on a crash. M11 reverses supersede unbind and can survive alone. Pair with restored receive and immediate delivery, observing the forbidden second retirement with a recording sink before any reentry. M13 reverses disconnect unbind alone and must still fail D3. Correct any D3 label referring to M11. Keep the previous kit available against the pre-removal revision.
