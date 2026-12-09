// Sources/SwiftStateTurns/KeyedTimers.swift

/// A timer's ticket in the `KeyedTimers` table of its owner type: what its deadline heap entry
/// carries. Typed by the owner, so a barrier timeout's ticket isn't passed to the machine's
/// timers, unless the machine's `Key` is `InputID` itself; the heap entry's kind keeps the two
/// apart at the fire either way.
@usableFromInline
struct TimerTicket<Owner: Hashable & Sendable>: Hashable, Sendable {
    @usableFromInline let raw: UInt64

    @inlinable init(raw: UInt64) { self.raw = raw }

    @inlinable static func == (a: Self, b: Self) -> Bool { a.raw == b.raw }
}

/// Cancellable timers on the core's one deadline heap: which tickets are live, whose each is,
/// and the ones staged in a step for the driver to arm after it.
///
/// The pattern is keyed, cancellable timers with lazy deletion: cancelling removes the ticket
/// here and leaves its heap entry behind, which is told stale by its ticket when it surfaces
/// (Akka Typed's `TimerScheduler`, whose generation drops a cancelled timer's message already
/// in the mailbox; Erlang's `start_timer` / `cancel_timer`, whose reference a late timeout
/// message is matched against). A ticket isn't reused until the counter wraps, after 2^64 arms
/// in one core, so one that was cancelled isn't live again.
///
/// A staged timer holds its ticket and instant, not its owner: a key ended in the step that
/// armed its timer is released then, not after the step's outputs are flushed as before. Every
/// key in the repository is a value type, so nothing observes the difference.
///
/// The core has two: the machine's timers, owned by their key (`Turn.timer`; one per key, and
/// the key's current ticket and input are in `Runtime.timers`), and the barrier waits'
/// timeouts, owned by their caller. What a cancel leaves stale in the heap is counted by the
/// table's user. A barrier timeout counts only when its entry was pushed (`BarrierEntry.armed`);
/// a machine timer's replace or drop (`Turn.timer`, `dropTimer`) counts one unconditionally,
/// so an entry cancelled in its arming step is counted but never pushed, and the count runs one
/// over until the next compaction resets it.
@usableFromInline
struct KeyedTimers<Owner: Hashable & Sendable> {
    @usableFromInline var last: UInt64 = 0
    @usableFromInline var owners: [UInt64: Owner] = [:]
    @usableFromInline var staged: [(ticket: TimerTicket<Owner>, instant: TurnInstant)] = []

    @inlinable init() {}

    /// A new timer of `owner` for `instant`, staged for the driver to arm.
    @inlinable mutating func arm(_ owner: Owner, at instant: TurnInstant) -> TimerTicket<Owner> {
        last &+= 1
        let ticket = TimerTicket<Owner>(raw: last)
        owners[last] = owner
        staged.append((ticket, instant))
        return ticket
    }

    /// Ends `ticket`'s timer and returns its owner, or nil when it had ended already.
    @inlinable @discardableResult mutating func cancel(_ ticket: TimerTicket<Owner>) -> Owner? {
        owners.removeValue(forKey: ticket.raw)
    }

    /// The owner of a heap entry's ticket while its timer is live.
    @inlinable func owner(ofRaw ticket: UInt64) -> Owner? { owners[ticket] }

    /// The timers staged since the last take, in order: the driver arms those still live.
    @inlinable mutating func takeStaged() -> [(ticket: TimerTicket<Owner>, instant: TurnInstant)] {
        var taken: [(ticket: TimerTicket<Owner>, instant: TurnInstant)] = []
        swap(&taken, &staged)
        return taken
    }

    /// Ends every timer (`endAll`).
    @inlinable mutating func removeAll() {
        owners.removeAll()
        staged.removeAll()
    }
}
