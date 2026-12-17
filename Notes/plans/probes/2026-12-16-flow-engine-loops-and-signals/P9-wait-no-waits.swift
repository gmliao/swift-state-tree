// MUST NOT compile: `onSignal`'s return type (and a post-commit step's), `Waits == FlowNoWaits`,
// has no `.wait`, even with a valid key.
import SwiftStateTurns
func onSignalRound<M: FlowHost>(_ key: M.BarrierKey) -> FlowStepTo<M, Int, Int, FlowNoWaits> { .wait(key) }
