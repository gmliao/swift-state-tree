// Tests/SwiftStateTreeTransportTests/TakeoverRetiresOldSessionTests.swift
//
// A takeover retires the old session where the keeper removes its entry (#1097 step 6): the
// kick's removal step calls the transport (`retireSessionInStep`), which ends the old session's
// membership and tickets and closes its connection there, whether or not the join that
// replaces it succeeds later. These cases go through the real routed join: a `LandRouter`, a
// `LandManager` and each land's own `TransportAdapter`.

import Foundation
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

private struct RetireJoinRefused: Error {}

@PlainData
struct RetireLoaded: ResolverOutput {}

/// Gates of `RetireLoadResolver`, one per held session ID (the routed lands share one land ID).
/// Process-wide and never removed, so a case gives its held session a fresh ID per run.
private enum RetireHeldLoads {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]

    static func gate(for sessionID: SessionID) -> TestGate {
        lock.withLock {
            if let gate = gates[sessionID.rawValue] { return gate }
            let gate = TestGate()
            gates[sessionID.rawValue] = gate
            return gate
        }
    }
}

/// OnJoin's resolver: fails for a session whose ID starts with "bad", and waits on the
/// session's gate for one whose ID starts with "held".
private struct RetireLoadResolver: ContextResolver {
    typealias Output = RetireLoaded

    static func resolve(ctx: ResolverContext) async throws -> RetireLoaded {
        if ctx.sessionID.rawValue.hasPrefix("bad") { throw RetireJoinRefused() }
        if ctx.sessionID.rawValue.hasPrefix("held") { await RetireHeldLoads.gate(for: ctx.sessionID).arrive() }
        return RetireLoaded()
    }
}

/// A connection that writes what the server sent it, and its closes, into one log shared by the
/// test's connections, so the order across two sockets can be read.
private actor RetireConnection: WebSocketConnection {
    let name: String
    let log: EventLog

    init(_ name: String, _ log: EventLog) {
        self.name = name
        self.log = log
    }

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data) else {
            log.append("\(name) frame")
            return
        }
        switch message.payload {
        case .joinResponse(let payload): log.append("\(name) join \(payload.success ? "ok" : "failed")")
        case .error(let payload): log.append("\(name) error \(payload.code)")
        default: log.append("\(name) frame")
        }
    }

    func close() async throws { log.append("\(name) close") }

    func close(with close: SessionClose) async throws { log.append("\(name) close \(close.code)") }
}

private let retireToken = AuthenticatedInfo(playerID: "p1")

private func retireJoin(_ requestID: String) -> Data {
    try! JSONEncoder().encode(TransportMessage.join(
        requestID: requestID, landType: "retire", landInstanceId: "one",
        playerID: "p1", deviceID: nil, metadata: StateUpdateFeature.joinMetadata
    ))
}

/// A router over tickless lands of the type "retire": OnJoin has a resolver, so a join can fail
/// after its kick.
private func retireRouter(manualTick: Bool = false) async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandManager<RouterTestState>) {
    let transport = WebSocketTransport()
    let registry = try LandTypeRegistry<RouterTestState>(
        landFactory: { _, _ in
            Land("retire", using: RouterTestState.self) {
                if manualTick {
                    Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
                }
                Rules {
                    OnJoin(resolvers: RetireLoadResolver.self) { state, _, ctx in
                        state.players[ctx.playerID] = ctx.sessionID.rawValue
                    }
                    OnLeave { state, ctx in
                        state.players.removeValue(forKey: ctx.playerID)
                    }
                }
            }
        },
        initialStateFactory: { _, _ in RouterTestState() }
    )
    let manager = LandManager<RouterTestState>(
        landFactory: { registry.getLandDefinition(landType: $0.landType, landID: $0) },
        initialStateFactory: { registry.initialStateFactory($0.landType, $0) },
        transport: transport
    )
    let router = LandRouter<RouterTestState>(landManager: manager, landTypeRegistry: registry, transport: transport, allowAutoCreateOnJoin: true)
    await transport.setDelegate(router)
    return (transport, router, manager)
}

@Suite("A takeover retires the old session at the kick (#1097 step 6)", .timeLimit(.minutes(1)))
struct TakeoverRetiresOldSessionTests {
    /// The order is forced, not observed: the new session's OnJoin resolver is held, so its join
    /// can't go on. At that hold the old session is already retired (the kick's step did it):
    /// its socket's close is logged, the player has no session, and the new socket has no reply.
    @Test("A takeover that succeeds: the old session is retired before the join goes on (closed once, no member, no reply yet), and the new one then joins")
    func successfulTakeover() async throws {
        let (transport, router, manager) = try await retireRouter()
        let log = EventLog()
        // A fresh ID per run: the resolver's gates are process-wide and keyed by session ID.
        let old = SessionID("s-old"), new = SessionID("held-new-\(UUID().uuidString)")
        let atLoad = RetireHeldLoads.gate(for: new)
        defer { atLoad.open() }
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        #expect(await log.waitFor("old join ok"))
        let landID = try #require(await router.getBoundLandID(for: old))
        let container = try #require(await manager.getLand(landID: landID))
        let adapter = container.transportAdapter

        let slot = try #require(await adapter.getPlayerSlot(for: PlayerID("p1")))
        await transport.handleConnection(sessionID: new, connection: RetireConnection("new", log), authInfo: retireToken)
        let join = Task { await transport.handleIncomingMessage(sessionID: new, data: retireJoin("join-new")) }
        try #require(await atLoad.waitForArrivals(1), "the takeover's OnJoin resolver never ran")
        // At the hold: retired, and the join hasn't gone on.
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty, "the old session is still a member while the takeover's join is held")
        #expect(await adapter.sessionTicketForTesting(old) == nil)
        #expect(await log.waitFor { $0.contains("old close \(SessionClose.Code.superseded)") }, "the old socket wasn't closed while the takeover's join is held: \(log.events)")
        #expect(!log.events.contains { $0.hasPrefix("new join") || $0.hasPrefix("new error") }, "\(log.events)")
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) == slot, "the slot was released while the takeover is in flight")

        atLoad.open()
        await join.value
        #expect(await log.waitFor("new join ok"))
        let events = log.events
        #expect(events.filter { $0.hasPrefix("old close") } == ["old close \(SessionClose.Code.superseded)"], "\(events)")
        #expect(!events.contains { $0.hasPrefix("new close") }, "\(events)")
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) == slot, "the player's slot changed across the takeover")
        #expect(await adapter.isJoined(sessionID: new))
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [new])
        #expect(await container.keeper.currentState().players == [PlayerID("p1"): new.rawValue])
    }

    /// The plan's "a takeover whose validate refuses": the join fails after its kick. Until the
    /// join handler's validate exists, the failure after the kick is OnJoin's resolver.
    @Test("A takeover that fails after its kick: the old socket is closed, its membership and tickets are gone, the new socket gets JOIN_DENIED, and the player has no session")
    func failedTakeover() async throws {
        let (transport, router, manager) = try await retireRouter()
        let log = EventLog()
        let old = SessionID("s-old"), bad = SessionID("bad-new")
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        #expect(await log.waitFor("old join ok"))
        let landID = try #require(await router.getBoundLandID(for: old))
        let container = try #require(await manager.getLand(landID: landID))
        let adapter = container.transportAdapter

        await transport.handleConnection(sessionID: bad, connection: RetireConnection("new", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: bad, data: retireJoin("join-new"))
        #expect(await log.waitFor { $0.contains { $0.hasPrefix("new error") || $0 == "new join failed" } }, "the failed join was never answered: \(log.events)")
        #expect(await log.waitFor { $0.contains { $0.hasPrefix("old close") } }, "the old socket was never closed")

        let events = log.events
        #expect(events.filter { $0.hasPrefix("old close") } == ["old close \(SessionClose.Code.superseded)"], "\(events)")
        #expect(events.contains("new error JOIN_DENIED"), "\(events)")
        #expect(!events.contains("new join ok"), "\(events)")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
        #expect(await adapter.sessionTicketForTesting(old) == nil, "the old session's ticket outlived its retirement")
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) == nil, "the player's slot outlived the failed takeover: no session is left to release it")
        #expect(await !adapter.isJoined(sessionID: bad))
        #expect(await container.keeper.playerCount() == 0)
        #expect(await container.keeper.currentState().players.isEmpty, "the old session's OnLeave didn't apply")
    }

    /// Reusing a session ID across connections isn't a supported reconnect, and the stock
    /// transport doesn't let a routed join reach it: a connection whose ID is still held is
    /// closed at connect. The adapter's own guard for a transport that does reuse an ID is
    /// `SupersedeCloseOrderTests.reusedSessionIDKeepsTheJoiningConnection`.
    @Test("A connection that reuses a held session ID is refused at connect: the first session keeps the player")
    func reusedSessionIDIsRefusedAtConnect() async throws {
        let (transport, router, manager) = try await retireRouter()
        let log = EventLog()
        let session = SessionID("s-same")
        await transport.handleConnection(sessionID: session, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: session, data: retireJoin("join-old"))
        #expect(await log.waitFor("old join ok"))
        let landID = try #require(await router.getBoundLandID(for: session))
        let container = try #require(await manager.getLand(landID: landID))

        let acceptance = await transport.handleConnection(sessionID: session, connection: RetireConnection("new", log), authInfo: retireToken)
        guard case .rejected(.sessionIDInUse) = acceptance else {
            Issue.record("the reused ID was \(acceptance)")
            return
        }
        let events = log.events
        #expect(events.contains("new close"), "\(events)")
        #expect(!events.contains { $0.hasPrefix("old close") }, "\(events)")
        #expect(await container.transportAdapter.membershipSessionIDs(for: PlayerID("p1")) == [session])
        #expect(await container.transportAdapter.isJoined(sessionID: session))
    }
}

extension TakeoverRetiresOldSessionTests {
    /// The keeper admits a session in the step of its join; the adapter's join then returns
    /// later, after an await. A takeover that retires the session in between leaves no admission
    /// record, and the returning join must not admit the session a second time: it was a member,
    /// and it was retired.
    @Test("A session retired while its own join is still returning isn't admitted again")
    func aRetiredSessionIsNotAdmittedAgainByItsReturningJoin() async throws {
        let definition = Land("retire-returning", using: RouterTestState.self) {
            Rules {
                OnJoin(resolvers: RetireLoadResolver.self) { _, _, _ in }
            }
        }
        let transport = WebSocketTransport()
        let keeper = LandKeeper(definition: definition, initialState: RouterTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "retire-returning")
        await keeper.setTransport(adapter)
        await keeper.awaitInitialization()
        let old = SessionID("first"), replacement = SessionID("held-replacement-\(UUID().uuidString)")
        let atRecord = TestGate(), atLoad = RetireHeldLoads.gate(for: replacement)
        defer { atRecord.open(); atLoad.open() }
        await keeper.installHolds(HoldRegistry.at(.turnRecord) { await atRecord.arrive() })
        let player = PlayerSession(playerID: "p", isVerified: true)
        await adapter.onConnect(sessionID: old, clientID: ClientID("c-first"))
        // The first join: admitted in its step, its return parked at the turn's record.
        let firstJoin = Task {
            try await adapter.performJoin(playerSession: player, clientID: ClientID("c-first"), sessionID: old, authInfo: nil)
        }
        try #require(await atRecord.waitForArrivals(1))
        try #require(await adapter.membershipSessionIDs(for: PlayerID("p")) == [old], "control: the first session was admitted in its step")
        // The takeover: its kick retires the first session; its own OnJoin resolver is held.
        let takeover = Task {
            try await keeper.join(session: player, clientID: ClientID("c-new"), sessionID: replacement, services: LandServices())
        }
        try #require(await atLoad.waitForArrivals(1))
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p")).isEmpty, "control: the kick retired the first session")
        atRecord.open()
        let first = await firstJoin.result
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p")).isEmpty, "the returning join admitted the retired session again: \(first)")
        #expect(await !adapter.isJoined(sessionID: old))
        // The first join ends with no result (the stale refusal), and its session was superseded once.
        if case .success(let result) = first { #expect(result == nil, "\(String(describing: result))") } else { Issue.record("the returning join threw: \(first)") }
        #expect(await adapter.supersededSessionCount == 1)
        atLoad.open()
        guard case .allow = try await takeover.value else {
            Issue.record("the kicking join didn't succeed")
            return
        }
        #expect(await keeper.playerCount() == 1)
        await keeper.forceShutdown()
    }
}

extension TakeoverRetiresOldSessionTests {
    /// A tick land with p1 joined as "s-old" through the router, and a takeover by `new` parked
    /// in the keeper's join behind the kick's leave, which needs a tick nobody stepped.
    private func parkedRoutedTakeover(by new: SessionID, _ log: EventLog) async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandContainer<RouterTestState>, Task<Void, Never>) {
        let (transport, router, manager) = try await retireRouter(manualTick: true)
        let old = SessionID("s-old")
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        let landID = try #require(await router.getBoundLandID(for: old))
        let container = try #require(await manager.getLand(landID: landID))
        await container.keeper.stepTickOnce()
        try #require(await log.waitFor("old join ok"))
        try #require(await container.transportAdapter.getPlayerSlot(for: PlayerID("p1")) != nil)
        await transport.handleConnection(sessionID: new, connection: RetireConnection("new", log), authInfo: retireToken)
        let join = Task { await transport.handleIncomingMessage(sessionID: new, data: retireJoin("join-new")) }
        try #require(await withinHangBound { await container.keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }, "the takeover never waited for the kick's leave")
        return (transport, router, container, join)
    }

    /// The same failure on a tick land: the takeover waits for the kick's leave, the tick
    /// applies it, and then OnJoin's resolver fails. The player has no session and no slot.
    @Test("A takeover on a tick land that fails after the kick's leave applied: JOIN_DENIED, the OnLeave applied, and the player's slot is released")
    func failedTakeoverOnATickLand() async throws {
        let log = EventLog()
        let (_, _, container, join) = try await parkedRoutedTakeover(by: SessionID("bad-new"), log)
        let adapter = container.transportAdapter
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) != nil, "the slot is kept while the takeover is in flight")
        try #require(await log.waitFor("old close \(SessionClose.Code.superseded)"), "\(log.events)")
        let oldFramesAtTheKick = log.events.filter { $0 == "old frame" }.count
        await container.keeper.stepTickOnce()
        await join.value
        #expect(await log.waitFor("new error JOIN_DENIED"), "\(log.events)")
        #expect(!log.events.contains("new join ok"), "\(log.events)")
        #expect(await container.keeper.playerCount() == 0)
        #expect(await container.keeper.currentState().players.isEmpty, "the old session's OnLeave didn't apply")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) == nil, "the player's slot outlived the failed takeover")
        // The old session: closed once, and no frame from the tick between its kick and the failure.
        await adapter.waitForOutboundIdleForTesting()
        let events = log.events
        #expect(events.filter { $0.hasPrefix("old close") } == ["old close \(SessionClose.Code.superseded)"], "\(events)")
        #expect(events.filter { $0 == "old frame" }.count == oldFramesAtTheKick, "the old session got a frame after its kick: \(events)")
        await container.keeper.forceShutdown()
    }

    /// The bound of a parked takeover on the routed path: it holds the land's membership queue
    /// until the kick's leave applies, at the next tick. Nothing ends it sooner: the joining
    /// connection's disconnect is taken by the router at once, and the keeper's join still waits
    /// for the tick. At that tick the join ends with no player, no session and no slot.
    @Test("A routed takeover whose connection drops while it waits for the leave's tick: the join ends at that tick, and the player has no session, entry or slot")
    func routedTakeoverDroppedWhileParked() async throws {
        let log = EventLog()
        let new = SessionID("s-new")
        let (transport, router, container, join) = try await parkedRoutedTakeover(by: new, log)
        let adapter = container.transportAdapter
        await transport.handleDisconnection(sessionID: new)
        #expect(await !router.isJoining(new), "the router still counts the dropped connection as joining")
        // The stated bound: the keeper's join is still parked until the tick.
        #expect(await container.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1)
        await container.keeper.stepTickOnce()
        await join.value
        #expect(await container.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        #expect(!log.events.contains("new join ok"), "\(log.events)")
        #expect(await container.keeper.playerCount() == 0, "the dropped connection's join left a player with no session")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
        #expect(await !adapter.isJoined(sessionID: new))
        #expect(await adapter.getPlayerSlot(for: PlayerID("p1")) == nil, "the player's slot outlived the abandoned takeover")
        await container.keeper.forceShutdown()
    }
}

// MARK: - A waiting join doesn't hold the membership queue (#1097, I1)

extension TakeoverRetiresOldSessionTests {
    private func queueJoin(_ requestID: String, playerID: String) -> Data {
        try! JSONEncoder().encode(TransportMessage.join(
            requestID: requestID, landType: "retire", landInstanceId: "one",
            playerID: playerID, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
    }

    /// The land's membership queue orders a join's start and its end; it isn't held while the
    /// keeper's join waits. Here the waiting join is a takeover parked behind the kick's leave,
    /// which needs a tick nobody steps. Another player's join and a joined player's disconnect
    /// both go through before that tick.
    @Test("While a routed takeover waits for the leave's tick, another player's join is admitted and a joined player's disconnect runs its leave")
    func aParkedTakeoverDoesNotHoldTheMembershipQueue() async throws {
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(manualTick: true)
        let third = SessionID("s-third"), old = SessionID("s-old"), new = SessionID("s-new"), other = SessionID("s-other")
        await transport.handleConnection(sessionID: third, connection: RetireConnection("third", log), authInfo: AuthenticatedInfo(playerID: "p3"))
        await transport.handleIncomingMessage(sessionID: third, data: queueJoin("join-third", playerID: "p3"))
        let landID = try #require(await router.getBoundLandID(for: third))
        let container = try #require(await manager.getLand(landID: landID))
        let keeper = container.keeper, adapter = container.transportAdapter
        await keeper.stepTickOnce()
        try #require(await log.waitFor("third join ok"))
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        await keeper.stepTickOnce()
        try #require(await log.waitFor("old join ok"))
        // The takeover of p1, parked: no tick is stepped from here until the end.
        await transport.handleConnection(sessionID: new, connection: RetireConnection("new", log), authInfo: retireToken)
        let takeover = Task { await transport.handleIncomingMessage(sessionID: new, data: retireJoin("join-new")) }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }, "the takeover never waited for the kick's leave")
        try #require(await keeper.playerCount() == 1, "control: only p3 has an entry while the takeover waits")

        // Another player's join: its handler returns once the session is admitted.
        await transport.handleConnection(sessionID: other, connection: RetireConnection("other", log), authInfo: AuthenticatedInfo(playerID: "p2"))
        let otherJoin = Task { await transport.handleIncomingMessage(sessionID: other, data: queueJoin("join-other", playerID: "p2")) }
        #expect(await withinHangBound { await otherJoin.value }, "p2's join waited behind the parked takeover")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p2")) == [other])
        #expect(await keeper.playerCount() == 2, "p2 has no entry in the keeper")

        // A joined player's disconnect: forwarded to the adapter, which runs the keeper's leave.
        await transport.handleDisconnection(sessionID: third)
        #expect(await withinHangBound { await router.waitForDisconnectForwardsForTesting() }, "p3's disconnect waited behind the parked takeover")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p3")).isEmpty)
        #expect(await keeper.playerCount() == 1, "p3's entry is still in the keeper")
        // The takeover is still waiting: nothing above stepped a tick.
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1)

        await keeper.stepTickOnce()
        await takeover.value
        await keeper.stepTickOnce()
        #expect(await log.waitFor("new join ok"), "\(log.events)")
        #expect(await log.waitFor("other join ok"), "\(log.events)")
        #expect(await keeper.playerCount() == 2)
        await keeper.forceShutdown()
    }
}
