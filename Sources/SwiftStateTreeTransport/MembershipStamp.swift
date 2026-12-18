import Foundation
import SwiftStateTree
import SwiftStateTurns

/// Membership stamp for versioning (prevents stale operations after rejoin).
@PlainData
package struct MembershipStamp: Sendable, Equatable {
    package let playerID: PlayerID
    package let version: UInt64
}

/// The sender of an inbound frame as the adapter took it (#1039): its membership stamp, its
/// client and the keeper membership it was admitted under, read in one segment. The stamp is
/// the ticket a handler checks after an await; the client is the one the frame came from, used
/// instead of a later read, since a re-registration of the same membership keeps the stamp but
/// may replace the client. The sender ticket goes to the keeper with the input, whose intake
/// checks it against the player's entry then (#1055).
struct InboundSender: Sendable {
    let stamp: MembershipStamp
    let clientID: ClientID
    let ticket: SenderTicket
}
