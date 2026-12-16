// Control: `.wait` with no answer compiles (both statics).
import SwiftStateTurns
func erased<M: FlowHost>(_ key: M.BarrierKey) -> FlowStepNext<M> { .wait(key, owes: []) }
func typed<M: FlowHost, W: FlowWaitPolicy>(_ key: W.Key) -> FlowStepTo<M, Int, Int, W> { .wait(key) }
