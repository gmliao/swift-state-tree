// MUST NOT compile at the patch: a step generic over its wait policy no longer reaches `.wait`
// (P7-wait-control's typed function, which compiled before the patch).
import SwiftStateTurns
func typed<M: FlowHost, W: FlowWaitPolicy>(_ key: W.Key) -> FlowStepTo<M, Int, Int, W> { .wait(key) }
