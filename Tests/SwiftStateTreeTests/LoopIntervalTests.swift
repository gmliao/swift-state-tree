// Tests/SwiftStateTreeTests/LoopIntervalTests.swift
//
// MF2 (Review on #1445): a loop's next instant is placed in one step, whatever the gap and the
// interval, and a loop interval under one nanosecond is refused where the land is registered.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns

struct LoopIntervalTests {
    @Test("MF2: a 1 ns interval with the clock 10^9 intervals ahead places the next instant in one step", .timeLimit(.minutes(1)))
    func oneNanosecondFarBehind() {
        let next = KeeperModel.nextLoopInstant(after: TurnInstant(nanoseconds: 0), interval: .nanoseconds(1), now: TurnInstant(nanoseconds: 1_000_000_000_000_000))
        #expect(next == TurnInstant(nanoseconds: 1_000_000_000_000_001), "\(next.nanoseconds)")
    }

    @Test("MF2: a zero interval reaching the schedule (a keeper built without the registration check) still returns, one nanosecond past now", .timeLimit(.minutes(1)))
    func zeroIntervalReturns() {
        let next = KeeperModel.nextLoopInstant(after: TurnInstant(nanoseconds: 5), interval: .zero, now: TurnInstant(nanoseconds: 7))
        #expect(next == TurnInstant(nanoseconds: 8), "\(next.nanoseconds)")
    }

    @Test("MF2: the skip keeps the grid: the first instant one or more whole intervals after x that is past now")
    func skipKeepsTheGrid() {
        let at = { (x: Int64, interval: Duration, now: Int64) in
            KeeperModel.nextLoopInstant(after: TurnInstant(nanoseconds: x), interval: interval, now: TurnInstant(nanoseconds: now)).nanoseconds
        }
        #expect(at(0, .nanoseconds(10), 0) == 10)
        #expect(at(0, .nanoseconds(10), 9) == 10)
        #expect(at(0, .nanoseconds(10), 10) == 20)
        #expect(at(0, .nanoseconds(10), 35) == 40)
        #expect(at(100, .milliseconds(10), 100) == 100 + 10_000_000)
    }

    @Test("MF2: a Tick or StateSync interval under one nanosecond is refused at registration, each named")
    func nonPositiveIntervalsRefused() throws {
        let land = Land("loop-interval-zero", using: LoopIntervalState.self) {
            Rules {}
            Lifetime {
                Tick(every: .zero) { _, _ in }
                StateSync(every: .nanoseconds(-5)) { _, _ in }
            }
        }
        let error = try #require(throws: LandRegistrationError.self) {
            try land.validateForRegistration(context: .encodingIndependent)
        }
        #expect(error.loopIntervals.count == 2, "\(error.loopIntervals)")
        #expect(error.loopIntervals.contains { $0.hasPrefix("Tick(every:") })
        #expect(error.loopIntervals.contains { $0.hasPrefix("StateSync(every:") })
        #expect(error.description.contains("shorter than one nanosecond"), "\(error.description)")
    }

    @Test("MF2: positive intervals pass the registration's loop row")
    func positiveIntervalsPass() throws {
        let land = Land("loop-interval-ok", using: LoopIntervalState.self) {
            Rules {}
            Lifetime {
                Tick(every: .nanoseconds(1)) { _, _ in }
                StateSync(every: .milliseconds(50)) { _, _ in }
            }
        }
        try land.validateForRegistration(context: .encodingIndependent)
    }
}

@StateNodeBuilder
struct LoopIntervalState: StateNodeProtocol {
    @Sync(.broadcast) var ticks: Int = 0
    init() {}
}
