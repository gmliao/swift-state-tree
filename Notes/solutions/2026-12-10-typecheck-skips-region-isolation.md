---
title: "`swiftc -typecheck` skips region isolation: a must-not-compile probe for a `sending` escape needs `-emit-sil`"
module: SwiftStateTurns
date: 2026-12-10
problem_type: gotcha
component: must-not-compile-probes
symptoms:
  - "a negative probe that sends a non-Sendable value to a Task compiles under -typecheck"
  - "Task { value.op() } or Mutex.withLock { $0 = value } with a non-Sendable value reports no error"
root_cause: region_isolation_is_a_sil_pass
resolution_type: tool_fix_and_method_rule
severity: medium
tags:
  - swift
  - concurrency
  - region-isolation
  - sending
  - must-not-compile
  - probes
related:
  - "#1227"
  - "#954"
---

**Problem.** A probe for #1227's act access (D64 in `Notes/plans/2026-12-05-chain-api.md`) compiled a body that captured a non-`Sendable` access value in `Task { … }`, `Task.detached { … }`, `Task { @MainActor in … }` and `Mutex.withLock { $0 = access }`, with `swiftc -swift-version 6 -typecheck`. Every case compiled, and the probe was reported as a failure of the design.

**Root cause.** Swift 6's region-based isolation (SE-0414, `sending`, SE-0430) is checked in a SIL pass, after type checking. `-typecheck` stops before SIL, so it reports only the type checker's errors: a missing `Sendable` conformance and a non-`Sendable` capture in a `@Sendable` closure are found, but a value sent across a region boundary is not. A SwiftPM build runs the SIL passes, so the same code fails to build.

**Fix.** The probes ran again with `swiftc -swift-version 6 -emit-sil -wmo -module-name P … -o /dev/null`, and each escape was refused (`#RegionIsolation::SendingClosureRisksDataRace`, `SendingRisksDataRace`, `'inout sending' parameter … accessible … at end of function`). The flows set of `scripts/check-must-not-compile.sh` compiles its snippets that way (and needs `-package-name` to reach the engine's `package` API, which a separate package can't see).

**Prevention.** A negative compile probe for anything `sending` or region-based uses `-emit-sil` (or a real build), never `-typecheck`; a probe that "compiles" under `-typecheck` proves nothing about region isolation. Keep a positive control beside it, and when a probe contradicts a design, rerun it at the level a build runs before reporting.
