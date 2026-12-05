# Turn core mailbox: no edge wake for a post the running segment will take (#1093)

Rev 1, plan only. Issue #1093. Builds on #1094 (#1076's fix, in review), which moves the edge wake into `ownJob(.edgeWake)`. This plan changes when that wake is scheduled, not how it runs. Both touch the mailbox's wake paths, so this plan stays on its branch until #1094 has a verdict.

## 1. Problem

`TurnMailbox.append` returns whether the mailbox was empty (`TurnMailbox.swift:41–53`). `post` schedules a wake when it was (`TurnActor.post`: `if wasEmpty { Task { await self.ownJob(.edgeWake) } }`).

The rule doesn't ask whether an entry is running on the actor and will check the mailbox again. Inside a segment, every flush is followed by a check (`runSegment`'s loop: `drainProducts()`, then `takeMail` before every step; a check that stepped a mail comes round again). So a mail that a step's flush posts is taken by the same segment, and its wake later finds the mailbox empty (`emptyMailboxWakes`).

For a chain that posts to its own actor every step (#1076's path D, `selfMail`), that is one redundant `Task` per step:
- each one starts on the global queue, since `post` is `nonisolated`;
- each one then hops onto the actor's queue.

On a pool of one thread, other work waits behind that backlog. #1076's stop test D stays red there with #1094's yield in place (§ Probes, P1): the yield frees the thread, but the stopper's wake and then its hop sit behind about one wake per step.

The redundant wake is also a cost on the default pool: one task creation, one global enqueue and one actor hop per self-post.

Tests that pin today's redundant wake:
- `MailboxTests` 5, 5b and 13zk4 (`MailReplayTests.takeClosesItsOwnHead`). Each expects `emptyMailboxWakes == 1` for a post made during a step and taken by that step's segment.

The tests that guard against a lost wakeup stay as they are:
- `MailboxTests` 3: a post held after its append, then taken by the next entry;
- `MailboxTests` 4 (`noLostWakeup`): a post whose append lands after an entry emptied the mailbox.

## 2. Prior art

This is the redundant-wakeup problem of a queue drained by a scheduled consumer. The standard fix is a scheduling state on the queue, changed under the same lock or CAS as the queue's emptiness:
- a producer schedules the consumer only when that state is idle;
- the running consumer goes back to idle only in the same atomic step that finds the queue empty.

Examples (names as read from each project's source; Review may check them against the current trees):
- **Akka**, `akka.dispatch.Mailbox`: `setAsScheduled()` / `setAsIdle()` on the mailbox's status word, and `Dispatcher.registerForExecution` schedules only when `canBeScheduledForExecution` holds. At the end of `Mailbox.run()`, `setAsIdle()` is followed by `registerForExecution(this, false, false)`, which re-checks `hasMessages` and reschedules if mail arrived after the last dequeue. That idle-then-re-check is the step this plan's closing check makes atomic.
- **Tokio**, `runtime/task/state.rs`: a wake while the task is `RUNNING` only sets `NOTIFIED` (`transition_to_notified_by_val` → `DoNothing`). The running poll's `transition_to_idle` sees `NOTIFIED` and returns `OkNotified`, so the harness reschedules the task once, instead of the waker spawning a second run.
- **Erlang**, per-process run-queue state: a message to a process that is running or already in a run queue doesn't enqueue it again.

The turn core differs in one way. Its "consumer" isn't one task: every entry on the actor (a send, a completion, a timer's hop, a continuation, a wake) takes the mailbox first (`beginEntry` → `takeMailBeforeStep`), and every segment checks it before each step. So the running state is a span of the actor's work, the span of one segment, not a task's lifetime.

## 3. Design

### 3.1 The state: `checking`, under the mailbox lock

`TurnMailbox` gains one `Bool`, `checking`, guarded by `lock` like `count`. It means: a segment on the actor will check the mailbox again before it ends. Its value changes only inside the lock's critical sections that already exist (`removeHead`, the new closing check), so it adds no lock round-trips.

- **`append`** returns `needsWake = (count == 0 && !checking)` (today: `count == 0`), read in the same critical section as the append. Rename the result from `wasEmpty` to `needsWake`. `post` and `postForTesting` keep their shape: `if needsWake { Task { await self.ownJob(.edgeWake) } }`.
- **`removeHead(atOrBelow:)`** sets `checking = true` when it hands out a mail. A segment's take that removed a mail is always followed by another check: `takeMail` returns `stepped`, and the loop `continue`s, or `takeMailBeforeStep` calls `runSegment`. A check that removes nothing doesn't change the state.
- **The closing check**, `closeCheck() -> Bool` (new, `package`). Under the lock it sets `checking = false` and returns `count > 0`. It is the mailbox's `setAsIdle` plus re-check in one critical section.

### 3.2 Where the closing check runs

Once per segment, as the last mailbox action of `runSegment`'s epilogue, replacing today's remainder-wake condition:

```swift
// today
if TurnCore<M>.usesMailbox, core.mailBudget == 0, !core.mailboxWakeScheduled, let mailbox = core.mailbox, !mailbox.isEmpty { … schedule remainder wake … }
// plan
if TurnCore<M>.usesMailbox, let mailbox = core.mailbox, mailbox.closeCheck(), !core.mailboxWakeScheduled { … schedule the same wake … }
```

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

A tripwire: in debug builds, `entryBoundary` and the end of each actor entry assert `!mailbox.checkingForTesting` once the entry's segment has ended. It is cheap, and it fails the test that exposes a missed close, not a later one.

### 3.3 What doesn't change

- The budget (`mailBudget = capacity` per entry) and the remainder wake's coalescing.
- An external poster's latency when the actor is idle: `checking` is false, so it wakes as today.
- An external post that lands while a segment runs is taken by that segment's next check or by its closing check's wake, no later than today's wake would have taken it.
- #1094's charges: each wake that still runs is charged at its start. There are simply fewer of them.

## 4. Replay and the mail record's ordinals

The record keys each mail by the boundary it stepped after: `MailRecordKey.before(step: core.nextOrdinal, index: core.beforeIndex)`, taken at the take (`takeMail`). Ordinals are taken at boundaries only: `noteDispatch`, from admissions, dispatches and `entryBoundary`.

**A wake takes no ordinal.** `mailboxWoke` calls `beginEntry()` and `runSegment()` and never `entryBoundary()`. A replay never wakes: `mailboxWoke`'s `guard core.mailReplay == nil` returns first, and replay steps staged mail at the next entry's take by key (`takeStaged`). Claims (assumptions until probe P3 runs):
- **The record format, the keys' meaning and replay's algorithm don't change.** No wake was ever in the record. Removing wakes removes nothing it holds.
- **An empty wake** (131,307 of D's 149,999 in P1) took no mail and no ordinal. Removing it changes no record.
- **A wake that took mail.** Today an edge wake that took mail did so because no segment took it first: a post from another thread with no entry running, or at a budget boundary where the edge wake beat the remainder wake to the actor.
  - The first case is unchanged: `checking` is false.
  - In the second, that mail now steps in the remainder wake (or the next entry). Between the two, the ordinal-taking entries are whatever the live scheduler ran. So the key the mail gets can differ from what today's interleaving would have given, and the record states the key it got.
  - This is a live scheduling change of the class #745 and #756 already leave open (unrecorded jobs placed by the scheduler), narrower than #1094's. It is not a replay change: replay reproduces whatever the live run recorded.

What the tests must show (§ 5):
- the mail-replay suites pass unchanged, except the three tests above that pin the redundant wake;
- a live run with a self-posting chain records, and its replay reproduces, the same keys.

## 5. Order and tests

One pull request after #1094 merges (or rebased onto it), one commit each:

1. **Failing-first.**
   - **Count test** (parallel suite). A chain of self-posted mail (`MailOp.postChain`, from #1094's fixtures), started by one send, on a mailbox of capacity 8. Its `n` mails step in segments of 8. Today: `n` edge wakes minus the ones that found mail, and `emptyMailboxWakes` close to `n`. Planned literal counts: `emptyMailboxWakes == 0`, edge wakes `== 0` (the chain starts from a send, inside a segment), and remainder wakes `== ceil(n / 8) - 1`. Red today on the empty-wake count. The red run gets quoted in the PR.
   - **Stop test D on the strict pool** (the acceptance, § 6): `CoreFairnessTests.stopStepsBesideTheChain(.selfMail)` under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` on macOS, and `taskset -c 0` on a Linux cloud worker. Red today (P1).
2. **The change** (§ 3): `checking`, `needsWake`, `closeCheck`, the epilogue's condition, and the debug tripwire.
3. **The lost-wakeup tests**, each forced with a hold right after the point under test (`postForTesting`'s `afterAppend`, `onMailboxCheckForTesting`), never timing:
   - **(a) A post that lands while `checking` is true, after the segment's last check.** Hold the post after its append, which returned `needsWake == false`; let the segment end; `closeCheck` must find the mail and schedule a wake. The mail steps without any further entry.
   - **(b) A post held before its append while the segment closes.** It then sees `checking == false` and schedules its own wake (#702's test 4 shape).
   - **(c) A post at the check's hold point** (`onMailboxCheckForTesting`, after the watermark). It steps at the segment's next check, as today, with no wake.
   - **(d) The tripwire.** Every actor entry in the turn suites ends with `checking == false` (debug).
4. **The three tests that pin the redundant wake** (`MailboxTests` 5 and 5b, `MailReplayTests` 13zk4) change their expectation to no wake: `emptyMailboxWakes == 0`, and no "wake #1" reached. Each keeps its ordering asserts unchanged.

**Mutants** (cloud), each with the test that kills it:
- `append` ignores `checking` (today's rule) → the count test;
- `closeCheck` clears `checking` without re-reading `count` → lost-wakeup test (a);
- `removeHead` sets `checking` but the epilogue doesn't close it → tripwire (d), and test (b) (the late post finds `checking` stale and never wakes);
- `checking` cleared outside the lock (a separate critical section after the count read) → test (a) with its hold between the two;
- the epilogue keeps today's `mailBudget == 0` guard → test (a): budget unspent, mail left, no wake.

## 6. Acceptance

- D green on the strict pool: macOS `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`, 3 runs, and Linux `taskset -c 0` on the cloud, 3 runs. The other three paths stay green on both pools.
- The count test's literal counts.
- `swift test` green, with the mail-replay suites unchanged apart from the three tests in step 4. E2E green in CI.
- The cost check (§ 7) shows no regression past its threshold.

## 7. Cost: the #1087 cells

The change adds no lock round-trips:
- `checking` is written inside `removeHead`'s and the closing check's critical sections;
- the closing check replaces the epilogue's `isEmpty` read, which takes the lock today.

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
  - a regression above max(0.5 %, 3 × the A/A spread) in any cell stops for the maintainer;
  - the external-poster cell is the one that could show a cost (the `checking` read in `append`), and must stay within its A/A floor.
- **When:** after the draft builds, on the 7600X or the cloud. It gates this PR because it changes the hot post path, unlike #1094's post-merge A/B.

## 8. Open questions

- Q1: should `takeMailBeforeStep`'s take set `checking` at all? Leaving it out loses the optimization for a post made by a mail's own step during an entry's prelude, which is the first mail of D's chain in each entry. Plan: set it; the `runSegment` that follows always closes it (§ 3.2). Count test P2 checks it.
- Q2: the debug tripwire's placement (the end of each entry kind, or one assertion in `entryBoundary` plus the wake and continuation entries). Settled in code by test (d).

## Probes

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

**P2 (planned, needs the slot): the count test's red run.** The failing-first count test of step 1 at #1094's head. Its quoted `✘` line goes into rev 2 of this plan, or into the PR, before the change. Settles the exact counts (edge and empty wakes per segment of 8), which § 5's literal counts assume.

**P3 (planned, needs the slot): wakes take no ordinal.** A test on a recording `MailboxActor`:
- post one mail from outside, so its edge wake takes it, then one from a step, so the segment takes it and its wake is empty;
- read the record's keys and the core's next ordinal before and after each wake: an empty wake leaves both unchanged, and a wake that takes mail keys it `before(nextOrdinal, …)` without advancing the ordinal.

That settles § 4's first claim, which is a reading of `mailboxWoke` (`beginEntry`, no `entryBoundary`) until then. Then the mail-replay suites run at the change's head (step 4), as § 4's second claim requires.

**P4 (planned, cloud): the strict-pool acceptance.** D under `taskset -c 0` on Linux, at #1094's head (expected red, or green, since Linux's one CPU can time-slice a second worker: the run says which) and at the change's head (green). If D is already green on Linux at #1094's head, the acceptance is the macOS strict pool only, and the plan says so.

**References in § 2** (Akka `Mailbox.setAsScheduled` / `setAsIdle` / `registerForExecution`, Tokio `transition_to_notified_by_val` / `transition_to_idle` → `OkNotified`) are cited from reading those projects. No design choice here depends on their exact names. The shape (an idle state changed atomically with the emptiness check) is the load-bearing part, and P2 and the lost-wakeup tests (a) and (b) verify it in this code.
