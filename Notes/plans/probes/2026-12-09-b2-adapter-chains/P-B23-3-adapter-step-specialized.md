# P-B23-3: is the adapter's turn-core step specialized in a release binary? (B2-3, B2-D10)

A cloud job (release builds don't run on the development Mac). It adds a throwaway `adapter` mode to `KeeperStepBench` at the commit in the `.out` header: the bench depends on `SwiftStateTreeTransport`, builds a `TransportAdapter` on the bench's keeper, and steps the adapter's core N times (each step one `.lagPolicy` query through `setSyncLagPolicy`). Not for merge; B2-3's code PR adds the real mode.

The probe source:

```swift
// PB3-3 throwaway (#546 B2-3 plan rev 0.5): steps the adapter's turn core from a binary outside
// SwiftStateTreeTransport, so the release build shows whether `TurnCore.step` and
// `TurnActor.runSegment` are specialized on `TransportAdapter` / `AdapterMachine`. Not for merge.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

func adapterStepProbeRun(steps: Int) async -> Int {
    let keeper = LandKeeper<BenchState>(
        definition: benchDefinition(),
        initialState: BenchState(),
        autoStartLoops: false,
        landID: "adapter-step-probe:\(UUID().uuidString)"
    )
    let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "adapter-step-probe")
    // Each call is one `.lagPolicy` query: one step of the adapter's core, outside a segment.
    for _ in 0 ..< steps {
        await adapter.setSyncLagPolicy(.default)
    }
    await keeper.forceShutdown()
    return steps
}
```

`main.swift` gets the `adapter` mode ahead of the `BenchKind` guard, and `Package.swift` adds `SwiftStateTreeTransport` to `KeeperStepBench`'s dependencies. Run 1 (v1): a plain release build (run, then `nm | swift demangle --simplified`, grepped for `TurnCore.step(` and `runSegment(` naming the adapter and the keeper), then the detector build (`-Xswiftc -assert-config -Xswiftc Debug`, mode `.fatal`, `adapter 2000` and `canary`). Run 2 (v2): the symbol leg again with full demangling and `scripts/check-turns-inlinable.sh`'s own sed (:116), for `TransportAdapter`, `AdapterMachine`, and the keeper's `LiveLandTurns` and `KeeperModel` as the control.
