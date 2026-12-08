# Turn core mailbox: no edge wake for a post the running segment will take (#1093)

Rev 1.4. Issue #1093. Implemented in #1123 (status update; the design is rev 1.4's). Rev 1.4 answers Review's NOT GO on rev 1.3 with a local prototype's numbers (§ Probes, P5–P9):
- the first post of a span still makes one edge wake (the seed), so the count test holds it and its counts change;
- `MailboxTests` 5, 5b and `MailReplayTests` 13zk4 keep their one empty wake;
- the closing check runs only in a span that removed mail, gated by a core-local flag, so a span that took none takes no new lock and a replay schedules nothing new;
- a debug pre-close seam forces test (a);
- the tripwire sits at the owning close;
- Q3 is settled by the standing rule.

Rev 1.3: #1094 merged (439dd4cf), so the plan's base is main at d883cccd. The code it cites is unchanged there (`TurnMailbox.append` at :41–53, `post`'s edge wake, the epilogue's remainder wake), and so are the tests it changes or keeps. P2 ran again at d883cccd (§ Probes, P2b). Rev 1.1: P2 and P3 ran (§ Probes); § 5's counts come from P2; the cost check runs after the merge (§ 7), with a pre-merge exception asked as Q3. Rev 1.2: P4 ran. D is green under `taskset -c 0` on Linux at #1094's head, so the acceptance is macOS's strict pool, with the Linux run kept as a regression check (§ 6). Builds on #1094 (#1076's fix, merged), which moved the edge wake into `ownJob(.edgeWake)`. This plan changes when that wake is scheduled, not how it runs.

## 1. Problem

`TurnMailbox.append` returns whether the mailbox was empty (`TurnMailbox.swift:41–53`). `post` schedules a wake when it was (`TurnActor.post`: `if wasEmpty { Task { await self.ownJob(.edgeWake) } }`).

The rule doesn't ask whether an entry is running on the actor and will check the mailbox again. Inside a segment, every flush is followed by a check (`runSegment`'s loop: `drainProducts()`, then `takeMail` before every step; a check that stepped a mail comes round again). So a mail that a step's flush posts is taken by the same segment, and its wake later finds the mailbox empty (`emptyMailboxWakes`).

For a chain that posts to its own actor every step (#1076's path D, `selfMail`), that is one redundant `Task` per step:
- each one starts on the global queue, since `post` is `nonisolated`;
- each one then hops onto the actor's queue.

On a pool of one thread, other work waits behind that backlog. #1076's stop test D stays red there with #1094's yield in place (§ Probes, P1): the yield frees the thread, but the stopper's wake and then its hop sit behind about one wake per step.

The redundant wake is also a cost on the default pool: one task creation, one global enqueue and one actor hop per self-post.

Tests that see an empty wake today and keep it (rev 1.4):
- `MailboxTests` 5, 5b and 13zk4 (`MailReplayTests.takeClosesItsOwnHead`). Each expects `emptyMailboxWakes == 1` for a post made during a step and taken by that step's segment. Under § 3 that post is its span's first, made before the span's first removal (5 and 5b: `R`, from a parked or queued input's step; 13zk4: `D`, from B's flush after the prelude that took P1 and P2 has closed), so it still makes its wake (§ 3.1, the seed). P7 runs them unchanged on the prototype.

The tests that guard against a lost wakeup stay as they are:
- `MailboxTests` 3: a post held after its append, then taken by the next entry;
- `MailboxTests` 4 (`noLostWakeup`): a post whose append lands after an entry emptied the mailbox.

## 2. Prior art

This is the redundant-wakeup problem of a queue drained by a scheduled consumer. The shape this plan borrows is a scheduling state on the queue, changed under the same lock or CAS as the queue's emptiness:
- a producer schedules the consumer only when that state is idle;
- the running consumer goes back to idle only in the same atomic step that finds the queue empty.

Examples (names as read from each project's source; Review may check them against the current trees):
- **Akka**, `akka.dispatch.Mailbox`: `setAsScheduled()` / `setAsIdle()` on the mailbox's status word, and `Dispatcher.registerForExecution` schedules only when `canBeScheduledForExecution` holds. At the end of `Mailbox.run()`, `setAsIdle()` is followed by `registerForExecution(this, false, false)`, which re-checks `hasMessages` and reschedules if mail arrived after the last dequeue. That idle-then-re-check is the step this plan's closing check makes atomic.
- **Tokio**, `runtime/task/state.rs`: a wake while the task is `RUNNING` only sets `NOTIFIED` (`transition_to_notified_by_val` → `DoNothing`). The running poll's `transition_to_idle` sees `NOTIFIED` and returns `OkNotified`, so the harness reschedules the task once, instead of the waker spawning a second run.
- **Erlang**, per-process run-queue state: a message to a process that is running or already in a run queue doesn't enqueue it again.

The mapping is looser than any of these (Review, rev 1.3):
- Akka's scheduled bit spans both queueing and execution, and is cleared with a CAS re-race;
- Tokio's `RUNNING` spans one poll, and `NOTIFIED` records a wake made during it.

Here the consumer isn't one task: every entry on the actor (a send, a completion, a timer's hop, a continuation, a wake) takes the mailbox first (`beginEntry` → `takeMailBeforeStep`), and every segment checks it before each step. So the plan describes a **handoff of the wake obligation to the running span**:
- the obligation passes to the span at its first removal (possibly in an entry's prelude);
- it ends at the span's closing check, even with mail left, which the close then wakes for;
- a queued edge wake holds no shared bit.

## 3. Design

### 3.1 The state: `checking`, under the mailbox lock

`TurnMailbox` gains one `Bool`, `checking`, guarded by `lock` like `count`. It means: a span on the actor removed mail and will run its closing check before it ends. It is written in `removeHead`'s existing critical section and in the closing check's, which runs only in a span that removed mail (§ 3.2).

**The seed.** The obligation starts at the span's first removal, not at the span's start. A post that comes before it, typically the first mail a step's flush posts before the segment's first check, sees `checking == false` and schedules its edge wake as today. So a self-posting chain started by a send makes one edge wake, at its start, and none per step. Starting the obligation at the span's start would need a lock round-trip in every segment, mail or not; the plan keeps one seed wake instead (P5).

- **`append`** returns `needsWake = (count == 0 && !checking)` (today: `count == 0`), read in the same critical section as the append. Rename the result from `wasEmpty` to `needsWake`. `post` and `postForTesting` keep their shape: `if needsWake { Task { await self.ownJob(.edgeWake) } }`.
- **`removeHead(atOrBelow:)`** sets `checking = true` when it hands out a mail. A segment's take that removed a mail is always followed by another check: `takeMail` returns `stepped`, and the loop `continue`s, or `takeMailBeforeStep` calls `runSegment`. A check that removes nothing doesn't change the state.
- **The closing check**, `closeCheck() -> Bool` (new, `package`). Under the lock it sets `checking = false` and returns `count > 0`. It is the mailbox's `setAsIdle` plus re-check in one critical section.

### 3.2 Where the closing check runs

At the epilogue of a segment whose span removed mail, as its last mailbox action. A core-local `Bool`, `tookMailThisSpan`, needs no lock. `takeMail` sets it when it removed a mail, and the epilogue clears it. It gates the close, and a span that removed none keeps today's spent-budget test:

```swift
// today
if TurnCore<M>.usesMailbox, core.mailBudget == 0, !core.mailboxWakeScheduled, let mailbox = core.mailbox, !mailbox.isEmpty { … schedule remainder wake … }
// plan
var mailLeft = false
if TurnCore<M>.usesMailbox, let mailbox = core.mailbox {
    #if DEBUG
    core.onBeforeCloseCheckForTesting?()   // test (a)'s seam
    #endif
    if core.tookMailThisSpan {
        core.tookMailThisSpan = false
        mailLeft = mailbox.closeCheck()    // replaces the isEmpty read in this span
    } else {
        mailLeft = core.mailBudget == 0 && !mailbox.isEmpty   // today's
    }
}
if mailLeft, !core.mailboxWakeScheduled { … schedule the same wake … }
```

So:
- **Cost.** A span that removed no mail takes no lock it doesn't take today. A span that removed mail swaps the `isEmpty` read for `closeCheck` when its budget is spent. When its budget isn't spent, it adds one lock round-trip, in a span that already took one per removal.
- **Replay.** `takeStaged` never calls `removeHead` or `takeMail`, so neither `checking` nor the flag is set. A replaying core's epilogue is today's, and a replayed flush that leaves physical mail schedules no new wake (test (e)).

Why that is enough:
- **Mail left with budget spent** (today's case): `closeCheck` finds it and the same remainder wake is scheduled. The `mailboxWakeScheduled` flag still coalesces it (#702's 11d and 11e).
- **Mail left with budget unspent.** That can only be a post from another thread after the segment's last check, because a post on the actor is followed by a check. Today that post's own wake covers it. Under the plan, the post saw `checking == true` and didn't wake, so `closeCheck` finds the mail and schedules the wake. A post after `closeCheck` sees `checking == false` and wakes as today.
- **Empty mailbox:** `closeCheck` leaves `checking` false, and nothing is scheduled.

**Invariant** (I1): whenever the mailbox holds mail, a wake is scheduled, or `checking` is true and a closing check will run. Today's invariant is the same, with "or `checking` …" absent.

What must not happen is `checking` left true with no closing check to come: a post would then find `count == 0 && checking`, schedule nothing, and its mail would wait for the next unrelated entry. Every path that sets it:
- **`runSegment`'s own takes:** closed by its epilogue. The epilogue runs on every exit of the loop: `runSegment` has no early exit after its first check. Its only early exit is the nested `if core.inSegment { return }`, which never reaches a take.
- **`takeMailBeforeStep`'s take:** a take that removed mail returns `stepped`, and `runSegment` follows, so its epilogue closes the state. That is the only path from this take.
- **`takeStaged` (replay):** it never touches the physical mailbox, so it never sets `checking`. A replaying core's posts wake as today, and the wake returns early (`mailboxWoke`'s `guard core.mailReplay == nil`).
- **`Turn.takeMail()` / `removeAll()`** (a step's own take): it doesn't set `checking`. Its posts behave as today, so it can only lose an optimization, never a wake.
- **`finishReplay`:** it uses `beginEntry` and `runSegment`, as above.

A tripwire (rev 1.4: not at `entryBoundary`, which also runs inside `runSegment`, for a withdrawn parked input, before the span's close): in debug builds the owning close asserts `!core.tookMailThisSpan` after it ran, and the outer entries' ends (`send`, `query`, a completion, a timer, a continuation, a wake) assert `!mailbox.checkingForTesting`. A nested `send` or `query` returns while the outer span still owns the close, so it asserts nothing.

### 3.3 What doesn't change

- The budget (`mailBudget = capacity` per entry) and the remainder wake's coalescing.
- An external poster's latency when the actor is idle: `checking` is false, so it wakes as today.
- An external post that lands while a segment runs is taken by that segment's next check or by its closing check's wake, no later than today's wake would have taken it.
- #1094's charges: each wake that still runs is charged at its start. There are simply fewer of them.

## 4. Replay and the mail record's ordinals

The record keys each mail by the boundary it stepped after: `MailRecordKey.before(step: core.nextOrdinal, index: core.beforeIndex)`, taken at the take (`takeMail`). Ordinals are taken at boundaries only: `noteDispatch`, from admissions, dispatches and `entryBoundary`.

**A wake takes no ordinal of its own.** `mailboxWoke` calls `beginEntry()` and `runSegment()` and never `entryBoundary()`. Its mail can still queue a send or answer a query that takes one. A replay never wakes: `mailboxWoke`'s `guard core.mailReplay == nil` returns first, and replay steps staged mail at the next entry's take by key (`takeStaged`). Claims (assumptions until probe P3 runs):
- **The record format, the keys' meaning and replay's algorithm don't change.** No wake was ever in the record. Removing wakes removes nothing it holds.
- **An empty wake** (131,307 of D's 149,999 in P1) took no mail and no ordinal. Removing it changes no record.
- **A wake that took mail.** Today an edge wake that took mail did so because no segment took it first: a post from another thread with no entry running, or at a budget boundary where the edge wake beat the remainder wake to the actor.
  - The first case is unchanged: `checking` is false.
  - In the second, that mail now steps in the remainder wake (or the next entry). Between the two, the ordinal-taking entries are whatever the live scheduler ran. So the key the mail gets can differ from what today's interleaving would have given, and the record states the key it got.
  - This is a live scheduling change of the class #745 and #756 already leave open (unrecorded jobs placed by the scheduler), narrower than #1094's. It is not a replay change: replay reproduces whatever the live run recorded.

What the tests must show (§ 5):
- the mail-replay suites pass unchanged, 13zk4 included (P7);
- a live run with a self-posting chain records, and its replay reproduces, the same keys.

## 5. Order and tests

One pull request from main, one commit each:

1. **Failing-first.**
   - **Count test** (parallel suite). A chain of self-posted mail (`MailOp.postChain`, from #1094's fixtures), started by one send, on a mailbox of capacity 8.
     - Today (P2, verified): `n = 64` gives 64 edge wakes, 58 of them empty, and 1 remainder wake. The 6 edge wakes that found mail beat the remainder wake to the actor at a budget boundary, so the remainder wake coalesced the rest.
     - **The seed is held** (rev 1.4). The send's flush posts `c1` before the segment's first removal, so `c1` makes one edge wake (§ 3.1). Unheld, that wake races the remainder wakes at a budget boundary. The test holds it at its job start with a new debug seam, `onEdgeWakeHoldForTesting` (step 2), awaited after the job's count, as `OwnJobCadenceTests` holds the first remainder. That fixes its turn.
     - Planned literal counts, for `n` = 64 and 65, read at `flushed end c` with the seed held: edge wakes `== 1`, remainder wakes `== ceil(n / 8) - 1` (7 and 8), `emptyMailboxWakes == 0`. Every mail is taken by a segment of 8: the send's segment, then one remainder wake per spent budget. After the seed is released and its wake has run: `emptyMailboxWakes == 1`, edge wakes still 1. P5 ran these on the prototype.
     - Today's red: P2 (64 and 65 edge wakes, 58 empty, 1 remainder).
   - **Stop test D on the strict pool** (the acceptance, § 6): `CoreFairnessTests.stopStepsBesideTheChain(.selfMail)` under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS. Red there today (P1). Under `taskset -c 0` on Linux it is already green (P4), so that run only guards against a regression.
2. **The change** (§ 3): `checking`, `needsWake`, `closeCheck`, `tookMailThisSpan`, the epilogue's condition and the debug tripwire, plus two debug seams: `onBeforeCloseCheckForTesting` (after the loop, before the close) and `onEdgeWakeHoldForTesting` (an edge wake's job start, after its count).
3. **The lost-wakeup tests**, each forced with a hold at the point under test, never timing:
   - **(a) A post after the segment's last check, before its close, with budget unspent** (rev 1.4: the pre-close seam). The seed edge is held, so no other wake can rescue the mail. A send's step posts `c1`, the segment takes it (so `checking` is true), and at `onBeforeCloseCheckForTesting` the test posts `M2`, whose append returns `needsWake == false`. `closeCheck` must find `M2` and schedule one remainder wake, which steps it before the seed is released. P6 ran it on the prototype.
   - **(b) A post held before its append while the segment closes.** It then sees `checking == false` and schedules its own wake (#702's test 4 shape).
   - **(c) A post at the check's hold point** (`onMailboxCheckForTesting`, after the watermark). It steps at the segment's next check, as today, with no wake.
   - **(d) The tripwire.** Every outer actor entry in the turn suites ends with `checking == false`, and every owning close leaves the flag clear (debug).
   - **(e) Replay** (rev 1.4). A replay of a self-posting chain's record starts no remainder wake (`ownJobStarts.remainderWakes == 0` on the replaying core) and consumes its record fully (no `leftover`).

   (b) and (c) are largely today's tests 4 and 11c. (c) checks the watermark's order, so it can't kill the `append` mutant, which rests on the held count test.
4. **`MailboxTests` 5 and 5b and `MailReplayTests` 13zk4 stay as they are** (rev 1.4): each still sees its one empty wake (§ 1).

**Mutants** (cloud), each with the test that kills it:
- `append` ignores `checking` (today's rule) → the held count test (64 edge wakes);
- `closeCheck` clears `checking` without re-reading `count` → test (a);
- `removeHead` sets `checking` but the epilogue doesn't close it → tripwire (d), and test (b) (the late post finds `checking` stale and never wakes);
- `checking` cleared in a separate critical section from the count read → test (a). The mutant's patch also moves the pre-close seam's call between its two sections, so the test's post lands in that window;
- the epilogue keeps today's `mailBudget == 0` guard → test (a): budget unspent, mail left, no wake. P9 ran this one on the prototype: `M2` never stepped;
- the epilogue closes in every span (no `tookMailThisSpan` gate) → test (e): a replay segment's physical mail gets a remainder wake.

## 6. Acceptance

- D green on macOS's strict pool (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`), 3 runs, where it is red today. Linux `taskset -c 0` on the cloud, 3 runs, stays green, as it is at #1094's head (P4). The other three paths stay green on both pools.
- The held count test's literal counts.
- `swift test` green, with the mail-replay suites unchanged. E2E green in CI.
- The cost check (§ 7) runs after the merge and doesn't gate it (Q3, settled by the standing rule).

## 7. Cost: the #1087 cells

The lock round-trips (rev 1.4):
- `checking` is written inside `removeHead`'s existing critical section, and the closing check's;
- a span that removed no mail runs no close: its epilogue is today's;
- a span that removed mail runs one close, which replaces today's `isEmpty` read when its budget is spent, and adds one round-trip when it isn't, next to the one each of its removals took.

It removes one `Task` creation, one global enqueue and one actor hop per self-post that today makes a redundant wake.

The measurement, per the host brief rules (never the Mac, never debug):
- **Cells:** #1087's gate cells, plus `TurnsMailboxBench`'s cells:
  - today's;
  - an active mailbox with wakes;
  - a self-posting chain (new, mail per step);
  - external posters onto an idle actor (this cell's wakes don't change).
- **Method:** instructions and wall time, base and change in one container from the pinned image, each cell against the A/A floor.
- **Expected:** a gain in the self-posting cell, neutral elsewhere.
- **Thresholds:**
  - a regression above max(0.5 %, 3 × the A/A spread) in any cell gets an issue;
  - the external-poster cell is the one that could show a cost (the `checking` read in `append`), and must stay within its A/A floor.
- **When:** after the merge, on the merged SHA, on the measurement host or the cloud. This is the standing rule since 2026-11-26: an A/B never gates a merge, and a regression gets an issue (Q3).

## 8. Open questions

- Q1: should `takeMailBeforeStep`'s take set `checking` at all? Leaving it out loses the optimization for a post made by a mail's own step during an entry's prelude, which is the first mail of D's chain in each entry. Plan: set it; the `runSegment` that follows always closes it (§ 3.2). The count test checks it: a chain of mail-posting-mail runs mostly in remainder wakes' preludes.
- Q2 (settled, rev 1.4): the tripwire sits at the owning close and the outer entries' ends, not at `entryBoundary` (§ 3.2).
- **Q3 (settled, rev 1.4): no pre-merge A/B.** The standing rule decides it: an A/B never gates a merge; it runs after the merge on the merged SHA, and a regression becomes an issue (§ 7). The external-poster cell's only new cost is one `Bool` read in `append`'s existing critical section.

## Probes

Probes: none — status update (implemented in #1123; its runs are in the PR).

**P1 (verified): the edge-wake flood under #1094's yield.**
- Environment: macOS, Apple Swift 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1), debug. Branch `wip/1076-recut` at commit 2's content (4f2b1030), plus throwaway diagnostic hooks: a `probeStop()` actor method recording the step count at arrival, and a dump of `ownJobYieldsForTesting`, `ownJobStartsForTesting` and `stats`.
- Command: `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 WALL_CLOCK_TESTS=1 swift test --skip-build --no-parallel --filter CoreFairnessTests/stopStepsBesideTheChain`.
- Quoted output:
  ```text
  PROBE selfMail arrived=Optional(150000) steps=150000 stopped=Optional(SwiftStateTurnsTests.SelfChainMachine.StopCause.cap) yields=2344 starts=OwnJobStarts(workers: 0, gates: 0, continuations: 0, edgeWakes: 149999, remainderWakes: 57) stats=TurnStats(queued: 0, … emptyMailboxWakes: 131307, refusedMail: 0)
  PROBE selfMail sentAfterDeadline=Optional(0.145436708 seconds) cappedAfterDeadline=Optional(0.656903292 seconds) arrived=Optional(150000) …
  PROBE afterBatch sentAfterDeadline=Optional(0.007199167 seconds) cappedAfterDeadline=nil arrived=Optional(3264) steps=3264 stopped=Optional(…StopCause.stop) …
  PRIO test=21 / PRIO run=21 / PRIO stopper=21   (each case)
  ```
- Reading:
  - The stopper ran 145 ms after the deadline, against 7 ms on B1.
  - Its hop reached the actor at the chain's step 150,000, after the cap.
  - 149,999 edge wakes, 131,307 of them empty.
  - Priorities equal.
- At #1094's head, D stayed red in 6 of 6 strict-pool runs ("starved: sent before the cap, not stepped"), and was green on the default pool in 4 of 4.

**P2 (verified): the count test's red run today.**
- Environment: macOS, Apple Swift 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1), debug. `wip/1076-recut` at #1094's head (35448461), with a throwaway test file, now deleted.
- The probe is § 5's count test with diagnostics: `MailboxActor.started()` (capacity 8), one `send(.script([.postChain("c", from: 1, through: n)]))`, reach "flushed end c", then a 200 ms sleep so that wakes still queued run before the read. The sleep is for the probe only; the committed test needs none (§ 5).
- Quoted output:
  ```text
  P2 n=65 mails=65 edgeWakes=65 remainderWakes=1 emptyMailboxWakes=58 wakeHooks=66
  P2 n=64 mails=64 edgeWakes=64 remainderWakes=1 emptyMailboxWakes=58 wakeHooks=65
  stats.emptyMailboxWakes == 0
  starts.edgeWakes == 0
  starts.remainderWakes == (n + 7) / 8 - 1
  ✘ Test "P2: self-post chain wake counts" with 2 test cases failed after 0.217 seconds with 6 issues.
  ```
- Reading: every self-post made an edge wake (64 of 64). 58 found the mailbox empty. 6 took mail at a budget boundary, ahead of the remainder wake, which then ran once. § 5's planned counts (0 edge, 0 empty, 7 and 8 remainder wakes) are this test's expectations after the change.

**P2b (verified, rev 1.3): P2 again at main d883cccd**, after #1094's merge (439dd4cf).
- Environment: macOS, Apple Swift 6.4.2, debug. Main at d883cccd, with a throwaway test file (deleted) that runs P2's test: `MailboxActor.started(mailboxCapacity: 8)`, one `send(.script([.postChain("c", from: 1, through: n)]))`, reach "flushed end c", then a 200 ms probe-only sleep before reading `stats` and `ownJobStarts`.
- Command: `swift test --skip-build --filter Probe1093P2Tests`.
- Quoted output:
  ```text
  P2 n=64 edgeWakes=64 remainderWakes=1 emptyMailboxWakes=58
  P2 n=65 edgeWakes=65 remainderWakes=1 emptyMailboxWakes=58
  ✘ Test "P2: self-post chain wake counts" with 2 test cases failed after 0.213 seconds with 6 issues.
  ```
- Reading: the same counts as P2 at #1094's pre-merge head. § 5's planned counts (0 edge, 0 empty, 7 and 8 remainder wakes) stand, and this run is the count test's red.

**P5–P9 (verified, rev 1.4): the design on a local prototype.**
- Environment: macOS, Apple Swift 6.4.2, debug. Main at d883cccd, plus an uncommitted prototype of § 3:
  - `checking` in `removeHead`, `needsWake` in `append`, and `closeCheck`;
  - `tookMailThisSpan`, set in `takeMail` and gating the close in the epilogue;
  - `onBeforeCloseCheckForTesting` and `onEdgeWakeHoldForTesting`;
  - a throwaway test file.

  None of it is committed (`probe/1093-proto`, local only).
- **P5, the held count test** (`swift test --skip-build --filter Probe1093DesignTests`):
  ```text
  P5 n=64 held: edgeWakes=1 remainderWakes=7 emptyMailboxWakes=0
  P5 n=65 held: edgeWakes=1 remainderWakes=8 emptyMailboxWakes=0
  P5 n=64 released: edgeWakes=1 remainderWakes=7 emptyMailboxWakes=1
  P5 n=65 released: edgeWakes=1 remainderWakes=8 emptyMailboxWakes=1
  ```
  These are § 5's counts.
- **P6, test (a) at the pre-close seam** (same run): `P6 log=["mail c1", "mail M2"] edgeWakes=1 remainderWakes=1`. Then `✔ Test run with 2 tests in 1 suite passed after 0.002 seconds.`
- **P7, the turn suites unchanged** (`swift test --skip-build --filter '^SwiftStateTurnsTests\.'`): `✔ Test run with 308 tests in 29 suites passed after 0.431 seconds.` That includes `MailboxTests` 5 and 5b and `MailReplayTests` 13zk4, still asserting one empty wake, and the mail-replay suites.
- **P8, D on macOS's strict pool** (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 WALL_CLOCK_TESTS=1 swift test --skip-build --no-parallel --filter 'CoreFairnessTests/stopStepsBesideTheChain'`), 3 runs:
  ```text
  ✔ Test "A timer started beside a self-rescheduling chain stops it before the chain's cap" with 4 test cases passed after 0.115 seconds.
  ✔ … with 4 test cases passed after 0.103 seconds.
  ✔ … with 4 test cases passed after 0.122 seconds.
  ```
  D (`selfMail`) was red in 6 of 6 such runs at #1094's head (P1).
- **P9, the kept-budget-guard mutant** (`closeCheck() && core.mailBudget == 0` in the epilogue): P6 fails. `P6 log=["mail c1"] edgeWakes=1 remainderWakes=0`, then `Expectation failed: log.contains("mail M2")` and `Expectation failed: starts.remainderWakes == 1`. `M2` never stepped while the seed was held.
- Not run on the prototype: test (e) (replay), the split-close mutant and the tripwire. These are step 3's.

**P3 (verified): a wake takes no ordinal.** Same environment and file as P2. On a recording `MailboxActor` (`onMailTaken`), with the core's next ordinal read through `nextOrdinalForTesting`:
- post M1 from outside, whose edge wake takes it, and read the ordinal and the record;
- then send a script whose step posts M2, which the send's segment takes, and whose own wake finds the mailbox empty; read both again.

Quoted output:
```text
P3 o0=2 after external wake o1=2 records=["before(2, 0) [\"M1\"]"]
P3 after send o2=4 after its empty wake o3=4 empty=1 records=["before(2, 0) [\"M1\"]", "before(4, 0) [\"M2\"]"]
```
Reading:
- The wake that took M1 keyed it `before(2, 0)` and left the next ordinal at 2.
- The empty wake left it at 4, and added no record.

So § 4's first claim (a wake takes no ordinal, and an empty wake changes no record) is verified on this code. § 4's second claim (the mail-replay suites pass unchanged, apart from step 4's three tests) is verified when step 4 runs at the change's head.

**P4 (verified, cloud): D on Linux's one CPU at #1094's head.** Job 1094-gate on cloud3: #1094 at 35448461, Linux, Swift 6.4.3, 4 CPUs, `WALL_CLOCK_TESTS=1`, filter `CoreFairnessTests|LaunchYieldTests`.
- Under `taskset -c 0`, 3 runs: "all passed (0.118 s, 0.119 s, 0.115 s)". The stop test's 4 cases, D included, passed in every run, and no verdict line was printed. The default pool passed 3 of 3 too.
- So the redundant edge wakes don't starve the stop on Linux's single CPU: its scheduler time-slices the stopper's thread beside the chain's, and macOS's strict pool doesn't. The acceptance (§ 6) is macOS's strict pool, and the Linux run stays as a regression check.

**References in § 2** (Akka `Mailbox.setAsScheduled` / `setAsIdle` / `registerForExecution`, Tokio `transition_to_notified_by_val` / `transition_to_idle` → `OkNotified`) are cited from reading those projects. No design choice here depends on their exact names. The shape (an idle state changed atomically with the emptiness check) is the load-bearing part, and P2 and the lost-wakeup tests (a) and (b) verify it in this code.
