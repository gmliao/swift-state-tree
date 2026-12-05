import SwiftStateTurns

/// A machine whose every result launches the next effect: a chain with no suspension of its own
/// (an effect that returns at once), until `.stop` or `cap` steps.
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

    init() {}

    mutating func handle(_ input: Input, _ turn: inout Turn<LaunchChainMachine>) {
        switch input {
        case .start(let cap):
            self.cap = cap
            turn.run(.step)
        case .stepped:
            guard stopped == nil else { return }
            steps += 1
            guard steps < cap else {
                stopped = .cap
                return
            }
            turn.run(.step)
        case .stop:
            if stopped == nil { stopped = .stop }
        }
    }
}
