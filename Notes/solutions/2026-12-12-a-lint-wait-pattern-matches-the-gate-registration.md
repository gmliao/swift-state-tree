---
title: "A lint's \"wait\" pattern matched the line that installs the gate, so an unordered row passed"
module: scripts
date: 2026-12-12
problem_type: gotcha
component: test-lints
symptoms:
  - "a lint that requires a wait before a release reports `0 hit(s)` on a row known to be unordered"
  - "the row's hold registration (`installHolds(… { await gate.arrive() })`) sits within the lint's window"
root_cause: wait_pattern_matches_the_registration
resolution_type: tool_fix_and_method_rule
severity: low
tags:
  - lint
  - testing
  - hold-points
related:
  - "#1399"
  - "#1405"
---

**Problem.** `scripts/check-order-proxies.py` (#1405) counts a frozen settle followed by a release as unordered unless a wait comes in the lines before it. Its first wait pattern included `\barrive\b`. A row registers its gate with `installHolds(HoldRegistry<…>().on(…) { await gate.arrive() })`, often a few lines above the settle. That line names `arrive()` but waits for nothing: it only installs the closure the held code will call. Review's probe put the old frozen row's registration three lines above the settle, and the lint reported `0 hit(s)`.

**Root cause.** The pattern matched a word that appears both where a test waits (`waitForArrivals`) and where it installs the hook that the waited-for code calls (`arrive()`). It read the token, not the role of the line.

**Fix.** The wait pattern is `waitFor|waitUntil|awaitPending|Arrivals`, and a registration line (`installHolds(`, `.on(`) is never a wait. The self-test has must-hit cases for both registration spellings.

**Prevention.** When a lint accepts a "wait" as proof of order, build a self-test case where only the gate's registration sits in the window, and require it to hit. Name the rule's limit in its docstring: such a rule is necessary, not sufficient. Any wait in the window passes, even one that orders something other than what the row reads.
