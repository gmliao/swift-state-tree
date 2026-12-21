// #546 B3-2a, plan `Notes/plans/2026-12-11-b3-2-join-chains.md` §3: the join's end as a chain on
// the adapter's core. A disconnect before the bind (until #546 B3-3d 1c-2a, during the transport's await) leaves the keeper's entry
// exactly once (E1, Review 6291879680 S). No E3: the reorder moves only `registerClient`, which
// rewrites the client the connect already bound (`connectClient`), so nothing observes it. Tickless lands: a join is answered in
// its own input turn on either join path, so the cases don't depend on it.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import SwiftStateTurns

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

@PlainData
struct D1bHoldOutput: ResolverOutput {}

/// Holds the CanJoin resolver of a session registered here (d1b); every other session passes.
private enum D1bHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

struct D1bHoldResolver: ContextResolver {
    typealias Output = D1bHoldOutput

    static func resolve(ctx: ResolverContext) async throws -> D1bHoldOutput {
        if let gate = D1bHold.gates.registeredGate(ctx.sessionID) { await gate.arrive() }
        return D1bHoldOutput()
    }
}

/// Counts the frames a connection was sent (x2b: whether the join flipped).
private actor JoinEndChainFrames {
    private(set) var count = 0
    func note() { count += 1 }
}

private struct JoinEndChainRecordingConnection: WebSocketConnection {
    let frames: JoinEndChainFrames
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { await frames.note() }
    func close() async throws {}
}

/// The transport's delegate in place of the adapter: forwards connects and messages, and keeps
/// each disconnect for the test to forward, so the transport's own removal of a connection and
/// the adapter's disconnect run in the order the test picks.
private actor DeferredDisconnectDelegate: TransportDelegate {
    let adapter: TransportAdapter
    private(set) var disconnects: [(SessionID, ClientID)] = []
    /// When set, connects are kept too (r19b): the adapter hasn't heard of a reconnect yet.
    private var keepsConnects = false
    private(set) var connects: [(SessionID, ClientID)] = []
    init(_ adapter: TransportAdapter) { self.adapter = adapter }
    func keepConnects() { keepsConnects = true }
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {
        if keepsConnects { connects.append((sessionID, clientID)); return }
        await adapter.onConnect(sessionID: sessionID, clientID: clientID, authInfo: authInfo)
    }
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async { disconnects.append((sessionID, clientID)) }
    func onMessage(_ message: Data, from sessionID: SessionID) async { await adapter.onMessage(message, from: sessionID) }
    /// Forwards the kept disconnects, oldest first, as the transport would have.
    func forward() async {
        let kept = disconnects
        disconnects.removeAll()
        for (session, client) in kept { await adapter.onDisconnect(sessionID: session, clientID: client) }
    }
}

/// An adapter over a real `WebSocketTransport`, on a tickless land that counts its OnJoin and
/// OnLeave runs and lets a newer join of a player take over its entry.
private struct JoinEndChainFixture {
    let transport = WebSocketTransport()
    let keeper: LandKeeper<JoinEndChainState>
    let adapter: TransportAdapter
    let player = PlayerID("p1")
    let session: SessionID
    let client = ClientID("c1")

    /// `denies`: CanJoin denies every join (r18's denied end).
    init(denies: Bool = false, customTransport: RecordingTransport? = nil, heldSession: SessionID? = nil) async {
        session = heldSession ?? SessionID("s1")
        let definition = Land("join-end-chain", using: JoinEndChainState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                if heldSession != nil {
                    CanJoin(resolvers: D1bHoldResolver.self) { _, _, _, _ in
                        denies ? .deny(reason: "denied") : .allow
                    }
                } else if denies {
                    CanJoin { _, _, _ in .deny(reason: "denied") }
                }
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        keeper = LandKeeper(definition: definition, initialState: JoinEndChainState(), autoStartLoops: false)
        let activeTransport: any Transport = customTransport ?? transport
        adapter = TransportAdapter(keeper: keeper, transport: activeTransport, landID: "join-end-chain")
        if let customTransport { await customTransport.setDelegate(adapter) }
        else { await transport.setDelegate(adapter) }
        await keeper.setTransport(adapter)
    }

    /// Connects the session (generation 1) and holds the join's answer before its decision
    /// (`.joinAnswerStep`, #546 B3-3d 1c-2c; the end chain's transport step until then).
    func connectAndHoldTheTransportStep() async -> TestGate {
        _ = await transport.handleConnection(sessionID: session, connection: JoinEndChainConnection())
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    /// Holds the join's answer before its decision (`.joinAnswerStep`, #546 B3-3d 1c-2c), which
    /// binds; the marker is queued only after this gate.
    func holdAfterTheTransportAnswer() async -> TestGate {
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    func admit() -> Task<TransportAdapter.JoinResult?, any Error> {
        Task { [adapter, player, session, client] in
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: client, sessionID: session,
                authInfo: nil, connectionGeneration: 1,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
    }
}

@Suite("#546 B3-2a: the join's end binds at its commit, after the transport's mapping", .timeLimit(.minutes(2)))
struct JoinEndChainTests {
    /// E1 (Review 6291879680 S; the order forced, Codex r0 (3) on #1320): the connection goes
    /// while the join's end is held before its bind. The transport removes it, with the start's
    /// hold (#546 B3-3d 1c-2a: the start mapped it), and the adapter's disconnect comes after the
    /// end. Since #546 B3-4 D1 (#1272) the bind reads the transport's ledger and refuses (before, it answered success to a closed connection): the end undoes the
    /// admission and leaves the keeper's entry by its generation, and the disconnect, which
    /// finds no member, leaves nothing more. Exactly one leave, nothing bound or mapped.
    @Test("E1: a disconnect before the join's bind leaves the keeper's entry once, and nothing stays bound")
    func disconnectDuringTheTransportStep() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.connectAndHoldTheTransportStep()
        defer { gate.open() }
        let deferred = DeferredDisconnectDelegate(f.adapter)
        await f.transport.setDelegate(deferred)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the join's end never reached its bind")
        // The transport's removal, before the end's mapping; the adapter's disconnect is kept.
        await f.transport.handleDisconnection(sessionID: f.session)
        try #require(await f.transport.connectionGeneration(for: f.session) == nil)
        try #require(await deferred.disconnects.count == 1)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The answer's owed calls (leave or sync) run after it: wait for them (#1105 S-5).
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        let answer = await join.result
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(answer, "a flipped join disconnected during its transport step")
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty, "the transport mapped a removed connection")
        #expect(await f.adapter.knownConnectionGeneration(of: f.session) == nil, "no generation for a mapping the transport refused")
        #expect(await f.keeper.currentState().leaves == 1, "the end didn't leave the entry it refused")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the end bound an ended connection")

        let forwarded = Task { await deferred.forward() }
        try #require(await withinHangBound { await forwarded.value }, "the disconnect never ended")
        let state = await f.keeper.currentState()
        #expect(state.joins == 1)
        #expect(state.leaves == 1, "the entry was left \(state.leaves) times")
        #expect(await f.keeper.playerCount() == 0, "the keeper still holds the entry")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.knownConnectionGeneration(of: f.session) == nil)
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }

    /// E2 (m3 on #1320): the ID reconnects while the join's end is held before its bind. The
    /// start mapped the connection it accepted (generation 1) only, before the keeper's join
    /// (#546 B3-3d 1c-2a), so the later connection, which never joined, gets no player mapping
    /// and no generation. The start's map fence is now r19b's (`JoinStartMappingTests`).
    @Test("E2: a reconnect before the join's bind: the end maps nothing onto the later connection")
    func reconnectDuringTheTransportStep() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.connectAndHoldTheTransportStep()
        defer { gate.open() }
        let deferred = DeferredDisconnectDelegate(f.adapter)
        await f.transport.setDelegate(deferred)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the join's end never reached its bind")
        await f.transport.handleDisconnection(sessionID: f.session)
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let later = try #require(await f.transport.connectionGeneration(for: f.session))
        try #require(later != 1, "control: the reconnect is a later connection")
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty, "the end mapped the player onto the later connection")
        #expect(await f.adapter.knownConnectionGeneration(of: f.session) != later, "the end bound the later connection's generation")

        let forwarded = Task { await deferred.forward() }
        try #require(await withinHangBound { await forwarded.value }, "the disconnect never ended")
        // The leave by generation is an owed call of the join's answer: wait for it before reading the keeper.
        try #require(await withinHangBound { await f.adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
        let state = await f.keeper.currentState()
        #expect(state.leaves == state.joins, "an entry of the join was left \(state.leaves) of \(state.joins) times")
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
        // Nothing half-started: the two checks above show no record of the attempt is left. No
        // second join follows: an adapter isn't reused after `endSessionTicketsForTeardown`, which
        // runs only at the land's destroy and at host shutdown (#1588).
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
        // The answer's owed calls (leave or sync) run after it: wait for them (#1105 S-5).
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        // The join flipped in its OnJoin turn before the teardown (#546 B3-3d 1c-2b): its end
        // answers the flip's success, completed in turn, never a denial (Codex M1 on #1564).
        expectFlippedJoinAnswer(await join.result, "a flipped join's end after the teardown")
        let state = await f.keeper.currentState()
        #expect(state.joins == 1)
        #expect(state.leaves == 1, "the entry was left \(state.leaves) times")
        #expect(await f.keeper.playerCount() == 0, "the keeper still holds the entry")
        #expect(await f.adapter.knownConnectionGeneration(of: f.session) == nil)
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
        try #require(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The answer's owed calls (leave or sync) run after it: wait for them (#1105 S-5).
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty, "the refused bind's mapping stayed")
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        #expect(await f.adapter.knownConnectionGeneration(of: f.session) == nil)
        let state = await f.keeper.currentState()
        #expect(state.leaves == state.joins, "an entry of the ended admission wasn't left")
    }
}

@Suite("#546 B3-1c: only a bound join registers a mapping", .timeLimit(.minutes(2)))
struct JoinStartMappingTests {
    /// Holds the start at `point`, its first arrival.
    private func hold(_ f: JoinEndChainFixture, at point: TransportAdapterHoldPoint) async -> TestGate {
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(point, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    // performJoin delegates to admitJoin before checking the result. A disconnected start
    // returns nil before the flip wait, so both public entries exercise this same refusal.
    @Test("A direct join without a generation cannot revive a disconnected session", arguments: [false, true])
    func directDisconnectAheadOfStart(webSocket: Bool) async throws {
        try await checkDisconnectedStart(await JoinEndChainFixture(), webSocket: webSocket)
    }

    @Test("A custom transport cannot revive a disconnected session with a direct join")
    func customDisconnectAheadOfStart() async throws {
        let f = await JoinEndChainFixture(customTransport: RecordingTransport())
        try await checkDisconnectedStart(f, webSocket: false)
    }

    private func checkDisconnectedStart(_ f: JoinEndChainFixture, webSocket: Bool) async throws {
        await f.keeper.awaitInitialization()
        let start = TestGate()
        defer { start.open() }
        if webSocket {
            _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        } else {
            await f.adapter.onConnect(sessionID: f.session, clientID: f.client)
        }
        let join = Task { [adapter = f.adapter, player = f.player, session = f.session, client = f.client] in
            await start.arrive()
            let request = PlayerSession(playerID: player.rawValue)
            return try await adapter.admitJoin(
                playerSession: request, clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        try #require(await start.waitForArrivals(1))
        if webSocket {
            await f.transport.handleDisconnection(sessionID: f.session)
        } else {
            await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        }
        start.open()
        let result = try await join.value
        #expect(result == nil)
        #expect(await f.keeper.currentState().joins == 0)
        #expect(await f.keeper.entrySession(for: f.player) == nil)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.joinStartsUnmapped == 1)
        await f.keeper.forceShutdown()
    }

    /// r19 (B4; accepted generation): the transport removes the connection before the start's map.
    /// The map answers nothing, so no keeper join runs (no OnJoin), the join answers nothing and
    /// nothing is held or bound. Mutant M-D2d-b: the unmapped start goes on to the keeper's join.
    @Test("r19: a connection removed before the start's map starts no keeper join")
    func mapRefusedSkipsTheKeeperJoin() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = await hold(f, at: .joinStartEntry)
        defer { gate.open() }
        let deferred = DeferredDisconnectDelegate(f.adapter)
        await f.transport.setDelegate(deferred)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the start never reached the ledger")
        await f.transport.handleDisconnection(sessionID: f.session)
        try #require(await f.transport.connectionGeneration(for: f.session) == nil)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the start never ended")
        #expect(try await join.value == nil, "an unmapped start answered a join")
        #expect(await f.keeper.currentState().joins == 0, "a keeper join ran for a connection the transport removed")
        #expect(await f.adapter.joinStartsUnmapped == 1)
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await !f.adapter.joinBookkeepingForTesting(f.session).expectedAdmission, "the unmapped start left its record")
        #expect(await f.adapter.membershipLanesForTesting().allFree)
        let forwarded = Task { await deferred.forward() }
        try #require(await withinHangBound { await forwarded.value }, "the disconnect never ended")
        #expect(await f.keeper.currentState().leaves == 0)
    }

    /// r19b / J3. Hold CanJoin after the accepted generation has been captured.
    /// The reconnect reaches only the socket ledger, so only the admission check can refuse.
    @Test("r19b: a reconnect after the start and before admission is refused")
    func reconnectBetweenMapAndAdmissionIsNotAdmitted() async throws {
        let session = D1bHold.gates.fresh { SessionID("reconnect-\($0)") }
        let gate = D1bHold.gates.gate(session)
        let f = await JoinEndChainFixture(heldSession: session)
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        defer { gate.open() }
        let deferred = DeferredDisconnectDelegate(f.adapter)
        await f.transport.setDelegate(deferred)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the start never reached its gate")
        try #require(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        // Neither the disconnect nor the reconnect reaches the adapter before the admission: the
        // attempt's record stays live, so only the ledger can refuse it.
        await deferred.keepConnects()
        await f.transport.handleDisconnection(sessionID: f.session)
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let later = try #require(await f.transport.connectionGeneration(for: f.session))
        try #require(later != 1, "control: the reconnect is a later connection")
        try #require(await deferred.connects.count == 1)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(try await join.value == nil, "a join mapped on an ended connection answered success")
        #expect(await f.adapter.endedConnectionAdmissionsRefused == 1, "the admission's ledger read didn't refuse the mapped generation")
        #expect(await f.adapter.inTurnAdmissionCountForTesting == 0, "the keeper's step admitted a join mapped on an ended connection")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.knownConnectionGeneration(of: f.session) == nil)
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        // The join end's own admission refused it too (Codex S1 on #1553): had it admitted, the
        // bind's ledger read would have undone it, counted here.
        #expect(await f.adapter.endedConnectionBindsRefused == 0, "the join end's admission admitted a join mapped on an ended connection")
        // The refused admission never queues a registration.
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.transport.lateMappingCommits == 0, "a hold was committed after its drop")
        let state = await f.keeper.currentState()
        #expect(state.joins == 1)
        #expect(state.leaves == 1, "the refused admission's entry was left \(state.leaves) times")
        let forwarded = Task { await deferred.forward() }
        try #require(await withinHangBound { await forwarded.value }, "the disconnect never ended")
        #expect(await f.keeper.currentState().leaves == 1)
    }

    /// r18 checks that only a successful decision queues one registration.
    @Test("r18: only the bound end registers a mapping", arguments: [JoinStartMappingEnd.fencedStart, .disconnectedBeforeTheEnd, .bound])
    func everyEndSettlesTheMappingHold(_ end: JoinStartMappingEnd) async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate(), queued = TestGate()
        defer { gate.open() }
        // Counts every item's place-taking without holding it: the start is the first.
        queued.open()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinStartEntry, arrival: 1) { await gate.arrive() }
            .on(.membershipQueued) { await queued.arrive() }
            .hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the start never reached its gate")
        try #require(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        switch end {
        case .fencedStart:
            await f.adapter.endSessionTicketsForTeardown()
        case .disconnectedBeforeTheEnd:
            // The adapter's disconnect, queued behind the held start: it runs before the join's
            // end item (an end never passes a disconnect), so the end binds nothing.
            Task { await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client) }
            try #require(await queued.waitForArrivals(2), "the disconnect never queued behind the start")
        case .bound:
            break
        }
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // Wait for the answer's follow-up work.
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        // r18's extension (1c-2c): every answer is taken, its caller answered and any kept user
        // error removed.
        let residue = await f.adapter.joinAnswerResidueForTesting()
        #expect(residue == (0, 0, 0), "the \(end) end left join-answer state: \(residue)")
        // Exactly once (Codex S2, Review on #1553): one registration on bind, none on refusal.
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == (end == .bound ? 1 : 0))
        #expect(await f.transport.lateMappingCommits == 0, "unexpected late registration")
        let record = await f.transport.playerSessionsForTesting(f.player).contains(f.session)
        if end == .bound {
            #expect(try await join.value?.playerID == f.player)
            #expect(record)
        } else {
            #expect(!record)
            #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        }
    }
}

extension JoinStartMappingTests {
    /// r18 and F1. A public player send during CanJoin must never reach a denied joiner.
    /// A refused join never enters playerSessions, even for the direct public path (#1710).
    @Test("r18: a denied join never registers or receives a player send")
    func deniedEndNeverRegisters() async throws {
        let session = D1bHold.gates.fresh { SessionID("denied-\($0)") }
        let gate = D1bHold.gates.gate(session)
        defer { gate.open() }
        let f = await JoinEndChainFixture(denies: true, heldSession: session)
        let frames = WindowFrames()
        _ = await f.transport.handleConnection(sessionID: session, connection: WindowRecordingConnection(frames: frames))
        let join = f.admit()
        try #require(await gate.waitForArrivals(1, within: testHangBound))
        await f.adapter.waitForOutboundIdleForTesting()
        await f.transport.send(Data("denied".utf8), to: .player(f.player))
        await f.transport.send(Data("marker".utf8), to: .session(session))
        try #require(await withinHangBound { await frames.waitFor("marker") })
        #expect(await frames.count == 1)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
        #expect(try await join.value == nil)
        #expect(await f.keeper.currentState().joins == 0)
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.transport.lateMappingCommits == 0, "unexpected late registration")
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
    }

    @Test("r18: a refused concurrent start never registers over the original join")
    func refusedStartUndoesItsHoldOnce() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let outcome = TestGate()
        defer { outcome.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        let first = f.admit()
        try #require(await outcome.waitForArrivals(1), "the first join's outcome never came")
        let refusedBefore = await f.adapter.staleJoinAttemptsRefused
        let second = f.admit()
        try #require(await withinHangBound { _ = await second.result }, "the second join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try await second.value == nil, "a second join of the session started")
        #expect(await f.adapter.staleJoinAttemptsRefused == refusedBefore + 1)
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.transport.lateMappingCommits == 0, "unexpected late registration")
        outcome.open()
        try #require(await withinHangBound { _ = await first.result }, "the first join never ended")
        // The answer's owed calls (leave or sync) run after it: wait for them (#1105 S-5).
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try await first.value?.playerID == f.player)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == 1)
        #expect(await f.transport.lateMappingCommits == 0, "unexpected late registration")
        let record = await f.transport.playerSessionsForTesting(f.player).contains(f.session)
        #expect(record)
    }
}

enum JoinStartMappingEnd: String, Sendable, CustomTestStringConvertible {
    case fencedStart, disconnectedBeforeTheEnd, bound
    var testDescription: String { rawValue }
}

/// What comes while the start's map is in flight (#546 B3-3d 1c-2d): the start holds only its
/// session's lane across the map.
enum DuringTheMap: String, Sendable, CustomTestStringConvertible {
    /// X2: the land's teardown.
    case teardown
    /// The session's own disconnect, an item of the same lane.
    case disconnect
    var testDescription: String { rawValue }
}

extension JoinStartMappingTests {
    /// X2. Teardown fences the start. Disconnect waits for the session lane.
    @Test("X2: teardown or disconnect during the ledger read leaves no mapping", arguments: [DuringTheMap.teardown, .disconnect])
    func duringTheMapSettlesTheHoldOnce(_ during: DuringTheMap) async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate(), queued = TestGate()
        defer { gate.open() }
        queued.open()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinStartEntry, arrival: 1) { await gate.arrive() }
            .on(.membershipQueued) { await queued.arrive() }
            .hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the start never reached the ledger")
        var disconnect: Task<Void, Never>?
        switch during {
        case .teardown:
            await f.adapter.endSessionTicketsForTeardown()
        case .disconnect:
            disconnect = Task { await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client) }
            try #require(await queued.waitForArrivals(2), "the disconnect never queued behind the start")
            #expect(await f.keeper.currentState().leaves == 0, "the disconnect ran during the start's map")
            // The start owns the session's lane across its map, with the disconnect its one
            // waiter; the start takes no place on the land's lane (the disconnect does), and the
            // session is still connected.
            let lanes = await f.adapter.membershipLanesForTesting()
            let lane = lanes.sessions[f.session]
            let owner = try #require(lane?.owner, "the start doesn't own its session's lane during the map")
            guard case .item(let start) = owner else { Issue.record("the start's lane is owned by a leave: \(owner)"); return }
            #expect(lane?.queue.count == 1, "the session's lane holds \(lane?.queue.count ?? 0) waiters, not the disconnect alone")
            #expect(lanes.land.owner != .item(start) && !lanes.land.queue.contains(start), "the start holds a place on the land's lane")
            #expect(await f.adapter.isConnected(sessionID: f.session))
        }
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        if let disconnect {
            try #require(await withinHangBound { await disconnect.value }, "the disconnect never ended")
        }
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        let residue = await f.adapter.joinAnswerResidueForTesting()
        #expect(residue == (0, 0, 0), "the \(during) case left join-answer state: \(residue)")
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
        let state = await f.keeper.currentState()
        switch during {
        case .teardown:
            #expect(try await join.value == nil, "a start the teardown fenced answered a join")
            #expect(state.joins == 0, "the fenced start ran a keeper join")
        case .disconnect:
            #expect(state.joins == state.leaves, "the disconnect left the entry \(state.leaves) times for \(state.joins) joins")
        }
    }
}

/// #546 B3-3d 1c-2c, rows x1–x3: the owed command's ends (plan §R6.12 X1–X3, §R6.4).
@Suite("#546 B3-3d 1c-2c: the owed command's ends (x1–x3)", .serialized, .timeLimit(.minutes(2)))
struct JoinOwedCommandEndsTests {
    /// x1 checks the started-record bound that replaced join mail credits.
    @Test("x1: a start refused before its act makes no owed command: no answer state, no started record")
    func refusedStartMakesNoOwedCommand() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinStartEntry, arrival: 1) { await gate.arrive() }.hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the start never reached its gate")
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try await join.value == nil)
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
        #expect(await f.adapter.sessionsRead { $0.joinStarts.isEmpty })
        #expect(f.adapter.reserveMail() == nil)
    }

    /// x2: the teardown's ticket end, through the direct API, while a keeper join is held that
    /// isn't draining. The teardown can't fence an admission: the keeper's join admits and flips
    /// in its step, and the answer's decision binds it, as on main. Z (the teardown's latch) is
    /// reply-only (#548). Production can't reach this order: the destroy path drains the keeper
    /// first (rows d1, d1b), and the host shutdown stops the transport right after the teardown
    /// (#1588).
    @Test("x2: a teardown by the direct API during a keeper join that isn't draining: the join binds and flips (the teardown can't fence an admission; production's paths can't reach this order)")
    func teardownDuringTheKeeperJoin() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate()
        defer { gate.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await gate.arrive() }.hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the keeper's join never started")
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try await join.value?.playerID == f.player, "the flipped join didn't bind")
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session))
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == 1)
        #expect(await f.transport.lateMappingCommits == 0)
        #expect(await !f.adapter.joinBookkeepingForTesting(f.session).expectedAdmission, "the attempt's record stayed")
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// x2c (#548): x2 with the join's flip held. Z is reply-only, so the answer is the bound
    /// success before the flip runs (as #1588's arm B); released, the flip runs and the join
    /// stays bound, as in x2: one flip, the session a member, its mapping active.
    @Test("x2c: a teardown during the keeper's join, its flip held then released: the join binds, as in x2")
    func teardownDuringTheKeeperJoinFlipHeld() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        await f.adapter.setJoinFlipHeldForTesting(true)
        let gate = TestGate()
        defer { gate.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await gate.arrive() }.hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the keeper's join never started")
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        // The flip still held: the answer is the bound success, before any flip.
        try #require(await withinHangBound { _ = await join.result }, "the join wasn't answered while its flip was held")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try await join.value?.playerID == f.player, "the held join wasn't answered its bound success")
        #expect(await f.adapter.inTurnJoinFlips == 0, "the join flipped while its flip was held")
        await f.adapter.setJoinFlipHeldForTesting(false)
        await f.adapter.syncNow()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.inTurnJoinFlips == 1)
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session])
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session))
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// d1 (#548, Review's Arm D): the destroy path drains the keeper before it tears the adapter
    /// down, and the join flow's commit refuses a draining land, so a keeper join crossing that
    /// teardown never admits or flips: no mapping, no frame, no member.
    @Test("d1: the destroy path refuses a keeper join crossing the teardown")
    func destroyRefusesAJoinCrossingTheTeardown() async throws {
        let f = await JoinEndChainFixture()
        let frames = JoinEndChainFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainRecordingConnection(frames: frames))
        let gate = TestGate()
        defer { gate.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await gate.arrive() }.hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the keeper's join never started")
        let shutdown = Task { await f.keeper.forceShutdown() }
        try #require(await withinHangBound { await shutdown.value }, "the keeper's destroy never ended")
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        let result = await join.result
        #expect(throws: JoinError.landShuttingDown) { try result.get() }
        #expect(await f.adapter.inTurnJoinFlips == 0, "the join flipped across the destroy")
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await frames.count == 0, "a frame reached the client of a join refused by the destroy")
    }

    /// d1b (#548): the drain reaches a keeper join that is past its intake, held in its CanJoin
    /// resolver. `forceShutdown` sets the drain and is held at its start; the resolver is then
    /// released while the drain is still held: the join flow's drain answer refuses it
    /// (`onDrain`, the seam's refusal), so nothing commits, flips or maps, and the client gets
    /// no frame.
    @Test("d1b: a keeper join held in its CanJoin resolver while the land drains is refused by the drain")
    func drainRefusesAJoinHeldInItsResolver() async throws {
        let transport = WebSocketTransport()
        let session = D1bHold.gates.fresh { SessionID("d1b-\($0)") }
        let resolverGate = D1bHold.gates.gate(session)
        let definition = Land("join-end-chain-d1b", using: JoinEndChainState.self) {
            Rules {
                CanJoin(resolvers: D1bHoldResolver.self) { _, _, _, _ in .allow }
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        let keeper = LandKeeper(definition: definition, initialState: JoinEndChainState(), autoStartLoops: false) // keeper-entry: allow the row holds the keeper's drain start, which the harness doesn't expose
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "join-end-chain-d1b") // keeper-entry: allow the adapter of the keeper above
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let player = PlayerID("p1")
        let frames = JoinEndChainFrames()
        _ = await transport.handleConnection(sessionID: session, connection: JoinEndChainRecordingConnection(frames: frames))
        let drain = TestGate()
        defer { drain.open(); resolverGate.open() }
        await keeper.installHolds(holdsDrainStart: true, HoldRegistry<LandKeeperHoldPoint>().on(.drainStart, arrival: 1) { await drain.arrive() }.hook)
        let join = Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: 1, joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        try #require(await resolverGate.waitForArrivals(1), "the join's CanJoin resolver never ran")
        let shutdown = Task { await keeper.forceShutdown() }
        try #require(await drain.waitForArrivals(1), "the drain never started")
        resolverGate.open()
        // The drain still held: the seam refuses the join.
        try #require(await withinHangBound { _ = await join.result }, "the join wasn't refused while the drain was held")
        let result = await join.result
        #expect(throws: JoinError.landShuttingDown) { try result.get() }
        drain.open()
        try #require(await withinHangBound { await shutdown.value }, "the keeper's destroy never ended")
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        await adapter.waitForOutboundIdleForTesting()
        #expect(await adapter.inTurnJoinFlips == 0, "the join flipped across the drain")
        #expect(await transport.playerSessionsForTesting(player).contains(session) == false)
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await keeper.currentState().joins == 0, "the drained join ran OnJoin")
        #expect(await frames.count == 0, "a frame reached the client of a join refused by the drain")
    }

    /// x2b (#548, Review's probe on 3355a8496): under the teardown's latch (Z), a join whose flip
    /// already ran before its answer's decision stays on the flipped-success path: Z changes no
    /// cell, flipped or not. The client got its JoinResponse and first sync, so the entry is kept
    /// and the adapter's members agree with it; nothing is answered `landClosed`.
    @Test("x2b: a teardown during the keeper's join whose flip ran first: the success stands, the entry and members kept")
    func teardownThenFlipBeforeTheAnswer() async throws {
        let transport = WebSocketTransport()
        let definition = Land("join-end-chain-flip", using: JoinEndChainState.self) {
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        // Loops on: the keeper's sync phase flips the join in its commit step.
        let keeper = LandKeeper(definition: definition, initialState: JoinEndChainState(), autoStartLoops: true) // keeper-entry: allow the row needs the keeper's own loops to flip the join before its answer
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "join-end-chain-flip") // keeper-entry: allow the adapter of the keeper above, whose own loops flip the join
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let session = SessionID("s1"), player = PlayerID("p1")
        let frames = JoinEndChainFrames()
        _ = await transport.handleConnection(sessionID: session, connection: JoinEndChainRecordingConnection(frames: frames))
        let gate = TestGate()
        defer { gate.open() }
        await keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await gate.arrive() }.hook)
        let join = Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: ClientID("c1"), sessionID: session,
                authInfo: nil, connectionGeneration: 1, joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        try #require(await gate.waitForArrivals(1), "the keeper's join never started")
        await adapter.endSessionTicketsForTeardown()
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        await adapter.waitForOutboundIdleForTesting()
        let result = await join.result
        let received = await frames.count
        #expect(received > 0, "control: the join didn't flip before its answer (no frame reached the client)")
        #expect((try? result.get())??.playerID == player, "a flipped join was not answered its success: \(result)")
        #expect(await keeper.entrySession(for: player)?.sessionID == session, "the flipped join's entry was left")
        #expect(await keeper.currentState().leaves == 0)
        #expect(await adapter.joinedSessionIDs() == [session], "the adapter's members disagree with the kept entry")
        _ = await withinHangBound { await keeper.forceShutdown() }
    }

    /// x3: the connection disappears before the decision. No registration is owed.
    @Test("x3: a transport disconnect before the answer's step: no mapping is left or committed, and the record goes")
    func disconnectDuringTheKeeperJoin() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the answer never reached its step")
        try #require(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        await f.transport.handleDisconnection(sessionID: f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        #expect(await f.transport.lateMappingCommits == 0, "the hold was committed after the removal")
        #expect(await !f.adapter.joinBookkeepingForTesting(f.session).expectedAdmission, "the attempt's record stayed")
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// r31b (plan §R6.11 rev 8): the first join on a fresh adapter, with no credit available before
    /// any step. Its answer's step starts `.joinAnswers`, so the decision's output isn't dropped.
    @Test("r31b: the first join on a cold adapter settles, and no output is dropped")
    func coldAdapterFirstJoinSettles() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        #expect(f.adapter.reserveMail() == nil)
        let dropped = await f.adapter.coreDroppedOutputsForTesting
        let join = f.admit()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try await join.value?.playerID == f.player)
        #expect(await f.adapter.coreDroppedOutputsForTesting == dropped, "the decision's output was dropped")
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// r31 (plan §R6.11): the teardown, then the answer's step. `.joinAnswers` is never ended,
    /// so the decision's flush still runs after the membership teardown: the caller is answered,
    /// the record goes and no output is dropped. Mutant M-R7.4 (the output on `.membership`):
    /// this row goes red, the drop counted.
    @Test("r31: an answer taken after the teardown still reaches its decision; no output is dropped")
    func answerSettlesAfterTeardown() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let stale = await f.adapter.staleJoinAttemptsRefused
        let join = f.admit()
        try #require(await gate.waitForArrivals(1), "the answer never reached its step")
        let dropped = await f.adapter.coreDroppedOutputsForTesting
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the caller was never answered after the teardown")
        // The flipped join keeps its answer. D2 removed the builder-less answer (#1333).
        #expect(await f.adapter.staleJoinAttemptsRefused == stale)
        #expect(try await join.value?.playerID == f.player)
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await f.adapter.coreDroppedOutputsForTesting == dropped, "the decision's output was dropped after the teardown")
        #expect(await !f.adapter.joinBookkeepingForTesting(f.session).expectedAdmission, "the attempt's record stayed")
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }
}

extension JoinEndChainFixture {
    /// The fixture's join with the router's attempt mark passed in, as the router passes it.
    func admit(attemptEnd: JoinAttemptEnd, number: UInt64 = 1, session: SessionID? = nil, client: ClientID? = nil) -> Task<TransportAdapter.JoinResult?, any Error> {
        let session = session ?? self.session, client = client ?? self.client
        return Task { [adapter, player] in
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: client, sessionID: session,
                authInfo: nil, connectionGeneration: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound),
                joinAttempt: number, joinDeadline: nil, attemptEnd: attemptEnd)
        }
    }

    /// Cell 8 (§R6.3, retryable): the router ends the attempt (its `removeSession` mark, the
    /// forwarded disconnect not yet in) after the keeper's commit inserted the entry and before
    /// the admission's advance, in the same step: a cross-thread race, forced by the test hook.
    /// The keeper inserts, the admission refuses the ended attempt, the connection stays open.
    func joinEndedAtItsAdmission(holdingTheOwedLeave leave: TestGate? = nil) async throws -> Task<TransportAdapter.JoinResult?, any Error> {
        _ = await transport.handleConnection(sessionID: session, connection: JoinEndChainConnection())
        if let leave {
            await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerOwedLeave, arrival: 1) { await leave.arrive() }.hook)
        }
        let attemptEnd = JoinAttemptEnd()
        let target = session
        await adapter.setBeforeAdmissionAdvanceForTesting { if $0 == target { attemptEnd.markEnded() } }
        return admit(attemptEnd: attemptEnd)
    }
}

/// #546 B3-3d 1c-2c: cell 8 (retryable) and the owed leave's window (M8, Review H1, H1b).
@Suite("#546 B3-3d 1c-2c: an attempt the router ended after the keeper's insert", .serialized, .timeLimit(.minutes(2)))
struct JoinAnswerRetryableCellTests {
    @Test("Teardown answers a router-ended builder attempt with landClosed without counting a stale refusal")
    func teardownAfterRouterEndedAttempt() async throws {
        let f = await JoinEndChainFixture()
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let stale = await f.adapter.staleJoinAttemptsRefused
        let join = try await f.joinEndedAtItsAdmission()
        try #require(await gate.waitForArrivals(1))
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        let result = await join.result
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(throws: JoinFlipError.landClosed) { try result.get() }
        #expect(await f.adapter.staleJoinAttemptsRefused == stale)
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// M8: the stale refusal, not the unattached one. The answer is nil, counted as stale, and
    /// the keeper's entry is left by its generation. Mutant M8 (the `mayBeAdmitted` branch
    /// skipped) throws `JoinFlipError.notAttached` here: the connection is still open.
    @Test("M8: a join the router ended after the keeper's insert is refused as stale, and its entry left")
    func routerEndedAttemptIsRefusedAsStale() async throws {
        let f = await JoinEndChainFixture()
        let stale = await f.adapter.staleJoinAttemptsRefused
        let join = try await f.joinEndedAtItsAdmission()
        let result = await join.result
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(throws: Never.self, "the ended attempt wasn't answered the stale refusal") { _ = try result.get() }
        #expect(try result.get() == nil)
        #expect(await f.adapter.staleJoinAttemptsRefused == stale + 1)
        #expect(await f.keeper.entrySession(for: f.player) == nil, "the inserted entry stayed")
        #expect(await f.keeper.currentState().leaves == 1)
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }

    /// H1 (Review on 2c): a caller that retries on the same open session once answered finds
    /// the refused attempt's entry gone, as on main, where the end left it before answering.
    /// The owed leave is held: the first join isn't answered while it is (the answer waits for
    /// the leave), and a retry sent once it is answered joins.
    @Test("H1: a retry on the same session after the refused join's answer joins")
    func retryAfterTheAnswerJoins() async throws {
        let f = await JoinEndChainFixture()
        let leave = TestGate(), answered = TestGate()
        defer { leave.open(); answered.open() }
        let first = try await f.joinEndedAtItsAdmission(holdingTheOwedLeave: leave)
        let retry = Task { () -> Result<TransportAdapter.JoinResult?, any Error> in
            _ = await first.result
            await answered.arrive()
            return await f.admit().result
        }
        try #require(await leave.waitForArrivals(1), "the refused join's leave was never owed")
        // One hop for a caller answered before the leave to arrive (round-2 mutant R3).
        await Task.yield()
        #expect(answered.arrivalCount == 0, "the refused join was answered before its entry's leave")
        answered.open()
        leave.open()
        let retried = await retry.value
        #expect(try retried.get()?.playerID == f.player, "the retry was refused: \(retried)")
    }

    /// H1b (Review on 2c, characterization): the player reconnects on a new session inside the
    /// refused join's owed-leave window. The keeper still has the old entry, so the new join
    /// takes it over; the old entry gets one OnLeave in all, and the new session is joined.
    @Test("H1b: a reconnect on a new session inside the owed leave's window takes the old entry over, with one OnLeave")
    func reconnectInsideTheOwedLeaveWindow() async throws {
        let f = await JoinEndChainFixture()
        let leave = TestGate()
        defer { leave.open() }
        let first = try await f.joinEndedAtItsAdmission(holdingTheOwedLeave: leave)
        try #require(await leave.waitForArrivals(1), "the refused join's leave was never owed")
        let s2 = SessionID("s2")
        _ = await f.transport.handleConnection(sessionID: s2, connection: JoinEndChainConnection())
        let second = f.admit(attemptEnd: JoinAttemptEnd(), session: s2, client: ClientID("c2"))
        leave.open()
        _ = await first.result
        let reconnected = await second.result
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        let state = await f.keeper.currentState()
        let entry = await f.keeper.entrySession(for: f.player)
        #expect(try reconnected.get()?.sessionID == s2)
        #expect(entry?.sessionID == s2, "the reconnect's entry was left by the old attempt's owed leave")
        #expect(state.leaves == 1)
    }

    /// Cell 6 (§R6.3, `detached`, Review S-1): an inserted join the admission refused (its attempt
    /// ended in the step), then the session's disconnect before the answer's decision. The entry
    /// is left once, and nothing is bound or kept.
    @Test("Cell 6: an inserted, unadmitted join whose session disconnected before its answer leaves its entry once")
    func detachedCellLeavesTheEntryOnce() async throws {
        let f = await JoinEndChainFixture()
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let join = try await f.joinEndedAtItsAdmission()
        try #require(await gate.waitForArrivals(1), "the answer never reached its step")
        await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        gate.open()
        let result = await join.result
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(try result.get() == nil)
        let state = await f.keeper.currentState()
        #expect(state.joins == 1 && state.leaves == 1, "joins \(state.joins), leaves \(state.leaves)")
        #expect(await f.keeper.entrySession(for: f.player) == nil)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
        #expect(await f.transport.mappingAttempts == 0)
    }

    /// Cell 7 (§R6.3, C-M5): p1 joined on s1; a takeover join of p1 on s2 is inserted (retiring
    /// s1) but not admitted, and s2 is closed outside the lanes before its answer's step. The
    /// entry is left and nothing of p1 stays: the slot s2's live attempt kept is released. The
    /// close's own end of the attempt already releases it, and an unadmitted attempt set nothing
    /// else the last-session clear removes, so the cell's owed clear is idempotent here: the
    /// clear's own witness is its completion input, sent once after the leave
    /// (`.joinAnswerLeaveCompleted`; round-2 mutant R5, the owed clear dropped, sends none).
    @Test("Cell 7: an inserted, unadmitted join of a closed connection leaves its entry and keeps no slot")
    func closedUnadmittedTakeoverReleasesTheSlot() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let first = f.admit()
        #expect(try await first.value?.sessionID == f.session)
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        try #require(await f.adapter.getPlayerSlot(for: f.player) != nil, "control: p1 holds a slot")
        let s2 = SessionID("s2")
        _ = await f.transport.handleConnection(sessionID: s2, connection: JoinEndChainConnection())
        let attemptEnd = JoinAttemptEnd()
        await f.adapter.setBeforeAdmissionAdvanceForTesting { if $0 == s2 { attemptEnd.markEnded() } }
        let gate = TestGate(), cleared = TestGate()
        cleared.open()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinAnswerStep, arrival: 1) { await gate.arrive() }
            .on(.joinAnswerLeaveCompleted) { await cleared.arrive() }
            .hook)
        let second = f.admit(attemptEnd: attemptEnd, session: s2, client: ClientID("c2"))
        try #require(await gate.waitForArrivals(1), "s2's answer never reached its step")
        await f.adapter.sendFinalFrameAndClose(Data(), kind: .text, to: s2)
        gate.open()
        _ = await second.result
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await f.keeper.entrySession(for: f.player) == nil, "s2's inserted entry stayed")
        #expect(await f.adapter.getPlayerSlot(for: f.player) == nil, "cell 7 didn't clear the player: its slot stayed")
        #expect(cleared.arrivalCount == 1, "cell 7's owed last-session clear was sent \(cleared.arrivalCount) times")
    }

    /// Review-2 on 2c (red at ebf6354b4: the keeper kept the player, OnLeave never ran): the
    /// joiner disconnects after its answer and before the owed commit. The player leaves the
    /// keeper once, and no mapping is committed for the removed connection.
    @Test("Review-2: a disconnect between the answer and the owed commit leaves the keeper's player once")
    func disconnectBeforeTheOwedCommitLeavesThePlayer() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let commit = TestGate()
        defer { commit.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationBound, arrival: 1) { await commit.arrive() }.hook)
        let join = f.admit()
        try #require(await commit.waitForArrivals(1), "the owed commit was never reached")
        #expect(try await join.value?.playerID == f.player, "control: the join was answered bound before its commit")
        await f.transport.handleDisconnection(sessionID: f.session)
        commit.open()
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        // The transport's disconnect returns after the adapter's, whose keeper leave it awaits.
        let left = await f.keeper.entrySession(for: f.player) == nil
        let state = await f.keeper.currentState()
        #expect(left, "the keeper kept the disconnected joiner")
        #expect(state.leaves == 1)
        #expect(await f.transport.playerSessionsForTesting(f.player).contains(f.session) == false)
    }

    /// Option B puts the old registration ahead of the takeover close on the FIFO,
    /// so the old late-commit increment cannot occur. Adapter events follow the close.
    /// F3 (#1710) tracks a second ordering domain on the same socket. Public WST player
    /// sends bypass the writer, a window also present on main for ordinary takeovers.
    @Test("Adapter player sends after takeover reach only the replacement")
    func takeoverInsideTheWindowKeepsTheNewMapping() async throws {
        let f = await JoinEndChainFixture()
        let s1Frames = WindowFrames(), s1bFrames = WindowFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: WindowRecordingConnection(frames: s1Frames))
        let commit = TestGate()
        defer { commit.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationBound, arrival: 1) { await commit.arrive() }.hook)
        let join = f.admit()
        try #require(await commit.waitForArrivals(1), "s1's owed commit was never reached")
        #expect(try await join.value?.sessionID == f.session, "control: s1 was answered bound before its commit")
        let s1b = SessionID("s1b"), c1b = ClientID("c2")
        _ = await f.transport.handleConnection(sessionID: s1b, connection: WindowRecordingConnection(frames: s1bFrames))
        let takeover = f.admit(attemptEnd: JoinAttemptEnd(), session: s1b, client: c1b)
        #expect(try await takeover.value?.sessionID == s1b, "s1b didn't take p1 over")
        let marker = "after-takeover"
        await f.adapter.sendEvent(AnyServerEvent(WriterEvent(message: marker)), to: .player(f.player))
        commit.open()
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        try #require(await s1Frames.closed.waitForArrivals(1, within: testHangBound))
        #expect(s1Frames.closed.arrivalCount == 1)
        #expect(await f.transport.playerSessionsForTesting(f.player) == [s1b])
        await f.transport.send(Data("to-p1".utf8), to: .player(f.player))
        try #require(await withinHangBound { await s1bFrames.waitFor("to-p1") })
        #expect(await s1bFrames.hasSubstring(marker))
        #expect(await !s1Frames.hasSubstring(marker))
        #expect(await !s1Frames.contains("to-p1"))
    }

    /// F3 (#1710). This pins today's bypass and should turn red when the two paths are ordered.
    @Test("A public WebSocket player send can reach the old socket before its takeover close")
    func publicPlayerSendBypassesHeldClose() async throws {
        let f = await JoinEndChainFixture()
        let old = WindowFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: WindowRecordingConnection(frames: old))
        try #require(try await f.admit().value?.sessionID == f.session)
        await f.adapter.waitForOutboundIdleForTesting()
        let held = TestGate()
        defer { held.open() }
        let writer = await f.adapter.outboundWriter
        AdapterTestPort.holdWriter(writer) { await held.arrive() }
        try #require(await held.waitForArrivals(1, within: testHangBound))
        let next = SessionID("s1b")
        _ = await f.transport.handleConnection(sessionID: next, connection: JoinEndChainConnection())
        let takeover = f.admit(attemptEnd: JoinAttemptEnd(), session: next, client: ClientID("c2"))
        try #require(try await takeover.value?.sessionID == next)
        await f.transport.send(Data("public-window".utf8), to: .player(f.player))
        await f.transport.send(Data("barrier".utf8), to: .session(f.session))
        try #require(await withinHangBound { await old.waitFor("barrier") })
        #expect(await old.contains("public-window"))
        held.open()
        await f.adapter.waitForOutboundIdleForTesting()
        try #require(await old.closed.waitForArrivals(1, within: testHangBound))
        #expect(await f.transport.playerSessionsForTesting(f.player) == [next])
    }
}

private actor WindowFrames {
    nonisolated let closed = TestGate()
    func hasSubstring(_ marker: String) -> Bool { texts.contains { $0.contains(marker) } }
    private var texts: [String] = []
    private var waiters: [(String, CheckedContinuation<Void, Never>)] = []
    func note(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        texts.append(text)
        let ready = waiters.filter { $0.0 == text }
        waiters.removeAll { $0.0 == text }
        for (_, waiter) in ready { waiter.resume() }
    }
    /// Returns once a frame with `text` arrived (resumed by the arrival, not by polling).
    func waitFor(_ text: String) async {
        if texts.contains(text) { return }
        await withCheckedContinuation { waiters.append((text, $0)) }
    }
    var count: Int { texts.count }
    func contains(_ text: String) -> Bool { texts.contains(text) }
}

private struct WindowRecordingConnection: WebSocketConnection {
    let frames: WindowFrames
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { await frames.note(data) }
    func close() async throws {
        frames.closed.open()
        await frames.closed.arrive()
    }
}

extension JoinOwedCommandEndsTests {
    #if DEBUG
    enum GapEnd: Sendable { case retry, disconnect, teardown }

    @Test("J9/J12/J13: expiry at handoff has one answer and no keeper work", arguments: [GapEnd.retry, .disconnect, .teardown])
    func expiryAtHandoff(_ ender: GapEnd) async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        if ender == .retry {
            try #require(try await f.admit(attemptEnd: JoinAttemptEnd()).value != nil)
            await f.adapter.waitForOutboundIdleForTesting()
            try #require(await f.adapter.memberJoinAttempt(of: f.session) == 1)
        }
        let joins = await f.keeper.currentState().joins
        let attempts = await f.transport.mappingAttempts
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await gate.arrive() })
        let end = JoinAttemptEnd()
        await f.adapter.setCommitSeamForTesting(.beforeJoinAdvance) { _ in
            #expect(end.expire() == .timedOut)
        }
        let join = f.admit(attemptEnd: end, number: 2)
        // The expiry's answer reaches its step once. A completion that drops the answer
        // (mutant J9) ends the join without arriving: the wait ends with the join instead of at
        // the hang bound, and the count below fails.
        await arrivalOrEnd(of: join, at: gate)
        try #require(gate.arrivalCount == 1, "the expiry's answer never reached its step")
        #expect(await f.adapter.memberJoinAttempt(of: f.session) == 2)
        switch ender {
        case .retry: break
        case .disconnect:
            await f.transport.handleDisconnection(sessionID: f.session)
            #expect(await f.adapter.sessionsRead { $0.joinStarts.isEmpty })
            #expect(await f.adapter.hostWork[.joinAnswer].busy == 1)
        case .teardown:
            await f.adapter.endSessionTicketsForTeardown()
        }
        gate.open()
        try #require(await withinHangBound { _ = await join.result })
        #expect(try await join.value == nil)
        // The answer's step restored the prior member attempt (J9b).
        if ender == .retry { #expect(await f.adapter.memberJoinAttempt(of: f.session) == 1) }
        #expect(await f.adapter.staleJoinAttemptsRefused == 1)
        #expect(await f.adapter.sessionsRead { $0.joinStarts.isEmpty && $0.joinAttempts.isEmpty })
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
        #expect(await f.keeper.currentState().joins == joins)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == attempts)
        #expect(await f.adapter.hostWork[.joinAnswer].isComplete)
    }

    /// Waits until `gate` has an arrival or `join` ended, whichever comes first, within the hang
    /// bound. The join's end is signalled through a second gate, so the arrival wait can be
    /// cancelled when the join ends first.
    private func arrivalOrEnd(of join: Task<TransportAdapter.JoinResult?, any Error>, at gate: TestGate) async {
        let ended = TestGate()
        ended.open()
        let watcher = Task { _ = await join.result; await ended.arrive() }
        defer { watcher.cancel() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await gate.waitForArrivals(1) }
            group.addTask { _ = await ended.waitForArrivals(1) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// J13 (#1715): the harness's join-answer rest predicate (`AdapterTestPort
    /// .waitForJoinAnswerWorkAtRest`, used by `FixtureSettle`) must read the answer's host work,
    /// not the start record. A disconnect frees the start (J10) while the expired answer's work is
    /// still busy at a hold that isn't parked. The order is pinned, not a timer: the waiter's
    /// first event is its registration (it found the work busy), and it reaches rest only after
    /// the hold is released. A predicate that treats "no start record" as rest answers at once.
    @Test("J13: answer work busy with its start record gone is not at rest until released")
    func answerWorkBusyWithoutStartIsNotAtRest() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let gate = TestGate()
        defer { gate.open() }
        // Not parked: the held answer's work counts busy for a settle.
        await f.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await gate.arrive() })
        let end = JoinAttemptEnd()
        await f.adapter.setCommitSeamForTesting(.beforeJoinAdvance) { _ in
            #expect(end.expire() == .timedOut)
        }
        let join = f.admit(attemptEnd: end, number: 2)
        try #require(await gate.waitForArrivals(1, within: testHangBound))
        await f.transport.handleDisconnection(sessionID: f.session)
        try #require(await f.adapter.sessionsRead { $0.joinStarts.isEmpty }, "the disconnect kept the start")
        try #require(await f.adapter.hostWork[.joinAnswer].busy == 1)

        let log = OrderLog()
        let (events, signal) = AsyncStream.makeStream(of: Void.self)
        await setSettleRegistrationHook(f.adapter) { signal.yield() }
        let port = AdapterTestPort(adapter: f.adapter)
        let waiter = Task {
            await port.waitForJoinAnswerWorkAtRest()
            await log.append("atRest")
            signal.yield()
        }
        // The deterministic point: the waiter registered (its check found the work busy), or it
        // answered without waiting. Whichever comes first; neither needs a timer.
        var first = events.makeAsyncIterator()
        _ = await first.next()
        await setSettleRegistrationHook(f.adapter, nil)
        #expect(await log.events == [], "the rest predicate answered while the answer's work was busy")
        await log.append("released")
        gate.open()
        await waiter.value
        signal.finish()
        #expect(await log.events == ["released", "atRest"])
        try #require(await withinHangBound { _ = await join.result })
        #expect(await f.adapter.hostWork[.joinAnswer].isComplete)
    }

    @Test("J5/J16: the handle and completion exist in the launch segment")
    func launchPublishedBeforeReturn() async throws {
        let f = await JoinEndChainFixture()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let observed = TestGate()
        await f.adapter.setCommitSeamForTesting(.afterJoinLaunch) { adapter in
            let key = adapter.joinAttemptHosts.first?.key
            #expect(key.flatMap { adapter.joinAttemptHosts[$0]?.handle } != nil)
            let published = adapter.flowBehavior.joinStartHosts.withLock { hosts in
                key.flatMap { hosts[$0]?.completion } != nil
            }
            #expect(published)
            observed.open()
        }
        let join = f.admit()
        try #require(await withinHangBound { _ = await join.result })
        #expect(try await join.value?.playerID == f.player)
        #expect(observed.isOpened)
    }
    #endif

    @Test("J15: a finished writer refuses the bound marker and answers landClosed")
    func finishedWriterAtBind() async throws {
        let f = await JoinEndChainFixture()
        let gate = await f.connectAndHoldTheTransportStep()
        defer { gate.open() }
        let join = f.admit()
        try #require(await gate.waitForArrivals(1, within: testHangBound))
        let writer = await f.adapter.outboundWriter
        try #require(await writer.finish(timeout: testHangBound))
        gate.open()
        try #require(await withinHangBound { _ = await join.result })
        await #expect(throws: JoinFlipError.landClosed) { _ = try await join.value }
        #expect(await f.transport.mappingAttempts == 0)
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
    }
}

extension JoinOwedCommandEndsTests {
    @Test("J7/J8: a retired start's late outcome leaves the replacement handle and caller intact")
    func lateOldAnswerIsIndependent() async throws {
        let f = await JoinEndChainFixture(denies: true)
        _ = await f.transport.handleConnection(sessionID: f.session, connection: JoinEndChainConnection())
        let first = TestGate(), second = TestGate()
        defer { first.open(); second.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinAnswerStep, arrival: 1) { await first.arrive() }
            .on(.joinAnswerStep, arrival: 2) { await second.arrive() }
            .hook)
        let old = f.admit()
        try #require(await first.waitForArrivals(1, within: testHangBound))
        // Synthesize the removal before its caller resumes. Production currently
        // serializes attempts on the same session until the answer's decision.
        guard case .attempt(let retired?)? = await f.adapter.sessionsQuery("J8", .dropJoinAttempt(f.session)) else {
            Issue.record("no old attempt")
            return
        }
        await f.adapter.sessionsQuery("J8", .dropJoinStart(retired.startKey))
        let fresh = f.admit()
        try #require(await second.waitForArrivals(1, within: testHangBound))
        let key = try #require(await f.adapter.sessionsRead { $0.joinAttempts[f.session]?.startKey })
        #expect(key != retired.startKey)
        first.open()
        try #require(await withinHangBound { _ = await old.result })
        #expect(try await old.value == nil)
        #expect(await f.adapter.sessionsRead { $0.joinAttempts[f.session]?.startKey } == key)
        #expect(await f.adapter.joinAttemptHosts[key]?.handle != nil)
        #expect(await f.adapter.joinAttemptHosts[retired.startKey] == nil)
        #expect(await f.adapter.hostWork[.joinAnswer].outstanding == 1)
        second.open()
        try #require(await withinHangBound { _ = await fresh.result })
        #expect(try await fresh.value == nil)
        #expect(await f.adapter.joinAttemptHosts.isEmpty)
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
        #expect(await f.adapter.hostWork[.joinAnswer].isComplete)
    }
}

extension JoinOwedCommandEndsTests {
    @Test("J10: disconnecting a full set of starts admits a new join before any old answer returns")
    func disconnectedStartsReleaseCapacity() async throws {
        let f = await JoinEndChainFixture(denies: true)
        let gate = TestGate()
        defer { gate.open() }
        let limit = LandTurnCoreLimits.queueLimit
        await f.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await gate.arrive() })
        var calls: [Task<TransportAdapter.JoinResult?, any Error>] = []
        for n in 1...limit {
            let session = SessionID("held-\(n)"), client = ClientID("held-\(n)")
            await f.adapter.onConnect(sessionID: session, clientID: client)
            calls.append(f.admit(attemptEnd: JoinAttemptEnd(), number: UInt64(n), session: session, client: client))
            try #require(await gate.waitForArrivals(n, within: testHangBound))
        }
        try #require(await f.adapter.sessionsRead { $0.joinStarts.count } == limit)
        for n in 1...limit {
            await f.adapter.onDisconnect(sessionID: SessionID("held-\(n)"), clientID: ClientID("held-\(n)"))
        }
        #expect(await f.adapter.sessionsRead { $0.joinStarts.isEmpty })
        #expect(await f.adapter.hostWork[.joinAnswer].busy == limit)
        await f.adapter.installHolds(nil)
        await f.adapter.onConnect(sessionID: f.session, clientID: f.client)
        let fresh = f.admit(attemptEnd: JoinAttemptEnd(), number: UInt64(limit + 1))
        try #require(await withinHangBound { _ = await fresh.result })
        #expect(try await fresh.value == nil)
        #expect(await f.adapter.staleJoinAttemptsRefused == 0)
        gate.open()
        for call in calls { #expect(try await call.value == nil) }
        #expect(await f.adapter.sessionsRead { $0.joinStarts.isEmpty && $0.joinAttempts.isEmpty })
        #expect(await f.adapter.joinAnswerResidueForTesting() == (0, 0, 0))
        #expect(await f.adapter.hostWork[.joinAnswer].isComplete)
    }
}

/// Tests: the events of one row in the order they happened.
private actor OrderLog {
    private(set) var events: [String] = []
    func append(_ event: String) { events.append(event) }
}

/// Tests: installs (or clears) the adapter core's settle-registration hook, on its actor.
private func setSettleRegistrationHook(_ adapter: isolated TransportAdapter, _ hook: (@Sendable () -> Void)?) {
    adapter.core.hooks.onQuiescenceRegistrationForTesting = hook
}
