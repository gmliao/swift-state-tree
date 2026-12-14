// P3 (M3 plan rev 1): today's contract that M3's characterization rows pin, "completion, not
// acceptance" (Codex M7). The keeper awaits `landDidFail`, then runs its destroy handlers; the
// call returns once the closes completed. Rev 1 (Codex M4): the witness is the land's own
// OnFinalize handler (a destroy handler, run after the notice), logged in order with the held
// close's and the hook's ends, not a counter the teardown bumps. Each blocked path is cleaned up.
// Copied to Tests/SwiftStateTreeTransportTests/ProbeM3HeldClose.swift by
// P3-held-close-vs-destroy.sh, run with `swift test --filter ProbeM3HeldClose`, then removed.
// Each test prints one PROBE line. The adapter is the keeper's transport, so the failure
// teardown reaches `landDidFail` through it, as in production.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ entry: String) { lock.withLock { stored.append(entry) } }
    var entries: [String] { lock.withLock { stored } }
}

/// A connection whose close can be held; `entered` counts the closes that started, and the log
/// gets "close-end" once the hold is released.
private actor ProbeHeldCloseConnection: WebSocketConnection {
    private(set) var closes: [UInt16] = []
    let entered = TestGate()
    let release = TestGate()
    private let log: ProbeLog

    init(log: ProbeLog) { self.log = log; entered.open() }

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

private struct ProbeFailureLand {
    let keeper: LandKeeper<RegisterSessionTestState>
    let adapter: TransportAdapter
    let transport: WebSocketTransport
    let log = ProbeLog()
    let connection: ProbeHeldCloseConnection
    let session = SessionID("probe-s")

    init(connects: Bool = true) async {
        let log = self.log
        let definition = Land("probe-m3", using: RegisterSessionTestState.self) {
            Rules {}
            Lifetime { OnFinalize { _, _ in log.append("finalize") } }
        }
        connection = ProbeHeldCloseConnection(log: log)
        transport = WebSocketTransport()
        keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false) // keeper-entry: allow throwaway probe
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "probe-m3")
        await keeper.setTransport(adapter)
        if connects {
            _ = await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
            await adapter.onConnect(sessionID: session, clientID: ClientID("probe-c"))
        }
    }

    static let failure = LandFailure(kind: .syncPlan, detail: "probe", position: LandFailurePosition(stage: .syncPhase))
}

@Suite("ProbeM3HeldClose", .timeLimit(.minutes(2)))
struct ProbeM3HeldClose {
    @Test("m3-a: the direct branch: no destroy handler runs while a close is held; it runs after the close ended")
    func directBranch() async throws {
        let land = await ProbeFailureLand()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        let whileHeld = land.log.entries
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-a logWhileHeld=\(whileHeld) logAfter=\(land.log.entries) closes=\(await land.connection.closes)")
    }

    @Test("m3-b: the host branch (hook true): no destroy handler runs while the hook is held; the adapter closes nothing")
    func hostBranch() async throws {
        let land = await ProbeFailureLand()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        // The connection's gate is open from the start: a close a mutant starts would end at once
        // instead of parking the drain, and the row asserts that no close started.
        land.connection.release.open()
        defer { hookRelease.open() }
        let log = land.log
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); log.append("hook-end"); return true }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        let whileHeld = land.log.entries
        let closesWhileHeld = await land.connection.closes, startedWhileHeld = land.connection.entered.arrivalCount
        hookRelease.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-b logWhileHeld=\(whileHeld) closeStartedWhileHeld=\(startedWhileHeld) closesWhileHeld=\(closesWhileHeld) logAfter=\(land.log.entries) closes=\(await land.connection.closes) closeStartsAfterDrain=\(land.connection.entered.arrivalCount)")
    }

    @Test("m3-c: the host branch (hook false): the fallback's close starts only after the hook returned, and the destroy waits for it")
    func hookFalseFallsThrough() async throws {
        let land = await ProbeFailureLand()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        defer { hookRelease.open(); land.connection.release.open() }
        let log = land.log
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); log.append("hook-end"); return false }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        let startedBeforeHookReturned = land.connection.entered.arrivalCount
        hookRelease.open()
        try #require(await land.connection.entered.waitForArrivals(1), "the fallback's 4016 close started")
        let whileHeld = land.log.entries
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-c closeStartedBeforeHookReturned=\(startedBeforeHookReturned) logWhileCloseHeld=\(whileHeld) logAfter=\(land.log.entries) closes=\(await land.connection.closes)")
    }

    @Test("m3-d: the adapter's teardown while a close is held: the close goes on; both teardowns ran after release")
    func teardownDuringAHeldClose() async throws {
        let land = await ProbeFailureLand()
        defer { land.connection.release.open() }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        let before = await land.adapter.teardownTicketEnds
        await land.adapter.endSessionTicketsForTeardown()
        let afterManual = await land.adapter.teardownTicketEnds
        let whileHeld = land.log.entries
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-d teardownEnds before=\(before) afterManual=\(afterManual) afterDrain=\(await land.adapter.teardownTicketEnds) logWhileHeld=\(whileHeld) logAfter=\(land.log.entries) closes=\(await land.connection.closes)")
    }

    @Test("m3-e: a session that connects while the hook is held is in the fallback's close set (read after the hook)")
    func fallbackReadsTheSetAfterTheHook() async throws {
        let land = await ProbeFailureLand()
        let late = ProbeHeldCloseConnection(log: land.log)
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        defer { hookRelease.open(); land.connection.release.open(); late.release.open() }
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); return false }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        _ = await land.transport.handleConnection(sessionID: SessionID("probe-late"), connection: late, authInfo: nil)
        await land.adapter.onConnect(sessionID: SessionID("probe-late"), clientID: ClientID("probe-late-c"))
        hookRelease.open()
        try #require(await land.connection.entered.waitForArrivals(1), "the first session's close started")
        let lateStarted = await late.entered.waitForArrivals(1)
        land.connection.release.open()
        late.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-e lateSessionClosedByFallback=\(lateStarted) firstCloses=\(await land.connection.closes) lateCloses=\(await late.closes)")
    }

    @Test("m3-f: with the adapter as the transport's delegate, each close runs the session's disconnect while the call waits")
    func closeRunsTheDisconnectWhileHeld() async throws {
        let land = await ProbeFailureLand()
        defer { land.connection.release.open() }
        await land.transport.setDelegate(land.adapter)
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close reached the connection")
        let connectedWhileHeld = await land.adapter.isConnected(sessionID: land.session)
        let whileHeld = land.log.entries
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-f connectedWhileHeld=\(connectedWhileHeld) logWhileHeld=\(whileHeld) logAfter=\(land.log.entries) closes=\(await land.connection.closes)")
    }

    @Test("m3-g: an empty close set: the call returns at once, one destroy, no close")
    func emptySet() async throws {
        let land = await ProbeFailureLand(connects: false)
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        await land.keeper.waitUntilDrained()
        print("PROBE m3-g log=\(land.log.entries) closeStarted=\(land.connection.entered.arrivalCount) teardownEnds=\(await land.adapter.teardownTicketEnds)")
    }

    @Test("m3-h: the failure's close first, then a lag close: one physical close, the 4016")
    func failureThenLagClose() async throws {
        let land = await ProbeFailureLand()
        defer { land.connection.release.open() }
        // The lag close spawns its own Task (`endAndCloseSession`); `.syncLagClosed` is its end.
        let lagClosed = TestGate()
        lagClosed.open()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagClosed) { await lagClosed.arrive() })
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        await land.adapter.endAndCloseSessionForTesting(land.session, code: SessionClose.Code.slowConsumer)
        try #require(await lagClosed.waitForArrivals(1), "the lag close's Task finished")
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-h closes=\(await land.connection.closes) closeStarts=\(land.connection.entered.arrivalCount)")
    }

    @Test("m3-i: a lag close first, then the failure: one physical close, the lag code; the land's 4016 is not sent")
    func lagCloseThenFailure() async throws {
        let land = await ProbeFailureLand()
        land.connection.release.open()
        let lagClosed = TestGate()
        lagClosed.open()
        await land.adapter.installHolds(HoldRegistry.at(.syncLagClosed) { await lagClosed.arrive() })
        await land.adapter.endAndCloseSessionForTesting(land.session, code: SessionClose.Code.slowConsumer)
        try #require(await lagClosed.waitForArrivals(1), "the lag close's Task finished")
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        await land.keeper.waitUntilDrained()
        print("PROBE m3-i closes=\(await land.connection.closes) closeStarts=\(land.connection.entered.arrivalCount) log=\(land.log.entries)")
    }
}
