---
title: "A nonisolated async call that leaves the actor is a suspension point: check a ticket taken before it, never a value read after"
module: SwiftStateTreeTransport
date: 2026-12-03
problem_type: bug_class
component: inbound-routing
symptoms:
  - "A frame from a session that left is applied as the player that joined next under the same session ID"
  - "A reconnected session gets an answer to a request its previous connection sent"
  - "A staleness check that reads its expected value in the same segment never fails"
root_cause: nonisolated_async_helper_hops_off_the_actor_and_the_handler_re_reads_by_key
resolution_type: design_rule
severity: high
tags:
  - reentrancy
  - actor
  - nonisolated
  - executor-hop
  - ticket
  - session
related:
  - "#1039"
  - "#1033"
  - "#546"
---

# A nonisolated async call that leaves the actor is a suspension point: check a ticket taken before it, never a value read after

## Problem

`TransportAdapter.dispatchInbound` called `MessageRoutingTable.route(_:from:to:)`, a nonisolated `async` function on a `Sendable` struct, and `route` called back into the adapter's `handlePlayerMessage`. There is no `await` on adapter state in between, but the call itself leaves the adapter's executor (SE-0338: without `NonisolatedNonsendingByDefault`, a nonisolated async function runs on the generic executor), and the handler hops back. Other adapter work runs in that window. `handlePlayerMessage` then looked the sender up by session ID, so a leave plus a join under the same ID in the window made the old frame the new player's input (#1039).

The handler did have a check: `isSessionCurrent(sessionID, expected: sessionVersion)`. But it read `sessionVersion` from the coordinator in the same segment, so it compared the current value with itself.

## Root cause

- A call from an actor into a nonisolated `async` function that leaves the actor (not `nonisolated(nonsending)`, and no `NonisolatedNonsendingByDefault` in the module, as here) is a suspension point even when the callee touches nothing, and the doc comment that said "no actor hopping" was wrong.
- An "expected" value read after the suspension is not a ticket.
- The membership version counts per player, so a version alone doesn't identify a membership: p2's first join under a reused session ID has the version p1's join had.

## Fix

`dispatchInbound` reads the sender in the segment that takes the frame, before the routing call: an `InboundSender`, its `MembershipStamp` (player and version) and its client ID. `route` passes it through. `handlePlayerMessage(_:from:admittedAs:)` drops the frame unless the session's current stamp equals the captured one, and then uses the captured player and client instead of reading them again. The client event's error reply, sent after the keeper's await, is checked against the same stamp in the segment that enqueues it. A ticket is preferred over `isolated TransportAdapter` on `route`: `isolated` removes the hop, but a test can't hold inside a window that no longer exists without adding an `await` that reopens it. A later `await` in `route` would also bring the bug back unnoticed. The ticket guards any suspension in between.

## Prevention

- Treat a call from an actor into a nonisolated `async` function that isn't `nonisolated(nonsending)`, in a module without `NonisolatedNonsendingByDefault` (this package today), as an `await` that lets other actor work run. Not a hop: a `nonisolated(nonsending)` function, a function with an `isolated` parameter given the actor (`HoldPoints.at` takes `#isolation`), an actor-isolated closure. If the callee calls back into the actor, the callback needs a ticket taken before the call.
- A staleness check needs its expected value from before the suspension. If the expected value and the current value are read in the same segment, the check is a tautology. Look for that pattern when reviewing an existing check.
- Compare the whole identity, not a counter that is only unique within a sub-key (here: per player). Under a reused outer key (a session ID), counters from different sub-keys collide.
- Test with a hold right after the ticket is taken, before the call that leaves the actor (here `.inboundRouteCall`). Change the keyed state while it holds, and use a different sub-key (another player), so a version-only check fails too. A capture moved later, past the hold, then sees the new state and the test fails.
- A hold only at the callee's re-entry point (here `.playerMessageRouted`, at the handler's entry) can't tell where the ticket was taken: a ticket read inside the callee, after the hop and before it calls back, is read before that hold too, so the test passes with the ticket in the wrong place (a mutant moving the read into the callee survived, #1039). Keep it only as a second variant, for a lookup by key alone at the re-entry.
- Every reply sent by key after an await in the handler needs the same check, in the segment that sends it: #1039's client-event error reply went by session ID after the keeper's await.
