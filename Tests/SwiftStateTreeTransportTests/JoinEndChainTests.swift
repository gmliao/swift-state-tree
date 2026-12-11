// #546 B3-2a, plan `Notes/plans/2026-12-11-b3-2-join-chains.md` §3: the join's end as a chain on
// the adapter's core. The end binds the session's membership in the commit's act, after the
// transport mapped the player (E3), and a disconnect during the transport's await leaves the
// keeper's entry exactly once (E1, Review 6291879680 S). Tickless lands: a join is answered in
// its own input turn on either join path, so the cases don't depend on it.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct JoinEndChainState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var leaves: Int = 0
}

private struct JoinEndChainConnection: WebSocketConnection {
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws {}
}

/// An adapter over a real `WebSocketTransport`, on a tickless land that counts its OnJoin and
/// OnLeave runs.
private struct JoinEndChainFixture {
    let transport = WebSocketTransport()
    let keeper: LandKeeper<JoinEndChainState>
    let adapter: TransportAdapter
    let player = PlayerID("p1")
    let session = SessionID("s1")
    let client = ClientID("c1")

    init() async {
        let definition = Land("join-end-chain", using: JoinEndChainState.self) {
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        keeper = LandKeeper(definition: definition, initialState: JoinEndChainState(), autoStartLoops: false)
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "join-end-chain")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
    }

    /// Connects the session (generation 1) and holds the join's end at its transport step.
    func connectAndHoldTheTransportStep() async -> TestGate {
        _ = await transport.handleConnection(sessionID: session, connection: JoinEndChainConnection())
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationGeneration, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    func admit() -> Task<TransportAdapter.JoinResult?, any Error> {
        Task { [adapter, player, session, client] in
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: client, sessionID: session,
                authInfo: nil, connectionGeneration: 1
            )
        }
    }
}

@Suite("#546 B3-2a: the join's end binds at its commit, after the transport's mapping", .timeLimit(.minutes(1)))
struct JoinEndChainTests {
    /// E3, the plan's one behavior change: the end binds the session's client (`registerClient`,
    /// what client-addressed sends resolve) in the bind's act, after the transport's mapping.
    /// Before B3-2 it bound it before the transport's await. The player's session is already
    /// in the membership from the keeper's in-step admission (`admitJoining`) on both, so the
    /// window is the client's binding.
    @Test("E3: at the join's transport step the session's client isn't bound yet; after the end it is")
    func noMemberBeforeTheBind() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.connectAndHoldTheTransportStep()
        defer { gate.open() }
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the join's end never reached its transport step")
        let during = await f.adapter.registeredClientIDForTesting(f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        let outcome = try await join.value
        #expect(during == nil, "the session's client was bound before the end's bind: \(String(describing: during))")
        #expect(outcome != nil, "the join wasn't admitted")
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session])
        #expect(await f.adapter.registeredClientIDForTesting(f.session) == f.client)
        #expect(await f.transport.playerSessionsForTesting(f.player) == [f.session])
        #expect(await f.adapter.connectionGenerations[f.session] == 1)
        #expect(await f.keeper.currentState().joins == 1)
    }

    /// E1 (Review 6291879680 S): the session disconnects while the join's end awaits the
    /// transport. Whatever ends the session (its ticket, its close mark), the keeper's entry is
    /// left exactly once, and nothing of the session stays bound or mapped.
    @Test("E1: a disconnect during the join's transport step leaves the keeper's entry once, and nothing stays bound")
    func disconnectDuringTheTransportStep() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.connectAndHoldTheTransportStep()
        defer { gate.open() }
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the join's end never reached its transport step")
        let disconnect = Task { [transport = f.transport, session = f.session] in
            await transport.handleDisconnection(sessionID: session)
        }
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        try #require(await withinHangBound { await disconnect.value }, "the disconnect never ended")

        let state = await f.keeper.currentState()
        #expect(state.joins == 1)
        #expect(state.leaves == 1, "the entry was left \(state.leaves) times")
        #expect(await f.keeper.playerCount() == 0, "the keeper still holds the entry")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.connectionGenerations[f.session] == nil)
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }

    // MARK: B3-2b, the join's start

    /// S1: the teardown ends the membership epoch while the start is held before its act. The
    /// act is refused under the moved epoch: no keeper join runs, nothing is recorded, and the
    /// admission answers no join. Red with the start's act run unfenced.
    @Test("S1: a teardown before the start's act: no keeper join, no join answered, the lanes free")
    func teardownBeforeTheStartsAct() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let entry = TestGate()
        defer { entry.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinStartEntry, arrival: 1) { await entry.arrive() }.hook)
        let refusedBefore = await f.adapter.staleJoinAttemptsRefused
        let join = f.admit()
        try #require(await entry.waitForArrivals(1), "the start never reached its entry")
        await f.adapter.endSessionTicketsForTeardown()
        entry.open()
        try #require(await withinHangBound { _ = await join.result }, "the start never ended")
        #expect(try await join.value == nil, "a start the teardown ended answered a join")
        #expect(await f.keeper.currentState().joins == 0, "the ended start ran a keeper join")
        #expect(await f.keeper.playerCount() == 0)
        #expect(await f.adapter.staleJoinAttemptsRefused == refusedBefore + 1)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// S2: the teardown comes after the start's act, while the keeper's join runs. The start
    /// goes on past its commit, as before: the end finds the session's ticket ended, nothing of
    /// the session stays bound or mapped, and the keeper's entry, if one was inserted, is left.
    @Test("S2: a teardown after the start's act: the end finds the ticket ended, nothing stays bound, the lanes free")
    func teardownAfterTheStartsAct() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let keeperJoin = TestGate()
        defer { keeperJoin.open() }
        await f.keeper.installHolds(HoldRegistry.at(.join) { await keeperJoin.arrive() })
        let join = f.admit()
        try #require(await keeperJoin.waitForArrivals(1), "the keeper's join never started")
        await f.adapter.endSessionTicketsForTeardown()
        keeperJoin.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        if case .success(let outcome) = await join.result {
            #expect(outcome == nil, "a join whose ticket the teardown ended was answered")
        }
        let state = await f.keeper.currentState()
        #expect(state.joins == state.leaves, "an inserted entry wasn't left: \(state.joins) joins, \(state.leaves) leaves")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.connectionGenerations[f.session] == nil)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }
}
