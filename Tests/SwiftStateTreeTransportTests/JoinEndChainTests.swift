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
/// OnLeave runs and lets a newer join of a player take over its entry.
private struct JoinEndChainFixture {
    let transport = WebSocketTransport()
    let keeper: LandKeeper<JoinEndChainState>
    let adapter: TransportAdapter
    let player = PlayerID("p1")
    let session = SessionID("s1")
    let client = ClientID("c1")

    init() async {
        let definition = Land("join-end-chain", using: JoinEndChainState.self) {
            AccessControl { UnverifiedTakeover() }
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

    /// Holds the join's end once the transport answered (its mapping made), before the bind.
    func holdAfterTheTransportAnswer() async -> TestGate {
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationTransportAnswered, arrival: 1) { await gate.arrive() }.hook)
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
        #expect(await !f.adapter.joinBookkeepingForTesting(f.session).expectedAdmission, "the refused start left its record")
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 0)
        // Nothing half-started: no record of the attempt is left (the act writes it). A record
        // would refuse the next start of the session (one attempt per session at a time), so a
        // fresh join of the session, after the teardown, is admitted once. The teardown ended
        // the epoch the first start began under, not the next one's.
        entry.open()
        let again = f.admit()
        try #require(await withinHangBound { _ = await again.result }, "the second start never ended")
        #expect(try await again.value != nil, "a record of the refused start blocked the next one")
        #expect(await f.keeper.currentState().joins == 1)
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
        #expect(await f.adapter.connectionGenerations[f.session] == nil)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
        // The session's membership binding is the admission's, and what ended the admission owns
        // it: after a teardown, the transport's stop disconnects every session, and that
        // disconnect clears it. It must not leave the entry a second time.
        let transport = f.transport, session = f.session
        let disconnected = await withinHangBound { await transport.handleDisconnection(sessionID: session) }
        try #require(disconnected, "the disconnect never ended")
        let members = await f.adapter.membershipSessionIDs(for: f.player)
        #expect(members.isEmpty, "the session is still bound after its disconnect: \(members)")
        #expect(await f.keeper.currentState().leaves == 1, "the disconnect left the entry again")
    }

    // MARK: Review's rows on B3-2a: the end's leave is keyed by the entry's generation, and its
    // mapping undo by the connection's

    /// A supersede during the end: a newer join of the player (on another session, through the
    /// keeper) replaces the entry while the end waits for the transport. The old entry is left
    /// once (by the takeover); the end's leave names the old generation, so the newer entry is
    /// untouched: never a leave by the player's ID alone.
    @Test("A supersede during the join's end: the old entry is left once, the newer one stays")
    func supersedeDuringTheEnd() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the join's end never reached its bind")
        let s2 = SessionID("s2")
        let takeover = Task { [keeper = f.keeper, player = f.player] in
            try await keeper.join(
                session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                clientID: ClientID("c2"), sessionID: s2, services: LandServices()
            )
        }
        try #require(await withinHangBound { _ = await takeover.result }, "the takeover never ended")
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        let state = await f.keeper.currentState()
        #expect(state.joins == 2)
        #expect(state.leaves == 1, "the entries were left \(state.leaves) times")
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.keeper.entrySession(for: f.player)?.sessionID == s2, "the newer join's entry was left")
        #expect(!(await f.adapter.membershipSessionIDs(for: f.player).contains(f.session)), "the superseded session stayed bound")
    }

    /// A refused bind leaves no mapping: the teardown ends the session's ticket after the
    /// transport mapped the player. The bind refuses, and the chain undoes the mapping it
    /// inserted, for its connection's generation (on main the mapping stayed: sends to the
    /// player went to the session after the adapter dropped it). The undo's generation compare,
    /// which spares a newer connection's mapping, is `unregisterSession`'s, pinned by
    /// AdapterLateRegistrationTests' refusedBindUndoesItsTransportMapping.
    @Test("A bind refused after the transport mapped the player leaves no mapping of the session")
    func refusedBindLeavesNoMapping() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the join's end never reached its bind")
        try #require(await f.transport.playerSessionsForTesting(f.player) == [f.session], "the transport didn't map the player")
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty, "the refused bind's mapping stayed")
        #expect(await f.adapter.connectionGenerations[f.session] == nil)
        let state = await f.keeper.currentState()
        #expect(state.leaves == state.joins, "an entry of the ended admission wasn't left")
    }
}
