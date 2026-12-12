// expect: compiles
import SwiftStateTurns
// The access's operations in the body, and the values they answer, come back.
func actCompiles<M: FlowHost>(_ worker: FlowWorker<M>) async -> Int? where M.FlowAccess == SnippetAccess {
    let first = await worker.interimAct { access in access.ticket() }
    let both = await worker.interimAct { access in access.ticket() + (first ?? 0) }
    let plain = await worker.interimAct {}
    return plain ? both : nil
}
