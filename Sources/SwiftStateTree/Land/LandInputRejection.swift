// Sources/SwiftStateTree/Land/LandInputRejection.swift

/// Why a keeper rejected a player's input (an action or a client event) at intake. Separate
/// from `LandError`, which is about the Land definition.
///
/// The transport adapter treats this type as an expected refusal when it reaches the action
/// reply or the client-event catch: a debug log and no error count, whoever threw it. A land's
/// `validate` can throw it too (the keeper still logs a `validate` refusal itself, at error); a
/// land's own failures that should count as transport errors use another type.
public enum LandInputRejection: Error, Sendable, Equatable {
    /// The input's sender is no longer the player's membership: a newer join of the same player
    /// replaced its session (one session per player, newest wins), or the membership the
    /// transport admitted the sender under ended before the keeper took the input in (the
    /// player left, or left and joined again; #1055). The keeper's log tells the cases apart
    /// (`reason`).
    case senderSuperseded
    /// The land is being destroyed: from the moment its drain starts, no input is accepted,
    /// and inputs still pending are dropped (their callers get this).
    case landClosed
}
