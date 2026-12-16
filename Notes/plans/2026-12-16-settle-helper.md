# A settle helper for test fixtures: the core and every executor around it (#1626 part b)

Status: rev 0.3, plan only (0.3, with #1640: the executor table gains the closes outside both cores, the owed command's post window and the action response `Task`, from a grep of the adapter's `Task {` sites). Rev 0.2 (0.2: Review's conditional GO, four shoulds folded: H1 the never-ending keys by grep, `.lagTimer` as a timer; H2 #1623's deferred retires and #1632's late completions as executors; H3 `AdapterTestPort`'s park; H4 `FixtureCores`, shared with #1622's T8). Written against main 7cf2a0be5 (#1626 merged as 1f89fba5b). The maintainer adopted #1626's part (b) on 2026-12-16; this plan starts from that survey's rev 0.2.3. Gate: Review, then the maintainer.

## Problem

A test that reads after an action has to know that the work the action started is done. Today it waits for each piece by hand, and the pieces live in different places:

- the keeper's turn core: `KeeperTestPort.settle(within:)` (#1154);
- the join answer's owed calls: `waitForJoinAnswerOwedIdleForTesting`;
- the outbound writer: `waitForOutboundIdleForTesting`;
- a `WebSocketTransport`'s send drains: `flushSessionQueues`;
- the adapter's own core: `waitForBackgroundIdleForTesting`, `waitForInboundDrainForTesting`, `waitForInboundDrainsOutForTesting`.

A row that waits for one piece but needs another reads too early: #1612 (the writer), :1588 (the owed calls) and the four rows below (the adapter and the writer, seen through a keeper-only settle). #1626's P1 showed that one call over all of them holds at JoinFlip:116 and Routed:1588 under both delay probes.

## Step 1: the parallel-only failure is the rows' own (verified)

#1626's rev 0.2.2 left one result open: under the 100 ms writer delay, the settle build failed `JoinFlipBeforeCommitTests`' other rows in 2 of 4 parallel runs, against 0 of 4 on main. Attributed here (`Notes/plans/probes/2026-12-16-settle-helper/P1-loop-attribution.md`, `.out`):

| Build (all with the 100 ms writer delay) | Runs | Red |
|---|---|---|
| main 2e175ea9c, no settle | 10 | 2 |
| #1626's settle at :116 | 10 | 3 |
| main + a count of each row's tick loop | 20 | 2, and every red loop is `iterations=8 done=false` |
| main + each loop bounded by time instead of 8 (diagnosis only) | 20 | 0; loops took up to 15 iterations |

Each run is the Transport test runner run directly, one run at a time, no load, `--filter JoinFlipBeforeCommitTests` (4 tests, 5 cases).

**Verdict: not the settle.** The earlier 0 of 4 on main was too few runs; main fails the same rows at about the same rate. The cause is in the rows: :91, :171, :238 and :320 each step the commit tick in a loop capped at 8 iterations, each iteration "settle the keeper's core; if the join hasn't replied, `stepTickOnce`". A keeper-only settle answers while the join's progress waits on the adapter's core and the writer, so the loop spends its count without the join moving; a green run needs 4–7 iterations (row 3 needs 7 or 8 even when green), and under the delay it runs out. The time-bounded loop only confirms the diagnosis; it is not a fix, because timing never orders a row (`Notes/solutions/2026-11-05-hold-points-not-timing-in-race-tests.md`).

These four rows are the first conversions (below): with a settle that covers the adapter's core and the writer, each iteration waits for the work the join is actually waiting on.

## Design

### One fixture handle, two capabilities (Review H4)

A fixture's cores and the in-flight state between them are read in one place, `FixtureCores`, and two capabilities take it:

- **`FixtureSettle`** (this plan): quiescence, "nothing is moving".
- **#1622's T8 invariant** (#1634): validity at every segment end, "what is moving is consistent". T8 builds on `FixtureCores` and doesn't keep its own reads.

```swift
/// A fixture's cores and executors, built once per fixture, never process-wide.
package struct FixtureCores<State: StateNodeProtocol>: Sendable {
    package init(keeper: LandKeeper<State>, adapter: TransportAdapter?, webSocket: WebSocketTransport? = nil)
    /// The in-flight reads both capabilities share, each in one place: the adapter's mailbox
    /// contents, #1623's deferred retires, #1622's relist credit, the owed calls in flight, the
    /// writer's queued elements.
    package var inFlight: FixtureInFlight { get async }
}
```

### The helper

In `Tests/SwiftStateTreeTestSupport` (package access), one value per fixture, over its `FixtureCores`:

```swift
package struct FixtureSettle<State: StateNodeProtocol>: Sendable {
    package init(_ cores: FixtureCores<State>)

    /// Waits until the keeper's core, the adapter's core and every executor named below are idle
    /// in one pass: each is waited for, then all are read again and none has moved.
    package func settle(within bound: Duration = testHangBound) async -> FixtureSettleOutcome

    /// The executors only (owed calls, writer, send drains, the adapter's core), for a row whose
    /// keeper core is held by a hand-placed hold that doesn't park.
    package func settleExecutors(within bound: Duration = testHangBound) async -> FixtureSettleOutcome
}

package enum FixtureSettleOutcome: Equatable, Sendable {
    case settled(passes: Int)
    case ended                     // the keeper's core ended
    case frozen                    // a debug freeze
    case hung(notIdle: [String])   // the bound ran out; the executors still busy, by name
}
```

- **One pass**: wait for each executor in a fixed order (keeper core, adapter core, owed calls, writer, send drains), then read every one again without waiting. If all are idle and the keeper's core settles again at once, the pass is final; otherwise run another. #1626's P1 settled in one pass on every row it touched.
- **`hung` names the executor** that didn't settle, so a failure points at the piece, not at the bound.
- **Scoped to its fixture, never process-wide.** It reads only the keeper, adapter and transport it was built with: no static registry, no shared gate, no global count. A process-wide settle would couple parallel rows, which is what Step 1 had to rule out.

### The executors, and what #1312 deletes

| Executor | Today's wait | In the helper | After #1312's moves |
|---|---|---|---|
| Keeper's turn core | `KeeperTestPort.settle` (`KeeperModel.harnessSettle`) | as is | unchanged |
| Adapter's turn core: background sync, inbound drains (#1609, M1), its effects | `waitForBackgroundIdleForTesting`, `waitForInboundDrain…ForTesting` | new: `core.waitForSettle` with an adapter check (below) | M3 (land-failure closes) and M4 (the debug freeze) move onto this core and are covered by it; their own waits go |
| Join answer's owed calls | `waitForJoinAnswerOwedIdleForTesting` (an actor counter) | as is, plus a read-only count for the final read | assumption: stays actor code until a later #1312 step moves the owed calls onto the adapter's core; then this row merges into the one above |
| Outbound writer | `waitForOutboundIdleForTesting` | as is, plus a read-only element count | unchanged (the writer is a Task by design, #86) |
| `WebSocketTransport` send drains | `flushSessionQueues` | only when the fixture has a `WebSocketTransport` | unchanged |
| #1623's `deferredRetires` Task (Review H2) | none: a retire stepped inside a keeper step is deferred to the adapter's next job, a `Task { runDeferredRetires() }` outside both cores (`TransportAdapter.swift:2845` at #1623's head 798120917) | a read of `deferredRetires.isEmpty` through `FixtureCores.inFlight`, and a wait until it empties | if #1625's fix makes it a core input, this row merges into the adapter core's |
| #1632's late action completions (Review H2) | none yet: an action completion that arrives after its request left the core (#1632, `feat/1312-m2-actions` @ f439a6973) runs outside both cores | its count through `FixtureCores.inFlight`; the PR names the counter once #1632 merges (assumption: #1632 keeps one) | merges into the adapter core's row if a later step makes it a core input |
| Closes outside both cores (#1640 F3): `closeSessionDetached`'s `Task` (TA `closeSessionDetached`), tracked for tests or not, and the lag close's (`endAndCloseSession`) | `waitForDetachedClosesForTesting`, only for the tracked ones | counted (`detachedClosesInFlight`) and waited for in the pass; re-read in the final read | unchanged until M3 moves the land-failure close onto the adapter's core |
| The join's owed command after the keeper's outcome (#1640 F4) | none | the window from `handle.outcome()` returning to its `.joinAnswered` post is counted with the owed calls (`joinAnswerPostOwed`); before the outcome it waits on the keeper, which the keeper core's settle covers | unchanged |
| An action's response `Task` (`trackActionResponse`) | `waitForActionResponsesFinishedForTesting` | not yet: it waits on the keeper's action result, then finishes the reply on the adapter; #1632 (M2) moves the reply onto the adapter's core, which the core's settle then covers | replaced by M2 |
| Not executors of the fixture's work: the join's flip timeout (`startJoinWaiter`, a timer like the keeper's loops), the profiler's records (no adapter state), the test-only waits' own tasks | – | not waited for | – |
| The adapter's lag timer (`.lagTimer`, Review H1) | none: it runs on the adapter's core clock | treated like the keeper's loops: a settle returns between its firings; a row that needs it still holds the clock (`HeldTurnClock`) | unchanged |
| Keeper loops (ticks, sync) | none: they run on the turn clock | not waited for: a settle returns between ticks (#1626 P1); a row that needs "quiet for good" keeps its loops off (`autoStartLoops: false`) or holds the clock | unchanged |

**The adapter's settle check (new; assumption until its PR's probe).** Settled when the adapter core has no mail, no untracked effect in flight unless parked, and no live key other than the ones that never end while the adapter lives, or that a timer keeps live. A check that waited on every live key would hang on those (#1626's coverage table).

The list is derived, not written by hand (Review H1): a key that `turn.start` starts in `Sources/SwiftStateTreeTransport` and no `turn.end` ends never ends. The grep, at main 52064a7f6 and the two open branches:

```
git grep -hoE "turn\.start\(\.[a-zA-Z]+" <ref> -- 'Sources/SwiftStateTreeTransport/*.swift' | sort | uniq -c
git grep -hoE "turn\.end\(\.[a-zA-Z]+"   <ref> -- 'Sources/SwiftStateTreeTransport/*.swift' | sort | uniq -c
```

| Ref | Started | Ended | Never ended |
|---|---|---|---|
| main 52064a7f6 | freeze, freezeResume, inboundDrain, joinAnswers (2), lagTimer, land | freeze, freezeResume, inboundDrain, lagTimer (2) | `.joinAnswers`, `.land` (started only by a debug probe, AdapterMachine:372) |
| #1632 `feat/1312-m2-actions` f439a6973 | adds action, actionCompletions | adds action | adds `.actionCompletions` |
| #1623 `feat/1069-retire-on-entry-removed` 798120917 | adds entryRetires | – | adds `.entryRetires` |

So the check ignores `.joinAnswers`, `.land`, `.actionCompletions` and `.entryRetires`, and `.lagTimer`, which ends but is live while the lag timer runs, like the keeper's loops (above). The helper's PR runs the grep in a row and fails when a never-ended key isn't in the check's list, so a new one can't be missed by hand.

### The park rule

A settle that includes a core can't see a hand-placed hold as at rest: #1626's P1 got `hung` on ClosedGate's :576-class row, which holds the keeper's `.turnRecord` with a `TestGate`. The rule:

- a hold inside a core's worker parks, which a settle counts as at rest (#1154 D2): in the keeper's workers through `KeeperTestPort.park(_:owner:)`; in the adapter's workers (#1632's `.actionResponse` hold, for one) through a new `AdapterTestPort` with the same three calls, `park(_:owner:)`, `release(_:)` and `releaseOwner(_:)`. It needs no new mechanism: `parkWorker`, `releaseParked`, `releaseOwner` and `waitForSettle` are `TurnActor` methods (`Sources/SwiftStateTurns/SettleWait.swift`), and the adapter is a `TurnActor`; the port only exposes them, as `KeeperTestPort` does for the keeper's core; or
- the row calls `settleExecutors` while it holds the core, and says why in a comment.

`settle` never takes a list of holds to ignore: an exclusion would hide the next hold too.

### The stepping loops

The four rows' loops keep their count of 8 or lose it; they are never bounded by time. With the fixture settle, each iteration waits for the adapter and the writer, so "the join hasn't replied" after a settle means the join waits for the commit tick, and one step should do; the count is then a guard against a regression, not a budget the rows race. If a row still needs more than 8, that is a finding for the helper (an executor it doesn't cover), not a reason to raise the count.

## First rows to convert

The four rows #1598's comment names (#1626 S1), in `JoinFlipBeforeCommitTests`:

| Row | Its loop's condition | The wait after the loop |
|---|---|---|
| :91 (a tick land's joiner has its join frames before its mapping commits) | `!replied.isOpen` | `bound` (`.registrationBound`) |
| :171 (flipped, then ended before its end ran; 2 arguments) | `!replied.isOpen` | `outcome` (`.keeperJoinOutcome`) |
| :238 (r32b: a held flip's sync request and the next tick's sync phase) | `requested.arrivalCount == 0` | `requested` (`.joinSyncRequested`) |
| :320 (a joiner's first action between its answer and its hold's commit) | `!replied.isOpen` | `bound` (`.registrationBound`) |

Each loop's `keeper.testPort.settle(within:)` becomes the fixture's `settle()`. Then :116 (2e's owed wait) and :1588 (Routed), as #1626's P1 did.

**Acceptance:** the four rows green ×20 sequential (the Transport runner run directly, one run at a time) under the 100 ms writer delay and under the owed delays, with the count of 8 kept or removed, never raised and never bounded by time; and the suite green ×3 parallel with no delay. The baseline to beat is Step 1's: 2 of 10 red on main under the writer delay.

## Pull requests

1. **The helper and the adapter's settle check**, with its own rows: a fixture with each executor busy in turn (held writer, held owed call, an adapter effect in flight) reports `hung` naming it; the never-ending-keys row; a parked hold counts as at rest; a scoped-fixture row (two fixtures in one test, one busy, the other's settle returns).
2. **The four JoinFlip rows**, then :116 and :1588, against the acceptance above.
3. **Later conversions** go by suite, each with the delay probes before and after; the ones #1312's moves make redundant (the inbound-drain and background waits) are replaced as those moves land.

## Probes

- Probes: none — rev 0.3's table rows (closes outside both cores, the owed command's post window, the action response `Task`) come from a grep of the adapter's `Task {` sites at #1640's head, and each counted row is pinned by a row of #1640 (`aDetachedCloseIsNamed`, `aHeldAnswerIsAtRestOnlyWhenParked`), not by a separate probe.

- `Notes/plans/probes/2026-12-16-settle-helper/P1-loop-attribution.md` and `P1-loop-attribution.out`: Step 1's four builds (main with the writer delay; #1626's settle on top; the loop count; the loop bounded by time, diagnosis only), at 2e175ea9c, Swift 6.4.3 in `keeper-step-gate:4ed5e0210b244aab174450e`, debug.
- Rev 0.2 (Review H1, H3): `Notes/plans/probes/2026-12-16-settle-helper/P2-never-ending-keys.md` and `.out`, the never-ending-keys grep above, run at main 52064a7f6, `feat/1312-m2-actions` f439a6973 and `feat/1069-retire-on-entry-removed` 798120917; and `git grep -nE "func (parkWorker|releaseParked|releaseOwner)" origin/main -- Sources`, which finds them in `Sources/SwiftStateTurns/SettleWait.swift:111`, `:135`, `:148`, on `TurnActor`. Both are read-only greps of the source, quoted where they're used.
- Reused, not rerun: #1626's P1 (`Notes/plans/probes/2026-12-16-controlled-scheduling-survey/P1-settle-all.md`, `.out`) for the one-pass settle, the `hung` on a held `.turnRecord`, and the tick land.
