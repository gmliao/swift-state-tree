# P8: host reads outside the step's sampled clock (#1568 rev 0.4, Codex S12)

A source census at #1568's head (`.out`: every `ContinuousClock.now` / `Date()` in the keeper's
and the adapter's files, and the action job's cancel flag). The step's own clock is sampled once
and cached (`TurnCore.swift:605–611`); these reads are outside it. Classified by what they decide:

| Read | Decides | Class |
|---|---|---|
| `LandKeeper.swift:7688` (the freeze fence's deadline) | `.timedOut` vs the outcome | injected: record the comparison's result |
| `LandKeeper.swift:5110` (`jobTask?.callerCancelled.isSet`) | the action's outcome becomes `CancellationError` | injected: record the flag as read |
| `TransportAdapter+Membership.swift:66` (a wait budget from a deadline) | how long a membership item may wait | injected (the budget as computed) |
| `TransportAdapter+Outbound.swift:238–313` (drain deadlines: `waitForOutboundDrain`, `@_spi(Diagnostics)` at `:237`, for a benchmark; `waitForSyncQuiescenceForTesting` at `:262–284`) | when a benchmark's or a test's drain wait gives up | test-only / diagnostic (rev 0.5.1) |
| `KeeperMachine.swift:3502–3512` (`cancellation?.isSet` after the freeze barrier, action intake; rev 0.5) | the action's `callerCancelled` | injected: the flag as read |
| `TransportAdapter+Outbound.swift:266–298` (`Task.isCancelled` in the drain loop; `completesCancelling` at `:294–298`, whose only caller is that helper, `:270`) | whether a test's drain wait ends early | test-only (rev 0.5.1) |
| `TransportAdapter.swift:7754`, `:7816–7822` (the debug settle's deadline and budget; rev 0.5) | whether a debug freeze settles | injected where it decides the freeze's outcome; a debug-only path |
| `TransportAdapter.swift:7207` (an action's handling start time; rev 0.5, in the `.out` and now in the table) | a profiler/log duration | diagnostic |
| `LandKeeper.swift:2557–2588`, `:3051–3072` (tick and sync loops) | when `.tickDue`/`.syncDue` are sent | none: their inputs are injected at their positions |
| `TransportAdapter.swift:5430`, `:5681` (log rate limits) | whether a log line is written | diagnostic |
| `TransportAdapter.swift:4000–4005, 5391–5423, 6135–6208, 6226, 6228, 6247`; `+Profiling.swift:26` | profiler samples | diagnostic |
| `KeeperTestPort.swift:90–92`, `LandKeeper+StepTicks.swift:69–80` | test drivers' bounds | test only |
