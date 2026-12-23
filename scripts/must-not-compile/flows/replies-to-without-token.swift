// expect-error: does not conform to protocol 'RepliesTo'
import SwiftStateTurns
// #1767: a reply's mail is made with the token of the request it answers, `init(reply:for:)`,
// the one conversion. A mail that still declares the old `init(reply:)` alone doesn't conform,
// so no adopter can build a reply that names no request.
enum OldReply: ConversationReply {
    case done
    case ended(ConversationEnd)
    static func replierEnded(_ end: ConversationEnd) -> OldReply { .ended(end) }
}

enum OldMail: RepliesTo {
    case reply(OldReply)
    init(reply: OldReply) { self = .reply(reply) }
}
