// expect-error: sending 'held' risks causing data races
import SwiftStateTurns
func actTaskMainActor<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> Int in
        let held = copy access
        Task { @MainActor in _ = held.ticket() }
        return 0
    }
}
