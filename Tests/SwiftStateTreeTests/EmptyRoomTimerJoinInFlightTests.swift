// Tests/SwiftStateTreeTests/EmptyRoomTimerJoinInFlightTests.swift
//
// #954 5c (F1): on the join flow a tick land's join commits at the land's next tick, and only
// the commit puts its player in `players` and cancels the empty-room timer. The timer decided
// on `players`, the reservations and the leaves in flight, so a firing while the room's next
// player waited for its tick drained the land and refused that join `landClosed`. A live join
// attempt (`joinAttempts`, the join flow's table) now holds the room open, and the attempt's
// end starts an ignored firing over, as a reservation's and a leave's end do (#1097, #1167).
// The firing is held at `.destroyTimerFired` and the tick stepped by hand, never by timing.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct JoinInFlightTimerState: StateNodeProtocol {
    /// The players whose OnJoin ran, in order.
    @Sync(.broadcast)
    var joined: [String] = []

    public init() {}
}

/// Holds the destroy timers at `.destroyTimerFired`: the first arrival on `first`, every later
/// one on `later`.
private final class JoinInFlightTimerHolds: @unchecked Sendable {
    let first = TestGate()
    let later = TestGate()
    private let lock = NSLock()
    private var arrivals = 0

    func hold() async {
        let index = lock.withLock { () -> Int in
            arrivals += 1
            return arrivals
        }
        await (index == 1 ? first : later).arrive()
    }
}

/// A tick land (a one-hour tick the case steps by hand) with `DestroyWhenEmpty(after: 1 ms)`;
/// CanJoin refuses the player "refused".
private func makeKeeper() async -> (LandKeeper<JoinInFlightTimerState>, JoinInFlightTimerHolds) {
    let definition = Land("join-in-flight-timer-test", using: JoinInFlightTimerState.self) {
        Rules {
            CanJoin { _, session, _ in
                if session.playerID == "refused" { throw JoinError.roomIsFull }
                return .allow
            }
            OnJoin { state, ctx in
                state.joined.append(ctx.playerID.rawValue)
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
            DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in }
        }
    }
    let keeper = LandKeeper<JoinInFlightTimerState>(
        definition: definition,
        initialState: JoinInFlightTimerState(),
        autoStartLoops: false,
        landID: "join-in-flight-timer:\(UUID().uuidString)"
    )
    let holds = JoinInFlightTimerHolds()
    await keeper.installHolds { point in
        guard point == .destroyTimerFired else { return }
        await holds.hold()
    }
    return (keeper, holds)
}

/// An empty room with its timer armed: p0 joins and leaves, and the tick that applies the
/// leave arms the timer.
private func emptyRoomWithTimer(_ keeper: LandKeeper<JoinInFlightTimerState>) async throws -> Task<Void, Never> {
    try await joinSteppingTicksOnTickLand(keeper) {
        try await keeper.join(playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID("s0"))
    }
    try await keeper.leave(playerID: PlayerID("p0"), clientID: ClientID("c0"))
    await keeper.stepTickOnce()
    return try #require(await keeper.destroyTimerForTesting(), "the leave's apply arms the timer")
}

/// Begins `player`'s join without stepping a tick and waits until it arrived and settled: on
/// the join flow it then waits for the next tick.
private func beginJoin(_ keeper: LandKeeper<JoinInFlightTimerState>, _ player: String) async -> Task<Void, any Error> {
    let handle = keeper.makeJoin(
        session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID("c-\(player)"),
        sessionID: SessionID("s-\(player)"), services: LandServices(), admitThroughTransport: false)
    // Its place in the keeper's order (#1154 D3: the join's intake), then a settle.
    await handle.waitForIntake()
    #expect(await keeper.testPort.settle(within: testHangBound) == .settled)
    return Task {
        if case let .deny(reason) = try await handle.outcome().decision { throw JoinError.custom(reason ?? "join denied") }
    }
}

@Suite("The empty-room timer waits for the joins in flight (#954 5c)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct EmptyRoomTimerJoinInFlightTests {
    @Test("a firing while the room's next player waits for its tick drains nothing; the tick commits the join")
    func firingWaitsForJoinInFlight() async throws {
        let (keeper, holds) = await makeKeeper()
        defer { holds.first.open(); holds.later.open() }
        let timer = try await emptyRoomWithTimer(keeper)
        let join = await beginJoin(keeper, "p1")
        guard keeper.testPort.isTickLand else {
            // The drive path inserted p1 at once, which cancelled the timer: no firing comes.
            try await join.value
            #expect(!keeper.isDraining)
            return
        }

        // The firing, while p1's join waits for its tick.
        #expect(await holds.first.waitForArrivals(1))
        holds.first.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the timer never ended")
        }
        #expect(!keeper.isDraining, "the timer drained the land while p1's join was in flight")

        await keeper.stepTickOnce()
        try await join.value
        #expect(await keeper.currentState().joined == ["p0", "p1"])
        #expect(!keeper.isDraining)
    }

    @Test("a join refused at its tick ends its attempt, and the ignored firing starts over and drains once")
    func refusedJoinStartsTheTimerOver() async throws {
        let (keeper, holds) = await makeKeeper()
        defer { holds.first.open(); holds.later.open() }
        let timer = try await emptyRoomWithTimer(keeper)
        let join = await beginJoin(keeper, "refused")

        #expect(await holds.first.waitForArrivals(1))
        holds.first.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the timer never ended")
        }
        guard keeper.testPort.isTickLand else {
            // The drive path refused the join at once: nothing was in flight at the firing.
            #expect(keeper.isDraining)
            await #expect(throws: (any Error).self) { try await join.value }
            return
        }
        #expect(!keeper.isDraining, "the timer drained the land while the join was in flight")

        // The tick refuses the join; the attempt's end starts the spent firing over.
        await keeper.stepTickOnce()
        let refusal = await #expect(throws: JoinError.self) { try await join.value }
        #expect("\(String(describing: refusal))".contains("roomIsFull"), "\(String(describing: refusal))")
        try #require(await holds.later.waitForArrivals(1, within: .seconds(10)), "the refused join's end didn't start the timer over: the room is never destroyed")
        holds.later.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) {
            Issue.record("the drain never ended")
        }
        #expect(keeper.isDraining)
        #expect(await holds.later.waitForArrivals(2, within: .milliseconds(50)) == false, "the timer fired again after its drain")
    }
}
