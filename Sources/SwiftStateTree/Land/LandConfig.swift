import Foundation

// MARK: - Aggregated Land Configuration

/// Flattened configuration that the runtime consumes after the DSL is processed.
public struct LandConfig: Sendable {
    /// Whether the land can be discovered/joined publicly.
    public var allowPublic: Bool
    /// Maximum number of players (nil = unlimited, runtime may still enforce transport caps).
    public var maxPlayers: Int?
    /// Allowed client events enforced at the transport layer.
    public var allowedClientEvents: Set<AllowedEventIdentifier>
    /// Tick interval requested by Lifetime block.
    public var tickInterval: Duration?
    /// Destroy land when empty for the specified duration.
    public var destroyWhenEmptyAfter: Duration?
    /// Persist snapshot interval.
    public var persistInterval: Duration?
    /// Whether an unverified session may take over a player's live entry by name
    /// (`AccessControlConfig.unverifiedTakeover`, #1097 step 6).
    public var unverifiedTakeover: Bool

    public init(
        allowPublic: Bool = true,
        maxPlayers: Int? = nil,
        allowedClientEvents: Set<AllowedEventIdentifier> = [],
        tickInterval: Duration? = nil,
        destroyWhenEmptyAfter: Duration? = nil,
        persistInterval: Duration? = nil,
        unverifiedTakeover: Bool = false
    ) {
        self.unverifiedTakeover = unverifiedTakeover
        self.allowPublic = allowPublic
        self.maxPlayers = maxPlayers
        self.allowedClientEvents = allowedClientEvents
        self.tickInterval = tickInterval
        self.destroyWhenEmptyAfter = destroyWhenEmptyAfter
        self.persistInterval = persistInterval
    }
}

// MARK: - Access Control Configuration

/// Configuration for the `AccessControl { ... }` block.
public struct AccessControlConfig: Sendable {
    /// Maximum number of players allowed.
    public var maxPlayers: Int?
    /// Whether the land is public.
    public var allowPublic: Bool
    /// Whether a join whose session isn't verified (`PlayerSession.isVerified`) may take over a
    /// player's live entry by naming the player (#1097 step 6). Off by default: such a join is
    /// refused with `JoinError.alreadyJoined`, and so is an unverified join for a player
    /// while a join for that player has passed CanJoin and is still on its way in. A land whose clients are
    /// trusted (behind an authenticating gateway, a demo, a test) turns it on: a join by name
    /// takes over, and the newest join wins.
    public var unverifiedTakeover: Bool

    public init(
        maxPlayers: Int? = nil,
        allowPublic: Bool = true,
        unverifiedTakeover: Bool = false
    ) {
        self.maxPlayers = maxPlayers
        self.allowPublic = allowPublic
        self.unverifiedTakeover = unverifiedTakeover
    }
}

// MARK: - Allowed Event Identifier

public struct AllowedEventIdentifier: Hashable, @unchecked Sendable {
    let storage: AnyHashable

    public init<H: Hashable & Sendable>(_ value: H) {
        self.storage = AnyHashable(value)
    }

    init(anyHashable: AnyHashable) {
        self.storage = anyHashable
    }
}

