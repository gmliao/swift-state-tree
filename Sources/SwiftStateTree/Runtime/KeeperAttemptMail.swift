// The end of a join attempt, as mail (#546 cut 1, 1b-3; `Notes/plans/2026-12-22-authority-map-cut1.md`
// §5.3): the adapter posts it, never refused, with a reply credit in the keeper's table. The
// keeper ends the attempt's join if it hasn't inserted, or leaves the entry it inserted, and
// replies once.

import SwiftStateTurns

/// One join attempt of a session, named by the adapter: its start key and the session. The keeper
/// keeps it on the attempt's join and on the entry that join inserts, and an end is matched by it.
@PlainData
package struct KeeperAttemptID: Hashable, Sendable {
    package let sessionID: SessionID
    package let startKey: UInt64

    package init(sessionID: SessionID, startKey: UInt64) {
        self.sessionID = sessionID
        self.startKey = startKey
    }
}

/// Why an attempt ended. The keeper does the same for each.
@PlainData
package enum KeeperAttemptEndReason: Sendable, Equatable {
    case sessionEnded, timedOut, routerEnded, superseded, removedByHost, refusedAtAnswer
}

/// What an attempt's end ends. One value, so that an end can't carry a mix no sender means: the
/// fallback to the session's own IDs exists only beside a generation. Without one it would let an
/// old attempt's late end remove the entry of a newer attempt on the same session ID.
@PlainData
package enum KeeperAttemptEndMatch: Sendable, Equatable {
    /// The join has no reply yet, so the adapter knows no generation: the attempt's join, or the
    /// entry it inserted meanwhile, and nothing else.
    case attempt(KeeperAttemptID)
    /// The entry the session was admitted under. `orSessionIDs`: when that entry has moved on, the
    /// one the session's own client and session IDs match. False while the session's own rejoin is
    /// in flight, and for a session bound without a join start.
    case entry(Epoch, orSessionIDs: Bool)
}

/// An attempt's end: what it ends. The reply's token travels beside it (`KeeperAttemptMail`).
@PlainData
package struct KeeperAttemptEnd: Sendable {
    package let match: KeeperAttemptEndMatch
    package let reason: KeeperAttemptEndReason
    package let player: PlayerID
    package let clientID: ClientID
    package let sessionID: SessionID

    package init(match: KeeperAttemptEndMatch, reason: KeeperAttemptEndReason, player: PlayerID, clientID: ClientID,
                 sessionID: SessionID) {
        self.match = match
        self.reason = reason
        self.player = player
        self.clientID = clientID
        self.sessionID = sessionID
    }
}

/// An attempt's join: who joins. Values only, except the opaque `services`
/// the entry keeps. It carries no cancel flag and no callback: the attempt's end is a message.
package struct KeeperAttemptJoin: Sendable {
    package let attempt: KeeperAttemptID
    package let session: PlayerSession
    package let clientID: ClientID
    package let services: LandServices
    /// The transport admits the session in the insert's step.
    package let admitThroughTransport: Bool
    /// The router's attempt number, nil for an unnumbered join (#548).
    package let routerAttempt: UInt64?

    package init(attempt: KeeperAttemptID, session: PlayerSession, clientID: ClientID, services: LandServices,
                 admitThroughTransport: Bool, routerAttempt: UInt64?) {
        self.attempt = attempt
        self.session = session
        self.clientID = clientID
        self.services = services
        self.admitThroughTransport = admitThroughTransport
        self.routerAttempt = routerAttempt
    }

    /// The same join as a call's, which the join flow begins with.
    var call: KeeperJoinCall {
        var call = KeeperJoinCall(session: session, clientID: clientID, sessionID: attempt.sessionID, services: services,
                                  admitThroughTransport: admitThroughTransport)
        call.routerAttempt = routerAttempt
        call.attemptID = attempt
        return call
    }
}

/// The messages the keeper takes as guaranteed mail. The sender bounds them: one join and one end
/// per attempt. `token` names the reply: the port takes it from the reply's credit (#1767), so a
/// message can't name another one.
package enum KeeperAttemptMail: Sendable {
    case requested(KeeperAttemptJoin, token: UInt64)
    case ended(KeeperAttemptEnd, token: UInt64)
}

/// The keeper's replies about an attempt. One type for the join and for its end: a conversation has
/// one reply type per direction between two machines (#1736 §5.1). The token says which request a
/// reply answers.
@PlainData
package enum KeeperAttemptReply: ConversationReply, Equatable {
    case join(Join)
    case end(End)
    /// The keeper ended before it decided.
    case replierEnded(ConversationEnd)

    /// The answer to an attempt's join.
    @PlainData
    package enum Join: Sendable, Equatable {
        /// In; `admitted`: the transport admitted the session in the insert's step.
        case inserted(Epoch, admitted: Bool)
        /// The land's own `CanJoin` denied it.
        case denied(reason: String?)
        /// A newer attempt of the player had it.
        case stale
        case refused(Refusal)
        /// The land failed after the admission, which the transport undoes.
        case failedAfterAdmission(Epoch, Refusal)
        case landClosed
    }

    /// Why a join was refused, as far as the router tells the reasons apart.
    @PlainData
    package enum Refusal: Sendable, Equatable {
        case join(JoinError)
        /// A cancellation, bare or wrapped in a resolver's failure, with the error as text: the
        /// client is told that text when no budget answers for the join.
        case cancelled(String)
        /// Any other error, as text.
        case other(String)
    }

    /// The answer to an attempt's end.
    @PlainData
    package enum End: Sendable, Equatable {
        /// The attempt's join ended before it inserted.
        case voided
        /// The attempt's entry left, and its leave has finished deciding.
        case leftEntry(Epoch)
        /// Neither a join nor an entry of the attempt was there.
        case nothing
        /// The land closed: it has the departures.
        case landClosed
    }
}

extension KeeperAttemptReply.Refusal {
    init(_ error: any Error) {
        switch error {
        case let error as JoinError: self = .join(error)
        // One reason for a land that is closing, whichever error its kind of land throws: a
        // tickless land's is `landClosed`, a bare name the client isn't told by mail.
        case LandInputRejection.landClosed: self = .join(.landShuttingDown)
        case _ where ResolverExecutionError.isCancellation(error): self = .cancelled("\(error)")
        default: self = .other("\(error)")
        }
    }
}

/// The land failed after the transport admitted the join's session: a mailed join's answer names
/// the entry, so that the adapter undoes the admission. A caller gets the cause alone.
struct KeeperJoinFailedAfterAdmission: Error {
    let entry: Epoch
    let refusal: KeeperAttemptReply.Refusal
}

/// A flow's answer in a batch, for whoever the flow answers.
enum KeeperFlowReply {
    case caller(InputID, Result<KeeperReply, any Error>)
    case conversation(token: UInt64, KeeperAttemptReply)
}

extension Turn where M == KeeperModel {
    mutating func send(_ reply: KeeperFlowReply) {
        switch reply {
        case let .caller(caller, result): self.reply(to: caller, result)
        case let .conversation(token, reply): owe(.attemptReply(token: token, reply))
        }
    }
}

extension FlowHandoff {
    /// `reply` for the same target.
    func replying(_ reply: FlowExit<any FlowValue>) -> FlowHandoff {
        switch target {
        case let .caller(caller): FlowHandoff(caller: caller, reply: reply)
        case let .conversation(token): FlowHandoff(conversation: token, reply: reply)
        case .nobody: preconditionFailure("FlowHandoff: a handoff answers somebody")
        }
    }
}

/// What a keeper step owes its host.
@PlainData
enum KeeperOwed: Sendable {
    case attemptReply(token: UInt64, KeeperAttemptReply)
    /// Every credit but `keeping`'s gets its terminal reply. Owed, not done in the step, so that it
    /// runs behind the replies the same step owes.
    case attemptRepliesEnd(keeping: [UInt64])
}

extension KeeperMail: TakesGuaranteedMail {
    init(guaranteed: KeeperAttemptMail) {
        switch guaranteed {
        case let .requested(join, token): self = .attemptRequested(join, token: token)
        case let .ended(end, token): self = .attemptEnded(end, token: token)
        }
    }
}

// The replier's contract (`ConversationReplier`), and an end's mail. Its step is in
// `KeeperMachine.swift` with the other steps that borrow the side store (`attemptEndedStep`).
extension KeeperModel {
    static func conversationReplyToken(of command: KeeperOwed) -> UInt64? {
        if case let .attemptReply(token, _) = command { token } else { nil }
    }

    static func conversationTerminalReply(token: UInt64, end: ConversationEnd) -> KeeperOwed {
        .attemptReply(token: token, .replierEnded(end))
    }

    /// The join's answer as its reply. A caller's errors map to the reasons the router tells apart.
    static func joinReply(_ answer: FlowExit<any FlowValue>) -> KeeperAttemptReply.Join {
        switch answer {
        case let .done(value):
            switch value as? KeeperJoinFlowAnswer {
            case let .committed(committed, admitted)?: .inserted(committed.entryGeneration, admitted: admitted)
            case let .denied(reason)?: .denied(reason: reason)
            case .stale?: .stale
            case nil: preconditionFailure("#546 1b-4: a join flow answers a KeeperJoinFlowAnswer")
            }
        case let .refused(error), let .failed(error):
            switch error {
            case let error as KeeperJoinFailedAfterAdmission: .failedAfterAdmission(error.entry, error.refusal)
            // The drain exit, which an end of the attempt leaves through too.
            case JoinError.landShuttingDown, LandInputRejection.landClosed: .landClosed
            default: .refused(KeeperAttemptReply.Refusal(error))
            }
        }
    }

    /// A flow's own exit, decided by the flow that ended (#1767). A leave's answer goes through
    /// the host (`leaveFlowAnswers`), so only its refusals come here. Any other name is a bug: an
    /// assert in debug, the terminal reply in release.
    static func conversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> KeeperOwed {
        switch flow {
        case joinFlowName:
            return .attemptReply(token: token, .join(joinReply(answer)))
        case leaveFlowName:
            if case let .refused(error) = answer, error as? LandInputRejection == .landClosed {
                return .attemptReply(token: token, .end(.landClosed))
            }
            return .attemptReply(token: token, .replierEnded(.failed))
        default:
            assertionFailure("KeeperModel: a conversation's answer from an unknown flow '\(flow)' (#1767)")
            return .attemptReply(token: token, .replierEnded(.failed))
        }
    }

    /// An attempt's join taken as mail: behind `.land`, as its end is.
    mutating func attemptRequestTaken(_ join: KeeperAttemptJoin, token: UInt64, _ turn: inout MailTurn<KeeperModel>) {
        guard !turn.queue(.attemptRequested(join, token: token), behind: .land) else { return }
        turn.owe(.attemptReply(token: token, .join(.landClosed)))
    }

    /// An attempt's end taken as mail. It steps behind `.land`, in the order it was taken, so
    /// behind the begin of a join taken before it. A land that ended has the departures. (The
    /// sender attached its transport first, which binds the core: an unbound core takes no end.)
    mutating func attemptEndTaken(_ end: KeeperAttemptEnd, token: UInt64, _ turn: inout MailTurn<KeeperModel>) {
        guard !turn.queue(.attemptEnded(end, token: token), behind: .land) else { return }
        turn.owe(.attemptReply(token: token, .end(.landClosed)))
    }
}

extension LiveLandTurns {
    package func runOwed(_ owed: [KeeperOwed]) {
        for command in owed {
            switch command {
            case let .attemptReply(token, reply): keeperBehavior.flowReads?.attemptReplies.reply(token, reply)
            case let .attemptRepliesEnd(keeping): keeperBehavior.flowReads?.attemptReplies.teardown(keeping: Set(keeping))
            }
        }
    }
}

extension LandKeeper {
    package nonisolated func postAttemptJoin(_ join: KeeperAttemptJoin, reply: ReplyCredit<KeeperAttemptReply>) {
        postAttempt(.requested(join, token: reply.token), reply)
    }

    package nonisolated func postAttemptEnd(_ end: KeeperAttemptEnd, reply: ReplyCredit<KeeperAttemptReply>) {
        postAttempt(.ended(end, token: reply.token), reply)
    }

    /// Registered before the post, so a message the core takes never lacks its credit.
    private nonisolated func postAttempt(_ mail: KeeperAttemptMail, _ reply: ReplyCredit<KeeperAttemptReply>) {
        guard let core = liveTurns, let replies = core.keeperBehavior.flowReads?.attemptReplies else {
            preconditionFailure("#546: only a live keeper takes an attempt's messages")
        }
        replies.register(reply)
        #if DEBUG
        let (session, point) = mail.heldAt
        if core.keeperHolds.holdAttemptMail(of: session, at: point, { core.post(guaranteed: mail) }) { return }
        #endif
        core.post(guaranteed: mail)
    }
}

#if DEBUG
extension KeeperAttemptMail {
    /// Its session, and the facade's hold point the call it replaces passes: a join's `.join`, a
    /// member's leave's `.leave`. By calls no leave is made for an entry the keeper removed itself,
    /// nor for a join that isn't in yet, so those ends pass none.
    var heldAt: (SessionID, LandKeeperHoldPoint?) {
        switch self {
        case let .requested(join, _): return (join.attempt.sessionID, .join)
        case let .ended(end, _):
            guard case .entry = end.match, end.reason != .superseded, end.reason != .removedByHost else { return (end.sessionID, nil) }
            return (end.sessionID, .leave)
        }
    }
}
#endif
