// Sources/SwiftStateTurns/Generations.swift
//
// Generation numbers, tickets and a synchronous check-and-act, for state that isn't changed
// inside a turn (an adapter, a transport, a router, a host). A turn machine's own state changes
// only in turns; async work there returns as a turn input.
//
// One key type per table: two tables keyed by the same type accept each other's tickets and
// reservations, so every `GenerationTable` gets a key type of its own, a thin `Hashable` wrapper
// when the value is shared (`struct JoinKey: Hashable { let player: PlayerID }`, not
// `GenerationTable<PlayerID>`). Each lifetime a value has (a session's admission, the same
// session's action responses) is a table of its own. The compiler then refuses a ticket or
// reservation of a table with another key type. It is per declaration, not per instance: two
// instances of one declaration (two adapters' tables) share the key type, so each owner keeps
// its tickets with its own table. Nothing checks it at run time, since a table is plain data that
// is copied and rebuilt in replay (#1194, the maintainer's decision on Q1).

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

    /// The last epoch minted, or 0 before the first: every epoch minted so far is at most this.
    public var lastIssued: Epoch { Epoch(rawValue: last) }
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

/// A place in a `GenerationTable`'s order, taken before an `await` when the key isn't known yet;
/// `GenerationTable.issue(_:reserved:)` turns it into the key's generation once it is.
///
/// Only `GenerationTable.reserve()` makes one. Each one ends exactly once: by `issue(_:reserved:)`
/// once its key is known, or by `withdraw` when the attempt ends without a key (failed,
/// cancelled). The table keeps marks for its keys while a reservation is outstanding, so one
/// that is never ended keeps them. A reservation of a table with another key type is a compile
/// error, and each table declaration has its own key type (the file's header rule); two tables
/// over one key type would accept each other's reservations, as they do tickets.
@PlainData
package struct Reservation<Key: Hashable & Sendable>: Hashable, Sendable, CustomStringConvertible {
    package let epoch: Epoch

    fileprivate init(_ epoch: Epoch) {
        self.epoch = epoch
    }

    package var description: String { "reservation@\(epoch.rawValue)" }
}

/// What `GenerationTable.issue(_:reserved:)` did with a reservation.
@PlainData
package enum ReservedIssue<Key: Hashable & Sendable>: Hashable, Sendable {
    /// The reservation's generation is the key's current one: its ticket.
    case current(Ticket<Key>)
    /// The key was issued at a greater epoch than the reservation's (a later reservation issued
    /// for it, whenever it was issued; a later `issue` or `renew`), also if that generation has
    /// ended since; or the reservation had ended already (issued, withdrawn, or ended by
    /// `endAll`). The key's current generation is left as it is.
    case superseded
}

/// The current generation of each key. `issue` starts a new generation (a new session, a new
/// admission, a new run), or `reserve` and then `issue(_:reserved:)` when the key is known only
/// after an `await` (optimistic concurrency: an attempt older than its key's latest issue is
/// refused, and retries); `end` ends it. A ticket from an earlier generation is never current
/// again, also after its key was ended and issued anew.
///
/// Its key type is its own: no other table uses it (a thin `Hashable` wrapper when the value is
/// shared), so the compiler refuses a ticket or reservation of a table with another key type.
/// There is no run-time origin check: two instances of one declaration share the key type.
///
/// Owned by one actor (a stored `var`), like `SingleFlight`.
@PlainData
package struct GenerationTable<Key: Hashable & Sendable>: Sendable {
    private var counter: EpochCounter = EpochCounter()
    private var current: [Key: Epoch] = [:]
    /// Per key, the epochs `renew` moved on to the current one: the key's current lineage only,
    /// which `issue` and `end` drop.
    private var renewedFrom: [Key: Set<Epoch>] = [:]
    /// The reservations taken and not yet issued or withdrawn.
    private var outstanding: Set<Epoch> = []
    /// Per key, its latest issue while a reservation was outstanding; kept after `end`. Only a
    /// reservation older than the mark needs it, so a mark goes once none is outstanding.
    private var marks: [Key: Epoch] = [:]

    package init() {}

    /// Starts a new generation of `key`, replacing any current one. A ticket held from an
    /// earlier generation doesn't `resolve` to it.
    @discardableResult
    package mutating func issue(_ key: Key) -> Ticket<Key> {
        let epoch = counter.next()
        current[key] = epoch
        renewedFrom.removeValue(forKey: key)
        mark(key, epoch)
        return Ticket(key: key, epoch: epoch)
    }

    /// Records `epoch`, minted by this call (`issue`, `renew`), as `key`'s latest issue while a
    /// reservation is outstanding: every outstanding one is older than a new epoch.
    private mutating func mark(_ key: Key, _ epoch: Epoch) {
        if !outstanding.isEmpty { marks[key] = epoch }
    }

    /// Ends `epoch`'s reservation, and drops the marks no outstanding reservation is older than.
    /// Returns whether it was outstanding.
    private mutating func endReservation(_ epoch: Epoch) -> Bool {
        guard outstanding.remove(epoch) != nil else { return false }
        if let oldest = outstanding.min() {
            if epoch < oldest { marks = marks.filter { $0.value > oldest } }
        } else {
            marks.removeAll()
        }
        return true
    }

    /// A place in the table's order for a generation whose key isn't known yet: take it before the
    /// `await` that finds the key, and pass it to `issue(_:reserved:)` after.
    ///
    /// The later-started of two attempts wins whatever order their keys arrive in, which `issue`
    /// after the `await` can't give: there the attempt whose `await` returned last would win.
    /// End it with `issue(_:reserved:)` or `withdraw`, on this table: a table with another key
    /// type doesn't take it.
    package mutating func reserve() -> Reservation<Key> {
        let epoch = counter.next()
        outstanding.insert(epoch)
        return Reservation(epoch)
    }

    /// Ends a reservation that won't be issued: the attempt ended before its key was known. Does
    /// nothing for one that had ended already (issued or withdrawn).
    package mutating func withdraw(_ reservation: Reservation<Key>) {
        _ = endReservation(reservation.epoch)
    }

    /// Starts `key`'s generation at `reservation`'s place, and ends the reservation. Current only
    /// if `key` wasn't issued at a greater epoch (a later reservation, `issue` or `renew`), also
    /// if that generation has ended since, and the reservation hadn't ended (`endAll` ends every
    /// outstanding one); otherwise `.superseded`, and the key's current generation stays.
    ///
    /// An attempt that started before its key's latest issue works from what it read before that
    /// issue's generation, which may have changed the key's data (a session that saved on leave):
    /// admitting it would lose that update. A reservation that had ended already is `.superseded`.
    /// `reservation` comes from this table's `reserve()`: one from a table with another key type
    /// doesn't compile.
    package mutating func issue(_ key: Key, reserved reservation: Reservation<Key>) -> ReservedIssue<Key> {
        let epoch = reservation.epoch
        // Read the mark before ending the reservation, which may drop it.
        let latest = marks[key]
        guard endReservation(epoch) else { return .superseded }
        if let latest, latest > epoch { return .superseded }
        current[key] = epoch
        renewedFrom.removeValue(forKey: key)
        // A reservation's epoch isn't new: mark it only for the outstanding ones older than it.
        if let oldest = outstanding.min(), oldest < epoch { marks[key] = epoch }
        return .current(Ticket(key: key, epoch: epoch))
    }

    /// Whether `issue(key, reserved: reservation)` would return `.current`, without issuing or
    /// ending anything: a check that runs where the table can't be written (a flow link's
    /// `validate`, #954 D55), with the issue in the `apply` after it, in the same segment.
    package func canIssue(_ key: Key, reserved reservation: Reservation<Key>) -> Bool {
        guard outstanding.contains(reservation.epoch) else { return false }
        if let latest = marks[key], latest > reservation.epoch { return false }
        return true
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
        mark(ticket.key, epoch)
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
    /// ticket issued before becomes current again. It is the reservations' fence too: it ends
    /// every outstanding one, so an attempt cut short by the teardown is answered `.superseded`
    /// and its `withdraw` does nothing, and nothing is kept for one that never ends.
    package mutating func endAll() {
        current.removeAll()
        renewedFrom.removeAll()
        outstanding.removeAll()
        marks.removeAll()
    }

    /// The reservations not yet ended, and the keys' marks kept for them: for tests that check
    /// nothing grows once every attempt has ended.
    package var reservationCounts: (outstanding: Int, marks: Int) { (outstanding.count, marks.count) }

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
