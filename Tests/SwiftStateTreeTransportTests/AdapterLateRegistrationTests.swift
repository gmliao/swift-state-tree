// #546 B3-1, plan §3.0 row e and §3.0.1 case 5: a registration accepted for an earlier
// connection of a session ID maps nothing once the ID is connected again.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct LateRegistrationState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

private struct LateRegistrationConnection: WebSocketConnection {
    func send(_ data: Data, kind: WebSocketFrameKind) async throws {}
    func close() async throws {}
}

/// The adapter as the transport's delegate, noting each disconnect's arrival (not awaited, never
/// held) before forwarding it.
private actor ArrivalNotingDelegate: TransportDelegate {
    let adapter: TransportAdapter
    /// Opened at the start: the gate counts arrivals and never holds one.
    let arrived = TestGate()
    /// Holds the disconnect's forward to the adapter when not opened: the transport removed the
    /// connection, and its disconnect hasn't reached the adapter yet. Open by default.
    let forward = TestGate()
    init(_ adapter: TransportAdapter, holdsForward: Bool = false) {
        self.adapter = adapter
        arrived.open()
        if !holdsForward { forward.open() }
    }
    func onConnect(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo?) async {
        await adapter.onConnect(sessionID: sessionID, clientID: clientID, authInfo: authInfo)
    }
    func onDisconnect(sessionID: SessionID, clientID: ClientID) async {
        Task { await arrived.arrive() }
        await forward.arrive()
        await adapter.onDisconnect(sessionID: sessionID, clientID: clientID)
    }
    func onMessage(_ message: Data, from sessionID: SessionID) async { await adapter.onMessage(message, from: sessionID) }
}

/// An adapter over a real `WebSocketTransport` whose connections get the clients `c1`, `c2`,
/// ... in connection order.
private struct LateRegistrationFixture {
    let transport = WebSocketTransport()
    let keeper: LandKeeper<LateRegistrationState>
    let adapter: TransportAdapter

    init(attach: Bool = true) async {
        let definition = Land("late-registration", using: LateRegistrationState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        await transport.setClientIDSupplierForTesting { generation in ClientID("c\(generation)") }
        keeper = LandKeeper(definition: definition, initialState: LateRegistrationState(), autoStartLoops: false)
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "late-registration")
        await transport.setDelegate(adapter)
        if attach { await keeper.setTransport(adapter) }
    }

    func connect(_ session: SessionID) async {
        _ = await transport.handleConnection(sessionID: session, connection: LateRegistrationConnection())
    }

}

@Suite("The join mapping fence", .timeLimit(.minutes(2)))
struct AdapterLateRegistrationTests {
    let player = PlayerID("p1")
    let session = SessionID("s1")
    let client = ClientID("c1")

    /// The ledger refuses the bind after the connection ends.
    /// The undo removes the join's own pending mapping only: a newer mapping of the player, s2's,
    /// stays.
    @Test("A join end the transport accepted and the ledger then refused leaves no mapping of its own, and the newer one stays")
    func refusedJoinEndUndoesItsTransportMapping() async throws {
        let f = await LateRegistrationFixture()
        let delegate = ArrivalNotingDelegate(f.adapter, holdsForward: true)
        await f.transport.setDelegate(delegate)
        let s1 = SessionID("s1"), s2 = SessionID("s2")
        await f.connect(s1)  // c1, generation 1
        await f.connect(s2)  // c2, generation 2
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await gate.arrive() }.hook)
        let adapter = f.adapter, player = player
        let join = Task {
            try await adapter.admitJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                clientID: ClientID("c1"), sessionID: s1, authInfo: nil, connectionGeneration: 1,
                joinResponse: testJoinResponseBuilder(landID: "late-registration")
            )
        }
        #expect(await gate.waitForArrivals(1))
        #expect(await f.transport.playerSessionsForTesting(player).contains(s1) == false)
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty, "a pending mapping is routable")
        // s1's connection ends after the transport's answer, and the newer session's mapping
        // appears.
        _ = await f.transport.registerSession(s2, for: player, connectionGeneration: 2)
        // The transport removes the connection before it calls its delegate, so the delegate's
        // arrival is the removal's signal. The delegate holds its forward (#546 B3-3d 1c-2c: the
        // join's answer is no lane item, so a disconnect no longer queues behind it): the answer's
        // decision then finds the connection ended by the ledger alone.
        let disconnect = Task { await f.transport.handleDisconnection(sessionID: s1) }
        try #require(await delegate.arrived.waitForArrivals(1), "the disconnect never reached its onDisconnect")
        #expect(f.transport.isLiveConnection(s1, generation: 1) == false, "control: s1's connection is still live")
        gate.open()
        #expect(await withinHangBound { _ = await join.result }, "the join never ended")
        // The join flipped in its admission's step, before its end: the end answers the flip's own
        // success, completed in turn (round 2 on #1564), never nil and never a thrown error.
        expectFlippedJoinAnswer(await join.result, "the refused bind of a flipped join")
        #expect(await f.adapter.endedConnectionBindsRefused == 1, "the ledger didn't refuse")
        #if DEBUG
        // #1711 r1 F2: the join end's undo, from the core's flush, takes the mailbox nowhere
        // outside its one step (start to step, and the step's return to its host part's end).
        let probe = await f.adapter.takeProbeForTesting.filter { $0.hasPrefix("undo ") }
        func point(_ name: String) -> UInt64? { probe.last { $0.hasPrefix("undo \(name) ") }.flatMap { UInt64($0.split(separator: " ").last ?? "") } }
        print("TAKE-PROBE undo (flush): \(probe)")
        if let start = point("start"), let step = point("step"), let after = point("after"), let end = point("end") {
            #expect(step - start == 0 && end - after == 0, "the undo took the mailbox outside its step: \(probe)")
        } else {
            Issue.record("control: the undo didn't reach its probe points: \(probe)")
        }
        #endif
        delegate.forward.open()
        #expect(await withinHangBound { await disconnect.value }, "the disconnect never ended")
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty, "the adapter bound an ended connection")
        await f.adapter.waitForOutboundIdleForTesting()
        #expect(await f.transport.mappingAttempts == 1)
        #expect(await f.transport.playerSessionsForTesting(player) == [s2], "the undo removed more than the join's own mapping")
        #expect(await f.transport.playerSessionsForTesting(player).contains(s1) == false)
    }
}

@Suite("#546 B3-1 row c: the keeper's entry notice sink", .timeLimit(.minutes(2)))
struct AdapterEntryNoticeSinkTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")

    private func checkRetire(_ f: LateRegistrationFixture, owner: TransportAdapter,
                             other: TransportAdapter, transport: WebSocketTransport) async throws {
        await transport.setDelegate(owner)
        _ = await transport.handleConnection(sessionID: s1, connection: LateRegistrationConnection())
        let result = try await owner.performJoin( // keeper-entry: allow the sink owner must make the binding
            playerSession: PlayerSession(playerID: player.rawValue, isVerified: true),
            clientID: c1, sessionID: s1, authInfo: nil,
            joinResponse: testJoinResponseBuilder(landID: "late-registration"))
        _ = try #require(result)
        let generation = try #require(await f.keeper.entryGenerationForRetireTests(player))
        try await f.keeper.leaveEntry(playerID: player, generation: generation)
        _ = await owner.waiterCountForTesting(.backgroundIdle)
        _ = await other.waiterCountForTesting(.backgroundIdle)
        #expect(await owner.sessionsRemovedByHost == 1)
        #expect(await !owner.isJoined(sessionID: s1))
        #expect(await other.sessionsRemovedByHost == 0)
    }

    @Test("A second adapter leaves retirement with the attached owner")
    func unattachedSecondAdapterDoesNotDisableOwner() async throws {
        let f = await LateRegistrationFixture()
        let b = TransportAdapter(keeper: f.keeper, transport: WebSocketTransport(), landID: "late-registration")
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(b.entryNoticeSink.phase == .unbound)
        #expect(f.keeper.entryNoticeSinkReplacements == 0)
        try await checkRetire(f, owner: f.adapter, other: b, transport: f.transport)
    }

    @Test("A refused attach leaves retirement with the attached owner")
    func refusedAttachLeavesTheRegistration() async throws {
        let f = await LateRegistrationFixture()
        let b = TransportAdapter(keeper: f.keeper, transport: WebSocketTransport(), landID: "late-registration")
        guard case .failure(.alreadyAttached) = await f.keeper.attachTransport(b) else {
            Issue.record("B's attach wasn't refused")
            return
        }
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(b.entryNoticeSink.phase == .unbound)
        #expect(f.keeper.entryNoticeSinkReplacements == 0)
        try await checkRetire(f, owner: f.adapter, other: b, transport: f.transport)
    }

    @Test("The attached adapter takes the sink from its first requester")
    func attachHandsTheSinkOver() async throws {
        let f = await LateRegistrationFixture(attach: false)
        let transport = WebSocketTransport()
        await transport.setClientIDSupplierForTesting { _ in ClientID("c1") }
        let b = TransportAdapter(keeper: f.keeper, transport: transport, landID: "late-registration")
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(b.entryNoticeSink.phase == .unbound)
        _ = await f.keeper.attachTransport(b)
        #expect(b.entryNoticeSink.phase == .live)
        #expect(f.adapter.entryNoticeSink.phase == .replaced)
        try await checkRetire(f, owner: b, other: f.adapter, transport: transport)
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped)
    }
}
