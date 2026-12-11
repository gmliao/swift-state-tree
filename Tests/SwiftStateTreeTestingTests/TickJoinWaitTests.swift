// Tests/SwiftStateTreeTestingTests/TickJoinWaitTests.swift
//
// What a tick land's join waits for when no tick comes, or when the wait ends another way
// (#1329, F1's follow-up in #1314). On the join flow (#954) a join on a land with a `Tick`
// commits at the land's next tick: a keeper built without its loops never ticks on its own, and
// the join waits; a newer login of the same player ends the waiting one `superseded`.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct TickJoinWaitState: StateNodeProtocol {
    @Sync(.broadcast)
    var joined: [String] = []
}

private func tickJoinWaitLand() -> LandDefinition<TickJoinWaitState> {
    Land("tick-join-wait", using: TickJoinWaitState.self) {
        Rules {
            OnJoin { state, ctx in state.joined.append(ctx.clientID.rawValue) }
        }
        Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
    }
}

@Suite("A tick land's join when no tick comes (#1329)", .timeLimit(.minutes(5)))
struct TickJoinWaitTests {
    /// `autoStartLoops: false` (#1329, item 2): the keeper never ticks on its own, so a join on a
    /// tick land waits until the caller steps a tick, as `LandKeeper.init`'s documentation says.
    @Test("a keeper built without its loops: a join on a tick land waits until the caller steps a tick")
    func loopsOffJoinWaitsForTheCallersTick() async throws {
        let keeper = LandKeeper<TickJoinWaitState>(definition: tickJoinWaitLand(), initialState: TickJoinWaitState(), autoStartLoops: false) // keeper-entry: allow the loops-off keeper is what this row tests (#1329)
        let join = Task {
            try await keeper.join( // keeper-entry: allow the loops-off keeper is what this row tests (#1329)
                session: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("a"),
                sessionID: SessionID("a"), services: LandServices())
        }
        #expect(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the join didn't reach the keeper")
        #expect(await keeper.playerCount() == 0, "the join committed with no tick")
        await keeper.stepTickOnce() // keeper-entry: allow the caller's tick (#1329)
        guard case .finished(.success(.allow)) = await raceDeadline(testHangBound, { try await join.value }) else {
            Issue.record("the caller's tick didn't commit the join")
            return
        }
        #expect(await keeper.currentState().joined == ["a"])
        await keeper.forceShutdown()
    }

    /// A same-player supersede at the keeper (#1329, item 4): while the older login waits for its
    /// tick, a newer login of the same player wins, and the older one ends `superseded`.
    @Test("a newer login of the same player supersedes the one waiting for its tick")
    func newerLoginSupersedesTheOneWaitingForItsTick() async throws {
        let land = try await KeeperTestHarness(tickJoinWaitLand(), initialState: TickJoinWaitState())
        let older = land.begin(join: "p1", client: "a", verified: true)
        #expect(await land.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the older join didn't reach the keeper")
        #expect(land.ticksStepped == 0)
        let newer = land.begin(join: "p1", client: "b", verified: true)
        #expect(try await land.reply(of: newer, within: .ticks(1)) == .allow)
        do {
            let decision = try await land.reply(of: older, within: .ticks(1))
            Issue.record("the older login wasn't superseded: \(decision)")
        } catch JoinError.superseded {}
        #expect(await land.keeper.playerCount() == 1)
        #expect(try await land.state.joined == ["b"], "the superseded login's OnJoin ran")
        try await land.finish()
    }
}
