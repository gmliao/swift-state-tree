// expect-error: passing closure as a 'sending' parameter risks causing data races
import SwiftStateTurns
func actTask<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> Int in
        let held = copy access
        Task { _ = held.ticket() }
        return 0
    }
}
