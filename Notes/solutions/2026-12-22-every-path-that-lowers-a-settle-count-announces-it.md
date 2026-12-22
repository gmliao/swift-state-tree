---
title: "Every path that lowers a count a settle reads must announce it: a fix that adds the announcement to one path checks the others"
module: SwiftStateTurns
date: 2026-12-22
problem_type: bug_class
component: reply-credit-settle
symptoms:
  - "a settle waiter registered on the issuer never resumes after a reply credit is withdrawn"
  - "outstandingReplies reads 0, but waitForSettle still waits"
  - "a settle that waits for 0 outstanding replies hangs until its bound"
root_cause: a_count_lowered_off_the_owners_steps_without_rechecking_its_settle_waiters
resolution_type: design_rule
severity: high
tags:
  - settle
  - termination-detection
  - credit-transfer
  - reply-credit
  - reentrancy
related:
  - "#1741"
  - "#1736"
---

# Every path that lowers a count a settle reads must announce it

## Problem

An issuer's settle counts its reply credits in transit and its replies posted and not yet taken (`TurnMailbox.outstandingReplies`). A settle waiter re-checks its predicate only when something tells it to: a step of the issuer's own, or the settle observer (`TurnMailbox.observeReplySettleChanges`). #1741's r0 found that the replier's accept lowered the count from the replier's thread without telling anyone. The fix (r1) made the accept call the observer. r2 then added a withdraw (`ReplyCredit.cancel()`, `ReplyCreditTable.withdraw`), which lowers the same count from the issuer's host outside a step. It returned only the credit's wake, so a settle that had registered before the withdraw waited forever: no mail and no step followed.

## Root cause

The re-check is tied to the path, not to the count. Each path that changes a count a settle reads has to announce the change itself. A new path copies the count's arithmetic and easily forgets the announcement, because the tests that pinned the first path still pass.

## Fix

`cancelReply` reads the observer under the lock when the credit was in transit, and calls it after the lock, as `acceptReply` does. The observer was renamed from "reply accepts" to "reply settle changes" to cover both. Rows: `cancelWakesSettleWaiter` and `tableWithdrawWakesSettleWaiter` (`Tests/SwiftStateTurnsTests/ReplyCreditSettleTests.swift`), red before the fix (61 s to their hang bound) and green after. #1741 r3 lists every path that lowers `outstandingReplies`:
- the accept: announces it (r1);
- the withdraw while in transit: announces it (r3);
- the take of a reply: runs in the issuer's own step, and the step's end re-checks the waiters;
- the issuer's end: in a step too, so it is covered the same way.

## Prevention

- When a fix adds the announcement to one path, list every other path that changes the same count in the round, and say for each one who re-checks the waiters: a step of the owner's own, or the observer.
- Every new path that lowers the count off the owner's steps gets a settle row. That row registers a waiter first, changes the count with no input after it, and bounds the wait. A count read synchronously after the change is not enough: it passes while the waiter hangs (`ReplyCreditTests` rc3 read the count and missed r0's gap).
- Termination detection's rule, from Mattern's credit scheme: a credit moved or returned must be announced to whoever waits for the total.
