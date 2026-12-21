// The join flip's timeout on the adapter core's clock (#1625 PR C prep, C3): the timeout is a
// timer of the adapter's turn core, so a test's `TurnClock` alone fires it, a resolved waiter's
// timer is dropped, a rejoin of the session keeps only its own timer, and the land's end leaves
// none to fire.

import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurnsTesting
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct FlipTimeoutClockState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    init() {}
}

/// A tickless land served by an adapter on `clock` (the harness's adapter), with the flip held,
/// so a join stays joining until the test lifts the hold or its timeout fires.
private struct FlipClockFixture {
    static let flipTimeout: Duration = .seconds(3600)

    let harness: AdapterTestHarness<FlipTimeoutClockState>
    let clock: HeldTurnClock
    var keeper: LandKeeper<FlipTimeoutClockState> { harness.land.keeper }
    var adapter: TransportAdapter { harness.adapter }
    var flipTimeout: Duration { Self.flipTimeout }

    init() async throws {
        let definition = Land("flip-timeout-clock", using: FlipTimeoutClockState.self) {
            AccessControl { UnverifiedTakeover() }  // the supersede row takes over by name, without a token (#1097 step 6)
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let clock = HeldTurnClock()
        self.clock = clock
        // The harness turns the join budget off; these rows are about the flip timeout, so they
        // set their own after it.
        harness = try await AdapterTestHarness(
            definition, initialState: FlipTimeoutClockState(), transport: UntypedPayloadTransport(),
            adapterOptions: AdapterTestOptions(clock: clock)
        ) { adapter in
            await adapter.setJoinFlipHeldForTesting(true)
            await adapter.setJoinFlipLimitsForTesting(timeout: Self.flipTimeout, budget: nil)
        }
    }

    /// Connects `session` and begins its join as `player`.
    func join(_ session: SessionID, as player: PlayerID) -> HarnessCall<TransportAdapter.JoinResult?> {
        harness.begin(join: player.rawValue, session: session.rawValue)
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
        let f = try await FlipClockFixture()
        let start = f.clock.now
        let join = f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed on the adapter's clock")
            await f.keeper.forceShutdown()
            return
        }
        f.clock.advance(to: start + f.flipTimeout)
        guard await withinHangBound({ _ = try? await join.reply }) else {
            Issue.record("the join never ended")
            await f.keeper.forceShutdown()
            return
        }
        await #expect(throws: JoinFlipError.timeout) { try await join.reply }
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1)
        await f.keeper.forceShutdown()
    }

    @Test("a waiter resolved by its flip drops its timer: the clock then fires nothing")
    func aResolvedWaiterDropsItsTimer() async throws {
        let f = try await FlipClockFixture()
        let start = f.clock.now
        let join = f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed on the adapter's clock")
            await f.keeper.forceShutdown()
            return
        }
        await f.adapter.setJoinFlipHeldForTesting(false)
        _ = try await join.reply
        #expect(await f.adapter.pendingWork(.timers) == 0, "the flipped join's timer is still armed")
        f.clock.advance(to: start + f.flipTimeout)
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil)
        await f.keeper.forceShutdown()
    }

    @Test("Preparing a supersede transfers the flip arm exactly once")
    func supersedeDetachesFlipArm() throws {
        var tickets = GenerationTable<SessionLifeKey>()
        let ticket = tickets.issue(SessionLifeKey(SessionID("old")))
        let waiter = TransportAdapter.JoinWaiter(ticket: ticket, attemptEnd: nil)
        waiter.timeoutArm = 7

        let delivery = try #require(waiter.prepare(.failure(.superseded)))
        #expect(delivery.arm == 7)
        #expect(waiter.timeoutArm == nil)
        #expect(waiter.prepare(.failure(.timeout)) == nil)
        delivery.notify()
    }

    /// Review on K2 (2): a newer session of the player supersedes the joining one (one session per
    /// player, #92), which resolves its waiter (its timer dropped), and arms its own, so one timer
    /// remains. The core's sleeper still wakes at the first's due instant (a later deadline doesn't
    /// restart it), finds nothing due, and sleeps on to the newer join's.
    @Test("a superseding join keeps only its own timer; the superseded one's due instant fires nothing")
    func aSupersedingJoinKeepsOnlyItsOwnTimer() async throws {
        let f = try await FlipClockFixture()
        let start = f.clock.now
        let first = f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed for the first join")
            await f.keeper.forceShutdown()
            return
        }
        f.clock.move(to: start + .seconds(10))
        let second = f.join(SessionID("s2"), as: PlayerID("p1"))
        guard await withinHangBound({ _ = try? await first.reply }) else {
            Issue.record("the superseded join never ended")
            await f.keeper.forceShutdown()
            return
        }
        await #expect(throws: JoinFlipError.superseded) { try await first.reply }
        #expect(await f.adapter.pendingWork(.timers) == 1, "the superseded join's timer outlived its waiter")
        // Wake past the old deadline, while the replacement's deadline is still ahead.
        f.clock.advance(to: start + f.flipTimeout + .seconds(1))
        #expect(await f.clock.waitForSleep(until: start + .seconds(10) + f.flipTimeout), "the core's sleeper didn't move on to the newer join's timer")
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil, "the superseded join's due instant fired a timeout")
        f.clock.advance(to: start + .seconds(10) + f.flipTimeout)
        guard await withinHangBound({ _ = try? await second.reply }) else {
            Issue.record("the newer join never ended")
            await f.keeper.forceShutdown()
            return
        }
        await #expect(throws: JoinFlipError.timeout) { try await second.reply }
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == 1, "one timeout, the newer join's")
        await f.keeper.forceShutdown()
    }

    #if DEBUG  // the seam (`setCommitSeamForTesting`) exists in debug builds only
    /// Review on #1673: the due instant is read once, when the waiter starts, and the core arms
    /// that instant. An arm the core takes later (a deferred nested entry, #1625 PR B) must not
    /// push the deadline by the delay. The seam moves the clock between the read and the arm.
    @Test("the flip timeout is due at the instant read when the waiter started, however late the core takes the arm")
    func theDueInstantIsReadOnce() async throws {
        let f = try await FlipClockFixture()
        let start = f.clock.now
        let clock = f.clock
        await f.adapter.setCommitSeamForTesting(.beforeFlipTimerArm) { _ in clock.move(to: start + .seconds(10)) }
        let join = f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("the arm wasn't due at the instant read at the waiter's start (a relative arm drifts by the delay)")
            await f.keeper.forceShutdown()
            return
        }
        f.clock.advance(to: start + f.flipTimeout)
        guard await withinHangBound({ _ = try? await join.reply }) else {
            Issue.record("the join never ended")
            await f.keeper.forceShutdown()
            return
        }
        await #expect(throws: JoinFlipError.timeout) { try await join.reply }
        await f.keeper.forceShutdown()
    }
    #endif

    /// Review on K2 (5): the land's end ends the adapter's core, and its timers with it.
    @Test("the land's end leaves no flip timeout to fire")
    func theLandsEndLeavesNoTimeout() async throws {
        let f = try await FlipClockFixture()
        let start = f.clock.now
        let join = f.join(SessionID("s1"), as: PlayerID("p1"))
        guard await f.armed(from: start) else {
            Issue.record("no flip timeout was armed on the adapter's clock")
            await f.keeper.forceShutdown()
            return
        }
        await f.keeper.forceShutdown()
        _ = try? await join.reply
        f.clock.advance(to: start + f.flipTimeout)
        #expect(await f.adapter.pendingWork(.timers) == 0, "a flip timer outlived the land")
        #expect(await f.adapter.inTurnJoinFailures[.timeout] == nil)
    }
}
