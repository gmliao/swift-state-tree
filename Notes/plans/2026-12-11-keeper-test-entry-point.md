# One test entry point for a keeper (#1319)

Rev 0.3. Rev 0.3 (#1543, Main, 2026-12-14): the join budget is off by default in the adapter-attached form, a routed form for the router and manager fixtures replaces Q3's helper-only answer, and the lint gets a budget-row marker (§3.2, §3.2.1, §4, §5, Q3, P4). Rev 0.2 (Review, during H1): keeper hold points stay raw in H1, and a per-point harness hold comes with M1's first user (§3.1, §5). Rev 0.1 records Review's answers to Q1 and Q3, Main's to Q2, and adds a worker rule for joins under a hold (§5). Rev 0: It follows #1136's harness plan (`2026-12-08-keeper-test-harness.md`, rev 5.1): `KeeperTestHarness` is that plan's harness. This plan makes the harness the one way a test builds and drives a keeper, and holds the tests to it with a lint whose allowance list only shrinks. Work starts after #1314 (#954 F1) merges, so the migration doesn't collide with F1's test edits.

## 1. Problem and decision

The join flip (#954 F1, #1314) changed when a tick land's join takes effect: it commits at the next tick. Every test that joins a keeper had to be fixed by hand, because each test builds its keeper in its own fixture and calls `join` and `leave` directly. The shared helpers (`joinSteppingTicksOnTickLand`, `JoinTickStepper`, `stepRecordedTicks`) were applied call by call. Sites the scripts missed cost several rounds on the measurement host.

Leave and takeover move to the flow next. Without one entry point, that change repeats the cost.

The maintainer decided on 2026-12-11 (issue #1319, "Scope widened"):
- `KeeperTestHarness` becomes the one way a test builds and drives a keeper: build, join, leave, step a tick, replay.
- A lint rejects a direct `LandKeeper(…)`, `join` or `leave` in tests. The existing sites go on an allowance list that only shrinks.
- The migration ships in batches by module, by cloud workers, each batch a light-track pull request.

## 2. Scope at 815a13a4

The probe P1 (`Notes/plans/probes/2026-12-11-keeper-test-entry-point/P1-scope.sh`) counts at `815a13a4`:

| | Count |
|---|---|
| test files | 572 |
| files that construct `LandKeeper` directly | 187: SwiftStateTreeTests 89, SwiftStateTreeTransportTests 94, SwiftStateTreeTestingTests 2, NIO 1, Allocation 1 |
| lines with a `.join(` call | 856 |
| lines with a `.leave(` call | 145 |
| local `make…` helpers | 228 |
| local `…Fixture` types | 47 |
| files using `KeeperTestHarness` | 5 |

These counts differ slightly from the issue's table (574, 188, 264, 55). The issue's counting method isn't recorded; P1's patterns are in the probe, so a later count can be compared with them. Both say the same thing: about a third of the test files build their own keeper.

P1 also counts what the 187 constructing files use that the harness's first version doesn't offer:

| The constructing files that… | Files | What the entry point needs |
|---|---|---|
| turn the loops off | 113 | Nothing: the harness's own setting. |
| don't pass `autoStartLoops: false` (the loops run, or another init builds the keeper) | 74 | Most use an hourly tick to mean "no tick unless I step", which is the harness's manual tick (#1136 plan §8). A test of the loops themselves (cadence, deferral, phase offset) keeps the raw form, on the allowance list. |
| use `DestroyWhenEmpty` | 16 | The harness refuses a wall-clock empty-room timer. Either the timer becomes a step the harness drives, or the file stays on the allowance list (Q2). |
| build a `TransportAdapter` | 93 | An adapter-attached form of the harness (§3.2). |
| attach any transport | 125 | The same, plus a `transport:` parameter for a test's own `LandKeeperTransport`. |
| record | 68 | A `recording:` option on the harness's init. |
| replay | 42 | One `replay(…)` entry that steps every tick its record holds (§3.3). |
| hold or gate | 57 | The harness's holds, and a pass-through for the keeper's and the adapter's hold points. |

The probe P2 (`P2-targets.py`) shows which test targets can import the harness. Only `SwiftStateTreeTests` and `SwiftStateTreeTestingTests` depend on `SwiftStateTreeTesting`. `SwiftStateTreeTransportTests`, the NIO tests and the allocation tests don't, and they hold 96 of the 187 files. P2 also finds 39 files that call `join` without constructing a keeper; 23 of them reach one through a `LandManager` or a container's `keeper`.

## 3. The entry point

### 3.1 What the harness adds

Everything below goes through `KeeperTestHarness` in `SwiftStateTreeTesting`. Each piece arrives with its first test written first and run red, as in #1136's plan §9.

- **Build.** The existing init (loops off, initialization awaited, deadlines off), plus:
  - `recording: Bool`, for a live keeper whose record a test saves or replays;
  - `transport: (any LandKeeperTransport)?`, attached before the initialization, for a test's own transport;
  - `landID:` and `services:`, which the init already has.
- **Join and leave.** `join` and `leave` exist. Each decides from the keeper whether a tick has to be stepped (a tick land on the join flow: `KeeperTestPort.joinWaitsForTick`). They settle before each step and bound every wait (`within:`, the hang bound). This is `JoinTickStepper`'s rule moved into the harness. The F1 helpers become thin wrappers over it, then go.
- **Tick.** `advance(ticks:)` and `advance(until:)` exist. A test never calls `stepTickOnce`.
- **Holds.** The harness's resolver holds exist. Keeper hold points (`installHolds`) stay raw and listed in H1: a per-point harness hold, with its settle rule, comes with M1's first user, and `LandKeeperHoldPoint` stays internal until then (rev 0.2, Review). Without a caller, a rule for when a parked point is at rest could make the settle return early, the worst harness bug.
- **M1 design note for those holds.** `hold(_ point:)` and `release(_ point:)` on the harness, over a `package` `LandKeeperHoldPoint` reached through `KeeperTestPort`, parked like the resolver holds. Each point arrives with the first test that needs it, with its settle rule and a red-first row (the land settles at rest with that point parked; release, then settle). The points without a rule are refused by name. `.join` stays raw: it fires before the join arrives, so the settle can't count it at rest; a held join uses `begin` (§5).

### 3.2 The adapter-attached form

There are 93 files that build a `TransportAdapter` over the keeper. The harness's form for them builds the keeper, an adapter over a `WebSocketTransport`, and the attachment (`keeper.setTransport(adapter)`) in that order. It exposes `adapter` and `transport`, and joins through the adapter (`admitJoin`), stepping the keeper's tick the same way. It doesn't pass the adapter's hold points through (`installHolds` on the adapter): they stay raw and listed, under §3.1's rule for the keeper's, until a batch's first user adds one with its settle rule (rev 0.2).

It lives in `SwiftStateTreeTestSupport`, which already depends on `SwiftStateTreeTransport`, and gains a dependency on `SwiftStateTreeTesting`. Transport, NIO and allocation tests then reach the harness through `SwiftStateTreeTestSupport` (P2: they already depend on it).

**The join budget is off by default (rev 0.3, #1543).** The form calls `adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)` after it builds the adapter and before `configure`. `.zero` means no flip timeout (`TransportAdapter.joinFlipTimeout`), and the per-instance setting wins over the environment's `JOIN_TIMEOUT_MS` and over the test-scoped `JoinTimeoutConfig.budgetOverrideForTesting` (#1536). So a join through the form never fails because a loaded runner passed the 12 s wall-clock budget, which today happens only by chance (#1543's straggler rows). A budget row opts back in through `configure`, which runs after the default: `configure: { await $0.setJoinFlipLimitsForTesting(timeout: .milliseconds(100), budget: nil) }`.

#### 3.2.1 The routed form (rev 0.3)

The router-driven fixtures (`LandManager`, `LandRouter`) don't build their keepers: the router makes the land inside the join. Rev 0.1's answer (Q3) gave them one helper that steps a routed join's tick (`routedJoinOnRetireTickLand`) and left their builders in each file. #1543's census counts 17 per-file helpers and 15 test bodies that construct a `LandRouter`, and #1136's manager-level rows (`LandManagerSingleFlightTests`, #1431's case) are outside the keeper harness too. Each of those builders reads the join budget from the environment, and none can be reached before the join. Rev 0.3 replaces the helper-only answer with one routed form, `RoutedLandHarness`, in `SwiftStateTreeTestSupport`.

- **Shape.** `RoutedLandHarness(landFactory:initialState:allowAutoCreateOnJoin:transportEnvConfig:)` builds a `WebSocketTransport`, the `LandTypeRegistry`, the `LandManager` and the `LandRouter`, in that order, and sets the router as the transport's delegate. It exposes `transport`, `manager` and `router`, and `container(for: session)`, the land the router bound the session to.
- **Join.** `begin(join:landType:instance:session:)` connects the session and sends the join frame through the router. `reply(of:)` steps the routed land's tick until the router has answered, with the step and hang bounds of §3.1. This is the step `routedJoinOnRetireTickLand` does today, which it replaces.
- **Budget off by default.** The form calls `router.setJoinTimeoutForTesting(.zero)` after it builds the router. The router then hands the adapter no deadline, so the adapter's flip wait falls back to `JoinTimeoutConfig.currentBudget`. The router made that adapter inside the join, so no per-instance call reaches it first. The form therefore sends each join frame inside `JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero)`, which reaches the adapter the router made (#1536's controls pin both reads, and P4 pins this path).
- **Opting back in.** `RoutedLandHarness(…, joinBudget: .milliseconds(20))` sets the router's budget to that value and sends the join without the task-local, as `LandRouterJoinTimeoutTests`' `TimeoutHarness` does today.
- **Manager rows.** `manager` is exposed for the create, recreate and drain rows. Their waits keep their own gates until a batch adds a bounded manager wait, as §3.1 does for holds.
- **Batch.** M5 (router fixtures, NIO, allocation) moves onto it. The NIO `Fixture.make` keeps its server, and gets the same two default calls inside its own builder.

### 3.3 Replay

A replay steps every tick its record holds. `stepRecordedTicks`, written for F1 in `SwiftStateTreeTests`, moves into the harness as `replay(record:)`. It takes the record and returns the replaying keeper's outcome.

A reevaluation keeper has no turn core until #612, so `replay` drives the existing engine and runner. It does not use the settle wait, and its bound is the record's tick count plus the hang bound.

### 3.4 Not offered

- **Raw-API tests.** The tests whose subject is the keeper's own API or loops (`LandKeeperLoopPhaseOffsetTests`, the cadence cases, the keeper census) keep `LandKeeper(…)`, each with an allow marker and its reason.
- **Packages outside the repository's test targets.** `Examples/*` packages aren't in scope: a `package` harness doesn't reach another package (#1136 plan §9).

## 4. The lint

`scripts/lint-keeper-entry.py`, in the shape of `scripts/check-fortesting-ratchet.py`: a per-file count with a baseline, `scripts/keeper-entry-baseline.txt`, one `<count> <rule> <file>` line per file and rule.

**Rules.** The lint reads `Tests/**/*.swift` with `//` comments stripped.
- `keeper-init`: `LandKeeper(` or `LandKeeper<…>(`.
- `keeper-join`: a `.join(` whose first argument label is `playerID:`, `session:` or `playerSession:`.
- `keeper-leave`: a `.leave(` whose first argument label is `playerID:`.
- `keeper-tick`: a `stepTickOnce(` call (Q1, Review: yes). The harness's own file is exempt. The loop tests that step a tick themselves carry an allow marker.

The probe P3 (`P3-call-labels.sh`) shows that the first label separates the keeper's calls from the others. At 815a13a4, 343 `join(playerID:` and 25 `join(session:` lines are the keeper's. The 144 calls with a string first argument are the harness's and the adapter fixtures'. The rest are other APIs (`join(features:`, `join(requestID:`, positional joins of strings and paths). On the leave side, 117 `leave(playerID:` lines are the keeper's. So a regex on the label is enough, and no SwiftSyntax reader is needed. A hit in a string literal raises a count by one; the self-test pins that limit.

**The ratchet.** It fails in three cases:
- a file above its line, or a file with no line;
- a file below its line, until the line is lowered, as `check-fortesting-ratchet.py` does;
- a line naming a file that doesn't exist.

**Deliberate raw calls.** A raw call outside the baseline carries `// keeper-entry: allow <reason>` on its line. A marker without a reason fails.

**A deliberate join budget (rev 0.3).** Two more rules count direct transport construction in `Tests/`, with their own baseline lines: `adapter-init` (`TransportAdapter(` or `TransportAdapter<…>(`) and `router-init` (`LandRouter(` or `LandRouter<…>(`), outside `AdapterTestHarness.swift` and the routed form's file. A migration batch lowers them as it moves fixtures onto the forms.

A row whose subject is the join budget sets its budget through the form (`configure`, `joinBudget:`). A raw construction it keeps carries `// keeper-entry: allow join-budget <reason>` on the construction line, like any other allowed raw call. Its budget then comes from the row and not from the environment.

**Where it runs.** `scripts/pre-push-checks.sh` and the lint workflow run it. It has a `--self-test` and a `--write-baseline`.

The first pull request writes the baseline from the tree. Every migration batch lowers its files' lines.

## 5. The migration

Each batch is one light-track pull request, done by a cloud worker:
- it moves one area onto the entry point;
- it lowers that area's baseline lines;
- it runs the area's suites on both join paths (`KEEPER_JOIN_PATH=drive` and `flow`) until F2 removes the drive path.

The batches follow P1's per-target counts, split by area:

| Batch | Area | Why this order |
|---|---|---|
| M1 | The join and leave files: `KeeperJoinFlowTests`, `JoinReplacedDuringOnJoinTests`, `RejoinHoldsPlaceTests`, `IntakeAdmittedMembershipTests`, `TakeoverRetiresOldSessionTests`, `AdapterLateRegistrationTests`, the takeover suites | Before leave moves to the flow (the issue's order). |
| M2 | SwiftStateTreeTests: replay and record (`Replay*`, `Reevaluation*`, `InitializeTwoStageTests`) | `replay(record:)` replaces `stepRecordedTicks`. |
| M3 | SwiftStateTreeTests: the rest (actions, events, sync, freeze, failure) | Mechanical. |
| M4 | SwiftStateTreeTransportTests: the adapter-attached fixtures (`InTurnSync*`, `TransportAdapter*`, `Adapter*`) | Needs §3.2. |
| M5 | SwiftStateTreeTransportTests: router fixtures and manager rows (onto §3.2.1's routed form), NIO (`Fixture.make` gets the budget defaults), allocation | Needs §3.2.1 (rev 0.3). Each moved suite drops its `.joinBudgetOff` tag (#1544, #1547). |

**Rules for a worker.**
- **Mechanical only.** A fixture's `LandKeeper(…)` becomes a harness init, a `keeper.join(…)` becomes `land.join(…)`, and an `if tick { stepTickOnce() }` after a join goes.
- **Tick-numbered tests.** A test that asserts tick-numbered output (a tick id, a frame index, a count of syncs) is rewritten in the explicit form: `begin`, then `advance(ticks:)`, then the reply (#1136 plan §9). It is listed in the pull request's body.
- **Tests that pin an internal.** A test that pins an internal rather than a visible property isn't rewritten silently. It stays raw with an allow marker, and the pull request's body lists it for Review (the issue's rule).
- **A join under a hold or a gate.** Keeper hold points have no harness form until a batch adds one per point (§3.1's M1 note). A join made while one of the test's holds or gates is held uses the harness's `begin`, then the reply once the hold is released. Otherwise it stays raw and is listed. A mechanical swap to `land.join` waits for a settle that the held hold prevents, so it deadlocks and fails at the hang bound. P1 counts 57 constructing files that hold or gate, most of them in M1. (Review on #1323.)
- **No loosening.** No expectation is loosened, replay-equality ones included. A test that only passes with a looser expectation is listed, not changed.

## 6. Order

1. #1314 (F1) merges.
2. **H1**, the harness additions and the lint, one pull request (§7).
3. M1. Then leave and takeover move to the flow.
4. M2 to M5, in parallel where they don't share files.

The end state is #1136's: direct `LandKeeper(…)`, `join`, `leave` and `stepTickOnce` calls remain only in the harness and in allow-marked tests of the keeper's own API.

## 7. Pull requests

- **H1** (light track): §3.1's additions, with their first tests red first; §3.2's adapter-attached form; §3.3's `replay(record:)`; §4's lint with its self-test and the baseline written from the tree; the `SwiftStateTreeTestSupport` → `SwiftStateTreeTesting` dependency. One commit each.
- **M1 to M5** (light track, cloud workers): one pull request per batch, as in §5. Each lowers its baseline lines. M1 is first, and blocks leave's move to the flow.

## 8. Questions

- **Q1, decided (Review, rev 0.1): yes.** The lint counts `stepTickOnce(` from H1 (`keeper-tick`, §4).
- **Q2, decided (Main, rev 0.1): as recommended.** The 16 `DestroyWhenEmpty` files stay raw in H1, with allow markers, and a follow-up issue covers a manual empty-room timer in the harness.
- **Q3, decided (Review, rev 0.1): the helper now.** A router harness comes only if M5 finds more than five fixtures that step routed ticks themselves. Router joins don't match the keeper-label rules, so they need no allow-listing (§3.2).
  **Rev 0.3 (Main, for #1543):** the routed form comes before M5, not on M5's count. The reason is the join budget, not tick stepping: 17 router helpers and 15 test bodies each read `JOIN_TIMEOUT_MS`, and only a form that owns the construction can turn it off deterministically (§3.2.1).

## 9. Probes

Probes: none — rev 0.1 records decisions and a worker rule; the counts it cites are P1's.

Probes: none — rev 0.2 records Review's decision to defer the keeper hold pass-through to M1; no new claim.

Probes: none — rev 0.2's §3.2 note says the adapter-attached form (d72a6a3e) passes no adapter hold through; read from its source, no new claim.

- `Notes/plans/probes/2026-12-11-keeper-test-entry-point/P1-scope.sh` (`P1-scope.out`): the scope at 815a13a4. 572 test files; 187 construct `LandKeeper`; 856 join and 145 leave lines; and what the constructing files use that the harness lacks.
- `Notes/plans/probes/2026-12-11-keeper-test-entry-point/P2-targets.py` (`P2-targets.out`): only two test targets can import `SwiftStateTreeTesting`, while the Transport, NIO and allocation tests can import `SwiftStateTreeTestSupport`. 39 files join without constructing a keeper, 23 of them through a `LandManager` or a container.
- `Notes/plans/probes/2026-12-11-keeper-test-entry-point/P3-call-labels.sh` (`P3-call-labels.out`): a call's first label separates the keeper's `join` and `leave` from the harness's and other APIs'. The lint needs no syntax tree.

**Probes (rev 0.3).**
- `Notes/plans/probes/2026-12-11-keeper-test-entry-point/P4-routed-budget-default.swift` (`P4-routed-budget-default.out`): under `JOIN_TIMEOUT_MS=1`, a routed join whose flip is held isn't timed out when the router's override is `.zero` and its frame goes in under the `.zero` task-local (§3.2.1). With the router override alone, the router-made adapter's fallback reads the environment and times out (the control). `AdapterTestHarness` with the flip limit `.zero` in `configure` isn't timed out either (§3.2); the probe has no adapter-side control, so that row shows the default holds, not that it was needed. Run at 1f6748bc7 (#1547's head), macOS debug: under `JOIN_TIMEOUT_MS=1`, routedDefault `timeouts=0`, routedControl `timeouts=1`, adapterDefault `timeouts=0`; without the variable, all three `timeouts=0`. A throwaway row: it sleeps 200 ms before reading the counts, which is acceptable for a probe and not for a test.
