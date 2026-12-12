---
title: "A failure take lent at chosen sites misses the other steps: take it in every step's prologue and lend it for the whole body"
module: SwiftStateTree
date: 2026-12-13
problem_type: bug_class
component: keeper-failure-mail
symptoms:
  - "a land failure posted as mail is never applied, or applied with the wrong cause"
  - "a step reaches the transport after a failure was posted"
  - "destructionCause is emptyTimeout or forceShutdown, and no failure notice goes out"
  - "keeper.failure is nil right after awaitInitialization although OnInitialize posted one"
root_cause: failure_take_lent_only_at_chosen_steps
resolution_type: architectural_fix
severity: high
tags:
  - failure-mail
  - turn-core
  - census
  - system-message-priority
related:
  - "#1425"
  - "#1335"
  - "#1411"
---

## Problem

A land failure found outside a turn reaches the keeper as the core's `landFailure` mail (#1335 F5-0). The steps that read the failure took the mail only where a take was lent (`stepTaking`, the flow engine's final check, `finishApply`). Every other step ran with the mail untaken, so it could act on a land that had already failed:
- `.initialize` and `.syncDue` ran their sync phase after a mid-step post. Their readers (`runTurnOutputs`, `syncOnlyTurnBody`) call `applyPendingTransportFailure`, but that call took nothing, because no take was lent.
- The empty-room timer's route read `side.failure` before its first step. A noted failure was still unapplied there, so the drain started as `emptyTimeout`.
- A stop's shutdown batch dropped a pending `.landFailure` input and set `.forceShutdown`. The failure was lost.

## Root cause

Taking the mail was opt-in, per site. A census of the sites that need it can't be kept by hand: every new step or route is one more site, and the gaps were found one by one (#1411's audit, then #1425's three members).

## Fix

The take is part of the step itself (#1425). This is system-message priority, as Erlang's `sys` messages and Akka's `systemQueue` are handled before the next user message:
- `stepPrologue` takes the mail, and a noted failure the land hasn't failed on yet fails it in its own step (`failureMailBackstop`). It runs at the head of every step helper, and once at every machine entry that acts on the land (`handle`, `answer`, `handleAbandoned`, `handleWaitEnded`). A route can read the failure before its first step.
- `stepSubmitting` lends the take for the whole body, so a post during the body is taken by the body's own reader.
- The take-less frame is `fileprivate stepCore`: the compiler keeps every keeper entry off it.

The prologue lives in the keeper's step, not in the core's mail step: `handleMail`'s `MailTurn` has no step of the land to fail it in.

## Prevention

- A cross-cutting obligation (taking a mailbox, checking a cancellation) goes in the shared step helper, with the variant that skips it made private. Don't lend it at chosen sites.
- A route that reads land state before its first step needs the entry's prologue as well as the step's.
- When a test counts what the transport heard after a failure, read the count after the drain ends. The failure notice is an async call from the teardown, so a read right after `waitForFailureForTesting` races it.
- The rows that pin this are in `Tests/SwiftStateTreeTests/FailureMailStepPrologueTests.swift`, MF2 in `InitAndDrainSegmentTests`, and `ShutdownTurnTests.emptyRoomFiringAfterPostedFailure`. Each goes red when the prologue's backstop, the lend, or the entry prologue is dropped.
