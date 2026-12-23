// Tests/SwiftStateTreeTransportTests/JoinPendingInboundTests.swift
//
// Frames a client sends while its in-turn join waits for the flip (#69, join PR 4c): the router
// returns after the admission (`.joinPending`), the adapter defers the frames, and a drain
// applies them after OnJoin, in order, within a bound. Interleavings are forced with the sync
// plan fault (no flip until a test clears it) and hold points, never timing.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct PendingInboundState: StateNodeProtocol {
    @Sync(.broadcast)
    var log: [String] = []
}

@Payload
struct PendingOrderEvent: ClientEventPayload {
    let tag: String
}

@Payload
struct PendingTagAction: ActionPayload {
    typealias Response = PendingTagResponse
    let tag: String
}

@Payload
struct PendingTagResponse: ResponsePayload {
    let count: Int
}

/// Sent by OnJoin to the joiner (a held targeted event).
@Payload
struct PendingJoinEvent: ServerEventPayload {
    let note: String
}

/// Sent by `PendingTagAction` to its sender.
@Payload
struct PendingActionEvent: ServerEventPayload {
    let tag: String
}

/// An action whose resolver waits at `pendingResolverGate`, if one is set: a drained action
/// suspended inside its dispatch.
@Payload
struct PendingGatedAction: ActionPayload {
    typealias Response = PendingTagResponse
    let tag: String
}

@PlainData
struct PendingGateOutput: ResolverOutput {}

/// The gate `PendingGateResolver` waits at (one test sets it; the suite's tests don't share it).
private final class PendingResolverGate: @unchecked Sendable {
    private let lock = NSLock()
    private var gate: TestGate?

    var current: TestGate? {
        get { lock.lock(); defer { lock.unlock() }; return gate }
        set { lock.lock(); gate = newValue; lock.unlock() }
    }
}

private let pendingResolverGate = PendingResolverGate()

@PlainData
struct PendingGateResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = PendingGateOutput

    func resolve(_ deps: NoServices) async throws -> PendingGateOutput {
        await pendingResolverGate.current?.arrive()
        return PendingGateOutput()
    }
}

/// Records each frame sent and the close, in one ordered log.
private actor PendingConnection: WebSocketConnection {
    enum Entry: Equatable {
        case frame(Data)
        case close
    }

    private(set) var entries: [Entry] = []
    /// While set, `send` waits on it (a client that stopped reading).
    var stall: TestGate?

    func setStall(_ gate: TestGate?) { stall = gate }

    private var frameWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    private struct EntryWaiter {
        let id: Int
        let predicate: @Sendable (isolated PendingConnection) -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var entryWaiters: [EntryWaiter] = []
    private var nextEntryWaiterID = 0

    private func resumeEntryWaiters() {
        let ready = entryWaiters.filter { $0.predicate(self) }
        entryWaiters.removeAll { waiter in ready.contains { $0.id == waiter.id } }
        for waiter in ready { waiter.continuation.resume(returning: true) }
    }

    /// Returns once `predicate` holds for what the connection recorded (frames, the close): true
    /// when it does, false when it never did within `testHangBound`. Resumed by the send or close
    /// that makes it hold, not by polling.
    func wait(until predicate: @escaping @Sendable (isolated PendingConnection) -> Bool) async -> Bool {
        if predicate(self) { return true }
        let id = nextEntryWaiterID
        nextEntryWaiterID += 1
        // The hang guard: cancelled once the wait resolves, so a successful wait leaves no sleeper.
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: testHangBound)) != nil else { return }
            await self?.expireEntryWaiter(id)
        }
        let result = await withCheckedContinuation { continuation in
            entryWaiters.append(EntryWaiter(id: id, predicate: predicate, continuation: continuation))
        }
        timer.cancel()
        return result
    }

    private func expireEntryWaiter(_ id: Int) {
        guard let index = entryWaiters.firstIndex(where: { $0.id == id }) else { return }
        entryWaiters.remove(at: index).continuation.resume(returning: false)
    }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        if let stall { await stall.arrive() }
        entries.append(.frame(data))
        let count = frames.count
        let ready = frameWaiters.filter { $0.count <= count }
        frameWaiters.removeAll { $0.count <= count }
        for waiter in ready { waiter.continuation.resume() }
        resumeEntryWaiters()
    }

    /// Returns once `count` frames have been sent to this connection. The transport queues a
    /// frame and returns; the session's drain task sends it later.
    func waitForFrames(_ count: Int) async {
        if frames.count >= count { return }
        await withCheckedContinuation { frameWaiters.append((count, $0)) }
    }

    /// Whether a sent frame carries `requestID` (quoted, as both codecs' map forms write it).
    func hasAnswer(to requestID: String) -> Bool {
        let needle = Data("\"\(requestID)\"".utf8)
        return frames.contains { $0.range(of: needle) != nil }
    }

    /// Returns once a frame carrying `requestID` has been sent. Other frames (a sync, a join's
    /// events) can come first, so it waits frame by frame, not for a count.
    func waitForAnswer(to requestID: String) async {
        while !hasAnswer(to: requestID) {
            await waitForFrames(frames.count + 1)
        }
    }

    func close() async throws {
        entries.append(.close)
        resumeEntryWaiters()
    }

    var closed: Bool { entries.contains(.close) }

    var frames: [Data] {
        entries.compactMap { if case .frame(let data) = $0 { return data } else { return nil } }
    }

    /// The decoded messages, JSON frames only.
    var messages: [TransportMessage] {
        frames.compactMap { try? JSONDecoder().decode(TransportMessage.self, from: $0) }
    }

    var errorCodes: [String] {
        messages.compactMap { if case .error(let payload) = $0.payload { return payload.code } else { return nil } }
    }
}

/// Thrown when a bounded wait passes `testHangBound`.
private struct PendingWaitTimedOut: Error, CustomStringConvertible {
    let description: String
}

/// `work`, or a thrown failure naming `what` once `testHangBound` passes. A suite's time limit
/// can't end an await on a Task that never returns, so a regression would hang the job instead
/// of failing the test.
private func bounded(_ what: String, _ work: @escaping @Sendable () async -> Void) async throws {
    if case .timedOut = await raceDeadline(testHangBound, work) {
        throw PendingWaitTimedOut(description: "\(what) didn't finish within \(testHangBound)")
    }
}

#if DEBUG
/// What a body run in the adapter's core segment saw (row m4).
private final class SegmentNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var ran = false
    private var queuedInSegment: Int?

    func set(ran: Bool, queuedInSegment: Int?) {
        lock.lock(); defer { lock.unlock() }
        self.ran = ran
        self.queuedInSegment = queuedInSegment
    }

    var read: (ran: Bool, queuedInSegment: Int?) {
        lock.lock(); defer { lock.unlock() }
        return (ran, queuedInSegment)
    }
}
#endif

/// A router, its transport and one land, with a session connected.
private struct PendingHarness {
    let transport: WebSocketTransport
    let router: LandRouter<PendingInboundState>
    let container: LandContainer<PendingInboundState>
    let session = SessionID("s-pending")
    let connection = PendingConnection()

    var adapter: TransportAdapter { container.transportAdapter }

    let encoding: TransportEncodingConfig

    static func make(encoding: TransportEncodingConfig = .json) async throws -> PendingHarness {
        let definition = Land("pending-inbound", using: PendingInboundState.self) {
            ClientEvents { Register(PendingOrderEvent.self) }
            ServerEvents {
                Register(PendingJoinEvent.self)
                Register(PendingActionEvent.self)
            }
            Rules {
                HandleEvent(PendingOrderEvent.self) { state, event, _ in
                    state.log.append(event.tag)
                }
                OnJoin { state, ctx in
                    state.log.append("joined")
                    ctx.emitEvent(PendingJoinEvent(note: "onJoin"), to: .session(ctx.sessionID))
                }
                HandleAction(PendingTagAction.self) { state, action, ctx in
                    state.log.append(action.tag)
                    ctx.emitEvent(PendingActionEvent(tag: action.tag), to: .session(ctx.sessionID))
                    return PendingTagResponse(count: state.log.count)
                }
                HandleAction(PendingGatedAction.self).prepare { _, _, _ in PendingGateResolver() } apply: { state, action, _, _ in
                    state.log.append(action.tag)
                    return PendingTagResponse(count: state.log.count)
                }
            }
        }
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, _ in definition },
            initialStateFactory: { _, _ in PendingInboundState() }
        )
        let manager = LandManager<PendingInboundState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in PendingInboundState() },
            transport: transport,
            transportEncoding: encoding
        )
        let router = LandRouter<PendingInboundState>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: encoding
        )
        await transport.setDelegate(router)
        let landID = LandID(landType: "pending-inbound", instanceId: "one")
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: PendingInboundState(), metadata: [:])
        let harness = PendingHarness(transport: transport, router: router, container: container, encoding: encoding)
        await transport.handleConnection(sessionID: harness.session, connection: harness.connection, authInfo: nil)
        return harness
    }

    /// Sends the join with the flip blocked; returns once the router has returned (pending).
    func joinPending() async throws {
        await adapter.setJoinFlipHeldForTesting(true)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-1", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p1", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await transport.handleIncomingMessage(sessionID: session, data: join)
        #expect(await router.isJoinPending(session), "the router returned after the admission")
        // OnJoin is a keeper turn: once the keeper has no work in flight it has run.
        await container.keeper.waitForInFlightWorkForTesting()
        #expect(await log == ["joined"], "OnJoin ran")
    }

    func send(_ tag: String) async throws {
        await transport.handleIncomingMessage(sessionID: session, data: try actionFrame(tag))
    }

    /// A `PendingTagAction` frame (or, gated, a `PendingGatedAction` one).
    func actionFrame(_ tag: String, gated: Bool = false) throws -> Data {
        let envelope = gated
            ? ActionEnvelope(typeIdentifier: String(describing: PendingGatedAction.self), payload: AnyCodable(PendingGatedAction(tag: tag)))
            : ActionEnvelope(typeIdentifier: String(describing: PendingTagAction.self), payload: AnyCodable(PendingTagAction(tag: tag)))
        // The codec's map form: MessagePack frames on a MessagePack land, JSON on a JSON one.
        return try encoding.makeCodec().encode(TransportMessage.action(requestID: "a-\(tag)", action: envelope))
    }

    func sendGated(_ tag: String) async throws {
        await transport.handleIncomingMessage(sessionID: session, data: try actionFrame(tag, gated: true))
    }

    /// Counts the router's finished failure handling of a pending join: an arrival at
    /// `.flipFailureHandled` comes after the adapter's `onDisconnect` returned, so the keeper's
    /// `leave` has been submitted and completed by then. Open, so arrivals only count.
    func installFlipFailureGate() async -> TestGate {
        let gate = TestGate()
        gate.open()
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.flipFailureHandled) { await gate.arrive() }.hook)
        return gate
    }

    /// Lets the flip happen.
    func flip() async {
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.syncNow()
    }

    var log: [String] {
        get async { await container.keeper.currentState().log }
    }
}

@Suite(
    "Frames of a session whose join waits for its flip (#69)", .joinBudgetOff,
    .timeLimit(.minutes(2)),
    .resolverDeadlinesOff
)
struct JoinPendingInboundTests {
    @Test("M2-1 and M2-6: intake orders a drained action, queued event and direct action, with sync before ACK")
    func intakeAcrossDrain() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        try await h.send("held-action")
        let gate = TestGate()
        defer { gate.open() }
        await h.container.keeper.installHolds(HoldRegistry.at(.actionSubmitted) { await gate.arrive() })
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        let event = AnyClientEvent(PendingOrderEvent(tag: "during"))
        let data = try h.encoding.makeCodec().encode(TransportMessage.event(event: .fromClient(event: event)))
        await h.transport.handleIncomingMessage(sessionID: h.session, data: data)
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 1)
        #expect(await h.log == ["joined", "held-action"])
        await h.adapter.syncNow()
        gate.open()
        try await bounded("drain after intake") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        try await h.send("direct")
        #expect(await h.connection.wait { $0.messages.filter { $0.kind == .actionResponse }.count == 2 })
        #expect(await h.log == ["joined", "held-action", "during", "direct"])
        let frames = await h.connection.frames
        let sync = try #require(frames.firstIndex {
            String(decoding: $0, as: UTF8.self).contains("held-action") &&
                (try? JSONDecoder().decode(TransportMessage.self, from: $0)) == nil
        })
        let ack = try #require(frames.firstIndex {
            (try? JSONDecoder().decode(TransportMessage.self, from: $0))?.kind == .actionResponse
        })
        #expect(sync < ack)
    }

    @Test("Frames sent during the join are applied after OnJoin, in order, after the JoinResponse")
    func framesDuringJoinApplyAfterOnJoin() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b", "c"] { try await h.send(tag) }
        #expect(await h.adapter.inboundDeferredForJoiningSessions == 3)
        #expect(await h.log == ["joined"], "nothing is applied before the flip")

        await h.flip()
        // An action's response reaches the connection after it applied: the third answer means
        // the log is complete.
        #expect(await h.connection.wait { $0.messages.filter { $0.kind == .actionResponse }.count == 3 }, "the three actions are answered")
        #expect(await h.log == ["joined", "a", "b", "c"])
        // The flip wait's task ends after its last write to the attempt (a `defer`).
        await h.router.waitForNoPendingFlipForTesting()
        #expect(await !h.router.isJoinPending(h.session))
        // The entry goes in the step after the last dispatch returns, which can follow the
        // state change the log shows. The drain removes it before its task ends, so the task's
        // end orders the read.
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil, "the drain entry is gone once empty")
        // The full order on the wire: JoinResponse, then the firstSync, then the action responses.
        let frames = await h.connection.frames
        func firstIndex(_ match: (Data) -> Bool) -> Int? { frames.firstIndex(where: match) }
        let joinIndex = firstIndex { (try? JSONDecoder().decode(TransportMessage.self, from: $0))?.kind == .joinResponse }
        let firstSyncIndex = firstIndex { String(decoding: $0, as: UTF8.self).contains("firstSync") }
        let actionIndex = firstIndex { (try? JSONDecoder().decode(TransportMessage.self, from: $0))?.kind == .actionResponse }
        // OnJoin's targeted event (held until the firstSync), then the deferred actions' events.
        let joinEventIndex = firstIndex { String(decoding: $0, as: UTF8.self).contains(#""type":"PendingJoin""#) }
        let actionEventIndex = firstIndex { String(decoding: $0, as: UTF8.self).contains(#""type":"PendingAction""#) }
        #expect(joinIndex != nil && firstSyncIndex != nil && actionIndex != nil && joinEventIndex != nil && actionEventIndex != nil)
        if let joinIndex, let firstSyncIndex, let actionIndex, let joinEventIndex, let actionEventIndex {
            #expect(joinIndex < firstSyncIndex, "the JoinResponse precedes the firstSync")
            #expect(firstSyncIndex < joinEventIndex, "OnJoin's event follows the firstSync")
            #expect(joinEventIndex < actionEventIndex, "OnJoin's event precedes the deferred actions' events")
            #expect(firstSyncIndex < actionIndex, "the firstSync precedes every action response")
        }
    }

    @Test("MessagePack: frames sent during the join are applied after OnJoin, in order")
    func framesDuringJoinMessagePack() async throws {
        let h = try await PendingHarness.make(encoding: .messagepack)
        try await h.joinPending()
        for tag in ["a", "b", "c"] { try await h.send(tag) }
        #expect(await h.adapter.inboundDeferredForJoiningSessions == 3)
        #expect(await h.log == ["joined"])
        await h.flip()
        // An action's response reaches the connection after it applied, and it is the only frame
        // that orders the log: the PendingAction events and a sync frame can make any frame count
        // before the third response. Wait on the decoded action responses (the JSON JoinResponse
        // fails the MessagePack decode and drops out), then read the log.
        let codec = h.encoding.makeCodec()
        #expect(
            await h.connection.wait { connection in
                connection.frames.compactMap { try? codec.decode(TransportMessage.self, from: $0) }
                    .filter { $0.kind == .actionResponse }.count == 3
            },
            "the three actions are answered"
        )
        #expect(await h.log == ["joined", "a", "b", "c"])
        let frames = await h.connection.frames
        #expect(frames.count >= 6)
        #expect(frames.first.map { $0.first == UInt8(ascii: "{") } == true, "the JoinResponse is JSON")
        #expect(frames.dropFirst().allSatisfy { $0.first != UInt8(ascii: "{") }, "later frames are MessagePack")
    }

    @Test("A frame right after the JoinResponse, while the router is still pending, is decoded with the negotiated MessagePack and applied at once")
    func frameAfterJoinResponseWhilePending() async throws {
        let h = try await PendingHarness.make(encoding: .messagepack)
        try await h.joinPending()
        let gate = TestGate()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.flipWaitResumed) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        #expect(await h.connection.wait { $0.messages.contains { $0.kind == .joinResponse } }, "the join is answered")
        #expect(await h.router.isJoinPending(h.session))
        // Flipped, nothing deferred: the adapter dispatches it inline although the router hasn't
        // marked the session joined yet.
        try await h.send("x")
        #expect(await h.log == ["joined", "x"])
        gate.open()
        // The flip wait's task ends after its last write to the attempt (a `defer`).
        await h.router.waitForNoPendingFlipForTesting()
        #expect(await !h.router.isJoinPending(h.session))
    }

    @Test("A frame that arrives while the drain holds its last frame popped queues behind it and is applied last (#1312 M1, row m1-end)")
    func frameWhileTheLastPoppedFrameWaits() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        let gate = TestGate()
        defer { gate.open() }
        // Arrival 2 is "b", the last frame: the queue is empty, and the drain still runs.
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 2) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1), "the drain never popped its last frame")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 0, "the queue's entry stays while its drain runs")
        try await h.send("late")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 1, "the frame wasn't queued behind the drain's popped frame")
        gate.open()
        #expect(await h.connection.wait { $0.messages.filter { $0.kind == .actionResponse }.count == 3 }, "the three actions are answered")
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.log == ["joined", "a", "b", "late"])
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil, "the entry goes with the drain's end")
    }

    @Test("A drain held before its dispatch doesn't hold another session's join (#1312 M1, the lanes row)")
    func drainHoldsNoMembershipLane() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        try await h.send("a")
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        let s2 = SessionID("s-other")
        _ = await h.transport.handleConnection(sessionID: s2, connection: PendingConnection())
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-2", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p2", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        let joined = await withinHangBound {
            await h.transport.handleIncomingMessage(sessionID: s2, data: join)
        }
        #expect(joined, "another session's join waited for the held drain")
        #expect(await h.adapter.membershipSessionIDs(for: PlayerID("p2")) == [s2])
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 1, "the drain is still held")
        gate.open()
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.log.contains("a"))
    }

    @Test("The flip's commit starts the drain on the idle core: its first frame is popped when the commit returns (#1312 M1, row m4)")
    func drainStartsInTheCommitsSegment() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        // No wait for the hold: the commit's send stepped the start (the core was idle), which
        // popped "a" and filed its dispatch before the commit returned.
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 1, "the first frame wasn't popped in the commit's segment")
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 1)
        gate.open()
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.log == ["joined", "a", "b"])
    }

    // `runInCoreSegmentForTesting` is a debug build's hook.
    #if DEBUG
    @Test("A drain started by a commit inside the core's running segment begins before the core's next input (#1312 M1, row m4)")
    func drainStartQueuedInTheCoreSegment() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        let late = try h.actionFrame("late")
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        // No sync requested here: the flip must happen in the segment's commit below.
        await h.adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil, "flipped before the segment")
        let notes = SegmentNotes()
        let session = h.session
        await h.adapter.runInCoreSegmentForTesting { adapter in
            guard let ticket = adapter.keeperSyncTurnTicket() else { return }
            _ = adapter.keeperSyncTurnNow(reason: .syncNow, ticket: ticket)
            // The commit's start is queued to the segment's end: no queue yet.
            notes.set(ran: true, queuedInSegment: adapter.inboundAfterFlipCount(session))
            // The core's next input, queued behind the start: it finds the queue.
            adapter.send(.inboundQueued(session, late))
        }
        let seen = notes.read
        #expect(seen.ran, "the commit didn't run in the segment")
        #expect(seen.queuedInSegment == nil, "the start stepped inside the segment")
        #expect(await h.adapter.isJoined(sessionID: h.session), "the commit flipped the join")
        // The start stepped first ("a" popped), then the append ("b", "late").
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 2)
        gate.open()
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.log == ["joined", "a", "b", "late"])
    }
    #endif

    /// Rejoin the same player on a new keeper entry while the old drain is held.
    /// #1469 refuses another player on this session, and #1188 refuses the same live entry.
    /// Park the removal until admission replaces the binding so the retire sees the new generation.
    private func rejoinBeforeFlip(_ h: PendingHarness) async throws {
        let player = PlayerID("p1")
        let keeper = h.container.keeper
        let old = try #require(await keeper.entryGenerationForRetireTests(player))
        let notices = h.adapter.holdEntryNoticesForTesting()
        do {
            defer { notices.release() }
            try await keeper.leaveEntry(playerID: player, generation: old)
            #expect(notices.parked.contains(.removed(player, old)))
            await h.adapter.setJoinFlipHeldForTesting(true)
            let response = testJoinResponseBuilder(landID: await h.adapter.landIDForOutbound)
            let admission = try await h.adapter.admitJoin(
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: ClientID("c-rebind"), sessionID: h.session, authInfo: nil, joinResponse: response
            )
            _ = try #require(admission)
            let current = try #require(await keeper.entryGenerationForRetireTests(player))
            #expect(current != old)
        }
        _ = await h.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await h.adapter.sessionsRemovedByHost == 0)
        #expect(await !h.connection.closed, "the stale removal closed the new entry with 4018")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil, "admission left the old queue")
    }

    @Test("A new entry ends the old inbound queue before its popped frame can reach the new generation (#1609)")
    func rebindEndsTheInboundQueue() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        try await h.send("old")
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1), "p1's frame wasn't popped")
        try await rejoinBeforeFlip(h)
        await h.flip()
        try await h.adapter.awaitJoined(sessionID: h.session)
        gate.open()
        try await bounded("the old drain's end") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.adapter.inboundDroppedForJoiningSessions == 1, "p1's popped frame isn't counted as dropped")
        #expect(await h.log == ["joined", "joined"], "the old frame was routed after the rebind")
        #expect(await !h.connection.closed)
    }

    @Test("A later join's drain after a rebind: every deferred frame is applied or counted as dropped, none lost (#1609)")
    func laterDrainLosesNoFrame() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["one", "two"] { try await h.send(tag) }
        let gate = TestGate()
        defer { gate.open() }
        let adapter = h.adapter, session = h.session
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        try #require(await gate.waitForArrivals(1), "p1's first frame wasn't popped")
        try await rejoinBeforeFlip(h)
        try await h.send("three")
        await h.flip()
        try await adapter.awaitJoined(sessionID: session)
        gate.open()
        try await bounded("the drains") { [adapter] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await !h.connection.closed)
        #expect(await h.log.allSatisfy { $0 != "one" && $0 != "two" })
        let applied = await h.log.filter { ["one", "two", "three"].contains($0) }.count
        #expect(await h.adapter.inboundDroppedForJoiningSessions + applied == 3, "a frame was lost: applied \(applied)")
    }

    /// #1069 (Review S1): the retire ends the session's inbound queue while its drain is held
    /// mid-dispatch. The frame the drain popped is dropped at its entry check; the frames still
    /// queued are counted as dropped; none is applied.
    @Test("A retire while the session's drain is held mid-dispatch: the popped frame is dropped, the queued ones are counted, none is applied (#1069)")
    func retireEndsAHeldDrain() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b", "c"] { try await h.send(tag) }
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1), "control: the drain didn't pop the first frame")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 2, "control: b and c aren't queued")
        let dropped = await h.adapter.inboundDroppedForJoiningSessions
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        _ = await h.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await h.adapter.sessionsRemovedByHost == 1, "control: the leave didn't retire the session")
        #expect(await h.adapter.inboundDroppedForJoiningSessions == dropped + 2, "the queued frames weren't counted as dropped")
        gate.open()
        try await bounded("the drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        await h.container.keeper.waitForInFlightWorkForTesting()
        #expect(await h.log == ["joined"], "a frame of the retired session was applied")
    }

    @Test("Every site that renews, issues or ends a session's ticket is listed; those that replace or end a live ticket end its inbound queue (#1609, #1069)")
    func sessionTicketSiteCensus() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/SwiftStateTreeTransport/TransportAdapter.swift"), encoding: .utf8)
        let funcName = try Regex(#"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)"#)
        var function = ""
        var sites: [String] = []
        var bodies: [String: String] = [:]
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            if let match = line.firstMatch(of: funcName), let name = match.output[1].substring {
                function = String(name)
            }
            bodies[function, default: ""] += line + "\n"
            // The ticket's writes are `sessions` queries since #546 B3-1c PR 1 (commit 4a).
            for (pattern, kind) in [(".issueTicket(", "issue"), (".abandonJoin(", "end"), (".endSession(", "end")] {
                let count = line.components(separatedBy: pattern).count - 1
                sites += Array(repeating: "\(function) \(kind)", count: count)
            }
        }
        // `admitJoining` replaces a live ticket and ends the
        // session's inbound queue there (`endInboundQueue`).
        // Disconnect and host retirement end the queue directly.
        // `abandonJoining` before the join's flip: neither session has a flipped queue (the
        // abandon discards the deferred frames, `discardDeferredInbound`).
        // `endSupersededSession`'s ticket ends in `.endSuperseded`'s step (AdapterMachine), which
        // ends the session's inbound queue in the same step.
        // The disconnect's end is in its flow's `detach` apply since #546 B3-1c PR 4
        // (`AdapterMachine.detachApply`), checked below.
        #expect(sites == [
            "admitJoining issue",
            "endServerClosedSession end", "abandonJoining end", "joinEndUndoClosed end",
        ], "a new site that renews, issues or ends the session's ticket must end its inbound queue; list it here")
        #expect(bodies["admitJoining"]?.contains("endInboundQueue(sessionID)") == true, "admission does not end the inbound queue")
        // A session's end is one step since #546 B3-1c PR 1 commit 4c (`.endSession`,
        // `.endSuperseded`): its ticket and its inbound queue end in it together.
        let machine = try String(contentsOf: root.appendingPathComponent("Sources/SwiftStateTreeTransport/AdapterMachine.swift"), encoding: .utf8)
        // Each arm, cut from its `case` to the next one (#1711 r1): a string elsewhere in the file
        // doesn't count.
        func arm(_ head: String) -> String {
            guard let start = machine.range(of: head) else { return "" }
            let rest = machine[start.upperBound...]
            let end = rest.range(of: "\n        case ")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }
        let endSession = arm("case let .endSession("), endSuperseded = arm("case let .endSuperseded(")
        #expect(endSession.contains("sessions.endSession(s, generation: generation") && endSession.contains("facts.inboundDropped = endInboundQueue(s)"),
                "the session end's step doesn't end the ticket and the inbound queue together")
        #expect(endSuperseded.contains("sessions.endSession(session, generation: nil") && endSuperseded.contains("facts.inboundDropped = endInboundQueue(session)"),
                "the supersede's step doesn't end the ticket and the inbound queue together")
        #expect(bodies["endSupersededSession"]?.contains("AdapterMachine.Query.endSuperseded(old,") == true,
                "supersession doesn't request inbound queue cleanup")
        #expect(bodies["endServerClosedSession"]?.contains(".endSession(old,") == true, "host retirement doesn't end the session in one step")
        let disconnect = try String(contentsOf: root.appendingPathComponent("Sources/SwiftStateTreeTransport/AdapterMachine+Disconnect.swift"), encoding: .utf8)
        let detach = disconnect.components(separatedBy: "mutating func detachApply(").dropFirst().first?
            .components(separatedBy: "\n    }\n").first ?? ""
        #expect(detach.contains("sessions.endSession(item.session, generation: item.generation") && detach.contains("facts.inboundDropped = endInboundQueue(item.session)"),
                "the disconnect's apply doesn't end the ticket and the inbound queue together")
        // A mail-mode admission that isn't bound (#546 1c-2): both undos end the queue in the reply's step.
        let undo = machine.components(separatedBy: "mutating func attemptReplied(").dropFirst().first?.components(separatedBy: "\n    }\n").first ?? ""
        #expect(undo.contains("sessions.unbindAdmission(session, plain)\n                let dropped = endInboundQueue(session)")
                    && undo.contains("sessions.endSession(session, generation: nil") && undo.contains("facts?.inboundDropped = endInboundQueue(session)"),
                "a mailed join's undo doesn't end the ticket and the inbound queue together")
        #expect(bodies["abandonJoining"]?.contains("inboundDroppedForJoiningSessions += deferredDropped") == true, "the abandon doesn't discard the deferred frames")
    }

    // `setCommitSeamForTesting` is a debug build's hook.
    #if DEBUG
    @Test("A flip whose land's output gate is closed holds its deferred frames: no drain starts and nothing is routed (#1609, mutant M6)")
    func closedGateHoldsTheDeferredFrames() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        // The gate closes in the flip's commit, after its flips and before its enqueue, as a
        // failure found there would close it.
        await h.adapter.setCommitSeamForTesting(.beforeEnqueue) { adapter in
            adapter.outputGate.close(LandFailure(kind: .syncEncode, detail: "closed by the test", position: LandFailurePosition(stage: .syncPhase)))
        }
        await h.flip()
        #expect(await h.adapter.isJoined(sessionID: h.session), "the commit didn't flip the join")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 2, "the deferred frames aren't held")
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 0, "a drain started on a closed gate")
        try await bounded("no drain to wait for") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.log == ["joined"], "a deferred frame was routed on a closed gate")
    }
    #endif

    @Test("A frame sent while its drain dispatches the first deferred one waits behind the rest")
    func orderAcrossTheFlip() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        let gate = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        // Flipped and draining: the new frame is queued behind "b", never dispatched inline.
        try await h.send("late")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 2)
        #expect(await h.log == ["joined"])
        gate.open()
        // Each action's response is sent after it applied: the third answer completes the log.
        #expect(await h.connection.wait { $0.messages.filter { $0.kind == .actionResponse }.count == 3 }, "the three actions are answered")
        #expect(await h.log == ["joined", "a", "b", "late"])
    }

    @Test("Over the frame count before the flip, the join fails with JOIN_INBOUND_OVERFLOW and the session closes")
    func boundBeforeFlipCount() async throws {
        let h = try await PendingHarness.make()
        await h.adapter.setDeferredInboundLimitForTesting(count: 2, bytes: 1 << 20)
        try await h.joinPending()
        let handled = await h.installFlipFailureGate()
        for tag in ["a", "b", "c"] { try await h.send(tag) }
        try await expectJoinInboundOverflow(h, handled: handled, dropped: 3)
    }

    @Test("Over the byte bound before the flip, the join fails the same way")
    func boundBeforeFlipBytes() async throws {
        let h = try await PendingHarness.make()
        // One action frame fits, two don't.
        await h.adapter.setDeferredInboundLimitForTesting(count: 100, bytes: 150)
        try await h.joinPending()
        let handled = await h.installFlipFailureGate()
        for tag in ["a", "b"] { try await h.send(tag) }
        try await expectJoinInboundOverflow(h, handled: handled, dropped: 2)
    }

    private func expectJoinInboundOverflow(_ h: PendingHarness, handled: TestGate, dropped: Int) async throws {
        #expect(await h.connection.wait { $0.closed }, "the session is closed")
        #expect(await h.connection.errorCodes == [ErrorCode.joinInboundOverflow.rawValue])
        // The error frame was handed over before the close.
        let entries = await h.connection.entries
        #expect(entries.last == .close)
        #expect(await h.adapter.inTurnJoinFailures[.inboundOverflow] == 1)
        #expect(await h.adapter.inboundDroppedForJoiningSessions == dropped)
        #expect(await h.router.getBoundLandID(for: h.session) == nil)
        // The close can reach the connection before the router calls `onDisconnect` (the cleanup's
        // `keeper.leave`): wait for the router to finish the failure, then read directly.
        #expect(await handled.waitForArrivals(1), "the router finished the failed join")
        #expect(await h.container.keeper.playerCount() == 0, "the cleanup removed the keeper's player")
        // The router awaited the adapter's `onDisconnect` before that hold, and its leave chain's
        // detach cleared the joining record (its `.endSession` step): read directly (#458).
        #expect(await !h.adapter.isJoining(h.session), "the failed join's record outlived the router's cleanup")
        // A frame after the failure reaches nothing.
        try await h.send("after")
        #expect(await !h.log.contains("after"))
    }

    /// `waitsForBound`: the close's bound runs out while the send is held (#647); it is held, so the order is the same.
    @Test("Over the bound after the flip, the session gets INBOUND_OVERFLOW and is closed", arguments: [false, true])
    func boundAfterFlip(waitsForBound: Bool) async throws {
        let h = try await PendingHarness.make()
        await h.adapter.setDeferredInboundLimitForTesting(count: 2, bytes: 1 << 20)
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        let gate = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        // Open, so arrivals only count: the router's forward reaches `.disconnectForwarded` right
        // after the adapter's `onDisconnect` returned, which is when the membership is gone.
        let forwarded = TestGate()
        forwarded.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.disconnectForwarded) { await forwarded.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        // The client stops reading once the flip's frames are out: the overflow's final frame
        // and the close then wait, and the session's membership with them.
        #expect(await h.connection.wait { $0.frames.contains { String(decoding: $0, as: UTF8.self).contains("firstSync") } }, "the first sync went out")
        let reader = TestGate()
        // The close's bound is held while the client doesn't read: the membership checks below
        // assume the close hasn't run (#647).
        let bound = await h.transport.holdBoundClosesForTesting()
        defer { bound.open() }
        await h.connection.setStall(reader)
        // "a" is being dispatched, "b" waits: one more fits, the next goes over.
        try await h.send("c")
        try await h.send("d")
        #expect(await h.adapter.inboundOverflowClosures == 1)
        if waitsForBound {
            #expect(await bound.waitForArrivals(1), "the bound ran out")
        }
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil)
        // Before the disconnect arrives a later frame still reaches the adapter: it is dropped
        // and counted, never applied.
        let droppedAtOverflow = await h.adapter.inboundDroppedForJoiningSessions
        #expect(await h.adapter.isJoined(sessionID: h.session), "the membership is still there")
        try await h.send("e")
        #expect(await h.adapter.inboundDroppedForJoiningSessions == droppedAtOverflow + 1)
        reader.open()
        await h.connection.setStall(nil)
        #expect(await h.connection.wait { $0.closed }, "the session is closed")
        #expect(await h.connection.errorCodes.contains(ErrorCode.inboundOverflow.rawValue))
        gate.open()
        // The membership goes with the disconnect's item; the forward's hold arrives once that returned.
        #expect(await forwarded.waitForArrivals(1), "the overflow's disconnect reached the adapter")
        #expect(await !h.adapter.isJoined(sessionID: h.session))
        let log = await h.log
        #expect(!log.contains("d") && !log.contains("e"))
    }

    @Test("A disconnect while pending fails the join, drops the deferred frames, and leaves no router state")
    func disconnectWhilePending() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b"] { try await h.send(tag) }
        await h.transport.handleDisconnection(sessionID: h.session)
        // The disconnect's item (its `.endSession` step) fails the in-turn join and drops the deferred
        // frames, and the router's forward awaits that item (`adapter.onDisconnect`); the forward is
        // counted in the segment `handleDisconnection` returns from, so its end orders both reads.
        await h.router.waitForDisconnectForwardsForTesting()
        #expect(await h.adapter.inTurnJoinFailures[.disconnected] == 1)
        #expect(await h.adapter.inboundDroppedForJoiningSessions == 2)
        #expect(await !h.router.isJoinPending(h.session))
        #expect(await h.router.getBoundLandID(for: h.session) == nil)
        await h.flip()
        // The player's removal is the disconnect's own `leave`, which the router's forward to the
        // adapter (`onDisconnect`) submits and the wait above ended; this path never reaches
        // `.flipFailureHandled`.
        #expect(await h.container.keeper.playerCount() == 0)
        #expect(await h.log == ["joined"], "the deferred frames were never applied")
        #expect(await h.connection.errorCodes.isEmpty, "no response to a client that left")
    }

    @Test("A disconnect during the drain stops it; the frames it still held are dropped")
    func disconnectDuringDrain() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b", "c"] { try await h.send(tag) }
        let gate = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        // A frame already inside the connection's send lands after the disconnect returns; the
        // baseline is taken once the session's send queue has stopped.
        let sendDrain = try #require(await h.transport.sendQueueDrainTaskForTesting(h.session))
        await h.transport.handleDisconnection(sessionID: h.session)
        // The membership goes with the disconnect's item, which the router's forward awaits and
        // `handleDisconnection` counted before it returned.
        await h.router.waitForDisconnectForwardsForTesting()
        #expect(await !h.adapter.isJoined(sessionID: h.session))
        try await bounded("the send queue's drain") { await sendDrain.value }
        let framesAtDisconnect = await h.connection.frames.count
        // The disconnect drops what the drain still held; the popped "a" is counted on release.
        #expect(await h.adapter.inboundDroppedForJoiningSessions == 2)
        // The held drain is still running after its session ended, and recorded until it ends.
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 1)
        gate.open()
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 0, "no record outlives the drain")
        // The disconnect's item removed the drain's queue (its `.endSession` step); the forward wait above ended it.
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil)
        // "a" was popped before the disconnect; "b" and "c" were not applied.
        let log = await h.log
        #expect(!log.contains("b") && !log.contains("c"))
        // The popped "a" isn't applied for a session that left, and nothing is sent after it.
        #expect(log == ["joined"])
        // The drain counts its popped frame before its task ends, and `waitForInboundDrainForTesting` above ended it.
        #expect(await h.adapter.inboundDroppedForJoiningSessions == 3, "the popped frame is counted too")
        #expect(await h.connection.frames.count == framesAtDisconnect, "no reply after the session ended")
    }

    @Test("A drain that ends after a rejoin started the next one under the same session ID leaves the next one's record (#610)")
    func endingDrainKeepsTheNextOnesRecord() async throws {
        let h = try await PendingHarness.make()
        // A reused session ID can join again only once the ended-session set has evicted it.
        await h.adapter.setEndedSessionCapacityForTesting(1)
        try await h.joinPending()
        try await h.send("a")
        let first = TestGate(), second = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.inboundDrainDispatch, arrival: 1) { await first.arrive() }
            .on(.inboundDrainDispatch, arrival: 2) { await second.arrive() }
            .hook)
        await h.flip()
        #expect(await first.waitForArrivals(1))

        // The session leaves while its drain holds "a", and joins again under the same ID, as
        // another player, so the join doesn't wait for p1's leave.
        await h.transport.handleDisconnection(sessionID: h.session)
        try await bounded("the disconnect forwards") { [router = h.router] in await router.waitForDisconnectForwardsForTesting() }
        #expect(await !h.adapter.isJoined(sessionID: h.session))
        // Another session joins (no deferred frames, so no drain) and ends, which evicts this
        // one from the ended-session set.
        let other = SessionID("s-other")
        await h.transport.handleConnection(sessionID: other, connection: PendingConnection(), authInfo: nil)
        let otherJoin = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-o", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p3", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await h.transport.handleIncomingMessage(sessionID: other, data: otherJoin)
        await h.adapter.syncNow()
        #expect(await h.adapter.isJoined(sessionID: other))
        await h.transport.handleDisconnection(sessionID: other)
        try await bounded("the disconnect forwards") { [router = h.router] in await router.waitForDisconnectForwardsForTesting() }
        #expect(await !h.adapter.isJoined(sessionID: other))
        await h.transport.handleConnection(sessionID: h.session, connection: h.connection, authInfo: nil)
        await h.adapter.setJoinFlipHeldForTesting(true)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-2", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p2", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await h.transport.handleIncomingMessage(sessionID: h.session, data: join)
        #expect(await h.router.isJoinPending(h.session), "the router returned after the admission")
        try await h.send("b")
        await h.flip()
        #expect(await second.waitForArrivals(1), "the second drain started while the first holds")
        // Two drain instances (#1312 M1): the first holds "a" popped, the second "b".
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 2)

        // The first drain's entry check finds the queue the second join's: it counts "a" as
        // dropped, and its result ends it.
        let droppedBefore = await h.adapter.inboundDroppedForJoiningSessions
        first.open()
        try await bounded("the first drain's end") { [adapter = h.adapter] in
            await adapter.waitForInboundDrainsOutForTesting(atMost: 1)
        }
        #expect(await h.adapter.inboundDroppedForJoiningSessions == droppedBefore + 1)
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 1, "the first drain's end left the second running")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 0, "the first drain's end left the second's queue")

        second.open()
        try await bounded("the second drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 0)
        #expect(await h.log.contains("b"))
        #expect(await !h.log.contains("a"))
    }

    /// Ends the session and joins it again under the same ID as p2, fully flipped: another
    /// session's join and end first evicts this one from the ended-session set (capacity 1).
    /// The unbounded calls (`handleDisconnection`, `handleConnection`, `setJoinFlipHeldForTesting`,
    /// `isJoined`) are hops with synchronous bodies and can't park; the router's disconnect Task
    /// is awaited by the bounded wait after each disconnect.
    private func leaveAndRejoinAsP2(_ h: PendingHarness) async throws {
        await h.transport.handleDisconnection(sessionID: h.session)
        try await bounded("the disconnect forwards") { [router = h.router] in await router.waitForDisconnectForwardsForTesting() }
        #expect(await !h.adapter.isJoined(sessionID: h.session))
        let other = SessionID("s-other")
        await h.transport.handleConnection(sessionID: other, connection: PendingConnection(), authInfo: nil)
        let otherJoin = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-o", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p3", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        try await bounded("the other session's join") { [transport = h.transport] in
            await transport.handleIncomingMessage(sessionID: other, data: otherJoin)
        }
        try await bounded("the other session's flip") { [adapter = h.adapter] in await adapter.syncNow() }
        #expect(await h.adapter.isJoined(sessionID: other))
        await h.transport.handleDisconnection(sessionID: other)
        try await bounded("the disconnect forwards") { [router = h.router] in await router.waitForDisconnectForwardsForTesting() }
        await h.transport.handleConnection(sessionID: h.session, connection: h.connection, authInfo: nil)
        await h.adapter.setJoinFlipHeldForTesting(true)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-2", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p2", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        try await bounded("p2's join") { [transport = h.transport, session = h.session] in
            await transport.handleIncomingMessage(sessionID: session, data: join)
        }
        #expect(await h.router.isJoinPending(h.session), "the router returned after the admission")
        try await bounded("p2's flip") { [adapter = h.adapter] in
            await adapter.setJoinFlipHeldForTesting(false)
            await adapter.syncNow()
        }
        #expect(await h.adapter.isJoined(sessionID: h.session), "p2 joined under the reused session ID")
    }

    /// After a stale frame "x" was released: it wasn't applied, no action job waits on it, and
    /// the new connection got no answer for it. A probe action "y" sent after it on the new
    /// session is answered; the session's send queue is FIFO, so an answer to "x" queued before
    /// it would be there by then.
    private func expectStaleFrameDropped(_ h: PendingHarness) async throws {
        try await bounded("the action jobs") { [keeper = h.container.keeper] in
            await keeper.waitForActionJobsForTesting()
        }
        #expect(await !h.log.contains("x"), "the stale frame was applied as the new player")
        try await sendProbe(h)
        #expect(await !h.connection.hasAnswer(to: "a-x"), "the new connection got an answer for the stale frame")
        #expect(await h.log.contains("y"))
    }

    /// Sends the probe action "y" on the session and waits for its answer: the session's send
    /// queue is FIFO, so a frame enqueued to the session before it is sent by then.
    private func sendProbe(_ h: PendingHarness) async throws {
        let probe = try h.actionFrame("y")
        try await bounded("the probe's send") { [transport = h.transport, session = h.session] in
            await transport.handleIncomingMessage(sessionID: session, data: probe)
        }
        try await bounded("the probe's answer") { [connection = h.connection] in
            await connection.waitForAnswer(to: "a-y")
        }
    }

    /// The two ends of the window between the stamp's read and the sender's lookup: before the
    /// routing table's call (a stamp read after it would see the new membership) and after it
    /// returned to the adapter (a lookup by session ID alone would see it).
    static let routeWindowHolds: [TransportAdapterHoldPoint] = [.inboundRouteCall, .playerMessageRouted]

    @Test("Direct ingress: a frame routed while its session leaves and joins again under the same ID as another player is dropped, not submitted as the new player (#1039)",
          arguments: JoinPendingInboundTests.routeWindowHolds)
    func directIngressFrameAcrossRejoinIsDropped(holdAt point: TransportAdapterHoldPoint) async throws {
        let h = try await PendingHarness.make()
        await h.adapter.setEndedSessionCapacityForTesting(1)
        try await h.joinPending()
        await h.flip()
        #expect(await h.adapter.isJoined(sessionID: h.session))
        let routed = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(point, arrival: 1) { await routed.arrive() }
            .hook)
        defer { routed.open() }
        // "x" comes in on the direct ingress path (joined and flipped, nothing queued), and
        // holds at `point`, after its sender's stamp was read and before the sender's lookup.
        let frame = try h.actionFrame("x")
        let ingress = Task { [transport = h.transport, session = h.session] in
            await transport.handleIncomingMessage(sessionID: session, data: frame)
        }
        try #require(await routed.waitForArrivals(1), "the frame reached the hold")

        try await leaveAndRejoinAsP2(h)
        routed.open()
        try await bounded("the held frame's ingress") { await ingress.value }
        try await expectStaleFrameDropped(h)
    }

    @Test("Drain: a deferred frame routed while its session leaves and joins again under the same ID as another player is dropped, not submitted as the new player (#1039)",
          arguments: JoinPendingInboundTests.routeWindowHolds)
    func drainedFrameAcrossRejoinIsDropped(holdAt point: TransportAdapterHoldPoint) async throws {
        let h = try await PendingHarness.make()
        await h.adapter.setEndedSessionCapacityForTesting(1)
        try await h.joinPending()
        try await h.send("x")
        let routed = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(point, arrival: 1) { await routed.arrive() }
            .hook)
        defer { routed.open() }
        // The flip's drain dispatches "x" (its session still current), which holds at `point`,
        // after its sender's stamp was read and before the sender's lookup.
        try await bounded("the flip") { [adapter = h.adapter] in
            await adapter.setJoinFlipHeldForTesting(false)
            await adapter.syncNow()
        }
        try #require(await routed.waitForArrivals(1), "the drained frame reached the hold")

        // p2's join defers nothing, so it starts no drain: the session's record stays the old
        // drain's.
        try await leaveAndRejoinAsP2(h)
        routed.open()
        try await bounded("the old drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        try await expectStaleFrameDropped(h)
    }

    /// A client event frame of a type the land doesn't register: the keeper refuses it at intake,
    /// so the adapter answers it with an `EVENT_HANDLER_ERROR` frame.
    private func unregisteredEventFrame(_ h: PendingHarness) throws -> Data {
        let event = AnyClientEvent(type: "PendingUnregisteredEvent", payload: AnyCodable(["n": 1]))
        return try h.encoding.makeCodec().encode(TransportMessage.event(event: .fromClient(event: event)))
    }

    @Test("A client event's error reply goes only to the membership the event came in under: after a leave and a join under the same session ID it is dropped (#1039)",
          arguments: [false, true])
    func clientEventErrorReplyAcrossRejoin(rejoins: Bool) async throws {
        let h = try await PendingHarness.make()
        await h.adapter.setEndedSessionCapacityForTesting(1)
        try await h.joinPending()
        try await bounded("the flip") { [adapter = h.adapter] in
            await adapter.setJoinFlipHeldForTesting(false)
            await adapter.syncNow()
        }
        let replying = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.clientEventErrorReply, arrival: 1) { await replying.arrive() }
            .hook)
        defer { replying.open() }
        // The keeper refused the event; its error reply holds after that await, before it is
        // checked and enqueued.
        let frame = try unregisteredEventFrame(h)
        let ingress = Task { [transport = h.transport, session = h.session] in
            await transport.handleIncomingMessage(sessionID: session, data: frame)
        }
        try #require(await replying.waitForArrivals(1), "the event's error reply reached the hold")
        #expect(await !h.connection.errorCodes.contains(ErrorCode.eventHandlerError.rawValue), "nothing was sent before the hold")

        if rejoins { try await leaveAndRejoinAsP2(h) }
        replying.open()
        try await bounded("the held event's ingress") { await ingress.value }
        try await sendProbe(h)
        let replied = await h.connection.errorCodes.contains(ErrorCode.eventHandlerError.rawValue)
        if rejoins {
            #expect(!replied, "the new connection got the old event's error reply")
        } else {
            #expect(replied, "the session that sent the event gets its error reply")
        }
    }

    @Test("A drain whose session ended during a dispatch doesn't take the next join's frames under the same session ID (#1033)")
    func staleDrainLeavesTheNextQueue() async throws {
        let h = try await PendingHarness.make()
        // A reused session ID can join again only once the ended-session set has evicted it.
        await h.adapter.setEndedSessionCapacityForTesting(1)
        try await h.joinPending()
        try await h.send("a")
        let firstDispatched = TestGate(), secondBeforeB = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.inboundDrainDispatched, arrival: 1) { await firstDispatched.arrive() }
            .on(.inboundDrainDispatch, arrival: 2) { await secondBeforeB.arrive() }
            .hook)
        await h.flip()
        // The first drain dispatched "a" and waits after the dispatch's await.
        #expect(await firstDispatched.waitForArrivals(1))

        // The session leaves and joins again under the same ID, as another player, with "b"
        // and "c" deferred; another session's end evicts this one from the ended set first.
        await h.transport.handleDisconnection(sessionID: h.session)
        try await bounded("the disconnect forwards") { [router = h.router] in await router.waitForDisconnectForwardsForTesting() }
        let other = SessionID("s-other")
        await h.transport.handleConnection(sessionID: other, connection: PendingConnection(), authInfo: nil)
        let otherJoin = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-o", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p3", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await h.transport.handleIncomingMessage(sessionID: other, data: otherJoin)
        await h.adapter.syncNow()
        #expect(await h.adapter.isJoined(sessionID: other))
        await h.transport.handleDisconnection(sessionID: other)
        try await bounded("the disconnect forwards") { [router = h.router] in await router.waitForDisconnectForwardsForTesting() }
        await h.transport.handleConnection(sessionID: h.session, connection: h.connection, authInfo: nil)
        await h.adapter.setJoinFlipHeldForTesting(true)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-2", landType: "pending-inbound", landInstanceId: "one",
            playerID: "p2", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await h.transport.handleIncomingMessage(sessionID: h.session, data: join)
        #expect(await h.router.isJoinPending(h.session), "the router returned after the admission")
        for tag in ["b", "c"] { try await h.send(tag) }
        await h.flip()
        // The second drain popped "b" and waits before dispatching it.
        #expect(await secondBeforeB.waitForArrivals(1))

        // The first drain resumes and runs to its end while the second still holds "b". Its
        // session ended: it must not pop "c" from the new queue.
        firstDispatched.open()
        // Waiting for the first drain's end before releasing the second is what makes the
        // failure deterministic: without it, the two resumes race and a missing check shows
        // only some of the time.
        try await bounded("the first drain's end") { [adapter = h.adapter] in
            await adapter.waitForInboundDrainsOutForTesting(atMost: 1)
        }
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == 1, "the first drain's end left \"c\" in the second's queue")
        secondBeforeB.open()
        try await bounded("the second drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        let applied = await h.log.filter { $0 == "a" || $0 == "b" || $0 == "c" }
        #expect(applied == ["a", "b", "c"], "the frames apply once each, in order")
    }

    @Test("A disconnect while a drained action waits in its resolver: the rest is dispatched, the action is never applied, nothing is sent, and its slot is released")
    func disconnectInsideDispatchedAction() async throws {
        let h = try await PendingHarness.make()
        let resolver = TestGate()
        pendingResolverGate.current = resolver
        defer { pendingResolverGate.current = nil }
        try await h.joinPending()
        try await h.sendGated("g")
        for tag in ["b", "c"] { try await h.send(tag) }
        await h.flip()
        // "g" is dispatched and its resolver holds; it doesn't hold up the session's line, so
        // the drain dispatches "b" and "c", and they're applied while it waits.
        #expect(await resolver.waitForArrivals(1))
        // The wait is the same in every build (#610): before it, release read too early.
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.adapter.inboundDrainsRunningForTesting() == 0, "an ended drain leaves no record")
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil)
        #expect(await h.log == ["joined", "b", "c"])
        // Their responses are handed to the transport before the count.
        // Quiescence reaches the transport, not the connection: the baseline is taken once the
        // session's send queue has stopped.
        #expect(await h.adapter.waitForSyncQuiescenceForTesting())
        let sendDrain = try #require(await h.transport.sendQueueDrainTaskForTesting(h.session))
        await h.transport.handleDisconnection(sessionID: h.session)
        try await bounded("the send queue's drain") { await sendDrain.value }
        let framesBeforeDisconnect = await h.connection.frames.count
        // The leave rejects "g" into its slot; the adapter's pending answer reads it (which
        // releases the slot) and drops it, since the session ended.
        await h.adapter.waitForActionResponsesFinishedForTesting(1)
        #expect(await !h.adapter.isJoined(sessionID: h.session))
        resolver.open()
        try await bounded("the action jobs") { [keeper = h.container.keeper] in
            await keeper.waitForActionJobsForTesting()
        }
        let counts = await h.container.keeper.actionJobCountsForTesting()
        #expect(counts.jobs == 0)
        #expect(counts.slots == 0, "a leaked slot")
        #expect(await !h.log.contains("g"), "the suspended action isn't applied for a session that left")
        #expect(await h.adapter.waitForSyncQuiescenceForTesting())
        #expect(await h.connection.frames.count == framesBeforeDisconnect, "no reply after the session ended")
    }

    @Test("A land teardown while the drain is held: the popped frame isn't dispatched, the rest is dropped")
    func teardownDuringDrain() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        for tag in ["a", "b", "c"] { try await h.send(tag) }
        let gate = TestGate()
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await gate.arrive() }.hook)
        await h.flip()
        #expect(await gate.waitForArrivals(1))
        // "a" is popped and held before its dispatch; "b" and "c" wait.
        await h.adapter.endSessionTicketsForTeardown()
        #expect(await h.adapter.inboundAfterFlipCount(h.session) == nil, "teardown clears the drain")
        #expect(await h.adapter.inboundDroppedForJoiningSessions == 2)
        gate.open()
        // The held drain counts its popped frame when it resumes, before its task ends.
        try await bounded("the inbound drain") { [adapter = h.adapter, session = h.session] in
            await adapter.waitForInboundDrainForTesting(session)
        }
        #expect(await h.adapter.inboundDroppedForJoiningSessions == 3, "the popped frame is dropped")
        #expect(await h.log == ["joined"], "nothing is dispatched after the teardown")
    }
}

@Suite(
    "A held join flip re-arms no join sync turn (#700 4d-5)", .joinBudgetOff,
    .timeLimit(.minutes(2)),
    .resolverDeadlinesOff
)
struct HeldJoinFlipTests {
    /// The phase gets no joiner while the flip is held. A join that still read as awaiting made
    /// every committed phase re-arm a join sync turn at once: a busy loop. On the core path the
    /// effect worker holds the core, so a land a test left held kept spinning after it ended.
    @Test("While the flip is held, no join awaits a sync turn; the release asks for one, which flips the join")
    func heldFlipAwaitsNoSyncTurn() async throws {
        let h = try await PendingHarness.make()
        try await h.joinPending()
        #expect(await h.adapter.hasJoinsAwaitingSyncForTesting() == false, "a held join isn't awaiting a sync turn")
        #expect(await h.adapter.isJoiningInTurn(h.session))
        // The release alone flips it, no syncNow: it awaits the keeper's join sync turn, whose
        // phase flips the join.
        await h.adapter.setJoinFlipHeldForTesting(false)
        #expect(await !h.adapter.isJoiningInTurn(h.session), "the released join flipped")
    }
}
