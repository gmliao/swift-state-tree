---
title: "A mail step that queues an input runs it ahead of the entry that took the mail; a completion is a later entry"
module: SwiftStateTree
date: 2026-12-14
problem_type: bug_class
component: keeper-mailbox
symptoms:
  - "a noted land failure is never applied on an idle tickless land"
  - "a settle answers .closed instead of .failed after a mail change"
  - "an attach no longer hears landDidFail after a noted failure"
root_cause: mail_take_runs_a_segment_before_the_entry_step
resolution_type: design_rule
severity: medium
tags:
  - turn-core
  - mailbox
  - land-failure
  - ordering
related:
  - "#1498"
  - "#1501"
---

**Problem.** A transport notes a land failure outside a turn with `notePendingFailure`, which posts `.landFailure` mail. The mail's step only noted it in the land's set-once box, which a later step's prologue reads. An idle tickless land gets no later step, so it never failed (#1498).

**Root cause, and the first fix that failed.** The obvious fix queued the `.landFailure` input from `handleMail`. An entry takes its mail first (`TurnActor.beginEntry` → `takeMailBeforeStep`), and that take runs a whole segment (`runSegment`) before the entry's own work. So the queued input stepped ahead of the entry's own step and took the failure from the step whose prologue used to apply it. Four rows moved: a settle answered `.closed` instead of `.failed`, an attach's port lost `landDidFail`, and two rows lost their "noted, not applied" window.

A predicate on how the mail arrived ("an edge wake, no step follows") doesn't work either:
- mail is also taken by a segment's trailing check and by the remainder wake over budget;
- a mail replay records wake mail as `.before(step:)`, with no edge-wake provenance.

**Fix.** The mail's step runs an untracked effect (`turn.run(.landFailureCheck)`) whose result is the `.landFailure` input. A completion always enters through `TurnActor.complete`, a later actor job, so it steps after the current entry's own step. A prologue still applies the failure first; the late check finds the land draining and does nothing. An idle land fails by the check. One check per land, set once.

**Prevention.**
- Work that must step *after* the entry that took the mail goes through an effect's completion, never through `queue` from `handleMail`.
- Before predicating on how mail arrived, list every mail-take site (the entry's take, the segment's trailing check, the remainder wake) and check the replay record's provenance.
- Rows: `KeeperNotedFailureTests` (an idle land fails, with 1 report and with a full mailbox; the record replays), `PrologueFailedStepTests` (a step that applies the failure first, then the check does nothing).
