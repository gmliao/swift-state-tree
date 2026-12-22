---
title: "A plan that removes a shared object must list every field and who reads it after the decision it was made for"
module: SwiftStateTreeTransport
date: 2026-12-22
problem_type: gotcha
component: join-attempt-lifecycle
symptoms:
  - "a plan says a mode 'carries none of' a shared object, and review finds fields read long after the decision"
  - "a lint row that forbids constructing an object can't hold, because other paths still need it"
root_cause: object_named_for_one_role_carries_several
resolution_type: design_rule
severity: medium
tags:
  - planning
  - shared-object
  - join-attempt
  - review
related:
  - "#1766"
  - "#546"
---

**Problem.** The first revision of cut 1's 1c plan (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md`) said mail mode constructs no `JoinAttemptEnd`, with a lint row (C2) to pin it. The object is named for one role, the attempt's end and its stage. That's the role mail mode replaces.

**Root cause.** `JoinAttemptEnd` is also the router's and the adapter's mailbox: the flip (`isFlipped`, `armFlipEnd`), two prebuilt close frames, `isAnsweredByClose` and the start key. Each of those is read after the join's end is decided, on paths the plan didn't touch. #1746 §5.4 had already said that the mailbox part stays. The plan went by the object's name and its best-known fields.

**Fix.** Revision 0.1 splits the object: the fields that stay as the mailbox, and the ones mail mode doesn't touch (`ended`, the stage, `expire()`, the inserted mark, the two closures). The lint row pins only the second group.

**Prevention.** Before a plan removes or replaces a shared object (a lock-protected class, a box passed between actors), list every field and, for each one, who reads it and when, especially after the decision the object was made for. Read the fields from the type's declaration, not from the callers you already know. A row that forbids the object outright needs that list first.
