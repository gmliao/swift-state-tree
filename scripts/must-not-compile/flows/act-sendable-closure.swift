// expect-error: capture of 'held' with non-Sendable type 'SnippetAccess' in a '@Sendable' closure
import SwiftStateTurns
func actSendableClosure<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> @Sendable () -> Int in
        let held = copy access
        return { held.ticket() }
    }
}
