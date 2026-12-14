# Keeper sub-models

Status: proposal for Review and the maintainer (#1382), 2026-12-12, at main `7f2e46a5`.
#1382 stays open; this note is its design step. Related: #1335 §7 (the groups and their
order), #1342 (F3, which moved the membership fields as fields only).

## 1. What a sub-model is

`KeeperModel` is the keeper's state: a value mutated only inside synchronous turns. It holds
about a dozen groups of fields (members, action jobs, ticks, flows, the input queue, lifecycle,
and so on). Today any `KeeperModel` method can write any field. After F3, for example, about 35
methods still write `membership.` fields directly, and nothing keeps the rules that tie those
fields together.

A **sub-model** is a struct inside `KeeperModel` that owns one group's data and keeps that
data's invariants. An invariant here is a statement about the fields that is true after every
turn, such as "a join attempt that holds a place has that place in its player's reservations".

A sub-model follows four rules (the maintainer's decision on #1382):

1. **It keeps its own invariants.** Its fields change only through its own methods. Where
   possible the fields are `private(set)`, so the compiler finds every direct write.
2. **Callers state intent.** They call `begin`, `end`, `noteLeave` and the like. They don't
   set fields.
3. **Inputs come in as parameters; effects go out as return values.** A sub-model holds no
   `KeeperTurnSide`, `KeeperBehavior`, logger or probe, and calls none. What the caller must do
   next (log, probe, schedule a turn) comes back in the method's result. Such results are not
   `@discardableResult`, so a caller that ignores an effect gets a compiler warning.
4. **It is testable alone.** Unit tests and invariant tests run without a keeper, and it reports
   its broken invariants (`invariantViolations()`, §5) so the harness can check them after every
   turn.

A sub-model exists only where a real invariant spans its fields. A group of counters with no
rule between them is not a sub-model: it stays as plain fields (or one plain counters struct),
and wrapping it in methods buys nothing. This is Vernon's "model true invariants in consistency
boundaries", and his warning against grouping for convenience (Prior art, §9).

## 2. The model as coordinator

A decision that needs more than one sub-model stays on `KeeperModel`. For example:

- a join's intake reads `players` (membership) and `isDraining` (lifecycle);
- a teardown clears members, flows, the input queue and the action jobs.

`KeeperModel` makes such a decision in one turn by reading the sub-models it needs and then
calling their methods, in order. There is no message bus or per-sub-model action enum between
sub-models: inside one synchronous turn every write is already atomic, so a method call is
enough.

Signals go upward as values. A sub-model method returns a small result, for example
`.leaveEnded(player, generation)` or "these tickless turns ended", and `KeeperModel` acts on it:
it logs, probes, or calls another sub-model. A sub-model never reaches into a sibling. (This
is Elm's OutMsg, and TCA's delegate actions.)

Sub-models refer to each other's records by ID (`PlayerID`, an attempt number, a sequence
number), never by holding a copy of another sub-model's record.

What the coordinator keeps, by the co-write read at `7f2e46a5`, is small:

- **the sequence allocator.** The input queue and the recorder share one sequence counter.
  It stays on `KeeperModel`; a sub-model that needs a number gets it as a parameter, or
  returns "needs a number" to the caller.
- **the teardown fan-out.** One coordinator method calls each sub-model's teardown
  (`membership.clearForTeardown()` and the like).

Each join link writes at most one group (its verdicts write none), so the join flow doesn't
widen this API. Flows have one cross-write (`flowAppendInputTurn`: flows, queue and record),
which goes through the allocator above.

## 3. The groups

From a worker's inventory of every `KeeperModel` field and its direct writers at `7f2e46a5`,
ranked by readiness. "Leaks" are writes from outside the group's own functions that must
become returned results first.

| # | Group | Fields (main ones) | Key invariant | Coupling and leaks | Ready |
|---|---|---|---|---|---|
| 1 | Failure counters | `failureIDs`, `failureTableMisses`, `stateHashUnavailableTotal`, `supersededSenderRejections` | each only grows | none | now; plain fields, not a sub-model (§1) |
| 2 | Action jobs and slots | `actionJobs`, `actionSlots`, `ticklessJobWork`, `ticklessJobTurns`, `actionJobWaitsParked` | `checkActionTables` (already coded, `LandKeeper.swift:4263`); `ticklessJobWork` keys ⊆ `actionJobs` keys | writers in `LandKeeper.swift:4263–4960`; leaks: `ticklessJobTurns` from `resumeInputTurnWaiters` and `dropPendingInputs`, `actionJobWaitsParked` from `handle` and `endCore` | after the two leaks return results |
| 3 | Membership (with players) | `players`, `entryGenerations`, `rejoinReservations`, `rejoinReservationEpochs`, `leavesInFlight`, `joinAttempts`, `joinAttemptNumbers`, `joinInputTurnTakesSequence` | I1–I4 below | co-written 8 times (every leave and teardown) | attempts part now; with players as step 2 (§7) |
| 4 | Debug freeze | the freeze's active request, its held inputs | an active freeze ⇒ frozen | `resumeStep` moves the held inputs into `pendingItems` | after `resumeStep` returns the released items |
| 5 | Sync | the fold counters, and the `joinSync*` fields moved out of membership | overdue ≤ folded | every `joinSync*` writer is a sync function | fold counters now |
| 6 | Ticks | `lastCommittedTickId`, `nextTickId`, `ticksInFlight` (`KeeperTicks`) | `lastCommitted` < `next`; `ticksInFlight` ≥ 0, not ≤ 1: a second `.tickDue` starts a tick while the first one's record is held (KeeperCorePathTests' out-of-order records row, MF1; probe on #1382) | low | done |
| 7 | Flows | `FlowTable` and its flags | the table is self-contained already | flags wait for F4–F6 | table now; flags later |
| 8 | Input queue | `pendingItems`, `serverInputsInFlight` | `serverInputsInFlight` == the server items queued or held | F5 rewrites it | after F5 |
| 9 | Reevaluation and record | the recorder's state | — | #612 | after #612 |
| 10 | Lifecycle | `drainPhase`, `destroyHandlersStarted`, `destructionFinished` | finished ⇒ handlers started ⇒ `drainPhase` ≠ `.notStarted` | cross-writes in `stopBegin`, `handle`, `completeShutdownTurn` (F5 rewrites them) | last, after F5/F6 |

Not placed: `landRandom`, `state` (the land's state, which handlers own), `testWaitsParked`,
`requestedSyncTurnsForTesting`. The re-entry guard has no model field; it is on `KeeperBehavior`.

**Membership's invariants.**

- I1: an attempt that holds a place has it in its player's reservations:
  `joinAttempts[a].place = p ⇒ p ∈ rejoinReservations[joinAttempts[a].requested]`.
- I2: no player maps to an empty reservation set.
- I3: every reservation epoch is below the epoch counter's next value.
- I4: a player with a leave in flight has no entry: `leavesInFlight[p] ≠ nil ⇒ players[p] == nil`.

I4 spans `players` and `leavesInFlight`. The two are written together in every leave and
teardown (`leaveBegin`, `failLand`, `stopBegin`, both `tearDown`s, `runForceShutdown`,
`applyPendingItem`, `handle`): eight co-writes. That is why membership takes `players` and
`entryGenerations` with it (§7), and why the teardown's clear becomes one
`membership.clearForTeardown()`.

The `joinSync*` fields (`joinSyncTurnBinding`, `joinSyncTicks`, `joinSyncWaitsForCommit`
and their test counters) move from membership to sync: every function that writes them is a
sync function.

## 4. How a boundary is drawn

The maintainer's decision, 2026-12-12. A sub-model's boundary goes around the fields that change
together and share an invariant. This is the Common Closure Principle (what changes together
stays together) applied to state, and DDD's consistency boundary (an aggregate encloses a true
invariant).

1. **A new field names its sub-model and the invariants it shares.** If its author can't name
   them, the boundary isn't settled, and the field doesn't go in yet.
2. **A function that writes two sub-models is a signal.** Either the two merge, or one of them
   returns a result and `KeeperModel` coordinates (§2).
3. **A full co-write scan runs only when a boundary is drawn or moved**, for example before
   each of #1335 §7's groups is split. The scan lists the direct writes of every function, then
   counts the pairs of groups that one function writes. Once `@SubModel` and `private(set)`
   are in place, a write to another sub-model shows up as a method call on it, so a review sees
   it without the scan. The scan stays a plan-review tool.

**Worked example: players and membership.** The scan at `7f2e46a5` found `players`,
`entryGenerations` and the membership fields co-written by eight functions: every leave and
teardown (§3). One invariant spans them (I4: a player with a leave in flight has no entry).
By rule 2, they merge: `players` and `entryGenerations` move into membership (§7, step 2). The
`joinSync*` fields went the other way: membership held them, but only sync functions write
them, and they share no invariant with the members, so they move to sync.

## 5. Enforcement

The question is how to make rule 1 (fields change only through the sub-model's methods) and
rule 3 (no framework references) hold without relying on review. Three options:

**A. A lint, in the style of `TurnRulesLint` and `ModelHoldsLint`.** A Swift Testing test on
SwiftSyntax's tree (`Tests/SwiftStateTurnsMacrosTests/`), with a fast line-based pre-filter in
`scripts/lint-turns.sh`. For each declared sub-model type:

- no write to one of its fields outside its own file: an assignment, a compound assignment,
  or a mutating call on `<x>.<subModel>.<field>`;
- no assignment of the whole sub-model (`model.membership = …`) outside `KeeperModel`'s
  initializer;
- in the sub-model's file: no reference to `KeeperTurnSide`, `KeeperBehavior`, `Logger`, a
  probe, or the keeper actor.

It sees every file at once, so it finds writers in other files (P1), and the lint can
grow a rule at a time. Its limit is the one `ModelHoldsLint` states: it matches by name, not by
resolved declaration, so a write through a renamed alias (`var m2 = model.membership; …`)
escapes it. Such a write only changes a copy, though, so it can't break the stored sub-model.

**B. `private(set)` and the compiler.** Inside the sub-model, fields are `private(set)`, and
the sub-model lives in its own file with no `fileprivate`: then only its own methods (and its
extensions in that file) can write them. The compiler checks this exactly, and `@testable
import` doesn't open `private`, so tests go through the methods too, which is what rule 4
wants.

B alone leaves one hole: code that can write `KeeperModel` can still replace the whole
sub-model (`model.membership = KeeperMembership()`). The usual fix is `private(set) var
membership` on `KeeperModel`. That doesn't fit this code base now: `KeeperModel` is extended in
seven files, and membership is written from four (P1), so a `private(set)` on the parent would
also refuse every mutating method call from `KeeperMachine.swift`, `KeeperJoinFlow.swift` and
`LandKeeper.swift`, which are `KeeperModel`'s own methods. The parent field stays `var`.

**C. A macro.** A macro sees only the declaration it is attached to, so it can't find writes in
other files. But it can see its own type's stored properties and their modifiers, so it can
refuse a type whose fields aren't write-protected; then B's compiler check finds the writes. No
known Swift macro does this already (Prior art, §9).

**Decision (the maintainer, 2026-12-12): a protocol and a marker macro, with B's compiler
check and A's lint.** Each tool owns one part:

| Tool | Owns |
|---|---|
| the `@SubModel` macro | the declarations: every stored property is `let` or `private(set)` |
| the compiler | the writes: a `private(set)` field is written only by the sub-model's own methods |
| the lint | no whole-sub-model replacement; no framework references in a sub-model |

*The protocol*, minimal:

```swift
protocol KeeperSubModel: Sendable {
    /// The invariants that don't hold, one line each; empty when all hold.
    func invariantViolations() -> [String]
}
```

It has three uses:

1. **The invariant hook.** At the end of every core step, a test hook goes over every
   sub-model on the model and reports each violation; the harness fails the row on any (§6).
   It finds the sub-models by their conformance, so a new one needs no harness edit.
2. **The lint's target.** The lint checks the types that conform to `KeeperSubModel`: such a
   type must not reference `KeeperTurnSide`, `KeeperBehavior` or a logger.
3. **Discoverability.** The conformance says which structs are sub-models and keep invariants;
   a plain struct of fields is not one.

*The `@SubModel` macro* is stacked with `@PlainData` (`@PlainData @SubModel struct
KeeperMembership`). An attached macro can't add another attribute to its own declaration, so
it can't apply `@PlainData` itself. Instead it refuses a type that doesn't carry `@PlainData`,
which keeps one owner of the plain-data check. It adds the `KeeperSubModel` conformance, and
fails compilation unless every stored property of the type is `let` or `private(set)`. With every field write-protected, the compiler rejects a write from
any other file. That closes the gap of B: a field that someone forgot to make `private(set)`.

`private(set)` on the parent's field stays out (B above): the lint covers whole-sub-model
replacement.

*Deliberately not now: associated types.* A common shape such as `associatedtype Operation`
and `associatedtype Effect` would let one generic stateful-test runner drive every sub-model.
It would be designing the component before its uses; the Elm guide warns against building
components by default (Prior art, §9). Revisit after two or three sub-models show real
duplication in their tests. The membership pilot writes its seeded random-sequence test by hand.

## 6. Tests

Three layers, from smallest to largest:

1. **Unit and invariant tests on the sub-model, without a keeper.** Unit tests call one
   method and check its result and the fields it changed. Invariant tests run a seeded random
   sequence of intent calls (`begin`, `releasePlace`, `end`, `noteLeave`, …) on
   `DeterministicRng`, with `invariantViolations()` checked empty after every call. A failure prints its seed and
   the steps so far, which reproduces it. This is Hypothesis's rule-based state machine, written
   by hand: about 50 lines per sub-model, without automatic shrinking. (A Swift library with
   stateful property tests would add shrinking; none was confirmed, open question 5.)
2. **`invariantViolations()` at the end of every core step.** The check runs inside the core,
   at the end of each step, behind a test hook: every step, including the ones the harness
   doesn't drive itself (a worker's result, mail, a remainder step). The hook goes over the
   model's stored properties that conform to `KeeperSubModel` (by reflection, `Mirror`, only
   when the hook is installed) and hands each violation, with the sub-model and the step, to
   the hook. The harness installs the hook and only collects: it records each violation as an
   issue. It never reads the model from outside the core between steps, which would be #1154's
   stale read. A new sub-model is checked without a harness edit, and every harness test checks
   the invariants for free.

   A `Mirror` walk sees only the model's direct stored properties, so a sub-model nested in
   another struct, or held as an optional, would go unchecked without a word. So the hook also
   reports the set of sub-models it found, and one harness row asserts that set against the
   expected one. The same row catches a sub-model whose type someone forgot to mark
   `@SubModel`. Whether the keeper itself also asserts them outside tests is open
   question 4.

   The same report carries the model-level invariants that tie a sub-model to the rest of the
   model, as `crossViolations` (`KeeperModel.crossInvariantViolations`). The first is X1
   (#1335 F4a): every leave in flight has an owner that ends it, a pending leave input of its
   player or a leave flow's unresolved window of that entry. It is checked on the leave flow
   path only, because on the drive the owner is a running effect, which the model doesn't
   hold. It is report-only. The harness doesn't fail on it, and the leave rows assert it at
   every step.

   X2 holds on both leave paths: every join attempt in membership is held by a live join flow
   instance's `reservation`, and every such hold names an attempt membership has. The join's
   intake begins the attempt and acquires the reservation in one apply, and the instance's exit
   releases both. It is report-only too.
3. **Keeper tests for coordination.** The existing keeper and harness tests check what the
   coordinator does across sub-models (a join's intake against a draining land, a teardown).
   They check outcomes, not every field: whole-model equality tests are fragile above a leaf
   (TCA's own advice).

`invariantViolations()` returns its violations as values (rule 3). The harness turns them into test
issues; the keeper's existing `checkActionTables` turns them into an error log and a count,
which shows the shape group 2 already has.

## 7. The pilot: membership

**Step 1, the attempts part.** Move the five membership-only methods into `KeeperMembership`:
`joinAttemptsNoteLeave`, `joinAttemptBegin`, `joinAttemptReleasePlace`, `joinAttemptEnd`,
`endRejoinReservation`. The two leave-in-flight enders return a result instead of calling
`side.probe`. It becomes `@SubModel`, with `private(set)` fields and `invariantViolations()` for
I1–I3, unit tests, and a hand-written seeded invariant test. The same pull request builds the
`KeeperSubModel` protocol, the `@SubModel` macro (with its macro tests: a `var` field is
refused, `let` and `private(set)` pass), the harness hook, and the lint rules for conforming
types. It also confirms that `@PlainData`'s check accepts `private(set)` fields. The writers outside `KeeperModel` (P1: the actor's init at
`LandKeeper.swift:1069`, the teardowns at `:2156` and `LandKeeper+ReplayLegacy.swift:116`) call
membership methods instead (`setJoinInputTurnTakesSequence`, `clearForTeardown`).

**Step 1 fixes a real I1 break.** A read of the code at `7f2e46a5` found I1 false after a
teardown. The teardown's clears empty `rejoinReservations` but leave `joinAttempts` alone, at
eight sites (`KeeperMachine.swift`'s `stopBegin` and two others; `LandKeeper.swift`'s
`runForceShutdown`, `failLand`, the shutdown turn and one other; `LandKeeper+ReplayLegacy.swift:116`).
The sequence: player A leaves; A rejoins, the intake answers "await the leave", and a place goes
into A's reservations; the shutdown turn clears the players and the reservations but keeps the
leaves open until the drain. Until the join flow's drain ends the attempt, the attempt holds a
place that isn't reserved. It is harmless today, because capacity reads only the reservations.
Step 1's `clearForTeardown()` also clears every attempt's place, so I1 holds as stated. (The
weaker alternative, I1 with "or the teardown cleared it", is not taken.) The assert run below
is expected to fire on the rows that shut down while a rejoin awaits a leave, which confirms the
read. P3 confirmed it: I1 fired only on teardown steps (drain, shutdown), and I2–I4 never.

**Step 2, players.** `players` and `entryGenerations` move into membership, which adds I4 to
`invariantViolations()`. The eight co-writes become membership methods (`beginLeave`,
`clearForTeardown`, …).

**Order with F4 and F5.** F4 and F5 rewrite the same eight leave and teardown co-writes, so
step 2 comes after F4 and F5 land. Step 1 (the attempts) touches none of them and can go
before.

**Before any split: check that I1–I4 hold.** A throwaway branch asserts I1–I4 at the end of
every core step, and the full suite runs on it, before step 1. I4 matters most: the kick
(#862) and takeover paths remove and re-insert entries around a leave in flight. An invariant
that turns out false mid-pilot would reshape §3's table, so it is found first.

**Which goes first is for Review and the maintainer.** Two orders:

- **Membership first** (the maintainer's pilot): the attempts part has real invariants (I1–I3)
  and five self-contained methods, so it tests the whole rule, `private(set)` and the lint
  included. Without step 2 right after, I4 stays unchecked.
- **Failure counters and action jobs first**: the cleanest groups. Failure counters need no
  sub-model (§1), and action jobs have their invariant coded already; they need their two leaks
  turned into results first. They test the mechanics with less risk, but not a cross-field
  invariant on a path that changes often.

My recommendation: membership step 1, then step 2 in the next pull request, as #1382 says.
Action jobs follow once their two leaks return results.

## 8. Open questions

1. An invariant that spans two sub-models: does it live on the coordinator (with a
   coordinator-level invariant check), or do the two sub-models merge? This note merges
   where the fields are co-written (players into membership) and keeps the coordinator's list
   for the rest.

   Answered by F4a (#1335). An invariant that also reads state outside the sub-models (the
   pending inputs, or a flow's progress) lives on the coordinator, `KeeperModel`, as
   `crossInvariantViolations`, and goes in the step's report beside the sub-models'. X1 is the
   first. It reads membership's leaves in flight and leave flow windows and the model's pending
   inputs, and merging cannot hold it, because the pending inputs aren't membership's.
2. Effects: does a sub-model return the keeper's existing request types, or its own small result
   enum that `KeeperModel` maps? This note assumes small enums.
3. Flows writing several sub-models: mostly answered by the co-write read (§2). Is the
   allocator-plus-teardown API enough for F4–F6?
4. Should `invariantViolations()` also be checked outside tests: `assert` in debug builds at each turn
   step, or behind a flag in release builds for replay and reevaluation runs?
5. Is a stateful property-testing library worth adding, or is the hand-rolled seeded loop
   enough?
6. Performance: a sub-struct holding dictionaries, mutated through a stored property, should
   change in place without copying. Measure it with the repository's A/B before the split
   lands on a hot path (after merge, per the A/B rule).

## 9. Prior art

- **TCA** returns effects as values (rule 3) but doesn't make a child's fields write-only: a
  parent can assign child state. Its docs advise helper methods over extra actions for shared
  logic, and exhaustive `TestStore` tests only for leaf features.
- **Elm** keeps an invariant with an opaque type (the module exports the type without its
  constructor), and reports upward with OutMsg. The guide warns against splitting into
  components by default.
- **Redux** gives each slice its own state and treats actions as events, not setters; state is
  normalized and records refer to each other by ID.
- **DDD aggregates** (Vernon, 2011): a boundary only around a true invariant; keep it small;
  refer to other aggregates by ID. Within one keeper turn everything commits atomically, so the
  "one aggregate per transaction" rule doesn't apply; the "true invariant" test does.
- **Hypothesis** `RuleBasedStateMachine`: random rule sequences, with invariants checked after
  every step. The model for layer 1's invariant tests.
- **Swift**: `private(set)`, one file per sub-model, no `fileprivate`; `@testable` doesn't open
  `private`; no known macro or SwiftLint rule enforces "fields change only through methods".
  The `@SubModel` macro (§5) makes the compiler do it, by refusing fields that aren't
  write-protected.

## Probes

- `Notes/plans/probes/keeper-submodels/P1-membership-writers.sh`: `KeeperModel` is declared or
  extended in seven files, and `membership.` fields are written from four
  (`KeeperJoinFlow.swift` 5, `KeeperMachine.swift` 9, `LandKeeper.swift` 14,
  `LandKeeper+ReplayLegacy.swift` 1), three of them outside a `KeeperModel` method (the actor's
  init and two teardowns). This is why `private(set)` on the parent's field doesn't fit (§5).

- `Notes/plans/probes/keeper-submodels/P2-parent-private-set.md`: with `private(set) var sub` on
  the parent, a read from an extension in another file compiles and a mutating call is refused
  ("'sub' setter is inaccessible"). So the parent's field stays `var` (§5). Review ran the same
  probe on Swift 6.4.2.

- `Notes/plans/probes/keeper-submodels/P3-membership-invariants-full-suite.md`: I1–I4 checked
  at the end of every core step over the full suite (a throwaway patch, a Mac mini, debug,
  exit 0). Only I1 fired: 18 lines on 9 lands, in the drain, shutdown and input-drain steps,
  each an attempt's place that the teardown's clear had unreserved. I2, I3 and I4 held
  everywhere. This confirms the read in §7, and §3's table stands.

Probes: none for the protocol and macro (§5) — the maintainer's decision fixes their shape,
and the pilot pull request's macro tests are their acceptance tests.

The groups, invariants and co-writes in §3 come from a worker's inventory and co-write read at
`7f2e46a5`; the pilot pull request re-derives the ones it touches from the code.

## Pull requests

- This note, as a draft for Review, before any code.
- Pilot step 1: membership's attempts part (§7), in one pull request with the `KeeperSubModel`
  protocol, the `@SubModel` macro, the harness hook and the lint rules for conforming types.
- Pilot step 2: players into membership, I4, the teardown's `clearForTeardown()`; its own pull
  request after step 1 merges.
- Then each group in §3's order, one pull request per group as its paths settle (#1335 §7).
