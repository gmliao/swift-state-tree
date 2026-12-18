// Tests/SwiftStateTreeTransportTests/JoinAnswerWindowLeakTests.swift
//
// #546 B3-3d 1c-2c, Review-2's window row: a joiner that disconnects after its answer and before
// the owed commit of its mapping, on a tick land with another player joined, leaves the keeper.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct AnswerWindowLeakState: StateNodeProtocol {
    @Sync(.broadcast) var joins: Int = 0
    @Sync(.broadcast) var leaves: Int = 0
    @Sync(.broadcast) var counter: Int = 0
}

private actor AnswerWindowFrames {
    private(set) var frames: [String] = []
    func note(_ data: Data) { frames.append(String(decoding: data, as: UTF8.self)) }
}

private struct AnswerWindowConnection: WebSocketConnection {
    let log: AnswerWindowFrames
    func send(_ data: Data, kind: WebSocketFrameKind) async throws { await log.note(data) }
    func close() async throws {}
    func close(with close: SessionClose) async throws {}
}

@Suite("#546 B3-3d 1c-2c: a disconnect in the answer's window", .serialized, .timeLimit(.minutes(2)))
struct JoinAnswerWindowLeakTests {
    /// Review-2 on 2c: p2 joins fully, then p1's owed commit is held, p1's connection goes, and
    /// the owed calls run. p1 leaves the keeper once, and its late commit leaves no mapping.
    @Test("Review-2: a joiner disconnected before its owed commit leaves the keeper once")
    func joinerDisconnectsInTheWindow() async throws {
        let definition = Land("answer-window-leak", using: AnswerWindowLeakState.self) {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        let transport = WebSocketTransport()
        // The joins use the transport's own client IDs: the disconnect's leave names the client
        // the transport assigned, and the keeper's identity leave drops another one (with
        // `ClientID("c1")` against the transport's ID, a fully joined player isn't left either).
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        let harness = try await AdapterTestHarness(definition, initialState: AnswerWindowLeakState(), transport: transport, landID: "answer-window-leak")
        let keeper = harness.land.keeper, adapter = harness.adapter
        let landID = await adapter.landIDForOutbound
        // Each step settles the whole fixture (both cores, the owed calls, the writer, the send
        // drains) before and after its tick, and says so if it doesn't (#1626 b): a keeper-only
        // settle under a short bound, its result dropped, stepped whatever was in flight.
        let fixture = FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter, webSocket: transport))
        func settleAndStep() async {
            let before = await fixture.settle()
            #expect(before.isSettled, "the fixture never settled before the tick: \(before)")
            await keeper.stepTickOnce() // keeper-entry: allow Review-2's window setup, a tick land stepped by hand
            let after = await fixture.settle()
            #expect(after.isSettled, "the fixture never settled after the tick: \(after)")
        }
        func join(_ player: String, _ session: SessionID, _ client: String) async throws -> Task<TransportAdapter.JoinResult?, any Error> {
            _ = await transport.handleConnection(sessionID: session, connection: AnswerWindowConnection(log: AnswerWindowFrames()))
            let generation = try #require(await transport.connectionGeneration(for: session))
            return Task {
                try await adapter.performJoin(playerSession: PlayerSession(playerID: player), clientID: ClientID(client), sessionID: session, // keeper-entry: allow Review-2's window setup, joins driven by hand
                                              authInfo: nil, connectionGeneration: generation, joinResponse: testJoinResponseBuilder(landID: landID))
            }
        }
        let s1 = SessionID("s1"), s2 = SessionID("s2"), p1 = PlayerID("p1")
        let j2 = try await join("p2", s2, "c1")
        for _ in 0 ..< 8 { await settleAndStep(); if await !adapter.isJoining(s2), await adapter.isJoined(sessionID: s2) { break } }
        _ = await withinHangBound { _ = await j2.result }
        let bound = TestGate()
        defer { bound.open() }
        // The writer is deliberately blocked from here until the disconnect has run.
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationBound, arrival: 1) { await bound.arrive() }.hook)
        func stepWithHeldWriter() async throws {
            try await requireSettledCores()
            await keeper.stepTickOnce() // keeper-entry: allow a manual tick with the mapping marker held
            try await requireSettledCores()
        }
        func requireSettledCores() async throws {
            let result = await fixture.settleCores()
            try #require(result.isSettled, "\(result)")
        }
        let j1 = try await join("p1", s1, "c2")
        for _ in 0 ..< 8 where bound.arrivalCount == 0 { try await stepWithHeldWriter() }
        try #require(await bound.waitForArrivals(1, within: testHangBound), "p1's owed commit was never reached")
        await transport.handleDisconnection(sessionID: s1)
        for _ in 0 ..< 4 { try await stepWithHeldWriter() }
        bound.open()
        _ = await withinHangBound { _ = await j1.result }
        for _ in 0 ..< 6 { await settleAndStep() }
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        for _ in 0 ..< 3 { await settleAndStep() }
        let state = await keeper.currentState()
        let players = await keeper.playerCount()
        #expect(await transport.playerSessionsForTesting(p1).contains(s1) == false)
        #expect(players == 1, "p1 stayed in the keeper after its disconnect")
        #expect(state.joins == 2 && state.leaves == 1)
        #expect(await !adapter.isJoined(sessionID: s1))
        await keeper.forceShutdown()
    }
}
