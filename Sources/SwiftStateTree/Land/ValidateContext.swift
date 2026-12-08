import Foundation
import Logging

// MARK: - Validate context (#586)

/// What a handler's `prepare` and `validate` stages can see: the input's identity and tick, and
/// the read-only services (#586). Resolver outputs come as `validate`'s typed parameter (#769).
///
/// `validate` decides whether the input may happen and returns the plan `apply` acts on. It can't
/// write the state (it gets it as a constant), emit events, submit server inputs, draw random
/// numbers or request a sync: none of those are on this type.
public struct ValidateContext: Sendable {
    private let base: LandContext

    package init(_ base: LandContext) {
        self.base = base
    }

    /// The land instance's identifier.
    public var landID: String { base.landID }
    /// The player whose input this is (`LandContext.systemPlayerID` for a server input).
    public var playerID: PlayerID { base.playerID }
    /// The client the input came from.
    public var clientID: ClientID { base.clientID }
    /// The session the input came from.
    public var sessionID: SessionID { base.sessionID }
    /// The device identifier the session joined with, if any.
    public var deviceID: String? { base.deviceID }
    /// Whether the player joined as a guest.
    public var isGuest: Bool { base.isGuest }
    /// The metadata the session joined with.
    public var metadata: [String: String] { base.metadata }
    /// The last committed tick, as on `LandContext.tickId`.
    public var tickId: Int64? { base.tickId }
    /// The player's slot, as on `LandContext.playerSlot`.
    public var playerSlot: Int32? { base.playerSlot }
    /// The land's logger. A log line from `validate` is a side effect replay repeats.
    public var logger: Logger { base.logger }
    /// The land's services, restricted to `PureLandService` types: `validate` decides whether an
    /// input may happen, so it reads and never writes.
    public var services: PureLandServices { PureLandServices(base.allServices) }
}
