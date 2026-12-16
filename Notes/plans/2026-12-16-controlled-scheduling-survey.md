# Controlled scheduling for our tests: a survey and four probes

Status: rev 0.2.3 (0.2.3: P3's release cost. 0.2.2: 0.2.2: serial runs of the settle build are green 3 of 3, so its writer-delay failure needs parallel rows; no process-wide state found in the settle; cause open, and the scoping rule recorded. 0.2.1: the writer-delay reruns implicate the settle build; (b) is conditional on their attribution). Rev 0.2 (Review's GO at rev 0.1 with four shoulds, folded: S1 the JoinFlip attribution, S2 the repo's test clocks, S3 P4's in-flight cases for #1623 and #1625, S4 the decisions up front and the repository sources), survey and recommendation only; no Sources change is proposed for merge here. Written against main ca33e7d64; the probes ran on the bases each names (2e175ea9c, a3eadc917, #1609's head d1cce9a22). Gate: Review, then the maintainer.

## Question

Our concurrency tests order work by hand: a hold point at an `await` (`HoldPoints`, `TestGate`), an idle wait for an executor (`waitForOutboundIdleForTesting`, `waitForJoinAnswerOwedIdleForTesting`), or a census that pins a rule by reading source. Should they move to a controlled scheduler, one that chooses the order instead of the test, and how much would that pay?

Today's failures split three ways, and the answer differs for each:

- **(a) Two legitimate orders.** Both orders are correct, and the row must cover both (#1610's :215, the join answer against a retire). A scheduler that enumerates orders fits here.
- **(b) A read before an executor finished.** The row reads a counter while a Task outside the turn core still holds work (#1612's `sentBefore`, :1588's owed calls, #1598, #1154). One settle that covers the core and every executor fits here.
- **(c) A rule kept by convention, not by structure.** #1609's "a renewed ticket ends the inbound queue" is pinned by a census of source sites. An invariant checked after each step fits here (#1382).

A fourth question came with the two cores that now exchange mail:

- **(d) Composition.** The adapter and the keeper each run a turn core; the bugs between them (#1069, a lost notice, 2e's cell, #548, #1610) need an invariant over both cores plus the mail in flight.

## Decisions for the maintainer

1. **Adopt the settle helper (part b), with the park rule?** Recommended once one open result is attributed: under the writer delay the probe's settle build failed the suite's other JoinFlip rows in 2 of 4 runs, against 0 of 4 on main (P1). Cost: two read-only counters in Sources, one helper in TestSupport, and one rule (a hand-placed hold parks through `KeeperTestPort.park`, or the core settle reports `hung`). Test-only, so it can go whenever a Code slot is free.
2. **Per-step invariants (parts c and d)?** Recommended, in two steps: (d)'s cross-core check now, as the acceptance check for #1623 (the retire) and #1622 (the relist); (c)'s for #1609's rule only after #1312's later steps move the session tickets onto the adapter's core. Cost: debug-only checks, about 3 µs each in debug (P3).
3. **A scheduler harness for chosen rows (part a)?** Recommended last, after two core hooks: an "input queued" report and edge wakes as choices. Cost: four DEBUG hooks in `TurnActor` (ForTesting +4) plus those two; seeded random or PCT, about 0.2 s a run. Its first row: P2's order no row covers.

Order against the main line (Review): (b) any time; (d) with #1623 and #1622; (c) after #1312's ticket move; (a) last.

## Recommendation

**Partial.** In order of cost against payoff:

1. **(b) first, once its open result is explained: one settle helper.** It removes the class of bug #1612 and :1588 had (a read before an executor finished) with no change to Sources beyond two read-only counters. It needs one rule: a hand-placed hold must park through `KeeperTestPort.park`, or a settle that includes the core reports `hung` (P1).
2. **(c) and (d): invariants checked at every step, debug builds only.** P4's cross-core invariant found #1069's gap and S2's lost notice at the step that made each, with no hold. P3's missed M8: the rule's state is half in the core and half in the adapter actor, so the step that breaks it isn't a core step. Invariants pay where the core owns the state, which argues for moving the session tickets into the adapter's core (#1312's later steps) before relying on one for #1609's rule; until then the census stays. Cost: about 3 µs a check in debug (P3).
3. **(a) a scheduler at the core's input level, for chosen rows only.** It reaches orders a hand-placed hold would have to name, but only inside the core: the writer, the send drain, owed calls and NIO stay outside, and so does an input queued behind a held worker unless the core reports its arrival, and so does an edge wake, which kept #1613's afterTheClose order out of reach in 127 runs (P2). It staged, in its first random seed, an order no row covers (P2, finding 3). Use random or PCT order with a fixed seed budget, not DFS (P2's numbers).

How they fit together: the scheduler chooses the order, the invariants judge every state on the way, and the settle decides when a run is over. One harness holds all three; each works alone.

If the maintainer adopts any part, the unsuitable-to-pause list below is empty today, so nothing is paused first; the next step is a plan per part: the settle helper and its park rule, a scheduler harness whose first row is P2's uncovered order, and the per-step checks once the tickets move.

## Sources read in the repository

| Source | What it says here |
|---|---|
| `Notes/solutions/2026-11-05-hold-points-not-timing-in-race-tests.md` | Today's rule: force an interleaving with a hold, never timing. A scheduler replaces the hold where it reaches; it doesn't bring timing back |
| `Notes/solutions/2026-11-17-a-hang-guard-in-a-task-group-waits-for-the-hang.md`, `2026-11-21-a-hang-bound-cannot-end-a-wait-that-ignores-cancellation.md` | P2's first build hit exactly this with `EventLog.waitFor` (#1624) |
| `Notes/solutions/2026-11-26-a-harness-that-stands-in-for-the-loops-must-start-each-phase-with-an-idle-writer.md`, `2026-11-28-a-fast-read-must-hold-every-worker-that-can-change-it.md` | Part (b)'s class: a read before an executor finished |
| `Notes/solutions/2026-12-15-a-no-fire-witness-after-a-held-clock-advance-reads-the-key-table.md` (#1578) | The held clock's park count, for a scheduler that advances it |
| The owed-wait entries of 2e (#1588, #1606) | Why `waitForJoinAnswerOwedIdleForTesting` exists; P1 folds it into one settle |
| #1154 (`KeeperTestPort.settle`, `KeeperModel.harnessSettle`) | The core half of P1's settle, and its park rule |
| #1598 | The perturbation-mode proposal; P1's delay probes are its manual form, and :1192 is its kind of row |
| #1382 | Per-step model invariants: parts (c) and (d) |

## Prior art

Each line is cited in the sources list at the end; "not found" means the source didn't say.

| Tool | What it controls | Exploration | Replay | Cost to adopt |
|---|---|---|---|---|
| Coyote / P# | Task, actor and lock scheduling; declared random choices; mock timers | Portfolio: random, PCT (`priorityChangeBound` 10), delay bounding (10), DFS, Q-learning; `--max-steps` 10,000 unfair / 100,000 fair | `.trace` file or seed | Binary rewrite; every source of nondeterminism declared; uncontrolled concurrency is an error |
| P | Communicating state machines, unbounded FIFO queues | One checker; the default is random with a printed seed | `*.schedule` file | Loss and bounds are user code (`if($) send`) |
| Concuerror | Erlang processes, message send and delivery | Optimal DPOR; depth bound 500 events; delay and BPOR bounds | Printed trace; a replay command not found | Automatic instrumentation; no NIFs |
| PULSE | Erlang processes; per sender-receiver FIFO queues | Uniform random, no bound; the test input shrinks, not the schedule | Seed | Instrumenting compiler |
| FoundationDB simulation | Network, disk, time, PRNG, faults | Seeded discrete-event simulation, buggify points, swarm | Seed | Every component written in Flow; non-Flow code can't be tested |
| TigerBeetle VOPR | Clock, network, disk stubbed | Seeded fault parameters | Seed plus commit | Deterministic by design, static allocation |
| TLA+ / TLC | A model, not the code: state plus in-flight messages | BFS (shortest counterexample), DFID, random simulation; queues bounded by `CONSTRAINT` | The counterexample | A second description of the system |
| Akka BehaviorTestKit, elm-program-test | One behaviour's inputs and effects, synchronously | One scripted order | The test script | Effects as data |
| `withMainSerialExecutor` | Every Task on one serial executor | One order, no exploration | Implicit | A private runtime hook; not on Windows, Android or WASI |
| tokio loom | Threads and atomics through loom's types | Exhaustive DPOR, preemption bound 2–3 ("enough to catch most bugs") | Checkpoint file | `cfg(loom)` types |

**What they share.** Every controlled scheduler controls only what runs through it: Coyote reports uncontrolled concurrency as an error, PULSE leaves uninstrumented processes running free, FoundationDB rewrote ZooKeeper in Flow to test it, and loom says code without its types "is invisible to loom". The same holds here: a scheduler over the turn core sees the core's inputs and workers, not the Tasks around them (see Coverage).

**How they bound the search.** DFS with DPOR (Concuerror, loom) enumerates; it pays when the tree is small and orders commute. Random (PULSE, Coyote's default portfolio, P) samples with no structural bound. PCT gives a probability: with n threads and k steps, a bug of depth d is found in one run with probability at least 1/(n·k^(d−1)) (Burckhardt et al., ASPLOS 2010). Preemption or delay bounds of 2–3 (loom, Coyote) cap the deviations from a default order.

**Which bound fits us.** A turn core's test case has few choice points (P2 saw 9–11) with 1–3 options each, so a full tree is small in principle; P2's DFS still never reached the second order within 67 runs, because DFS varies the last choices first and the order that matters is decided by the first one. Random or PCT at d=1–2 reached both orders quickly (P2). For our rows: PCT, d ≤ 2, a fixed seed list per row, the seed in the failure message.

**Composition (part d).** P and Coyote run one scheduler over every machine's queue: the only cross-queue choice is which machine steps next, and each machine dequeues in FIFO order (P's dequeue is deterministic: the first event not deferred in its state). TLA+ makes in-flight messages part of the state: `TwoPhase.tla` keeps a `msgs` set; `AlternatingBit.tla` keeps per-channel sequences with loss as an explicit action (`Lose(q)`), bounded for checking by `CONSTRAINT Len(q) ≤ N`. Paxos's `Inv` quantifies over `msgs`, so a message in flight constrains its sender's state; that is the form P4's invariant takes. None of the cited systems has a bounded queue that drops on overflow built in: P and Coyote model loss as a random guard around a send, TLA+ as a `Lose` action. Our mailbox drops by a deterministic rule (a full ring), so a joint model makes the drop part of the step, not a free choice, and the invariant needs a third case: the drop recorded and a recovery pending.

## Inventory

Measured on main a3eadc917 with `grep` (files with a match / uses). "holds" counts hold-point and `TestGate` uses; "sleeps" counts files matching `Task.sleep`, `.milliseconds(` or `.seconds(` (so duration literals count too) and their sleep uses; "owed/idle waits" counts the `wait…IdleForTesting`, `waitUntilDrained` and `flushSessionQueues` calls.

| Module | @Test | holds | sleeps | withinHangBound | owed/idle waits |
|---|---|---|---|---|---|
| SwiftStateTreeNIOTests | 406 | 8/86 | 21 files/8 | 1/1 | 2/15 |
| SwiftStateTreeTestSupport | – | 1/1 | 4/5 | 1/1 | 0 |
| SwiftStateTreeTestingTests | 109 | 3/9 | 6/3 | 1/8 | 1/2 |
| SwiftStateTreeTests | 1870 | 33/117 | 99 files/34 | 21/65 | 29/112 |
| SwiftStateTreeTransportTests | 1464 | 68/1472 | 78 files/25 | 50/244 | 81/416 |
| SwiftStateTurnsTests | 733 | 0 | 42 files/6 | 0 | 0 |
| SwiftStateTurnsMacrosTests | 153 | – | 10 sleep uses | – | – |

Hold-point enum cases: `TransportAdapterHoldPoint` 37, `LandRouterHoldPoint` 24, `LandKeeperHoldPoint` 19, `LiveLandTurnsHoldPoint` 7, `LandManagerHoldPoint` 6 (93). The ForTesting ratchet's baseline: 469 declarations in 49 files.

What a scheduler could replace (assumption, from P2's reach): the holds whose only job is to order two inputs of one core or a worker against an input, which are `LiveLandTurnsHoldPoint`'s and the keeper's turn-record and failure-check holds (`.turnRecord`, `.landFailureCheck`, `.followUpWake`), about 10 cases of 93. The adapter's and the router's 61 cases hold actor code outside any core (an `await` between two segments of the adapter actor); a core-level scheduler doesn't reach them until that code runs on a core.

## Coverage: the work outside the turn core

| Executor | Where it runs | A core-level scheduler reaches it? | What it would need |
|---|---|---|---|
| Keeper workers (`TurnActor.launch`: the drain flow, owed effects) | A `Task` per effect, completed into the core | Yes: P2 holds each worker's start and return | The DEBUG hooks P2 adds (`onWorkerStartHold…`, `onWorkerReturnHold…`) |
| An input queued behind a held worker | The core's `queued` FIFO | No: it launches no worker, so the scheduler can't tell it arrived (P2's 60 s) | An "input queued" hook on the core |
| The adapter actor's own code between awaits | The adapter actor (the keeper's executor) | No | Moving that code onto the adapter's core (#1312's direction) |
| Outbound writer (#1612) | `OutboundWriter`'s `Task` | No | Treat it as an executor the settle waits for (P1), or run it as a core effect |
| WebSocket send drain (:656) | A per-session `AsyncStream` drain Task in `WebSocketTransport` | No | Settle via `flushSessionQueues` (P1) |
| Join answer's owed calls (:1588) | Adapter Tasks after the reply | No | Settle via `waitForJoinAnswerOwedIdleForTesting` (P1) |
| Mailbox edge wakes | A wake `Task` per edge (`TurnMailbox.append` → `post`) | Partly: `onEdgeWakeHoldForTesting` exists | A scheduler choice per wake |
| Timers on a `TurnClock` | The keeper's core timers and its loops' phase offset and fixed-rate schedule (`KeeperTurnClock.forNewKeepers`, F6d), and the adapter's core (`TransportAdapter`'s `coreClock`) | Yes, as a choice, once the clock is held: the repo's test clocks already drive them. `HeldTurnClock` (TestSupport; 16 files, e.g. DestroyTimerOnCore, EmptyRoomTimer*, JoinTakeoverStep6, KeeperCorePath, TransportAdapterSyncLag), `ManualTickClock` (LandKeeperLoopPhaseOffsetTests) and the turns fixture's `TestClock` | A scheduler takes "advance the held clock to the next sleeper" as one more option. The trap from #1578 applies: wait for the sleep to park (`waitForParked`) before `move(to:)`, and note that it counts every park, not only the timer's (`Notes/solutions/2026-12-15-a-no-fire-witness-after-a-held-clock-advance-reads-the-key-table.md`). P1 shows the settle returns between ticks of a loop on the system clock |
| Timers on the wall clock | `safeTaskSleep` in Sources: the resolver deadline (`ResolverExecutor`), the keeper's bounded waits (`KeeperOwner`, `LandKeeper`'s hang bounds and its retry delay), `LiveLandTurns`' delayed post, the reevaluation recorder's flush, `Deadline` | No | Each would move onto the `TurnClock` first; out of scope for a test scheduler (assumption: none of them decides an order a row tests today) |
| NIO channel handlers | NIO event loops | No | Out of scope; FoundationDB's answer is a simulated network |

## Probes

All probes are throwaway spikes on local branches, never merged; each `P<n>-*.md` holds the patch and its base, each `.out` the output. Environment: the 7600X host, Docker image `keeper-step-gate:4ed5e0210b244aab174450e` (Swift 6.4.3, x86_64 Linux), debug builds unless stated, one build at a time, unloaded.

### P1: one settle over the core and every executor (part b)

- Files: `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P1-settle-all.md`, `.out`.
- What: `settleAll(keeper, adapter, webSocket?)` loops `KeeperTestPort.settle(within:)` (#1154), the owed-call wait, the writer wait and `flushSessionQueues`, then a quiet check: the core settles again at once, no owed call in flight (`joinAnswerOwedInFlightForProbe == 0`), no writer element queued (`outboundElementsForProbe == 0`). It replaced the owed-call waits at `JoinFlipBeforeCommitTests:116` (2e's row) and `RoutedJoinSupersededTests:1588`, and was added to ClosedGate's :576-class row (#1612's shape) before `sentBefore` and at the end. Two risk rows: a tick land at rest, a tick land with its loop running every 20 ms.
- Command: `bash q1603.sh <ref> <tag> 'SettleAllProbeTests@1' 'JoinFlipBeforeCommitTests@1' 'RoutedJoinSupersededTests@1' 'ClosedGatePendingFailureTests@1'` (build, then `swift test --skip-build --filter X` once each), for three refs: the patch alone, plus a 100 ms writer delay before `transport.sendSessionFrames`, plus the owed delays (#1608's three).

Results (verified, `P1-settle-all.out`; one run of each build):

| Row | No delay | Writer delay 100 ms | Owed delays |
|---|---|---|---|
| JoinFlip:116 (2e), the owed wait replaced | settled, 1 pass, green | settled, 1 pass, green | not reached: the suite failed earlier (below) |
| Routed:1588, the owed wait replaced | settled, 1 pass, green | settled, 1 pass, green | settled, 1 pass, green |
| ClosedGate :576 class, before `sentBefore` | core: **hung**; executors only: settled | the same | the same |
| ClosedGate :576 class, at the end | ended (the land failed), green | the same | the same |
| Tick land at rest (tick every hour) | settled, 0.2 ms | settled, 0.5 ms | settled, 100 ms (the owed delay) |
| Tick land running, every 20 ms | – | – | settled in 0.2 s; `round` 0 at the settle, 9 200 ms later |

Other rows in the same suites, in the builds with the delays:

- **Writer delay:** `JoinFlipBeforeCommitTests:320` ✘ (a 60 s wait for its bound arrival) and `RoutedJoinSupersededTests:1192` (r23h) ✘. On main 2e175ea9c with the same delay and no settle (the control), :1192 is red too, so it relies on the writer's timing by itself (#1598's class). JoinFlip was green in the control. **Rerun three more times each (Review S1):** with the settle, JoinFlip green, red (:91, :171 ×2, :238, :320, all 60 s waits for other rows' hold arrivals), green; main with the delay, green ×3. Counting the first runs: 2 of 4 against 0 of 4. **So under the writer delay the settle build is implicated, and not yet attributed.** Every red is in the suite's other rows, none in :116, which calls the settle; run serially (`--no-parallel`) the same build is green 3 of 3, so the failure needs the suite's rows running in parallel. What `settleAll` touches was read for process-wide state and none was found: `KeeperTestPort.settle` waits on its own keeper's core (`waitForSettle(KeeperModel.harnessSettle)`, its timer a local `Task`), the owed and writer waits are its own adapter's, the two counters are read-only, and :116's settle returned in one pass. So the cause is still open: the settle is already scoped to its fixture, and the parallel-only failure isn't explained by a shared registry, gate or count. The rule for the settle plan stands anyway: **a settle is scoped to its own fixture's cores and executors, never process-wide**; and its plan starts by reproducing this parallel-only failure (2 of 4 here) before the helper is adopted. :1192 was red 3 of 3 on both builds: the delay's own.
- **Owed delays:** `JoinFlipBeforeCommitTests` :91, :171 (×2), :238, :320 ✘, all 60 s waits, the first of them before the row that calls the settle. **Attributed (Review S1), three more runs of each build:** with the settle, green, green, red (:320, :171, :238); main with the same delays and no settle, red (:171), green, green. So the suite fails intermittently under the owed delays with or without the settle (2 of 4 runs against 1 of 4; too few to tell the rates apart): the rows' own reliance on the owed calls' timing (#1598's class), not the settle's. Run 1 of the control (one run, earlier) was green, which is why it looked like the settle at first.

Two risks, answered:

1. **A hand-placed hold hangs a settle that includes the core.** The :576-class row holds the keeper's turn record (`.turnRecord`) with a `TestGate`, which doesn't park through `KeeperTestPort.park`, so the core never counts as settled: `hung` after the 3 s bound. The executors-only settle returns. Either holds park (the harness's rule today for `.held` effects), or the settle takes an exclusion for named holds.
2. **Something that never goes idle.** A running tick land doesn't hang the settle: it returns between ticks, and the land moves on after it (`round` 0 → 9 in 200 ms). So on a tick land "settled" means "quiet now", not "quiet for good"; a row that needs the latter stops the loop or drives ticks by hand (`autoStartLoops: false`, today's harness default). No exclusion list was needed.

Probes (rev 0.2.2, Review S1): the attribution reruns (owed delays, writer delay, and the writer delay serially) are in `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P1-settle-all.out` (its last section), with the patches in `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P1-settle-all.md`.

**Verdict (b).** Adopt as a helper, with one rule. One call replaced the owed-call waits at :116 and :1588 and stayed green under both delays where those rows ran; its quiet check (owed calls, writer elements, a second core settle) is the read-after-executor guard #1612 and :1588 needed. It needs a hand-placed hold to park, or it reports `hung`; that is the rule to add. Conditional on one open result: under the owed delays the JoinFlip failures are the rows' own (main fails the same way), but under the writer delay the settle build fails the suite's other rows in 2 of 4 runs against 0 of 4 on main, not yet attributed (S1's reruns). Until that is explained, (b) is not ready to adopt.

### P2: a scheduler over the keeper's workers (part a)

- Files: `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P2-worker-scheduler.md`, `.out`.
- What: DEBUG hooks in `TurnActor.launch` hold every worker at its start and at its return; the test's scheduler releases one held worker at a time, or sends B. The case is #1610's :215 (A's answer doesn't encode, so the land fails; B's ordinary action arrives late), with no hand-placed hold. A run's outcome is the counters #1610 reads: the closed gate's drops, the intake's drops, sends, closes. Three choosers: stateless DFS (Concuerror's and loom's shape: rerun from scratch, next untried branch at the deepest point), seeded random (SplitMix64, seeds 1–20) and PCT at d=1 and d=2 (k=12, seeds 1–20 each).
- Command: `bash q1603.sh origin/probe/controlled-scheduling sched2 'ControlledSchedulingProbeTests@1'`; the DFS run is the first build of the same branch (budget 120, stopped at 67).

Results (verified, `P2-worker-scheduler.out`):

| Chooser | Runs | Time | Outcomes reached (first run) |
|---|---|---|---|
| DFS | 67 (of 120, stopped) | ~67 min (a probe artefact, below) | sends+0 (run 1), sends+1 (run 2): 1 and 66 runs |
| Random, seeds 1–20 | 20 | 4.7 s | sends+1 (seed 1), sends+0 (seed 7): 15 and 5 |
| PCT d=1, k=12 | 20 | 3.1 s | sends+1 (seed 1), sends+0 (seed 3): 10 and 10 |
| PCT d=2, k=12 | 20 | 4.4 s | sends+1 (seed 1), sends+0 (seed 3): 14 and 6 |

Every outcome had `gate+1 intake+0` and one 4016 close. Counters are read from before A, so the gate's drop may be A's own reply; they aren't the row's baselines.

Three findings:

1. **The afterTheClose order (#1613's intake+1) was never reached, by any chooser, in 127 runs.** The failure's keeper check is started by a mailbox edge wake, a `Task` the scheduler doesn't hold. While the wake is pending the scheduler sees no held worker, so B is the only option and is forced (the `1`s in each run's branching factors). A scheduler must own edge wakes to reach it. #1613's row reaches it by holding `.landFailureClose`.
2. **An input queued behind a held worker launches nothing.** When B is chosen before A's worker runs, B's call neither returns nor launches a worker: its input waits in the core's queue. The scheduler can't see that B arrived, so the probe waits out a quiet bound (`quietExpiries=1` in those runs). The first build's bound cancelled `EventLog.waitFor`, which ignores cancellation, and each such run waited the 60 s `testHangBound`; that is the DFS run's ~1 min per run. A core-level scheduler needs an "input queued" hook.
3. **An order no row stages, legal on its trail.** In 39 of the 60 random and PCT runs, B was sent before A's worker ran, and the transport got one more frame (`sends+1`); the log's `📤 Sending action response requestID=b` came after A's "did not encode". A trail with one sequence number across the keeper, the adapter and the transport (seed 1, probe branch @ 7e0a88eed) shows B's turn committed first: B's handler applied (mark 4), its sync diff (`round` = 2) was enqueued with the gate open and sent (5, 6), then A's reply closed the gate (7), the failure was noted and applied (8, 9), and B's reply was dropped at the gate (10, 11: the `gate+1`). So the extra frame is B's committed sync output, which a later failure doesn't cut (#1612's pattern), not a leak through the gate. The log line misled: `sendActionResponse` logs "Sending" before the gate check, for a reply the gate then drops. #1613's row sends B only after the failure is noted and never stages this order; the scheduler found it in its first random seed. **An order no row covers; a proposed row:** B's turn commits before A's failure is noted, so B's sync frame goes out and B's reply is dropped at the gate (`framesDroppedLandFailed` +1, one sync frame sent, B's reply absent, one 4016). It is a candidate first row for a scheduler harness: one seed stages it, with no hand-placed hold. The early "Sending" log line goes to the next adapter PR's small fixes.

DFS against random/PCT on this case: DFS varies its last choices first, and here the outcome is decided by an early choice (whether B goes before A's worker), so DFS took one run per late variant (66 of its 67 runs gave the same outcome). Random and PCT reached both outcomes in 3–7 runs, at about 0.2 s a run. PCT at d=1 split the two outcomes evenly. No chooser reached the third order, because what decides it isn't a choice the scheduler has.

**Verdict (a).** Partial. With no hand-placed hold, a worker-level scheduler reaches the orders decided by the core's own workers, and random or PCT does so in a few runs (DFS doesn't, for the order that matters here). It doesn't reach an order decided by an edge wake or an input queued behind a held worker until the core reports both as scheduler choices. On reach: of the 93 hold-point cases, the ones it could replace are the ten or so that order a worker against an input (assumption, from what this case needed). Cost: about 0.2 s a run once the quiet bound is fixed, and four DEBUG hooks in `TurnActor` (the ForTesting ratchet goes from 12 to 16 in `TurnTestHooks.swift`).

### P3: #1609's rule as an invariant after each adapter step (part c)

- Files: `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P3-inbound-ticket-invariant.md`, `.out`.
- What: on #1609's head d1cce9a22, the adapter records the session ticket each inbound queue starts under; after every core step (`flush`'s end) it checks that each session with a queue still holds that ticket. The rule: a renewed or replaced ticket ends the queue. Run once as is and once with M8 (#1609's mutant: `registerBind`'s queue end removed), each over `JoinPendingInboundTests` and the whole Transport module, with no census row consulted.
- Command: `bash q1603.sh origin/probe/invariant inv 'JoinPendingInboundTests@1' 'SwiftStateTreeTransportTests@1'`, and the same for `origin/probe/invariant-m8`.

Results (verified, `P3-inbound-ticket-invariant.out`; debug, one run each):

| Build | Filter | Checks | Violations | Rows |
|---|---|---|---|---|
| #1609's head | `JoinPendingInboundTests` | 45 | 0 | 25 green |
| #1609's head | Transport module | 3378 (avg 3.1 µs, 10 ms in all) | 0 | 1470 green, 1 known issue |
| M8 | `JoinPendingInboundTests` | 45 | **0** | `rebindEndsTheInboundQueue` ✘ (:549, :554, :555), `sessionTicketSiteCensus` ✘ (:623) |
| M8 | Transport module | 3371 | **0** | the same two rows ✘ |
| M8 + a check at the renew | `JoinPendingInboundTests` | flush 45 (a queue in 1), at the renew 2 | **2** | as above |

The per-step check missed M8, and the diagnostic says why: M8's break is made in the adapter's actor code (`registerBind` renews the session ticket, `sessionTickets.renew`), not in a core step, and no core step runs while the stale queue lives (the flush-time check saw a queue in 1 of its 45 steps). A check placed at the renew catches it at once: `queue started under s-pending@1, ticket now s-pending@2`.

Probes (rev 0.2.3): the release run is the last section of `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P3-inbound-ticket-invariant.out`.

**Verdict (c).** Partial, and an argument for #1312's later steps. A check after each core step catches a break of a rule whose state the core owns; #1609's rule spans the core's inbound queue and the actor's `sessionTickets`, so the step that breaks it isn't a core step and the check never runs at it. Two ways to close it: move the session tickets into the adapter's core (#1312's later steps; then every renew is a step and the per-step check sees it), or check at each ticket mutation (a census in another form). The first is the structural answer this probe argues for. Cost in debug: about 3 µs a check, 10 ms over the module's 1470 tests; release (`-c release -Xswiftc -enable-testing`, the module's 1426 tests the release build runs): 3216 checks, about 1.1 µs each, 3 ms in all over a 6.0 s run, 0 violations. Time only: allocations per check were not measured (the check reads the model's queue keys into a sorted array, so at least one allocation per check with a queue).

### P4: #1069's invariant across the two cores (part d)

- Files: `Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P4-cross-core-invariant.md`, `.out`.
- What: at the end of every segment of either core (`onBeforeCloseCheckForTesting`), read both cores and the adapter's mailbox (`contentsForProbe`): for each session the adapter binds to player p at entry generation g, the keeper holds p's entry at g, or an `.entryRemoved(p, g)` is in the adapter's mailbox. Two rows: a keeper-only leave (#1069's case), and the same leave with the adapter's mailbox filled first, so the notice is refused (Review S2's lost notice). On main 2e175ea9c, where #1069's code isn't in.
- Command: `bash q1603.sh origin/probe/composition comp 'CompositionInvariantProbeTests@1'`.

Results (verified, `P4-cross-core-invariant.out`; one run):

```
PROBE-COMP leave keeper#1 ok s1→p1@1
PROBE-COMP leave keeper#2 inFlight s1→p1@1 (entry gone, .entryRemoved in the mailbox)
PROBE-COMP leave adapter#1 VIOLATION s1→p1@1 keeper=none mailbox=0
PROBE-COMP leave final VIOLATION s1→p1@1 keeper=none mailbox=0
PROBE-COMP lost --- mailbox filled: posted=1024 capacity=1024 refusedSoFar=1
PROBE-COMP lost keeper#2 VIOLATION s1→p1@1 keeper=none mailbox=1024
PROBE-COMP lost --- leave returned: refused=2
PROBE-COMP lost final VIOLATION s1→p1@1 keeper=none mailbox=1024
```

- **The notice in flight is a state the check sees.** After the keeper-only leave's step, the keeper's segment end finds p1's entry gone and `.entryRemoved(p1, 1)` in the adapter's mailbox: the invariant holds through its second case.
- **#1069's bug, at the step that makes it.** The adapter's first segment takes the notice (it records only `entryMarks`), and its segment end finds the binding with neither the entry nor the notice: the violation names the step, not a later read.
- **The lost notice (Review S2).** With the mailbox at its capacity (1024), the keeper's post is refused (`refusedCount` 1 → 2), and the keeper's own segment end already fails the check: no notice in flight, no entry. The failure is at the post, not at a read after it.
- Neither row has a hand-placed hold. The first build crashed in the test's own final check, which read the cores with `assumeIsolated` off the domain's executor; the segment-end checks ran on it and were fine.
- **The invariant's "in flight" must grow with the main line (Review S3).** #1623 (r0 fold, ba2e90d15) defers a retire stepped inside a keeper step to the adapter's next job (`deferredRetires`): between that step and the job the binding has neither its entry nor its notice in the mailbox, a correct state the check as written calls a violation. So the third case is "or the retire is in the adapter's deferred list", and with #1625's fix in, whatever replaces a sibling's nested take. With those cases named, P4 is the acceptance check for #1069's retire (#1623) and the relist (#1622): the first row turns green with the retire, the lost-notice row with the relist.
- The same seam at the core level: #1625 (a nested entry into a sibling core takes that core's mail) is a step of one core consuming the other's mailbox, the state P4's invariant reads as "in flight". A cross-core invariant has to count mail a sibling took as delivered, or that issue's path reads as a lost notice.
- Not done: putting both cores under one scheduler. The two states above came from the natural order and a forced overflow; a joint scheduler would add the orders between the two cores' steps (the notice's delivery against an adapter registration), which P2's limits (edge wakes, inputs queued) apply to twice.

**Verdict (d).** The invariant over both cores plus the mailbox is cheap to write (one read of each side, the mailbox read under its lock), runs at every segment end of either core, and fails today on main exactly where #1069 and S2 say: at the adapter's step that takes the notice and drops it, and at the keeper's refused post. With #1069's retire in, the first row turns green and the second stays red until the relist lands; both rows are ready-made acceptance checks for that work.

**What a joint scheduler needs.** Both mailboxes visible as state (P4 reads the adapter's ring with `contentsForProbe`; the keeper's would need the same), a global step order (P4 relies on the two cores sharing one executor, the keeper's domain, so a segment end of either can read the other synchronously; two executors would need a pause of both), and the refused post as a deterministic rule of the step, not a free choice (P and Coyote model loss as a random guard; ours is a full ring). The executors outside the cores stay outside, as in part (a): the writer and the send drain don't carry cross-core mail, so the invariant doesn't need them, but a scheduler that orders the cores' steps still needs the edge wakes and queued inputs P2 names. Cost: P4's check reads two small maps and the mailbox; not measured in release (P3's per-step cost is the comparable number).

## Unsuitable to pause

A row is listed only when it fails intermittently and its failure is classified as a test-condition issue, with the evidence. A green row that uses holds is not listed (#1609's census, #1613's two orders).

None, as of main ca33e7d64. The rows that failed intermittently today were each classified and fixed:

| Row | Classification | Evidence | Now |
|---|---|---|---|
| `ClosedGatePendingFailureTests` :576 (#1612) | test condition: the failing pass's baseline read before the writer was idle | a 100 ms writer delay turned it red 10/10, the idle wait green 10/10 | fixed, #1615 |
| `SupersedeCloseOrderTests` :656 (#1603) | product: a cancelled send drain still sent buffered frames | a new row red 3/3 on main | fixed, #1607 |
| `ClosedGatePendingFailureTests` :215 (#1610) | test condition: two legal orders, one staged | the order traced; both now arguments | fixed, #1613 |
| `RoutedJoinSupersededTests` :1588 under delay C (#1598) | test condition: read before the owed calls ended | #1598's Linux baseline | fixed, #1606 |

Red only under a delay probe, never seen intermittent without one, so not on the list (P1): `RoutedJoinSupersededTests:1192` (r23h) under the 100 ms writer delay, red on main too: a #1598-class reliance on the writer's timing, which a perturbation mode (#1598 item 2) would catch. `JoinFlipBeforeCommitTests` :91, :171, :238, :320 under the owed delays, red on main too in 1 of 4 runs: the same class. Under the writer delay those rows fail only with the probe's settle in the build (2 of 4; P1), which is the probe's open question, not a row of main's.

## Pull requests

Pull requests: none — a survey; the probes are throwaway spikes and no Sources change is proposed for merge. Follow-ups, if the maintainer adopts any part, get their own plans.

## Sources

Coyote: [concurrency unit testing](https://microsoft.github.io/coyote/concepts/concurrency-unit-testing/), [using Coyote](https://microsoft.github.io/coyote/get-started/using-coyote/), [timers](https://microsoft.github.io/coyote/concepts/actors/timers/), [Configuration.cs](https://github.com/microsoft/coyote/blob/main/Source/Core/Configuration.cs), [strategies](https://github.com/microsoft/coyote/tree/main/Source/Core/Testing/Interleaving), [WithPrioritizationStrategy](https://github.com/microsoft/coyote/blob/main/docs/ref/Microsoft.Coyote/Configuration/WithPrioritizationStrategy.md), [actor semantics](https://github.com/microsoft/coyote/blob/main/docs/concepts/actors/actor-semantics.md), [FAST'16](https://www.usenix.org/conference/fast16/technical-sessions/presentation/deligiannis). PCT: [ASPLOS'10](https://www.microsoft.com/en-us/research/?p=158821). P: [semantics](https://github.com/p-org/P/blob/master/Docs/docs/advanced/psemantics.md), [state machines](https://github.com/p-org/P/blob/master/Docs/docs/manual/statemachines.md), [monitors](https://p-org.github.io/P/manual/monitors/), [debugging and replay](https://github.com/p-org/P/blob/master/Docs/docs/advanced/debuggingerror.md), [unreliable send](https://github.com/p-org/P/blob/master/Tutorial/Common/FailureInjector/PSrc/NetworkFunctions.p). Concuerror: [FAQ](https://github.com/parapluu/Concuerror/blob/master/docs/faq.md), [options](https://concuerror.hexdocs.pm/concuerror_options.html). PULSE: [thesis §5](https://research.chalmers.se/publication/136076/file/136076_Fulltext.pdf). FoundationDB: [SIGMOD'21](https://www.foundationdb.org/files/fdb-paper.pdf), [testing](https://apple.github.io/foundationdb/testing.html). TigerBeetle: [VOPR](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/internals/vopr.md), [liveness](https://tigerbeetle.com/blog/2023-07-06-simulation-testing-for-liveness). TLA+: [TwoPhase.tla](https://github.com/tlaplus/Examples/blob/master/specifications/transaction_commit/TwoPhase.tla), [Paxos.tla](https://github.com/tlaplus/Examples/blob/master/specifications/Paxos/Paxos.tla), [AlternatingBit.tla](https://github.com/tlaplus/Examples/blob/master/specifications/SpecifyingSystems/TLC/AlternatingBit.tla), [MCAlternatingBit.tla](https://github.com/tlaplus/Examples/blob/master/specifications/SpecifyingSystems/TLC/MCAlternatingBit.tla), [TLC options](https://nightly.tlapl.us/doc/model/tlc-options-page.html). Akka: [sync testing](https://doc.akka.io/libraries/akka-core/current/typed/testing-sync.html). elm-program-test: [Cmds](https://elm-program-test.netlify.app/cmds). Point-Free: [MainSerialExecutor.swift](https://github.com/pointfreeco/swift-concurrency-extras/blob/main/Sources/ConcurrencyExtras/MainSerialExecutor.swift). loom: [docs.rs](https://docs.rs/loom/latest/loom/), [Tokio scheduler blog](https://tokio.rs/blog/2019-10-scheduler).
