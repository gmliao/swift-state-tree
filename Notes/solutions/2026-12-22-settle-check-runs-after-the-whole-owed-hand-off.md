---
title: "A settle check before or inside an owed hand-off misses the host work its commands begin"
module: SwiftStateTurns
date: 2026-12-22
problem_type: bug_class
component: turn-core-settle
symptoms:
  - "a harness settle answers 'host work at rest' while a command of the same entry has just begun host work"
  - "a settle waiter is answered between two owed commands of one step"
  - "a sibling core's settle waiter hangs after another core's command ended its host work"
root_cause: settle_checked_before_or_between_owed_commands
resolution_type: design_rule
severity: medium
tags:
  - settle
  - owed
  - host-work
  - turns
  - testing
related:
  - "#1743"
---

**Problem.** The settle check ran at a segment's end and at a clean step's end, both before the entry's owed commands were handed off (`runOwed`). A command that begins host work (a join answer's or a disconnect's owed Task) was not in the view, so a harness settle passed over it. A first fix skipped those two call sites while commands were staged, but `handOffOwed` empties the list before it runs the commands, and `beginHostWork` / `endHostWork` re-check through `hostWorkChanged`. So with two commands the first one's host work change still checked the waiters before the second had run.

**Root cause.** The rule ("no settle view while commands are staged or running") lived at call sites, and a check can be reached from inside the hand-off itself.

**Fix.** The rule lives in `TurnCore.checkSettleWaiters`. It returns while `owed` isn't empty or while the core's own `handingOff` mark is set. `handOffOwed` sets the mark only for a non-empty list (an empty hand-off has no re-check), saves and restores it, and re-checks after the last command. The mark is per core: the domain's shared `runningOwed` would skip a sibling core's check during another core's hand-off, with nothing to re-check it.

**Prevention.** Put a "don't look yet" rule in the function that looks, not at its callers, and give every place that clears the condition its own re-check. Pin each with a mutant row: two owed commands in one step (first begins A's work, second B's; a waiter on B at rest), bound and unbound; and two cores in one domain (Y's command ends X's work; X's waiter is answered).
