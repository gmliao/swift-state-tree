// expect: compiles
import SwiftStateTurns
// The plain act takes no access, so a host whose access is Never runs it.
func actPlainOnNeverHost<M: FlowHost>(_ worker: FlowWorker<M>) async -> Bool where M.FlowAccess == Never {
    await worker.interimAct {}
}
