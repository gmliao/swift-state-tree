# B3-3d: one join chain with `keeperJoin`, `compensate` and the void flag (#546), and #1428's choice for the join's two Tasks

Rev 0, plan only. Base: main at d6fc92e1. Claims are marked (V) verified, by P1 or by the cited line read at d6fc92e1, or (A) assumption, with its first check.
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

So B3-3d's keeper-side change is small. The flag and its reads are in the join flow since F1/F2. Past the commit, the admission is the adapter's in-step `isLive` check (TA:2639, P1 F5), and it refuses a voided attempt. What is left is the adapter's side: one chain, one place that files the compensation, and the two Tasks.

## 2. Decisions

### D1. The chain takes only the session lane (joins leave the land lane)

**Change.** The join chain takes the session lane only. It doesn't take `.membership`. The lane is held from the begin until `bind` ends, keeper join included.

**Why the land lane can go.** A single chain holds every hold it took until it ends (P1 F1). With today's lane links, the land-wide lane would then stay held across the keeper's CanJoin resolvers: head-of-line blocking for every other session's disconnect, join and registration in the land. That is exactly what the B3 plan removes (§3.1: "Only per-session order is needed", P1 F1). The land lane's own doc names it an interim that joins leave "at B3-2" (AdapterMachine.swift:194). They didn't, and B3-3d is where they do.

**What still orders.** What the land lane ordered across sessions is #234's start order and registrations against other sessions' joins (AdapterMachine.swift:190-193). The B3 plan rev 4 moved that to the router's attempt number (row b), which also fences the keeper's intake takeover.

**First check (A).** The attempt-number fence refuses an older attempt's intake after a newer one's. Check it before the first code: case r6, red if the fence is missing.

### D2. One chain: `lane` → `keeperJoin` → `compensate` → `transport` → `bind` → outbox

- **`keeperJoin`** is a `.prepare` link whose request is the keeper join. Its worker calls `keeper.makeJoin`, with the attempt number and the void flag as `attemptEnded`. It awaits the intake, then the outcome, and returns the outcome as the link's result. No `interimAct` is involved: the handle never leaves the worker.
  - **Deadline.** The link's `deadline:` is the join budget. Its abandon (`handleAbandoned`) sets the void flag, and the keeper reads it at its next seam.
  - **Late result.** A result after the abandon (`handleLateResult`) files the same leave that `compensate` would, so one leave per inserted entry.
- **`compensate`** is a validate, run in the result's step. It evaluates `bind`'s validate on the model (attempt live, session's ticket current, entry generation the one inserted). When `bind` would refuse an inserted entry, it files `leaveEntry(P, generation)` and ends the chain refused. Otherwise it yields the admitted entry.
  - This one link replaces the five `leaveGeneration` sites and the three end-chain calls (§1). The session lane is held from `compensate` to `bind`, so the only thing that can change between them is the void flag, set from a control step.
  - `bind`'s refusal on that flag files the same leave. One leave helper is shared by `compensate`, `bind`'s refusal and the late result. It is filed in a step as an owed call, so it isn't a worker act.
- **`transport` and `bind`** are as B3-4 leaves them. B3-4 (the transport's synchronous map write and the bind in the admission step) lands first (§5). If B3-4 hasn't landed, `transport` stays the worker's `mapSession` and `bind` keeps `joinEndBind`'s undo, minus its `leaveGeneration`.
- **The leave `compensate` files** runs as the keeper's leave flow (`leaveEntry` → `leaveBegin` → `leaveDriveOrFlow`). After #1439 (F4c) it is the only leave (P1 F8: `KeeperLeavePath` is still on main). B3-3d lands after #1439. Its rows count OnLeave applications, so they hold on either path.
- **Removed:** the start and end chains, `joinStartAct`, the completion Task, `pendingJoinStarts`/`pendingJoinEnds` (the chain's value carries them), `endJoin`, `joinEndDecide`/`joinEndAdmit` and their `needsEntryRead` read (#1333 removes the fallback first, §5).
- **ActFreeze.** The count falls from 17 (P1 F9) by the start's act and the end chain's acts: :445, :449, :487, :491, :498, :527 and the leave helper's :548. That is 7, so the pin becomes 10 (A: each site's removal is counted in the PR's diff).

### D3. #1428 for the join's two Tasks

| Task | Today | B3-3d | #1428 kind |
|---|---|---|---|
| item 5: the completion Task (`pendingJoinStarts[*].completion`, TA:3161) | an adapter Task that awaits the keeper's outcome and begins the end chain | **gone**: the outcome is `keeperJoin`'s request result. The engine owns its worker, its deadline (abandon) and its late result | a request: neither option 1 nor 2. The engine's request table is the owner |
| item 4: the flip timeout (`waiter.timeout`, TA:2231) | a sleeping Task, then the `flipTimeout` chain | **a core timer** on the adapter's core: key `.flipTimer(SessionID)`, armed by the admission's mail, ended by the flip and by a supersede | option 2 through the core's timer table, as F6d chose for the loops |

**The flip timer in detail** (V for the API, P1 F6):

- **Turn's rules.** `Turn.timer(at:for:_:)` keeps one timer per key and drops it when the key ends, "also when its fire is already on its way". It does nothing on a key that isn't live, and it traps when a link is deciding.
- **Where it's armed.** The admission runs inside the keeper's step, on the adapter's executor (`assumeIsolated`), and can't enter the adapter's core. It posts a mail, as the keeper's entry notices do (`post(.entryInserted…)`, TA:1378). The B3 plan's row d already routes the joining record through "the keeper's admission mail". The mail's step starts the key (`turn.start(.flipTimer(s))`) and arms it at the attempt's deadline (`joinDeadline ?? now + JoinTimeoutConfig.budget`, as `startJoinWaiter` computes it today).
- **When it fires.** It steps `.flipTimerWake(s, ticket)`, which begins today's `flipTimeout` chain. Its `timeOutJoin` already checks the ticket.
- **How it ends.** The flip's sync commit ends the key with `turn.end`, and so do a supersede (`resolve(.superseded)`) and the session's end. A fire that's already on its way is dropped with the key.
- **Gains.** No Task. A test advances the core's clock instead of setting `flipTimeoutForTesting`, which removes `joinFlipTimeoutForTesting`'s sleep path (A: that each test using it can move to the clock; P2 lists them before the code).

**The tension to decide (Q1).** #1428's criterion (maintainer, 2026-12-13): "A request is never the vehicle for an effect: it's for uncertainty settled before the decision." `keeperJoin` is a request whose work has an effect: the keeper inserts an entry. The B3 plan's row f and §2.4 chose this shape on purpose, as a saga step whose effect `compensate` undoes. The alternative keeps the criterion:

- **Shape B.** The start chain commits the keeper join as an owed command, made by the host after the commit. The keeper's join answer comes back as adapter mail, from the keeper's answer step through a new port call, like the entry notices. That mail begins a second chain, `compensate` → `bind`, which takes the session lane again.
- **What B costs:** two chains and a second lane wait. `bind` still needs a refusal leave, because the lane is free between the two chains. It needs a new keeper → adapter port call. And the intake order rests on the attempt fence alone (D1's check), not on a held lane.
- **What B gains:** no effect from a request, and no adapter Task or worker at all.

## 3. Test rows (red first)

The B3-3 plan's §2.4 rows:

- **r1 `disconnectDuringKeeperJoinAfterInsertLeavesOnce`.** Hold `keeperJoin`'s worker after the keeper's insert, then disconnect. Expect one OnLeave, no bind, and the lane freed.
- **r2 `teardownWithKeeperJoinHeldAfterInsert`.** The same hold, then a teardown. Expect one OnLeave from the drain or `compensate`, never two, and no bind. This row also checks §1's missing teardown setter.
- **r3 `voidBeforeKickSparesIncumbent`.** An incumbent is on s1. Void P's join on s2 before its begin step. Expect no kick, and s1 stays. Expected green on arrival (the begin read, Flow.swift:1612). It stays as the characterization row.
- **r4 `lateResultFilesOneLeave`.** `keeperJoin`'s deadline abandons the request, then the keeper inserts. Expect the late result to file one leave and one OnLeave.

This plan's additions:

- **r5 `voidBetweenSupersedeAndResolveInsertsNothing`** (the B3-3 plan's rev 0.1 Review row). Void at a hold between the intake's supersede and `resolve`. Expect no reservation and no insert.
- **r6 `olderAttemptsIntakeAfterNewerIsRefused`** (D1's first check). Two attempts on one session, the older one's intake held past the newer one's. Expect the older one refused at intake.
- **r7 `slowCanJoinDoesntHoldAnotherSessionsDisconnect`** (D1). Hold s1's CanJoin resolver. s2's disconnect runs to its end.
- **r8 `flipTimerFiresOnTheCoreClock` and `flipEndsTheFlipTimer`** (D3). Advance the clock past the deadline and expect one `flipTimeout`. Flip first and expect no timeout and the key ended.
- **Census rows.** No `Task {` in `startJoinWaiter` or `makeJoinStart`. `pendingJoinStarts` is gone. The ActFreeze pin is lowered (D2).

Test forms:
- Interleavings use holds (`HoldPoints`, `TestGate`), never timing.
- r1, r2, r4 and r5 count OnLeave applications on the leave flow.
- Mutants for review:
  - `compensate` files no leave: r1 goes red.
  - the late result files no leave: r4 goes red.
  - the timer isn't ended at the flip: r8 goes red.
  - the chain still takes `.membership`: r7 goes red.

## 4. Questions

- **Q1 (maintainer, through Main).** `keeperJoin` as a request whose effect `compensate` undoes (§2.4's shape, D2), or Shape B (§2's "The tension")? *Recommended: D2, with a written exception to #1428's criterion for a compensated saga step.*
  - D2 keeps the reviewed shape: one lane hold from the keeper join to `bind`, and one place that files the compensation.
  - Shape B spreads the compensation back over two chains, which is what B3-3d set out to remove.
  - If the maintainer picks Shape B, §2 D2 and D3's item 5 change to: an owed command, plus the keeper's answer mail.
- **Q2 (Review).** Is the flip timer's key per session (`.flipTimer(SessionID)`, one waiter per session today, `joinWaiters`) or per attempt? *Recommended: per session, with the ticket in the wake input. That matches `joinWaiters`' keying and lets a supersede end it by session.*

## 5. Order

The inventory's §5 PR order, checked at d6fc92e1:

1. #1333 steps 2-3, which remove `joinEndAdmit`'s fallback.
2. #1439 (F4c, open), so the leave flow is the only leave.
3. B3-3c (#1346, draft).
4. B3-4: the bind in the admission step.
5. **B3-3d.**

B3-3d needs the first two. It can land before B3-4 with D2's fallback for `transport` and `bind`, at the cost of reworking `bind` twice. The recommendation is after B3-4.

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

P2, the list of tests that set `joinFlipTimeoutForTesting`, is due before code (D3's assumption). It isn't load-bearing for the plan's shape.

## Pull requests

- **PR 1 (B3-3d), after #1333's steps 2-3 and #1439 (recommended after B3-4).** D1–D3 and rows r1–r8 with the census rows, red first, full track. Commits: (1) the red rows; (2) the flip timer on the adapter's core (D3 item 4), which stands alone; (3) the one chain with `keeperJoin` and `compensate`, the session lane only (D1, D2, D3 item 5); (4) the removals and the ActFreeze pin.
