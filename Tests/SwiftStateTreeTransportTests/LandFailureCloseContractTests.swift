// Tests/SwiftStateTreeTransportTests/LandFailureCloseContractTests.swift
//
// What `landDidFail` does today, pinned (#1312 M3 step 1, Notes/plans/2026-12-14-m3-land-failure-on-core.md
// §2). The keeper awaits the call, then runs its destroy handlers: the call returns once the
// closes completed, not when they were requested. These rows pass on the code as it is; the
// later move of the call onto the adapter's core (step 2) must keep them green.
//
// The witness that "the destroy hasn't run" is the land's own OnFinalize handler, logged in
// order with the held close's start and end and the hook's end, never a counter the teardown
// bumps. Every held gate is opened in a `defer`, so a failing row doesn't park the suite.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

// MARK: - Fixtures

/// The land's lifecycle log, in order: `EventLog` with `entries` as its name for the events, so a
/// row can also wait for an entry by event instead of reading after a drain wait that can return
/// before the destroy handler ran (`waitUntilDrained` returns at once when the drain hasn't
/// started, and this suite's rows saw it return before `OnFinalize`).
private typealias FailureLog = EventLog
extension EventLog {
    fileprivate var entries: [String] { events }
}

/// A connection whose close can be held. `entered` counts the closes that started; the log gets
/// "close-start" before the connection suspends and "close-end" once the hold is released.
private actor HeldCloseConnection: WebSocketConnection {
    private(set) var closes: [UInt16] = []
    let entered = TestGate()
    let release = TestGate()
    private let log: FailureLog

    init(log: FailureLog) {
        self.log = log
        entered.open()
    }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws { await hold(1000) }
    func close(with close: SessionClose) async throws { await hold(close.code) }

    private func hold(_ code: UInt16) async {
        log.append("close-start")
        await entered.arrive()
        await release.arrive()
        closes.append(code)
        log.append("close-end")
    }
}

/// Waits until the land's destroy handler ran and the drain's task ended (the teardown included).
private func awaitDestroy(_ keeper: LandKeeper<some StateNodeProtocol>, _ log: FailureLog, sourceLocation: SourceLocation = #_sourceLocation) async {
    await keeper.waitUntilDrained()
    #expect(await log.waitFor { $0.contains("finalize") }, "the destroy handler never ran", sourceLocation: sourceLocation)
    await keeper.waitForDrainTaskForTesting()
}

private let testFailure = LandFailure(kind: .syncPlan, detail: "contract", position: LandFailurePosition(stage: .syncPhase))

/// A land whose keeper's transport is the adapter, so the failure teardown reaches `landDidFail`
/// through it, as in production. With `connects`, one session is connected through a real
/// `WebSocketTransport` whose connection holds its close.
private struct FailingLand {
    let keeper: LandKeeper<RegisterSessionTestState>
    let adapter: TransportAdapter
    let transport: WebSocketTransport
    let log = FailureLog()
    let connection: HeldCloseConnection
    let session = SessionID("contract-s")

    init(connects: Bool = true) async {
        let log = self.log
        let definition = Land("land-failure-close", using: RegisterSessionTestState.self) {
            Rules {}
            Lifetime { OnFinalize { _, _ in log.append("finalize") } }
        }
        connection = HeldCloseConnection(log: log)
        transport = WebSocketTransport()
        keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false) // keeper-entry: allow the fixture's own adapter; the failure teardown reaches landDidFail through it
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "land-failure-close") // keeper-entry: allow the failure teardown must reach this adapter through the keeper's own transport; no join runs, so the join budget is not in play
        await keeper.setTransport(adapter)
        // Initialized before the failure: a land that fails before its initialization ran skips
        // its destroy handlers, and the rows read the handler's log.
        await keeper.stepTickOnce() // keeper-entry: allow initialize the keeper before it fails; a land that fails first skips its destroy handlers
        if connects {
            _ = await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
            await adapter.onConnect(sessionID: session, clientID: ClientID("contract-c"))
        }
    }
}

// MARK: - Rows on the direct and the host branch

@Suite("A failed land's closes, and the destroy that waits for them (#1312 M3 step 1)", .timeLimit(.minutes(2)))
struct LandFailureCloseContractTests {
    @Test("f1: the direct branch: no destroy handler runs while a close is held; after the close ended it does")
    func directBranchWaitsForTheClose() async throws {
        let land = await FailingLand()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        #expect(land.log.entries == ["close-start"], "a destroy handler ran while the close was held")
        land.connection.release.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
    }

    @Test("f2: the host branch (hook true, held): no destroy handler runs, and the adapter closes nothing")
    func hostBranchClosesNothing() async throws {
        let land = await FailingLand()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        // The connection's gate is open from the start: a close a broken adapter starts would end
        // at once instead of parking the drain, and the row asserts that none started.
        land.connection.release.open()
        defer { hookRelease.open() }
        let log = land.log
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); log.append("hook-end"); return true }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        #expect(land.log.entries.isEmpty, "a destroy handler ran while the hook was held")
        #expect(land.connection.entered.arrivalCount == 0, "the adapter started a close while the host's hook was held")
        hookRelease.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["hook-end", "finalize"])
        #expect(land.connection.entered.arrivalCount == 0, "the adapter closed a session the host's stop had closed")
        #expect(await land.connection.closes.isEmpty)
    }

    @Test("f3: the host branch (hook false): the fallback's close starts after the hook ended, and the destroy waits for it")
    func hookFalseFallsThroughToTheClose() async throws {
        let land = await FailingLand()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        defer { hookRelease.open(); land.connection.release.open() }
        let log = land.log
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); log.append("hook-end"); return false }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        #expect(land.connection.entered.arrivalCount == 0, "the fallback closed before the hook returned")
        hookRelease.open()
        try #require(await land.connection.entered.waitForArrivals(1), "the fallback's 4016 close started")
        #expect(land.log.entries == ["hook-end", "close-start"])
        land.connection.release.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["hook-end", "close-start", "close-end", "finalize"])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
    }

    @Test("f3b: a session that connects while the hook is held is in the fallback's close set (read after the hook)")
    func fallbackReadsTheSetAfterTheHook() async throws {
        let land = await FailingLand()
        let late = HeldCloseConnection(log: land.log)
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        defer { hookRelease.open(); land.connection.release.open(); late.release.open() }
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); return false }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        _ = await land.transport.handleConnection(sessionID: SessionID("contract-late"), connection: late, authInfo: nil)
        await land.adapter.onConnect(sessionID: SessionID("contract-late"), clientID: ClientID("contract-late-c"))
        hookRelease.open()
        try #require(await land.connection.entered.waitForArrivals(1), "the first session's close started")
        #expect(await late.entered.waitForArrivals(1), "the late session was not in the close set")
        land.connection.release.open()
        late.release.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
        #expect(await late.closes == [SessionClose.Code.landFailed])
    }

    @Test("f4a: with the adapter as the transport's delegate, each close runs the session's disconnect while the call waits")
    func closeRunsTheDisconnectWhileHeld() async throws {
        let land = await FailingLand()
        defer { land.connection.release.open() }
        await land.transport.setDelegate(land.adapter)
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close reached the connection")
        #expect(await !land.adapter.isConnected(sessionID: land.session), "the close didn't run the session's disconnect first")
        #expect(land.log.entries == ["close-start"], "a destroy handler ran while the close was held")
        land.connection.release.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
    }

    @Test("f5: the adapter's teardown while a close is held: the close goes on, and both teardowns ran after the release")
    func teardownDuringAHeldClose() async throws {
        let land = await FailingLand()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        let before = await land.adapter.teardownTicketEnds
        await land.adapter.endSessionTicketsForTeardown()
        #expect(await land.adapter.teardownTicketEnds == before + 1)
        #expect(land.log.entries == ["close-start"], "the host's teardown cut the close short or ran the destroy")
        land.connection.release.open()
        await awaitDestroy(land.keeper, land.log)
        // The keeper's own teardown is the second one.
        #expect(await land.adapter.teardownTicketEnds == before + 2)
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
    }

    @Test("f6: an empty close set: the call returns, one destroy, no close started")
    func emptyCloseSet() async throws {
        let land = await FailingLand(connects: false)
        await land.keeper.failLandForTesting(testFailure)
        await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["finalize"])
        #expect(land.connection.entered.arrivalCount == 0)
        #expect(await land.adapter.teardownTicketEnds == 1)
    }

    @Test("f9a: the failure's close first, then a lag close: one physical close, the land's 4016")
    func failureThenLagClose() async throws {
        let land = await FailingLand()
        defer { land.connection.release.open() }
        // The lag close spawns its own Task (`endAndCloseSession`); `.syncLagClosed` is its end.
        let lagClosed = TestGate()
        lagClosed.open()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagClosed) { await lagClosed.arrive() })
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        await land.adapter.endAndCloseSessionForTesting(land.session, code: SessionClose.Code.slowConsumer)
        try #require(await lagClosed.waitForArrivals(1), "the lag close's Task finished")
        land.connection.release.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
        #expect(land.connection.entered.arrivalCount == 1, "a second physical close reached the connection")
    }

    @Test("f9b: a lag close first, then the failure: one physical close, the lag code; the land's 4016 is not sent")
    func lagCloseThenFailure() async throws {
        let land = await FailingLand()
        land.connection.release.open()
        let lagClosed = TestGate()
        lagClosed.open()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagClosed) { await lagClosed.arrive() })
        await land.adapter.endAndCloseSessionForTesting(land.session, code: SessionClose.Code.slowConsumer)
        try #require(await lagClosed.waitForArrivals(1), "the lag close's Task finished")
        await land.keeper.failLandForTesting(testFailure)
        await awaitDestroy(land.keeper, land.log)
        #expect(await land.connection.closes == [SessionClose.Code.slowConsumer])
        #expect(land.connection.entered.arrivalCount == 1, "a second physical close reached the connection")
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
    }
}

// MARK: - Rows behind a router

/// A router, its transport and one land whose adapter has no hook (the land manager is the
/// host's own, with no stop installed), so the call takes the direct branch. The session's close
/// goes through a real `WebSocketTransport` whose delegate is the router.
private struct RoutedFailingLand {
    let transport: WebSocketTransport
    let router: LandRouter<PendingInboundState>
    let container: LandContainer<PendingInboundState>
    let log: FailureLog
    let connection: RoutedContractConnection
    let session = SessionID("contract-routed")

    var adapter: TransportAdapter { container.transportAdapter }
    var keeper: LandKeeper<PendingInboundState> { container.keeper }

    static func make() async throws -> RoutedFailingLand {
        let log = FailureLog()
        let definition = Land("land-failure-routed", using: PendingInboundState.self) {
            Rules {
                OnJoin { state, _ in state.log.append("joined") }
                OnLeave { _, _ in log.append("onLeave") }
                HandleAction(PendingTagAction.self) { state, action, _ in
                    state.log.append(action.tag)
                    return PendingTagResponse(count: state.log.count)
                }
            }
            Lifetime { OnFinalize { _, _ in log.append("finalize") } }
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
            transportEncoding: .json
        )
        let router = LandRouter<PendingInboundState>( // keeper-entry: allow the rows need the router's disconnect-forward hold and their own connection; the suite runs with .joinBudgetOff
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: .json
        )
        await transport.setDelegate(router)
        let landID = LandID(landType: "land-failure-routed", instanceId: "one")
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: PendingInboundState(), metadata: [:])
        let land = RoutedFailingLand(transport: transport, router: router, container: container, log: log, connection: RoutedContractConnection())
        _ = await transport.handleConnection(sessionID: land.session, connection: land.connection, authInfo: nil)
        return land
    }

    /// The router holds its disconnect forward, so nothing but the failure's own close can have
    /// ended a session's state while a row reads it.
    func holdDisconnectForward() async -> TestGate {
        let forwarding = TestGate()
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.disconnectForwarding, arrival: 1) { await forwarding.arrive() }
            .hook)
        return forwarding
    }

    /// The join, with the flip held (pending), or answered once flipped.
    func join(flipped: Bool) async throws {
        await adapter.setJoinFlipHeldForTesting(true)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-1", landType: "land-failure-routed", landInstanceId: "one",
            playerID: "p1", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await transport.handleIncomingMessage(sessionID: session, data: join)
        #expect(await router.isJoinPending(session), "the router returned after the admission")
        await keeper.waitForInFlightWorkForTesting()
        if flipped {
            await adapter.setJoinFlipHeldForTesting(false)
            await adapter.syncNow()
            await router.waitForNoPendingFlipForTesting()
            #expect(await connection.log.waitFor { $0.contains("joinResponse") }, "the join was answered")
        }
    }

    func actionFrame(_ tag: String) throws -> Data {
        let envelope = ActionEnvelope(typeIdentifier: String(describing: PendingTagAction.self), payload: AnyCodable(PendingTagAction(tag: tag)))
        return try TransportEncodingConfig.json.makeCodec().encode(TransportMessage.action(requestID: "a-\(tag)", action: envelope))
    }

    func send(_ tag: String) async throws {
        await transport.handleIncomingMessage(sessionID: session, data: try actionFrame(tag))
    }
}

/// Records the frames and the closes the session's connection got, and runs `onClose` at each
/// close, before it records, so a row can read the adapter's state at the first close.
private final class RoutedContractConnection: WebSocketConnection, @unchecked Sendable {
    let log = EventLog()
    private let lock = NSLock()
    private var onCloseHook: (@Sendable () async -> Void)?

    func setOnClose(_ hook: (@Sendable () async -> Void)?) { lock.withLock { onCloseHook = hook } }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        if let message = try? JSONDecoder().decode(TransportMessage.self, from: data), case .joinResponse = message.payload {
            log.append("joinResponse")
        } else {
            log.append("frame")
        }
    }
    func close() async throws { await record(1000) }
    func close(with close: SessionClose) async throws { await record(close.code) }

    private func record(_ code: UInt16) async {
        let hook = lock.withLock { onCloseHook }
        await hook?()
        log.append("close:\(code)")
    }

    var closes: [String] { log.events.filter { $0.hasPrefix("close:") } }
    var frames: Int { log.events.filter { $0 == "frame" }.count }
}

/// The adapter's state as the first close found it.
private final class CloseSnapshot: @unchecked Sendable {
    typealias Seen = (ended: Bool, drain: Int?, dropped: Int)
    private let lock = NSLock()
    private var seen: Seen?
    func set(ended: Bool, drain: Int?, dropped: Int) { lock.withLock { seen = (ended, drain, dropped) } }
    var value: Seen? { lock.withLock { seen } }
}

@Suite("A failed land's closes behind a router (#1312 M3 step 1)", .timeLimit(.minutes(2)), .resolverDeadlinesOff, .joinBudgetOff)
struct LandFailureCloseRoutedContractTests {
    @Test("f4b: behind a router the close doesn't wait for the disconnect: the destroy runs while the forward is held, and the forward leaves nothing behind")
    func destroyBeforeTheForward() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: true)
        #expect(await land.adapter.isJoined(sessionID: land.session))
        await land.keeper.failLandForTesting(testFailure)
        try #require(await forwarding.waitForArrivals(1), "the router's forward started and is held")
        await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["finalize"], "the destroy handler didn't run, or ran user code after it: \(land.log.entries)")
        #expect(await land.adapter.isJoined(sessionID: land.session), "the forward had already cleared the session")
        #expect(land.connection.closes == ["close:\(SessionClose.Code.landFailed)"])
        forwarding.open()
        await land.router.waitForDisconnectForwardsForTesting()
        // After the forward: still one close, the land's user code never ran, nothing is left.
        #expect(land.connection.closes == ["close:\(SessionClose.Code.landFailed)"])
        #expect(land.log.entries == ["finalize"], "the forwarded leave ran the land's OnLeave: \(land.log.entries)")
        #expect(await !land.adapter.isJoined(sessionID: land.session))
        #expect(await !land.adapter.hasSessionTicketForTesting(land.session))
        #expect(await !land.adapter.joinEndStateForTesting(land.session).waiter)
        let bookkeeping = await land.adapter.joinBookkeepingForTesting(land.session)
        #expect(!bookkeeping.expectedAdmission && !bookkeeping.memberJoinAttempt)
    }

    @Test("f8: at the first close the session is already ended and its deferred-inbound drain is gone, its frames counted as dropped")
    func stateEndsBeforeTheFirstClose() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        let drainGate = TestGate()
        defer { forwarding.open(); drainGate.open() }
        try await land.join(flipped: false)
        for tag in ["a", "b"] { try await land.send(tag) }
        await land.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.inboundDrainDispatch, arrival: 1) { await drainGate.arrive() }.hook)
        await land.adapter.setJoinFlipHeldForTesting(false)
        await land.adapter.syncNow()
        try #require(await drainGate.waitForArrivals(1), "the drain started and is held before its first dispatch")
        // The drain holds "b" (the first one is popped at the hold); a frame sent now queues behind it.
        try await land.send("late")
        let queued = try #require(await land.adapter.inboundAfterFlipCount(land.session), "no drain to populate")
        #expect(queued == 2, "the fixture must leave two frames in the drain")
        let droppedBefore = await land.adapter.inboundDroppedForJoiningSessions
        // At the first close (the connection records before it closes), the state already ended.
        let atClose = CloseSnapshot()
        let adapter = land.adapter, session = land.session
        land.connection.setOnClose {
            let ended = await adapter.joinEndStateForTesting(session).ended
            let drain = await adapter.inboundAfterFlipCount(session)
            let dropped = await adapter.inboundDroppedForJoiningSessions
            atClose.set(ended: ended, drain: drain, dropped: dropped)
        }
        await land.adapter.landDidFail(testFailure)
        let seen = try #require(atClose.value, "the close never ran")
        #expect(seen.ended, "the session wasn't ended when its close started")
        #expect(seen.drain == nil, "the deferred-inbound drain was still there when the close started")
        #expect(seen.dropped == droppedBefore + queued, "the drain's frames weren't counted as dropped before the close")
    }

    @Test("f10: a join attempt's owed router answer is taken by the failure's close: it is present before, gone after, and no frame is sent")
    func failureTakesTheOwedAnswer() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: false)
        #expect(await land.adapter.routerAnswerOwed[land.session] != nil, "the fixture must owe the router's answer before the failure")
        let framesBefore = land.connection.frames
        await land.adapter.landDidFail(testFailure)
        // The router's disconnect forward is held, and no teardown ran: only the failure's close
        // can have taken it.
        #expect(await land.adapter.routerAnswerOwed[land.session] == nil, "the owed answer outlived the failure's close")
        #expect(land.connection.frames == framesBefore, "the close sent a frame")
        #expect(land.connection.closes == ["close:\(SessionClose.Code.landFailed)"])
    }

    @Test("f11: an inbound frame after the failure's close is dropped and counted, never dispatched")
    func inboundAfterTheCloseIsDropped() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: true)
        let droppedBefore = await land.adapter.inboundDroppedForJoiningSessions
        await land.adapter.landDidFail(testFailure)
        // A frame that isn't a sync ack (an ack is handled before the check), sent before the
        // disconnect (held) removes the mark: it goes to the adapter directly.
        await land.adapter.onMessage(try land.actionFrame("after"), from: land.session)
        #expect(await land.adapter.inboundDroppedForJoiningSessions == droppedBefore + 1, "the frame wasn't dropped and counted")
        #expect(await land.keeper.currentState().log == ["joined"], "the frame was dispatched")
    }
}

// MARK: - The join attempt's closed mark, apart from the ended-session set

/// A transport that only records its closes: no connection to lose, no liveness to refuse a
/// registration with, so the join attempt's closed mark is the one thing that can refuse it.
private actor RecordingCloseTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var closes: [String] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        closes.append("\(sessionID.rawValue):\(close.code)")
    }
    nonisolated var supportsCloseSession: Bool { true }
}

@Suite("A failed land's close marks the join attempt closed (#1312 M3 step 1)", .timeLimit(.minutes(2)))
struct LandFailureCloseJoinMarkTests {
    @Test("f12: a join admitted before the failure and not yet registered is refused by the attempt's closed mark alone, after the ended-session set evicted the session; without the failure it registers",
          arguments: [true, false])
    func theClosedMarkAloneRefusesTheJoin(failureCloses: Bool) async throws {
        let definition = Land("land-failure-mark", using: RegisterSessionTestState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let transport = RecordingCloseTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false) // keeper-entry: allow the join runs against the fixture's own adapter, with the failure close landing between the keeper's admission and the join's end
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "land-failure-mark") // keeper-entry: allow join-budget the row sets its own flip limits (no wall-clock deadline) and holds the join at the keeper's return
        await keeper.setTransport(adapter)
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        await keeper.awaitInitialization()
        // The ended-session set holds one entry, so a second ended session evicts the first.
        await adapter.setEndedSessionCapacityForTesting(1)
        let id = SessionID("mark-s"), player = PlayerID("p"), client = ClientID("c"), gate = TestGate()
        defer { gate.open() }
        await adapter.onConnect(sessionID: id, clientID: client)
        await adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await gate.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: 42,
                                        joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await gate.waitForArrivals(1), "the keeper's admission was never reached")
        try #require(await adapter.admittedNotRegisteredForTesting(id), "the join isn't admitted and unregistered")
        if failureCloses {
            await adapter.landDidFail(testFailure)
            #expect(await transport.closes == ["mark-s:\(SessionClose.Code.landFailed)"])
        }
        // Evict the session's tombstone either way: only the attempt's closed mark can refuse
        // the join now.
        await adapter.endAndCloseSessionForTesting(SessionID("mark-evictor"), code: SessionClose.Code.slowConsumer)
        try #require(await !adapter.joinEndStateForTesting(id).ended, "the fixture must leave no tombstone for the session")
        gate.open()
        let outcome = try await join.value
        if failureCloses {
            #expect(outcome == nil, "the join registered a session on a failed land")
            #expect(await keeper.entrySession(for: player) == nil, "the join's entry outlived the failure's close")
            #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        } else {
            #expect(outcome != nil, "the control join didn't register: the fixture can't tell the mark's work")
            #expect(await adapter.membershipSessionIDs(for: player) == [id])
        }
        await keeper.forceShutdown()
    }
}

#if DEBUG
// Throwaway review probes. Some expectations intentionally fail.
extension LandFailureCloseContractTests {
    @Test func probe1566AllEnded() async throws {
        let land = await FailingLand(connects: false)
        let a = SessionID("probe1566-a"), b = SessionID("probe1566-b")
        let first = RoutedContractConnection(), second = RoutedContractConnection()
        let adapter = land.adapter
        for (id, connection) in [(a, first), (b, second)] {
            _ = await land.transport.handleConnection(sessionID: id, connection: connection, authInfo: nil)
            await adapter.onConnect(sessionID: id, clientID: ClientID(id.rawValue))
        }
        let events = EventLog()
        first.setOnClose {
            if await adapter.joinEndStateForTesting(a).ended { events.append("self") }
            if await adapter.joinEndStateForTesting(b).ended { events.append("peer") }
        }
        await TransportAdapter.Review1566.$splitBatch.withValue(true) {
            await adapter.landDidFail(testFailure)
        }
        #expect(events.events.contains("self"))
        #expect(events.events.contains("peer"), "peer still live at first close")
        await land.keeper.forceShutdown()
    }

    @Test func probe1566Frame() async throws {
        let connection = RoutedContractConnection()
        let before = connection.frames
        let data = try JSONEncoder().encode(TransportMessage.joinResponse(
            requestID: "join-1", success: true, playerID: "p1", playerSlot: 1, encoding: "json"))
        try await connection.send(data, kind: .text)
        try #require(connection.log.events == ["joinResponse"])
        #expect(connection.frames == before + 1, "join response invisible to f10")
    }

    @Test func probe1566NoInitializer() async {
        let log = EventLog()
        let definition = Land("probe1566", using: RegisterSessionTestState.self) {
            Rules {}
            Lifetime { OnFinalize { _, _ in log.append("finalize") } }
        }
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        }
        await keeper.failLandForTesting(testFailure)
        await keeper.waitUntilDrained()
        await keeper.waitForDrainTaskForTesting()
        #expect(log.events.isEmpty, "finalized without eager initialization")
    }

    @Test func probe1566DrainReturn() async throws {
        for _ in 0..<30 {
            let land = await FailingLand()
            defer { land.connection.release.open() }
            await land.keeper.failLandForTesting(testFailure)
            try #require(await land.connection.entered.waitForArrivals(1))
            land.connection.release.open()
            await land.keeper.waitUntilDrained()
            try #require(land.log.events.contains("finalize"), "drain returned early after close entry")
        }
    }
}

extension LandFailureCloseRoutedContractTests {
    @Test func probe1566MC5b() async throws {
        try await TransportAdapter.Review1566.$skipMark.withValue(true) {
            try await TakeoverRetiresOldSessionTests().stateTwoClose(site: "failure")
            try await LandFailureCloseJoinMarkTests().theClosedMarkAloneRefusesTheJoin(failureCloses: false)
            try await LandFailureCloseJoinMarkTests().theClosedMarkAloneRefusesTheJoin(failureCloses: true)
        }
    }

    @Test func probe1566ForwardCycle() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: true)
        let adapter = land.adapter, router = land.router
        // Model a regression that joins the forward before returning to the drain.
        await adapter.setLandFailureHook {
            await adapter.closeSessionsForLandFailure(testFailure)
            await router.waitForDisconnectForwardsForTesting()
            return true
        }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await forwarding.waitForArrivals(1))
        // Bound the wait outside the drain, so the test can release the forward.
        let finished = await land.log.waitFor("finalize")
        forwarding.open()
        await awaitDestroy(land.keeper, land.log)
        #expect(finished, "finalize blocked on the test's forward gate")
    }
}
#endif
