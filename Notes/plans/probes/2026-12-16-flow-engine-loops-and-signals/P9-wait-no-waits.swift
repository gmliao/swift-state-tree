// MUST NOT compile: `onSignal`'s return type (and a post-commit step's), `Waits == FlowNoWaits`,
// has no `.wait`, not even one taking a `Never` key.
import SwiftStateTurns
func onSignalRound<M: FlowHost>() -> FlowStepTo<M, Int, Int, FlowNoWaits> { .wait(fatalError()) }
