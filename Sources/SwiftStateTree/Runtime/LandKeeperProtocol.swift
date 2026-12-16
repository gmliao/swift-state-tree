import Foundation

/// The land's endpoint surface. Its members stay async and Sendable, so an implementation other
/// than `LandKeeper` can conform.
///
/// It has no associated type: a holder needs no land type to use it (#1097 step 8). The state
/// is read as a `StateSnapshot` (`stateSnapshot()`).
public protocol LandKeeperProtocol: Actor {
    /// The state as any client sees it: its broadcast fields, with no per-player and no
    /// `serverOnly` field.
    ///
    /// - Throws: `SyncError` when a value can't be converted, and
    ///   `LandStateReadRefusal.duringStep` for a read made inside a turn's step. Only a caller on
    ///   the keeper's executor can make one, such as a transport's witness. That read is a
    ///   re-entry: it also fails the land (`LandFailure.Kind.keeperReentry`). It never answers
    ///   an empty snapshot instead. This holds for a live keeper only: a re-evaluation keeper
    ///   (a replay, which has no turn core) doesn't check, and a read during its step answers
    ///   the state as `currentState()` does.
    func stateSnapshot() async throws -> StateSnapshot

    /// Handles a player joining the Land with session-based validation.
    ///
    /// - Parameters:
    ///   - session: The player session information.
    ///   - clientID: The client instance identifier.
    ///   - sessionID: The session/connection identifier.
    ///   - services: Services to inject into the LandContext.
    /// - Returns: JoinDecision indicating if the join was allowed or denied.
    /// - Throws: Errors from the CanJoin handler if join validation fails.
    func join(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices
    ) async throws -> JoinDecision
    
    /// Handles a player/client leaving the Land.
    ///
    /// - Parameters:
    ///   - playerID: The player's unique identifier.
    ///   - clientID: The client instance identifier.
    /// - Throws: Errors from the OnLeave handler (e.g., resolver failures)
    func leave(playerID: PlayerID, clientID: ClientID) async throws
    
    /// Handles an action from a player.
    ///
    /// - Parameters:
    ///   - action: The action payload (type-erased as AnyCodable).
    ///   - playerID: The player sending the action.
    ///   - clientID: The client instance.
    ///   - sessionID: The session identifier.
    /// - Returns: The action result (type-erased as AnyCodable).
    /// - Throws: `LandError.actionNotRegistered` if no handler is found.
    /// - Note: A direct call is unfenced: a player with no keeper entry is applied, as are the
    ///   system player and client (#92, #1055). A host's serving path goes through the transport
    ///   adapter instead, which admits the sender and fences its input with the entry's
    ///   generation (`.entry`), so the keeper refuses it once that membership ended.
    func handleActionEnvelope(
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID
    ) async throws -> AnyCodable
    
    /// Handles a client event from a player.
    ///
    /// - Parameters:
    ///   - event: The client event (type-erased).
    ///   - playerID: The player sending the event.
    ///   - clientID: The client instance.
    ///   - sessionID: The session identifier.
    /// - Throws: Errors thrown by the event handler (client events take no resolvers)
    /// - Note: A direct call is unfenced: a player with no keeper entry is applied, as are the
    ///   system player and client (#92, #1055). A host's serving path goes through the transport
    ///   adapter instead, which admits the sender and fences its input with the entry's
    ///   generation (`.entry`), so the keeper refuses it once that membership ended.
    func handleClientEvent(
        _ event: AnyClientEvent,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID
    ) async throws
}


/// Why `LandKeeperProtocol.stateSnapshot()` refused a read.
public enum LandStateReadRefusal: Error, Sendable, Equatable {
    /// The read was made inside a turn's step, where the state isn't settled.
    case duringStep
}
