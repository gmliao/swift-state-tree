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
