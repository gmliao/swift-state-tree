// The machine for the timer and wait-timeout benches: the core's deadline paths (a machine
// timer armed, replaced and fired; the sleeper re-armed; a barrier wait with a timeout that
// fires, and one that is released first).

import SwiftStateTurns

@PlainData
@TurnMachine
struct TimerBenchMachine {
    enum Input: Sendable {
        case setup
        /// The timer's input.
        case fired
        /// Replaces key 0's timer with one at the same far instant: the old entry goes stale.
        case rearm
        /// Replaces key 0's timer with one a nanosecond earlier than the last: the earliest
        /// deadline moves, so the sleeper is re-armed.
        case rearmEarlier
        /// Arms key 0's timer for now: it is due at once.
        case armDue
        /// The caller waits on the barrier with a timeout 1 ns away: past by the time the driver
        /// arms it, so the sleeper returns at once (`DueClock` returns for an instant at or
        /// before now).
        case waitDue
        /// Releases and answers whoever waits, then the caller waits on the barrier with a
        /// timeout an hour away: each call ends the previous one's wait, whose timer goes stale.
        case swap
        /// Releases every waiter and answers it.
        case release
    }

    typealias Effect = Never
    typealias Output = Never
    typealias Key = Int
    typealias Reply = Int
    typealias BarrierKey = Int
    typealias BarrierPayload = Int

    var fired: Int
    /// The far instant the re-arm benches use, set at `setup`.
    var far: Int64

    func inputPolicy(for input: Input) -> InputPolicy<Int> {
        switch input {
        case .fired, .release: .control
        default: .normal(waitsFor: nil, belongsTo: nil)
        }
    }

    mutating func handle(_ input: Input, _ turn: inout Turn<TimerBenchMachine>) {
        switch input {
        case .setup:
            turn.start(0)
            far = turn.now.nanoseconds &+ 3_600_000_000_000
        case .fired:
            fired &+= 1
        case .rearm:
            turn.timer(at: TurnInstant(nanoseconds: far), for: 0, .fired)
        case .rearmEarlier:
            far &-= 1
            turn.timer(at: TurnInstant(nanoseconds: far), for: 0, .fired)
        case .armDue:
            turn.timer(at: turn.now, for: 0, .fired)
        case .waitDue:
            wait(.nanoseconds(1), &turn)
        case .swap:
            releaseAll(&turn)
            wait(.seconds(3600), &turn)
        case .release:
            releaseAll(&turn)
        }
    }

    mutating func releaseAll(_ turn: inout Turn<TimerBenchMachine>) {
        for released in turn.release(where: { _ in true }) {
            turn.reply(to: released.caller, .success(fired))
        }
    }

    /// Parks the caller; one the core doesn't register is answered at once. A wait that times
    /// out is answered by the default hook (`TurnError.timedOut`).
    mutating func wait(_ timeout: Duration, _ turn: inout Turn<TimerBenchMachine>) {
        guard let caller = turn.input else { return }
        if case .waiting = turn.wait(caller, on: 0, holding: 0, timeout: timeout) { return }
        turn.reply(to: caller, .success(fired))
    }
}
