// Tests/SwiftStateTreeTransportTests/TransportStopClosesOnTheirWayTests.swift
//
// #1788: `closeSession` takes the session's queue out, then awaits the delegate's disconnect
// work, and closes the connection after it. A transport stop that ran in that await didn't find
// the session any more and returned with that connection still open: a host's shutdown returned
// before a cut session's 1001. The stop now makes those closes, each with the close already
// decided for it (the first close decided for a connection is the one it gets), and delivers no
// second disconnect for them. Ordered by holds in the delegate and the connection, not by time.

import Foundation
import Testing
@testable import SwiftStateTreeTransport
import SwiftStateTree
import SwiftStateTreeTestSupport

/// Records each disconnect; holds the ones a gate was queued for, per session, in order.
private actor HeldDisconnects: TransportDelegate {
    private(set) var disconnects: [String] = []
    private var gates: [String: [TestGate]] = [:]
    /// Each disconnect, in one list with the events of the connections that share it.
    let order: EventLog?

    init(order: EventLog? = nil) { self.order = order }

    func hold(_ session: String, at gate: TestGate) { gates[session, default: []].append(gate) }
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {}
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async {
        disconnects.append(sessionID.rawValue)
        order?.append("disconnect \(sessionID.rawValue)")
        guard var queued = gates[sessionID.rawValue], !queued.isEmpty else { return }
        let gate = queued.removeFirst()
        gates[sessionID.rawValue] = queued
        await gate.arrive()
    }
    func onMessage(_ message: Data, from sessionID: SessionID) async {}
}

/// Records its closes and sends; its first close, or its sends, can be held at a gate.
private actor HeldConnection: WebSocketConnection {
    private(set) var closes: [UInt16] = []
    private var closeGate: TestGate?
    private var sendGate: TestGate?
    /// Where its held close's end is written, after the hold opens.
    private let order: EventLog?
    private let name: String

    init(_ name: String = "", order: EventLog? = nil) { self.name = name; self.order = order }

    func holdFirstClose(at gate: TestGate) { closeGate = gate }
    func holdSends(at gate: TestGate) { sendGate = gate }
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        if let gate = sendGate { await gate.arrive() }
    }
    func close() async throws { await record(1000) }
    func close(with close: SessionClose) async throws { await record(close.code) }
    private func record(_ code: UInt16) async {
        closes.append(code)
        if let gate = closeGate {
            closeGate = nil
            await gate.arrive()
            order?.append("\(name) close ended")
        }
    }
}

@Suite("The transport's stop makes the closes already on their way, with their own code (#1788)", .timeLimit(.minutes(2)))
struct TransportStopClosesOnTheirWayTests {
    private func connect(_ transport: WebSocketTransport, _ session: String, _ connection: any WebSocketConnection) async {
        #expect(await transport.handleConnection(sessionID: SessionID(session), connection: connection, authInfo: nil) == .accepted)
    }

    /// Mutants: the stop leaves the map alone (s1 has no close at the stop's return); the stop
    /// closes the map's connections with its own close (1001); the stop delivers their
    /// disconnects too (s1 disconnected twice).
    @Test("a 4017 on its way when the stop runs is made by the stop, with 4017, once; and its disconnect is delivered once")
    func stopMakesASupersedeOnItsWay() async throws {
        let transport = WebSocketTransport()
        let delegate = HeldDisconnects()
        await transport.setDelegate(delegate)
        let c1 = RecordingConnection(), c2 = RecordingConnection()
        await connect(transport, "s1", c1)
        await connect(transport, "s2", c2)
        let held = TestGate()
        defer { held.open() }
        await delegate.hold("s1", at: held)
        let supersede = Task { await transport.closeSession(SessionID("s1"), with: .superseded) }
        #expect(await held.waitForArrivals(1), "s1's disconnect is held, its 4017 decided and not made")

        await transport.stop(closingWith: .goingAway)
        #expect(await c1.closes == [SessionClose.Code.superseded], "at the stop's return: the decided close, made")
        #expect(await c2.closes == [1001])

        held.open()
        await supersede.value
        #expect(await c1.closes == [SessionClose.Code.superseded], "the original close made no second one")
        #expect(await c2.closes == [1001])
        #expect(await delegate.disconnects.sorted() == ["s1", "s2"], "each session's disconnect once")
    }

    /// Mutant: the map is keyed by the session ID alone. The older close's end then removes the
    /// newer connection's entry, and the stop leaves the newer connection unclosed.
    @Test("an older close's end leaves a newer connection's close on its way under the same ID")
    func olderCloseEndKeepsANewerEntry() async throws {
        let transport = WebSocketTransport()
        let delegate = HeldDisconnects()
        await transport.setDelegate(delegate)
        let old = HeldConnection(), new = RecordingConnection()
        await connect(transport, "s1", old)
        let oldClose = TestGate(), newDisconnect = TestGate()
        defer { oldClose.open(); newDisconnect.open() }
        await old.holdFirstClose(at: oldClose)
        let first = Task { await transport.closeSession(SessionID("s1"), with: .normal) }
        #expect(await oldClose.waitForArrivals(1), "the old connection's close is being made")
        // The server's own callback for the old connection frees the ID; a new connection takes
        // it and has its own close decided, held in its disconnect.
        await transport.handleDisconnection(sessionID: SessionID("s1"))
        await connect(transport, "s1", new)
        await delegate.hold("s1", at: newDisconnect)
        let second = Task { await transport.closeSession(SessionID("s1"), with: .superseded) }
        #expect(await newDisconnect.waitForArrivals(1), "the new connection's 4017 is on its way")
        oldClose.open()
        await first.value

        await transport.stop(closingWith: .goingAway)
        #expect(await new.closes == [SessionClose.Code.superseded], "the newer close, made by the stop")
        #expect(await old.closes == [1000])
        newDisconnect.open()
        await second.value
        #expect(await new.closes == [SessionClose.Code.superseded])
    }

    /// A close that `closeSession` is making when the stop runs: the stop waits until it is made,
    /// so its own disconnects come after it, and makes no second one. Mutants: the stop doesn't
    /// wait for it (s2's disconnect comes while s1's close is still held); the stop closes it
    /// again (s1 gets two closes).
    @Test("a close being made when the stop runs is waited for, and made once")
    func stopWaitsForACloseBeingMade() async throws {
        let order = EventLog()
        let transport = WebSocketTransport()
        let delegate = HeldDisconnects(order: order)
        await transport.setDelegate(delegate)
        let c1 = HeldConnection("s1", order: order), c2 = RecordingConnection()
        await connect(transport, "s1", c1)
        await connect(transport, "s2", c2)
        let held = TestGate()
        defer { held.open() }
        await c1.holdFirstClose(at: held)
        let supersede = Task { await transport.closeSession(SessionID("s1"), with: .superseded) }
        #expect(await held.waitForArrivals(1), "s1's 4017 is being made, held in the connection")

        let stop = Task { await transport.stop(closingWith: .goingAway) }
        #expect(await c2.waitUntilClosed(), "the stop made its own closes")
        // A call on the transport, queued behind the stop's step after its last own close: by
        // then a stop that doesn't wait has delivered s2's disconnect, before s1's close ends.
        _ = await transport.serverCloseConfirmDeadline(for: .goingAway)
        held.open()
        await stop.value
        await supersede.value
        #expect(await c1.closes == [SessionClose.Code.superseded], "one close, the decided one")
        #expect(await c2.closes == [1001])
        let events = order.events
        let ended = events.firstIndex(of: "s1 close ended"), disconnected = events.firstIndex(of: "disconnect s2")
        #expect(ended != nil && disconnected != nil && ended! < disconnected!, "the stop's disconnects came before the close it waits for: \(events)")
    }

    /// Neighbour: a close decided for a queue's marker (a 4017 behind frames still being sent)
    /// waits in the queue, and the stop closes that queue. Mutant: the stop uses its own close.
    @Test("a 4017 waiting behind its queued frames when the stop runs is made with 4017")
    func stopKeepsAMarkersClose() async throws {
        let transport = WebSocketTransport()
        await transport.setDelegate(HeldDisconnects())
        let connection = HeldConnection()
        await connect(transport, "s1", connection)
        let sends = TestGate()
        defer { sends.open() }
        await connection.holdSends(at: sends)
        await transport.send(Data([1]), to: .session(SessionID("s1")))
        #expect(await sends.waitForArrivals(1), "the drain is held in its send")
        await transport.closeSessionAfterQueuedFrames(SessionID("s1"), timeout: testHangBound, close: .superseded)

        await transport.stop(closingWith: .goingAway)
        #expect(await connection.closes == [SessionClose.Code.superseded])
    }
}
