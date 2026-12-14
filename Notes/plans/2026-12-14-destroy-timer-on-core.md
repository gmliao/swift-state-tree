# Plan: the empty-room destroy timer on a core timer key (#1446, F6d D6)

Rev 1, plan only. Rev 1 folds in Review's NOT GO on rev 0 (1c69e1e95):
- must 1: the intent's consumer, applied once at every entry's end, after its last producer, with a pending arm dropped once the land ended, is draining or failed (D2);
- must 2: the test recipe, advance → drain started → drained (D4);
- the shoulds: the inventory and the differential's ticket witnesses (D4), rows e3 and e4 rebuilt against their mutants with ordering rows (§3), the deadline's origin (D2);
- the nits: the drain's end point, the release, the accessor, the reevaluation branch, "verified", and 1c (D1–D3, §4).

Rev 0 was the first draft. Base: main at 95d81b1d. `git log --grep '#1446' origin/main` finds no commit that does this work; its only hit, 95d81b1d (#1484), only mentions the issue.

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

F6d relies on the same contract for the loops. Its probes P1–P2 at ffa1f7a0 exercise equal-instant timers and a superseded key's fire dropped. Rev 1 (nit): that is what is **verified**, the contract's behavior on the loops' key. This key's arm and cancel sites are not exercised by those probes; rows e1–e5 and o1–o3 cover them (§3).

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

**Bodies can't reach `turn`.** The arm and cancel sites run in model bodies that hold the side and outputs, not the turn (P1: `scheduleDestroyIfNeeded(behavior, &side, &outputs)`). So a body records an intent on the side, and one consumer applies it:
- **The intent.** `destroyTimerIntent: .arm(Duration) | .cancel` on the side, set by the core half of `scheduleDestroyIfNeeded` and of `cancelDestroy`. Within one entry the last one wins.
- **The reevaluation branch** (rev 1, nit). `scheduleDestroyIfNeeded` branches on the path first, before any ticket is issued. On the core path it sets the intent and returns. On the actor path it keeps today's `replaceDestroyTicket` and staged Task (LK:5114–5125 today branch on `destroyTimerTarget` after the ticket is issued; that order goes).

**The consumer (rev 1, must 1).**
- **One function, `applyDestroyTimerIntent(&turn)`.** It takes the pending intent and clears it, then:
  - `.cancel`: `turn.end(.destroyTimer)`;
  - `.arm(delay)`: **dropped** when the land is failed, a drain was requested or has started, or `.land` isn't live. Otherwise `turn.start(.destroyTimer)` and `turn.timer(at: turn.now + delay, for: .destroyTimer, .destroyTimerFired)`.

  A dropped arm is what keeps a timer from coming back after the teardown ended the key in the same step. `startFailureTeardownIfNeeded` returns at once once `drainRequested` is set (KM:3200, P5), so nothing else would end it again.
- **Its place in `endOfStep`:** after its last producer and after the second teardown request. `endOfStep` requests the teardown at KM:1405, runs the join rows' re-arm at KM:1425, and requests the teardown again at KM:1441 (P5). The apply goes right after KM:1441. An arm that the re-arm at :1425 produced on a land the second request then failed is dropped by the rule above.
- **The entries that don't reach `endOfStep`** (P5). The core has five entries: `handle`, `handleMail`, `handleAbandoned`, `handleLateResult` and `handleWaitEnded`. `endOfStep` runs from `handle`'s epilogue (KM:1158, 1806) and from `runEntryEndingFailedStep` (KM:2751) only when the entry failed the land (KM:2732–2754). So `handleAbandoned` and `handleWaitEnded` without a failure, and a refused `handle`, don't reach it. A join flow's links can run in `handleWaitEnded`: a released instance resumes in a later step through `flowWaitEnded` (KM:1408's comment, KM:3526). Those links include the takeover's `leaveBegin` (KJF:441–443, which can arm) and the commit's insert (KJF:600, a cancel). Rev 0's "every site reaches `endOfStep`" was false, so rev 1 doesn't rely on it:
  - `handleWaitEnded` and `handleAbandoned` call `applyDestroyTimerIntent` at their end, after `runEntryEndingFailedStep` returns, whether or not it ran `endOfStep`. When it did, the intent is already clear.
  - A refused `handle` runs no body, so it sets no intent. The apply in `handle`'s epilogue covers the rest.
  - `handleMail` (it takes mail and queues inputs) and `handleLateResult` (it only retires a closed request, `flowRouteLate`) run no body. A **debug assert** at the end of each says no intent is pending: if a later change runs a body there, the assert fails instead of the intent leaking to the next entry.
  - A debug assert at the end of every entry, after its apply, pins "no intent outlives its entry".

**The deadline's origin (rev 1, should).** `turn.now` is the batch's cached sample (`Turn.swift:29–33`, "read at most once per batch", P5). Today's Task starts `sleep(for: delay)` only after the flush (LK:5114–5125, 7901). So a batch-relative deadline is earlier by the batch's length, which for this delay changes no behavior. **Chosen: batch-relative**, stated in the key's doc. With a manual clock the instant is exact: rows read it as the arming batch's `now + delay` (e3, e5).

**One fire, then the key ends.** The fire's step ends the key whatever it decides, so a later arm starts it fresh. `destroyFiringIgnored` keeps its two resets (rev 1, should): a cancel (`cancelDestroy`, KTS:250–254) and a new arm (KTS:258–263, today inside `replaceDestroyTicket`). On the core path both move into the intent's setters, since `replaceDestroyTicket` no longer runs there. Its reader, the re-arm after an ignored firing (LK:5092–5093, called from LK:6534 and KM:1425), stays as is.

**The actor path (reevaluation) keeps its Task and its ticket** until #612 moves that keeper. `DestroyTicket`, the actor half of `scheduleDestroyIfNeeded`, and LK:3045 stay. What goes is the core half:
- the side's `destroyTimerTarget`;
- `LLT.destroyTimerFired`;
- `.destroyTimerFired`'s ticket;
- KM:1678's cancel and LLT:358's release cancel. The core's end drops the key's timer through `endAll`. Its release goes through `TurnCore.deinit`, which cancels the sleeper (`sleeper?.cancel()`, TurnCore:496–499; rev 1 nit), not through `endAll`. Row r1 keeps the release case.

### D3. Where the key ends

- **A rejoin:** the join commit's insert, KJF:600 → `.cancel`.
- **The drain:** the drain flow's start, `drainFlowStart` (KM:1951–1954) → `.cancel`. Rev 1 (nit) chooses it over the drain's claim (`.drainStart`'s first step, KM:1096–1107), as today's cancel is there. A hold separates the two. A fire in that window steps with `drainRequested` already set, so `startDrainIfIdle` starts nothing new; row o3 pins it. Its actor twin, LK:6821, keeps `cancelDestroy`.
- **A land failure:** `startFailureTeardownIfNeeded` ends `.destroyTimer` beside `endLoops`, as F6d D5 did for the loops, and the consumer drops a pending arm on a failed land (D2). Today a failure reaches the drain's cancel through the teardown. Ending the key at the teardown's request point doesn't depend on that path. Row e4 reads the key between the two (§3).
- **The core's end and release:** `endAll` ends every key (KM:1678's comment already relies on the core's end).

### D4. Tests: the destroy timer on a manual clock

**The accessor** (rev 1, nit). `destroyTimerForTesting() -> Task?` has no meaning on the core path once there is no Task. On the core path it is replaced by `destroyDeadlineForTesting() -> TurnInstant?`: this key's armed instant, not `liveDeadlinesForTesting`, which counts every key. The actor path's accessor stays for reevaluation rows.

**The recipe (rev 1, must 2).** A clock advance only makes the timer's wake due. The fire then steps later, as its own control input. `.awaitDrained` answers at once while no drain is requested (KM:1064, P5), so a row that advances and then awaits it can read before the fire has stepped. That is #614's flake, which `EmptyRoomTimerLeaveInFlightTests:182–189` documents and avoids. Every row that expects a drain:
1. builds its keeper under `KeeperTurnClock.$forNewKeepers` with a manual clock (LK:1090, `LandLoopPhase.swift:54`; P2);
2. advances the clock to the deadline;
3. awaits `waitUntilDrainStartedForTesting()` (LK:435), bounded by `raceDeadline`;
4. awaits `waitUntilDrained()` (LK:420), bounded by `raceDeadline`.

A row that expects **no** drain (e1, e4, o1) waits on an event, never on a quiet period. That event is the fire step's own count: `destroyTimerFiresForTesting`, a counter the fire step bumps whatever it decides, awaited with the core's test wait (`.awaitTest`, KM:334). Where no fire must happen at all (the key was ended), the row reads `destroyDeadlineForTesting() == nil` and the key's liveness after the step that ended it.

**The inventory (rev 1, should; P3, P5).**
- 35 test lines call `destroyTimerForTesting()`.
- 104 test lines name `destroyTicket`, `destroyTimer` or `DestroyTicket`.
- 27 files set a destroy delay. They overlap the 15 files that read the timer, and only those 15 change.

The lines rev 0's count missed, which inject, probe or hold the ticket (Review's list), each move to the key:
- `KeeperCorePathTests:303, 2035, 2057`;
- `InitAndDrainSegmentTests:686, 703, 887, 898`;
- `KeeperCensusTests:188–189, 401–402`;
- `PrologueR2RowsTests:64, 126`;
- `PrologueR3RowsTests:124, 166, 169`;
- `ShutdownTurnTests:439, 461, 501–526, 657`;
- `JoinTakeoverStep6Tests:762–783`. This row relies on the Task's identity, so it becomes a deadline comparison: a re-arm changes the deadline, while a kept timer keeps it.

**The differential (rev 1, should).** Rev 0's "they compare outcomes only" was false. `KeeperCoreDifferentialTests` (P5):
- reads `holdsDestroyTicket` (:1226, :1281, :1311, :1866);
- keeps the last ticket (`keepLastDestroyTicketForTesting`, :879);
- drives `.destroyTimerFired(ticket)` (:6251);
- has a destroy-timer case on the hold (:1849–1895).

Each gets a core-side witness:
- the core twin's "armed" is `destroyDeadlineForTesting() != nil`, and its "cleared" is `nil`. The actor twin keeps `holdsDestroyTicket`. The differential's read compares the two booleans, not the mechanism;
- :6251's drive becomes a clock advance to the deadline on the core twin, with the recipe above. The actor twin keeps its ticketed input;
- :1849–1895's case keeps its question (did the join clear the timer) on both witnesses.

**`KeeperCorePathTests`' two named rows.**
- :2025, "A closed intake still admits the empty-room timer's firing, which drains the room": the firing becomes a clock advance, and the recipe above. **Assumption** until its run: a timer's input is a control input (`Turn.swift:242`), and control inputs pass a closed intake.
- :2047, "A destroy-timer firing after the core ended returns, and the end cancels the armed timer": after the core ended, `destroyDeadlineForTesting() == nil`, and no fire steps (the fire count stays).

Lands that only set a delay and let a real clock run it keep the default `SystemTurnClock` and need no change.

### D5. The reentrancy notes

Three notes describe the ticket's role:
- the `DestroyTicket` doc (LK:122–125);
- the timer's doc (LK:7869–7872);
- the core step's comments (KM:831–834).

On the core path they are replaced by one note at `KeeperKey.destroyTimer`: "a fire already on its way is dropped with the key". The actor path's notes stay, and say "the reevaluation keeper's".

`CLAUDE.md`'s rule text names no destroy timer, so it doesn't change.

## 3. New rows

Rev 1 (should): e3 and e4 are rebuilt so their mutants can show, and o1–o3 add deterministic orders. Every "drains" row uses D4's recipe; every "no drain" row waits on the fire count.

| Row | What it pins | Mutant |
|---|---|---|
| e1 | A rejoin during the delay. Arm, rejoin (KJF:600's `.cancel`), advance past the deadline: `destroyDeadlineForTesting() == nil` after the commit's step, and no fire. Today's stale-ticket case, on the key | M1: KJF:600's cancel removed → the fire steps: red |
| e2 | A join whose resolvers fail arms from a flow frame (KM:900). After that step the deadline is the step batch's `now + delay`. Also once with the join's link resumed in `handleWaitEnded`, which pins the entry-end apply (D2) | M1b: the apply at `handleWaitEnded`'s end removed → the debug assert fires, and no deadline: red |
| e3 | A re-arm on a **live** key supersedes. Arm at t0 (the room empties). At t1 a join whose resolvers fail re-arms (KM:900): no player came back, so nothing cancelled the key. The deadline moves from t0 + delay to t1 + delay. Advance to t0 + delay: no fire. At t1 + delay: the drain (recipe) | M3: the arm skipped while the key is live → the deadline stays t0 + delay: red. M2 (`timer` without `start` on a live key): **equivalent**, as `Turn.swift`'s rule makes a new timer replace the old one on the same key, with the same instant |
| e4 | A failure during the delay, read between the teardown's request and the drain's start. Hold `.failureTeardown` before `.drainStart`, then read the key there: not live, no deadline | M4: the teardown's end removed → at the hold the key is still live: red. Without the hold, the drain's own cancel (KM:1951–1954) and `endAll` would mask M4 |
| e4b | Arm and fail in the same step: no key and no deadline after the step | M4b: the consumer's "drop an arm on a failed land" removed → a deadline after the step: red |
| e5 | The ignored firing re-arms. A leave is in flight at the deadline: the fire count rises, there's no drain, and `destroyFiringIgnored` is set. At the leave's end the new deadline is that step's `now + delay` (today's #1167 row, on the clock) | none new: today's #1167 rows' mutants carry over |
| o1 | A commit before a due wake is delivered (`HeldTurnClock`). The deadline passes but the wake is held. A rejoin commits (the key ends), then the wake is released: no fire step | M1 |
| o2 | A fire while a leave is in flight is ignored, and the leave's end re-arms (e5's order, with the wake held until the leave's resolver is held) | the #1167 mutants |
| o3 | A fire in the window between the drain's claim and `drainFlowStart` (a hold between them): the fire steps, starts nothing new, and the one drain finishes | M5: the fire step drains without checking `drainRequested` → a second drain start: red |
| r1 | The core's release with an armed key: the keeper is released and no fire steps (`TurnCore.deinit` cancels the sleeper) | none (a release row) |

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

**Order: this PR lands after 1c,** and rebases its three one-line edits onto 1c's code. If 1c moves KJF:600's insert or KM:1421's hook, the edit follows the call (`cancelDestroy` → the intent), not the line. This PR adds nothing to 1c's code paths besides those three calls and the entry-end applies in `handleWaitEnded` and `handleAbandoned` (D2). It touches neither the keeper's mail nor `JoinAttemptEnd`.

**Rev 1 (nit): rechecked by meaning after 1c's rebase.** When 1c merges, this plan's code PR regenerates P1 and P4 at that main and checks three things:
- the commit still cancels in the insert's step;
- a failed join's arm still runs in the `.flowStep` handler or in a link that `handleWaitEnded` resumes, both covered by D2's applies;
- the join rows' end hook still precedes the second teardown request.

If 1c adds an entry that runs join bodies, that entry gets the same apply and assert.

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
- `Notes/plans/probes/2026-12-14-destroy-timer-on-core/P5-entries-and-recipe.sh` (`.out`), rev 1:
  - the core's five entries, and which end through `endOfStep`;
  - `endOfStep`'s two teardown requests (KM:1405, 1441) with the re-arm (KM:1425) between them;
  - a released flow instance resuming in `handleWaitEnded`;
  - the teardown's early return once a drain was requested;
  - the drain's claim and `drainFlowStart`'s cancel;
  - `.awaitDrained`'s immediate answer with no drain requested;
  - the waits and the held clock a row uses;
  - the turn's batch-cached `now`;
  - the test-line counts;
  - the differential's ticket witnesses and fire input.

  Answers D2's consumer and the deadline's origin, D3's drain point, D4's recipe, inventory and differential, and §3's orders.

Assumptions, each with the row that settles it:
- the entry-end applies and asserts cover every entry that runs an arm or cancel body (e2's two cases, and the debug asserts in every row that runs);
- the teardown's own end of the key is observable at the `.failureTeardown` hold (e4);
- an arm and a failure in one step leave no key (e4b);
- the key's fire passes a closed intake (:2025's rewrite);
- a fire between the drain's claim and `drainFlowStart` starts nothing new (o3).

Rev 0's assumption that the differential rows compare outcomes only was false. D4 names the ticket witnesses and their core-side replacements.

No build ran for this plan (plan only, by dispatch).

## Pull requests

- **One PR, "Run the empty-room destroy timer on a core timer key (#1446)",** after B3-3d PR 1c (§4). It carries:
  - D1–D3 on the core path;
  - D2's consumer, with its applies and debug asserts at every entry's end;
  - D4's test accessor, the fire count, and the rows moved to a manual clock with the recipe, the differential's witnesses included;
  - D5's notes;
  - rows e1–e5, e4b, o1–o3 and r1;
  - mutants M1, M1b, M3, M4, M4b and M5 for the cloud (M2 is listed as equivalent).

  It closes #1446. It is one PR because the key, the intent and the rows only work together.
