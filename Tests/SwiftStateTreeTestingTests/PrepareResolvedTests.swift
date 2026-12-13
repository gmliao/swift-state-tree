// Tests/SwiftStateTreeTestingTests/PrepareResolvedTests.swift
//
// #1424: a request link whose value is known in the turn files no request. The join's resolve
// link on a land whose CanJoin and OnJoin declare no resolvers, and the drain's destroy-handler
// links declared with none, are the adopters. Each worker result comes back as a `flowStep` core
// step, which the harness counts by route.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTesting
import SwiftStateTurnsTesting

@StateNodeBuilder
struct ResolvedJoinState: StateNodeProtocol {
    @Sync(.broadcast) var joined: [String] = []
}

@StateNodeBuilder
struct ResolvedDrainState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

private final class Routes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}

@Suite("A request link that has nothing to ask files no request (#1424)", .timeLimit(.minutes(5)))
struct PrepareResolvedTests {
    @Test("R4: a join on a land with no join resolvers takes no flowStep, with and without OnJoin, and leaves no join row", arguments: [false, true])
    func joinWithoutResolversTakesNoFlowStep(onJoin: Bool) async throws {
        let definition: LandDefinition<ResolvedJoinState> = onJoin
            ? Land("resolved-join", using: ResolvedJoinState.self) {
                Rules { OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) } }
            }
            : Land("resolved-join", using: ResolvedJoinState.self) { Rules {} }
        let land = try await KeeperTestHarness(definition, initialState: ResolvedJoinState(), landID: "resolved-join:\(UUID().uuidString)", hangBound: testHangBound)
        _ = await land.settle()
        let before = land.subModelRoutes.count
        _ = try await land.join("p1")
        _ = await land.settle()
        let routes = Array(land.subModelRoutes.dropFirst(before))
        let rows = land.keeper.liveTurns?.keeperBehavior.flowReads?.joinRowCount ?? -1
        let players = await land.keeper.playerCount()
        let joined = await land.keeper.currentState().joined
        try await land.finish()
        #expect(routes.filter { $0 == "flowStep" }.isEmpty, "the join took a worker's hop it didn't need: \(routes)")
        #expect(rows == 0, "the join row stayed: \(rows)")
        #expect(players == 1)
        #expect(joined == (onJoin ? ["p1"] : []), "OnJoin's run: \(joined)")
    }

    @Test("R5: a stop of a land whose OnDestroyWhenEmpty and OnFinalize declare no resolvers takes one flowStep, the notify's, and runs both handlers in order")
    func drainWithoutResolversTakesOnlyTheNotify() async throws {
        let definition = Land("resolved-drain", using: ResolvedDrainState.self) {
            Rules {}
            Lifetime {
                DestroyWhenEmpty(after: .milliseconds(1)) { state, _ in state.log.append("onDestroyWhenEmpty") }
                OnFinalize { state, _ in state.log.append("onFinalize") }
            }
        }
        let routes = Routes()
        let keeper = LandKeeper<ResolvedDrainState>(definition: definition, initialState: ResolvedDrainState(), landID: "resolved-drain:\(UUID().uuidString)") // keeper-entry: allow probe
        await keeper.awaitInitialization()
        await keeper.testPort.onSubModelReport { routes.append($0.route) }
        await keeper.forceShutdown()
        _ = await raceDeadline(.seconds(5)) { await keeper.waitUntilDrained() }
        let flowSteps = routes.all.filter { $0 == "flowStep" }.count
        let log = await keeper.currentState().log
        #expect(log == ["onDestroyWhenEmpty", "onFinalize"], "the handlers ran as \(log)")
        #expect(flowSteps == 1, "the stop took \(flowSteps) flowSteps; only the notify has work: \(routes.all)")
    }
}
