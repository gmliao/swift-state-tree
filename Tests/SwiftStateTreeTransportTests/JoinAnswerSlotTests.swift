import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting

@StateNodeBuilder
struct JoinAnswerSlotState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

@Suite("#546 B3-3d 1c-2c §R16.4.1: each join attempt of a session gets its own answer", .timeLimit(.minutes(2)))
struct JoinAnswerSlotTests {
    /// Row (a), permanent: two attempts of one session in sequence. The first is denied by
    /// CanJoin; the second, on the same session, joins. Each gets its own answer: nil, then the
    /// second player's result. Attempts of one session never overlap today (P16.4-a: one remover,
    /// the start's guard), so 2c's answer slot keyed by attempt identity must keep this; its
    /// overlapping form is the mutant pair in 2c's PR body.
    @Test("Two attempts of one session in sequence: the denied one answers nil, the next one its own player")
    func sequentialAttemptsGetTheirOwnAnswers() async throws {
        let definition = Land("join-answer-slot", using: JoinAnswerSlotState.self) {
            Rules {
                CanJoin { _, session, _ in session.playerID == "deny" ? .deny(reason: "denied") : .allow }
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: JoinAnswerSlotState(), landID: "join-answer-slot")
        let adapter = h.adapter, session = SessionID("s"), client = ClientID("c")
        // Raw joins: the harness keys a join by its session, and this row joins one session twice.
        await adapter.onConnect(sessionID: session, clientID: client)
        let first = try await adapter.admitJoin( // keeper-entry: allow two attempts on one session, which the harness's per-session join key can't express
            playerSession: PlayerSession(playerID: "deny"), clientID: client, sessionID: session, authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "join-answer-slot"), joinAttempt: 1)
        #expect(first == nil, "the denied attempt answered \(String(describing: first))")
        let second = try await adapter.admitJoin( // keeper-entry: allow the second attempt on the same session
            playerSession: PlayerSession(playerID: "ok"), clientID: client, sessionID: session, authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "join-answer-slot"), joinAttempt: 2)
        #expect(second?.playerID == PlayerID("ok"), "the second attempt answered \(String(describing: second))")
        #expect(second?.sessionID == session)
        #expect(await h.adapter.membershipSessionIDs(for: PlayerID("ok")) == [SessionID("s")])
        #expect(await h.adapter.membershipSessionIDs(for: PlayerID("deny")).isEmpty)
    }
}

@Suite("#546 B3-3d 1c-2c B9: the adapter's mail credits")
struct AdapterMailCreditTests {
    /// Row r21 (plan B9, §R5.2): the adapter's core reserves `LandTurnCoreLimits.queueLimit` mail
    /// credits, one per join attempt between its intake and its answer's take; the next is nil,
    /// which the intake answers `queueFull`. At D0's default (0) the first is nil.
    @Test("The adapter reserves queueLimit mail credits, and no more")
    func creditsBoundedByQueueLimit() async throws {
        let definition = Land("adapter-mail-credit", using: JoinAnswerSlotState.self) { Rules {} }
        let h = try await AdapterTestHarness(definition, initialState: JoinAnswerSlotState(), landID: "adapter-mail-credit")
        var credits: [MailCredit<AdapterMachine.Mail>] = []
        while credits.count <= LandTurnCoreLimits.queueLimit, let credit = h.adapter.reserveMail() {
            credits.append(credit)
        }
        #expect(credits.count == LandTurnCoreLimits.queueLimit, "the adapter reserved \(credits.count) credits")
        // With none left, a join is refused `queueFull` before its attempt moves or is recorded
        // (Codex C-M7): no member attempt is left behind, and the attempt is still at `mapping`.
        let session = SessionID("s-credit"), attemptEnd = JoinAttemptEnd()
        await h.adapter.onConnect(sessionID: session, clientID: ClientID("c-credit"))
        await #expect(throws: TurnError.queueFull) {
            try await h.adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p-credit"), clientID: ClientID("c-credit"), sessionID: session,
                authInfo: nil, connectionGeneration: nil, joinResponse: { _, _ in Data() },
                joinAttempt: 1, joinDeadline: nil, attemptEnd: attemptEnd)
        }
        #expect(await !h.adapter.joinBookkeepingForTesting(session).memberJoinAttempt, "the refused join left its member attempt")
        #expect(attemptEnd.advance(to: .keeperStarted), "the refused join moved its attempt past mapping")
        credits.removeAll()
        #expect(h.adapter.reserveMail() != nil, "a dropped credit gives its slot back")
    }
}
