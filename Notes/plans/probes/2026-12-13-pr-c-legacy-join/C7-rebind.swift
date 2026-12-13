// PROBE C7 (temporary, not committed as a test): can a builder join rebind a joined session to
// another player?
import Foundation
import Testing
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
private struct RebindProbeState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    init() {}
}

private actor RebindProbeTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
}

@Test("PROBE C7: a second builder join of a joined session as another player", arguments: [false, true])
func probeC7Rebind(sameGeneration: Bool) async throws {
    let definition = Land("rebind-probe", using: RebindProbeState.self) {
        Rules { OnJoin { state, _ in state.joins += 1 } }
    }
    let transport = RebindProbeTransport()
    let keeper = LandKeeper<RebindProbeState>(definition: definition, initialState: RebindProbeState())
    let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "rebind-probe")
    await transport.setDelegate(adapter)
    await keeper.setTransport(adapter)
    let s = SessionID("s1"), c = ClientID("c1")
    await adapter.onConnect(sessionID: s, clientID: c)
    let gen: UInt64? = sameGeneration ? 1 : nil
    let first = try await adapter.performJoin( // keeper-entry: allow probe
        playerSession: PlayerSession(playerID: "p1"), clientID: c, sessionID: s, authInfo: nil,
        connectionGeneration: gen, joinResponse: testJoinResponseBuilder(landID: "rebind-probe"))
    print("PROBE-C7 gen=\(String(describing: gen)) first=\(first.map { "\($0.playerID.rawValue) inTurn=\($0.completedInTurn)" } ?? "nil")")
    let renewedBefore = await adapter.membershipSessionIDs(for: PlayerID("p1"))
    var second: String
    do {
        let r = try await adapter.performJoin( // keeper-entry: allow probe
            playerSession: PlayerSession(playerID: "p2"), clientID: c, sessionID: s, authInfo: nil,
            connectionGeneration: gen, joinResponse: testJoinResponseBuilder(landID: "rebind-probe"))
        second = r.map { "\($0.playerID.rawValue) inTurn=\($0.completedInTurn)" } ?? "nil"
    } catch { second = "threw \(error)" }
    print("PROBE-C7 gen=\(String(describing: gen)) p1Before=\(renewedBefore) second=\(second) p1After=\(await adapter.membershipSessionIDs(for: PlayerID("p1"))) p2After=\(await adapter.membershipSessionIDs(for: PlayerID("p2"))) keeperPlayers=\(await keeper.playerCount()) staleRefused=\(await adapter.staleJoinAttemptsRefused)")
}
