import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTurns

private actor StartLedger: AdapterHarnessMappingSink {
    nonisolated let connection: LiveConnection
    var delegate: TransportDelegate?
    private(set) var mappings: [UInt64?] = []

    init(_ connection: LiveConnection) { self.connection = connection }
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    nonisolated func liveConnection(of sessionID: SessionID) -> LiveConnection { connection }
    func recordMapping(_ session: SessionID, player: PlayerID, generation: UInt64?) {
        mappings.append(generation)
    }
}

@Suite("Join start commit (#546 B3-1c)")
struct JoinStartCommitTests {
    @Test("J2 A direct start with no live connection refuses once before OnJoin")
    func noConnection() async throws {
        let transport = StartLedger(.none)
        let definition = Land("start-ledger", using: FlipTimeoutClockState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let harness = try await AdapterTestHarness(definition, initialState: FlipTimeoutClockState(), transport: transport)
        let result = try await harness.join("p", session: "s")
        #expect(result == nil)
        #expect(await harness.adapter.joinStartsUnmapped == 1)
        #expect(await harness.adapter.staleJoinAttemptsRefused == 0)
        #expect(try await harness.land.state.joins == 0)
        #expect(await transport.mappings.isEmpty)
        try await harness.land.finish()
    }

    @Test("J4 The bound counts only started records and runs after session checks")
    func startBound() {
        var sessions = AdapterSessions()
        let session = SessionID("next")
        var item = MembershipItem(session: session, joinStart: true)
        item.key = 0
        item.playerID = PlayerID("next")
        let reads = StartReads(item: item, connection: .unknown, attemptEnded: false)
        let start = JoinStartProjection(sessionID: session, clientID: ClientID("c"), connectionGeneration: nil, joinAttempt: nil)
        sessions.joinStarts[0] = start
        for i in 1...LandTurnCoreLimits.queueLimit {
            let id = SessionID("s-\(i)")
            var other = JoinStartProjection(sessionID: id, clientID: ClientID("c"), connectionGeneration: nil, joinAttempt: nil)
            other.started = true
            sessions.joinStarts[UInt64(i)] = other
        }
        guard case .refuse(JoinStartRefusal.queueFull) = sessions.validateStart(reads) else {
            Issue.record("The full set of started joins admitted another start")
            return
        }
        sessions.players[session] = PlayerID("other")
        guard case .refuse(JoinStartRefusal.alreadyJoined(let bound)) = sessions.validateStart(reads) else {
            Issue.record("The bound hid the existing membership")
            return
        }
        #expect(bound == PlayerID("other"))
        sessions.players[session] = nil
        sessions.joinStarts[1]?.started = false
        guard case .accept = sessions.validateStart(reads) else {
            Issue.record("A pending start held the last slot")
            return
        }
    }
}
