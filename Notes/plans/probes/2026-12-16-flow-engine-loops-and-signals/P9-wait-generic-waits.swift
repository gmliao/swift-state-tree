// MUST NOT compile at the patch: a step generic over its wait policy no longer reaches `.wait`,
// even with a valid key (P7-wait-control's typed function compiled before the patch).
import SwiftStateTurns
func typed<M: FlowHost, W: FlowWaitPolicy>(_ key: M.BarrierKey) -> FlowStepTo<M, Int, Int, W> { .wait(key) }
