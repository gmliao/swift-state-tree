// expect-error: 'host' is inaccessible due to 'private' protection level
import SwiftStateTurns
// The access keeps its actor private: the body can't reach it to send to it later.
func actReachesActor<M: FlowHost>(_ worker: FlowWorker<M>) async where M.FlowAccess == SnippetAccess {
    _ = await worker.interimAct { access -> Int in
        let host = access.host
        Task { _ = await host.nextTicket() }
        return 0
    }
}
