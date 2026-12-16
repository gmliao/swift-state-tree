// MUST NOT compile (F2a): an answer on `.wait`, the typed static.
import SwiftStateTurns
func round<M: FlowHost, W: FlowWaitPolicy>(_ key: W.Key, _ token: consuming FlowAnswerToken) -> FlowStepTo<M, Int, Int, W> {
    .wait(key, answer: token.reply(1))
}
