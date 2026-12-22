/// Who an answer goes to (#1746 §6.2, the maintainer: a flow answers a caller, a conversation
/// or nobody, and whoever has somebody to answer may wait).
///
/// - `caller`: the input whose continuation waits (`sendAndWait`), answered with `Turn.reply`.
/// - `conversation`: a conversation's request, by its plain reply token, answered by an owed
///   reply (`ConversationReplier`).
/// - `nobody`: nothing to answer, so nothing may wait for it.
///
/// One owner at a time: a flow's record holds the target until its exit answers it or hands it
/// over (`FlowHandoff`). From a handoff on, its host owes the answer, and the engine sends none.
package enum ReplyTarget: Sendable, Equatable {
    case caller(InputID)
    case conversation(token: UInt64)
    case nobody
}

extension ReplyTarget: PlainData { package static func _plainDataCheck() {} }
