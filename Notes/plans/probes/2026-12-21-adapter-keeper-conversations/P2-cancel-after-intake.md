# P2-cancel-after-intake

Q2 of the restate: can a join that is already past the keeper's intake be ended without the `attemptEnded` closure? Run once as a throwaway test on a probe branch off main `5cb39bdcc` (never committed). Environment: macOS, Swift 6.4 toolchain, debug, `swift test --skip-build --filter Q2CancelAfterIntakeProbe`, 2026-12-21.

Shape: a land with a one-hour `Tick`, joined through `AdapterTestHarness.begin(join:session:)`. On this path the adapter's attempt has no `JoinAttemptEnd`, so the keeper gets `attemptEnded == nil`. The probe waits until the join waits for its tick (past intake, before insert) and cancels its handle (`cancelJoinAttemptForClose` → `KeeperJoinHandle.cancel()`). It reads the keeper's standing, steps one tick, then reads the outcome.

```swift
let call = h.begin(join: "p", session: "s")
try #require(await h.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
let handle = await h.adapter.joinHandleToCancelOnClose(SessionID("s"), generation: nil)
print("Q2PROBE handle present after intake: \(handle != nil)")
print("Q2PROBE attemptEnd hosts: \(await h.adapter.joinAttemptHosts.values.map { $0.attemptEnd != nil })")
await h.adapter.cancelJoinAttemptForClose(SessionID("s"), generation: nil)
print("Q2PROBE standing after cancel: \(await h.keeper.testPort.standing())")
await h.keeper.stepTickOnce()
// then: the keeper handle's outcome, the keeper's player count, the adapter call's end and outcome
```

An earlier run of the same probe waited `withinHangBound` (60 s) for the keeper handle's outcome **before** any tick: it never ended (`Q2PROBE keeper join handle ended without a tick: false`). The wake alone doesn't end a join parked for its tick; the flag is read at the next keeper step that reaches the join.

Output of the final run:
```
Q2PROBE handle present after intake: true
Q2PROBE attemptEnd hosts: [false]
Q2PROBE standing after cancel: KeeperHarnessStanding(effectsInFlight: 0, flowRequestsInFlight: 0, flowRequestsRetiring: 0, parkedWorkers: 0, settleWaiters: 0)
Q2PROBE after one tick, keeper outcome: threw CancellationError: CancellationError()
Q2PROBE after one tick, keeper players: 0
Q2PROBE call ended without a tick: true
Q2PROBE outcome: threw CancellationError: CancellationError()
Q2PROBE keeper players: 0
```

The label "call ended without a tick" predates the tick step: in this run the adapter call's wait came after the one tick.
