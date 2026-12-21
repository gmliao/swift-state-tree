import Foundation
import SwiftStateTurns

// MARK: - Identity Types

/// Client identifier (device level)
///
/// Used to identify a client instance across multiple tabs/devices.
/// Provided by the application layer.
@PlainData
public struct ClientID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public var description: String { rawValue }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// Encoded as its string (#154), the shape `SnapshotValue` gives state.
    public init(from decoder: Decoder) throws {
        self.rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Ordered by `rawValue` (#546 B3-1c PR 1): the order every deterministic loop over these IDs
/// already used (`.sorted { $0.rawValue < $1.rawValue }`), so a sorted map keyed by the ID
/// (`SortedMap`) iterates in it.
extension ClientID: Comparable {
    public static func < (lhs: ClientID, rhs: ClientID) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension ClientID: CodingKeyRepresentable {
    /// A `[ClientID: X]` encodes as an object keyed by the string, not as a key/value array (#154).
    public var codingKey: any CodingKey { IdentifierCodingKey(rawValue) }

    public init?<Key: CodingKey>(codingKey: Key) {
        self.init(codingKey.stringValue)
    }
}

/// Session identifier (connection level)
///
/// Identifies one connection, and must not be reused (#552): a result keyed by a reused ID could
/// be taken for the new connection's. Transports get each connection's ID from `mint()`; decoding
/// (replay rebuilds recorded IDs) and `LandContext.systemSessionID` are the other sources. The
/// type steers new connections to `mint()` but can't rule reuse out: the public `Decodable` and
/// `CodingKeyRepresentable` inits still build an ID from any string.
@PlainData
public struct SessionID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public var description: String { rawValue }

    /// A fresh ID for a new connection: a random UUID, so no two connections share one.
    public static func mint() -> SessionID {
        SessionID(UUID().uuidString)
    }

    /// An ID from a known string: the framework's own (`systemSessionID`, recorded IDs in
    /// replay) and this package's tests and benchmarks. Package-only, so app code building a
    /// session's ID reaches for `mint()`.
    package init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// A fixed ID, for tests and benchmarks outside this package that need a stable one
    /// (`@_spi(Testing) import SwiftStateTree`). A server must use `mint()`.
    @_spi(Testing) public init(fixed rawValue: String) {
        self.rawValue = rawValue
    }

    /// Encoded as its string (#154), the shape `SnapshotValue` gives state.
    public init(from decoder: Decoder) throws {
        self.rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Ordered by `rawValue` (#546 B3-1c PR 1): the order every deterministic loop over these IDs
/// already used (`.sorted { $0.rawValue < $1.rawValue }`), so a sorted map keyed by the ID
/// (`SortedMap`) iterates in it.
extension SessionID: Comparable {
    public static func < (lhs: SessionID, rhs: SessionID) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension SessionID: CodingKeyRepresentable {
    /// A `[SessionID: X]` encodes as an object keyed by the string, not as a key/value array (#154).
    public var codingKey: any CodingKey { IdentifierCodingKey(rawValue) }

    public init?<Key: CodingKey>(codingKey: Key) {
        self.init(codingKey.stringValue)
    }
}

// MARK: - Event Target

/// Event delivery target for sending events to specific recipients
@PlainData
public enum EventTarget: Sendable {
    /// Send to all players in the land
    case all
    /// Send to all connections for a specific playerID (all devices/tabs)
    case player(PlayerID)
    /// Send to a specific clientID (all tabs on a single device)
    case client(ClientID)
    /// Send to a specific sessionID (single connection)
    case session(SessionID)
    /// Send to multiple players
    case players([PlayerID])
}

// MARK: - Land Services

/// Service abstraction structure (does not depend on HTTP)
///
/// Services are injected at the Transport layer and accessed through LandContext.
/// This allows Land DSL to use services without knowing transport details.
///
/// Currently supports dynamic service registration via type-based lookup.
/// This is a temporary implementation and may be refined in the future.
/// Protocol for RNG services that provide a seed for deterministic replay.
/// Services implementing this protocol can have their seed extracted for recording.
public protocol RngSeedProvider: Sendable {
    var seed: UInt64 { get }
}

public struct LandServices: Sendable {
    /// A registered service, and whether its registered type makes it sink-only (#1018).
    private struct Entry: Sendable {
        let value: any Sendable
        /// The registered type is a `LandSinkService` and not a `PureLandService`.
        let sinkOnly: Bool
    }

    private var services: [ObjectIdentifier: Entry] = [:]
    
    public init() {}
    
    /// Register a service instance with a specific type identifier
    public mutating func register<Service: Sendable>(_ service: Service, as type: Service.Type) {
        let sinkOnly = type is any LandSinkService.Type && !(type is any PureLandService.Type)
        services[ObjectIdentifier(type)] = Entry(value: service, sinkOnly: sinkOnly)
    }
    
    /// Retrieve a service by its type
    public func get<Service: Sendable>(_ type: Service.Type) -> Service? {
        return services[ObjectIdentifier(type)]?.value as? Service
    }
    
    /// Extract RNG seed from any service implementing RngSeedProvider.
    /// Returns the first RNG seed found, or nil if no RNG service is registered.
    public func extractRngSeed() -> UInt64? {
        for entry in services.values {
            if let rngProvider = entry.value as? RngSeedProvider {
                return rngProvider.seed
            }
        }
        return nil
    }

    /// Merge another LandServices into this instance.
    public mutating func merge(_ other: LandServices) {
        services.merge(other.services) { _, new in new }
    }

    /// A copy without the service registered under `type`'s key. Only that concrete key: a
    /// service registered under another type (a protocol, say) stays.
    func removing<Service: Sendable>(_ type: Service.Type) -> LandServices {
        var copy = self
        copy.services.removeValue(forKey: ObjectIdentifier(type))
        return copy
    }

    /// A copy without the sink-only services: a replaying keeper's contexts, so a sink's call
    /// isn't repeated on replay (#855). A service is sink-only when its registered type is a
    /// `LandSinkService` and not a `PureLandService`, or when its stored value is (#1018). The
    /// registered type is what a handler fetches by, so a pure subclass registered under a sink
    /// class goes; the value catches a sink registered under a type with no marker, such as
    /// `any LandSinkService`. A service with both markers stays: `validate` can read it as pure,
    /// and the same read must give the same answer live and replayed.
    func removingSinks() -> LandServices {
        var copy = self
        copy.services = copy.services.filter { _, entry in
            let valueSinkOnly = entry.value is any LandSinkService && !(entry.value is any PureLandService)
            return !(entry.sinkOnly || valueSinkOnly)
        }
        return copy
    }

    /// Return a new LandServices by merging another instance.
    public func merging(_ other: LandServices) -> LandServices {
        var combined = self
        combined.merge(other)
        return combined
    }
}
