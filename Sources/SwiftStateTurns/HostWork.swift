// Host-launched work participates in settle only (#1665). Execution and cleanup
// belong to the host, including after the machine ends a key or calls endAll.
import Synchronization

/// Allocate once per kind of work. Different consumers cannot alias by name.
package final class HostWorkCategory: Sendable {
    package init() {}
}

/// The actor alone can end or park the registration. Its receiver can publish
/// ownership synchronously, even before the launching task has resumed.
package struct HostWork: Sendable {
    fileprivate let transfers: HostWorkTransfers
    fileprivate let id: UInt64

    /// Call only once the receiver's own settle check covers this work.
    @discardableResult package func accepted() -> Bool {
        transfers.advance(id, to: .accepted)
    }

    /// Publish before resuming the sender. Also covers refusal before acceptance.
    @discardableResult package func replied() -> Bool {
        transfers.advance(id, to: .replied)
    }
}

package struct HostWorkPark: Sendable {
    fileprivate let work: HostWork
    fileprivate let serial: UInt64
}

package struct HostWorkCounts: Sendable {
    package fileprivate(set) var outstanding = 0
    package fileprivate(set) var busy = 0

    /// Completion includes parked and receiver-owned work.
    package var isComplete: Bool { outstanding == 0 }

    fileprivate mutating func add(busy: Bool) {
        outstanding += 1
        if busy { self.busy += 1 }
    }
}

/// A value observation. Keep the common one- and two-category checks inline so
/// retaining a previous observation never forces a copy of the live records.
package struct HostWorkSnapshot: Sendable {
    package let progress: UInt64
    private var total = HostWorkCounts()
    package var outstanding: Int { total.outstanding }
    package var busy: Int { total.busy }
    package var isAtRest: Bool { busy == 0 }

    private struct Bucket: Sendable {
        let category: HostWorkCategory
        var counts = HostWorkCounts()
    }
    private var first: Bucket?
    private var second: Bucket?
    private var others: [Bucket] = []

    fileprivate init(progress: UInt64) { self.progress = progress }

    package subscript(category: HostWorkCategory) -> HostWorkCounts {
        if let first, first.category === category { return first.counts }
        if let second, second.category === category { return second.counts }
        return others.first { $0.category === category }?.counts ?? HostWorkCounts()
    }

    fileprivate mutating func add(_ category: HostWorkCategory, busy: Bool) {
        total.add(busy: busy)
        if first == nil { first = Bucket(category: category) }
        if first?.category === category { first?.counts.add(busy: busy); return }
        if second == nil { second = Bucket(category: category) }
        if second?.category === category { second?.counts.add(busy: busy); return }
        if let i = others.firstIndex(where: { $0.category === category }) {
            others[i].counts.add(busy: busy)
        } else {
            var bucket = Bucket(category: category)
            bucket.counts.add(busy: busy)
            others.append(bucket)
        }
    }
}

/// Only the transfer phase crosses isolation. A handle retains the shared state,
/// never the actor. Ordinals are checked and never reused, even after endAll.
fileprivate final class HostWorkTransfers: Sendable {
    enum Phase { case launched, accepted, replied }
    struct Record {
        let category: HostWorkCategory
        var phase = Phase.launched
        var parked = false
    }
    // Return a concrete value through withLock so it need not reabstract
    // an optional callback into a new closure on each successful transfer.
    struct Advance {
        let changed: Bool
        let notify: (@Sendable () -> Void)?
    }
    struct State {
        var progress: UInt64 = 0
        var records = Dictionary<UInt64, Record>(minimumCapacity: 8)
        var notify: (@Sendable () -> Void)?
    }
    let state = Mutex(State())

    func advance(_ id: UInt64, to phase: Phase) -> Bool {
        let result: Advance = state.withLock { state in
            guard var record = state.records[id],
                  record.phase == .launched || (record.phase == .accepted && phase == .replied) else {
                return Advance(changed: false, notify: nil)
            }
            // Write back whole records here and on park changes. Mutating a
            // field through Dictionary's optional subscript allocates coroutine frames.
            record.phase = phase
            state.records[id] = record
            state.progress += 1
            return Advance(changed: true, notify: state.notify)
        }
        result.notify?()
        return result.changed
    }
}

/// Owned by the turn actor. Gate predicates run on that actor, outside the
/// transfer lock. They must be synchronous and stay false once released.
final class HostWorkRegistry {
    private struct Park {
        let token: HostWorkPark
        let owner: UInt64
        let isHeld: @Sendable () -> Bool
    }

    private let transfers = HostWorkTransfers()
    private var parks = Dictionary<UInt64, Park>(minimumCapacity: 8)

    func begin(_ category: HostWorkCategory) -> HostWork {
        let id = transfers.state.withLock { state in
            state.progress += 1
            state.records[state.progress] = HostWorkTransfers.Record(category: category)
            return state.progress
        }
        return HostWork(transfers: transfers, id: id)
    }

    func end(_ work: HostWork) -> Bool {
        guard work.transfers === transfers else { return false }
        if let index = parks.index(forKey: work.id) { parks.remove(at: index) }
        return transfers.state.withLock { state in
            guard state.records.removeValue(forKey: work.id) != nil else { return false }
            state.progress += 1
            return true
        }
    }

    func park(_ work: HostWork, owner: UInt64, while isHeld: @escaping @Sendable () -> Bool) -> HostWorkPark? {
        guard work.transfers === transfers, isHeld() else { return nil }
        if let old = parks[work.id] {
            guard !old.isHeld() else { return nil }
            _ = release(old.token)
        }
        let serial: UInt64? = transfers.state.withLock { state in
            guard var record = state.records[work.id] else { return nil }
            record.parked = true
            state.records[work.id] = record
            state.progress += 1
            return state.progress
        }
        guard let serial else { return nil }
        let token = HostWorkPark(work: work, serial: serial)
        parks[work.id] = Park(token: token, owner: owner, isHeld: isHeld)
        return token
    }

    func release(_ token: HostWorkPark) -> Bool {
        let id = token.work.id
        guard token.work.transfers === transfers, let index = parks.index(forKey: id),
              parks[index].value.token.serial == token.serial else { return false }
        parks.remove(at: index)
        transfers.state.withLock { state in
            guard var record = state.records[id] else { return }
            record.parked = false
            state.records[id] = record
            state.progress += 1
        }
        return true
    }

    func releaseOwner(_ owner: UInt64) -> Bool {
        var changed = false
        while let token = parks.first(where: { $0.value.owner == owner })?.value.token {
            changed = release(token)
        }
        return changed
    }

    func observe() -> HostWorkSnapshot {
        // Sample phases first. If every gate is still closed afterwards, all
        // were closed at that sample. Otherwise retire each opened park once
        // and take a fresh sample, including the progress of those releases.
        while true {
            let snapshot = transfers.state.withLock { state in
                var result = HostWorkSnapshot(progress: state.progress)
                for item in state.records.values {
                    result.add(item.category, busy: item.phase != .accepted && !item.parked)
                }
                return result
            }
            guard let opened = parks.first(where: { !$0.value.isHeld() }) else { return snapshot }
            _ = release(opened.value.token)
        }
    }

    func observeTransfers(_ notify: (@Sendable () -> Void)?) {
        transfers.state.withLock { $0.notify = notify }
    }
}
