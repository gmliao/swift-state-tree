import SwiftStateTree
import SwiftStateTurns

/// `TransportAdapter` on the turn core (#546 B1; plan
/// `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §3): a `TurnActor` on the keeper's
/// executor, as the keeper's own core is (`LiveLandTurns`). Its one effect is a flow's work
/// (B2-1, `TransportAdapter+Flows.swift`); it has no output.
extension TransportAdapter: TurnActor {
    package typealias M = AdapterMachine

    @concurrent package nonisolated func perform(_ effect: AdapterMachine.Effect) async -> AdapterMachine.Input? {
        switch effect {
        case .flow(let seam, let call): .result(seam, await flowRun(seam, call, behavior: flowBehavior))
        }
    }

    package func flush(_ outputs: consuming [AdapterMachine.Output]) {
        for output in outputs {
            switch output {
            #if DEBUG
            case .nestedEntryProbe: noteNestedEntryProbe()
            #endif
            }
        }
    }

    /// Whether a background sync (a flow) is live.
    var hasLiveBackgroundSyncs: Bool { !core.read { $0.flows.records.isEmpty } }

    /// Whether the lag timer's sync request of `epoch` is live (one in flight per epoch).
    func lagSyncLive(epoch: UInt64) -> Bool {
        let behavior = flowBehavior
        return core.read { $0.lagSyncLive(epoch: epoch, behavior) }
    }

    /// Tests: returns once no background sync is live, or when the caller's task is cancelled.
    func waitForBackgroundIdleForTesting() async {
        _ = try? await sendAndWait(.awaitIdle, cancellation: .cancelsCall)
    }
}
