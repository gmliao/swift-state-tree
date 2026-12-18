import SwiftStateTurns

/// The membership a client input's sender was admitted under, carried from the transport's
/// check to the keeper's intake (#1055).
///
/// The transport checks a frame's sender before it submits the frame, and the keeper's intake
/// runs later: a leave, or a leave and a join under the same IDs, can land in between. The
/// intake compares the ticket with the player's current entry, the way a fencing token is
/// checked against the current epoch (Kleppmann 2016, "How to do distributed locking"), so
/// the input of a membership that ended is refused instead of applied as a non-member or as
/// the new membership.
@PlainData
package enum SenderTicket: Sendable, Hashable, CustomStringConvertible {
    /// The keeper entry generation the sender was admitted under (`KeeperPlayerEntry.generation`,
    /// minted at the join's insert and published with the transport's admission).
    case entry(Epoch)
    /// No admitted entry: a direct caller of the keeper (the public entries, replays, tests), or
    /// a session the transport registered while the keeper had no entry for its player. Today's
    /// rule applies: a player with no entry passes, as do the system player and client.
    case unfenced

    package var description: String {
        switch self {
        case .entry(let generation): return "entry(\(generation))"
        case .unfenced: return "unfenced"
        }
    }
}
