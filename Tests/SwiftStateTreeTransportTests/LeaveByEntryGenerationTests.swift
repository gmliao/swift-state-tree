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

/// #1069: wait for the host's keeper-only leave to retire the session (4018) before rejoining,
/// so the session's later disconnect finds no member and leaves nothing: the rejoined entry is
/// the host's to leave (`registerSession`'s contract). Before #1069 the disconnect left it.
@Test("A host's keeper-only leave and rejoin under the session's own IDs: the leave retires the session, and the rejoined entry stays the host's (#1069)")
func rejoinedEntryUnderTheSameIDsStaysAfterTheRetire() async throws {
    let f = try await rejoinFixture()
    try await f.keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: f.session) // keeper-entry: allow the row is about a host's keeper-only leave
    // Taking the notice can defer the retire to the adapter's next job.
    _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
    try #require(await f.connection.closed.waitForArrivals(1), "the session never closed")
    #expect(await f.adapter.sessionsRemovedByHost == 1, "control: the leave didn't retire the session")
    try await f.rejoin()
    #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: f.session) }, "the disconnect never ended")
    await f.keeper.waitForInFlightWorkForTesting()
    let state = await f.keeper.currentState()
    let players = await f.keeper.playerCount()
    #expect(players == 1 && state.joins == 2 && state.leaves == 1,
            "players=\(players) state=\(state.joins)j/\(state.leaves)l")
}

/// #1069, the other order: the disconnect takes its leave plan while the removal notice is
/// held, so its identity fallback still reaches the rejoined entry; the retire then finds no
/// binding.
@Test("A host's keeper-only leave and rejoin under the session's own IDs, the disconnect before the notice: the disconnect leaves the rejoined entry (#1069)")
func rejoinedEntryIsLeftByADisconnectBeforeTheNotice() async throws {
    let f = try await rejoinFixture()
    let hold = f.adapter.holdEntryNoticesForTesting()
    let marks = await f.adapter.entryMarksForRetireTests(PlayerID("p1"))
    try await f.keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: f.session) // keeper-entry: allow the row is about a host's keeper-only leave
    try await f.rejoin()
    #expect(await f.adapter.entryMarksForRetireTests(PlayerID("p1")) == marks, "control: the notices weren't parked")
    #expect(await withinHangBound { await f.transport.handleDisconnection(sessionID: f.session) }, "the disconnect never ended")
    await f.keeper.waitForInFlightWorkForTesting()
    hold.release()
    _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
    #expect(await f.adapter.sessionsRemovedByHost == 0)
    let state = await f.keeper.currentState()
    let players = await f.keeper.playerCount()
    #expect(players == 0 && state.joins == 2 && state.leaves == 2,
            "players=\(players) state=\(state.joins)j/\(state.leaves)l")
}

private struct RejoinFixture {
    let harness: AdapterTestHarness<LeaveByEntryState>
    let transport: WebSocketTransport
    let connection: HostRemovalConnection
    let session = SessionID("s1")
    var keeper: LandKeeper<LeaveByEntryState> { harness.land.keeper }
    var adapter: TransportAdapter { harness.adapter }

    /// The host's keeper-only rejoin under s1's own IDs: the entry is epoch 2.
    func rejoin() async throws {
        let decision = try await keeper.join( // keeper-entry: allow the row is about a host's keeper-only rejoin
            session: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:], isVerified: true),
            clientID: ClientID("c1"), sessionID: session, services: LandServices())
        guard case .allow = decision else { Issue.record("control: the keeper's rejoin was denied"); return }
        #expect(await keeper.playerCount() == 1, "control: the rejoin left no keeper entry")
    }
}

/// p1 joined on s1 (client c1) through the adapter.
private func rejoinFixture() async throws -> RejoinFixture {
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
    let connection = HostRemovalConnection()
    _ = await transport.handleConnection(sessionID: SessionID("s1"), connection: connection)
    let joined = try await harness.join("p1", session: "s1", client: "c1", connect: false)
    #expect(joined?.completedInTurn == true, "control: the join didn't complete")
    return RejoinFixture(harness: harness, transport: transport, connection: connection)
}
