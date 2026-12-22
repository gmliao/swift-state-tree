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
    case sessionEnded, timedOut, routerEnded, superseded, refusedAtAnswer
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

/// An attempt's end: what it ends, and the reply's token.
@PlainData
package struct KeeperAttemptEnd: Sendable {
    package let match: KeeperAttemptEndMatch
    package let reason: KeeperAttemptEndReason
    package let player: PlayerID
    package let clientID: ClientID
    package let sessionID: SessionID
    package let token: UInt64

    package init(match: KeeperAttemptEndMatch, reason: KeeperAttemptEndReason, player: PlayerID, clientID: ClientID,
                 sessionID: SessionID, token: UInt64) {
        self.match = match
        self.reason = reason
        self.player = player
        self.clientID = clientID
        self.sessionID = sessionID
        self.token = token
    }
}

/// The messages the keeper takes as guaranteed mail. The sender bounds them: one end per attempt.
package enum KeeperAttemptMail: Sendable {
    case ended(KeeperAttemptEnd)
}

/// The keeper's replies about an attempt. One type for the join and for its end: a conversation has
/// one reply type per direction between two machines (#1736 §5.1). The token says which request a
/// reply answers.
@PlainData
package enum KeeperAttemptReply: ConversationReply, Equatable {
    /// Nothing sends one yet: a join arrives by call until 1b-4.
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
        /// Cancelled before the insert.
        case cancelled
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
        case let .ended(end): self = .attemptEnded(end)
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

    /// A flow's own exit, decided by the flow that ended (#1767). A leave's answer goes through
    /// the host (`leaveFlowAnswers`), so only its refusals come here. The join answers no
    /// conversation yet (a join arrives by call until 1b-4, which maps its answer here), so it
    /// keeps the terminal reply. Any other name is a bug: an assert in debug, the terminal reply
    /// in release.
    static func conversationAnswer(token: UInt64, flow: String, _ answer: FlowExit<any FlowValue>) -> KeeperOwed {
        switch flow {
        case leaveFlowName:
            if case let .refused(error) = answer, error as? LandInputRejection == .landClosed {
                return .attemptReply(token: token, .end(.landClosed))
            }
            return .attemptReply(token: token, .replierEnded(.failed))
        case joinFlowName:
            return .attemptReply(token: token, .replierEnded(.failed))
        default:
            assertionFailure("KeeperModel: a conversation's answer from an unknown flow '\(flow)' (#1767)")
            return .attemptReply(token: token, .replierEnded(.failed))
        }
    }

    /// An attempt's end taken as mail. It steps behind `.land`, in the order it was taken, so
    /// behind the begin of a join taken before it. A land that ended has the departures. (The
    /// sender attached its transport first, which binds the core: an unbound core takes no end.)
    mutating func attemptEndTaken(_ end: KeeperAttemptEnd, _ turn: inout MailTurn<KeeperModel>) {
        guard !turn.queue(.attemptEnded(end), behind: .land) else { return }
        turn.owe(.attemptReply(token: end.token, .end(.landClosed)))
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
