// The values a machine and its turn exchange with the core.

import Foundation

// MARK: - Identities

/// Names one `sendAndWait`'s waiter. A step reads it from `Turn.input` and answers it with `Turn.reply`.
public struct InputID: Hashable, Sendable {
    @usableFromInline let raw: UInt64
    @inlinable init(raw: UInt64) { self.raw = raw }
}

/// Names one request: asynchronous work owned by a key's generation.
public struct RequestID: Hashable, Sendable {
    @usableFromInline let raw: UInt64
    @inlinable init(raw: UInt64) { self.raw = raw }
}

/// One life of a key, from `Turn.start` to `Turn.end`. For comparisons and logs only: a handler
/// never needs one to know whether a result is still wanted, because the core decides that.
///
/// The pattern is a generational index (a slot map's generation: a key that is started again
/// is a new life, and a handle to the old one no longer matches). The core keeps the current
/// one per live key and compares; it doesn't look a generation up.
public struct Generation: Hashable, Sendable {
    @usableFromInline let raw: UInt64
    @inlinable init(raw: UInt64) { self.raw = raw }
}

// MARK: - The core's own generations

/// Which sleeper task owns the deadline heap: advanced at each sleeper start and when `endAll`
/// stops the timer, so a wake from an older sleeper is superseded.
///
/// The pattern is a generation tag on a slot that is reused (an ABA tag; the generation a keyed
/// timer scheduler puts on a timer's message, so one cancelled while its message is already
/// queued is dropped on arrival: Akka Typed's `TimerScheduler`). It is a bare counter and not a
/// `GenerationTable`: there is one slot and no key, and it is compared on every wake and before
/// every due entry, where a table's dictionary lookup would be the cost. Its own type keeps it
/// from being passed where a core's `Incarnation` or a timer's ticket is wanted.
@usableFromInline
struct SleeperGeneration: Equatable, Sendable {
    @usableFromInline var raw: UInt64

    @inlinable init() { raw = 0 }

    /// The next sleeper's generation: every earlier one is superseded.
    @inlinable mutating func advance() { raw &+= 1 }

    @inlinable static func == (a: Self, b: Self) -> Bool { a.raw == b.raw }
}

/// Which core a completion, a gate's return or a sleeper's wake was started by: one made by a
/// core this actor no longer has is foreign, and is counted and dropped.
///
/// The pattern is an incarnation number (Erlang's node `creation`: a restarted node gets a new
/// one, so a pid or a reference of the old node isn't taken for the new one's). Drawn at random
/// at the core's creation and never changed, so it is a value to compare, not a table.
@usableFromInline
struct Incarnation: Equatable, Sendable {
    @usableFromInline let raw: UInt64

    @inlinable init(raw: UInt64) { self.raw = raw }

    @inlinable static func == (a: Self, b: Self) -> Bool { a.raw == b.raw }
}

/// One registration of a barrier wait: fresh for every `Turn.wait`, so a wait filed again by
/// the same caller isn't taken for the one before it (`BarrierRegistrationID`).
///
/// The pattern is a reference made per request (Erlang's `make_ref`, which a `gen_server` call
/// puts on its request so a reply to an earlier call isn't taken for this one's; a monitor's
/// reference). Compared and hashed (`watchedBarriers`), never a counter's table, so it is a
/// value.
@usableFromInline
package struct BarrierSerial: Hashable, Sendable {
    @usableFromInline let raw: UInt64

    @inlinable init(raw: UInt64) { self.raw = raw }

    @inlinable package static func == (a: Self, b: Self) -> Bool { a.raw == b.raw }
    @inlinable package func hash(into hasher: inout Hasher) { hasher.combine(raw) }
}

// MARK: - Withdraw tokens

/// Evidence, owned upstream, that an input is no longer wanted (a router's join attempt that
/// ended). It travels with the input, so it covers an end that reaches the core before the input
/// does, which no key can: there is nothing to end yet. It lives as long as the input.
///
/// The core reads it when the input is about to step: on arrival, and on release from queuing.
/// Marking it upstream doesn't remove a queued input; that input keeps its place until it is
/// released (and is then withdrawn), or until a step calls `Turn.revoke`. An end after the read
/// belongs to the started input, and is the machine's to handle. A machine never stores a token.
public final class WithdrawToken: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false

    public init() {}

    public var isWithdrawn: Bool { lock.withLock { ended } }

    public func withdraw() { lock.withLock { ended = true } }
}

// MARK: - InputPolicy, holds, outcomes

/// How an input is admitted.
public enum InputPolicy<Key: Hashable & Sendable>: Sendable {
    /// From outside: refused `closed` after `close`, refused `withdrawn` if `withdrawnBy` is
    /// withdrawn, queued while `waitsFor` is held (refused `queueFull` over the queue limit).
    /// `belongsTo`: the key the input belongs to. Ending that key, or starting it again over a
    /// live generation, after the input arrives and before it steps withdraws it. An input that
    /// arrives after an `end` and before the next `start` steps under the new generation, so
    /// use a fresh key per binding (a connection or session id) when that matters.
    case normal(waitsFor: Key?, belongsTo: Key?, withdrawnBy: WithdrawToken? = nil)
    /// Never gated, queued or refused: a disconnect, a stop, a teardown, a `run`'s result.
    case control
}

/// A key that a request keeps busy: normal inputs that name it as their hold wait.
///
/// Every holding request has a deadline, and the deadline bounds the request: when it passes,
/// the request is abandoned, its caller can be answered and `handleAbandoned` runs. An
/// `.untilRequestCloses` hold ends with the request; an `.untilWorkerReturns` hold ends only when
/// its worker returns, so the adopter bounds that worker. An abandoned request's worker is
/// cancelled; a worker under this hold settles its outside change before it returns, since
/// returning ends the hold, and honours the cancellation only at safe points. A request with no bound would leave
/// every input queued behind its key waiting for as long as its work hangs.
public enum Hold<Key: Hashable & Sendable>: Sendable {
    /// Held until the request closes, for any reason.
    case untilRequestCloses(Key, deadline: Duration)
    /// Held until the worker's result arrives, also after the request closed without it: for
    /// work that changes another domain while it runs.
    case untilWorkerReturns(Key, deadline: Duration)

    @inlinable var key: Key {
        switch self {
        case .untilRequestCloses(let key, _), .untilWorkerReturns(let key, _): key
        }
    }

    @inlinable var deadline: Duration {
        switch self {
        case .untilRequestCloses(_, let deadline), .untilWorkerReturns(_, let deadline): deadline
        }
    }

    @inlinable var untilRetire: Bool {
        if case .untilWorkerReturns = self { return true }
        return false
    }
}

// MARK: - Follow-ups

/// When a pending follow-up (`Turn.followUp`) steps.
public enum FollowUpTrigger<Effect: Sendable>: Sendable {
    /// In a new batch, as the actor's own job after the current one: a follow-up that arms its
    /// successor makes a chain of jobs, never a loop inside one batch. That job is the core's one
    /// continuation, which also releases parked inputs left past the release cap.
    case afterBatch
    /// When `perform(effect)` returns (the gate). A `deadline` that passes first closes the
    /// follow-up with `.deadline`. The gate's own result, if any, steps first, as a `run`'s does.
    case afterWork(Effect, deadline: Duration?)
}

/// What `Turn.followUp` did.
public enum FollowUpArming: Sendable, Equatable {
    /// A new follow-up, under the key's current generation.
    case armed(RequestID)
    /// One was already pending for the key and slot: nothing changed, and the first arm's input
    /// and trigger stand.
    case joined(RequestID)
    /// The key isn't live, or the core has ended: nothing was armed.
    case refused
}

/// Kinds of pending work, for `TurnActor.pendingWork` and `waitForQuiescence`.
public struct TurnWork: OptionSet, Sendable {
    public let rawValue: UInt8
    @inlinable public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// Follow-ups armed and not yet stepped, consumed or closed.
    public static let followUps = TurnWork(rawValue: 1)
    /// Open requests.
    public static let requests = TurnWork(rawValue: 2)
    /// Armed timers.
    public static let timers = TurnWork(rawValue: 4)
    /// Untracked effects (`Turn.run`) in flight (#1136): from the step that calls `run` until
    /// the actor processes the worker's return, which for a worker with a result is right before
    /// that result steps. For a test's settle: a machine that runs its work through `run` is
    /// otherwise read as quiet while a worker is still out. Nothing owns such an effect and
    /// nothing cancels it, but it can be counted. A follow-up's gate isn't one (`.followUps` has
    /// it). An untracked effect has no key, so a keyed read counts none. `endAll` doesn't cancel
    /// an untracked worker, and a control step can still call `run` after it, so a waiter on
    /// this kind returns when the last worker's return is processed. `package`: its users are
    /// the package's test drivers.
    package static let effects = TurnWork(rawValue: TurnWork.effectsRawValue)
    /// `effects`' bit, for the inlinable count.
    @usableFromInline static let effectsRawValue: UInt8 = 8
}

/// Why a request closed without its completion.
public enum Abandonment: Sendable, Equatable {
    case keyEnded, deadline, cancelled
    /// The request's worker returned no input (#1207). Stepped only on a core whose machine is a
    /// flow host, where a request's result is what moves its flow: without this step the flow
    /// would wait for a result that never comes. Other cores close such a request silently.
    /// On a flow host it also comes for a request already abandoned (a deadline, its key's end)
    /// whose worker then returned nil (#1213): the flow engine retires its request there, and a
    /// host's own request can ignore it.
    case noResult
}

/// Why a normal input never stepped.
public enum TurnError: Error, Sendable, Equatable {
    /// The core is closed to normal inputs. A call that stepped can get it too, as the default
    /// `handleWaitEnded`'s answer when `endAll` ends its barrier wait.
    case closed
    /// The queue is full.
    case queueFull
    /// Its scope ended or was superseded, or its token was withdrawn, before it stepped.
    case withdrawn
    /// Its barrier wait's timeout passed (`Turn.wait`): the default `handleWaitEnded`'s answer. A
    /// call that stepped can get it, unlike the cases above.
    case timedOut
}

/// What a `sendAndWait` does when its task is cancelled. There is no default: each call states it.
public enum CallerCancellation: Sendable {
    /// Nothing: the caller keeps waiting and gets the real result.
    case ignoresCancel
    /// A normal input not yet submitted isn't; one still queued when the cancellation is
    /// handled is withdrawn and never steps; one that stepped goes on, and only its caller stops
    /// waiting. A control input is always submitted and stepped. The caller gets
    /// `CancellationError`. A core replaying its mail stops the process on it: a replay can't
    /// place a cancellation, so a replayed core's calls use `ignoresCancel`.
    case cancelsCall
}

// MARK: - Time

/// An instant on the core's clocks: signed nanoseconds since the process's origin, so a
/// difference can be negative. Every production clock measures from one origin per process,
/// captured once, so an instant a machine stored stays meaningful under a replaced core or a
/// second clock. A test clock starts at zero and is never mixed with a production one.
///
/// The arithmetic saturates at `Int64`'s range instead of wrapping (#791): `now + .seconds(.max)`
/// is the latest instant (a timer that never fires, not one in the past), and the difference of
/// two instants never has the wrong sign.
public struct TurnInstant: Hashable, Comparable, Sendable {
    public let nanoseconds: Int64

    @inlinable public init(nanoseconds: Int64) { self.nanoseconds = nanoseconds }

    @inlinable public static func < (lhs: TurnInstant, rhs: TurnInstant) -> Bool {
        lhs.nanoseconds < rhs.nanoseconds
    }

    /// `lhs + rhs` in whole nanoseconds (the duration truncated toward zero), clamped at
    /// `Int64`'s range. The sum is taken in `Int128`, so a negative instant plus a duration just
    /// past the range lands exactly, below the end.
    @inlinable public static func + (lhs: TurnInstant, rhs: Duration) -> TurnInstant {
        TurnInstant(nanoseconds: clamped(Int128(lhs.nanoseconds) + rhs.attoseconds / 1_000_000_000))
    }

    /// `lhs - rhs`, clamped at `Int64` nanoseconds: its sign always agrees with the order.
    @inlinable public static func - (lhs: TurnInstant, rhs: TurnInstant) -> Duration {
        .nanoseconds(TurnInstant.clamped(Int128(lhs.nanoseconds) - Int128(rhs.nanoseconds)))
    }

    /// `wide` clamped at `Int64`'s range.
    @inlinable static func clamped(_ wide: Int128) -> Int64 {
        if wide > Int128(Int64.max) { return .max }
        if wide < Int128(Int64.min) { return .min }
        return Int64(wide)
    }

    /// The process's origin for production clocks, captured on first use.
    public static let processOrigin = ContinuousClock.now

    /// The continuous clock's instant, measured from the process's origin.
    public init(_ instant: ContinuousClock.Instant) {
        self.init(nanoseconds: (instant - Self.processOrigin).turnNanoseconds)
    }

    /// This instant on the continuous clock.
    public var continuous: ContinuousClock.Instant {
        Self.processOrigin + .nanoseconds(nanoseconds)
    }
}

extension Duration {
    /// Whole nanoseconds (truncated toward zero), saturating at `Int64`'s range. Read from
    /// `attoseconds` (an `Int128`): `components` converts its seconds to `Int64`, which traps for
    /// a duration past `Int64.max` seconds.
    @inlinable var turnNanoseconds: Int64 {
        let nanoseconds = attoseconds / 1_000_000_000
        if nanoseconds > Int128(Int64.max) { return .max }
        if nanoseconds < Int128(Int64.min) { return .min }
        return Int64(nanoseconds)
    }
}

/// The clock a core reads and sleeps on. Injected, with no default: a production adopter passes
/// `SystemTurnClock`, which measures from `TurnInstant.processOrigin` and sleeps with a safe
/// sleep; a test passes one it drives by hand.
public protocol TurnClock: Sendable {
    var now: TurnInstant { get }
    /// Returns once `now` has reached `instant`, never earlier unless its task is cancelled: the
    /// core fires what is due at the instant it slept until without reading the clock again. A
    /// cancelled sleep may return at once. A core has one current sleep; sleeps it superseded may
    /// still be finishing, and their returns do nothing.
    func sleep(until instant: TurnInstant) async
}
