// The join flip's timeout on the adapter core's clock (#1625 PR C prep, C3): the timeout is a
// timer of the adapter's turn core, so a test's `TurnClock` alone fires it, a resolved waiter's
// timer is dropped, a rejoin of the session keeps only its own timer, and the land's end leaves
// none to fire.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct FlipTimeoutClockState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    init() {}
}

/// A tickless land on a keeper whose loops are off, served by an adapter on `clock`, with the
/// flip held, so a join stays joining until the test lifts the hold or its timeout fires.
private struct FlipClockFixture {
    let keeper: LandKeeper<FlipTimeoutClockState>
    let adapter: TransportAdapter
    let clock: HeldTurnClock

    init() async {
        let definition = Land("flip-timeout-clock", using: FlipTimeoutClockState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        clock = HeldTurnClock()
        keeper = LandKeeper(definition: definition, initialState: FlipTimeoutClockState(), autoStartLoops: false)
        let transport = UntypedPayloadTransport()
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "flip-timeout-clock",
                                   joinsThroughRouter: false, clock: clock)
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setJoinFlipLimitsForTesting(timeout: flipTimeout, budget: nil)
    }

    let flipTimeout: Duration = .seconds(3600)

    /// Connects `session` and begins its join as `player`.
    func join(_ session: SessionID, as player: PlayerID) async -> Task<Void, any Error> {
        let client = ClientID("c-\(session.rawValue)")
        await adapter.onConnect(sessionID: session, clientID: client)
        let adapter = self.adapter
        return Task {
            _ = try await adapter.performJoin(
                playerSession: PlayerSession(playerID: player.rawValue),
                clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "flip-timeout-clock"))
        }
    }

    /// Waits until the adapter armed a flip timeout due `flipTimeout` after `start` on its clock.
    func armed(from start: TurnInstant) async -> Bool {
        await clock.waitForSleep(until: start + flipTimeout)
    }
}

@Suite("A join's flip timeout runs on the adapter core's clock (#1625 C3)")
struct FlipTimeoutCoreClockTests {
    /// Red on a hand-rolled sleeper: it sleeps on the wall clock, so the core's clock never sees
    /// it, and advancing that clock fires nothing.
    @Test("the core's clock alone fires a held join's flip timeout")
    func theCoreClockFiresTheTimeout() async throws {
        let f = await FlipClockFixture()
        let start = f.clock.now
        let join = await f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed on the adapter's clock")
            await f.keeper.forceShutdown()
            return
        }
        f.clock.advance(to: start + f.flipTimeout)
        #expect(await withinHangBound { _ = try? await join.value }, "the join never ended")
        await #expect(throws: JoinFlipError.timeout) { try await join.value }
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1)
        await f.keeper.forceShutdown()
    }

    @Test("a waiter resolved by its flip drops its timer: the clock then fires nothing")
    func aResolvedWaiterDropsItsTimer() async throws {
        let f = await FlipClockFixture()
        let start = f.clock.now
        let join = await f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed on the adapter's clock")
            await f.keeper.forceShutdown()
            return
        }
        await f.adapter.setJoinFlipHeldForTesting(false)
        try await join.value
        #expect(await f.adapter.pendingWork(.timers) == 0, "the flipped join's timer is still armed")
        f.clock.advance(to: start + f.flipTimeout)
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil)
        await f.keeper.forceShutdown()
    }

    /// Review on K2 (2): the rejoin resolves the first waiter (its timer dropped) and arms its own,
    /// in one segment, so one timer remains; the first's ticket fences any fire of its own.
    @Test("a rejoin of the session keeps only its own timer")
    func aRejoinKeepsOnlyItsOwnTimer() async throws {
        let f = await FlipClockFixture()
        let start = f.clock.now
        let first = await f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed for the first join")
            await f.keeper.forceShutdown()
            return
        }
        f.clock.move(to: start + .seconds(10))
        let second = await f.join(SessionID("s1"), as: PlayerID("p1"))
        #expect(await f.clock.waitForSleep(until: start + .seconds(10) + f.flipTimeout), "no flip timeout was armed for the rejoin")
        _ = try? await first.value
        #expect(await f.adapter.pendingWork(.timers) == 1, "the first join's timer outlived its waiter")
        f.clock.advance(to: start + .seconds(10) + f.flipTimeout)
        #expect(await withinHangBound { _ = try? await second.value }, "the rejoin never ended")
        await #expect(throws: JoinFlipError.timeout) { try await second.value }
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1, "one timeout, the rejoin's")
        await f.keeper.forceShutdown()
    }

    /// Review on K2 (5): the land's end ends the adapter's core, and its timers with it.
    @Test("the land's end leaves no flip timeout to fire")
    func theLandsEndLeavesNoTimeout() async throws {
        let f = await FlipClockFixture()
        let start = f.clock.now
        let join = await f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed on the adapter's clock")
            await f.keeper.forceShutdown()
            return
        }
        await f.keeper.forceShutdown()
        _ = try? await join.value
        f.clock.advance(to: start + f.flipTimeout)
        #expect(await f.adapter.pendingWork(.timers) == 0, "a flip timer outlived the land")
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil)
    }
}
