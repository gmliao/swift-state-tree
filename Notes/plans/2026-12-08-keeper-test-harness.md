# One shared keeper test harness (#1136)

Rev 5.1, design note. §6 was written with the #954 work, so the two aren't designed twice. Code after Review's GO; the first user is #1097 step 6.

What rev 5.1 changes, with the harness's first pull request: §3's row for a pending action's answer, an erratum on what that pull request defers (§9), and the probe files named by path (§10).

What rev 5 changes, after Review's read of rev 4 (text only, no new mechanism): the settle stays the keeper's own test wait, as P5 ran it; the hold's protocol is closed; deadlines are a per-keeper setting; each method names its entry; the drain hold is cut down to a design with its first test; §7 matches what `DeterminismCheck` does today; P5's control is worded as far as it reaches.

What rev 4 changed, after Review's read of rev 3:
- A resolver the harness holds is at rest, with a mechanism and a probe (§2, P5).
- The settle is one wait with three outcomes (§2, §5).
- The first version's `begin` is for joins; a table says what each request kind leaves behind (§3).
- The resolver hold is the keeper's, in release builds too; the tickless seam holds the queued drain and is armed before the submission (§4).
- `DeterminismCheck` fails a script that sends an input for a player whose join is still queued (§7).
- The first pull request holds only what a probe has shown (§9).
- The turn driver is a target of its own; the core's count is pull request #1142 (§13).

## 1. Problem and decision

Tests drive the keeper through its low-level API, each file with its own setup (#1136: 16 `struct Fixture`, 15 `makeKeeper`, 82 files stepping ticks themselves). #1097 step 6 answers a tick land's join when its input is applied, inside a tick. About 77 files and 335 test functions await a join before they step the tick that applies it. They would hang. (The counts come from the inventory in pull request #1129, an open revision of `2026-12-05-concrete-keeper-actor.md`; they aren't pinned by a script here, and the migration's first run is the real count.)

The maintainer decided (2026-12-08): the production timing stays, and tests adapt through one shared harness. The harness has no test-only apply timing.

Two terms used below:
- A **call** is one request a test makes of the land (a join, a leave, an action, an event, a server input) together with its reply.
- A call is **at rest** when nothing moves it without the test: it has ended, or its input is queued and waits for a tick, or it waits on something the harness holds.

## 2. The rule that makes it deterministic

A harness that steps ticks until a task finishes depends on scheduling: a tick can run before the call's input is queued. Probe P1 shows it on main: the same join used 1 tick in six runs of seven and 2 ticks in one, where main needs none.

The harness therefore never steps on a guess. It follows one loop, **settle, check, step**:
1. **Settle:** wait until the land is settled (defined once, below). The keeper reports it.
2. **Check:** evaluate what the test awaits (a milestone or a state predicate) on one snapshot taken at that settled point.
3. **Step:** if it doesn't hold, step exactly one tick and count it against the bound. On a tickless land there is nothing to step, so the wait fails at once.

**Settled, defined once.** The land is settled when both hold:
- **Arrived.** Every call the harness began has arrived: the keeper took it at intake, or it returned without being taken (the land draining, the caller cancelled while queued, the core closed). No step runs for a call that is never taken, so the keeper can't count it. The harness notes it in a step of its own, as a held run does. When the core is closed that note is refused too, which is the `ended` outcome.
- **Nothing can run without the test.** No input drain is scheduled, or the scheduled one is the drain the harness holds (§4). No tracked request, follow-up or timer is open. Every untracked effect in flight is parked on a harness hold: effects in flight, minus runs parked on a harness hold, is 0.

The second part is about the whole core, not about the open calls. So it covers work that no call owns. Such work exists today (Review's read of main):
- a tick land's leave returns at its append, before OnLeave applies; a tick land's join returns with its kick's OnLeave and its own OnJoin only queued;
- the leave a kick starts has no caller and no ticket;
- jobs a leave cancelled stay registered until their task ends;
- the adapter asks for a join sync turn after the join returned.

**A held run is at rest (P5).** A run parks on a hold in its worker's task, off the core, so no step of the core sees that moment. The run therefore tells the core it is parked, in a step of its own, and the settle is re-checked there. P5 ran this on both land kinds, ten batches of 300: with the old session's save held, the settle returns, the state is read and no tick is stepped.

**The hold's protocol, closed.** P5's prototype chose the gate in one critical section and enrolled the run in the next. A release between the two opens the gate and sends no note; the run then enrols, notes itself parked and walks through the open gate, and the keeper's held count stays one too high. That is a false settle. The protocol is therefore:
- choosing the gate and enrolling the run are one critical section (the classic rule: enrol under the lock that picks the gate);
- a run is enrolled as itself, with a ticket per run and per arming of the hold, not as +1 on a kind. A kind held, released and held again can't be credited with an old run, and a release is idempotent;
- a release un-enrols its runs and lowers the keeper's count in a step before it opens the gate, so no settle sees a released run as parked;
- a hold armed after a run passed the point doesn't hold that run. The settle then waits for it as a running effect; a test that needs it parked arms the hold before it begins the call;
- runs still parked when the land ends or the test fails are let go at `finish()` and on teardown. `endAll` doesn't cancel an untracked worker, and a parked one keeps its core alive.

Each order gets a test with a hold between the two halves: a release between the gate's choice and the enrolment; two runs of one kind; hold, release, hold again. They are in the harness pull request's first commit, run red.

**One wait, three outcomes.** The settle is one wait, checked in one segment of the core, not a row of waits that can each be true at its own moment (P4's form). It returns one of:
- **settled**;
- **ended:** the land's core ended. An ended core answers its test waits, so without this outcome "settled" and "ended" look alike, and a tick stepped after the end would be a guess of another kind;
- **hung:** the hang bound ran out (§5).

`advance` fails on the last two.

**Where the wait lives: in the keeper, as P5 ran it.** It is one of the keeper's own test waits, answered at the end of the keeper's steps. That is enough on main because the wait is re-checked at every point where the count can fall:
- every effect the keeper starts with `Turn.run` returns an input, so its return runs a step (Review's read of `perform`; rev 4 said otherwise and was wrong). That reliance is pinned: an assertion at the end of `perform`, or a test over the effect cases, so a later effect that returns nothing fails there and not as a hung settle;
- the paths that end tracked work outside a step through `handle` (an abandoned request) answer the wait too.

From the core the wait needs only the count and a `package` read of it inside a step, both in #1142. A wait in the turn core with a machine's condition comes when a test shows a case the keeper's wait misses, written first and run red.

**Settle, then step, carries a generation.** Settle, then step, is a check, an await and an act: the shape this repository's reentrancy rule asks a ticket for. With only the harness producing inputs nothing arrives in between. But a land can produce its own: a service submits a server input, a handler starts a task. So the settle returns a generation and the step carries it. The keeper steps only if nothing arrived since; otherwise the harness fails and names what arrived. That turns a varying tick count into a named failure. Assumption, not probed.

A tick is stepped only at a settled point. So the number of ticks a script takes is a function of the script, not of the scheduler, and the generation checks that instead of assuming it.

**What a harness-built land is, and isn't.**
- **Its loops are off, and its initialization has ended.** The keeper starts its initialization in a task of its own, loops or not, and its resolvers are untracked effects. The harness's `init` is async: it returns after the initialization ended, and throws if it failed.
- **It takes the sync path of a land that never syncs by itself.** With the loops off the land has no periodic sync. "The production path" below has that qualifier, and it matters most for the adapter's first sync (§4).
- **Its wall-clock timers are off.** A wall-clock timer can append an input at any time, so a land with one armed is never settled. The keeper has two on this path:
  - a resolver's deadline (5000 ms by default). A held resolver isn't at rest while it is armed. The deadline is off through a per-keeper setting in the port's configuration value (§14), read where the deadline is computed. The suites' `.resolverDeadlinesOff` trait can't serve: it binds a task-local for the test body's closure, which nothing the harness binds in `init` outlives, and it lives in test targets a product can't import. Its first test: a keeper built with the setting computes no deadline for a run started from a step that isn't the test's task;
  - the empty-room destroy timer, a task on a wall-clock sleep armed at a leave's append. It comes from the land's definition (`destroyWhenEmptyAfter`), and no switch exists. In the first version both inits refuse a definition that sets it, by name. Without the settle's generation a timer that fired between a settle and a step would vary the tick count silently. `fireEmptyRoomTimer()` and a switch come with the first test that needs the timer.
- **A frozen land is outside the harness.** A debug freeze can hold an accepted input with no drain scheduled. The harness doesn't freeze, and a test of the freeze keeps the low-level API.
- **It has no clock to advance in the first version.** The keeper has three clocks today: the core's, the loops' and the resolver deadline's. With deadlines and timers off, the first version moves none. `advance(time:)` arrives with #954's turn clock (§6); a test of a deadline keeps the low-level API until then.
- **With an adapter there are more timers** (the sync lag timer's 250 ms loop, the failed-plan follow-up's delay). They are the adapter harness's to switch off or own, and one reason it isn't in the first pull request (§9).

## 3. The API

The loop, the bounds and the messages live in a driver at the turn-core level; the keeper harness below is built on it (§13). Plain async methods on one type. Names are placeholders until Review's GO.

```swift
let land = try await KeeperTestHarness(MyLand.definition)            // loops off; initialized
let reply = try await land.join("alice")                             // begin, then advance until it ended
try await land.advance(ticks: 3)
try await land.advance(until: "bob is hurt", within: .ticks(2)) { $0.hp["bob"] == 90 }
#expect(await land.state.hp["bob"] == 90)
try await land.finish()
```

| Method | What it does |
|---|---|
| `init(_:initialState:services:)` | Creates a live keeper with its loops off and waits for its initialization. `init(adopting: keeper)` wraps a keeper a fixture already built (§9). |
| `begin(.join(…)) -> Call<Reply>` | Submits a join without waiting for its reply. |
| `join` | `begin` plus `advance(until: call.ended)`; returns the reply or throws the refusal. |
| `leave`, `event`, `serverInput` | The keeper's own entry, awaited (`leave`, `handleClientEvent`, the server-input submit), then a settle. No handle in the first version. |
| `send` | `submitAction`, which returns at intake: the response, or "pending" with a sequence. Then a settle. |
| `jobAnswer(of: sequence)` | A pending action's job answer, as production's `awaitActionResult` gives it: an ACK on a tick land (the handler's response goes to the sender through the transport, after the tick that applies the action), the handler's response on a tickless one. Erratum, rev 5.1: rev 5 called it `result(of:)` and said "response". |
| `advance(ticks: n)` | Settles, then steps `n` ticks, settling after each. |
| `advance(until: milestone, within:)` | Settle, check, step, until the milestone holds. |
| `advance(until: label, within:, predicate)` | The same on a synchronous predicate over the state. |
| `state` | The land's state at a settled point. |
| `hold(…)` / `release(…)` | Holds resolver runs on a harness gate; lets them go. §4. |
| `holdNextDrain()` / `releaseDrain()` | The tickless seam, designed with its first test. §4. |
| `finish()` | Fails if a call is still open or a hold is unreleased; runs the flow invariants (§6). |

**Why `begin` is for joins only at first.** Arrival matters only for a call the test doesn't await. An awaited call has arrived by the time it returns, and what it leaves behind is work the settle's second part covers. What each kind returns at, and leaves behind, on main:

| Request, by the entry the harness awaits | Tick land: returns | Tickless land: returns | Left behind after it returns, and what covers it |
|---|---|---|---|
| Join | once the player is inserted; its resolvers and its kick's leave have ended | after its input turn | OnJoin: a tick (tick land). The releases of jobs the kick cancelled: effects in flight. |
| Leave | at its append; its OnLeave resolvers have ended | after its input turn | OnLeave: a tick (tick land). The releases of jobs it cancelled: effects in flight. |
| Action (`submitAction`) | at intake, a query with no input of its own | `.completed` only after the input turn applied | Its job (resolvers): effects in flight. The handler: a tick. |
| Client event | at intake, a query | after its input turn applied | Tick land: the tick. |
| Server input | at intake, a query | at intake, with the drain still queued | Tick land: the tick. Tickless: the drain, "no drain scheduled". |

The join's row is P4's and P5's; the other rows are Review's read of main, and each is confirmed by its first harness test, written first and run red. Why `send` is `submitAction`: the other entry, `handleActionEnvelope`, waits for a pending job's result, which on a tick land needs a tick, and the harness steps none until the call returns. It would hang. An action's job runs through `Turn.run`, so #1142's count covers it without a second mechanism.

**What `begin` returns when intake refuses.** A handle that has already ended; reading its reply throws the refusal. It counts as arrived (§2).

**After step 6.** A join's intake and its reply separate (the attempt phase of the step-6 design, pull request #1129), and the handle carries the attempt's ticket. `begin` then extends to the other kinds as each gets an intake that returns before its reply; on a tick land an action's intake has no input of its own today, so its handle waits for #954's caller IDs (§6).

## 4. Milestones, holds and the tickless seam

A milestone is a value the keeper can answer at a settled point. The type is open (a struct with static factories), because flows add stages per flow (§6).

| Milestone | Holds when | Who reports it | In the first pull request |
|---|---|---|---|
| `call.ended` | The reply was delivered (success or refusal). Terminal. | The keeper. | yes |
| `call.appendReady` | The call's input is queued and only a tick applies it. Tick lands only. | The keeper, from the attempt's phase. | with step 6 |
| `call.parked(at: stage)` | The call rests at a named stage (§6). | The keeper (step 6's join stages), the flow engine from #954 step 5. | with step 6 |
| `land.drainHeld` | The queued drain is held (below). | The keeper. | with its first test |
| `session.registered`, `session.flipped` | The adapter has the session; its first sync was committed. | The adapter. | with the adapter harness |

Registration and the flip are separate from the reply on purpose. With step 6 a routed join's reply, its registration and its first sync no longer happen at one point, and the transport tests that wait for registration after the reply must name which one they mean. The adapter's record of committed flips is inside `#if DEBUG` today, so `session.flipped` needs a source that exists in release builds before the adapter harness can offer it.

**The phases at a settled point.** The settle is defined on the whole core (§2). This table only describes what is read there: each open call is in one at-rest phase, and a call in a "no" row means the land isn't settled.

| Phase | At rest? |
|---|---|
| resolving (a resolver the harness doesn't hold is running) | no |
| waiting on a leave whose resolver is running | no |
| queued for a tick; waiting on a leave that is queued for a tick | yes |
| waiting on a resolver run the harness holds | yes (P5) |
| waiting on a timer or a deadline only (flows, §6) | yes, once time moves only through the harness |
| a resume queued after a release (flows, §6) | no: it steps on its own |
| ended | yes |

The table isn't transitive on its own: a join waiting on its kick's leave rests only when that leave rests, and that leave has no ticket. That is why the settle is the core's.

**Resolver holds are the keeper's.** `hold` is a keeper hold point at a resolver run, in the keeper's `perform`, where the action job's hold point already is and where the join and leave resolvers pass through one function. It is installed through the test port and compiles in release builds, so the keeper and transport tests CI runs in release keep their interleavings. It adds nothing to the core's step path. The core gets no worker hold until a core-level machine needs one.
- **What a hold can name.** A keeper effect runs a group of resolvers, so the first version holds by the handler's kind:
  - OnLeave: probed by P5;
  - CanJoin and OnJoin: the points exist in P5's patch and were never armed; first test first;
  - any action job, at the existing action-job hold point. An action type can't be named until the job's start carries it.
  
  Holding one resolver type inside a group needs a point inside the resolver executor; it comes with the first test that needs it.
- **What a release does.** It lets every parked run of the kind go. A hold point before the resolvers can't fail a run; failing one is the resolver's own doing in the first version.
- **A seam that exists only in DEBUG** puts its test inside `#if DEBUG`. It is never a no-op that passes without the interleaving.

**Holding an apply on a tickless land: hold the queued drain (designed with its first test, not probed).** On a tick land the test holds a call before its apply by not stepping. A tickless land applies in the drain its intake scheduled, and the intake queues that drain in the same step. So a hold armed after `begin` returns is too late by construction: `land.holdNextDrain()` is armed before the submission.
- **What is held.** The drain is itself a queued input of the core. Holding it keeps every pending apply waiting, in order, without touching the batch selection. Rev 3's form (filter the held input out of the ready batch) is dropped: the batch is chosen inside a synchronous step where nothing can await, and it filtered a stop's and a failure's items too.
- **It needs a branch somewhere.** The drain is queued behind the land's key, and a segment steps whatever is releasable there. Keeping that one input from stepping means a branch at the scheduling sites, or in the core. Which one is decided with the first test.
- **§2's definition counts it:** "no drain scheduled, or the scheduled one is the drain the harness holds".
- **What happens to a stop or a failure under the hold.** A tickless stop and a land-failure input each append an item and schedule the drain, so they wait for it. Other paths don't: a failure found outside a step, an in-step failure and the destroy timer start the teardown without that drain, and a drain that runs once a teardown is requested drops the pending items. Under a held drain those are the `ended` outcome, with the held items refused.
- **`finish()` has one rule for a hold still open:** it releases the hold, then fails naming it.
- Its first test is the probe: held, settled, the state read, released, applied once, with a second input queued behind it; both orders, hold then begin and begin then hold (the second must fail by name, not pass by luck); and a failure under the hold.

## 5. Bounds and failure messages

Two bounds, with different jobs:
- **The step bound** (`within: .ticks(n)`; default 8) is part of the test's meaning: how many ticks the awaited thing may take. It counts ticks only.
- **The hang bound** (60 s, a constant of the turn driver; the tests' own `testHangBound` lives in a test-only target that a product can't import) guards the settle. It is not a timing assumption: the settle returns as soon as the land rests, and the bound matters only when it never does.

Every failure names what was awaited and where things stand:

| Case | Message |
|---|---|
| Step bound ran out | `awaited join(alice)'s reply; unanswered after 4 ticks; join(alice) waits on leave(alice#3), whose OnLeave run is held` |
| Tickless, settled, not reached | `awaited "bob is hurt"; the tickless land is settled and nothing can run; state: …` |
| Settle hung | `settling before tick 3: 1 effect in flight, not held (OnJoin resolvers of join(alice)), after 60 s; hold it or let it finish` |
| The land ended | `settling before tick 3: the land ended (failure: …)` |
| An input arrived between settle and step (with the generation, §2) | `stepping tick 3: a server input arrived after the settle (PriceChanged); a land that submits its own inputs needs them held or awaited` |
| `finish()` with an open call | `finish: join(carol) never ended (queued, tick land); advance or assert its refusal` |

A failure is a thrown `HarnessFailure`, so the test stops at the wait that failed.

## 6. Flows and the chain API

**Scope.** Three test layers exist for #954, and the harness is only the third:
- A link run by name against a model (`FlowHarness.run`, #954 plan §6, step 3): no actor, no turn.
- The engine's rules on a core-level machine (`FlowProbeMachine`, step 1a): they stage an interleaving between two seams with the core's debug hooks. They never touch a keeper and stay as they are.
- A keeper's flow through the production path: the join, the leave and the drain, an action with a resolver (a one-link chain). These use `KeeperTestHarness`.

So none of step 1a's or step 2b's tests migrate (read from pull request #1118, not on main yet: 1a's suite builds `FlowProbeActor`, no keeper). The users are step 1b's and step 5's acceptance set (#954 plan §7 step 1), then step 6's leave and drain tests.

**A call is a handle.** A flow spans turns, so "submit" and "await the reply" are separate:
```swift
let call = try await land.begin(.join("alice"))
try await land.advance(until: call.parked(at: "takeover"), within: .ticks(4))
#expect(await land.flow(of: call)?.waitingOn == "leaveEnd(alice#4)")
try await land.advance(until: call.ended, within: .ticks(4))
#expect(await call.reply == .success(...))
```
A test that doesn't care about stages calls `land.join` and never names one.

**Where a test can stop: parking points only.** A flow is observable only between segments. It rests at four places (read from `FlowRecord` in pull request #1118: `inFlight`, `waitKey`, `inputTurn`, `resumeQueued`):
1. a request in flight (a `.prepare` link's resolver);
2. a gate's wait on a key (the takeover waiting for the old session's leave);
3. a result delivered and waiting for its input turn (on a tick land it rests there until the next tick; on a tickless land it rests only while the drain is held, §4);
4. a resume queued after a release.

The harness stops a flow at 1 by holding the resolver, at 2 by not supplying the event, at 3 by not stepping the tick. It doesn't stop at 4 or between a validate and its apply. Those are seams inside the engine, and their interleavings belong to the engine's seam driver (#954 plan §6).

**The harness holds resolvers; tests never time them.** `land.hold(...)` makes the named resolver runs wait on a harness gate (§4 says what a hold can name in the first version). `land.release(...)` lets them go. Without a hold a resolver runs to completion on its own. This replaces per-test gates.

**Settling with flows.** A flow's progress comes from worker completions and hops as well as ticks. Settled is §2's one definition. For a flow, the phase read at a settled point comes from its record: a flow is at rest when its request is one the harness holds, when it waits on a key or a timer, or when its result is queued for a tick. It is not at rest while a resume is queued or an unheld request runs. Lesson applied: #1091 (a `.followUps` quiescence wait didn't cover a gate's result that steps after its follow-up closed), so the wait names every kind of pending work. Assumption: the keeper can report this in one read; today `waitForQuiescence` takes one kind at a time.

**Time (not in the first version; it arrives with #954's turn clock, §2).** A link's deadline and a gate's timeout come from the turn's clock sample. The harness owns the manual clock: `land.advance(time: .seconds(5))` moves it and settles, and `land.advance(toDeadlineOf: call)` needs no literal. The two orders of a race are stated, not timed: release then advance time, or advance time then release.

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

`DeterminismCheck.run` is public and applies a script to several keepers. It takes tick lands only (a tickless land is refused today). Its `.join` step awaits the join on each keeper, one keeper after another, and only `.ticks(n)` steps ticks and compares snapshots.

**`.ticks` stays the only source of ticks.** A `.join` step never steps one, so tick numbers don't move and every tick keeps its snapshot comparison.

**A script that sends an input for a player whose join is still queued fails, and names the fix.** With step 6 a join is applied in a tick. A script such as `[.join("p1"), .action("p1", …), .ticks(600)]` would then send the action to a land p1 hasn't joined: refused, or prepared against another state, where today it runs. The check doesn't guess a tick for it. It fails before the action is sent: "p1's join is queued; put `.ticks(1)` before its action". The same holds for a leave right after a join. A script's last join that no tick applies passes; it is compared at intake only, and the documentation says so.

**What this rule fails at this head, all to be changed in the step-6 pull request:**
- the doc comment's example in `DeterminismCheck.swift`;
- `detScript` in `DeterminismCheckTests` (two joins, then an action), which `DeterminismCheckTests` and `DeterminismTraceTests` share, the cross-process trace suites included;
- three scripts in `DeterminismResolverActionTests`. One is `[.join("p1"), .leave("p1"), .action("p1", …), .ticks(1)]`, whose subject is an action from a player who has just left. With a tick after the join it keeps that subject: `[.join("p1"), .ticks(1), .leave("p1"), .action("p1", …), .ticks(1)]`. An input right after a join, before any tick, stops being a shape the check can run on a tick land; a test of it belongs to the keeper's own tests;
- the two examples in `docs/core/reevaluation.md`, in both languages.

Each shape gets a test: the join followed by an action, by a leave, by a tick, and by the script's end.

**Lockstep is new behaviour**, with a test of its own. The check drives every run through one harness each:
1. A join step calls `begin` on every keeper, then settles every keeper. Any other input step calls the awaited entry on each keeper in turn, as today, then settles every keeper: an awaited call has arrived when it returns (§3), so no handle is needed.
2. The outcome at intake is compared as today. A join reads `queued`. A refusal decided at intake is compared there.
3. A `.ticks` unit steps every keeper exactly once, settles them all, then compares the snapshots as today, and also the replies of the joins that ended in that tick, in call order.
4. No keeper is stepped while another is unsettled.

Its test: two runs of one land where one run's resolver is held; no keeper is stepped until both are settled, and both take the same ticks. Not probed.

**The stored trace, format 3.** Format 2 holds the fingerprint, the ticks and the outcomes, and an outcome's hash covers its kind only. The trace leaves an outcome's detail text out on purpose: it carries a server input's sequence and a reflected error, which prints a per-launch address for a private type and changes when the framework rewords. With a join that reads `queued` at intake, two builds that differ only in that join's reply would give the same trace. Format 3 adds, per ended join, the tick it ended in and a hash of its reply's stable form: joined or refused, and for a refusal the refusal's case name, never its reflected text. A trace of an older format fails as `traceStale`; without the format move a changed outcome would fail as `.diverged`, which would blame the land. No stored trace exists in this repository.

**What changes for users** (behaviour of a public API; no signature changes; listed for the maintainer in the step-6 pull request):
- a script that acts for a player right after their join must put a tick between;
- a join reads `queued` at intake, and its reply is compared at the tick that applies it;
- stored traces of format 2 go stale.

## 8. Tick and tickless lands, live and reevaluation keepers

- **Tick land.** The harness owns ticks; the keeper's loops are off. A test never calls `stepTickOnce`.
- **Tickless land.** Nothing to step. Calls end in the drains their intake schedules, and the settle waits for those. A wait that isn't met at a settled point fails at once.
- **One test body for both.** The probes' test runs unchanged on both kinds; the `if tick { step }` lines of the original are gone.
- **Loops on.** Not offered. The loops-on tests among the 335 use an hourly tick to mean "no tick unless I step"; they move to the harness's manual ticks. A test of the loop itself (cadence, deferral) keeps the low-level API.
- **Reevaluation keeper: not in the harness yet.** A reevaluation keeper has no turn core, so neither the driver nor the settle wait exists for it. It joins the harness when #612 puts replay on the core. Until then the one observer test step 6 needs (a superseded observer's resolver) stays on the low-level API.

## 9. What step 6 migrates, and what stays for #1136

Order: the harness first, then the migration, then the timing change. `land.join` ends with 0 ticks on today's timing and with 1 on step 6's. What that means depends on what the test asserts:
- **A condition** (the state, a reply, a membership): the test passes on both timings unchanged.
- **Anything numbered by ticks** (a tick id, a record frame, a golden, a sync count): the numbers shift by the join's tick. Such a test writes its ticks itself: `begin(.join(…))`, `advance(ticks: 1)`, then the call's reply. That form steps the same ticks on both timings.
- **A join that must be applied before tick 0** (`SyncStreamProducerTests`' seed asserts `observedTickId == -1`, the first sync reading the state before tick 0). No form steps the same ticks on both timings: the expected value changes with the timing. The timing pull request lists these tests with their new expectations.

Review sampled 25 of the 88 tests that join and then step ticks: 11 assert on tick-indexed output, 9 on conditions only, 4 compare two runs of themselves, and 1 is unclear. That is a floor, not a rate.

**Finding the second kind.** The harness has a switch, for main's timing only: a tick land's `land.join` steps one tick after its reply, as step 6 will. The migrated suite runs once with the switch on, and each test that fails is rewritten in the explicit form. The switch is deleted by the timing change. Its limits:
- a takeover's join takes two ticks under step 6 (the old leave's, then its own);
- a join refused before it is queued takes none, and the switch steps one after every reply.

Tests in those two groups are checked by hand.

**`init(adopting:)`, and what it refuses.** The one-call migration keeps a file's fixture and changes its `keeper.join(...)` to `land.join(...)`. But the fixture decided the conditions §2 rests on. Adopting checks them and refuses by name:
- the keeper's loops are running;
- resolver deadlines are armed (the suite lacks the trait);
- the definition has an empty-room timer.

A refused site isn't migrated by one call: its fixture changes, or it moves to a harness-built land. How many of the 335 sites pass is not known; the refusals of the first migration run are the count.

**The first pull request holds what P5 has shown, plus a named list of pieces it hasn't.** Shown by P5: the keeper's settle wait, joins through `begin`, the OnLeave hold, on both land kinds. Not shown, each with its first test written first and run red in that pull request's first commit:
- the hold's closed protocol (a release between the gate's choice and the enrolment);
- arrival for a join refused before it steps;
- `send` on a tick land, and the other table rows of §3;
- the `ended` and `hung` outcomes;
- the per-keeper deadline setting, and the refusal of a definition with an empty-room timer;
- `init(adopting:)` and its refusals, with the one-call migration of the sites where the join is setup.

**Erratum, rev 5.1: what the first pull request holds and what it defers.** It holds the turn driver, the keeper's settle wait and port, joins through `begin`, `leave`, `send` and `jobAnswer`, the hold with its closed protocol (OnLeave tested), the three outcomes, the deadline setting (join, leave and action runs), the refusal of an empty-room timer, the assertion that every keeper effect returns an input, the `ForTesting` ratchet, and one existing suite moved onto it (`TakeoverHandoffTests`). After Review's first round on that pull request it also holds:
- the harness builds its keeper through `LandKeeper.init(withoutEagerInitialization:)`, whose one caller in Sources a census test pins, then starts and awaits the land's initialization itself, with its deadline off, and names a failed one;
- the settle refuses while a teardown is requested and not started;
- a frozen land is refused by name, read in the settle's own step from the keeper's freeze state: it holds its intakes and steps no tick until a resume, and the harness has none. Rev 5.1's first form read the core's armed timers, which don't include a barrier wait's timeout; that read is gone;
- a join the harness didn't begin is refused by name, at that settle or a later one; the per-kind deadline overrides are emptied for a run the harness drives; `leave` refuses under its own hold; a dropped harness lets its parked runs go.

Deferred to the pull requests that follow, each with its first test:
- `init(adopting:)`, its refusals and the one-call migration;
- `event` and `serverInput`, and the table rows of §3 they confirm;
- the generation between a settle and a step;
- cancelling a begun call: the keeper's join hands its cancellation to a task that sends the wake later, a hand-off no count covers yet. This version closes the door instead: a call's task isn't reachable from a test. The counted form (a count raised at the cancellation and lowered in the wake's step, with a `cancel` on the harness) comes with its first test;
- a join the test makes on the keeper directly while one of the harness's own is on its way can stand in for it at one settle, and is refused at a later one; counting the harness's own arrivals waits on step 6's join ticket;
- `finish()`'s "never ended" case, which no join can reach before step 6.

One case in the list above was never red: a join begun on an ended land. Its task ends on its own, so the reply read the refusal whichever way the settle answered. The case pins the behaviour.

**The benchmark and runner sites.** Of the 9 that join and then tick, at least two are in the `Examples/GameDemo` package (a benchmark and the reevaluation runner; its tests join a keeper directly too). A `package` harness doesn't reach another package. Under step 6's timing those sites either step their own tick through the public API, or wait for a public harness entry. That is a decision for the maintainer when step 6 lands.

Each further piece arrives in the change that needs it, with its first test written first and run red:
- `holdNextDrain` with its probe test (§4);
- lockstep and `DeterminismCheck` with the two-run test (§7);
- the adapter harness with the flip tests;
- the settle's generation (§2);
- the tests whose subject is the join, the leave or the takeover (step 6's own order tests, the differential's join cases, `RejoinHoldsPlaceTests`, `IntakeAdmittedMembershipTests`, `JoinReplacedDuringOnJoinTests`, `TakeoverHandoffTests`) with step 6, which gives them `appendReady` and `parked(at:)`.

Left for #1136, in small batches by area: replacing the 16 fixtures and the `makeKeeper`/`makeFixture` helpers, tickless-only files, and tests that already step before they await. The end state is #1136's: direct `stepTickOnce` and `join` calls remain only in the harness and in tests of the keeper's internals.

## 10. Probes

Sources and observed output are files under `Notes/plans/probes/2026-12-08-keeper-test-harness/`. All ran on macOS arm64, Swift 6.4.2, debug. The test code and the Sources patches of P1, P4 and P5 are throwaway: they were never committed to a branch, and each Sources patch was reverted right after its run.

| Probe | Files | Answer |
|---|---|---|
| P1 | `Notes/plans/probes/2026-12-08-keeper-test-harness/P1-prototype-on-main.md`, `Notes/plans/probes/2026-12-08-keeper-test-harness/P1-prototype-on-main.out` | **Verified:** the API's shape compiles against main and drives `TakeoverHandoffTests`' test on a tickless and a tick land with one body; a bound that runs out throws a message naming what was awaited. **Verified:** settling on the keeper's idleness steps ticks on a guess (1 tick for a join that needs none, 2 in one run of 7). |
| P2 | `Notes/plans/probes/2026-12-08-keeper-test-harness/P2-fortesting-census.py`, `Notes/plans/probes/2026-12-08-keeper-test-harness/P2-fortesting-census.out` | **Verified:** 385 `…ForTesting` declarations in Sources; by group 148 keeper, 99 adapter and router, 33 turn core, 105 elsewhere. |
| P3 | `Notes/plans/probes/2026-12-08-keeper-test-harness/P3-fortesting-kinds.py`, `Notes/plans/probes/2026-12-08-keeper-test-harness/P3-fortesting-kinds.out` | **Verified:** 359 distinct names. **Assumption:** the split by name into five kinds (37, 51, 80, 186, 5). |
| P4 | `Notes/plans/probes/2026-12-08-keeper-test-harness/P4-settle-by-phase.md`, `Notes/plans/probes/2026-12-08-keeper-test-harness/P4-settle-by-phase.out` | **Verified:** the core's `waitForQuiescence([.followUps, .requests])` does not see the keeper's resolvers (6 of 300 runs stepped a tick on a guess). **Verified, for one script with one call in flight at a time:** counting join and leave resolver effects in flight gives the same ticks in every run. Superseded by P5 for the held case. |
| P5 | `Notes/plans/probes/2026-12-08-keeper-test-harness/P5-held-resolver-at-rest.md`, `Notes/plans/probes/2026-12-08-keeper-test-harness/P5-held-resolver-at-rest.out` | **Verified:** with one settle wait checked in one segment (arrived, no drain scheduled, effects in flight minus held runs is 0), an OnLeave run held by the harness is at rest: the settle returns, the state is read, 0 ticks are stepped. 300 of 300 in every batch of ten, on both land kinds. **Not shown by its control:** see below. |

**P4's reach, as its output shows it.** One script, one call in flight at a time, no action and no refusal. On the tick land the exact pattern (0, 1, 0, 1 ticks for the join, its load, the rejoin, its load) is main's timing: a join is answered without a tick, and its OnJoin write lands at the next tick. On the tickless land a tick count can't show a guess, since nothing is stepped; what those rows show is that no wait failed at a point wrongly called settled. Its held case ran on the tick land only, 20 times, and decided "did not return" by a 50 ms sleep; P5 replaces it. The `.out` file holds four of its batches in full; the others were read on the terminal and not kept.

**P5's reach.** The same script with a harness hold on the old session's save (OnLeave only; the CanJoin and OnJoin points were never armed), and a control without the hold. It ran on main plus #1142's first commit, which isn't on main yet; the `.out` header names both.
- **The held case stands:** the settle returned and the state was read while the run was parked.
- **The control doesn't show what its line says.** It starts the settle in a task, reads the core five times and then reads whether the settle had returned. Nothing shows that the task had registered its wait before those reads: had it not started, the line would read `false` whatever the settle would do. So "an unheld running resolver keeps the land unsettled" is not verified by P5. P4's control (20 runs, by a 50 ms sleep) is the weaker evidence there is. The harness pull request's first commit has it as a test, with the wait confirmed parked before the reads and still parked after them.
- Not covered: an action, a refusal, the release-between race of §2, Linux's scheduler.

**Still assumptions, not probed:**
- that an unheld running effect keeps the land unsettled, with a witness (above);
- the hold's closed protocol (§2);
- arrival for a join refused before it steps, and the table rows of §3 other than the join's;
- the `ended` and `hung` outcomes, and the wait's reading of tracked requests, follow-ups and timers;
- the generation between settle and step (§2);
- the per-keeper deadline setting (§2);
- `holdNextDrain` (§4);
- lockstep and trace format 3 (§7);
- the adapter harness: its milestones, its timers, and its settle, whose list is longer than the keeper's (inbound drains, action-response tasks, repair tasks, the join waiter's timeout, the writer, a router disconnect, a noted failure);
- how many of the 335 sites `init(adopting:)` accepts (§9).

**Probes (the pull request's rounds, 2026-12-08).** None new: the erratum above lists what the code holds after the review rounds, and each added case's failing run on the code before its fix is quoted in the pull request.

**Probes (rev 5.1, 2026-12-08).** None new; the table above names each probe's files by path. The pull request's tests are its own evidence, listed in its body.

**Probes (rev 5, 2026-12-08).** None new: text only. P5's control is reworded as not showing registration, and P1's count corrected to six runs of seven.

**Probes (rev 4, 2026-12-08).** P5 above, in file form; P4's `.out` gained the three batches that were kept.

## 11. Prior art

- **TCA's `TestStore`.** A test sends an action and must then receive every effect's action, each with a timeout, and `finish()` fails on work still in flight. Taken: calls as handles whose replies are asserted, and `finish()` failing on an open call. Not taken: exhaustive state assertions after every step.
- **Akka TestKit's `ManualTime`.** Time passes only when the test says so (`timePasses`), so timers fire in a stated order. Taken: ticks and the clock move only through the harness; the two orders of a race are written, not timed.
- **`elm-program-test`.** The program runs through its real `update`, effects are simulated and resolved by the test, and a failure prints what was expected and the program's current view. Taken: the production path only, harness-held resolvers, and failure messages that show where the land stands.

## 12. Points decided in review

1. The turn driver is a target of its own; the keeper harness is in `SwiftStateTreeTesting`; both `package` (§13, §14).
2. `DeterminismCheck` changes as §7 says; listed for the maintainer in the step-6 pull request.
3. The core counts untracked effects in flight, as a `package` kind with a `package` read inside a step: pull request #1142. That is all the harness needs from the core.
4. The settle is the keeper's own test wait in the first version, not a wait of the turn core (§2).
5. A definition with an empty-room timer is refused in the first version (§2).
6. Resolver runs are held by handler kind (§4).
7. The harness and the migration go in a pull request of their own before step 6's timing change, code-first: its first commit holds the red tests of §9's list.

Open, for the maintainer when step 6 lands: what the benchmark and runner sites in the `Examples/GameDemo` package do under the new timing (§9).

## 13. Layers

The test framework sits at the turn-core level. The keeper harness and the adapter harness are built on it, not beside it. Agreed with the #954 work, so that its test types and these primitives aren't designed twice.

**Layer 0: what must be inside the turn core (SwiftStateTurns).** One thing, in #1142: the count of untracked effects in flight, `TurnWork.effects`, with a `package` read of it inside a step. The keeper runs its join, leave, initialize and destroy resolvers and its action jobs through `Turn.run`, which the core documents as untracked; `pendingWork` and `waitForQuiescence` didn't count it (P4). The settle wait itself is the keeper's (§2).

**Layer 1: the turn driver, a test-support target of its own** (as Akka's TestKit and `swift-testing` are separate artifacts). `package` access reaches across the package's targets, so the driver needn't live in the module that ships. That keeps the loop, the bounds and the messages out of the core's inlinable and benchmark checks. `SwiftStateTreeTesting` depends on it.

| Primitive | What it is |
|---|---|
| Call handles | A submission and its reply, read apart. |
| Settle, check, step | The loop of §2, generic over what one step is and over the machine's settle wait; the three outcomes; later the generation. |
| Bounds and the message frame | The step bound, the hang bound, and "awaited X; after N steps; where things stand". |
| `parked(at:)` | Reads the engine's `FlowSnapshot` (#954 step 3). |
| The manual clock | With #954's turn clock, not in the first version (§2). |

No worker hold in this layer (§4).

**Who says where a call stands.** Not a requirement of `TurnMachine`: that protocol is public, and a test-only requirement would land on every machine. The driver requires a separate package protocol, and the answer comes from three places:
- **The core** reports what it records, by key: open requests, barrier waits, armed timers, effects in flight. It doesn't know which call an open request belongs to.
- **The flow engine** maps a call to its work: caller to flow instance to request. For flows it also answers the phase: a queued resume is running; a result waiting for its input turn needs a step.
- **The machine** adds what neither knows. For the keeper: "queued for a tick", the runs parked on its holds, and, until #954 step 5, the join's own stages and which call they belong to.

A bare machine with no flows adopts the protocol with the core's default and writes no code.

**Layer 2: the keeper harness (`SwiftStateTreeTesting`).** Adds what is the keeper's: the settle wait, the land kinds (on a tick land one step is one tick, on a tickless land there is no step), the requests, resolver holds, `holdNextDrain`, `state`, and lockstep for `DeterminismCheck`.

**Layer 3: the adapter harness (`SwiftStateTreeTestSupport`, which already depends on Transport).** Adds the routed join and the `session.registered` and `session.flipped` milestones. Not in the first pull request.

**What stays separate.** #954's `FlowHarness.run` is a synchronous function over a model value: one link, no actor, no clock, no wait. It shares only `FlowSnapshot` and the stage names with the driver. The two are not merged.

**What exists today, and who writes what.**
- In test targets today (`Tests/SwiftStateTurnsTests`): the manual clock the probe actor takes, `raceHangBound`, the probe fixture's named gates; in Sources, `waitForQuiescence` on `TurnActor` and the keeper core's `.awaitTest` waits.
- #954 step 3: `FlowPhase`, `FlowSnapshot` in release builds, the caller's `InputID` at submission. From step 3 a flow's carried value is erased, so a reply read through the engine is cast by the handle; the keeper's `Reply` type is unaffected.
- New in layers 0 to 2 (the harness work): the count (#1142), the driver, the keeper's settle wait and harness.

## 14. The test-only hooks in Sources

Sources on main declare 385 `…ForTesting` hooks under 359 distinct names (P2, P3). The harness should shrink that surface, not add to it.

**The target, with a fixed shape.** A production type exposes one `package` test port with four members and no more: one hooks value and one configuration value going in at init, one read-only snapshot and one settle wait coming out. Everything else test-only leaves the type.

**By kind** (359 distinct names; the classification is by name, so each count can be off by a few):

| Kind | Names | Replacement | Prior art | Shrinks in |
|---|---|---|---|---|
| 1. Waits (`waitFor…`, `…Until…`, waiter counts, arrivals) | 37 | The settle and the milestones (§2, §4). Deleted. | TCA `TestStore`, `elm-program-test` | The harness-and-migration pull request deletes those whose last caller it migrates; the rest go in #1136's batches. |
| 2. Hooks and holds (`before…`, `after…`, `on…Parked`, probes, yields) | 51 | The port's hooks value (the existing `HoldPoints` shape), a no-op in production. Not one stored closure per site. | swift-dependencies, Erlang's `sys` debug hooks | #1136's batches, after the port exists. The resolver hold of §4 is the first, in the harness pull request. |
| 3. Faults and knobs (`set…`, `…Override…`, `append…`, `mark…`) | 80 | Fields of the port's configuration value, not mutable setters. | The same | Later: #1136's last batches. They need each type's init to take the value, which touches every fixture. |
| 4. Peeks (counts, flags, tables, `current…`, `pending…`) | 186 | The port's snapshot, or the recorded events. A test reads the value; the type has no getter per field. | The core is a model plus effects, so a test reads the model | The port and the keeper's snapshot come with the harness pull request; each batch then moves its area's peeks onto it. |
| 5. Invariant counters (`…Violations…`, misses, audits) | 5 | The core's own counters and assertions (#954's tripwires), checked by the harness after each step and at `finish()`. | The same | With #954 step 3's tripwires; the harness check in the harness pull request. |

**Checked against the hooks tests use most** (Review's count of references in `Tests/` on main):

| Hook | References | Where it goes |
|---|---|---|
| `waitForOutboundIdleForTesting` | 140 | Kept. The outbound writer isn't driven by the keeper harness; a migrated test that asserts on sent frames still calls it after `advance`. It becomes part of the adapter harness's settle. |
| `waitForRecorderSubmissionsForTesting` | 82 | Kept, for the same reason: the recorder is outside the first version. A test that asserts on a record calls it after `advance`. |
| `waitForFailureForTesting` | 58 | The settle's `ended` outcome with the failure, and a field of the snapshot. |
| `reentryViolationsForTesting` | 45 | Kind 5: checked by the harness after each step; also a snapshot field for the tests that expect one. |
| `lateReentriesAppliedForTesting` | 43 | The same. |
| `waitForInFlightWorkForTesting` | 42 | Replaced by the settle. |
| `setInTurnProbeForTesting` | 39 | The hooks value. |

So the two most-used hooks stay after the first migration. The count the first pull request can honestly promise to lower is the waits its migrated tests no longer call.

**By group** (declarations, from P2): the keeper's files hold 148, the adapter and router 99, the turn core 33, and 105 are in types the harness doesn't drive in its first version (the WebSocket transport, the NIO host, the recorder, the sync tables, resolver deadlines). The keeper's 148 declarations are 132 names: 11 hooks are declared two or three times, as the facade forwards to the owner and the owner to the core. A port read from the core removes the forwarders.

**A ratchet lint, with two numbers.** `scripts/check-fortesting-count.sh` compares two counts with a committed baseline, as `wall-clock-baseline.txt` does for wall-clock waits:
- the `…ForTesting` declarations in Sources outside the port files: a pull request that raises it fails; one that lowers it updates the baseline in the same change;
- the members of the port files: it may rise only with a line in the pull request saying which hooks it replaced, so the surface can't grow inside the ports unseen.

It lands with the harness pull request. Limit: a hook named without the suffix isn't seen; the fixed shape above is what keeps such a member out of a port.

**Where each piece lives, and through what it reaches the types.** `DeterminismCheck` is in the `SwiftStateTreeTesting` product and needs the lockstep driver, and a product can't depend on a test-only target. `SwiftStateTreeTesting` depends only on `SwiftStateTree` and imports it without `@testable`.

| Piece | Target | Reaches production through |
|---|---|---|
| The count and its in-step read | SwiftStateTurns, `package` | they are the core's |
| The turn driver | a test-support target of its own, `package` | the core's package entries |
| The keeper harness, lockstep | `SwiftStateTreeTesting`, `package` | `KeeperTestPort`, a `package` type in SwiftStateTree. Most of what it carries is internal today (the in-flight wait, `installHolds`); the port is where it becomes `package`. |
| The adapter harness | `SwiftStateTreeTestSupport` | `AdapterTestPort`, a `package` type in SwiftStateTreeTransport: the session milestones, the flip hold, the queue's settle. |
