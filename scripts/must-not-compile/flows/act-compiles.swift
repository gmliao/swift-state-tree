// expect: compiles
import SwiftStateTurns
// The access's operations in the body, and the values they answer, come back.
func actCompiles<M: FlowHost>(_ worker: FlowWorker<M>) async -> Int? where M.FlowAccess == SnippetAccess {
    let first = await worker.act { access in access.ticket() }
    let both = await worker.act { access in access.ticket() + (first ?? 0) }
    let plain = await worker.act {}
    return plain ? both : nil
}
