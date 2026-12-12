// Tests/SwiftStateTreeTransportTests/AdapterTestHarnessTests.swift
//
// The adapter-attached form of the keeper's test harness (#1319 §3.2): a join through the
// adapter is begun by the harness, so its settle counts it, and its reply steps the land's tick
// as the keeper harness steps its own.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
import SwiftStateTurnsTesting
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct AdapterHarnessState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

private func adapterHarnessLand(tick: Bool) -> LandDefinition<AdapterHarnessState> {
    Land("adapter-harness", using: AdapterHarnessState.self) {
        Rules {
            OnJoin { state, _ in state.joins += 1 }
        }
        if tick {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
    }
}

@Suite("AdapterTestHarness: the keeper harness with an adapter attached (#1319 §3.2)", .timeLimit(.minutes(5)))
struct AdapterTestHarnessTests {
    @Test("a join through the adapter is answered with its result, its OnJoin applied, on a tick land and a tickless one", arguments: [false, true])
    func joinThroughTheAdapter(tick: Bool) async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: tick), initialState: AdapterHarnessState(), hangBound: testHangBound)
        let result = try #require(try await harness.join("p1", session: "s1"), "the adapter's join returned no result")
        #expect(result.playerID == PlayerID("p1"))
        #expect(result.sessionID == SessionID("s1"))
        try await harness.land.advance(until: "p1's OnJoin", within: .ticks(2)) { $0.joins == 1 }
        #expect(try await harness.land.state.joins == 1)
        try await harness.land.finish()
    }

    /// The harness's join is the router's in-turn join (a JoinResponse builder, #1333): it
    /// completes in the keeper's step, with the JoinResponse and firstSync at the flip. A join
    /// without a builder takes the not-in-turn path the maintainer retired, which the M batches
    /// must not move tests onto.
    @Test("the harness's join through the adapter completes in turn, with a JoinResponse", arguments: [false, true])
    func joinCompletesInTurn(tick: Bool) async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: tick), initialState: AdapterHarnessState(), hangBound: testHangBound)
        let result = try #require(try await harness.join("p1", session: "s1"), "the adapter's join returned no result")
        #expect(result.completedInTurn, "the harness's join took the not-in-turn path (#1333)")
        try await harness.land.finish()
    }

    /// The adapter factory (#1333 batch B): the harness attaches the adapter the factory built,
    /// and hands it the harness's transport config, so a test's own adapter settings (here a
    /// MessagePack encoding) reach the join while the environment flags stay pinned.
    @Test("a factory's adapter is the one the harness attaches, built with the harness's transport config")
    func factoryBuildsTheAdapter() async throws {
        let built = Mutex<TransportAdapter?>(nil)
        let seenConfig = Mutex<TransportEnvConfig?>(nil)
        let harness = try await AdapterTestHarness(
            adapterHarnessLand(tick: false), initialState: AdapterHarnessState(), hangBound: testHangBound,
            makeAdapter: { keeper, transport, landID, config in
                let adapter = TransportAdapter(
                    keeper: keeper, transport: transport, landID: landID, transportEnvConfig: config, encodingConfig: .messagepack)
                built.withLock { $0 = adapter }
                seenConfig.withLock { $0 = config }
                return adapter
            })
        #expect(harness.adapter === built.withLock { $0 }, "the harness attached an adapter of its own")
        let pinned = AdapterTestHarness<AdapterHarnessState>.pinnedEnvConfig()
        let seen = try #require(seenConfig.withLock { $0 }, "the factory got no config")
        #expect(seen.useSnapshotForSync == pinned.useSnapshotForSync && seen.syncStrategy == pinned.syncStrategy)
        #expect(seen.useSyncTables == pinned.useSyncTables && seen.typedLeafValues == pinned.typedLeafValues)
        #expect(await harness.adapter.getMessageEncoding() == TransportEncodingConfig.messagepack.message.rawValue)
        let joined = try #require(try await harness.join("p1", session: "s1"))
        #expect(joined.completedInTurn)
        try await harness.land.advance(until: "p1's OnJoin", within: .ticks(2)) { $0.joins == 1 }
        try await harness.land.finish()
    }

    @Test("two sessions' joins through the adapter, begun together, are both answered", arguments: [false, true])
    func twoJoinsBegunTogether(tick: Bool) async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: tick), initialState: AdapterHarnessState(), hangBound: testHangBound)
        let first = harness.begin(join: "p1", session: "s1")
        let second = harness.begin(join: "p2", session: "s2")
        #expect(try await harness.reply(of: first)?.playerID == PlayerID("p1"))
        #expect(try await harness.reply(of: second)?.playerID == PlayerID("p2"))
        try await harness.land.advance(until: "both OnJoins", within: .ticks(2)) { $0.joins == 2 }
        try await harness.land.finish()
    }

    /// The control: a join made on the adapter outside the harness reaches the keeper without
    /// being begun, and the next settle refuses it by name. Through the harness the same join
    /// settles (the rows above), so the count of begun joins is what the form adds.
    @Test("a join made on the adapter directly is refused by name at the next settle")
    func aDirectAdapterJoinIsRefusedByName() async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: false), initialState: AdapterHarnessState(), hangBound: testHangBound)
        let adapter = harness.adapter
        await adapter.onConnect(sessionID: SessionID("s9"), clientID: ClientID("s9"))
        let direct = Task {
            try await adapter.performJoin( // keeper-entry: allow the control: a join the harness didn't begin
                playerSession: PlayerSession(playerID: "p9"), clientID: ClientID("s9"), sessionID: SessionID("s9"), authInfo: nil)
        }
        defer { direct.cancel() }
        _ = await raceDeadline(testHangBound) { try await direct.value }
        switch await harness.land.settle() {
        case let .unsupported(why):
            #expect(why.contains("didn't begin"), "\(why)")
        case let other:
            Issue.record("a join the harness didn't begin was settled: \(other)")
        }
    }
}
