---
title: "A protection handoff sets the new holder before it drops the old: a core entry between the two takes the mailbox"
module: SwiftStateTreeTransport
date: 2026-12-21
problem_type: bug_class
component: join-answer-owed-leave
symptoms:
  - "a failed join's session is retired with 4018 after its own leave returned"
  - "an own-leave removal notice retires the session it was meant to skip"
  - "sessionsRemovedByHost is 1 where the own leave's mark should have stopped the retire"
root_cause: protection_dropped_before_the_entry_that_hands_it_over_takes_the_mailbox
resolution_type: code_fix
severity: medium
tags:
  - reentrancy
  - mailbox
  - termination-detection
  - credit-transfer
related:
  - "#1732"
  - "#1715"
  - "#1719"
  - "#1666"
---

# A protection handoff sets the new holder before it drops the old

## Problem

`leaveForJoinAnswer` (the join answer's owed leave, run in `runJoinAnswerOwed`'s Task) protects the failed join's session from its own entry removal in two ways, one after the other. First the host's own-leave mark (`ownEntryLeaves`), then the model's `ownLeaveReturned`. It dropped the mark first and then set the flag through `sessionsQuery(.markOwnLeaveReturned)`. That query is a top-level core entry, and an entry takes the mailbox before it steps. If the removal notice was still pending there, its retire found neither protection and ended the session with 4018 (#1732).

## Root cause

The comment said "in the same segment that drops the mark", which reads as atomic. But one synchronous segment can hold two core entries, and each one takes the mailbox first (#1715 R2). Mail is pending at the second take when the first take spent its budget, or when a keeper step in the domain drain posted it after the first take. Between dropping the old holder and setting the new one, nothing protected the session.

## Fix

Set the new holder first (`.markOwnLeaveReturned`), then drop the mark. A removal stepped at the query's take still finds the mark, and after the query the flag holds. Row: `RoutedJoinSupersededAtFlipTests.ownLeaveHandoffHoldsProtection`. It posts the parked removal notice at the mark's removal (the `.ownLeaveMark` trace), so the notice is pending at the handoff's take. With the old order the row is red: 4018, and `sessionsRemovedByHost == 1`.

## Prevention

- When protection, a credit or a claim moves from one holder to another, take the new one before you release the old one: every instant then has exactly one holder. This is the credit rule of Mattern's termination detection; #1666's join-answer transfer follows the same rule.
- Treat each `query`, `sessionsQuery`, `modelQuery` or `lagQuery` call in host code as a mailbox take. The site-shape lint (`SiteShapeLintTests`) pins functions with two entries in one segment. For each pinned row, check what is unprotected between its entries.
- A row for a handoff injects the mail between the two holders (at a trace or hold right after the first change), not before the first take.
