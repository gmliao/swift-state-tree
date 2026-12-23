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

/// What a success's caller is told, and whether the join still waits for its flip: one value, made in
/// the step that decides the answer.
@PlainData
package struct AttemptSuccess: Sendable, Equatable {
    let entry: Epoch
    let player: PlayerID
    let slot: Int32
    /// Still joining: the host asks the keeper for the sync turn that flips it.
    let requestSync: Bool
}

/// The router's answer to an attempt, by kind (A4's table). 1c-2 maps it to the caller's result.
@PlainData
package enum AttemptAnswer: Sendable, Equatable {
    /// Bound, or flipped before its end: the client has its JoinResponse.
    case success(AttemptSuccess)
    /// The land's own `CanJoin` denied it, or (cell 7) the admission's ledger refused it.
    case denied(reason: String?)
    /// Superseded, or its connection left: today's stale answer.
    case stale
    /// The router's budget ended it: the timeout answers, wherever the join was.
    case timedOut
    case refused(KeeperAttemptReply.Refusal)
    /// The land failed after it had admitted the join, which hasn't flipped (#1775): one close,
    /// 4016, and no frame. `closed`: the connection had its close already, which stays the answer; it
    /// may still wait in the writer behind its frame.
    case landFailed(closed: Bool)
    /// Cells 2, 3, 4a: the flip's waiter failed first, with this reason (Review, 12-23).
    case admissionFailed(AttemptAdmissionFailure)
    /// Cell 8: the keeper had no transport to admit through.
    case notAttached
    /// The land closed (its permanent end, or its failure), or the keeper ended before it decided.
    case landClosed
}

/// Why an admitted attempt's flip waiter failed (`JoinFlipError`'s cases a caller is told), recorded
/// on the attempt by the step that fails it: the first one wins, never after a flip. A
/// disconnect records nothing: nobody is left to answer.
@PlainData
package enum AttemptAdmissionFailure: Sendable, Equatable {
    case superseded, landClosed, timeout, eventOverflow, inboundOverflow, removedByHost

    /// Its close (4017, 4018) went out with its frame, in one writer element: a failed land's 4016
    /// must not overtake it, so the join keeps this reason.
    var closedTheSession: Bool { self == .superseded || self == .removedByHost }
}

/// What `decideJoinAnswer`'s cell reads besides the keeper's reply: T, C, L (`JoinAnswerFlags`),
/// and whether the join flipped. W is the record's own `admissionFailure`. In 1c-1 a row gives them; 1c-2 reads them from the adapter's state
/// in J's reply step.
package struct AttemptAnswerFlags: Sendable, Equatable {
    package var ticketCurrent: Bool
    package var closed: Bool
    package var left: Bool
    package var flipped: Bool
    /// For a success: the session's slot, and whether it still waits for its flip.
    package var slot: Int32 = 0
    package var stillJoining: Bool = false
    /// The adapter admitted the session, whatever the reply says.
    package var admittedHere: Bool = false

    package init(ticketCurrent: Bool = true, closed: Bool = false, left: Bool = false, flipped: Bool = false) {
        self.ticketCurrent = ticketCurrent
        self.closed = closed
        self.left = left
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
    /// E was posted for an entry the keeper removed itself (a takeover's kick, a host's removal,
    /// `entryRemoved`): that removal cleared the player, so E's `nothing` clears nothing more.
    package var endForRemovedEntry: Bool = false
    /// E's reply, once it stepped.
    package var endReply: KeeperAttemptReply?
    /// The flip waiter's failure, recorded before J's reply (first wins).
    package var admissionFailure: AttemptAdmissionFailure? = nil
    /// Whether the connection had been closed when J's reply stepped. Kept for the land's end: the
    /// session's own record of the attempt is gone by then.
    package var closedAtReply: Bool = false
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

    /// J's reply said that the session was admitted: whether its connection had been closed by then. Nil:
    /// no reply yet, or one that names no admitted entry.
    var closedIfAdmitted: Bool? {
        if case .join(.inserted(_, admitted: true))? = joinReply { closedAtReply } else { nil }
    }

    /// The answer when the land failed after the admission, before the flip (#1775). It wins over a
    /// waiter that had failed first, but for one whose close is on its way.
    func landFailedAnswer(closed: Bool) -> AttemptAnswer {
        if let admissionFailure, admissionFailure.closedTheSession { return .admissionFailed(admissionFailure) }
        return .landFailed(closed: closed)
    }
}

private extension KeeperAttemptReply.Join {
    var namesAnEntry: Bool {
        switch self {
        case .inserted, .failedAfterAdmission: true
        case .denied, .stale, .refused, .landClosed: false
        }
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

/// An admitted join the land's end answered before its flip: the admission whose waiter goes.
@PlainData
package struct FailedFlip: Sendable, Equatable {
    let session: SessionID
    let ticket: SessionTicket
}

/// What a step of the attempts owes its host: the ledger's effects, in order, and the flip
/// waiters the land's end failed, which go before the answers.
@PlainData
package struct AttemptCommands: Sendable, Equatable {
    package var effects: [AttemptEffect] = []
    package var failedFlips: [FailedFlip] = []

    package init(effects: [AttemptEffect] = [], failedFlips: [FailedFlip] = []) {
        self.effects = effects
        self.failedFlips = failedFlips
    }
}

/// How an admission that isn't bound is undone, by J's reply's step.
@PlainData
package enum AttemptUndo: Sendable, Equatable {
    /// Its ender took the session's binding already, or there was none.
    case none
    /// The session's binding goes, the connection stays (cell 4a, and a reply that names no entry
    /// for an admission the record has).
    case unbind
    /// The connection was closed outside the lanes: the session's whole state goes (cell 3).
    /// `answeredByClose`: that close was the client's answer.
    case wholeSession(answeredByClose: Bool)
}

/// What the undo of an admission leaves the host to clean up, in the hand-off.
@PlainData
package struct UndoneAdmission: Sendable {
    let session: SessionID
    let startKey: UInt64
    let undo: AttemptUndo
    /// The ended session's facts (`.wholeSession`), or its membership before the unbind.
    let facts: SessionEndFacts?
    /// The frames its inbound queue held (`.unbind`; a whole session's are in its facts).
    let inboundDropped: Int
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

    /// The keeper removed the entry `generation` of `sessionID` itself (a takeover's kick, a host's
    /// removal), and this step unbinds the session from it: the end of the attempt it came from.
    /// `admitted`: that attempt's start key while J has no reply, so that the record doesn't name
    /// its entry yet. Another attempt of the session, a second join in flight, isn't ended.
    package mutating func entryRemoved(_ sessionID: SessionID, _ generation: Epoch, admitted: UInt64?, _ reason: KeeperAttemptEndReason) -> [AttemptEffect] {
        guard let key = records[sessionID]?.first(where: { $0.generation == generation })?.startKey ?? admitted else { return [] }
        return endAttempt(sessionID, startKey: key, reason, entryGone: true)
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

    /// The flip waiter of the admitted attempt whose start has `startKey` failed with `reason`
    /// (Review, 12-23): kept on its record while the answer is still to come, the first reason
    /// only. By its key, not as the session's last unanswered one: that can be a rejoin, whose own
    /// admission hasn't failed. Nothing for an attempt already answered.
    package mutating func admissionFailed(_ sessionID: SessionID, startKey: UInt64, _ reason: AttemptAdmissionFailure) {
        guard !hasLandEnded, var list = records[sessionID],
              let index = list.firstIndex(where: { $0.startKey == startKey && !$0.answered }) else { return }
        if list[index].admissionFailure == nil { list[index].admissionFailure = reason }
        _ = records.updateValue(list, forKey: sessionID)
    }

    /// Which attempt and conversation `token` stands for; nil once it is settled or its land ended.
    func use(of token: UInt64) -> TokenUse? { tokens[token] }

    /// The session and player whose entry `reply`, to an end, says is gone; nil for any other. An
    /// attempt voided before its insert never had an entry, so nothing of its player is cleared:
    /// a clear also goes into the land's record. Read before the reply's step settles the attempt.
    func entryGone(by reply: KeeperAttemptReply, to token: UInt64) -> (SessionID, PlayerID)? {
        guard case let .end(end) = reply, let use = tokens[token], use.conversation == .end,
              let record = records[use.sessionID]?.first(where: { $0.startKey == use.startKey }) else { return nil }
        switch end {
        case .leftEntry: return (use.sessionID, record.player)
        // C2 of the 1c-3 grouping: an end posted for an entry the keeper removed itself finds
        // nothing, and the removal already cleared the player; a second clear went into the
        // land's record (`[seed, clear, clear, seed]`).
        case .nothing: return record.generation == nil || record.endForRemovedEntry ? nil : (use.sessionID, record.player)
        case .voided, .landClosed: return nil
        }
    }

    /// Whether the attempt's answer is its waiter's failure: given in `effects`, or still waiting.
    func failureWas(told effects: [AttemptEffect], startKey: UInt64) -> Bool {
        for case let .answer(_, key, .admissionFailed) in effects where key == startKey { return true }
        return records.values.contains { $0.contains { $0.startKey == startKey && $0.admissionFailure != nil } }
    }

    /// Whether an attempt of the session waits for J's reply: `started` refuses another.
    func hasUnansweredJoin(_ sessionID: SessionID) -> Bool {
        records[sessionID]?.contains { $0.joinReply == nil } ?? false
    }

    /// Whether the attempt's end was posted: from then on the keeper's admission refuses it.
    func isEnded(_ sessionID: SessionID, startKey: UInt64) -> Bool {
        records[sessionID]?.contains { $0.startKey == startKey && $0.endToken != nil } ?? false
    }

    /// Whether any session has an E out (#546 1c-3, `AdapterTestPort.waitForEndsAnswered`).
    package var hasEndOut: Bool { records.values.contains { $0.contains { $0.endOut } } }

    /// The ends a disconnect of `sessionID` waits for: every E out on the session's records.
    package func endTokens(of sessionID: SessionID) -> [UInt64] {
        (records[sessionID] ?? []).compactMap { $0.endOut ? $0.endToken : nil }
    }

    /// The end out for the entry `generation`: its record names it, or, before J's reply, is the
    /// attempt `admitted` under it (its start key).
    func endToken(of sessionID: SessionID, entry generation: Epoch, admitted: UInt64?) -> UInt64? {
        records[sessionID]?.first { ($0.generation == generation || $0.startKey == admitted) && $0.endOut }?.endToken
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
        record.endForRemovedEntry = entryGone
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
        list[index].closedAtReply = flags.closed
        let endPostedBefore = list[index].endToken != nil
        guard case let .join(join) = reply else {
            // The keeper ended before it decided (`replierEnded`), or a misdirected reply.
            list[index].pendingAnswer = .landClosed
            return []
        }
        let player = list[index].player
        func success(_ entry: Epoch, requestSync: Bool = false) -> AttemptAnswer {
            .success(AttemptSuccess(entry: entry, player: player, slot: flags.slot, requestSync: requestSync))
        }
        if case let .failedAfterAdmission(generation, _) = join {
            // The land failed: its end removes every entry. A flipped join has its JoinResponse.
            list[index].generation = generation
            list[index].pendingAnswer = flags.flipped ? success(generation) : list[index].landFailedAnswer(closed: flags.closed)
            return []
        }
        // A keeper that lost the admission's answer (a re-entry), or whose JoinResponse builder
        // threw, names no entry for a session the adapter admitted. Only a failed land does that.
        if flags.admittedHere, !flags.flipped, !join.namesAnEntry {
            list[index].pendingAnswer = list[index].landFailedAnswer(closed: flags.closed)
            return []
        }
        var flippedEntry: Epoch?
        if case let .inserted(generation, admitted) = join {
            list[index].generation = generation
            if admitted, flags.flipped { flippedEntry = generation }
        }
        // The one rule for an attempt whose end is out: the end answers, whatever J says. The
        // client of a flipped join has its JoinResponse; a waiter that failed has its reason; a
        // join the budget ended has the timeout.
        // `landClosed` too: the keeper says it to a join its own end voided, on a land that lives.
        // A land that ends answers by `landEnded`.
        let failed = list[index].admissionFailure.map { AttemptAnswer.admissionFailed($0) }
        if endPostedBefore {
            list[index].pendingAnswer = flippedEntry.map { success($0) } ?? failed ?? (list[index].endReason == .timedOut ? .timedOut : .stale)
            return []
        }
        switch join {
        case let .inserted(generation, admitted):
            let cell = JoinAnswerCell.of(JoinAnswerFlags(
                inserted: true, admitted: admitted, ticketCurrent: flags.ticketCurrent, closed: flags.closed,
                left: flags.left, failed: false, waiterFailed: failed != nil, landClosing: false))
            if cell == .bound {
                list[index].member = true
                list[index].pendingAnswer = success(generation, requestSync: flags.stillJoining)
                // The rejoin's takeover left the older member's entry: its record goes, unless its
                // E is out, whose reply it waits for.
                let startKey = list[index].startKey
                list.removeAll { $0.member && $0.startKey != startKey && $0.endToken == nil }
                return [.bound(sessionID, generation)]
            }
            list[index].pendingAnswer = switch cell {
            case .waiterFailed: failed ?? .stale
            case .retired, .terminalAdmitted: flippedEntry.map { success($0) } ?? failed ?? .stale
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
    /// §5.3.1, O5): every unanswered attempt is answered, and every record drops
    /// without waiting for its replies, which then count as late. `flipped`: the attempts, by start
    /// key, whose join flipped before its answer, with what they are told. Those clients have their
    /// JoinResponse, so they are answered the success it told them, not a second, other answer.
    /// `failedAdmissions`: the start keys of the joins a land that FAILED had admitted, not flipped
    /// (#1775), and whether each one's connection had been closed; nil for a land that ended without
    /// failing.
    ///
    /// The rest, in this order: a failed land's close, for a join it had admitted, also when another
    /// answer was decided and still waits for the end's reply (by calls that answer waits for a leave
    /// which the failed land ends only after its closes); the answer decided at J's reply; the reason the
    /// join's waiter had failed with; `landClosed`.
    package mutating func landEnded(flipped: [UInt64: AttemptSuccess] = [:], failedAdmissions: [UInt64: Bool]? = nil) -> [AttemptEffect] {
        guard !hasLandEnded else { return [] }
        hasLandEnded = true
        var effects: [AttemptEffect] = []
        for (sessionID, list) in records {
            for record in list where !record.answered {
                let failedAdmission = failedAdmissions.flatMap { $0[record.startKey] ?? record.closedIfAdmitted }
                let unflipped = failedAdmission.map { record.landFailedAnswer(closed: $0) }
                    ?? record.pendingAnswer
                    ?? record.admissionFailure.map { .admissionFailed($0) } ?? .landClosed
                effects.append(.answer(sessionID, startKey: record.startKey, flipped[record.startKey].map { .success($0) } ?? unflipped))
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
