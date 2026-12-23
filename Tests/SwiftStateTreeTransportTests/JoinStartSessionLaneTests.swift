// Tests/SwiftStateTreeTransportTests/JoinStartSessionLaneTests.swift
//
// A join's start takes only its session's lane (#546 B3-3d D1, 1c-2d): a slow join of one
// session doesn't hold another session's disconnect. Holds, never timing.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTurns

@StateNodeBuilder
struct JoinStartLaneState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var leaves: Int = 0
}

@PlainData
struct JoinStartLaneHoldOutput: ResolverOutput {}

/// Holds the CanJoin resolver of a session registered here; every other session passes.
private enum JoinStartLaneHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

struct JoinStartLaneHoldResolver: ContextResolver {
    typealias Output = JoinStartLaneHoldOutput

    static func resolve(ctx: ResolverContext) async throws -> JoinStartLaneHoldOutput {
        if let gate = JoinStartLaneHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        return JoinStartLaneHoldOutput()
    }
}

private actor JoinStartLaneTransport: Transport {
    var delegate: TransportDelegate?
    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
}

private struct JoinStartLaneFixture {
    static let joinResponse = testJoinResponseBuilder(landID: "join-start-lane")

    let keeper: LandKeeper<JoinStartLaneState>
    let adapter: TransportAdapter
    let transport: JoinStartLaneTransport

    init() async {
        let definition = Land("join-start-lane", using: JoinStartLaneState.self) {
            AccessControl { UnverifiedTakeover() }  // a row takes over by name, without a token (#1097 step 6)
            Rules {
                CanJoin(resolvers: JoinStartLaneHoldResolver.self) { _, _, _, _ in .allow }
                OnJoin { state, _ in state.joins += 1 }
                OnLeave { state, _ in state.leaves += 1 }
            }
        }
        transport = JoinStartLaneTransport()
        keeper = LandKeeper(definition: definition, initialState: JoinStartLaneState(), autoStartLoops: false)  // keeper-entry: allow the fixture holds the keeper's own join facade (`.join`)
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "join-start-lane")  // keeper-entry: allow join-budget the rows hold joins past any budget; the router-free adapter has none
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
    }

    /// The library's join (the router's path), as `TransportAdapterRegisterSessionTests` joins.
    func join(_ session: SessionID, _ client: ClientID, as player: PlayerID, attempt: UInt64? = nil) async throws -> Bool {
        await adapter.onConnect(sessionID: session, clientID: client)
        return try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client, sessionID: session, authInfo: nil,
            joinResponse: JoinStartLaneFixture.joinResponse,
            joinAttempt: attempt
        ) != nil
    }
}

@Suite("A join's start takes only its session's lane (#546 B3-3d D1)")
struct JoinStartSessionLaneTests {
    /// r7 (D1): s2 joined; s1's join is held in its CanJoin resolver. s2's disconnect runs to its
    /// end while s1's join is still held: no land-wide lane holds it behind s1's keeper join.
    @Test("r7: a held CanJoin of one session doesn't hold another session's disconnect")
    func slowCanJoinDoesntHoldAnotherSessionsDisconnect() async throws {
        let f = await JoinStartLaneFixture()
        let s1 = JoinStartLaneHold.gates.fresh { SessionID("r7-held-\($0)") }
        let held = JoinStartLaneHold.gates.gate(s1)
        let s2 = SessionID("r7-other-\(s1.rawValue)"), c1 = ClientID("r7-c1"), c2 = ClientID("r7-c2")
        #expect(try await f.join(s2, c2, as: PlayerID("r7-p2")), "s2 didn't join")

        let slow = Task { try await f.join(s1, c1, as: PlayerID("r7-p1")) }
        #expect(await held.waitForArrivals(1), "s1's CanJoin resolver never ran")

        let disconnected = TestGate()
        disconnected.open()
        let disconnect = Task {
            await f.adapter.onDisconnect(sessionID: s2, clientID: c2)
            await disconnected.arrive()
        }
        #expect(await disconnected.waitForArrivals(1), "s2's disconnect waited behind s1's held join")
        #expect(await f.keeper.currentState().leaves == 1, "s2's disconnect didn't run its leave")
        #expect(held.arrivalCount == 1)

        held.open()
        await disconnect.value
        #expect(try await slow.value, "s1's join didn't join once released")
        #expect(await f.keeper.currentState().joins == 2)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }
    /// r7b (D1): the same with s1's join held at the keeper's facade (`.join`), before its
    /// intake: the start is in the keeper's join, short of the place it would wait for. s2's
    /// disconnect still runs to its end.
    @Test("r7b: a keeper join held before its intake doesn't hold another session's disconnect", .callsOnly("one session's join is held on its way while another session's mail passes it, which the keeper's one mailbox can't do; by mail, JoinStartSessionLaneTests \"r7: a held CanJoin of one session doesn't hold another session's disconnect\""))
    func joinHeldBeforeIntakeDoesntHoldAnotherSessionsDisconnect() async throws {
        let f = await JoinStartLaneFixture()
        let s1 = SessionID("r7b-held"), s2 = SessionID("r7b-other"), c1 = ClientID("r7b-c1"), c2 = ClientID("r7b-c2")
        #expect(try await f.join(s2, c2, as: PlayerID("r7b-p2")), "s2 didn't join")
        let held = TestGate()
        defer { held.open() }
        await f.keeper.installHolds(HoldRegistry.at(.join) { await held.arrive() })

        let slow = Task { try await f.join(s1, c1, as: PlayerID("r7b-p1")) }
        #expect(await held.waitForArrivals(1), "s1's keeper join never reached the facade")

        let disconnected = TestGate()
        disconnected.open()
        let disconnect = Task {
            await f.adapter.onDisconnect(sessionID: s2, clientID: c2)
            await disconnected.arrive()
        }
        #expect(await disconnected.waitForArrivals(1), "s2's disconnect waited behind s1's held join")
        #expect(await f.keeper.currentState().leaves == 1, "s2's disconnect didn't run its leave")

        held.open()
        await disconnect.value
        #expect(try await slow.value, "s1's join didn't join once released")
        #expect(await f.keeper.currentState().joins == 2)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// r6 (D1, one session): with the start off the land lane, a second attempt of the session
    /// can reach its start while the first one's keeper join is held at the facade, before its
    /// intake. It is refused at its start (one attempt per session at a time), so no older
    /// intake can follow a newer one on the session; released, the first joins.
    @Test("r6: a second attempt of a session while its first is held before intake is refused; the first joins")
    func secondAttemptWhileTheFirstIsHeldIsRefused() async throws {
        let f = await JoinStartLaneFixture()
        let s1 = SessionID("r6-held"), c1 = ClientID("r6-c1")
        let held = TestGate()
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await held.arrive() }.hook)
        let first = Task { try await f.join(s1, c1, as: PlayerID("r6-p1")) }
        try #require(await held.waitForArrivals(1), "the first attempt's keeper join never reached the facade")
        let refusedBefore = await f.adapter.staleJoinAttemptsRefused

        #expect(try await f.join(s1, c1, as: PlayerID("r6-p1")) == false, "the second attempt joined while the first was held")
        #expect(await f.adapter.staleJoinAttemptsRefused == refusedBefore + 1)
        #expect(await f.keeper.currentState().joins == 0)

        held.open()
        #expect(try await first.value, "the first attempt didn't join once released")
        #expect(await f.keeper.currentState().joins == 1)
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// D1, numbered (#548, #1596's review): r6b's shape through the adapter's public numbered
    /// overload, `performJoin(…, joinAttempt:)`, which carries no attempt end. s1's join
    /// (attempt 1) is held at the keeper's facade while s2's (attempt 2), of the same player,
    /// joins; released, s1's late intake is refused by the keeper as stale: s2 keeps the entry,
    /// and nothing is left.
    @Test("D1n: an older numbered join through performJoin, held before intake, is refused at the keeper's intake; the newer keeps the entry", .callsOnly("one session's join is held on its way while another session's mail passes it, which the keeper's one mailbox can't do; an older attempt that arrives later, by mail: LandRouterJoinAttemptTests \"Two live sessions of one player: an older attempt admitted after a newer one is refused\" and AttemptEndByMailTests \"a mailed join to a full land is refused roomIsFull, and an older router attempt is stale\""))
    func numberedOlderJoinIsRefusedAtIntake() async throws {
        let f = await JoinStartLaneFixture()
        let s1 = SessionID("d1n-older"), s2 = SessionID("d1n-newer")
        let c1 = ClientID("d1n-c1"), c2 = ClientID("d1n-c2"), player = PlayerID("d1n-p")
        let held = TestGate()
        defer { held.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await held.arrive() }.hook)
        let first = Task { try await f.join(s1, c1, as: player, attempt: 1) }
        try #require(await held.waitForArrivals(1), "s1's keeper join never reached the facade")
        #expect(try await f.join(s2, c2, as: player, attempt: 2), "s2 didn't join while s1 was held")

        held.open()
        let older = await first.result
        #expect((try? older.get()) != true, "the older numbered join joined: \(older)")
        #expect(await f.keeper.entrySession(for: player)?.sessionID == s2, "the older join took the newer entry")
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.keeper.currentState().leaves == 0, "the newer session's entry was left")
    }

    /// D1, direct joins (Main's pin for r6b's fix): a direct join has no attempt number, so no
    /// newer start voids it. s1's direct join is held at the facade while s2's, of the same
    /// player, joins; released, s1's intake takes over s2's entry: newest arrival at the
    /// keeper's intake wins, as before.
    @Test("D1: a direct join held before intake still takes over at its intake (no attempt number, no void)", .callsOnly("one session's join is held on its way while another session's mail passes it, which the keeper's one mailbox can't do; by mail the newest arrival is the newest post: MailedEndsTests \"2a: a takeover of a member: one OnLeave, the old record settles, the player keeps its slot\""))
    func directJoinKeepsNewestArrivalWins() async throws {
        let f = await JoinStartLaneFixture()
        let s1 = SessionID("d1-direct-held"), s2 = SessionID("d1-direct-other")
        let c1 = ClientID("d1-c1"), c2 = ClientID("d1-c2"), player = PlayerID("d1-p")
        let held = TestGate()
        defer { held.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await held.arrive() }.hook)
        let first = Task { try await f.join(s1, c1, as: player) }
        try #require(await held.waitForArrivals(1), "s1's keeper join never reached the facade")
        #expect(try await f.join(s2, c2, as: player), "s2 didn't join while s1 was held")

        held.open()
        #expect(try await first.value, "s1's join, arriving at the intake last, didn't take over")
        #expect(await f.keeper.entrySession(for: player)?.sessionID == s1)
        #expect(await f.keeper.playerCount() == 1)
        #expect(await f.keeper.currentState().leaves == 1, "s2's entry wasn't left once at the takeover")
    }
}
