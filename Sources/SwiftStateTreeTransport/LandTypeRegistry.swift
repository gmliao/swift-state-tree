import Foundation
import SwiftStateTree

/// Registry for land types.
///
/// Maps each landType to:
/// - LandDefinition factory (how to create the land)
/// - Initial state factory (how to create initial state)
///
/// Each land type can have its own independent configuration, allowing different
/// behaviors for different types of lands.
public struct LandTypeRegistry<State: StateNodeProtocol>: Sendable {
    /// Factory: (landType, landID) -> LandDefinition
    /// The LandDefinition.id must match the landType.
    public let landFactory: @Sendable (String, LandID) -> LandDefinition<State>

    /// Factory: (landType, landID) -> State
    public let initialStateFactory: @Sendable (String, LandID) -> State

    /// Suffix appended to base land type to form the replay land type (e.g. "-replay").
    public let replayLandSuffix: String

    /// Initialize a LandTypeRegistry.
    ///
    /// - Parameters:
    ///   - landFactory: Factory function that creates a LandDefinition for a given landType and landID.
    ///     The returned LandDefinition.id must match the landType parameter.
    ///   - initialStateFactory: Factory function that creates initial state for a given landType and landID.
    ///   - replayLandSuffix: Suffix used to identify replay land types (default: "-replay").
    /// - Throws: `LandRegistrationError` whose `sync` names `State`'s synced-state problems: a
    ///   class in a synced field (#464), a per-player field under a broadcast field (#179), an
    ///   unsupported key type or a type that holds any value (#535). Its `landType` is `State`'s
    ///   name: a registry serves every land type of that state.
    public init(
        landFactory: @escaping @Sendable (String, LandID) -> LandDefinition<State>,
        initialStateFactory: @escaping @Sendable (String, LandID) -> State,
        replayLandSuffix: String = "-replay"
    ) throws {
        try SyncRegistration.validate(State.self, landType: String(describing: State.self))
        self.landFactory = landFactory
        self.initialStateFactory = initialStateFactory
        self.replayLandSuffix = replayLandSuffix
    }
    
    /// The definition for `landType`, or `nil` when this registry doesn't serve it: the
    /// factory's definition has another ID, and `landType` isn't that ID's replay alias
    /// (`"{definition.id}{replayLandSuffix}"`). Unlike `getLandDefinition`, it doesn't trap: the
    /// router asks it with the land type a client's join frame names (#1490).
    package func definition(servedFor landType: String, landID: LandID) -> LandDefinition<State>? {
        let definition = landFactory(landType, landID)
        guard definition.id == landType || landType == "\(definition.id)\(replayLandSuffix)" else { return nil }
        return definition
    }

    /// Get LandDefinition for a land type.
    ///
    /// - Parameters:
    ///   - landType: The land type identifier (should match LandDefinition.id).
    ///   - landID: The unique identifier for the specific land instance.
    /// - Returns: The LandDefinition for this land type.
    /// - Precondition: The returned LandDefinition.id must match landType, or landType must be
    ///   `"{definition.id}{replayLandSuffix}"` (the replay land alias; the suffix defaults to
    ///   `"-replay"`).
    public func getLandDefinition(landType: String, landID: LandID) -> LandDefinition<State> {
        let definition = landFactory(landType, landID)
        // Ensure consistency: definition.id should match landType, or landType is replay alias
        let isReplayAlias = landType == "\(definition.id)\(replayLandSuffix)"
        assert(
            definition.id == landType || isReplayAlias,
            "LandDefinition.id (\(definition.id)) must match landType (\(landType))"
        )
        return definition
    }
}

