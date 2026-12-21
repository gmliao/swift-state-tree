import Foundation
import SwiftStateTree
import SwiftStateTreeMessagePack
import Logging

/// Pipeline component for sending server events.
///
/// This component centralizes event sending logic, supporting two strategies:
/// - **Queue mode** (opcode 107 with MessagePack messages): Events are queued and merged with next state update (no await)
/// - **Immediate mode**: Events are encoded and sent immediately (async). Without opcode 107, and in a
///   hybrid configuration (opcode 107 with `json` or `opcodeJsonArray` messages), where the adapter
///   sends every event this way, decided at init (#521 D10).
///
/// **Performance**: This is a value type (struct) with zero allocation overhead.
/// Queue operations are synchronous (no actor hopping). Immediate sends are async.
struct EventSendingPipeline: Sendable {
    let messageEncoder: any TransportMessageEncoder
    let codec: any TransportCodec
    let landID: String
    let logger: Logger
    /// Counts the events' own frame encodes (tests only, #521 D10); nil in production.
    var encodeCounts: EventEncodeCountsForTesting? = nil
    
    /// Send decision result.
    enum SendDecision {
        /// Event was queued for later delivery (no await occurred).
        case queued
        
        /// The adapter resolves the target into sessions and enqueues the frames for delivery.
        case immediate(data: Data, target: OutboundTarget, description: String)
    }
    
    /// Queue event for merged sending (synchronous, no await).
    ///
    /// This path is used when opcode 107 is enabled. Events are queued and will be
    /// merged with the next state update, avoiding separate frame sends.
    ///
    /// - Parameters:
    ///   - eventBody: Pre-encoded event body (MessagePackValue)
    ///   - target: Event target
    ///   - pendingEventManager: Manager to queue the event
    ///   - membershipCoordinator: Coordinator to get membership stamps
    /// Returns whether anything was queued: nothing is for `.players([])` or a client without a
    /// session (no recipient).
    @discardableResult
    func queueForMergedSend(
        eventBody: MessagePackValue,
        target: SwiftStateTree.EventTarget,
        pendingEventManager: inout PendingEventManager,
        membershipCoordinator: borrowing AdapterSessions,
        digest: CanonicalSyncEvent? = nil
    ) -> Bool {
        switch target {
        case .all:
            pendingEventManager.queueBroadcast(body: eventBody, digest: digest)
            return true

        case .players(let playerIDs):
            for playerID in playerIDs {
                let stamp = membershipCoordinator.currentMembershipStamp(for: playerID)
                pendingEventManager.queueTargeted(target: .player(playerID), body: eventBody, stamp: stamp, digest: digest)
            }
            return !playerIDs.isEmpty

        case .client(let clientID):
            if let sessionID = membershipCoordinator.sessionID(for: clientID) {
                let stamp = membershipCoordinator.currentMembershipStamp(for: sessionID)
                pendingEventManager.queueTargeted(target: .session(sessionID), body: eventBody, stamp: stamp, digest: digest)
                return true
            } else {
                logger.warning("No session found for client: \(clientID.rawValue)")
                return false
            }

        default:
            let stamp = membershipCoordinator.currentMembershipStamp(for: target)
            pendingEventManager.queueTargeted(target: target, body: eventBody, stamp: stamp, digest: digest)
            return true
        }
    }
    
    /// Prepare event for immediate sending (encodes and validates).
    ///
    /// This path is used when opcode 107 is disabled, and for every event in a hybrid configuration
    /// (#521 D10). It is not a fallback for a merged body that didn't encode: that event is lost.
    /// Returns send decision with encoded data ready for transport.
    ///
    /// - Parameters:
    ///   - event: Server event to send
    ///   - target: Event target
    ///   - membershipCoordinator: Coordinator to validate membership
    /// - Returns: Send decision (nil if target is invalid)
    func prepareImmediateSend(
        event: AnyServerEvent,
        target: SwiftStateTree.EventTarget,
        membershipCoordinator: borrowing AdapterSessions
    ) throws -> SendDecision? {
        let transportMsg = TransportMessage.event(event: .fromServer(event: event))
        encodeCounts?.countOwnFrame()
        let data = try messageEncoder.encode(transportMsg)
        
        // Convert SwiftStateTree.EventTarget to OutboundTarget
        let transportTarget: OutboundTarget
        let targetDescription: String
        
        switch target {
        case .all:
            transportTarget = .broadcast
            targetDescription = "broadcast(all)"
            
        case .player(let playerID):
            guard let stamp = membershipCoordinator.currentMembershipStamp(for: playerID),
                  membershipCoordinator.isPlayerCurrent(playerID, expected: stamp.version) else {
                return nil
            }
            transportTarget = .player(playerID)
            targetDescription = "player(\(playerID.rawValue))"
            
        case .client(let clientID):
            guard let sessionID = membershipCoordinator.sessionID(for: clientID) else {
                logger.warning("No session found for client: \(clientID.rawValue)")
                return nil
            }
            guard let stamp = membershipCoordinator.currentMembershipStamp(for: sessionID),
                  membershipCoordinator.isSessionCurrent(sessionID, expected: stamp.version) else {
                return nil
            }
            transportTarget = .session(sessionID)
            targetDescription = "client(\(clientID.rawValue)) -> session(\(sessionID.rawValue))"
            
        case .session(let sessionID):
            guard let stamp = membershipCoordinator.currentMembershipStamp(for: sessionID),
                  membershipCoordinator.isSessionCurrent(sessionID, expected: stamp.version) else {
                return nil
            }
            transportTarget = .session(sessionID)
            targetDescription = "session(\(sessionID.rawValue))"
            
        case .players(let playerIDs):
            // Special case: send to multiple players individually
            // This is handled separately in the caller
            transportTarget = .broadcast
            targetDescription = "players(\(playerIDs.count))"
        }
        
        return .immediate(data: data, target: transportTarget, description: targetDescription)
    }
}

/// The event encodes an adapter made (tests only, #521 D10): merged bodies
/// (`EncodingPipeline.encodeServerEventBody`) and events' own frames
/// (`EventSendingPipeline.prepareImmediateSend`). Counted before the encode, so one that throws
/// counts too.
package final class EventEncodeCountsForTesting: @unchecked Sendable {
    private let lock = NSLock()
    private var body = 0
    private var ownFrame = 0

    package init() {}

    func countBody() { lock.withLock { body += 1 } }
    func countOwnFrame() { lock.withLock { ownFrame += 1 } }

    /// (merged bodies, own frames) so far.
    package var counts: (body: Int, ownFrame: Int) { lock.withLock { (body, ownFrame) } }
}
