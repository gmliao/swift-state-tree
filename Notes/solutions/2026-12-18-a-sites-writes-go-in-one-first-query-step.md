---
title: "A site's writes to model state go in one query's step, its first statement; nothing that takes the mailbox or runs user code sits between them"
module: SwiftStateTreeTransport
date: 2026-12-18
problem_type: bug_class
component: adapter-turn-core
symptoms:
  - "a removal or a re-entered kick retires a session that a disconnect or a supersede was half-way through ending"
  - "a second close, or a close-only element queued ahead of a JOIN_DENIED (the wire shows only close:4017)"
  - "a take-probe row counts a mailbox take between a site's first write and its unbind"
root_cause: a_mailbox_take_or_user_log_between_a_sites_writes
resolution_type: code_fix
severity: high
tags:
  - turn-core
  - mailbox
  - reentrancy
  - logging
related:
  - "#546"
  - "#1698"
  - "#1705"
  - "#1623"
  - "#1069"
---

# A site's writes go in one query's step, as its first statement

## Problem

Before #546 B3-1c PR 1, the adapter's sites that end a session (disconnect, supersede, a host
removal, an abandoned join) wrote their state in several pieces: some fields on the actor, some
through core queries, and logs in between. Each top-level core query takes the core's mailbox
before its step. Mail stepped at a take in the middle of a site (a keeper's removal notice) saw
a half-ended session and retired it a second time (#1069 r1, #1623 D3's mutant M13). A user log
handler is user code too. When a log line ran in the middle of a site, the handler could call the
public `retireSessionInStep`, which found the old binding still in place and queued a close ahead
of the denial (#1705).

## Root cause

Each top-level query (an entry outside any segment and not nested) takes the mailbox before its
step, and each log line can run user code. A site that writes its state across several queries,
or logs between writes, exposes the half-written state at each of those points. Nested and
in-segment queries take nothing, so the same site can be safe from one caller and unsafe from
another.

## Fix

Plan #1698 §2.4, for every host or act site:
- **First in its segment.** The site's one query is its first read or write of model state. Mail
  stepped at its take is as if it arrived before the call.
- **Guards in the step.** What the site checks before writing (a generation, a ticket, a record
  state) is checked in the step, after the take.
- **One step writes it all.** After the query, the site runs host code only, on what the step
  returned. Logs go there too, never between two queries and never inside a command (`runOwed`).

A take-probe seam (`TurnCore.entryTakesForTesting`) counts takes between a site's first access
and its step. An M13-style mutant (a query injected after the first read) must turn the row red.
Its caller decides whether a query takes at all: a nested entry (inside the keeper's step) and an
in-segment query (the adapter's flush) take nothing, so a probe row needs a caller that runs
outside both.

## Prevention

Look at the stretch between a site's first write and its last one. A mailbox-taking query or a
user-visible log line there is the bug. Fold the writes into one step. When a site needs a second
query, make it keyed and idempotent (a start key, a ticket) so mail between the two can only find
its work already done.

A claim that a site has this shape needs the site's whole list of entries, not only the first:
an entry after the step (a separate actions end after a session's end) and a loop whose pick
precedes per-item queries (a retirement that picks its sessions, then ends each in its own query)
break it as surely as a take before the step. Such a loop re-checks its pick in each item's step
(#1711 r1).
