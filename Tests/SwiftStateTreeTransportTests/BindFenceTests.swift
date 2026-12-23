// #546 B3-4, plan `Notes/plans/2026-12-13-b3-4-bind-fences.md` D1 (#1272): a bind refuses a
// join's end whose connection ended after the transport answered. The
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

    init(channel: MembershipChannel = .calls) async {
        let definition = Land("bind-fence", using: BindFenceState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        keeper = LandKeeper(definition: definition, initialState: BindFenceState(), autoStartLoops: false) // keeper-entry: allow the adapter under test is built over this keeper and a real WebSocketTransport, as in AdapterLateRegistrationTests
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "bind-fence", joinsThroughRouter: false, membershipChannel: channel)
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
    }

    func connect(closeGate: TestGate? = nil) async {
        _ = await transport.handleConnection(sessionID: session, connection: BindFenceConnection(closeGate: closeGate))
    }

    /// Holds the next join's answer before its decision, which binds at `.joinAnswerStep`.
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
}

@Suite("#546 B3-4 D1 (#1272): a bind refuses a connection that ended after the transport's answer", .timeLimit(.minutes(2)))
struct BindFenceTests {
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

}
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
        await f.adapter.waitForOutboundIdleForTesting()
        closeGate.open()
        try #require(await withinHangBound { await stop.value }, "stop never ended")
    }

    /// r1t on the join's end: the join's bind is made on a live read, then `stop` removes the
    /// connection before the commit (held at `.joinFollowUpStarted`). The commit is counted late.
    /// The binding's owner is the disconnect `stop` delivers (#1460): it runs after the join has
    /// ended, ends the binding and leaves the keeper's entry once. The NIO handler's disconnect
    /// after `stop` is the same connection's, a no-op.
    @Test("r1t on the join's end: a bind precedes stop, and stop's disconnect ends it once")
    func joinEndBindBeforeStopIsEndedByStopsDisconnect() async throws {
        let f = await BindFenceFixture()
        let closeGate = TestGate()
        defer { closeGate.open() }
        await f.connect(closeGate: closeGate)
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinFollowUpStarted, arrival: 1) { await gate.arrive() }.hook)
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
        await f.adapter.waitForOutboundIdleForTesting()
        closeGate.open()
        try #require(await withinHangBound { await stop.value }, "stop never ended")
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
        _ = try #require(try await f.join(generation: 1).value)
        await f.transport.stop(closingWith: nil)
        #expect(await f.keeper.currentState().leaves == 1, "stop's disconnect didn't leave the player")
        await f.transport.handleDisconnection(sessionID: f.session)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        #expect(await f.keeper.currentState().leaves == 1, "the handler's disconnect after stop left the player again")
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
    }

    @Test("r2b: a direct join cannot bind a replacement socket")
    func directReplacementIsFenced() async throws {
        let f = await BindFenceFixture()
        await f.connect()
        let gate = TestGate()
        defer { gate.open() }
        let point: TransportAdapterHoldPoint = .joinAnswerStep
        await f.adapter.installHolds(HoldRegistry.at(point) { await gate.arrive() })
        let join = f.join(generation: nil)
        try #require(await gate.waitForArrivals(1, within: testHangBound))
        // Keep the adapter unaware of both changes. Only the generation check can fence them.
        await f.transport.setDelegate(nil)
        await f.transport.handleDisconnection(sessionID: f.session)
        await f.connect()
        try #require(await f.transport.isLiveConnection(f.session, generation: 2) == true)
        gate.open()
        try #require(await withinHangBound { _ = await join.result })
        expectFlippedJoinAnswer(await join.result, "a direct join flipped before replacement")
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.endedConnectionBindsRefused == 1)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
    }

    @Test("r2c on the join's end: with no generation on either side, the join binds, unmapped")
    func joinEndBothGenerationsUnknownBinds() async throws {
        let f = await BindFenceFixture()
        await f.adapter.onConnect(sessionID: f.session, clientID: f.client)
        _ = try #require(try await f.join(generation: nil).value)
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session])
    }
}

@Suite("#546 B3-1c: registration and connection generation", .timeLimit(.minutes(2)))
struct MappingRecordTests {
    let player = PlayerID("p1")
    let session = SessionID("s1")

    private func connected() async -> WebSocketTransport {
        let transport = WebSocketTransport()
        _ = await transport.handleConnection(sessionID: session, connection: BindFenceConnection())
        return transport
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
/// #1564): the flip's own success. Neither nil (the router reads it as a denial) nor a thrown
/// error passes.
func expectFlippedJoinAnswer(
    _ answer: Result<TransportAdapter.JoinResult?, any Error>, _ message: @autoclosure () -> String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch answer {
    case .success(.some):
        break
    case .success(nil):
        Issue.record("\(message()): the end answered nil after the flip", sourceLocation: sourceLocation)
    case .failure(let error):
        Issue.record("\(message()): the end threw \(error)", sourceLocation: sourceLocation)
    }
}

#if DEBUG
/// The rows above by mail (#546 cut 1, 1c-2; the maintainer, 2026-12-23): the reply's step doesn't
/// ask whether the connection has ended. A join answered then is bound, and the disconnect, which
/// always arrives, ends the member: one OnJoin, one OnLeave, nothing left.
@Suite("#546 1c-2: by mail, a connection that ended before the join's answer is its disconnect's to end", .timeLimit(.minutes(2)))
struct BindFenceMailTests {
    enum Row: String, CaseIterable, Sendable {
        /// Flipped before its answer; not flipped; with no accepted generation.
        case r2, r2h, r2b
    }

    /// The disconnect is kept from the adapter until the join is answered, then delivered. Mutant:
    /// the reply's step ends the session itself.
    @Test("r2, r2h, r2b by mail: the join is bound, and its disconnect ends it", arguments: Row.allCases)
    func endedBeforeTheReply(row: Row) async throws {
        let f = await BindFenceFixture(channel: .mail)
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        if row == .r2h { await f.adapter.setJoinFlipHeldForTesting(true) }
        let wake = TestGate()
        defer { wake.open() }
        await f.adapter.holdMailboxWakes(wake)
        let join = f.join(generation: row == .r2b ? nil : 1)
        try #require(await wake.waitForArrivals(1), "the keeper never replied")
        await f.transport.handleDisconnection(sessionID: f.session)
        wake.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(try await join.result.get()?.playerID == f.player)
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session], "control: the disconnect was here already")
        #expect(await f.adapter.endedConnectionBindsRefused == 0)
        try await expectEnded(f) { await delegate.forward() }
    }

    /// The connection ended before the keeper took the join: the admission's own read refuses it, the
    /// answer is none, and the entry leaves by the reply's end.
    @Test("r3 by mail: the admission refuses a connection that ended before it")
    func endedBeforeTheAdmission() async throws {
        let f = await BindFenceFixture(channel: .mail)
        let delegate = NotingDelegate(f.adapter, forwards: false)
        await f.transport.setDelegate(delegate)
        await f.connect()
        let wake = TestGate()
        defer { wake.open() }
        try #require(await f.keeper.holdMailboxWakes(wake))
        let join = f.join(generation: 1)
        try #require(await wake.waitForArrivals(1), "the join was never posted")
        await f.transport.handleDisconnection(sessionID: f.session)
        wake.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(try await join.result.get() == nil)
        #expect(await f.adapter.endedConnectionAdmissionsRefused == 1)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        try await expectEnded(f) { await delegate.forward() }
    }

    /// `stop` has removed the connection and awaits its close when the join is answered; it delivers
    /// the disconnect itself after the close.
    @Test("r1s by mail: a join answered while stop awaits its first close is ended by stop's disconnect")
    func answeredDuringStop() async throws {
        let f = await BindFenceFixture(channel: .mail)
        let closeGate = TestGate(), wake = TestGate()
        defer { closeGate.open(); wake.open() }
        await f.connect(closeGate: closeGate)
        await f.adapter.holdMailboxWakes(wake)
        let join = f.join(generation: 1)
        try #require(await wake.waitForArrivals(1), "the keeper never replied")
        let stop = Task { await f.transport.stop(closingWith: nil) }
        try #require(await closeGate.waitForArrivals(1), "stop never reached its first close")
        wake.open()
        try #require(await withinHangBound { _ = await join.result }, "the join never ended")
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [f.session])
        closeGate.open()
        try await expectEnded(f) { await stop.value }
    }

    /// After the disconnect: one OnJoin, one OnLeave, nobody bound, no record, no slot.
    private func expectEnded(_ f: BindFenceFixture, _ disconnect: @escaping @Sendable () async -> Void) async throws {
        try #require(await withinHangBound { await disconnect() }, "the disconnect never ended")
        let state = await f.keeper.currentState()
        #expect(state.joins == 1 && state.leaves == 1, "joins \(state.joins), leaves \(state.leaves)")
        #expect(await f.keeper.playerCount() == 0)
        let player = f.player
        #expect(await f.adapter.sessionsRead {
            $0.players.isEmpty && $0.joinAttempts.isEmpty && $0.joining.isEmpty && $0.attempts.records.isEmpty && $0.playerSlot(for: player) == nil
        })
    }
}
#endif
