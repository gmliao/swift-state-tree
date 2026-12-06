import SwiftStateTurns

/// A machine whose every step launches the next worker: a chain with no suspension of its own
/// (a worker that returns at once), until `.stop` or `cap` steps. The chain runs on effect
/// workers (`turn.run`, the actor's `launch`) or on `.afterWork` follow-up gates
/// (`launchGate`). `.start`'s caller is answered with the step count when the chain ends. The
/// first step emits `firstStep`.
@PlainData
struct LaunchChainMachine: TurnMachine {
    @PlainData
    enum Via: Sendable, Equatable {
        case effect
        case followUp
    }

    enum Input: Sendable {
        case start(cap: Int, via: Via)
        case stepped
        case stop
    }

    enum Effect: Sendable {
        /// An effect worker: returns `.stepped`.
        case step
        /// A follow-up gate: returns nothing; its follow-up's `.stepped` steps.
        case gate
    }

    @PlainData
    enum StopCause: Sendable, Equatable {
        case stop
        case cap
    }

    typealias Output = Int
    typealias Key = String
    typealias Reply = Int
    typealias FollowUpSlot = Int

    static let chainKey = "chain"
    /// The output of the chain's first step.
    static let firstStep = 1
    /// The outputs of the chain's terminal step, at its cap or at `.stop` (#1076's oracle).
    static let cappedStep = 2
    static let stoppedStep = 3

    var steps: Int = 0
    var cap: Int = 0
    var via: Via = .effect
    var stopped: StopCause?
    var starter: InputID?

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<LaunchChainMachine>) {
        switch input {
        case .start(let cap, let via):
            self.cap = cap
            self.via = via
            starter = turn.input
            // A `.stop` that stepped first ends the chain before it starts.
            if let stopped { end(stopped, &turn); return }
            // The key is live on both paths: the first step's output and the follow-ups.
            _ = turn.start(Self.chainKey)
            next(&turn)
        case .stepped:
            guard stopped == nil else { return }
            steps += 1
            // The chain's first committed step: the actor's `flush` opens `started` on it.
            if steps == 1 { turn.emit(Self.firstStep, for: Self.chainKey) }
            guard steps < cap else {
                end(.cap, &turn)
                return
            }
            next(&turn)
        case .stop:
            if stopped == nil { end(.stop, &turn) }
        }
    }

    private func next(_ turn: inout Turn<LaunchChainMachine>) {
        switch via {
        case .effect: turn.run(.step)
        case .followUp: turn.followUp(.stepped, 0, of: Self.chainKey, .afterWork(.gate, deadline: nil))
        }
    }

    private mutating func end(_ cause: StopCause, _ turn: inout Turn<LaunchChainMachine>) {
        stopped = cause
        turn.emit(cause == .cap ? Self.cappedStep : Self.stoppedStep, for: Self.chainKey)
        if let starter { turn.reply(to: starter, .success(steps)) }
        starter = nil
    }
}
