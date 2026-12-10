# A registration's lane wait bounded by its caller's deadline (#1291)

Revision 1 (2026-12-11): Review's rev 0 must-fix (the release-to-resume window) and nits folded. Issue: #1291. Follow-ups filed from the design read: #1295 (a join start's own queue wait), #1296 (a keeper call that never returns fails the land). Related: #1266 and #1290 (the intake stamp this builds on), #497 and #363 (hung membership resolvers).

Decided on the design note by Review and Main (Main's provisional picks, recorded for the maintainer):
- Option A: bound the registration's own wait, before its commit. Option B (bound the lane owner) is rejected.
- A new public refusal, `SessionRegistrationRefusal.timedOut`.
- The deadline is the caller's: `registerSession(..., deadline: ContinuousClock.Instant? = nil)`, and nil keeps today's unbounded wait. There is no server-wide default, so a registration behind a debug freeze or a slow tickless intake isn't refused by a default the host didn't choose.
- The join-start item's equivalent wait is a follow-up (#1295).

## The gap

`registerSession` begins the register chain with `sendAndWait(.register(item), cancellation: .ignoresCancel)`. The chain's lane links end at the gate `wait`, which returns `.wait(.lane(item.id))` with no timeout (`TransportAdapter+Flows.swift`, `laneLinks`).

A registration queued behind a session-lane or `.membership` owner that never returns therefore waits for good. The caller can't cancel it (`.ignoresCancel`). Only the adapter's end answers it, with `.refused(.ended)`.

## Why not bound the owner (option B)

- **Ordering.** An owner past its commit holds its lanes across its body so that the next item sees its effects. Cutting that hold while its keeper or port call is still running lets the next item act before the effect lands.
- **Rule 6.** It also breaks the handler rule that nothing waits after the commit, because the timed-out owner would need an undo for an effect it can't observe.
- **A hung keeper call is a land failure.** That is #1296's to handle, and #497 covers one cause (`RESOLVER_TIMEOUT_MS=0`).
- **Disconnects stay unbounded.** A dropped leave is worse than a late one.

## Design

1. **API.**
   - `registerSession(sessionID:clientID:playerID:authInfo:connectionGeneration:deadline:)` gains `deadline: ContinuousClock.Instant? = nil`. It is additive and source-compatible.
   - On the actor, the deadline becomes a budget once, at the send: `max(.zero, deadline - ContinuousClock.now)`. The item carries it as `waitBudgetNanoseconds: Int64?`, because a flow value is plain data. The actor reads no machine state to do this.
   - A package entry that takes the budget directly is what the tests call. It is the same path minus the conversion, so a test's instant is exact on the manual clock.
2. **The machine stamps an absolute deadline in the begin's step.** `beginMembership` sets `item.waitUntil = turn.now + budget` for a registration with a budget. That is one clock read, only for such an item.
3. **The gate waits until that instant, not for a budget.** The register chain's `wait` returns `.wait(.lane(id), until: item.waitUntil)`.
   - P3 shows why it can't be a relative timeout. Each `.wait` a gate returns takes a fresh budget from that park (`Flow.swift`, the gate case's `freshLimit`). A registration handed one lane and re-parked for the other would get a second full budget, overrunning its caller's deadline.
   - This needs one additive turn-core API, `FlowGate.wait(_:until:)` with an absolute `TurnInstant`. It files `WaitLimit.until(instant)`, sets `waitDeadline` and leaves `waitTimeout` nil. A re-wait already keeps the original absolute deadline (`Flow.swift`, the rewait loop, MF-2), so a re-park keeps it too.
   - The membership, disconnect and join-start flows keep `.wait(.lane(id))` with no limit.
4. **Expiry.**
   - The engine's `.timedOut` path exits the instance with `FlowError.deadline(link:)`. The exit frees the lanes the item holds and leaves the queues it waits in, through `releaseMembershipLane`, as any exit does (P1).
   - At the wait the registration has made no effect: no keeper read, no transport map, no adapter write. So there is nothing to undo.
5. **Answer.**
   - `registerSession` maps `FlowError.deadline` to `.refused(.timedOut)` in its own `catch`. The fallthrough stays `?? .refused(.ended)` for a chain that never reached its check, unchanged.
   - Every exit already removes `pendingRegistrations[key]` and calls `releaseRegistrationTicket`. The tests assert both on this path.
   - The adapter doesn't close the session, the same as for `.joinInFlight` and `.ended`. The new case gets a doc comment.
- The API doc says the bound is on the wait only: with both lanes free, a deadline already passed still registers.
- The budget is taken at the send and the instant stamped at the begin, so the gap between the two (one hop onto the core) extends the caller's deadline by that hop; the doc says so.

The deadline covers the lane wait only, not the chain's `read` and `transport` links:
- the transport link maps the player, an effect that a deadline firing in flight could leave without an undo;
- `read` (`keeper.entryRead`) is a pure read; bounding it is left out.

So a registration past its wait finishes, or is ended by the land.

## The timer against the grant

The release queues the resume, and the lane is owned from the release step.
- `drainLanes` sets `lane.owner = next` and calls `flowRelease(where: .lane(next))`. The release's commit takes the waiter by ID (`removeBarrier`) and queues the instance's resume, which a later step runs: the gate re-checks both lanes and opens.
- So between the release step and the resume step, the registration owns the lane, its resume is queued, and its deadline may be due. That is the window Review's must-fix names.

What the engine does in that window (read at `bd95a43b`; P4 quotes it):
- **The completion cancels the timer.** The take removes the barrier entry and cancels its timer ticket (`Barrier.swift`, `removeBarrier`: `barrierTimers.cancel(timer)`, counted stale).
- **A deadline delivered after that is a no-op.** Its heap entry is no longer live: `TurnActor` checks `deadlineIsLive` and finds no `removeBarrier(caller, fired: true)` owner, so `stepWaitEnded(.timedOut)` doesn't run.
- **Nothing can interleave inside a step.** A deadline is delivered as its own actor entry, so it lands either before the release step or after it.

This is the classic timer-against-completion race (Varghese and Lauck's timer wheels): whichever is processed first wins, and the loser is a counted no-op.
- **Release first** (including the window above, with the deadline due but not yet delivered): the take cancels the timer. The resume opens the gate, and the registration answers `.registered`.
- **Timer first:** the deadline is delivered before the release step. The instance exits with `FlowError.deadline` while still queued. Its exit's `releaseMembershipLane` removes it from the queue it waits in, since it isn't the owner yet, and the later release hands the lane to the next item.

Either way the registration answers once, and no lane stays held. A timed-out registration can own its session lane (it took a free one at `lane`) while it is queued on `.membership`. Its exit then frees the session lane as its owner (`owner == id`, handed to the next item on that session) and leaves `.membership`'s queue as a waiter (P4). The lane it waits for is never owned by it when the timer wins, because the release that would hand it over cancels the timer.

## Tests

Suite `RegistrationLaneDeadlineTests` (`TransportAdapterRegisterSessionTests.swift`), with `.timeLimit(.minutes(1))` as a backstop only.
- **Fixture:** the register-session fixture with a `HeldTurnClock` passed through the adapter's `clock:`.
- **The owner:** a disconnect of s1 held at the keeper's `.leave` (`HoldRegistry.at(.leave)`). It owns s1's lane and `.membership`.
- **"Queued":** observed through events, never by polling:
  - the existing `.membershipQueued` hold (the register chain's `queued` link);
  - then the core's sleep until the exact deadline (`HeldTurnClock.waitForSleep(until:)`), which shows the wait was filed with it.
- **"Answered":** a new hold point, `.registrationChainAnswered`, on the actor right after the chain's `sendAndWait` returns. A test waits for its arrival with a hang bound (`waitForArrivals(_:within:)`), so a registration that never answers fails an expectation, not the time limit.

1. **Refused at its deadline, with no lane left held.**
   - Queue a registration of s3 with a 5 s budget, then advance the clock to the deadline.
   - Expect `.refused(.timedOut)`; s3's ID in no queue; `.membership` still owned by the disconnect; `pendingRegistrations` empty; the ticket released.
   - Release the owner. A fresh registration of s3 answers `.registered`.
2. **(b) Owning its session lane, waiting on `.membership` behind another session's owner.**
   - The registration of s3 owns s3's lane, and a disconnect of s3 is queued behind it on that lane.
   - At the deadline the registration answers `.timedOut`, and s3's lane passes to the disconnect, which then waits on `.membership` only.
   - Release the owner, and the disconnect runs.
3. **(a′) Release first under a due deadline: the window.**
   - Move the manual clock to the deadline without waking the core's sleeper (`HeldTurnClock.move(to:)`, new in test support), so the deadline is due but undelivered. Then release the owner.
   - The release step hands the lane and queues the resume, and the resume step opens the gate; the registration's `read` hold arrives.
   - Then deliver the deadline (`advance(to:)`): it is stale.
   - Expect `.registered`, the read once, no lane held, `pendingRegistrations` empty, and the ticket released.
3b. **(a) Grant first, sequential.**
   - Release the owner while a hold at `.registrationAfterKeeperRead` keeps the registration past its gate.
   - Advance the clock past the deadline, then release the hold.
   - Expect `.registered`, the read once, and no lane held.
4. **(a′) Timer first.** The deadline is delivered before the release step.
   - Advance the clock to the deadline: `.timedOut`.
   - Then release the owner.
   - Expect the registration's read never ran (`.registrationAfterKeeperRead` arrivals 0). After the owner's release, `.membership` passes to the next queued item (a disconnect of s2 queued behind the registration), and every lane ends free.
5. **A re-park keeps the caller's deadline** (P3's case, inverted).
   - X, a registration of s3 with a 5 s budget, owns s3's lane and waits on `.membership`. R, a registration of s3 begun at t0+2 with a 5 s budget, waits behind X.
   - X times out at t0+5, and R is handed s3's lane and re-parks.
   - R answers `.timedOut` at t0+7, not t0+10.
6. **No deadline, no bound.** A registration without `deadline` behind the held owner arms no sleep and is still queued after the clock moves 60 s. Release the owner, and it registers.
7. **Disconnects aren't bounded.** P2's case: a disconnect behind the held owner is still queued after 60 s.
8. **The public conversion.** `registerSession(..., deadline: .now - .seconds(1))`, a deadline already passed, answers `.refused(.timedOut)` behind a held owner. This is the only case that uses the `ContinuousClock` form; it needs no exact instant.

Turn core (`SwiftStateTurnsTests`, the flow probe machine): `.wait(_:until:)` on a re-park keeps the first instant, and an instant already passed when the wait is filed expires in that batch.

Mutants (each must be red by an expectation, not the time limit):
- m1: the register gate waits with no limit. Cases 1, 2 and 4 go red at the `.registrationChainAnswered` hang bound and on the lane expectations.
- m2: `.wait(_:until:)` takes a fresh budget (`until - now` at the park). Case 5 goes red.
- m3: the limit applies to every flow kind. Cases 6 and 7 go red.
- m4: `FlowError.deadline` falls through to `.ended`. Case 1's outcome expectation goes red.
- m5: the begin doesn't stamp `waitUntil` (each park computes its own). Case 5 goes red.
- m6: the release's take doesn't cancel the barrier's timer (the stale deadline fires). Case 3 (a′) goes red: two answers, or a registration refused after its read.

If a case's `waitForArrivals(_:within:)` trips the wall-clock ratchet, the PR adds a "Baseline raised" line.

## Public API

- `TransportAdapter.registerSession(..., deadline: ContinuousClock.Instant? = nil)`: additive and source-compatible.
- `SessionRegistrationRefusal.timedOut`: a new case of a public enum. A host's exhaustive `switch` over `SessionRegistrationRefusal` stops compiling until it handles the case (the standing rule for a public enum case).
- `FlowGate.wait(_:until:)` in SwiftStateTurns is `package`.

## Pull requests

- One pull request (#1291): the turn core's `FlowGate.wait(_:until:)` with its tests, then the adapter's deadline, `.timedOut` and the cases above, after #1290 merges. The plan and its probes ride on it.

## Probes

Throwaway branch `probe/1291-lane-deadline` (`3ef7d850`, on #1290's head `bd95a43b`, never merged). For the probe, the register gate waits with a relative 5 s timeout, and the actor records the chain's caught error. P1–P3 are quoted in `Notes/plans/probes/2026-12-11-registration-lane-deadline/P1-P3-lane-deadline.out` (source and diff in `Notes/plans/probes/2026-12-11-registration-lane-deadline/P1-P3-lane-deadline.swift`), and P4 in `Notes/plans/probes/2026-12-11-registration-lane-deadline/P4-release-against-deadline.out` (source in `Notes/plans/probes/2026-12-11-registration-lane-deadline/P4-release-against-deadline.swift`, at `bc7302a4`).

- **P1: a timed-out lane wait frees its lanes (verified).** The registration owned s3's lane and queued on `.membership` (`queue=[4]`) behind the held disconnect (`owner=3`), with the core asleep until start+5 s.
  - At the deadline the chain failed with `deadline(link: 3)`, the gate's link. `pendingRegistrations` was empty, `.membership`'s queue was `[]`, s3's lane was gone, and the owner kept `.membership`.
  - After the owner's release every lane was free, and a fresh registration answered `registered`.
  - The answer today is `refused(ended)`, the fallthrough design step 5 replaces with `.timedOut`.
- **P2: a disconnect behind the held owner has no deadline (verified).** No core sleep was armed (`parked core sleeps=0`), and it was still queued after the clock moved 60 s. Released, both leaves ran.
- **P3: a re-park takes a fresh budget (verified).** This is why design step 3 needs an absolute instant.
  - X (begun t0, 5 s) owned s3's lane and waited on `.membership`. R (begun t0+2, 5 s) waited behind X.
  - X timed out at t0+5. R, handed s3's lane, re-parked, and the core armed a sleep until t0+10 (5+5), not R's original t0+7.
  - R was still waiting at t0+7 (`timedOut` there is the probe's 500 ms real-time race, not the registration) and refused at t0+10.
  - The core keeps one sleep, its earliest deadline, so R's first park at t0+7 armed none behind X's t0+5. That is expected.
- **P4: the release against the deadline, both orders, forced (verified).**
  - **Release first, under a due, undelivered deadline.** The clock was moved to the deadline without waking the core's sleeper, then the owner was released. The registration reached its read hold owning both lanes (`land owner=4`, `s3 owner=4`). Delivering the deadline afterwards was a stale timer wake (`+1`). The outcome was `registered` with one read, every lane free, and `pending=0`. The completion cancelled the timer.
  - **Deadline first.** Before the deadline the registration owned s3's lane and was queued on `.membership` (`owner=3 queue=[4]`). At the deadline it exited with `deadline(link: 3)`: `.membership`'s queue became `[]` (removed as a queued waiter, not as owner) while the owner kept it, and s3's lane, which it did own, was freed (`s3=nil`). The read never ran (arrivals 0), and after the owner's release every lane was free with `pending=0`.
- **The absolute wait (`FlowGate.wait(_:until:)`): an assumption until its turn-core tests.** The tests are a re-park keeping the first instant, and an instant already passed expiring in its batch. They land with the API in the implementation PR, red first.
