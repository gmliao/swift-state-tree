---
title: "An unavailable overload drops out of overload ranking, so it can't carry a custom message for an ambiguous call"
module: SwiftStateTree (HandlerServices)
date: 2026-12-03
problem_type: gotcha
component: overload-resolution
symptoms:
  - "An @available(*, unavailable, message:) overload for the ambiguous case never shows its message"
  - "The error stays \"ambiguous use of 'f'\" with \"found this candidate\" notes"
root_cause: unavailable_declarations_are_not_ranked_against_available_ones
resolution_type: design_rule
severity: low
tags:
  - swift
  - overload-resolution
  - availability
  - diagnostics
related:
  - "#855"
  - "Notes/solutions/2026-11-27-ambiguity-is-not-a-safety-argument.md"
---

# An unavailable overload drops out of overload ranking, so it can't carry a custom message for an ambiguous call

## Problem

#855 gives a handler's `ctx.services` two constrained overloads, `get<S: PureLandService>` and `get<S: LandSinkService>`, plus an unconstrained `@available(*, unavailable, message:)` fallback that explains the rule for an unmarked type. A type with both markers matches both constrained overloads equally, so the call is ambiguous. The review's fix was a third overload, `get<S: PureLandService & LandSinkService>`, marked unavailable with the message "a service is either pure or a sink; split it into two", expecting the most specific overload to win and show its message.

## Root cause

It doesn't win. With the third overload unavailable, the compiler still reports `error: ambiguous use of 'get'` with a `note: found this candidate` per available overload (#855 plan, probe P3, Swift 6.4.2). An unavailable declaration is not ranked against the available ones: it is chosen, and its message shown, only when no available overload applies. That is why the unconstrained fallback works for an unmarked type (no constrained overload applies) and the both-markers overload does nothing (two available ones apply).

## Fix

The both-markers overload was dropped. The refusal is the compiler's own ambiguity, pinned by the must-not-compile snippet `handler-service-both.swift` (`expect-error: ambiguous use of 'get'`), and both markers' docs say "pure or a sink, never both; split it into two".

## Prevention

- Use an unavailable overload's message only for a case no available overload matches. For a case two available overloads both match, the message never shows; probe it before designing around it.
- When a custom diagnostic matters for an ambiguous case, remove the ambiguity instead (a different parameter label, or one of the two overloads gone) and pin the diagnostic with a must-not-compile snippet.
