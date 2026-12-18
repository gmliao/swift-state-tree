// expect-error: cannot convert value of type 'FlowOwing<
import SwiftStateTurns
// #546 B3-1c (A8): only the commit link owes; a `.validate` that isn't the commit can't return `FlowOwing`.
func owingNonCommitValidate<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("o", call: Int.self)
        .validate("v", yields: Int.self) { _, _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, _, value, _ in FlowOwing(value, owes: [owed]) }
}
