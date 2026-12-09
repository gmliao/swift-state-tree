// Sources/SwiftStateTreeTransport/AdapterTicketKeys.swift
//
// The key types of `TransportAdapter`'s generation tables. One key type per lifetime (#1177):
// a `Ticket` is typed by its key, so two tables keyed by the same type would accept each
// other's tickets. A session has two lifetimes here, its admission and its action responses,
// and each has a key of its own; the freeze has `DebugFreezeKey`.

import SwiftStateTree

/// The key of a session's admission generations (`TransportAdapter.sessionTickets`).
@PlainData
package struct SessionLifeKey: Hashable, Sendable, CustomStringConvertible {
    package let sessionID: SessionID

    package init(_ sessionID: SessionID) {
        self.sessionID = sessionID
    }

    /// The session's ID alone, so a ticket prints as it did under a bare `SessionID` key.
    package var description: String { sessionID.description }
}

/// The key of a session's action-response generations (`TransportAdapter.actionResponseTickets`).
@PlainData
package struct ActionResponseKey: Hashable, Sendable, CustomStringConvertible {
    package let sessionID: SessionID

    package init(_ sessionID: SessionID) {
        self.sessionID = sessionID
    }

    /// The session's ID alone, so a ticket prints as it did under a bare `SessionID` key.
    package var description: String { sessionID.description }
}

/// The key of a connection's connect in the router (`LandRouter.connectTickets`, #1215): the
/// connect's write after its await lands only while that connection is the session's.
@PlainData
package struct RouterConnectKey: Hashable, Sendable, CustomStringConvertible {
    package let sessionID: SessionID

    package init(_ sessionID: SessionID) {
        self.sessionID = sessionID
    }

    package var description: String { sessionID.description }
}

/// A session's admission ticket.
package typealias SessionTicket = Ticket<SessionLifeKey>
/// A session's action-response ticket.
package typealias ActionResponseTicket = Ticket<ActionResponseKey>
