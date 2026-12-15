// Tests/SwiftStateTreeTests/EmptyRoomTimerJoinInFlightTests.swift
//
// #954 5c (F1): on the join flow a tick land's join commits at the land's next tick, and only
// the commit puts its player in `players` and cancels the empty-room timer. The timer decided
// on `players`, the reservations and the leaves in flight, so a firing while the room's next
// player waited for its tick drained the land and refused that join `landClosed`. A live join
// attempt (`joinAttempts`, the join flow's table) now holds the room open, and the attempt's
// end starts an ignored firing over, as a reservation's and a leave's end do (#1097, #1167).
// The timer is the core's `.destroyTimer` key on a held clock (#1446): the case advances the
// clock to its deadline and steps the tick by hand, never by timing.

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

/// A tick land (a one-hour tick the case steps by hand) with `DestroyWhenEmpty(after: 10 s)` on
/// `clock`; CanJoin refuses the player "refused".
private func makeKeeper(_ clock: HeldTurnClock) -> LandKeeper<JoinInFlightTimerState> {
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
            DestroyWhenEmpty(after: .seconds(10)) { _, _ in }
        }
    }
    return onHeldClock(clock) {
        LandKeeper<JoinInFlightTimerState>(
            definition: definition,
            initialState: JoinInFlightTimerState(),
            autoStartLoops: false,
            landID: "join-in-flight-timer:\(UUID().uuidString)"
        )
    }
}

/// An empty room with its timer armed: p0 joins and leaves, and the tick that applies the
/// leave arms the timer.
private func emptyRoomWithTimer(_ keeper: LandKeeper<JoinInFlightTimerState>) async throws {
    try await joinSteppingTicksOnTickLand(keeper) {
        try await keeper.join(playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID("s0"))
    }
    try await keeper.leave(playerID: PlayerID("p0"), clientID: ClientID("c0"))
    await keeper.stepTickOnce()
    try #require(await keeper.destroyDeadlineForTesting() != nil, "the leave's apply arms the timer")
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

@Suite("The empty-room timer waits for the joins in flight (#954 5c)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct EmptyRoomTimerJoinInFlightTests {
    @Test("a firing while the room's next player waits for its tick drains nothing; the tick commits the join")
    func firingWaitsForJoinInFlight() async throws {
        let clock = HeldTurnClock()
        let keeper = makeKeeper(clock)
        try await emptyRoomWithTimer(keeper)
        let join = await beginJoin(keeper, "p1")
        guard keeper.testPort.isTickLand else {
            // The drive path inserted p1 at once, which ended the timer's key: no firing comes.
            try await join.value
            #expect(await keeper.destroyDeadlineForTesting() == nil)
            #expect(!keeper.isDraining)
            return
        }

        // The firing, while p1's join waits for its tick.
        try await fireDestroyTimerExpectingNoDrain(keeper, clock)
        #expect(!keeper.isDraining, "the timer drained the land while p1's join was in flight")

        await keeper.stepTickOnce()
        try await join.value
        #expect(await keeper.currentState().joined == ["p0", "p1"])
        #expect(!keeper.isDraining)
        #expect(await keeper.destroyDeadlineForTesting() == nil, "the committed join left a timer armed")
    }

    @Test("a join refused at its tick ends its attempt, and the ignored firing starts over and drains once")
    func refusedJoinStartsTheTimerOver() async throws {
        let clock = HeldTurnClock()
        let keeper = makeKeeper(clock)
        try await emptyRoomWithTimer(keeper)
        let join = await beginJoin(keeper, "refused")
        guard keeper.testPort.isTickLand else {
            // The drive path refused the join at once: nothing was in flight at the firing.
            try await fireDestroyTimerAndAwaitDrain(keeper, clock)
            #expect(keeper.isDraining)
            await #expect(throws: (any Error).self) { try await join.value }
            return
        }
        try await fireDestroyTimerExpectingNoDrain(keeper, clock)
        #expect(!keeper.isDraining, "the timer drained the land while the join was in flight")

        // The tick refuses the join; the attempt's end starts the spent firing over, with the
        // full delay from that step.
        await keeper.stepTickOnce()
        let refusal = await #expect(throws: JoinError.self) { try await join.value }
        #expect("\(String(describing: refusal))".contains("roomIsFull"), "\(String(describing: refusal))")
        let rearmed = try #require(await keeper.destroyDeadlineForTesting(), "the refused join's end didn't start the timer over: the room is never destroyed")
        #expect(rearmed == clock.now + .seconds(10))
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
        #expect(keeper.isDraining)
        #expect(await keeper.destroyTimerFiresForTesting() == 2)
        #expect(await keeper.destroyDeadlineForTesting() == nil, "a timer is armed after the drain")
    }
}
