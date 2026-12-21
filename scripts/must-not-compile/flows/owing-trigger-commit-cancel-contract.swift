// expect-error: has no member 'cancelContract'
import SwiftStateTurns
// #1736 §5.2: a trigger has no caller, so no cancel contract; its commit is `.replies`.
func owingTriggerCommitCancelContract<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("t", trigger: Int.self)
        .apply("c", yields: Int.self, commits: .cancelContract) { _, _, value in FlowOwing(value, owes: [owed]) }
}
