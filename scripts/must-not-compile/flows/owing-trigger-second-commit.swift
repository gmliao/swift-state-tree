// expect-error: 'FlowTriggerCommitted' and 'FlowNoWaits' be equivalent
import SwiftStateTurns
// #1736 §5.2: a trigger flow has one commit link; past it (`FlowTriggerCommitted`) no second
// owing commit can be built.
func owingTriggerSecondCommit<M: FlowHost>(_: M.Type, owed: M.Owed) {
    _ = M.flow("t", trigger: Int.self)
        .apply("c", yields: Int.self, commits: .replies) { _, _, value in FlowOwing(value, owes: [owed]) }
        .apply("d", yields: Int.self, commits: .replies) { _, _, value in FlowOwing(value, owes: [owed]) }
}
