// The adapter's turn core in #546 B1 (plan Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md
// §3): `TransportAdapter` is a `TurnActor` whose machine is empty, so a join, a sync and a leave
// leave its core idle. B2 gives the machine its first work; until then any pending work here means
// a path started using the core early.

import Foundation
import SwiftStateTurns
import SwiftStateTreeTestSupport
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct AdapterTurnCoreTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [PlayerID: String] = [:]

    public init() {}
}

@Suite("TransportAdapter's turn core (B1)")
struct TransportAdapterTurnCoreTests {
    @Test("the core is idle after a join, a sync and a leave")
    func coreIdleAfterJoinSyncLeave() async throws {
        let definition = Land("adapter-turn-core", using: AdapterTurnCoreTestState.self) {
            Rules {
                OnJoin { state, ctx in state.players[ctx.playerID] = "joined" }
                OnLeave { state, ctx in state.players.removeValue(forKey: ctx.playerID) }
            }
        }
        let transport = WebSocketTransport()
        let keeper = LandKeeper<AdapterTurnCoreTestState>(definition: definition, initialState: AdapterTurnCoreTestState())
        let adapter = TransportAdapter(
            keeper: keeper, transport: transport, landID: "adapter-turn-core", joinsThroughRouter: false,
            clock: SystemTurnClock()
        )
        await transport.setDelegate(adapter)
        let all: TurnWork = [.followUps, .requests, .timers]
        #expect(await adapter.pendingWork(all) == 0)

        let session = SessionID("s-core")
        let client = ClientID("c-core")
        let player = PlayerID("p-core")
        await adapter.onConnect(sessionID: session, clientID: client)
        try await simulateRouterJoin(adapter: adapter, keeper: keeper, sessionID: session, clientID: client, playerID: player)
        #expect(await withinHangBound { await keeper.waitForInFlightWorkForTesting() }, "the keeper's in-flight work never ended")
        #expect(await keeper.currentState().players[player] == "joined")
        #expect(await adapter.pendingWork(all) == 0, "after the join")

        await adapter.syncNow()
        #expect(await adapter.pendingWork(all) == 0, "after the sync")

        await adapter.onDisconnect(sessionID: session, clientID: client)
        #expect(await withinHangBound { await keeper.waitForInFlightWorkForTesting() }, "the keeper's in-flight work never ended")
        #expect(await keeper.currentState().players[player] == nil)
        #expect(await adapter.pendingWork(all) == 0, "after the leave")
    }
}
