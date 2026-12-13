// Tests/SwiftStateTreeTests/LoopIntervalTests.swift
//
// MF2 (Review on #1445): a loop's next instant is placed in one step, whatever the gap and the
// interval, and a loop interval under one nanosecond is refused where the land is registered.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTurns

struct LoopIntervalTests {
    @Test("MF2: a 1 ns interval with the clock 10^15 intervals ahead places the next instant in one step", .timeLimit(.minutes(2)))
    func oneNanosecondFarBehind() {
        let next = KeeperModel.nextLoopInstant(after: TurnInstant(nanoseconds: 0), interval: .nanoseconds(1), now: TurnInstant(nanoseconds: 1_000_000_000_000_000))
        #expect(next == TurnInstant(nanoseconds: 1_000_000_000_000_001), "\(next.nanoseconds)")
    }

    @Test("MF2: a zero interval reaching the schedule (a keeper built without the registration check) still returns, one nanosecond past now", .timeLimit(.minutes(2)))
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

    @Test("MF2 (B): a Duration past Int64.max seconds places the next instant without trapping, clamped at the end of time")
    func hugeIntervalClamps() {
        // `Duration.components` traps on it (SafeTaskSleepForTests); the sum doesn't.
        let huge = Duration.seconds(Int64.max) + .seconds(1)
        let next = KeeperModel.nextLoopInstant(after: TurnInstant(nanoseconds: 0), interval: huge, now: TurnInstant(nanoseconds: 0))
        #expect(next == TurnInstant(nanoseconds: Int64.max), "\(next.nanoseconds)")
    }

    @Test("MF2 (A): a directly built keeper whose loop interval is under one nanosecond fails its initialization with the registration error", arguments: [
        LoopIntervalCase.tick(.zero), .tick(.nanoseconds(-5)), .tick(.nanoseconds(1) / 2),
        .sync(.zero), .sync(.nanoseconds(-5)), .sync(.nanoseconds(1) / 2),
    ])
    func directKeeperRefusesTinyInterval(_ interval: LoopIntervalCase) async throws {
        let land = interval.land
        let keeper = LandKeeper<LoopIntervalState>(definition: land, initialState: LoopIntervalState(), autoStartLoops: false) // keeper-entry: allow MF2 (A)'s directly built keeper, the backstop's subject
        let failure = try await #require(throws: LandInitializationError.self, "the keeper initialized with \(interval)") {
            try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) // keeper-entry: allow the leave that throws the failed initialization, as ClientEventRegistrationTests' keeperFailure
        }
        let error = try #require(failure.underlying as? LandRegistrationError)
        #expect(error.loopIntervals.count == 1 && error.loopIntervals[0].hasPrefix(interval.prefix), "\(error.loopIntervals)")
        await keeper.forceShutdown()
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

    @Test("MF2: a positive interval under one nanosecond is refused at registration too")
    func subNanosecondIntervalRefused() throws {
        let land = Land("loop-interval-sub-ns", using: LoopIntervalState.self) {
            Rules {}
            Lifetime {
                Tick(every: .nanoseconds(1) / 2) { _, _ in }
            }
        }
        let error = try #require(throws: LandRegistrationError.self) {
            try land.validateForRegistration(context: .encodingIndependent)
        }
        #expect(error.loopIntervals.count == 1 && error.loopIntervals[0].hasPrefix("Tick(every:"), "\(error.loopIntervals)")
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

/// A loop and its interval, for MF2 (A)'s keeper rows.
enum LoopIntervalCase: Sendable, CustomStringConvertible {
    case tick(Duration)
    case sync(Duration)

    var prefix: String {
        switch self {
        case .tick: "Tick(every:"
        case .sync: "StateSync(every:"
        }
    }

    var description: String {
        switch self {
        case let .tick(d): "Tick(every: \(d))"
        case let .sync(d): "StateSync(every: \(d))"
        }
    }

    var land: LandDefinition<LoopIntervalState> {
        switch self {
        case let .tick(interval):
            Land("loop-interval-keeper-tick", using: LoopIntervalState.self) {
                Rules {}
                Lifetime { Tick(every: interval) { _, _ in } }
            }
        case let .sync(interval):
            Land("loop-interval-keeper-sync", using: LoopIntervalState.self) {
                Rules {}
                Lifetime { StateSync(every: interval) { _, _ in } }
            }
        }
    }
}
