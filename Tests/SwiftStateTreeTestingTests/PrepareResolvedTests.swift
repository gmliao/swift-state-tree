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

@PlainData
struct ResolvedLoaded: ResolverOutput {
    let value: String
}

/// An OnJoin resolver that loads a value: a land with it must still ask.
struct ResolvedLoadResolver: ContextResolver {
    typealias Output = ResolvedLoaded

    static func resolve(ctx: ResolverContext) async throws -> ResolvedLoaded {
        ResolvedLoaded(value: "loaded-\(ctx.playerID.rawValue)")
    }
}

private let giveUp: @Sendable () async -> Void = { try? await safeTaskSleep(for: testHangBound) } // wall-clock: the hang bound of a race, never reached by a passing run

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

    /// What the record holds for a join with no join resolvers: the same entries, in the same order,
    /// as before the join stopped taking a worker's hop. `expected` is a literal captured on main
    /// before #1424 (the row passes there too), so a join that lost or reordered an entry shows here.
    @Test("R4: the record of a join with no join resolvers holds the entries it held before: the join events in order, with no resolver outputs")
    func joinRecordIsUnchanged() async throws {
        let definition = Land("resolved-record", using: ResolvedJoinState.self) {
            Rules { OnJoin { state, ctx in state.joined.append(ctx.playerID.rawValue) } }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let land = try await KeeperTestHarness(definition, initialState: ResolvedJoinState(), landID: "resolved-record:\(UUID().uuidString)", recording: true, hangBound: testHangBound)
        try await land.join("p1", client: "a")
        try await land.join("p2", client: "b")
        try await land.advance(ticks: 2)
        let recorder = try #require(await land.keeper.getReevaluationRecorder())
        let frames = try await recorder.getAllFrames()
        let entries = frames.flatMap { frame in
            frame.lifecycleEvents.map { "tick \(frame.tickId): \($0.kind) \($0.playerID ?? "-") as \($0.clientID ?? "-") seq \($0.sequence) outputs \($0.resolverOutputs.count)" }
        }
        let joined = await land.keeper.currentState().joined
        try await land.finish()
        #expect(joined == ["p1", "p2"])
        #expect(entries == [
            "tick 0: join p1 as a seq 0 outputs 0",
            "tick 1: join p2 as b seq 1 outputs 0",
        ], "\(entries)")
    }

    @Test("R4b: a join whose OnJoin declares a resolver still asks: one flowStep, and OnJoin sees the resolver's output")
    func joinWithAnOnJoinResolverStillAsks() async throws {
        let definition = Land("resolved-join-ask", using: ResolvedJoinState.self) {
            Rules { OnJoin(resolvers: ResolvedLoadResolver.self) { state, loaded, ctx in state.joined.append("\(ctx.playerID.rawValue)=\(loaded?.value ?? "missing")") } }
        }
        let land = try await KeeperTestHarness(definition, initialState: ResolvedJoinState(), landID: "resolved-join-ask:\(UUID().uuidString)", hangBound: testHangBound)
        _ = await land.settle()
        let before = land.subModelRoutes.count
        _ = try await land.join("p1")
        _ = await land.settle()
        let routes = Array(land.subModelRoutes.dropFirst(before))
        let joined = await land.keeper.currentState().joined
        try await land.finish()
        #expect(routes.filter { $0 == "flowStep" }.count == 1, "the join took \(routes)")
        #expect(joined == ["p1=loaded-p1"], "OnJoin ran as \(joined)")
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
        // The forced stop must own the drain, including its destroy handler.
        let keeper = KeeperTurnClock.$forNewKeepers.withValue(HeldTurnClock()) {
            LandKeeper<ResolvedDrainState>(definition: definition, initialState: ResolvedDrainState(), landID: "resolved-drain:\(UUID().uuidString)") // keeper-entry: allow probe
        }
        await keeper.awaitInitialization()
        await keeper.testPort.onSubModelReport { routes.append($0.route) }
        await keeper.forceShutdown()
        _ = await raceDeadline(.seconds(5)) { await keeper.waitUntilDrained() }
        let flowSteps = routes.all.filter { $0 == "flowStep" }.count
        let log = await keeper.currentState().log
        #expect(log == ["onDestroyWhenEmpty", "onFinalize"], "the handlers ran as \(log)")
        #expect(flowSteps == 1, "the stop took \(flowSteps) flowSteps; only the notify has work: \(routes.all)")
    }

    @Test("R5b: with AfterFinalize declared too, the stop drains: OnFinalize resolves in the begin entry, AfterFinalize and the notify are the two requests")
    func drainWithAfterFinalizeTakesTwoFlowSteps() async throws {
        let definition = Land("resolved-drain-after", using: ResolvedDrainState.self) {
            Rules {}
            Lifetime {
                OnFinalize { state, _ in state.log.append("onFinalize") }
                AfterFinalize { _, _ in }
            }
        }
        let routes = Routes()
        let keeper = LandKeeper<ResolvedDrainState>(definition: definition, initialState: ResolvedDrainState(), landID: "resolved-drain-after:\(UUID().uuidString)") // keeper-entry: allow probe
        await keeper.awaitInitialization()
        await keeper.testPort.onSubModelReport { routes.append($0.route) }
        await keeper.forceShutdown()
        let drained = await raceDeadline(.seconds(5)) { await keeper.waitUntilDrained() }
        if case .timedOut = drained { Issue.record("the drain didn't finish: \(routes.all)") }
        #expect(await keeper.currentState().log == ["onFinalize"])
        #expect(routes.all.filter { $0 == "flowStep" }.count == 2, "\(routes.all)")
    }

    /// A join with no resolvers keeps its input turn: a land with a tick takes it at the next
    /// tick. A second login of the player before then ends the first attempt, which the seam at
    /// the input turn answers (the new path has no worker result to meet a seam at).
    @Test("R7: a resolver-less join whose attempt ends before its input turn is refused superseded; its OnJoin never runs and only the newer session is added")
    func attemptEndedBeforeItsInputTurn() async throws {
        let definition = Land("resolved-seam", using: ResolvedJoinState.self) {
            Rules { OnJoin { state, ctx in state.joined.append("\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)") } }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let land = try await KeeperTestHarness(definition, initialState: ResolvedJoinState(), landID: "resolved-seam:\(UUID().uuidString)", hangBound: testHangBound)
        _ = await land.settle()
        let first = land.begin(join: "p1", client: "a", verified: true)
        #expect(await land.settle() == .settled)
        let before = land.subModelRoutes.count
        let second = land.begin(join: "p1", client: "b", verified: true)
        #expect(await first.ended.wait(giveUp: giveUp), "the older attempt wasn't ended by the newer login")
        do {
            _ = try await land.reply(of: first, within: .ticks(1))
            Issue.record("the superseded join was admitted")
        } catch let refusal as JoinError {
            guard case .superseded = refusal else {
                Issue.record("refused with \(refusal)")
                return
            }
        }
        _ = try await land.reply(of: second)
        #expect(await land.keeper.currentState().joined == ["p1:b"])
        #expect(await land.keeper.playerCount() == 1)
        #expect(land.subModelRoutes.dropFirst(before).filter { $0 == "flowStep" }.isEmpty, "a worker's hop ran: \(land.subModelRoutes)")
        try await land.finish()
    }
}
