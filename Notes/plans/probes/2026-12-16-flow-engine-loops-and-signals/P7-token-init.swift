// MUST NOT compile (F3): a host module mints an answer token.
import SwiftStateTurns
func mint(_ instance: FlowInstanceID) -> FlowAnswerToken { FlowAnswerToken(instance: instance) }
