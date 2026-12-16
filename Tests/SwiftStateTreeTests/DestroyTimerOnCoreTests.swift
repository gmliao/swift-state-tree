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
        LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false, // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
                                  landID: "\(name):\(UUID().uuidString)")
    }
}

/// The lands whose CanJoin resolver throws, by land ID (e3).
private enum FailingJoinLands {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failing: Set<String> = []
    static func fail(_ landID: String) { lock.withLock { _ = failing.insert(landID) } }
    static func fails(_ landID: String) -> Bool { lock.withLock { failing.contains(landID) } }
}

private struct TimerJoinFailure: Error {}

@PlainData
struct TimerJoinOutput: ResolverOutput {
    let value: Int
}

/// Throws once its land is marked (`FailingJoinLands.fail`): the join's resolvers fail.
struct TimerJoinResolver: ContextResolver {
    typealias Output = TimerJoinOutput
    static func resolve(ctx: ResolverContext) async throws -> TimerJoinOutput {
        if FailingJoinLands.fails(ctx.landID) { throw TimerJoinFailure() }
        return TimerJoinOutput(value: 1)
    }
}

/// A tickless land whose CanJoin has a resolver, `DestroyWhenEmpty(after: 10 s)` on `clock`.
private func failingJoinKeeper(_ clock: HeldTurnClock, landID: String) -> LandKeeper<DemoLandState> {
    let definition = Land("e3", using: DemoLandState.self) {
        Rules {
            CanJoin(resolvers: TimerJoinResolver.self) { _, _, _, _ in .allow }
        }
        Lifetime { DestroyWhenEmpty(after: .seconds(10)) { _, _ in } }
    }
    return onHeldClock(clock) {
        LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false, landID: landID) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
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
        let core = try #require(keeper.liveTurns)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        let keysJoined = await core.liveKeyCountForTesting()
        try await keeper.leave(playerID: p1, clientID: c1) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        let deadline = try #require(await keeper.destroyDeadlineForTesting(), "the last leave arms the timer")
        #expect(await core.liveKeyCountForTesting() == keysJoined + 1, "control: the arm started one key")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s2")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        #expect(await keeper.destroyDeadlineForTesting() == nil, "the rejoin's commit left the key live")
        // The key itself ended, not only the deadline the model keeps (MX2: `turn.end` dropped).
        #expect(await core.liveKeyCountForTesting() == keysJoined, "the rejoin's commit left the `.destroyTimer` key live")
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
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        try await keeper.leave(playerID: p1, clientID: c1) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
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
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        box.set { [weak keeper] failure in keeper?.notePendingFailure(failure) }
        _ = try? await keeper.leave(playerID: p1, clientID: c1) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        try #require(await teardown.waitForArrivals(1), "the OnLeave's failure never reached the teardown")
        #expect(keeper.failure?.detail == timerFailure.detail)
        #expect(await keeper.destroyDeadlineForTesting() == nil, "an arm on a failed land started the key")
        teardown.open()
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
    }

    /// e3: a re-arm on a live key supersedes. The room empties at t0; at t1 a join whose
    /// resolvers fail re-arms (`pruneJoinRows` then `rearmDestroyIfIdle(joinEnded:)`): no player came back, so nothing
    /// ended the key. The deadline moves to t1 + delay; t0 + delay passes with no fire, and t1 +
    /// delay drains (M3: the arm skipped while the key is live → the deadline stays t0 + delay).
    @Test("e3: a failed join's re-arm on a live key moves the deadline; the old one passes with no fire")
    func rearmOnALiveKeySupersedes() async throws {
        let clock = HeldTurnClock()
        let landID = "e3:\(UUID().uuidString)"
        let keeper = failingJoinKeeper(clock, landID: landID)
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        try await keeper.leave(playerID: p1, clientID: c1) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        let first = try #require(await keeper.destroyDeadlineForTesting(), "the last leave arms the timer")
        clock.advance(4)
        FailingJoinLands.fail(landID)
        await #expect(throws: (any Error).self) {
            try await keeper.join(playerID: PlayerID("p2"), clientID: ClientID("c2"), sessionID: SessionID("s2")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        }
        let second = try #require(await keeper.destroyDeadlineForTesting(), "the failed join left no timer")
        #expect(second == first + .seconds(4), "the failed join's re-arm didn't move the deadline")
        clock.advance(to: first)
        #expect(await clock.waitForSleep(until: second), "the core never slept until the moved deadline")
        #expect(await keeper.destroyTimerFiresForTesting() == 0, "a fire stepped at the old deadline")
        #expect(!keeper.isDraining)
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
        #expect(await keeper.destroyTimerFiresForTesting() == 1)
    }

    /// o1: a commit before a due wake is delivered. The clock passes the deadline without
    /// waking the core's sleep (`move(to:)`); a rejoin commits and ends the key; then the wake is
    /// delivered: no fire steps (M1: the commit's cancel removed → the fire steps and drains).
    @Test("o1: a rejoin committed while the deadline's wake is due but undelivered: the late wake steps no fire")
    func commitBeforeADueWake() async throws {
        let clock = HeldTurnClock()
        let keeper = timerKeeper(clock, "o1")
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        try await keeper.leave(playerID: p1, clientID: c1) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        let deadline = try #require(await keeper.destroyDeadlineForTesting(), "the last leave arms the timer")
        #expect(await clock.waitForParked(1), "the core's sleep until the deadline never parked")
        clock.move(to: deadline + .seconds(1))
        let core = try #require(keeper.liveTurns)
        let keysArmed = await core.liveKeyCountForTesting()
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s2")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        let firesAtCommit = await keeper.destroyTimerFiresForTesting()
        #expect(firesAtCommit == 0, "the due wake was delivered before the commit")
        #expect(await keeper.destroyDeadlineForTesting() == nil, "the rejoin's commit left the key live")
        #expect(await core.liveKeyCountForTesting() == keysArmed - 1, "the rejoin's commit left the `.destroyTimer` key live")
        clock.advance(to: deadline + .seconds(1))
        _ = await keeper.playerCount()
        #expect(await keeper.destroyTimerFiresForTesting() == firesAtCommit, "the late wake stepped a fire after the commit")
        #expect(!keeper.isDraining, "the late wake drained a room with a player")
        #expect(await keeper.playerCount() == 1)
        await keeper.forceShutdown()
    }

    /// o3: a fire in the window between a drain's claim and its start (a shutdown held at
    /// `.drainStart`) starts nothing new, and the one drain finishes (M5: the fire step drains
    /// without checking `drainRequested` → a second drain start).
    @Test("o3: a fire while a shutdown's drain is held before its start starts no second drain")
    func fireInTheClaimWindow() async throws {
        let clock = HeldTurnClock()
        let keeper = timerKeeper(clock, "o3")
        let drain = TestGate()
        defer { drain.open() }
        await keeper.installHolds(holdsDrainStart: true) { point in
            guard point == .drainStart else { return }
            await drain.arrive()
        }
        let probes = EventLog()
        await keeper.setInTurnProbeForTesting { label in probes.append(label) }
        try await keeper.join(playerID: p1, clientID: c1, sessionID: SessionID("s1")) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        try await keeper.leave(playerID: p1, clientID: c1) // keeper-entry: allow the harness refuses a DestroyWhenEmpty land (a wall-clock timer); these rows drive its key on a held clock
        let deadline = try #require(await keeper.destroyDeadlineForTesting(), "the last leave arms the timer")
        let shutdown = Task { await keeper.forceShutdown() }
        try #require(await drain.waitForArrivals(1), "the shutdown's drain never reached its start")
        // The claim leaves the key live until the drain's start ends it: its fire can land here.
        try #require(await keeper.destroyDeadlineForTesting() != nil, "the claim ended the key: no window to fire in")
        clock.advance(to: deadline)
        try #require(await withinHangBound { await keeper.waitForDestroyTimerFiresForTesting(1) }, "the fire never stepped")
        let claimsAtFire = probes.events.filter { $0 == "drain-claim" }.count
        drain.open()
        try #require(await withinHangBound { _ = await shutdown.value }, "the shutdown never returned")
        try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the drain never ended")
        #expect(probes.events.filter { $0 == "drain-claim" }.count == claimsAtFire, "the fire claimed a second drain: \(probes.events)")
        #expect(await keeper.destroyTimerFiresForTesting() == 1)
        #expect(await keeper.destroyDeadlineForTesting() == nil)
    }

    // e2's frame arm is e3's first step (the failed join's deadline is that step's now + delay).
    // Its `handleWaitEnded` variant isn't a row yet: see the pull request.
}
