import Foundation
import SwiftStateTree
import SwiftStateTurns

/// Membership stamp for versioning (prevents stale operations after rejoin).
@PlainData
struct MembershipStamp: Sendable, Equatable {
    let playerID: PlayerID
    let version: UInt64
}

/// The sender of an inbound frame as the adapter took it (#1039): its membership stamp, its
/// client and the keeper membership it was admitted under, read in one segment. The stamp is
/// the ticket a handler checks after an await; the client is the one the frame came from, used
/// instead of a later read, since a re-registration of the same membership keeps the stamp but
/// may replace the client. The sender ticket goes to the keeper with the input, whose intake
/// checks it against the player's entry then (#1055).
struct InboundSender: Sendable {
    let stamp: MembershipStamp
    let clientID: ClientID
    let ticket: SenderTicket
}

/// Membership coordinator for managing player sessions and membership versioning.
///
/// This component encapsulates all membership-related state and logic, including:
/// - Session to player/client mapping
/// - Membership versioning (for stale operation prevention)
/// - PlayerSlot allocation (deterministic slot assignment)
///
/// **Important**: This class is NOT an actor - it's isolated to TransportAdapter's actor.
/// All methods must be called from within TransportAdapter's actor context.
///
/// **Performance**: This is a Sendable class with no separate concurrency. All state
/// mutations happen synchronously within TransportAdapter's actor isolation domain.
final class MembershipCoordinator: Sendable {
    // Session mappings
    // Note: Using nonisolated(unsafe) because this class is isolated to TransportAdapter's actor
    nonisolated(unsafe) private var sessionToPlayer: [SessionID: PlayerID] = [:]
    nonisolated(unsafe) private var sessionToClient: [SessionID: ClientID] = [:]
    nonisolated(unsafe) private var sessionToAuthInfo: [SessionID: AuthenticatedInfo] = [:]
    
    /// The keeper membership each bound session was admitted under (#1055): written by every
    /// `registerPlayer`, removed with the binding (`unregisterSession`, `removeJoinedPlayer`,
    /// `invalidateMembership`). A bound session always has one.
    nonisolated(unsafe) private var admittedTickets: [SessionID: SenderTicket] = [:]

    // Membership versioning (for stale operation prevention)
    nonisolated(unsafe) private var membershipVersionByPlayer: [PlayerID: UInt64] = [:]
    nonisolated(unsafe) private var membershipVersionBySession: [SessionID: UInt64] = [:]

    /// Incremented on every join, leave or session removal (any membership change).
    nonisolated(unsafe) private(set) var membershipEpoch: UInt64 = 0
    
    // PlayerSlot allocation
    nonisolated(unsafe) private var slotToPlayer: [Int32: PlayerID] = [:]
    nonisolated(unsafe) private var playerToSlot: [PlayerID: Int32] = [:]
    
    init() {}
    
    // MARK: - Session Management
    
    /// A connect: the session's client, and the authentication that connect carried, which
    /// replaces whatever was cached for the session ID, nil included (#1159). A connection that
    /// reuses an ID doesn't inherit the identity an earlier one had under it. A connect on an
    /// ID that is still joined is not supported, and the transport must not report one: the
    /// session's membership is left as it is, so frames for the earlier connection's player
    /// would keep going to that ID.
    func connectClient(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) {
        sessionToClient[sessionID] = clientID
        sessionToAuthInfo[sessionID] = authInfo
    }

    /// Registers a session's client outside a connect (a registration, before or after a
    /// join). Authentication is written only when given: a call without one isn't a connect,
    /// and clears nothing.
    func registerClient(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo? = nil) {
        sessionToClient[sessionID] = clientID
        if let authInfo {
            sessionToAuthInfo[sessionID] = authInfo
        }
    }
    
    /// Register a player session (after successful join).
    ///
    /// `ticket` is the keeper membership the session's input is admitted under (#1055). It is
    /// written before the early return below, so a re-registration of the same membership
    /// after a same-ID rejoin carries the new entry's generation. An `.unfenced` registration
    /// never replaces a fenced ticket of the same player: a registration that found no keeper
    /// entry (the player left before its read) keeps the session fenced to the membership that
    /// ended, so its input is refused instead of applied as a non-member. The kept generation
    /// can be dead: if the keeper then inserts a new entry for the player (a keeper-only
    /// rejoin), the session's input is refused as `replaced` until a registration after the
    /// insert binds the new generation (`TransportAdapter.registerSession`'s contract).
    func registerPlayer(
        sessionID: SessionID,
        playerID: PlayerID,
        authInfo: AuthenticatedInfo?,
        ticket: SenderTicket
    ) -> MembershipStamp {
        if let authInfo = authInfo {
            sessionToAuthInfo[sessionID] = authInfo
        }
        let keepsFenced: Bool
        if case .unfenced = ticket, sessionToPlayer[sessionID] == playerID, case .entry? = admittedTickets[sessionID] {
            keepsFenced = true
        } else {
            keepsFenced = false
        }
        if !keepsFenced { admittedTickets[sessionID] = ticket }
        // A re-registration of the same membership (an in-turn join registers its player at
        // admission and again at transport registration) keeps its stamp, so events queued in
        // between with it stay current (#69). Bound means the session maps to this player and
        // has a live version; every way a membership ends removes one of the two, so this can
        // only keep the current admission's binding.
        if sessionToPlayer[sessionID] == playerID, let version = membershipVersionBySession[sessionID] {
            return MembershipStamp(playerID: playerID, version: version)
        }
        sessionToPlayer[sessionID] = playerID
        return bindMembership(sessionID: sessionID, playerID: playerID)
    }
    
    /// Unregister a session (on disconnect).
    func unregisterSession(sessionID: SessionID) {
        membershipEpoch &+= 1
        sessionToPlayer.removeValue(forKey: sessionID)
        sessionToClient.removeValue(forKey: sessionID)
        sessionToAuthInfo.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// Remove joined player mapping for a session while keeping client connection.
    ///
    /// Used for rollback when join fails after provisional registration.
    func removeJoinedPlayer(sessionID: SessionID) {
        if let playerID = sessionToPlayer[sessionID] {
            invalidateMembership(sessionID: sessionID, playerID: playerID)
        }
        sessionToPlayer.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }
    
    /// Release player slot when player leaves permanently.
    func releasePlayerSlot(playerID: PlayerID) {
        if let slot = playerToSlot[playerID] {
            slotToPlayer.removeValue(forKey: slot)
            playerToSlot.removeValue(forKey: playerID)
        }
    }
    
    // MARK: - Membership Versioning
    
    private func nextMembershipVersion(for playerID: PlayerID) -> UInt64 {
        membershipEpoch &+= 1
        let next = (membershipVersionByPlayer[playerID] ?? 0) + 1
        membershipVersionByPlayer[playerID] = next
        return next
    }
    
    private func bindMembership(sessionID: SessionID, playerID: PlayerID) -> MembershipStamp {
        let version = nextMembershipVersion(for: playerID)
        membershipVersionBySession[sessionID] = version
        return MembershipStamp(playerID: playerID, version: version)
    }
    
    func invalidateMembership(sessionID: SessionID, playerID: PlayerID) {
        _ = nextMembershipVersion(for: playerID)
        membershipVersionBySession.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// The keeper membership the session's input is admitted under (#1055); nil when unbound.
    func admittedTicket(for sessionID: SessionID) -> SenderTicket? {
        admittedTickets[sessionID]
    }
    
    func currentMembershipStamp(for playerID: PlayerID) -> MembershipStamp? {
        guard let version = membershipVersionByPlayer[playerID] else { return nil }
        return MembershipStamp(playerID: playerID, version: version)
    }
    
    func currentMembershipStamp(for sessionID: SessionID) -> MembershipStamp? {
        guard let playerID = sessionToPlayer[sessionID],
              let version = membershipVersionBySession[sessionID] else { return nil }
        return MembershipStamp(playerID: playerID, version: version)
    }
    
    func currentMembershipStamp(for target: SwiftStateTree.EventTarget) -> MembershipStamp? {
        switch target {
        case .player(let playerID):
            return currentMembershipStamp(for: playerID)
        case .session(let sessionID):
            return currentMembershipStamp(for: sessionID)
        case .client(let clientID):
            guard let sessionID = sessionID(for: clientID) else { return nil }
            return currentMembershipStamp(for: sessionID)
        default:
            return nil
        }
    }
    
    func isSessionCurrent(_ sessionID: SessionID, expected: UInt64) -> Bool {
        membershipVersionBySession[sessionID] == expected
    }
    
    func isPlayerCurrent(_ playerID: PlayerID, expected: UInt64) -> Bool {
        membershipVersionByPlayer[playerID] == expected
    }
    
    // MARK: - PlayerSlot Allocation
    
    /// Allocate a deterministic playerSlot for a player based on accountKey.
    ///
    /// Uses a hash-based slot allocation strategy to ensure the same player
    /// always gets the same slot (deterministic for client prediction).
    ///
    /// - Parameters:
    ///   - accountKey: Unique account identifier (e.g., JWT sub, playerID)
    ///   - playerID: Player ID
    /// - Returns: Allocated player slot
    func allocatePlayerSlot(accountKey: String, for playerID: PlayerID) -> Int32 {
        // Check if player already has a slot
        if let existingSlot = playerToSlot[playerID] {
            return existingSlot
        }
        
        // Hash-based slot allocation (deterministic FNV-1a via SwiftStateTree)
        let hash = DeterministicHash.stableInt32(accountKey)
        let candidateSlot = Int32(truncatingIfNeeded: UInt32(bitPattern: hash) % 1000)
        
        // Find first available slot starting from candidate
        var slot = candidateSlot
        while slotToPlayer[slot] != nil {
            slot = (slot + 1) % 1000
            if slot == candidateSlot {
                // Wrapped around, use any available slot
                slot = 0
                while slotToPlayer[slot] != nil {
                    slot += 1
                }
                break
            }
        }
        
        // Allocate slot
        slotToPlayer[slot] = playerID
        playerToSlot[playerID] = slot
        return slot
    }
    
    /// Get the playerSlot for an existing player.
    func getPlayerSlot(for playerID: PlayerID) -> Int32? {
        playerToSlot[playerID]
    }

    /// Get the player for an allocated slot.
    func getPlayerID(for slot: Int32) -> PlayerID? {
        slotToPlayer[slot]
    }
    
    // MARK: - Queries
    
    func playerID(for sessionID: SessionID) -> PlayerID? {
        sessionToPlayer[sessionID]
    }
    
    func clientID(for sessionID: SessionID) -> ClientID? {
        sessionToClient[sessionID]
    }
    
    func authInfo(for sessionID: SessionID) -> AuthenticatedInfo? {
        sessionToAuthInfo[sessionID]
    }
    
    /// The client's session; should a client ever hold several, the lowest session ID, so the
    /// answer doesn't follow the dictionary's per-process order (#1580). Today each connection
    /// gets its own client ID (WebSocketTransport's per-connection prefix), so there is one.
    func sessionID(for clientID: ClientID) -> SessionID? {
        sessionToClient.filter { $0.value == clientID }.keys.sorted { $0.rawValue < $1.rawValue }.first
    }

    /// The player's sessions, sorted by session ID (#1580): a `.player` target's expansion and
    /// a supersede's closes follow this order, which must not follow the dictionary's
    /// per-process order.
    func sessionIDs(for playerID: PlayerID) -> [SessionID] {
        sessionToPlayer.filter { $0.value == playerID }.keys.sorted { $0.rawValue < $1.rawValue }
    }
    
    func hasClient(sessionID: SessionID) -> Bool {
        sessionToClient[sessionID] != nil
    }
    
    func hasPlayer(sessionID: SessionID) -> Bool {
        sessionToPlayer[sessionID] != nil
    }

    /// The joined sessions, sorted by player ID, then session ID (#1105). The membership is a
    /// dictionary, whose iteration order follows the process's hash seed; the sync phase's
    /// recipients and a broadcast's expansion read this list, so a canonical order makes every
    /// process hand their frames to the transport in the same order. One in-place sort of the
    /// joined sessions per call (one allocation, as the map alone).
    func allJoinedEntries() -> [(sessionID: SessionID, playerID: PlayerID)] {
        var entries = sessionToPlayer.map { (sessionID: $0.key, playerID: $0.value) } // unordered: sorted-after
        entries.sort { ($0.playerID.rawValue, $0.sessionID.rawValue) < ($1.playerID.rawValue, $1.sessionID.rawValue) }
        return entries
    }

    func joinedCount() -> Int {
        sessionToPlayer.count
    }

    
    var connectedSessions: Set<SessionID> {
        Set(sessionToClient.keys).subtracting(Set(sessionToPlayer.keys)) // unordered: into-set-or-dict
    }
    
    var joinedSessions: Set<SessionID> {
        Set(sessionToPlayer.keys) // unordered: into-set-or-dict
    }
    
    var isEmpty: Bool {
        sessionToPlayer.isEmpty
    }
}
