---
title: "A must-not-compile guarantee on a typed spelling leaves the erased initializer and settable fields open"
module: SwiftStateTurns
date: 2026-12-16
problem_type: gotcha
component: flow-engine
symptoms:
  - "a probe shows the forbidden combination doesn't compile through the static constructor, yet a host can still write it"
  - "the engine acts on half of the forbidden combination before refusing the other half"
root_cause: the_guard_closed_one_constructor_but_not_the_general_initializer_or_the_mutable_field
resolution_type: design_rule
severity: medium
tags:
  - api-design
  - noncopyable
  - must-not-compile
  - validation
  - flow-engine
related:
  - "#1637"
  - "#1650"
---

# A must-not-compile guarantee on a typed spelling leaves the erased initializer and settable fields open

## Problem

#1637 PR 1a made "answer the caller and park it" (`.wait` with an `answer:`) unwritable: the `.wait` statics of `FlowStepNext` and `FlowStepTo` take no `answer:`, and probe P7 showed "extra argument 'answer' in call". The second track on #1650 still wrote it two ways: through the general initializer, `FlowStepNext(.wait(k, timeout: nil), answer: token.reply(v))`, and by assigning `next.answer`. The engine staged the answer (a success to the caller) before it refused the wait, so the caller got a success for a wait that never happened.

## Root cause

The guard closed one spelling, the static, and the probe tested that spelling only. The type also had a general initializer that takes any `then` with any answer, and a settable field. The engine's check came after the staging, so the forbidden pair was half applied before it was refused.

## Fix

- The engine validates the pair before it stages anything. A `.wait` with an answer is refused whole: the answer, the owed effects and `then` are dropped, and the instance ends with `FlowError.stepWaitWithAnswer`, which answers the caller with the failure.
- `answer` is `package internal(set)`, so a host can't assign it after construction.
- A row pins the erased path, and the mutant `waitAnswerStagedFirst` turns it red.

## Prevention

- A "must not compile" claim covers a type's every constructor and every settable field, not only the spelling the docs show. Probe each of them, or validate the combination where it's consumed.
- Validate before staging: a refusal that comes after a side effect has been staged needs its own undo. Close the class, not the instance: on #1650 the first fix checked `.wait` with an answer only, and `.keep` with an answer on a result wake had the same order (answer staged, then refused). The engine now checks every refusal its switch makes before the answer is staged.
