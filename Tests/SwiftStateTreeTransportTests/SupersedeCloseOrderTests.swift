// Tests/SwiftStateTreeTransportTests/SupersedeCloseOrderTests.swift
//
// A newer join of a player supersedes its older session and closes it with 4017 (#531, #861).
// The close goes through the outbound writer, behind the frames already queued for the old
// session, so it can't overtake them (#909). Before, it was a detached `closeSession`, which
// retires the session's queue at once and drops a frame still in it.

import Foundation
import Logging
import Synchronization
import SwiftStateTurns
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// A connection whose sends can be held, recording what it got in order.
private actor HeldSendConnection: WebSocketConnection {
    enum Event: Equatable, Sendable {
        case sent(Data)
        case closed(UInt16)
    }

    private(set) var events: [Event] = []
    private(set) var sendAttempts = 0
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    /// Arrives once per send attempt, before the hold.
    let attempted = TestGate()
    /// Arrives once per close.
    let closedSignal = TestGate()

    init() {
        attempted.open()
        closedSignal.open()
    }

    func holdSends() { holding = true }

    func releaseSends() {
        holding = false
        let resumed = held
        held = []
        for continuation in resumed { continuation.resume() }
    }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        sendAttempts += 1
        await attempted.arrive()
        if holding { await withCheckedContinuation { held.append($0) } }
        events.append(.sent(data))
    }

    func close() async throws { await record(1000) }
    func close(with close: SessionClose) async throws { await record(close.code) }

    private func record(_ code: UInt16) async {
        events.append(.closed(code))
        await closedSignal.arrive()
    }

    var closes: [UInt16] {
        events.compactMap { if case .closed(let code) = $0 { code } else { nil } }
    }
}

/// A land, its adapter and a `WebSocketTransport` whose sessions the test connects. The
/// transport has no delegate: the test joins each session through the adapter itself.
private struct SupersedeFixture {
    let keeper: LandKeeper<RegisterSessionTestState>
    let adapter: TransportAdapter
    let transport: WebSocketTransport
    let player = PlayerID("p1")

    init() async {
        let definition = Land("supersede-close-order", using: RegisterSessionTestState.self) {
            Rules {
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        transport = WebSocketTransport()
        keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "supersede-close-order")
        await keeper.setTransport(adapter)
    }

    /// Connects `session` and joins it through the adapter as the player, with its connection's
    /// generation (the in-turn join); returns the generation once the writer is idle and, with
    /// `flushes`, every transport queue has sent what it held (a held send never does).
    @discardableResult
    func join(_ session: SessionID, _ client: ClientID, _ connection: HeldSendConnection, flushes: Bool = true) async throws -> UInt64 {
        _ = await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        let generation = try #require(await transport.connectionGeneration(for: session))
        await adapter.onConnect(sessionID: session, clientID: client)
        // The in-turn join, as the router makes it (#1333: this was the keeper's join and the registration).
        _ = try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true), clientID: client, sessionID: session, authInfo: nil,
            connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "supersede-close-order")
        ))
        await adapter.waitForOutboundIdleForTesting()
        if flushes { await transport.flushSessionQueues() }
        return generation
    }
}

/// Records each ordered close with its code and each at-once close, as "<session>@<generation>".
private actor OrderedCloseRecordingTransport: AdapterHarnessMappingSink {
    private(set) var mappings: [(SessionID, PlayerID, UInt64?)] = []

    func recordMapping(_ session: SessionID, player: PlayerID, generation: UInt64?) {
        mappings.append((session, player, generation))
    }

    var delegate: TransportDelegate?
    private(set) var closes: [String] = []
    private(set) var orderedCloses: [String] = []
    let closeSignal = TestGate()

    init(holdClose: Bool = false) {
        if !holdClose { closeSignal.open() }
    }

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        closes.append("\(Self.label(sessionID, generation)):\(close.code)")
        await closeSignal.arrive()
    }
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose) async {
        orderedCloses.append("\(Self.label(sessionID, generation)):\(close.code)")
        await closeSignal.arrive()
    }
    nonisolated var supportsCloseSession: Bool { true }

    static func label(_ sessionID: SessionID, _ generation: UInt64?) -> String {
        "\(sessionID.rawValue)@\(generation.map(String.init) ?? "any")"
    }
}

/// Records the writer's calls in order, as "frame <session>" and "ordered <session>:<code>".
/// A `sendSessionFrames` with a frame for a held session waits at the gate, and so does the
/// ordered close while closes are held: the writer's consumer stops inside that element.
private actor GatedWriterTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var events: [String] = []
    private(set) var elements: [[SessionFrame]] = []
    private var heldSessions: Set<SessionID> = []
    private var holdsCloses = false
    private var held: [CheckedContinuation<Void, Never>] = []
    /// Arrives when a held call starts waiting.
    let entered = TestGate()
    /// Arrives once per close, ordered or at once.
    let closeSignal = TestGate()

    init() {
        entered.open()
        closeSignal.open()
    }

    func hold(_ sessionID: SessionID) { heldSessions.insert(sessionID) }
    func holdCloses() { holdsCloses = true }

    func release() {
        heldSessions = []
        holdsCloses = false
        let resumed = held
        held = []
        for continuation in resumed { continuation.resume() }
    }

    private func wait() async {
        await entered.arrive()
        await withCheckedContinuation { held.append($0) }
    }

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func sendSessionFrames(_ frames: [SessionFrame]) async {
        if frames.contains(where: { heldSessions.contains($0.sessionID) }) { await wait() }
        elements.append(frames)
        events += frames.map { "frame \($0.sessionID.rawValue)" }
    }
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose) async {
        if holdsCloses { await wait() }
        events.append("ordered \(sessionID.rawValue):\(close.code)")
        await closeSignal.arrive()
    }
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        events.append("at once \(sessionID.rawValue):\(close.code)")
        await closeSignal.arrive()
    }
    nonisolated var supportsCloseSession: Bool { true }
}

/// A transport written before #909: only the two-argument ordered close, and the at-once one.
private actor TwoArgumentOrderedTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var calls: [String] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        calls.append("at once \(close.code)")
    }
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?) async {
        calls.append("ordered")
    }
    nonisolated var supportsCloseSession: Bool { true }
}

@Suite("A superseded session's close waits behind its queued frames (#909)", .timeLimit(.minutes(2)))
struct SupersedeCloseOrderTests {
    let a = SessionID("a"), ca = ClientID("ca")
    let a2 = SessionID("a2"), ca2 = ClientID("ca2")

    @Test("A frame queued for the old session reaches it before its 4017 close, and the close runs at its marker")
    func queuedFrameBeforeClose() async throws {
        let f = await SupersedeFixture()
        await f.adapter.trackDetachedClosesForTesting()
        // The bound of the ordered close (1 s) is held: "no close while held" can't race it.
        let bound = await f.transport.holdBoundClosesForTesting()
        defer { bound.open() }
        let old = HeldSendConnection()
        try await f.join(a, ca, old)
        let before = await old.sendAttempts

        // A's last frame, queued in the writer, is held at A's connection.
        await old.holdSends()
        let last = Data("a's last frame".utf8)
        let frame = await f.adapter.sessionFrame(last, kind: .text, to: a)
        let result = await f.adapter.outboundWriter.enqueue([frame])
        #expect(result == .accepted)
        #expect(await old.attempted.waitForArrivals(before + 1), "the frame reached the connection's send")

        // A2 supersedes A. Every close the supersede started has run, and the writer has handed
        // its elements to the transport; still no close while the frame is held. (A detached
        // `closeSession` would have closed A by now.)
        try await f.join(a2, ca2, HeldSendConnection(), flushes: false)
        await f.adapter.waitForDetachedClosesForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await old.closes.isEmpty, "A was closed while its last frame was held")

        await old.releaseSends()
        #expect(await old.closedSignal.waitForArrivals(1))
        let events = await old.events
        #expect(events.suffix(2) == [.sent(last), .closed(SessionClose.Code.superseded)], "\(events.suffix(2))")
        #expect(await f.transport.finalFrameClosesAtBound == 0, "the close ran at the bound, not at its marker")
        await f.keeper.forceShutdown()
    }

    @Test("The supersede's close goes through the transport's ordered close, with 4017 and the old connection's generation")
    func orderedCloseCarriesCodeAndGeneration() async throws {
        let definition = Land("supersede-close-order", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "supersede-close-order")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        for (session, client, generation) in [(a, ca, UInt64(5)), (a2, ca2, UInt64(6))] {
            await adapter.onConnect(sessionID: session, clientID: client)
            // The in-turn join, as the router makes it (#1333: this was the keeper's join and the registration).
            _ = try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
                playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true), clientID: client, sessionID: session, authInfo: nil,
                connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "supersede-close-order")
            ))
        }
        #expect(await transport.closeSignal.waitForArrivals(1))
        await adapter.waitForOutboundIdleForTesting()
        #expect(await transport.orderedCloses == ["a@5:\(SessionClose.Code.superseded)"])
        #expect(await transport.closes.isEmpty)
        await keeper.forceShutdown()
    }

    @Test("Through any Transport, WebSocketTransport's ordered close keeps its code; an older transport keeps its ordered close for a plain close")
    func orderedCloseDispatch() async throws {
        let transport = WebSocketTransport()
        let bound = await transport.holdBoundClosesForTesting()
        defer { bound.open() }
        let connection = HeldSendConnection()
        _ = await transport.handleConnection(sessionID: a, connection: connection, authInfo: nil)
        let generation = try #require(await transport.connectionGeneration(for: a))
        await connection.holdSends()
        let frame = Data("queued".utf8)
        await transport.sendSessionFrames([SessionFrame(data: frame, sessionID: a, connectionGeneration: generation)])
        #expect(await connection.attempted.waitForArrivals(1))
        // The writer's call: through the existential, with the code.
        let existential: any Transport = transport
        await existential.closeSessionAfterQueuedFrames(a, generation: generation, with: .superseded)
        #expect(await connection.closes.isEmpty, "the close overtook the held frame")
        await connection.releaseSends()
        #expect(await connection.closedSignal.waitForArrivals(1))
        #expect(await connection.events == [.sent(frame), .closed(SessionClose.Code.superseded)])

        // The default: `.normal` takes the older ordered close; another code closes at once.
        let older = TwoArgumentOrderedTransport()
        let olderExistential: any Transport = older
        await olderExistential.closeSessionAfterQueuedFrames(a, generation: 1, with: .normal)
        await olderExistential.closeSessionAfterQueuedFrames(a, generation: 1, with: .superseded)
        #expect(await older.calls == ["ordered", "at once \(SessionClose.Code.superseded)"])
    }

    @Test("The close waits in the writer behind A's held frame element, and reaches the transport after it")
    func closeWaitsInTheWriter() async throws {
        let definition = Land("supersede-close-order", using: RegisterSessionTestState.self) { Rules {} }
        let transport = GatedWriterTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "supersede-close-order")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        func join(_ session: SessionID, _ client: ClientID, generation: UInt64) async throws {
            await adapter.onConnect(sessionID: session, clientID: client)
            // The in-turn join, as the router makes it (#1333: this was the keeper's join and the registration).
            _ = try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
                playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true), clientID: client, sessionID: session, authInfo: nil,
                connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "supersede-close-order")
            ))
        }
        try await join(a, ca, generation: 5)
        await adapter.waitForOutboundIdleForTesting()

        // The writer's consumer stops inside the element with A's last frame.
        await transport.hold(a)
        let frame = await adapter.sessionFrame(Data("a's last frame".utf8), kind: .text, to: a)
        let writer = await adapter.outboundWriter
        #expect(writer.enqueue([frame]) == .accepted)
        #expect(await transport.entered.waitForArrivals(1))

        // A2 supersedes A. The close is a writer element behind the held one: it hasn't reached
        // the transport. (A close sent to the transport around the writer has no element here.)
        let old = try #require(await adapter.sessionTicketForTesting(a))
        try await join(a2, ca2, generation: 6)
        #expect(await !adapter.ticketIsCurrentForTesting(old))
        #expect(await adapter.hasSessionTicketForTesting(a2))
        await adapter.waitForDetachedClosesForTesting()
        #expect(writer.closeOnlyElements == 1, "the close isn't queued in the writer")
        #expect(await !transport.events.contains { $0.hasPrefix("ordered") || $0.hasPrefix("at once") })

        await transport.release()
        #expect(await transport.closeSignal.waitForArrivals(1))
        await adapter.waitForOutboundIdleForTesting()
        let events = await transport.events
        let lastFrame = try #require(events.lastIndex(of: "frame a"))
        let close = try #require(events.firstIndex(of: "ordered a:\(SessionClose.Code.superseded)"), "\(events)")
        #expect(lastFrame < close, "\(events)")
        let replacement = try #require(events.firstIndex(of: "frame a2"))
        #expect(close < replacement)
        let elements = await transport.elements.filter { $0.contains { $0.sessionID == a2 } }
        #expect(elements.count == 1)
        let frames = try #require(elements.first).filter { $0.sessionID == a2 }
        #expect(frames.map(\.connectionGeneration) == [6, 6])
        #expect(frames.map { heldFrameKind($0.data) } == ["joinResponse", "firstSync"])
        await keeper.forceShutdown()
    }

    @Test("A queued close-only element leaves the empty-backlog allowance to the next large frame")
    func closeOnlyElementKeepsTheAllowance() async throws {
        let transport = GatedWriterTransport()
        await transport.holdCloses()
        let writer = OutboundWriter(transport: transport, maxBytes: 4, logger: Logger(label: "supersede-close-order"))
        #expect(writer.enqueueClose([ClosingSession(sessionID: a, generation: 1, close: .superseded)]) == .accepted)
        // The consumer is inside the close: the element is still queued.
        #expect(await transport.entered.waitForArrivals(1))
        #expect(writer.closeOnlyElements == 1)
        #expect(writer.backlog.elements == 1)
        // Over the ceiling, but no frame is queued: accepted. The next one isn't.
        let large = SessionFrame(data: Data(count: 16), sessionID: a2, connectionGeneration: nil)
        #expect(writer.enqueue([large]) == .accepted)
        #expect(writer.enqueue([large]) == .droppedOverCeiling)
        await transport.release()
        await writer.waitForIdle()
        #expect(writer.closeOnlyElements == 0)
        #expect(await transport.events == ["ordered a:\(SessionClose.Code.superseded)", "frame a2"])
    }

    /// A transport must not reuse a session ID across connections (the stock one refuses it at
    /// connect). For one that does, while the first connection is still the member:
    /// - with connection generations, the adapter knows the ID by the first connection and
    ///   doesn't admit the second join (#1159): it never reaches the keeper;
    /// - without them nothing tells the two apart, the join reaches the keeper, and the kicked
    ///   entry's session ID is the one joining, so the keeper retires nothing (#1097 step 6,
    ///   §4.7.4).
    /// Either way no connection is closed and the ID stays the player's member. On the join flow
    /// (#954 5c) the keeper refuses a join under the session that owns the live entry
    /// (alreadyJoined, #1188, the router's rule), so without generations the second join is
    /// refused there instead.
    @Test("A second join by a connection that reuses a member's session ID closes nothing: refused with connection generations, a same-session rejoin without them (refused by the keeper)", arguments: [true, false])
    func reusedSessionIDKeepsTheJoiningConnection(generations: Bool) async throws {
        let definition = Land("supersede-close-order", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "supersede-close-order")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        var joined: [Bool] = []
        for (client, generation) in [(ca, UInt64(5)), (ca2, UInt64(6))] {
            await adapter.onConnect(sessionID: a, clientID: client)
            do {
                let result = try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                    playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true),
                    clientID: client, sessionID: a, authInfo: nil, connectionGeneration: generations ? generation : nil,
                    joinResponse: testJoinResponseBuilder(landID: "supersede-close-order")
                )
                joined.append(result != nil)
            } catch JoinError.alreadyJoined where !generations && client == ca2 {
                joined.append(false)
            }
        }
        #expect(joined == [true, false], "the two joins ended as \(joined)")
        #expect(await adapter.staleJoinAttemptsRefused == (generations ? 1 : 0))
        await adapter.waitForDetachedClosesForTesting()
        await adapter.waitForOutboundIdleForTesting()
        let closes = await transport.closes + transport.orderedCloses
        // Nothing is superseded or closed, as before step 6. The count is the adapter's own,
        // read in its isolation: a close wrongly queued might not have reached the transport yet.
        #expect(await adapter.supersededSessionCount == 0)
        #expect(closes.isEmpty, "the retirement acted on the session that is joining: \(closes)")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [a])
        #expect(await adapter.isJoined(sessionID: a))
        await keeper.forceShutdown()
    }

    /// A session that joins again under its own ID through the keeper (a server-made rejoin, with
    /// no admission in flight at the adapter): the kick's entry and the joining entry are the
    /// same session, so there is no old session to retire. The keeper refuses that rejoin
    /// (alreadyJoined, #1188, the router's rule), and the socket stays open.
    @Test("A session's own rejoin through the keeper doesn't close its socket (refused alreadyJoined)")
    func sameSessionRejoinThroughTheKeeperKeepsItsSocket() async throws {
        let definition = Land("supersede-close-order", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "supersede-close-order")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let session = PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true)
        await adapter.onConnect(sessionID: a, clientID: ca)
        // The in-turn join, as the router makes it (#1333: this was the keeper's join and the registration).
        _ = try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
            playerSession: session, clientID: ca, sessionID: a, authInfo: nil,
            connectionGeneration: 5, joinResponse: testJoinResponseBuilder(landID: "supersede-close-order")
        ))
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [a])

        do {
            _ = try await keeper.join(session: session, clientID: ca, sessionID: a, services: LandServices())
            Issue.record("the same-session rejoin wasn't refused")
        } catch JoinError.alreadyJoined {
        }
        await adapter.waitForOutboundIdleForTesting()
        await adapter.waitForDetachedClosesForTesting()
        let closes = await transport.closes + transport.orderedCloses
        #expect(await adapter.supersededSessionCount == 0)
        #expect(closes.isEmpty, "the session's own rejoin closed its socket: \(closes)")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [a])
        await keeper.forceShutdown()
    }

    /// The retirement's fence, called directly: it acts only on the session that is still the
    /// member its kicked entry was admitted as. A call that names another player, or another
    /// generation of the entry (a late call, after the session was admitted again), ends nothing.
    @Test("The retirement leaves alone a session bound to another player, and one admitted under another generation; the matching call retires it")
    func retirementFenceByPlayerAndGeneration() async throws {
        let f = await SupersedeFixture()
        try await f.join(a, ca, HeldSendConnection())
        // The entry's generation, read from the keeper; the matching call below shows it is the
        // one the session was admitted under.
        let generation = try #require(await f.keeper.playerServiceGenerationsForTesting().players[f.player])
        let joining = SessionID("joining")

        await f.adapter.retire(playerID: PlayerID("someone-else"), sessionID: a, entryGeneration: generation, joiningSessionID: joining)
        #expect(await f.adapter.supersededSessionCount == 0, "a retirement for another player ended the session")
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [a])

        await f.adapter.retire(playerID: f.player, sessionID: a, entryGeneration: Epoch(rawValue: generation.rawValue + 1), joiningSessionID: joining)
        #expect(await f.adapter.supersededSessionCount == 0, "a retirement for another generation of the entry ended the session")
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [a])

        await f.adapter.retire(playerID: f.player, sessionID: a, entryGeneration: generation, joiningSessionID: joining)
        #expect(await f.adapter.supersededSessionCount == 1)
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        // A repeated call finds nothing left.
        await f.adapter.retire(playerID: f.player, sessionID: a, entryGeneration: generation, joiningSessionID: joining)
        #expect(await f.adapter.supersededSessionCount == 1)
        await f.keeper.forceShutdown()
    }

    @Test("With the writer finished, the supersede still closes the old session, at once")
    func finishedWriterFallsBack() async throws {
        let definition = Land("supersede-close-order", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "supersede-close-order")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        _ = try await joinInTurn(adapter, a, ca, generation: 5)
        // Nothing more can be written: the writer refuses the close element. Finished before the
        // second join: its kick retires the old session (#1097 step 6).
        let writer = await adapter.outboundWriter
        #expect(await writer.finish(timeout: .seconds(10)))
        #expect(writer.isFinished)
        // The second join's admission supersedes the old session. Its own flip has no writer
        // to send through, so it isn't awaited: the land's shutdown below answers it.
        let second = Task { try await joinInTurn(adapter, a2, ca2, generation: 6) }
        #expect(await transport.closeSignal.waitForArrivals(1))
        #expect(await transport.closes == ["a@5:\(SessionClose.Code.superseded)"])
        #expect(await transport.orderedCloses.isEmpty)
        await keeper.forceShutdown()
        _ = await second.result
    }

    private func joinInTurn(_ adapter: TransportAdapter, _ session: SessionID, _ client: ClientID, generation: UInt64) async throws -> TransportAdapter.JoinResult {
        await adapter.onConnect(sessionID: session, clientID: client)
        // The in-turn join, as the router makes it (#1333: this was the keeper's join and the registration).
        return try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
            playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true), clientID: client, sessionID: session, authInfo: nil,
            connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "supersede-close-order")
        ))
    }
}

// MARK: - #911: the first close decided for a connection is the one it gets

@Suite("The first close decided for a connection is the one it gets (#911)", .timeLimit(.minutes(2)))
struct CloseDecisionOrderTests {
    let a = SessionID("a"), ca = ClientID("ca")
    let a2 = SessionID("a2"), ca2 = ClientID("ca2")
    let error = Data("a's error".utf8)

    /// A joined as `old`, with a last frame queued in the writer and held at its connection's send.
    private func joinWithHeldFrame(_ f: SupersedeFixture, _ old: HeldSendConnection) async throws -> (generation: UInt64, last: Data) {
        let generation = try await f.join(a, ca, old)
        let before = await old.sendAttempts
        await old.holdSends()
        let last = Data("a's last frame".utf8)
        let frame = await f.adapter.sessionFrame(last, kind: .text, to: a)
        #expect(await f.adapter.outboundWriter.enqueue([frame]) == .accepted)
        #expect(await old.attempted.waitForArrivals(before + 1), "the frame reached the connection's send")
        return (generation, last)
    }

    @Test("An ended session's final frame doesn't overtake the supersede's pending 4017")
    func endedFinalFrameKeepsThePendingClose() async throws {
        let f = await SupersedeFixture()
        await f.adapter.trackDetachedClosesForTesting()
        let bound = await f.transport.holdBoundClosesForTesting()
        defer { bound.open() }
        let old = HeldSendConnection()
        let (generation, last) = try await joinWithHeldFrame(f, old)
        // A2 supersedes A: its 4017 waits behind the held frame. Then the router's final frame
        // for A, a join failure it decided before the supersede, finds A ended.
        try await f.join(a2, ca2, HeldSendConnection(), flushes: false)
        await f.adapter.sendFinalFrameAndClose(error, kind: .text, to: a, generation: generation)
        await f.adapter.waitForDetachedClosesForTesting()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await old.closes.isEmpty, "a close overtook A's held frame")

        await old.releaseSends()
        #expect(await old.closedSignal.waitForArrivals(1))
        await f.adapter.waitForOutboundIdleForTesting()
        let events = await old.events
        #expect(events.suffix(2) == [.sent(last), .closed(SessionClose.Code.superseded)], "\(events.suffix(2))")
        #expect(await old.closes == [SessionClose.Code.superseded], "one close, the first decided")
        await f.keeper.forceShutdown()
    }

    @Test("An ended session's final frame, with the old connection's generation, leaves a new connection under the ID open")
    func endedFinalFrameSparesAReusedID() async throws {
        let f = await SupersedeFixture()
        let first = HeldSendConnection()
        let generation = try await f.join(a, ca, first)
        // A2 supersedes A, and A's 4017 goes out.
        try await f.join(a2, ca2, HeldSendConnection())
        #expect(await first.closedSignal.waitForArrivals(1))
        #expect(await first.closes == [SessionClose.Code.superseded])
        // A's client goes, and a new connection takes the ID: the transport accepted it, the
        // adapter hasn't registered it, so the adapter still has A as ended.
        await f.transport.handleDisconnection(sessionID: a)
        let reused = HeldSendConnection()
        _ = await f.transport.handleConnection(sessionID: a, connection: reused, authInfo: nil)
        let reusedGeneration = try #require(await f.transport.connectionGeneration(for: a))
        #expect(reusedGeneration != generation)

        // The router's final frame for the old connection.
        await f.adapter.sendFinalFrameAndClose(error, kind: .text, to: a, generation: generation)
        await f.adapter.waitForOutboundIdleForTesting()
        // A frame for the new connection still goes out: no close marker is on its queue.
        let dropsBefore = await f.transport.framesDroppedAfterCloseMarker
        await f.transport.sendSessionFrames([SessionFrame(data: Data("hello".utf8), sessionID: a, connectionGeneration: reusedGeneration)])
        await f.transport.flushSessionQueues()
        #expect(await f.transport.framesDroppedAfterCloseMarker == dropsBefore)
        #expect(await reused.events == [.sent(Data("hello".utf8))])
        #expect(await reused.closes.isEmpty, "the old connection's close closed the new one")
        await f.keeper.forceShutdown()
    }

    @Test("A pending final frame's close keeps its place: a later supersede's 4017 is ignored")
    func pendingFinalFrameWinsOverALaterSupersede() async throws {
        let f = await SupersedeFixture()
        let bound = await f.transport.holdBoundClosesForTesting()
        defer { bound.open() }
        let old = HeldSendConnection()
        let (generation, last) = try await joinWithHeldFrame(f, old)
        // The first decision: A's final frame and its plain close, behind the held frame (the
        // post-flip inbound overflow's call; A is still a member). Then A2 supersedes A.
        await f.adapter.sendFinalFrameAndClose(error, kind: .text, to: a, generation: generation)
        try await f.join(a2, ca2, HeldSendConnection(), flushes: false)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await old.closes.isEmpty)

        await old.releaseSends()
        #expect(await old.closedSignal.waitForArrivals(1))
        let events = await old.events
        #expect(events.suffix(3) == [.sent(last), .sent(error), .closed(1000)], "\(events.suffix(3))")
        #expect(await old.closes == [1000], "one close, the first decided")
        await f.keeper.forceShutdown()
    }

    @Test("A stale final frame and disconnect, with an older connection's generation, leave a replacement under the ID joined and open")
    func staleCallbackSparesARegisteredReplacement() async throws {
        let f = await SupersedeFixture()
        let first = HeldSendConnection()
        let oldGeneration = try await f.join(a, ca, first)
        // A's connection goes, and a new one registers under the same ID.
        await f.transport.handleDisconnection(sessionID: a)
        await f.adapter.onDisconnect(sessionID: a, clientID: ca)
        let replacement = HeldSendConnection()
        let newGeneration = try await f.join(a, ca, replacement)
        #expect(newGeneration != oldGeneration)

        // A router callback for the old connection, late: its final frame, then its cleanup.
        await f.adapter.sendFinalFrameAndClose(error, kind: .text, to: a, generation: oldGeneration)
        await f.adapter.onDisconnect(sessionID: a, clientID: ca, generation: oldGeneration)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.isJoined(sessionID: a), "the replacement lost its membership")
        // The replacement still gets its frames through the adapter's send path, whose
        // ended-session filter would drop them had the stale call marked the ID ended, and isn't
        // closed. (The writer alone doesn't check that filter.)
        #expect(await !f.adapter.isEnded(a), "the stale final frame marked the replacement ended")
        let hello = Data("hello".utf8)
        let frame = await f.adapter.sessionFrame(hello, kind: .text, to: a)
        await f.adapter.enqueueFrames([frame])
        await f.adapter.waitForOutboundIdleForTesting()
        await f.transport.flushSessionQueues()
        let events = await replacement.events, closes = await replacement.closes
        #expect(events.contains(.sent(hello)), "\(events)")
        #expect(!events.contains(.sent(error)))
        #expect(closes.isEmpty, "\(closes)")
        await f.keeper.forceShutdown()
    }

    @Test("An at-once close preempts a pending ordered one: a member's pending final frame, then the land failure's 4016")
    func landFailurePreemptsAPendingFinalFrame() async throws {
        let f = await SupersedeFixture()
        let bound = await f.transport.holdBoundClosesForTesting()
        defer { bound.open() }
        let old = HeldSendConnection()
        let (generation, _) = try await joinWithHeldFrame(f, old)
        // The first decision, as the post-flip inbound overflow makes it: A stays a member.
        await f.adapter.sendFinalFrameAndClose(error, kind: .text, to: a, generation: generation)
        #expect(await f.adapter.isJoined(sessionID: a), "the staged first decision must leave A a member")
        // The second, at once: every session the adapter holds, A included.
        await f.adapter.closeSessionsForLandFailure(
            LandFailure(kind: .syncPlan, detail: "#911's F3", position: LandFailurePosition(stage: .syncPhase))
        )
        #expect(await old.closes == [SessionClose.Code.landFailed], "4016 while A's frame is held")
        await old.releaseSends()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await !old.events.contains(.sent(error)), "the error went out after the 4016")
        #expect(await old.closes == [SessionClose.Code.landFailed])
        await f.keeper.forceShutdown()
    }

    /// The row above leaves one order to the scheduler: whether the writer had handed A's error
    /// to the transport's session queue before the 4016 (#1603). This row forces the order that
    /// leaked: the writer is idle, so the error and the ordered close's marker sit in the session
    /// queue behind the held frame, and the at-once close cancels the drain with both buffered.
    /// A cancelled drain reads its buffered elements (an `AsyncStream` delivers them after
    /// `finish`), so only the drain's own check of its cancellation keeps them from going out.
    @Test("An at-once close cancels the drain: a frame and a close marker already in the session queue never go out")
    func atOnceCloseDropsFramesAlreadyInTheSessionQueue() async throws {
        let f = await SupersedeFixture()
        let bound = await f.transport.holdBoundClosesForTesting()
        defer { bound.open() }
        let old = HeldSendConnection()
        let (generation, last) = try await joinWithHeldFrame(f, old)
        await f.adapter.sendFinalFrameAndClose(error, kind: .text, to: a, generation: generation)
        // The order the scheduler left open: the writer has handed the error and the ordered
        // close to the transport, which queued both behind the held send.
        await f.adapter.waitForOutboundIdleForTesting()
        let drainEnd = try #require(await f.transport.drainEndForTesting(a))
        await f.adapter.closeSessionsForLandFailure(
            LandFailure(kind: .syncPlan, detail: "#1603", position: LandFailurePosition(stage: .syncPhase))
        )
        #expect(await old.closes == [SessionClose.Code.landFailed], "4016 while A's frame is held")
        await old.releaseSends()
        // The drain's end, not a wait on the writer: the drain is what could still send.
        #expect(await drainEnd.value == .streamEnded, "the cancelled drain reached the close marker")
        let events = await old.events
        // The held send was already with the connection when the drain was cancelled: it ends,
        // after the close, and nothing follows it.
        #expect(events.suffix(2) == [.closed(SessionClose.Code.landFailed), .sent(last)], "\(events)")
        #expect(!events.contains(.sent(error)), "the error went out after the 4016: \(events)")
        #expect(await old.closes == [SessionClose.Code.landFailed])
        await f.keeper.forceShutdown()
    }
}

/// The adapter's retirement, called from the fence case in the adapter's isolation.
private extension TransportAdapter {
    /// The retirement a kick's step makes, called directly.
    func retire(playerID: PlayerID, sessionID: SessionID, entryGeneration: Epoch, joiningSessionID: SessionID) {
        retireSessionIsolated(playerID: playerID, sessionID: sessionID, entryGeneration: entryGeneration, joiningSessionID: joiningSessionID, clears: SyncStreamClearSink(recordsSyncStream: false))
    }
}

@Suite struct OwedMappingTests {
    @Test("FIFO: public player routing changes only at marker consumption", arguments: [false, true])
    func visibility(reuse: Bool) async throws {
        let f = await SupersedeFixture()
        let session = SessionID("mapping")
        let connection = HeldSendConnection()
        _ = await f.transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        let generation = try #require(await f.transport.connectionGeneration(for: session))
        let writer = await f.adapter.outboundWriter
        let before = TestGate(), after = TestGate()
        defer { before.open(); after.open() }
        AdapterTestPort.holdWriter(writer) { await before.arrive() }
        try #require(await before.waitForArrivals(1))
        try #require(await AdapterTestPort.decideMapping(on: f.adapter, session: session, player: f.player, generation: generation))
        AdapterTestPort.holdWriter(writer) { await after.arrive() }
        #expect(writer.backlog.elements == 1)
        #expect(writer.backlog.bytes == 0)
        #expect(writer.backlog.syncCycleElements == 0)
        #expect(writer.closeOnlyElements == 0)
        await f.transport.send(Data([1]), to: .player(f.player))
        await f.transport.flushSessionQueues()
        #expect(await connection.events.isEmpty)
        let current = reuse ? HeldSendConnection() : connection
        if reuse {
            await f.transport.handleDisconnection(sessionID: session)
            _ = await f.transport.handleConnection(sessionID: session, connection: current, authInfo: nil)
        }
        before.open()
        try #require(await after.waitForArrivals(1))
        await writer.waitForIdle()
        #expect(writer.backlog.elements == 0)
        await f.transport.send(Data([2]), to: .player(f.player))
        await f.transport.flushSessionQueues()
        #expect(await current.events == (reuse ? [] : [.sent(Data([2]))]))
        after.open()
        #expect(await writer.finish(timeout: .seconds(10)))
        #expect(writer.enqueueMapping(session, for: f.player, generation: nil) == .droppedAfterFinish)
        #expect(writer.backlog.droppedAfterFinish == 1)
        #expect(writer.backlog.elements == 0)
    }
}

#if DEBUG
private extension TransportAdapter {
    func exerciseSupersede(_ session: SessionID, player: PlayerID, generation: Epoch,
                           refusal: SupersedeRefusal? = nil, mailAtTake: Bool = false, afterPreflight: (@Sendable () -> Void)? = nil) {
        coreSend("parkInbound", .inboundDrainStart(session, frames: [Data([1])], bytes: 1, runs: false))
        _ = lagQuery("trackLag", .lagStart(session, seq: 1))
        let before = core.nextOrdinalForTesting
        AdapterTestPort.withSupersedeProbes(on: self, refusal: refusal, afterPreflight: afterPreflight) { adapter in
            adapter.retire(playerID: player, sessionID: session, entryGeneration: generation, joiningSessionID: SessionID("next"))
        }
        if refusal == nil, !mailAtTake {
            #expect(core.nextOrdinalForTesting == before + 1)
            #expect(inboundDroppedForJoiningSessions == 1)
            let clean = lagRead("afterRetirement") { $0.lag[session] == nil && $0.inboundQueueView(session) == nil }
            #expect(clean == true)
        }
    }
}

/// Whether a post from a synchronous closure was accepted.
private final class PostedFlag: Sendable {
    let value = Mutex(false)
}

extension SupersedeCloseOrderTests {
    /// Was "K1 prefix: … observes the completed unbind" (the interim order, unbind before any
    /// take). Superseded by #1698 §2.4's row D-mail (#546 B3-1c PR 1 commit 4c): the supersede
    /// is one query, its first statement, so a removal appended before it is stepped at its take
    /// as if it arrived before the call. The removal owns the end; the supersede's step finds no
    /// member and ends nothing. What it guards: exactly one end, one close (the removal's 4018),
    /// no denial, no second close (the fixture records closes instead of sending them, so the count
    /// is `queuedClosesForTesting`'s; the removal's ownership is `sessionsRemovedByHost`). The M13-style guard (a take after the site's first write) is
    /// the take-probe row "caller host: a supersede" and its mutant.
    @Test("D-mail: a removal appended before the supersede's query owns the end; the supersede ends nothing")
    func concurrentRemovalDuringPrefix() async throws {
        let f = await SupersedeFixture()
        let old = HeldSendConnection()
        try await f.join(a, ca, old)
        let generation = try #require(await f.keeper.playerServiceGenerationsForTesting().players[f.player])
        await f.adapter.trackDetachedClosesForTesting()
        // The removal is appended during the supersede's preflight, before its query's take
        // (D-mail). `post` is synchronous and nonisolated: no other executor and no blocking
        // wait (a semaphore in an async test parked a pool thread under load, #1711, #1721).
        let posted = PostedFlag()
        await f.adapter.exerciseSupersede(a, player: f.player, generation: generation, mailAtTake: true) {
            posted.value.withLock { $0 = f.adapter.post(.entryRemoved(f.player, generation)) }
        }
        #expect(posted.value.withLock { $0 }, "control: the removal wasn't appended")
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.supersedeEntryRefusedAfterTake == 0)
        #expect(await f.adapter.sessionsRemovedByHost == 1, "the removal stepped at the supersede's take didn't own the end")
        #expect(await f.adapter.supersededSessionCount == 0, "the supersede ended a session the removal had ended")
        #expect(await f.adapter.queuedClosesForTesting().count == 1, "not exactly one close")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty)
        // The one close is the removal's (#1711 r1).
        #expect(await withinHangBound { await old.closedSignal.waitForArrivals(1) }, "no close reached the connection")
        let closes = await old.events.filter { if case .closed = $0 { return true } else { return false } }
        #expect(closes == [.closed(SessionClose.Code.removedByHost)], "\(closes)")
        await f.keeper.forceShutdown()
    }

    @Test("K1 refusal: fail closed, count only after the take and never retry", arguments: [false, true])
    func refusedSupersede(afterTake: Bool) async throws {
        let f = await SupersedeFixture()
        try await f.join(a, ca, HeldSendConnection())
        let generation = try #require(await f.keeper.playerServiceGenerationsForTesting().players[f.player])
        await f.adapter.trackDetachedClosesForTesting()
        await f.adapter.exerciseSupersede(a, player: f.player, generation: generation,
                                         refusal: afterTake ? .afterTake : .preflight)
        #expect(f.adapter.outputGate.failure?.kind == .keeperReentry)
        #expect((f.keeper.pendingFailureForTesting ?? f.keeper.failure)?.kind == .keeperReentry)
        #expect(await f.adapter.supersedeEntryRefusedAfterTake == (afterTake ? 1 : 0))
        #expect(await f.adapter.supersededSessionCount == 0)
        #expect(await f.adapter.queuedClosesForTesting().isEmpty)
        // Refused at its query (afterTake), the supersede wrote nothing: the unbind is the
        // refused step's (#546 B3-1c PR 1 commit 4c; was "unbound before the take"), so the session
        // stays bound and the land fails closed. No denial, no second close.
        #expect(await f.adapter.membershipSessionIDs(for: f.player) == [a])
        await f.keeper.forceShutdown()
    }
}
#endif

extension SupersedeCloseOrderTests {
    @Test("A refused supersede close does not retain the adapter while held", arguments: [false, true])
    func fallbackLifetime(fallback: Bool) async throws {
        let transport = OrderedCloseRecordingTransport(holdClose: true)
        defer { transport.closeSignal.open() }
        let definition = Land("fallback-lifetime", using: RegisterSessionTestState.self) { Rules {} }
        let keeper = LandKeeper( // keeper-entry: allow keep the keeper alive without binding it to the adapter
            definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false
        )
        weak var released: TransportAdapter?
        do {
            let adapter = TransportAdapter( // keeper-entry: allow the harness would retain the adapter under test
                keeper: keeper, transport: transport, landID: "fallback-lifetime"
            )
            released = adapter
            let writer = await adapter.outboundWriter
            try #require(await writer.finish(timeout: .seconds(10)))
            if fallback {
                await adapter.runOwed([.supersedeClose(a, generation: 5, denial: nil)])
                try #require(await transport.closeSignal.waitForArrivals(1))
                #expect(await adapter.detachedClosesInFlight == 1)
            }
        }
        #expect(released == nil)
    }

    @Test("K2: writer ceiling and finish each fall back to the captured close once", arguments: [false, true])
    func refusedDenial(finished: Bool) async throws {
        let definition = Land("refused-denial", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let config = TransportEnvConfig(enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta,
                                        profilingConfig: nil, outboundWriterMaxBytes: 1)
        let harness = try await AdapterTestHarness(
            definition, initialState: RegisterSessionTestState(), transport: transport,
            landID: "refused-denial", transportEnvConfig: config
        )
        let adapter = harness.adapter
        await adapter.trackDetachedClosesForTesting()
        let writer = await adapter.outboundWriter
        let held = TestGate()
        defer { held.open() }
        if finished {
            #expect(await writer.finish(timeout: .seconds(10)))
        } else {
            AdapterTestPort.holdWriter(writer) { await held.arrive() }
            try #require(await held.waitForArrivals(1))
            #expect(writer.enqueue([SessionFrame(data: Data([1]), sessionID: a2, connectionGeneration: 6)]) == .accepted)
        }
        await adapter.runOwed([.supersedeClose(a, generation: 5, denial: Data([2]))])
        await adapter.waitForDetachedClosesForTesting()
        #expect(await adapter.detachedClosesInFlight == 0)
        #expect(await transport.closes == ["a@5:4017"])
        #expect(await transport.orderedCloses.isEmpty)
        #expect(writer.backlog.elements == (finished ? 0 : 1))
        #expect(writer.backlog.dropped == (finished ? 0 : 1))
        #expect(writer.backlog.droppedAfterFinish == (finished ? 1 : 0))
        held.open()
        await writer.waitForIdle()
        await harness.keeper.forceShutdown()
    }
}

extension OwedMappingTests {
    @Test("Refusal uses the keeper note credit even with a full ordinary mailbox")
    func nestedMappingRefusal() async throws {
        let f = await SupersedeFixture()
        await f.keeper.awaitInitialization()
        let live = try #require(f.keeper.liveTurns)
        let mailbox = try #require(live.mailbox)
        let writer = await f.adapter.outboundWriter
        let held = TestGate()
        defer { held.open() }
        AdapterTestPort.holdWriter(writer) { await held.arrive() }
        try #require(await held.waitForArrivals(1))
        await AdapterTestPort.onNextSync(on: f.adapter) { adapter in
            for _ in 0..<mailbox.capacity { _ = live.post(.relistEntries) }
            #expect(!live.post(.relistEntries))
            let before = mailbox.creditCountsForTesting.creditedQueued
            #if DEBUG
            // OwedDomainTests exercises the DEBUG assertion in a separate process.
            adapter.refusedOwed([.registerMapping(SessionID("lost"), f.player, generation: nil)])
            #else
            _ = AdapterTestPort.decideMapping(on: adapter, session: SessionID("lost"), player: f.player, generation: nil)
            #expect(adapter.core.stats.owedRefused == 1)
            #endif
            #expect(mailbox.creditCountsForTesting.creditedQueued == before + 1)
            #expect(f.adapter.outputGate.failure?.kind == .keeperReentry)
            #expect(writer.backlog.elements == 0)
        }
        _ = await f.keeper.syncTurnNow(attachment: f.keeper.attachmentForTesting, reason: .syncNow)
        held.open()
        #expect(f.adapter.outputGate.failure?.kind == .keeperReentry)
        #expect(await f.keeper.waitForFailureForTesting())
        #expect(f.keeper.failure?.kind == .keeperReentry)
        await f.keeper.forceShutdown()
    }
}

extension SupersedeCloseOrderTests {
    @Test("A takeover started during the lag worker's keeper sync retires the old session with 4017")
    func takeoverDuringLagSync() async throws {
        let f = await SupersedeFixture()
        let old = HeldSendConnection()
        try await f.join(a, ca, old)
        let handle = Mutex<KeeperJoinHandle?>(nil)
        let requests = await f.keeper.requestedSyncTurnsForTesting[.lagTimer, default: 0]
        await AdapterTestPort.onNextSync(on: f.adapter) { adapter in
            // The worker is on the adapter's executor, outside the adapter core's driver.
            #expect(!adapter.core.isInSegment)
            let join = f.keeper.makeJoin(
                session: PlayerSession(playerID: f.player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                clientID: ca2, sessionID: a2, services: LandServices(), admitThroughTransport: false
            )
            handle.withLock { $0 = join }
            #expect(adapter.supersededSessionCount == 0)
        }
        await f.adapter.beginBackgroundSyncForTesting(lagEpoch: f.adapter.syncLagTimerEpochForTesting)
        await f.adapter.waitForBackgroundSyncsForTesting()
        #expect(await f.keeper.requestedSyncTurnsForTesting[.lagTimer, default: 0] == requests + 1)
        let join = try #require(handle.withLock { $0 })
        _ = try await join.outcome()
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.adapter.supersededSessionCount == 1)
        #expect(await f.adapter.supersedeEntryRefusedAfterTake == 0)
        #expect(!f.adapter.outputGate.isClosed)
        #expect(f.keeper.failure == nil)
        try #require(await old.closedSignal.waitForArrivals(1))
        #expect(await old.closes == [4017])
        await f.keeper.forceShutdown()
    }
}

extension OwedMappingTests {
    @Test("A direct start on a non-WebSocket transport queues a nil-generation mapping")
    func directLedgerlessStart() async throws {
        let definition = Land("direct-ledgerless", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let h = try await AdapterTestHarness(definition, initialState: RegisterSessionTestState(), transport: transport)
        let result = try #require(try await h.join("p", session: "s"))
        await h.adapter.waitForOutboundIdleForTesting()
        let mappings = await transport.mappings
        try #require(mappings.count == 1)
        #expect(mappings[0].0 == result.sessionID)
        #expect(mappings[0].1 == result.playerID)
        #expect(mappings[0].2 == nil)
        try await h.land.finish()
    }

    @Test("A ledgerless transport observes the nil-generation mapping only at FIFO consumption")
    func ledgerlessMapping() async throws {
        let definition = Land("ledgerless", using: RegisterSessionTestState.self) { Rules {} }
        let transport = OrderedCloseRecordingTransport()
        let h = try await AdapterTestHarness(definition, initialState: RegisterSessionTestState(), transport: transport)
        let writer = await h.adapter.outboundWriter
        let session = SessionID("ledgerless"), player = PlayerID("player")
        #expect(transport.isLiveConnection(session, generation: 1) == nil)
        let held = TestGate()
        defer { held.open() }
        AdapterTestPort.holdWriter(writer) { await held.arrive() }
        try #require(await held.waitForArrivals(1))
        try #require(await AdapterTestPort.decideMapping(on: h.adapter, session: session, player: player, generation: nil))
        #expect(writer.backlog.elements == 1)
        #expect(await transport.mappings.isEmpty)
        held.open()
        await writer.waitForIdle()
        let records = await transport.mappings
        try #require(records.count == 1)
        #expect(records[0].0 == session)
        #expect(records[0].1 == player)
        #expect(records[0].2 == nil)
        #expect(await writer.finish(timeout: .seconds(10)))
        #expect(writer.enqueueMapping(session, for: player, generation: nil) == .droppedAfterFinish)
        #expect(await transport.mappings.count == 1)
        await h.keeper.forceShutdown()
    }
}

// MARK: - #546 B3-1c PR 1 commit 5: the outbound split (spec §1, DI-3; rows O1, O3–O6)

#if DEBUG
private extension TransportAdapter {
    /// A final frame from host code (class (1): no adapter entry encloses it), with the entries
    /// (mailbox takes) it made.
    func finalFrameCountingEntries(_ data: Data, to session: SessionID, generation: UInt64?) -> UInt64 {
        let before = core.entryTakesForTesting
        sendFinalFrameAndClose(data, kind: .text, to: session, generation: generation)
        return core.entryTakesForTesting - before
    }

    /// A frame to `session` whose writer element is dropped, from host code (class (1)), with
    /// the entries it made.
    func droppedFrameCountingEntries(_ session: SessionID, refusedNested: Bool = false) -> UInt64 {
        writersDroppedRefusedForTesting = refusedNested
        defer { writersDroppedRefusedForTesting = false }
        let before = core.entryTakesForTesting
        dropNextWriterElementForTesting()
        enqueueOutbound(Data("dropped".utf8), to: session, kind: .text)
        return core.entryTakesForTesting - before
    }

    func endedForTesting(_ session: SessionID) -> Bool { isEnded(session) }
}

@Suite("The outbound helpers' model parts (#546 B3-1c PR 1 commit 5, rows O1, O3–O6)", .timeLimit(.minutes(2)))
struct OutboundSplitTests {
    let a = SessionID("a"), ca = ClientID("ca")
    let last = Data("a's last frame".utf8)

    private func closes(_ connection: HeldSendConnection) async -> [HeldSendConnection.Event] {
        await connection.events.filter { if case .closed = $0 { return true } else { return false } }
    }

    @Test("O1: a final frame from host code is one answered entry; the frame, then its close")
    func finalFrameIsOneEntry() async throws {
        let f = await SupersedeFixture()
        let connection = HeldSendConnection()
        let generation = try await f.join(a, ca, connection)
        let entries = await f.adapter.finalFrameCountingEntries(last, to: a, generation: generation)
        #expect(entries == 1, "the final frame made \(entries) entries")
        #expect(await f.adapter.endedForTesting(a))
        #expect(await withinHangBound { await connection.closedSignal.waitForArrivals(1) }, "no close")
        let events = await connection.events
        #expect(events.suffix(2) == [.sent(last), .closed(1000)], "\(events)")
        await f.keeper.forceShutdown()
    }

    @Test("O1: an older connection's final frame is refused in the step: no frame, no close, the session not ended")
    func olderConnectionsFinalFrameIsRefused() async throws {
        let f = await SupersedeFixture()
        let connection = HeldSendConnection()
        let generation = try await f.join(a, ca, connection)
        let entries = await f.adapter.finalFrameCountingEntries(last, to: a, generation: generation &+ 1)
        #expect(entries == 1)
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await !f.adapter.endedForTesting(a), "an older connection's close ended the current one")
        #expect(await !connection.events.contains(.sent(last)))
        #expect(await closes(connection).isEmpty)
        await f.keeper.forceShutdown()
    }

    @Test("O5: a writer drop from host code (class (1)) is one answered entry: the session ended and closed once")
    func dropFromHostCodeIsOneEntry() async throws {
        let f = await SupersedeFixture()
        let connection = HeldSendConnection()
        _ = try await f.join(a, ca, connection)
        let entries = await f.adapter.droppedFrameCountingEntries(a)
        #expect(entries == 1, "the drop made \(entries) entries")
        #expect(await f.adapter.endedForTesting(a))
        #expect(await f.adapter.writersDroppedDeferred == 0)
        #expect(await withinHangBound { await connection.closedSignal.waitForArrivals(1) }, "no close")
        await f.adapter.waitForDetachedClosesForTesting()
        #expect(await closes(connection).count == 1)
        await f.keeper.forceShutdown()
    }

    @Test("O4: a writer drop in the adapter's flush steps in its segment: no entry of its own, the session ended and closed once")
    func dropInTheFlushJoinsTheSegment() async throws {
        let f = await SupersedeFixture()
        let connection = HeldSendConnection()
        _ = try await f.join(a, ca, connection)
        let session = a
        let ran = TestGate()
        let entries = Mutex<UInt64?>(nil)
        await f.adapter.runInCoreSegmentForTesting { adapter in
            // Entries are counted by their mailbox takes: an in-segment query is a step (it moves
            // the ordinal) but no entry.
            let before = adapter.core.entryTakesForTesting
            adapter.dropNextWriterElementForTesting()
            adapter.enqueueOutbound(Data("dropped".utf8), to: session, kind: .text)
            entries.withLock { $0 = adapter.core.entryTakesForTesting - before }
            Task { await ran.arrive() }
        }
        #expect(await ran.waitForArrivals(1), "control: the flush never ran the body")
        #expect(entries.withLock { $0 } == 0, "the drop in the flush made an entry of its own")
        #expect(await f.adapter.endedForTesting(a))
        #expect(await f.adapter.writersDroppedDeferred == 0)
        #expect(await withinHangBound { await connection.closedSignal.waitForArrivals(1) }, "no close")
        await f.adapter.waitForDetachedClosesForTesting()
        #expect(await closes(connection).count == 1)
        await f.keeper.forceShutdown()
    }

    @Test("O6: a refused nested entry still marks the session, through a task's answered entry, and closes it once")
    func refusedNestedEntryFallsBackToATask() async throws {
        let f = await SupersedeFixture()
        let connection = HeldSendConnection()
        _ = try await f.join(a, ca, connection)
        _ = await f.adapter.droppedFrameCountingEntries(a, refusedNested: true)
        #expect(await f.adapter.writersDroppedDeferred == 1, "control: the refusal wasn't simulated")
        // The task's entry first, then its marks, then the close (#1711 r1).
        // Read at the task's end, not at a wait for its run: a task that skips the answered
        // entry (mutant kit entry 5) fails here by assertion, not at the hang bound (#1105).
        #expect(await withinHangBound { await f.adapter.waitForDeferredWriterDropsForTesting() }, "the deferred drop's task never ended")
        try #require(await f.adapter.writersDroppedLaterRuns == 1, "the deferred drop's task never ran its answered entry")
        #expect(await f.adapter.endedForTesting(a), "the deferred drop left the session unmarked")
        #expect(await withinHangBound { await connection.closedSignal.waitForArrivals(1) }, "the deferred drop never closed the session")
        await f.adapter.waitForDetachedClosesForTesting()
        #expect(await closes(connection).count == 1)
        await f.keeper.forceShutdown()
    }

    /// O3: every caller of the outbound helpers' model parts, with its class (spec §1's table).
    /// A command (class (3), `runOwed`) never calls them: 0a's C5 trap would stop one at its
    /// query; this row keeps the list honest.
    @Test("O3: the outbound helpers' callers are the census's, and no command calls them")
    func outboundCensus() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources/SwiftStateTreeTransport")
        var callers: [String: Set<String>] = [:]
        var runOwedBody = ""
        let files = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }.sorted()
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            var function = ""
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                if let range = line.range(of: #"\bfunc\s+\w+"#, options: .regularExpression) {
                    function = String(line[range].split(separator: " ").last ?? "")
                }
                if function == "runOwed" { runOwedBody += line + "\n" }
                for helper in ["sendFinalFrameAndClose", "enqueueFrames", "writeElement"]
                where line.contains("\(helper)(") && !line.contains("func \(helper)(") {
                    callers[helper, default: []].insert("\(file):\(function)")
                }
            }
        }
        // Class (1) (host code, an answered entry) and class (2) (the flush, an in-segment
        // query; the keeper's sync phase, a nested entry).
        #expect(callers["sendFinalFrameAndClose"] == [
            "LandRouter.swift:answerJoinBudgetTimeout", "LandRouter.swift:answerSupersededJoin", "LandRouter.swift:answerFlipFailure",
            "TransportAdapter.swift:answerJoinBudget", "TransportAdapter.swift:queueBehindDrain",
        ], "a new caller of sendFinalFrameAndClose: class it in spec §1's table")
        #expect(callers["enqueueFrames"] == [
            "TransportAdapter+Outbound.swift:enqueueOutbound", "TransportAdapter.swift:commitSyncPhaseAfterCheck",
        ], "a new caller of enqueueFrames: class it in spec §1's table")
        #expect(callers["writeElement"] == ["TransportAdapter+Outbound.swift:enqueueFrames"])
        #expect(!runOwedBody.isEmpty, "control: runOwed not found")
        for helper in ["sendFinalFrameAndClose(", "enqueueOutbound(", "enqueueFrames(", "writeElement(", "writersDropped("] {
            #expect(!runOwedBody.contains(helper), "a command calls \(helper)")
        }
    }
}
#endif
