# Count host work in the turn core's settle check (#1665, #1666)

Status: open · revision 1 · design baseline `c60927c62`. This plan changes documentation only. Implementation starts after #1671 (#1625 B) merges. Recheck the entry and flush sites against that base.

## Decision and scope

A join answer moves through two tasks that the host launches. **A** waits for the keeper's outcome and posts the credited `.joinAnswered`. **B** performs the calls owed by the adapter's decision. Today A becomes visible to the adapter's settle accounting only after its task resumes. The keeper can already have fixed its reply. During that gap both cores can report rest (#1666). B has separate counters and parks beside the core's own worker accounting.

Keep both launch sites and the existing order of calls. Give the turn core enough information to decide whether the host's work is at rest. This is O-min. The host owns execution and completion. The core owns accounting for settle. The separation preserves [#1154 D1](2026-12-11-core-settle.md) and handler [rule 6](../design/handler-principles.md). No new wait enters the committing segment.

## Pull requests

| Order | Independently reviewable change | Exit criterion |
|---|---|---|
| 1 | SwiftStateTurns and its SettleWaitTests only | A reusable, package-scoped host-work API with category reads, explicit identities, parks, progress and waiter wakeups. B3-1c PR 4 can use this cut directly. |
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

A check inside a flush could see an incomplete commit. Register immediately there and use the segment's normal settle recheck after products drain. Outside a segment, end, park and release recheck settle waiters on the actor. External acceptance can make the last busy item exempt without any subsequent input on the originating actor. Publish under lock first, then arrange an actor recheck even on that path. The notification is only a wake. Delaying it cannot delay visibility. Keep the registration-time recheck in `waitForSettle` and let cancellation or a satisfied predicate remove its waiter exactly once. Leave quiescence waiters alone.

For the fixture's final check use the four-counter method. Read the keeper and adapter progress stamps before the final observations, then read both again afterward. Require both at-rest observations, the existing executor checks and equality of each core's before/after pair. Every ownership transfer must advance a sampled stamp, including one whose sender and receiver end up idle again. Publish the receiver's count before releasing the sender's responsibility. Invalidate a changed pass even when the two busy totals match. This detects work crossing the observation interval without claiming that no external work can start afterward.

### Named cut-1 rows

Add deterministic rows to `Tests/SwiftStateTurnsTests/SettleWaitTests.swift`. Use the existing actor fixtures, real registration events and controlled releases. A timeout bounds a missing event only.

| Row | Arrange and observe | Control or failure it excludes |
|---|---|---|
| C1 `hostWorkBegunInFlushBlocksSettle` | A waiter initially blocked by model state becomes otherwise eligible in the step whose flush registers work. Keep the task held. Confirm it remains registered until end, then wakes without a further input. | Omit registration and the waiter answers at that segment. |
| C1b `hostWorkEndIsScopedToItsRegistration` | Begin two items and end one twice. Try a foreign handle, then a stale end after a replacement starts. End the originating key and call `endAll` while the survivor is held. | Only a matching live end releases the survivor. Terminal outcomes still win when requested. |
| C2 `categoryCompletionIncludesParkedWork` | Hold two items in one category and one in another. Park both in the first. Its busy count is zero and outstanding is two. End them separately. | A first-category completion wait ignores the other category, but requires both real exits. |
| C2b `receiverOwnershipWakesWithoutAnotherInput` | Register a settle waiter, publish acceptance off the actor, and deliver no ordinary input. Observe the wake, then publish reply and a late acceptance. | Reply remains busy. Duplicate and late marks never discount another item. Test refusal directly from launch too. |
| C2c `overlappingExemptionsCountOnce` | One item is both parked and receiver-owned. A second stays busy. Release either exemption first. | The second item always contributes one. |
| C3 `hostWorkNeverCountsAsEffects` | With only host work in flight, check `pendingWork(.effects) == 0` and `waitForQuiescence(.effects)` returns true before ending it. Park that same live item and repeat both checks while still parked. Check outstanding is one in both phases and busy changes from one to zero. | Add a held real `Turn.run`. Pending effects becomes one and the effects waiter registers. Release only the real effect. The waiter returns true while the host item is still parked. |
| C4 `openedHostParkIsBusyBeforeCleanup` | Register the park before arrival. Open the gate and hold the body again before unregistration. Read busy immediately. | Closed reads zero, opened reads one. A pass-through hook never discounts work. |
| C4b `hostParkReleaseIsIdentityScoped` | Exercise early open, owner release before registration, two simultaneous parks, re-park and delayed old cleanup. | No park leaks or releases a sibling. Existing filing and untracked-worker rows stay green. |
| C5 `hostWorkProgressDetectsAnIdleRoundTrip` | Place a complete begin, transfer, reply and end between two quiet observations. Compare stamps and repeat without work. | Equal counts alone miss the first case. The quiet control has equal stamps. |
| C5b `hostSettleCancellationHasOneWinner` | Cancel before registration and race cancellation with a held end in both controlled orders. | Exactly one result, no waiter left behind and no cancellation of the underlying task. |

The first PR changes only SwiftStateTurns and its tests. Run the focused settle and quiescence rows, the full SwiftStateTurns test target and the turn-rule lints. Show actual test counts, the failing control for each new decision, and unchanged public behavior. No adapter dependency is needed to consume the API.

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

## Probes

- [`Notes/plans/probes/2026-12-17-1665-host-work-settle/P1-boundaries.md`](probes/2026-12-17-1665-host-work-settle/P1-boundaries.md) and [output](probes/2026-12-17-1665-host-work-settle/P1-boundaries.out) locate the shared pending count, separate settle checks, both reply drains and the existing A/B accounting sites. The source census identifies observation points without inferring runtime scheduling.
- [`Notes/plans/probes/2026-12-17-1665-host-work-settle/P2-transfer.md`](probes/2026-12-17-1665-host-work-settle/P2-transfer.md) and [output](probes/2026-12-17-1665-host-work-settle/P2-transfer.out) enumerate quiet observation pairs in a single handoff trace. Comparing progress rejects the pair spanning the transfer. The control also exposes the late reply mark and the open gate before cleanup. This is a model of the predicate, not a Swift execution trace.
