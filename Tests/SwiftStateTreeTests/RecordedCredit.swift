@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTurns

/// A reply credit that records what happens to it, in place of the adapter's mailbox.
final class RecordedCredit: ReplyCredit<KeeperAttemptReply>, @unchecked Sendable {
    let log: EventLog
    init(_ token: UInt64, _ log: EventLog) { self.log = log; super.init(token: token) }
    override func accept() { log.append("\(token) accepted") }
    override func post(_ reply: KeeperAttemptReply) {
        switch reply {
        case let .end(end): log.append("\(token) \(end)")
        case let .join(join): log.append("\(token) \(join)")
        case let .replierEnded(end): log.append("\(token) replierEnded \(end)")
        }
    }
    override func cancel() { log.append("\(token) cancelled") }
}
