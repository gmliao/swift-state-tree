// MUST NOT compile: a post-commit gate (`Waits == FlowNoWaits`) has no `.wait`.
import SwiftStateTurns
func postGate<M: FlowHost>() -> FlowGate<M, Never, Never, Int, FlowNoWaits> { .wait(fatalError()) }
