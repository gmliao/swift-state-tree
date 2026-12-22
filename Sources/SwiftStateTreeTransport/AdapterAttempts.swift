// #546 cut 1, 1c-1 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` A1, A3, A4): the adapter's
// record of each join attempt in mail mode, and the steps that write it. The adapter issues two
// conversations per attempt, J (the join) and E (its end), and the keeper replies to each. The
// record keeps each token's kind, because a `replierEnded` names only its token. A record begins
// at the start's commit, answers the router once, and stays until both conversations settled; a
// bound attempt becomes the session's member record, which stays until the member's E settles.
//
// The steps are pure: they take the reply or the end and return what the host does (the posts,
// the router's answers). Nothing selects them yet outside their rows; the mode that routes a land
// through them is 1c-2's. What the router's answer carries beyond its kind (today's
// `decideJoinAnswer` reads the binding, the waiter, the ledger) is 1c-2's too: here the flags of
// `decideJoinAnswer`'s cell are the caller's (`AttemptAnswerFlags`).

import SwiftStateTree
import SwiftStateTurns

/// Which of an attempt's two conversations a token is.
@PlainData
package enum AttemptConversation: Sendable, Equatable {
    case join, end
}

/// The router's answer to an attempt, by kind (A4's table). 1c-2 maps it to the caller's result.
@PlainData
package enum AttemptAnswer: Sendable, Equatable {
    /// Bound, or flipped before its end: the client has its JoinResponse.
    case success(Epoch)
    /// The land's own `CanJoin` denied it, or (cell 7) the admission's ledger refused it.
    case denied(reason: String?)
    /// Superseded, or its connection left: today's stale answer.
    case stale
    case refused(KeeperAttemptReply.Refusal)
    /// Cell 4b: the land failed after the admission.
    case failedAfterAdmission(KeeperAttemptReply.Refusal)
    /// Cell 4a: the flip's waiter failed (a timeout, an overflow, the session's close).
    case waiterFailed
    /// Cell 8: the keeper had no transport to admit through.
    case notAttached
    /// The land closed (its permanent end, or its failure), or the keeper ended before it decided.
    case landClosed
}

/// What `decideJoinAnswer`'s cell reads besides the keeper's reply: T, C, L, W (`JoinAnswerFlags`),
/// and whether the join flipped. In 1c-1 a row gives them; 1c-2 reads them from the adapter's state
/// in J's reply step.
package struct AttemptAnswerFlags: Sendable, Equatable {
    package var ticketCurrent: Bool
    package var closed: Bool
    package var left: Bool
    package var waiterFailed: Bool
    package var flipped: Bool

    package init(ticketCurrent: Bool = true, closed: Bool = false, left: Bool = false, waiterFailed: Bool = false, flipped: Bool = false) {
        self.ticketCurrent = ticketCurrent
        self.closed = closed
        self.left = left
        self.waiterFailed = waiterFailed
        self.flipped = flipped
    }
}

/// One attempt of a session, or the session's member record.
@PlainData
package struct AttemptRecord: Sendable, Equatable {
    /// The start's key. Every record has one: the only bind is the admission of a live attempt.
    package let startKey: UInt64
    package let player: PlayerID
    package let clientID: ClientID
    /// J's token.
    package let joinToken: UInt64
    /// J's reply, once it stepped.
    package var joinReply: KeeperAttemptReply?
    /// The generation J's reply inserted; with `member`, the entry the session is bound under.
    package var generation: Epoch?
    /// Bound: the session's member record.
    package var member: Bool
    /// E's token and reason, once posted (once per record).
    package var endToken: UInt64?
    package var endReason: KeeperAttemptEndReason?
    /// E's reply, once it stepped.
    package var endReply: KeeperAttemptReply?
    /// The router's answer, decided at J's reply; nil while it waits.
    package var pendingAnswer: AttemptAnswer?
    /// Answered: the router got its one answer (or owes none).
    package var answered: Bool

    var endOut: Bool { endToken != nil && endReply == nil }
    /// Both conversations settled and the router answered. A member record stays until its E
    /// settles.
    var settled: Bool {
        if member, endToken == nil { return false }
        if joinReply == nil { return false }
        if endOut { return false }
        return answered
    }
}

/// What a step of the ledger tells its host to do, in order.
@PlainData
package enum AttemptEffect: Sendable, Equatable {
    /// Post the attempt's join (J), with its reply credit reserved for `token`.
    case postJoin(KeeperAttemptID, token: UInt64)
    /// Post an end (E), with its reply credit reserved for `token`.
    case postEnd(KeeperAttemptEnd, token: UInt64)
    /// Answer the router for the attempt whose start has `startKey`.
    case answer(SessionID, startKey: UInt64, AttemptAnswer)
    /// The attempt is bound: the session's member record from now on.
    case bound(SessionID, Epoch)
}

/// The ledger's counters, read by rows.
@PlainData
package struct AttemptCounts: Sendable, Equatable {
    /// An end decided for a record whose E is already out: nothing posted (A2).
    package var secondEnds: Int = 0
    /// A reply whose token the ledger doesn't know (its land ended, or a bug): dropped (A3).
    package var lateReplies: Int = 0
    /// A start refused because the session already has an attempt whose J is unanswered.
    package var startsRefused: Int = 0

    package init(secondEnds: Int = 0, lateReplies: Int = 0, startsRefused: Int = 0) {
        self.secondEnds = secondEnds
        self.lateReplies = lateReplies
        self.startsRefused = startsRefused
    }
}

/// The adapter's attempt records in mail mode (A1), by session, oldest first.
@PlainData
package struct AdapterAttempts: Sendable {
    /// Each session's records. Few, but not by this machine's own rule: it refuses only a start
    /// while J is unanswered. A2's bound (one record waiting on its end and one live attempt) holds
    /// because the live attempt waits at the keeper behind the older end, so its J has no reply
    /// until that end is done. Iterated at the land's end, so sorted.
    package private(set) var records: SortedMap<SessionID, [AttemptRecord]> = SortedMap()
    /// Which record and conversation each token stands for. Key-only.
    private var tokens: [UInt64: TokenUse] = [:]
    /// The last token made (#1767): the issuer model's one counter for J and E, only up, so no
    /// token is used twice. Both credits are guaranteed (J's mail is never refused, the
    /// maintainer 12-22), so every token made is reserved.
    package private(set) var lastToken: UInt64 = 0
    /// The land ended (its permanent end, or its failure): every later reply is late.
    package private(set) var hasLandEnded: Bool = false
    package private(set) var counts: AttemptCounts = AttemptCounts()

    @PlainData
    struct TokenUse: Sendable, Equatable {
        let sessionID: SessionID
        let startKey: UInt64
        let conversation: AttemptConversation
    }

    package init() {}

    /// The next token: greater than every one made before.
    package mutating func makeToken() -> UInt64 {
        lastToken += 1
        return lastToken
    }

    // MARK: Starts

    /// The start's commit (A2): a record, and J posted. Nil, with nothing posted, while the
    /// session's earlier attempt has no reply to its J, also when that attempt's E is out: as in
    /// calls mode, the session has a join in flight (j9 refuses that start before its commit).
    package mutating func started(_ sessionID: SessionID, startKey: UInt64, player: PlayerID, clientID: ClientID) -> [AttemptEffect]? {
        guard !hasLandEnded else { return nil }
        var list = records[sessionID] ?? []
        guard !list.contains(where: { $0.joinReply == nil }) else {
            counts.startsRefused += 1
            return nil
        }
        let token = makeToken()
        list.append(AttemptRecord(startKey: startKey, player: player, clientID: clientID, joinToken: token, joinReply: nil,
                                  generation: nil, member: false, endToken: nil, endReason: nil, endReply: nil,
                                  pendingAnswer: nil, answered: false))
        _ = records.updateValue(list, forKey: sessionID)
        tokens[token] = TokenUse(sessionID: sessionID, startKey: startKey, conversation: .join)
        return [.postJoin(KeeperAttemptID(sessionID: sessionID, startKey: startKey), token: token)]
    }

    // MARK: Ends

    /// An end decided for the attempt whose start has `startKey` (a supersede, the budget past
    /// `ledgerRead`, the router's end). A second end of an attempt is normal: it posts nothing and
    /// is counted; its decider waits for the first E's reply. `entryGone`: the keeper removed the
    /// entry itself (a takeover's kick, a host's removal), so E names its generation alone and
    /// looks for no other entry; the keeper's `nothing` settles the record.
    package mutating func endAttempt(_ sessionID: SessionID, startKey: UInt64, _ reason: KeeperAttemptEndReason, entryGone: Bool = false) -> [AttemptEffect] {
        guard !hasLandEnded, var list = records[sessionID], let index = list.firstIndex(where: { $0.startKey == startKey }) else { return [] }
        let effects = postEnd(&list[index], sessionID, reason, list: list, entryGone: entryGone)
        _ = records.updateValue(list, forKey: sessionID)
        return effects
    }

    /// The session's disconnect: every record of the session ends. A member with a rejoin in flight
    /// posts two ends: the member's, by its generation alone, and the rejoin's, by its attempt.
    /// Returns the posts; the disconnect waits for every record's E (`endTokens(of:)`).
    package mutating func sessionEnded(_ sessionID: SessionID, _ reason: KeeperAttemptEndReason = .sessionEnded) -> [AttemptEffect] {
        guard !hasLandEnded, var list = records[sessionID] else { return [] }
        var effects: [AttemptEffect] = []
        for index in list.indices {
            effects += postEnd(&list[index], sessionID, reason, list: list)
        }
        _ = records.updateValue(list, forKey: sessionID)
        return effects
    }

    /// The ends a disconnect of `sessionID` waits for: every E out on the session's records.
    package func endTokens(of sessionID: SessionID) -> [UInt64] {
        (records[sessionID] ?? []).compactMap { $0.endOut ? $0.endToken : nil }
    }

    /// Posts `record`'s E, once. What it matches: the attempt while J has no reply; the entry once
    /// the generation is known, with the session's own IDs as the fallback only for a member whose
    /// session has no newer record: a newer one's entry has the same IDs, also while it only waits
    /// for its own E. Nothing to end: an attempt not inserted that has its reply.
    private mutating func postEnd(_ record: inout AttemptRecord, _ sessionID: SessionID, _ reason: KeeperAttemptEndReason,
                                  list: [AttemptRecord], entryGone: Bool = false) -> [AttemptEffect] {
        if record.endToken != nil {
            counts.secondEnds += 1
            return []
        }
        let match: KeeperAttemptEndMatch
        if record.joinReply == nil {
            match = .attempt(KeeperAttemptID(sessionID: sessionID, startKey: record.startKey))
        } else if let generation = record.generation {
            // Oldest first: the last record is the session's newest.
            let isNewest = list.last?.startKey == record.startKey
            match = .entry(generation, orSessionIDs: record.member && isNewest && !entryGone)
        } else {
            // J replied with nothing inserted: nothing of the attempt is left at the keeper.
            return []
        }
        let token = makeToken()
        record.endToken = token
        record.endReason = reason
        tokens[token] = TokenUse(sessionID: sessionID, startKey: record.startKey, conversation: .end)
        return [.postEnd(KeeperAttemptEnd(match: match, reason: reason, player: record.player, clientID: record.clientID,
                                          sessionID: sessionID), token: token)]
    }

    // MARK: Replies

    /// A reply from the keeper, by its token (A3). One the ledger doesn't know is dropped and
    /// counted: its land ended, or its record settled.
    package mutating func replied(_ token: UInt64, _ reply: KeeperAttemptReply, flags: AttemptAnswerFlags = AttemptAnswerFlags()) -> [AttemptEffect] {
        guard let use = tokens.removeValue(forKey: token), var list = records[use.sessionID],
              let index = list.firstIndex(where: { $0.startKey == use.startKey && ($0.joinToken == token || $0.endToken == token) })
        else {
            counts.lateReplies += 1
            return []
        }
        var effects: [AttemptEffect] = []
        switch use.conversation {
        case .join: effects += joinReplied(&list, index, use.sessionID, reply, flags)
        case .end: list[index].endReply = reply
        }
        // J's step may have dropped an older member record: find this one again.
        if let at = list.firstIndex(where: { $0.joinToken == token || $0.endToken == token }) {
            effects += answerIfReady(&list[at], use.sessionID)
        }
        list.removeAll { $0.settled }
        if list.isEmpty { _ = records.removeValue(forKey: use.sessionID) } else { _ = records.updateValue(list, forKey: use.sessionID) }
        return effects
    }

    /// J's reply (A4's table): the generation, the record's E if the cell owes one and none is out,
    /// and the answer, now or after E's reply.
    private mutating func joinReplied(_ list: inout [AttemptRecord], _ index: Int, _ sessionID: SessionID,
                                      _ reply: KeeperAttemptReply, _ flags: AttemptAnswerFlags) -> [AttemptEffect] {
        list[index].joinReply = reply
        let endPostedBefore = list[index].endToken != nil
        guard case let .join(join) = reply else {
            // The keeper ended before it decided (`replierEnded`), or a misdirected reply.
            list[index].pendingAnswer = .landClosed
            return []
        }
        if case let .failedAfterAdmission(generation, refusal) = join {
            // The land failed: its end removes every entry.
            list[index].generation = generation
            list[index].pendingAnswer = .failedAfterAdmission(refusal)
            return []
        }
        var flippedEntry: Epoch?
        if case let .inserted(generation, admitted) = join {
            list[index].generation = generation
            if admitted, flags.flipped { flippedEntry = generation }
        }
        // The one rule for an attempt whose end is out: the end answers, whatever J says. The
        // client of a flipped join has its JoinResponse; a waiter that failed has its reason.
        // `landClosed` too: the keeper says it to a join its own end voided, on a land that lives.
        // A land that ends answers by `landEnded`.
        if endPostedBefore {
            list[index].pendingAnswer = flippedEntry.map { .success($0) } ?? (flags.waiterFailed ? .waiterFailed : .stale)
            return []
        }
        switch join {
        case let .inserted(generation, admitted):
            let cell = JoinAnswerCell.of(JoinAnswerFlags(
                inserted: true, admitted: admitted, ticketCurrent: flags.ticketCurrent, closed: flags.closed,
                left: flags.left, failed: false, waiterFailed: flags.waiterFailed, landClosing: false))
            if cell == .bound {
                list[index].member = true
                list[index].pendingAnswer = .success(generation)
                // The rejoin's takeover left the older member's entry: its record goes, unless its
                // E is out, whose reply it waits for.
                let startKey = list[index].startKey
                list.removeAll { $0.member && $0.startKey != startKey && $0.endToken == nil }
                return [.bound(sessionID, generation)]
            }
            list[index].pendingAnswer = switch cell {
            case .waiterFailed: .waiterFailed
            case .retired, .terminalAdmitted: flippedEntry.map { .success($0) } ?? (flags.waiterFailed ? .waiterFailed : .stale)
            case .terminalUnadmitted: .denied(reason: nil)
            case .retryable: .notAttached
            case .bound, .detached, .notInserted, .failedAfterAdmission: .stale
            }
            // One rule for E: every inserted join that isn't bound ends with exactly one E.
            return postEnd(&list[index], sessionID, .refusedAtAnswer, list: list)
        case .failedAfterAdmission: preconditionFailure("answered above")
        case let .denied(reason): list[index].pendingAnswer = .denied(reason: reason)
        case .stale: list[index].pendingAnswer = .stale
        case let .refused(refusal): list[index].pendingAnswer = .refused(refusal)
        case .landClosed: list[index].pendingAnswer = .landClosed
        }
        return []
    }

    /// The router's one answer, once J has replied and no E it waits on is out. A flipped success
    /// and a bound attempt answer at J's reply; the rest wait for E's reply (H1).
    private mutating func answerIfReady(_ record: inout AttemptRecord, _ sessionID: SessionID) -> [AttemptEffect] {
        guard !record.answered, let answer = record.pendingAnswer else { return [] }
        let startKey = record.startKey
        if case .success = answer {} else if record.endOut { return [] }
        record.answered = true
        return [.answer(sessionID, startKey: startKey, answer)]
    }

    // MARK: The land's end

    /// The land's permanent end, or its failure, whichever the adapter learns first (#1746
    /// §5.3.1, O5): every unanswered attempt is answered `landClosed`, and every record drops
    /// without waiting for its replies, which then count as late.
    package mutating func landEnded() -> [AttemptEffect] {
        guard !hasLandEnded else { return [] }
        hasLandEnded = true
        var effects: [AttemptEffect] = []
        for (sessionID, list) in records {
            for record in list where !record.answered {
                effects.append(.answer(sessionID, startKey: record.startKey, .landClosed))
            }
        }
        records = SortedMap()
        tokens = [:]
        return effects
    }
}

// The effects compare in rows; `KeeperAttemptEnd` (1b-3's) has no `Equatable` of its own.
extension KeeperAttemptEnd: Equatable {
    package static func == (lhs: KeeperAttemptEnd, rhs: KeeperAttemptEnd) -> Bool {
        lhs.match == rhs.match && lhs.reason == rhs.reason && lhs.player == rhs.player
            && lhs.clientID == rhs.clientID && lhs.sessionID == rhs.sessionID
    }
}
