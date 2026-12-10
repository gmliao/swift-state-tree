// Probe P-B22-1 (#546 B2-2, plan rev 0.4 §3.3): which entries into a turn core are allowed from
// flush, from a read and from a step. Run as a throwaway test in SwiftStateTurnsTests.

import Foundation
import Synchronization
import SwiftStateTurns
import Testing

final class B22Behavior: @unchecked Sendable {
    /// Called from inside a step (`.sendFromStep`): the actor's own send, re-entered.
    var fromStep: (() -> Void)?
}

@PlainData
@TurnMachine
struct B22Machine {
    enum Input: Sendable {
        case open
        case emit(String)
        case sendFromStep
    }
    @TurnKey
    enum Key: Hashable, Sendable { case room }
    enum Query: Sendable { case ask }
    typealias Effect = Never
    typealias Output = String
    typealias Reply = Int
    typealias Answer = Int
    typealias Behavior = B22Behavior

    var steps: Int = 0

    mutating func handle(_ input: Input, _ turn: inout Turn<B22Machine>) {
        steps += 1
        switch input {
        case .open:
            turn.start(.room)
        case .emit(let line):
            turn.emit(line, for: .room)
        case .sendFromStep:
            turn.behavior.fromStep?()
            turn.emit("after-send-from-step", for: .room)
        }
    }

    mutating func answer(_ query: Query, _ turn: inout Turn<B22Machine>) -> Int {
        steps += 1
        turn.emit("answered", for: .room)
        return steps
    }
}

actor B22Actor: TurnActor {
    let core: TurnCore<B22Machine>
    let behavior = B22Behavior()
    /// Every flushed line, with marks written by the probe's own calls inside flush.
    private(set) var log: [String] = []

    init() {
        core = TurnCore(machine: B22Machine(), behavior: behavior, queueLimit: 16, maxReleasesPerBatch: 16,
                        clock: SystemTurnClock())
    }

    @concurrent nonisolated func perform(_ effect: Never) async -> B22Machine.Input? {}

    func flush(_ outputs: consuming [String]) {
        for line in outputs {
            log.append(line)
            switch line {
            case "trigger-send":
                let before = core.read { $0.steps }
                send(.emit("sent-from-flush"))
                log.append("send returned; stepped during send: \(core.read { $0.steps } != before)")
            case "trigger-query":
                let answer = query(.ask)
                log.append("query answered \(answer); inSegment \(core.isInSegment)")
            case "trigger-read":
                let steps = core.read { $0.steps }
                log.append("read in flush: \(steps); reading after: \(core.isReading)")
            case "trigger-send-in-read":
                core.read { _ in send(.emit("sent-from-read-in-flush")) }
                log.append("send inside read inside flush returned")
            default:
                break
            }
        }
    }

    func start() {
        behavior.fromStep = { [unowned self] in
            self.assumeIsolated { actor in
                actor.send(.emit("sent-from-step"))
                actor.log.append("send from step returned; isStepping \(actor.core.isStepping)")
            }
        }
        send(.open)
    }
    func emit(_ line: String) { send(.emit(line)) }
    func sendFromStep() { send(.sendFromStep) }
    func nestedRead() -> Int { core.read { _ in core.read { $0.steps } } }
}

@Suite("P-B22-1 guard cells (throwaway)")
struct ProbeB22GuardCellsTests {
    @Test("send, query and read from flush; send from a step; nested read")
    func cells() async {
        let actor = B22Actor()
        await actor.start()
        for trigger in ["trigger-send", "trigger-query", "trigger-read", "trigger-send-in-read"] {
            await actor.emit(trigger)
            print("P-B22-1 [\(trigger)]", await actor.log)
        }
        await actor.sendFromStep()
        print("P-B22-1 [send-from-step]", await actor.log)
        print("P-B22-1 [nested read]", await actor.nestedRead())
    }
}
