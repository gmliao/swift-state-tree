---
title: "One record in place of several tables: each table's write keeps its own condition"
module: SwiftStateTreeTransport
date: 2026-12-09
problem_type: bug_class
component: join-membership-queue
symptoms:
  - "After several per-session tables are folded into one record, a value one of them always wrote is missing for some callers"
  - "A player's slot is kept after a failed takeover, only for joins made without a router attempt number, and only on a land that maps the requested player to another"
  - "A record that should have stopped counting still refuses or pins something until its last reader runs"
root_cause: a_guard_serving_one_reader_gates_another_readers_write
resolution_type: code_fix
severity: medium
tags:
  - refactoring
  - state
  - guard
  - join
  - review
related:
  - "#1097"
  - "#1190"
---

## Problem

The join queue split (#1190) replaced three adapter tables (the expected admissions, the joins in flight, the slots kept for a takeover) with one record per join attempt. Two of the review's findings were the same mistake in two places.

- The function that answers the keeper's stale check also writes the player CanJoin resolved onto the record, for the slot's rule. Its guard was `record is started, and has an attempt number`, because the stale check needs the number. A join with no number returned before the write. On main the slot table was written whatever the number.
- A disconnect marked the record as left only when it was `started`, because only then is there a join to cancel. An `admitted` record stayed live until its end item, and meanwhile refused an older attempt as stale and kept the slot.

## Root cause

Each old table had its own writers, each with its own condition. Folded into one record, two writes ended up behind one guard, and the guard was the stricter reader's. Nothing failed in the common path (routed joins always carry a number; a disconnect usually finds a `started` record or none), so the cases written from the old tests stayed green.

A third one came with the fix itself. The closes read the connection's generation from a table that has nothing for a session before its registration, so a fallback to the record's generation was added. The record outlives its connection (it stays until its end item), and the fallback read it whether or not it was live: after a reconnect under the same ID, a land failure's close carried the gone connection's generation and the transport dropped it. The two fences fixed in the same round already read the record's liveness for that reason; the new function next to them didn't.

## Fix

The fallback reads the record's generation only while the record is live. Each write is under its own condition again: the resolved player is written for every started record and only the stale check reads the number; `left` is set whatever the state and only the cancel depends on `started`.

## Prevention

- When tables are folded into one record, list each old table's writers with the condition each ran under, and check each against the new code, one by one. A shared guard is right only when every write behind it had that condition before.
- For each early return in a function that both answers a question and records something, ask which of the two the returning condition belongs to.
- Each fallback keeps the liveness of what it falls back to. A value read from a record that can outlive its owner (here, a join record that waits for its end item after its connection has gone) is the owner's only while the record is live; a fallback that reads it without that test hands out a dead owner's identity.
- A read-and-remove ("take") moved ahead of the code that used to resolve and remove changes who resolves. In the same round one reader for every place that finds an ended admission was put before the closed admission's undo, and it removed the flip's waiter whether or not anything had resolved it: for a close with no failure the undo then found no waiter, so the waiter's timeout ran on, its count and log were lost, and a caller suspended on it never returned. A take removes only what is finished; what is still pending stays for the code that finishes it.
- A case per old table for the caller that the common path doesn't take (here: a join without an attempt number, on a land that maps players).
