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

/// Waits until the land's destroy handler ran and the drain's task ended (the teardown
/// included). The destroy handler's own log entry is waited for first, bounded and required, so
/// a regression that parks the destroy unwinds through the caller's gate-opening `defer` instead
/// of hanging in `waitUntilDrained`, which has no bound and ignores cancellation.
private func awaitDestroy(_ keeper: LandKeeper<some StateNodeProtocol>, _ log: FailureLog, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try #require(await log.waitFor { $0.contains("finalize") }, "the destroy handler never ran", sourceLocation: sourceLocation)
    await keeper.waitUntilDrained()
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
        // Initialized before the failure, so the failure lands on a started keeper. The contract
        // is narrower than "a land that fails first skips its destroy handlers": the drain skips
        // them only when a required initialization never applied (`initializationApplied ||
        // behavior.ops.initialize == nil`, KeeperDrainFlow:173-174). This land has no
        // `OnInitialize`, so it would finalize either way; the rows' stability comes from waiting
        // on the handler's log entry, not from this step.
        await keeper.stepTickOnce() // keeper-entry: allow start the keeper before it fails, so the failure lands on a started keeper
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
        try await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
    }

    /// #1563, red by design until the fix: the close set is read once, so a session that
    /// connects after that read (the gate already closed) is never closed with 4016.
    @Test("f12 (#1563): a session that connects after the close set was read is closed with 4016 and not held")
    func lateConnectAfterTheSetReadIsClosed() async throws {
        let land = await FailingLand()
        let late = HeldCloseConnection(log: FailureLog())
        let lateSession = SessionID("contract-late-after-read")
        late.release.open()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started: the set was read")
        _ = await land.transport.handleConnection(sessionID: lateSession, connection: late, authInfo: nil)
        await land.adapter.onConnect(sessionID: lateSession, clientID: ClientID("contract-late-after-read-c"))
        #expect(await !land.adapter.isConnected(sessionID: lateSession), "the failed adapter holds the late session")
        land.connection.release.open()
        try await awaitDestroy(land.keeper, land.log)
        let lateCloses = await late.closes
        #expect(lateCloses == [SessionClose.Code.landFailed], "the late session's closes: \(lateCloses)")
    }

    /// #1569: closing a failed direct join must not wait on its own disconnect.
    @Test("f15d: a direct join held before its answer returns and closes once with 4016")
    func directJoinHeldAcrossFailure() async throws {
        let land = await FailingLand()
        await land.adapter.trackDetachedClosesForTesting()
        let late = HeldCloseConnection(log: FailureLog())
        let session = SessionID("contract-late-direct")
        late.release.open()
        let held = TestGate()
        defer { held.open(); land.connection.release.open() }
        _ = await land.transport.handleConnection(sessionID: session, connection: late, authInfo: nil)
        await land.transport.setDelegate(land.adapter)
        let generation = try #require(await land.transport.connectionGeneration(for: session))
        await land.adapter.setJoinFlipHeldForTesting(true)
        await land.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await held.arrive() })
        let join = Task {
            try await land.adapter.performJoin( // keeper-entry: allow the adapter must receive the close's disconnect
                playerSession: PlayerSession(playerID: "p-direct"), clientID: ClientID("c-direct"),
                sessionID: session, authInfo: nil, connectionGeneration: generation,
                joinResponse: testJoinResponseBuilder(landID: "land-failure-close"))
        }
        try #require(await held.waitForArrivals(1))
        await land.keeper.failLandForTesting(testFailure)
        try #require(land.adapter.outputGate.isClosed)
        held.open()
        try #require(await withinHangBound { _ = await join.result }, "the close waited on the held join")
        land.connection.release.open()
        await land.adapter.waitForDetachedClosesForTesting()
        try await awaitDestroy(land.keeper, land.log)
        #expect(await !land.adapter.isJoined(sessionID: session))
        #expect(await late.closes == [SessionClose.Code.landFailed])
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
        try await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["hook-end", "finalize"])
        #expect(land.connection.entered.arrivalCount == 0, "the adapter closed a session the host's stop had closed")
        #expect(await land.connection.closes.isEmpty)
    }

    /// #1563: one rule for both branches. On the host branch (hook true) the adapter closes
    /// nothing itself, so a session that connects while the host's stop runs would stay open;
    /// the door closes it once, and the host's close of the instance's sessions by ID (modeled
    /// by the hook) finds no connection left to close a second time.
    @Test("f14 (#1563): the host branch (hook true): a session that connects while the host's stop runs is closed once with 4016; the host's close adds no second close")
    func hostBranchLateConnectIsClosedOnce() async throws {
        let land = await FailingLand()
        let late = HeldCloseConnection(log: FailureLog())
        let lateSession = SessionID("contract-host-late")
        late.release.open()
        land.connection.release.open()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        defer { hookRelease.open() }
        let transport = land.transport
        await land.adapter.setLandFailureHook {
            await hookEntered.arrive()
            await hookRelease.arrive()
            await transport.closeSession(lateSession, with: .landFailed, generation: nil)
            return true
        }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        _ = await land.transport.handleConnection(sessionID: lateSession, connection: late, authInfo: nil)
        await land.adapter.onConnect(sessionID: lateSession, clientID: ClientID("contract-host-late-c"))
        #expect(await !land.adapter.isConnected(sessionID: lateSession), "the failed adapter holds the late session")
        #expect(late.entered.arrivalCount == 1, "the late session wasn't closed when it connected")
        hookRelease.open()
        try await awaitDestroy(land.keeper, land.log)
        let lateCloses = await late.closes
        #expect(lateCloses == [SessionClose.Code.landFailed], "the late session's closes: \(lateCloses)")
        #expect(late.entered.arrivalCount == 1, "a second physical close reached the late connection")
        #expect(land.connection.entered.arrivalCount == 0, "the adapter closed a session the host's stop owns")
    }

    /// #1569: the door with the adapter as the transport's delegate. The transport calls
    /// `onConnect` itself, after it stored the connection, and the door's close runs the
    /// session's disconnect back through the adapter.
    @Test("f12d (#1563): with the adapter as the transport's delegate, a session that connects after the close set was read is closed once with 4016 and not held")
    func lateConnectWithTheAdapterAsDelegate() async throws {
        let land = await FailingLand()
        await land.transport.setDelegate(land.adapter)
        let late = HeldCloseConnection(log: FailureLog())
        let lateSession = SessionID("contract-late-after-read-d")
        late.release.open()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started: the set was read")
        let transport = land.transport
        let connected = await withinHangBound { _ = await transport.handleConnection(sessionID: lateSession, connection: late, authInfo: nil) }
        try #require(connected, "the late connection's onConnect never returned")
        #expect(await !land.adapter.isConnected(sessionID: lateSession), "the failed adapter holds the late session")
        land.connection.release.open()
        try await awaitDestroy(land.keeper, land.log)
        let lateCloses = await late.closes
        #expect(lateCloses == [SessionClose.Code.landFailed], "the late session's closes: \(lateCloses)")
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
        try await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["hook-end", "close-start", "close-end", "finalize"])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
    }

    /// #1563 changed this row: before, a session that connected while the hook was held got
    /// into the fallback's close set (read after the hook). The gate closes before the hook
    /// runs, so the session is now closed at the door with 4016 when it connects, and the
    /// fallback's set, read after the hook, doesn't hold it: one close.
    @Test("f3b (#1563): a session that connects while the hook is held is closed at the door with 4016, once; the fallback closes only the session it held")
    func connectWhileTheHookIsHeldIsClosedAtTheDoor() async throws {
        let land = await FailingLand()
        let late = HeldCloseConnection(log: land.log)
        late.release.open()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        defer { hookRelease.open(); land.connection.release.open() }
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); return false }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        _ = await land.transport.handleConnection(sessionID: SessionID("contract-late"), connection: late, authInfo: nil)
        await land.adapter.onConnect(sessionID: SessionID("contract-late"), clientID: ClientID("contract-late-c"))
        #expect(late.entered.arrivalCount == 1, "the late session wasn't closed when it connected")
        #expect(await !land.adapter.isConnected(sessionID: SessionID("contract-late")), "the failed adapter holds the late session")
        hookRelease.open()
        try #require(await land.connection.entered.waitForArrivals(1), "the first session's close started")
        land.connection.release.open()
        try await awaitDestroy(land.keeper, land.log)
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
        #expect(await late.closes == [SessionClose.Code.landFailed])
        #expect(late.entered.arrivalCount == 1, "the fallback closed the late session a second time")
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
        try await awaitDestroy(land.keeper, land.log)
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
        try await awaitDestroy(land.keeper, land.log)
        // The keeper's own teardown is the second one.
        #expect(await land.adapter.teardownTicketEnds == before + 2)
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
    }

    @Test("f6: an empty close set: the call returns, one destroy, no close started")
    func emptyCloseSet() async throws {
        let land = await FailingLand(connects: false)
        await land.keeper.failLandForTesting(testFailure)
        try await awaitDestroy(land.keeper, land.log)
        #expect(land.log.entries == ["finalize"])
        #expect(land.connection.entered.arrivalCount == 0)
        #expect(await land.adapter.teardownTicketEnds == 1)
    }

    #if DEBUG  // `endAndCloseSessionForTesting` exists in debug builds only.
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
        try await awaitDestroy(land.keeper, land.log)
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
        try await awaitDestroy(land.keeper, land.log)
        #expect(await land.connection.closes == [SessionClose.Code.slowConsumer])
        #expect(land.connection.entered.arrivalCount == 1, "a second physical close reached the connection")
        #expect(land.log.entries == ["close-start", "close-end", "finalize"])
    }
    #endif
}

// MARK: - One step, one owed command

/// Calls the failure's close from the adapter's own actor and logs its return in the segment it
/// returned in. The close's task needs that actor to start, so a call that doesn't wait for it
/// always logs "returned" before the first "close-start": no timing decides it.
private func failOnTheAdapter(_ adapter: isolated TransportAdapter, _ log: FailureLog) async {
    await adapter.landDidFail(testFailure)
    log.append("returned")
}

@Suite("A failed land's closes are decided in one step and owed as one command (#1312 M3 step 2)", .timeLimit(.minutes(2)))
struct LandFailureCloseCommandTests {
    @Test("g1: at the first close's hold every session of the set is ended, by one command")
    func everySessionIsEndedAtTheFirstClose() async throws {
        let land = await FailingLand()
        let port = AdapterTestPort(adapter: land.adapter)
        let second = HeldCloseConnection(log: FailureLog()), secondSession = SessionID("contract-s2")
        defer { land.connection.release.open(); second.release.open() }
        _ = await land.transport.handleConnection(sessionID: secondSession, connection: second, authInfo: nil)
        await land.adapter.onConnect(sessionID: secondSession, clientID: ClientID("contract-c2"))
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the first session's close started")
        for session in [land.session, secondSession] {
            #expect(await land.adapter.isEnded(session), "\(session) isn't ended at the first close")
            #expect(await land.adapter.isInboundClosed(session), "\(session)'s inbound is open at the first close")
        }
        #expect(await port.landFailureCloses == 1)
        #expect(await second.entered.waitForArrivals(1), "the second close waited for the first")
        land.connection.release.open()
        second.release.open()
        try await awaitDestroy(land.keeper, land.log)
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
        #expect(await second.closes == [SessionClose.Code.landFailed])
        #expect(await port.landFailureCloses == 1)
    }

    /// Who waits for the closes: a direct call, whose return is logged on the adapter's actor, or
    /// the land's own failure, whose destroy handler is logged.
    enum Waiter: String, CaseIterable { case call = "returned", destroy = "finalize" }

    @Test("g2: with two closes held, neither the call's return nor the destroy comes until the last close returned, and no task is left behind", arguments: Waiter.allCases)
    func theCallWaitsForEveryClose(waiter: Waiter) async throws {
        let land = await FailingLand()
        let port = AdapterTestPort(adapter: land.adapter)
        // Both closes write to the land's log, so its order shows which of them the wait covers.
        let second = HeldCloseConnection(log: land.log), secondSession = SessionID("contract-s2")
        defer { land.connection.release.open(); second.release.open() }
        _ = await land.transport.handleConnection(sessionID: secondSession, connection: second, authInfo: nil)
        await land.adapter.onConnect(sessionID: secondSession, clientID: ClientID("contract-c2"))
        let call: Task<Void, Never>?
        switch waiter {
        case .call: call = Task { [adapter = land.adapter, log = land.log] in await failOnTheAdapter(adapter, log) }
        case .destroy:
            call = nil
            await land.keeper.failLandForTesting(testFailure)
        }
        try #require(await land.connection.entered.waitForArrivals(1), "the first 4016 close started")
        try #require(await second.entered.waitForArrivals(1), "the second 4016 close started")
        #expect(land.log.entries == ["close-start", "close-start"], "the wait ended while both closes were held")
        #expect(await port.landFailureCloseTasks == 0, "the waiting call didn't take its task")

        land.connection.release.open()
        try #require(await land.log.waitFor { $0.contains("close-end") }, "the first close never ended")
        // Lets a wait that ended with the first close show itself: its way to the log is a few
        // jobs. Each round queues a new job behind those already queued, where a plain call to an
        // idle actor would run in place and pass them. A correct wait can't end here, so the
        // number of rounds can't make this row fail.
        for _ in 0..<500 {
            await Task { [adapter = land.adapter, session = land.session] in _ = await adapter.isEnded(session) }.value
        }
        #expect(land.log.entries == ["close-start", "close-start", "close-end"], "the wait ended while the second close was held")

        second.release.open()
        switch waiter {
        case .call:
            let running = try #require(call)
            try #require(await withinHangBound { await running.value }, "the call never returned")
        case .destroy: try await awaitDestroy(land.keeper, land.log)
        }
        #expect(land.log.entries == ["close-start", "close-start", "close-end", "close-end", waiter.rawValue])
        #expect(await land.connection.closes == [SessionClose.Code.landFailed])
        #expect(await second.closes == [SessionClose.Code.landFailed])
        await land.keeper.forceShutdown()
    }

    @Test("g3: the host closed the sessions (hook true): no failure step, nothing ended by it")
    func hookTrueMakesNoStep() async throws {
        let land = await FailingLand()
        let port = AdapterTestPort(adapter: land.adapter)
        let entered = TestGate(), release = TestGate()
        entered.open()
        land.connection.release.open()
        defer { release.open() }
        await land.adapter.setLandFailureHook { await entered.arrive(); await release.arrive(); return true }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await entered.waitForArrivals(1), "the hook started")
        #expect(await port.landFailureCloses == 0)
        #expect(await !land.adapter.isEnded(land.session), "the session was ended while the host's hook ran")
        release.open()
        try await awaitDestroy(land.keeper, land.log)
        #expect(await port.landFailureCloses == 0)
    }

    @Test("g4: an empty close set owes no command")
    func emptySetOwesNothing() async throws {
        let land = await FailingLand(connects: false)
        let port = AdapterTestPort(adapter: land.adapter)
        await land.keeper.failLandForTesting(testFailure)
        try await awaitDestroy(land.keeper, land.log)
        #expect(await port.landFailureCloseLaunches == 0, "a command ran for an empty set")
        #expect(await port.landFailureCloses == 0)
        #expect(await port.landFailureCloseTasks == 0)
    }

    @Test("g5: the adapter settles while a failure's close is held: the close isn't its own work")
    func settlesWhileACloseIsHeld() async throws {
        let land = await FailingLand()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        #expect(await AdapterTestPort(adapter: land.adapter).settle(within: .seconds(10)) == .settled)
        #expect(land.log.entries == ["close-start"], "control: the close isn't held any more")
        land.connection.release.open()
        try await awaitDestroy(land.keeper, land.log)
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

    /// `definition`: the land to build, for a row that needs its own; nil, the suite's.
    static func make(_ custom: ((FailureLog) -> LandDefinition<PendingInboundState>)? = nil) async throws -> RoutedFailingLand {
        let log = FailureLog()
        let definition = custom?(log) ?? Land("land-failure-routed", using: PendingInboundState.self) {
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
            #expect(await connection.log.waitFor { $0.contains("send:joinResponse") }, "the join was answered")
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
            log.append("send:joinResponse")
        } else {
            log.append("send:frame")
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
    /// Every send the connection got, a join response included; the closes are counted apart.
    var sends: Int { log.events.filter { $0.hasPrefix("send:") }.count }
}

/// The adapter's state as the first physical close found it. The first observation wins and a
/// later close can't overwrite it, so it is what the first close saw.
private final class CloseSnapshot: @unchecked Sendable {
    typealias Seen = (bothEnded: Bool, drain: Int?, dropped: Int)
    private let lock = NSLock()
    private var seen: Seen?
    func setIfFirst(bothEnded: Bool, drain: Int?, dropped: Int) { lock.withLock { if seen == nil { seen = (bothEnded, drain, dropped) } } }
    var value: Seen? { lock.withLock { seen } }
}

/// Runs the call off the test and bounds the wait for its return, so a regression that makes it
/// wait on the router's held disconnect forward fails here (the caller's `defer` opens the
/// forward) instead of closing a cycle: test, call, close, forward, the test's gate.
private func failThroughTheCall(_ adapter: TransportAdapter, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let returned = TestGate()
    returned.open()
    Task {
        await adapter.landDidFail(testFailure)
        await returned.arrive()
    }
    try #require(await returned.waitForArrivals(1), "landDidFail didn't return while the router's forward was held", sourceLocation: sourceLocation)
}

@Suite("A failed land's closes behind a router (#1312 M3 step 1)", .timeLimit(.minutes(2)), .resolverDeadlinesOff, .joinBudgetOff)
struct LandFailureCloseRoutedContractTests {
    /// #1563 probe: can a router join reach its bind (`joinEndBind`) after the close set was
    /// read, with its session outside that set? The join is held after the transport's answer,
    /// before its bind; the land fails; the first session's close shows the set was read; then
    /// the bind runs. Whatever the path, the late session ends closed once with 4016, not bound.
    @Test("f15 (#1563): a router join held before its bind while the land fails ends closed once with 4016 and not bound")
    func routerJoinBindAfterTheSetRead() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        let closeEntered = TestGate(), closeRelease = TestGate(), bindHeld = TestGate()
        closeEntered.open()
        bindHeld.open()
        let bindRelease = TestGate()
        defer { closeRelease.open(); forwarding.open(); bindRelease.open() }
        try await land.join(flipped: true)
        await land.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinAnswerStep, arrival: 1) { await bindHeld.arrive(); await bindRelease.arrive() }
            .hook)
        let late = RoutedContractConnection()
        let lateSession = SessionID("contract-routed-late-join")
        _ = await land.transport.handleConnection(sessionID: lateSession, connection: late, authInfo: nil)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-late", landType: "land-failure-routed", landInstanceId: "one",
            playerID: "p-late", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        let transport = land.transport
        let joining = Task { await transport.handleIncomingMessage(sessionID: lateSession, data: join) }
        defer { joining.cancel() }
        try #require(await bindHeld.waitForArrivals(1), "the late join never reached its bind")
        let connectedBeforeFailure = await land.adapter.isConnected(sessionID: lateSession)
        land.connection.setOnClose { await closeEntered.arrive(); await closeRelease.arrive() }
        await land.keeper.failLandForTesting(testFailure)
        try #require(await closeEntered.waitForArrivals(1), "the first session's 4016 close started: the set was read")
        let endedAtRead = await land.adapter.joinEndStateForTesting(lateSession).ended
        print("PROBE1563-f15 connectedBeforeFailure=\(connectedBeforeFailure) endedAtSetRead=\(endedAtRead)")
        bindRelease.open()
        closeRelease.open()
        try #require(await withinHangBound { await joining.value }, "the late join never returned")
        try await awaitDestroy(land.keeper, land.log)
        #expect(await !land.adapter.isJoined(sessionID: lateSession), "the failed adapter bound the late join")
        #expect(late.closes == ["close:\(SessionClose.Code.landFailed)"], "the late session's closes: \(late.closes)")
    }
    /// As in f10 the failure close owns the answer. No successful response may follow it.
    @Test("f15t: a routed join held past destroy loses its ticket and closes once with 4016", .callsOnly("the destroy's teardown takes the reply first, so the session is bound; by mail: MailedJoinPathTests › replyWaitsAtTheLandsEnd"))
    func routerJoinHeldPastDestroy() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        let held = TestGate()
        defer { forwarding.open(); held.open() }
        try await land.join(flipped: true)
        await land.adapter.setJoinFlipHeldForTesting(true)
        await land.adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await held.arrive() })
        let late = RoutedContractConnection()
        let session = SessionID("contract-late-destroy")
        _ = await land.transport.handleConnection(sessionID: session, connection: late, authInfo: nil)
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-late", landType: "land-failure-routed", landInstanceId: "one",
            playerID: "p-late", deviceID: nil, metadata: StateUpdateFeature.joinMetadata))
        let join = Task { await land.transport.handleIncomingMessage(sessionID: session, data: frame) }
        try #require(await held.waitForArrivals(1))
        try #require(await land.adapter.owedRouterAnswer(of: session) != nil)
        await land.keeper.failLandForTesting(testFailure)
        try await awaitDestroy(land.keeper, land.log)
        #expect(await land.adapter.teardownTicketEnds >= 1)
        held.open()
        try #require(await withinHangBound { await join.value })
        #expect(await !land.adapter.isJoined(sessionID: session))
        #expect(await land.adapter.owedRouterAnswer(of: session) == nil)
        #expect(late.sends == 0)
        #expect(late.closes == ["close:\(SessionClose.Code.landFailed)"])
    }


    @Test("f4b: behind a router the close doesn't wait for the disconnect: the destroy runs while the forward is held, and the forward leaves nothing behind")
    func destroyBeforeTheForward() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: true)
        #expect(await land.adapter.isJoined(sessionID: land.session))
        await land.keeper.failLandForTesting(testFailure)
        try #require(await forwarding.waitForArrivals(1), "the router's forward started and is held")
        try await awaitDestroy(land.keeper, land.log)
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

    @Test("f8: at the first physical close every session is already ended, and the deferred-inbound drain is gone, its frames counted as dropped")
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
        // A second session, connected and not joined, is in the close set too: a regression that
        // ends and closes the sessions one at a time ends only the first one's state before the
        // first close.
        let peer = SessionID("contract-peer"), peerConnection = RoutedContractConnection()
        _ = await land.transport.handleConnection(sessionID: peer, connection: peerConnection, authInfo: nil)
        await land.adapter.onConnect(sessionID: peer, clientID: ClientID("contract-peer-c"))
        // At the first physical close of either connection (each records before it closes), read
        // both sessions' ended marks; the first observation is kept.
        let atClose = CloseSnapshot()
        let adapter = land.adapter, session = land.session
        let observe: @Sendable () async -> Void = {
            let first = await adapter.joinEndStateForTesting(session).ended
            let second = await adapter.joinEndStateForTesting(peer).ended
            let drain = await adapter.inboundAfterFlipCount(session)
            let dropped = await adapter.inboundDroppedForJoiningSessions
            atClose.setIfFirst(bothEnded: first && second, drain: drain, dropped: dropped)
        }
        land.connection.setOnClose(observe)
        peerConnection.setOnClose(observe)
        try await failThroughTheCall(land.adapter)
        let seen = try #require(atClose.value, "the close never ran")
        #expect(peerConnection.closes == ["close:\(SessionClose.Code.landFailed)"], "the second session wasn't closed")
        #expect(seen.bothEnded, "a session wasn't ended when the first close started")
        #expect(seen.drain == nil, "the deferred-inbound drain was still there when the close started")
        #expect(seen.dropped == droppedBefore + queued, "the drain's frames weren't counted as dropped before the close")
    }

    @Test("f10: a join attempt's owed router answer is taken by the failure's close: it is present before, gone after, and no frame is sent")
    func failureTakesTheOwedAnswer() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: false)
        #expect(await land.adapter.owedRouterAnswer(of: land.session) != nil, "the fixture must owe the router's answer before the failure")
        await land.adapter.waitForOutboundIdleForTesting()
        await land.transport.flushSessionQueues()
        let sendsBefore = land.connection.sends
        try await failThroughTheCall(land.adapter)
        // The router's disconnect forward is held, and no teardown ran: only the failure's close
        // can have taken it.
        #expect(await land.adapter.owedRouterAnswer(of: land.session) == nil, "the owed answer outlived the failure's close")
        // Every send counts, a join response included, read once the outbound work settled.
        await land.adapter.waitForOutboundIdleForTesting()
        await land.transport.flushSessionQueues()
        #expect(land.connection.sends == sendsBefore, "the close sent a frame or a join response")
        #expect(land.connection.closes == ["close:\(SessionClose.Code.landFailed)"])
    }

    @Test("f11: an inbound frame after the failure's close is dropped and counted, never dispatched")
    func inboundAfterTheCloseIsDropped() async throws {
        let land = try await RoutedFailingLand.make()
        let forwarding = await land.holdDisconnectForward()
        defer { forwarding.open() }
        try await land.join(flipped: true)
        let droppedBefore = await land.adapter.inboundDroppedForJoiningSessions
        try await failThroughTheCall(land.adapter)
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
    #if DEBUG  // `endAndCloseSessionForTesting` exists in debug builds only.
    @Test("f12: a join admitted before the failure, its flip held, is refused by the attempt's closed mark alone, after the ended-session set evicted the session; without the failure it registers",
          .callsOnly("landDidFail is an entry and takes the reply first, so the join is bound; by mail: MailedJoinPathTests › replyWaitsAtTheLandsEnd (permanent)"), arguments: [true, false])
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
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it admitted and unflipped when the failure's close comes. The hold
        // stands for a production state: the admission step's sync phase deferred by the writer's
        // back-pressure (`setWriterBackPressureOverrideForTesting`) leaves the join admitted,
        // registered and unflipped at the keeper's return, and the failure's close then refuses
        // it the same way (a throwaway run of this row with the back-pressure and no hold).
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await gate.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: 42,
                                        joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await gate.waitForArrivals(1), "the keeper's admission was never reached")
        // Since 1c-2b the admission's step registers an attached keeper's join, so "admitted, not
        // yet registered" is "admitted, its flip held": the end hasn't run.
        try #require(await adapter.isJoining(id), "the join isn't admitted with its flip held")
        if failureCloses {
            await adapter.landDidFail(testFailure)
            #expect(await transport.closes == ["mark-s:\(SessionClose.Code.landFailed)"])
        }
        // Evict the session's tombstone either way: only the attempt's closed mark can refuse
        // the join now.
        await adapter.endAndCloseSessionForTesting(SessionID("mark-evictor"), code: SessionClose.Code.slowConsumer)
        try #require(await !adapter.joinEndStateForTesting(id).ended, "the fixture must leave no tombstone for the session")
        // The control lifts the hold so its join flips; the failed land's join keeps it, so its
        // end meets the closed mark unflipped, as the row means.
        if !failureCloses { await adapter.setJoinFlipHeldForTesting(false) }
        gate.open()
        let outcome = try await join.value
        // The leave by generation is an owed call of the join's answer: wait for it before reading
        // the keeper (the implicit-order sweep's owed-call delay, #1596).
        try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
        if failureCloses {
            #expect(outcome == nil, "the join registered a session on a failed land: \(String(describing: outcome))")
            #expect(await keeper.entrySession(for: player) == nil, "the join's entry outlived the failure's close")
            #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        } else {
            #expect(outcome != nil, "the control join didn't register: the fixture can't tell the mark's work")
            #expect(await adapter.membershipSessionIDs(for: player) == [id])
        }
        await keeper.forceShutdown()
    }
    #endif
}

// MARK: - A leave held at the keeper when the land fails

@PlainData
private struct FailureLeaveHoldOutput: ResolverOutput {}

/// Holds the OnLeave resolver of a session registered here.
private enum FailureLeaveHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

private struct FailureLeaveHoldResolver: ContextResolver {
    typealias Output = FailureLeaveHoldOutput
    static func resolve(ctx: ResolverContext) async throws -> FailureLeaveHoldOutput {
        if let gate = FailureLeaveHold.gates.registeredGate(ctx.sessionID) { await gate.arrive() }
        return FailureLeaveHoldOutput()
    }
}

/// #1763. The adapter without a host's hook closes its sessions itself, and a close waits for its
/// session's disconnect. The host's rows are in `GracefulShutdownTests` (`FailedLandHeldLeaveTests`).
@Suite("A failed land's closes while a leave is held at the keeper (#1763)", .timeLimit(.minutes(2)), .resolverDeadlinesOff, .joinBudgetOff)
struct LandFailureCloseHeldLeaveTests {
    /// Who the transport tells of a disconnect: the router, which forwards it in its own task,
    /// or the adapter itself, whose disconnect the close awaits.
    enum Delegate: CaseIterable { case router, adapter }
    /// Where the leave is held: at the keeper's entry, or in the land's OnLeave resolver.
    enum HeldAt: CaseIterable { case entry, resolver }

    private static func definition(_ log: FailureLog) -> LandDefinition<PendingInboundState> {
        Land("land-failure-routed", using: PendingInboundState.self) {
            Rules {
                OnJoin { state, _ in state.log.append("joined") }
                OnLeave(resolvers: FailureLeaveHoldResolver.self) { _, _, _ in log.append("onLeave") }
            }
            Lifetime { OnFinalize { _, _ in log.append("finalize") } }
        }
    }

    /// The end comes before the host's hook: a stop the hook waits for may itself wait for a leave.
    @Test("the membership has ended when the failure hook is entered")
    func membershipEndsBeforeTheHook() async throws {
        let land = await FailingLand()
        let port = AdapterTestPort(adapter: land.adapter)
        let entered = TestGate(), release = TestGate()
        entered.open()
        defer { release.open(); land.connection.release.open() }
        await land.adapter.setLandFailureHook { await entered.arrive(); await release.arrive(); return true }
        #expect(await !port.membershipEnded)
        await land.keeper.failLandForTesting(testFailure)
        try #require(await entered.waitForArrivals(1), "the hook was entered")
        #expect(await port.membershipEnded, "the hook runs before the membership's end")
        release.open()
        try await awaitDestroy(land.keeper, land.log)
        #expect(await port.membershipEndSteps == 1)
    }

    @Test("a leave held when the land fails: the other sessions are closed with 4016 and the land is destroyed without waiting for it, and once it ends nothing of it is left",
          arguments: Delegate.allCases, HeldAt.allCases)
    func otherSessionsCloseWhileALeaveIsHeld(delegate: Delegate, heldAt: HeldAt) async throws {
        let land = try await RoutedFailingLand.make(Self.definition)
        let port = AdapterTestPort(adapter: land.adapter)
        // Fresh IDs: the resolver's gate is found by session. The fixture's own session is one
        // of those that stay.
        try await land.join(flipped: true)
        let leaver = FailureLeaveHold.gates.fresh { SessionID("held-leave-\($0)") }
        let resolverGate = FailureLeaveHold.gates.gate(leaver)
        let leave = heldAt == .resolver ? resolverGate : TestGate()
        if heldAt == .entry { resolverGate.open() }
        defer { leave.open() }
        let gone = RoutedContractConnection(), second = RoutedContractConnection()
        for (session, player, connection) in [(leaver, "p-leaver", gone), (SessionID("contract-second"), "p-second", second)] {
            _ = await land.transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
            let join = try JSONEncoder().encode(TransportMessage.join(
                requestID: "join-\(player)", landType: "land-failure-routed", landInstanceId: "one",
                playerID: player, deviceID: nil, metadata: StateUpdateFeature.joinMetadata))
            await land.transport.handleIncomingMessage(sessionID: session, data: join)
            await land.keeper.waitForInFlightWorkForTesting()
            await land.adapter.syncNow()
            await land.router.waitForNoPendingFlipForTesting()
            try #require(await connection.log.waitFor { $0.contains("send:joinResponse") }, "control: \(player) never joined")
        }
        if delegate == .adapter { await land.transport.setDelegate(land.adapter) }
        if heldAt == .entry {
            await land.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        }
        let noticed = TestGate()
        noticed.open()
        await land.adapter.installHolds(HoldRegistry.at(.landFailureClose) { await noticed.arrive() })

        let transport = land.transport
        let leaving = Task { await transport.handleDisconnection(sessionID: leaver) }
        try #require(await leave.waitForArrivals(1), "control: the leave never reached its hold")
        // By mail a leave takes no land lane; the caller below says that it is out.
        if land.adapter.membershipChannel == .calls {
            guard case .leaving? = await land.adapter.membershipLanesForTesting().land.owner else {
                Issue.record("control: the held leave doesn't own the land lane")
                return
            }
        }
        let slots = await port.outstandingDisconnectSlots()
        #expect(await port.answers(of: slots) == ["pending"], "control: the leaver's caller isn't waiting")

        await land.keeper.failLandForTesting(testFailure)
        // (a) while the leave is held.
        let code = "close:\(SessionClose.Code.landFailed)"
        #expect(await noticed.waitForArrivals(1), "the keeper didn't tell the adapter while the leave was held")
        // Together: a red row waits out one hang bound, not two, and still gets to (b).
        async let firstClosed = land.connection.log.waitFor { $0.contains(code) }
        async let secondClosed = second.log.waitFor { $0.contains(code) }
        let closed = await (first: firstClosed, second: secondClosed)
        #expect(closed.first && closed.second, "a session's 4016 waited for the held leave: \(closed)")
        // (b) still held: the land is destroyed and the leaver's caller has its one answer.
        let destroyed = await withinHangBound { _ = try? await awaitDestroy(land.keeper, land.log) }
        #expect(destroyed && land.log.entries == ["finalize"], "the destroy waited for the held leave: \(land.log.entries)")
        #expect(await port.answers(of: slots) == ["ended"], "the leaver's caller waits for the held leave")
        let whileHeld = "answers \(await port.answers(of: slots)), lanes \(await land.adapter.membershipLanesForTesting()), log \(land.log.entries)"
        #expect(leave.arrivalCount == 1)

        // (c) once the leave ends: nothing of it is left, and nothing more runs.
        leave.open()
        try await awaitDestroy(land.keeper, land.log)
        #expect(await withinHangBound { await leaving.value }, "the leaver's disconnect never returned; while held: \(whileHeld)")
        #expect(await withinHangBound { await land.router.waitForDisconnectForwardsForTesting() }, "a forwarded disconnect never returned; while held: \(whileHeld)")
        #expect(await withinHangBound { await port.waitForEndsAnswered() }, "a leave's owed work never ended; while held: \(whileHeld)")
        #expect(await !port.answers(of: slots).contains("pending"), "the leaver's caller has no answer; while held: \(whileHeld)")
        #expect(await port.disconnectAnswers.isEmpty, "a disconnect's caller is still waiting; while held: \(whileHeld)")
        #expect(await land.adapter.membershipLanesForTesting().allFree)
        #expect(land.connection.closes == [code])
        #expect(second.closes == [code])
        #expect(gone.closes.isEmpty, "the leaver's connection had ended already: \(gone.closes)")
        #expect(land.log.entries.filter { $0 == "finalize" }.count == 1)
    }
}
