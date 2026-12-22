// expect: compiles
import SwiftStateTurns
// #1736 §5.2 (the control): a trigger flow's commit link owes through each of its four
// spellings, framed and frameless, after an `.after` too.
func owingTriggerCommitCompiles<M: FlowHost>(_: M.Type, owed: M.Owed) where M.Frame == FlowNoFrame {
    let start = M.flow("t", trigger: Int.self)
    _ = start.apply("c", yields: Int.self, commits: .replies) { _, _, value in FlowOwing(value, owes: [owed]) }
    _ = start.apply("c", yields: Int.self, commits: .replies) { _, value in FlowOwing(value, owes: []) }
    _ = start.after("a", delay: .seconds(1)).apply("c", yields: Int.self, commits: .replies) { _, value in FlowOwing(value, owes: [owed]) }
    _ = start.validate("c", yields: Int.self, commits: .replies) { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, value, _ in
        FlowOwing(value, owes: [owed])
    }
    _ = start.prepare("c", resolving: Int.self, yields: Int.self, commits: .replies) { _, value in value } run: { ask, _ in ask } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, resolved, _ in FlowOwing(resolved, owes: [owed]) }
    _ = start.prepare("c", resolving: Int.self, yields: Int.self, carrying: Int.self, commits: .replies) { _, value in FlowAsk(value, payload: value) } run: { _, payload, _ in payload } validate: { _, _ -> FlowVerdict<Void> in .accept(()) } apply: { _, resolved, _ in FlowOwing(resolved, owes: [owed]) }
}
