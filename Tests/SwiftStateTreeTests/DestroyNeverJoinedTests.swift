import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurns
@testable import SwiftStateTree

@Suite("First-player grace period (#1306)", .timeLimit(.minutes(2)))
struct DestroyNeverJoinedTests {
    private func makeKeeper(_ clock: HeldTurnClock) async -> LandKeeper<DemoLandState> {
        let definition = Land("first-player", using: DemoLandState.self) {
            Rules {
                CanJoin { _, session, _ in
                    session.playerID == "deny" ? .deny(reason: "denied") : .allow
                }
            }
            Lifetime { DestroyWhenEmpty(after: .seconds(10)) { _, _ in } }
        }
        let keeper = onHeldClock(clock) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false) // keeper-entry: allow the harness refuses DestroyWhenEmpty lands. Drive the timer on a held clock.
        }
        await keeper.awaitInitialization()
        return keeper
    }

    @Test("A never-joined land drains one delay after initialization")
    func nobodyJoins() async throws {
        let clock = HeldTurnClock()
        let keeper = await makeKeeper(clock)
        let deadline = try #require(await keeper.destroyDeadlineForTesting())
        #expect(deadline == clock.now + .seconds(10))
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
    }

    @Test("Denying the first join restarts the full delay")
    func firstJoinDenied() async throws {
        let clock = HeldTurnClock()
        let keeper = await makeKeeper(clock)
        clock.advance(4)
        let decision = try await keeper.join( // keeper-entry: allow drive a DestroyWhenEmpty land on a held clock
            session: PlayerSession(playerID: "deny"), clientID: ClientID("c"), sessionID: SessionID("s"), services: LandServices())
        guard case .deny = decision else {
            Issue.record("CanJoin did not deny the join")
            return
        }
        let deadline = try #require(await keeper.destroyDeadlineForTesting())
        #expect(deadline == clock.now + .seconds(10))
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
    }

    @Test("A first player arriving during the grace period stays until departure starts a new delay")
    func firstPlayerArrives() async throws {
        let clock = HeldTurnClock()
        let keeper = await makeKeeper(clock)
        clock.advance(4)
        let player = PlayerID("p"), client = ClientID("c")
        try await keeper.join(playerID: player, clientID: client, sessionID: SessionID("s")) // keeper-entry: allow drive a DestroyWhenEmpty land on a held clock
        #expect(await keeper.destroyDeadlineForTesting() == nil)
        clock.advance(7)
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.destroyTimerFiresForTesting() == 0)
        #expect(!keeper.isDraining)
        try await keeper.leave(playerID: player, clientID: client) // keeper-entry: allow drive a DestroyWhenEmpty land on a held clock
        let deadline = try #require(await keeper.destroyDeadlineForTesting())
        #expect(deadline == clock.now + .seconds(10))
        try await fireDestroyTimerAndAwaitDrain(keeper, clock)
    }

    @Test("A standing land has no empty-room deadline")
    func standingLand() async throws {
        let clock = HeldTurnClock()
        let definition = Land("standing", using: DemoLandState.self) {
            Rules { OnJoin { _, _ in } }
        }
        let keeper = onHeldClock(clock) {
            LandKeeper<DemoLandState>(definition: definition, initialState: DemoLandState(), autoStartLoops: false) // keeper-entry: allow inspect the live timer key on the same held clock as the configured land
        }
        await keeper.awaitInitialization()
        #expect(await keeper.destroyDeadlineForTesting() == nil)
        clock.advance(20)
        _ = await keeper.playerCount()
        #expect(await keeper.destroyTimerFiresForTesting() == 0)
        #expect(!keeper.isDraining)
        await keeper.forceShutdown()
    }
}
