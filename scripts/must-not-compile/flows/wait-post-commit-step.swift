// expect-error: 'FlowCallerWaits
import SwiftStateTurns
// #1637 PR 1b (P9): past the commit link a step can't spell `.wait`, even with a valid key.
func waitPostCommitStep<M: FlowHost>(_: M.Type, key: M.BarrierKey) {
    _ = M.flow("p", call: Int.self)
        .apply("c", yields: Int.self, commits: .cancelContract) { _, _, value in value }
        .step("s", yields: Int.self) { _, _, _, _, _ in .wait(key) }
}
