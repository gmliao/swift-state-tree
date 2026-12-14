// P6 (M3 plan rev 1, Codex M2): behind a router delegate, the transport's close doesn't await the
// adapter's disconnect: the router forwards it in its own Task (`LandRouter.forwardDisconnect`).
// The direct branch's closes finish, `landDidFail` returns, and the destroy handlers run while
// that forward is held. Copied to Tests/SwiftStateTreeTransportTests/ProbeM3RouterForward.swift
// by P6-router-delegate-forward.sh, run with `swift test --filter ProbeM3RouterForward`, then
// removed. No hook is installed (a `LandManager` with no host stop), so the call takes the direct
// branch.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

private final class ProbeRouterConnection: WebSocketConnection, @unchecked Sendable {
    let log = EventLog()
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        if let message = try? JSONDecoder().decode(TransportMessage.self, from: data), case .joinResponse = message.payload {
            log.append("joinResponse")
        }
    }
    func close() async throws { log.append("close:1000") }
    func close(with close: SessionClose) async throws { log.append("close:\(close.code)") }
}

@Suite("ProbeM3RouterForward", .timeLimit(.minutes(2)))
struct ProbeM3RouterForward {
    @Test("m3-r: behind a router, the direct close returns and the destroy runs while the disconnect's forward is held")
    func destroyBeforeTheForward() async throws {
        let finalizeLog = EventLog()
        let definition = Land("probe-router", using: RegisterSessionTestState.self) {
            // Rev 1 (Review's should): user code the forwarded leave could run after the destroy.
            Rules { OnLeave { _, _ in finalizeLog.append("onLeave") } }
            Lifetime { OnFinalize { _, _ in finalizeLog.append("finalize") } }
        }
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, _ in definition },
            initialStateFactory: { _, _ in RegisterSessionTestState() }
        )
        let manager = LandManager<RegisterSessionTestState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in RegisterSessionTestState() },
            transport: transport
        )
        let router = LandRouter<RegisterSessionTestState>(
            landManager: manager, landTypeRegistry: registry, transport: transport,
            allowAutoCreateOnJoin: true, transportEncoding: .json, maxRefusedHandshakeFrames: 0
        )
        await transport.setDelegate(router)
        let forwarding = TestGate()
        defer { forwarding.open() }
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.disconnectForwarding, arrival: 1) { await forwarding.arrive() }
            .hook)
        let landID = LandID(landType: "probe-router", instanceId: "one")
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RegisterSessionTestState(), metadata: [:])
        let session = SessionID("probe-router-s")
        let connection = ProbeRouterConnection()
        _ = await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-1", landType: "probe-router", landInstanceId: "one",
            playerID: "p1", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        await transport.handleIncomingMessage(sessionID: session, data: join)
        try #require(await connection.log.waitFor { $0.contains("joinResponse") }, "the routed join answered")
        let adapter = container.transportAdapter, keeper = container.keeper
        let joinedBefore = await adapter.isJoined(sessionID: session)
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "probe", position: LandFailurePosition(stage: .syncPhase)))
        try #require(await forwarding.waitForArrivals(1), "the router's forward started and is held")
        await keeper.waitUntilDrained()
        let drainedWhileForwardHeld = true
        let finalizeWhileForwardHeld = finalizeLog.events
        let joinedWhileForwardHeld = await adapter.isJoined(sessionID: session)
        let closedWhileForwardHeld = connection.log.events
        let ticketWhileForwardHeld = await adapter.hasSessionTicketForTesting(session)
        forwarding.open()
        await router.waitForDisconnectForwardsForTesting()
        // Recheck after the forward: still one close, nothing re-created.
        let closeCountAfterForward = connection.log.events.filter { $0.hasPrefix("close:") }.count
        let userCodeLog = finalizeLog.events
        let ticketAfterForward = await adapter.hasSessionTicketForTesting(session)
        let endState = await adapter.joinEndStateForTesting(session)
        let bookkeeping = await adapter.joinBookkeepingForTesting(session)
        print("PROBE m3-r ticketWhileForwardHeld=\(ticketWhileForwardHeld) ticketAfterForward=\(ticketAfterForward) waiterAfterForward=\(endState.waiter) expectedAdmissionAfterForward=\(bookkeeping.expectedAdmission) memberJoinAttemptAfterForward=\(bookkeeping.memberJoinAttempt)")
        print("PROBE m3-r closeCountAfterForward=\(closeCountAfterForward) landLogAfterForward=\(userCodeLog)")
        print("PROBE m3-r joinedBefore=\(joinedBefore) drainedWhileForwardHeld=\(drainedWhileForwardHeld) finalizeLog=\(finalizeWhileForwardHeld) joinedWhileForwardHeld=\(joinedWhileForwardHeld) connectionLog=\(closedWhileForwardHeld) joinedAfterForward=\(await adapter.isJoined(sessionID: session))")
    }
}
