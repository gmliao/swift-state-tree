// expect-error: 'inout sending' parameter '$0' is accessible to code in the current isolation context
import SwiftStateTurns
func actMutex<M: FlowHost>(_ worker: FlowWorker<M>, _ holder: AccessHolder) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> Int in
        let held = copy access
        holder.slot.withLock { $0 = held }
        return 0
    }
}
