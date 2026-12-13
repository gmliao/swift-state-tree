// expect-error: sending 'access' risks causing data races
import SwiftStateTurns
func actSendingParameter<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> Int in
        keep(copy access)
        return 0
    }
}
