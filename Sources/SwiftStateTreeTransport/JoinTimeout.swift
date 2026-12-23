// Sources/SwiftStateTreeTransport/JoinTimeout.swift
//
// The end-to-end join budget (#104). A join's land lookup, its wait in the land's membership
// queue, the keeper's join and, for an in-turn join, its flip together take at most
// `JOIN_TIMEOUT_MS` from the join request. The router times out the phases before the
// admission; the adapter's flip waiter gets what is left of the budget.

import Foundation
import Logging
import SwiftStateTree

/// The join budget, read once from the environment.
enum JoinTimeoutConfig {
    /// `JOIN_TIMEOUT_MS` (default 12000, below the CLI's 15 s join timeout so the client hears
    /// the error first); `nil` when 0 (disabled). A negative or non-integer value gives the
    /// default.
    static let budget: Duration? = parseBudget(environment: ProcessInfo.processInfo.environment)

    /// Tests only: replaces `budget` for joins started in this task and its children (#1536);
    /// `.zero` disables it. The test targets' `.joinBudgetOff` trait sets it for a suite. The
    /// router's attempt budget and the adapter's flip-wait fallback both read it through
    /// `currentBudget`. Set only from Tests/ (`JoinBudgetOffTraitTests` checks Sources).
    @TaskLocal static var budgetOverrideForTesting: Duration?

    /// The join budget in effect for a join started now: the test override, else `budget`.
    static var currentBudget: Duration? {
        guard let override = budgetOverrideForTesting else { return budget }
        return override == .zero ? nil : override
    }

    /// `JOIN_FLIP_TIMEOUT_MS`, deprecated: when set, it still caps the flip wait inside the
    /// budget. `nil` when unset.
    static let deprecatedFlipTimeout: Duration? = parseDeprecatedFlipTimeout(environment: ProcessInfo.processInfo.environment)

    static func parseBudget(environment: [String: String]) -> Duration? {
        let milliseconds = EnvHelpers.getEnvInt(key: TransportEnvKeys.joinTimeoutMs, defaultValue: 12_000, environment: environment)
        switch milliseconds {
        case 0: return nil
        case ..<0: return .milliseconds(12_000)
        default: return .milliseconds(milliseconds)
        }
    }

    static func parseDeprecatedFlipTimeout(environment: [String: String]) -> Duration? {
        guard environment[TransportEnvKeys.joinFlipTimeoutMs] != nil else { return nil }
        let milliseconds = EnvHelpers.getEnvInt(key: TransportEnvKeys.joinFlipTimeoutMs, defaultValue: 10_000, environment: environment)
        return .milliseconds(max(1, milliseconds))
    }

    private static let deprecationWarned = NSLock()
    nonisolated(unsafe) private static var didWarnDeprecation = false

    /// Logs once per process that `JOIN_FLIP_TIMEOUT_MS` is deprecated, if it is set.
    static func warnIfDeprecatedKeySet(_ logger: Logger) {
        guard deprecatedFlipTimeout != nil else { return }
        let first = deprecationWarned.withLock { () -> Bool in
            defer { didWarnDeprecation = true }
            return !didWarnDeprecation
        }
        guard first else { return }
        logger.warning("JOIN_FLIP_TIMEOUT_MS is deprecated and will be removed: set JOIN_TIMEOUT_MS, the end-to-end join budget (it now only caps the flip wait inside that budget)")
    }

    /// How long an in-turn join admitted now waits for its flip: what is left of the budget,
    /// capped by the deprecated key. `nil`: no deadline.
    static func flipWait(
        deadline: ContinuousClock.Instant?,
        now: ContinuousClock.Instant = .now,
        cap: Duration? = deprecatedFlipTimeout
    ) -> Duration? {
        let remaining = deadline.map { max(.zero, $0 - now) }
        switch (remaining, cap) {
        case let (remaining?, cap?): return min(remaining, cap)
        case let (remaining?, nil): return remaining
        case let (nil, cap): return cap
        }
    }
}

/// The phase a join was in when its budget ran out (#104).
public enum JoinTimeoutPhase: String, Sendable, CaseIterable {
    /// Looking up the land, or creating it.
    case landLookup
    /// Bound to the land, before the adapter admitted it: the land's membership queue and the
    /// keeper's join (CanJoin, its resolvers, OnJoin's resolvers).
    case admission
    /// Admitted in a turn, waiting for its flip (#69).
    case flip

    /// The phase as the client's error and the log name it.
    var phrase: String {
        switch self {
        case .landLookup: "during land lookup"
        case .admission: "waiting for admission"
        case .flip: "waiting for the flip"
        }
    }

    /// The error message the client gets.
    var message: String { "Join timed out \(phrase)" }
}

/// Process-wide counts of timed-out joins, by phase (#104). The transport profiler reads them.
public final class JoinTimeoutMetrics: @unchecked Sendable {
    public static let shared = JoinTimeoutMetrics()

    private let lock = NSLock()
    private var counts: [JoinTimeoutPhase: Int] = [:]

    package init() {}

    /// Timed-out joins so far, by phase (every phase present).
    public var snapshot: [JoinTimeoutPhase: Int] {
        lock.withLock {
            Dictionary(uniqueKeysWithValues: JoinTimeoutPhase.allCases.map { ($0, counts[$0, default: 0]) })
        }
    }

    func noteTimedOut(_ phase: JoinTimeoutPhase) {
        lock.withLock { counts[phase, default: 0] += 1 }
    }
}

/// What the adapter tells the router about one join attempt, as set-once flags under one lock.
///
/// `ended` (#242): the attempt was ended before its admission ran. The router
/// creates one per attempt and hands it to the admission (`admitJoin`). It is marked when the
/// budget's timeout ends the admission (by the adapter, in the segment of its decision,
/// `endJoinBeforeAdmission`) and when the session disconnects (by the router). The admission
/// reads it when it runs in the membership queue, before the keeper's join. Unlike the adapter's bounded `endedSessions`, it can't be evicted, and it
/// lives exactly as long as the admission that reads it.
///
/// `flipped` (#867): an in-turn join flipped. The adapter marks it in the flip's segment, before
/// the JoinResponse is enqueued; the router reads it, because its own phase learns of the flip
/// later (its flip wait resumes in a Task of its own), while the client already holds the
/// response and may send another join.
///
/// `keeperJoinStarted` (#860): the admission passed its checks and called the keeper's join.
/// The adapter marks it in the segment of those checks. From then on the keeper's outcome is
/// the attempt's answer, even once the join has returned and the adapter no longer expects the
/// admission: `endJoinBeforeAdmission` reads it, so a timer that runs before the router resumes
/// can't take a finished join for one never started.
/// A join attempt's stage (#546 B3-3d 1c): see `JoinAttemptEnd.advance(to:)`.
enum JoinAttemptStage: Sendable, Hashable {
    /// The start is reading the transport ledger; no keeper join yet.
    case ledgerRead
    /// The keeper join is about to start, or has (set just before `makeJoin`).
    case keeperStarted
    /// The adapter admitted the join (the record's `.admitted`), while the keeper finishes it.
    case admitted
    /// The keeper join's outcome (a return or a throw) was published.
    case outcomeReceived
    /// The answer's step consumed the outcome.
    case answerConsumed
    /// The budget expired during the ledger read: the expiry owns the timeout's answer.
    case timedOut

    /// The legal transitions; every exit before the keeper starts reaches `answerConsumed`.
    func canAdvance(to next: JoinAttemptStage) -> Bool {
        switch (self, next) {
        case (.ledgerRead, .keeperStarted), (.ledgerRead, .timedOut), (.ledgerRead, .answerConsumed),
             (.keeperStarted, .admitted), (.keeperStarted, .outcomeReceived),
             (.admitted, .outcomeReceived),
             (.outcomeReceived, .answerConsumed),
             (.timedOut, .answerConsumed):
            return true
        default:
            return false
        }
    }
}

/// The budget's expiry decision (`JoinAttemptEnd.expire()`), which the adapter's
/// `.joinBudgetExpired` step answers and `answerJoinBudget` maps to its answer to the router.
package enum JoinExpiryDecision: Sendable, Equatable {
    /// At `ledgerRead`: timed out and ended; the expiry sends the timeout's frame and close.
    case timedOut
    /// At `keeperStarted`: ended; the caller posts the void mail, and the handler answers.
    case voided
    /// Nothing decided: the join is the handler's, or another ender's. `ensureWake`: the stage
    /// is `keeperStarted` with `ended` already set, so the caller ensures the void's wake.
    case leftToHandler(ensureWake: Bool)
}

/// A close as a join's answer: who makes it.
enum JoinCloseAnswer: Sendable, Equatable {
    /// The server closed the connection already (a final frame, a lag close, the writer's ceiling, a
    /// takeover): the router adds nothing.
    case made
    /// The router closes the connection, with this close: the land failed after it had admitted the
    /// join (#1775). The land's own closes may miss the session, which the router unbinds when it
    /// answers. Where they don't, they carry the same code, and the later one finds no connection.
    case owed(SessionClose)
}

package final class JoinAttemptEnd: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    private var flipped = false

    var isFlipped: Bool { lock.withLock { flipped } }

    func markFlipped() { lock.withLock { flipped = true } }

    var isEnded: Bool { lock.withLock { ended } }

    /// The keeper inserted the join's entry: the join's commit point (#1097, I1), marked once
    /// in the segment of the insert. A join that is answered a cancel without this mark was
    /// voided before its own insert (a takeover's kick, applied before it parked, stays).
    private var inserted = false
    var isInserted: Bool { lock.withLock { inserted } }
    func markInserted() { lock.withLock { inserted = true } }

    func markEnded() { lock.withLock { ended = true } }

    // MARK: The lifecycle (#546 B3-3d 1c; plan "One lifecycle the budget reads")

    /// The attempt's stage, under this lock: `ledgerRead → keeperStarted → admitted →
    /// outcomeReceived → answerConsumed`, with a terminal `timedOut` reachable only from
    /// `ledgerRead`. `ended` stays a separate flag, which any ender can set. No production path
    /// moves to `answerConsumed` yet: the answer's step (`.joinAnswered`, #546 B3-3d 1c-2) does.
    private var lifecycle: JoinAttemptStage = .ledgerRead
    var stage: JoinAttemptStage { lock.withLock { lifecycle } }

    /// Moves the stage to `next` when that is a legal transition, under the lock; false (and
    /// no move) otherwise. Once `ended` is set it refuses `keeperStarted` and `admitted`, so the
    /// ended check and the move are one locked step, whoever set `ended`.
    @discardableResult
    func advance(to next: JoinAttemptStage) -> Bool {
        lock.withLock {
            guard lifecycle.canAdvance(to: next) else { return false }
            if ended, next == .keeperStarted || next == .admitted { return false }
            lifecycle = next
            return true
        }
    }

    /// The budget's expiry, one locked decision (rev 13, rev 14): it reads the stage and sets
    /// `ended` itself, never through `markEnded()` (this lock isn't recursive).
    /// - `ledgerRead`, not ended: `timedOut`, ended; the expiry owns the timeout's answer.
    /// - `keeperStarted`, not ended: ended; the caller posts the void mail after this returns.
    /// - `admitted` or later: nothing; the join is left to its handler.
    /// - `ended` already (another ender): nothing, but at `keeperStarted` the wake is ensured.
    func expire() -> JoinExpiryDecision {
        lock.withLock {
            if ended { return .leftToHandler(ensureWake: lifecycle == .keeperStarted) }
            switch lifecycle {
            case .ledgerRead:
                lifecycle = .timedOut
                ended = true
                return .timedOut
            case .keeperStarted:
                ended = true
                return .voided
            case .admitted, .outcomeReceived, .answerConsumed, .timedOut:
                return .leftToHandler(ensureWake: false)
            }
        }
    }

    /// The router's answer to this join if a newer join of its player supersedes it after its
    /// admission (#1443): the JOIN_DENIED frame, prebuilt by the router before the admission.
    /// The adapter, which decides that supersede's 4017 close, sends it as the session's last
    /// frame, in the same writer element as the close; the router answers the flip's
    /// `.superseded` without a send, since by then the transport has already dropped the session.
    private var superseded: Data?
    var supersededAnswer: Data? { lock.withLock { superseded } }
    func setSupersededAnswer(_ data: Data?) { lock.withLock { superseded = data } }

    /// The same for a retire (#1069): the host removed the player's keeper entry after the
    /// admission, and the adapter closes the session with 4018. Prebuilt at the same point.
    private var removed: Data?
    var removedAnswer: Data? { lock.withLock { removed } }
    func setRemovedAnswer(_ data: Data?) { lock.withLock { removed = data } }

    /// The key of the attempt's join start item (#1295), set once by `admitJoin` in the segment
    /// that submits the start's begin (#546 B3-2b): the budget's expiry ends that item, and no
    /// other start queued under the same session ID.
    private var itemKey: UInt64?
    var membershipItemKey: UInt64? { lock.withLock { itemKey } }
    func recordMembershipItemKey(_ key: UInt64) { lock.withLock { if itemKey == nil { itemKey = key } } }

    /// The close that answers this join instead of a frame (#1097, I1; #1775), set by the adapter
    /// before it resumes the join's caller or resolves its flip; the first one stays. The router
    /// reads it before it answers anything but a success, and then sends nothing and counts nothing.
    private var close: JoinCloseAnswer?
    var closeAnswer: JoinCloseAnswer? { lock.withLock { close } }
    func noteClose(_ answer: JoinCloseAnswer) { lock.withLock { if close == nil { close = answer } } }

    /// How the in-turn join's flip ended (#546 B3-3c): set once, by the adapter's flip waiter
    /// when it resolves, in the segment that resolves it.
    private var flipOutcome: Result<Void, JoinFlipError>?
    /// The router's answer to the flip's end, armed once the admission returned in turn. It
    /// runs once: at the flip's end, or at once when it is armed after the end.
    private var onFlipEnd: (@Sendable (Result<Void, JoinFlipError>) -> Void)?

    /// The adapter's flip waiter resolved with `outcome`: records it and runs the router's
    /// answer if it is armed. A second end changes nothing.
    func endFlip(_ outcome: Result<Void, JoinFlipError>) {
        let answer: (@Sendable (Result<Void, JoinFlipError>) -> Void)? = lock.withLock {
            guard flipOutcome == nil else { return nil }
            flipOutcome = outcome
            defer { onFlipEnd = nil }
            return onFlipEnd
        }
        answer?(outcome)
    }

    /// Arms the router's answer to the flip's end. Runs it at once when the flip has ended
    /// already (the waiter resolved between the admission's return and this call).
    func armFlipEnd(_ answer: @escaping @Sendable (Result<Void, JoinFlipError>) -> Void) {
        let ended: Result<Void, JoinFlipError>? = lock.withLock {
            // One answer per attempt: a second arm would drop the first one's answer.
            assert(onFlipEnd == nil, "the flip's answer is armed twice")
            if let flipOutcome { return flipOutcome }
            onFlipEnd = answer
            return nil
        }
        if let ended { answer(ended) }
    }
}
