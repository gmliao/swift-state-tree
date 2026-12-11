// #546 B3-2a, plan `Notes/plans/2026-12-11-b3-2-join-chains.md` §3: the join's end as a chain on
// the adapter's core. A disconnect during the transport's await leaves the keeper's entry
// exactly once (E1, Review 6291879680 S). No E3: the reorder moves only `registerClient`, which
// rewrites the client the connect already bound (`connectClient`), so nothing observes it. Tickless lands: a join is answered in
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

    /// S2: the teardown comes after the start's act and after the keeper's in-step admission,
    /// which issued the session's ticket: held where the keeper's outcome reached the adapter
    /// (`.keeperJoinOutcome`). The end finds the ticket ended (`.ticketEnded`): the join isn't
    /// answered as admitted, the keeper's entry is left once (Review 6291879680 S: the end owns
    /// that leave; no disconnect follows a teardown), nothing of the session stays bound, and
    /// the lanes are free. A teardown before the admission ends no ticket of the session (it has
    /// none yet) and only moves the epoch, which fences starts, so it isn't this case.
    @Test("S2: a teardown after the admission: the end finds the ticket ended, leaves the entry once, binds nothing")
    func teardownAfterTheAdmission() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let outcome = TestGate()
        defer { outcome.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        let join = f.admit()
        try #require(await outcome.waitForArrivals(1), "the keeper's outcome never reached the adapter")
        try #require(await f.adapter.hasSessionTicketForTesting(f.session), "the admission issued no ticket: the hold isn't after it")
        await f.adapter.endSessionTicketsForTeardown()
        outcome.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        if case .success(let answered) = await join.result {
            #expect(answered == nil, "a join whose ticket the teardown ended was answered: \(String(describing: answered))")
        }
        let state = await f.keeper.currentState()
        #expect(state.joins == 1)
        #expect(state.leaves == 1, "the entry was left \(state.leaves) times")
        #expect(await f.keeper.playerCount() == 0, "the keeper still holds the entry")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.connectionGenerations[f.session] == nil)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }
}
