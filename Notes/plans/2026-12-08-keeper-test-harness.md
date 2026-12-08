# One shared keeper test harness (#1136)

Rev 2.1, design note (rev 2 adds §13, the layers, and §14, the census of test-only hooks, both asked by the maintainer; 2.1 classifies the hooks by kind, with a replacement for each and a ratchet lint). Authors: Code-1 (the API, milestones, bounds, DeterminismCheck, the migration cut, the probe) and Code-2 (§6, flows and the chain API). Code after Review's GO; the first user is #1097 step 6.

## 1. Problem and decision

Tests drive the keeper through its low-level API, each file with its own setup (#1136: 16 `struct Fixture`, 15 `makeKeeper`, 82 files stepping ticks themselves). #1097 step 6 answers a tick land's join when its input is applied, inside a tick. About 77 files and 335 test functions await a join before they step the tick that applies it (the inventory is in `2026-12-05-concrete-keeper-actor.md` §4.7.8). They would hang.

The maintainer decided (2026-12-08): the production timing stays, and tests adapt through one shared harness. The harness takes the production path only. It has no test-only apply timing.

Two terms used below:
- A **call** is one request a test makes of the land (a join, a leave, an action, an event, a server input) together with its reply.
- A call is **at rest** when nothing moves it without the test: it has ended, or its input is queued and waits for a tick, or it waits on something the harness holds.

## 2. The rule that makes it deterministic

A harness that steps ticks until a task finishes depends on scheduling: a tick can run before the call's input is queued (Codex round 2 on #1129, finding 12; Review round 2, M7). The probe in §10 shows it on main: the same test used 1 tick in five runs and 2 ticks in one.

The harness therefore never steps on a guess. It follows one loop, **settle, check, step**:
1. **Settle:** wait until every open call is at rest. The keeper reports this; the harness doesn't infer it from idleness.
2. **Check:** evaluate what the test awaits (a milestone or a state predicate) on one snapshot taken at that settled point.
3. **Step:** if it doesn't hold, step exactly one tick and count it against the bound. On a tickless land there is nothing to step, so the wait fails at once.

A tick is stepped only at a settled point. So the number of ticks a script takes is a function of the script, not of the scheduler. Two keepers running the same script take the same ticks, which is what DeterminismCheck needs (§7).

## 3. The API

The loop, the bounds, the holds and the clock live in a driver at the turn-core level; the keeper harness below is built on it (§13). Plain async methods on one type. Names are placeholders until Review's GO.

```swift
let land = try await KeeperTestHarness(MyLand.definition)            // loops off; the harness owns ticks
let reply = try await land.join("alice")                             // begin, then advance until it ended
let hit = try await land.send("alice", Attack(target: "bob"))        // the action's response
try await land.advance(ticks: 3)
try await land.advance(until: "bob is hurt", within: .ticks(2)) { $0.hp["bob"] == 90 }
#expect(await land.state.hp["bob"] == 90)
try await land.finish()
```

| Method | What it does |
|---|---|
| `init(_:initialState:services:)` | Creates a live keeper with its loops off. `init(adopting: keeper)` wraps a keeper a fixture already built (§9). |
| `begin(_ request) -> Call<Reply>` | Submits a call and returns once the keeper took it at intake. It doesn't wait for the reply. |
| `join`, `leave`, `send`, `event`, `serverInput` | `begin` plus `advance(until: call.ended)`; they return the reply or throw the refusal. |
| `advance(ticks: n)` | Settles, then steps `n` ticks, settling after each. |
| `advance(until: milestone, within:)` | Settle, check, step, until the milestone holds. |
| `advance(until: label, within:, predicate)` | The same on a synchronous predicate over the state. |
| `state` | The land's state at a settled point. |
| `hold(R.self)` / `release(R.self)` | Holds a resolver's runs on a harness gate; releases one (or fails it). §6. |
| `advance(time:)` | Moves the harness's manual clock, then settles. §6. |
| `finish()` | Fails if a call is still open or a hold is unreleased; runs the flow invariants (§6). |

`begin` returns only after intake, so the call exists in the keeper before the harness asks about it. That needs the keeper to answer intake and reply separately:
- An action already does: `submitAction` returns `.completed` or `.pending` at intake, and `waitForActionJobs` returns once its job delivered.
- A join and a leave don't today. Step 6 adds the attempt phase to the turn state (§4.7.11 of the step-6 plan); the harness's intake entry returns the attempt's ticket, and the reply is awaited by ticket.

## 4. Milestones

A milestone is a value the keeper can answer at a settled point. The type is open (a struct with static factories), because flows add stages per flow (§6).

| Milestone | Holds when | Who reports it |
|---|---|---|
| `call.appendReady` | The call's input is queued and only a tick applies it. Tick lands only. | The keeper, from the call's phase. |
| `call.ended` | The reply was delivered (success or refusal). Terminal. | The keeper, from the call's phase. |
| `call.parked(at: stage)` | The call rests at a named stage (§6). | The keeper (the join's stages in step 6), the flow engine from #954 step 5. |
| `session.registered` | The transport adapter has the session in its table. | The adapter. |
| `session.flipped` | The session's first sync was committed and its output gate is open. | The adapter (its flip wait exists today). |

Registration and the flip are separate from the reply on purpose. With step 6 a routed join's reply, its registration and its first sync no longer happen at one point, and the transport tests that wait for registration after the reply (`TransportAdapterJoinFlipTests`, `JoinHeldEventsTests`) must name which one they mean. `session.*` milestones exist only on a harness built with a transport (`KeeperTestHarness(_, transport: .adapter)`), which drives `performJoin` through the adapter's own queue.

**The keeper's part.** One package entry: "answer when the calls with these tickets are all at rest". It is a wait on the turn core like the existing test waits (`.awaitTest`), so a cancelled caller is withdrawn. At rest is read from the phase, never from idleness:

| Phase | At rest? |
|---|---|
| resolving (a resolver the harness doesn't hold is running) | no |
| waiting on a leave whose resolver is running | no |
| queued for a tick; waiting on a leave that is queued for a tick | yes (`appendReady`) |
| waiting on a resolver the harness holds | yes |
| waiting on a timer or a deadline only (flows, §6) | yes: time moves only through `advance(time:)` |
| a resume queued after a release (flows, §6) | no: it steps on its own |
| ended | yes |

**Holding a call before its apply.** On a tick land the test holds a call before its apply by not stepping. A tickless land applies in the drain its intake scheduled, so it needs a seam: `land.holdApply(of: call)`.
- The held input is filtered out of the ready batch, together with every later input, so the drain finds an empty batch and ends. Filtering only the held one would make the drain loop on it (Review round 2, M7) or let later inputs pass it and reorder the pass.
- The hold reports its own milestone, `call.applyHeld`. `parked(at:)` only ever names a stage of a join or a flow.
- `land.releaseApply(of: call)` schedules the drain again, once.
- DEBUG builds only, as the other hold points.

## 5. Bounds and failure messages

Two bounds, with different jobs:
- **The step bound** (`within: .ticks(n)`; default 8) is part of the test's meaning: how many ticks the awaited thing may take. It counts ticks only.
- **The hang bound** (`testHangBound`, 60 s) guards the settle. It is not a timing assumption: the settle returns as soon as the calls rest, and the bound matters only when one never does.

Every failure names what was awaited and where things stand:

| Case | Message |
|---|---|
| Step bound ran out | `awaited join(alice)'s reply; unanswered after 4 ticks; join(alice) is queued behind leave(alice#3), which waits on resolver SaveResolver (held)` |
| Tickless, settled, not reached | `awaited "bob is hurt"; the tickless land is settled and nothing can run; state: …` |
| Settle hung | `settling before tick 3: join(alice) is resolving in LoadResolver after 60 s; hold it or let it finish` |
| `parked(at:)` on a stage the call never rests at | fails at once, naming the stage |
| `finish()` with an open call | `finish: join(carol) never ended (queued, tick land); advance or assert its refusal` |

A failure is a thrown `HarnessFailure`, so the test stops at the wait that failed.

## 6. Flows and the chain API (Code-2)

**Scope.** Three test layers exist for #954, and the harness is only the third:
- A link run by name against a model (`FlowHarness.run`, #954 plan §6, step 3): no actor, no turn.
- The engine's rules on a core-level machine (`FlowProbeMachine`, step 1a): they stage an interleaving between two seams with the core's debug hooks. They never touch a keeper and stay as they are.
- A keeper's flow through the production path: the join, the leave and the drain, an action with a resolver (a one-link chain). These use `KeeperTestHarness`.

So none of step 1a's or step 2b's tests migrate (verified: 1a's suite builds `FlowProbeActor`, no keeper). The users are step 1b's and step 5's acceptance set (#954 plan §7 step 1), then step 6's leave and drain tests.

**A call is a handle.** A flow spans turns, so "submit" and "await the reply" are separate:
```swift
let call = try await land.begin(.join("alice"))
try await land.advance(until: call.parked(at: "takeover"), within: .ticks(4))
#expect(await land.flow(of: call)?.waitingOn == "leaveEnd(alice#4)")
try await land.advance(until: call.ended, within: .ticks(4))
#expect(await call.reply == .success(...))
```
A test that doesn't care about stages calls `land.join` and never names one.

**Where a test can stop: parking points only.** A flow is observable only between segments. It rests at four places (verified against `FlowRecord`: `inFlight`, `waitKey`, `inputTurn`, `resumeQueued`):
1. a request in flight (a `.prepare` link's resolver);
2. a gate's wait on a key (the takeover waiting for the old session's leave);
3. a result delivered and waiting for its input turn (on a tick land it rests there until the next tick; on a tickless land it rests only under `holdApply`, §4);
4. a resume queued after a release.

The harness stops a flow at 1 by holding the resolver, at 2 by not supplying the event, at 3 by not stepping the tick. It doesn't stop at 4 or between a validate and its apply. Those are seams inside the engine, and their interleavings belong to the engine's seam driver (#954 plan §6).

**The harness holds resolvers; tests never time them.** `land.hold(PriceResolver.self)` makes that resolver's runs wait on a harness gate. `land.release(...)` lets one finish, or fails it. Without a hold a resolver runs to completion on its own. This replaces per-test gates.

**Settling with flows.** A flow's progress comes from worker completions and hops as well as ticks. Settled is §4's rule, read per call from the flow's record. A flow is at rest when its request is one the harness holds, when it waits on a key or a timer, or when its result is queued for a tick. It is not at rest while a resume is queued or an unheld request runs. Lesson applied: #1091 (a `.followUps` quiescence wait didn't cover a gate's result that steps after its follow-up closed), so the wait names every kind of pending work. Assumption: the keeper can report this in one read; today `waitForQuiescence` takes one kind at a time.

**Time.** A link's deadline and a gate's timeout come from the turn's clock sample. The harness owns the manual clock: `land.advance(time: .seconds(5))` moves it and settles, and `land.advance(toDeadlineOf: call)` needs no literal. The two orders of a race are stated, not timed: release then advance time, or advance time then release.

**What a test asserts on.**
- `call.reply`: the caller's answer.
- `land.flow(of: call)`: a snapshot, or nil once ended: the flow's name, the stage's name, the parking kind, what it waits on, its deadline, its holds.
- `land.state`.
- At `land.finish()` the harness checks the flow invariants (#954 plan §6): the table and `retiring` are empty and every hold is released.

**What the harness needs from #954's types.**
- A stage's identity: the link's stable name (a `String` today, the `FlowPhase` case from step 3, with a typed overload then).
- A read-only snapshot type from the engine (`FlowSnapshot`), built in one `core.read`, present in release builds. Not in step 1a; a request to step 3 or 1b, whichever first puts a flow on the keeper.
- The caller's `InputID` at submission, so a handle maps to its instance.

**Before step 5 the join isn't a flow.** Step 6's join has stages of its own. The API above must not change when step 5 swaps the engine in. That is why the milestone type is open and `parked(at:)` takes a stage name.

## 7. DeterminismCheck

`DeterminismCheck.run` is public and applies a script to several keepers. Today its `.join` step awaits the join on each keeper, and only `.ticks(n)` steps ticks and compares snapshots.

**The script keeps its meaning (Review round 2, S9).** A `.join` step never steps a tick. Ticks happen only in `.ticks(n)`, each with its snapshot comparison, so tick numbers don't move.

**Lockstep.** The check drives every run through one harness each, in lockstep:
1. An input step calls `begin` on every keeper, then settles every keeper.
2. Its outcome at intake is compared as today. A join on a tick land reads `queued`, as an action with resolvers reads `accepted, resolving`. A refusal decided at intake is compared there.
3. A `.ticks` unit steps every keeper exactly once, settles them all, then compares the snapshots as today, and also the replies of the calls that ended in that tick, in call order.
4. No keeper is stepped while another is unsettled.

A script that ends with a join still queued passes: the join was compared at intake and was never applied. That matches a script that ends with an action still resolving today.

**What changes for users** (a behaviour change of a public API; no signature changes; needs Main's approval in the step-6 PR):
- On a tick land, a `.join`'s outcome text is `queued` at intake, and its reply is compared at the tick that applies it.
- A stored trace of a script with a `.join` on a tick land goes stale and fails as `traceStale`. The trace's format version moves with it.

## 8. Tick and tickless lands, live and reevaluation keepers

- **Tick land.** The harness owns ticks; the keeper's loops are off. A test never calls `stepTickOnce`.
- **Tickless land.** Nothing to step. Calls end in the drains their intake schedules, and settle waits for those. A wait that isn't met at a settled point fails at once.
- **One test body for both.** The probe's test (§10) runs unchanged on both kinds; the `if tick { step }` lines of the original are gone.
- **Loops on.** Not offered in the first version. The loops-on tests among the 335 use an hourly tick to mean "no tick unless I step"; they move to the harness's manual ticks. A test of the loop itself (cadence, deferral) keeps the low-level API.
- **Reevaluation keeper.** `KeeperTestHarness(replaying: record)`: `advance` steps the next recorded tick or pass, and the only calls are an observer's join and leave, which take no sequence and never wait for a tick. Assumption, unprobed: it is the first case to write, for the observer whose resolver is superseded (the unprobed P4 of #1129).

## 9. What step 6 migrates, and what stays for #1136

Order inside the step-6 work: the harness first, then the migration, then the timing change. The harness is milestone-driven, so a migrated test passes on both timings: on today's timing a join ends with 0 ticks, on step 6's with 1. The migration commit is therefore green before the timing changes, and the timing commit changes no test.

Step 6 migrates what its timing breaks:
- **Fully, onto a harness-built land:** the tests whose subject is the join, the leave or the takeover (step 6's own order tests, the differential's join cases, `RejoinHoldsPlaceTests`, `IntakeAdmittedMembershipTests`, `JoinReplacedDuringOnJoinTests`, `TakeoverHandoffTests`, the transport flip tests).
- **By one call, through `init(adopting:)`:** the rest of the ~335 sites, where a join is only setup. The file's fixture stays; its `keeper.join(...)` becomes `land.join(...)`.
- The 9 benchmark and runner sites and the `DeterminismCheck` `.join` step (§7).

Left for #1136, in small batches by area: replacing the 16 fixtures and the `makeKeeper`/`makeFixture` helpers, tickless-only files, and tests that already step before they await. The end state is #1136's: direct `stepTickOnce` and `join` calls remain only in the harness and in tests of the keeper's internals.

**Where it lives.** In `SwiftStateTreeTesting`, next to `DeterminismCheck`, with `package` access. Making it public for land authors is a separate decision, after the API has carried the migration.

## 10. Probes

**Probe 1 (run 2026-12-08, origin/main ea8b2a15, macOS arm64, Swift 6.4.2, debug).** A 120-line prototype (`KeeperTestHarness` with `begin`, `reply(of:within:)`, `join`, `settle`, `advance(ticks:)`, `advance(until:)`), and `TakeoverHandoffTests`' test rewritten on it, with one body for the tickless and the tick land. The prototype's settle uses what main has: `waitForInFlightWorkForTesting` and `waitForInputDrainIdleForTesting`. Build: `Build complete!`, no `error:` line. Run: `swift test --filter HarnessProbeTests`, 7 runs, each `Test run with 1 test in 1 suite passed`. Output of one run, sorted by land kind:

```
harness[tick]: join(p1 as a) answered after 1 tick(s)
harness[tick]: p1:a loaded held after 1 tick(s)
harness[tick]: join(p1 as b) answered after 1 tick(s)
harness[tick]: p1:b loaded held after 0 tick(s)
harness[tick]: bound message: awaited a third load; not reached after 3 tick(s); state: HandoffState(_loaded: SwiftStateTree.Sync<Swift.Array<Swift.String>>(_wrappedValue: ["p1:a=none", "p1:b=saved-by-a"], _isDirty: true))
harness[tickless]: join(p1 as a) answered after 0 tick(s)
harness[tickless]: p1:a loaded held after 0 tick(s)
harness[tickless]: join(p1 as b) answered after 0 tick(s)
harness[tickless]: p1:b loaded held after 0 tick(s)
harness[tickless]: bound message: awaited a third load; the tickless land is settled and nothing can run; state: HandoffState(_loaded: SwiftStateTree.Sync<Swift.Array<Swift.String>>(_wrappedValue: ["p1:a=none", "p1:b=saved-by-a"], _isDirty: true))
```

The `join` lines of the tick land over six more runs:

```
join(p1 as a) answered after 1 tick(s)   join(p1 as b) answered after 1 tick(s)    (5 runs)
join(p1 as a) answered after 1 tick(s)   join(p1 as b) answered after 2 tick(s)    (1 run)
```

What it shows:
- **Verified:** the API's shape compiles against main and drives an existing test on both land kinds with one body. A bound that runs out throws a message that names the awaited thing; nothing hangs.
- **Verified:** settling on the keeper's idleness is not enough. On main a tick land's join needs no tick (mac-mini-3's probe P5 on the same commit: the join returns with the player inserted, and OnJoin's write applies at the next tick). The prototype still stepped 1 tick for it, and once 2: the keeper was idle because the call hadn't arrived yet, so the harness stepped on a guess. This is finding 12's hazard, and the reason §3's `begin` returns after intake and §4's rest is read from the call's phase.
- **Assumption:** the keeper can report a call's phase and "all at rest" in one wait. The join's phase comes with step 6's attempt phase. It is tested by the step-6 PR's first commit: this probe's test, asserting exact tick counts (0 on main's timing, 1 on step 6's), red on the prototype's settle and green on the phase wait.
- **Assumption:** the lockstep rule of §7, the adapter milestones' entry points, and the reevaluation harness. Not probed.

**Probe 2 (run 2026-12-08, origin/main ea8b2a15): the census of test-only hooks.** Command: `git grep -n -E "(func|var|let) +[A-Za-z_0-9]*ForTesting[A-Za-z_0-9]*" origin/main -- Sources`, minus doc-comment lines, then a script that groups by file and classifies by the name's first word (waits, holds and steps; inputs such as `set…`, `append…`, `mark…`; everything else is a read). Output:

```
adapter+router  a wait/hold/step         13
adapter+router  b read                   64
adapter+router  c input/config           22
keeper          a wait/hold/step         43
keeper          b read                   80
keeper          c input/config           25
other           c outside the harness   105
turn core       b read                   32
turn core       c input/config            1
other           distinct names   99
keeper          distinct names  132
adapter+router  distinct names   99
turn core       distinct names   33
totals: {'a': 56, 'b': 176, 'c': 153} all 385
```

Per file, the largest: LandKeeper 103, TransportAdapter 87, TurnCore 21, KeeperOwner 16, WebSocketTransport 13, KeeperTurnSide 13, ReevaluationRecorder 11, LandRouter 10. **Verified:** the counts. **Assumption:** the classification is by name, so a count can be off by a few; each batch checks its own hooks' callers before it deletes one.

**Probe 3 (run 2026-12-08, origin/main ea8b2a15): the distinct names by kind.** Command: `git grep -h -oE "(func|var) [A-Za-z0-9_]*ForTesting[A-Za-z0-9_]*" origin/main -- Sources | sort -u`, then a script where the first matching name pattern wins (counters, waits, hooks, knobs; the rest are peeks). Output:

```
1 waits                  37   e.g. afterRaceSettledForTesting, latestJoinArrivalsForTesting, leaveEndWaiterCancelsForTesting
2 hooks and holds        51   e.g. afterDestroyForTesting, afterSessionsClosedForTesting, beforeRaceWaitForTesting
3 faults and knobs       80   e.g. abandonedActionsOverrideForTesting, abandonedActionsPerLandOverrideForTesting, appendPendingItemForTesting
4 peeks                 186   e.g. abandonedGroupEndedForTesting, actionJobCountsForTesting, actionResponseTaskCountForTesting
5 invariant counters      5   e.g. actionTableViolationsForTesting, alignmentViolationsForTesting, failureTableMissesForTesting
distinct names 359
```

**Verified:** 359 distinct names. **Assumption:** the split by name; the examples show its edges (`latestJoinArrivalsForTesting` is a peek that the wait pattern caught).

**Probes (fold of Code-2's read, 2026-12-08).** None: wording of §4 and §6 only (two flow rows in the at-rest table, the flow's settle stated by §4's rule, `call.applyHeld` as the tickless hold's milestone).

The prototype and the test are not in this change; they go into the step-6 PR as its harness's first test.

## 11. Prior art

- **TCA's `TestStore`.** A test sends an action and must then receive every effect's action, each with a timeout, and `finish()` fails on work still in flight. Taken: calls as handles whose replies are asserted, and `finish()` failing on an open call. Not taken: exhaustive state assertions after every step.
- **Akka TestKit's `ManualTime`.** Time passes only when the test says so (`timePasses`), so timers fire in a stated order. Taken: ticks and the clock move only through the harness; the two orders of a race are written, not timed.
- **`elm-program-test`.** The program runs through its real `update`, effects are simulated and resolved by the test, and a failure prints what was expected and the program's current view. Taken: the production path only, harness-held resolvers, and failure messages that show where the land stands.

## 12. Open points for Review

1. Where the harness lives (§14, last paragraph), and `package` first, public later (§9).
2. The behaviour change of `DeterminismCheck`'s `.join` outcome and trace (§7).
3. `holdApply` holds the held input and every later one (§4), rather than letting later inputs pass.
4. Whether the harness and the migration go in a pull request of their own before step 6's timing change, since they are green on main's timing (§9). Recommended: yes, it takes about 335 sites out of the step-6 diff. Its cost: that pull request must add a minimal call phase for the join on main's timing (arrived, ended), which step 6 then extends.

## 13. Layers

The test framework sits at the turn-core level. The keeper harness and the adapter harness are built on it, not beside it. Agreed with Code-2, so that #954's test types and these primitives aren't designed twice.

**Layer 1: the turn driver (SwiftStateTurns, package access).** Works on any machine on the turn core.

| Primitive | What it is |
|---|---|
| The manual clock | `advance(time:)`; the turn's clock sample comes from it. |
| Call handles | `begin` returns the caller's `InputID` after intake; the reply is read by ID. |
| At rest, by phase | One wait, "answer when these calls are all at rest". See below for who classifies. |
| Settle, check, step | The loop of §2, generic over what one step is. |
| Bounds and the message frame | The step bound, the hang bound, and "awaited X; after N steps; where the call stands". |
| Worker holds | `hold`/`release` of a worker's request. The hook sits in the core's driver before it calls `perform`, debug-only, like the core's other test seams. |
| `parked(at:)` | Reads the engine's `FlowSnapshot` (#954 step 3). |

**Who says a call is at rest.** Not a requirement of `TurnMachine`: that protocol is public, and a test-only requirement would land on every machine. The driver requires a separate package protocol, and the answer comes from three places:
- **The core** answers what it already records, for any machine: an open request of the caller (running, or held when the driver holds its worker), a registered barrier wait, an armed timer or deadline, a reply already fixed.
- **The flow engine** answers for flows from its table: a queued resume is running; a result waiting for its input turn needs a step.
- **The machine** adds only what neither knows. For the keeper: "queued for a tick", and, until #954 step 5, the join's own stages.

A bare machine with no flows adopts the protocol with the core's default and writes no code.

**Layer 2: the keeper harness (SwiftStateTreeTesting).** Adds what is the keeper's:
- the land kinds: on a tick land one step is one tick, on a tickless land there is no step;
- the requests: join, leave, send, event, server input;
- `holdApply` (the keeper's drain batch), `state`, the reevaluation mode;
- lockstep for `DeterminismCheck`.

**Layer 3: the adapter harness.** Adds the routed join and the `session.registered` and `session.flipped` milestones.

**What stays separate.** #954's `FlowHarness.run` is a synchronous function over a model value: one link, no actor, no clock, no wait. It shares only `FlowSnapshot` and the stage names with the driver. The two are not merged.

**What exists today, and who writes what.**
- In test targets today (`Tests/SwiftStateTurnsTests`): the manual clock the probe actor takes, `raceHangBound`, the probe fixture's named gates (the hand-made form of the worker hold); in Sources, `waitForQuiescence` on `TurnActor` (one kind per call) and the core's `.awaitTest` waits.
- #954 step 3 (Code-2): `FlowPhase`, `FlowSnapshot` in release builds, the caller's `InputID` at submission. From step 3 a flow's carried value is erased (`any FlowValue`), so a reply read through the engine is cast by the handle; the keeper's `Reply` type is unaffected.
- New in layer 1 (the harness work): the driver, the rest wait, the loop, the bounds and messages, the worker hold as a core hook, call handles.

## 14. The test-only hooks in Sources

Sources on main declare 385 `…ForTesting` hooks under 359 distinct names (probes 2 and 3, §10). The harness should shrink that surface, not add to it.

**The target.** A production type exposes one `package` test port: hooks and configuration go in at init, one read-only snapshot comes out. Everything else test-only leaves the type.

**By kind** (359 distinct names; the classification is by name, so each count can be off by a few):

| Kind | Names | Replacement | Prior art | Shrinks in |
|---|---|---|---|---|
| 1. Waits (`waitFor…`, `…Until…`, waiter counts, arrivals) | 37 | The harness's milestones, read from the call's phase (§4, §13). Deleted. | TCA `TestStore`, `elm-program-test` | The harness-and-migration pull request deletes those whose last caller it migrates; the rest go in #1136's batches. |
| 2. Hooks and holds (`before…`, `after…`, `on…Parked`, probes, yields) | 51 | One injected hooks value given at init (the existing `HoldPoints` shape), a no-op in production. Not one stored closure per site. | swift-dependencies, Erlang's `sys` debug hooks | #1136's batches, after the port exists. The worker hold of §13 is the first, in the harness pull request. |
| 3. Faults and knobs (`set…`, `…Override…`, `append…`, `mark…`) | 80 | Fields of an injected configuration or fault plan at init, not mutable setters. | The same | Later: #1136's last batches. They need each type's init to take the plan, which touches every fixture. |
| 4. Peeks (counts, flags, tables, `current…`, `pending…`) | 186 | One `package` read-only snapshot of the model per type, or the recorded events. A test reads the value; the type has no getter per field. | The core is a model plus effects, so a test reads the model | The port and the keeper's snapshot come with the harness pull request; each batch then moves its area's peeks onto it. |
| 5. Invariant counters (`…Violations…`, misses, audits) | 5 | The core's own counters and assertions (#954's tripwires), checked by the harness after each step and at `finish()`. | The same | With #954 step 3's tripwires; the harness check in the harness pull request. |

**By group** (declarations, from probe 2): the keeper's files hold 148, the adapter and router 99, the turn core 33, and 105 are in types the harness doesn't drive in its first version (the WebSocket transport, the NIO host, the recorder, the sync tables, resolver deadlines). Those 105 keep their hooks until a harness layer reaches them; they are out of scope for #1136. The keeper's 148 declarations are 132 names: 11 hooks are declared two or three times, as the facade forwards to the owner and the owner to the core. A port read from the core removes the forwarders.

**A ratchet lint.** `scripts/check-fortesting-count.sh` counts the `…ForTesting` declarations in Sources outside the port files and compares the count with a committed baseline, as `wall-clock-baseline.txt` does for wall-clock waits. A pull request that raises the count fails; one that lowers it updates the baseline in the same change. So the number only goes down. It lands with the harness pull request, at 385.

**Where the harness lives.** Two constraints pull apart: tests import `SwiftStateTreeTestSupport`, but `DeterminismCheck` is in the `SwiftStateTreeTesting` product and needs the lockstep driver, and a product can't depend on a test-support target. Proposed: the turn driver in SwiftStateTurns and the keeper harness in `SwiftStateTreeTesting`, both `package`; `SwiftStateTreeTestSupport` holds the adapter harness and what only tests need (gates, the hang bound). Open point 1 of §12.
