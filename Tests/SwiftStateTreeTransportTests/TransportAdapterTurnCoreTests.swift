// Tests/SwiftStateTreeTransportTests/TransportAdapterTurnCoreTests.swift
//
// #546 B1 (plan `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md` §3): the adapter
// conforms to `TurnActor` and owns a core whose machine is empty. Nothing steps it yet, so after a
// join, a sync and a leave it holds no work, no live key and no waiter.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import SwiftStateTurns

@StateNodeBuilder
struct AdapterTurnCoreTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

extension TransportAdapter {
    /// The core's state between entries: pending work of every kind, and the counts an idle
    /// core keeps at zero.
    fileprivate func coreIdleReport() -> [String: Int] {
        let stats = core.stats
        return [
            "pendingWork": pendingWork([.followUps, .requests, .timers]),
            "queued": stats.queued,
            "openRequests": stats.openRequests,
            "liveKeys": stats.liveKeys,
            "heldKeys": stats.heldKeys,
            "pendingWaiters": stats.pendingWaiters,
            "continuationJobs": stats.continuationJobs,
            "stepping": core.isStepping ? 1 : 0,
            "inSegment": core.isInSegment ? 1 : 0,
            "reading": core.isReading ? 1 : 0,
        ]
    }
}

@Suite("TransportAdapter on the turn core (#546 B1)")
struct TransportAdapterTurnCoreTests {
    @Test("The adapter's core exists and stays idle through a join, a sync and a leave")
    func coreStaysIdle() async throws {
        let definition = Land("adapter-turn-core", using: AdapterTurnCoreTestState.self) {
            Rules {
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let transport = RecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: AdapterTurnCoreTestState())
        let adapter = TransportAdapter<AdapterTurnCoreTestState>(
            keeper: keeper,
            transport: transport,
            landID: "adapter-turn-core"
        )
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let idle = await adapter.coreIdleReport()
        #expect(idle.values.allSatisfy { $0 == 0 }, "\(idle)")

        let session = SessionID("s1"), client = ClientID("c1"), player = PlayerID("p1")
        await adapter.onConnect(sessionID: session, clientID: client)
        let joined = try await adapter.performJoin(
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev-c1", metadata: [:]),
            clientID: client,
            sessionID: session,
            authInfo: nil
        )
        #expect(joined != nil)
        await adapter.syncStateForNewPlayer(playerID: player, sessionID: session)
        #expect(await adapter.coreIdleReport() == idle, "after the join")

        _ = await adapter.syncNowReportingOutcome()
        #expect(await adapter.coreIdleReport() == idle, "after a sync")

        await adapter.onDisconnect(sessionID: session, clientID: client)
        #expect(await adapter.coreIdleReport() == idle, "after the leave")
        #expect(await keeper.currentState().joins == 1, "the join ran")
    }
}
