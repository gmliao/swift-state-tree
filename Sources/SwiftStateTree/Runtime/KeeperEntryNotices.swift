import Foundation
import Synchronization
import SwiftStateTurns

/// A keeper's notice of a change to its player entries (#546, plan §3.0 row c), posted in the
/// step that made it.
package enum KeeperEntryNotice: Sendable, Equatable {
    /// `player`'s entry of this generation was inserted (any join: the transport's or a host's).
    case inserted(PlayerID, Epoch)
    /// `player`'s entry of this generation was removed (a leave, a rolled-back join).
    case removed(PlayerID, Epoch)
    /// `player`'s entry of this generation was removed by a takeover's kick: a newer join of the
    /// player is taking it over (#1069). The transport's takeover ends the old session (at the
    /// kick, `retireSessionInStep`, or at the newer session's admission), so the adapter reads
    /// this as a removal for its fence only and retires nothing on it.
    case takenOver(PlayerID, Epoch)
    /// Every entry was cleared (the land's shutdown or failure). Terminal: no entry is inserted
    /// after it.
    case cleared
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
/// A generation guards it (Review's r1 list on #1269): a registration takes `ticket` before its
/// keeper read, and its bind requires `isCurrent(ticket)`. The sink is current only while it is
/// the keeper's bound sink and no notice was lost; every (re)install and every recovery from an
/// overflow bumps the generation, so a read taken before a gap in the notices never binds:
/// - `unbound`: never installed (an adapter built for a keeper that already has another's);
/// - `live`: installed, every notice delivered;
/// - `replaced`: another adapter's sink took the slot; current again only if reinstalled;
/// - `overflowed`: a notice was refused (a full mailbox); the adapter's core recovers it the next
///   time it takes its mailbox (`recoverAfterMailboxTake`);
/// - `terminal`: the keeper cleared every entry (its slot latched the clear, delivered or not).
///   Final: no install, rebind or recovery leaves it, so nothing binds after a land's end.
package final class KeeperEntryNoticeSink: Sendable {
    package enum Phase: Sendable, Equatable { case unbound, live, replaced, overflowed, terminal }
    /// What the sink reports, once per episode.
    package enum Event: Sendable, Equatable { case overflowed, recovered }

    private struct State {
        var deliver: (@Sendable (KeeperEntryNotice) -> Bool)?
        var report: (@Sendable (Event) -> Void)?
        var generation: UInt64 = 0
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

    /// The generation a registration captures before its keeper read; nil when the sink isn't
    /// current (its bind then refuses).
    package var ticket: UInt64? {
        state.withLock { $0.phase == .live ? $0.generation : nil }
    }

    /// Whether `ticket` is still current: the same generation, and no notice lost since.
    package func isCurrent(_ ticket: UInt64?) -> Bool {
        guard let ticket else { return false }
        return state.withLock { $0.phase == .live && $0.generation == ticket }
    }

    package var phase: Phase { state.withLock { $0.phase } }

    /// How many notices the deliver refused (a full mailbox, or none set).
    package var refusedDeliveries: Int { state.withLock { $0.refusedDeliveries } }

    /// The keeper's slot: installs this sink (a bump and `live`, in one critical section). A
    /// terminal sink stays terminal.
    func activate() {
        state.withLock {
            guard $0.phase != .terminal else { return }
            $0.generation += 1
            $0.phase = .live
        }
    }

    /// The keeper's slot: another sink took it. A terminal sink stays terminal.
    func markReplaced() {
        state.withLock { if $0.phase != .terminal { $0.phase = .replaced } }
    }

    /// The keeper's slot: the keeper cleared every entry.
    func markTerminal() {
        state.withLock { $0.phase = .terminal }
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

    /// The adapter's core, each time it takes its mailbox: an overflowed sink is current again
    /// under a new generation, so a read from before the gap refuses and a fresh read binds.
    package func recoverAfterMailboxTake() {
        let report: (@Sendable (Event) -> Void)? = state.withLock {
            guard $0.phase == .overflowed else { return nil }
            $0.generation += 1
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
///
/// The land's clear is latched here, under the lock, whether its notice was delivered or not
/// (Review on #1269): the current sink turns terminal, and so does any sink installed later.
final class KeeperEntryNoticeSlot: Sendable {
    private let state = Mutex<(sink: KeeperEntryNoticeSink?, replacements: Int, cleared: Bool)>((nil, 0, false))

    /// An adapter's init: installs `sink` only when the slot is empty. False otherwise: the
    /// sink stays unbound until a binding change installs it. After the land's clear it is
    /// installed terminal.
    func installIfEmpty(_ sink: KeeperEntryNoticeSink) -> Bool {
        state.withLock { state in
            guard state.sink == nil else { return false }
            state.sink = sink
            if state.cleared { sink.markTerminal() } else { sink.activate() }
            return true
        }
    }

    /// A binding change: installs the bound adapter's `sink`. Rebinding the installed, current
    /// sink changes nothing; otherwise the generation moves (`activate`) and the replaced sink
    /// is no longer current. Returns whether another sink was replaced.
    @discardableResult
    func bind(_ sink: KeeperEntryNoticeSink) -> Bool {
        state.withLock { state in
            if let current = state.sink, current === sink {
                if state.cleared || sink.phase == .live || sink.phase == .overflowed { return false }
                sink.activate()
                return false
            }
            let replaced = state.sink
            replaced?.markReplaced()
            state.sink = sink
            if state.cleared { sink.markTerminal() } else { sink.activate() }
            if replaced != nil { state.replacements += 1 }
            return replaced != nil
        }
    }

    /// How many binding changes replaced another adapter's sink.
    var replacements: Int { state.withLock { $0.replacements } }

    /// Delivers `notice` to the bound sink under the lock; a clear is latched first. The
    /// sink's report runs after the lock is released.
    func post(_ notice: KeeperEntryNotice) {
        let report = state.withLock { state -> (@Sendable () -> Void)? in
            // The latch first (Review on #1269 r3): no reader sees the sink live once the
            // clear's delivery has begun.
            if case .cleared = notice {
                state.cleared = true
                state.sink?.markTerminal()
            }
            return state.sink?.deliver(notice)
        }
        report?()
    }
}
