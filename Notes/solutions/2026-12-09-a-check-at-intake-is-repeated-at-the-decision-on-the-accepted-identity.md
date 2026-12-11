---
title: "A check at an intake is repeated at the decision, on the identity the decision accepted; a fence that becomes a refusal needs every exit traced"
module: SwiftStateTree (keeper join)
date: 2026-12-09
problem_type: logic_error
component: keeper-join
symptoms:
  - "a refusal added at a join's intake doesn't hold when a CanJoin handler maps the session to another player"
  - "the same refusal doesn't hold when the refused condition appears while the join's resolvers run"
  - "tests that build the session themselves pass; nothing tests the flag a wire join gets"
root_cause: check_on_one_side_of_an_await_and_on_the_requested_key_only
resolution_type: code_fix
severity: high
tags:
  - reentrancy
  - time-of-check-time-of-use
  - join
  - takeover
related:
  - "#1097"
  - "#1160"
  - "#1129"
  - "#1247"
---

# A check at an intake is repeated at the decision, on the accepted identity

## Problem

Step 6 of #1097 refuses a join that only names a player when that player is already in the
land (`JoinError.alreadyJoined`). The first form (#1160 at its first head) checked this at the
join's intake, on the player the session names. Review found two ways past it:

- **A mapping handler.** CanJoin may accept the join as another player
  (`.allow(playerID:)`). Intake looked up the name the session gave and found nothing; the
  decision then kicked the accepted player's session.
- **The await.** CanJoin's resolvers run between intake and the decision. A join that passed
  intake while the player was absent kicked a player who joined during those resolvers.

The decision did repeat a check, but only half of it (the active-attempt half), so the two
sites had already drifted in the change that introduced them.

Since #1309 (2026-12-11) CanJoin allows or denies only, so a join joins as the player it
requested and the mapping half of this entry is history. The await half and the rule stand.

## The rule

- A check added at an intake is **repeated at the decision**, in the segment that acts, **on
  the identity the decision uses**, whenever an await or a mapping lies between the two. The
  intake's copy is an early refusal that saves work; the decision's copy is the guard. This is
  the time-of-check to time-of-use gap, and CLAUDE.md § Reentrancy for the await.
- **One function for both sites**, taking the identity as its argument, so they can't drift.
- **A fence that becomes a refusal needs its every exit traced.** `latestJoinArrivals` was a
  fencing token: a leaked one only lost a comparison. Once "a token exists" refuses a join, a
  token left behind refuses that player for the land's life. Trace every exit of the thing
  that owns the token, and pin it with a case (an attempt that fails after publishing its
  token leaves none).
- **Test where the real input gets its flag.** Cases that build the session themselves show
  the keeper's rule, not that a wire join reaches it with the right flag. A rule switched by a
  field needs a case at the place that sets the field (`preparePlayerSession`), on a land that
  says nothing about the rule, through both wire paths, and for each error mapper.

## What was done

- `refusesUnverifiedJoin(_:_:of:)` is called at intake with the session's player and at the
  decision with the accepted player, before the attempt's token is published.
- Cases: an alias land without the opt-in, a join held in its CanJoin resolver while the player
  joins, a failed attempt leaving no claim, a land with no `AccessControl` block, and wire
  cases on the router and the adapter's own join path.
- `AdapterErrorMapping.mapJoinFailure` gained the arm for the new error: a new error case
  needs every mapper, not only the one with an exhaustive switch. #1199 then made the two one
  switch, `AdapterErrorMapping.joinErrorResponse`, used by the router and the adapter's join
  path, so a new case fails to compile until both paths answer it.

## How to check a new refusal

1. Find the act the refusal protects (here: the kick). Is the check in that segment, on that
   key? If an await or a mapping sits between the check and the act, repeat it at the act.
2. List the state the refusal reads. For each field, who clears it, on every exit?
3. Find where a real request gets the input the rule switches on, and test there.
4. Grep every mapper of the error type for the new case; a `default` arm hides a missing one.

## Recurrence: the reserved system IDs (#1062, #1247)

The first form of #1247 refused the reserved `_system` IDs on both wire paths, on the player
the request named (the token's, else the requested one). Review found three ways past it, all
on the identity the join is admitted under rather than the one it asked for:

- a CanJoin handler mapping the client's name to `_system` (`.allow(playerID:)`, removed by
  #1309);
- a host's `createGuestSession` returning `_system`;
- a prebuilt `PlayerSession` passed to `performJoin` / `admitJoin`.

The fix follows the rule above: the wire check stays as the early refusal, `admitJoin` checks
the session it was given, and the adapter's resolved-join hook (`refusesResolvedJoinIsolated`,
#234), which the keeper's admission calls with the resolved player before any kick or insert,
is the guard. All three sites call one function, `reservedSystemIDRejection`.
