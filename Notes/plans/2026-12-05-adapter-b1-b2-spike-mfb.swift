// Spike for #1083 Review r2 MF-B (throwaway; not for merge). On the default keeper path at
// 3c728337 (a live keeper on the turn core), a second join of a player supersedes the first in
// the keeper's in-step join. The witness, read at `supersedeSessions`' start, says whether the
// keeper's core is in a step there (so every write the supersede makes that B2 moves into the
// adapter's machine is a nested query), where its clears go, and which of the state it writes
// held an entry.
//
// Run: copy into Tests/SwiftStateTreeTransportTests/ on a throwaway branch off
// spike/1083-mf-bce (whose Sources carry the witness hook), then
//   swift test --filter Spike1083SupersedeInStepTests


import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct Spike1083SupersedeState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var leaves: Int = 0
}

private actor Spike1083Transport: Transport {
    var delegate: TransportDelegate?
    private(set) var closed: [SessionID] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {}
    func closeSession(_ sessionID: SessionID) async { closed.append(sessionID) }
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async { closed.append(sessionID) }
    nonisolated var supportsCloseSession: Bool { true }
}

private final class Spike1083Witnesses: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [TransportAdapter<Spike1083SupersedeState>.SupersedeWitnessForTesting] = []

    func append(_ witness: TransportAdapter<Spike1083SupersedeState>.SupersedeWitnessForTesting) {
        lock.withLock { seen.append(witness) }
    }

    var all: [TransportAdapter<Spike1083SupersedeState>.SupersedeWitnessForTesting] { lock.withLock { seen } }
}

@Suite("Spike #1083 MF-B: the supersede runs inside the keeper's in-step join", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct Spike1083SupersedeInStepTests {
    let player = PlayerID("p1")

    @Test("A second join's supersede: the keeper's core is stepping, and the clears go to the in-step sink")
    func supersedeIsInsideTheKeepersStep() async throws {
        let definition = Land("spike-1083-supersede", using: Spike1083SupersedeState.self) {
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        let transport = Spike1083Transport()
        let keeper = LandKeeper(definition: definition, initialState: Spike1083SupersedeState(), autoStartLoops: false)
        let adapter = TransportAdapter<Spike1083SupersedeState>(keeper: keeper, transport: transport, landID: "spike-1083-supersede")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let witnesses = Spike1083Witnesses()
        await adapter.setOnSupersedeForTesting { witnesses.append($0) }

        for (session, client) in [(SessionID("s1"), ClientID("c1")), (SessionID("s2"), ClientID("c2"))] {
            await adapter.onConnect(sessionID: session, clientID: client)
            let result = try await adapter.performJoin(
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: client,
                sessionID: session,
                authInfo: nil
            )
            let joined = try #require(result)
            await adapter.syncStateForNewPlayer(playerID: joined.playerID, sessionID: session)
        }

        let seen = witnesses.all
        let violations = await keeper.reentryViolationsForTesting
        for witness in seen {
            print("P1083-B keeperStepping=\(witness.keeperStepping) clearsToSink=\(witness.clearsToSink) superseded=\(witness.superseded) present=\(witness.present.sorted { $0.key < $1.key })")
        }
        let supersededCount = await adapter.supersededSessionCount
        print("P1083-B superseded=\(supersededCount) reentryViolations=\(violations)")
        #expect(seen.count == 1)
        #expect(seen.first?.superseded == [SessionID("s1")])
        #expect(seen.first?.keeperStepping == true, "the supersede runs inside the keeper's turn: a machine write there is a nested query")
        #expect(seen.first?.clearsToSink == true, "the in-step join's clears return through the sink, not a submit")
        #expect(violations == 0)
        #expect(await adapter.membershipSessionIDs(for: player) == [SessionID("s2")])
    }
}
