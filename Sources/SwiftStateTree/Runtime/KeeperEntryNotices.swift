import Foundation
import Synchronization
import SwiftStateTurns

/// A keeper's notice of a change to its player entries (#546, plan §3.0 row c), posted in the
/// step that made it.
package enum KeeperEntryNotice: Sendable, Equatable {
    /// `player`'s entry of this generation was removed (a leave, a rolled-back join).
    case removed(PlayerID, Epoch)
    /// A snapshot covers only entries issued through the mark, even if a newer join
    /// binds its session before the adapter takes this notice.
    case listed([PlayerID: Epoch], mark: Epoch)
}

/// The package protocol an adapter that owns an entry notice sink conforms to: the keeper
/// installs the bound adapter's sink on each binding change (`setTransport` with an adapter, the
/// first requester's bind).
///
/// The requirement returns a stored reference: no computation and no calls. The keeper reads it
/// inside a step (its one `lint-allow: bare-port` site), so it must stay that.
package protocol KeeperEntryNoticeSinkOwner: AnyObject {
    nonisolated var entryNoticeSink: KeeperEntryNoticeSink { get }
}

/// Where a keeper's entry notices go (#546 row c; Review on #1269): one adapter's mailbox. A post
/// doesn't await, call the keeper, or enter the adapter's isolation.
///
/// - `unbound`: never installed (an adapter built for a keeper that already has another's);
/// - `live`: installed, every notice delivered;
/// - `replaced`: another adapter's sink took the slot; current again only if reinstalled;
/// - `overflowed`: a notice was refused (a full mailbox); the adapter's core recovers it the next
///   time it takes its mailbox (`recoverAfterMailboxTake`).
package final class KeeperEntryNoticeSink: Sendable {
    package enum Phase: Sendable, Equatable { case unbound, live, replaced, overflowed }
    /// What the sink reports, once per episode.
    package enum Event: Sendable, Equatable { case overflowed, recovered }

    private struct State {
        var deliver: (@Sendable (KeeperEntryNotice) -> Bool)?
        var report: (@Sendable (Event) -> Void)?
        var phase: Phase = .unbound
        var refusedDeliveries = 0
    }
    private let state = Mutex(State())

    package init() {}

    /// Sets where notices go and where events are reported, once; a later call is ignored.
    package func setDeliver(_ deliver: @escaping @Sendable (KeeperEntryNotice) -> Bool, report: @escaping @Sendable (Event) -> Void) {
        state.withLock {
            guard $0.deliver == nil else { return }
            $0.deliver = deliver
            $0.report = report
        }
    }

    package var phase: Phase { state.withLock { $0.phase } }

    /// How many notices the deliver refused (a full mailbox, or none set).
    package var refusedDeliveries: Int { state.withLock { $0.refusedDeliveries } }

    func activate() {
        state.withLock {
            $0.phase = .live
        }
    }

    func markReplaced() {
        state.withLock { $0.phase = .replaced }
    }

    /// Delivers `notice` under the sink's lock; a refusal while live is an overflow. Returns the
    /// report to make, which the caller runs after it releases every lock it holds (a report is
    /// a log handler, which may read the slot).
    func deliver(_ notice: KeeperEntryNotice) -> (@Sendable () -> Void)? {
        let report: (@Sendable (Event) -> Void)? = state.withLock {
            guard $0.deliver?(notice) != true else { return nil }
            $0.refusedDeliveries += 1
            guard $0.phase == .live else { return nil }
            $0.phase = .overflowed
            return $0.report
        }
        guard let report else { return nil }
        return { report(.overflowed) }
    }

    /// Delivers `notice` and reports, holding no lock of the slot's.
    package func post(_ notice: KeeperEntryNotice) {
        deliver(notice)?()
    }

    /// The next mailbox take ends the overflow episode.
    package func recoverAfterMailboxTake() {
        let report: (@Sendable (Event) -> Void)? = state.withLock {
            guard $0.phase == .overflowed else { return nil }
            $0.phase = .live
            return $0.report
        }
        report?(.recovered)
    }
}

/// A keeper's slot for its entry notice sink (`KeeperBehavior.entryNotices`): the bound
/// adapter's. An adapter's init installs its sink only into an empty slot; each binding change
/// (`setTransport` with an adapter, the first requester's bind) installs the bound adapter's,
/// and the sink it replaces is no longer current. A keeper with none posts nowhere.
///
/// The install and every post are ordered by one lock (Review on #1269): a post delivers under
/// it, so no notice reaches the replaced sink after the new one is installed, and none falls
/// between them. A delivery only appends to the adapter's mailbox; it takes no lock of the
/// keeper's and never calls back into the slot.
final class KeeperEntryNoticeSlot: Sendable {
    private let state = Mutex<(sink: KeeperEntryNoticeSink?, replacements: Int)>((nil, 0))

    /// An adapter's init: installs `sink` only when the slot is empty. False otherwise: the
    /// sink stays unbound until a binding change installs it.
    func installIfEmpty(_ sink: KeeperEntryNoticeSink) -> Bool {
        state.withLock { state in
            guard state.sink == nil else { return false }
            state.sink = sink
            sink.activate()
            return true
        }
    }

    /// A binding change: installs the bound adapter's `sink`. Rebinding the installed, current
    /// sink changes nothing. Returns whether another sink was replaced.
    @discardableResult
    func bind(_ sink: KeeperEntryNoticeSink) -> Bool {
        state.withLock { state in
            if let current = state.sink, current === sink {
                if sink.phase == .live || sink.phase == .overflowed { return false }
                sink.activate()
                return false
            }
            let replaced = state.sink
            replaced?.markReplaced()
            state.sink = sink
            sink.activate()
            if replaced != nil { state.replacements += 1 }
            return replaced != nil
        }
    }

    /// How many binding changes replaced another adapter's sink.
    var replacements: Int { state.withLock { $0.replacements } }

    /// Deliver under the lock and report after releasing it.
    func post(_ notice: KeeperEntryNotice) {
        let report = state.withLock { state -> (@Sendable () -> Void)? in
            return state.sink?.deliver(notice)
        }
        report?()
    }
}
