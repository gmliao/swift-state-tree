// Tests/SwiftStateTreeTransportTests/JoinAnswerLedgerSnapshotTests.swift
//
// #546 B3-3d 1c-2c, C-F6 (Review and Codex on the cell cut): the cell's flags and the old
// path's bind read the transport's liveness ledger once, from one snapshot. The ledger is read
// off the adapter's isolation, so two reads in one decision can disagree; the oracle beside the
// decider must read the same observation.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct LedgerSnapshotState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
}

/// A transport whose ledger answers "live" for an armed number of reads, then "ended": the
/// connection's removal lands between two reads of one decision.
private actor FlippingLedgerTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {}
    /// nil: always live. Otherwise the reads left before it answers "ended".
    nonisolated let liveReadsLeft = Mutex<Int?>(nil)
    nonisolated func isLiveConnection(_ sessionID: SessionID, generation: UInt64) -> Bool? {
        liveReadsLeft.withLock { left in
            guard let remaining = left else { return true }
            if remaining > 0 { left = remaining - 1; return true }
            return false
        }
    }
}

private final class LedgerDisagreements: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ entry: String) { lock.withLock { stored.append(entry) } }
    var entries: [String] { lock.withLock { stored } }
}

@Suite("#546 B3-3d 1c-2c: one ledger observation per join answer (C-F6)", .serialized, .timeLimit(.minutes(2)))
struct JoinAnswerLedgerSnapshotTests {
    /// The connection is removed after the decision's first ledger read. Red before C-F6's fix:
    /// the flags read it live (cell 5, commit) and the bind read it ended (undo, closed), and
    /// the oracle reported a disagreement no code made.
    @Test("C-F6: a removal between the decision's ledger reads raises no cell disagreement")
    func removalBetweenTheReadsRaisesNoDisagreement() async throws {
        let definition = Land("ledger-snapshot", using: LedgerSnapshotState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let transport = FlippingLedgerTransport()
        let keeper = LandKeeper(definition: definition, initialState: LedgerSnapshotState(), autoStartLoops: false) // keeper-entry: allow a keeper on a transport whose ledger flips, which no harness builds
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "ledger-snapshot")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let disagreements = LedgerDisagreements()
        await adapter.setJoinAnswerCellDisagreementForTesting { disagreements.append($0) }
        let session = SessionID("s1"), client = ClientID("c1")
        await adapter.onConnect(sessionID: session, clientID: client)
        let gate = TestGate()
        defer { gate.open() }
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let join = Task {
            try await adapter.admitJoin( // keeper-entry: allow a raw join on a transport whose ledger flips
                playerSession: PlayerSession(playerID: "p1"), clientID: client, sessionID: session, authInfo: nil,
                connectionGeneration: 1, joinResponse: testJoinResponseBuilder(landID: "ledger-snapshot"))
        }
        try #require(await gate.waitForArrivals(1), "the answer never reached its step")
        // The decision's first ledger read answers live, every later one ended.
        transport.liveReadsLeft.withLock { $0 = 1 }
        gate.open()
        _ = await join.result
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        #expect(disagreements.entries.isEmpty, "the oracle and the bind read different observations: \(disagreements.entries)")
        await keeper.forceShutdown()
    }
}
