// KeeperStepBench's adapter mode (#546 B2-3, B2-D10): steps the transport adapter's turn core
// from a binary outside SwiftStateTreeTransport, so scripts/check-turns-inlinable.sh can check
// that the adapter's step path is specialized on `TransportAdapter` / `AdapterMachine` (its
// symbols), and that it runs in the detector's build without a report.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// Builds an adapter on the bench's keeper and steps its core `steps` times: each step is one
/// send (`setSyncStreamDetail`, a non-test entry), made outside a segment, so it runs a segment
/// that steps it (`TurnActor.runSegment`, `TurnCore.step`). A query wouldn't: it answers through
/// `stepAnswer` and runs a segment only when its answer dirtied the core (Review on #1246).
/// Returns the number of steps and the detail the machine holds after the last, which only a
/// step can have set.
func adapterStepBenchRun(steps: Int) async -> (steps: Int, detail: Int) {
    let keeper = LandKeeper<BenchState>(
        definition: benchDefinition(),
        initialState: BenchState(),
        autoStartLoops: false,
        landID: "adapter-step-bench:\(UUID().uuidString)"
    )
    let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "adapter-step-bench")
    for i in 0 ..< steps {
        await adapter.setSyncStreamDetail(SyncStreamRecordingDetail(rawValue: i & 3))
    }
    let detail = await adapter.syncStreamDetailOnMachine?.rawValue ?? -1
    await keeper.forceShutdown()
    return (steps, detail)
}
