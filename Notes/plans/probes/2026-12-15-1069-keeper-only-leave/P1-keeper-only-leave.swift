import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct Probe1069State: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    @Sync(.broadcast) var leaves: Int = 0
}

@Suite("PROBE #1069 (throwaway)", .serialized)
struct Probe1069Tests {
    @Test("PROBE #1069: a keeper-only leave leaves the adapter's session bound")
    func probe() async throws {
        let definition = Land("probe-1069", using: Probe1069State.self) {
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: Probe1069State(), landID: "probe-1069")
        let joined = try #require(try await h.join("p1", session: "s1", client: "c1"))
        let keeper = h.land.keeper, adapter = h.adapter, p1 = PlayerID("p1"), s1 = SessionID("s1")
        print("P1069 joined=\(joined.sessionID) bound=\(await adapter.isJoined(sessionID: s1)) members=\(await adapter.membershipSessionIDs(for: p1)) entry=\(String(describing: await keeper.entrySession(for: p1)))")
        // A keeper-only leave: a host calls the keeper directly, behind the adapter.
        try await keeper.leave(playerID: p1, clientID: ClientID("c1"), sessionID: s1)
        _ = await keeper.testPort.settle(within: .seconds(2))
        print("P1069 after keeper-only leave: bound=\(await adapter.isJoined(sessionID: s1)) members=\(await adapter.membershipSessionIDs(for: p1)) entry=\(String(describing: await keeper.entrySession(for: p1))) leaves=\(await keeper.currentState().leaves) rejectionsBefore=\(await keeper.supersededSenderRejections)")
        #expect(await !adapter.isJoined(sessionID: s1), "#1069: the session stays bound after the keeper's leave")
    }
}
