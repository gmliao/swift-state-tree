// expect-error: cannot convert value of type 'FlowOwing<
import SwiftStateTurns
// #1736 §5.2: a trigger flow owes only from its commit link; an `.apply` that isn't the commit
// can't return `FlowOwing`.
func owingTriggerNonCommitApply<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("t", trigger: Int.self)
        .apply("a", yields: Int.self) { _, _, value in FlowOwing(value, owes: [owed]) }
}
