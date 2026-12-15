import Foundation

// MARK: - Join Decision

/// Decision returned by the CanJoin handler.
///
/// The CanJoin handler validates whether a player should be allowed to join the Land.
/// It allows or denies the join; an allowed join joins as the player the session requested
/// (`PlayerSession.playerID`). CanJoin doesn't choose another player (#1309).
public enum JoinDecision: Sendable, Equatable {
    /// Allow the session's player to join.
    case allow
    /// Deny the join request with an optional reason.
    case deny(reason: String?)
}

// MARK: - Player Session

/// Session information for join requests.
///
/// Contains metadata about the joining player that can be used in the CanJoin handler
/// to make validation decisions (e.g., checking user level, team status, etc.).
public struct PlayerSession: Sendable {
    /// The player's unique identifier (typically derived from account/user ID).
    /// The player the join joins as (`PlayerID(playerID)`): CanJoin allows or denies it (#1309).
    public let playerID: String
    /// Optional device identifier.
    public let deviceID: String?
    /// Whether this is a guest session (not authenticated via JWT).
    public let isGuest: Bool
    /// Additional metadata that can be used for validation.
    public let metadata: [String: String]
    /// Whether the session's `playerID` is the player's, by an identity the host verified (a
    /// validated token) or because server code names the player (#1097 step 6). Only a verified
    /// session takes over a player's live entry, unless the land opts in with
    /// `AccessControlConfig.unverifiedTakeover`. A guest session the transport builds is never
    /// verified.
    public let isVerified: Bool

    public init(
        playerID: String,
        deviceID: String? = nil,
        isGuest: Bool = false,
        metadata: [String: String] = [:],
        isVerified: Bool = false
    ) {
        self.playerID = playerID
        self.deviceID = deviceID
        self.isGuest = isGuest
        self.isVerified = isVerified
        // Automatically add isGuest flag to metadata when isGuest is true
        var finalMetadata = metadata
        if isGuest {
            finalMetadata["isGuest"] = "true"
        }
        self.metadata = finalMetadata
    }
}

// MARK: - Join Errors

/// Errors a join can fail with: thrown by the CanJoin handler to refuse it (`roomIsFull`,
/// `levelTooLow`, `banned`, `custom`), or by the keeper (`landShuttingDown`, `alreadyJoined`,
/// `superseded`).
@PlainData
public enum JoinError: Error, Sendable, Equatable {
    /// The room has reached its maximum player capacity.
    case roomIsFull
    /// The player's level is below the required minimum.
    case levelTooLow(required: Int)
    /// The player is banned from this Land.
    case banned
    /// A custom error with a specific message.
    case custom(String)
    /// The Land is shutting down (it became empty and is being destroyed). Retry the join:
    /// `LandManager.getOrCreateLand` creates a fresh instance for the same ID.
    case landShuttingDown
    /// Another session holds the player (#1097 step 6): a join whose session isn't verified
    /// (`PlayerSession.isVerified`), on a land without `AccessControlConfig.unverifiedTakeover`,
    /// for a player who has an entry or an active join attempt. Checked at the join's intake and
    /// again at CanJoin's decision, after its resolvers. Nothing was displaced. On the
    /// wire the session gets `JOIN_ALREADY_JOINED`.
    case alreadyJoined
    /// A newer join of the same player took the player first (#860). Two stages refuse a join
    /// this way:
    /// - **Its OnJoin was pending:** the join's entry was replaced by a newer join, or removed
    ///   by a leave, before its OnJoin input was appended. Its OnJoin input and the OnLeave of
    ///   the leave that removed the entry are both dropped. Its OnJoin resolvers ran, so
    ///   whatever they did outside the land is not undone.
    /// - **At its kick:** the join kicked the player's old session, and a later join of the
    ///   player arrived while the kick's leave ran (the fence, #940). The join inserted nothing
    ///   and ran no OnJoin resolver. The later join keeps the player; if that join fails or is
    ///   cancelled afterwards, the player is left with no entry, since this join already has its
    ///   answer.
    ///
    /// Through the router, the session gets `JOIN_DENIED` as its last frame, then the 4017
    /// `superseded` close.
    case superseded
}
