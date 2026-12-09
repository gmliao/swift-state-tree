---
title: "A replace-at-new-owner fix has three parts: the writer, every reader with a fallback, every queued removal by key"
module: SwiftStateTreeTransport (router, adapter)
date: 2026-12-09
problem_type: logic_error
component: transport-session-identity
symptoms:
  - "a connection with no authentication joins as the player of an earlier connection's token"
  - "a join reply and a first sync for another player reach an unauthenticated connection"
  - "after a disconnect the router keeps a session bound that the adapter no longer has"
root_cause: state_keyed_by_a_reusable_id_fixed_at_the_writer_only
resolution_type: code_fix
severity: high
tags:
  - reentrancy
  - identity
  - session-id-reuse
  - cache
related:
  - "#1159"
  - "#1165"
  - "#1040"
---

# A replace-at-new-owner fix has three parts

## Problem

The router and the adapter each cached a session's authentication by session ID and wrote it
only when a connect carried one. A connection that reused an ID with no authentication
inherited the earlier connection's player (#1159).

The first fix changed the writer: a connect overwrites the cache, nil included. Review showed
that this left the defect reachable on the routed path:

- **A reader with a fallback.** The router passed its own (now correct) value to the
  adapter's `preparePlayerSession`, which read `authInfo ?? cache`. The router's nil fell
  through to the adapter's copy, and the adapter's copy was still the earlier connection's.
- **Two holders that don't end together.** The router drops its copy in the disconnect's own
  segment and forwards the adapter's disconnect from a Task; the adapter drops its copy when
  that forward runs in its membership queue. In between, a reused ID finds one holder cleared
  and the other not.
- **A queued removal by key.** That forwarded disconnect, when it ran after the reused ID had
  joined, removed the new connection's membership: the router kept the session bound and the
  keeper kept the player, with no session behind it.

## Fix

- The writer: a connect replaces the cached value, in the segment of the connect's other
  writes (before the router's await).
- The reader: the router's call takes no fallback. Its value is the session's authentication.
- The queued removal: the forward carries the connection it was made for, and the adapter
  doesn't admit a join on an ID that an earlier connection still holds there. This holds
  when the transport reports a connection generation and the router has read it by the time
  of the join. Without one (no generation at all, or a join during the connect's await) the
  removal is still by key (#1040).

## The rule

When state is keyed by an ID that a later owner can reuse, "overwrite at the new owner's
start" is one of three parts. List all three before writing the fix:

1. every writer (the start event overwrites, absent values included);
2. every reader that falls back to another copy when its own value is absent: absent can be
   the new owner's true value;
3. every removal by that key that can still be queued when the new owner starts.

Two holders of a copy must end in one segment, or be treated as two caches with their own
part 2 and part 3. "Nothing can reach the stale entry" needs the segment that removes it named,
for each holder.

## Test

Hold the second holder's removal (here the router's forwarded disconnect, at a hold point
before it reaches the adapter) and start the new owner inside the hold. Assert the identity
that was admitted, and the state after the held removal has run.
