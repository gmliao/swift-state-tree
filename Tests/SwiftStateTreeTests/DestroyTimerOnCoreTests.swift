// Tests/SwiftStateTreeTests/DestroyTimerOnCoreTests.swift
//
// #1446: a live keeper's empty-room timer is the core's `.destroyTimer` key, on a held clock
// here. The rows of the plan's §3 that today's timer rows don't already pin on the key (those
// moved in `KeeperCorePathTests`, `LandDSLTests` and the in-flight rows). "Drains" rows use the
// plan's D4 recipe; "no drain" rows wait on the fire's own count, never on a quiet period.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

private let timerFailure = LandFailure(kind: .syncPlan, detail: "#1446", position: LandFailurePosition(stage: .syncPhase))

/// A tickless land with `DestroyWhenEmpty(after: 10 s)` on `clock`; OnLeave posts `box`'s
/// failure when one is set.
private func timerKeeper(_ clock: HeldTurnClock, _ name: String, box: PrologueKeeperBox? = nil) -> LandKeeper<DemoLandState> {
    let definition = Land(name, using: DemoLandState.self) {
        Rules {
            OnLeave { state, _ in
                box?.note(timerFailure)
                state.ticks += 1
            }
        }
        Lifetime { DestroyWhenEmpty(after: .seconds(10)) { _, _ in } }
    }
    return onHeldClock(clock) {
        LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false,
                                  landID: "\(name):\(UUID().uuidString)")
    }
}

@Suite("The empty-room timer on a core timer key (#1446)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct DestroyTimerOnCoreTests {
    private let p1 = PlayerID("p1"), c1 = ClientID("c1")

    /// e1: a rejoin during the delay ends the key in its commit's step; the deadline passing
    /// then steps no fire (M1: the commit's cancel removed → the fire steps and drains).
    @Test("e1: a rejoin during the delay ends the key in its commit's step, and the deadline passing steps no fire")
    func rejoinEndsTheKey() async throws {
        let clock = HeldTurnClock()
        let keeper = timerKeeper(clock, "e1")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: p1, clientID: c1)
        let deadline = try #require(await keeper.destroyDeadlineForTesting(), "the last leave arms the timer")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s2"))
        #expect(await keeper.destroyDeadlineForTesting() == nil, "the rejoin's commit left the key live")
        clock.advance(to: deadline + .seconds(1))
        // A step after the advance, so a fire the advance woke has stepped before the read.
        _ = await keeper.playerCount()
        #expect(await keeper.destroyTimerFiresForTesting() == 0, "a fire stepped after the rejoin")
        #expect(!keeper.isDraining)
        await keeper.forceShutdown()
    }

    /// e4: a failure during the delay ends the key in its failing step, read at the teardown's
    /// hold, before the drain's start (whose own cancel would mask it). M4: the teardown's end
    /// removed → the key is still live at the hold.
    @Test("e4: a failure during the delay ends the key before the drain starts")
    func failureEndsTheKeyBeforeTheDrain() async throws {
        let clock = HeldTurnClock()
        let keeper = timerKeeper(clock, "e4")
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1"))
        try await keeper.leave(playerID: p1, clientID: c1)
        try #require(await keeper.destroyDeadlineForTesting() != nil, "the last leave arms the timer")
        await keeper.failLandForTesting(timerFailure)
        try #require(await teardown.waitForArrivals(1), "the teardown never reached its hold")
        #expect(await keeper.destroyDeadlineForTesting() == nil, "the failing step left the key live")
        teardown.open()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
        #expect(await keeper.destroyTimerFiresForTesting() == 0)
    }

    /// e4b: the last leave arms and its OnLeave fails the land in the same step: the step's end
    /// drops the arm (M4b: the consumer's failed-land guard removed → a deadline after the step).
    @Test("e4b: an arm in the step that fails the land is dropped: no key, no deadline")
    func armInTheFailingStepIsDropped() async throws {
        let clock = HeldTurnClock()
        let box = PrologueKeeperBox()
        let keeper = timerKeeper(clock, "e4b", box: box)
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1"))
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        _ = try? await keeper.leave(playerID: p1, clientID: c1)
        try #require(await teardown.waitForArrivals(1), "the OnLeave's failure never reached the teardown")
        #expect(keeper.failure?.detail == timerFailure.detail)
        #expect(await keeper.destroyDeadlineForTesting() == nil, "an arm on a failed land started the key")
        teardown.open()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
    }

    // e2, e3, o1, o3: drafted against the live core in the build slot (their seams need a run:
    // the failing-join arm at KM:900, the due-but-undelivered wake's order, the claim window).
}
