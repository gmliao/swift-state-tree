# B3-3d: the keeper join's answer as one re-reading step, the void flag (#546), and #1428's choice for the join's two Tasks

Rev 3a, plan only (rev 3 GO with two shoulds, folded: the admission never runs nested in an adapter step, and the admission mail goes out for every inserted entry, §2 D2c; rev 2 NOT GO, Review round 2: where the admission's reads live, §2 D2c; rounds 0 and 1 NOT GO; all answered in §6). Base: main at 1c63cafc (rev 0 read d6fc92e1; #1439 merged since, so the leave flow is the only leave). Rev 1 replaced rev 0's one chain with Shape B′ (§2 D2), after an exit table showed every exit of the chain needs a leave owner that an exit hook can't be (P2 E1). Rev 2 posts the router's answer from the one place every keeper join end passes (P3 K1). **Rev 3 moves the compensation back to a mail step, plainly**: under B3 the state the admission re-reads and the bind writes is the adapter core's model, which a keeper step can read but not write (P4 H4, H5), so the bind and the leave are decided in the admission mail's step. That step is the next adapter entry's first act, so no engine seam and no adapter writer comes between (D2c).
Inputs:
- `2026-12-11-b3-3-flip-and-initial-sync.md` rev 0.4 §2.4 (on #1346's branch), which this plan carries out;
- `2026-12-10-b3-membership-on-the-core.md` rev 4: row f, §3.1 lanes, §3.3 compensation;
- #1428 (host resources) and its 2026-12-13 criteria;
- `2026-12-13-f6d-loops-on-core-timers.md` §4 (a timer is option 2 through the core's timer table);
- the §6 adapter premise inventory (2026-12-13), whose §1b, §4 and §5 Q2, Q3, Q6 and Q9 this plan answers.

## 1. Today

A router join runs as two adapter chains with two Tasks between them (V, P1 F2, F6):

- **The start** (`joinStart`, Flows:517-541): the lane links, then `run` (the commit), then `start`.
  - `start` is a worker `interimAct`, `joinStartAct` (:527). It runs the checks, writes the attempt's record and calls `keeper.makeJoin`, then awaits the handle's intake (`waitForIntake`, :528).
  - `makeJoinStart` (TA:3161) also starts **the completion Task**: it awaits `handle.outcome()` and calls `endJoin`, which begins the end chain (#1428 item 5).
- **The end** (`joinEnd`, Flows:441-505): the lane links again, then:
  - `decide`: `joinEndDecide` and `joinEndAdmit`, plus an entry read when `needsEntryRead`;
  - `transport` (`mapSession`);
  - `bind` (the commit): `joinEndBind`, and the undo acts when the session closed;
  - `finish`.
- **The hand-written compensation** (V, P1 F7). The end chain files `leaveEntry(generation)` from five places that set `leaveGeneration` (TA:3300, :3346, :3373, :3414, :3443) and from three calls (Flows:452, :484, :489).
- **The flip timeout** (V, P1 F6): `startJoinWaiter` arms **a sleeping Task** (`waiter.timeout`, TA:2231) that then begins the `flipTimeout` chain (#1428 item 4). `startJoinWaiter` is reached from the keeper's in-step admission (`admitJoiningSessionInStep` → `admitJoiningSessionIsolated`, TA:2636).
- **Lanes** (V, P1 F1). Both chains take the session lane and the land-wide `.membership` lane in their first links. The engine releases an acquired hold only where an instance ends: all six `flowReleaseAcquired` sites in Flow.swift are exits. The start therefore holds both lanes until the keeper's intake, and the end chain takes them again.

**The void flag already exists, under another name** (V, P1 F3, F4). The keeper's join flow registers the join's caller flag, `callerCancelled`:

```
callerCancellation?.isSet || attemptEnded?()
```

`attemptEnded` is the adapter's `JoinAttemptEnd.isEnded` (KeeperJoinTypes:44, KeeperMachine:3600).

- **Where the engine reads it.** It reads the flag with the commit-aware predicate (Flow.swift:2209-2212): at the begin, before link 0 (:1612), so a void set by then means no intake and no kick; at a parked wake (:1729, :1756), which covers the `takeover` gate; at every pre-commit seam (:2251-2259), which covers `resolve`; and at a worker's act (:3236). It never reads it past the commit (:2211).
- **Who sets it** (P1 F4):
  - the router's disconnect: `markEnded`, LandRouter:423;
  - the budget's expiry: `markEnded` before the keeper join starts (TA:2326), a handle cancel after (TA:2316);
  - the adapter's disconnect: a handle cancel in `disconnectDetach`, TA:1560;
  - a close the transport can't follow with a disconnect: `markJoinAttemptClosed`, TA:2532.
- **What is missing (A).** A teardown setter: the inventory found none for a started join, and a teardown relies on the keeper's drain. First check: row r2 below, red first.

So B3-3d's keeper-side change is small. The flag and its reads are in the join flow since F1/F2. Past the commit, the admission is the adapter's in-step `isLive` check (TA:2639, P1 F5), and it refuses a voided attempt. What is left: the keeper's one answer notice (D2), and on the adapter's side one step that binds or files the compensation, and the two Tasks.

## 2. Decisions

### D1. The chain takes only the session lane (joins leave the land lane)

**Change.** The join's chain takes the session lane only. It doesn't take `.membership`. Under B′ (D2) the start chain holds it from its begin to its commit; the answer's step takes no lane (D2's row r10 says what the lane still orders).

**Why the land lane can go.** A single chain holds every hold it took until it ends (P1 F1). With today's lane links, the land-wide lane would then stay held across the keeper's CanJoin resolvers: head-of-line blocking for every other session's disconnect, join and registration in the land. That is exactly what the B3 plan removes (§3.1: "Only per-session order is needed", P1 F1). The land lane's own doc names it an interim that joins leave "at B3-2" (AdapterMachine.swift:194). They didn't, and B3-3d is where they do.

**What still orders.** What the land lane ordered across sessions is #234's start order and registrations against other sessions' joins (AdapterMachine.swift:190-193). The B3 plan rev 4 moved that to the router's attempt number (row b), which also fences the keeper's intake takeover.

**First check (A).** The attempt-number fence refuses an older attempt's intake after a newer one's, on one session (r6) and across sessions for one player (r6b, Review's should: the land lane serialized exactly that case, with #234's start order and the takeover). Check both before the first code, red if the fence is missing.

### D2. Shape B′: the keeper join as the start's owed command, its answer as one re-reading step

**The shapes compared** (rev 0's D2, Shape B, and B′, Review's (c)):

| | D2 (rev 0): one chain, `keeperJoin` a request | B: owed command, answer mail begins a second chain | **B′: owed command, answer handled in one step** |
|---|---|---|---|
| the keeper join | a request's worker (an effect from a request) | an owed command after the start's commit | the same as B |
| the answer | the request's result, then `compensate`, a link | mail, which begins `compensate` → `bind` on the session lane | the admission mail's step, the adapter's next entry's first act, re-reads and binds or owes the leave (rev 3); a mail from makeJoin's task answers the router |
| engine seams between the insert and the compensation | the result step's seam checks (below) | the second chain's begin and lane wait | **none**: a mail is taken at the entry, before any input (P2 E5), and its handler is host code |
| #1428's criterion | broken (an exception needed) | kept | kept |
| adapter Tasks | none (the engine's worker) | none | none |

**D2's exit table** (Review's (a)). The exits between `keeperJoin`'s result and `compensate`'s apply, at 1c63cafc:

| Exit | Reachable? | Owner of the leave |
|---|---|---|
| the late result (abandon at the deadline, then the insert) | yes | `handleLateResult`, which gets the result's input (P2 E4): planned, r4 |
| a supersede by the membership epoch (the teardown) | yes: the chain's `.generation { membershipEpoch }`, ended by `.membershipTeardown` (P2 E3) | none in the chain: an exit hook gets the model by value and the label, not the result, and returns an answer (P2 E1), so it can't file. The teardown runs only at the land's teardown (P2 E3), so the entry ends with the land (A: r2) |
| a supersede by a newer attempt | no: the adapter's chains declare no supersede scope (P2 E8); a newer item queues on the session lane | n/a |
| the void flag as a caller flag | no: the adapter registers none (`flowCallerFlag` is `false`, P2 E2), and membership items ignore the caller's cancel (P2 E7) | n/a, as long as D2 reads the void in `compensate` instead of registering it |
| drain | no: the adapter never drains (P2 E2) | n/a |
| failure, or the adapter's end | yes | none in the chain (P2 E1); the land ends with it (A, as the teardown) |

So D2 has two exits with no owner in the chain, covered today only by "the land ends anyway", and every later seam the engine grows would add one. The saga fix (Review's (b)): the request's result carries its compensation and the machine files it on every exit after the result. That needs an engine change, since exits can't see the value (P2 E1). **B′ needs neither**: there is no seam to cover.

**B′ in detail:**
- **The start** (session lane only, D1): `lane` → `run`, the commit, which records the attempt in the model (its number, the void flag clear, `joinDeadline`, see D3) and owes the keeper join. The host makes the call after the commit (rule 6): `keeper.makeJoin(..., attemptEnded:)` with the void flag. It is synchronous and returns a handle whose Task is the keeper's (P1 F3). The start awaits nothing and holds nothing past its commit, so `waitForIntake` goes. Same-session and cross-session order then rests on the attempt fence (D1, r6, r6b), not on a held lane.
- **The answer** (rev 3, §2 D2b, D2c). Two mails, with different jobs. (1) **The admission mail**, posted in the keeper's commit step from the call that is `admitJoiningSessionInStep` today, as the B3 plan's row d already routes it (P4 H6). It is posted for **every inserted entry**, whether the read answered `.admitted` or `.notAdmitted`; a `.notAdmitted` mail is the one that owes the leave, so an entry the read refused still gets its compensation (mutant below). The in-step call itself only reads: it answers the keeper `.admitted` or `.notAdmitted` from a read of the adapter's model (P4 H4) and the void flag (H3). The mail's step, the adapter's next entry's first act, re-reads the attempt, the void flag, the session's ticket and the generation, and either binds (B3-4's writes, in an adapter step as the B3 plan has them, H7) or owes `leaveEntry(P, generation)`. (2) **The answer mail** `.joinAnswered(attempt, outcome)`, posted (no await) from the one place every end of the keeper join passes: makeJoin's task, beside its `defer { intake.fire() }` (P3 K1). Its step answers the router through the attempt's mailbox (B3-3c) and removes the attempt's record. It never binds.
- **The answer's step** (the mail, taken before any input, P2 E5). In one segment it re-reads the attempt and answers the router: joined if the admission mail's step bound it, refused otherwise. It removes the attempt's record. An inserted entry that wasn't bound was already compensated by the admission mail's step, which the mailbox delivers first (it was posted in the keeper's commit step, before makeJoin's task posted the answer; A: the mailbox is FIFO, first check r1), so this step files nothing; the one leave helper is the admission mail's. This is CLAUDE.md's reentrancy rule as written: the result comes back as a turn input whose handler re-reads the current state.
- **The late paths.** None: no request, so no abandon and no late result. The budget's expiry voids the attempt (`markEnded` and a wake, D2b) and leaves the router's answer to the answer's step. A keeper join that inserts anyway meets the void flag in its admission mail's step, which owes the leave (r4).
- **The leave** runs as the keeper's leave flow, the only leave since #1439. The rows count OnLeave applications.
- **Removed:** the end chain, `joinStartAct`, the completion Task, `pendingJoinStarts`/`pendingJoinEnds`, `endJoin`, `joinEndDecide`/`joinEndAdmit` and their `needsEntryRead` (#1333 removes the fallback first). This plan's `compensate` link goes too: the compensation is the answer step's own branch.
- **ActFreeze.** The count falls from 17 by the start's act and the end chain's acts: :445, :449, :487, :491, :498, :527, :548. It's an estimate (Review's nit); the PR's diff gives the count.

**What the session lane still orders** (Review's (c) row). Neither the admission nor the answer's step takes a lane, so a disconnect chain on the session may own the lane, or be parked, when the keeper's commit step admits. The disconnect's control step ends the session's ticket first. The admission reads the ended ticket and answers `.notAdmitted`; its mail's step binds nothing and owes the leave by generation. The disconnect's own leave names no entry, because none existed when it read. Row r10 holds that interleaving and expects exactly one OnLeave (A: whether the disconnect's player-keyed leave also removes the new entry is the row's question, red first; if it does, the disconnect's leave reads the entry by generation in its step).

### D2b. The keeper-side exit table (rev 2, Review round 1)

Every way a keeper join that the adapter started ends, whether it reaches the admission, and whether it posts `.joinAnswered` (P3):

| End of the keeper join | Admission runs? | `.joinAnswered` posted? | Owner of the router's answer, the record's removal, the leave |
|---|---|---|---|
| admitted: committed, OnJoin queued | yes, in the commit's step | yes: the reply returns through makeJoin's task (K1, K2) | the admission mail's step binds; the answer's step answers and removes |
| inserted, then voided before the admission (`.notAdmitted`) | yes | yes | the admission mail's step owes the leave; the answer's step answers refused and removes |
| refused at a validate (CanJoin, slot, identity, `sessionLeft`, drain) | no (nothing inserted) | yes: the host's reply (K4) returns through the task | the answer's step |
| voided at the begin, a wake or a pre-commit seam (`.cancelled`) | no | yes: the flow error throws through the task (K2 :200) | the answer's step |
| superseded at intake, or the land's drain | no | yes, as above | the answer's step |
| the land's failure | no | yes: the engine replies `landFailed` directly (K3), and the task throws | the answer's step; the entry, if any, ends with the land |
| `endCore` with the join parked (the `takeover` gate) | no | yes: the parked call gets `closed` and the task throws (K2 :191) | the answer's step |
| refused before intake (`queueFull`, `withdrawn`) | no | yes: the task throws (K2 :195) | the answer's step |

All ends pass makeJoin's task (K1: "on every return and throw"). That is why the post goes there and not into a host reply step: a failure and the core's end reply directly (K3), so a step-placed notice would miss them. With the post at the task, rev 1's gap closes. Today a missing answer leaves the router's attempt waiting and the `joinAttempts` record behind, because `answerJoinBudget` returns `.cancelled` and trusts the handler to answer (K6). Under B′ that handler is the answer's step, and every end reaches it.

The task is the keeper's own and was already there; it isn't an adapter resource (#1428). Its post replaces the adapter's completion Task (D3).

**The handle** (Review's should): switch the two cancel setters, the disconnect at TA:1560 and the budget at TA:2316 (with :2532's close), to `JoinAttemptEnd.markEnded()`, so the attempt's model record holds no handle. The flag alone wakes nothing, though: today the cancel's wake is a Task that sends `.joinCallerCancelled` (K5), and a join parked on a tick has no other wake (K6's comment). So the void's setter also posts a keeper mail that wakes the parked join, with no Task: the keeper's `post`, as its `landFailure` mail does. The wake decides nothing; the flag, set first, decides (A: the keeper's mail enum gains the wake; first check r12).

### D2c. Where the admission's reads live, and who writes them (rev 3, Review round 2)

Review's question: the admission re-reads the attempt, the void flag, the session's ticket and the generation in the keeper's step. Can it, once the start's commit records the attempt in the adapter core's model? **No, not for the writes. The compensation goes back to a mail step.** That step is the admission mail's (B3 plan row d, P4 H6): the adapter's next entry takes it before any input (P2 E5).

| Read or write | Today (P4) | Under B3 and B3-3d | In the keeper's step |
|---|---|---|---|
| the attempt record (live, state) | actor state `joinAttempts`, read and written through `assumeIsolated` (H1) | the adapter core's model, written by the start's commit (an adapter step) | read only (`core.read`, legal between the adapter core's steps, H4) |
| the session's ticket | actor state `sessionTickets`, ended in the disconnect's actor code (H2) | the model, ended in the disconnect's control step (B3 plan) | read only (H4) |
| the void flag | `JoinAttemptEnd`, a lock-guarded reference set by the router and the adapter (H3) | the same: its writers are the router's disconnect, the budget and the adapter's disconnect, none of them an adapter step | read (the lock) |
| the entry generation | the keeper's own value, passed in the call | the same | the argument |
| B3-4's bind (membership, tickets, the joining record) | written in the admission through `assumeIsolated` (H1) | an adapter step's apply (H7) | **can't**: a write needs an adapter step, and a `send` from a keeper step steps the adapter core at once (H5), nesting one core's step in another's |

So the decision splits. The in-step call reads, so it answers the keeper `.admitted` or `.notAdmitted`; OnJoin and the in-turn firstSync stand on that answer as they do today. The admission mail's step re-reads and is authoritative: it binds or owes the leave.

**Why no seam returns with it.** Between the keeper's post and the mail's step, the only thing that can run on the adapter is its next entry, and that entry takes the mail first (E5). The other writers of the re-read state are adapter steps under B3: the ticket's end and the attempt's record (H2, H7). So they run after the mail's step, never between. The only writer outside the adapter core is the void flag (H3). The mail's step reads it again, and a void set in between turns an `.admitted` answer into a leave: OnJoin, then one OnLeave (r1). That is the rule CLAUDE.md states, and nothing in it is an engine seam.

**The in-step read never runs inside an adapter step** (Review r3 should; P5). A `core.read` from inside the adapter core's own step traps (H4), so the admission's read needs the adapter core idle whenever a keeper step admits. An adapter step is synchronous, so the only keeper code that can run inside one is a synchronous keeper call from it, and the adapter makes three (P5 N1, all `nonisolated` on the port, N2):
- `makeJoin`, the owed command the start's commit makes. It only creates a `Task`; the keeper join, including #1431's no-resolver join that decides in its entry (`.resolved`), runs in that task after an actor hop, never on the calling stack (N3).
- `notePendingFailure`, which posts `.landFailure` mail and steps nothing (N4).
- `installEntryNoticeSink`, which stores a sink at setup (N4).
The mail step's owed `leaveEntry(P, generation)` is a command run after the step, awaited in its own task, so it doesn't step the keeper inside the adapter step either. B3-3d adds a debug assert at the admission's read (the adapter core isn't stepping) that names the cause before the read's own trap, and row r13 below.

**Before B3 moves the state.** On main the admission writes actor state in-step (H1). B3-3d lands after B3-4 (§5), which moves the bind into an adapter step. The mail-step design works in both places, so the plan doesn't depend on which slice moves the attempt record.

### D3. #1428 for the join's two Tasks

| Task | Today | B3-3d | #1428 kind |
|---|---|---|---|
| item 5: the completion Task (`pendingJoinStarts[*].completion`, TA:3161) | an adapter Task that awaits the keeper's outcome and begins the end chain | **gone**: the keeper join is the start's owed command, and its answer is adapter mail from the keeper's answer step (D2) | option 1 (an owed command) with the answer as an input: no resource left |
| item 4: the flip timeout (`waiter.timeout`, TA:2231) | a sleeping Task, then the `flipTimeout` chain | **a core timer** on the adapter's core: key `.flipTimer(SessionID)`, armed by the admission's mail, ended by the flip and by a supersede | option 2 through the core's timer table, as F6d chose for the loops |

**The flip timer in detail** (V for the API, P1 F6):

- **Turn's rules.** `Turn.timer(at:for:_:)` keeps one timer per key and drops it when the key ends, "also when its fire is already on its way". It does nothing on a key that isn't live, and it traps when a link is deciding.
- **Where it's armed.** The admission runs inside the keeper's step, on the adapter's executor (`assumeIsolated`), and can't enter the adapter's core. It posts a mail, as the keeper's entry notices do (`post(.entryInserted…)`, TA:1378). The B3 plan's row d already routes the joining record through "the keeper's admission mail". The mail's step starts the key (`turn.start(.flipTimer(s))`) and arms it at the attempt's deadline. **The contract instant** (Review's should): `joinDeadline`, computed once when the start commits (`joinDeadline ?? now + JoinTimeoutConfig.budget`, today's formula in `startJoinWaiter`, moved to the commit), kept in the attempt's model record and carried in the answer mail. The step reads no clock.
- **When it fires.** It steps `.flipTimerWake(s, ticket)`, which begins today's `flipTimeout` chain. Its `timeOutJoin` already checks the ticket.
- **How it ends.** The flip's sync commit ends the key with `turn.end`, and so do a supersede (`resolve(.superseded)`) and the session's end. A fire that's already on its way is dropped with the key.
- **Gains.** No Task. A test advances the core's clock instead of setting `flipTimeoutForTesting`, which removes `joinFlipTimeoutForTesting`'s sleep path (A: that each test using it can move to the clock; P2 lists them before the code).

**#1428's criterion** (rev 0's Q1). "A request is never the vehicle for an effect." B′ keeps it: the keeper join is an owed command, and its answer is an input. Rev 0's Q1 to the maintainer is withdrawn: no real fork remains (§4).

## 3. Test rows (red first)

The B3-3 plan's §2.4 rows:

- **r1 `disconnectDuringKeeperJoinAfterInsertLeavesOnce`.** Hold the keeper's join after its insert, before its answer, then disconnect. Expect one OnLeave, no bind, and the lane freed.
- **r2 `teardownWithKeeperJoinHeldAfterInsert`.** The same hold, then a teardown. Expect at most one OnLeave, from the drain or the admission mail's leave, never two, and no bind. This row also checks §1's missing teardown setter.
- **r3 `voidBeforeKickSparesIncumbent`.** An incumbent is on s1. Void P's join on s2 before its begin step. Expect no kick, and s1 stays. Expected green on arrival (the begin read, Flow.swift:1612). It stays as the characterization row.
- **r4 `insertAfterTheBudgetFilesOneLeave`** (rev 0's `lateResultFilesOneLeave`; B′ has no request). The budget expires and voids the attempt while the keeper's join is held before its insert's admission. Release it: the admission answers `.notAdmitted` and its mail's step owes one leave, with one OnLeave and no bind; the answer's step answers the router once.

This plan's additions:

- **r5 `voidBetweenSupersedeAndResolveInsertsNothing`** (the B3-3 plan's rev 0.1 Review row). Void at a hold between the intake's supersede and `resolve`. Expect no reservation and no insert.
- **r6 `olderAttemptsIntakeAfterNewerIsRefused`** (D1's first check). Two attempts on one session, the older one's intake held past the newer one's. Expect the older one refused at intake.
- **r6b `olderCrossSessionIntakeIsRefusedAndSparesTheNewer`** (Review's should, D1). Player P on s1 and s2. Hold s1's older intake past s2's newer one. Expect s1's refused, s2's entry kept, and no kick of s2.
- **r7 `slowCanJoinDoesntHoldAnotherSessionsDisconnect`** (D1). Hold s1's CanJoin resolver. s2's disconnect runs to its end.
- **r8 `flipTimerFiresOnTheCoreClock` and `flipEndsTheFlipTimer`** (D3). Advance the clock past the deadline and expect one `flipTimeout`. Flip first and expect no timeout and the key ended.
- **r9 `oldAttemptsFireInFlightDoesntTimeOutTheNew`** (Review's should, Q2). Hold the old attempt's timer fire on its way (a hold at the wake's step). A new attempt on the same session arms. Release: no timeout of the new attempt. This is proved here with the hold, not by inheritance from F6d's P2.
- **r11 `endCoreWithTheJoinParkedAnswersTheRouterOnce`** (Review round 1). Park the join at the `takeover` gate, then `endCore`. Expect one `.joinAnswered` (`closed`), the router answered once, and the attempt's record removed.
- **r12 `voidWakesAJoinParkedOnATick`** (D2b's handle). A join is parked waiting for a tick; the budget voids it with `markEnded` and the wake mail. Expect it to end at the wake, without a tick, answered refused.
- **r10 `disconnectOnTheLaneWhileTheAdmissionRunsLeavesOnce`** (Review's (c), D2). A disconnect chain owns the session lane, held at its keeper leave, when the keeper's commit step admits the join. Expect no bind and exactly one OnLeave.
- **r13 `noResolverJoinAdmitsWithNoAdapterStepOnTheStack`** (Review r3 should, D2c). A land with no join resolvers, so the join decides in its entry (#1431's `.resolved` path). Start the join from an adapter step's owed command. Expect the admission's read to succeed (no debug assert, no trap), one OnJoin, the bind in the mail's step, and the router answered once.
- **Census rows.** No `Task {` in `startJoinWaiter` or `makeJoinStart`. `pendingJoinStarts` is gone. The ActFreeze pin is lowered (D2).

Test forms:
- Interleavings use holds (`HoldPoints`, `TestGate`), never timing.
- r1, r2, r4, r5 and r10 count OnLeave applications on the leave flow.
- Mutants for review:
  - the admission mail's step binds without re-reading the ticket: r1 and r10 go red.
  - the admission mail's step ignores the void flag: r4 goes red.
  - no admission mail on `.notAdmitted` (posted only when the read admitted): r4 goes red (no leave, OnJoin with no OnLeave), and r10 with it.
  - the answer mail is posted from the host's reply step instead of makeJoin's task: r11 goes red.
  - the timer isn't ended at the flip: r8 goes red.
  - the chain still takes `.membership`: r7 goes red.

## 4. Questions

- **Rev 0's Q1 (maintainer): withdrawn.** B′ keeps #1428's criterion and has no seam between the insert and its compensation, so no fork is left to ask about. If Review prefers D2 anyway, D2 needs the engine change in §2 D2 (the result carries its compensation, filed on every later exit), and that would go to the maintainer.
- **Q2 (Review, answered).** The flip timer's key is per session, with the ticket in the wake. Row r9 covers an old fire in flight.
- **Q3 (Review, answered; rev 3).** One in-step call, the admission, with no default (#240's direction): it reads, answers the keeper and posts the admission mail, whose step binds or owes the leave. The router's answer isn't an in-step call: it is the mail from makeJoin's task (D2b), because some ends never reach a host step (K3).

## 5. Order

The inventory's §5 PR order, checked at 1c63cafc:

1. #1333 steps 2-3, which remove `joinEndAdmit`'s fallback.
2. #1439 (F4c): merged, so the leave flow is the only leave.
3. B3-3c (#1346, draft).
4. B3-4: the bind in the admission step.
5. **B3-3d.**

B3-3d needs #1333. B′ needs B3-4's bind in a step: **B3-3d lands after B3-4** (rev 0 allowed before; B′ doesn't).

## Probes

`Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P1-reads.sh`, output `P1-reads.out`, run with git grep at d6fc92e1, with no build. It reads:
- F1: the lanes a join takes, the land lane's doc and the B3 plan's lane rule, and the engine's six hold-release sites, all at exits;
- F2: the split at the intake and the completion Task;
- F3: the caller flag's definition and its engine read sites, commit-aware;
- F4: the flag's setters;
- F5: the in-step admission;
- F6: the two Tasks, `Turn.timer`'s rules, the lag timer and the entry-notice post;
- F7: the `leaveGeneration` filings;
- F8: the drive leave still present;
- F9: the ActFreeze pin, 17.

Rev 1: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P2-exits.sh`, output `P2-exits.out`, git grep at 1c63cafc, no build. It reads:
- E1: an exit hook's signature, `(M, String) -> FlowExit`: no instance value, no model write;
- E2: the adapter's `flowCallerFlag` and `flowIsDraining`, both `false`;
- E3: the membership epoch fence and the teardown that ends it, at the land's teardown only;
- E4: `handleLateResult` receives the input;
- E5: a mail is taken at the entry, and the keeper's entry notices are adapter mail;
- E6: the keeper's join answers through its host, and the in-step admission;
- E7: membership items ignore the caller's cancel;
- E8: zero `supersedes:` in the adapter's chains.

Rev 2: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P3-keeper-ends.sh`, output `P3-keeper-ends.out`, git grep at 1c63cafc, no build. It reads:
- K1: makeJoin's task, which fires on every return and throw;
- K2: the join's await and its ends (the join's lines are KeeperOwner :185–:200; the other matches are other calls');
- K3: the engine's direct `landFailed` replies;
- K4: the host-routed replies;
- K5: the cancel's Task wake;
- K6: the budget's handle cancel;
- K7: the outcome's fields.

Rev 3: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P4-homes.sh`, output `P4-homes.out`, git grep at 1c63cafc, no build. It reads:
- H1: the admission reads and writes actor state through `assumeIsolated` (`joinAttempts`);
- H2: `sessionTickets` is actor state, ended in `endSessionOwnState`;
- H3: `JoinAttemptEnd` is lock-guarded;
- H4: `TurnCore.read` works between steps and nests;
- H5: `send` steps an idle core at once;
- H6: the B3 plan's row d, the admission as mail;
- H7: the B3 plan's bind apply.

Rev 3a: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P5-nesting.sh`, output `P5-nesting.out`, git grep at 1c63cafc, no build. It reads:
- N1: every keeper call the adapter makes without `await` (three);
- N2: the port marks them `nonisolated`;
- N3: `makeJoin` creates a `Task` and runs the join in it;
- N4: `notePendingFailure` posts mail; `installEntryNoticeSink` stores a sink.

The list of tests that set `joinFlipTimeoutForTesting` is due before code (D3's assumption). It isn't load-bearing for the plan's shape.

## Pull requests

- **PR 1 (B3-3d), after #1333's steps 2-3 and B3-4.** D1–D3 and rows r1–r12 with the census rows, red first, full track. Commits: (1) the red rows; (2) the flip timer on the adapter's core (D3 item 4), which stands alone; (3) the start's owed keeper join, the admission's bind-or-leave, the answer mail from makeJoin's task and its step, the void's wake mail, with the session lane only (D1, D2, D3 item 5); (4) the removals and the ActFreeze pin.

## 6. Review on rev 0 (#1444)

- **Must-fix (an owner for every exit after the result).** §2 D2's exit table, backed by P2. Two exits have no owner inside the chain, and an exit hook can't be one (E1). Rev 1 takes B′, which has no seam. The saga fix stays on record as D2's price.
- **Should (cross-session row):** r6b.
- **Should (the deadline instant):** `joinDeadline` is computed at the start's commit and carried in the mail (D3).
- **Should (an old fire in flight):** r9.
- **Nit (ActFreeze):** kept as an estimate.

Round 1 (rev 1, NOT GO):
- **Must-fix (the keeper-side mirror):** §2 D2b's table, backed by P3. Every end passes makeJoin's task, so the answer mail is posted there, and the router's answer and the record's removal always have the answer's step as owner. The compensation moved into the admission (the insert's own step). Row r11 covers `endCore` with the join parked.
- **Should (the handle):** `markEnded` plus a keeper wake mail, so the attempt's record holds no handle (D2b). Row r12.
- **Should (Q3):** one in-step admission with no default; the answer is the task's mail (§4).

Round 2 (rev 2, NOT GO):
- **Must-fix (where the admission's reads live):** §2 D2c, backed by P4. A keeper step can read the adapter core's model but can't write it (H4, H5), and B3 puts the bind's writes in an adapter step (H7). So the compensation goes back to the admission mail's step (B3 row d, H6). No engine seam and no adapter writer comes between the post and that step: the mail is taken first, and the re-read state's writers are adapter steps. The one outside writer, the void flag, is read again there.

Round 3 (rev 3, GO with two shoulds, folded in rev 3a):
- **Should (nesting):** D2c's "never inside an adapter step", backed by P5: the adapter's only synchronous keeper calls are `makeJoin` (a `Task`, so #1431's no-resolver join decides off the stack), a mail post and a sink install; plus a debug assert and r13.
- **Should (every inserted entry):** the admission mail is posted for `.admitted` and `.notAdmitted` alike, and a `.notAdmitted` one owes the leave; mutant "no mail on `.notAdmitted`" turns r4 and r10 red.
