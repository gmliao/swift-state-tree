// KeeperStepBench's adapter mode (#546 B2-3, B2-D10): steps the transport adapter's turn core
// from a binary outside SwiftStateTreeTransport, so scripts/check-turns-inlinable.sh can check
// that the adapter's step path is specialized on `TransportAdapter` / `AdapterMachine` (its
// symbols), and that it runs in the detector's build without a report.

import Foundation
import SwiftStateTree
import SwiftStateTreeTransport

/// Builds an adapter on the bench's keeper and steps its core `steps` times, each step a send
/// that runs a segment of its own (`TurnActor.runSegment`, `TurnCore.step`): the lag timer's
/// start and stop, alternately. A query wouldn't do (it answers through `stepAnswer`), and
/// neither would a send whose step leaves the core clean: `submit` runs a segment only when the
/// core is dirty, and the timer's start and stop dirty it (its key, its timer). Review on #1246
/// found both: round 0's queries and round 1's `.setSyncStreamDetail` steps entered no segment.
/// Returns the steps and the segments the core entered meanwhile (counted only with assertions
/// on, so the detector leg's build counts them; an optimized build prints 0).
func adapterStepBenchRun(steps: Int) async -> (steps: Int, segments: Int) {
    let keeper = LandKeeper<BenchState>(
        definition: benchDefinition(),
        initialState: BenchState(),
        autoStartLoops: false,
        landID: "adapter-step-bench:\(UUID().uuidString)"
    )
    let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "adapter-step-bench")
    await adapter.setSyncLagPolicy(.default)
    let before = await adapter.coreSegmentsEnteredForTesting
    for _ in 0 ..< steps / 2 {
        await adapter.cycleSyncLagTimerForBenchmark()
    }
    let segments = await adapter.coreSegmentsEnteredForTesting - before
    await keeper.forceShutdown()
    return (steps / 2 * 2, segments)
}
