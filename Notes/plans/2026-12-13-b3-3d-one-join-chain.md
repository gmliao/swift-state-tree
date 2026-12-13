# B3-3d: the keeper join's answer as one re-reading step, the void flag (#546), and #1428's choice for the join's two Tasks

**Rev 5, plan only** (§R5; Review round 0 on rev 4: NOT GO, one must and four shoulds; Codex astra low on rev 4: MF1–MF11 and five shoulds; the prior-art note on re-armable wakes). §R5 overrides §R4 where they differ, and says where. D0 is its own PR (#1466, plan #1463 rev 1.1), so §R4 D0's API and rows c1–c7 are replaced by #1466's. Probe P7 is at main 4cb8e094.

Rev 4, plan only: Main's "B3-3d rev 2". It answers what moved here from the B3-4 plan (#1450 rev 2):
- Codex's B1–B4 on #1450 rev 1, and its rebind should;
- Review's round-1 question on the entry rule.

§R4 holds the decisions. They replace D2c, and parts of D2 and D2b, which are marked where they change. Probe P6 is at main 5b00f860.

The one-line change: **the bind moves back into the keeper's in-step admission**, in the segment that reads the attempt, so no mail and no interval stand between them. The transport mapping is taken before the keeper join. One credited mail per attempt, `.joinAnswered`, owns the router's answer, the compensation and the mapping's settlement. A core step (D0) gives SwiftStateTurns mail that a full mailbox can't refuse.

Rev 3a (rev 3 GO with two shoulds, folded: the admission never runs nested in an adapter step, and the admission mail goes out for every inserted entry, §2 D2c; rev 2 NOT GO, Review round 2: where the admission's reads live, §2 D2c; rounds 0 and 1 NOT GO; all answered in §6). Base: main at 1c63cafc (rev 0 read d6fc92e1; #1439 merged since, so the leave flow is the only leave). Rev 1 replaced rev 0's one chain with Shape B′ (§2 D2), after an exit table showed every exit of the chain needs a leave owner that an exit hook can't be (P2 E1). Rev 2 posts the router's answer from the one place every keeper join end passes (P3 K1). **Rev 3 moves the compensation back to a mail step, plainly**: under B3 the state the admission re-reads and the bind writes is the adapter core's model, which a keeper step can read but not write (P4 H4, H5), so the bind and the leave are decided in the admission mail's step. That step is the next adapter entry's first act, so no engine seam and no adapter writer comes between (D2c).
Inputs:
- `2026-12-11-b3-3-flip-and-initial-sync.md` rev 0.4 §2.4 (on #1346's branch), which this plan carries out;
- `2026-12-10-b3-membership-on-the-core.md` rev 4: row f, §3.1 lanes, §3.3 compensation;
- #1428 (host resources) and its 2026-12-13 criteria;
- `2026-12-13-f6d-loops-on-core-timers.md` §4 (a timer is option 2 through the core's timer table);
- the §6 adapter premise inventory (2026-12-13), whose §1b, §4 and §5 Q2, Q3, Q6 and Q9 this plan answers.

## 1. Today

A router join runs as two adapter chains with two Tasks between them (V, P1 F2, F6):

- **The start** (`joinStart`, Flows:517-541): the lane links, then `run` (the commit), then `start`.
  - `start` is a worker `interimAct`, `joinStartAct` (:527). It runs the checks, writes the attempt's record and calls `keeper.makeJoin`, then awaits the handle's intake (`waitForIntake`, :528).
  - `makeJoinStart` (TA:3161) also starts **the completion Task**: it awaits `handle.outcome()` and calls `endJoin`, which begins the end chain (#1428 item 5).
- **The end** (`joinEnd`, Flows:441-505): the lane links again, then:
  - `decide`: `joinEndDecide` and `joinEndAdmit`, plus an entry read when `needsEntryRead`;
  - `transport` (`mapSession`);
  - `bind` (the commit): `joinEndBind`, and the undo acts when the session closed;
  - `finish`.
- **The hand-written compensation** (V, P1 F7). The end chain files `leaveEntry(generation)` from five places that set `leaveGeneration` (TA:3300, :3346, :3373, :3414, :3443) and from three calls (Flows:452, :484, :489).
- **The flip timeout** (V, P1 F6): `startJoinWaiter` arms **a sleeping Task** (`waiter.timeout`, TA:2231) that then begins the `flipTimeout` chain (#1428 item 4). `startJoinWaiter` is reached from the keeper's in-step admission (`admitJoiningSessionInStep` → `admitJoiningSessionIsolated`, TA:2636).
- **Lanes** (V, P1 F1). Both chains take the session lane and the land-wide `.membership` lane in their first links. The engine releases an acquired hold only where an instance ends: all six `flowReleaseAcquired` sites in Flow.swift are exits. The start therefore holds both lanes until the keeper's intake, and the end chain takes them again.

**The void flag already exists, under another name** (V, P1 F3, F4). The keeper's join flow registers the join's caller flag, `callerCancelled`:

```
callerCancellation?.isSet || attemptEnded?()
```

`attemptEnded` is the adapter's `JoinAttemptEnd.isEnded` (KeeperJoinTypes:44, KeeperMachine:3600).

- **Where the engine reads it.** It reads the flag with the commit-aware predicate (Flow.swift:2209-2212): at the begin, before link 0 (:1612), so a void set by then means no intake and no kick; at a parked wake (:1729, :1756), which covers the `takeover` gate; at every pre-commit seam (:2251-2259), which covers `resolve`; and at a worker's act (:3236). It never reads it past the commit (:2211).
- **Who sets it** (P1 F4):
  - the router's disconnect: `markEnded`, LandRouter:423;
  - the budget's expiry: `markEnded` before the keeper join starts (TA:2326), a handle cancel after (TA:2316);
  - the adapter's disconnect: a handle cancel in `disconnectDetach`, TA:1560;
  - a close the transport can't follow with a disconnect: `markJoinAttemptClosed`, TA:2532.
- **What is missing (A).** A teardown setter: the inventory found none for a started join, and a teardown relies on the keeper's drain. First check: row r2 below, red first.

So B3-3d's keeper-side change is small. The flag and its reads are in the join flow since F1/F2. Past the commit, the admission is the adapter's in-step `isLive` check (TA:2639, P1 F5), and it refuses a voided attempt. What is left: the keeper's one answer notice (D2), and on the adapter's side one step that binds or files the compensation, and the two Tasks.

## R5. Rev 5 decisions (Review round 0 on rev 4, Codex MF1–MF11)

### R5.1 One `defer` scope over the whole owed command (Review must)

Rev 4's K1 ("on every return and throw") covered makeJoin's task, not the `mapSession` await before it. Rev 5 makes the owed command one task with one exit:

```swift
// The start's owed command (host, after the commit; rule 6). `credit` came in with the start.
Task { [credit, identity] in
    var answer = JoinAnswer.ended(identity, hold: nil)       // the default: the task ended early
    defer { credit.post(.joinAnswered(answer)) }             // every return, throw and cancel
    guard let hold = await transport.mapSession(s, for: p, connectionGeneration: g) else {
        answer = .refused(identity, .connectionNotLive); return
    }
    answer = .ended(identity, hold: hold)                    // a hold is in hand from here on
    answer = await makeJoin(identity, mappedGeneration: hold.generation, hold: hold)  // K1 inside
}
```

The answer is a value the scope fills as it learns more, and the `defer` posts whatever it holds. `post` never awaits and can't be refused (D0). Exit rows, each naming who answers the router, who removes the attempt's record and who settles the hold:

| Exit | Router | Attempt record | Hold |
|---|---|---|---|
| X1: the start's step fails its final check, so the owed command is never made | the start's refusal, as any refused input today: nothing was committed, so no attempt exists (assumption; row x1) | none was written | none was taken; the credit, never handed on, is dropped unspent and its slot returns (D0 d9) |
| X2: the task is cancelled (`markJoinAttemptClosed` cancels a started attempt's handle, P7 T6) or the adapter is torn down during `mapSession` | `.joinAnswered(.ended(hold: nil))`'s step: `.landClosed` after a teardown, the close's refusal otherwise; the first answer stands (`answerJoinEnd`) | that step (R5.4) | none in hand; a map that completed after the cancel is settled by the next exit |
| X3: `mapSession` answered, and the adapter is torn down or the task cancelled before or inside `makeJoin` | the same step | that step | the hold rides in the answer; the step undoes it. A transport already stopped has dropped its records, so the undo finds none |

The teardown answers waiters, not attempts (P7 T1: `endSessionTicketsForTeardown` fails `joinWaiters` and ends the membership epoch). So the attempt and the hold are always the answer step's to settle, and it can, because the credit keeps the adapter alive until the post lands (D0 rev 1.1: a credit holds its actor strongly while outstanding). Rows x1, x2, x3.

### R5.2 The bound on credits, and what happens at it (Codex MF1)

The credit is reserved at the join's intake, before the start's input is submitted: `reserveMail()` on the adapter. Nil answers the router `queueFull` at once, with no core step and nothing written. The start's input carries the credit:
- refused by its step: dropped unspent, slot returned;
- committed: moved into the owed command (R5.1), which is its one spend site.

The adapter's `mailCreditLimit` is `LandTurnCoreLimits.queueLimit` (1024, P7 T7), the bound the intake already uses for parked inputs. So the credits outstanding, reserved or queued, bound the attempts between the intake and the answer's take; that is the bound MF1 asked for. Codex's S1…S1025 example: the 1025th start is refused `queueFull` at its intake. Row r21.

**Ownership per stage (Codex should):**
- intake → start input → owed command task → `post`;
- each stage hands the credit on and keeps no copy, and no cleanup holds it, so no cleanup can release a credit in flight;
- an unspent drop is possible only before the owed command exists (X1);
- `deinit` reclaims the slot and discharges nothing, and X1 owes nothing.

### R5.3 The keeper's void wake: a standing credit, re-armed before clear (Review should 1, Codex MF3, prior art)

**Option A (chosen):** a D0 standing credit. It reuses the recorded, ordered mail path. Option B, an atomic flag plus an edge wake with no mail, is smaller but:
- isn't recorded, so a replay would have to re-derive the voids;
- adds a second wake path beside `mailboxWakeScheduled`;
- `mailboxWoke` returns during a replay and steps only when `rt.dirty`, so an empty-mailbox wake needs its own step kind.

All four prior-art designs (Tokio Notify, Folly EventCount, futex, Go netpoll) share one shape, and A takes it:
- the pending state is one word, never a queue slot;
- the producer sets, then wakes;
- the consumer clears, then checks;
- wakes coalesce to one outstanding.

**State.** One `Mutex<VoidWake>` on the keeper, `{ pending: Bool, credit: MailCredit<KeeperMail>? }`, shared with the void's setter on the adapter's side.

**Setter (the void flag's writer).** Under the lock: if `!pending`, set `pending = true` and take the credit. After the unlock, `credit?.post(.joinVoided)`. Only the setter that flips `pending` posts, so at most one `.joinVoided` is outstanding.

**Consumers: both.** `handleMail`, and the in-step take `takeFailureMail`, which takes mail with no `handleMail` (P7 T3). On taking `.joinVoided`, each does, in this order:
1. Re-arm, under the lock: `if credit == nil { credit = reserveMail() }`. The re-arm reserves while `pending` is still set, so there is no window with the bit clear and no credit. A nil re-arm is a precondition failure: the keeper's limit counts this credit as its own unit (below), and the void mail it replaces has just left the ring.
2. Clear `pending`, under the same lock.
3. Then scan the caller flags. A void set after step 2 flips `pending`, takes the re-armed credit and posts, so the next step scans again.

During a replay the recorded `.joinVoided` comes from the record, and the standing credit was never spent (no physical void). So `credit != nil` and step 1 does nothing (D0 rev 1.1 f: replayed work's posts are stored, not stepped).

**The keeper's limit:** `mailCreditLimit: 2`. One unit is the standing void credit; one is the first-failure credit (below). Each holder holds at most one at a time, so a re-arm never finds the limit taken.

**The first failure (MF3's second half).** `.landFailure` is noted at once (`notedFailure.note`). `.landFailureSubmitted` queues an input (P7 T3). Only the first kind can't wait, so:
- The first-failure credit is claimed atomically by the first reporter of either kind (a `Mutex<MailCredit?>` taken once). It always posts `.landFailure`, the immediate kind, carrying that failure.
- A submit that wins the claim still also queues its input as today. The `.landFailure` it posted makes the final flow check see the failure.
- Later reporters post ordinary mail. A refused one is harmless, because the first already fails the land.
- `LandKeeper:400–402`'s comment is rewritten to this argument.

**Rows** (holds, not timing; each also asserts at most one `.joinVoided` outstanding):
- v1: a second void after the in-step take's scan passed X;
- v2: the same through `handleMail`;
- v3: a void between the clear and the scan: the scan sees it, with at most one extra wake;
- v4: a void after the scan, before the re-arm. The order forbids that interval; mutant M-V1, clear before re-arm, loses that void;
- v5: the keeper's 8 ordinary slots full: the void still lands;
- v6: a tickless land with no other input: the void's mail alone yields a scanning step;
- v7: mixed failure kinds at saturation: a submit claims the credit, then the ring fills, then a note is refused; the final flow check still fails the commit.

Mutants:
- M-V1: clear before re-arm. v4 goes red.
- M-V2: only `handleMail` re-arms. v1 goes red: the in-step take leaves `pending` set, and the next void posts nothing.
- M-V3: the claimed credit posts the submitted kind. v7 goes red.

Rev 4's c6, c7, M-D0b and the "one ordinary wake" text of §R4 D0 are replaced by this section.

### R5.4 `.joinAnswered`: one decision, made before any act (Codex MF7, Review should 3)

Rev 4 split the step: the machine answered, removed and armed first, and the flush checked identity after. Rev 5 makes one decision value and drives both halves from it:
1. The mail's step records the answer in the model and emits `.decideJoinAnswer(identity)`. It does nothing else.
2. That output's flush is synchronous host code in the same segment. It reads the actor state:
   - `joinAttempts[s]` and whether it is this attempt (session and attempt number);
   - `.admitted(g)`, the session's ticket, `closed` and `left`;
   - the waiter's recorded outcome;
   - the teardown epoch.

   From these it builds `JoinAnswerDecision { mode, ownsSessionRecords, routerAnswer, leave: (P, g)?, hold: .commit | .undo, armsFlip }`.
3. The flush sends `.joinAnswerDecided(decision)` into its own idle core, as the lag pass queries its own core from a flush (P7 T8). The machine's part answers the router, removes the model's attempt and arms the flip timer only as the decision says.
4. The same flush then does the actor-state part from the same value.

So no act reads the state twice: the machine never arms a timer for a retired S1 (MF7's interleaving, row r16b).

**On an identity mismatch (Review should 3)** the decision owns no session record (`ownsSessionRecords = false`), but the mail's own obligations still run, keyed by the mail's identity:
- the router's answer for its attempt;
- its hold's undo;
- for an inserted, unadmitted entry, `leaveEntry(P, g)` by generation.

A newer attempt on the same session can start while one is pending only after the old record left, so the row builds that: row r16c, the old attempt's answer after a newer attempt on the same session. Expect the old entry's one OnLeave and its hold undone, with the newer record untouched.

### R5.5 The modes, rewritten (Codex MF5, MF8–MF11; replaces §R4 D2e's table)

**Two parts on every answer:**
- **Attempt finalization (MF10)** runs on every answer that owns the session's records, inserted or not:
  - remove `joinAttempts[s]`;
  - reconcile `memberJoinAttempts[s]`;
  - `releasePlayerSlotIfUnused(record.requestedPlayer)`.

  A no-insert refusal after a takeover kept P's slot now releases it.
- **Insert compensation** runs only when the keeper inserted `g`. Its one rule is **a generation leave wherever this answer can't prove another owner** (MF9, MF11, Codex's closing note on rev 3). `leaveEntry(P, g)` is a no-op on an entry already removed, so it is filed in every non-bound mode.

**Order of the tests:** closed outranks bound (MF8), and failure outranks both (MF5).

| Mode | When (the decision's reads) | Undo in the step | Owed after |
|---|---|---|---|
| failed | the keeper's answer is a failure after an admission (`.admitted(g)` in the record while makeJoin threw; KeeperJoinFlow checks the failure mail after OnJoin, MF5) | the existing admission undo (P7 T9's "Undoes an admission whose join then failed") | `leaveEntry(P, g)`, the hold's undo; the router gets the failure |
| terminal | inserted and `closed` (admitted or not; MF8 adds the admitted case: a close outside the lanes sets only `closed`, P7 T6) | admitted: the joined-session end a disconnect runs, as the binding's owner; not admitted: today's `joinEndUndoClosed`. Both apply their lag end to the machine (E0), not `lagQuery` | `leaveEntry(P, g)`, then the last-session clear as the leave's completion input, the hold's undo |
| detached (MF9) | inserted, not admitted, `left` and not `closed` (a disconnect found no joined player) | none: the disconnect cleaned the connection | `leaveEntry(P, g)`, the hold's undo |
| retired | admitted, and the binding no longer this admission's ticket (kick, supersede, teardown, failure) | none | `leaveEntry(P, g)` by cause: idempotent after a kick or supersede, the only leave after a teardown or failure (MF11, P7 T1: no disconnect follows a teardown); the hold's undo, never its commit |
| retryable | inserted, not admitted, open | the attempt's finalization only; client and auth stay | `leaveEntry(P, g)`, the hold's undo |
| bound | admitted, this ticket, not closed, no failure | none | `commitMapping`; the completes-in-turn sync request |
| not inserted | the keeper refused before an insert | the attempt's finalization | the hold's undo |

**Supersede's queued close with the old mapping (MF11):** that close removes by `(session, owner)` (B3-4 D2), so an undo or close of an old hold never removes a newer owner's record.

**The slot's exclusion (Codex should, P7 T5):** `endingAttemptOf` is keyed by session. Rev 5 keys it by attempt identity, `(session, attempt number)`, so a newer attempt on the same session keeps its slot protection.

**Rows:**
- r15b, failed after admission: the land fails between the admission and OnJoin's end. Expect the router failed, one OnLeave for `g` and the hold undone.
- r17c, admitted then closed outside the lanes, no disconnect: the terminal mode. Expect the session ended, one OnLeave and the player cleared.
- r17d, detached: a disconnect before the admission, the insert wins. Expect one OnLeave, the hold undone and no second connection cleanup.
- r17e, no-insert refusal after a takeover: CanJoin denies S after S retired the incumbent. Expect P's slot released and the member mark gone.
- r16d, retired by teardown: one OnLeave for `g` and zero holds.

Mutants:
- M-R5a: bound tested before closed. r17c goes red.
- M-R5b: no leave in the retired mode. r16d goes red.
- M-R5c: finalization only on inserts. r17e goes red.

### R5.6 The rebind's write order and the initial ticket (Codex MF4)

D2d's in-admission writes now run in this order:
1. **Capture** the previous binding before any write: its player, its lag record and its ticket.
2. **End the old player's lag** on the adapter's machine. This is a query into the idle core (E0). It runs before the new binding can emit anything.
3. **Issue one final ticket** `T`, used for the joining record, the waiter and `transportRegistered`. A renewal happens once, here, not after.
4. Then `registerPlayer(Q)`, the joining record and the bind writes.

"The initial ticket" in D2d step 1 meant the live started record: the admission's guard is `joinAttempts[s].state == .started && isLive` (P7 T9). A new session gets its ticket at the admission, not before. Rev 5 states the check that way.

The keeper-originated lag query can take adapter mail and drain products before it returns (Codex should). So any later write that depends on an identity captured in step 1 re-validates it after step 2.

Row r12 is extended. Expect:
- the final ticket is the same in the record, the waiter and the registration;
- `transportRegistered` holds;
- the flip fires;
- P's lag is gone;
- Q's immediate send is delivered.

Mutant M-R6, registerPlayer before the capture, sends r12 red: P's lag stays on S.

### R5.7 The mapping's routing before CanJoin (Codex MF6)

B3-4 (#1459, merged at 4cb8e094) already keeps a pending hold out of routing: `mapSession` records a hold that isn't in `playerSessions`, and `commitMapping` activates it. The mapping API belongs to the transport actor (P7 T2), so a keeper step can't activate the hold synchronously in the admission. Activation stays `.joinAnswered`'s owed `commitMapping`.

Between the admission and that commit, the adapter's own sends reach the session: its group expansion uses adapter membership, which the admission wrote (TA:3489–3491, Codex MF6 reading). The transport's player-targeted send skips the session until the commit. Rev 4's "player-targeted frames reach the session before the commit lands" was wrong for the transport path, and rev 5 withdraws it.

Rows:
- r22: CanJoin delayed and then denied, with a transport player send to P during it. Expect no frame on S.
- r22b: after the admission and before the commit, an adapter event for P. Expect it on S.

### R5.8 E0's rule covers the flush; r20 counts dispatches (Review should 2, Codex should)

E0's second half is restated: **no adapter step, or its flush, makes a synchronous keeper-core dispatch.** `refuseNestedQuery` enters keeper-owned code but dispatches no keeper-core step (P6 E5), so it is not a dispatch.

r20's counter counts keeper-core dispatches over the whole segment, flush included. It is extended to hit the refusal branch, and to cover the mail-triggered flushes of R5.4 and R5.5.

The post-leave clear (`recordSyncStreamClear` → `submitSyncStream`) stays outside any adapter step and its flush.

### R5.9 The credit type (Review should 4)

D0 shipped the class with a trap on a second post: #1466, the signatures Main approved. A `~Copyable` credit would need a noncopyable capture in the owed command's escaping `Task` closure. The class answers the question that capture would have raised, so rev 5 runs no probe for it. d8, the double-post trap, runs on the cloud.

### R5.11 Working with or without the entry notices (PR C plan 1.2, #1468, D7(a))

#1468 D7(a) removes the keeper's entry notices: `KeeperEntryNotices`, `entryRead`, `installEntryNoticeSink`, `bindEntryNoticeSink`, the adapter's entry-notice `Mail`, the marks and `entriesClearedForGood`. Whichever of the two plans lands second carries the change. Rev 5 is written to hold either way:
- **Rows that fill the adapter's mailbox** (r14, r15, r14b) no longer fill it with entry notices. They fill it with a test-only adapter mail kind, posted through `postForTesting` (SwiftStateTurns' existing hook): one ordinary post per slot, with no keeper step held. If D7 lands first, that kind is the adapter's only ordinary mail in these rows. If it lands second, entry notices still exist, but no row depends on them.
- **E0's synchronous-call census** (§R4 E0, P5 N4) cites `installEntryNoticeSink` as a sink stored at setup that enters no keeper core. Under D7 that call is gone, and the census loses a row without changing its conclusion. E0's rule rests on E1–E8 (no keeper in the adapter's machine; effects after the step; the two stepping calls are worker acts), none of which uses the sink. r20 counts dispatches, not call sites, so it holds under both.
- §R4 D0's "the entry notices: overflow → generation bump → re-read" describes today's code. It is history, and no rev 5 decision rests on it.

### R5.10 The budget boundary (Codex should)

A credited answer past the adapter's per-entry budget steps at a later entry (D0 §3.3). A disconnect's entry can run before it, and R5.4's decision then reads `left` (detached) or the ended ticket (retired); nothing assumes adjacency. Row r14b fills the adapter's mailbox to its budget, posts the answer, then a disconnect. Expect the detached or retired mode and one OnLeave.

The adapter's core has no mail replay, so the mixed replay row Codex asked for is D0's d5 (#1466) at the core.

## R4. Rev 4 decisions (Codex B1–B4 on #1450 rev 1, Review's entry rule)

### E0. The entry rule: one direction, keeper → adapter (Review round 1, the M7 question)

Review asked to name the rule: (a) a keeper step never enters the adapter's core, or (b) it may enter an idle one. **(b), as a lock order: a keeper step may enter the adapter's core (send, query, read) when that core is idle; an adapter step never enters the keeper's core synchronously.** Today's code already relies on (b), and P6 shows the other direction is absent:
- The in-turn sync's commit queries the adapter's core from the keeper's step (`lagQuery("applySyncLag", .lagCommit)`, TA:4977, P6 E7), and so do the supersede's and the rebind's lag ends (TA:2509, :3478). (a) would make each of these a violation.
- The adapter's machine holds no keeper (P6 E1: zero references outside comments). Its effects run after the step, off the actor (`perform` is `@concurrent … async`, E2). Its one synchronous output is the lag pass, which queries its own core and reads `keeper.hasPeriodicSync`, a nonisolated property (E2, E3).
- Every synchronous keeper call in the adapter (E3), classified:
  - `syncTurnTicket` and `syncTurnNow` step the keeper, but only from a flow worker's act (`AdapterAccess`, Flows:45, :50; E4). A worker's act is outside the adapter's steps.
  - `refuseNestedQuery`, the guard's own refusal, notes the failure and closes the gate (E5); it enters no keeper core.
  - `submitSyncStream` steps the keeper core (`sendNoted`, E8). Its outside-a-turn caller is `clearPlayerStateIfLastSession` (TA:1528), reached from the disconnect chain's acts and `joinEndClearPlayer`, both worker acts. **So rev 4 keeps that clear out of any adapter step** (§R4 D2e).
  - `makeJoin` (a `Task`), `notePendingFailure` (a post) and `installEntryNoticeSink`: P5 N1–N4.
- With the keeper and the adapter on one executor, a keeper step runs only when no adapter step is on the stack (P5). The guard refuses a query only inside the adapter's own step or read (E6), so a keeper step's entry always finds the adapter idle.

**Consequences.**
- H5 ("a `send` from a keeper step steps the adapter core at once") describes a permitted entry, not a nesting. Rev 3's D2c read it as "a keeper step can't write the adapter's state"; rev 4 withdraws that premise.
- The supersede's lag end stays a query from the keeper's step. B3-4 rev 1's `.sessionLagEnded` mail isn't needed.
- Inside an adapter step, a lag end is applied to the machine directly (`.lagEnd` on the step's own model), never through `lagQuery`.
- Each adapter-side function that may run in an adapter step gets a debug assert that it makes no keeper-core call. Row r20 pins the rule; mutant M-E0.

### D0. A core step first: credited mail (Codex B1)

**The gap** (P6 M1; mailbox inventory, 2026-12-13).
- A post to a full mailbox is refused: `post` returns `false`, and the first pending mail wins.
- The adapter's mailbox holds 1024. The keeper's holds 8, the `TurnCore` default.
- No reserved path exists. Today's kinds survive a refusal only because each is a cache (the entry notices: overflow → generation bump → re-read) or a failure that "first wins" (`.landFailure`, LandKeeper:401).
- An obligation (an answer owed to a caller, a compensation owed for an insert) fits neither.

**Change, in SwiftStateTurns, its own PR before B3-3d's code** (Akka's system messages: control mail that a full mailbox can't refuse, bounded by construction):
- **Credits.** `TurnMailbox.reserve() -> MailCredit` grants one post that can't be refused, and `post(_:spending:)` spends it.
  - A spent credit's mail goes into the same ring, with the same sequence numbering. So the FIFO order with ordinary mail, `takeMail`'s watermark and budget, and the record/replay keys (`MailRecordKey`) are unchanged.
  - The ring's storage is `capacity` plus the credits outstanding. An ordinary post is refused when the ordinary mail held reaches `capacity`, as today.
- **Bounded by its owner.** A credit is granted only to an owner with a bound of its own (below). An unspent credit is returned when its owner ends (the credit's `release()`, and its `deinit` as the backstop).
- **A refused credited post is a programming error.** That covers a post on a spent or released credit: `preconditionFailure` with the kind's name, never `_ =`.

**Owners in this plan:**
- **The adapter: one credit per join attempt,** granted in the start's commit and carried in its owed command to makeJoin's task, which spends it on `.joinAnswered`. Live attempts are bounded by the intake (`queueFull`, D2b), so credited adapter mail is at most one per live attempt. Rev 4 has no admission mail (D2d), so one credit, not two.
- **The keeper: one credit for its first failure.**
  - `notePendingFailure` and `submitLandFailure` spend it on the first failure (set-once, as `KeeperNotedFailure`). Later failures post ordinary mail; losing one is harmless as today, because the first already fails the land.
  - **The void wake is coalesced:** a lock-guarded bit, set by the void's setter. The setter posts one ordinary wake only when the bit goes from clear to set, and the wake's taker clears the bit. So at most one wake is outstanding, and wakes can't crowd `.landFailure` out of the keeper's 8 slots. `LandKeeper:400–402`'s comment ("every mail is a land failure") is rewritten to this argument.

**Rows (core, red first):** c1 `creditedPostIntoAFullMailboxLands`; c2 `creditedMailKeepsFIFOWithOrdinaryMail`; c3 `creditedMailReplaysAtItsKey`; c4 `releasedCreditFreesItsSlot`; c5 `postOnASpentCreditTraps` (an exit test, so it goes to the cloud); c6 `voidWakesCoalesceToOne`; c7 `fullKeeperMailboxStillTakesTheFirstFailure`.

**Mutants:** M-D0a, an ordinary refusal check applied to credited mail: c1 goes red. M-D0b, the wake bit not cleared at the take: c6 goes red (a second void doesn't wake).

### D2d. The bind in the admission's own segment; the mapping before the keeper join (Codex B3, B4)

**Why rev 3's mail step goes (B3).** Rev 3 bound in the admission mail's step and assumed that only the void flag could change in between. Codex B3 shows a second keeper step can run in that interval. For example, a takeover kicks A and ends its ticket through `retireSessionIsolated`, with no adapter entry between, so no mail is taken. Rev 3 also gave the attempt and the ticket two homes, the model and actor state.

**Rev 4: one home each, in the admission's segment.**
- In B3-3d, the attempt record (`joinAttempts`, with `.admitted(g)`), the session ticket, the joining record and membership all stay adapter actor state.
  - The start's commit writes the model's part: the router's attempt number, the void flag's reference and `joinDeadline`, as rev 3 had it.
  - Its output's flush writes `joinAttempts[s]` (state `.started`), in the commit's segment and before the owed command's first await. So the admission never finds the model's attempt without the actor's (an assumption; rows r1 and r16 run through it). Their move into the adapter core's model is B3's later slice; under E0 that slice sends the admission into the idle adapter core from the keeper's step, so it stays one segment.
- The keeper's in-step admission (`admitJoiningSessionInStep`, through `assumeIsolated`, today's place) runs, in one segment:
  1. the admission's read and checks: a live started attempt, `isLive` (the void flag), the ticket (TA:2671);
  2. B3-4's ledger read for the mapped generation (D1, B6);
  3. today's admission writes: `.admitted(g)`, the joining record, `registerPlayer(.entry(g))`, the ticket, the supersede with its clears;
  4. today's join-end bind writes: `registerClient`, `connectionGenerations`, `transportRegistered`, a rebind's ticket renewal and lag end.

  A refusal at step 1 or 2 writes nothing and answers `.notAdmitted`.
- **The writers that can run between the admission and `.joinAnswered`'s step** (B3's list): a second keeper step's kick or supersede (`retireSessionIsolated`, `supersedeSessions`), the disconnect chain, the flip timeout and the teardown. Each finds a committed binding and ends it as it ends any joined session. No compensation is left in flight for them to race.
- **The rebind's lag end** (Codex's rebind should) is a query into the idle adapter core from the keeper's step (E0): synchronous, so no deferred post and no spent mail budget. Row r12.

**The mapping (B4).** The start's commit owes one command, made by the host after the commit (rule 6):
1. `mapSession` on the transport, for the accepted generation. It returns B3-4's hold token and the mapped generation.
2. Then `makeJoin`, with the mapped generation (the admission's ledger read names it, B6) and the token.

A nil map (the connection isn't live) skips the keeper join and spends the credit on `.joinAnswered(refused: .connectionNotLive)`.
- **Who settles the token:** `.joinAnswered`'s step, on every end (D2b's table). The token rides in the mail. `commitMapping` if the admission bound, the undo otherwise, as an owed command after the step. A `false` commit means a removal site dropped the record, and the binding's owner is the disconnect (B3-4 D1).
- **When the router gets success:** in `.joinAnswered`'s step, after the admission bound. The mapping already exists then (the hold), so player-targeted frames reach the session before the commit lands.
- **Pre-insert refusals and cancellations** (B4's "if acquired before"): every keeper-join end passes makeJoin's task (D2b, K1), so every token reaches a `.joinAnswered` that settles it. Row r18 counts zero holds after each end.

### D2e. `.joinAnswered`'s step: three compensation modes (Codex B2)

The mail carries the attempt's identity (session, attempt number), the keeper's outcome (inserted generation, if any; admitted or not), the mapping token and the deadline.
- The machine's part answers the router through the attempt's mailbox (B3-3c), removes the model's attempt record, and arms the flip timer when the outcome admitted (D3).
- An output's flush does the actor-state part: synchronous host code in the same segment, as the lag pass is (E2). It first checks the identity: `joinAttempts[s]` is this attempt. If not, it touches no record of the session, because a newer admission owns it (B2's guard).

Then exactly one mode:

| Mode | When (re-read in the step) | Undo in the step | Owed after the step |
|---|---|---|---|
| bound | admitted, and the binding is still this admission's ticket | none | `commitMapping`; a completes-in-turn sync request |
| retired | admitted, then ended by a kick, supersede, disconnect or teardown before this step | none: its ender cleaned up | the mapping's undo or commit (a no-op after the cleanup); the waiter's recorded outcome is the answer |
| retryable | inserted, not admitted, connection open (void, budget, ticket, ledger refusal at step 1 or 2) | nothing was written (D2d), so only `memberJoinAttempts[s]` and the slot (`releasePlayerSlotIfUnused`); client and auth stay | `leaveEntry(P, g)` by generation; the mapping's undo |
| terminal | inserted, not admitted, `joinAttempts[s].closed` (a close outside the lanes, TA:3463) | today's `joinEndUndoClosed` with its lag end applied to the machine (E0), not `lagQuery` (TA:1511) | `leaveEntry(P, g)`, then the player's last-session clear (`joinEndClearPlayer`) as the leave's completion input; the mapping's undo |

- Not inserted: no undo and no leave; the mapping's undo; the router refused.
- **The post-leave clear** reaches `submitSyncStream`, a keeper-core entry (E8). It runs where it runs today: in host code after the leave, never inside an adapter step (E0).
- A leave by generation is a no-op on an entry its ender already removed, so the retired mode owes none (Codex's closing note).

**Rows (red first):**
- r14 `fullAdapterMailboxStillAnswersTheRouter` (B1): fill the adapter's mailbox (rev 5: with a test-only mail kind, §R5.11), then end a join. Expect `.joinAnswered` taken, the router answered once and the attempt's record removed.
- r15 `refusedAdmissionOnAFullMailboxStillLeaves` (B1, Codex's "refused admission after an insert"): the same full mailbox, an insert voided before its admission. Expect one OnLeave.
- r16 `secondKeeperTakeoverRetiresTheFirstBeforeItsAnswer` (B3): P joins on s1. Hold makeJoin's task before its post; P's join on s2 takes over (kicks s1). Release. Expect s1's step in the retired mode: no bind, no second leave, s2's binding untouched, one answer each.
- r17 `closedDuringAdmissionRunsTheTerminalUndo` (B2): close outside the lanes between the insert and the admission. Expect:
  - session state ended and membership invalidated;
  - the lag record gone, applied in the step: zero nested-entry refusals;
  - one OnLeave, then the player's sync state cleared.
- r17b `voidedOnAnOpenConnectionKeepsTheClient` (B2, retryable): the client and auth stay, `memberJoinAttempts[s]` is gone, and the client can join again on the same connection.
- r18 `everyEndSettlesTheMappingHold` (B4): for each row of D2b's table, zero holds and zero committed marks for an unbound pair afterwards (B3-4's records).
- r19 `mapRefusedSkipsTheKeeperJoin` (B4): the connection ends before `mapSession`. Expect no keeper join and the router refused with `connectionNotLive`.
- r12 (replaces rev 3's r12) `rebindInTheAdmissionDropsNoEventOfTheNewPlayer` (Codex's rebind should): the old player has pending lag state, and an immediate send for the new player in the same keeper turn. Expect it delivered.
- r20 `noAdapterStepEntersTheKeeperCore` (E0): a debug counter of keeper-core entries made while the adapter core steps, over r1–r19. Expect zero.

**Mutants:**
- M-D2d-a: the bind back in a mail step. r16 goes red (the takeover's kick races the bind).
- M-D2d-b: makeJoin before `mapSession`. r19 goes red (a keeper join for a dead connection).
- M-D2e-a: the retryable mode via `abandonJoining` alone. r17b goes red (`memberJoinAttempts` left), and r17 too (no session end).
- M-D2e-b: no identity check. r16 goes red (s2's record torn down).
- M-D2e-c: the terminal mode's lag end through `lagQuery`. r17 goes red (a nested refusal ends the land).
- M-E0: a `lagQuery` from inside `.joinAnswered`'s step. r20 goes red.

## 2. Decisions

### D1. The chain takes only the session lane (joins leave the land lane)

**Change.** The join's chain takes the session lane only. It doesn't take `.membership`. Under B′ (D2) the start chain holds it from its begin to its commit; the answer's step takes no lane (D2's row r10 says what the lane still orders).

**Why the land lane can go.** A single chain holds every hold it took until it ends (P1 F1). With today's lane links, the land-wide lane would then stay held across the keeper's CanJoin resolvers: head-of-line blocking for every other session's disconnect, join and registration in the land. That is exactly what the B3 plan removes (§3.1: "Only per-session order is needed", P1 F1). The land lane's own doc names it an interim that joins leave "at B3-2" (AdapterMachine.swift:194). They didn't, and B3-3d is where they do.

**What still orders.** What the land lane ordered across sessions is #234's start order and registrations against other sessions' joins (AdapterMachine.swift:190-193). The B3 plan rev 4 moved that to the router's attempt number (row b), which also fences the keeper's intake takeover.

**First check (A).** The attempt-number fence refuses an older attempt's intake after a newer one's, on one session (r6) and across sessions for one player (r6b, Review's should: the land lane serialized exactly that case, with #234's start order and the takeover). Check both before the first code, red if the fence is missing.

### D2. Shape B′: the keeper join as the start's owed command, its answer as one re-reading step

**The shapes compared** (rev 0's D2, Shape B, and B′, Review's (c)):

| | D2 (rev 0): one chain, `keeperJoin` a request | B: owed command, answer mail begins a second chain | **B′: owed command, answer handled in one step** |
|---|---|---|---|
| the keeper join | a request's worker (an effect from a request) | an owed command after the start's commit | the same as B |
| the answer | the request's result, then `compensate`, a link | mail, which begins `compensate` → `bind` on the session lane | the admission mail's step, the adapter's next entry's first act, re-reads and binds or owes the leave (rev 3); a mail from makeJoin's task answers the router |
| engine seams between the insert and the compensation | the result step's seam checks (below) | the second chain's begin and lane wait | **none**: a mail is taken at the entry, before any input (P2 E5), and its handler is host code |
| #1428's criterion | broken (an exception needed) | kept | kept |
| adapter Tasks | none (the engine's worker) | none | none |

**D2's exit table** (Review's (a)). The exits between `keeperJoin`'s result and `compensate`'s apply, at 1c63cafc:

| Exit | Reachable? | Owner of the leave |
|---|---|---|
| the late result (abandon at the deadline, then the insert) | yes | `handleLateResult`, which gets the result's input (P2 E4): planned, r4 |
| a supersede by the membership epoch (the teardown) | yes: the chain's `.generation { membershipEpoch }`, ended by `.membershipTeardown` (P2 E3) | none in the chain: an exit hook gets the model by value and the label, not the result, and returns an answer (P2 E1), so it can't file. The teardown runs only at the land's teardown (P2 E3), so the entry ends with the land (A: r2) |
| a supersede by a newer attempt | no: the adapter's chains declare no supersede scope (P2 E8); a newer item queues on the session lane | n/a |
| the void flag as a caller flag | no: the adapter registers none (`flowCallerFlag` is `false`, P2 E2), and membership items ignore the caller's cancel (P2 E7) | n/a, as long as D2 reads the void in `compensate` instead of registering it |
| drain | no: the adapter never drains (P2 E2) | n/a |
| failure, or the adapter's end | yes | none in the chain (P2 E1); the land ends with it (A, as the teardown) |

So D2 has two exits with no owner in the chain, covered today only by "the land ends anyway", and every later seam the engine grows would add one. The saga fix (Review's (b)): the request's result carries its compensation and the machine files it on every exit after the result. That needs an engine change, since exits can't see the value (P2 E1). **B′ needs neither**: there is no seam to cover.

**B′ in detail:**
- **The start** (session lane only, D1): `lane` → `run`, the commit, which records the attempt in the model (its number, the void flag clear, `joinDeadline`, see D3) and owes the keeper join. The host makes the call after the commit (rule 6): `keeper.makeJoin(..., attemptEnded:)` with the void flag. It is synchronous and returns a handle whose Task is the keeper's (P1 F3). The start awaits nothing and holds nothing past its commit, so `waitForIntake` goes. Same-session and cross-session order then rests on the attempt fence (D1, r6, r6b), not on a held lane.
- **The answer** (rev 3; **superseded by §R4 D2d–D2e in rev 4**: no admission mail, the bind in the admission's segment, one credited `.joinAnswered`). Rev 3's text: two mails, with different jobs. (1) **The admission mail**, posted in the keeper's commit step from the call that is `admitJoiningSessionInStep` today, as the B3 plan's row d already routes it (P4 H6). It is posted for **every inserted entry**, whether the read answered `.admitted` or `.notAdmitted`; a `.notAdmitted` mail is the one that owes the leave, so an entry the read refused still gets its compensation (mutant below). The in-step call itself only reads: it answers the keeper `.admitted` or `.notAdmitted` from a read of the adapter's model (P4 H4) and the void flag (H3). The mail's step, the adapter's next entry's first act, re-reads the attempt, the void flag, the session's ticket and the generation, and either binds (B3-4's writes, in an adapter step as the B3 plan has them, H7) or owes `leaveEntry(P, generation)`. (2) **The answer mail** `.joinAnswered(attempt, outcome)`, posted (no await) from the one place every end of the keeper join passes: makeJoin's task, beside its `defer { intake.fire() }` (P3 K1). Its step answers the router through the attempt's mailbox (B3-3c) and removes the attempt's record. It never binds.
- **The answer's step** (rev 3; **rev 4: §R4 D2e's three modes**) (the mail, taken before any input, P2 E5). In one segment it re-reads the attempt and answers the router: joined if the admission mail's step bound it, refused otherwise. It removes the attempt's record. An inserted entry that wasn't bound was already compensated by the admission mail's step, which the mailbox delivers first (it was posted in the keeper's commit step, before makeJoin's task posted the answer; A: the mailbox is FIFO, first check r1), so this step files nothing; the one leave helper is the admission mail's. This is CLAUDE.md's reentrancy rule as written: the result comes back as a turn input whose handler re-reads the current state.
- **The late paths.** None: no request, so no abandon and no late result. The budget's expiry voids the attempt (`markEnded` and a wake, D2b) and leaves the router's answer to the answer's step. A keeper join that inserts anyway meets the void flag in its admission mail's step, which owes the leave (r4).
- **The leave** runs as the keeper's leave flow, the only leave since #1439. The rows count OnLeave applications.
- **Removed:** the end chain, `joinStartAct`, the completion Task, `pendingJoinStarts`/`pendingJoinEnds`, `endJoin`, `joinEndDecide`/`joinEndAdmit` and their `needsEntryRead` (#1333 removes the fallback first). This plan's `compensate` link goes too: the compensation is the answer step's own branch.
- **ActFreeze.** The count falls from 17 by the start's act and the end chain's acts: :445, :449, :487, :491, :498, :527, :548. It's an estimate (Review's nit); the PR's diff gives the count.

**What the session lane still orders** (Review's (c) row). Neither the admission nor the answer's step takes a lane, so a disconnect chain on the session may own the lane, or be parked, when the keeper's commit step admits. The disconnect's control step ends the session's ticket first. The admission reads the ended ticket and answers `.notAdmitted`; its mail's step binds nothing and owes the leave by generation. The disconnect's own leave names no entry, because none existed when it read. Row r10 holds that interleaving and expects exactly one OnLeave (A: whether the disconnect's player-keyed leave also removes the new entry is the row's question, red first; if it does, the disconnect's leave reads the entry by generation in its step).

### D2b. The keeper-side exit table (rev 2, Review round 1)

Every way a keeper join that the adapter started ends, whether it reaches the admission, and whether it posts `.joinAnswered` (P3):

| End of the keeper join | Admission runs? | `.joinAnswered` posted? | Owner of the router's answer, the record's removal, the leave |
|---|---|---|---|
| admitted: committed, OnJoin queued | yes, in the commit's step | yes: the reply returns through makeJoin's task (K1, K2) | the admission mail's step binds; the answer's step answers and removes |
| inserted, then voided before the admission (`.notAdmitted`) | yes | yes | the admission mail's step owes the leave; the answer's step answers refused and removes |
| refused at a validate (CanJoin, slot, identity, `sessionLeft`, drain) | no (nothing inserted) | yes: the host's reply (K4) returns through the task | the answer's step |
| voided at the begin, a wake or a pre-commit seam (`.cancelled`) | no | yes: the flow error throws through the task (K2 :200) | the answer's step |
| superseded at intake, or the land's drain | no | yes, as above | the answer's step |
| the land's failure | no | yes: the engine replies `landFailed` directly (K3), and the task throws | the answer's step; the entry, if any, ends with the land |
| `endCore` with the join parked (the `takeover` gate) | no | yes: the parked call gets `closed` and the task throws (K2 :191) | the answer's step |
| refused before intake (`queueFull`, `withdrawn`) | no | yes: the task throws (K2 :195) | the answer's step |

All ends pass makeJoin's task (K1: "on every return and throw"). That is why the post goes there and not into a host reply step: a failure and the core's end reply directly (K3), so a step-placed notice would miss them. With the post at the task, rev 1's gap closes. Today a missing answer leaves the router's attempt waiting and the `joinAttempts` record behind, because `answerJoinBudget` returns `.cancelled` and trusts the handler to answer (K6). Under B′ that handler is the answer's step, and every end reaches it.

The task is the keeper's own and was already there; it isn't an adapter resource (#1428). Its post replaces the adapter's completion Task (D3).

**The handle** (Review's should): switch the two cancel setters, the disconnect at TA:1560 and the budget at TA:2316 (with :2532's close), to `JoinAttemptEnd.markEnded()`, so the attempt's model record holds no handle. The flag alone wakes nothing, though: today the cancel's wake is a Task that sends `.joinCallerCancelled` (K5), and a join parked on a tick has no other wake (K6's comment). So the void's setter also posts a keeper mail that wakes the parked join, with no Task: the keeper's `post`, as its `landFailure` mail does. The wake decides nothing; the flag, set first, decides (A: the keeper's mail enum gains the wake; first check r12).

### D2c. Where the admission's reads live, and who writes them (rev 3, Review round 2; **superseded in rev 4** by §R4 E0 and D2d)

Rev 4 note: this section's premise, that a keeper step can't write the adapter's state (H5), is withdrawn by E0. Its mixed homes are what Codex B3 found inconsistent. D2d gives each value one home, adapter actor state in B3-3d, and binds in the admission's own segment. The text below stands as rev 3's record.

Review's question: the admission re-reads the attempt, the void flag, the session's ticket and the generation in the keeper's step. Can it, once the start's commit records the attempt in the adapter core's model? **No, not for the writes. The compensation goes back to a mail step.** That step is the admission mail's (B3 plan row d, P4 H6): the adapter's next entry takes it before any input (P2 E5).

| Read or write | Today (P4) | Under B3 and B3-3d | In the keeper's step |
|---|---|---|---|
| the attempt record (live, state) | actor state `joinAttempts`, read and written through `assumeIsolated` (H1) | the adapter core's model, written by the start's commit (an adapter step) | read only (`core.read`, legal between the adapter core's steps, H4) |
| the session's ticket | actor state `sessionTickets`, ended in the disconnect's actor code (H2) | the model, ended in the disconnect's control step (B3 plan) | read only (H4) |
| the void flag | `JoinAttemptEnd`, a lock-guarded reference set by the router and the adapter (H3) | the same: its writers are the router's disconnect, the budget and the adapter's disconnect, none of them an adapter step | read (the lock) |
| the entry generation | the keeper's own value, passed in the call | the same | the argument |
| B3-4's bind (membership, tickets, the joining record) | written in the admission through `assumeIsolated` (H1) | an adapter step's apply (H7) | **can't**: a write needs an adapter step, and a `send` from a keeper step steps the adapter core at once (H5), nesting one core's step in another's |

So the decision splits. The in-step call reads, so it answers the keeper `.admitted` or `.notAdmitted`; OnJoin and the in-turn firstSync stand on that answer as they do today. The admission mail's step re-reads and is authoritative: it binds or owes the leave.

**Why no seam returns with it.** Between the keeper's post and the mail's step, the only thing that can run on the adapter is its next entry, and that entry takes the mail first (E5). The other writers of the re-read state are adapter steps under B3: the ticket's end and the attempt's record (H2, H7). So they run after the mail's step, never between. The only writer outside the adapter core is the void flag (H3). The mail's step reads it again, and a void set in between turns an `.admitted` answer into a leave: OnJoin, then one OnLeave (r1). That is the rule CLAUDE.md states, and nothing in it is an engine seam.

**The in-step read never runs inside an adapter step** (Review r3 should; P5). A `core.read` from inside the adapter core's own step traps (H4), so the admission's read needs the adapter core idle whenever a keeper step admits. An adapter step is synchronous, so the only keeper code that can run inside one is a synchronous keeper call from it, and the adapter makes three (P5 N1, all `nonisolated` on the port, N2):
- `makeJoin`, the owed command the start's commit makes. It only creates a `Task`; the keeper join, including #1431's no-resolver join that decides in its entry (`.resolved`), runs in that task after an actor hop, never on the calling stack (N3).
- `notePendingFailure`, which posts `.landFailure` mail and steps nothing (N4).
- `installEntryNoticeSink`, which stores a sink at setup (N4).
The mail step's owed `leaveEntry(P, generation)` is a command run after the step, awaited in its own task, so it doesn't step the keeper inside the adapter step either. B3-3d adds a debug assert at the admission's read (the adapter core isn't stepping) that names the cause before the read's own trap, and row r13 below.

**Before B3 moves the state.** On main the admission writes actor state in-step (H1). B3-3d lands after B3-4 (§5), which moves the bind into an adapter step. The mail-step design works in both places, so the plan doesn't depend on which slice moves the attempt record.

### D3. #1428 for the join's two Tasks

| Task | Today | B3-3d | #1428 kind |
|---|---|---|---|
| item 5: the completion Task (`pendingJoinStarts[*].completion`, TA:3161) | an adapter Task that awaits the keeper's outcome and begins the end chain | **gone**: the keeper join is the start's owed command, and its answer is adapter mail from the keeper's answer step (D2) | option 1 (an owed command) with the answer as an input: no resource left |
| item 4: the flip timeout (`waiter.timeout`, TA:2231) | a sleeping Task, then the `flipTimeout` chain | **a core timer** on the adapter's core: key `.flipTimer(SessionID)`, armed by the admission's mail, ended by the flip and by a supersede | option 2 through the core's timer table, as F6d chose for the loops |

**The flip timer in detail** (V for the API, P1 F6):

- **Turn's rules.** `Turn.timer(at:for:_:)` keeps one timer per key and drops it when the key ends, "also when its fire is already on its way". It does nothing on a key that isn't live, and it traps when a link is deciding.
- **Where it's armed** (rev 4: by `.joinAnswered`'s step when the outcome admitted, §R4 D2e, at the same `joinDeadline`; a deadline already past fires at the next wake; a flip that came first ended the session's joining record, and the wake's ticket check makes the fire a no-op). Rev 3's text: the admission runs inside the keeper's step, on the adapter's executor (`assumeIsolated`), and can't enter the adapter's core. It posts a mail, as the keeper's entry notices do (`post(.entryInserted…)`, TA:1378). The B3 plan's row d already routes the joining record through "the keeper's admission mail". The mail's step starts the key (`turn.start(.flipTimer(s))`) and arms it at the attempt's deadline. **The contract instant** (Review's should): `joinDeadline`, computed once when the start commits (`joinDeadline ?? now + JoinTimeoutConfig.budget`, today's formula in `startJoinWaiter`, moved to the commit), kept in the attempt's model record and carried in the answer mail. The step reads no clock.
- **When it fires.** It steps `.flipTimerWake(s, ticket)`, which begins today's `flipTimeout` chain. Its `timeOutJoin` already checks the ticket.
- **How it ends.** The flip's sync commit ends the key with `turn.end`, and so do a supersede (`resolve(.superseded)`) and the session's end. A fire that's already on its way is dropped with the key.
- **Gains.** No Task. A test advances the core's clock instead of setting `flipTimeoutForTesting`, which removes `joinFlipTimeoutForTesting`'s sleep path (A: that each test using it can move to the clock; P2 lists them before the code).

**#1428's criterion** (rev 0's Q1). "A request is never the vehicle for an effect." B′ keeps it: the keeper join is an owed command, and its answer is an input. Rev 0's Q1 to the maintainer is withdrawn: no real fork remains (§4).

## 3. Test rows (red first)

**Rev 4 reading of the rows below.** Rows r14–r20 and c1–c7 are in §R4. In r1, r2, r4, r10 and r13, "the admission mail's step" now reads "`.joinAnswered`'s step": its retryable or terminal mode owes the leave. The bind is the admission's own (D2d), so r13 expects the bind in the keeper's step and no mail. Rev 3's r12 is replaced (§R4 D2e).

The B3-3 plan's §2.4 rows:

- **r1 `disconnectDuringKeeperJoinAfterInsertLeavesOnce`.** Hold the keeper's join after its insert, before its answer, then disconnect. Expect one OnLeave, no bind, and the lane freed.
- **r2 `teardownWithKeeperJoinHeldAfterInsert`.** The same hold, then a teardown. Expect at most one OnLeave, from the drain or the admission mail's leave, never two, and no bind. This row also checks §1's missing teardown setter.
- **r3 `voidBeforeKickSparesIncumbent`.** An incumbent is on s1. Void P's join on s2 before its begin step. Expect no kick, and s1 stays. Expected green on arrival (the begin read, Flow.swift:1612). It stays as the characterization row.
- **r4 `insertAfterTheBudgetFilesOneLeave`** (rev 0's `lateResultFilesOneLeave`; B′ has no request). The budget expires and voids the attempt while the keeper's join is held before its insert's admission. Release it: the admission answers `.notAdmitted` and its mail's step owes one leave, with one OnLeave and no bind; the answer's step answers the router once.

This plan's additions:

- **r5 `voidBetweenSupersedeAndResolveInsertsNothing`** (the B3-3 plan's rev 0.1 Review row). Void at a hold between the intake's supersede and `resolve`. Expect no reservation and no insert.
- **r6 `olderAttemptsIntakeAfterNewerIsRefused`** (D1's first check). Two attempts on one session, the older one's intake held past the newer one's. Expect the older one refused at intake.
- **r6b `olderCrossSessionIntakeIsRefusedAndSparesTheNewer`** (Review's should, D1). Player P on s1 and s2. Hold s1's older intake past s2's newer one. Expect s1's refused, s2's entry kept, and no kick of s2.
- **r7 `slowCanJoinDoesntHoldAnotherSessionsDisconnect`** (D1). Hold s1's CanJoin resolver. s2's disconnect runs to its end.
- **r8 `flipTimerFiresOnTheCoreClock` and `flipEndsTheFlipTimer`** (D3). Advance the clock past the deadline and expect one `flipTimeout`. Flip first and expect no timeout and the key ended.
- **r9 `oldAttemptsFireInFlightDoesntTimeOutTheNew`** (Review's should, Q2). Hold the old attempt's timer fire on its way (a hold at the wake's step). A new attempt on the same session arms. Release: no timeout of the new attempt. This is proved here with the hold, not by inheritance from F6d's P2.
- **r11 `endCoreWithTheJoinParkedAnswersTheRouterOnce`** (Review round 1). Park the join at the `takeover` gate, then `endCore`. Expect one `.joinAnswered` (`closed`), the router answered once, and the attempt's record removed.
- **r12 `voidWakesAJoinParkedOnATick`** (D2b's handle). A join is parked waiting for a tick; the budget voids it with `markEnded` and the wake mail. Expect it to end at the wake, without a tick, answered refused.
- **r10 `disconnectOnTheLaneWhileTheAdmissionRunsLeavesOnce`** (Review's (c), D2). A disconnect chain owns the session lane, held at its keeper leave, when the keeper's commit step admits the join. Expect no bind and exactly one OnLeave.
- **r13 `noResolverJoinAdmitsWithNoAdapterStepOnTheStack`** (Review r3 should, D2c). A land with no join resolvers, so the join decides in its entry (#1431's `.resolved` path). Start the join from an adapter step's owed command. Expect the admission's read to succeed (no debug assert, no trap), one OnJoin, the bind in the mail's step, and the router answered once.
- **Census rows.** No `Task {` in `startJoinWaiter` or `makeJoinStart`. `pendingJoinStarts` is gone. The ActFreeze pin is lowered (D2).

Test forms:
- Interleavings use holds (`HoldPoints`, `TestGate`), never timing.
- r1, r2, r4, r5 and r10 count OnLeave applications on the leave flow.
- Mutants for review:
  - the admission binds without its ticket check: r1 and r10 go red (rev 4: the check is in the admission's segment).
  - the admission ignores the void flag: r4 goes red.
  - `.joinAnswered`'s step owes no leave for an inserted, unadmitted entry: r4 goes red (OnJoin with no OnLeave), and r10 and r15 with it (rev 4; replaces "no admission mail on `.notAdmitted`").
  - rev 4's mutants: §R4 (M-D0a–b, M-D2d-a–b, M-D2e-a–c, M-E0).
  - the answer mail is posted from the host's reply step instead of makeJoin's task: r11 goes red.
  - the timer isn't ended at the flip: r8 goes red.
  - the chain still takes `.membership`: r7 goes red.

## 4. Questions

- **Rev 0's Q1 (maintainer): withdrawn.** B′ keeps #1428's criterion and has no seam between the insert and its compensation, so no fork is left to ask about. If Review prefers D2 anyway, D2 needs the engine change in §2 D2 (the result carries its compensation, filed on every later exit), and that would go to the maintainer.
- **Q2 (Review, answered).** The flip timer's key is per session, with the ticket in the wake. Row r9 covers an old fire in flight.
- **Q3 (Review, answered; rev 3).** One in-step call, the admission, with no default (#240's direction): it reads, answers the keeper and posts the admission mail, whose step binds or owes the leave. The router's answer isn't an in-step call: it is the mail from makeJoin's task (D2b), because some ends never reach a host step (K3).

## 5. Order

The inventory's §5 PR order, checked at 1c63cafc:

1. #1333 steps 2-3, which remove `joinEndAdmit`'s fallback.
2. #1439 (F4c): merged, so the leave flow is the only leave.
3. B3-3c (#1346, draft).
4. B3-4 (#1450, merged as a plan: the ledger and the mapping records; its code next).
5. **D0, the credited mail** (SwiftStateTurns), its own core PR (rev 4).
6. **B3-3d.**

B3-3d needs #1333, B3-4's code (the ledger read at step 2 of D2d, the hold token) and D0's credits. **B3-3d lands after all three.**

## Probes

`Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P1-reads.sh`, output `P1-reads.out`, run with git grep at d6fc92e1, with no build. It reads:
- F1: the lanes a join takes, the land lane's doc and the B3 plan's lane rule, and the engine's six hold-release sites, all at exits;
- F2: the split at the intake and the completion Task;
- F3: the caller flag's definition and its engine read sites, commit-aware;
- F4: the flag's setters;
- F5: the in-step admission;
- F6: the two Tasks, `Turn.timer`'s rules, the lag timer and the entry-notice post;
- F7: the `leaveGeneration` filings;
- F8: the drive leave still present;
- F9: the ActFreeze pin, 17.

Rev 1: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P2-exits.sh`, output `P2-exits.out`, git grep at 1c63cafc, no build. It reads:
- E1: an exit hook's signature, `(M, String) -> FlowExit`: no instance value, no model write;
- E2: the adapter's `flowCallerFlag` and `flowIsDraining`, both `false`;
- E3: the membership epoch fence and the teardown that ends it, at the land's teardown only;
- E4: `handleLateResult` receives the input;
- E5: a mail is taken at the entry, and the keeper's entry notices are adapter mail;
- E6: the keeper's join answers through its host, and the in-step admission;
- E7: membership items ignore the caller's cancel;
- E8: zero `supersedes:` in the adapter's chains.

Rev 2: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P3-keeper-ends.sh`, output `P3-keeper-ends.out`, git grep at 1c63cafc, no build. It reads:
- K1: makeJoin's task, which fires on every return and throw;
- K2: the join's await and its ends (the join's lines are KeeperOwner :185–:200; the other matches are other calls');
- K3: the engine's direct `landFailed` replies;
- K4: the host-routed replies;
- K5: the cancel's Task wake;
- K6: the budget's handle cancel;
- K7: the outcome's fields.

Rev 3: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P4-homes.sh`, output `P4-homes.out`, git grep at 1c63cafc, no build. It reads:
- H1: the admission reads and writes actor state through `assumeIsolated` (`joinAttempts`);
- H2: `sessionTickets` is actor state, ended in `endSessionOwnState`;
- H3: `JoinAttemptEnd` is lock-guarded;
- H4: `TurnCore.read` works between steps and nests;
- H5: `send` steps an idle core at once;
- H6: the B3 plan's row d, the admission as mail;
- H7: the B3 plan's bind apply.

Probes: P7 — `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P7-rev5.sh`, output `P7-rev5.out`, git grep at main 4cb8e094, no build (rev 5). It reads:
- T1: the teardown fails `joinWaiters` and ends the membership epoch; no line answers a started attempt (§R5.1);
- T2: `mapSession` and `commitMapping` are `package` members of `public actor WebSocketTransport`, and `isLiveConnection` is the one nonisolated read (§R5.7);
- T3: the keeper's two mail consumers, `handleMail` and `takeFailureMail`. The second takes mail with no `handleMail`; `.landFailure` notes at once, and `.landFailureSubmitted` queues an input (§R5.3);
- T4: `mailReplay = MailReplayStage(entries)` is the only write (§R5.3's replay case);
- T5: `releasePlayerSlotIfUnused` and `clearPlayerStateIfLastSession` take `endingAttemptOf: SessionID?` (§R5.5);
- T6: `markJoinAttemptClosed` sets `closed` and cancels a started attempt's handle, nothing more (§R5.1 X2, §R5.5 terminal);
- T7: the adapter's mailbox holds `LandTurnCoreLimits.queueLimit`, 1024 (§R5.2);
- T8: `lagQuery` and the lag pass, a flush that queries its own core (§R5.4);
- T9: the admission's guard, `expected.state == .started, expected.isLive`, and the existing undo of an admission whose join failed (§R5.5, §R5.6).

Assumptions rev 5 doesn't probe, each a row: X1's "a failed final check commits nothing and refuses the input" (x1); MF5's reading of KeeperJoinFlow, which checks failure mail after OnJoin (r15b); the adapter's group expansion through adapter membership (r22b).

Probes: P6 — `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P6-rev4.sh`, output `P6-rev4.out`, git grep at main 5b00f860, no build (rev 4). It reads:
- E1–E8: the entry rule's inventory. The adapter's machine holds no keeper; its effects run after the step; every synchronous keeper call in the adapter is classified; the two that step the keeper are worker acts; the refusal enters no keeper core; the guard's query cell; the keeper step's existing queries into the adapter core; `submitSyncStream` steps the keeper core, and the last-session clear calls it outside a turn.
- M1: the mailboxes' capacities (1024 and the default 8), the refusal, the per-entry budget, and the keeper's `_ =` post with its comment.
- A1, A2: the admission refuses before any write; the join end's bind writes.
- U1, U2: the closed undo, the post-leave clear and the session end's `lagQuery`; `abandonJoining` keeps the connection, and `memberJoinAttempts` is cleared at the call sites.
- T1: the end chain's `mapSession` and undo.
- K1: makeJoin's parameters.

Assumptions, each checked by a row: an output's flush can make D2e's actor-state writes in the mail's segment (r16, r17); every keeper-join end posts `.joinAnswered` with the token (r18).

Rev 3a: `Notes/plans/probes/2026-12-13-b3-3d-one-join-chain/P5-nesting.sh`, output `P5-nesting.out`, git grep at 1c63cafc, no build. It reads:
- N1: every keeper call the adapter makes without `await` (three);
- N2: the port marks them `nonisolated`;
- N3: `makeJoin` creates a `Task` and runs the join in it;
- N4: `notePendingFailure` posts mail; `installEntryNoticeSink` stores a sink.

The list of tests that set `joinFlipTimeoutForTesting` is due before code (D3's assumption). It isn't load-bearing for the plan's shape.

## Pull requests

- **PR 0 (D0): #1466** (plan #1463 rev 1.1). The primitive only: credits, the credited post, the strong-while-outstanding lifetime. The keeper's two credits, the first-failure claim and the void wake (§R5.3) move into PR 1, because they are the keeper's adoption, not the primitive.
- **PR 1 (B3-3d), after #1333's steps 2-3, B3-4's code (#1459, merged) and PR 0.** Rev 5 adds:
  - rows x1–x3, r21, v1–v7, r16b–d, r15b, r17c–e, r22, r22b and r14b, with r12 and r20 extended;
  - mutants M-V1–3, M-R5a–c and M-R6.

  Commit (3) also carries the keeper's credits (§R5.3), the owed command's one scope (§R5.1) and the decision step (§R5.4). Rev 4 adds rows r12 (new), r14–r20 and §R4's mutants to the list below. D1–D3 and rows r1–r12 with the census rows, red first, full track. Commits: (1) the red rows; (2) the flip timer on the adapter's core (D3 item 4), which stands alone; (3) the start's owed keeper join, the admission's bind-or-leave, the answer mail from makeJoin's task and its step, the void's wake mail, with the session lane only (D1, D2, D3 item 5); (4) the removals and the ActFreeze pin.

## 6b. Rev 5: Review round 0 on rev 4, and Codex on rev 4

| Finding | Answer |
|---|---|
| Review must: K1 doesn't cover the `mapSession` prefix | §R5.1: one `defer` scope over the whole owed command; exit rows X1–X3 |
| Review should 1: lost wakeups (take-then-clear; a refused wake post) | §R5.3: a standing credit, re-arm then clear then scan, in both consumers; v1–v7, M-V1–3 |
| Review should 2: E0 and the flush | §R5.8 |
| Review should 3: obligations on an identity mismatch | §R5.4, r16c |
| Review should 4: `~Copyable` | §R5.9: the class shipped in #1466 |
| Codex MF1: credits unbounded | §R5.2: reserved at the intake, nil → `queueFull`; limit 1024; r21 |
| Codex MF2: ring accounting | closed by #1466 (three counts, per-slot class, modulo the physical slots) |
| Codex MF3: two consumers, failure kinds | §R5.3 |
| Codex MF4: rebind write order, initial ticket | §R5.6, r12 extended, M-R6 |
| Codex MF5: failure after admission | §R5.5 failed mode, r15b |
| Codex MF6: mapping routable before CanJoin | §R5.7: B3-4's pending hold; activation at `commitMapping`; r22, r22b |
| Codex MF7: identity check too late | §R5.4: one decision before any act; r16b |
| Codex MF8: admitted then closed | §R5.5: closed outranks bound; r17c, M-R5a |
| Codex MF9: left, not closed | §R5.5 detached mode; r17d |
| Codex MF10: no-insert refusal's cleanup | §R5.5: attempt finalization apart from insert compensation; r17e, M-R5c |
| Codex MF11: retired without a disconnect | §R5.5: retired files the generation leave by cause; r16d, M-R5b |
| Codex should: budget boundary, replay row | §R5.10, r14b; the replay row is #1466's d5 |
| Codex should: credit ownership per stage | §R5.2 |
| Codex should: E0's refusal path | §R5.8 |
| Codex should: lag query drains mail | §R5.6: re-validate after it |
| Codex should: same-session `endingAttemptOf` | §R5.5: keyed by attempt identity |

## 6a. Rev 4: Codex on #1450 rev 1 (B1–B4 and the rebind should) and Review's round-1 question

These came to this plan with D3 when Main split #1450 (B3-4 is D1 + D2). Codex: gpt-6.3-astra, effort low, read-only, unprobed. Its line numbers are at main 892c7d83+; P6 re-reads them at 5b00f860.

- **B1 (must): a full mailbox refuses indispensable mail.** D0 adds credited mail as a core step of its own; the adapter's one obligation kind, `.joinAnswered`, spends a credit per attempt. There is no admission mail and no `.sessionLagEnded` (E0). The keeper's first failure is credited and its void wake coalesced. Rows c1–c7, r14, r15.
- **B2 (must): `abandonJoining` isn't the closed-connection undo.** D2e has three modes, plus the bound one, behind an identity check. The terminal mode keeps today's full session end and the post-leave clear, with the lag end applied in the step. The retryable mode clears `memberJoinAttempts` and keeps the connection. Rows r17, r17b.
- **B3 (must): two owners for the ticket and the attempt.** D2d gives one home each: adapter actor state in B3-3d. The bind is in the admission's segment, and the writers that can run before `.joinAnswered` are listed. Row r16.
- **B4 (must): no worker acquires or settles the mapping.** D2d takes it before the keeper join, in the start's owed command, and `.joinAnswered` settles the token on every end. Rows r18, r19.
- **Rebind (should).** The rebind's lag end is a synchronous query from the keeper's step (E0), so it uses no deferred post and spends no budget. Row r12.
- **Review's round-1 must (the entry rule).** E0 picks (b) as a lock order, keeper → adapter, with P6's inventory of every synchronous keeper call in the adapter. So D2c's premise is withdrawn, and the bind moves into the admission's segment.

## 6. Review on rev 0 (#1444)

- **Must-fix (an owner for every exit after the result).** §2 D2's exit table, backed by P2. Two exits have no owner inside the chain, and an exit hook can't be one (E1). Rev 1 takes B′, which has no seam. The saga fix stays on record as D2's price.
- **Should (cross-session row):** r6b.
- **Should (the deadline instant):** `joinDeadline` is computed at the start's commit and carried in the mail (D3).
- **Should (an old fire in flight):** r9.
- **Nit (ActFreeze):** kept as an estimate.

Round 1 (rev 1, NOT GO):
- **Must-fix (the keeper-side mirror):** §2 D2b's table, backed by P3. Every end passes makeJoin's task, so the answer mail is posted there, and the router's answer and the record's removal always have the answer's step as owner. The compensation moved into the admission (the insert's own step). Row r11 covers `endCore` with the join parked.
- **Should (the handle):** `markEnded` plus a keeper wake mail, so the attempt's record holds no handle (D2b). Row r12.
- **Should (Q3):** one in-step admission with no default; the answer is the task's mail (§4).

Round 2 (rev 2, NOT GO):
- **Must-fix (where the admission's reads live):** §2 D2c, backed by P4. A keeper step can read the adapter core's model but can't write it (H4, H5), and B3 puts the bind's writes in an adapter step (H7). So the compensation goes back to the admission mail's step (B3 row d, H6). No engine seam and no adapter writer comes between the post and that step: the mail is taken first, and the re-read state's writers are adapter steps. The one outside writer, the void flag, is read again there.

Round 3 (rev 3, GO with two shoulds, folded in rev 3a):
- **Should (nesting):** D2c's "never inside an adapter step", backed by P5: the adapter's only synchronous keeper calls are `makeJoin` (a `Task`, so #1431's no-resolver join decides off the stack), a mail post and a sink install; plus a debug assert and r13.
- **Should (every inserted entry):** the admission mail is posted for `.admitted` and `.notAdmitted` alike, and a `.notAdmitted` one owes the leave; mutant "no mail on `.notAdmitted`" turns r4 and r10 red.
