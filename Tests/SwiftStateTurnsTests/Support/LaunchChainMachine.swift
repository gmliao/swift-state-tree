import SwiftStateTurns

/// A machine whose every result launches the next effect: a chain with no suspension of its own
/// (an effect that returns at once), until `.stop` or `cap` steps. `.start`'s caller is answered
/// with the step count when the chain ends.
@PlainData
struct LaunchChainMachine: TurnMachine {
    enum Input: Sendable {
        case start(cap: Int)
        case stepped
        case stop
    }

    enum Effect: Sendable {
        case step
    }

    @PlainData
    enum StopCause: Sendable, Equatable {
        case stop
        case cap
    }

    typealias Output = Int
    typealias Key = String
    typealias Reply = Int

    var steps: Int = 0
    var cap: Int = 0
    var stopped: StopCause?
    var starter: InputID?

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<LaunchChainMachine>) {
        switch input {
        case .start(let cap):
            self.cap = cap
            starter = turn.input
            // A `.stop` that stepped first ends the chain before it starts.
            if let stopped { end(stopped, &turn); return }
            turn.run(.step)
        case .stepped:
            guard stopped == nil else { return }
            steps += 1
            guard steps < cap else {
                end(.cap, &turn)
                return
            }
            turn.run(.step)
        case .stop:
            if stopped == nil { end(.stop, &turn) }
        }
    }

    private mutating func end(_ cause: StopCause, _ turn: inout Turn<LaunchChainMachine>) {
        stopped = cause
        if let starter { turn.reply(to: starter, .success(steps)) }
        starter = nil
    }
}
