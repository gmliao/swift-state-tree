// expect-error: 'FlowCallerWaits
import SwiftStateTurns
// #1637 PR 1b (P9): past the commit link a gate can't spell `.wait`, even with a valid key.
func waitPostCommitGate<M: FlowHost>(_: M.Type, key: M.BarrierKey) {
    _ = M.flow("p", call: Int.self)
        .apply("c", yields: Int.self, commits: .cancelContract) { _, _, value in value }
        .gate("g", yields: Int.self, maxRuns: 2) { _, _, _, _ in .wait(key) }
}
