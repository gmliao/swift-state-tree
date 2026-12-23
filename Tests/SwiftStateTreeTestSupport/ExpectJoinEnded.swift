// #546 cut 1, 1c-3 (the 1c-3 plan, §2.2): a row checks how a join ended, whichever entrance
// carried it. By calls the caller is thrown the error object; by mail the keeper's reply carries
// a reason, which the adapter (`MailedJoinAnswer`) or the keeper's facade maps back. So a row
// names the end, not the type, and the end's text is checked: a check that only some error came
// would accept any failure.

import SwiftStateTree
import SwiftStateTreeTransport
import Testing

/// How a join is expected to end.
package enum ExpectedJoinEnd: Sendable, CustomStringConvertible {
    /// The land closed under the join: `LandInputRejection.landClosed` by calls,
    /// `JoinError.landShuttingDown` by mail (the reply's `landClosed`; the client is told to retry).
    /// By calls the second is another answer, which other rows pin, so each mode takes its own only.
    case landClosed
    /// A refusal whose text contains `text`: a resolver's failure or a land's own error. By calls
    /// the thrown error's description, by mail the reply's reason (`MailedJoinRefusal`,
    /// `JoinError.custom`). `byCalls`: what the thrown object has to be, asked by calls only; a row that
    /// knows its error's type gives it.
    case refused(containing: String, byCalls: (@Sendable (any Error) -> Bool)? = nil)
    /// A cancellation: `CancellationError` by calls. By mail a refusal that kept its cancellation, or,
    /// from the keeper's own facade, `CancellationError` again.
    case cancelled

    package var description: String {
        switch self {
        case .landClosed: "the land closed"
        case let .refused(text, _): "a refusal naming \"\(text)\""
        case .cancelled: "a cancellation"
        }
    }
}

/// Why `error` isn't the join end `expected` for a join that `channel` carried; nil when it is.
package func joinEndMismatch(
    _ error: (any Error)?, _ expected: ExpectedJoinEnd, by channel: MembershipChannel = .environmentDefault
) -> String? {
    guard let error else { return "the join didn't fail; expected \(expected)" }
    let matches: Bool
    switch expected {
    case .landClosed:
        matches = switch channel {
        case .calls: (error as? LandInputRejection) == .landClosed
        case .mail: (error as? JoinError) == .landShuttingDown
        }
    case let .refused(text, byCalls):
        matches = !text.isEmpty && !isCancelledJoin(error) && joinEndMessage(error).contains(text)
            && (channel == .mail || !(error is MailedJoinRefusal) && byCalls?(error) != false)
    case .cancelled:
        matches = channel == .mail ? isCancelledJoin(error) : error is CancellationError
    }
    return matches ? nil : "the join ended with \(type(of: error)) \(error); expected \(expected), by \(channel)"
}

/// A cancellation by either entrance.
private func isCancelledJoin(_ error: any Error) -> Bool {
    if error is CancellationError { return true }
    if let refusal = error as? MailedJoinRefusal, case .cancelled = refusal.refusal { return true }
    return false
}

/// The error's own message: a custom join error's text as given, not the enum's description
/// (`custom("…")` escapes the text it prints: an apostrophe comes out as `\'`); any other error
/// as it describes itself.
package func joinEndMessage(_ error: any Error) -> String {
    if case let .custom(message)? = error as? JoinError { return message }
    if let refusal = error as? MailedJoinRefusal { return refusal.description }
    return String(describing: error)
}

/// Records an issue unless `error` is the join end `expected`. `channel`: the process's mode, unless
/// the row picked its own.
package func expectJoinEnded(
    _ error: (any Error)?, _ expected: ExpectedJoinEnd, _ comment: String = "", by channel: MembershipChannel = .environmentDefault,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard let mismatch = joinEndMismatch(error, expected, by: channel) else { return }
    Issue.record(Comment(rawValue: comment.isEmpty ? mismatch : "\(comment): \(mismatch)"), sourceLocation: sourceLocation)
}

/// The error `body` threw, or nil when it returned.
package func joinFailure(_ body: () async throws -> Void) async -> (any Error)? {
    do {
        try await body()
        return nil
    } catch {
        return error
    }
}
