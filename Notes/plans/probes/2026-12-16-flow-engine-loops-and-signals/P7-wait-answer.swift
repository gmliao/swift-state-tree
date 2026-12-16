// MUST NOT compile (F2a): an answer on `.wait`, the erased static.
import SwiftStateTurns
func round<M: FlowHost>(_ key: M.BarrierKey, _ token: consuming FlowAnswerToken) -> FlowStepNext<M> {
    .wait(key, answer: token.reply(1))
}
