---
title: "A teardown must not wait for work that only the teardown's end answers: end that work first"
module: SwiftStateTreeTransport
date: 2026-12-22
problem_type: bug_class
component: land-failure-teardown
symptoms:
  - "a failed land never runs OnFinalize, its players get no close, and its ID takes no new instance"
  - "a flow record stays awaitingEnd while the drain flow's failureNotice is in flight"
  - "an admin stop of a failed land returns timedOut at once and changes nothing"
root_cause: circular_wait_between_two_cores
resolution_type: design_rule
severity: high
tags:
  - teardown
  - land-failure
  - disconnect
  - flow
related:
  - "#1763"
  - "#1312"
  - "#1740"
---

**Problem.** A land failed while a leave's OnLeave resolver was running. Its teardown never finished, even after the resolver returned or passed its deadline.

**Root cause.** Each wait was right on its own, and together they made a circle across two cores. On a failed land the flow engine keeps a flow's caller for the land's end. The land's end came after the failure's notice to the adapter. The notice waited for the closes, or for a stop, and those waited for the disconnect whose leave was that flow.

**Fix.** The adapter ends its membership in the notice's first step: every outstanding disconnect is answered `.ended` before anything waits for one. The teardown's own end stays and does nothing more, by its latch.

**Prevention.** For each wait inside a teardown, ask who answers it. If the answer comes only from the teardown's end, end that work first, in the first step. Skipping the wait in one caller isn't enough: another caller (a stop, a shutdown) may already be waiting when the teardown starts. Test it with the work held and never released, and check that the teardown finishes; a row that releases the work first can't see the circle. A resolver deadline doesn't help, because it ends the resolver and not the wait.
