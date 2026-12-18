// expect: compiles
import SwiftStateTurns
// #546 B3-1c (A8's control): the commit link owes through each of its four spellings, framed
// and frameless, `owes: []` included, and a plain commit apply still picks the plain overload.
func owingCommitCompiles<M: FlowHost>(_: M.Type, owed: M.Owed) where M.Frame == FlowNoFrame {
    let start = M.flow("o", call: Int.self)
    _ = start.apply("c", yields: Int.self, commits: .cancelContract) { _, _, value in FlowOwing(value, owes: [owed]) }
    _ = start.apply("c", yields: Int.self, commits: .cancelContract) { _, value in FlowOwing(value, owes: []) }
    _ = start.apply("c", yields: Int.self, commits: .cancelContract) { _, value in value }
    _ = start.validate("c", yields: Int.self, commits: .cancelContract) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, value, _ in
        let next = value + 1
        return .init(next, owes: [owed])
    }
    _ = start.prepare("c", resolving: Int.self, yields: Int.self, commits: .cancelContract) { _, value in value } run: { ask, _ in ask } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, resolved, _ in FlowOwing(resolved, owes: [owed]) }
    _ = start.prepare("c", resolving: Int.self, yields: Int.self, carrying: Int.self, commits: .cancelContract) { _, value in FlowAsk(value, payload: value) } run: { _, payload, _ in payload } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, resolved, _ in FlowOwing(resolved, owes: [owed]) }
}
