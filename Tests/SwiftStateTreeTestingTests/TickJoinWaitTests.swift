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
    @Test("a direct join waits through a frozen tick and commits on the first tick after resume")
    func frozenJoinWaitsForTheFirstTickAfterResume() async throws {
        let land = try await KeeperTestHarness(tickJoinWaitLand(), initialState: TickJoinWaitState())
        let keeper = land.keeper
        try #require(await keeper.debugFreeze(generation: 1, timeout: testHangBound))
        let join = land.begin(join: "p1", client: "a", verified: true)
        try #require(await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))

        await keeper.stepTickOnce() // keeper-entry: allow the harness refuses to step a frozen land (#1329)
        #expect(await keeper.testPort.settle(within: testHangBound) == .frozen)
        #expect(!join.isEnded)
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().joined.isEmpty)

        await keeper.debugResume(generation: 1)
        #expect(try await land.reply(of: join, within: .ticks(1)) == .allow)
        #expect(land.ticksStepped == 1)
        #expect(try await land.state.joined == ["a"])
        try await land.finish()
    }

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
        // Each reply runs under its own deadline, as the loops-off row's join does: with no
        // supersede, a reply's wait didn't end at the suite's time limit (a mutant ran to the
        // job's 1800 s), so the row records which reply never ended instead of hanging.
        switch await raceDeadline(testHangBound, { try await land.reply(of: newer, within: .ticks(1)) }) {
        case .finished(.success(let decision)): #expect(decision == .allow)
        case .finished(.failure(let error)): Issue.record("the newer login failed: \(error)")
        case .timedOut: Issue.record("the newer login was never answered (no supersede?)")
        }
        switch await raceDeadline(testHangBound, { try await land.reply(of: older, within: .ticks(1)) }) {
        case .finished(.success(let decision)): Issue.record("the older login wasn't superseded: \(decision)")
        case .finished(.failure(JoinError.superseded)): break
        case .finished(.failure(let error)): Issue.record("the older login ended with \(error), not superseded")
        case .timedOut: Issue.record("the older login was never answered (no supersede?)")
        }
        #expect(await land.keeper.playerCount() == 1)
        #expect(try await land.state.joined == ["b"], "the superseded login's OnJoin ran")
        try await land.finish()
    }
}
