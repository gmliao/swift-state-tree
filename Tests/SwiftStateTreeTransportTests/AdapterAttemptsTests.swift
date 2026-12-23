// #546 cut 1, 1c-1 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` §4, rows r1–r5, r8's
// adapter half, r9, D3's record part, and #1770's counter promise): the adapter's attempt records,
// driven directly. Each row reads the ledger's effects (the posts, the router's answers) and its
// records; no transport, no keeper.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTurns
import Testing

private let s1 = SessionID("s1")
private let p1 = PlayerID("p1")
private let c1 = ClientID("c1")
private let g1 = Epoch(rawValue: 1)
private let g2 = Epoch(rawValue: 2)
private let g3 = Epoch(rawValue: 3)

private extension AdapterAttempts {
    /// A start of `s1` at `key`; its J's token.
    mutating func start(_ key: UInt64) -> UInt64 {
        guard case let .postJoin(_, token)? = started(s1, startKey: key, player: p1, clientID: c1)?.first else {
            Issue.record("start \(key) posted no J")
            return 0
        }
        return token
    }

    /// The token of the one E an effect list posts.
    static func endToken(_ effects: [AttemptEffect]) -> UInt64? {
        effects.lazy.compactMap { if case let .postEnd(_, token) = $0 { token } else { nil } }.first
    }

    var recordCount: Int { records[s1]?.count ?? 0 }
}

private func told(_ entry: Epoch, slot: Int32 = 0) -> AttemptSuccess {
    AttemptSuccess(entry: entry, player: p1, slot: slot, requestSync: false)
}

private func answers(_ effects: [AttemptEffect]) -> [AttemptAnswer] {
    effects.compactMap { if case let .answer(_, _, answer) = $0 { answer } else { nil } }
}

/// A posted end with its token.
@dynamicMemberLookup
private struct PostedEnd: Equatable {
    let end: KeeperAttemptEnd
    let token: UInt64
    subscript<T>(dynamicMember path: KeyPath<KeeperAttemptEnd, T>) -> T { end[keyPath: path] }
}

private func ends(_ effects: [AttemptEffect]) -> [PostedEnd] {
    effects.compactMap { if case let .postEnd(end, token) = $0 { PostedEnd(end: end, token: token) } else { nil } }
}

@Suite("#546 1c-1: the adapter's attempt records", .timeLimit(.minutes(2)))
struct AdapterAttemptsTests {
    // MARK: r1, J's reply with no E out

    @Test("r1: an admitted insert binds: success at J's reply, no E, the member's record kept")
    func boundAtJoinReply() {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let effects = ledger.replied(j, .join(.inserted(g1, admitted: true)))
        #expect(effects == [.bound(s1, g1), .answer(s1, startKey: 1, .success(told(g1)))])
        #expect(ledger.records[s1]?.map(\.member) == [true], "the member's record wasn't kept")
    }

    @Test("r1: an insert not admitted posts E (refusedAtAnswer, by its entry) and answers after E's reply")
    func unadmittedInsertPostsEnd() throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let first = ledger.replied(j, .join(.inserted(g1, admitted: false)))
        #expect(answers(first) == [], "answered before E's reply")
        let end = try #require(ends(first).first)
        #expect(end.reason == .refusedAtAnswer && end.match == .entry(g1, orSessionIDs: false))
        #expect(answers(ledger.replied(end.token, .end(.leftEntry(g1)))) == [.notAttached])
        #expect(ledger.recordCount == 0, "a settled record was kept")
    }

    @Test("r1: a refusal with nothing inserted answers at J's reply with its reason", arguments: [
        (KeeperAttemptReply.Join.denied(reason: "full"), AttemptAnswer.denied(reason: "full")),
        (.stale, .stale),
        (.refused(.join(.roomIsFull)), .refused(.join(.roomIsFull))),
        (.landClosed, .landClosed),
        (.failedAfterAdmission(g1, .cancelled("c")), .landFailed(closed: false)),
    ])
    func refusalAtJoinReply(join: KeeperAttemptReply.Join, expected: AttemptAnswer) {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let effects = ledger.replied(j, .join(join))
        #expect(effects == [.answer(s1, startKey: 1, expected)])
        #expect(ledger.recordCount == 0)
    }

    /// A4's table, whole: for each cell of an insert, flipped and not, the answer, when it comes,
    /// and whether this step posts E. The two cells an insert can't give have the replies that do.
    @Test("A4: every cell's answer, its moment and its E", arguments: JoinAnswerCell.allCases, [false, true])
    func everyCell(cell: JoinAnswerCell, flipped: Bool) throws {
        var flags = AttemptAnswerFlags(flipped: flipped), admitted = true, failure: AttemptAdmissionFailure?
        var join: KeeperAttemptReply.Join?
        // The answer, and whether it waits for the reply to the E this step posts.
        let expected: (AttemptAnswer, afterEnd: Bool)
        switch cell {
        case .bound: expected = (.success(told(g1)), false)
        case .retired: flags.ticketCurrent = false; expected = flipped ? (.success(told(g1)), false) : (.stale, true)
        case .terminalAdmitted: flags.closed = true; expected = flipped ? (.success(told(g1)), false) : (.stale, true)
        case .waiterFailed: failure = .timeout; expected = (.admissionFailed(.timeout), true)
        case .detached: admitted = false; flags.left = true; expected = (.stale, true)
        case .terminalUnadmitted: admitted = false; flags.closed = true; expected = (.denied(reason: nil), true)
        case .retryable: admitted = false; expected = (.notAttached, true)
        case .notInserted: join = .denied(reason: "full"); expected = (.denied(reason: "full"), false)
        case .failedAfterAdmission: join = .failedAfterAdmission(g1, .other("e")); expected = (flipped ? .success(told(g1)) : .landFailed(closed: false), false)
        }
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        if let failure { ledger.admissionFailed(s1, startKey: 1, failure) }
        let atJoin = ledger.replied(j, .join(join ?? .inserted(g1, admitted: admitted)), flags: flags)
        let owesEnd = cell != .bound && cell != .notInserted && cell != .failedAfterAdmission
        #expect(answers(atJoin) == (expected.afterEnd ? [] : [expected.0]))
        #expect(ends(atJoin).map(\.match) == (owesEnd ? [.entry(g1, orSessionIDs: false)] : []))
        #expect(atJoin.contains(.bound(s1, g1)) == (cell == .bound))
        guard owesEnd else { return }
        let end = try #require(ends(atJoin).first)
        #expect(answers(ledger.replied(end.token, .end(.leftEntry(g1)))) == (expected.afterEnd ? [expected.0] : []))
        #expect(ledger.recordCount == 0)
    }

    // MARK: r2, E out before J's reply, both reply orders

    @Test("r2: an end before J's reply: one answer, after both replies, in either order", arguments: [false, true])
    func endBeforeJoinReply(endRepliesFirst: Bool) throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let posted = ledger.endAttempt(s1, startKey: 1, .timedOut)
        let end = try #require(ends(posted).first)
        #expect(end.match == .attempt(KeeperAttemptID(sessionID: s1, startKey: 1)))
        let replies: [(UInt64, KeeperAttemptReply)] = [(j, .join(.inserted(g1, admitted: false))), (end.token, .end(.leftEntry(g1)))]
        let ordered = endRepliesFirst ? replies.reversed() : replies
        let afterFirst = ledger.replied(ordered[0].0, ordered[0].1)
        #expect(answers(afterFirst) == [], "answered at the first reply")
        #expect(ledger.recordCount == 1, "the record went before both replies settled")
        let afterSecond = ledger.replied(ordered[1].0, ordered[1].1)
        #expect(answers(afterSecond).count == 1)
        #expect(ends(afterFirst + afterSecond) == [], "a second E was posted")
        #expect(ledger.recordCount == 0)
    }

    @Test("r2: a flipped join whose session ended stays a success, answered at J's reply; the record waits for E")
    func flippedStaysSuccess() throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .sessionEnded)).first)
        let effects = ledger.replied(j, .join(.inserted(g1, admitted: true)), flags: AttemptAnswerFlags(ticketCurrent: false, flipped: true))
        #expect(answers(effects) == [.success(told(g1))])
        #expect(ledger.recordCount == 1)
        #expect(ledger.replied(end.token, .end(.leftEntry(g1))) == [])
        #expect(ledger.recordCount == 0)
    }

    // MARK: r3

    /// One rule: once E is out, the end answers, whatever J says. A land that ends answers by
    /// `landEnded`, not by this reply: the keeper also says `landClosed` to a join its own end
    /// voided. Mutant: the reply's own answer is kept.
    @Test("r3: once E is out, the answer is the end's, whatever J's reply says, in either order", arguments: [
        KeeperAttemptReply.Join.landClosed, .denied(reason: "full"), .stale, .refused(.join(.roomIsFull)),
        .refused(.join(.landShuttingDown)), .inserted(g1, admitted: false), .inserted(g1, admitted: true),
    ], [false, true])
    func endAnswersOnceOut(join: KeeperAttemptReply.Join, endRepliesFirst: Bool) throws {
        var inserted = false
        if case .inserted = join { inserted = true }
        for (flags, failure) in [(AttemptAnswerFlags(), nil), (AttemptAnswerFlags(), AttemptAdmissionFailure.timeout), (AttemptAnswerFlags(ticketCurrent: false, flipped: true), nil)] {
            // A waiter, and a flip, come only with an admission.
            if !inserted, failure != nil || flags.flipped { continue }
            var ledger = AdapterAttempts()
            let j = ledger.start(1)
            let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .superseded)).first)
            var first: [AttemptEffect] = [], second: [AttemptEffect] = []
            if let failure { ledger.admissionFailed(s1, startKey: 1, failure) }
            let endReply = KeeperAttemptReply.end(inserted ? .leftEntry(g1) : .voided)
            if endRepliesFirst {
                first = ledger.replied(end.token, endReply)
                second = ledger.replied(j, .join(join), flags: flags)
            } else {
                first = ledger.replied(j, .join(join), flags: flags)
                second = ledger.replied(end.token, endReply)
            }
            var admitted = false
            if case .inserted(_, admitted: true) = join { admitted = true }
            let expected: AttemptAnswer = flags.flipped && admitted ? .success(told(g1)) : failure.map { .admissionFailed($0) } ?? .stale
            #expect(answers(first + second) == [expected], "\(join), \(flags)")
            #expect(ends(first + second) == [], "a second E")
            #expect(ledger.recordCount == 0)
        }
    }

    @Test("r3: a reply that says the land failed, or that the keeper ended, stays that answer with E out", arguments: [
        (KeeperAttemptReply.join(.failedAfterAdmission(g1, .join(.landShuttingDown))), AttemptAnswer.landFailed(closed: false)),
        (.replierEnded(.teardown), .landClosed),
    ])
    func landEndRepliesStay(reply: KeeperAttemptReply, expected: AttemptAnswer) throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .superseded)).first)
        #expect(answers(ledger.replied(j, reply)) == [], "answered before E's reply")
        #expect(answers(ledger.replied(end.token, .replierEnded(.teardown))) == [expected])
    }

    // MARK: r4, D3

    @Test("r4, D3: the land's end answers every unanswered attempt landClosed, drops the records without waiting, and counts late replies")
    func landEndDropsAndCountsLate() throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .timedOut)).first)
        #expect(ledger.landEnded() == [.answer(s1, startKey: 1, .landClosed)])
        #expect(ledger.records.isEmpty)
        #expect(ledger.replied(end.token, .end(.landClosed)) == [])
        #expect(ledger.replied(j, .join(.landClosed)) == [])
        #expect(ledger.counts.lateReplies == 2)
        #expect(ledger.started(s1, startKey: 2, player: p1, clientID: c1) == nil, "a start after the land's end")
    }

    // MARK: r5

    @Test("r5: a member with a rejoin in flight: the disconnect posts the member's E by its generation alone and the rejoin's by its attempt")
    func memberWithRejoinInFlight() throws {
        var ledger = AdapterAttempts()
        let j1 = ledger.start(1)
        _ = ledger.replied(j1, .join(.inserted(g1, admitted: true)))
        _ = ledger.start(2)
        let posted = ends(ledger.sessionEnded(s1))
        #expect(posted.map(\.match) == [.entry(g1, orSessionIDs: false), .attempt(KeeperAttemptID(sessionID: s1, startKey: 2))])
        #expect(ledger.endTokens(of: s1) == posted.map(\.token), "the disconnect doesn't wait for both")
    }

    /// The fallback to the session's own IDs would take the newer attempt's entry, which still
    /// stands until its own end is applied. Mutant: only a rejoin with no reply counts as newer.
    @Test("r5: a member's end names its generation alone while any newer record of the session is there")
    func memberEndWithANewerRecord() throws {
        var ledger = AdapterAttempts()
        let j1 = ledger.start(1)
        _ = ledger.replied(j1, .join(.inserted(g1, admitted: true)))
        let j2 = ledger.start(2)
        let e2 = try #require(ends(ledger.replied(j2, .join(.inserted(g2, admitted: false)))).first)
        #expect(e2.match == .entry(g2, orSessionIDs: false))
        let posted = ends(ledger.sessionEnded(s1))
        #expect(posted.map(\.match) == [.entry(g1, orSessionIDs: false)])
        #expect(ledger.endTokens(of: s1).sorted() == ([e2.token] + posted.map(\.token)).sorted())
    }

    /// The keeper removed the entry itself (a takeover's kick, a host's removal). Mutant: the end
    /// may fall back to the session's IDs, and could take another entry.
    @Test("a member whose entry the keeper removed: one end by the generation alone, and `nothing` settles it")
    func memberWhoseEntryIsGone() throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        _ = ledger.replied(j, .join(.inserted(g1, admitted: true)))
        let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .superseded, entryGone: true)).first)
        #expect(end.match == .entry(g1, orSessionIDs: false))
        #expect(ledger.replied(end.token, .end(.nothing)) == [], "a member already answered was answered again")
        #expect(ledger.recordCount == 0)
    }

    @Test("r5: a rejoin twice, then a disconnect: one member record, one E for the newest attempt's entry")
    func rejoinTwiceThenDisconnect() throws {
        var ledger = AdapterAttempts()
        let j1 = ledger.start(1)
        _ = ledger.replied(j1, .join(.inserted(g1, admitted: true)))
        let j2 = ledger.start(2)
        _ = ledger.replied(j2, .join(.inserted(g2, admitted: true)))
        let j3 = ledger.start(3)
        _ = ledger.replied(j3, .join(.inserted(g3, admitted: true)))
        #expect(ledger.records[s1]?.map(\.generation) == [g3], "an older member record was kept after the rejoin's admission")
        let posted = ends(ledger.sessionEnded(s1))
        #expect(posted.map(\.match) == [.entry(g3, orSessionIDs: true)])
        let last = try #require(posted.first)
        _ = ledger.replied(last.token, .end(.leftEntry(g3)))
        #expect(ledger.records.isEmpty)
    }

    // MARK: the waiter's failure (Review, 12-23)

    @Test("each reason recorded before J's reply comes back as the answer; the first one wins", arguments: [
        AttemptAdmissionFailure.superseded, .landClosed, .timeout, .eventOverflow, .inboundOverflow, .removedByHost,
    ])
    func admissionFailureIsTheAnswer(reason: AttemptAdmissionFailure) throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        ledger.admissionFailed(s1, startKey: 1, reason)
        ledger.admissionFailed(s1, startKey: 1, reason == .timeout ? .superseded : .timeout)
        let first = ledger.replied(j, .join(.inserted(g1, admitted: true)))
        let end = try #require(ends(first).first, "the failed admission's entry got no E")
        #expect(answers(first) == [], "answered before E's reply")
        #expect(answers(ledger.replied(end.token, .end(.leftEntry(g1)))) == [.admissionFailed(reason)])
    }

    @Test("a failure after the flip records nothing: the flipped success stays")
    func failureAfterFlipIgnored() {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        _ = ledger.replied(j, .join(.inserted(g1, admitted: true)))
        ledger.admissionFailed(s1, startKey: 1, .timeout)
        #expect(ledger.records[s1]?.first?.admissionFailure == nil)
    }

    /// Each write that fails an admitted join's waiter leaves its reason on the attempt's record, in
    /// its own step. Mutant: one site drops its reason; its row's answer is `stale`.
    @Test("every site that fails a waiter records why, until the join flipped", arguments: WaiterFailureSite.allCases, [false, true])
    func everySiteRecordsItsReason(site: WaiterFailureSite, flipped: Bool) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        let ticket = try admit(&sessions, startKey: 1)
        if flipped { _ = sessions.apply(.flip(s1)) }
        let reason = site.fail(&sessions, s1, ticket)
        #expect(sessions.attempts.records[s1]?.map(\.admissionFailure) == [flipped ? nil : reason])
    }

    /// Mutant: the failure goes to the session's last unanswered record.
    @Test("the failure of an older admission isn't told to the session's rejoin")
    func failureIsNotTheRejoins() throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        let ticket = try admit(&sessions, startKey: 1)
        // Its J is answered: bound, not flipped yet. The session's rejoin starts, not admitted.
        let j = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        _ = sessions.attempts.replied(j, .join(.inserted(g1, admitted: true)))
        _ = sessions.attempts.started(s1, startKey: 2, player: p1, clientID: c1)
        sessions.joinAttempts[s1] = JoinAttemptProjection(attempt: nil, connectionGeneration: nil, requestedPlayer: p1, startKey: 2)
        _ = WaiterFailureSite.flipTimeout.fail(&sessions, s1, ticket)
        #expect(sessions.attempts.records[s1]?.map(\.startKey) == [1, 2])
        #expect(sessions.attempts.records[s1]?.map(\.admissionFailure) == [nil, nil])
    }

    // MARK: the land's end, from the session state

    /// Mutant: every unanswered attempt is told `landClosed`; the flipped one gets a refusal after
    /// its JoinResponse.
    @Test("the land's end answers each attempt in flight once: a flipped one its success, the others landClosed")
    func landEndAnswersAttempts() throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.apply(.flip(s1))
        _ = sessions.apply(.noteFlippedSlot(s1, 0))
        let s2 = SessionID("s2")
        _ = sessions.attempts.started(s2, startKey: 2, player: PlayerID("p2"), clientID: ClientID("c2"))
        #expect(sessions.endAttemptsForLand(failed: false) == AttemptCommands(
            effects: [.answer(s1, startKey: 1, .success(told(g1))), .answer(s2, startKey: 2, .landClosed)]))
        #expect(sessions.endAttemptsForLand(failed: false) == AttemptCommands())
        #expect(sessions.attempts.records.isEmpty)
    }

    /// The land's end takes both records of an attempt, whichever state it is in, so no later step
    /// finds one without the other. Mutant: the session's own record stays.
    @Test("the land's end drops the session's record with the ledger's, and frees the slot", arguments: ["started", "admitted", "flipped"])
    func landEndDropsBothRecords(state: String) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        if state == "started" {
            _ = sessions.attempts.started(s1, startKey: 1, player: p1, clientID: c1)
            sessions.joinAttempts[s1] = JoinAttemptProjection(attempt: nil, connectionGeneration: nil, requestedPlayer: p1, startKey: 1)
        } else {
            _ = try admit(&sessions, startKey: 1)
            if state == "flipped" {
                _ = sessions.apply(.flip(s1))
                _ = sessions.apply(.noteFlippedSlot(s1, 0))
            }
        }
        guard case .slot = sessions.apply(.allocatePlayerSlot(accountKey: "p1", p1)) else { Issue.record("no slot"); return }
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        #expect(answers(sessions.endAttemptsForLand(failed: false).effects) == [state == "flipped" ? .success(told(g1)) : .landClosed])
        #expect(sessions.joinAttempts.isEmpty && sessions.attempts.records.isEmpty)
        #expect(sessions.playerToSlot[p1] == nil, "the player's slot stayed")
        let late = sessions.attemptReplied(token, .join(.inserted(g1, admitted: true)))
        #expect(late.commands == AttemptCommands() && late.undo == .none && sessions.attempts.counts.lateReplies == 1)
    }

    /// A failed land's end leaves a start its place on the lane, so it can validate afterwards.
    /// Mutant: the check is gone; the start's commit finds no record to make, and stops the process.
    @Test("a start that validates after the land's end is refused as the land's", arguments: [false, true])
    func startAfterTheLandsEnd(landEnded: Bool) {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        var item = MembershipItem(session: s1, joinStart: true)
        item.key = 1
        item.playerID = p1
        sessions.joinStarts[1] = JoinStartProjection(sessionID: s1, clientID: c1, connectionGeneration: nil, joinAttempt: nil)
        if landEnded { _ = sessions.endAttemptsForLand(failed: false) }
        let verdict = sessions.validateStart(StartReads(item: item, connectionLive: nil, attemptEnded: false))
        switch verdict {
        case .accept: #expect(!landEnded, "a start began on an ended land")
        case .refuse(let error): #expect(landEnded && error as? JoinError == .landShuttingDown, "\(error)")
        }
    }

    // MARK: the player's clear

    /// Mutant: every reply to an end clears the player; a join that timed out before its insert
    /// writes a clear into the land's record.
    @Test("an end's reply says an entry is gone only for an attempt that had one")
    func entryGoneOnlyWhenThereWasOne() throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .timedOut)).first)
        #expect(ledger.entryGone(by: .end(.voided), to: end.token) == nil)
        #expect(ledger.entryGone(by: .end(.nothing), to: end.token) == nil, "no entry is known yet")
        #expect(ledger.entryGone(by: .end(.leftEntry(g1)), to: end.token)?.1 == p1, "the end found the entry J's reply hasn't named")
        #expect(ledger.entryGone(by: .end(.landClosed), to: end.token) == nil)
        #expect(ledger.entryGone(by: .replierEnded(.teardown), to: end.token) == nil)
        #expect(ledger.entryGone(by: .join(.stale), to: j) == nil)
        var bound = AdapterAttempts()
        _ = bound.replied(bound.start(1), .join(.inserted(g1, admitted: true)))
        let kicked = try #require(ends(bound.endAttempt(s1, startKey: 1, .superseded, entryGone: true)).first)
        // C2 of the 1c-3 grouping: the keeper removed this entry itself (a kick), and that removal
        // cleared the player; the end's `nothing` clears nothing more (by mail the record had
        // read [seed, clear, clear, seed]). An end of an entry the keeper didn't remove still does.
        #expect(bound.entryGone(by: .end(.nothing), to: kicked.token) == nil, "a second clear for a removed entry")
        var member = AdapterAttempts()
        _ = member.replied(member.start(1), .join(.inserted(g1, admitted: true)))
        let ended = try #require(ends(member.endAttempt(s1, startKey: 1, .sessionEnded)).first)
        #expect(member.entryGone(by: .end(.nothing), to: ended.token)?.1 == p1)
    }

    /// Mutant: the start asks only its own record; the ledger refuses the commit and stops the process.
    @Test("a start is refused while the ledger has the session's join unanswered")
    func startAsksTheLedger() {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = sessions.attempts.started(s1, startKey: 1, player: p1, clientID: c1)
        var item = MembershipItem(session: s1, joinStart: true)
        item.key = 2
        item.playerID = p1
        sessions.joinStarts[2] = JoinStartProjection(sessionID: s1, clientID: c1, connectionGeneration: nil, joinAttempt: nil)
        guard case .refuse(JoinStartRefusal.stale) = sessions.validateStart(StartReads(item: item, connectionLive: nil, attemptEnded: false)) else {
            Issue.record("the start was accepted")
            return
        }
    }

    // MARK: the undo of an admission that isn't bound

    /// What J's reply's step undoes, by who still has the session's binding. Mutants: a closed
    /// connection's session is only unbound; a reply that names no entry leaves the admission.
    @Test("an admission that isn't bound: whose binding it is decides the undo", arguments: UndoCase.allCases)
    func undoOfAnAdmission(undo: UndoCase) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.registerPlayer(s1, p1, ticket: .entry(g1))
        var join = KeeperAttemptReply.Join.inserted(g1, admitted: true)
        let expected: AttemptUndo
        switch undo {
        case .waiterFailed: _ = sessions.apply(.markJoinFailed(s1, .timeout)); expected = .unbind
        case .closed: sessions.joinAttempts[s1]?.closed = true; expected = .wholeSession(answeredByClose: true)
        case .closedAfterAFailure:
            _ = sessions.apply(.markJoinFailed(s1, .timeout))
            sessions.joinAttempts[s1]?.closed = true
            expected = .wholeSession(answeredByClose: false)
        case .bindingGone: sessions.removeJoinedPlayer(s1); expected = .none
        case .noEntryNamed: join = .landClosed; expected = .unbind
        }
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let done = sessions.attemptReplied(token, .join(join))
        #expect(done.undo == expected)
        #expect(done.attempt?.session == s1)
        // Only a failed land names no entry for a session the adapter admitted (#1775).
        if undo == .noEntryNamed { #expect(answers(done.commands.effects) == [.landFailed(closed: false)]) }
        // The same step posts the end of every inserted entry it doesn't bind.
        #expect(ends(done.commands.effects).count == (undo == .noEntryNamed ? 0 : 1))
    }

    /// The keeper removed an entry whose join has no reply yet, or whose session has a second join in
    /// flight: only the attempt that entry came from ends. Mutant: the session's newest one does.
    @Test("a removed entry ends the attempt it came from", arguments: [true, false])
    func removedEntryEndsItsAttempt(replied: Bool) throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        if replied {
            _ = ledger.replied(j, .join(.inserted(g1, admitted: true)))
            _ = ledger.start(2)
        }
        let end = try #require(ends(ledger.entryRemoved(s1, g1, admitted: replied ? nil : 1, .removedByHost)).first)
        #expect(end.match == (replied ? .entry(g1, orSessionIDs: false) : .attempt(KeeperAttemptID(sessionID: s1, startKey: 1))))
        #expect(!ledger.isEnded(s1, startKey: 2))
        #expect(ledger.entryRemoved(s1, g2, admitted: nil, .removedByHost) == [], "another entry's removal")
    }

    /// 5a′, not flipped: admitted, its connection gone, and only then J's reply. The disconnect's
    /// end is out; the reply posts none, undoes nothing, and the end's reply answers. Mutant: the
    /// reply's step posts its own end too.
    @Test("1c: a disconnect before the admitted join's reply: one end, no binding left")
    func disconnectBeforeTheReply() throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.registerPlayer(s1, p1, ticket: .entry(g1))
        _ = sessions.endSession(s1, generation: nil, marksAttemptLeft: true)
        let end = try #require(ends(sessions.attempts.sessionEnded(s1)).first)
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let done = sessions.attemptReplied(token, .join(.inserted(g1, admitted: true)))
        #expect(done.undo == .none)
        #expect(done.commands.effects == [], "\(done.commands.effects)")
        #expect(answers(sessions.attemptReplied(end.token, .end(.leftEntry(g1))).commands.effects) == [.stale])
        #expect(sessions.attempts.records.isEmpty && sessions.players.isEmpty)
    }

    // MARK: O3, an end that can come before its admission

    /// Mutant: the mark stays after its admission.
    @Test("O3: an end that comes before its admission is read once, by that admission")
    func endBeforeTheAdmission() {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        sessions.endBeforeAdmission(s1, 5)
        let letIn = sessions.admissionArrived(s1, 5), next = sessions.admissionArrived(s1, 6)
        #expect(!letIn && next)
        #expect(sessions.endedBeforeAdmission.isEmpty)
        sessions.endBeforeAdmission(s1, 7)
        _ = sessions.endAttemptsForLand(failed: false)
        #expect(sessions.endedBeforeAdmission.isEmpty)
        sessions.endBeforeAdmission(s1, 8)
        #expect(sessions.endedBeforeAdmission.isEmpty, "a mark nobody reads, on an ended land")
    }

    /// 4b: the keeper inserted the join before it took the budget's end. Mutant: the answer is the
    /// stale one, which the router tells as a denial.
    @Test("A5: an attempt the budget ended is answered the timeout, whatever the join's reply says", arguments: [
        KeeperAttemptReply.Join.inserted(g1, admitted: false), .landClosed, .stale, .denied(reason: "full"),
    ])
    func budgetsEndIsTheTimeout(reply: KeeperAttemptReply.Join) throws {
        var ledger = AdapterAttempts()
        let j = ledger.start(1)
        let end = try #require(ends(ledger.endAttempt(s1, startKey: 1, .timedOut)).first)
        let early = ledger.replied(j, .join(reply))
        #expect(early == [])
        #expect(answers(ledger.replied(end.token, .end(.nothing))) == [.timedOut])
    }

    /// The land's end meets a join admitted and not flipped, with no reply yet: one answer, and the
    /// join is failed in the same step, so nothing flips it afterwards. A flipped one keeps its
    /// success. If the land failed, the answer is its close (#1775). Mutants: the end doesn't mark it;
    /// `failed` isn't asked.
    @Test("the land's end answers an admitted join and fails its flip", arguments: [true, false], [true, false])
    func landsEndFailsAnUnflippedAdmission(flipped: Bool, failed: Bool) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        let ticket = try admit(&sessions, startKey: 1)
        if flipped {
            _ = sessions.apply(.noteFlippedSlot(s1, 4))
            _ = sessions.apply(.flip(s1))
        }
        let ended = sessions.endAttemptsForLand(failed: failed)
        #expect(answers(ended.effects) == [flipped ? .success(told(g1, slot: 4)) : failed ? .landFailed(closed: false) : .landClosed])
        #expect(ended.failedFlips == (flipped ? [] : [FailedFlip(session: s1, ticket: ticket)]))
        #expect(sessions.joining[s1]?.inTurn.failed == (flipped ? nil : true))
        #expect(sessions.joinAttempts.isEmpty && sessions.attempts.records.isEmpty)
        #expect(sessions.endAttemptsForLand(failed: failed) == AttemptCommands(), "a second end answers nothing")
    }

    /// How the adapter learns that the land failed while an admitted join had no answer.
    enum LandFailedBy: CaseIterable { case reply, replyWithoutTheEntry, notice }

    /// #1775: a waiter that had failed first, and then the land fails before the answer. The land's
    /// failure wins, but for the two reasons whose own close (4017, 4018) is on its way with its
    /// frame. Mutant: `closedTheSession` is false for them; a 4016 could overtake the 4017.
    @Test("a waiter failed first, then the land: the failure's close, unless the waiter's own close is out",
          arguments: [AttemptAdmissionFailure.timeout, .eventOverflow, .inboundOverflow, .superseded, .removedByHost], LandFailedBy.allCases)
    func waiterFailedBeforeTheLand(reason: AttemptAdmissionFailure, by: LandFailedBy) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.registerPlayer(s1, p1, ticket: .entry(g1))
        _ = sessions.apply(.markJoinFailed(s1, reason))
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let effects = switch by {
        case .reply: sessions.attemptReplied(token, .join(.failedAfterAdmission(g1, .join(.landShuttingDown)))).commands.effects
        case .replyWithoutTheEntry: sessions.attemptReplied(token, .join(.landClosed)).commands.effects
        case .notice: sessions.endAttemptsForLand(failed: true).effects
        }
        let closedAlready = reason == .superseded || reason == .removedByHost
        #expect(answers(effects) == [closedAlready ? .admissionFailed(reason) : .landFailed(closed: false)])
    }

    /// #1775: the connection had its close, a final frame's perhaps, and then the land failed. That
    /// close is the answer, whether or not a waiter had failed too. Mutant: `closed` isn't read at the
    /// notice; the router's 4016 overtakes the close still in the writer.
    @Test("closed first, then the land failed: nothing more is owed", arguments: LandFailedBy.allCases, [false, true])
    func closedBeforeTheLandFailed(by: LandFailedBy, overflowed: Bool) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.registerPlayer(s1, p1, ticket: .entry(g1))
        if overflowed { _ = sessions.apply(.markJoinFailed(s1, .inboundOverflow)) }
        sessions.joinAttempts[s1]?.closed = true
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let effects = switch by {
        case .reply: sessions.attemptReplied(token, .join(.failedAfterAdmission(g1, .join(.landShuttingDown)))).commands.effects
        case .replyWithoutTheEntry: sessions.attemptReplied(token, .join(.landClosed)).commands.effects
        case .notice: sessions.endAttemptsForLand(failed: true).effects
        }
        #expect(answers(effects) == [.landFailed(closed: true)])
    }

    /// What J's reply decided while the attempt's end was out, so that the answer waits for the end's.
    enum Decided: CaseIterable {
        case overflow, closedThenOverflow, removal, timedOut

        var answer: AttemptAnswer {
            switch self {
            case .overflow, .closedThenOverflow: .admissionFailed(.eventOverflow)
            case .removal: .admissionFailed(.removedByHost)
            case .timedOut: .timedOut
            }
        }

        /// A failed land's close wins for a join it had admitted, but for a removal's own close.
        var onAFailedLand: AttemptAnswer {
            switch self {
            case .overflow: .landFailed(closed: false)
            case .closedThenOverflow: .landFailed(closed: true)
            case .removal, .timedOut: answer
            }
        }
    }

    /// Then the land ends, before the end's reply. Mutants: it answers `landClosed`, "retry"; whether J's
    /// reply said admitted, or whether the connection was closed by then, isn't kept.
    @Test("an answer decided at the join's reply, and then the land's end", arguments: Decided.allCases, [false, true])
    func decidedAnswerAtTheLandsEnd(decided: Decided, failed: Bool) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        let join: KeeperAttemptReply.Join
        if decided == .timedOut {
            _ = sessions.attempts.started(s1, startKey: 1, player: p1, clientID: c1)
            sessions.joinAttempts[s1] = JoinAttemptProjection(attempt: nil, connectionGeneration: nil, requestedPlayer: p1, startKey: 1)
            _ = sessions.attempts.endAttempt(s1, startKey: 1, .timedOut)
            join = .landClosed
        } else {
            _ = try admit(&sessions, startKey: 1)
            _ = sessions.registerPlayer(s1, p1, ticket: .entry(g1))
            _ = sessions.apply(.markJoinFailed(s1, decided == .removal ? .removedByHost : .eventOverflow))
            if decided == .closedThenOverflow { sessions.joinAttempts[s1]?.closed = true }
            join = .inserted(g1, admitted: true)
        }
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let replied = sessions.attemptReplied(token, .join(join))
        #expect(answers(replied.commands.effects) == [], "control: answered before the end's reply")
        // The machine drops the session's own record in that step (`AdapterMachine.attemptReplied`).
        sessions.joinAttempts[s1] = nil
        #expect(answers(sessions.endAttemptsForLand(failed: failed).effects) == [failed ? decided.onAFailedLand : decided.answer])
    }

    /// No reply yet. By calls a waiter's failure outranks the teardown (`r26h`). Mutant: the reason
    /// isn't read; the client is told to retry.
    @Test("a waiter failed, then the land ended without failing: the waiter's reason")
    func waiterFailedBeforeTheLandEnded() throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.apply(.markJoinFailed(s1, .eventOverflow))
        #expect(answers(sessions.endAttemptsForLand(failed: false).effects) == [.admissionFailed(.eventOverflow)])
    }

    /// #1775: the join flipped, and then the land failed. Its client has its JoinResponse; the session
    /// stays bound, so the failure's own close finds it. Mutant: it is unbound; nobody closes it.
    @Test("flipped, then the land failed: its success, and the session stays for the failure's close")
    func flippedThenTheLandFailed() throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = try admit(&sessions, startKey: 1)
        _ = sessions.registerPlayer(s1, p1, ticket: .entry(g1))
        _ = sessions.apply(.noteFlippedSlot(s1, 4))
        _ = sessions.apply(.flip(s1))
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let done = sessions.attemptReplied(token, .join(.failedAfterAdmission(g1, .join(.landShuttingDown))))
        #expect(answers(done.commands.effects) == [.success(told(g1, slot: 4))])
        #expect(done.undo == .none)
        #expect(sessions.players[s1] == p1)
    }

    /// #1775. Mutant: the last writer wins; a failed land's close could follow another one.
    @Test("a join's close answer is the first one noted")
    func firstCloseAnswerStays() {
        let made = JoinAttemptEnd(), owed = JoinAttemptEnd()
        #expect(made.closeAnswer == nil)
        made.noteClose(.made)
        made.noteClose(.owed(.landFailed))
        owed.noteClose(.owed(.landFailed))
        owed.noteClose(.made)
        #expect(made.closeAnswer == .made)
        #expect(owed.closeAnswer == .owed(.landFailed))
    }

    enum UndoCase: CaseIterable { case waiterFailed, closed, closedAfterAFailure, bindingGone, noEntryNamed }

    /// Cell 7: the keeper's admission found the connection ended and refused. J's reply reads the
    /// note, not the transport. Mutant: the note is dropped; the caller is told `notAttached`.
    @Test("an admission refused for its ended connection answers nothing to retry", arguments: [true, false])
    func admissionFoundTheConnectionEnded(noted: Bool) throws {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = sessions.attempts.started(s1, startKey: 1, player: p1, clientID: c1)
        sessions.joinAttempts[s1] = JoinAttemptProjection(attempt: nil, connectionGeneration: nil, requestedPlayer: p1, startKey: 1)
        if noted { _ = sessions.apply(.admitJoinAttempt(s1, g1, connectionEnded: true)) }
        let token = try #require(sessions.attempts.records[s1]?.first?.joinToken)
        let done = sessions.attemptReplied(token, .join(.inserted(g1, admitted: false)))
        #expect(done.undo == .none)
        let end = try #require(ends(done.commands.effects).first)
        #expect(answers(sessions.attemptReplied(end.token, .end(.leftEntry(g1))).commands.effects) == [noted ? .denied(reason: nil) : .notAttached])
    }

    /// The keeper may insert the join before it takes the end. Mutant: the admission doesn't ask the
    /// record; a session whose disconnect ran would be bound again.
    @Test("no admission once the attempt's end is out", arguments: [true, false])
    func noAdmissionAfterTheEnd(ended: Bool) {
        var sessions = AdapterSessions()
        sessions.mailMembership = true
        _ = sessions.attempts.started(s1, startKey: 1, player: p1, clientID: c1)
        sessions.joinAttempts[s1] = JoinAttemptProjection(attempt: nil, connectionGeneration: nil, requestedPlayer: p1, startKey: 1)
        if ended { _ = sessions.attempts.endAttempt(s1, startKey: 1, .superseded) }
        guard case .took(let admitted) = sessions.apply(.admitJoinAttempt(s1, g1)) else { Issue.record("no .took"); return }
        #expect(admitted == !ended)
        #expect(sessions.joinAttempts[s1]?.state == (ended ? .started : .admitted(g1)))
    }

    /// The state an admission leaves before J's reply: a record, an admitted attempt, a join that
    /// waits for its flip.
    private func admit(_ sessions: inout AdapterSessions, startKey: UInt64) throws -> SessionTicket {
        _ = sessions.attempts.started(s1, startKey: startKey, player: p1, clientID: c1)
        sessions.joinAttempts[s1] = JoinAttemptProjection(attempt: nil, connectionGeneration: nil, requestedPlayer: p1, startKey: startKey, state: .admitted(g1))
        guard case .ticket(let ticket) = sessions.apply(.issueTicket(s1)) else { throw NoTicket() }
        _ = sessions.apply(.recordJoining(s1, JoiningDecision(playerID: p1, playerSlot: 0, ticket: ticket,
                                                              inTurn: InTurnJoinDecision(joinSequence: nil, order: 0, joinResponse: Data(), consumed: false))))
        return ticket
    }

    private struct NoTicket: Error {}

    // MARK: r8, the adapter's half

    @Test("r8: a new attempt while the older one's end is out posts J: the keeper decides")
    func newAttemptWhileEndOut() throws {
        var ledger = AdapterAttempts()
        let j1 = ledger.start(1)
        _ = ledger.replied(j1, .join(.inserted(g1, admitted: true)))
        let end = try #require(ends(ledger.sessionEnded(s1)).first)
        let started = ledger.started(s1, startKey: 2, player: p1, clientID: c1)
        let effects = try #require(started)
        guard case .postJoin(KeeperAttemptID(sessionID: s1, startKey: 2), _)? = effects.first else {
            Issue.record("no J posted: \(effects)")
            return
        }
        #expect(ledger.recordCount == 2, "one record waiting on its end plus one live attempt")
        #expect(ledger.counts.startsRefused == 0)
        _ = end
    }

    @Test("j9: a second start while an attempt's J is unanswered is refused, nothing posted, also when its E is out", arguments: [false, true])
    func secondLiveStartRefused(endOut: Bool) {
        var ledger = AdapterAttempts()
        _ = ledger.start(1)
        if endOut { _ = ledger.endAttempt(s1, startKey: 1, .timedOut) }
        #expect(ledger.started(s1, startKey: 2, player: p1, clientID: c1) == nil)
        #expect(ledger.counts.startsRefused == 1)
    }

    // MARK: r9

    @Test("r9: a second end of an attempt posts nothing and is counted; the disconnect waits on the first E")
    func secondEndPostsNothing() throws {
        var ledger = AdapterAttempts()
        _ = ledger.start(1)
        let first = try #require(ends(ledger.endAttempt(s1, startKey: 1, .timedOut)).first)
        #expect(ledger.sessionEnded(s1) == [])
        #expect(ledger.counts.secondEnds == 1)
        #expect(ledger.endTokens(of: s1) == [first.token])
    }

    // MARK: #1770's promise

    @Test("#1770: two attempts in a row, and their ends, never share a token")
    func tokensNeverShared() throws {
        var ledger = AdapterAttempts()
        let j1 = ledger.start(1)
        let e1 = try #require(AdapterAttempts.endToken(ledger.replied(j1, .join(.inserted(g1, admitted: false)))))
        _ = ledger.replied(e1, .end(.leftEntry(g1)))
        let j2 = ledger.start(2)
        let e2 = try #require(AdapterAttempts.endToken(ledger.endAttempt(s1, startKey: 2, .timedOut)))
        let tokens = [j1, e1, j2, e2]
        #expect(Set(tokens).count == 4)
        #expect(tokens == tokens.sorted(), "the counter went down")
    }

    /// Mutant: a reply isn't matched by its token; the used one settles the other session's end.
    @Test("a used token while another session's end is out settles nothing")
    func usedTokenWhileAnotherWaits() throws {
        var ledger = AdapterAttempts()
        let s2 = SessionID("s2"), j1 = ledger.start(1)
        guard case let .postJoin(_, j2)? = ledger.started(s2, startKey: 2, player: PlayerID("p2"), clientID: ClientID("c2"))?.first else {
            Issue.record("s2's start posted no join")
            return
        }
        let e1 = try #require(AdapterAttempts.endToken(ledger.replied(j1, .join(.inserted(g1, admitted: false)))))
        let e2 = try #require(AdapterAttempts.endToken(ledger.replied(j2, .join(.inserted(g2, admitted: false)))))
        #expect(answers(ledger.replied(e1, .end(.leftEntry(g1)))) == [.notAttached])
        #expect(ledger.replied(e1, .end(.leftEntry(g2))) == [])
        #expect(ledger.endTokens(of: s2) == [e2] && ledger.counts.lateReplies == 1)
        #expect(answers(ledger.replied(e2, .end(.leftEntry(g2)))) == [.notAttached])
        #expect(ledger.recordCount == 0)
    }
}

/// The writes that fail an admitted join's flip waiter.
enum WaiterFailureSite: String, CaseIterable, Sendable {
    case eventOverflow, inboundOverflow, flipTimeout, teardown, supersede, hostRemoval

    /// Makes the site's write; the reason it has to leave.
    func fail(_ sessions: inout AdapterSessions, _ s: SessionID, _ ticket: SessionTicket) -> AttemptAdmissionFailure {
        switch self {
        case .eventOverflow: _ = sessions.apply(.markJoinFailed(s, .eventOverflow)); return .eventOverflow
        case .inboundOverflow: _ = sessions.apply(.failJoin(s, ticket: ticket, reason: .inboundOverflow)); return .inboundOverflow
        case .flipTimeout: _ = sessions.apply(.failJoin(s, ticket: ticket, reason: .timeout)); return .timeout
        case .teardown: _ = sessions.apply(.markJoinsFailed([s], .landClosed)); return .landClosed
        case .supersede: _ = sessions.endSession(s, generation: nil, marksAttemptLeft: false, clearsInboundClosed: false, failing: .superseded); return .superseded
        case .hostRemoval: _ = sessions.endSession(s, generation: nil, marksAttemptLeft: false, clearsInboundClosed: false, failing: .removedByHost); return .removedByHost
        }
    }
}
