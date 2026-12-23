// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` A4, Review's Q4): what the
// router's caller gets for a mail-mode attempt's answer. One pure function in the adapter's
// hand-off, with a row per case (`MailedJoinAnswerTests`). The router keeps its branches.

import SwiftStateTree

/// A refused join's reason when it has no error type of its own: a cancellation that kept its text,
/// or any other error as text (`KeeperAttemptReply.Refusal`).
package struct MailedJoinRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    package let refusal: KeeperAttemptReply.Refusal
    package var description: String {
        switch refusal {
        case let .join(error): "\(error)"
        case let .cancelled(text), let .other(text): text
        }
    }
}

/// The router's budget ended this join at the keeper (A5): the router answers with its timeout.
package struct JoinEndedByBudget: Error, Sendable, Equatable {}

/// The caller's answer for a mail-mode attempt.
package enum MailedJoinAnswer: Equatable {
    /// Bound, or flipped: the bind's own result (the session's `JoinResult`), which the hand-off makes.
    case bind(AttemptSuccess)
    /// No answer (`nil`): a deny, a stale attempt, a refused admission.
    case none
    case failure(MailedJoinError)

    /// The error the caller is thrown, by kind; compared in rows.
    package enum MailedJoinError: Equatable {
        case join(JoinError)
        case flip(JoinFlipError)
        case refused(MailedJoinRefusal)
        case timedOut
    }

    /// The answer for `answer`. A closing land needs no case here: the step that ends it answers
    /// every attempt in flight, so no reply's step finds one unanswered on it.
    package static func of(_ answer: AttemptAnswer) -> MailedJoinAnswer {
        switch answer {
        case let .success(told): return .bind(told)
        case .denied: return .none
        case .stale: return .none
        case .timedOut: return .failure(.timedOut)
        case let .refused(refusal): return .failure(error(refusal))
        case let .admissionFailed(reason): return .failure(.flip(flipError(reason)))
        case .notAttached: return .failure(.flip(.notAttached))
        // The join's drain exit: the client is told to retry, and it isn't counted as refused.
        case .landClosed: return .failure(.join(.landShuttingDown))
        // The error is a direct caller's. The router reads the close on the attempt's end.
        case .landFailed: return .failure(.join(.landShuttingDown))
        }
    }

    private static func flipError(_ reason: AttemptAdmissionFailure) -> JoinFlipError {
        switch reason {
        case .superseded: .superseded
        case .landClosed: .landClosed
        case .timeout: .timeout
        case .eventOverflow: .eventOverflow
        case .inboundOverflow: .inboundOverflow
        case .removedByHost: .removedByHost
        }
    }

    private static func error(_ refusal: KeeperAttemptReply.Refusal) -> MailedJoinError {
        if case let .join(error) = refusal { return .join(error) }
        return .refused(MailedJoinRefusal(refusal: refusal))
    }
}

extension AttemptAdmissionFailure {
    /// The reason a caller is told, from the flip error that failed the waiter; nil when nobody is
    /// left to answer (a disconnect) or the error isn't a waiter's failure.
    package init?(_ error: JoinFlipError) {
        switch error {
        case .superseded: self = .superseded
        case .landClosed: self = .landClosed
        case .timeout: self = .timeout
        case .eventOverflow: self = .eventOverflow
        case .inboundOverflow: self = .inboundOverflow
        case .removedByHost: self = .removedByHost
        case .disconnected, .onJoinFailed, .notAttached: return nil
        }
    }
}
