# #1069: a keeper-only leave unbinds the adapter's session (#1335 F4's last check, with #1586)

Status: rev 0.2.1, plan only (both branches of the close question written; the answer picks one). Rev 0.2: Rev 0.2 folds a second reader's GO with five musts (a spike on main, below) and aligns with #1592 round 2 (`leaveEntryOrIdentity`). Rev 0.1 against main f74db384e.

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
   - `failInTurnJoin(sessionID:reason:removeRecord: true)`, with a reason for a keeper-only removal (a new `JoinFlipError` case or `.superseded`; the maintainer's close question decides);
   - the inbound drain dropped (`inboundAfterFlip`), counted as for a supersede;
   - `invalidateMembership`, `unregisterSession`;
   - `sessionTickets.end`, the lag state's end (`.lagEnd`), `connectionGenerations` removed;
   - `endedSessions`, `memberJoinAttempts` removed;
   - a router answer still owed is taken first, as the supersede takes it (#1451), so it is answered exactly once;
   - the close (or not): pending the maintainer's question. A supersede closes with 4017 behind the queued frames; a keeper-only leave would close with its own code, or leave the connection open and unjoined.
3. **The player's own state.** When the retired session was the player's last, the flush also runs `clearPlayerStateIfLastSession(p)` (sync caches, per-player tables, the sync stream's clear, the initial-sync mark, the slot): a supersede doesn't (its player has the new session), and the spike used it. A player with another session bound keeps its state.
4. **Idempotent by generation.** The adapter's own leaves and disconnects and a takeover's kick have already unbound the session before the notice is stepped, so the flush finds no session under `.entry(g)`; a newer entry of the player is untouched. The spike: with the adapter's disconnect first, the retire found nothing; with the notice held while the adapter disconnects, and in the other order, one end and one OnLeave either way; with g1's notice held while p1 rejoined under g2, s2 stayed bound, and a mutant without the generation compare unbound s2 while the keeper still had p1. That mutant's red is a kept row.
5. **Out of scope.** An `.unfenced` binding (`registerSession`'s, which carries no entry generation) isn't retired: no notice names it.
6. **Phase.** After 1c-2c (#1588: `.joinAnswers` and a mail case in the same `handleMail`, and the membership code) and 2d (the lanes).

Rows (red first on main): P1 kept (the session unbound after a keeper-only leave, its next action not refused one by one); a newer entry of the player untouched (red under the no-generation-compare mutant); the adapter's own disconnect before and after the notice (one end, one OnLeave); the router's owed answer taken once; the player's state cleared when the session was its last; `droppedOutputs` unchanged across the retire; a notice overflow (a missed notice can't retire, and a read after the recovery doesn't either).

### The same rule as #1592, from the other side

#1592 round 2 adds `leaveEntryOrIdentity(playerID, generation, clientID, sessionID)` for the adapter's disconnect: the keeper leaves the entry of that generation whatever IDs it carries, and an entry that moved on goes through the identity checks with the plan's IDs, decided in the keeper's own step. The fallback is there because the disconnect is a keeper call and the keeper's entry can move under the adapter (a host's keeper-only leave and rejoin under the session's own IDs moves it to a new generation).

The retire uses **no identity fallback**: it calls no keeper; it ends the adapter's own binding, which names exactly one entry (`SenderTicket.entry(g)`). A fallback by IDs would retire a binding the notice doesn't name.

One interaction to pin. #1592's R2 (`rejoinedEntryUnderTheSameIDsIsLeftByDisconnect`): a host's keeper-only leave and rejoin under s1's own IDs, then s1's disconnect leaves the new entry (main: `players=0`; #1592's numbers, read, not re-probed here). With the retire, g1's removal unbinds s1 before g2's insert is stepped, so the later disconnect finds no member and leaves nothing: the g2 entry would stay (`players=1`). A second reader probed it on #1592's 6e86d42ed with a throwaway retire spike (2 s caps):
- the retire as written: R2 ends at `players=1 entry=(c1, s1, epoch 2) 2j/1l`, the epoch-2 entry stays;
- the retire with a kept identity (the retire records (player, client), and the disconnect leaves by identity with the recorded client and s1): R2 `players=0 entry=nil 2j/2l`; R3 (cx, s9) and R3b (c1, s9) are not left; R0 stays `1j/1l` with no second OnLeave.

The maintainer's close-or-keep-open answer picks one branch:

**Branch A, close on retire.** The retire closes the session (its code chosen with the answer) after ending its state. The connection's disconnect then finds no member and leaves nothing, so a host's keeper-only rejoin under the session's own IDs is the host's to leave, as `registerSession`'s contract says for a keeper-only rejoin. #1592's R2 changes its expectation to `players=1` (the rejoined entry stays) and names the change; the retire's PR carries it.

**Branch B, keep open, keep the identity.** The retire leaves the connection open and unjoined, and records a detached identity for the session: (player, client), so the session's disconnect still leaves by identity (`leaveEntryOrIdentity` with no generation, the recorded client and the session's ID). R2 stays green (the numbers above).
- **k1:** the record is keyed by session and connection generation (#911), so a later connection under the session ID can't take it, and the teardown's sweep drops every record.
- **k2:** it is an identity leave: a host's rejoin under the same IDs on a new connection is left by the old connection's disconnect, the same trade #1592's fallback makes.

## #1586, the neighbour

#1586 (a direct join with a client ID that isn't the transport's is never left by its disconnect) is the same seam seen from the other side, but the notice doesn't cover it: the keeper's identity leave drops the mismatched client, so nothing is removed and no notice is posted. Its fix is on the adapter's side: the disconnect's leave already knows the member's entry generation (`LeavePlan.memberEntry`, read before the membership goes) but leaves by IDs when no attempt is in flight (`keeperLeave`). Leaving by that generation (`leaveEntry`) whenever it is known removes the identity compare. Both fixes rest on one rule: the keeper's leave and the adapter's binding name the entry by its generation, never by the IDs.

## Open questions

- Close the unbound session (with which close code), or leave it connected and unjoined so the client can join again?
- Does a host's keeper-only *rejoin* under the same IDs (#1069's "Reach", answered by `registerSession`'s contract) want the inserted notice to rebind, or stay a host obligation?

## Pull requests

Pull requests: none — first cut, plan only; the cut into pull requests follows the maintainer's two answers.

## Probes

Probes: none — rev 0.2.1 quotes a second reader's relayed throwaway run on #1592's 6e86d42ed (the retire as written and with a kept identity, R0/R2/R3/R3b, 2 s caps), as it does its earlier spike on main; rev 0.2 folds a second reader's throwaway spike on main (its numbers quoted in §Proposal 4) and #1592's own rows (read); no probe file was added.


`Notes/plans/probes/2026-12-15-1069-keeper-only-leave/P1-keeper-only-leave.swift`, output `P1-keeper-only-leave.out`, main f74db384e: the session stays bound after a keeper-only leave.
