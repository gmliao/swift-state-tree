// #546 cut 1, 1c-3 S2: the keeper's own join (its facade, with no adapter) sent as the adapter
// sends one, so that the keeper's suites run through both entrances. DEBUG only; a release build
// has the call alone.

#if DEBUG
import SwiftStateTurns
import Synchronization

/// Which entrance the keeper's facade join takes. Mail has no caller's cancel: a mailed join ends by a
/// message, which the facade doesn't send. So a join whose caller tells the keeper that its attempt
/// ended (`attemptEnded`, `inserted`), or whose handle the adapter waits on, always goes by call.
package enum KeeperJoinEntrance {
    /// By mail: the process's channel, unless a test runs its body with another value.
    @TaskLocal package static var testDefault: Bool = MembershipTestEnvironment.mail

    /// Joins posted by this keeper's facade and not yet begun, by token: what a mailed join's values
    /// don't carry, for the step that begins it.
    struct Pending: Sendable {
        /// Far above the adapter's tokens, which count from 1 on the same reply table.
        private(set) var lastToken: UInt64 = 1 << 40
        private var calls: [UInt64: KeeperJoinCall] = [:]

        mutating func add(_ call: KeeperJoinCall) -> (token: UInt64, call: KeeperJoinCall) {
            lastToken += 1
            var call = call
            call.callerCancellation = nil
            call.attemptID = KeeperAttemptID(sessionID: call.sessionID, startKey: lastToken)
            calls[lastToken] = call
            return (lastToken, call)
        }

        var isEmpty: Bool { calls.isEmpty }

        mutating func take(_ token: UInt64) -> KeeperJoinCall? { calls.removeValue(forKey: token) }
    }

    /// The one mail of a facade join's own mailbox: its reply.
    private struct ReplyMail: RepliesTo {
        let reply: KeeperAttemptReply
        init(reply: KeeperAttemptReply, for _: UInt64) { self.reply = reply }
    }

    /// A reply credit for `token` whose reply goes to `receive`. Issued on a mailbox of its own, as an
    /// adapter's is on its core's, so the keeper's table takes it like any other.
    static func credit(for token: UInt64, _ receive: @escaping @Sendable (KeeperAttemptReply) -> Void) -> ReplyCredit<KeeperAttemptReply> {
        let mailbox = TurnMailbox<ReplyMail>(capacity: 1)
        return mailbox.reserveGuaranteedReply(for: token) {
            guard let mail = mailbox.removeHead(atOrBelow: mailbox.watermark) else { preconditionFailure("a facade join's wake has its reply") }
            receive(mail.reply)
        }
    }

    /// The call's outcome for the reply. An error without a type of its own keeps its text.
    static func outcome(_ reply: KeeperAttemptReply) throws -> KeeperJoinOutcome {
        guard case let .join(join) = reply else { throw JoinError.landShuttingDown }
        switch join {
        case let .inserted(generation, admitted): return .inserted(entryGeneration: generation, admitted: admitted)
        case let .denied(reason): return .notInserted(.deny(reason: reason))
        case .stale: return .notInserted(.allow, refusedStale: true)
        case .landClosed: throw JoinError.landShuttingDown
        case let .refused(refusal), let .failedAfterAdmission(_, refusal):
            switch refusal {
            case let .join(error): throw error
            case .cancelled: throw CancellationError()
            case let .other(text): throw MailedJoinError(description: text)
            }
        }
    }
}

/// An error a mailed join was refused with, as the text its reply carries.
package struct MailedJoinError: Error, Equatable, CustomStringConvertible {
    package let description: String
}

extension KeeperBehavior {
    /// The call a mailed join begins as. The keeper's own join sent as mail for a test comes with its
    /// harness marks and its intake; an adapter's carries values only, and an attached harness still
    /// counts its arrival.
    func mailedJoinCall(_ join: KeeperAttemptJoin, token: UInt64) -> KeeperJoinCall {
        var call = flowReads?.facadeJoins.withLock { $0.take(token) } ?? join.call
        if call.harnessMarks == nil { call.harnessMarks = flowReads?.mailedJoinMarks?(call.sessionID) }
        return call
    }
}

extension LiveLandTurns {
    /// The facade's join as guaranteed mail, awaited until its reply.
    func joinByMail(_ call: KeeperJoinCall) async throws -> KeeperJoinOutcome {
        guard let reads = keeperBehavior.flowReads else { preconditionFailure("#546: only a live keeper takes a join by mail") }
        let (token, call) = reads.facadeJoins.withLock { $0.add(call) }
        let reply: KeeperAttemptReply = await withCheckedContinuation { continuation in
            reads.attemptReplies.register(KeeperJoinEntrance.credit(for: token) { continuation.resume(returning: $0) })
            post(guaranteed: .requested(
                KeeperAttemptJoin(attempt: KeeperAttemptID(sessionID: call.sessionID, startKey: token), session: call.session, clientID: call.clientID,
                                  services: call.services, admitThroughTransport: call.admitThroughTransport, routerAttempt: call.routerAttempt),
                token: token))
        }
        // Answered before its begin (the land's end): the marks of a join refused before its intake.
        if reads.facadeJoins.withLock({ $0.take(token) }) != nil { markJoinRefusedBeforeIntake(call.sessionID) }
        return try KeeperJoinEntrance.outcome(reply)
    }
}
#endif
