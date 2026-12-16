# #1622: relist the keeper's entries after a lost entry notice

Status: rev 0.4, plan only (rev 0.4: Review's delta triage on rev 0.3: T8(e)'s queued `.listEntries`, "one outstanding" qualified, T5c, T10 and R8 dropped (every admission is in step since `joinEndAdmit` was deleted, TA :3913–:3916), T3b rewritten on the input step, clause assertions for R1, R1b, R2, R7, the replay text. Rev 0.3: Review's NOT GO on rev 0.2, the in-step take of keeper mail (MUST), and shoulds 1–6; probe Q3; T8 builds on #1635's `FixtureCores`, Main's item. Rev 0.2: Review's NOT GO on rev 0.1. M1: the snapshot carries the keeper's generation mark, since an in-step admission binds before the snapshot is stepped; S1: the replay lens; S2: T8's case for bindings newer than the mark; N1; probe Q2). Rev 0.1: Follows #1069 (PR #1623, the retire on `.entryRemoved`) and #1333's C-3 (plan rev 1.5 r2: one entry notice kind, the fence's generation and marks deleted). Written against main 4dfad41bb, with #1623's head 798120917 for the retire's code. Gate: Review. Lands after #1623 and C-3 (W4 above); it edits the same notice file and the adapter's mail.

## Problem

A removal notice (`.removed(p, g)`) reaches the adapter's core through `KeeperEntryNoticeSink`. When the core's mailbox is full, the post is refused: the sink counts it and turns `overflowed`, and the next mailbox take recovers it (`recoverAfterMailboxTake`, the `recovered` event). Nothing re-derives what was refused. A session bound to that entry is not retired: it stays bound to an entry that is gone until its own disconnect, a supersede or the land's end. #1623 pins today's outcome (`KeeperOnlyLeaveLostNoticeTests.lostRemovalNoticeRetiresNothing`) and documents it as a Known limit.

This is a watch with no relist. A Kubernetes informer that loses its watch ("resourceVersion too old") lists again and diffs the list against its cache.

## Design

### The relist as a marker in the notice channel

1. On `recovered` (the sink's report, `TransportAdapter` :1509 at 798120917, run from the adapter core's mailbox take), the adapter asks the keeper for a relist. The keeper has its own mailbox. The request goes to it through a **standing credit**, like `.joinVoided`'s (`KeeperCredits.postVoid`, :67). The credit means at most one request is outstanding, and a full keeper mailbox can't refuse it. It is posted with no await.
2. **Keeper mail is taken in two places** (probe Q3): the mail step (`handleMail`, `KeeperMachine` :1263), and the in-step take (`takeFailureMail`, :1314, lent to a step body through `withFailureTake` and run before the flow engine's final check). Both take every kind of mail. `.relistEntries` gets the same arm in both, modeled on `.joinVoided`'s (:1302–:1307, :1327–:1329): re-arm the credit (`relistTaken(by:)`), then queue a `.control` input `.listEntries` behind `.land`. It is not posted mid-step: an in-step take runs inside a body that may be in the middle of changing `players` (a join's insert), so the snapshot is taken in the queued input's own step, where the model is whole. A re-arm-only arm in `takeFailureMail` would lose the relist silently (Review's MUST on rev 0.2); T1b pins it. The `.listEntries` step posts one notice through the slot, `KeeperEntryNotice.listed([PlayerID: Epoch], mark: Epoch)`. It carries a copy of the keeper's entry map (`players` → each entry's generation) and the **generation mark**, the last entry generation the keeper has issued (`entryGenerations.lastIssued`), as of the same step. The step changes no land or keeper state. `.listEntries` is a `.control` input, like `.joinCallerCancelled` (`inputPolicy`, :763), so a closed intake doesn't refuse it. It is not a pending item, and the reevaluation record is written per tick from pending items (`recordTick`, `LandKeeper` :5691, :5708), so it records nothing. Reevaluation keepers have no adapter and post nowhere (an empty slot).
3. The adapter's mail `.entriesListed(snapshot)` is handled like `.entryRemoved`, as one retire per stale binding. For every session bound `.entry(g)` to player p where **`g ≤ mark`** and `snapshot[p] != g`, the step emits `.retireSessionsOfEntry(p, g)` under `.entryRetires`. The existing retire then does its own checks: player and generation, current membership, the closing latch, `ownEntryLeaves`, and the in-step deferral (K4 of #1333's plan). An own leave's binding is skipped there as for a removal, so the relist never replaces a decided answer.

**The mark, and why the channel alone isn't enough (Review M1 on rev 0.1).** The notice channel isn't the only way a binding is made. The in-step admission (`admitJoining`, TA :2418 at 798120917) binds a session (`registerPlayer`, :2427) and then ends its inbound queue (:2437), whose `lagQuery` takes the adapter's mailbox. Suppose the keeper's step takes the relist mail and posts `.listed(S)`, and then, in the same step, joins q at g′ with an in-step admission. Then `.listed(S)` is stepped inside that admission, after q was bound `.entry(g′)`, and S lacks q. Without the mark, q's fresh session would be retired with 4018: deferred to a later adapter job, and still current when it runs.

The mark settles it like a Kubernetes list's `resourceVersion`: the snapshot speaks only for entries up to the mark. Entry generations are keeper-global and monotone (probe Q2):
- one `EpochCounter` per keeper (`KeeperModel.entryGenerations`);
- minted only by `next()` (`last += 1`) at the join's insert (`KeeperJoinFlow` :615);
- never assigned or reset.

So any entry inserted after the snapshot's step has a generation above the mark, and the relist leaves its binding alone. If that entry is then removed, its own `.removed` retires it. A binding at or below the mark whose entry isn't in S is an entry the keeper had removed by the snapshot's step, so retiring it is right.

**Why this order is safe (a consistent cut).** The keeper posts every notice under the slot's lock, and the adapter's mailbox is FIFO. So `.listed` reaches the adapter after every notice the keeper posted before the relist step and before every notice it posts after. That is the Chandy–Lamport marker: the snapshot is a cut that agrees with the channel.
- A binding whose entry the keeper inserted **after** the relist step has a generation above the mark, and the relist skips it. It may be bound before `.listed` is stepped (the in-step admission, M1) or after.
- A binding to an entry that was **in** the snapshot is left alone.
- A removal **after** the snapshot is delivered as its own `.removed`. If that is refused too, the sink overflows again, and the next recovery relists again.

**Not taken: an adapter pull.** The flush would query the keeper's entries (an awaited request whose answer comes back as an adapter input). The answer has no order against the notices in flight, so it needs a ticket fence. Without one, it could retire a binding made after the read, or miss a removal posted between the read and the answer. The marker is ordered by construction.

**Liveness.** Each relist answers one recovery. If `.listed` is refused (the mailbox overflowed again), the sink overflows, the next take recovers it, and a new relist follows. The credit allows one request in flight, so an overflow storm makes one relist per recovery, not one per lost notice.

**Replay (Review S1; rev 0.4, Review D4).** The relist changes no land or keeper state. Its mail arm queues one `.control` input, `.listEntries`, which changes nothing and isn't a pending item, so `recordTick` writes nothing for it (precedent: `.joinCallerCancelled`); a reevaluation keeper neither queues nor steps it (its slot is empty, and no adapter requests a relist). The record isn't written only from pending items in general (a land failure's submit writes a terminal record), but none of the relist's paths submits one. Mail takes are not recorded today: the core's record hook (`onMailTaken`) has no setter in Sources (Q2). If keeper mail is recorded later (the replay-in-the-turn-core direction), `.relistEntries` replays as a step that queues `.listEntries`, which posts to an empty slot. The credit follows `.joinVoided`'s rule (`voidTaken`: under a replay the credit was never spent, so nothing is re-armed). A mail step's take counts against the step's mail budget (`mailBudget`, at most the mailbox's capacity per step, `TurnActor` :145, :296); an in-step take (`Turn.takeMail`) costs none. **"One outstanding" bounds the mail, not the queued inputs:** the credit is re-armed when its mail is taken, before `.listEntries` steps, so a second recovery in that window posts a second request and a second `.listEntries` can be queued. Each snapshot is read in its own step and is idempotent (a retire finds a retired binding gone), so a second one costs a map copy and retires nothing new.

**Cost.** One map copy of the keeper's entries per recovery, O(players). A recovery follows only an overflow of a 1024-slot mailbox, which is rare by design.

### Work items (for a requirements table)

- **R1.** `KeeperMail.relistEntries`, its standing credit in `KeeperCredits` (armed at the keeper's start, re-armed by its consumer, dropped at the keeper's end, as `voidCredit`), and a nonisolated `requestEntryRelist()` on the keeper port (`AdapterKeeperPort`) that posts through it. The keeper's `mailCreditLimit` goes from 3 to 4 (`LiveLandTurns` :50), and `arm()` reserves four (its precondition names three today, `KeeperCredits` :47). Clause assertions: the credits are retired at the keeper's end (`KeeperCredits` ends with its `retire`, and a request after the end posts nothing); a second recovery while a `.listEntries` is queued queues a second one (the credit is armed again), checked by a count.
- **R1b.** The arm in both takes: `handleMail` and `takeFailureMail` re-arm the credit and queue `.listEntries` behind `.land`. `KeeperInput.listEntries` is a `.control` input, and its route name goes in `KeeperInputRoutes.routed`. Clause assertions: a queued `.listEntries` survives the intake's close (a `.control` input) and is withdrawn by the core's `endAll` at the keeper's end, with nothing posted.
- **R2.** `.listEntries`' step posts `.listed(snapshot, mark: entryGenerations.lastIssued)` through `entryNotices` (the slot), both read in that step. No land state changes; nothing is recorded. Clause assertion: the recorder's submissions are unchanged by a relist (a recorded run with one relist has the same submissions as the same run without it).
- **R3.** `KeeperEntryNotice.listed([PlayerID: Epoch], mark: Epoch)`; the adapter's deliver arm maps it to `AdapterMachine.Mail.entriesListed`.
- **R4.** On the sink's `recovered` report, the adapter calls `keeper.requestEntryRelist()`. It runs in the core's mailbox take, with no await, and is idempotent through the credit.
- **R5.** `.entriesListed`'s step emits `.retireSessionsOfEntry(p, g)` for each stale `.entry(g)` binding with `g ≤ mark`. It reads the bindings the membership already holds, through the machine's read of the adapter's members or through an output the flush expands; implementation picks one and the review reads it. Nothing else changes in the retire.
- **R5b.** The own-leave mark stops being consumed by a retire. Today `retireSessions` removes it on a match (TA :2837), but a `.removed(p, g)` and a `.listed` can both name (p, g), so the second would find no mark and replace the decided answer. The retire only reads it (`contains`); `leaveForJoinAnswer` removes it at the leave's return (:4169), as it does now.
- **R6.** Docs: remove the Known limit in `docs/core/failure-handling.md` and `docs/transport/README.md` and their `.zh-TW.md` twins, and say that a lost removal notice is retired after the mailbox recovers.
- **R7.** The cross-core invariant (below) as a capability of #1635's `FixtureCores` (no second helper), with its rows; the relist credit's read goes on that handle. Clause assertion: T8's case (e) includes a queued `.listEntries`, read through `FixtureCores.inFlight`. A notice parked by `EntryNoticePark` (a test hold on the slot's delivery) counts as in flight too: `.listed` for (e), `.removed` for (b), read through `FixtureCores.inFlight` from the park's contents (Review's final read on rev 0.4).

### What C-3 leaves for it

The relist needs, from #1333 plan rev 1.5:
- K2: the sink's `overflowed`/`recovered` episode and its report;
- K1: the slot's install, so the snapshot reaches only the bound adapter;
- K4: the retire and `ownEntryLeaves`.

It needs none of the fence that C-3 deletes. With one notice kind (W5), `.listed` is the second kind, and it is the relist's own.

## Pull requests

- **PR 1, the relist:** R1–R6 with T1–T7 and the mutants MR1–MR4, one commit per side (keeper: R1–R3; adapter: R4–R5; docs: R6). Cut after #1623 and #1333's C-3 merge.
- **PR 2, the invariant on `FixtureCores`:** R7 and T8, after #1635's handle lands. It can ride in PR 1 if Review prefers one review. It is separate by default because it waits on #1635 and on D3.

## Tests

Each row is red first at the base (#1623 and C-3 merged), unless it says otherwise.

- **T1, the Known limit flips.** `lostRemovalNoticeRetiresNothing` becomes `lostRemovalNoticeIsRetiredAfterTheRelist`. The fill is refused, the keeper-only leave's removal is lost, the mailbox takes, the sink recovers, and the relist retires the session: one 4018, `sessionsRemovedByHost == 1`.
- **T1b, the relist taken by an in-step take (Review's MUST).** The relist mail is posted while a keeper step runs a body that takes the failure mail (a join's final check), so `takeFailureMail` takes it. Expected: `.listEntries` is queued, and the stale binding is still retired (one 4018). Red under MR6.
- **T2, a binding in the snapshot stays.** Two players, one lost removal: only the removed player's session is retired, and the other's binding and its frames are untouched.
- **T3, a binding after the snapshot stays (across steps).** The relist request is held at the keeper's mail step (a hold on `.relistEntries`). A new join for another player commits and its admission is held. The relist posts, the join's admission is released, and the new session is bound and not retired. The discriminating assertion for MR2: under the pull, the snapshot is read at the flush, before the new join's insert, and is stepped after its bind, so the new session gets 4018. The row asserts `sessionsRemovedByHost == 1` (the lost removal's session only) and the new session joined with no close.
- **T3b, a binding newer than the mark (Review M1; rewritten in rev 0.4, Review D3).** `.listEntries` steps first and posts `.listed(S, mark m)`, whose delivery is parked (`holdEntryNoticesForTesting`). A later keeper step admits q at g′ in step, and q binds `.entry(g′)`. Then the park is released and `.listed` is stepped. Asserted: S lacks q, g′ > m, q's session isn't retired (no 4018, `sessionsRemovedByHost` counts only the lost removal's session), and q stays joined after any deferred job. This is MR5's killer and T8's non-vacuous case for the transition check. (Rev 0.3's version ran the relist and the join in one step; the snapshot step is now an input of its own, so that order no longer exists.)
- **T4b, the keeper's mailbox is full when the adapter recovers.** The request goes through the credit, which a full mailbox can't refuse, so the relist still runs and the stale binding is retired. Red under MR4 (plain mail is refused).
- **T4, the snapshot is refused too.** The mailbox is filled again before `.listed` is posted. A second recovery relists, and the session is retired once.
- **T5, an own leave in flight.** The adapter's owed leave for p at g (its `ownEntryLeaves` mark) is in progress when `.listed`, without p, is stepped. The decided answer stays (the overflow's, with 1000), with no 4018. This is the relist's twin of #1623's `decidedAnswerOwedLeaveAcrossTheTeardown`.
- **T5b, both notices name an own leave.** The own leave's `.removed(p, g)` and a `.listed` without p are both stepped before the leave returns. The decided answer stays and there is no 4018. Red under MR7 (the retire consumes the mark again).
- **T5c, a `.listed` after the own leave's return (Review D2).** The leave returns and drops its mark (TA :4169); then a `.listed` without p is stepped. Asserted: the decided session gets no 4018 and `sessionsRemovedByHost == 0`. This holds only if the decided session is no longer bound `.entry(g)` once the mark is gone. The plan doesn't argue that from the code; the row checks it. If it is red, the relist's retire skips a session whose join answer was decided (the decision's state, not the mark), and MR3's killer list gains T5c.
- **T6, in a keeper step.** `.listed` is stepped by an in-step port call (depth > 0). The retire is deferred to a later adapter job, and the keeper's failure stays nil (#1623's H2 twin).
- **T7, after the land's latch.** A relist after the closing latch retires nothing.
- **T9, a takeover during a relist.** The kick of a takeover posts `.removed` (one notice kind, #1333 W5), and its in-step retirement ends the old session with 4017. A relist in flight names the kicked entry too. The old session gets one 4017 and `sessionsRemovedByHost == 0`. #1623's M3 was equivalent because the kick's in-step retirement unbinds before any mailbox take; the relist's retire meets the same unbound session. #1631's M14 (skip the kick's in-step retirement) is killed here too.
- **T8, the cross-core invariant (#1626's P4) as the acceptance check.** This uses a debug-only helper that checks at every segment end of either core (`onBeforeCloseCheckForTesting`, installed on both). For each session the adapter binds to p at `.entry(g)`, one of the following holds:
  - (a) the keeper holds p's entry at g;
  - (b) `.removed(p, g)` (the adapter's `.entryRemoved`) is in the adapter's mailbox, or parked by `EntryNoticePark`;
  - (c) `(p, g)` is in `deferredRetires`;
  - (d) `(p, g)` is in `ownEntryLeaves`;
  - (e) a relist is owed: the sink is `overflowed`, or the relist credit is spent (a request in the keeper's mailbox), or **the credit is re-armed and `.listEntries` is queued** (nothing posted yet), or `.entriesListed` is in the adapter's mailbox, or `.listed` is parked by `EntryNoticePark` (as T3b parks it). This is the survey's third case, "the drop recorded and a recovery pending". All five are read through `FixtureCores.inFlight`. T8 parks one `.listEntries` (a hold before its step) across at least one segment boundary of either core, so the queued case is exercised, not only named.

  And one transition check, for a binding newer than a mark (Review S2): when the adapter steps `.entriesListed(S, mark)`, no binding with `g > mark` is retired by it. The helper records the retires each `.entriesListed` step emits and asserts that each has `g ≤ mark`. The state cases above can't see it: such a binding is (a) until the wrong retire ends it, and then it is gone, not violated.

  T8 also runs over T3b, non-vacuously: the run asserts that its transition check saw at least one `.entriesListed` step with a binding newer than its mark (q's), and that it emitted no retire for it.

  **It builds on #1635's `FixtureCores`**, the fixture handle for a land's two cores. Its in-flight reads (the adapter's mailbox, `deferredRetires`, the own-leave marks) live in one place there. #1635's settle (quiescence) and T8's invariant (validity at each segment end) are two capabilities of that one handle, as Review settled on #1635. T8 adds no helper of its own: it adds the relist credit's read (spent or armed) to `FixtureCores`, next to the mailbox read, and installs its segment-end check through the handle. The adapter's mail is read with `TurnMailbox.contentsForTesting`, debug only and package level (P4's `contentsForProbe`); `FixtureCores` owns that read too. It runs over two scenarios: #1069's keeper-only leave, and T1's lost notice, each also with a final check after the notices settle. Acceptance: zero violations at every segment end in both. At the base, the lost-notice scenario fails at the step after the recovery (case (e) no longer holds and nothing retires). That is P4's "lost final VIOLATION" line, now at the step that makes it.

  P4's caveat applies: a nested entry into a sibling core that takes the other core's mail (#1625) reads as a lost notice unless the check counts mail a sibling took as delivered. T8 runs on scenarios that make no such entry; if #1625's fix changes that, T8 gains the case.

**Mutants (for the cloud kit).**
- MR1: the adapter doesn't request the relist on `recovered`. Killed by T1 and T8.
- MR2: the snapshot is taken in the adapter's flush (the pull) instead of the keeper's step. Killed by T3.
- MR3: `.entriesListed`' step skips the own-leave check. Killed by T5.
- MR5: `.entriesListed`'s step drops the `g ≤ mark` test. Killed by T3b and T8's transition check.
- MR6: `takeFailureMail`'s `.relistEntries` arm re-arms and queues nothing. Killed by T1b.
- MR7: the retire consumes the own-leave mark again (`remove` for `contains`). Killed by T5b.
- MR4: the relist request goes as plain mail instead of through the credit. Killed by a row where the keeper's mailbox is full when the adapter recovers. Plain mail is refused there and the relist is lost (T4's twin on the keeper's side).

**Matrix (rows × mutants).**

| Mutant | What it breaks | Killed by |
|---|---|---|
| MR1 | no relist on `recovered` | T1, T8 (lost scenario) |
| MR2 | the pull instead of the marker | T3 (`sessionsRemovedByHost == 1`, the new session joined) |
| MR3 | `.entriesListed` skips the own-leave check | T5 |
| MR4 | plain mail instead of the credit | T4b |
| MR5 | no `g ≤ mark` test | T3b, T8 over T3b (transition check) |
| MR6 | the in-step take loses the relist | T1b |
| MR7 | the retire consumes the own-leave mark | T5b |
| #1631's M14 | the kick's in-step retirement skipped | T9 |

R6 (docs) has its own checklist row in the PR: the four pages' Known limit removed and the lost-notice sentence added, checked by a grep of `Known limit` and of the 4018 paragraph in each.

## Decisions for Review

- **D1.** A keeper-pushed snapshot in the notice channel (the marker), over an adapter pull with a ticket fence. Recommended: the marker, because it is ordered by construction.
- **D2.** The request through a standing credit, over plain keeper mail. Recommended: the credit, because a full keeper mailbox can't lose the request.
- **D3.** T8's invariant stays in the test support permanently, as a capability of #1635's `FixtureCores`, debug only, as #1626's (d) recommends. It is the first cross-core invariant kept in the tree. #1626's survey has the maintainer's decision pending; if the maintainer declines (d), T8 runs as a single row instead of a helper other rows can install.

## Probes

- `Notes/plans/probes/2026-12-16-1622-relist/Q1-reach.sh`, output `Q1-reach.out`, git grep at #1623's head 798120917, no build. It finds everything the relist reuses:
  - the sink's `recovered` report (`KeeperEntryNotices` :137) and the adapter's arm (TA :1509);
  - `KeeperMail` (:715) and `.joinVoided`'s standing credit (`KeeperCredits` :50–:92, :147);
  - the keeper's entry writes in its runtime (insert `KeeperJoinFlow` :617, remove `LandKeeper` :5335, the clears);
  - the retire output (`AdapterMachine` :144, :593), `ownEntryLeaves` and `deferredRetires`;
  - the segment-end hook (`TurnActor` :1082) and the lost-notice row (:288).
- #1626's probe P4 (the controlled scheduling survey's part (d), on that PR's branch until it merges): the invariant's shape and its violation at the refused post. T8 is that probe made permanent, with cases (c)–(e) added.

- `Notes/plans/probes/2026-12-16-1622-relist/Q3-in-step-take.sh`, output `Q3-in-step-take.out`, git grep at 798120917, no build (rev 0.3).
  - The two keeper mail takes: `handleMail` :1263 and `takeFailureMail` :1314/:1316.
  - `.joinVoided`'s two consumers, each re-arming and then queuing `.joinCallerCancelled` (:1302–:1307, :1327–:1329), and its `.control` policy (:763).
  - The credit limit (`LiveLandTurns` :50) and the start's three reserves (`KeeperCredits` :47).
  - The own-leave mark's insert (:4162), its consumption by the retire (:2837) and its removal at the leave's return (:4169).
  - The record's writers (`recordTick`, `LandKeeper` :5691, :5708).
- `Notes/plans/probes/2026-12-16-1622-relist/Q2-generation-mark.sh`, output `Q2-generation-mark.out`, git grep at 798120917, no build (rev 0.2).
  - `EpochCounter`'s only write is `next()`'s `last += 1`. The keeper's `entryGenerations` is minted at one place (`KeeperJoinFlow` :615), only read elsewhere (`lastIssued`), and never assigned or reset. So the generations are keeper-global and monotone.
  - No setter of `onMailTaken` in Sources, so mail takes aren't recorded.
  - The mail budget: `TurnActor` :145, :292–:297.
  - The in-step admission binds (`registerPlayer`, :2427) before its mailbox-taking `endInboundQueue` (:2437, whose `lagQuery` is at :725–:726). That is M1's window.

Read, not run: the FIFO order of the slot's post into the adapter's mailbox (`KeeperEntryNoticeSlot.post` delivers under its lock, and the mailbox appends in order); that a keeper mail step can post through the slot (`leaveBegin` posts `.removed` from a step, `LandKeeper` :5338); that a mail step records nothing (`handleMail`'s other arms record nothing unless they queue an input). T3 and T8 run the first two.

Probes: none — T8's move onto #1635's `FixtureCores` is a placement settled by Review on #1635; it changes no claim the probes check.
Probes: none — rev 0.4 folds Review's delta triage into rows and clause assertions; the facts it cites (`joinEndAdmit`'s deletion, the own leave's return) are Review's reads on the PR and rows T5c and T3b run them.
