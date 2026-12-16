---
title: "When a debug oracle is deleted, every mutant only it killed loses its killer: list them and give each a row or an equivalence argument"
module: SwiftStateTreeTransport
date: 2026-12-15
problem_type: testing_practice
component: join-answer-decision
symptoms:
  - "a mutant that an earlier round killed survives after a refactor that only deleted code"
  - "a row's doc says a mutant is caught 'only by the oracle'"
root_cause: assertion_oracle_was_the_only_witness
resolution_type: established_pattern
severity: medium
tags:
  - testing
  - mutants
  - oracles
  - refactor
related:
  - "#546"
  - "#1588"
---

**Problem.** #546 B3-3d 1c-2c ran the old join-end chain beside the new cell table and compared their obligations in a debug oracle (`checkJoinAnswerCell`, an `assertionFailure` a test could replace). Some mutants were killed only there: round-2 mutant R5 (cell 7's owed last-session clear dropped) survived every row, because the clear was idempotent on the only row that reached it. 1c-2e made the cell decide and deleted the oracle with the old chain, so R5, and any other mutant whose only killer was the oracle, had no witness left. A review found it; the suite stayed green.

**Fix.** Before deleting an oracle, list the mutants (from the earlier rounds' tables and the row docs that say "only the oracle sees it") whose only killer was the oracle, and give each one a row whose own check fails on it: for R5, the clear's completion input counted at a hold point (`.joinAnswerLeaveCompleted`), since the clear leaves no state behind on that row. Where no observable difference exists, write the equivalence argument with the states tried instead.

**Prevention.** Treat an oracle as a test with its own kill list: deleting it is deleting tests. In the review of a change that deletes one, ask for that list.
