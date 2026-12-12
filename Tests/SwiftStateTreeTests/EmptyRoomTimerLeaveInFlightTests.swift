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

/// Holds the destroy timers at `.destroyTimerFired`: the first arrival on `first`, every later
/// one on `later`.
private final class LeaveInFlightTimerHolds: @unchecked Sendable {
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

/// `DestroyWhenEmpty(after: 1 ms)`, its OnLeave behind a resolver; tickless unless `tick`
/// (a one-hour tick the case steps by hand).
private func makeKeeper(tick: Bool = false) async -> (LandKeeper<LeaveInFlightState>, LeaveInFlightBox, LeaveInFlightTimerHolds) {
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
                DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in }
            }
        } else {
            Lifetime { DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in } }
        }
    }
    let keeper = LandKeeper<LeaveInFlightState>(
        definition: definition,
        initialState: LeaveInFlightState(),
        autoStartLoops: false,
        landID: landID
    )
    let holds = LeaveInFlightTimerHolds()
    await keeper.installHolds { point in
        guard point == .destroyTimerFired else { return }
        await holds.hold()
    }
    return (keeper, LeaveInFlightBoxes.box(for: landID), holds)
}

@Suite("The empty-room timer waits for the leaves in flight (#1167)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct EmptyRoomTimerLeaveInFlightTests {
    @Test("a firing while another leave's OnLeave resolver runs drains nothing; that OnLeave applies, then the timer starts over and drains")
    func firingWaitsForLeaveInFlight() async throws {
        let (keeper, box, holds) = await makeKeeper()
        defer { box.gate.open(); holds.first.open(); holds.later.open() }
        box.held = ["c2"]
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) }

        // p2 leaves first and parks in its OnLeave resolver.
        let p2Leave = Task { try await keeper.leave(playerID: PlayerID("p2"), clientID: ClientID("c2")) }
        #expect(await box.gate.waitForArrivals(1), "p2's OnLeave resolver is held")
        // p1 leaves; no player is left, so its end arms the timer.
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"))
        #expect(await keeper.currentState().left == ["p1"])
        let timer = try #require(await keeper.destroyTimerForTesting(), "the last leave arms the timer")

        // The firing, while p2's resolver is held.
        #expect(await holds.first.waitForArrivals(1))
        holds.first.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the timer never ended")
        }
        #expect(!keeper.isDraining, "the timer drained the land while p2's leave was in flight")

        // p2's resolver ends: its OnLeave applies and its leave succeeds.
        box.gate.open()
        try await p2Leave.value
        #expect(await keeper.currentState().left.sorted() == ["p1", "p2"])

        // The ignored firing is spent: p2's end starts the timer over, and it drains.
        #expect(await holds.later.waitForArrivals(1), "the leave's end re-arms the timer")
        holds.later.open()
        // As in the row below: the drain's start is the event `isDraining` reads (#614).
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrainStartedForTesting() }) {
            Issue.record("the timer never started the drain")
        }
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) {
            Issue.record("the drain never ended")
        }
        #expect(keeper.isDraining)
    }

    /// On a tick land a leave stays in flight from its append until the tick that applies its
    /// OnLeave. The timer the last append armed fires in that window and does nothing; the
    /// apply ends the leaves and starts the timer over (`rearmDestroyAfterIgnoredFiring` in
    /// `applyInputs`).
    @Test("tick land: a firing while the OnLeave inputs wait for their tick drains nothing; the tick applies them and starts the timer over")
    func tickLandFiringWaitsForTheLeavesTick() async throws {
        let (keeper, box, holds) = await makeKeeper(tick: true)
        defer { box.gate.open(); holds.first.open(); holds.later.open() }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) }
        await keeper.stepTickOnce()

        try await keeper.leave(playerID: PlayerID("p2"), clientID: ClientID("c2"))
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"))
        #expect(await keeper.currentState().left.isEmpty, "control: the OnLeave inputs wait for a tick")
        let timer = try #require(await keeper.destroyTimerForTesting(), "the last leave arms the timer")
        #expect(await holds.first.waitForArrivals(1))
        holds.first.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await timer.value }) {
            Issue.record("the timer never ended")
        }
        #expect(!keeper.isDraining, "the timer drained the land with two OnLeave inputs queued")

        await keeper.stepTickOnce()
        #expect(await keeper.currentState().left == ["p2", "p1"])
        try #require(await holds.later.waitForArrivals(1, within: .seconds(10)), "the OnLeave apply didn't start the timer over")
        holds.later.open()
        // The open only releases the timer's task. `waitUntilDrained` answers at once while no
        // drain is requested, so it could return before the timer's firing lands (#614, Linux):
        // wait for the drain's start first, the event the check below reads.
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrainStartedForTesting() }) {
            Issue.record("the timer never started the drain")
        }
        if case .timedOut = await raceDeadline(.seconds(10), { await keeper.waitUntilDrained() }) {
            Issue.record("the drain never ended")
        }
        #expect(keeper.isDraining)
    }

    @Test("a leave whose OnLeave a drain drops during its resolvers throws landClosed, not success")
    func leaveDroppedByDrainThrows() async throws {
        let (keeper, box, holds) = await makeKeeper()
        defer { box.gate.open(); holds.first.open(); holds.later.open() }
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
