// Tests/SwiftStateTreeTests/EmptyRoomTimerLeaveInFlightTests.swift
//
// #1167: the empty-room timer decided on `players.isEmpty`, and a player whose leave is still in
// its OnLeave resolvers is already out of `players`. Two players leave close together; the
// timer the second-to-last leave's end armed fired while the other leave's resolver still ran,
// the land drained, and that OnLeave was dropped while its `leave` returned success.
// The resolver is held by a `TestGate` and the firing at `.destroyTimerFired`, never by timing.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct LeaveInFlightState: StateNodeProtocol {
    /// The players whose OnLeave ran, in order.
    @Sync(.broadcast)
    var left: [String] = []

    public init() {}
}

@PlainData
struct LeaveInFlightResolverOutput: ResolverOutput {
    let value: Int
}

/// One gate per land: an OnLeave resolver of a client named in `held` waits on it.
private final class LeaveInFlightBox: @unchecked Sendable {
    let gate = TestGate()
    private let lock = NSLock()
    private var heldClients: Set<String> = []
    var held: Set<String> { get { lock.withLock { heldClients } } set { lock.withLock { heldClients = newValue } } }
}

private enum LeaveInFlightBoxes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var boxes: [String: LeaveInFlightBox] = [:]
    static func box(for landID: String) -> LeaveInFlightBox {
        lock.withLock {
            if let box = boxes[landID] { return box }
            let box = LeaveInFlightBox()
            boxes[landID] = box
            return box
        }
    }
}

struct LeaveInFlightResolver: ContextResolver {
    typealias Output = LeaveInFlightResolverOutput

    static func resolve(ctx: ResolverContext) async throws -> LeaveInFlightResolverOutput {
        let box = LeaveInFlightBoxes.box(for: ctx.landID)
        if box.held.contains(ctx.clientID.rawValue) {
            await box.gate.arrive()
        }
        return LeaveInFlightResolverOutput(value: 0)
    }
}

/// `DestroyWhenEmpty(after: 10 s)` on `clock` (#1446: the timer is the core's key, fired by
/// advancing the clock), its OnLeave behind a resolver; tickless unless `tick` (a one-hour
/// tick the case steps by hand).
private func makeKeeper(_ clock: HeldTurnClock, tick: Bool = false) -> (LandKeeper<LeaveInFlightState>, LeaveInFlightBox) {
    let landID = "leave-in-flight:\(UUID().uuidString)"
    let definition = Land("leave-in-flight-test", using: LeaveInFlightState.self) {
        Rules {
            OnLeave(resolvers: LeaveInFlightResolver.self) { state, _, ctx in
                state.left.append(ctx.playerID.rawValue)
            }
        }
        if tick {
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
                DestroyWhenEmpty(after: .seconds(10)) { _, _ in }
            }
        } else {
            Lifetime { DestroyWhenEmpty(after: .seconds(10)) { _, _ in } }
        }
    }
    let keeper = onHeldClock(clock) {
        LandKeeper<LeaveInFlightState>(
            definition: definition,
            initialState: LeaveInFlightState(),
            autoStartLoops: false,
            landID: landID
        )
    }
    return (keeper, LeaveInFlightBoxes.box(for: landID))
}

@Suite("The empty-room timer waits for the leaves in flight (#1167)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct EmptyRoomTimerLeaveInFlightTests {
    @Test("a firing while another leave's OnLeave resolver runs drains nothing; that OnLeave applies, then the timer starts over and drains")
    func firingWaitsForLeaveInFlight() async throws {
        let clock = HeldTurnClock()
        let (keeper, box) = makeKeeper(clock)
        defer { box.gate.open() }
        box.held = ["c2"]
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) }

        // p2 leaves first and parks in its OnLeave resolver.
        let p2Leave = Task { try await keeper.leave(playerID: PlayerID("p2"), clientID: ClientID("c2")) }
        #expect(await box.gate.waitForArrivals(1), "p2's OnLeave resolver is held")
        // p1 leaves; no player is left, so its end arms the timer.
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"))
        #expect(await keeper.currentState().left == ["p1"])
        // The firing, while p2's resolver is held.
        try await fireDestroyTimerExpectingNoDrain(keeper, clock)
        #expect(!keeper.isDraining, "the timer drained the land while p2's leave was in flight")

        // p2's resolver ends: its OnLeave applies and its leave succeeds.
        box.gate.open()
        try await p2Leave.value
        #expect(await keeper.currentState().left.sorted() == ["p1", "p2"])

        // The ignored firing is spent: p2's end starts the timer over, with the full delay from
        // that step (plan row e5), and it drains.
        #expect(await keeper.destroyDeadlineForTesting() == clock.now + .seconds(10), "the leave's end re-arms the timer")
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
        #expect(keeper.isDraining)
        #expect(await keeper.destroyTimerFiresForTesting() == 2)
    }

    /// On a tick land a leave stays in flight from its append until the tick that applies its
    /// OnLeave. The timer the last append armed fires in that window and does nothing; the
    /// apply ends the leaves and starts the timer over (`rearmDestroyAfterIgnoredFiring` in
    /// `applyInputs`).
    @Test("tick land: a firing while the OnLeave inputs wait for their tick drains nothing; the tick applies them and starts the timer over")
    func tickLandFiringWaitsForTheLeavesTick() async throws {
        let clock = HeldTurnClock()
        let (keeper, box) = makeKeeper(clock, tick: true)
        defer { box.gate.open() }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) }
        await keeper.stepTickOnce()

        try await keeper.leave(playerID: PlayerID("p2"), clientID: ClientID("c2"))
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"))
        #expect(await keeper.currentState().left.isEmpty, "control: the OnLeave inputs wait for a tick")
        try await fireDestroyTimerExpectingNoDrain(keeper, clock)
        #expect(!keeper.isDraining, "the timer drained the land with two OnLeave inputs queued")

        await keeper.stepTickOnce()
        #expect(await keeper.currentState().left == ["p2", "p1"])
        try #require(await keeper.destroyDeadlineForTesting() != nil, "the OnLeave apply didn't start the timer over")
        // The recipe waits for the drain's start before its end: `waitUntilDrained` answers at
        // once while no drain is requested (#614).
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
        #expect(keeper.isDraining)
    }

    @Test("a leave whose OnLeave a drain drops during its resolvers throws landClosed, not success")
    func leaveDroppedByDrainThrows() async throws {
        let (keeper, box) = makeKeeper(HeldTurnClock())
        defer { box.gate.open() }
        box.held = ["c1"]
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        let leave = Task { try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1")) }
        #expect(await box.gate.waitForArrivals(1), "p1's OnLeave resolver is held")
        let shutdown = Task { await keeper.forceShutdown() }
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrainStartedForTesting() }) {
            Issue.record("the shutdown never started the drain")
        }
        box.gate.open()
        await #expect(throws: LandInputRejection.landClosed) { try await leave.value }
        _ = await shutdown.value
        #expect(await keeper.currentState().left.isEmpty)
    }
}
