// MUST NOT compile at the patch: a gate generic over its wait policy no longer reaches `.wait`.
import SwiftStateTurns
func typedGate<M: FlowHost, W: FlowWaitPolicy>(_ key: M.BarrierKey) -> FlowGate<M, Never, Never, Int, W> { .wait(key) }
