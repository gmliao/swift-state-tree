# A queued join start ended with its attempt (#1295)

Revision 1 (2026-12-11): Review's rev 0 findings folded.
- **Nit (raised as a must-fix, then downgraded by Review):** R1 picks the expiry's own attempt (its item key, recorded on the attempt's `JoinAttemptEnd`), not every start of the session. Without a reused session ID, an older expiry can't reach a newer start: the router allows one join per session, the phase stays `.joining` until `answerJoinBudget` returns, and `.ended` closes the session in the same segment. The attempt-scoped pick is cheap (one set-once field and one key), so it stays.
- **S1:** case R1-e, the grant's window before the resume.
- **S2:** `joinDeadline`'s conversion from `ContinuousClock` to the core's clock, and what a deadline already passed does.
- **Nit:** separate counters for expiry ends and deadline refusals.

Revision 0 (2026-12-11). Issue: #1295. Builds on #1291 (PR #1302: `FlowGate.wait(_:until:)` and the begin's `waitUntilNanoseconds` stamp), and on #1266 and #1290 (the membership flow and its intake stamp). Related: #363 (hung membership resolvers), #1296 (a keeper call that never returns fails the land).

Decided before this revision (the #1295 design note, its comment on the issue, and Review's ruling relayed by Main):
- **R1, router joins: one decider.** The router's join budget decides the attempt; the adapter follows it. No second timer on the core's clock for a router join.
- **R2, direct `admitJoin` callers: #1302's stamp.** A caller without the router's attempt end, and with a `joinDeadline`, gets its lane wait bounded until that instant.
- **The engine's end of one instance is `flowEnd(where:skippingCommitted:)`, a core commit first.** It is not a per-item `.generation` value: a generation is a fence that moves for everyone. A per-item `.max` would make "stale" ambiguous, `generationEnded` would report a fence that didn't move, and the side set would need pruning on every end path.
- `flowEnd(where:)`'s behavior past the commit stays. The act fence makes it safe, and B2's lag sync end relies on it.

## The gap

A join start's adapter item is begun with `sendAndWait(.membership(item), cancellation: .ignoresCancel)` in `enqueueMembership`. Its gate waits on `.wait(.lane(item.id))` with no deadline.

**A router join** has a budget (`LandRouter`, `JoinAttempt.deadline`). At expiry, `joinBudgetExpired` asks the adapter (`answerJoinBudget`). For a start that is still queued (not keeper-started, no `joinAttempts` record, no member), the adapter already decides in one segment:
- `attemptEnd.markEnded()`;
- the final error frame, then the close;
- it returns `.ended`.

But the queued item stays in `.membership`'s queue, and its session's lane queue, until the owner ahead of it returns. Granted then, `startJoinQueued` refuses it at `attemptEnd?.isEnded` before any keeper call. So it doesn't run a second join. It holds its places for nothing, and the items queued behind it wait behind a refused start.

**A direct `admitJoin` caller** (no router, so no `attemptEnd`) has no bound on the lane wait, even with `joinDeadline` set. Today `joinDeadline` bounds only the flip wait after the keeper's join.

The adapter writes no `joinAttempts` record until `startJoinQueued`, after the grant. What has to end with a queued start's refusal is the router's attempt (its `.joining` phase and `JoinAttemptEnd`), which the router already ends on `.ended`. The issue's "its attempt record ends" means that.

## Design

### 1. The core: `flowEnd(where:skippingCommitted:)` (SwiftStateTurns, its own commit)

- `flowEnd(where:skippingCommitted: Bool = false, _:) -> [FlowInstanceID]`, `@discardableResult`. With `skippingCommitted`, a picked instance past its commit isn't ended. Its ID is returned, so the host sees every pick it didn't end; none is skipped silently.
- The past-commit test is one function, `isPastCommit(record, definition)` (`record.link > commitLink`). `staleGeneration` uses it instead of its own copy, and so does `flowEnd`. `callerCancelled` has the same test inline and moves to the helper too, as a refactor with no behavior change.
- With `skippingCommitted: false` (the default), the behavior is today's: every pick ends with the drain's exit, past its commit too.
- **The doc line** on `flowEnd(where:)`: "Ending an instance past its commit releases its acquires at once and relies on the act fence (a kept worker's act is refused): a link whose effects aren't acts must not be picked. With `skippingCommitted`, a picked instance past its commit isn't ended; it is returned."

### 2. R1: the router's expiry ends the queued start (SwiftStateTreeTransport)

- **The pick is the expiry's own attempt, not the session** (rev 1, Review's nit). The expiry belongs to one attempt, as `answerJoinBudget`'s cancel path already scopes by `record.attemptEnd === attemptEnd`. A pick by session would also end another attempt's start queued under the same session ID.
  - `JoinAttemptEnd` gains a set-once `membershipItemKey: UInt64?` (under its lock, as its other marks).
  - `enqueueMembership` records the item's registry key there for a join start with an attempt end, in the segment that registers the key, before the begin is submitted. The key is the one `MembershipItems.register()` mints, unique per adapter.
  - A start whose attempt was already ended when `admitJoin` reaches the enqueue isn't enqueued: it is refused there (nil), as `startJoinQueued` would refuse it after a grant.
- A new control input, `.endQueuedJoinStart(itemKey: UInt64)`. Its step:
  - picks the live instance whose item has that key (`membershipInstances`, at most one);
  - calls `flowEnd(where: { $0 == picked }, skippingCommitted: true, &turn)`;
  - then runs the handle epilogue (`drainLanes`, `releaseSettledWaits`), as every input does.
  - A pick it returns, a start past its commit, is counted (`joinStartEndsKeptAfterCommit`) and left to `startJoinQueued`'s `isEnded` check, which refuses it before any keeper call, as today. An end is counted in `joinStartsEndedByExpiry`, apart from R2's `joinStartDeadlineRefusals` and the existing `staleJoinAttemptsRefused` (rev 1 nit).
- `answerJoinBudget`'s `.ended` branch sends it, with `attemptEnd.membershipItemKey`, in the same segment as `attemptEnd.markEnded()`, after the mark. With no key recorded, nothing is queued and nothing is sent. The mark comes first, so every order against the grant ends the same way:
  - **End input first:** the start, still before its commit, ends at once with the drain's exit and leaves both queues.
  - **Grant step first, resume not yet run** (rev 1, S1). The grant's step set the start as owner and queued its resume, but the start is still at its gate, link 3, before its commit. So `skippingCommitted` ends it:
    - its exit frees the lanes it owns, which `drainLanes` hands on;
    - the queued resume finds no record, a no-op;
    - no keeper join runs, and the router sends one error frame.
  - **Resumed and committed first:** the end input finds it past its commit and keeps it, and the body is refused at `isEnded` (the mark is already set).
- **The ended start's answer is its own refusal**, the flow's `onDrain`: `.refused(MembershipItemRefused.ended)`. It is not `generationEnded`.
  - `enqueueMembership` then refuses the body (`box.refuse()`), and `admitJoin` returns nil with `staleJoinAttemptsRefused` counted, as for any refused start.
  - The router's admission handler gets `.success(nil)`. If it lands while `joinBudgetExpired` is suspended at `answerJoinBudget` (the attempt is `expiring`), `leaveAnswerToExpiry` leaves the answer to the expiry. If it lands after the expiry ended the attempt, `isCurrent` is false and the handler's undo (`onDisconnect`) is idempotent. One error frame either way: an assumption, pinned by case R1-d below.
- A router join's start gets no `waitUntilNanoseconds`: one decider.

### 3. R2: a direct caller's `joinDeadline` bounds its lane wait

- `admitJoin` passes `joinDeadline` as a wait budget to `enqueueMembership` only when `attemptEnd` is nil, the direct caller's case.
- **The clocks (rev 1, S2).** `joinDeadline` is a `ContinuousClock.Instant`; the stamp is on the adapter core's `TurnClock`.
  - The conversion happens once, at `admitJoin`'s entry: `budget = max(.zero, joinDeadline - .now)`, in whole nanoseconds through `TransportAdapter.nanoseconds`, which clamps from `attoseconds` in `Int128` (#1302).
  - The begin then stamps `turn.now + budget` with the saturating `TurnInstant + Duration`, so a far-future deadline stays in the future, and the hop between the entry and the begin lengthens it slightly, as for `registerSession`.
  - A deadline already passed gives a zero budget, so an instant at the begin's `now`:
    - a start that takes both lanes at its begin opens its gate without waiting and runs;
    - a start that must wait files an instant already passed, which expires at filing (#1302's `passedInstantExpiresAtFiling`), and is refused at once (nil), having done nothing.
- The begin's stamp (#1302) widens from `item.register` to `item.register || item.joinStart`. The router never sets a budget on its starts, so they stay unstamped.
- At the instant, the gate exits with `FlowError.deadline(link: laneWaitLink)`, frees and leaves the lanes (#1291's P1). `enqueueMembership`'s answer catch refuses the body, so `admitJoin` returns nil.
- No new public refusal: a nil admission is already "refused here, as a stale attempt". `admitJoin`'s doc gains: "`joinDeadline` also bounds the wait for the membership order; past it, the admission is refused (nil) and has done nothing."

## Tests

Red first: each case is written and run red before its fix, on the Mac (debug, touched suites) where it can be.

### The core (FlowEngineRuleTests, commit 1)

- **C1:** with `skippingCommitted: true`, an instance past its commit (its worker out) isn't ended. It keeps its acquire, its ID is returned, and it finishes with its own answer (P2b).
- **C2:** with `skippingCommitted: true`, an instance before its commit (parked at a gate) ends with the drain's exit, and its wait is taken (as `flowEndTakesAParkedWait`).
- **C3:** with the default, today's behavior: a past-commit pick ends, and its acquire is released at once (P2).
- **C4:** mixed. Of two picked instances, the past-commit one is returned and the other ends, in one step.

### The adapter (commits 2 and 3)

A held owner ahead (s1's disconnect held at the keeper's leave), as in `RegistrationLaneDeadlineTests`. The router cases hold the expiry at `.joinBudgetExpired` and `.joinBudgetAdmissionAnswered` to force the order. No case waits on wall time.
- **R1-a:** a router join whose budget expires while its start is queued: the start leaves `.membership`'s and s3's queues in the expiry's segment (the owner still held), no keeper join, one error frame. After the owner's release, every lane is free.
- **R1-b:** expiry after the grant (the start held at `.joinStartEntry`): the end input reports it kept (`joinStartEndsAfterGrant` 1), its lanes stay held until its body ends, `isEnded` refuses it (no keeper join), one error frame.
- **R1-c:** expiry with the keeper's join started: the existing cancel path; no end input is sent.
- **R1-d:** both orders of the admission's nil against the expiry's resume (holds at `.afterAdmit` and `.joinBudgetAdmissionAnswered`): one error frame.
- **R1-e** (rev 1, S1): the grant's step ran (the start owns both lanes, its resume queued), and the end input steps before the resume. Expected:
  - the start ends, its lanes are handed to the next queued item, and the next item runs;
  - the stale resume is a no-op;
  - there is no keeper join and one error frame.
  The resume is held behind the end input by holding the core's continuation (`onContinuationHoldForTesting`), or by sending the end input from the grant step's epilogue hook, whichever the code reaches.
- **R1-f** (rev 1, the nit): two starts of one session ID queued behind the held owner, a direct caller's first, then a router attempt's. The router attempt's expiry ends only its own start; the other stays queued and runs after the owner. The case needs a reused session ID: an attempt-scoped pick is the shape either way, and the case pins it.
- **R2-a:** a direct `admitJoin` with `joinDeadline` behind the held owner returns nil at its instant on the adapter core's clock, leaving no lane, and the next item runs after the owner.
- **R2-b:** a direct `admitJoin` without `joinDeadline`: still unbounded (no live deadline at its park).
- **R2-c:** a router join's start arms no deadline at its park, budget or not.
- **R2-d** (rev 1, S2): a direct caller whose `joinDeadline` has already passed:
  - with both lanes free, it is admitted;
  - queued behind the held owner, it is refused at once (nil, no lane, `joinStartDeadlineRefusals` 1).
- **R2-e** (rev 1, S2): a direct caller with a far-future `joinDeadline` (`.now + .seconds(Int64.max)`) waits behind the held owner and is admitted after the release. No trap, no wrap.

### Mutants (cloud)

| Mutant | Change | Red at |
|---|---|---|
| m1 | `flowEnd` ignores `skippingCommitted` (always ends) | C1, R1-b |
| m2 | `flowEnd` skips without returning the ID | C1 (the returned IDs), R1-b's count |
| m3 | `flowEnd` skips every pick when `skippingCommitted` | C2, R1-a |
| m4 | `answerJoinBudget` doesn't send the end input | R1-a |
| m5 | the end input before `markEnded` | none: equivalent on one actor, not run. `answerJoinBudget` marks and sends in one synchronous segment, the end's step reads no `isEnded`, and the body that reads it runs on the same actor, so it can't run between the two (code review) |
| m6 | R2's budget passed for router joins too | R2-c |
| m7 | R2's stamp not widened to join starts | R2-a |
| m8 | R1 picks every join start of the session (rev 0's shape) | R1-f |
| m9 | the attempt's item key not recorded (nothing to end) | R1-a |
| m10 | `admitJoin`'s budget without the `max(.zero, …)` clamp, or with a wrapping add | R2-d, R2-e |

## Public API

- `admitJoin(..., joinDeadline:)` honoring its deadline for a direct caller is treated as a fix (Main's provisional call, noted for the maintainer's check).
  - **Before:** `joinDeadline` bounded only the flip wait after the keeper's join. An admission queued behind a membership owner that never returned waited past it, with no bound.
  - **After:** the same deadline also bounds the wait for the membership order. Past it, the admission returns nil, having done nothing: no keeper join, no lane held.
  - **Who is affected:** direct callers of `admitJoin` that pass `joinDeadline` (no router attempt end) and are queued past it. Router joins are unchanged: their admission gets no adapter deadline, and the router's budget decides (§2). Callers without `joinDeadline` are unchanged.
- `flowEnd(where:skippingCommitted:)` and `isPastCommit` are `package`.

## Pull requests

- One pull request for #1295, opened after #1302 merges (R2 uses its stamp), with one commit each:
  1. the core (§1, C1–C4);
  2. R1 (§2, R1-a–d);
  3. R2 (§3, R2-a–c).
- The plan's commit rides on the same branch.

## Probes

Probes: none — rev 1 changes only which instance R1 picks (one item key instead of the session's starts; the end itself is A1's, verified), adds cases R1-e, R1-f, R2-d and R2-e, which run red first, and states `joinDeadline`'s conversion through #1302's `TransportAdapter.nanoseconds` and `TurnInstant + Duration`, which #1302's tests cover (`hugeDurationClamps`, `farFutureDeadlineWaits`, `passedInstantExpiresAtFiling`).

Probes: none — the code-round edit corrects m5's row (no kill claimed, an equivalent mutant on one actor) after reading `answerJoinBudget`; nothing in the design changed.

Throwaway branch `probe/1295-join-start-end` (`9f442e4b`, on main `1dcf935f`, never merged). It adds `flowEnd(where:skippingCommitted:)`, roughly as §1 describes, and a probe query that ends a session's join starts not yet granted. The raw lines are in `Notes/plans/probes/2026-12-11-join-start-end/P1-P2-A1-A2-flow-end.out`, and the source and diff in `Notes/plans/probes/2026-12-11-join-start-end/P1-P2-A1-A2-flow-end.swift`.

- **P1: a pick before its commit ends (verified).** An instance parked at a gate: `answer=landShuttingDown`, reservations 1→0, no record left.
- **P2: today's `flowEnd(where:)` ends a pick past its commit (verified).** The insert committed (`committed=[1]`) and the worker was out: the end released its acquire at once (reservations 1→0, records 0) while the worker's link was still open. That is why the adapter's end needs `skippingCommitted`: a granted start's body runs in the adapter's own task, and freeing its lanes would run the next item beside it.
- **P2b: with `skippingCommitted`, a pick past its commit is kept and reported (verified).** `skipped=1 reservations=1 records=1`; after the worker returned, `answer=success 1`.
- **A1: the adapter's end of a queued start (verified).** Before the end, the start (item 4) was queued behind the held owner (`owner=3 queue=[4]`). The end skipped none and left `.membership`'s queue empty with the owner still held. `admitJoin` returned nil (`refused=1`). After the owner's release: `joins=1` (s1's only) and every lane free.
- **A2: a granted start is kept (verified).** Held at `.joinStartEntry`: `skipped=1`, lanes still held; released, its join ran (`JoinResult(p3, …)`, `joins=1`).
- **FlowEngineRuleTests with the parameter defaulted: 104 passed (verified).** Today's callers are unchanged.
- **Assumptions, pinned by the red-first cases:**
  - the router's answer stays single in both orders of the admission's nil and the expiry's resume (R1-d);
  - R2's direct-caller bound (R2-a), which rests on #1291's verified gate and exit (#1302's P1 to P4 and its tests).
