---
title: "A stop that walks a map misses the work that has left the map and hasn't finished"
module: SwiftStateTreeTransport
date: 2026-12-23
problem_type: bug_class
component: transport-stop
symptoms:
  - "shutdown() returns while a session still has no 1001"
  - "a close code is missing when the row reads it, now and then, under load"
  - "a cut session's close arrives after the host's shutdown returned"
root_cause: stop_walks_a_map_that_in_flight_work_already_left
resolution_type: code_fix
severity: medium
tags:
  - shutdown
  - close
  - reentrancy
  - stop
  - await
related:
  - "#1788"
  - "#1791"
---

**Problem.** `WebSocketTransport.closeSession` took the session's queue out of `sessionQueues`, then awaited the delegate's disconnect work, and only then closed the connection. `stop(closingWith:)` closes "every connection still held" by walking `sessionQueues`. When the stop ran inside that await, the session was in neither place. The map no longer had it, and its close hadn't been made yet, so the stop skipped it. A host shutdown then returned before a cut session's 1001: the sessions step's task, which the host no longer waits for after its deadline, made the close later.

**Root cause.** An actor function that removes an entry and then awaits leaves a window where the work is neither "in the map" nor "done". A second function that treats the map as the list of everything still to do (a stop, a drain, a teardown) misses it. The missing piece is a record of work in flight from the removal until it is finished.

**Fix.** `closeSession` records its decided close (`closesOnTheirWay`, keyed by session ID and connection generation) in the same segment as the removal. It makes the close only if the entry is still there, and removes the entry, by its key, when the close has been made. The stop takes the waiting entries in its first segment and makes them with their own code. For one being made, it waits until it has been made. It delivers no second disconnect.

**Prevention.**
- When a function removes an entry and then awaits before finishing the work, ask who else walks that map to find "what is left". If anything does, keep a record of the in-flight work until it ends, keyed by the instance (generation), not by the ID alone.
- Pin the window with a hold at the await, not with timing. Here a router hold at `.disconnectEntry` made the miss 5 of 5 (`GracefulShutdownTests` › "a cut session whose close is on its way…"). `TransportStopClosesOnTheirWayTests` pins the code, the single close, the wait for a close being made, and the key by generation.
