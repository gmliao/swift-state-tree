import Foundation
import SwiftStateTree

/// A router's attempt whose `admitJoin` hadn't returned when the router removed its session (#546
/// cut 1, O3). `end` has the start's key once the admission arrived.
package struct EndedAdmission: Sendable {
    let attempt: UInt64
    let end: JoinAttemptEnd
}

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
    /// `endedAdmission`: the router's attempt whose `admitJoin` hadn't returned when the router
    /// removed the session; read on a mail-mode land only (#546 cut 1, O3).
    func onDisconnect(sessionID: SessionID, clientID: ClientID, generation: UInt64?, endedAdmission: EndedAdmission? = nil) async {
        await _onDisconnectImpl(sessionID: sessionID, clientID: clientID, generation: generation, endedAdmission: endedAdmission)
    }

    /// `onDisconnect`, telling whether its leave ran to its result: false when the land's
    /// permanent end cut it (`.ended`, #546 B3-1c PR 4 plan D6). A shutdown counts the others.
    package func disconnectRanToResult(sessionID: SessionID, clientID: ClientID, endedAdmission: EndedAdmission? = nil) async -> Bool {
        await _onDisconnectImpl(sessionID: sessionID, clientID: clientID, endedAdmission: endedAdmission)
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
