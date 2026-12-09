// Sources/SwiftStateTurns/Generations.swift
//
// Generation numbers, tickets and a synchronous check-and-act, for state that isn't changed
// inside a turn (an adapter, a transport, a router, a host). A turn machine's own state changes
// only in turns; async work there returns as a turn input.
//
// One key type per lifetime: two tables keyed by the same type accept each other's tickets, so
// each lifetime a key has (a session's admission, the same session's action responses) gets a
// key type of its own.

/// A generation number, for "did the state change while I was awaiting?".
///
/// Capture the current epoch before an `await`; after it, compare in the same synchronous segment
/// as the act (insert, remove, admit) and skip or compensate when it is no longer current.
/// Implements the "capture a generation" half of the actor reentrancy rule.
@TurnKey
public struct Epoch: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static func < (lhs: Epoch, rhs: Epoch) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { "epoch \(rawValue)" }
}

/// Mints epochs. Every `next()` returns a value never handed out before by this counter, so an
/// older owner can tell it has been replaced, also after its key was removed and started again.
@PlainData
public struct EpochCounter: Sendable {
    private var last: UInt64 = 0

    public init() {}

    /// A new epoch, greater than every epoch minted before.
    public mutating func next() -> Epoch {
        last += 1
        return Epoch(rawValue: last)
    }
}

/// One key's generation, captured before an `await` and checked after it.
@PlainData
@TurnKey
package struct Ticket<Key: Hashable & Sendable>: Hashable, Sendable, CustomStringConvertible {
    package let key: Key
    package let epoch: Epoch

    package var description: String { "\(key)@\(epoch.rawValue)" }
}

/// Proof that a ticket was current, handed to a check-and-act closure by
/// `GenerationTable.ifCurrent`. It can't be made elsewhere or copied out of the closure, so a
/// mutator that takes one can only run inside the check's synchronous segment.
package struct Current<Key: Hashable & Sendable>: ~Copyable {
    package let ticket: Ticket<Key>

    fileprivate init(_ ticket: Ticket<Key>) {
        self.ticket = ticket
    }
}

/// The current generation of each key. `issue` starts a new generation (a new session, a new
/// admission, a new run); `end` ends it. A ticket from an earlier generation is never current
/// again, also after its key was ended and issued anew.
///
/// Owned by one actor (a stored `var`), like `SingleFlight`.
@PlainData
package struct GenerationTable<Key: Hashable & Sendable>: Sendable {
    private var counter: EpochCounter = EpochCounter()
    private var current: [Key: Epoch] = [:]
    /// Per key, the epochs `renew` moved on to the current one: the key's current lineage only,
    /// which `issue` and `end` drop.
    private var renewedFrom: [Key: Set<Epoch>] = [:]

    package init() {}

    /// Starts a new generation of `key`, replacing any current one. A ticket held from an
    /// earlier generation doesn't `resolve` to it.
    @discardableResult
    package mutating func issue(_ key: Key) -> Ticket<Key> {
        let epoch = counter.next()
        current[key] = epoch
        renewedFrom.removeValue(forKey: key)
        return Ticket(key: key, epoch: epoch)
    }

    /// The current ticket of `key`, if it has one.
    package func ticket(for key: Key) -> Ticket<Key>? {
        current[key].map { Ticket(key: key, epoch: $0) }
    }

    package func isCurrent(_ ticket: Ticket<Key>) -> Bool {
        current[ticket.key] == ticket.epoch
    }

    /// Ends `key`'s current generation, whatever it is.
    package mutating func end(_ key: Key) {
        current.removeValue(forKey: key)
        renewedFrom.removeValue(forKey: key)
    }

    /// Starts the next generation of `ticket`'s key, only if `ticket` is still the current one;
    /// nil when it isn't. For work that holds a ticket across an `await` and must move its key to
    /// a new generation: unlike `issue`, it can't start one for a key that was ended meanwhile.
    ///
    /// A ticket held from before the renewal still `resolve`s to the new one: the renewal moved
    /// the key on, it didn't end it.
    package mutating func renew(_ ticket: Ticket<Key>) -> Ticket<Key>? {
        guard isCurrent(ticket) else { return nil }
        let epoch = counter.next()
        current[ticket.key] = epoch
        renewedFrom[ticket.key, default: []].insert(ticket.epoch)
        return Ticket(key: ticket.key, epoch: epoch)
    }

    /// `ticket` if it is current, or the current ticket it was renewed into (`renew`, any number
    /// of times); nil when its generation was ended or replaced by `issue`. For work queued with
    /// a ticket behind other work that may renew the same key.
    package func resolve(_ ticket: Ticket<Key>) -> Ticket<Key>? {
        guard let epoch = current[ticket.key] else { return nil }
        guard epoch == ticket.epoch || renewedFrom[ticket.key]?.contains(ticket.epoch) == true else { return nil }
        return Ticket(key: ticket.key, epoch: epoch)
    }

    /// Ends every key's current generation (a teardown). The counter keeps counting, so no
    /// ticket issued before becomes current again.
    package mutating func endAll() {
        current.removeAll()
        renewedFrom.removeAll()
    }

    /// Ends `ticket`'s generation only if it is still the current one; returns whether it was.
    /// For a callback that can outlive its generation: it must not end a newer one.
    @discardableResult
    package mutating func end(_ ticket: Ticket<Key>) -> Bool {
        guard isCurrent(ticket) else { return false }
        current.removeValue(forKey: ticket.key)
        renewedFrom.removeValue(forKey: ticket.key)
        return true
    }

    /// Runs `act` only if `ticket` is current, and returns its result (`nil` when it wasn't).
    ///
    /// `act` is not `async`, so the compiler rejects an `await` between the check and the act:
    /// both are one synchronous segment of the owning actor. A `Task` started inside `act`
    /// escapes the guard; its work must check its own ticket.
    package func ifCurrent<R>(_ ticket: Ticket<Key>, _ act: (borrowing Current<Key>) throws -> R) rethrows -> R? {
        guard isCurrent(ticket) else { return nil }
        let proof = Current(ticket)
        return try act(proof)
    }
}
