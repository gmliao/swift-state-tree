# #1069: a keeper-only leave unbinds the adapter's session (#1335 F4's last check, with #1586)

Status: rev 0.3.1, plan only (0.3.1: Review's four shoulds and the nit, with the second track's findings). The maintainer chose Branch A, close on retire, with its own close code (recorded on #1069); Branch B is dropped. The rejoin question is still pending; the plan assumes the host's obligation. Rev 0.3 is written against main 0bffd453b and checked against 2e (#1608) and #1609, which land in the same adapter area first. Earlier revisions: rev 0.2.1 wrote both branches of the close question; rev 0.2 folded a second reader's GO with five musts (a spike on main) and aligned with #1592 round 2; rev 0.1 was against main f74db384e.

## Problem

A host can change keeper membership behind the adapter (`keeper.leave(playerID:clientID:sessionID:)`). The keeper removes the entry and runs OnLeave, but the adapter keeps the session bound under the ended entry's ticket: every later frame passes the membership stamp check and is refused at the keeper's intake as `senderSuperseded`, and nothing tells the client (#1069).

P1 (verified, main f74db384e):

```
P1069 joined=s1 bound=true members=[s1] entry=(c1, s1, epoch 1)
P1069 after keeper-only leave: bound=true members=[s1] entry=nil leaves=1
```

## What exists

- The keeper already reports every entry removal to the adapter, in the step that made it: `KeeperEntryNotice.removed(player, generation)` (`LandKeeper.leaveBegin` → `behavior.entryNotices.post`), delivered as the adapter core's mail `.entryRemoved(player, generation)` through `KeeperEntryNoticeSink` (#546 row c).
- The adapter's machine reads it only as a fence for registrations: `entryMarks[player].retiredThrough` (`AdapterMachine.handleMail`). Nothing unbinds a session from it.

So #1069's option 1 ("tell the adapter") needs no new protocol: the notice is there, and its reader is in the turn core.

## Proposal

1. **The output and its key.** `handleMail(.entryRemoved(p, g))` also emits `.retireSessionsOfEntry(p, g)` for a new key `.entryRetires`, which the same step starts when it isn't live (`if !turn.isLive(.entryRetires) { _ = turn.start(.entryRetires) }`) and nothing ever ends while the adapter lives: the pattern of 1c-2c's `.joinAnswers`. There is no always-live key on main: `.land` is started only by a debug probe (AdapterMachine:372), and an output for a key that isn't live is dropped, counted in `droppedOutputs` (a second reader's spike hit exactly that). A row asserts `droppedOutputs` unchanged across a retire, as r31b does for the join answer.
2. **What the retire ends.** Its flush, in one segment, takes every session the membership coordinator holds under `SenderTicket.entry(g)` for `p` and runs the parts of `endSupersededSession` (TransportAdapter, `supersedeSessions`) that end a session's own state:
   - `failInTurnJoin(sessionID:reason:removeRecord: true)` with a new `JoinFlipError.removedByHost` (a public enum case, which needs no approval);
   - the session's inbound queue ended, its frames counted as dropped. Once #1609 lands this is `endInboundQueue(sessionID)`; until then it is `inboundAfterFlip`, dropped as the supersede drops it today.
     - **Pinning it (Review S1).** #1609's `sessionTicketSiteCensus` covers only the `renew` and `issue` sites. The retire's PR extends it to `sessionTickets.end(` sites: each must call `endInboundQueue` or be listed with its reason, as the census already does for the sites that can't hold a flipped queue.
     - **A row too:** a drain held mid-dispatch when the retire runs. The frame it popped is dropped at its entry check; the frames still queued are counted as dropped.
     - **Name drift:** the census names `joinEndBind`, which 2e deletes (`bindJoin` takes its place). Whichever of #1609 and 2e merges second renames it.
   - `invalidateMembership`, `unregisterSession`;
   - `sessionTickets.end`, the lag state's end (`.lagEnd`), `connectionGenerations` removed;
   - `endedSessions`, `memberJoinAttempts` removed;
   - a router answer still owed is taken first, as the supersede takes it (#1451), so it is answered exactly once. Its frame: the router prebuilds a supersede's JOIN_DENIED before the admission (`JoinAttemptEnd.supersededAnswer`, JoinTimeout.swift:256); the retire needs its own denial, so the router prebuilds a second one (`removedAnswer`) with `removedByHost` at the same point, sent with the close as one writer element as the supersede's is (#1443);
   - the close: **4018 `removedByHost`**, reason "removed by the host", the same 500 ms close grace as `superseded`, behind the frames queued for the session (`closeSessionBehindQueuedFrames`, as the supersede). A client doesn't rejoin on it by itself: the host removed the player and decides whether it comes back. **4018 is free:** see P2.
3. **The player's own state.** When the retired session was the player's last, the flush also runs `clearPlayerStateIfLastSession(p)` (sync caches, per-player tables, the sync stream's clear, the initial-sync mark, the slot): a supersede doesn't (its player has the new session), and the spike used it. A player with another session bound keeps its state.
4. **Idempotent by generation.** The adapter's own leaves and disconnects and a takeover's kick have already unbound the session before the notice is stepped, so the flush finds no session under `.entry(g)`; a newer entry of the player is untouched. The spike: with the adapter's disconnect first, the retire found nothing; with the notice held while the adapter disconnects, and in the other order, one end and one OnLeave either way; with g1's notice held while p1 rejoined under g2, s2 stayed bound, and a mutant without the generation compare unbound s2 while the keeper still had p1. That mutant's red is a kept row.
5. **Out of scope.** An `.unfenced` binding (`registerSession`'s, which carries no entry generation) isn't retired: no notice names it.
6. **Against 2e's cell (#1608).** The retire ends the session's ticket, but it never removes the join answer's record: in 2e only the answer's decision removes that record (a precondition). This is the same as the supersede, which 2e already meets.
   - A decision after the retire reads the ticket as not current, so it lands in the `retired` cell.
     - **Its answer:** the flipped answer comes first; otherwise the waiter's failure, `removedByHost` from `failInTurnJoin`.
     - **Its owed leave by generation:** it finds the entry already gone and is dropped, counted as `notFound` once #1611 lands, with no second OnLeave.
   - A row holds the retire between the admission and the decision (`.joinAnswerStep`). It expects one answer, one 4018 close, one OnLeave and the router's denial at most once.
7. **Phase.** The retire lands after 2e (#1608) and #1609, which touch the same adapter code; its PR rebases on both.

**A lost notice (Review S2).** `KeeperEntryNoticeSink` counts a refused post as `overflowed`. Recovery raises the sink's generation, so stale *reads* can't bind. A lost `.entryRemoved` is never re-derived, though, so its session keeps #1069's bug. That is a watch gap without a relist (Kubernetes' list-watch after "resourceVersion too old"). The fix is a relist: after `recovered`, the keeper posts a snapshot of its current entries (player → generation) in a step of its own, and the adapter retires every binding whose `.entry(g)` isn't in it. That needs a new notice kind on the keeper's side, so it isn't in PR 1. Instead:
- **PR 1:** a **Known limit**, named in the docs' 4018 paragraph, and a row that pins today's outcome. With `.entryRemoved` refused by a full mailbox, the session stays bound, and frames after the recovery are refused one by one.
- **A follow-up issue for the relist, filed with PR 1.** Its row flips the pinned outcome: the session retires after the recovery.

Rows (red first on main): P1 kept (the session unbound after a keeper-only leave, its next action not refused one by one); a newer entry of the player untouched (red under the no-generation-compare mutant); the adapter's own disconnect before and after the notice (one end, one OnLeave); the router's owed answer taken once; the player's state cleared when the session was its last; `droppedOutputs` unchanged across the retire; a notice overflow (a missed notice can't retire, and a read after the recovery doesn't either).

### The same rule as #1592, from the other side

#1592 round 2 adds `leaveEntryOrIdentity(playerID, generation, clientID, sessionID)` for the adapter's disconnect: the keeper leaves the entry of that generation whatever IDs it carries, and an entry that moved on goes through the identity checks with the plan's IDs, decided in the keeper's own step. The fallback is there because the disconnect is a keeper call and the keeper's entry can move under the adapter (a host's keeper-only leave and rejoin under the session's own IDs moves it to a new generation).

The retire uses **no identity fallback**: it calls no keeper; it ends the adapter's own binding, which names exactly one entry (`SenderTicket.entry(g)`). A fallback by IDs would retire a binding the notice doesn't name.

One interaction to pin. #1592's R2 (`rejoinedEntryUnderTheSameIDsIsLeftByDisconnect`): a host's keeper-only leave and rejoin under s1's own IDs, then s1's disconnect leaves the new entry (main: `players=0`; #1592's numbers, read, not re-probed here). With the retire, g1's removal unbinds s1 before g2's insert is stepped, so the later disconnect finds no member and leaves nothing: the g2 entry would stay (`players=1`). A second reader probed it on #1592's 6e86d42ed with a throwaway retire spike (2 s caps):
- the retire as written: R2 ends at `players=1 entry=(c1, s1, epoch 2) 2j/1l`, the epoch-2 entry stays;
- the retire with a kept identity (the retire records (player, client), and the disconnect leaves by identity with the recorded client and s1): R2 `players=0 entry=nil 2j/2l`; R3 (cx, s9) and R3b (c1, s9) are not left; R0 stays `1j/1l` with no second OnLeave.

**The decision: Branch A, close on retire.** The retire closes the session with 4018 after ending its state. The connection's disconnect then finds no member and leaves nothing.

That changes #1592's R2. A host's keeper-only rejoin under the session's own IDs (`rejoinedEntryUnderTheSameIDsIsLeftByDisconnect`, LeaveByEntryGenerationTests.swift:51) is the host's to leave, as `registerSession`'s contract says. The retire's PR changes R2's expectation from `players=0, 2j/2l` to `players=1, 2j/1l`, renames the row to say the rejoined entry stays, and names the change in its body. The spike's numbers for this branch are quoted above.

Branch B (keep the connection open and record a detached identity) is dropped with the decision; rev 0.2.1 has it.

## #1586, the neighbour

#1586 is fixed by #1592 (55a2570a0: the disconnect leaves by the entry's generation, then by identity in the same step). It was the same seam seen from the other side, but the notice doesn't cover it: the keeper's identity leave drops the mismatched client, so nothing is removed and no notice is posted. Its fix is on the adapter's side: the disconnect's leave already knows the member's entry generation (`LeavePlan.memberEntry`, read before the membership goes) but leaves by IDs when no attempt is in flight (`keeperLeave`). Leaving by that generation (`leaveEntry`) whenever it is known removes the identity compare. Both fixes rest on one rule: the keeper's leave and the adapter's binding name the entry by its generation, never by the IDs.

## Open questions

- ~~Close the unbound session, or leave it connected?~~ Decided: close, with 4018 (Branch A).
- **Pending, with the maintainer, and half moot under Branch A (Review S3):** a host's keeper-only *rejoin* under the same IDs (#1069's "Reach"). Rebinding is moot: the retire has closed the connection, so there is nothing to rebind. What stays is an entry with no session (R2's `players=1`) that only the host's leave removes. While it stays, the land never reaches its empty-room destroy. The plan keeps this **the host's obligation** (`registerSession`'s contract). PR 1 says so in one sentence in the 4018 doc paragraphs (`failure-handling.md`, `transport/README.md`, their `.zh-TW.md` twins) and in `keeper.leave`'s and `registerSession`'s doc comments: a keeper-only rejoin's entry is the host's to leave, and it keeps the land from emptying.

## Pull requests

- **PR 1, the retire (Part of #1069; after #1608 and #1609):**
  - **adapter:** the `.entryRemoved` reader's output and its key, and the flush (§Proposal 1–4);
  - **API:** `SessionClose.Code.removedByHost` (4018) and `JoinFlipError.removedByHost`, both additive public enum cases and named in the PR's Public API list;
  - **router:** the `removedAnswer` it prebuilds;
  - **SDK (Review S4):** a `REMOVED_BY_HOST_CLOSE_CODE` constant, with the same contract as 4017's: the app is told once, a pending action fails with `ConnectionClosedError` carrying 4018, and the SDK opens no new socket. Its doc says not to rejoin by itself, since the host removed the player. A TS test mirrors 4017's (`runtime-row-addressing.test.ts:228`). The SDK reconnects on no close code today; the test pins that for 4018;
  - **docs:** the 4018 line in `docs/core/failure-handling.md`, `docs/transport/README.md` and their `.zh-TW.md` twins;
  - **tests:** R2's changed expectation; §Proposal's rows, red first on main; the 2e row (§6); the held-drain row and the census's `end(` sites (S1); the lost-notice row (S2); the TS 4018 test (S4).
  - Full track: adapter membership and its core.
- **The rejoin answer:** if it is "rebind", that change is a follow-up PR; if it is "host's obligation", nothing more.

## Probes

P2 (rev 0.3): close codes in use, by `git grep`, no build. It ran at 60617c830, which is main 0bffd453b plus this plan's commit and changes no source file. The server uses 4008 and 4010–4017; 4009 and 4015 are unassigned; 4012 and 4013 are reserved. The SDK names 4013, 4016 and 4017. 4018 is used nowhere, so it doesn't collide.


Probes: P1 — `Notes/plans/probes/2026-12-15-1069-keeper-only-leave/P1-keeper-only-leave.swift`, output `P1-keeper-only-leave.out`, main f74db384e: the session stays bound after a keeper-only leave.

Probes: none — rev 0.2.1 quotes a second reader's relayed throwaway run on #1592's 6e86d42ed (the retire as written and with a kept identity, R0/R2/R3/R3b, 2 s caps), as it does its earlier spike on main; rev 0.2 folds a second reader's throwaway spike on main (its numbers quoted in §Proposal 4) and #1592's own rows (read); no probe file was added.


Probes: P2 — `Notes/plans/probes/2026-12-15-1069-keeper-only-leave/P2-close-codes.sh`, output `P2-close-codes.out` (`git grep`, no build). Rev 0.3 also reads three things by `git show`: #1609's head 6201a75cd (`endInboundQueue` on every session end, and its census row); 2e's 25af9596b (the answer's record removed only by its decision; `endSupersededSession`); and #1592's R2 row on main.

Probes: none — rev 0.3.1 folds Review's read: S1 reads #1609's `sessionTicketSiteCensus` at 6201a75cd (`git show`: `renew`/`issue` sites only, `joinEndBind` named); S2 reads `KeeperEntryNotices.swift` (`overflowed`/`recovered`) on main; S4 reads the SDK's 4017 test and `git grep -i reconnect sdk/ts/src` (no reconnect by close code); no new probe file.
