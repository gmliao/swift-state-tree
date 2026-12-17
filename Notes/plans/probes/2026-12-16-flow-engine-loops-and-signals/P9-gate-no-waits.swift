// MUST NOT compile: a post-commit gate (`Waits == FlowNoWaits`) has no `.wait`, even with a valid key.
import SwiftStateTurns
func postGate<M: FlowHost>(_ key: M.BarrierKey) -> FlowGate<M, Never, Never, Int, FlowNoWaits> { .wait(key) }
