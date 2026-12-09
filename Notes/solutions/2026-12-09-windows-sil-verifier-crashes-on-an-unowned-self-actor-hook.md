---
title: "The Windows compiler's SIL verifier crashes on an `[unowned self]` actor hook"
module: SwiftStateTurns
date: 2026-12-09
problem_type: build_error
component: test-support
symptoms:
  - "Windows CI: swift-frontend crashes with Exception Code 0xC000001D while verifying a SIL function"
  - "the stack dump names a closure `{ [unowned self] … in <actor state>.append(…) }` set on a `TurnCore` hook"
  - "the same code builds on macOS and Linux"
root_cause: windows_asserts_toolchain_sil_verifier_crash
resolution_type: workaround
severity: low
tags:
  - windows
  - compiler-crash
  - actors
  - test-support
related:
  - "#1213"
---

# The Windows compiler's SIL verifier crashes on an `[unowned self]` actor hook

## Problem

#1213 added `FlowProbeActor.recordMail()`, which set `core.onMailTaken = { [unowned self] key, mail, now in recordedMail.append(…) }`: a nonisolated hook closure that appends to the actor's own stored state. macOS and Linux built it. The Windows job's toolchain (6.4.3 +Asserts) crashed in SILGen's verifier on that closure (`While verifying SIL function … recordMail…`, Exception Code 0xC000001D), so the whole test target failed to build.

## Fix

Keep what a core hook writes out of the actor: a lock-guarded box held as a `nonisolated let` (`MailRecords<Mail>`, which `MailboxActor` already used), captured by value in the hook. A hook that must call the actor's nonisolated API holds the actor strongly through a `OneShot` that drops it when it runs, instead of `[unowned self]`.

## Rule

In test support, a `TurnCore` hook closure captures boxes, not `[unowned self]` of an actor. A crash that only Windows shows is still a red build: check the Windows log for `Stack dump:` before calling its failure advisory.
