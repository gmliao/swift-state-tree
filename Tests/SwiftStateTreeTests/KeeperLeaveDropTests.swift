import Foundation
import Testing
@testable import SwiftStateTree

@StateNodeBuilder
struct LeaveDropState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    @Sync(.broadcast) var leaves: Int = 0
}

/// A leave that removes nothing is counted by its reason (`LandKeeper.leaveDrops`). The keeper's
/// identity leave dropped a mismatch silently, which hid #1586: a leave that names the entry's
/// own session with another client is the one reason that is never a legitimate stale leave,
/// and only it logs a warning. The others are stale leaves after a takeover, a reconnect, a
/// kick or an earlier leave.
@Suite("A leave that removes nothing is counted by its reason")
struct KeeperLeaveDropTests {
    private func keeper() -> LandKeeper<LeaveDropState> {
        let definition = Land("leave-drop", using: LeaveDropState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        return LandKeeper(definition: definition, initialState: LeaveDropState()) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
    }

    private let p = PlayerID("p")

    @Test("A leave naming the entry's own session with another client is counted as a lost leave (#1586's class)")
    func ownSessionClientMismatch() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("foreign-c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p) != nil, "the leave is still dropped: the counter only reports it")
        #expect(await k.leaveDrops == KeeperLeaveDrops(clientMismatchOwnSession: 1))
    }

    @Test("A stale leave of a session another client took over is counted as another session's")
    func takeoverByAnotherClient() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.join(playerID: p, clientID: ClientID("c2"), sessionID: SessionID("s2")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p)?.sessionID == SessionID("s2"))
        #expect(await k.leaveDrops == KeeperLeaveDrops(clientMismatchOtherSession: 1))
    }

    @Test("A host's two-argument leave with another client is counted apart, with no session to compare")
    func hostLeaveWithoutSession() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("cx")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p) != nil)
        #expect(await k.leaveDrops == KeeperLeaveDrops(clientMismatchNoSession: 1))
    }

    @Test("A stale leave of the same client's earlier session is counted as a session mismatch")
    func reconnectOfTheSameClient() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s2")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p)?.sessionID == SessionID("s2"))
        #expect(await k.leaveDrops == KeeperLeaveDrops(sessionMismatch: 1))
    }

    @Test("A second leave of a player already gone is counted as not found")
    func leaveOfAPlayerAlreadyGone() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p) == nil)
        #expect(await k.leaveDrops == KeeperLeaveDrops(notFound: 1))
    }

    @Test("A leave of an entry by a generation a newer entry replaced is counted as moved")
    func leaveOfAReplacedEntry() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        let g1 = try #require(await k.entrySession(for: p)?.generation)
        try await k.join(playerID: p, clientID: ClientID("c2"), sessionID: SessionID("s2")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leaveEntry(playerID: p, generation: g1) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p)?.sessionID == SessionID("s2"))
        #expect(await k.leaveDrops == KeeperLeaveDrops(entryMoved: 1))
    }

    @Test("A matching leave counts nothing")
    func matchingLeave() async throws {
        let k = keeper()
        try await k.join(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        try await k.leave(playerID: p, clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave names its client and session apart; the harness ties the session to the client
        #expect(await k.entrySession(for: p) == nil)
        #expect(await k.leaveDrops == KeeperLeaveDrops())
    }
}
