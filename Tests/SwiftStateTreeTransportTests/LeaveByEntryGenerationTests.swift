// #1586: the adapter names the keeper's entry by generation when it leaves a disconnected
// session, never by IDs. A direct join whose client ID isn't the transport's is left by its
// disconnect: the keeper's identity leave drops a mismatched client ID.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
private struct LeaveByEntryState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    @Sync(.broadcast) var leaves: Int = 0
    init() {}
}

private struct LeaveByEntryConnection: WebSocketConnection {
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws {}
}

@Test("A direct join whose client ID isn't the transport's is left by the session's disconnect: one OnLeave, no keeper entry")
func directJoinWithForeignClientIDIsLeftByDisconnect() async throws {
    let definition = Land("leave-by-entry", using: LeaveByEntryState.self) {
        Rules {
            OnJoin { state, _ in state.joins += 1 }
            OnLeave { state, _ in state.leaves += 1 }
        }
    }
    let transport = WebSocketTransport()
    await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
    let harness = try await AdapterTestHarness(
        definition, initialState: LeaveByEntryState(), transport: transport, landID: "leave-by-entry")
    let keeper = harness.land.keeper
    let session = SessionID("s1")
    _ = await transport.handleConnection(sessionID: session, connection: LeaveByEntryConnection())
    // The join's client ID is not the transport's `c1`.
    let joined = try await harness.join("p1", session: "s1", client: "foreign-c1", connect: false)
    #expect(joined?.completedInTurn == true, "control: the direct join didn't complete")
    #expect(await keeper.playerCount() == 1, "control: the join left no keeper entry")
    #expect(await withinHangBound { await transport.handleDisconnection(sessionID: session) }, "the disconnect never ended")
    await keeper.waitForInFlightWorkForTesting()
    let state = await keeper.currentState()
    let players = await keeper.playerCount()
    #expect(players == 0 && state.leaves == 1 && state.joins == 1,
            "players=\(players) state=\(state.joins)j/\(state.leaves)l")
}

@Test("A host's keeper-only leave and rejoin under the session's own IDs moves the entry on: the session's disconnect still leaves it")
func rejoinedEntryUnderTheSameIDsIsLeftByDisconnect() async throws {
    let definition = Land("leave-by-entry", using: LeaveByEntryState.self) {
        Rules {
            OnJoin { state, _ in state.joins += 1 }
            OnLeave { state, _ in state.leaves += 1 }
        }
    }
    let transport = WebSocketTransport()
    await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
    let harness = try await AdapterTestHarness(
        definition, initialState: LeaveByEntryState(), transport: transport, landID: "leave-by-entry")
    let keeper = harness.land.keeper
    let session = SessionID("s1")
    _ = await transport.handleConnection(sessionID: session, connection: LeaveByEntryConnection())
    let joined = try await harness.join("p1", session: "s1", client: "c1", connect: false)
    #expect(joined?.completedInTurn == true, "control: the join didn't complete")
    // The host leaves and rejoins on the keeper alone, under the same IDs: the entry is epoch 2.
    try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: session) // keeper-entry: allow the row is about a host's keeper-only leave
    let decision = try await keeper.join( // keeper-entry: allow the row is about a host's keeper-only rejoin
        session: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true),
        clientID: ClientID("c1"), sessionID: session, services: LandServices())
    guard case .allow = decision else { Issue.record("control: the keeper's rejoin was denied"); return }
    #expect(await keeper.playerCount() == 1, "control: the rejoin left no keeper entry")
    #expect(await withinHangBound { await transport.handleDisconnection(sessionID: session) }, "the disconnect never ended")
    await keeper.waitForInFlightWorkForTesting()
    let state = await keeper.currentState()
    let players = await keeper.playerCount()
    #expect(players == 0 && state.joins == 2 && state.leaves == 2,
            "players=\(players) state=\(state.joins)j/\(state.leaves)l")
}
