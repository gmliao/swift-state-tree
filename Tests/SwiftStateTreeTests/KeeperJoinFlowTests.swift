// Tests/SwiftStateTreeTests/KeeperJoinFlowTests.swift
//
// #954 5b-2b-1: the join as a flow (`KEEPER_JOIN_PATH=flow`), beside today's `joinDrive`
// (`.drive`). Each case runs on both paths and names where they must agree, or, for a decided
// differential, what each must answer (plan §7.5, rev 0.5.18). Lands are tickless unless a case
// says otherwise: a tick land's `.flow` join is answered at its commit's input turn (§5c, D62).

import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTurns
@testable import SwiftStateTree
@testable import SwiftStateTreeTesting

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

@Payload
struct JoinFlowNumberAction: ActionPayload {
    typealias Response = JoinFlowNumberAck
    let n: Int
}

@Payload
struct JoinFlowNumberAck: ResponsePayload {
    let n: Int
}

@Payload
struct JoinFlowNumberEvent: ServerEventPayload {
    let n: Int
}

/// Case 12 (#954 5b-2b, Review on #1278): a tickless land without OnJoin, recording. A join, then
/// three actions that each emit: the record's sequences, by kind.
private func recordedSequencesWithoutOnJoin(_ path: KeeperJoinPath) async throws -> [String] {
    let definition = Land("join-flow-no-onjoin", using: JoinFlowState.self) {
        ServerEvents { Register(JoinFlowNumberEvent.self) }
        Rules {
            HandleAction(JoinFlowNumberAction.self) { state, action, ctx in
                state.log.append("action:\(action.n)")
                ctx.emitEvent(JoinFlowNumberEvent(n: action.n), to: .all)
                return JoinFlowNumberAck(n: action.n)
            }
        }
    }
    let landID = "join-flow-no-onjoin:\(UUID().uuidString)"
    let keeper = KeeperJoinPath.$forNewKeepers.withValue(path) {
        LandKeeper<JoinFlowState>(
            definition: definition, initialState: JoinFlowState(),
            enableLiveStateHashRecording: true, autoStartLoops: false, landID: landID
        )
    }
    let recorder = try #require(await keeper.getReevaluationRecorder())
    try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"))
    for n in 1...3 {
        _ = try await keeper.handleActionEnvelope(
            ActionEnvelope(typeIdentifier: String(describing: JoinFlowNumberAction.self), payload: AnyCodable(JoinFlowNumberAction(n: n))),
            playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")
        )
    }
    await keeper.waitForRecorderSubmissionsForTesting()
    let frames = await recorder.getAllFrames()
    let entries = frames.flatMap { frame in
        frame.lifecycleEvents.map { "lifecycle:\($0.sequence)" } + frame.actions.map { "action:\($0.sequence)" }
            + frame.serverEvents.map { "event:\($0.sequence)" }
    }
    await keeper.forceShutdown()
    return entries.sorted()
}

extension KeeperJoinFlowTests {
    @Test("Case 12: a land without OnJoin records the same sequences on both paths; the join takes no number")
    func noOnJoinRecordsTheSameSequences() async throws {
        let drive = try await recordedSequencesWithoutOnJoin(.drive)
        let flow = try await recordedSequencesWithoutOnJoin(.flow)
        #expect(drive == ["action:0", "action:2", "action:4", "event:1", "event:3", "event:5"])
        #expect(flow == drive)
    }
}

/// A tick land without OnJoin, with the number action (case 12's order cases). Its CanJoin reads
/// the state in the join's input turn: p2 is allowed only after action 1 applied, every other
/// player only before it, so a join's place among the tick's items shows in its answer.
/// The player a harness join was allowed as, nil when denied.
private func allowedPlayer(_ decision: JoinDecision) -> String? {
    if case let .allow(player) = decision { return player.rawValue }
    return nil
}

private func makeNoOnJoinTickDefinition() -> LandDefinition<JoinFlowState> {
    Land("join-flow-no-onjoin-tick", using: JoinFlowState.self) {
        ServerEvents { Register(JoinFlowNumberEvent.self) }
        Rules {
            CanJoin { state, session, _ in
                let afterAction = state.log.contains("action:1")
                return (session.playerID == "p2") == afterAction ? .allow(playerID: PlayerID(session.playerID)) : .deny(reason: "out of order")
            }
            HandleAction(JoinFlowNumberAction.self) { state, action, _ in
                state.log.append("action:\(action.n)")
                return JoinFlowNumberAck(n: action.n)
            }
        }
        Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
    }
}

/// The case-12 tick land on the `.flow` path, driven through the keeper's harness: a join begun
/// there has reached the keeper once the next settle returns, so two begins with a settle
/// between them arrive in that order.
private func makeNoOnJoinTickHarness() async throws -> KeeperTestHarness<JoinFlowState> {
    try await KeeperJoinPath.$forNewKeepers.withValue(.flow) {
        try await KeeperTestHarness(makeNoOnJoinTickDefinition(), initialState: JoinFlowState(),
                                    landID: "join-flow-no-onjoin-tick:\(UUID().uuidString)")
    }
}

extension KeeperJoinFlowTests {
    /// Review on #1278 (3): unnumbered join items keep append order among a tick's items. p1's
    /// join, an action, then p2's join, all appended before one tick. The land's CanJoin reads
    /// the state in the join's input turn and admits p1 only before action 1 and p2 only after
    /// it, so both are admitted only in that order.
    /// `.flow` only: on `.drive` a join has no pending item (CanJoin and the insert run at the
    /// `.join` step, before the tick), so it has no place among the tick's items; case 12's parity
    /// half is `noOnJoinRecordsTheSameSequences`.
    @Test("Case 12: two joins without OnJoin, appended around an action in one tick, step in append order")
    func unnumberedJoinsStepInAppendOrder() async throws {
        let land = try await makeNoOnJoinTickHarness()
        #expect(allowedPlayer(try await land.join("p0", client: "c0")) == "p0")
        let ticksBefore = land.ticksStepped
        let p1 = land.begin(join: "p1", client: "c1", verified: true)
        guard case .settled = await land.settle() else { Issue.record("not settled after p1's begin"); return }
        _ = try await land.send(JoinFlowNumberAction(n: 1), from: "p0", client: "c0")
        let p2 = land.begin(join: "p2", client: "c2", verified: true)
        guard case .settled = await land.settle() else { Issue.record("not settled after p2's begin"); return }
        let queued = await land.keeper.pendingItemsForTesting().map { item -> String in
            if case let .flowInputTurn(flow) = item { return flow.numbered ? "join:numbered" : "join" }
            return "input"
        }
        #expect(queued == ["join", "input", "join"], "the tick's items, in append order")
        #expect(allowedPlayer(try await land.reply(of: p1)) == "p1", "p1's join ran after the action")
        #expect(allowedPlayer(try await land.reply(of: p2)) == "p2", "p2's join ran before the action")
        #expect(land.ticksStepped == ticksBefore + 1, "one tick stepped all three")
        #expect(try await land.state.log == ["action:1"])
        try await land.finish()
    }

    /// Review on #1278 (3): the drain's drop step takes an unnumbered item by its identity and
    /// answers its caller `landClosed`.
    @Test("Case 12: a drain with an unnumbered join pending drops it and answers landClosed")
    func drainDropsAnUnnumberedJoin() async throws {
        let land = try await makeNoOnJoinTickHarness()
        let pending = land.begin(join: "p1", client: "c1", verified: true)
        guard case .settled = await land.settle() else { Issue.record("not settled after the begin"); return }
        #expect(await land.keeper.pendingItemsForTesting().count == 1)
        await land.keeper.forceShutdown()
        await #expect(throws: FlowError.landClosed) { _ = try await land.reply(of: pending) }
        #expect(await land.keeper.pendingItemsForTesting().isEmpty)
    }
}

extension LandKeeper {
    /// The join flow's rows in the keeper's flow reads (Review's c1): 0 on a `.drive` keeper.
    func joinFlowRowCountForCase() async -> Int {
        liveTurns?.keeperBehavior.flowReads?.joinRowCount ?? 0
    }
}
