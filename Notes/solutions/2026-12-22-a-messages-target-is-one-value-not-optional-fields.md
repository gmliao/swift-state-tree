---
title: "A message names its target in one value, not in optional fields whose mixes nobody sends"
module: keeper membership
date: 2026-12-22
problem_type: logic_error
component: Sources/SwiftStateTree/Runtime/KeeperAttemptMail.swift
symptoms:
  - "a late end of an old join attempt removes the player a newer attempt brought in"
  - "a reused session ID matches the wrong entry"
root_cause: independent_optional_fields_allow_a_combination_no_sender_means
resolution_type: code_fix
severity: high
tags:
  - messages
  - identity
  - membership
  - stale-callback
related:
  - "#546"
  - "#1769"
---

**Problem.** The end of a join attempt named what it ended in three fields: the attempt (optional), the entry's generation (optional), and a flag that allowed the session's own IDs as a fallback. An old attempt's end with no generation and the flag set removed a newer attempt's entry on the same session ID. A row showed it: the reply was `leftEntry(epoch 2)` where the end belonged to epoch 1. Nothing sent that combination yet; the next change was about to write the first sender.

**Root cause.** The flag was meant for an entry that had moved on from a known generation. The field's comment said so, and the type didn't: three independent fields allow every mix, and the step gave each one a meaning.

**Fix.** One value with two cases: `.attempt(id)`, which can only end that attempt's join or its entry, and `.entry(generation, orSessionIDs:)`, where the fallback exists only beside a generation.

**Rule.** When a message names its target in several optional fields, list every combination. If no sender needs one, make it impossible to build: an enum with a case per meaning. A comment that says "only with X" is the sign that a type is missing.
