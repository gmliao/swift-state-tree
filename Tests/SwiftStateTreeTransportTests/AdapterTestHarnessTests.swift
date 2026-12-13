// Tests/SwiftStateTreeTransportTests/AdapterTestHarnessTests.swift
//
// The adapter-attached form of the keeper's test harness (#1319 §3.2): a join through the
// adapter is begun by the harness, so its settle counts it, and its reply steps the land's tick
// as the keeper harness steps its own.

import Foundation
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

    /// The adapter options (#1333 batch B): a test's own adapter settings (here a MessagePack
    /// encoding) reach the adapter the harness builds, and the harness's pinned config stays its
    /// config.
    @Test("the adapter options reach the adapter the harness builds, over the harness's pinned config")
    func optionsReachTheAdapter() async throws {
        let harness = try await AdapterTestHarness(
            adapterHarnessLand(tick: false), initialState: AdapterHarnessState(), hangBound: testHangBound,
            adapterOptions: AdapterTestOptions(encodingConfig: .messagepack))
        #expect(await harness.adapter.getMessageEncoding() == TransportEncodingConfig.messagepack.message.rawValue)
        let pinned = AdapterTestHarness<AdapterHarnessState>.pinnedEnvConfig()
        #expect(await harness.adapter.usesSyncTablesForTesting() == pinned.useSyncTables)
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

    /// A join made on the adapter outside the harness reaches the keeper without being begun.
    /// With no count of joins (#1154 D3) it isn't the harness's to name: it is work in flight
    /// like any other, and the settle waits for it. Before #1154 the settle refused it by name.
    @Test("a join made on the adapter directly is waited for as work in flight, not refused")
    func aDirectAdapterJoinIsRefusedByName() async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: false), initialState: AdapterHarnessState(), hangBound: testHangBound)
        let adapter = harness.adapter
        await adapter.onConnect(sessionID: SessionID("s9"), clientID: ClientID("s9"))
        let direct = Task {
            try await adapter.performJoin( // keeper-entry: allow the control: a join the harness didn't begin
                playerSession: PlayerSession(playerID: "p9"), clientID: ClientID("s9"), sessionID: SessionID("s9"), authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        guard case .finished(.success(let result?)) = await raceDeadline(testHangBound, { try await direct.value }) else {
            Issue.record("the direct join wasn't answered")
            return
        }
        #expect(result.playerID == PlayerID("p9"))
        #expect(result.completedInTurn, "the join took the not-in-turn path")
        #expect(await harness.land.settle() == .settled)
        #expect(try await harness.land.state.joins == 1)
        try await harness.land.finish()
    }

    /// The adapter form's join is marked by its session when the keeper takes it (#1154 D3): on
    /// a tick land the join's task waits for its tick, so its end can't stand in for the
    /// arrival, and a settle that didn't wait for the mark would answer before the join reached
    /// the keeper, or (with no mark at all) never.
    @Test("an adapter-form join's settle waits for its intake at the keeper")
    func adapterJoinSettleWaitsForItsIntake() async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: true), initialState: AdapterHarnessState(), hangBound: testHangBound)
        let call = harness.begin(join: "p1", session: "s1")
        #expect(await harness.land.settle() == .settled)
        // Settled with the join at the keeper, waiting for its tick, and no tick stepped.
        #expect(await harness.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound), "the settle answered before the join reached the keeper")
        #expect(harness.land.ticksStepped == 0)
        #expect(!call.isEnded)
        #expect(try await harness.reply(of: call, within: .ticks(1))?.playerID == PlayerID("p1"))
        try await harness.land.finish()
    }

    /// A join the adapter refuses before the keeper sees it sets no mark: its task's end is its
    /// arrival (#1154 D3), so the settle doesn't wait for a mark that never comes.
    @Test("an adapter-level refusal before the keeper ends the settle's wait for that join")
    func adapterRefusalBeforeTheKeeperEndsTheWait() async throws {
        let harness = try await AdapterTestHarness(adapterHarnessLand(tick: true), initialState: AdapterHarnessState(), hangBound: testHangBound)
        // The server's own player ID: the adapter refuses it before the keeper's join (#1062).
        let call = harness.begin(join: LandContext.systemPlayerID.rawValue, session: "s-system")
        #expect(await harness.land.settle() == .settled)
        #expect(harness.land.ticksStepped == 0)
        await #expect(throws: JoinError.self) { _ = try await harness.reply(of: call, within: .ticks(0)) }
        #expect(try await harness.land.state.joins == 0)
        try await harness.land.finish()
    }
}
