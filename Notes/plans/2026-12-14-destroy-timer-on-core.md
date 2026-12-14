# Plan: the empty-room destroy timer on a core timer key (#1446, F6d D6)

Rev 0, plan only. Base: main at 95d81b1d. `git log --grep '#1446' origin/main` finds no commit that does this work; its only hit, 95d81b1d (#1484), only mentions the issue.

Inputs:
- #1446;
- F6d's plan (`2026-12-13-f6d-loops-on-core-timers.md`), D5 (the loops' key and its end) and D6 (this timer left for a follow-up);
- #1428 option 2 (a core timer per key);
- B3-3d PR 1c (`2026-12-13-b3-3d-one-join-chain.md`, § Pull requests);
- related: #110 (staggering this delay), #1306 (a land never destroyed when empty).

Abbreviations, all under `Sources/SwiftStateTree/Runtime/`:
- **LK** is `LandKeeper.swift`;
- **KM** is `KeeperMachine.swift`;
- **KJF** is `KeeperJoinFlow.swift`;
- **KTS** is `KeeperTurnSide.swift`;
- **LLT** is `LiveLandTurns.swift`.

Lines are main's at 95d81b1d (P1–P4).

## 1. Today (P1)

**The timer.**
- A body that leaves the land empty calls `scheduleDestroyIfNeeded` (LK:5098). That replaces the side's `DestroyTicket` (KTS:258, `replaceDestroyTicket`, which cancels the old ticket's Task) and stages a Task at the flush.
- The Task sleeps `safeTaskSleep(for: delay)` (LK:7901), passes the hold `.destroyTimerFired` (LK:7906), then calls the side's `destroyTimerTarget` (LK:1069).
- The target hops to the core: `LiveLandTurns.destroyTimerFired` (LLT:389), then the core input `.destroyTimerFired(ticket)` (KM:302).
- The step (KM:824–860) drains only while `ticket` is still the side's current one. Otherwise:
  - a stale ticket drains nothing;
  - a room held by a reservation, a leave in flight or a join in flight sets `destroyFiringIgnored` (KM:848).

  The step's caller, the Task, parks in `drainEnded` when the step drains. So `destroyTimerForTesting()?.value` (LK:579) waits for the destruction.

**The ticket's job.** A fire is a Task that can already be on its way when a rejoin cancels the ticket, or a later leave replaces it. The ticket check in the core's step is what keeps that stale fire from draining a rejoined room (the doc comment at LK:7869–7872).

**Arm sites** (P1):
- LK:5193, a leave without OnLeave;
- LK:5314, a tick land's leave;
- KM:900, a join whose resolvers' failure ended it;
- KM:3731, a leave's continuation.

**Re-arm sites,** after an ignored firing: LK:5093 (`rearmDestroyAfterIgnoredFiring`), from LK:6534 (a leave's apply) and KM:1425 (the join rows' end hook).

**Cancel sites:**
- KJF:600, the join commit's insert;
- KM:1953, the drain flow's start;
- LK:6821, `drainBegin`;
- KM:1678, the core's end;
- LLT:358, the core's release (`cancelDestroyTimerAtRelease`);
- LK:1345, the keeper's deinit.

**Two paths.** Only a `.live` keeper is built on the core (LK:1035). A reevaluation keeper runs the same bodies on the actor path, where the Task reports to `LandKeeper.destroyTimerFired` (LK:3045, with its own ticket check), not to a core input.

## 2. Design

### D1. A key of its own

`KeeperKey.destroyTimer`, a sibling of `.loops` (KM:19). It is live from an arm to the fire's step, a cancel, the drain's start, the failure teardown or the core's end.

The core's key timer does exactly what the ticket does by hand. Its contract (`SwiftStateTurns/Turn.swift:242–244`, P2):
- one timer per key, and a new one replaces it;
- ending or superseding the key drops the timer, "also when its fire is already on its way";
- a timer on a key that isn't live is a no-op.

F6d relies on the same contract for the loops (its probes P1–P2 at ffa1f7a0: equal-instant timers, and a superseded key's fire dropped). **Verified** by those probes and the contract; F6d's rows pin it in use.

### D2. What replaces the ticket

**Core path:** the key's liveness. Each operation maps over as follows:

| Today | On the core |
|---|---|
| arm (`replaceDestroyTicket` + the staged Task) | `turn.start(.destroyTimer)`, then `turn.timer(at: turn.now + delay, for: .destroyTimer, .destroyTimerFired)`. A new `start` supersedes, so a re-arm drops the old fire, as `replaceDestroyTicket` cancels the old Task |
| cancel (`cancelDestroy`) | `turn.end(.destroyTimer)` |
| the fire's ticket check (KM:831–834) | gone: a fire reaches the step only while the key is live with that timer, so the current-ticket test is true by construction. `.destroyTimerFired` loses its payload |

**What stays:**
- `destroyFiringIgnored`;
- the step's emptiness and in-flight checks (KM:844).

The step ends the key at a fire: a one-shot timer, so a later arm starts it fresh.

**Bodies can't reach `turn`.** The arm and cancel sites run in model bodies that hold the side and outputs, not the turn (P1: `scheduleDestroyIfNeeded(behavior, &side, &outputs)`). So:
- a body records an intent on the model: `destroyTimerIntent: .arm(Duration) | .cancel`, the last one wins within a step;
- `endOfStep` (KM:1395, the one end every step runs, P1: its three callers KM:1158, 1806, 2751) applies the intent to `turn` and clears it.

`scheduleDestroyIfNeeded` keeps its decision (not draining, empty, a configured delay) and sets `.arm(delay)` in place of the ticket and the staged Task. `cancelDestroy` sets `.cancel`.

The intent is applied in the same step as the body that set it, before the step ends. So no other step sees a half-armed state. That is the reentrancy rule's shape: decided and applied in one turn. **Assumption** (row e2): every arm or cancel site's body runs in a step that reaches `endOfStep`. P1 lists the three callers. e2 checks the arm from a join-flow link (KM:900), the one site that runs inside a flow frame.

**The actor path (reevaluation) keeps its Task and its ticket** until #612 moves that keeper. `DestroyTicket`, the actor half of `scheduleDestroyIfNeeded`, and LK:3045 stay. What goes is the core half:
- the side's `destroyTimerTarget`;
- `LLT.destroyTimerFired`;
- `.destroyTimerFired`'s ticket;
- KM:1678's cancel and LLT:358's release cancel: the core's end and release drop the key's timer.

### D3. Where the key ends

- **A rejoin:** the join commit's insert, KJF:600 → `.cancel`.
- **The drain:** the drain flow's start, KM:1953 → `.cancel`. Its actor twin, LK:6821, keeps `cancelDestroy`.
- **A land failure:** `startFailureTeardownIfNeeded` ends `.destroyTimer` beside `endLoops`, as F6d D5 did for the loops. Today a failure reaches the drain's cancel through the teardown. Ending it at the teardown's one request point doesn't depend on that path. **Assumption**, row e4.
- **The core's end and release:** `endAll` ends every key (KM:1678's comment already relies on the core's end).

### D4. Tests: the destroy timer on a manual clock

`destroyTimerForTesting() -> Task?` has no meaning on the core path once there is no Task. It is replaced, on the core path, by `destroyDeadlineForTesting() -> TurnInstant?`, the key's armed instant. A row then:
- builds its keeper under `KeeperTurnClock.$forNewKeepers` with a manual clock (LK:1090, `LandLoopPhase.swift:54`; P2);
- advances the clock to the deadline;
- awaits `.awaitDrained`, where it awaited the Task's value before.

The actor path's accessor stays for reevaluation rows.

Rows that read the timer today (P3) number 68 hits in 15 files:

| File | Hits |
|---|---|
| `LandDSLTests` | 13 |
| `KeeperCorePathTests` | 12 |
| `JoinTakeoverStep6Tests` | 9 |
| `KeeperCoreDifferentialTests` | 5 |
| `EmptyRoomTimerLeaveInFlightTests` | 5 |
| `ShutdownTurnTests` | 5 |
| others | 1–4 each |

#1446 names two of them, in `KeeperCorePathTests`:
- :2025, "A closed intake still admits the empty-room timer's firing, which drains the room". The firing becomes a clock advance, and the row checks that the key's control input passes a closed intake as the ticket's input did. **Assumption** until its run: a timer's input is a control input (`Turn.swift:242`, "steps as a control input"), and control inputs pass a closed intake.
- :2047, "A destroy-timer firing after the core ended returns, and the end cancels the armed timer". It becomes "after the core ended, the key's timer is gone (`liveDeadlinesForTesting` 0) and no fire steps".

Lands that only set a delay and let a real clock run it (27 files, P3, e.g. `LandManagerTests`, `GracefulShutdownTests`) keep the default `SystemTurnClock` and need no change. The core's timer runs on it as F6d's loops do.

The rows of `KeeperCoreDifferentialTests` compare the core with the actor path. A reevaluation (actor) twin and a live (core) twin now differ in how a timer is held. Those rows compare outcomes (drained or not), not the hold. **Assumption**, checked when the PR runs them; any row that compares the hold itself is named in the PR.

### D5. The reentrancy notes

Three notes describe the ticket's role:
- the `DestroyTicket` doc (LK:122–125);
- the timer's doc (LK:7869–7872);
- the core step's comments (KM:831–834).

On the core path they are replaced by one note at `KeeperKey.destroyTimer`: "a fire already on its way is dropped with the key". The actor path's notes stay, and say "the reevaluation keeper's".

`CLAUDE.md`'s rule text names no destroy timer, so it doesn't change.

## 3. New rows

| Row | What it pins |
|---|---|
| e1 | A rejoin during the delay: arm, rejoin (KJF:600's `.cancel`), advance past the deadline → no drain, `liveDeadlinesForTesting` without the key. Today's stale-ticket case, on the key. Mutant M1: KJF:600's cancel removed → red |
| e2 | A join whose resolvers fail arms from the flow frame (KM:900): the deadline is set after the step |
| e3 | A re-arm supersedes: two leaves empty the room at t0 and t1, and the room drains at t1 + delay, not t0 + delay. Mutant M2: arm without `start` (`timer` only, on a live key): the same, so M2 should survive. M3: the arm skipped when the key is live → red |
| e4 | A failure during the delay: no drain from the timer after the teardown. Mutant M4: the teardown's end removed → red only if the failure doesn't reach the drain's cancel. That settles D3's assumption either way, and the PR body says which |
| e5 | The ignored firing re-arms: a leave in flight at the deadline, then its end → a new deadline at end + delay (today's #1167 row, on the clock) |

## 4. B3-3d PR 1c next door

1c (Code-1) edits the keeper's join admission and its attempt lifecycle. Three of this plan's sites are in that code (P4):
- KJF:600, the commit's insert, where 1c's admission and failure-mail check after OnJoin also live;
- KM:899–900, the join-result arm in the `.flowStep` handler;
- KM:1421–1425, the join rows' end hook in `endOfStep`, next to the attempt's end that 1c changes.

Each of the three edits here is one line: a call that becomes an intent. The real change is elsewhere:
- the new key;
- `endOfStep`'s apply;
- the fire step;
- LLT;
- the side;
- tests.

**Order: this PR lands after 1c,** and rebases its three one-line edits onto 1c's code. If 1c moves KJF:600's insert or KM:1421's hook, the edit follows the call (`cancelDestroy` → the intent), not the line. This PR adds nothing to 1c's code paths besides those three calls. It touches neither the keeper's mail nor `JoinAttemptEnd`.

## Probes

- `Notes/plans/probes/2026-12-14-destroy-timer-on-core/P1-destroy-timer-sites.sh` (`.out`):
  - the ticket, the Task, the hop and the core input;
  - every arm, re-arm, cancel and ignored-firing site;
  - which keepers take the core;
  - `endOfStep`'s callers.

  Answers §1, D2's "bodies can't reach `turn`", and D3.
- `Notes/plans/probes/2026-12-14-destroy-timer-on-core/P2-turn-timer-and-loops.sh` (`.out`): the core's key-timer contract (`Turn.swift:242–244`), F6d's `.loops` use of it, and the manual-clock hook. Answers D1 and D4's clock. The dropped-fire behavior itself is F6d's probe P1–P2 (`Notes/plans/probes/2026-12-13-f6d-loops-on-core-timers/P1-P2-equal-instant-timers.md`, at ffa1f7a0).
- `Notes/plans/probes/2026-12-14-destroy-timer-on-core/P3-rows.sh` (`.out`): the rows that read the timer, by file, and the lands that set a delay. Answers D4's inventory.
- `Notes/plans/probes/2026-12-14-destroy-timer-on-core/P4-join-overlap.sh` (`.out`): the three sites in the join code. Answers §4.

Assumptions, each with the row that settles it:
- every arm or cancel body's step reaches `endOfStep` (e2);
- a land failure needs the teardown's own end (e4);
- the key's fire passes a closed intake (:2025's rewrite);
- the differential rows compare outcomes only (their run).

No build ran for this plan (plan only, by dispatch).

## Pull requests

- **One PR, "Run the empty-room destroy timer on a core timer key (#1446)",** after B3-3d PR 1c (§4). It carries:
  - D1–D3 on the core path;
  - D4's test accessor and the rows moved to a manual clock;
  - D5's notes;
  - rows e1–e5;
  - mutants M1–M4, for the cloud.

  It closes #1446. It is one PR because the key, the intent and the rows only work together.
