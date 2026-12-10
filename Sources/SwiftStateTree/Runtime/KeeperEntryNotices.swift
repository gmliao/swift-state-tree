import Foundation
import Synchronization
import SwiftStateTurns

/// A keeper's notice of a change to its player entries (#546, plan §3.0 row c), posted in the
/// step that made it.
package enum KeeperEntryNotice: Sendable, Equatable {
    /// `player`'s entry of this generation was inserted (any join: the transport's or a host's).
    case inserted(PlayerID, Epoch)
    /// `player`'s entry of this generation was removed (a leave, a takeover's kick, a rolled-back
    /// join).
    case removed(PlayerID, Epoch)
    /// Every entry was cleared (the land's shutdown or failure); every generation issued so far
    /// is at most `through`.
    case cleared(through: Epoch)
}

/// Where a keeper's entry notices go (#546 row c; Review on #1269): one adapter's mailbox,
/// installed on the keeper by that adapter at its init (`AdapterKeeperPort.installEntryNoticeSink`),
/// independent of which transport is attached. A post doesn't await, call the keeper, or enter
/// the adapter's isolation.
///
/// Fails closed: a notice it couldn't deliver (no deliver set yet, a full mailbox), or a keeper
/// that refused its install, sets `hasFailed` for good, and the adapter's fence then refuses
/// every binding it would have checked against the notices.
package final class KeeperEntryNoticeSink: Sendable {
    private let state = Mutex<(deliver: (@Sendable (KeeperEntryNotice) -> Bool)?, failed: Bool)>((nil, false))

    package init() {}

    /// Sets where notices go, once; a later call is ignored.
    package func setDeliver(_ deliver: @escaping @Sendable (KeeperEntryNotice) -> Bool) {
        state.withLock { if $0.deliver == nil { $0.deliver = deliver } }
    }

    /// Delivers `notice`; a refusal fails the sink closed.
    package func post(_ notice: KeeperEntryNotice) {
        let deliver = state.withLock { $0.deliver }
        if deliver?(notice) != true { failClosed() }
    }

    package func failClosed() {
        state.withLock { $0.failed = true }
    }

    /// Whether a notice may have been lost: the fence must refuse.
    package var hasFailed: Bool { state.withLock { $0.failed } }
}

/// A keeper's slot for its entry notice sink (`KeeperBehavior.entryNotices`): one live sink per
/// keeper. A later adapter's install (a keeper rebound to a new adapter) takes the slot, and the
/// sink it replaces fails closed: that adapter no longer hears the keeper's notices, so its
/// fence must refuse. A keeper with none posts nowhere.
///
/// The install and every post are ordered by one lock (Review on #1269): a post delivers under
/// it, so no notice reaches the replaced sink after the new one is installed, and none falls
/// between them. A delivery only appends to the adapter's mailbox; it takes no lock of the
/// keeper's and never calls back into the slot.
final class KeeperEntryNoticeSlot: Sendable {
    private let state = Mutex<(sink: KeeperEntryNoticeSink?, replacements: Int)>((nil, 0))

    /// Installs `newSink`; the sink it replaces, if any, fails closed in the same critical
    /// section. Returns whether a live sink was replaced.
    func install(_ newSink: KeeperEntryNoticeSink) -> Bool {
        state.withLock { state in
            guard let current = state.sink, current !== newSink else {
                state.sink = newSink
                return false
            }
            current.failClosed()
            state.sink = newSink
            state.replacements += 1
            return true
        }
    }

    /// How many installs replaced a live sink.
    var replacements: Int { state.withLock { $0.replacements } }

    func post(_ notice: KeeperEntryNotice) {
        state.withLock { $0.sink?.post(notice) }
    }
}
