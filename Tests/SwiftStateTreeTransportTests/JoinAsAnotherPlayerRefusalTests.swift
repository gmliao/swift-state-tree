// A direct join of a session that is already joined, as another player, is refused at the join's
// start (#1469), as the router and the adapter's join frame refuse it.

import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
private struct RebindRefusalState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    init() {}
}

private actor RebindRefusalTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
}

private func makeJoinedSession(generation: UInt64?) async throws -> (TransportAdapter, LandKeeper<RebindRefusalState>) {
    let definition = Land("rebind-refusal", using: RebindRefusalState.self) {
        Rules { OnJoin { state, _ in state.joins += 1 } }
    }
    let transport = RebindRefusalTransport()
    let keeper = LandKeeper<RebindRefusalState>(definition: definition, initialState: RebindRefusalState()) // keeper-entry: allow the adapter under test needs a keeper it binds itself
    let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "rebind-refusal")
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)
    await adapter.onConnect(sessionID: SessionID("s1"), clientID: ClientID("c1"))
    let first = try #require(try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
        playerSession: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"), authInfo: nil,
        connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "rebind-refusal")))
    #expect(first.completedInTurn)
    return (adapter, keeper)
}

@Test("A joined session's direct join as another player is refused at its start: the first player stays, with one OnJoin", arguments: [nil, UInt64(1)] as [UInt64?])
func joinAsAnotherPlayerIsRefused(generation: UInt64?) async throws {
    let (adapter, keeper) = try await makeJoinedSession(generation: generation)
    let staleBefore = await adapter.staleJoinAttemptsRefused
    let keeperJoins = await countKeeperJoins(adapter)
    var thrown: (any Error)?
    do {
        _ = try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the refused join
            playerSession: PlayerSession(playerID: "p2"), clientID: ClientID("c1"), sessionID: SessionID("s1"), authInfo: nil,
            connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: "rebind-refusal"))
    } catch { thrown = error }
    #expect(isAlreadyJoined(thrown), "the join as p2 wasn't refused as alreadyJoined: \(String(describing: thrown))")
    #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [SessionID("s1")])
    #expect(await adapter.membershipSessionIDs(for: PlayerID("p2")).isEmpty)
    #expect(await keeper.playerCount() == 1, "the refused join left a second player in the keeper")
    #expect(await keeper.currentState().joins == 1)
    #expect(await adapter.staleJoinAttemptsRefused == staleBefore, "the refusal was counted as a stale attempt")
    #expect(keeperJoins.events.isEmpty, "the join reached the keeper: \(keeperJoins.events)")
    // The session is still p1's: its disconnect leaves p1, and nothing is left behind.
    await adapter.onDisconnect(sessionID: SessionID("s1"), clientID: ClientID("c1"))
    #expect(await keeper.playerCount() == 0)
}

@Test("A joined session's direct rejoin as the same player is not refused by the new check")
func rejoinAsTheSamePlayerIsUnchanged() async throws {
    let (adapter, _) = try await makeJoinedSession(generation: nil)
    let keeperJoins = await countKeeperJoins(adapter)
    var thrown: (any Error)?
    do {
        _ = try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the same-player rejoin
            playerSession: PlayerSession(playerID: "p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"), authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "rebind-refusal"))
    } catch { thrown = error }
    // Today's answer is the keeper's: a session's second join is `alreadyJoined` (#1188). The
    // join reached the keeper: the new check let it through.
    #expect(isAlreadyJoined(thrown), "\(String(describing: thrown))")
    #expect(keeperJoins.events == ["keeper join"], "the same-player rejoin didn't reach the keeper: \(keeperJoins.events)")
    #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [SessionID("s1")])
}

private func isAlreadyJoined(_ error: (any Error)?) -> Bool {
    if case .alreadyJoined? = error as? JoinError { return true }
    return false
}

/// Counts the keeper joins the adapter's join starts make (`.keeperJoinOutcome`, after the
/// keeper's join answered): the new check refuses before it, the keeper's own refusal after.
private func countKeeperJoins(_ adapter: TransportAdapter) async -> EventLog {
    let log = EventLog()
    await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome) { log.append("keeper join") }.hook)
    return log
}
