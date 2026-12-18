---
title: "Reproduce a deadline race in a fresh process per trial"
module: testing
date: 2026-12-17
problem_type: measurement_pitfall
component: resolver-deadline
symptoms:
  - "A forced 1 ms resolver deadline fails 1 of 50 iterations in one process and 49 of 50 fresh invocations"
  - "A held OnLeave runs before the gate opens on a loaded CI runner"
root_cause: different_numbers_of_first_iterations_per_sample
resolution_type: established_pattern
severity: medium
tags:
  - resolver-deadline
  - cold-start
  - test-reproduction
related:
  - "#1689"
  - "#1671"
  - "#363"
---

# Reproduce a deadline race in a fresh process per trial

## Problem

In [HeldLeaveResolverLaneTests](../../Tests/SwiftStateTreeTransportTests/HeldLeaveResolverLaneTests.swift), A's resolver waits at a gate while B0 leaves. On a loaded runner A's five-second resolver deadline expired first. With no OnLeaveFailed handler, [the keeper](../../Sources/SwiftStateTree/Runtime/LandKeeper.swift) runs OnLeave with the failure. The test can see two leaves before it opens A's gate.

## Root cause

Two forced controls without the trait used `RESOLVER_TIMEOUT_MS=1` but sampled different numbers of first runs.

| Control | Failures |
| --- | --- |
| 50 keeper iterations in one process on each of main and #1671 | 1/50 on each, both at iteration 1 with two leaves |
| 50 separate suite invocations in [the #1689 review](https://github.com/gmliao/swift-state-tree/pull/1689#pullrequestreview-6390356669) | 49/50 |

Both in-process logs reported a timeout after 0.001 seconds for A. [ResolverDeadline.configured](../../Sources/SwiftStateTree/Resolver/ResolverDeadline.swift) reads the environment once per process. The other 49 iterations shared that setting.

First-use overhead between starting the resolver and opening the gate likely made the first iteration more vulnerable. We did not isolate a particular runtime cost. The controls also differed in suite scope, so the counts alone cannot establish which cost dominated.

## Fix

For the untreated control, build the test target once without the trait. Start a fresh test process for each trial and retain each result separately.

```bash
logs=$(mktemp -d)
for trial in {1..50}; do
    RESOLVER_TIMEOUT_MS=1 swift test --skip-build --filter HeldLeaveResolverLaneTests \
        > "$logs/$trial.log" 2>&1 || echo "Inspect trial $trial"
done
```

Check the failing assertion and timeout message in each log. Rebuild with the [suite-scoped resolver deadline override](../../Tests/SwiftStateTreeTransportTests/ResolverDeadlinesOffTrait.swift) for the treatment. The review saw 0/30 failures with it. The suite still checks leave order and queueing under its existing hang bounds.

## Prevention

For a deadline-sensitive first run, use one fresh process per trial. Report both process and iteration counts. For an environment-driven control, log the effective value in the test process or include a check that fails when the variable is missing. Keep forced deadlines in the reproduction. In an ordering test, let the gate determine when the resolver proceeds.
