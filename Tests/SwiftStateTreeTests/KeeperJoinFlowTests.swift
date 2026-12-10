// Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift
//
// #954 5b-2b-1: the join as a flow (`KEEPER_JOIN_PATH=flow`), beside today's `joinDrive`
// (`.drive`). Each case runs on both paths and names where they must agree, or, for a decided
// differential, what each must answer (plan §7.5, rev 0.5.18). Lands are tickless unless a case
// says otherwise: a tick land's `.flow` join is answered at its commit's input turn (§5c, D62).

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct JoinFlowState: StateNodeProtocol {
    /// "join:<player>:<client>" and "leave:<player>:<client>" in the order the handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct JoinFlowResolverOutput: ResolverOutput {
    let seen: String
}

/// The player IDs each resolver saw, by land ID (Review's Q2 differential).
enum JoinFlowSeen {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [String]] = [:]

    static func note(_ landID: String, _ entry: String) { lock.withLock { seen[landID, default: []].append(entry) } }
    static func take(_ landID: String) -> [String] { lock.withLock { seen.removeValue(forKey: landID) ?? [] } }
}

struct JoinFlowCanJoinResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        JoinFlowSeen.note(ctx.landID, "canJoinResolver:\(ctx.playerID.rawValue)")
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

struct JoinFlowOnJoinResolver: ContextResolver {
    typealias Output = JoinFlowResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> JoinFlowResolverOutput {
        JoinFlowSeen.note(ctx.landID, "onJoinResolver:\(ctx.playerID.rawValue)")
        return JoinFlowResolverOutput(seen: ctx.playerID.rawValue)
    }
}

/// What a land under test declares.
struct JoinFlowLandShape: Sendable {
    var maxPlayers: Int?
    /// CanJoin: nil allows the requested player; "deny" denies; any other value maps every
    /// join to that player.
    var canJoin: String?
    var canJoinResolver = false
    var onJoinResolver = false
}

private func makeJoinFlowDefinition(_ shape: JoinFlowLandShape) -> LandDefinition<JoinFlowState> {
    Land("join-flow-test", using: JoinFlowState.self) {
        AccessControl { config in config.maxPlayers = shape.maxPlayers }
        Rules {
            if shape.canJoinResolver {
                CanJoin(resolvers: JoinFlowCanJoinResolver.self) { _, session, _, _ in
                    joinFlowDecision(shape, session)
                }
            } else if shape.canJoin != nil {
                CanJoin { _, session, _ in joinFlowDecision(shape, session) }
            }
            if shape.onJoinResolver {
                OnJoin(resolvers: JoinFlowOnJoinResolver.self) { state, _, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
                }
            } else {
                OnJoin { state, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
                }
            }
            OnLeave { state, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
            }
        }
    }
}

private func joinFlowDecision(_ shape: JoinFlowLandShape, _ session: PlayerSession) -> JoinDecision {
    switch shape.canJoin {
    case nil: .allow(playerID: PlayerID(session.playerID))
    case "deny"?: .deny(reason: "no")
    case let mapped?: .allow(playerID: PlayerID(mapped))
    }
}

private func makeJoinFlowKeeper(_ path: KeeperJoinPath, _ shape: JoinFlowLandShape = JoinFlowLandShape()) -> (LandKeeper<JoinFlowState>, String) {
    let landID = "join-flow:\(UUID().uuidString)"
    let keeper = KeeperJoinPath.$forNewKeepers.withValue(path) {
        LandKeeper<JoinFlowState>(
            definition: makeJoinFlowDefinition(shape),
            initialState: JoinFlowState(),
            autoStartLoops: false,
            landID: landID
        )
    }
    return (keeper, landID)
}

private enum JoinFlowOutcome: Equatable {
    case allowed(String)
    case denied(String?)
    case roomIsFull
    case other(String)
}

private func join(_ keeper: LandKeeper<JoinFlowState>, _ player: String, client: String) async -> JoinFlowOutcome {
    do {
        let decision = try await keeper.join(
            session: PlayerSession(playerID: player, isVerified: true),
            clientID: ClientID(client),
            sessionID: SessionID(client),
            services: LandServices()
        )
        switch decision {
        case let .allow(playerID): return .allowed(playerID.rawValue)
        case let .deny(reason): return .denied(reason)
        }
    } catch JoinError.roomIsFull {
        return .roomIsFull
    } catch {
        return .other(String(describing: error))
    }
}

@Suite("The join as a flow, beside joinDrive (#954 5b-2b-1)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct KeeperJoinFlowTests {
    static let paths: [KeeperJoinPath] = [.drive, .flow]

    @Test("A fresh join is admitted and runs OnJoin once, on both paths", arguments: paths)
    func freshJoin(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path)
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a"])
        #expect(await keeper.joinFlowRowCountForCase() == 0, "c1: the join's row ends with the join")
    }

    @Test("A denied join answers the reason, inserts nobody and runs no OnJoin, on both paths", arguments: paths)
    func deniedJoin(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "deny"))
        #expect(await join(keeper, "p1", client: "a") == .denied("no"))
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.currentState().log == [])
        #expect(await keeper.joinFlowRowCountForCase() == 0, "c1: a refusal ends the row")
    }

    @Test("A full land refuses with roomIsFull, on both paths", arguments: paths)
    func fullLand(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p2", client: "b") == .roomIsFull)
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    @Test("A duplicate login takes over: one leave of the old client, then the new join, on both paths (Review's a1, a3)", arguments: paths)
    func takeover(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(maxPlayers: 1))
        #expect(await join(keeper, "p1", client: "a") == .allowed("p1"))
        #expect(await join(keeper, "p1", client: "b") == .allowed("p1"))
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p1:a", "leave:p1:a", "join:p1:b"])
        #expect(await keeper.joinFlowRowCountForCase() == 0)
    }

    @Test("CanJoin's mapping inserts the mapped player, on both paths", arguments: paths)
    func mappedJoin(_ path: KeeperJoinPath) async throws {
        let (keeper, _) = makeJoinFlowKeeper(path, JoinFlowLandShape(canJoin: "mapped"))
        #expect(await join(keeper, "p1", client: "a") == .allowed("mapped"))
        #expect(await keeper.currentState().log == ["join:mapped:a"])
    }

    /// Review's Q2, decision q954ctx (B, provisional): the flow runs CanJoin's and OnJoin's
    /// resolvers once, merged, under the requested player. Main runs CanJoin's under its temporary
    /// "_pending" ID and OnJoin's under the accepted player.
    @Test("Q2 differential: the resolvers' player ID, .drive vs .flow")
    func resolverPlayerDifferential() async throws {
        let shape = JoinFlowLandShape(canJoin: "mapped", canJoinResolver: true, onJoinResolver: true)
        let (drive, driveLand) = makeJoinFlowKeeper(.drive, shape)
        #expect(await join(drive, "p1", client: "a") == .allowed("mapped"))
        let (flow, flowLand) = makeJoinFlowKeeper(.flow, shape)
        #expect(await join(flow, "p1", client: "a") == .allowed("mapped"))
        #expect(await drive.currentState().log == ["join:mapped:a"])
        #expect(await flow.currentState().log == ["join:mapped:a"])
        #expect(JoinFlowSeen.take(driveLand).sorted() == ["canJoinResolver:_pending", "onJoinResolver:mapped"])
        #expect(JoinFlowSeen.take(flowLand).sorted() == ["canJoinResolver:p1", "onJoinResolver:p1"])
    }
}

extension LandKeeper {
    /// The join flow's rows in the keeper's flow reads (Review's c1): 0 on a `.drive` keeper.
    func joinFlowRowCountForCase() async -> Int {
        liveTurns?.keeperBehavior.flowReads?.joinRowCount ?? 0
    }
}
