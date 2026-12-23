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
    case landClosed
    /// A refusal whose text contains `text`: a resolver's failure or a land's own error. By calls
    /// the thrown error's description, by mail the reply's reason (`MailedJoinRefusal`,
    /// `JoinError.custom`).
    case refused(containing: String)
    /// A cancellation: `CancellationError` by calls, a refusal that kept its cancellation by mail.
    case cancelled

    package var description: String {
        switch self {
        case .landClosed: "the land closed"
        case let .refused(text): "a refusal naming \"\(text)\""
        case .cancelled: "a cancellation"
        }
    }
}

/// Why `error` isn't the join end `expected`; nil when it is.
package func joinEndMismatch(_ error: (any Error)?, _ expected: ExpectedJoinEnd) -> String? {
    guard let error else { return "the join didn't fail; expected \(expected)" }
    let matches: Bool
    switch expected {
    case .landClosed:
        matches = (error as? LandInputRejection) == .landClosed || (error as? JoinError) == .landShuttingDown
    case let .refused(text):
        // A cancellation isn't a refusal in either mode: by calls the thrown CancellationError,
        // by mail a refusal that kept its cancellation (Review on #1794).
        matches = !text.isEmpty && !isCancellation(error) && joinEndMessage(error).contains(text)
    case .cancelled:
        matches = isCancellation(error)
    }
    return matches ? nil : "the join ended with \(type(of: error)) \(error); expected \(expected)"
}

/// A cancellation, by either entrance: `CancellationError` by calls, a refusal that kept its
/// cancellation by mail.
private func isCancellation(_ error: any Error) -> Bool {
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

/// Records an issue unless `error` is the join end `expected`.
package func expectJoinEnded(
    _ error: (any Error)?, _ expected: ExpectedJoinEnd, _ comment: String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard let mismatch = joinEndMismatch(error, expected) else { return }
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
