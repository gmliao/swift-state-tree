// expect-error: cannot convert value of type 'FlowOwing<
import SwiftStateTurns
// #546 B3-1c (A8): only the commit link owes; a `.prepare` that isn't the commit can't return `FlowOwing`.
func owingNonCommitPrepare<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("o", call: Int.self)
        .prepare("p", resolving: Int.self, yields: Int.self) { _, _, value in value } run: { ask, _ in ask } validate: { _, _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, _, resolved, _ in FlowOwing(resolved, owes: [owed]) }
}
