import Foundation
import SwiftStateTree
import SwiftStateTurns

/// The adapter's sessions as model state (#546 B3-1c PR 1, plan
/// `Notes/plans/2026-12-18-b3-1c-pr1-model-move.md` §1.1): membership as the one copy, which
/// `MembershipCoordinator` held on the actor before. Its mutating functions are the model
/// functions the plan names; a step calls them, and actor code reaches them only through a
/// `sessions` query (§2.1). Reads between steps go through `core.read`.
///
/// The authentication a connect carried stays on the host (§1.1): no decision reads it.
@PlainData
package struct AdapterSessions: Sendable {
    /// Each bound session's player. Iterated (the joined set, the reconcile), so sorted.
    package var players: SortedMap<SessionID, PlayerID> = SortedMap()
    /// Each player's bound sessions: `players` inverted, kept with it, for `sessionIDs(for:)`.
    package var sessionsByPlayer: SortedMap<PlayerID, SortedSet<SessionID>> = SortedMap()
    /// Each connected session's client. Iterated (the connected set), so sorted.
    package var clients: SortedMap<SessionID, ClientID> = SortedMap()
    /// The keeper membership each bound session was admitted under (#1055): written by every
    /// `registerPlayer`, removed with the binding. A bound session always has one. Key-only.
    package var admittedTickets: [SessionID: SenderTicket] = [:]
    /// Membership versions (stale-operation prevention). Key-only.
    package var versionByPlayer: [PlayerID: UInt64] = [:]
    package var versionBySession: [SessionID: UInt64] = [:]
    /// Incremented on every join, leave or session removal (any membership change). Not
    /// `AdapterMachine.membershipEpoch`, the teardown epoch (spec v6 §1).
    package var membershipChangeCount: UInt64 = 0
    /// Player slots. Key-only: allocation probes by key.
    package var slotToPlayer: [Int32: PlayerID] = [:]
    package var playerToSlot: [PlayerID: Int32] = [:]

    package init() {}
}

// MARK: - Writes (model functions)

extension AdapterSessions {
    /// A connect: the session's client. A connect on an ID that is still joined is not
    /// supported (the transport must not report one); its membership is left as it is.
    package mutating func connectClient(_ sessionID: SessionID, _ clientID: ClientID) {
        clients[sessionID] = clientID
    }

    /// A session's client, registered outside a connect (a registration, before or after a join).
    package mutating func registerClient(_ sessionID: SessionID, _ clientID: ClientID) {
        clients[sessionID] = clientID
    }

    /// Binds a session to a player (after a join's admission). `ticket` is the keeper
    /// membership its input is admitted under (#1055), written before the early return, so a
    /// re-registration of the same membership after a same-ID rejoin carries the new entry's
    /// generation. Reusing a live binding keeps its stamp, so queued events for that
    /// membership stay current (#69).
    mutating func registerPlayer(_ sessionID: SessionID, _ playerID: PlayerID, ticket: SenderTicket) -> MembershipStamp {
        admittedTickets[sessionID] = ticket
        if players[sessionID] == playerID, let version = versionBySession[sessionID] {
            return MembershipStamp(playerID: playerID, version: version)
        }
        bind(sessionID, playerID)
        return bindMembership(sessionID, playerID)
    }

    /// The session's end (a disconnect): its binding and its client go.
    package mutating func unregisterSession(_ sessionID: SessionID) {
        membershipChangeCount &+= 1
        unbind(sessionID)
        clients.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// The session's binding goes and its client stays (a failed join's rollback).
    package mutating func removeJoinedPlayer(_ sessionID: SessionID) {
        if let playerID = players[sessionID] {
            invalidateMembership(sessionID, playerID)
        }
        unbind(sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// A player's slot, released when the player left for good.
    package mutating func releasePlayerSlot(_ playerID: PlayerID) {
        if let slot = playerToSlot.removeValue(forKey: playerID) {
            slotToPlayer.removeValue(forKey: slot)
        }
    }

    /// Moves the player's version on and ends the session's, so a stamp taken before fails.
    package mutating func invalidateMembership(_ sessionID: SessionID, _ playerID: PlayerID) {
        _ = nextVersion(for: playerID)
        versionBySession.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// A deterministic slot for the player, from its account key (FNV-1a via
    /// `DeterministicHash`): the same player always gets the same slot while it is free.
    package mutating func allocatePlayerSlot(accountKey: String, for playerID: PlayerID) -> Int32 {
        if let existing = playerToSlot[playerID] { return existing }
        let hash = DeterministicHash.stableInt32(accountKey)
        let candidate = Int32(truncatingIfNeeded: UInt32(bitPattern: hash) % 1000)
        var slot = candidate
        while slotToPlayer[slot] != nil {
            slot = (slot + 1) % 1000
            if slot == candidate {
                // Wrapped around: any free slot.
                slot = 0
                while slotToPlayer[slot] != nil { slot += 1 }
                break
            }
        }
        slotToPlayer[slot] = playerID
        playerToSlot[playerID] = slot
        return slot
    }

    private mutating func nextVersion(for playerID: PlayerID) -> UInt64 {
        membershipChangeCount &+= 1
        let next = (versionByPlayer[playerID] ?? 0) + 1
        versionByPlayer[playerID] = next
        return next
    }

    private mutating func bindMembership(_ sessionID: SessionID, _ playerID: PlayerID) -> MembershipStamp {
        let version = nextVersion(for: playerID)
        versionBySession[sessionID] = version
        return MembershipStamp(playerID: playerID, version: version)
    }

    /// `players` and its inverse, written together.
    private mutating func bind(_ sessionID: SessionID, _ playerID: PlayerID) {
        if let old = players.updateValue(playerID, forKey: sessionID), old != playerID {
            dropFromIndex(sessionID, old)
        }
        var sessions = sessionsByPlayer[playerID] ?? SortedSet()
        sessions.insert(sessionID)
        sessionsByPlayer[playerID] = sessions
    }

    private mutating func unbind(_ sessionID: SessionID) {
        if let old = players.removeValue(forKey: sessionID) { dropFromIndex(sessionID, old) }
    }

    private mutating func dropFromIndex(_ sessionID: SessionID, _ playerID: PlayerID) {
        guard var sessions = sessionsByPlayer[playerID] else { return }
        sessions.remove(sessionID)
        sessionsByPlayer[playerID] = sessions.isEmpty ? nil : sessions
    }
}

// MARK: - Reads

extension AdapterSessions {
    package func admittedTicket(for sessionID: SessionID) -> SenderTicket? { admittedTickets[sessionID] }

    func currentMembershipStamp(for playerID: PlayerID) -> MembershipStamp? {
        versionByPlayer[playerID].map { MembershipStamp(playerID: playerID, version: $0) }
    }

    func currentMembershipStamp(for sessionID: SessionID) -> MembershipStamp? {
        guard let playerID = players[sessionID], let version = versionBySession[sessionID] else { return nil }
        return MembershipStamp(playerID: playerID, version: version)
    }

    func currentMembershipStamp(for target: SwiftStateTree.EventTarget) -> MembershipStamp? {
        switch target {
        case .player(let playerID): return currentMembershipStamp(for: playerID)
        case .session(let sessionID): return currentMembershipStamp(for: sessionID)
        case .client(let clientID):
            guard let sessionID = sessionID(for: clientID) else { return nil }
            return currentMembershipStamp(for: sessionID)
        default: return nil
        }
    }

    package func isSessionCurrent(_ sessionID: SessionID, expected: UInt64) -> Bool { versionBySession[sessionID] == expected }
    package func isPlayerCurrent(_ playerID: PlayerID, expected: UInt64) -> Bool { versionByPlayer[playerID] == expected }
    package func playerSlot(for playerID: PlayerID) -> Int32? { playerToSlot[playerID] }
    package func playerID(forSlot slot: Int32) -> PlayerID? { slotToPlayer[slot] }
    package func playerID(for sessionID: SessionID) -> PlayerID? { players[sessionID] }
    package func clientID(for sessionID: SessionID) -> ClientID? { clients[sessionID] }

    /// The client's session; should a client ever hold several, the lowest session ID (#1580).
    package func sessionID(for clientID: ClientID) -> SessionID? {
        clients.first { $0.value == clientID }?.key
    }

    /// The player's sessions, ascending by session ID (#1580), from the inverse index.
    package func sessionIDs(for playerID: PlayerID) -> [SessionID] {
        sessionsByPlayer[playerID]?.elements ?? []
    }

    package func hasClient(_ sessionID: SessionID) -> Bool { clients[sessionID] != nil }
    package func hasPlayer(_ sessionID: SessionID) -> Bool { players[sessionID] != nil }

    /// The joined sessions, sorted by player ID, then session ID (#1105): the inverse index's
    /// own order, so no sort per call.
    package func allJoinedEntries() -> [(sessionID: SessionID, playerID: PlayerID)] {
        var entries: [(sessionID: SessionID, playerID: PlayerID)] = []
        entries.reserveCapacity(players.count)
        for (playerID, sessions) in sessionsByPlayer {
            for sessionID in sessions { entries.append((sessionID, playerID)) }
        }
        return entries
    }

    package var joinedCount: Int { players.count }
    package var isEmpty: Bool { players.isEmpty }

    /// Connected and not joined, ascending.
    package var connectedSessions: [SessionID] { clients.keys.filter { players[$0] == nil } }
    /// Joined, ascending.
    package var joinedSessions: [SessionID] { players.keys }
}
