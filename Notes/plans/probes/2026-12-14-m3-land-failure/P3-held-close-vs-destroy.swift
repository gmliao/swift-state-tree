// P3 (M3 plan rev 0): today's contract that M3 keeps, "completion, not acceptance" (Codex M7).
// The keeper awaits `landDidFail`, then runs its destroy; the call returns once the closes
// completed. Copied to Tests/SwiftStateTreeTransportTests/ProbeM3HeldClose.swift by
// P3-held-close-vs-destroy.sh, run with `swift test --filter ProbeM3HeldClose`, then removed.
// Each test prints one PROBE line. The adapter is the keeper's transport, so the failure
// teardown reaches `landDidFail` through it, as in production.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

/// A connection whose close can be held; `entered` counts the closes that started.
private actor ProbeHeldCloseConnection: WebSocketConnection {
    private(set) var closes: [UInt16] = []
    let entered = TestGate()
    let release = TestGate()

    init() { entered.open() }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws { await hold(1000) }
    func close(with close: SessionClose) async throws { await hold(close.code) }

    private func hold(_ code: UInt16) async {
        await entered.arrive()
        await release.arrive()
        closes.append(code)
    }
}

private struct ProbeFailureLand {
    let keeper: LandKeeper<RegisterSessionTestState>
    let adapter: TransportAdapter
    let transport: WebSocketTransport
    let connection = ProbeHeldCloseConnection()
    let session = SessionID("probe-s")

    init() async {
        let definition = Land("probe-m3", using: RegisterSessionTestState.self) { Rules {} }
        transport = WebSocketTransport()
        keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false) // keeper-entry: allow throwaway probe
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "probe-m3")
        await keeper.setTransport(adapter)
        _ = await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        await adapter.onConnect(sessionID: session, clientID: ClientID("probe-c"))
    }

    static let failure = LandFailure(kind: .syncPlan, detail: "probe", position: LandFailurePosition(stage: .syncPhase))
}

@Suite("ProbeM3HeldClose", .timeLimit(.minutes(2)))
struct ProbeM3HeldClose {
    @Test("m3-a: the direct branch: the destroy waits for a held close, then runs")
    func directBranch() async throws {
        let land = await ProbeFailureLand()
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        let endsWhileHeld = await land.adapter.teardownTicketEnds
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        let closes = await land.connection.closes
        let endsAfter = await land.adapter.teardownTicketEnds
        print("PROBE m3-a teardownEndsWhileHeld=\(endsWhileHeld) closes=\(closes) teardownEndsAfterDrain=\(endsAfter)")
    }

    @Test("m3-b: the host branch (hook true): the destroy waits for the hook, the adapter closes nothing")
    func hostBranch() async throws {
        let land = await ProbeFailureLand()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); return true }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        let endsWhileHeld = await land.adapter.teardownTicketEnds
        let closesWhileHeld = await land.connection.closes
        hookRelease.open()
        await land.keeper.waitUntilDrained()
        let closes = await land.connection.closes
        let endsAfter = await land.adapter.teardownTicketEnds
        print("PROBE m3-b teardownEndsWhileHeld=\(endsWhileHeld) closesWhileHeld=\(closesWhileHeld) closes=\(closes) teardownEndsAfterDrain=\(endsAfter)")
    }

    @Test("m3-c: the host branch (hook false): the adapter closes itself, after the hook returned")
    func hookFalseFallsThrough() async throws {
        let land = await ProbeFailureLand()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
        await land.adapter.setLandFailureHook { await hookEntered.arrive(); await hookRelease.arrive(); return false }
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await hookEntered.waitForArrivals(1), "the hook started")
        let closeStartedBeforeHookReturned = await land.connection.entered.arrivalCount
        hookRelease.open()
        try #require(await land.connection.entered.waitForArrivals(1), "the fallback's 4016 close started")
        let endsWhileHeld = await land.adapter.teardownTicketEnds
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        let closes = await land.connection.closes
        let endsAfter = await land.adapter.teardownTicketEnds
        print("PROBE m3-c closeStartedBeforeHookReturned=\(closeStartedBeforeHookReturned) teardownEndsWhileHeld=\(endsWhileHeld) closes=\(closes) teardownEndsAfterDrain=\(endsAfter)")
    }

    @Test("m3-d: a host shutdown's teardown while the direct close is held: the close goes on")
    func teardownDuringAHeldClose() async throws {
        let land = await ProbeFailureLand()
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close started")
        await land.adapter.endSessionTicketsForTeardown()
        let endsWhileHeld = await land.adapter.teardownTicketEnds
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        let closes = await land.connection.closes
        print("PROBE m3-d teardownEndsWhileHeld=\(endsWhileHeld) closes=\(closes) drained=true")
    }

    @Test("m3-e: a session that connects while the hook is held is in the fallback's close set (the set is read after the hook)")
    func fallbackReadsTheSetAfterTheHook() async throws {
        let land = await ProbeFailureLand()
        let late = ProbeHeldCloseConnection()
        let hookEntered = TestGate(), hookRelease = TestGate()
        hookEntered.open()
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

    @Test("m3-f: with the transport's delegate wired, each close runs the session's disconnect through the adapter while the call waits")
    func closeRunsTheDisconnectWhileHeld() async throws {
        let land = await ProbeFailureLand()
        await land.transport.setDelegate(land.adapter)
        await land.keeper.failLandForTesting(ProbeFailureLand.failure)
        try #require(await land.connection.entered.waitForArrivals(1), "the 4016 close reached the connection")
        // The transport's close ran `handleDisconnection` before it closed the connection.
        let connectedWhileHeld = await land.adapter.isConnected(sessionID: land.session)
        let endsWhileHeld = await land.adapter.teardownTicketEnds
        land.connection.release.open()
        await land.keeper.waitUntilDrained()
        print("PROBE m3-f connectedWhileHeld=\(connectedWhileHeld) teardownEndsWhileHeld=\(endsWhileHeld) closes=\(await land.connection.closes)")
    }
}
