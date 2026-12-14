import Foundation
import Synchronization

/// Why `LandKeeper.attachTransport(_:)` refused a transport (#1522). A keeper's transport is
/// attached once, for the keeper's life. `.alreadyAttached`, and `.landEnded` for a land that
/// ended before the attach, change nothing and ask the port nothing. An attach whose own port
/// call re-entered the keeper is answered `.landEnded` too, but that call ended the land in the
/// attach's step (and a `keeperAttached` callback has already been handed its attachment,
/// which the failed land refuses).
public enum TransportAttachRefusal: Error, Sendable, Equatable {
    /// The keeper already has its transport (attached here, or at init).
    case alreadyAttached
    /// The land failed, began to drain, or was destroyed.
    case landEnded
}

/// The token a keeper hands its transport at the attach (#1522 §3.4,
/// `KeeperAttachedPort.keeperAttached(_:)`), presented with each sync request. A request is
/// accepted while its attachment is the keeper's current one; a detach retires it. Package:
/// the one production holder is `TransportAdapter` (Codex S4 on #1556).
package struct KeeperAttachment: Sendable, Equatable {
    /// The keeper's sync binding generation at the attach.
    package let ticket: SyncTurnTicket
    /// The issuing keeper's provenance (Codex M1 on #1556): two keepers' generation tables
    /// issue equal tickets, so the ticket alone doesn't say whose attachment it is. Compared
    /// with the ticket, as the whole token.
    package let provenance: UInt64

    package init(ticket: SyncTurnTicket, provenance: UInt64) {
        self.ticket = ticket
        self.provenance = provenance
    }

    private static let provenances = Mutex<UInt64>(0)

    /// A provenance no other keeper in the process holds: one per keeper model (a core twin
    /// takes its own).
    package static func issueProvenance() -> UInt64 {
        provenances.withLock { next in
            // Checked: a provenance is never reused (Codex on #1556).
            next += 1
            return next
        }
    }
}

/// A transport that makes sync requests to its keeper (#1522 §3.4): the attach hands it its
/// attachment, which it presents with each request. A transport that makes none (a test sink)
/// needn't adopt it. Package, not a public requirement (Codex S4 on #1556): the one adopter in
/// production is `TransportAdapter`.
package protocol KeeperAttachedPort: LandKeeperTransport {
    /// Called once, synchronously, from inside the attach's step, after the witness; a call back
    /// into the keeper from it is refused and ends the land. A detach retires the attachment.
    func keeperAttached(_ attachment: KeeperAttachment)
}
