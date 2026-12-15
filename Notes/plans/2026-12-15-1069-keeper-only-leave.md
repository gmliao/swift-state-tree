# #1069: a keeper-only leave unbinds the adapter's session (#1335 F4's last check, with #1586)

Status: rev 0.1, first cut, plan only. Against main f74db384e.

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

## Proposal (first cut)

1. `handleMail(.entryRemoved(p, g))` also emits an output `.retireSessionsOfEntry(p, g)` (on a key that is always live, as `.decideJoinAnswer` is), in the mail's step.
2. Its flush ends, in one segment, every session the membership coordinator holds under `SenderTicket.entry(g)` for `p`: the same ending as a takeover's `supersedeSessions` (invalidate the stamp, unregister, end its own state), then closes it with a reason, or leaves it connected and unjoined (a decision for the maintainer).
3. Idempotent by construction: the adapter's own leaves and disconnects, and a takeover's kick, already unbound the session before the notice is stepped, so the flush finds no session under `.entry(g)` and does nothing. The ticket compare is by generation, so a newer entry of the same player (a rejoin) is untouched.

Rows (red first on main): P1 as a kept row (unbound, and its next action is not refused one by one); a keeper-only leave while a newer entry of the player is bound (untouched); the adapter's own disconnect (no second ending, nothing closed twice); a notice overflow (the sink's recovery: a missed notice can't unbind, and a later read must not either).

## #1586, the neighbour

#1586 (a direct join with a client ID that isn't the transport's is never left by its disconnect) is the same seam seen from the other side, but the notice doesn't cover it: the keeper's identity leave drops the mismatched client, so nothing is removed and no notice is posted. Its fix is on the adapter's side: the disconnect's leave already knows the member's entry generation (`LeavePlan.memberEntry`, read before the membership goes) but leaves by IDs when no attempt is in flight (`keeperLeave`). Leaving by that generation (`leaveEntry`) whenever it is known removes the identity compare. Both fixes rest on one rule: the keeper's leave and the adapter's binding name the entry by its generation, never by the IDs.

## Open questions

- Close the unbound session (with which close code), or leave it connected and unjoined so the client can join again?
- Does a host's keeper-only *rejoin* under the same IDs (#1069's "Reach", answered by `registerSession`'s contract) want the inserted notice to rebind, or stay a host obligation?

## Pull requests

Pull requests: none — first cut, plan only; the cut into pull requests follows the maintainer's two answers.

## Probes

`Notes/plans/probes/2026-12-15-1069-keeper-only-leave/P1-keeper-only-leave.swift`, output `P1-keeper-only-leave.out`, main f74db384e: the session stays bound after a keeper-only leave.
