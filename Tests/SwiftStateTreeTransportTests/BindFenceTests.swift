// #546 B3-4, plan `Notes/plans/2026-12-13-b3-4-bind-fences.md` D1 (#1272): a bind refuses a
// registration, or a join's end, whose connection ended after the transport answered. The
// transport's liveness ledger is read in the bind's segment, before its first binding write.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct BindFenceState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var leaves: Int = 0
}

/// A connection whose close waits for `closeGate` when one is given (r1s: `stop` held at its
/// first close).
private struct BindFenceConnection: WebSocketConnection {
    let closeGate: TestGate?
    init(closeGate: TestGate? = nil) { self.closeGate = closeGate }
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws {
        if let closeGate { await closeGate.arrive() }
    }
}

/// The transport's delegate in place of the adapter: it notes each disconnect's arrival, then
/// either forwards it at once (`forwards`, the adapter as the transport's delegate in effect,
/// queued on the session's lane) or keeps it for the test to forward.
private actor NotingDelegate: TransportDelegate {
    let adapter: TransportAdapter
    let forwards: Bool
    let arrived = TestGate()
    private var kept: [(SessionID, ClientID)] = []
    init(_ adapter: TransportAdapter, forwards: Bool) {
        self.adapter = adapter
        self.forwards = forwards
    }
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {
        await adapter.onConnect(sessionID: sessionID, clientID: clientID, authInfo: authInfo)
    }
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async {
        // Not awaited: the arrival is noted, never held.
        Task { await arrived.arrive() }
        if forwards {
            await adapter.onDisconnect(sessionID: sessionID, clientID: clientID)
        } else {
            kept.append((sessionID, clientID))
        }
    }
    func onMessage(_ message: Data, from sessionID: SessionID) async { await adapter.onMessage(message, from: sessionID) }
    func forward() async {
        let now = kept
        kept.removeAll()
        for (session, client) in now { await adapter.onDisconnect(sessionID: session, clientID: client) }
    }
}

/// An adapter over a real `WebSocketTransport`, on a tickless land that counts OnJoin and
/// OnLeave.
private struct BindFenceFixture {
    let transport = WebSocketTransport()
    let keeper: LandKeeper<BindFenceState>
    let adapter: TransportAdapter
    let player = PlayerID("p1")
    let session = SessionID("s1")
    let client = ClientID("c1")

    init() async {
        let definition = Land("bind-fence", using: BindFenceState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        keeper = LandKeeper(definition: definition, initialState: BindFenceState(), autoStartLoops: false) // keeper-entry: allow the adapter under test is built over this keeper and a real WebSocketTransport, as in AdapterLateRegistrationTests
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "bind-fence")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
    }

    func connect(closeGate: TestGate? = nil) async {
        _ = await transport.handleConnection(sessionID: session, connection: BindFenceConnection(closeGate: closeGate))
    }

    /// A host's keeper join, without the adapter.
    func keeperJoin() async throws {
        let decision = try await keeper.join( // keeper-entry: allow a host's keeper join without the adapter, which the registration then binds (#1272)
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: client, sessionID: session, services: LandServices()
        )
        guard case .allow = decision else {
            Issue.record("keeper join denied")
            return
        }
    }

    /// Holds the next registration or join end once the transport answered, before its bind.
    func holdAfterTheTransportAnswer() async -> TestGate {
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationTransportAnswered, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    /// Holds the next join's answer before its decision, which binds (`.joinAnswerStep`, #546
    /// B3-3d 1c-2c; until then the join end's `.registrationTransportAnswered`).
    func holdTheJoinAnswer() async -> TestGate {
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    /// The in-turn join of the fixture's session as its player (a builder `admitJoin`, as the
    /// router makes it), whose end goes through the same transport link and bind fence as a
    /// registration (#1333 PR C §5.1: the join-end versions of the registration's rows).
    func join(generation: UInt64?) -> Task<TransportAdapter.JoinResult?, any Error> {
        Task { [adapter, session, client, player] in
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                clientID: client, sessionID: session, authInfo: nil, connectionGeneration: generation,
                joinResponse: testJoinResponseBuilder(landID: "bind-fence")
            )
        }
    }

    func register(generation: UInt64?) -> Task<SessionRegistrationOutcome, Never> {
        Task { [adapter, session, client, player] in
            await adapter.registerSession(sessionID: session, clientID: client, playerID: player, authInfo: nil, connectionGeneration: generation)
        }
    }
}

@Suite("#546 B3-4 D1 (#1272): a bind refuses a connection that ended after the transport's answer", .timeLimit(.minutes(2)))
struct BindFenceTests {
    /// r1, #1272's case. The disconnect's `onDisconnect` reaches the adapter directly and queues
    /// on the session's lane behind the held registration, so the adapter can't know of the end
    /// before the bind: only the transport's ledger can.
    @Test("r1: a registration whose socket closed after the transport's answer is refused and binds nothing")
    func registrationBindAfterSocketClosedIsRefused() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: true)
        await f.transport.setDelegate(delegate)
        await f.connect()
        try await f.keeperJoin()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        let registration = f.register(generation: 1)
        try #require(await gate.waitForArrivals(1), "the registration never reached the transport's answer")
        let disconnect = Task { await f.transport.handleDisconnection(sessionID: f.session) }
        try #require(await delegate.arrived.waitForArrivals(1), "the disconnect never reached its onDisconnect")
        gate.open()
        let outcome = await registration.value
        #expect(outcome == .refused(.connectionNotLive), "\(outcome)")
        try #require(await withinHangBound { await disconnect.value }, "the disconnect never ended")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the adapter bound an ended connection")
        #expect(await f.adapter.connectionGenerations[f.session] == nil)
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
        #expect(await f.keeper.currentState().leaves == 0, "the registration left a keeper entry it didn't insert")
        #expect(await f.adapter.endedConnectionBindsRefused == 1)
    }

    /// r1s (Codex M1 on rev 0.1): `stop` removes every connection in bulk, then awaits each
    /// close. A registration held past the transport's answer is refused when released during
    /// that close.
    @Test("r1s: a registration released while stop awaits its first close is refused")
    func registrationBindDuringStopIsRefused() async throws {
        let f = await BindFenceFixture()
        let closeGate = TestGate()
        defer { closeGate.open() }
        await f.connect(closeGate: closeGate)
        try await f.keeperJoin()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        let registration = f.register(generation: 1)
        try #require(await gate.waitForArrivals(1), "the registration never reached the transport's answer")
        let stop = Task { await f.transport.stop(closingWith: nil) }
        try #require(await closeGate.waitForArrivals(1), "stop never reached its first close")
        gate.open()
        let outcome = await registration.value
        #expect(outcome == .refused(.connectionNotLive), "\(outcome)")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the adapter bound a connection stop removed")
        closeGate.open()
        try #require(await withinHangBound { await stop.value }, "stop never ended")
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }

    /// r1t (Codex B5 on rev 1): a bind made on a live read, then `stop` removes the connection
    /// before the commit (held at `.registrationBound`, after the bind act). The commit finds its
    /// hold gone and is counted. The binding's owner is the disconnect `stop` delivers (#1460),
    /// which reaches the adapter behind the held registration, ends the binding and leaves the
    /// keeper's entry once; the NIO handler's disconnect after `stop` is the same connection's,
    /// a no-op.
    @Test("r1t: a bind before stop is committed late, and stop's disconnect ends it once")
    func bindBeforeStopIsEndedByTheHandlersDisconnect() async throws {
        let f = await BindFenceFixture()
        let closeGate = TestGate()
        defer { closeGate.open() }
        await f.connect(closeGate: closeGate)
        try await f.keeperJoin()
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationBound, arrival: 1) { await gate.arrive() }.hook)
        let registration = f.register(generation: 1)
        try #require(await gate.waitForArrivals(1), "the registration never bound")
        // `stop` removes the connection, then awaits its close (held): the registration commits
        // after the removal. The disconnect `stop` delivers after the close queues behind it.
        let stop = Task { await f.transport.stop(closingWith: nil) }
        try #require(await closeGate.waitForArrivals(1), "stop never reached its close")
        gate.open()
        #expect(await registration.value == .registered)
        closeGate.open()
        try #require(await withinHangBound { await stop.value }, "stop never ended")
        #expect(await f.transport.lateMappingCommits == 1, "the commit after stop wasn't counted")
        #expect(await f.transport.mappingRecordCountForTesting() == 0)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "stop's disconnect didn't end the binding")
        #expect(await f.keeper.currentState().leaves == 1, "stop's disconnect didn't leave the keeper's entry")
        // As WebSocketSessionHandler sends after stop: the same connection's, already delivered.
        await f.transport.handleDisconnection(sessionID: f.session)
        #expect(await f.keeper.currentState().leaves == 1, "the handler's disconnect after stop left the entry again")
    }

    /// #1460: `stop` on a live land delivers the session's disconnect with its client ID, so the
    /// keeper's leave finds the entry: exactly one OnLeave. The NIO handler's disconnect after
    /// `stop` is the same connection's, already delivered: it leaves nothing a second time.
    @Test("A transport stop on a live land leaves the player once; the handler's disconnect after it is a no-op (#1460)")
    func stopDeliversTheDisconnect() async throws {
        let f = await BindFenceFixture()
        await f.connect()
        try await f.keeperJoin()
        #expect(await f.register(generation: 1).value == .registered)
        await f.transport.stop(closingWith: nil)
        // `stop` awaits the delegate's disconnect, whose leave the adapter runs before it returns.
        #expect(await f.keeper.currentState().leaves == 1, "stop's disconnect didn't leave the player")
        await f.transport.handleDisconnection(sessionID: f.session)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.keeper.currentState().leaves == 1, "the handler's disconnect after stop left the player again")
    }

    /// Review on the MF6 split: a registration's pending hold isn't routable. A player-targeted
    /// send during the hold reaches nothing; a later frame to the session arrives alone.
    @Test("A pending mapping isn't routable: a player-targeted send during the hold reaches nothing")
    func refusedBindIsNeverRoutable() async throws {
        let f = await BindFenceFixture()
        let received = ReceivedFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: RecordingConnection(received))
        try await f.keeperJoin()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        let registration = f.register(generation: 1)
        try #require(await gate.waitForArrivals(1), "the registration never reached the transport's answer")
        await f.transport.send(Data("to-player".utf8), to: .player(f.player))
        await f.transport.send(Data("marker".utf8), to: .session(f.session))
        try #require(await received.marker.waitForArrivals(1), "the marker never arrived")
        let frames = await received.frames
        #expect(frames == [Data("marker".utf8)], "a pending mapping took a player send: \(frames)")
        gate.open()
        #expect(await registration.value == .registered)
        #expect(await f.transport.playerSessionsForTesting(f.player) == [f.session], "the committed mapping isn't routable")
    }

    /// The never-routable row's refusal variant (Codex's nit on #1459): the bind refuses (a
    /// newer keeper join retired the registration's entry), and player-targeted sends during
    /// the hold, through `send` and `sendBatch`, reach nothing; after the refusal no record is
    /// left and the player isn't routable.
    @Test("A refused bind's pending mapping is never routable, through send or sendBatch")
    func refusedBindsPendingMappingIsNeverRoutable() async throws {
        let f = await BindFenceFixture()
        let received = ReceivedFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: RecordingConnection(received))
        try await f.keeperJoin()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        let registration = f.register(generation: 1)
        try #require(await gate.waitForArrivals(1), "the registration never reached the transport's answer")
        _ = try await f.keeper.join( // keeper-entry: allow a newer keeper join retires the registration's entry (row c)
            session: PlayerSession(playerID: f.player.rawValue, deviceID: "dev2", metadata: [:], isVerified: true),
            clientID: ClientID("c2"), sessionID: SessionID("s2"), services: LandServices()
        )
        await f.transport.send(Data("to-player".utf8), to: .player(f.player))
        await f.transport.sendBatch([(Data("to-player-batch".utf8), .player(f.player))])
        gate.open()
        #expect(await registration.value != .registered, "the bind didn't refuse")
        await f.transport.sendBatch([(Data("after".utf8), .player(f.player))])
        await f.transport.send(Data("marker".utf8), to: .session(f.session))
        try #require(await received.marker.waitForArrivals(1), "the marker never arrived")
        let frames = await received.frames
        #expect(frames == [Data("marker".utf8)], "a pending or refused mapping took a player send: \(frames)")
        #expect(await f.transport.mappingRecordForTesting(f.session, for: f.player) == nil, "the refused hold leaked")
    }

    /// r3: a connection the transport removed before its answer: the transport refuses the
    /// mapping, and the bind refuses as before #546 B3-4 (row e's check), ahead of the ledger.
    @Test("r3: a close before the transport's answer is refused by the transport's own answer, as before")
    func closeBeforeTransportAnswerUnchanged() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        try await f.keeperJoin()
        await f.transport.handleDisconnection(sessionID: f.session)
        let outcome = await f.register(generation: 1).value
        #expect(outcome == .refused(.connectionNotLive), "\(outcome)")
        #expect(await f.adapter.endedConnectionBindsRefused == 0, "the ledger, not the transport's answer, refused")
        #expect(await f.transport.mappingRecordCountForTesting() == 0)
        await delegate.forward()
    }

    /// r2: the same on the join's end, whose transport link reuses `.registrationTransportAnswered`.
    /// The disconnect is kept until the end answered, then forwarded: the entry is left once.
    @Test("r2: a join's end whose socket closed after the transport's answer binds nothing and leaves the entry once")
    func joinEndBindAfterSocketClosedIsRefused() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        let gate = await f.holdTheJoinAnswer()
        defer { gate.open() }
        let join = Task { [adapter = f.adapter, player = f.player, session = f.session, client = f.client] in
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: client, sessionID: session,
                authInfo: nil, connectionGeneration: 1,
                joinResponse: testJoinResponseBuilder(landID: "bind-fence")
            )
        }
        try #require(await gate.waitForArrivals(1), "the join's end never reached the transport's answer")
        await f.transport.handleDisconnection(sessionID: f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The answer's owed calls (leave, mapping commit or undo) run after it: wait for them (#1105 S-5).
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        let answer = await join.result
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(answer, "a flipped join whose socket closed before its bind")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the end bound an ended connection")
        let forwarded = Task { await delegate.forward() }
        try #require(await withinHangBound { await forwarded.value }, "the disconnect never ended")
        let state = await f.keeper.currentState()
        #expect(state.joins == 1 && state.leaves == 1, "joins \(state.joins), leaves \(state.leaves)")
        #expect(await f.keeper.playerCount() == 0)
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
        #expect(await f.adapter.endedConnectionBindsRefused == 1)
        #expect(await f.adapter.staleJoinAttemptsRefused == 0, "the ledger's refusal counted as stale")
    }

    /// r2h (#546 B3-3d 1c-2e, §5's ledger fallback): r2 with the flip held, so the join hasn't
    /// flipped when its connection ends: the ledger refuses the bind and the answer is nil, not
    /// a stale refusal (`endedConnectionBindsRefused`, never `staleJoinAttemptsRefused`).
    @Test("r2h: a held join whose socket closed after the transport's answer is answered nil by the ledger, not counted stale")
    func heldJoinEndAfterSocketClosedIsRefusedByTheLedger() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        await f.adapter.setJoinFlipHeldForTesting(true)
        let gate = await f.holdTheJoinAnswer()
        defer { gate.open() }
        let join = Task { [adapter = f.adapter, player = f.player, session = f.session, client = f.client] in
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue), clientID: client, sessionID: session,
                authInfo: nil, connectionGeneration: 1,
                joinResponse: testJoinResponseBuilder(landID: "bind-fence")
            )
        }
        try #require(await gate.waitForArrivals(1), "the join's end never reached the transport's answer")
        await f.transport.handleDisconnection(sessionID: f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(try await join.result.get() == nil, "the ledger's refusal answers nil")
        #expect(await f.adapter.endedConnectionBindsRefused == 1)
        #expect(await f.adapter.staleJoinAttemptsRefused == 0, "the ledger's refusal counted as stale")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the end bound an ended connection")
        let forwarded = Task { await delegate.forward() }
        try #require(await withinHangBound { await forwarded.value }, "the disconnect never ended")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await f.keeper.playerCount() == 0)
    }

    /// r2b (Codex B6 on rev 1): a registration with no accepted generation, which the transport
    /// maps onto the live connection, is fenced on the generation the transport answered. The
    /// ticket stays live and no mark is raised, so the ledger is the only failing predicate.
    @Test("r2b: a registration with no accepted generation, mapped and then closed, is refused")
    func nilAcceptedGenerationMappedThenClosedIsRefused() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: true)
        await f.transport.setDelegate(delegate)
        await f.connect()
        try await f.keeperJoin()
        let gate = await f.holdAfterTheTransportAnswer()
        defer { gate.open() }
        let registration = f.register(generation: nil)
        try #require(await gate.waitForArrivals(1), "the registration never reached the transport's answer")
        let disconnect = Task { await f.transport.handleDisconnection(sessionID: f.session) }
        try #require(await delegate.arrived.waitForArrivals(1), "the disconnect never reached its onDisconnect")
        gate.open()
        let outcome = await registration.value
        #expect(outcome == .refused(.connectionNotLive), "\(outcome)")
        try #require(await withinHangBound { await disconnect.value }, "the disconnect never ended")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the adapter bound an ended connection")
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }

    /// r2c (B6's compatibility case): a session the transport never connected and no accepted
    /// generation: the bind reads nothing and binds without a mapping, as before.
    @Test("r2c: with no generation on either side, the registration binds as before, unmapped")
    func bothGenerationsUnknownBindsAsToday() async throws {
        let f = await BindFenceFixture()
        try await f.keeperJoin()
        let outcome = await f.register(generation: nil).value
        #expect(outcome == .registered, "\(outcome)")
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session])
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }
}

/// The registration rows above on the join's end (#1333 PR C §5.1): the join end maps the player
/// through the same transport link (`mapSession`, `.registrationTransportAnswered`,
/// `.registrationBound`) and refuses through the same ledger (`connectionEnded`). C-3 removes the
/// registration chain and keeps these.
@Suite("#546 B3-4 D1 on the join's end: the registration rows' join-end versions", .timeLimit(.minutes(2)))
struct BindFenceJoinEndTests {
    @Test("r1s on the join's end: a join end released while stop awaits its first close binds nothing")
    func joinEndDuringStopBindsNothing() async throws {
        let f = await BindFenceFixture()
        let closeGate = TestGate()
        defer { closeGate.open() }
        await f.connect(closeGate: closeGate)
        let gate = await f.holdTheJoinAnswer()
        defer { gate.open() }
        let join = f.join(generation: 1)
        try #require(await gate.waitForArrivals(1), "the join's end never reached the transport's answer")
        let stop = Task { await f.transport.stop(closingWith: nil) }
        try #require(await closeGate.waitForArrivals(1), "stop never reached its first close")
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        let answer = await join.result
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(answer, "a flipped join whose connection stop removed")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the adapter bound a connection stop removed")
        #expect(await f.adapter.endedConnectionBindsRefused == 1)
        closeGate.open()
        try #require(await withinHangBound { await stop.value }, "stop never ended")
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }

    /// r1t on the join's end: the join's bind is made on a live read, then `stop` removes the
    /// connection before the commit (held at `.registrationBound`). The commit is counted late.
    /// The binding's owner is the disconnect `stop` delivers (#1460): it runs after the join has
    /// ended, ends the binding and leaves the keeper's entry once. The NIO handler's disconnect
    /// after `stop` is the same connection's, a no-op.
    @Test("r1t on the join's end: a bind before stop is committed late, and stop's disconnect ends it once")
    func joinEndBindBeforeStopIsEndedByStopsDisconnect() async throws {
        let f = await BindFenceFixture()
        let closeGate = TestGate()
        defer { closeGate.open() }
        await f.connect(closeGate: closeGate)
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationBound, arrival: 1) { await gate.arrive() }.hook)
        let join = f.join(generation: 1)
        try #require(await gate.waitForArrivals(1), "the join's end never bound")
        // `stop` removes the connection, then awaits its close (held): the join commits after
        // the removal and ends; the disconnect `stop` delivers after the close runs after that.
        let stop = Task { await f.transport.stop(closingWith: nil) }
        try #require(await closeGate.waitForArrivals(1), "stop never reached its close")
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The commit is an owed call after the answer (#1588): it lands before stop's close is
        // let go, so stop's disconnect comes after it, as the row describes.
        try #require(await withinHangBound { await f.adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
        closeGate.open()
        try #require(await withinHangBound { await stop.value }, "stop never ended")
        #expect(await f.transport.lateMappingCommits == 1, "the commit after stop wasn't counted")
        #expect(await f.transport.mappingRecordCountForTesting() == 0)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "stop's disconnect didn't end the binding")
        #expect(await f.keeper.currentState().leaves == 1, "stop's disconnect didn't leave the keeper's entry")
        // As WebSocketSessionHandler sends after stop: the same connection's, already delivered.
        await f.transport.handleDisconnection(sessionID: f.session)
        #expect(await f.keeper.currentState().leaves == 1, "the handler's disconnect after stop left the entry again")
    }

    /// r1t's control on the join's end, with no race: `stop` delivers the disconnect, which
    /// leaves the player once; the handler's disconnect after it is a no-op (#1460).
    @Test("r1t control on the join's end: stop on a joined session leaves the player once; the handler's disconnect after it is a no-op")
    func joinBeforeStopControl() async throws {
        let f = await BindFenceFixture()
        await f.connect()
        let joined = try #require(try await f.join(generation: 1).value)
        #expect(joined.completedInTurn)
        await f.transport.stop(closingWith: nil)
        #expect(await f.keeper.currentState().leaves == 1, "stop's disconnect didn't leave the player")
        await f.transport.handleDisconnection(sessionID: f.session)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.keeper.currentState().leaves == 1, "the handler's disconnect after stop left the player again")
        #expect(await f.transport.lateMappingCommits == 0)
    }

    @Test("On the join's end, a pending mapping isn't routable: a player-targeted send during the hold reaches nothing")
    func joinEndPendingMappingIsNotRoutable() async throws {
        let f = await BindFenceFixture()
        let received = ReceivedFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: RecordingConnection(received))
        let gate = await f.holdTheJoinAnswer()
        defer { gate.open() }
        let join = f.join(generation: 1)
        try #require(await gate.waitForArrivals(1), "the join's end never reached the transport's answer")
        await f.transport.send(Data("to-player".utf8), to: .player(f.player))
        await f.transport.send(Data("marker".utf8), to: .session(f.session))
        try #require(await received.marker.waitForArrivals(1), "the marker never arrived")
        let frames = await received.frames
        // The joiner flipped in its join's step (#546 B3-3d 1c-2b): its JoinResponse and first
        // sync are session frames, already sent. No player send reached it.
        #expect(!frames.contains(Data("to-player".utf8)), "a pending mapping took a player send: \(frames.count) frames")
        #expect(frames.last == Data("marker".utf8))
        gate.open()
        #expect(try await join.value?.completedInTurn == true)
        // The answer's owed calls (leave, mapping commit or undo) run after it: wait for them (#1105 S-5).
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(await f.transport.playerSessionsForTesting(f.player) == [f.session], "the committed mapping isn't routable")
    }

    @Test("On the join's end, a refused bind's pending mapping is never routable, through send or sendBatch")
    func joinEndRefusedBindsPendingMappingIsNeverRoutable() async throws {
        let f = await BindFenceFixture()
        let received = ReceivedFrames()
        _ = await f.transport.handleConnection(sessionID: f.session, connection: RecordingConnection(received))
        let gate = await f.holdTheJoinAnswer()
        defer { gate.open() }
        let join = f.join(generation: 1)
        try #require(await gate.waitForArrivals(1), "the join's end never reached the transport's answer")
        // The bind refuses: the session's connection is removed after the transport's answer
        // (the ledger), and the disconnect is kept from the adapter until the end answered.
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.transport.send(Data("to-player".utf8), to: .player(f.player))
        await f.transport.sendBatch([(Data("to-player-batch".utf8), .player(f.player))])
        let marker = Task { await f.transport.send(Data("marker".utf8), to: .session(f.session)) }
        await marker.value
        try #require(await received.marker.waitForArrivals(1), "the marker never arrived")
        await f.transport.handleDisconnection(sessionID: f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(await join.result, "a flipped join whose pending mapping the bind refused")
        await f.transport.sendBatch([(Data("after".utf8), .player(f.player))])
        let frames = await received.frames
        // The joiner's own flip frames are session frames (#546 B3-3d 1c-2b); no player send
        // reached it, pending or refused.
        let playerSends = [Data("to-player".utf8), Data("to-player-batch".utf8), Data("after".utf8)]
        #expect(!frames.contains(where: playerSends.contains), "a pending or refused mapping took a player send: \(frames.count) frames")
        #expect(frames.contains(Data("marker".utf8)))
        #expect(await f.transport.mappingRecordForTesting(f.session, for: f.player) == nil, "the refused hold leaked")
        await delegate.forward()
    }

    /// Unlike the registration, the join's end has no check of its own on the transport's
    /// answer (the registration's row e): the transport maps nothing, and the ledger refuses,
    /// since the join carries the connection's generation.
    @Test("r3 on the join's end: a close before the transport's answer maps nothing, and the ledger refuses the bind")
    func joinEndCloseBeforeTransportAnswer() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let join = f.join(generation: 1)
        try #require(await gate.waitForArrivals(1), "the join's end never reached its transport step")
        await f.transport.handleDisconnection(sessionID: f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(await join.result, "a flipped join closed before the transport's answer")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.adapter.endedConnectionBindsRefused == 1, "the ledger didn't refuse")
        #expect(await f.transport.mappingRecordCountForTesting() == 0)
        await delegate.forward()
    }

    @Test("r2b on the join's end: a join with no accepted generation, mapped and then closed, binds nothing")
    func joinEndNilAcceptedGenerationMappedThenClosed() async throws {
        let f = await BindFenceFixture()
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        let gate = await f.holdTheJoinAnswer()
        defer { gate.open() }
        let join = f.join(generation: nil)
        try #require(await gate.waitForArrivals(1), "the join's end never reached the transport's answer")
        await f.transport.handleDisconnection(sessionID: f.session)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(await join.result, "a flipped join with no accepted generation, then closed")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the adapter bound an ended connection")
        #expect(await f.adapter.endedConnectionBindsRefused == 1)
        await delegate.forward()
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }

    @Test("r2c on the join's end: with no generation on either side, the join binds, unmapped")
    func joinEndBothGenerationsUnknownBinds() async throws {
        let f = await BindFenceFixture()
        await f.adapter.onConnect(sessionID: f.session, clientID: f.client)
        let joined = try #require(try await f.join(generation: nil).value)
        #expect(joined.completedInTurn)
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session])
        #expect(await f.transport.playerSessionsForTesting(f.player).isEmpty)
    }
}

/// Frames a `RecordingConnection` received, in order; `marker` arrives once per frame equal to
/// "marker".
private actor ReceivedFrames {
    private(set) var frames: [Data] = []
    let marker = TestGate()
    func note(_ data: Data) {
        frames.append(data)
        if data == Data("marker".utf8) { Task { await marker.arrive() } }
    }
}

private struct RecordingConnection: WebSocketConnection {
    let received: ReceivedFrames
    init(_ received: ReceivedFrames) { self.received = received }
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { await received.note(data) }
    func close() async throws {}
}

/// #546 B3-4 D2 (#1274), with Review's MF6 split: each player-to-session mapping is a record of
/// pending holds and an active mark; only an active mapping is routable, and an undo removes
/// only its own hold.
@Suite("#546 B3-4 D2 (#1274): mapping records of pending holds and an active mark", .timeLimit(.minutes(2)))
struct MappingRecordTests {
    let player = PlayerID("p1")
    let session = SessionID("s1")

    private func connected() async -> WebSocketTransport {
        let transport = WebSocketTransport()
        _ = await transport.handleConnection(sessionID: session, connection: BindFenceConnection())
        return transport
    }

    /// r5 (#1274's case): A's call mapped the pair, then B's call (a replacement registration)
    /// mapped it too. B commits, then A's rollback undoes A's hold only: the mapping stays
    /// active. And with B still holding (no commit), A's undo leaves B's pending hold.
    @Test("r5: an old call's rollback keeps the replacement's mapping, committed or still held", arguments: [true, false])
    func oldRollbackPreservesReplacementMapping(replacementCommits: Bool) async throws {
        let transport = await connected()
        let a = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        let b = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        if replacementCommits { #expect(await transport.commitMapping(session, for: player, owner: b.owner)) }
        await transport.unregisterSession(session, for: player, owner: a.owner)
        let record = await transport.mappingRecordForTesting(session, for: player)
        if replacementCommits {
            #expect(record.map { $0.holds == 0 && $0.active } == true, "\(String(describing: record))")
            #expect(await transport.playerSessionsForTesting(player) == [session])
        } else {
            #expect(record.map { $0.holds == 1 && !$0.active } == true, "\(String(describing: record))")
            #expect(await transport.playerSessionsForTesting(player).isEmpty, "a pending hold is routable")
            #expect(await transport.commitMapping(session, for: player, owner: b.owner))
            #expect(await transport.playerSessionsForTesting(player) == [session])
        }
    }

    /// r5b (Codex M3): neither call commits; both undo, in either order. The record goes, and
    /// nothing was ever routable.
    @Test("r5b: two uncommitted holds undone in either order leave no record", arguments: [true, false])
    func bothRollbacksRemoveTheRecord(aFirst: Bool) async throws {
        let transport = await connected()
        let a = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        let b = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        for owner in aFirst ? [a.owner, b.owner] : [b.owner, a.owner] {
            await transport.unregisterSession(session, for: player, owner: owner)
        }
        #expect(await transport.mappingRecordForTesting(session, for: player) == nil)
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
    }

    /// r7d (Codex S1 on #1459): the outstanding-owner check, with the record still present. A
    /// and B hold the pair; A undoes, then A commits: false, B's pending hold stays, nothing is
    /// active or routable. And a duplicate commit on an active record answers false.
    @Test("r7d: a commit by an owner no longer outstanding is refused while the record lives")
    func commitByASettledOwnerIsRefused() async throws {
        let transport = await connected()
        let a = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        let b = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        await transport.unregisterSession(session, for: player, owner: a.owner)
        #expect(await transport.commitMapping(session, for: player, owner: a.owner) == false)
        let record = await transport.mappingRecordForTesting(session, for: player)
        #expect(record.map { $0.holds == 1 && !$0.active } == true, "\(String(describing: record))")
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
        #expect(await transport.commitMapping(session, for: player, owner: b.owner))
        #expect(await transport.commitMapping(session, for: player, owner: b.owner) == false, "a duplicate commit")
        #expect(await transport.lateMappingCommits == 2)
        #expect(await transport.mappingRecordForTesting(session, for: player).map { $0.holds == 0 && $0.active } == true)
    }

    /// r7: one hold, undone: the record goes, as the undo did before.
    @Test("r7: the last uncommitted hold's undo removes the record")
    func lastUncommittedHoldRemovesTheRecord() async throws {
        let transport = await connected()
        let a = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        await transport.unregisterSession(session, for: player, owner: a.owner)
        #expect(await transport.mappingRecordForTesting(session, for: player) == nil)
        // A second undo of the same token is a no-op.
        await transport.unregisterSession(session, for: player, owner: a.owner)
        #expect(await transport.mappingRecordCountForTesting() == 0)
    }

    /// r7b (Codex M4): the public wrapper isn't part of a bind that can refuse, so it commits
    /// its own hold: no pending hold is left, and the mapping is active.
    @Test("r7b: registerSession(_:for:) leaves no pending hold and an active mapping")
    func directRegistrationLeavesNoPendingHold() async throws {
        let transport = await connected()
        #expect(await transport.registerSession(session, for: player) == 1)
        let record = await transport.mappingRecordForTesting(session, for: player)
        #expect(record.map { $0.holds == 0 && $0.active } == true, "\(String(describing: record))")
        #expect(await transport.playerSessionsForTesting(player) == [session])
    }

    /// r7c (Codex S2) and Review's (2): the disconnect drops a pending record too; a commit
    /// after it answers false and is counted, and an undo after it is a no-op.
    @Test("r7c: a commit after the disconnect's cleanup is a no-op, counted")
    func lateCommitAfterCleanupIsANoOp() async throws {
        let transport = await connected()
        let a = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        await transport.handleDisconnection(sessionID: session)
        #expect(await transport.mappingRecordCountForTesting() == 0, "the disconnect left a pending record")
        #expect(await transport.commitMapping(session, for: player, owner: a.owner) == false)
        #expect(await transport.lateMappingCommits == 1)
        await transport.unregisterSession(session, for: player, owner: a.owner)
        #expect(await transport.mappingRecordCountForTesting() == 0)
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
    }

    /// Review's (2) for `stop`: its bulk removal drops pending and active records.
    @Test("stop drops every record, pending or active")
    func stopDropsEveryRecord() async throws {
        let transport = await connected()
        _ = try #require(await transport.mapSession(session, for: player, connectionGeneration: 1))
        _ = await transport.registerSession(session, for: PlayerID("p2"))
        #expect(await transport.mappingRecordCountForTesting() == 2)
        await transport.stop(closingWith: nil)
        #expect(await transport.mappingRecordCountForTesting() == 0)
        #expect(await transport.isLiveConnection(session, generation: 1) == false)
    }

    /// M2's witness (P3): through `any Transport`, the transport's ledger answers, not the
    /// protocol's default nil.
    @Test("the ledger answers through any Transport")
    func ledgerAnswersThroughTheExistential() async throws {
        let transport = await connected()
        let existential: any Transport = transport
        #expect(existential.isLiveConnection(session, generation: 1) == true)
        #expect(existential.isLiveConnection(session, generation: 2) == false)
        await transport.handleDisconnection(sessionID: session)
        #expect(existential.isLiveConnection(session, generation: 1) == false)
    }
}

/// The answer of a join that flipped before its end (#546 B3-3d 1c-2b, rounds 1 and 2 on
/// #1564): the flip's own success, completed in turn. Neither nil (the router reads it as a
/// denial) nor a thrown error passes.
func expectFlippedJoinAnswer(
    _ answer: Result<TransportAdapter.JoinResult?, any Error>, _ message: @autoclosure () -> String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch answer {
    case .success(let result?):
        #expect(result.completedInTurn, "\(message()): \(result)", sourceLocation: sourceLocation)
    case .success(nil):
        Issue.record("\(message()): the end answered nil after the flip", sourceLocation: sourceLocation)
    case .failure(let error):
        Issue.record("\(message()): the end threw \(error)", sourceLocation: sourceLocation)
    }
}
