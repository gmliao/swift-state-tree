// KeeperStepBench's adapter mode (#546 B2-3, B2-D10): steps the transport adapter's turn core
// from a binary outside SwiftStateTreeTransport, so scripts/check-turns-inlinable.sh can check
// that the adapter's step path is specialized on `TransportAdapter` / `AdapterMachine` (its
// symbols), and that it runs in the detector's build without a report.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// Builds an adapter on the bench's keeper and steps its core `steps` times: each step is one
/// `.lagPolicy` query (`setSyncLagPolicy`, a non-test entry), made outside a segment, so it steps
/// at once. Returns the number of steps.
func adapterStepBenchRun(steps: Int) async -> Int {
    let keeper = LandKeeper<BenchState>(
        definition: benchDefinition(),
        initialState: BenchState(),
        autoStartLoops: false,
        landID: "adapter-step-bench:\(UUID().uuidString)"
    )
    let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "adapter-step-bench")
    for _ in 0 ..< steps {
        await adapter.setSyncLagPolicy(.default)
    }
    await keeper.forceShutdown()
    return steps
}
