---
title: "A reader that acts on a removal notice must know which removals another path already owns: tag the cause at the source, or mark the reader's own requests until their notice is stepped"
module: SwiftStateTreeTransport
date: 2026-12-16
problem_type: bug_class
component: adapter-membership
symptoms:
  - "a superseded session closes with 4018 removedByHost instead of 4017 superseded"
  - "a refused join gets \"removed by the host\" instead of its decided answer (the landClosed retry hint, an overflow's error)"
root_cause: the_keepers_removal_notice_carried_no_cause_and_the_new_reader_retired_every_binding_it_named_including_removals_a_takeover_or_the_adapters_own_join_answer_already_answered
resolution_type: code_fix
severity: high
tags:
  - reentrancy
  - notice
  - membership
  - close-code
  - takeover
related:
  - "#1069"
  - "#546"
  - "2026-11-27-a-new-terminal-answer-goes-through-every-path-that-can-answer"
---

## Problem

#1069 made the adapter act on the keeper's entry removal notice (`.removed(player, generation)`), which until then only fenced registrations: every session bound to the removed entry is retired and closed with 4018 `removedByHost`. The plan assumed every removal the adapter didn't ask for is a host's, and that the adapter's own leaves unbind their session before the notice is stepped. Two removals broke that:

- **A takeover's kick.** It removes the old entry in the newer join's intake. The old session ends as a supersede (4017) at the kick's retirement or, when that one finds it not bound under the kicked entry, at the newer session's admission. Between the kick and that admission the adapter's core stepped the notice and closed the session with 4018.
- **A join answer's owed leave.** The decision had answered the join (recorded, not yet sent by the router) and left its entry. The session was still bound when the notice was stepped, so the retire took the router's owed answer and replaced the decided frame with "removed by the host".

## Fix

- The cause goes at the source when another path owns the outcome: the keeper posts a takeover's removal as its own notice (`KeeperEntryNotice.takenOver`), which the adapter reads for its fence only.
- The reader marks its own requests: the adapter records the entry its owed leave removes, in the segment that makes the keeper call, and the retire skips a marked entry. The mark is dropped after the call returns, once a core entry has taken the mailbox, so a delivered notice has consumed it and a lost one leaves none.

## Lesson

A notice that only fenced before (a monotonic mark: harmless whoever caused it) becomes dangerous once a reader *acts* on it. Before acting, list every producer of the notice and who already answers each one; a producer whose outcome is owned elsewhere needs a cause on the notice, or a mark the reader sets before its own request and drops at a point ordered after the notice.
