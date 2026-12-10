# P-B23-1: what the sync commit's part 3 reaches (B2-3, B2-D9)

Read-only probe over `Sources/` at the commit in the `.out` header. Run from the repository root:

```bash
T=Sources/SwiftStateTreeTransport/TransportAdapter.swift
grep -n 'if let failure = outputGate.failure' "$T"                       # part 2, the final check
grep -n 'ContinuousClock.now' "$T"                                       # wall-clock reads
grep -n 'logAfterCommit' "$T" Sources/SwiftStateTreeTransport/TransportAdapter+Outbound.swift
grep -n 'public final class TransportProfilerCounters' Sources/SwiftStateTreeTransport/Diagnostics/TransportProfilingActor.swift
grep -rn 'isCommitting\|FlowTripwire' Sources/SwiftStateTurns | head -3  # the engine's flag at this commit
```

Then, for each function the commit calls after the check (listed in the `.out`), the direct `logger.` calls in its body that aren't inside a `logAfterCommit` closure. That pass was a small Python brace-matcher over the file; the LSP's call hierarchy returned nothing at `commitSyncPhase` (stale index), so the call list was read from the commit's body by hand.
