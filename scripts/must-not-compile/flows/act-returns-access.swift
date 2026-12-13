// expect-error: conformance of 'SnippetAccess' to 'Sendable' is unavailable
import SwiftStateTurns
func actReturnsAccess<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access in copy access }
}
