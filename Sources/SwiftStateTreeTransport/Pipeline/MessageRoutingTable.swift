import Foundation
import SwiftStateTree

/// Pipeline component for routing decoded messages to appropriate handlers.
///
/// This component simplifies the large switch statement in `onMessage`, making it easier
/// to add new message types and maintain routing logic.
///
/// **Isolation**: `route` is a nonisolated `async` function, so a call from the adapter leaves the
/// adapter's executor (SE-0338) and each handler call hops back. Other adapter work can run in
/// between. The player-message branch (actions, action responses and client events) checks the sender against
/// `admitted`, which the adapter read before the call (#1039). The other branches don't: the
/// legacy `.join` reads the client and its auth by session ID after the hop, which #1040 lists.
struct MessageRoutingTable: Sendable {
    
    /// Route a decoded message to the appropriate handler.
    ///
    /// This method centralizes all message routing logic, replacing the large switch statement
    /// in TransportAdapter.onMessage.
    ///
    /// - Parameters:
    ///   - message: Decoded transport message
    ///   - sessionID: Session ID of the sender
    ///   - admitted: The sender (its membership stamp and client) when the adapter took the frame
    ///   - adapter: TransportAdapter instance to handle the message
    func route<State: StateNodeProtocol>(
        _ message: TransportMessage,
        from sessionID: SessionID,
        admittedAs admitted: InboundSender?,
        to adapter: TransportAdapter<State>
    ) async {
        switch message.kind {
        case .join:
            await adapter.handleJoinMessage(message, from: sessionID)
            
        case .joinResponse:
            await adapter.handleJoinResponse(from: sessionID)
            
        case .error:
            await adapter.handleErrorFromClient(from: sessionID)
            
        case .action, .actionResponse, .event:
            // These messages require player to be joined
            await adapter.handlePlayerMessage(message, from: sessionID, admittedAs: admitted)
        }
    }
}
