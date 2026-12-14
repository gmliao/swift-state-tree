# P-d: the end step's failure row with `landFailureDuringStartingLoops`' expectations (plan rev 0.7, §4.3)

A scratch patch to `KeeperCoreDifferentialTests.failurePostedDuringTheEndStepStartsNoLoops` (KCD `:4190`) at 2094f6b0. It was not committed. The patch keeps the waiter's result and adds `landFailureDuringStartingLoops`' (`:4524`) expectations: the log holds `init:applied` and `finalize`, the waiter is answered with success, and the phase ends `.done`. It replaces `_ = await resultWithinHangBound(waiter)` with:

```swift
let answer = await resultWithinHangBound(waiter)
await pair.harness.setProbe(nil)
print("PROBE-4190 answer: \(String(describing: answer))")
let probeModel = await pair.harness.differentialRead().model
print("PROBE-4190 phase: \(probeModel.initializationPhase) log: \(probeModel.diffState.log)")
#expect(probeModel.diffState.log.contains("init:applied") && probeModel.diffState.log.contains("finalize"), "PROBE destroy handlers: \(probeModel.diffState.log)")
#expect(answer != nil, "PROBE waiter never answered")
if case .success? = answer {} else { Issue.record("PROBE waiter not success: \(String(describing: answer))") }
#expect(probeModel.initializationPhase == .done, "PROBE phase \(probeModel.initializationPhase)")
```

Run: `swift build --build-tests`, then `swift test --skip-build --filter 'KeeperCoreDifferentialTests/failurePostedDuringTheEndStepStartsNoLoops'`, on the dev Mac in a debug build. The path is the flow, the default since #1434. Output: `P-d-end-step-failure-port.out`.

**A gap in this probe (Review-2's MF1 on #1438).** The patch reads the log right after the waiter returns, but nothing orders that read after the teardown. The waiter is answered in the settled end step (`initializationFlowEndIfDue` → `answerInitializationWaits`). The teardown's `.drainStart` is sent later, from a task the `.failureTeardown` flush starts, and OnFinalize runs in the drain flow after that. The `finalize` in the `.out` was luck of timing: a worker ran the same expectation at eaffd600 with `--no-parallel` ×20 and got 11 failures, with the log `["init:applied"]`. The row as ported in #1438 awaits `drainFinishes` before the read and passed ×20 `--no-parallel` on the dev Mac.
