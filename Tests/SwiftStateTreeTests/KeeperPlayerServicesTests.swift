// Tests/SwiftStateTreeTests/KeeperPlayerServicesTests.swift
//
// A player's services live beside the keeper's model, in `playerServices`, keyed by the player
// entry's generation (#700 K1b-4). Every insert and removal of a player entry writes the table in
// the same segment; a context reads the current entry's services; the OnLeave resolvers get the
// outgoing entry's.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting

/// One service type, registered with different values at different scopes.
struct PlayerServicesTag: PureLandService, Equatable {
    let value: String
}

@StateNodeBuilder
struct PlayerServicesState: StateNodeProtocol {
    /// The tag each handler saw, as `"<handler>:<tag>"`.
    @Sync(.broadcast)
    var seen: [String] = []

    init() {}
}

@Payload
struct PlayerServicesAction: ActionPayload {
    typealias Response = PlayerServicesAck
    let n: Int
}

@Payload
struct PlayerServicesAck: ResponsePayload {
    let ok: Bool
}

@PlainData
struct PlayerServicesSeen: ResolverOutput, Equatable {
    let tag: String
}

private func tag(_ ctx: LandContext) -> String {
    ctx.services.get(PlayerServicesTag.self)?.value ?? "none"
}

private func services(_ value: String) -> LandServices {
    var services = LandServices()
    services.register(PlayerServicesTag(value: value), as: PlayerServicesTag.self)
    return services
}

/// What the OnLeave resolvers saw, in order.
enum PlayerServicesLeaveLog {
    private static let seen = Mutex<[String: [String]]>([:])
    static func add(_ land: String, _ tag: String) { seen.withLock { $0[land, default: []].append(tag) } }
    static func tags(_ land: String) -> [String] { seen.withLock { $0[land] ?? [] } }
}

/// Records the services' tag an OnLeave resolver sees, by land.
struct PlayerServicesLeaveResolver: ContextResolver {
    typealias Output = PlayerServicesSeen
    static func resolve(ctx: ResolverContext) async throws -> PlayerServicesSeen {
        let seen = ctx.services.get(PlayerServicesTag.self)?.value ?? "none"
        PlayerServicesLeaveLog.add(ctx.landID, seen)
        return PlayerServicesSeen(tag: seen)
    }
}

struct PlayerServicesJoinRefused: Error {}

/// An OnJoin resolver that fails for the entry tagged `"fail"`, after waiting at its land's gate
/// when one is set; any other entry passes.
struct PlayerServicesJoinResolver: ContextResolver {
    typealias Output = PlayerServicesSeen
    static let gates = Mutex<[String: TestGate]>([:])
    static func resolve(ctx: ResolverContext) async throws -> PlayerServicesSeen {
        let seen = ctx.services.get(PlayerServicesTag.self)?.value ?? "none"
        guard seen == "fail" else { return PlayerServicesSeen(tag: seen) }
        if let gate = gates.withLock({ $0[ctx.landID] }) { await gate.arrive() }
        throw PlayerServicesJoinRefused()
    }
}

private let player = PlayerID("p1")

/// The harness names the session after its client (`"c1"`); `keeper.join(playerID:…)` was the
/// session join with `isVerified: true`, so every join here is verified.
private func join(_ land: KeeperTestHarness<PlayerServicesState>, as client: String = "c1", _ services: LandServices) async throws {
    let decision = try await land.join(player.rawValue, client: client, verified: true, services: services)
    #expect(decision == .allow, "the join was denied: \(decision)")
}

/// The player's action, then the tick that applies it.
private func act(_ land: KeeperTestHarness<PlayerServicesState>) async throws {
    _ = try await land.send(PlayerServicesAction(n: 1), from: player.rawValue, client: "c1")
    try await land.advance(ticks: 1)
}

private func makeLand(_ id: String) -> LandDefinition<PlayerServicesState> {
    Land(id, using: PlayerServicesState.self) {
        Rules {
            OnJoin(resolvers: PlayerServicesJoinResolver.self) { state, _, ctx in
                state.seen.append("join:\(tag(ctx))")
            }
            OnLeave(resolvers: PlayerServicesLeaveResolver.self) { state, _, ctx in
                state.seen.append("leave:\(tag(ctx))")
            }
            HandleAction(PlayerServicesAction.self) { state, _, ctx in
                state.seen.append("action:\(tag(ctx))")
                return PlayerServicesAck(ok: true)
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

private func makeHarness(_ id: String, landServices: LandServices = LandServices()) async throws -> KeeperTestHarness<PlayerServicesState> {
    try await KeeperTestHarness(makeLand(id), initialState: PlayerServicesState(), services: landServices, landID: id)
}

/// The table holds exactly the players' entries, each at its entry's generation.
private func expectAligned(_ keeper: LandKeeper<PlayerServicesState>, _ step: String, sourceLocation: SourceLocation = #_sourceLocation) async {
    let generations = await keeper.playerServiceGenerationsForTesting()
    #expect(generations.services == generations.players, "\(step)", sourceLocation: sourceLocation)
}

@Suite("A player's services beside the keeper's model (#700 K1b-4)")
struct KeeperPlayerServicesTests {
    @Test("After a join, the player's action sees the player's services")
    func joinThenAction() async throws {
        let land = try await makeHarness("ps-join-action")
        try await join(land, services("player"))
        await expectAligned(land.keeper, "joined")
        try await act(land)
        #expect(try await land.state.seen == ["join:player", "action:player"])
        try await land.finish()
    }

    @Test("A player's services win over the land's for the same type")
    func playerScopeWins() async throws {
        let land = try await makeHarness("ps-precedence", landServices: services("land"))
        try await join(land, services("player"))
        try await act(land)
        #expect(try await land.state.seen == ["join:player", "action:player"])
        try await land.finish()
    }

    @Test("The OnLeave resolvers see the outgoing entry's services; the table drops them")
    func leaveResolverSeesOutgoingServices() async throws {
        let id = "ps-leave"
        let land = try await makeHarness(id)
        try await join(land, services("player"))
        try await land.leave(player.rawValue, client: "c1")
        await expectAligned(land.keeper, "left")
        #expect(await land.keeper.playerServiceGenerationsForTesting().services.isEmpty)
        #expect(PlayerServicesLeaveLog.tags(id) == ["player"])
        try await land.finish()
    }

    @Test("The resolvers see the outgoing services; the queued OnLeave applies before a rejoin's entry exists, and sees the land's services (#1097 step 6)")
    func resolverSnapshotAndQueuedLookup() async throws {
        let id = "ps-leave-rejoin"
        let land = try await makeHarness(id)
        try await join(land, services("first"))
        try await land.advance(ticks: 1)
        try await land.leave(player.rawValue, client: "c1")
        // The rejoin waits for the queued OnLeave to apply (#1097 step 6): its reply steps that
        // tick, then its own. A reconnect is a new session; the harness never reuses one.
        try await join(land, as: "c2", services("second"))
        await expectAligned(land.keeper, "rejoined")
        try await land.advance(ticks: 1)
        #expect(PlayerServicesLeaveLog.tags(id) == ["first"])
        // The leave applies with no entry for the player: the table dropped the outgoing services
        // at the removal, and the rejoin's entry comes after the apply. Before step 6 the rejoin
        // inserted first, and the old session's OnLeave ran with the new session's services.
        let seen = try await land.state.seen
        #expect(seen == ["join:first", "leave:none", "join:second"], "\(seen)")
        try await land.finish()
    }

    @Test("A failed join's rollback removes its services with its entry")
    func failedJoinRollsBackTheTable() async throws {
        let land = try await makeHarness("ps-rollback")
        await #expect(throws: (any Error).self) {
            _ = try await land.join(player.rawValue, client: "c1", verified: true, services: services("fail"))
        }
        // Right after the rollback: nothing else has cleared the table.
        let generations = await land.keeper.playerServiceGenerationsForTesting()
        #expect(generations.players.isEmpty)
        #expect(generations.services == generations.players)
        try await land.finish()
    }

    // The production join (`join(session:…)`, through `joinReportingAdmission`), the path the
    // adapter's join takes; the harness's join is that path.

    @Test("A session join's insert writes the table; the player's action sees its services")
    func sessionJoinThenAction() async throws {
        let land = try await makeHarness("ps-session-join")
        try await join(land, services("player"))
        await expectAligned(land.keeper, "joined")
        try await act(land)
        #expect(try await land.state.seen == ["join:player", "action:player"])
        try await land.finish()
    }

    @Test("A session join that kicks the player's older session (#862): the newer entry's services replace the older's")
    func sessionKickAndRejoin() async throws {
        let id = "ps-session-kick"
        let land = try await makeHarness(id)
        try await join(land, as: "c-old", services("older"))
        let older = await land.keeper.playerServiceGenerationsForTesting().services[player]
        // The kicking join is answered after the kick's OnLeave applied (#1097 step 6): a tick.
        try await join(land, services("newer"))
        await expectAligned(land.keeper, "rejoined")
        #expect(await land.keeper.playerServiceGenerationsForTesting().services[player] != older, "the newer entry's generation")
        #expect(PlayerServicesLeaveLog.tags(id) == ["older"], "the kick's OnLeave resolvers saw the older services")
        try await act(land)
        #expect(try await land.state.seen.last == "action:newer")
        try await land.finish()
    }

    @Test("A session join whose OnJoin resolver fails rolls the table back with its entry")
    func sessionJoinRollback() async throws {
        let land = try await makeHarness("ps-session-rollback")
        // The resolver's own error, so a join that fails before its insert doesn't pass.
        let error = await #expect(throws: (any Error).self) {
            _ = try await land.join(player.rawValue, client: "c1", verified: true, services: services("fail"))
        }
        guard case let .resolverFailed(_, underlying)? = error as? ResolverExecutionError else {
            Issue.record("expected the OnJoin resolver's failure, got \(String(describing: error))")
            return
        }
        #expect(underlying is PlayerServicesJoinRefused)
        let generations = await land.keeper.playerServiceGenerationsForTesting()
        #expect(generations.players.isEmpty)
        #expect(generations.services == generations.players)
        try await land.finish()
    }

    @Test("A failed land clears the table, as it clears the player table")
    func failedLandClearsTheTable() async throws {
        let land = try await makeHarness("ps-fail-land")
        try await join(land, services("player"))
        await land.keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        let generations = await land.keeper.playerServiceGenerationsForTesting()
        #expect(generations.services.isEmpty)
        #expect(generations.players.isEmpty)
        try await land.finish()
    }

    // The other sites write the two tables in the same lines as these, and the PR's audit
    // lists them: the drain rollbacks of both joins (a join whose resolvers end after a drain
    // began), the failed initialization's clear and a re-evaluation keeper's `forceShutdown`.

    @Test("After the land stops, the table is empty, as the player table is")
    func stopClearsTheTable() async throws {
        let land = try await makeHarness("ps-stop")
        try await join(land, services("player"))
        // The stop is what this row tests: the harness has no stop of its own.
        await land.keeper.forceShutdown()
        let generations = await land.keeper.playerServiceGenerationsForTesting()
        #expect(generations.services.isEmpty)
        #expect(generations.players.isEmpty)
        try await land.finish()
    }
}
