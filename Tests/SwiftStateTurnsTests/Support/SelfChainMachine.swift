import Foundation
import SwiftStateTurns

// The self-rescheduling chains of #1076 (plan `Notes/plans/2026-12-05-core-fairness-beyond-workers.md`,
// §2), as a test fixture: one machine whose chain reschedules itself through one path per run,
// with no effect worker. It is the plan's probe harness (`2026-12-05-core-fairness-probes.swift`)
// moved into the test target.
//
// - B1 `.afterBatch`: a follow-up re-armed by each step (`continueBatch`).
// - B2 `.selfQueue`: a successor queued behind the chain's own unheld key.
// - C `.dueTimer`: a timer armed at `turn.now` by each step (the sleeper's wake).
// - D `.selfMail`: mail the actor's `flush` posts to its own core (the mailbox's wakes).
//
// Each reschedules through a job on the actor. The loops inside one entry (E, E2, E3) are #1088's
// and stay in the probe file.

@PlainData
struct SelfChainMachine: TurnMachine {
    @PlainData
    enum Via: Sendable, Equatable, CustomStringConvertible {
        case afterBatch
        case selfQueue
        case dueTimer
        case selfMail

        var description: String {
            switch self {
            case .afterBatch: "afterBatch"
            case .selfQueue: "selfQueue"
            case .dueTimer: "dueTimer"
            case .selfMail: "selfMail"
            }
        }
    }

    enum Input: Sendable {
        case start(cap: Int, via: Via)
        case stepped
        case stop
    }

    enum Effect: Sendable {
        case none
    }

    @PlainData
    enum StopCause: Sendable, Equatable {
        case stop
        case cap
    }

    @PlainData
    enum Out: Sendable, Equatable {
        /// The chain's first step: the actor opens `started`.
        case first
        /// Every step on the flush-driven paths: the actor's `flush` posts the next.
        case next(Via)
        /// The chain's first terminal transition, emitted in that step before its key ends: the
        /// actor's flush records it (`ChainOracle`).
        case terminal(StopCause)
    }

    typealias Output = Out
    typealias Key = String
    typealias Reply = Int
    typealias FollowUpSlot = Int
    typealias Mail = Int

    static let chainKey = "chain"

    var steps: Int = 0
    var cap: Int = 0
    var via: Via = .afterBatch
    var stopped: StopCause?
    var starter: InputID?

    init() {}

    func inputPolicy(for input: Input) -> InputPolicy<Key> { .normal(waitsFor: nil, belongsTo: nil) }

    mutating func handle(_ input: Input, _ turn: inout Turn<SelfChainMachine>) {
        switch input {
        case .start(let cap, let via):
            self.cap = cap
            self.via = via
            starter = turn.input
            if let stopped { end(stopped, &turn); return }
            _ = turn.start(Self.chainKey)
            advance(&turn)
        case .stepped:
            advance(&turn)
        case .stop:
            if stopped == nil { end(.stop, &turn) }
        }
    }

    mutating func handleMail(_ mail: Int, _ turn: inout MailTurn<SelfChainMachine>) {
        guard stopped == nil else { return }
        steps += 1
        if steps == 1 { turn.emit(.first, for: Self.chainKey) }
        guard steps < cap else {
            stopped = .cap
            turn.emit(.terminal(.cap), for: Self.chainKey)
            if let starter { turn.reply(to: starter, .success(steps)) }
            turn.end(Self.chainKey)
            return
        }
        turn.emit(.next(via), for: Self.chainKey)
    }

    /// One step of the chain, then its successor through `via`.
    private mutating func advance(_ turn: inout Turn<SelfChainMachine>) {
        guard stopped == nil else { return }
        steps += 1
        if steps == 1 { turn.emit(.first, for: Self.chainKey) }
        guard steps < cap else {
            end(.cap, &turn)
            return
        }
        switch via {
        case .afterBatch:
            _ = turn.followUp(.stepped, 0, of: Self.chainKey, .afterBatch)
        case .selfQueue:
            // Nothing holds the chain's key: the input is releasable at once (Turn.swift:207–209).
            _ = turn.queue(.stepped, behind: Self.chainKey)
        case .dueTimer:
            turn.timer(at: turn.now, for: Self.chainKey, .stepped)
        case .selfMail:
            turn.emit(.next(via), for: Self.chainKey)
        }
    }

    private mutating func end(_ cause: StopCause, _ turn: inout Turn<SelfChainMachine>) {
        stopped = cause
        turn.emit(.terminal(cause), for: Self.chainKey)
        if let starter { turn.reply(to: starter, .success(steps)) }
        turn.end(Self.chainKey)
    }
}

/// Runs `SelfChainMachine` on the system clock with a mailbox. `started` opens at the chain's first
/// output's flush, so a task that waits on it runs only beside a running chain. The oracle's
/// deadline is published there too, from the chain's first committed step.
actor SelfChainActor: TurnActor {
    let core: TurnCore<SelfChainMachine>
    nonisolated let mailbox: TurnMailbox<Int>?
    nonisolated let started = ChainStarted()
    nonisolated let oracle: ChainOracle

    init(window: Duration = .milliseconds(20)) {
        self.oracle = ChainOracle(window: window)
        let core = TurnCore(SelfChainMachine(), queueLimit: 64, maxReleasesPerBatch: 16, clock: SystemTurnClock(), mailboxCapacity: 8)
        self.core = core
        self.mailbox = core.mailbox
    }

    @concurrent nonisolated func perform(_ effect: SelfChainMachine.Effect) async -> SelfChainMachine.Input? {
        nil
    }

    func flush(_ outputs: consuming [SelfChainMachine.Out]) {
        for output in outputs {
            switch output {
            case .first:
                oracle.publishDeadline()
                started.open()
            case .next(let via):
                switch via {
                case .selfMail: _ = post(1)
                case .afterBatch, .selfQueue, .dueTimer: break
                }
            case .terminal(let cause):
                oracle.noteTerminal(cause)
            }
        }
    }

    var steps: Int { core.read { $0.steps } }
    var stopped: SelfChainMachine.StopCause? { core.read { $0.stopped } }
    var continuationJobs: Int { core.stats.continuationJobs }
    /// The core's own jobs that yielded at their start (`TurnCore.ownJobYieldBudget`).
    var ownJobYields: Int { core.ownJobYieldsForTesting }
    /// The core's own jobs started, per site.
    var ownJobStarts: OwnJobStarts { core.ownJobStartsForTesting }
}

/// The deadline-against-the-cap oracle of #1076's stop tests (plan §4, step 1): four instants on
/// one clock, under one lock, frozen at the chain's first terminal transition.
/// - `deadline`: one absolute instant, `window` after the chain's first committed step (its first
///   output's flush), so it can't expire before the chain starts.
/// - `stopSent`: just before the stopper's hop to the actor ("send attempted").
/// - `capped` / `stopStepped`: in the terminal step's flush, whichever ended the chain.
final class ChainOracle: @unchecked Sendable {
    struct Snapshot: Sendable {
        var deadline: ContinuousClock.Instant?
        var stopSent: ContinuousClock.Instant?
        var capped: ContinuousClock.Instant?
        var stopStepped: ContinuousClock.Instant?
    }

    let window: Duration
    private let lock = NSLock()
    private var current = Snapshot()
    private var terminal = false

    init(window: Duration) { self.window = window }

    var snapshot: Snapshot { lock.withLock { current } }

    func publishDeadline() {
        lock.withLock { if current.deadline == nil { current.deadline = .now + window } }
    }

    func noteStopSent() {
        lock.withLock { if !terminal, current.stopSent == nil { current.stopSent = .now } }
    }

    func noteTerminal(_ cause: SelfChainMachine.StopCause) {
        lock.withLock {
            guard !terminal else { return }
            terminal = true
            switch cause {
            case .cap: current.capped = .now
            case .stop: current.stopStepped = .now
            }
        }
    }
}
