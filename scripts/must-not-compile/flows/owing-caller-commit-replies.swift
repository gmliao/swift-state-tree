// expect-error: has no member 'replies'
import SwiftStateTurns
// #1736 §5.2: `.replies` is a trigger's commit; a caller's flow commits with its cancel contract.
func owingCallerCommitReplies<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("o", call: Int.self)
        .apply("c", yields: Int.self, commits: .replies) { _, _, value in FlowOwing(value, owes: [owed]) }
}
