import Foundation
import SwiftStateTree

extension TransportAdapter {
    /// Pass a fresh `SessionID` for every connection, including reconnects (#652).
    /// After disconnect, a direct join that reuses the ID without a connection generation
    /// or a live mapping is refused while the adapter retains the ended mark (#1178).
    public func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo? = nil) async {
        await _onConnectImpl(sessionID: sessionID, clientID: clientID, authInfo: authInfo)
    }

    public func onDisconnect(sessionID: SessionID, clientID: ClientID) async {
        await _onDisconnectImpl(sessionID: sessionID, clientID: clientID)
    }

    /// `onDisconnect` for the connection of `generation` only (#911): when the adapter has
    /// registered another connection under the ID since, nothing changes. Checked in the
    /// membership queue, in the segment that acts. With `nil`, it acts by ID.
    func onDisconnect(sessionID: SessionID, clientID: ClientID, generation: UInt64?) async {
        await _onDisconnectImpl(sessionID: sessionID, clientID: clientID, generation: generation)
    }

    /// Registers a joined session directly, without the admission (`performJoin` does both).
    /// Use it only for a session whose keeper join the caller already did.
    ///
    /// The realtime adapter's rule applies, as for a join: newest wins, and the player's older
    /// sessions are logged out (superseded and closed, #92, #531). It runs in the adapter's
    /// membership order, behind its session's earlier items and ordered with other sessions'
    /// registrations and disconnects. It isn't ordered with another session's join (#546 B3-3d
    /// D1). Beside a join of the same player still in the keeper, by where the join's insert
    /// falls:
    /// - before the registration's keeper read: the read finds the join's entry, which names
    ///   another session, so the registration is refused (`.entryNamesAnotherSession`) and the
    ///   session closed;
    /// - between its read and its write: the write finds the entry replaced, so the registration
    ///   is refused (`.entryReplaced`) and the session stays connected;
    /// - after its write: it registered on no entry, and the join's bind supersedes it (closed
    ///   with 4017).
    ///
    /// The session's input is bound to the keeper entry it finds (#1055): the keeper refuses
    /// the session's input once that entry ends. With no entry for the player, the input is
    /// unfenced, except that a session already bound to the same player keeps its earlier
    /// binding. So after a keeper-only leave and rejoin of a bound session's player (keeper
    /// calls the adapter doesn't see), call this again after the keeper's join has inserted the
    /// new entry: until then the session's input is refused.
    ///
    /// Test-only: no serving path calls this. Bound with no keeper entry, the session's input is
    /// unfenced, so the keeper applies it for a player that never joined; a production caller
    /// would open that path into the serving adapter, which today fences every sender with its
    /// entry's generation (#1105, 2d). It would also reopen #1312's q2g gap: a newer
    /// connection registered under the ID leaves the old connection's action ticket current.
    /// `scripts/check-register-session-callers.py` refuses a call outside Tests/.
    ///
    /// - Parameters:
    ///   - connectionGeneration: The transport connection generation read when the session's
    ///     connection was accepted; `nil` reads the current one.
    ///   - deadline: How long the registration may wait for its place in the membership order
    ///     (behind a join, a disconnect or another registration of the land still running):
    ///     past it, a registration still waiting is refused with `.timedOut`, having done
    ///     nothing. The bound is on that wait only: a registration that got its place runs to
    ///     its end, so with nothing ahead of it a deadline already passed still registers. The
    ///     remaining time is taken when the call is made, and the wait's end is fixed on the
    ///     adapter's clock when the registration enters the order, so the hop between the two
    ///     can extend it slightly. `nil` (the default) waits with no bound.
    /// - Returns: `.registered`, or why the registration was refused (#546). The adapter closes
    ///   the session only for a reserved ID, an entry that names another session, or a land
    ///   that failed before the bind (with 4016, after the registration's chain ended, #1563);
    ///   on the other refusals the session stays connected and unregistered, and closing it is
    ///   the caller's.
    ///
    /// One player per session is the contract. A registration for another player after a join's
    /// answer rebinds the session (#546 B3-3d 1c-2c: the join's end is its answer's decision, not
    /// a membership item a registration queues behind); the earlier player's keeper entry is the
    /// caller's to leave.
    @discardableResult
    package func registerSession(
        sessionID: SessionID,
        clientID: ClientID,
        playerID: PlayerID,
        authInfo: AuthenticatedInfo?,
        connectionGeneration: UInt64? = nil,
        deadline: ContinuousClock.Instant? = nil
    ) async -> SessionRegistrationOutcome {
        await _registerSessionQueued(
            sessionID: sessionID,
            clientID: clientID,
            playerID: playerID,
            authInfo: authInfo,
            acceptedConnectionGeneration: connectionGeneration,
            waitBudget: deadline.map { $0 - ContinuousClock.now }
        )
    }

    /// Tests (#1291): `registerSession` with the wait's budget given directly, so a case's
    /// instant on the adapter's clock is exact.
    package func registerSession(
        sessionID: SessionID, clientID: ClientID, playerID: PlayerID, authInfo: AuthenticatedInfo?,
        connectionGeneration: UInt64? = nil, waitBudget: Duration
    ) async -> SessionRegistrationOutcome {
        await _registerSessionQueued(
            sessionID: sessionID, clientID: clientID, playerID: playerID, authInfo: authInfo,
            acceptedConnectionGeneration: connectionGeneration, waitBudget: waitBudget
        )
    }

    public func isConnected(sessionID: SessionID) -> Bool {
        _isConnectedImpl(sessionID: sessionID)
    }

    public func isJoined(sessionID: SessionID) -> Bool {
        _isJoinedImpl(sessionID: sessionID)
    }

    public func getPlayerID(for sessionID: SessionID) -> PlayerID? {
        _getPlayerIDImpl(for: sessionID)
    }

    public func getSessions(for playerID: PlayerID) -> [SessionID] {
        _getSessionsImpl(for: playerID)
    }
}

/// What `TransportAdapter.registerSession` did (#546).
package enum SessionRegistrationOutcome: Sendable, Equatable {
    /// The session is the player's: bound, and mapped at the transport.
    case registered
    /// Nothing was bound; the reason says whether the adapter closed the session.
    case refused(SessionRegistrationRefusal)
}

/// Why `TransportAdapter.registerSession` bound nothing (#546).
package enum SessionRegistrationRefusal: Sendable, Equatable {
    /// An ID reserved for the server (#1062). The adapter closed the session.
    case reservedID
    /// The keeper's entry for the player names another session or client (#531). The adapter
    /// closed the session.
    case entryNamesAnotherSession
    /// The keeper's entry the registration read was removed or replaced before its bind (plan
    /// §3.0 row c). Not closed: the connection may hold a newer entry.
    case entryReplaced
    /// The connection the registration was accepted for isn't the session's live one (plan §3.0
    /// row e): it ended, or the ID connected again. Not closed.
    case connectionNotLive
    /// The session has a join in flight (#1097). Not closed: the join answers for it.
    case joinInFlight
    /// The session ended first (a teardown, its disconnect, its join's close), or the adapter's
    /// core did. Not closed by the registration.
    case ended
    /// The registration's `deadline` passed while it still waited for its place in the
    /// membership order (#1291). It did nothing; the session isn't closed.
    case timedOut
}
