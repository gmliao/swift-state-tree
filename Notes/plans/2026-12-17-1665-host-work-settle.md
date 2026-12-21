# Count host work in the turn core's settle check (#1665, #1666)

Status: open · revision 1.2 (cut 3 detail, at main `5cb39bdcc`) · design baseline `c60927c62`. This plan changes documentation only. Implementation starts after B3-1c PR 4 merges; recheck the entry and flush sites against that base.

## Decision and scope

A join answer moves through two tasks that the host launches. **A** waits for the keeper's outcome and posts the credited `.joinAnswered`. **B** performs the calls owed by the adapter's decision. Today A becomes visible to the adapter's settle accounting only after its task resumes. The keeper can already have fixed its reply. During that gap both cores can report rest (#1666). B has separate counters and parks beside the core's own worker accounting.

Keep both launch sites and the existing order of calls. Give the turn core enough information to decide whether the host's work is at rest. This is O-min. The host owns execution and completion. The core owns accounting for settle. The separation preserves [#1154 D1](2026-12-11-core-settle.md) and handler [rule 6](../design/handler-principles.md). No new wait enters the committing segment.

## Pull requests

| Order | Independently reviewable change | Exit criterion |
|---|---|---|
| 1 | SwiftStateTurns, SettleWaitTests and the task-site lint count | A reusable, package-scoped host-work API with category reads, explicit identities, parks, progress and waiter wakeups. B3-1c PR 4 can use this cut directly. |
| 2 | #1666, continuous accounting for A | Use cut 1 from launch through post. Remove `joinAnswerPostOwed`. Keep B's existing accounting during this cut. |
| 3 | #1665, B and the fixture | Move B's accounting and completion wait to the core. Delete `joinAnswerOwedInFlight`, `parkTestHold` and the redundant at-rest wait. |

No intermediate adapter ledger. Both #1665 and #1625 C touch `FixtureSettle.swift` after B. Both PR descriptions must name that overlap. The second to land rebases and reruns the shared tests. Once B3-1c moves `ownEntryLeaves` and the mailbox take into the model, #546 can move the calls to core-owned effects (O-run) and retire these sites' host-work category. That later change needs a fresh ordering review.

## Cut 1 in detail

### C1. Identity and lifetime

Add package types and the actor operations beside `SettleWait.swift`, with storage owned by `TurnCore`. Keep the core independent of the adapter, the keeper and test gate types. The following names describe the proposed interface.

| Operation | Contract |
|---|---|
| `beginHostWork(category:)` | Synchronously register one busy item on the owning actor before launching its task. Return a Sendable handle carrying a fresh opaque identity scoped to this core and registration. |
| `endHostWork(_:)` | On the owning actor, remove precisely that live item and its park association. Return whether it ended. A duplicate, foreign or late end cannot release a replacement or decrement a category twice. |
| `TurnSettleView.hostWork` | One immutable observation per check. Expose total and per-category outstanding and busy counts, plus the progress stamp. A missing category reads zero. |
| `hostWork.isAtRest` | True when every live item is exempt or explicitly parked on a still-closed gate. A completion wait instead tests `outstanding == 0` for its category. |
| Explicit transfer handle | A restricted synchronous capability for the receiving component to mark acceptance and reply on this registration only. It cannot end work, touch machine state or submit a turn. |
| Host park registration and release | Associate a release condition and owner with a live identity, return a registration token, and require that token for cleanup. Reuse the core's park ownership and release rules. |

Use a package category value with stable equality, allocated once per consumer category. Two categories with the same display label must not alias. An identity must distinguish separate cores, successive tasks, and reused sessions. Use checked, non-recycled ordinals within a core lifetime or equivalent unique tokens. A handle may outlive the task. Keep only live records in the core. An ended handle cannot resurrect one. Do not retain the actor through a cycle of stored callbacks.

The task may finish after its originating key ends. Neither a key end nor `endAll` runs the host's cleanup or cancels the host task. Preserve the record until its owner reports the real exit. A terminal settle outcome still takes priority when the caller's check returns it. A new core cannot inherit a predecessor's registrations. Neither the record nor its callback belongs in the machine, step log, replay stream or public work kinds.

### C2. Ownership transfer and coherent reads

Use one protected set of records per core. Each has its immutable category, phase and optional park. Actor-side begin/end and externally published phase changes share the same synchronization boundary. The handle's phase is monotone.

| Event | Phase afterward | Effect on the settle check |
|---|---|---|
| Register | Launched | Busy until a receiver actually counts the work. Ordinary host work can stay here until end. |
| Receiver accepts | Receiver owns | Exempt only after the receiving check includes the work. Still outstanding. |
| Receiver replies, or refuses before acceptance | Returned | Busy again, even if no continuation has resumed. A late acceptance cannot reverse a reply. |
| Host completes | Ended | Remove the live record. Ignore duplicate terminal signals. |

An item contributes one to outstanding while live. It contributes one to busy exactly when the receiver does not own it and it has no eligible park. Count each identity once. Subtracting independent totals for overlapping exemptions can hide a second busy task. Capture phase, counts and progress together under the shared lock. A single settle predicate must not combine two snapshots taken on opposite sides of a transfer.

Keep lock scope small. No actor entry, continuation resume, arbitrary callback or port call under the records lock. For gate state use a synchronized release flag or a snapshot of stable release tokens evaluated outside the lock, validating the registration version again before accepting the observation. An open token can never become closed again. If a custom predicate is retained, require the same one-way semantics and evaluate it at check time. Discard an observation whose registration changed. Never hold the gate lock while waiting for actor work.

### C3. Settle and quiescence have distinct contracts

Keep `Runtime.pendingCount`, `rt.untrackedEffects`, `TurnWork`, `pendingWork` and `waitForQuiescence` unchanged. Host work cannot create a public effects waiter or hold an existing one open. A real `Turn.run` still counts even when its worker is parked for settle. The reason is #1154 D1. A measurement taken after a fast join cannot prove this boundary. The named C3 row below holds the host task throughout both observations.

### C4. Explicit parks and release

Pass the exact identity from the launch through the worker and its hold. No task-local lookup. A hold that only passes through registers nothing. A host park belongs to a specific work item and gate owner. A released owner cannot acquire another eligible park. Preserve release-before-registration semantics and make a stale cleanup harmless when that same item parks again.

The gate still controls the body. The core tracks the exemption beside its existing park machinery. Do not create a second continuation for the same gate or increment `parkedUntracked` for host parks. The instant `TestGate.open()` publishes open, a fresh settle read must count that item as busy unless it is receiver-owned. Physical removal may trail the open. A task scheduled to tell the actor later cannot be the first evidence of release. The #1654 control holds the body at a second, unparked gate to expose this interval.

### C5. Progress and waiter delivery

Maintain a monotone stamp per core for effective registration, transfer, park, release and end changes. Repeated marks that change nothing do not advance it. Include changes in release eligibility before physical cleanup, either by synchronous publication or by incorporating each release token's monotone version into the observation. Preserve the advance when the token is removed. Never wrap silently to an earlier observation.

A check inside a flush could see an incomplete commit. Register immediately there and use the segment's normal settle recheck after products drain. Outside a segment, end, park and release recheck settle waiters on the actor. External acceptance can make the last busy item exempt without any subsequent input on the originating actor. Publish under lock first. When a settle waiter needs a recheck, schedule a single `Task` hop back to the owning actor after unlocking. The decision to request a wake and the registration-time recheck must cover either order of acceptance and waiter registration. Cut 1 raises the `Sources/SwiftStateTurns/SettleWait.swift` row in `scripts/lint-turns.sh` (`TASK_COUNTS`) from 1 to 2 for this off-actor acceptance wake. The existing site withdraws a cancelled waiter. The notification is only a wake. Delaying it cannot delay visibility. Keep the registration-time recheck in `waitForSettle` and let cancellation or a satisfied predicate remove its waiter exactly once. Leave quiescence waiters alone.

For the fixture's final check use the four-counter method. Read the keeper and adapter progress stamps before the final observations, then read both again afterward. Require both at-rest observations, the existing executor checks and equality of each core's before/after pair. Every ownership transfer must advance a sampled stamp, including one whose sender and receiver end up idle again. Publish the receiver's count before releasing the sender's responsibility. Invalidate a changed pass even when the two busy totals match. This detects work crossing the observation interval without claiming that no external work can start afterward.

### Production cost and release checks

Accounting is always on in debug and release, including runs without a test harness. For each migrated task, a locked registration and removal replace two integer updates on the join-answer path. Avoid scheduling a recheck task when there are no settle waiters.

**Cut 1.** Require allocation-free storage on the registration path. Use value handles and reusable record storage reserved at binding. Avoid a heap box or allocated closure per item and avoid copying the record table to read a count. Cover first use after binding, concurrent live slots and reuse. A storage limit must never silently drop an obligation. Measure the storage operations separately from the worker launch and the conditional waiter wake.

Run a Linux release allocation check around begin, phase changes, observation and end. Require zero storage allocations per item and demonstrate that an allocating control increments the counter. Also run `swift test -c release --filter LandKeeperAllocationBudgetTests` and verify both existing budgets pass by name. Those tick and action budgets alone do not exercise host registration. Report the measured counts and the control.

**Cuts 2 and 3.** For each cut run a small paired A/B against its immediate parent with release optimization and identical join churn. Warm up, then alternate baseline and candidate with the same mix of successful joins, refusals and disconnects, the same concurrency and the same number of completed answers. Report completed counts, median paired change in instructions per completed answer and allocations per answer. Include a quiet control without churn and identify any extra wake tasks. Measure with accounting enabled on the candidate and no parked test gates.

### Named cut-1 rows

Add deterministic rows to `Tests/SwiftStateTurnsTests/SettleWaitTests.swift`. Use the existing actor fixtures, real registration events and controlled releases. A timeout bounds a missing event only.

For **every C1–C5 row, including suffixes**, run the control column as a mutation of the new implementation. These tests reference APIs absent on the base branch. A compilation failure there supplies no red evidence. First run the intact row, apply only its named mutation, require an assertion failure at the intended observation, then restore and rerun. Capture the exact change, failure and passing control. A timeout alone is insufficient.

| Row | Arrange and observe | Mutation and expected failure |
|---|---|---|
| C1 `hostWorkBegunInFlushBlocksSettle` | A waiter initially blocked by model state becomes otherwise eligible in the step whose flush registers work. Keep the task held. Confirm it remains registered until end, then wakes without a further input. | Skip the flush registration. The waiter answers during that segment. |
| C1b `hostWorkEndIsScopedToItsRegistration` | Begin two items and end one twice. Try a foreign handle, then a stale end after a replacement starts. End the originating key and call `endAll` while the survivor is held. | Match an end by slot alone. A stale end releases the replacement and drops the live count. |
| C2 `categoryCompletionIncludesParkedWork` | Hold two items in one category and one in another. Park both in the first. Its busy count is zero and outstanding is two. End them separately. | Use busy for category completion. The wait returns while both parked items remain outstanding. |
| C2b `receiverOwnershipWakesWithoutAnotherInput` | Register a settle waiter, publish acceptance off the actor, and deliver no ordinary input. Observe the wake, then publish reply and a late acceptance. | Allow a late acceptance to overwrite returned. The replied item incorrectly reads idle. Also check direct refusal from launch. |
| C2c `overlappingExemptionsCountOnce` | One item is both parked and receiver-owned. A second stays busy. Release either exemption first. | Subtract the park and receiver exemptions independently. The second busy item disappears. |
| C3 `hostWorkNeverCountsAsEffects` | With only host work in flight, check `pendingWork(.effects) == 0` and `waitForQuiescence(.effects)` returns true before ending it. Park that same live item and repeat both checks while still parked. Check outstanding is one in both phases and busy changes from one to zero. | Charge host work to the effects count. The direct pending count rises above zero. As a positive control on intact code, hold a real `Turn.run`, verify one effect and a registered waiter, then release only that effect. The waiter returns while host work stays parked. |
| C4 `openedHostParkIsBusyBeforeCleanup` | Register the park before arrival. Open the gate and hold the body again before unregistration. Read busy immediately. | Read physical registration alone. Busy stays zero after open until cleanup. |
| C4b `hostParkReleaseIsIdentityScoped` | Exercise early open, owner release before registration, two simultaneous parks, re-park and delayed old cleanup. | Remove the park by work identity alone. Old cleanup clears the newer park and its busy count rises early. |
| C5 `hostWorkProgressDetectsAnIdleRoundTrip` | Place a complete begin, transfer, reply and end between two quiet observations. Compare stamps and repeat without work. | Report the live count as progress. The stamp incorrectly stays equal across the round trip. The quiet control must still compare equal. |
| C5b `hostSettleCancellationHasOneWinner` | Cancel before registration and race cancellation with a held end in both controlled orders. | Drop cancellation withdrawal. After the cancellation hop the waiter is still registered. Release the held item for cleanup and check exactly one result. |

The first PR covers SwiftStateTurns, its tests and the one lint count above. Run the focused settle and quiescence rows, the full SwiftStateTurns test target and the turn-rule lints. Show actual test counts, the failing control for each new decision, and unchanged public behavior. No adapter dependency is needed to consume the API.

## Cut 2 outline — the join answer in transit (#1666)

Give every actual `makeJoin` launch its own A item before the task can run. Session ID and optional router attempt number cannot identify this lifetime. A start rejected before launch gets no registration. The existing mail credit guarantees capacity separately.

1. Keep A busy through transit to the keeper. In the keeper entry that queues or steps the join, publish acceptance under the shared lock only once the keeper's settle can see the queued input, mail or flow instance. Returning a handle is insufficient.
2. Publish the replied mark in the replying step **before the reply continuation resumes**, in the same segment. Compose it with the `pruneJoinRows` replied path outside the rows lock, independently of any optional harness. Mark pre-intake refusal where it occurs. Audit ordinary and barrier reply paths. Keep `outcomeReceived` at its existing budget publication point.
3. Cancellation follows the keeper. A cancelled caller whose join is still held for a tick stays exempt. The task's defer backstop may mark replied only on exits known to have no future keeper reply. Task cancellation alone supplies no such evidence. Otherwise a settle-then-step driver could wait forever for the tick it must issue.
4. Store the caller and original thrown error, post the credited `.joinAnswered`, then end A in the same adapter segment. Mail now covers the handoff. Migrate A's parks and remove its legacy counter. Record the transfer failure in a solutions entry.

| Named row | Required observation |
|---|---|
| A1 `anAnswerInTransitIsBusy` | Reproduce #1666 first. Observe the mark at the keeper's pre-resume hook, then hold immediately after resume before any adapter bookkeeping. Require busy and the exact hung reason “join answer's work”. Release and settle. Moving the mark to resumption must fail the first assertion. |
| A2 `cancelledTickJoinFollowsKeeperOwnership` | Hold the join for its tick, cancel its caller, observe the keeper still owns it, require settled, step the tick, then hold immediately after resume. The reply ends the exemption and the answer is busy until posted. |
| A3 `launchStaysBusyUntilKeeperIntake` | Hold before intake, then force queued and immediate intake separately. Only the keeper's first counted entry permits exemption. |
| A4 `refusalBeforeIntakeTransfersTheAnswer` | Force a refused send and failed initialization. Verify busy through the refusal and one release at post. |
| A5 `rejectionAndThrowPreserveTheAnswer` | Exercise rejection and a user throw, including original error identity and no leaked registration. |
| A6 `reusedSessionHasIndependentAnswerCredits` | Release two attempts for one session in both orders, including a direct attempt. Neither can retire the other's work. |
| A7 `finalReadRejectsAnInterveningTransfer` | Force A to mail and mail to B between the final reads. A changed stamp forces another pass even if both totals return to zero. |

## Cut 3 outline — calls owed by the decision (#1665)

Begin B in `runJoinAnswerOwed` in the decision flush before task creation. End it at actual task exit, including empty follow-up and teardown. Keep the decision's leave, conditional clear, H1 refusal resume, mapping commit or undo by owner, follow-up leave, closed-admission cleanup and requested sync in their existing order. Preserve immediate answers, the mailbox take before dropping the own-leave mark, and the failed session's decided close.

Use the B-category outstanding predicate for `waitForJoinAnswerOwedIdleForTesting`. Remove the remaining adapter counter, parallel park registry and separate at-rest wait. Preserve the diagnostic “join answer's work”, both fixture final reads, the direct busy observation in #1654 and the scope of `settleExecutors`. Keep frozen, mail, live-key, effect, writer, deferred-retire, detached-close and send-drain checks.

| Named row | Required observation |
|---|---|
| B1 `owedIdleWaitIgnoresAAndIncludesParkedB` | A alone never delays this wait. Two Bs require both ends, even when one is parked and settle accepts it. |
| B2 `anOpenedParkedHoldIsBusy` | Retain #1654's direct positive assertion with cleanup blocked. Exercise holds in A and B. |
| B3 `owedCallsKeepDecisionOrder` | Compare the ordering above on success, refusal, overflow, reconnect, supersede, cancellation and teardown. No new post-commit wait. |

For cuts 2 and 3 run the fixture, join, takeover, held-event, routed, keeper-only leave and adapter core suites, plus the affected lints. Compare deterministic traces under controlled holds. Repeat affected diagnostic reads under load. Check the removed symbols and both PR descriptions' overlap notes.

## Revision 1.2: cut 2's status and cut 3 in detail

Cut 1 merged as #1692. Cut 2's mechanism merged inside #1725 (B3-1c PR 3), not as its own pull request. `.joinAnswer` work begins before `makeJoin`, and the keeper publishes `accepted()` and `replied()`. `joinAnswerPostOwed`, `parkTestHold` and `joinAnswerWorkBusy` are gone (P3). Cut 3 is what remains.

### Cut 2's rows on main (P4)

The rows landed under other names. A row is covered when a test makes the plan's required observation. Partial means some of it is missing.

| Plan row | On main | Reading |
|---|---|---|
| A1 `anAnswerInTransitIsBusy` | `JoinAnswerOwnershipTests/transit(_:)`, every outcome | Partial. Held at `.keeperJoinOutcomeBeforeReturn`, it requires `hostWork.busy == 1` and `joinAnswerWork == 1`. The hung reason "join answer's work" is asserted elsewhere (`FixtureSettleTests`:204), not at this hold. |
| A2 `cancelledTickJoinFollowsKeeperOwnership` | `transit(.tick)`, `transit(.cancelled)` | Partial. The tick case requires the handed-off answer outstanding but not busy, settled, then busy after the reply. Cancelling a caller whose join is held for its tick is not exercised. |
| A3 `launchStaysBusyUntilKeeperIntake` | `transit(.cancelled)` | Partial. Held at the keeper's `.join` intake, it requires `joinAnswerWork == 1`. Queued and immediate intake are not forced separately. |
| A4 `refusalBeforeIntakeTransfersTheAnswer` | none | Missing. `JoinEndFailureTests/landFailed()` refuses at a closed intake but reads no host work. Failed initialization is not exercised. |
| A5 `rejectionAndThrowPreserveTheAnswer` | `transit(.denial)`, `transit(.thrown)`; `JoinEndFailureTests` (the identical-object row) | Covered. The error's identity, then `hostWork.outstanding == 0` after the settle. |
| A6 `reusedSessionHasIndependentAnswerCredits` | `twoDirectStarts()` | Partial. One order, a denied start then a direct one. The reverse order is not exercised. |
| A7 `finalReadRejectsAnInterveningTransfer` | `twoDirectStarts()` (`passes > 1`); the #1666c mutant in #1725 | Covered. |

Closing #1666: its window (A1's busy-through-transit) is guarded by `transit(_:)` and the #1666 / #1666b / #1666c mutants killed in #1725. The partial and missing rows (A2, A3, A4, A6) are #1730, in the Test framework redesign milestone. They read settle accounting only, and they don't gate cut 3: the follow-up span that cut 3 covers doesn't overlap the in-transit window.

### Cut 3

**Change.** `waitForJoinAnswerOwedIdleForTesting` keeps its name and its 49 test callers (P3; 26 in `JoinEndChainTests`, one in `DiffRunner.swift` in `SwiftStateTreeNIOTests`). Its body becomes the B-category outstanding predicate: `core.waitForSettle { $0.hostWork[.joinFollowUp].isComplete ? () : nil }`. `isComplete` is `outstanding == 0`, so parked work keeps the wait waiting, as the counter did. Delete `joinAnswerOwedInFlight`, `joinAnswerOwedIdleWaiters` and `joinAnswerOwedEnded()`. `beginHostWork(category: .joinFollowUp)` and its `defer` end, both in place since #1692, are unchanged.

**Coverage.** The wait covers `.joinFollowUp` only, the same span as the counter. A's work is `hostWork[.joinAnswer]`; this wait leaves it out by design (B1). Callers that need A use `waitForJoinAnswerWorkAtRest` or the fixture settle.

**Order.** No production order changes, and rule 6 is unchanged. The old waiters resumed in `joinAnswerOwedEnded()` at the task body's end. The new ones are answered by `endHostWork` in the body's `defer`: `hostWorkChanged` → `afterDelivery` runs synchronously outside a binding. Same actor job, one call later.

**Keep.** The diagnostic "join answer's work" (`FixtureSettle`:123, :149), both fixture final reads, #1654's direct busy observation (`anOpenedParkedHoldIsBusy`), the scope of `settleExecutors`, and the checks the cut-3 outline lists.

| Row | Required observation | Mutant |
|---|---|---|
| B1 `owedIdleWaitIgnoresAAndIncludesParkedB` (new) | A held at `.keeperJoinOutcomeBeforeReturn` with no B: the wait returns within the hang bound (`withinHangBound`), and A is still busy after it returns (`hostWork[.joinAnswer].busy == 1`), before the release. Two Bs, one parked at an owed-leave hold that the settle accepts: the wait returns only after both end. | The whole snapshot (`hostWork.isComplete`) instead of the category: red, because A delays the wait. `busy == 0` / `isAtRest` instead of `isComplete`: red, because a parked B is ignored. |
| B2 `anOpenedParkedHoldIsBusy` (exists, `FixtureSettleTests`:217) | Unchanged; it reruns. | — |
| B3 `owedCallsKeepDecisionOrder` (new) | The owed calls' order on success, refusal, reconnect, supersede and teardown, read from the adapter trace under holds. No new post-commit wait. | End the host work before the leave (move the `defer`'s end to the task's start): the wait returns early, and a `JoinEndChainTests` row that reads the leave's effect after it goes red by assertion. |

**Verification.** On the Mac: the build; the 11 Transport files from P3 and `DiffRunner` (NIO); `FixtureSettleTests`, `JoinStartCommitTests` and the lint suites. The implicit-order sweep (a wait mechanism is removed): those files once with `--no-parallel`, and one loaded run (parallel, twice) of `JoinEndChainTests` and `TakeoverRetiresOldSessionTests`. B1's two mutants and B3's mutant run in the cloud. If the run shows the swap also closes part of #1666's window, the row says so; the cut doesn't widen to chase it.

**A/B: none.** The cut deletes one `Int` counter, a waiter array and their two updates on the follow-up task, beside the `beginHostWork`/`endHostWork` pair that already runs there since #1692. It adds nothing on a production path. The test wait moves to the core's settle waiter, which production never registers. This replaces the paired A/B that § Production cost asked of cut 3.

**Order of work.** No code before B3-1c PR 4 merges; it edits the same adapter file.

## Probes

Probes: none — the Review fold on #1728 (the #1730 pointer, B1's bound, the status line) adds no claim about the code.

Probes: P3-cut3-census and P4-cut2-rows for revision 1.2 (source census at main `5cb39bdcc`). Revision 1.1 specified mutations, cost measurements and a lint count; its observations below are unchanged.

- [`Notes/plans/probes/2026-12-17-1665-host-work-settle/P1-boundaries.md`](probes/2026-12-17-1665-host-work-settle/P1-boundaries.md) and [output](probes/2026-12-17-1665-host-work-settle/P1-boundaries.out) locate the shared pending count, separate settle checks, both reply drains and the existing A/B accounting sites. The source census identifies observation points without inferring runtime scheduling.
- [`Notes/plans/probes/2026-12-17-1665-host-work-settle/P2-transfer.md`](probes/2026-12-17-1665-host-work-settle/P2-transfer.md) and [output](probes/2026-12-17-1665-host-work-settle/P2-transfer.out) enumerate quiet observation pairs in a single handoff trace. Comparing progress rejects the pair spanning the transfer. The control also exposes the late reply mark and the open gate before cleanup. This is a model of the predicate, not a Swift execution trace.
- [`Notes/plans/probes/2026-12-17-1665-host-work-settle/P3-cut3-census.md`](probes/2026-12-17-1665-host-work-settle/P3-cut3-census.md) and [output](probes/2026-12-17-1665-host-work-settle/P3-cut3-census.out) list what cut 3 removes, the host-work begin and end that cut 1 left, and the wait's 49 test callers in 11 files across two test targets.
- [`Notes/plans/probes/2026-12-17-1665-host-work-settle/P4-cut2-rows.md`](probes/2026-12-17-1665-host-work-settle/P4-cut2-rows.md) and [output](probes/2026-12-17-1665-host-work-settle/P4-cut2-rows.out) find none of the plan's A1–A7 names and one of B1–B3 (B2) on main, and locate the landed rows the § Cut 2's rows table reads.
