# #1622: relist the keeper's entries after a lost entry notice

Status: rev 0.1, plan only. Follows #1069 (PR #1623, the retire on `.entryRemoved`) and #1333's C-3 (plan rev 1.5 r2: one entry notice kind, the fence's generation and marks deleted). Written against main 4dfad41bb, with #1623's head 798120917 for the retire's code. Gate: Review. Lands after #1623 and C-3 (W4 above); it edits the same notice file and the adapter's mail.

## Problem

A removal notice (`.removed(p, g)`) reaches the adapter's core through `KeeperEntryNoticeSink`. When the core's mailbox is full, the post is refused: the sink counts it and turns `overflowed`, and the next mailbox take recovers it (`recoverAfterMailboxTake`, the `recovered` event). Nothing re-derives what was refused. A session bound to that entry is not retired: it stays bound to an entry that is gone until its own disconnect, a supersede or the land's end. #1623 pins today's outcome (`KeeperOnlyLeaveLostNoticeTests.lostRemovalNoticeRetiresNothing`) and documents it as a Known limit.

This is a watch with no relist. A Kubernetes informer that loses its watch ("resourceVersion too old") lists again and diffs the list against its cache.

## Design

### The relist as a marker in the notice channel

1. On `recovered` (the sink's report, `TransportAdapter` :1509 at 798120917, run from the adapter core's mailbox take), the adapter asks the keeper for a relist. The keeper has its own mailbox. The request goes to it through a **standing credit**, like `.joinVoided`'s (`KeeperCredits.postVoid`, :67). The credit means at most one request is outstanding, and a full keeper mailbox can't refuse it. It is posted with no await.
2. The keeper's mail step for that request (`KeeperMail.relistEntries`, handled in `handleMail`) re-arms the credit. It then posts one notice through the slot, `KeeperEntryNotice.listed([PlayerID: Epoch])`, a copy of the keeper's entry map (`players` → each entry's generation). The step changes no land or keeper state, so it is not an input and records nothing. Reevaluation keepers have no adapter and post nowhere (an empty slot).
3. The adapter's mail `.entriesListed(snapshot)` is handled like `.entryRemoved`, as one retire per stale binding. For every session bound `.entry(g)` to player p where `snapshot[p] != g`, the step emits `.retireSessionsOfEntry(p, g)` under `.entryRetires`. The existing retire then does its own checks: player and generation, current membership, the closing latch, `ownEntryLeaves`, and the in-step deferral (K4 of #1333's plan). An own leave's binding is skipped there as for a removal, so the relist never replaces a decided answer.

**Why this order is safe (a consistent cut).** The keeper posts every notice under the slot's lock, and the adapter's mailbox is FIFO. So `.listed` reaches the adapter after every notice the keeper posted before the relist step and before every notice it posts after. That is the Chandy–Lamport marker: the snapshot is a cut that agrees with the channel.
- A binding whose entry the keeper inserted **after** the relist step can't exist when `.listed` is stepped. The adapter binds a join in a step that first takes its mailbox, and by then `.listed` is ahead of the join's own answer.
- A binding to an entry that was **in** the snapshot is left alone.
- A removal **after** the snapshot is delivered as its own `.removed`. If that is refused too, the sink overflows again, and the next recovery relists again.

**Not taken: an adapter pull.** The flush would query the keeper's entries (an awaited request whose answer comes back as an adapter input). The answer has no order against the notices in flight, so it needs a ticket fence. Without one, it could retire a binding made after the read, or miss a removal posted between the read and the answer. The marker is ordered by construction.

**Liveness.** Each relist answers one recovery. If `.listed` is refused (the mailbox overflowed again), the sink overflows, the next take recovers it, and a new relist follows. The credit allows one request in flight, so an overflow storm makes one relist per recovery, not one per lost notice.

**Cost.** One map copy of the keeper's entries per recovery, O(players). A recovery follows only an overflow of a 1024-slot mailbox, which is rare by design.

### Work items (for a requirements table)

- **R1.** `KeeperMail.relistEntries`, its standing credit in `KeeperCredits` (armed at the keeper's start, re-armed by its consumer, dropped at the keeper's end, as `voidCredit`), and a nonisolated `requestEntryRelist()` on the keeper port (`AdapterKeeperPort`) that posts through it.
- **R2.** `handleMail`'s arm posts `.listed(snapshot)` through `entryNotices` (the slot), in the mail step. No `turn.run`, no queued input, no record.
- **R3.** `KeeperEntryNotice.listed([PlayerID: Epoch])`; the adapter's deliver arm maps it to `AdapterMachine.Mail.entriesListed`.
- **R4.** On the sink's `recovered` report, the adapter calls `keeper.requestEntryRelist()`. It runs in the core's mailbox take, with no await, and is idempotent through the credit.
- **R5.** `.entriesListed`'s step emits `.retireSessionsOfEntry(p, g)` for each stale `.entry(g)` binding. It reads the bindings the membership already holds, through the machine's read of the adapter's members or through an output the flush expands; implementation picks one and the review reads it. Nothing else changes in the retire.
- **R6.** Docs: remove the Known limit in `docs/core/failure-handling.md` and `docs/transport/README.md` and their `.zh-TW.md` twins, and say that a lost removal notice is retired after the mailbox recovers.
- **R7.** The cross-core invariant (below) as a permanent debug-only test helper, with its rows.

### What C-3 leaves for it

The relist needs, from #1333 plan rev 1.5:
- K2: the sink's `overflowed`/`recovered` episode and its report;
- K1: the slot's install, so the snapshot reaches only the bound adapter;
- K4: the retire and `ownEntryLeaves`.

It needs none of the fence that C-3 deletes. With one notice kind (W5), `.listed` is the second kind, and it is the relist's own.

## Pull requests

- **PR 1, the relist:** R1–R6 with T1–T7 and the mutants MR1–MR4, one commit per side (keeper: R1–R3; adapter: R4–R5; docs: R6). Cut after #1623 and #1333's C-3 merge.
- **PR 2, the invariant helper:** R7 and T8. It can ride in PR 1 if Review prefers one review. It is separate by default because `TurnMailbox.contentsForTesting` touches SwiftStateTurns and D3 waits on the maintainer.

## Tests

Each row is red first at the base (#1623 and C-3 merged), unless it says otherwise.

- **T1, the Known limit flips.** `lostRemovalNoticeRetiresNothing` becomes `lostRemovalNoticeIsRetiredAfterTheRelist`. The fill is refused, the keeper-only leave's removal is lost, the mailbox takes, the sink recovers, and the relist retires the session: one 4018, `sessionsRemovedByHost == 1`.
- **T2, a binding in the snapshot stays.** Two players, one lost removal: only the removed player's session is retired, and the other's binding and its frames are untouched.
- **T3, a binding after the snapshot stays.** The relist request is held at the keeper's mail step (a hold on `.relistEntries`). A new join for another player commits and its admission is held. The relist posts, the join's admission is released, and the new session is bound and not retired. This row pins the cut; it is green at the base only because no relist exists, so its red-first is a mutant that builds the snapshot in the adapter's flush instead (the pull).
- **T4, the snapshot is refused too.** The mailbox is filled again before `.listed` is posted. A second recovery relists, and the session is retired once.
- **T5, an own leave in flight.** The adapter's owed leave for p at g (its `ownEntryLeaves` mark) is in progress when `.listed`, without p, is stepped. The decided answer stays (the overflow's, with 1000), with no 4018. This is the relist's twin of #1623's `decidedAnswerOwedLeaveAcrossTheTeardown`.
- **T6, in a keeper step.** `.listed` is stepped by an in-step port call (depth > 0). The retire is deferred to a later adapter job, and the keeper's failure stays nil (#1623's H2 twin).
- **T7, after the land's latch.** A relist after the closing latch retires nothing.
- **T8, the cross-core invariant (#1626's P4) as the acceptance check.** This uses a debug-only helper that checks at every segment end of either core (`onBeforeCloseCheckForTesting`, installed on both). For each session the adapter binds to p at `.entry(g)`, one of the following holds:
  - (a) the keeper holds p's entry at g;
  - (b) `.removed(p, g)` (the adapter's `.entryRemoved`) is in the adapter's mailbox;
  - (c) `(p, g)` is in `deferredRetires`;
  - (d) `(p, g)` is in `ownEntryLeaves`;
  - (e) a relist is owed: the sink is `overflowed`, or the relist credit is spent (a request in the keeper's mailbox), or `.entriesListed` is in the adapter's mailbox. This is the survey's third case, "the drop recorded and a recovery pending".

  It needs `TurnMailbox.contentsForTesting`, debug only and package level, to read the adapter's mail (P4's `contentsForProbe`). It runs over two scenarios: #1069's keeper-only leave, and T1's lost notice, each also with a final check after the notices settle. Acceptance: zero violations at every segment end in both. At the base, the lost-notice scenario fails at the step after the recovery (case (e) no longer holds and nothing retires). That is P4's "lost final VIOLATION" line, now at the step that makes it.

  P4's caveat applies: a nested entry into a sibling core that takes the other core's mail (#1625) reads as a lost notice unless the check counts mail a sibling took as delivered. T8 runs on scenarios that make no such entry; if #1625's fix changes that, T8 gains the case.

**Mutants (for the cloud kit).**
- MR1: the adapter doesn't request the relist on `recovered`. Killed by T1 and T8.
- MR2: the snapshot is taken in the adapter's flush (the pull) instead of the keeper's step. Killed by T3.
- MR3: `.entriesListed`' step skips the own-leave check. Killed by T5.
- MR4: the relist request goes as plain mail instead of through the credit. Killed by a row where the keeper's mailbox is full when the adapter recovers. Plain mail is refused there and the relist is lost (T4's twin on the keeper's side).

## Decisions for Review

- **D1.** A keeper-pushed snapshot in the notice channel (the marker), over an adapter pull with a ticket fence. Recommended: the marker, because it is ordered by construction.
- **D2.** The request through a standing credit, over plain keeper mail. Recommended: the credit, because a full keeper mailbox can't lose the request.
- **D3.** T8's invariant helper stays in the test support permanently, debug only, as #1626's (d) recommends. It is the first cross-core invariant kept in the tree. #1626's survey has the maintainer's decision pending; if the maintainer declines (d), T8 runs as a single row instead of a helper other rows can install.

## Probes

- `Notes/plans/probes/2026-12-16-1622-relist/Q1-reach.sh`, output `Q1-reach.out`, git grep at #1623's head 798120917, no build. It finds everything the relist reuses:
  - the sink's `recovered` report (`KeeperEntryNotices` :137) and the adapter's arm (TA :1509);
  - `KeeperMail` (:715) and `.joinVoided`'s standing credit (`KeeperCredits` :50–:92, :147);
  - the keeper's entry writes in its runtime (insert `KeeperJoinFlow` :617, remove `LandKeeper` :5335, the clears);
  - the retire output (`AdapterMachine` :144, :593), `ownEntryLeaves` and `deferredRetires`;
  - the segment-end hook (`TurnActor` :1082) and the lost-notice row (:288).
- #1626's probe P4 (the controlled scheduling survey's part (d), on that PR's branch until it merges): the invariant's shape and its violation at the refused post. T8 is that probe made permanent, with cases (c)–(e) added.

Read, not run: the FIFO order of the slot's post into the adapter's mailbox (`KeeperEntryNoticeSlot.post` delivers under its lock, and the mailbox appends in order); that a keeper mail step can post through the slot (the join flow's insert posts from a step); that a mail step records nothing (`handleMail`'s other arms record nothing unless they queue an input). T3 and T8 run the first two.
