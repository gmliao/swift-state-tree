// expect-error: passing closure as a 'sending' parameter risks causing data races
import SwiftStateTurns
// A capture-list copy, cast back to an actor inside the task.
func actCaptureListDowncast<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> Int in
        let held = copy access
        Task { [held] in
            if let host = (held as Any) as? SnippetHost { _ = await host.nextTicket() }
        }
        return 0
    }
}
