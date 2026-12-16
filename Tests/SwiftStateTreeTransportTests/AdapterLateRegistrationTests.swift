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

    /// Holds the adapter's registration after its keeper read; returns the gate.
    func holdAfterRead() async -> TestGate {
        let gate = TestGate()
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }.hook)
        return gate
    }

    func connect(_ session: SessionID) async {
        _ = await transport.handleConnection(sessionID: session, connection: LateRegistrationConnection())
    }

    /// A host's keeper join, without the adapter.
    func keeperJoin(_ session: SessionID, _ client: ClientID, as player: PlayerID) async throws {
        let decision = try await keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: client, sessionID: session, services: LandServices()
        )
        guard case .allow = decision else {
            Issue.record("keeper join of \(session.rawValue) denied")
            return
        }
    }
}

@Suite("#546 B3-1 rows c and e: the registration's success point and its fence", .timeLimit(.minutes(2)))
struct AdapterLateRegistrationTests {
    let player = PlayerID("p1")
    let session = SessionID("s1")
    let client = ClientID("c1")

    /// Review's condition 2 (rule 6): the transport mapped the player, then a takeover raised
    /// row c's marks before the bind. The adapter refuses, and the chain undoes the mapping it
    /// made, for its own connection only: a newer mapping of the player stays.
    @Test("A registration the transport accepted and the adapter then refused leaves no mapping of its own, and the newer one stays")
    func refusedBindUndoesItsTransportMapping() async throws {
        let f = await LateRegistrationFixture()
        let s1 = SessionID("s1"), s2 = SessionID("s2")
        await f.connect(s1)  // c1, generation 1
        await f.connect(s2)  // c2, generation 2
        try await f.keeperJoin(s1, ClientID("c1"), as: player)
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationTransportAnswered, arrival: 1) { await gate.arrive() }.hook)
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: ClientID("c1"), playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        // The transport holds the registration's mapping, pending: not routable before its bind
        // commits (#546 B3-4 D2, MF6).
        #expect(await f.transport.mappingRecordForTesting(s1, for: player).map { $0.holds == 1 && !$0.active } == true, "the transport didn't hold the registration's mapping")
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty, "a pending mapping is routable")
        // The takeover: the keeper retires s1's entry (row c's retirement notice), and the newer
        // session's mapping appears.
        try await f.keeperJoin(s2, ClientID("c2"), as: player)
        _ = await f.transport.registerSession(s2, for: player, connectionGeneration: 2)
        gate.open()
        await registration.value
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty, "the adapter bound a retired entry")
        #expect(await f.transport.playerSessionsForTesting(player) == [s2], "the undo removed only the refused registration's mapping")
        // A pending hold never touches the routing index: the record shows a leak (Codex on #1459).
        #expect(await f.transport.mappingRecordForTesting(s1, for: player) == nil, "the refused registration's hold leaked")
    }

    /// The row above on the join's end (#1333 PR C §5.1): the join's end has no row c, so its
    /// refusal here is the ledger's (s1's connection ended after the transport's answer). The
    /// undo removes the join's own pending mapping only: a newer mapping of the player, s2's,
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
        #expect(await f.transport.mappingRecordForTesting(s1, for: player).map { $0.holds == 1 && !$0.active } == true, "the transport didn't hold the join's mapping")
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
        delegate.forward.open()
        #expect(await withinHangBound { await disconnect.value }, "the disconnect never ended")
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty, "the adapter bound an ended connection")
        #expect(await f.transport.playerSessionsForTesting(player) == [s2], "the undo removed more than the join's own mapping")
        #expect(await f.transport.mappingRecordForTesting(s1, for: player) == nil, "the refused join's hold leaked")
    }

    /// Case 4 (row c), both variants: the registration of s1 read the keeper (s1's entry, or
    /// none), then a replacement on s2 came before its bind. The bind is refused: s1 never
    /// becomes the player's session, so a later registration of s2 doesn't find it to supersede.
    @Test("A registration whose read came before a replacement doesn't bind", arguments: [true, false])
    func registerReadBeforeReplacementCannotSupersedeReplacement(readFindsEntry: Bool) async throws {
        let f = await LateRegistrationFixture()
        let s1 = SessionID("s1"), s2 = SessionID("s2")
        await f.connect(s1)
        await f.connect(s2)
        if readFindsEntry { try await f.keeperJoin(s1, ClientID("c1"), as: player) }
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }.hook)
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: ClientID("c1"), playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        // The replacement: the player's entry on s2, admitted by the library's join path (an
        // admission through the transport, which raises row c's marks).
        await f.adapter.onConnect(sessionID: s2, clientID: ClientID("c2"))
        try await f.keeperJoin(s2, ClientID("c2"), as: player)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(!(await f.adapter.membershipSessionIDs(for: player).contains(s1)), "s1 bound after the replacement (read found entry: \(readFindsEntry))")
        let mapped = await f.transport.playerSessionsForTesting(player)
        #expect(!mapped.contains(s1), "the transport maps the player to s1: \(mapped)")
    }

    /// Case 7 (row c, A9): a host's keeper-only leave between the registration's read and its
    /// bind. The keeper's removal notice raises `retiredThrough`, and the bind is refused.
    @Test("A keeper-only leave between the registration's read and its bind refuses the bind")
    func leaveBetweenReadAndBindRefusesTheBind() async throws {
        let f = await LateRegistrationFixture()
        let s1 = SessionID("s1")
        await f.connect(s1)
        try await f.keeperJoin(s1, ClientID("c1"), as: player)
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }.hook)
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: ClientID("c1"), playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        try await f.keeper.leave(playerID: player, clientID: ClientID("c1"), sessionID: s1)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty)
    }

    /// Case 9 (plan §3.0.1), through the real adapter and keeper: the land shuts down between the
    /// registration's read and its bind. A land's end clears every entry without a notice per
    /// player; what refuses the bind is the adapter's teardown (`endSessionTicketsForTeardown`,
    /// from the keeper's destroy), which ends the registration's ticket.
    @Test("A land shutdown between the registration's read and its bind refuses the bind: nothing is bound or mapped")
    func landShutdownBetweenReadAndBindRefusesTheBind() async throws {
        let f = await LateRegistrationFixture()
        let s1 = SessionID("s1")
        await f.connect(s1)
        try await f.keeperJoin(s1, ClientID("c1"), as: player)
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }.hook)
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: ClientID("c1"), playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        await f.keeper.forceShutdown()
        gate.open()
        #expect(await registration.value == .refused(.ended))
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty)
    }

    /// Review's condition 3, the named differential: the supersede of the player's other sessions
    /// runs after the transport's answer now (on main it ran before the transport's await). At
    /// the registration's transport step, the player's older session is still a member.
    @Test("At the registration's transport step, the player's older session is still a member (the supersede waits for the answer)")
    func supersedeWaitsForTheTransportAnswer() async throws {
        let f = await LateRegistrationFixture()
        let s1 = SessionID("s1"), s2 = SessionID("s2")
        await f.connect(s1)
        await f.connect(s2)
        // S1 bound with no keeper entry (an unfenced binding), so the keeper's join of S2 below
        // retires nothing of the adapter's: only the registration of S2 supersedes S1.
        await f.adapter.registerSession(sessionID: s1, clientID: ClientID("c1"), playerID: player, authInfo: nil, connectionGeneration: 1)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s1])
        try await f.keeperJoin(s2, ClientID("c2"), as: player)
        let gate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationGeneration, arrival: 1) { await gate.arrive() }.hook)
        let registration = Task {
            await f.adapter.registerSession(sessionID: s2, clientID: ClientID("c2"), playerID: player, authInfo: nil, connectionGeneration: 2)
        }
        #expect(await gate.waitForArrivals(1))
        let during = await f.adapter.membershipSessionIDs(for: player)
        gate.open()
        await registration.value
        #expect(during == [s1], "the supersede ran before the transport's answer: \(during)")
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
    }

    @Test("A registration accepted for the ID's earlier connection, arriving after it reconnected, maps nothing")
    func lateRegistrationCannotMapReusedConnection() async throws {
        let definition = Land("late-registration", using: LateRegistrationState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let transport = WebSocketTransport()
        await transport.setClientIDSupplierForTesting { _ in ClientID("c1") }
        let keeper = LandKeeper(definition: definition, initialState: LateRegistrationState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "late-registration")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)

        // The ID's first connection (generation 1) ends; the ID connects again (generation 2).
        _ = await transport.handleConnection(sessionID: session, connection: LateRegistrationConnection())
        await transport.handleDisconnection(sessionID: session)
        _ = await transport.handleConnection(sessionID: session, connection: LateRegistrationConnection())
        // A host's keeper join of the player on the ID, then its registration made for the
        // first connection, delivered late.
        let decision = try await keeper.join(
            session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
            clientID: client, sessionID: session, services: LandServices()
        )
        guard case .allow = decision else {
            Issue.record("keeper join denied")
            return
        }
        let outcome = await adapter.registerSession(
            sessionID: session, clientID: client, playerID: player, authInfo: nil, connectionGeneration: 1
        )
        #expect(outcome == .refused(.connectionNotLive))
        #expect(await transport.playerSessionsForTesting(player).isEmpty, "the transport mapped the player to the ID's new connection")
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty, "the adapter bound the ID's new connection to the player")
        #expect(await adapter.connectionGenerations[session] != 1)
    }
}

extension TransportAdapter {
    /// Tests: posts junk entry notices through the sink, inside the adapter's isolation (so its
    /// core can't step the mailbox meanwhile), until one is refused. Returns how many went in.
    fileprivate func fillEntryNoticesUntilRefused(limit: Int) -> Int {
        var posted = 0
        while entryNoticeSink.phase == .live, posted < limit {
            entryNoticeSink.post(.removed(PlayerID("junk-\(posted)"), Epoch(rawValue: 1)))
            posted += 1
        }
        return posted
    }

}

extension LandKeeper where State == LateRegistrationState {
    /// Tests: fills `adapter`'s mailbox through its (nonisolated) sink until a notice is
    /// refused, then runs this keeper's live clear step, in one segment of the executor the
    /// adapter's core shares with its keeper, so the core can't take its mailbox in between:
    /// the clear's own notice is refused (Review on #1269 r3).
    fileprivate func fillThenClear(_ adapter: TransportAdapter) -> (posted: Int, refusedByClear: Int) {
        let sink = adapter.entryNoticeSink
        var posted = 0
        while sink.phase == .live, posted < 1 << 16 {
            sink.post(.removed(PlayerID("junk-\(posted)"), Epoch(rawValue: 1)))
            posted += 1
        }
        let before = sink.refusedDeliveries
        markDrainingForTesting(cause: .forceShutdown)
        return (posted, sink.refusedDeliveries - before)
    }
}

/// Review on #1269 (MF2 to MF4): the notice carrier is a sink the adapter installs on its
/// keeper, independent of the attach; a land's clear posts a floor; the fence fails closed.
@Suite("#546 B3-1 row c: the keeper's entry notice sink", .timeLimit(.minutes(2)))
struct AdapterEntryNoticeSinkTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")

    /// MF2: a repeat registration of a bound session, refused after the transport's answer,
    /// undoes only a mapping it inserted. Since #1069 the keeper-only leave that refused it
    /// also retires the session it repeats (4018), so the committed mapping goes with the
    /// retire's close, and the repeat is refused as an ended session's.
    @Test("A repeat registration held across a keeper-only leave of its session's entry is refused as ended: the retire closed the session (#1069)")
    func repeatRegistrationAcrossAKeeperOnlyLeaveIsRefusedAsEnded() async throws {
        let f = await LateRegistrationFixture()
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        #expect(await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1) == .registered)
        #expect(await f.transport.playerSessionsForTesting(player) == [s1])
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationTransportAnswered, arrival: 1) { await gate.arrive() }.hook)
        let again = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        // The player's entry moves on (a keeper leave): the repeat's bind refuses. Since #1069
        // the removal also retires s1 (bound to that entry) and closes it with 4018. The notice
        // is parked across the leave, so the adapter reads as before it, then stepped while the
        // repeat is still held: the retire runs first, and the repeat's bind reads the raised
        // mark and refuses.
        let hold = f.adapter.holdEntryNoticesForTesting()
        let marks = await f.adapter.entryMarksForRetireTests(player)
        try await f.keeper.leave(playerID: player, clientID: c1, sessionID: s1)
        #expect(await f.adapter.entryMarksForRetireTests(player) == marks, "control: the removal notice wasn't parked")
        #expect(await f.adapter.isJoined(sessionID: s1), "control: s1 was unbound before its notice was stepped")
        hold.release()
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await f.adapter.sessionsRemovedByHost == 1, "the removal didn't retire s1")
        gate.open()
        let outcome = await again.value
        // The retire ended s1 first, so the repeat is refused as an ended session's, and the
        // retire's close took the committed mapping with the connection: no mapping and no
        // hold of the repeat's remain. The rollback of a refused bind that keeps a mapping it
        // didn't insert is `refusedBindUndoesItsTransportMapping`'s.
        #expect(outcome == .refused(.ended), "\(outcome)")
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty, "the retired session's mapping stayed")
        #expect(await f.transport.mappingRecordForTesting(s1, for: player) == nil, "a hold on the retired session's mapping leaked")
    }

    /// MF3: the keeper isn't attached to this adapter (its first requester), yet the keeper's
    /// removal reaches the adapter's fence: the sink is installed at the adapter's init.
    @Test("A registration on an adapter the keeper isn't attached to still sees the keeper's retirement")
    func firstRequesterRegistrationSeesKeeperRetirement() async throws {
        let f = await LateRegistrationFixture(attach: false)
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        let gate = await f.holdAfterRead()
        defer { gate.open() }
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        try await f.keeper.leave(playerID: player, clientID: c1, sessionID: s1)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
    }

    /// MF3: the land's end clears every entry before the adapter hears of the destroy. The
    /// keeper's live drain step (`markDrainingForTesting`, the same clear as the shutdown turn's:
    /// `players` cleared, drain flag set) runs between the registration's read and its bind, and
    /// no destroy notification follows, so the bind still has its ticket; the clear's floor
    /// refuses it. (A real `forceShutdown` doesn't reach its drain while the registration's chain
    /// holds its lanes, and `.shutdownTurnApplied` is the legacy path's hold, so neither can
    /// stand between the clear and `onLandDestroyed` here.)
    @Test("A land's clear before its destroy notification refuses a registration's bind")
    func shutdownClearBeforeDestroyNotificationRefusesRegistration() async throws {
        let f = await LateRegistrationFixture()
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        let gate = await f.holdAfterRead()
        defer { gate.open() }
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        await f.keeper.markDrainingForTesting(cause: .forceShutdown)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty)
    }

    /// r2 MF1: the land's clear is terminal. A read that found no entry on a land nobody joined
    /// (`0 == 0`) is held across the clear and refused at its bind.
    @Test("A land's clear refuses a registration that read no entry, before the destroy notification")
    func shutdownClearRefusesAbsentEntryRegistrationBeforeDestroy() async throws {
        let f = await LateRegistrationFixture()
        await f.connect(s1)
        let gate = await f.holdAfterRead()
        defer { gate.open() }
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        await f.keeper.markDrainingForTesting(cause: .forceShutdown)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.transport.playerSessionsForTesting(player).isEmpty)
    }

    /// r2 MF2: an adapter built for a keeper that already has a bound adapter's sink doesn't
    /// disable it: its own install is refused, and it stays unbound until the keeper binds it.
    @Test("An unattached second adapter doesn't disable the bound adapter's registrations")
    func unattachedSecondAdapterDoesNotDisableOwner() async throws {
        let f = await LateRegistrationFixture()
        let second = TransportAdapter(keeper: f.keeper, transport: WebSocketTransport(), landID: "late-registration")
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(second.entryNoticeSink.phase == .unbound)
        #expect(f.keeper.entryNoticeSinkReplacements == 0)
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        #expect(await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1) == .registered)
        // The unbound adapter hears no notice, so it binds nothing.
        await second.onConnect(sessionID: s1, clientID: c1)
        #expect(await second.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil) == .refused(.entryReplaced))
    }

    /// r2 MF2: the sink follows the keeper's binding. A → B → A: B's attach replaces A's sink, and
    /// A's re-attach makes it current again under a new generation, so A registers; a read A
    /// took while B was bound refuses.
    @Test("A refused attach leaves the registration with the keeper's one binding (#1522 §5.1)")
    func refusedAttachLeavesTheRegistration() async throws {
        let f = await LateRegistrationFixture()
        let b = TransportAdapter(keeper: f.keeper, transport: WebSocketTransport(), landID: "late-registration")
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        let refused = await f.keeper.attachTransport(b)
        guard case .failure(.alreadyAttached) = refused else { Issue.record("B's attach: \(refused)"); return }
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(b.entryNoticeSink.phase == .unbound)
        #expect(f.keeper.entryNoticeSinkReplacements == 0)
        #expect(await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1) == .registered)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s1])
    }

    /// r2 MF2 (r1 MF4): a notice the full mailbox refused may have been the retirement of the
    /// entry a registration read. The overflow refuses that read at its bind; the core recovers
    /// the sink when it takes its mailbox, and a fresh read binds.
    @Test("An overflow refuses a read from before it, and a fresh read after the recovery binds")
    func overflowRecoversForFreshReadsOnly() async throws {
        let f = await LateRegistrationFixture()
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        let gate = await f.holdAfterRead()
        defer { gate.open() }
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        let posted = await f.adapter.fillEntryNoticesUntilRefused(limit: 1 << 16)
        #expect(f.adapter.entryNoticeSink.phase == .overflowed, "no notice was refused after \(posted)")
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(f.adapter.entryNoticeSink.phase == .live, "the core took its mailbox and didn't recover the sink")
        #expect(await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1) == .registered)
    }

    /// r3 MF: the land's clear survives a full mailbox. Its mail is lost, but the keeper's slot
    /// latches it: the held read refuses, and so does a fresh registration (the mailbox's
    /// recovery doesn't reopen a terminal sink).
    @Test("A land's clear refused by a full mailbox still refuses every registration")
    func shutdownClearSurvivesMailboxOverflow() async throws {
        let f = await LateRegistrationFixture()
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        let gate = await f.holdAfterRead()
        defer { gate.open() }
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        let filled = await f.keeper.fillThenClear(f.adapter)
        #expect(filled.refusedByClear == 1, "the clear's own notice was delivered (filled \(filled.posted)): the case doesn't reach the latch")
        #expect(f.adapter.entryNoticeSink.phase == .terminal)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(f.adapter.entryNoticeSink.phase == .terminal, "the mailbox's recovery reopened the sink after the clear")
        #expect(await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1) == .refused(.entryReplaced))
    }

    /// r3 S, under #1522: the keeper's one attach hands the notices over. A's sink was installed
    /// at init on a keeper never attached; attaching B installs B's sink, and a read A took
    /// before it refuses. A, never attached, holds no attachment: its sync request is refused.
    @Test("The one attach installs its sink, and an older adapter's held read refuses; the unattached adapter's request is refused")
    func attachHandsTheSinkOver() async throws {
        let f = await LateRegistrationFixture(attach: false)
        let b = TransportAdapter(keeper: f.keeper, transport: WebSocketTransport(), landID: "late-registration")
        #expect(f.adapter.entryNoticeSink.phase == .live)
        #expect(b.entryNoticeSink.phase == .unbound)
        await f.connect(s1)
        try await f.keeperJoin(s1, c1, as: player)
        let gate = await f.holdAfterRead()
        defer { gate.open() }
        let registration = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1)
        }
        #expect(await gate.waitForArrivals(1))
        _ = await f.keeper.attachTransport(b)
        #expect(b.entryNoticeSink.phase == .live, "B's attach didn't install its sink")
        #expect(f.adapter.entryNoticeSink.phase == .replaced)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(await f.adapter.syncNowReportingOutcome() == .skipped, "A holds no attachment")
    }
}

/// #1069 r1 (Q4): a keeper with no attached in-turn adapter has no kick retirement, so its
/// takeover's kick posts a plain removal, and the adapter retires the old session with 4018:
/// every removal has exactly one ender.
@Test("An unattached adapter's session, taken over by a raw keeper join: retired with 4018 (#1069)")
func unattachedTakeoverRetiresTheOldSession() async throws {
    let f = await LateRegistrationFixture(attach: false)
    let player = PlayerID("p1"), s1 = SessionID("s1"), c1 = ClientID("c1")
    let connection = HostRemovalConnection()
    _ = await f.transport.handleConnection(sessionID: s1, connection: connection)
    try await f.keeperJoin(s1, c1, as: player)
    try #require(await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 1) == .registered)
    try await f.keeperJoin(SessionID("s2"), ClientID("c2"), as: player)
    _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
    #expect(await f.adapter.isJoined(sessionID: s1) == false, "the taken-over session stayed bound")
    #expect(await withinHangBound { await connection.closed.waitForArrivals(1) }, "the taken-over session was never closed")
    #expect(await connection.closes == [SessionClose.Code.removedByHost])
}
