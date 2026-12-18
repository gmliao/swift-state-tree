// expect-error: cannot convert value of type 'FlowOwing<
import SwiftStateTurns
// #546 B3-1c (A8): only the commit link owes; an `.apply` that isn't the commit can't return `FlowOwing`.
func owingNonCommitApply<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("o", call: Int.self)
        .apply("a", yields: Int.self) { _, _, value in FlowOwing(value, owes: [owed]) }
}
