import Foundation

/// Why `LandKeeper.attachTransport(_:)` refused a transport (#1522). A keeper's transport is
/// attached once, for the keeper's life: a refused attach changes nothing, and the port isn't
/// asked anything.
public enum TransportAttachRefusal: Error, Sendable, Equatable {
    /// The keeper already has its transport (attached here, or at init).
    case alreadyAttached
    /// The land failed, began to drain, or was destroyed.
    case landEnded
}

/// The token a keeper hands its transport at the attach (#1522 §3.4,
/// `LandKeeperTransport.keeperAttached(_:)`), presented with each sync request. A request is
/// accepted while its attachment is the keeper's current one; a detach retires it. Only a keeper
/// makes one: it has no public initializer.
public struct KeeperAttachment: Sendable, Equatable {
    /// The keeper's sync binding generation at the attach.
    package let ticket: SyncTurnTicket

    package init(ticket: SyncTurnTicket) { self.ticket = ticket }
}
