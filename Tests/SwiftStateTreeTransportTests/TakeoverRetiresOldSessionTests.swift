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
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

private struct RetireJoinRefused: Error {}

@PlainData
struct RetireLoaded: ResolverOutput {}

/// Gates of `RetireLoadResolver`, one per held session ID (the routed lands share one land ID).
/// Process-wide and never removed, so a case gives its held session a fresh ID per run.
private enum RetireHeldLoads {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: TestGate] = [:]

    static func replaceGate(for sessionID: SessionID) -> TestGate {
        lock.withLock {
            let gate = TestGate()
            gates[sessionID.rawValue] = gate
            return gate
        }
    }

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
        case .error(let payload):
            log.append("\(name) error \(payload.code)")
            // The message too, on a line of its own: two answers can share a code.
            log.append("\(name) says \(payload.message)")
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

/// The land of `retireRouter`, by itself: a replay builds the same definition.
private func retireLand(manualTick: Bool = false, deny: Bool = false, cancelOnJoin: Bool = false, cancelCanJoin: Bool = false) -> LandDefinition<RouterTestState> {
    Land("retire", using: RouterTestState.self) {
        if manualTick {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        Rules {
            if deny {
                CanJoin(resolvers: RetireLoadResolver.self) { _, _, _, _ in .deny(reason: "refused") }
            }
            if cancelCanJoin {
                // CanJoin's resolver fails with a cancellation of its own (not for a session
                // whose ID starts with "pass").
                CanJoin(resolvers: CancelOnJoin.self) { _, session, _, _ in .allow }
            }
            if cancelOnJoin {
                // OnJoin's resolver waits on the session's gate, then fails with a
                // cancellation: a failure after the insert that reads like a cancel.
                OnJoin(resolvers: CancelOnJoin.self) { state, _, ctx in
                    state.players[ctx.playerID] = ctx.sessionID.rawValue
                }
            }
            if !cancelOnJoin {
                OnJoin(resolvers: RetireLoadResolver.self) { state, _, ctx in
                    state.players[ctx.playerID] = ctx.sessionID.rawValue
                }
            }
            OnLeave { state, ctx in
                state.players.removeValue(forKey: ctx.playerID)
            }
        }
    }
}

/// A router over tickless lands of the type "retire": OnJoin has a resolver, so a join can fail
/// after its kick.
private func retireRouter(manualTick: Bool = false, disableBudget: Bool = false, deny: Bool = false, cancelOnJoin: Bool = false, cancelCanJoin: Bool = false, recording: Bool = false) async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandManager<RouterTestState>) {
    let transport = WebSocketTransport()
    let registry = try LandTypeRegistry<RouterTestState>(
        landFactory: { _, _ in retireLand(manualTick: manualTick, deny: deny, cancelOnJoin: cancelOnJoin, cancelCanJoin: cancelCanJoin) },
        initialStateFactory: { _, _ in RouterTestState() }
    )
    let manager = LandManager<RouterTestState>(
        landFactory: { registry.getLandDefinition(landType: $0.landType, landID: $0) },
        initialStateFactory: { registry.initialStateFactory($0.landType, $0) },
        transport: transport,
        enableLiveStateHashRecording: recording
    )
    let router = LandRouter<RouterTestState>(
        landManager: manager, landTypeRegistry: registry, transport: transport,
        allowAutoCreateOnJoin: true, maxRefusedHandshakeFrames: 8
    )
    if disableBudget { await router.setJoinTimeoutForTesting(.zero) }
    await transport.setDelegate(router)
    return (transport, router, manager)
}

// Its tests hold resolvers behind gates and are about order; its budget tests use the router's
// join budget, not the resolver deadline, so both resolver deadlines are off (#1254).
@Suite("A takeover retires the old session at the kick (#1097 step 6)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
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

/// A routed join on the manual-tick retire land, answered: on the drive path its handler returns
/// and the test's tick applies OnJoin; on the join flow the join commits at that tick, so the tick
/// is stepped while the handler waits (#954 5c). The land is made first, as the router would make
/// it, so the keeper is known before the join.
private func routedJoinOnRetireTickLand(
    _ transport: WebSocketTransport, _ manager: LandManager<RouterTestState>, session: SessionID, data: Data
) async throws -> LandContainer<RouterTestState> {
    let container = try await manager.getOrCreateLand(
        landID: LandID(landType: "retire", instanceId: "one"), definition: retireLand(manualTick: true),
        initialState: RouterTestState(), metadata: [:]
    )
    let keeper = container.keeper
    if keeper.testPort.joinWaitsForTick {
        try await joinSteppingTicks(keeper) { await transport.handleIncomingMessage(sessionID: session, data: data) }
    } else {
        await transport.handleIncomingMessage(sessionID: session, data: data)
        await keeper.stepTickOnce()
    }
    return container
}

/// On the join flow a tick land's join commits at a tick (#954 5c): a stepper for the test to
/// step it, made before the join begins; nil on the drive path or a tickless land.
private func joinTickStepper<State: StateNodeProtocol>(_ keeper: LandKeeper<State>) async -> JoinTickStepper<State>? {
    keeper.testPort.joinWaitsForTick ? await JoinTickStepper(keeper) : nil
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
    private func parkedRoutedTakeover(
        by new: SessionID, _ log: EventLog, disableBudget: Bool = false,
        beforeTakeover: (@Sendable (LandRouter<RouterTestState>) async -> Void)? = nil
    ) async throws -> (WebSocketTransport, LandRouter<RouterTestState>, LandContainer<RouterTestState>, Task<Void, Never>) {
        let (transport, router, manager) = try await retireRouter(manualTick: true, disableBudget: disableBudget)
        let old = SessionID("s-old")
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        let container = try await routedJoinOnRetireTickLand(transport, manager, session: old, data: retireJoin("join-old"))
        try #require(await router.getBoundLandID(for: old) == LandID(landType: "retire", instanceId: "one"), "the router bound the join elsewhere")
        try #require(await log.waitFor("old join ok"))
        try #require(await container.transportAdapter.getPlayerSlot(for: PlayerID("p1")) != nil)
        await beforeTakeover?(router)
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
        let (_, _, container, join) = try await parkedRoutedTakeover(by: SessionID("bad-new"), log, disableBudget: true)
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

    /// A parked takeover on the routed path ends when its connection drops, without the tick
    /// (#1097, I1): the router's disconnect ends the attempt, which cancels the keeper's join
    /// where it waits. The kick's leave still applies at the next tick; the join is gone by then.
    @Test("A routed takeover whose connection drops while it waits for the leave's tick: the join ends before that tick, and the player has no session, entry or slot")
    func routedTakeoverDroppedWhileParked() async throws {
        let log = EventLog()
        let new = SessionID("s-new")
        let (transport, router, container, join) = try await parkedRoutedTakeover(by: new, log, disableBudget: true)
        let adapter = container.transportAdapter
        await transport.handleDisconnection(sessionID: new)
        #expect(await !router.isJoining(new), "the router still counts the dropped connection as joining")
        // No tick was stepped: the join's handler returns, and nothing waits for the leave.
        #expect(await withinHangBound { await join.value }, "the dropped connection's join waited for the tick")
        #expect(await container.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        await router.waitForDisconnectForwardsForTesting()
        await container.keeper.stepTickOnce()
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
    /// both go through before that tick. On the join flow (#954 5c) every join on a tick land
    /// commits at the next tick, so p2's join reaches the keeper before the tick, not behind the
    /// takeover, and commits at the first tick stepped: it waits for its own tick, no longer.
    @Test("While a routed takeover waits for the leave's tick, another player's join is admitted and a joined player's disconnect runs its leave")
    func aParkedTakeoverDoesNotHoldTheMembershipQueue() async throws {
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(manualTick: true, disableBudget: true)
        let third = SessionID("s-third"), old = SessionID("s-old"), new = SessionID("s-new"), other = SessionID("s-other")
        await transport.handleConnection(sessionID: third, connection: RetireConnection("third", log), authInfo: AuthenticatedInfo(playerID: "p3"))
        let container = try await routedJoinOnRetireTickLand(transport, manager, session: third, data: queueJoin("join-third", playerID: "p3"))
        let keeper = container.keeper, adapter = container.transportAdapter
        try #require(await log.waitFor("third join ok"))
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        _ = try await routedJoinOnRetireTickLand(transport, manager, session: old, data: retireJoin("join-old"))
        try #require(await log.waitFor("old join ok"))
        // The takeover of p1, parked: no tick is stepped from here until the end.
        await transport.handleConnection(sessionID: new, connection: RetireConnection("new", log), authInfo: retireToken)
        let takeover = Task { await transport.handleIncomingMessage(sessionID: new, data: retireJoin("join-new")) }
        try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }, "the takeover never waited for the kick's leave")
        try #require(await keeper.playerCount() == 1, "control: only p3 has an entry while the takeover waits")

        // Another player's join: its handler returns once the session is admitted.
        await transport.handleConnection(sessionID: other, connection: RetireConnection("other", log), authInfo: AuthenticatedInfo(playerID: "p2"))
        let arrived = await keeper.testPort.standing().joinsArrived
        let otherJoin = Task { await transport.handleIncomingMessage(sessionID: other, data: queueJoin("join-other", playerID: "p2")) }
        let joinWaitsForTick = keeper.testPort.joinWaitsForTick
        if joinWaitsForTick {
            // The adapter's lane let p2's join through to the keeper while the takeover waits;
            // the keeper holds it for the land's next tick, as any join.
            #expect(await keeper.testPort.settle(joinsBegun: arrived + 1, within: testHangBound) == .settled, "p2's join didn't reach the keeper while the takeover waits")
            #expect(await keeper.testPort.standing().joinsArrived == arrived + 1, "p2's join waited behind the parked takeover")
        } else {
            #expect(await withinHangBound { await otherJoin.value }, "p2's join waited behind the parked takeover")
            #expect(await adapter.membershipSessionIDs(for: PlayerID("p2")) == [other])
            #expect(await keeper.playerCount() == 2, "p2 has no entry in the keeper")
        }

        // A joined player's disconnect: forwarded to the adapter, which runs the keeper's leave.
        await transport.handleDisconnection(sessionID: third)
        #expect(await withinHangBound { await router.waitForDisconnectForwardsForTesting() }, "p3's disconnect waited behind the parked takeover")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p3")).isEmpty)
        #expect(await keeper.playerCount() == (joinWaitsForTick ? 0 : 1), "p3's entry is still in the keeper")
        // The takeover is still waiting: nothing above stepped a tick.
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1)

        await keeper.stepTickOnce()
        if joinWaitsForTick {
            // The first tick commits p2's join; its handler returns once the session is admitted.
            #expect(await withinHangBound { await otherJoin.value }, "p2's join didn't commit at the first tick")
            #expect(await adapter.membershipSessionIDs(for: PlayerID("p2")) == [other])
            // The test's contract, kept explicit (Review on :443): p2 commits at a tick before the
            // takeover's commit, while the takeover is still parked. A regression that orders p2
            // behind the takeover fails here, not one tick later.
            #expect(await keeper.entrySession(for: PlayerID("p1")) == nil, "the takeover committed at p2's tick")
            #expect(!log.events.contains("new join ok"), "the takeover was answered before p2's commit: \(log.events)")
            // That tick applied the kick's leave; the takeover commits at the next one.
            await keeper.stepTickOnce()
        }
        await takeover.value
        await keeper.stepTickOnce()
        #expect(await log.waitFor("new join ok"), "\(log.events)")
        #expect(await log.waitFor("other join ok"), "\(log.events)")
        #expect(await keeper.playerCount() == 2)
        await keeper.forceShutdown()
    }
}
extension TakeoverRetiresOldSessionTests {
    private func direct(recording: Bool = false, tick: Bool = false) async -> (LandKeeper<RouterTestState>, TransportAdapter, WebSocketTransport) {
        let definition = Land("direct", using: RouterTestState.self) {
            if tick { Lifetime { Tick(every: .seconds(3600)) { _, _ in } } }
            Rules {
                OnJoin(resolvers: RetireLoadResolver.self) { state, _, _ in state.count += 1 }
                OnLeave { state, _ in state.count *= 10 }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: RouterTestState(),
                                enableLiveStateHashRecording: recording, autoStartLoops: false)
        let transport = WebSocketTransport()
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "direct")
        await keeper.setTransport(adapter)
        await keeper.awaitInitialization()
        return (keeper, adapter, transport)
    }

    @Test("A drain answers a join parked on a takeover's leave: JOIN_DENIED, and nothing of the attempt is left")
    func drainParked() async throws {
        let log = EventLog(), id = SessionID("drain")
        let (_, _, land, join) = try await parkedRoutedTakeover(by: id, log, disableBudget: true)
        let keeper = land.keeper, adapter = land.transportAdapter, player = PlayerID("p1")
        try #require(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        await keeper.forceShutdown()
        await join.value
        // The error goes out through the session's writer: the handler's return doesn't mean
        // the connection has it yet.
        #expect(await log.waitFor("new error JOIN_DENIED"), "\(log.events)")
        #expect(log.events.filter { $0.hasPrefix("new error") } == ["new error JOIN_DENIED"], "\(log.events)")
        #expect(await keeper.leaveEndWaiterCountForTesting(player) == 0)
        #expect(await keeper.playerCount() == 0)
        #expect(await adapter.teardownTicketEnds == 1)
        #expect(await adapter.sessionTicketForTesting(id) == nil)
        #expect(await adapter.getPlayerSlot(for: player) == nil)
        #expect(await !adapter.joinBookkeepingForTesting(id).expectedAdmission)
    }

    @Test("A teardown between the keeper's admission and the join's end: the join is answered the land's closing, and nothing is registered")
    func teardownStateTwo() async throws {
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("teardown"), client = ClientID("c"), player = PlayerID("p")
        let returned = TestGate()
        defer { returned.open() }
        await adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await returned.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await returned.waitForArrivals(1))
        try #require(await adapter.admittedNotRegisteredForTesting(id))
        await adapter.endSessionTicketsForTeardown()
        try #require(await adapter.sessionTicketForTesting(id) == nil)
        returned.open()
        // The admission's ticket ended before the join's end registered it: the end answers
        // what ended it, the flip waiter's failure, and returns no JoinResult.
        switch await join.result {
        case .success(let outcome): Issue.record("the join's end answered \(String(describing: outcome)) for an admission a teardown ended")
        case .failure(let error): #expect(error as? JoinFlipError == .landClosed, "\(error)")
        }
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
        #expect(await !adapter.isInTurnJoinRegisteredForTesting(id), "the transportRegistered bit must describe a real registration")
        #expect(await !adapter.joinEndStateForTesting(id).waiter, "the end item read the waiter's failure and left the waiter behind")
        await keeper.forceShutdown()
    }

    @Test("A join that disconnects after its insert on a tick land: its OnJoin and its OnLeave can apply in one tick", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: OnJoin's resolvers run after the insert only there; on the join flow they run before the commit, and a disconnect then voids the join (KeeperJoinFlowTests' 'A join cancelled while its resolvers run')"))
    func stateOneSameTick() async throws {
        let (keeper, adapter, _) = await direct(tick: true)
        let id = SessionID("held-same-tick-\(UUID())"), client = ClientID("c")
        let load = RetireHeldLoads.gate(for: id)
        defer { load.open() }
        await adapter.onConnect(sessionID: id, clientID: client)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await load.waitForArrivals(1))
        // The disconnect's item runs first, while the resolver is still held: the join's end
        // item then finds a record that has left.
        await adapter.onDisconnect(sessionID: id, clientID: client)
        load.open()
        #expect(try await join.value == nil)
        #expect(await keeper.currentState().count == 0)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().count == 10)
        await keeper.forceShutdown()
    }

    /// State 1 (#1097, I1): the join inserted its entry, its OnJoin resolver is still running,
    /// and the session disconnects. The disconnect no longer waits behind the join. The keeper
    /// doesn't admit the session (its record had left), the join goes on to its OnJoin, and
    /// the join's end leaves the entry by its generation. The lifecycle is kept; nothing is
    /// planned for, sent to or recorded for the joiner (before the split the admitted path
    /// recorded a seed and a clear for it).
    @Test("A disconnect after the insert and before the admission: one OnJoin, then one OnLeave, nothing admitted, and no sync record for the joiner", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: on the join flow there is no entry during OnJoin's resolvers; a disconnect there voids the join, nothing inserted (KeeperJoinFlowTests' 'A join cancelled while its resolvers run')"), arguments: [false, true])
    func disconnectAfterTheInsertBeforeTheAdmission(tick: Bool) async throws {
        let (keeper, adapter, _) = await direct(recording: true, tick: tick)
        let id = SessionID("held-state-one-\(UUID())"), client = ClientID("c"), player = PlayerID("p")
        let load = RetireHeldLoads.gate(for: id), outcome = TestGate()
        defer { load.open(); outcome.open() }
        await adapter.onConnect(sessionID: id, clientID: client)
        await adapter.installHolds(HoldRegistry.at(.keeperJoinOutcome) { await outcome.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id,
                                        authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await load.waitForArrivals(1))
        let entry = try #require(await keeper.entrySession(for: player), "the join hasn't inserted its entry")
        let disconnect = Task { await adapter.onDisconnect(sessionID: id, clientID: client) }
        #expect(await withinHangBound { await disconnect.value }, "the disconnect waited behind the join")
        #expect(await keeper.entrySession(for: player)?.generation == entry.generation, "the disconnect removed the entry before its OnJoin")
        load.open()
        // Held between the keeper's outcome and the end item: the admission was answered
        // `.notAdmitted`, so nothing was issued for the session. A tick land's join is done at
        // its append, and the tick then applies OnJoin; a tickless one waited for its turn.
        try #require(await outcome.waitForArrivals(1))
        if tick { await keeper.stepTickOnce() }
        #expect(await adapter.sessionTicketForTesting(id) == nil)
        #expect(await adapter.getPlayerSlot(for: player) == nil)
        #expect(await !adapter.joinEndStateForTesting(id).waiter)
        #expect(await !adapter.isJoining(id))
        #expect(await keeper.currentState().count == 1, "OnJoin ran once")
        outcome.open()
        #expect(try await join.value == nil)
        if tick { await keeper.stepTickOnce() }
        // OnJoin adds one, OnLeave multiplies by ten.
        #expect(await keeper.currentState().count == 10, "OnLeave ran once, after OnJoin")
        #expect(await keeper.entrySession(for: player) == nil)
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await adapter.getPlayerSlot(for: player) == nil)
        #expect(await !adapter.joinBookkeepingForTesting(id).expectedAdmission, "the attempt's record outlived its end")
        await keeper.waitForRecorderSubmissionsForTesting()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let markers = ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames()).compactMap { entry -> String? in
            if case .marker(let marker) = entry { return String(describing: marker.kind) }
            return nil
        }
        #expect(markers.isEmpty, "a seed or a clear was recorded for a joiner that was never admitted: \(markers)")
        await keeper.forceShutdown()
    }

    @Test("A second admitJoin for a session whose join is in flight is refused, and the first is admitted")
    func directVersusRouted() async throws {
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        let log = EventLog()
        let id = SessionID("held-direct-\(UUID())")
        let gate = RetireHeldLoads.gate(for: id), queued = TestGate()
        queued.open()
        defer { gate.open() }
        await transport.handleConnection(sessionID: id, connection: RetireConnection("new", log), authInfo: retireToken)
        let routed = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("routed")) }
        try #require(await gate.waitForArrivals(1))
        let landID = try #require(await router.getBoundLandID(for: id))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter
        await adapter.installHolds(HoldRegistry.at(.membershipQueued) { await queued.arrive() })
        let direct = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "direct"), clientID: ClientID("direct"),
                                        sessionID: id, authInfo: nil)
        }
        try #require(await queued.waitForArrivals(1))
        #expect(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        gate.open()
        await routed.value
        let second = try await direct.value
        #expect(second == nil, "a second admitJoin for a session whose join is in flight was let through")
        // The first join is the one admitted: the session is a member of its player, and the
        // refused join inserted nothing.
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [id])
        #expect(await land.keeper.entrySession(for: PlayerID("p1"))?.sessionID == id)
        #expect(await land.keeper.entrySession(for: PlayerID("direct")) == nil)
        await land.keeper.forceShutdown()
    }

    @Test("A land failure's close set doesn't include a routed attempt before its admission")
    func failureCloseSet() async throws {
        let log = EventLog(), id = SessionID("failure-set")
        let (transport, _, land, join) = try await parkedRoutedTakeover(by: id, log, disableBudget: true)
        let adapter = land.transportAdapter
        try #require(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        try #require(await adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
        #expect(await !adapter.isConnected(sessionID: id))
        await adapter.closeSessionsForLandFailure(LandFailure(kind: .syncPlan, detail: "test", position: .init(tickId: 0, stage: .syncPhase)))
        #expect(await !adapter.joinEndStateForTesting(id).ended)
        #expect(!log.events.contains { $0.hasPrefix("new close") })
        await transport.handleDisconnection(sessionID: id)
        await land.keeper.forceShutdown()
        await join.value
    }

    @Test("A land failure's close set includes a join after its insert only when the session is connected", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: on the join flow there is no entry during OnJoin's resolvers; a land failure there refuses the join (KeeperJoinFlowTests' 'A drain while a join's resolvers run')"), arguments: [false, true])
    func failureCloseSetStateOne(connected: Bool) async throws {
        let (keeper, adapter, _) = await direct()
        let id = SessionID("held-failure-\(UUID())"), client = ClientID("c"), player = PlayerID("p")
        let load = RetireHeldLoads.gate(for: id)
        defer { load.open() }
        if connected { await adapter.onConnect(sessionID: id, clientID: client) }
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, joinAttempt: 1)
        }
        try #require(await load.waitForArrivals(1))
        try #require(await keeper.entrySession(for: player) != nil)
        try #require(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        try #require(await adapter.membershipSessionIDs(for: player).isEmpty)
        await adapter.closeSessionsForLandFailure(LandFailure(kind: .syncPlan, detail: "test", position: .init(tickId: 0, stage: .syncPhase)))
        #expect(await adapter.joinEndStateForTesting(id).ended == connected)
        load.open()
        let result = try await join.value
        if connected {
            // The close marked the attempt: the keeper's step didn't admit it, and the join's
            // end left the entry it had inserted, by its generation.
            #expect(result == nil, "a join whose session was closed before its admission was admitted")
            #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
            #expect(await adapter.sessionTicketForTesting(id) == nil)
            #expect(await keeper.entrySession(for: player) == nil, "the closed attempt's entry stayed in the keeper")
            // OnJoin adds one, OnLeave multiplies by ten.
            #expect(await keeper.currentState().count == 10, "OnJoin once, then OnLeave once")
        } else {
            // Not in the close set: the join goes on and is admitted, as before.
            #expect(result != nil)
            #expect(await adapter.membershipSessionIDs(for: player) == [id])
            #expect(await keeper.entrySession(for: player) != nil)
        }
        #expect(await !adapter.joinBookkeepingForTesting(id).expectedAdmission, "the attempt's record outlived its end")
        await keeper.forceShutdown()
    }

    /// Staged at both holds: `.keeperJoinOutcome` is the window a close really lands in (between
    /// the keeper's admitting step and the end item, an await in production);
    /// `.keeperJoinReturned` is inside the end item, where production passes straight through.
    @Test("A final-frame close between the keeper's admission and the join's registration: the session isn't registered",
          arguments: [TransportAdapterHoldPoint.keeperJoinOutcome, .keeperJoinReturned])
    func finalFrameClose(at point: TransportAdapterHoldPoint) async throws {
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("final-frame-\(point)"), player = PlayerID("p"), returned = TestGate()
        defer { returned.open() }
        await adapter.installHolds(HoldRegistry.at(point) { await returned.arrive() })
        // The router's mark for the attempt, as the router passes it.
        let attemptEnd = JoinAttemptEnd()
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, connectionGeneration: nil,
                                        joinResponse: { _, _ in Data() }, joinAttempt: 1, joinDeadline: nil, attemptEnd: attemptEnd)
        }
        try #require(await returned.waitForArrivals(1))
        // A host's own caller of `awaitJoined`, started before the close.
        let flip = Task { try await adapter.awaitJoined(sessionID: id) }
        await adapter.sendFinalFrameAndClose(Data(), kind: .text, to: id)
        try #require(await adapter.joinEndStateForTesting(id).ended)
        returned.open()
        let outcome = try await join.value
        #expect(outcome == nil)
        // The close held no failure: the undo resolves the flip's waiter as the disconnect
        // would (counted), and whoever awaits it returns. The end item's read of the waiter
        // doesn't drop it unresolved.
        #expect(await adapter.inTurnJoinFailures[.disconnected] == 1, "the closed admission's flip waiter wasn't resolved")
        #expect(await withinHangBound { _ = await flip.result }, "a caller of awaitJoined never returned")
        #expect(await !adapter.joinEndStateForTesting(id).waiter)
        // The close was the join's answer: the router reads this mark and sends nothing more.
        #expect(attemptEnd.isAnsweredByClose, "a join ended by its session's close wasn't marked as answered by it")
        #expect(await adapter.joinEndStateForTesting(id).ended)
        #expect(await !transport.playerSessionsForTesting(player).contains(id))
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await keeper.entrySession(for: player) == nil, "the closed admission's entry stayed in the keeper")
        await keeper.forceShutdown()
    }

    @Test("The budget ends a parked takeover, the timer returning first: one timeout answer and the close, counted, without a tick")
    func budgetTimerFirst() async throws {
        let log = EventLog(), id = SessionID("timer-first")
        // The takeover's attempt gets a budget that ends at once; its timer is held before its
        // check until the takeover is parked, and again where it returns.
        let expiry = TestGate(), returned = TestGate(), outcome = TestGate(), metrics = JoinTimeoutMetrics()
        defer { expiry.open(); returned.open(); outcome.open() }
        let (transport, _, land, join) = try await parkedRoutedTakeover(by: id, log, disableBudget: true) { router in
            await router.setJoinTimeoutMetricsForTesting(metrics)
            await router.setJoinTimeoutForTesting(.milliseconds(1))
            let holds = HoldRegistry<LandRouterHoldPoint>()
                .on(.joinBudgetExpired, arrival: 1) { await expiry.arrive() }
                .on(.joinBudgetLeftToHandler, arrival: 1) { await returned.arrive() }
            await router.installHolds(holds.hook)
        }
        // The cancelled join's outcome is held before its end item until the timer is back in
        // the router: otherwise the handler could record its answer first, and the timer would
        // answer it instead of leaving it.
        await land.transportAdapter.installHolds(HoldRegistry.at(.keeperJoinOutcome) { await outcome.arrive() })
        try #require(await expiry.waitForArrivals(1))
        expiry.open()
        try #require(await returned.waitForArrivals(1), "the budget's timer didn't leave the answer to the handler")
        returned.open()
        outcome.open()
        // The timer has returned: it cancelled the join in the keeper, and the join's handler
        // answers the timeout once the voided join's end item has run. No tick is stepped.
        #expect(await withinHangBound { await join.value }, "the cancelled join waited for the tick")
        #expect(await log.waitFor("new close"), "\(log.events)")
        await land.transportAdapter.waitForOutboundIdleForTesting()
        #expect(log.events.filter { $0.hasPrefix("new error") || $0.hasPrefix("new close") } == ["new error JOIN_DENIED", "new close"], "\(log.events)")
        #expect(metrics.snapshot[.admission] == 1)
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        await transport.handleDisconnection(sessionID: id)
        await land.keeper.forceShutdown()
        await join.value
    }

    @Test("The budget ends while CanJoin's resolver runs: the join is answered the timeout once its resolver ends, whether the handler or the timer comes first", arguments: [false, true])
    func budgetDenial(handlerFirst: Bool) async throws {
        let log = EventLog(), id = SessionID("held-budget-\(UUID())")
        let (transport, router, manager) = try await retireRouter(disableBudget: true, deny: true)
        let load = RetireHeldLoads.gate(for: id), afterAnswer = TestGate(), expiry = TestGate(), returned = TestGate()
        defer { load.open(); afterAnswer.open(); expiry.open(); returned.open() }
        let metrics = JoinTimeoutMetrics()
        await router.setJoinTimeoutMetricsForTesting(metrics)
        // The attempt's budget ends at once; its timer is held before its check until CanJoin's
        // resolver is held, then after the adapter's answer (handler first) or where it
        // returns (timer first).
        await router.setJoinTimeoutForTesting(.milliseconds(1))
        var holds = HoldRegistry<LandRouterHoldPoint>().on(.joinBudgetExpired, arrival: 1) { await expiry.arrive() }
        holds = handlerFirst
            ? holds.on(.joinBudgetAdmissionAnswered, arrival: 1) { await afterAnswer.arrive() }
            : holds.on(.joinBudgetLeftToHandler, arrival: 1) { await returned.arrive() }
        await router.installHolds(holds.hook)
        await transport.handleConnection(sessionID: id, connection: RetireConnection("new", log), authInfo: retireToken)
        let join = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("budget-denial")) }
        try #require(await load.waitForArrivals(1))
        let landID = try #require(await router.getBoundLandID(for: id))
        let land = try #require(await manager.getLand(landID: landID))
        try #require(await expiry.waitForArrivals(1))
        expiry.open()
        if handlerFirst { try #require(await afterAnswer.waitForArrivals(1)) }
        else {
            try #require(await returned.waitForArrivals(1))
            returned.open()
        }
        load.open()
        await join.value
        if handlerFirst {
            #expect(log.events.filter { $0.hasPrefix("new error") }.isEmpty)
            afterAnswer.open()
        }
        // The budget's cancel reached the join while CanJoin's resolver was still running: the
        // join ends when the resolver does, answers the cancel, and the client gets the
        // timeout, once, in both orders. (Before the split this join was left to finish and
        // the client got the denial.)
        #expect(await log.waitFor("new close"), "\(log.events)")
        #expect(log.events.filter { $0.hasPrefix("new error") || $0.hasPrefix("new close") } == ["new error JOIN_DENIED", "new close"], "\(log.events)")
        #expect(metrics.snapshot[.admission] == 1)
        await land.keeper.forceShutdown()
    }

    /// The budget's cancel loses to the insert: the join's entry is in the keeper and its OnJoin
    /// resolver is running when the budget ends. The timer cancels the join and returns; the
    /// resolver then fails with a cancellation. That failure is the join's own, not the
    /// budget's: the keeper marked the insert, so the handler doesn't answer the timeout.
    @Test("The budget ends after the join's insert, and OnJoin's resolver then fails with a cancellation: the join's own failure is answered, not the timeout", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: on the join flow the budget's end during OnJoin's resolvers voids the join before its insert (KeeperJoinFlowTests' 'A join cancelled while its resolvers run')"))
    func theBudgetsCancelAfterTheInsertIsNotATimeout() async throws {
        let log = EventLog(), id = SessionID("after-insert-\(UUID())")
        let (transport, router, manager) = try await retireRouter(disableBudget: true, cancelOnJoin: true)
        let load = RetireHeldLoads.gate(for: id), expiry = TestGate(), returned = TestGate()
        defer { load.open(); expiry.open(); returned.open() }
        let metrics = JoinTimeoutMetrics()
        await router.setJoinTimeoutMetricsForTesting(metrics)
        await router.setJoinTimeoutForTesting(.milliseconds(1))
        let holds = HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await expiry.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await returned.arrive() }
        await router.installHolds(holds.hook)
        await transport.handleConnection(sessionID: id, connection: RetireConnection("new", log), authInfo: retireToken)
        let join = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("after-insert")) }
        try #require(await load.waitForArrivals(1))
        let landID = try #require(await router.getBoundLandID(for: id))
        let land = try #require(await manager.getLand(landID: landID))
        try #require(await land.keeper.entrySession(for: PlayerID("p1")) != nil, "the join hasn't inserted its entry")
        // The budget ends now: the timer cancels the join in the keeper and returns.
        try #require(await expiry.waitForArrivals(1))
        expiry.open()
        try #require(await returned.waitForArrivals(1), "the budget's timer didn't leave the answer to the handler")
        returned.open()
        load.open()
        await join.value
        #expect(await log.waitFor("new error JOIN_DENIED"), "\(log.events)")
        await land.transportAdapter.waitForOutboundIdleForTesting()
        #expect(log.events.filter { $0.hasPrefix("new error") || $0.hasPrefix("new close") } == ["new error JOIN_DENIED"], "answered as the timeout, with its close: \(log.events)")
        #expect(metrics.snapshot[.admission] == 0, "a failure after the insert was counted as a timeout")
        #expect(await land.keeper.entrySession(for: PlayerID("p1")) == nil)
        await land.keeper.forceShutdown()
    }

    @Test("A resolver's cancellation after the insert isn't a voided join: the classifier reads the inserted mark, in both of the cancel's forms", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: on the join flow a resolver's cancellation comes before the insert, a voided join (KeeperJoinFlowTests' 'A join cancelled while its resolvers run')"))
    func postInsertCancellation() async throws {
        let definition = Land("cancel-origin", using: RouterTestState.self) {
            Rules { OnJoin(resolvers: CancelOnJoin.self) { _, _, _ in } }
        }
        let keeper = LandKeeper(definition: definition, initialState: RouterTestState(), autoStartLoops: false)
        await keeper.awaitInitialization()
        let id = SessionID("cancel-\(UUID())"), player = PlayerID("p")
        let load = RetireHeldLoads.gate(for: id)
        defer { load.open() }
        let task = Task {
            try await keeper.joinReportingAdmission(session: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                                    sessionID: id, services: LandServices(), admitThroughTransport: false)
        }
        try #require(await load.waitForArrivals(1))
        try #require(await keeper.entrySession(for: player) != nil)
        load.open()
        let result = await task.result
        if case .failure(let error) = result {
            // The failure a resolver gives after the insert is a wrapped cancellation: the
            // cancellation test alone accepts it, so it can't stand in for the pre-insert cut.
            #expect(!(error is CancellationError))
            #expect(ResolverExecutionError.isCancellation(error))
            // With the attempt's `inserted` mark the router's classifier doesn't call it voided.
            #expect(!LandRouter<RouterTestState>.cancelVoidedBeforeInsert(error, inserted: true))
            #expect(LandRouter<RouterTestState>.cancelVoidedBeforeInsert(error, inserted: false), "control: without the mark the same error reads as voided")
            #expect(await keeper.entrySession(for: player) == nil, "the rollback was generation-fenced")
        } else {
            Issue.record("the resolver did not throw")
        }
        // The bare form, which a resolver can't produce on a live land, at the classifier.
        #expect(!LandRouter<RouterTestState>.cancelVoidedBeforeInsert(CancellationError(), inserted: true))
        #expect(LandRouter<RouterTestState>.cancelVoidedBeforeInsert(CancellationError(), inserted: false))
        // No attempt end to read the mark from: never voided. And only a cancellation is.
        #expect(!LandRouter<RouterTestState>.cancelVoidedBeforeInsert(CancellationError(), inserted: nil))
        #expect(!LandRouter<RouterTestState>.cancelVoidedBeforeInsert(JoinError.landShuttingDown, inserted: false))
        await keeper.forceShutdown()
    }

    @Test("The outbound ceiling's close between the join's end check and its registration, with no disconnect behind it: the admission is undone")
    func writerCeilingClose() async throws {
        let writer = TestGate(), returned = TestGate()
        defer { writer.open(); returned.open() }
        let transport = HeldWriter(gate: writer)
        let definition = Land("ceiling", using: RouterTestState.self) { Rules { OnJoin { _, _ in } } }
        let keeper = LandKeeper(definition: definition, initialState: RouterTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "ceiling",
            transportEnvConfig: TransportEnvConfig(enableDirtyTracking: true, useSnapshotForSync: true, syncStrategy: .delta,
                                                   profilingConfig: nil, outboundWriterMaxBytes: 1))
        await keeper.setTransport(adapter)
        await keeper.awaitInitialization()
        let id = SessionID("ceiling")
        await adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await returned.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await returned.waitForArrivals(1))
        await adapter.enqueueOutbound(Data([1]), to: SessionID("block-writer"))
        try #require(await writer.waitForArrivals(1))
        await adapter.enqueueOutbound(Data([2]), to: id)
        try #require(await adapter.outboundCeilingDisconnectCount() == 1)
        try #require(await adapter.joinEndStateForTesting(id).ended)
        returned.open()
        let outcome = try await join.value
        #expect(outcome == nil)
        #expect(await adapter.joinEndStateForTesting(id).ended)
        writer.open()
        await adapter.waitForOutboundIdleForTesting()
        await keeper.forceShutdown()
    }

    @Test("A teardown before the join's end check: nothing is registered")
    func teardownBeforeEndCheck() async throws {
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("before-end"), player = PlayerID("p"), atRecord = TestGate()
        defer { atRecord.open() }
        await transport.handleConnection(sessionID: id, connection: RetireConnection("joiner", EventLog()))
        await keeper.installHolds(HoldRegistry.at(.turnRecord) { await atRecord.arrive() })
        let join = Task {
            // No JoinResponse builder: the tickless keeper awaits its actual OnJoin record
            // before the adapter can reach the end check.
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, joinAttempt: 1)
        }
        try #require(await atRecord.waitForArrivals(1))
        try #require(await adapter.isJoining(id))
        try #require(await adapter.sessionTicketForTesting(id) != nil)
        try #require(await transport.playerSessionsForTesting(player).isEmpty)
        await adapter.endSessionTicketsForTeardown()
        #expect(await adapter.isJoining(id))
        #expect(await adapter.sessionTicketForTesting(id) == nil)
        atRecord.open()
        let outcome = try await join.value
        #expect(await transport.playerSessionsForTesting(player).isEmpty)
        #expect(outcome == nil, "passing the end check did not mean registration succeeded")
        await keeper.forceShutdown()
    }


    @Test("A close outside the membership queue after the keeper's admission: the join's end undoes the admission and leaves its entry", arguments: ["failure", "final-ended"])
    func stateTwoClose(site: String) async throws {
        let (keeper, adapter, _) = await direct(recording: true, tick: true)
        let id = SessionID("" + site), player = PlayerID("p"), client = ClientID("c"), gate = TestGate()
        defer { gate.open() }
        if site == "final-ended" {
            // Leave an old tombstone under an ID with no registered generation.
            await adapter.onDisconnect(sessionID: id, clientID: client)
        }
        await adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await gate.arrive() })
        let stepper = await joinTickStepper(keeper)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: 42,
                                        joinResponse: { _, _ in Data() }, joinAttempt: site == "final-ended" ? nil : 1)
        }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step(untilAnswered: 1, begun: 1)
        try #require(await gate.waitForArrivals(1))
        try #require(await adapter.admittedNotRegisteredForTesting(id))
        switch site {
        case "failure":
            // Exercise the adapter fallback, not the real keeper drain.
            await adapter.closeSessionsForLandFailure(
                LandFailure(kind: .syncPlan, detail: "review", position: .init(tickId: 0, stage: .syncPhase)))
        default:
            await adapter.sendFinalFrameAndClose(Data(), kind: .text, to: id, generation: 42)
        }
        #expect(await adapter.joinEndStateForTesting(id).ended)
        gate.open()
        let outcome = try await join.value
        #expect(outcome == nil)
        #expect(await keeper.entrySession(for: player) == nil)
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await adapter.getPlayerSlot(for: player) == nil)
        #expect(await adapter.sessionTicketForTesting(id) == nil)
        #expect(await !adapter.joinEndStateForTesting(id).waiter)
        // The player's tail ran: it records the player's clear, as the disconnect's item does
        // for a player's last session. (No seed precedes it here: the join was closed before
        // its first sync.) The slot alone doesn't show the tail: the end item's exit releases
        // the slot whatever the arm did.
        await keeper.stepTickOnce()
        await keeper.waitForRecorderSubmissionsForTesting()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        let markers = ReevaluationSyncStreamEntry.stream(of: await recorder.getAllFrames()).compactMap { entry -> String? in
            if case .marker(let marker) = entry { return String(describing: marker.kind) }
            return nil
        }
        #expect(markers == ["clear"], "the undone admission's sync record: \(markers)")
        await keeper.forceShutdown()
    }

    @Test("An older connection's final-frame close doesn't end a later connection's join before its registration")
    func staleFinalFrameBeforeRegistration() async throws {
        let (keeper, adapter, transport) = await direct(tick: true)
        let id = SessionID("stale-final"), client = ClientID("c"), returned = TestGate()
        defer { returned.open() }
        await transport.handleConnection(sessionID: id, connection: RetireConnection("current", EventLog()))
        let generation = try #require(await transport.connectionGeneration(for: id))
        await adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await returned.arrive() })
        let stepper = await joinTickStepper(keeper)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: generation,
                                        joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step(untilAnswered: 1, begun: 1)
        try #require(await returned.waitForArrivals(1))
        await adapter.sendFinalFrameAndClose(Data(), kind: .text, to: id, generation: generation &- 1)
        #expect(await !adapter.joinEndStateForTesting(id).ended, "the adapter must reject the mismatched generation before mutating")
        returned.open()
        #expect(try await join.value != nil)
        #expect(await transport.connectionGeneration(for: id) == generation)
        await keeper.forceShutdown()
    }

    @Test("A teardown during the registration's transport call, after its first segment: the admission reports no success, it throws the land's closing (G3, #546 B3-1)")
    func teardownDuringRegistration() async throws {
        let (keeper, adapter, transport) = await direct(tick: true)
        let id = SessionID("registration"), player = PlayerID("p"), gate = TestGate()
        defer { gate.open() }
        await transport.handleConnection(sessionID: id, connection: RetireConnection("new", EventLog()))
        await adapter.installHolds(HoldRegistry.at(.registrationGeneration) { await gate.arrive() })
        let stepper = await joinTickStepper(keeper)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step(untilAnswered: 1, begun: 1)
        try #require(await gate.waitForArrivals(1))
        try #require(await transport.playerSessionsForTesting(player).isEmpty)
        await adapter.endSessionTicketsForTeardown()
        try #require(await adapter.sessionTicketForTesting(id) == nil)
        gate.open()
        // The transport call completes, but the teardown ended the session's ticket during it:
        // the registration reports no success (G3, plan §3.0 row e), and the admission throws
        // the failure the teardown gave its flip waiter, as for a ticket ended before it.
        do {
            let outcome = try await join.value
            Issue.record("the admission returned \(String(describing: outcome)) for a session the teardown ended")
        } catch {
            #expect(error as? JoinFlipError == .landClosed, "\(error)")
        }
        await keeper.forceShutdown()
    }

    @Test("A member that rejoins its own player on the same session and disconnects during OnJoin's resolver: one OnJoin, then one OnLeave, for the new entry", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: on the join flow the rejoin's OnJoin resolvers run before its insert; the flow's rejoin and supersede cases are JoinReplacedDuringResolveFlowTests"))
    func unfencedSameSession() async throws {
        let (keeper, adapter, _) = await direct()
        let id = SessionID("held-r3-rebind-" + UUID().uuidString), player = PlayerID("p"), client = ClientID("c")
        let load = RetireHeldLoads.gate(for: id)
        defer { load.open() }
        let session = PlayerSession(playerID: "p", isVerified: true)
        // Let the original join complete, then install a fresh hold for the same session.
        load.open()
        let original = Task {
            try await adapter.admitJoin(playerSession: session, clientID: client, sessionID: id, authInfo: nil)
        }
        _ = try #require(try await original.value)
        let oldEntry = try #require(await keeper.entrySession(for: player))
        let nextLoad = RetireHeldLoads.replaceGate(for: id)
        defer { nextLoad.open() }
        let rejoin = Task {
            try await adapter.admitJoin(playerSession: session, clientID: client, sessionID: id, authInfo: nil)
        }
        try #require(await nextLoad.waitForArrivals(1))
        let newEntry = try #require(await keeper.entrySession(for: player))
        try #require(oldEntry.generation != newEntry.generation)
        // The session disconnects while the rejoin's OnJoin resolver is held. Its earlier
        // binding is left by that binding's generation, which finds the old entry already
        // kicked and removes nothing. (The public leave carries no generation: the new entry
        // has the same client and session, and it would go with its pending OnJoin.)
        let disconnect = Task { await adapter.onDisconnect(sessionID: id, clientID: client) }
        #expect(await withinHangBound { await disconnect.value }, "the disconnect waited for the held join")
        #expect(await keeper.entrySession(for: player)?.generation == newEntry.generation, "the disconnect removed the rejoin's entry")
        nextLoad.open()
        // The rejoin wasn't admitted (its record had left); its end leaves the entry it inserted.
        #expect(try await rejoin.value == nil)
        #expect(await keeper.entrySession(for: player) == nil)
        // OnJoin adds one, OnLeave multiplies by ten: the first join (1), the kick's leave (10),
        // the rejoin's OnJoin (11), then its OnLeave (110). Neither handler dropped.
        #expect(await keeper.currentState().count == 110)
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await adapter.getPlayerSlot(for: player) == nil)
        await keeper.forceShutdown()
    }

}

private struct CancelOnJoin: ContextResolver {
    static func resolve(ctx: ResolverContext) async throws -> RetireLoaded {
        if ctx.sessionID.rawValue.hasPrefix("pass") { return RetireLoaded() }
        await RetireHeldLoads.gate(for: ctx.sessionID).arrive()
        throw CancellationError()
    }
}

private actor HeldWriter: Transport {
    var delegate: TransportDelegate?
    let gate: TestGate
    init(gate: TestGate) { self.gate = gate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func sendSessionFrames(_ frames: [SessionFrame]) async { await gate.arrive() }
}
extension TakeoverRetiresOldSessionTests {
    @Test("A teardown between the keeper's admission and the join's end, through the router: the retry hint, not counted against the connection, and not delivered to a later connection of the ID", arguments: [false, true])
    func aTeardownBeforeTheJoinsEndIsAnsweredAsTheFlipsWaiterAnswers(reconnect: Bool) async throws {
        try await landClosedWire(throwFromAdmission: true, reconnect: reconnect)
    }

    @Test("A teardown during the registration's transport call, through the router: the same answer, from the flip's waiter", arguments: [false, true])
    func aTeardownDuringTheRegistrationIsAnsweredByTheFlipsWaiter(reconnect: Bool) async throws {
        try await landClosedWire(throwFromAdmission: false, reconnect: reconnect)
    }

    private func landClosedWire(throwFromAdmission: Bool, reconnect: Bool) async throws {
        let (transport, router, manager) = try await retireRouter(manualTick: true, disableBudget: true)
        let id = SessionID("land-closed")
        let landID = LandID(landType: "retire", instanceId: "one")
        let container = try await manager.getOrCreateLand(
            landID: landID, definition: Land("retire", using: RouterTestState.self) {
                Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
                Rules { OnJoin { state, _ in state.count += 1 } }
            }, initialState: RouterTestState(), metadata: [:]
        )
        let adapter = container.transportAdapter
        let original = JoinErrorConnection(), replacement = JoinErrorConnection()
        await transport.handleConnection(sessionID: id, connection: original, authInfo: retireToken)
        let generation = try #require(await transport.connectionGeneration(for: id))
        let registration = TestGate(), sending = TestGate()
        defer { registration.open(); sending.open() }
        // The teardown ends the admission's ticket before the join's end registers it (the
        // admission then throws the flip waiter's failure), or during the registration's
        // transport call (the admission returns, and the flip's waiter answers).
        await adapter.installHolds(HoldRegistry.at(throwFromAdmission ? .keeperJoinReturned : .registrationGeneration) { await registration.arrive() })
        // The answer is held after the router read the connection it is for, before the send.
        await router.installHolds(HoldRegistry.at(.flipFailed) { await sending.arrive() })
        let stepper = await joinTickStepper(container.keeper)
        let join = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("land-closed-request")) }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step(untilAnswered: 1, begun: 1)
        try #require(await registration.waitForArrivals(1))
        await adapter.endSessionTicketsForTeardown()
        registration.open()
        try #require(await sending.waitForArrivals(1))
        #expect(await router.refusedHandshakeFramesForTesting(id) == 0, "the land's closing isn't the frame's fault")
        let staleDrops = await transport.framesDroppedStaleGeneration
        if reconnect {
            await transport.handleDisconnection(sessionID: id)
            await transport.handleConnection(sessionID: id, connection: replacement, authInfo: retireToken)
            try #require(await transport.connectionGeneration(for: id) != generation)
        }
        sending.open()
        await join.value
        await router.waitForNoPendingFlipForTesting()
        await transport.flushSessionQueues()
        if reconnect {
            #expect(await replacement.errors.isEmpty, "the earlier connection's error leaked to its replacement")
            #expect(await transport.framesDroppedStaleGeneration == staleDrops + 1)
        } else {
            let errors = await original.errors
            #expect(errors == ["JOIN_DENIED: Land is shutting down, retry the join"])
        }
        await container.keeper.forceShutdown()
    }

    @Test("A registerSession for another player between the keeper's admission and the join's end is refused: the session stays the player it joined as")
    func registerOnMainRebinds() async throws {
        let (keeper, adapter, _) = await direct(tick: true)
        let id = SessionID("rebind"), client = ClientID("c"), p = PlayerID("p"), q = PlayerID("q")
        let end = TestGate(), queued = TestGate()
        defer { end.open(); queued.open() }
        await adapter.installHolds(HoldRegistry.at(.keeperJoinOutcome) { await end.arrive() })
        let stepper = await joinTickStepper(keeper)
        let join = Task { try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }
        ) }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step(untilAnswered: 1, begun: 1)
        try #require(await end.waitForArrivals(1))
        await adapter.installHolds(HoldRegistry.at(.membershipQueued) { await queued.arrive() })
        let registration = Task { await adapter.registerSession(sessionID: id, clientID: client, playerID: q, authInfo: nil) }
        try #require(await queued.waitForArrivals(1))
        #expect(await adapter.membershipSessionIDs(for: p) == [id])
        queued.open()
        end.open()
        // The registration's item was queued in the gap, ahead of the join's end item.
        await registration.value
        _ = try #require(try await join.value)
        #expect(await adapter.staleRegistrationRefusals == 1, "the split must refuse the registration instead of letting it rebind")
        #expect(await adapter.membershipSessionIDs(for: p) == [id])
        #expect(await adapter.membershipSessionIDs(for: q).isEmpty)
        #expect(await keeper.entrySession(for: p) != nil, "even on main the old entry is the host's to clean up")
        await keeper.forceShutdown()
    }

    @Test("A registerSession for a session whose join is in flight is refused, before and after the keeper's admission: counted, the session not closed, its ticket untouched", arguments: [false, true])
    func aRegistrationForASessionWithAJoinInFlightIsRefused(admitted: Bool) async throws {
        try await registrationsRefusedWhileAJoinIsInFlight(admitted: admitted)
    }

    private func registrationsRefusedWhileAJoinIsInFlight(admitted: Bool) async throws {
        let (keeper, adapter, _) = await direct(tick: true)
        let id = SessionID("held-registration-\(UUID())"), client = ClientID("c"), p = PlayerID("p")
        let load = RetireHeldLoads.gate(for: id), end = TestGate()
        defer { load.open(); end.open() }
        if admitted {
            // Admitted in the keeper's step, held before the join's end item.
            load.open()
            await adapter.installHolds(HoldRegistry.at(.keeperJoinOutcome) { await end.arrive() })
        }
        let stepper = await joinTickStepper(keeper)
        let join = Task { try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }
        ) }
        // On the join flow the tick land's join commits at a tick nobody steps: an admitted
        // join's is stepped now, a held one's once its resolver is released.
        if admitted { try await stepper?.step(untilAnswered: 1, begun: 1) }
        if admitted { try #require(await end.waitForArrivals(1)) }
        else { try #require(await load.waitForArrivals(1)) }
        let ticket = await adapter.sessionTicketForTesting(id)
        try #require((ticket != nil) == admitted)
        for _ in 0..<2 {
            await adapter.registerSession(sessionID: id, clientID: client, playerID: PlayerID("other"), authInfo: nil)
        }
        #expect(await adapter.staleRegistrationRefusals == 2, "exactly one refusal per call")
        // The refusal sits after the registration's holder is counted and released: a refusal
        // before that would leave a provisional ticket behind, or end the join's admitted one.
        #expect(await adapter.sessionTicketForTesting(id) == ticket)
        #expect(await !adapter.joinEndStateForTesting(id).ended, "a refused registration doesn't close the session")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("other")).isEmpty)
        load.open()
        if !admitted { try await stepper?.step(untilAnswered: 1, begun: 1) }
        end.open()
        _ = try #require(try await join.value)
        #expect(await adapter.membershipSessionIDs(for: p) == [id])
        await keeper.forceShutdown()
    }

    @Test("leaveEntry and the public leave wait for OnLeave's resolvers alike, then the tickless input", arguments: [false, true], [false, true])
    func rowTwoLeave(fenced: Bool, tick: Bool) async throws {
        let definition = Land("leave", using: RouterTestState.self) {
            if tick { Lifetime { Tick(every: .seconds(3600)) { _, _ in } } }
            Rules {
                OnJoin { state, _ in state.count += 1 }
                OnLeave(resolvers: SlowLeaveResolver.self) { state, _, ctx in
                    state.players[ctx.playerID] = ctx.sessionID.rawValue + "/" + ctx.clientID.rawValue
                    state.count *= 10
                }
            }
        }
        let keeper = LandKeeper(definition: definition, initialState: RouterTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "leave")
        await keeper.setTransport(adapter)
        await keeper.awaitInitialization()
        let id = SessionID("leave-\(UUID())"), client = ClientID("actual"), p = PlayerID("p")
        let load = RetireHeldLoads.gate(for: id), facade = TestGate(), done = TestGate()
        defer { load.open(); facade.open(); done.open() }
        done.open()
        // On the join flow the tick land's join commits at a tick: the stepper's tick stands for
        // the one the drive path steps after the join.
        if keeper.testPort.joinWaitsForTick {
            _ = try #require(try await joinSteppingTicks(keeper) {
                try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil)
            })
        } else {
            _ = try #require(try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil
            ))
            if tick { await keeper.stepTickOnce() }
        }
        let generation = try #require(await keeper.entrySession(for: PlayerID("p"))?.generation)
        await keeper.installHolds { point in if point == .leave { await facade.arrive() } }
        let leave = Task {
            if fenced { try await keeper.leaveEntry(playerID: p, generation: generation) }
            else { try await keeper.leave(playerID: p, clientID: client, sessionID: id) }
            await done.arrive()
        }
        try #require(await facade.waitForArrivals(1))
        #expect(await keeper.entrySession(for: p)?.generation == generation)
        facade.open()
        try #require(await load.waitForArrivals(1))
        #expect(await keeper.entrySession(for: p) == nil)
        #expect(await keeper.currentState().count == 1)
        #expect(done.arrivalCount == 0)
        load.open()
        try await leave.value
        #expect(facade.arrivalCount == 1)
        #expect(await keeper.currentState().count == (tick ? 1 : 10))
        if tick { await keeper.stepTickOnce() }
        #expect(await keeper.currentState().count == 10)
        #expect(await keeper.currentState().players[p] == id.rawValue + "/" + client.rawValue)
        await keeper.forceShutdown()
    }

    /// The replacement comes from another session: a second join of the session that owns the
    /// live entry is refused, as the router refuses it (#1188), so only another session replaces
    /// an entry.
    @Test("leaveEntry with an older generation leaves a replacement alone")
    func rowTwoFencedReplacement() async throws {
        let (keeper, adapter, _) = await direct()
        let id = SessionID("leave-replacement"), client = ClientID("same"), p = PlayerID("p")
        let replacementID = SessionID("leave-replacement-2"), replacementClient = ClientID("other")
        let session = PlayerSession(playerID: "p", isVerified: true)
        _ = try #require(try await adapter.admitJoin(
            playerSession: session, clientID: client, sessionID: id, authInfo: nil
        ))
        let old = try #require(await keeper.entrySession(for: PlayerID("p"))?.generation)
        let facade = TestGate()
        defer { facade.open() }
        await keeper.installHolds { point in if point == .leave { await facade.arrive() } }
        let leave = Task { try await keeper.leaveEntry(playerID: p, generation: old) }
        try #require(await facade.waitForArrivals(1))
        _ = try #require(try await adapter.admitJoin(
            playerSession: session, clientID: replacementClient, sessionID: replacementID, authInfo: nil
        ))
        let current = try #require(await keeper.entrySession(for: p))
        try #require(current.generation != old)
        let count = await keeper.currentState().count
        facade.open()
        try await leave.value
        #expect(await keeper.entrySession(for: p)?.generation == current.generation)
        #expect(await keeper.currentState().count == count)
        #expect(facade.arrivalCount == 1)
        await keeper.forceShutdown()
    }

    @Test("A second join of a session that fails before its insert doesn't undo the session's earlier admission (#1188)")
    func abandonRejoinTouchesPreviousAdmission() async throws {
        let keeper = LandKeeper(
            definition: Land("abandon", using: RouterTestState.self) {
                Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
                Rules {
                    CanJoin { _, session, _ in
                        if session.isVerified { throw RetireJoinRefused() }
                        return .allow
                    }
                    OnJoin { state, _ in state.count += 1 }
                }
            }, initialState: RouterTestState(), autoStartLoops: false
        )
        let adapter = TransportAdapter(keeper: keeper, transport: WebSocketTransport(), landID: "abandon")
        await keeper.setTransport(adapter)
        await keeper.awaitInitialization()
        let id = SessionID("still-joining"), p = PlayerID("p"), client = ClientID("c")
        let first = try #require(try await joinSteppingTicksOnTickLand(keeper) {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p", isVerified: false), clientID: client,
                sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }
            )
        })
        try #require(first.completedInTurn)
        // On the drive path the join returns before the land's next tick, so its session is
        // still joining (unflipped) here. On the join flow it commits at that tick, whose sync
        // phase flips it: the rejoin then fails against a flipped admission, which it must not
        // undo either.
        let joiningBefore = await adapter.isJoining(id)
        if !keeper.testPort.joinWaitsForTick { try #require(joiningBefore) }
        let g = try #require(await keeper.entrySession(for: p)?.generation)
        let admittedTicket = try #require(await adapter.sessionTicketForTesting(id))
        let intake = TestGate()
        defer { intake.open() }
        await keeper.installHolds { point in if point == .join { await intake.arrive() } }
        let stepper = await joinTickStepper(keeper)
        let rejoin = Task { try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p", isVerified: true),
            clientID: client, sessionID: id, authInfo: nil
        ) }
        try #require(await intake.waitForArrivals(1))
        try #require(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        try #require(await adapter.getPlayerSlot(for: p) != nil)
        intake.open()
        // On the join flow the refusal is answered at the tick the join would commit at.
        try await stepper?.step(untilAnswered: 1, begun: 1)
        guard case .failure = await rejoin.result else {
            Issue.record("the second CanJoin should fail before the insert")
            return
        }
        #expect(await keeper.entrySession(for: p)?.generation == g)
        #expect(await adapter.isJoining(id) == joiningBefore, "the failed rejoin undid the earlier attempt's admission (#1188)")
        #expect(await adapter.sessionTicketForTesting(id) == admittedTicket)
        #expect(await adapter.membershipSessionIDs(for: p) == [id])
        #expect(await adapter.getPlayerSlot(for: p) != nil, "the earlier admission's slot was released")
        await keeper.forceShutdown()
    }

}

private struct SlowLeaveResolver: ContextResolver {
    static func resolve(ctx: ResolverContext) async throws -> RetireLoaded {
        await RetireHeldLoads.gate(for: ctx.sessionID).arrive()
        return RetireLoaded()
    }
}

private actor JoinErrorConnection: WebSocketConnection {
    private(set) var errors: [String] = []

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        if case .error(let p) = try JSONDecoder().decode(TransportMessage.self, from: data).payload {
            errors.append("\(p.code): \(p.message)")
        }
    }

    func close() async throws {}
}

// MARK: - Review round 0 on #1190

extension TakeoverRetiresOldSessionTests {

    /// A disconnect between the keeper's admission and the join's end item: the record stops
    /// being live at the disconnect, not at the end item, so an older attempt of the player
    /// isn't refused as stale against an attempt of which nothing is left.
    @Test("A disconnect between the keeper's admission and the join's end: an older attempt of the player is admitted meanwhile")
    func admittedRecordLeavesAtItsDisconnect() async throws {
        let (keeper, adapter, _) = await direct()
        let newer = SessionID("left-newer"), older = SessionID("left-older"), player = PlayerID("p")
        let outcome = TestGate()
        defer { outcome.open() }
        await adapter.onConnect(sessionID: newer, clientID: ClientID("c2"))
        await adapter.onConnect(sessionID: older, clientID: ClientID("c1"))
        await adapter.installHolds(HoldRegistry().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        let newerJoin = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c2"), sessionID: newer,
                                        authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 2)
        }
        try #require(await outcome.waitForArrivals(1))
        try #require(await adapter.membershipSessionIDs(for: player) == [newer], "the keeper's step didn't admit the newer attempt")
        await adapter.onDisconnect(sessionID: newer, clientID: ClientID("c2"))
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await keeper.entrySession(for: player) == nil, "the disconnect didn't leave the admitted entry")
        #expect(await adapter.getPlayerSlot(for: player) == nil, "a record that left kept the player's slot")
        // The newer attempt's end item hasn't run; nothing of it is left to be stale against.
        let admitted = try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c1"), sessionID: older,
                                                   authInfo: nil, joinAttempt: 1)
        #expect(admitted != nil, "an older attempt was refused as stale against an attempt whose session had left")
        #expect(await adapter.membershipSessionIDs(for: player) == [older])
        outcome.open()
        #expect(try await newerJoin.value == nil)
        #expect(await adapter.membershipSessionIDs(for: player) == [older])
        #expect(await !adapter.joinEndStateForTesting(newer).waiter)
        await keeper.forceShutdown()
    }

    /// A routed takeover retires a session between its in-step admission and its end item
    /// (possible since the queue is released while a join waits). The retired join's client
    /// gets the supersede's answer, as when the same supersede is found by the registration,
    /// not a counted "Join denied".
    @Test("A takeover that retires a session between its admission and its end item: the first join ends as the supersede (its 4017 close, no Join denied), and the frame isn't counted against its connection")
    func supersededBetweenAdmissionAndEnd() async throws {
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        // A witness creates the land, so the adapter's hold can be installed before the joins.
        let witness = SessionID("s-witness"), first = SessionID("s-first"), second = SessionID("s-second")
        await transport.handleConnection(sessionID: witness, connection: RetireConnection("witness", log), authInfo: AuthenticatedInfo(playerID: "p3"))
        await transport.handleIncomingMessage(sessionID: witness, data: queueJoin("join-witness", playerID: "p3"))
        try #require(await log.waitFor("witness join ok"), "\(log.events)")
        let landID = try #require(await router.getBoundLandID(for: witness))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter, outcome = TestGate()
        defer { outcome.open() }
        await adapter.installHolds(HoldRegistry().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        // The first session's disconnect (its 4017 close causes it) is held at the router's
        // entry, before it removes the session, until the first join's handler has returned:
        // the handler then answers with its attempt still current, and the count it leaves is
        // readable.
        let forwarding = TestGate()
        defer { forwarding.open() }
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.disconnectEntry, arrival: 1) { await forwarding.arrive() }.hook)
        await transport.handleConnection(sessionID: first, connection: RetireConnection("first", log), authInfo: retireToken)
        let firstJoin = Task { await transport.handleIncomingMessage(sessionID: first, data: retireJoin("join-first")) }
        try #require(await outcome.waitForArrivals(1))
        try #require(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [first])
        await transport.handleConnection(sessionID: second, connection: RetireConnection("second", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: second, data: retireJoin("join-second"))
        try #require(await log.waitFor("second join ok"), "\(log.events)")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [second])
        outcome.open()
        await firstJoin.value
        // Read while the session's disconnect is still held: the router drops the session's
        // count with the session. The handler took the supersede's answer; a stale refusal
        // would have counted the frame.
        #expect(await router.refusedHandshakeFramesForTesting(first) == 0, "the supersede was counted against the first connection")
        forwarding.open()
        // The close is delivered by the first connection's own send queue: wait for it.
        #expect(await log.waitFor("first close \(SessionClose.Code.superseded)"), "\(log.events)")
        await adapter.waitForOutboundIdleForTesting()
        // The supersede's 4017 close went out when the takeover retired the session. What the
        // end item decides is how the router treats the join: as the supersede (not a refusal
        // of the frame), never "Join denied".
        #expect(!log.events.contains("first says Join denied"), "\(log.events)")
        #expect(log.events.filter { $0.hasPrefix("first close") } == ["first close \(SessionClose.Code.superseded)"], "\(log.events)")
        // The adapter's own count: the end item threw the supersede, it didn't answer the
        // stale refusal.
        #expect(await adapter.staleJoinAttemptsRefused == 0, "a superseded admission was answered as a stale refusal")
        #expect(await !adapter.joinEndStateForTesting(first).waiter)
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [second])
        await land.keeper.forceShutdown()
    }
}

// MARK: - Review round 1 on #1190

extension TakeoverRetiresOldSessionTests {
    private static let landFailure = LandFailure(kind: .syncPlan, detail: "test", position: .init(tickId: 0, stage: .syncPhase))

    /// A land failure's close for a session before its registration carries its join attempt's
    /// connection generation only while that attempt is live.
    /// - `live`: the first connection's join is admitted and held before its end item; the
    ///   connection drops at the transport and another connects under the ID, before the
    ///   first one's disconnect reaches the adapter. The failure's close is the first
    ///   attempt's: it carries that generation and doesn't close the replacement.
    /// - not live: the first connection's disconnect has run (the record has left, its end
    ///   item still waits), and the replacement is connected on the adapter. The close is the
    ///   replacement's: it goes by ID and reaches it (#535: every session the adapter holds is
    ///   closed).
    ///
    /// Stages a reused ID, which the transport is to refuse (#652); until it does, this pins
    /// what the adapter does with one.
    @Test("A land failure's close before the registration: by the attempt's generation while the attempt is live, by ID once its connection has gone", arguments: [true, false])
    func failureCloseGenerationFallback(live: Bool) async throws {
        let (keeper, adapter, transport) = await direct()
        let log = EventLog(), id = SessionID("fallback-\(live)"), client = ClientID("c"), outcome = TestGate()
        defer { outcome.open() }
        await transport.handleConnection(sessionID: id, connection: RetireConnection("first", log))
        let first = try #require(await transport.connectionGeneration(for: id))
        await adapter.onConnect(sessionID: id, clientID: client)
        await adapter.installHolds(HoldRegistry().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id,
                                        authInfo: nil, connectionGeneration: first, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await outcome.waitForArrivals(1))
        // The first connection drops and another takes the ID at the transport.
        await transport.handleDisconnection(sessionID: id)
        await transport.handleConnection(sessionID: id, connection: RetireConnection("second", log))
        let second = try #require(await transport.connectionGeneration(for: id))
        try #require(second != first)
        if !live {
            await adapter.onDisconnect(sessionID: id, clientID: client, generation: first)
            await adapter.onConnect(sessionID: id, clientID: client)
        }
        await adapter.closeSessionsForLandFailure(Self.landFailure)
        if live {
            await adapter.waitForDetachedClosesForTesting()
            await adapter.waitForOutboundIdleForTesting()
            #expect(!log.events.contains { $0.hasPrefix("second close") }, "the first attempt's close reached the replacement: \(log.events)")
        } else {
            #expect(await log.waitFor("second close \(SessionClose.Code.landFailed)"), "the replacement stayed open on a failed land: \(log.events)")
        }
        outcome.open()
        _ = await join.result
        await keeper.forceShutdown()
    }

    /// An older connection's late disconnect, after a later connection's join record stopped
    /// being live and a third connection took the ID: it changes nothing of the third.
    ///
    /// Stages a reused ID, which the transport is to refuse (#652); until it does, this pins
    /// what the adapter does with one.
    @Test("An older connection's late disconnect doesn't end a later connection once the join record between them isn't live")
    func olderDisconnectAfterTheRecordLeft() async throws {
        let (keeper, adapter, _) = await direct()
        let id = SessionID("older-late"), client = ClientID("c"), outcome = TestGate()
        defer { outcome.open() }
        await adapter.onConnect(sessionID: id, clientID: client)
        await adapter.installHolds(HoldRegistry().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        // Connection 2's join, held before its end item; connection 1 never joined.
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id,
                                        authInfo: nil, connectionGeneration: 2, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await outcome.waitForArrivals(1))
        await adapter.onDisconnect(sessionID: id, clientID: client, generation: 2)
        // Connection 3 under the ID.
        await adapter.onConnect(sessionID: id, clientID: client)
        try #require(await adapter.isConnected(sessionID: id))
        // Connection 1's disconnect arrives late.
        await adapter.onDisconnect(sessionID: id, clientID: client, generation: 1)
        #expect(await adapter.isConnected(sessionID: id), "an older connection's disconnect dropped the later connection's registration")
        // Connection 3's own disconnect still goes through.
        await adapter.onDisconnect(sessionID: id, clientID: client, generation: 3)
        #expect(await !adapter.isConnected(sessionID: id))
        outcome.open()
        _ = await join.result
        await keeper.forceShutdown()
    }

    /// The server closes a session with a last frame between the keeper's admission and the
    /// join's end. That close was the join's answer: the router sends no second error and
    /// doesn't count the join's frame against the connection. The close's disconnect is held
    /// at the router's entry, so the handler answers with its attempt still current: without
    /// the router's arm for the mark, the frame is counted. The transport has already taken
    /// the connection's send queue then, so a second answer wouldn't show on the client: the
    /// count is what tells.
    @Test("A final-frame close between the admission and the join's end, through the router: no second answer, and the frame isn't counted")
    func closedAdmissionIsAnsweredByItsClose() async throws {
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        let witness = SessionID("s-witness"), id = SessionID("s-closed")
        await transport.handleConnection(sessionID: witness, connection: RetireConnection("witness", log), authInfo: AuthenticatedInfo(playerID: "p3"))
        await transport.handleIncomingMessage(sessionID: witness, data: queueJoin("join-witness", playerID: "p3"))
        try #require(await log.waitFor("witness join ok"), "\(log.events)")
        let landID = try #require(await router.getBoundLandID(for: witness))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter, outcome = TestGate(), forwarding = TestGate()
        defer { outcome.open(); forwarding.open() }
        await adapter.installHolds(HoldRegistry().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        // The close's disconnect is held at the router's entry, before it removes the session,
        // until the join's handler has returned.
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.disconnectEntry, arrival: 1) { await forwarding.arrive() }.hook)
        await transport.handleConnection(sessionID: id, connection: RetireConnection("closed", log), authInfo: retireToken)
        let join = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("join-closed")) }
        try #require(await outcome.waitForArrivals(1))
        try #require(await adapter.membershipSessionIDs(for: PlayerID("p1")) == [id])
        let last = try JSONEncoder().encode(TransportMessage.error(ErrorPayload(code: .joinDenied, message: "the last frame", details: [:])))
        await adapter.sendFinalFrameAndClose(last, kind: .text, to: id)
        outcome.open()
        await join.value
        // Read while the session's disconnect is still held: the router drops the session's
        // count with the session.
        #expect(await router.refusedHandshakeFramesForTesting(id) == 0, "a join the server closed was counted against its connection")
        forwarding.open()
        #expect(await log.waitFor("closed close"), "\(log.events)")
        await adapter.waitForOutboundIdleForTesting()
        #expect(log.events.filter { $0.hasPrefix("closed says") } == ["closed says the last frame"], "a second answer followed the session's last frame: \(log.events)")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("p1")).isEmpty)
        #expect(await land.keeper.entrySession(for: PlayerID("p1")) == nil)
        await land.keeper.forceShutdown()
    }

    /// The budget ends after the keeper's join has returned and while its end item waits. The
    /// join failed before its insert by a cancellation of its own (CanJoin's resolver): the
    /// budget didn't end it, and it is answered as itself, not as an admission timeout.
    @Test("The budget ends after the keeper's join returned with a cancellation of its own: the join's failure is answered, and no timeout is counted")
    func budgetAfterTheKeeperReturned() async throws {
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(disableBudget: true, cancelCanJoin: true)
        let witness = SessionID("pass-witness"), id = SessionID("own-cancel-\(UUID())")
        await transport.handleConnection(sessionID: witness, connection: RetireConnection("witness", log), authInfo: AuthenticatedInfo(playerID: "p3"))
        await transport.handleIncomingMessage(sessionID: witness, data: queueJoin("join-witness", playerID: "p3"))
        try #require(await log.waitFor("witness join ok"), "\(log.events)")
        let landID = try #require(await router.getBoundLandID(for: witness))
        let land = try #require(await manager.getLand(landID: landID))
        let adapter = land.transportAdapter
        let load = RetireHeldLoads.gate(for: id), outcome = TestGate(), expiry = TestGate(), returned = TestGate()
        defer { load.open(); outcome.open(); expiry.open(); returned.open() }
        let metrics = JoinTimeoutMetrics()
        await router.setJoinTimeoutMetricsForTesting(metrics)
        await router.setJoinTimeoutForTesting(.milliseconds(1))
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await expiry.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await returned.arrive() }.hook)
        await adapter.installHolds(HoldRegistry().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        await transport.handleConnection(sessionID: id, connection: RetireConnection("new", log), authInfo: retireToken)
        let join = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("own-cancel")) }
        try #require(await load.waitForArrivals(1))
        try #require(await expiry.waitForArrivals(1))
        // CanJoin's resolver fails with its cancellation: the keeper's join returns, and its
        // end item is held.
        load.open()
        try #require(await outcome.waitForArrivals(1))
        // The budget ends now.
        expiry.open()
        try #require(await returned.waitForArrivals(1), "the budget's timer didn't leave the answer to the handler")
        returned.open()
        outcome.open()
        await join.value
        #expect(await log.waitFor("new error JOIN_DENIED"), "\(log.events)")
        await adapter.waitForOutboundIdleForTesting()
        #expect(log.events.filter { $0.hasPrefix("new error") || $0.hasPrefix("new close") } == ["new error JOIN_DENIED"], "answered as the timeout, with its close: \(log.events)")
        #expect(metrics.snapshot[.admission] == 0, "a join that ended by its own cancellation was counted as an admission timeout")
        await land.keeper.forceShutdown()
    }
}

// MARK: - The record of a voided join, and of a join that left before its admission, replays

extension TakeoverRetiresOldSessionTests {
    /// What a recorded run holds for the joins the split ends early (#1097, I1), and that a
    /// replay of the record reproduces the land without knowing how they ended:
    /// - a join voided before its insert applied nothing, and nothing of it is recorded;
    /// - a join whose connection left after its insert applied OnJoin, and the leave of its
    ///   entry is an ordinary leave input: both are recorded and replayed;
    /// - a takeover voided while it waited for the old entry's leave applied only that leave.
    @Test("A record with a voided join, a join that left before its admission and a takeover voided while parked replays with no mismatch", .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: a join that left before its admission needs an entry during OnJoin's resolvers; the flow's voided joins and their record are KeeperJoinFlowTests' cancel and drain cases and its Case 12 rows"), arguments: [false, true])
    func theRecordOfJoinsEndedEarlyReplays(tick: Bool) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("join-ended-early-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let log = EventLog()
        let (transport, router, manager) = try await retireRouter(manualTick: tick, disableBudget: true, recording: true)
        func join(_ session: SessionID, as player: String, _ name: String) -> Task<Void, Never> {
            Task {
                await transport.handleConnection(sessionID: session, connection: RetireConnection(name, log), authInfo: AuthenticatedInfo(playerID: player))
                await transport.handleIncomingMessage(sessionID: session, data: queueJoin("join-\(name)", playerID: player))
            }
        }
        // A witness creates the land and stays to the end.
        let witness = SessionID("s-witness")
        await join(witness, as: "p3", "witness").value
        let landID = try #require(await router.getBoundLandID(for: witness))
        let container = try #require(await manager.getLand(landID: landID))
        let keeper = container.keeper, adapter = container.transportAdapter
        if tick { await keeper.stepTickOnce() }
        try #require(await log.waitFor("witness join ok"), "\(log.events)")
        let recorder = try #require(await keeper.getReevaluationRecorder())
        await recorder.setMetadata(ReevaluationRecordMetadata(
            landID: landID.rawValue,
            landType: "retire",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            metadata: [:],
            landDefinitionID: "retire",
            rngSeed: DeterministicSeed.fromLandID(landID.rawValue),
            recordsSyncStream: await keeper.recordsSyncStream,
            syncConfig: adapter.syncConfigForRecord
        ))

        // 1. A join voided before its insert: held at the keeper's `.join`, its connection drops.
        let intake = TestGate()
        defer { intake.open() }
        await keeper.installHolds { point in if point == .join { await intake.arrive() } }
        let voided = SessionID("s-voided")
        let voidedJoin = join(voided, as: "p4", "voided")
        try #require(await intake.waitForArrivals(1))
        await transport.handleDisconnection(sessionID: voided)
        intake.open()
        await voidedJoin.value
        await router.waitForDisconnectForwardsForTesting()
        await keeper.installHolds(nil)
        #expect(await keeper.entrySession(for: PlayerID("p4")) == nil, "the voided join inserted an entry")

        // 2. A join whose connection leaves after its insert, while OnJoin's resolver runs.
        let left = SessionID("held-left-\(UUID())")
        let load = RetireHeldLoads.gate(for: left)
        defer { load.open() }
        let leftJoin = join(left, as: "p5", "left")
        try #require(await load.waitForArrivals(1))
        try #require(await keeper.entrySession(for: PlayerID("p5")) != nil)
        await transport.handleDisconnection(sessionID: left)
        await router.waitForDisconnectForwardsForTesting()
        load.open()
        await leftJoin.value
        // The handler returns after the join's end item, which has submitted the entry's leave;
        // on a tick land one tick applies OnJoin and then OnLeave.
        if tick { await keeper.stepTickOnce() }
        #expect(await keeper.entrySession(for: PlayerID("p5")) == nil, "the join that left kept its entry")

        // 3. On a tick land: a takeover voided while it waits for the old entry's leave.
        if tick {
            let old = SessionID("s-old"), new = SessionID("s-new")
            await join(old, as: "p1", "old").value
            await keeper.stepTickOnce()
            try #require(await log.waitFor("old join ok"), "\(log.events)")
            let takeover = join(new, as: "p1", "new")
            try #require(await withinHangBound { await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }, "the takeover never waited for the kick's leave")
            await transport.handleDisconnection(sessionID: new)
            #expect(await withinHangBound { await takeover.value }, "the dropped takeover waited for the tick")
            await router.waitForDisconnectForwardsForTesting()
            await keeper.stepTickOnce()
            #expect(await keeper.playerCount() == 1, "only the witness is left")
        }

        await keeper.waitForRecorderSubmissionsForTesting()
        try await recorder.save(to: path)
        let live = await keeper.currentState()
        await keeper.forceShutdown()

        let result = try await ReevaluationEngine.run(
            definition: retireLand(manualTick: tick),
            initialState: RouterTestState(),
            recordFilePath: path
        )
        #expect(result.recordCompleteness == .complete)
        #expect(result.serverEventVerification == .passed, "\(result.serverEventMismatches.map(\.tickId))")
        let differing = result.recordedStateHashes.filter { tick, hash in result.tickHashes[tick].map { $0 != hash } ?? false }
        #expect(differing.isEmpty, "the replay's state differs from the record at \(differing.keys.sorted())")
        if !tick { #expect(result.recordedPassMismatches.isEmpty, "\(result.recordedPassMismatches)") }
        if case .failed = result.syncOutput.verdict { Issue.record("the replay's sync output differs: \(result.syncOutput.summary)") }
        #expect(live.players.keys.map(\.rawValue) == ["p3"], "the live land ended with \(live.players)")
    }
}

// MARK: - The membership queue's order: a join's end before queued join starts

extension TakeoverRetiresOldSessionTests {
    /// A land whose CanJoin waits on `RetireLoadResolver` (held for an ID starting with "held").
    private func canJoinLand(_ manager: LandManager<RouterTestState>) async throws -> LandContainer<RouterTestState> {
        let land = try await manager.getOrCreateLand(
            landID: LandID(landType: "retire", instanceId: "one"),
            definition: Land("retire", using: RouterTestState.self) {
                Rules {
                    CanJoin(resolvers: RetireLoadResolver.self) { _, session, _, _ in
                        .allow
                    }
                    OnJoin { state, ctx in state.players[ctx.playerID] = ctx.sessionID.rawValue }
                }
            }, initialState: RouterTestState(), metadata: [:]
        )
        land.keeper.testPort.attach(KeeperHarnessSeams(resolverDeadlinesOff: true))
        return land
    }

    /// A burst of three routed joins whose CanJoin resolvers wait. Each join's start holds the
    /// queue until its resolvers return, so the starts run one at a time. Join 1's end is
    /// queued while join 2's start runs, behind it and ahead of join 3's start: join 1 is
    /// answered while join 3 is still in its resolver, not at the burst's end.
    @Test("A burst of routed joins with waiting CanJoin resolvers: join 1 is answered while join 3 is still in its resolver",
          .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: there a start holds the membership queue through CanJoin's resolvers (its keeper join's intake comes after them); on the join flow the intake comes first, so the starts don't queue behind a resolver and the burst has no head-of-line wait to test. The end's place ahead of queued starts (#1190) is TransportAdapterRegisterSessionTests' 'A join's end waits behind another session's running start'"))
    func joinEndGoesAheadOfQueuedStarts() async throws {
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        let log = EventLog()
        let land = try await canJoinLand(manager)
        let ids = (1...3).map { SessionID("held-burst-\($0)-\(UUID())") }
        let gates = ids.map { RetireHeldLoads.gate(for: $0) }
        let queued = TestGate(), outcome = TestGate()
        queued.open()
        defer { gates.forEach { $0.open() }; outcome.open() }
        // Join 1's end is queued only once join 2's start runs: its outcome is held until then.
        await land.transportAdapter.installHolds(HoldRegistry()
            .on(.membershipQueued) { await queued.arrive() }
            .on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }
            .hook)
        func start(_ number: Int) async -> Task<Void, Never> {
            let id = ids[number - 1], player = "p\(number)"
            await transport.handleConnection(sessionID: id, connection: RetireConnection("\(number)", log), authInfo: AuthenticatedInfo(playerID: player))
            return Task {
                await transport.handleIncomingMessage(sessionID: id, data: queueJoin("join-\(number)", playerID: player))
            }
        }
        let one = await start(1)
        try #require(await gates[0].waitForArrivals(1))
        let two = await start(2)
        try #require(await queued.waitForArrivals(2))
        let three = await start(3)
        try #require(await queued.waitForArrivals(3))
        // The starts run one at a time: 2 and 3 wait behind 1's resolver.
        #expect(gates.map(\.arrivalCount) == [1, 0, 0])
        gates[0].open()
        try #require(await outcome.waitForArrivals(1))
        try #require(await gates[1].waitForArrivals(1))
        outcome.open()
        try #require(await queued.waitForArrivals(4), "join 1's end did not reach the queue")
        // Join 2's start is running, so join 1's end waits behind it (ahead of join 3's start).
        #expect(!log.events.contains("1 join ok"), "join 1 was answered before join 2's start ended: \(log.events)")
        gates[1].open()
        try #require(await gates[2].waitForArrivals(1))
        // Join 3's start is in its resolver; join 1's end ran before it.
        #expect(await log.waitFor("1 join ok"), "join 1 waited for the burst's last start: \(log.events)")
        gates[2].open()
        await one.value
        await two.value
        await three.value
        await router.waitForNoPendingFlipForTesting()
        let answered = await log.waitFor { events in events.filter { $0.hasSuffix(" join ok") }.count >= 3 }
        #expect(answered, "\(log.events)")
        #expect(log.events.filter { $0.hasSuffix(" join ok") }.sorted() == ["1 join ok", "2 join ok", "3 join ok"])
        await land.keeper.forceShutdown()
    }

    /// A join's end never moves past a disconnect queued before it, its own session's
    /// included. Join A's keeper join has returned and its end isn't queued yet; join B's
    /// start holds the queue in its resolver; join C's start waits behind it; A disconnects,
    /// and its disconnect is queued behind C's start; then A's end is queued. The end may pass
    /// C's start but not A's disconnect: A's end runs after it and finds the admission gone, so
    /// the join is undone, answered as the stale refusal, as in #1190.
    @Test("A join's end doesn't overtake its own session's disconnect queued before it: the join is undone")
    func joinEndDoesntPassADisconnect() async throws {
        let (transport, _, manager) = try await retireRouter(disableBudget: true)
        let log = EventLog()
        let land = try await canJoinLand(manager)
        let adapter = land.transportAdapter
        let a = SessionID("order-a-\(UUID())"), b = SessionID("held-order-b-\(UUID())"), c = SessionID("order-c-\(UUID())")
        let gate = RetireHeldLoads.gate(for: b), queued = TestGate(), outcome = TestGate()
        queued.open()
        defer { gate.open(); outcome.open() }
        await adapter.installHolds(HoldRegistry()
            .on(.membershipQueued) { await queued.arrive() }
            .on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }
            .hook)
        await transport.handleConnection(sessionID: a, connection: RetireConnection("a", log), authInfo: AuthenticatedInfo(playerID: "pa"))
        let joinA = Task { await transport.handleIncomingMessage(sessionID: a, data: queueJoin("join-a", playerID: "pa")) }
        // A's start has run and its keeper join returned; its end waits to be queued.
        try #require(await outcome.waitForArrivals(1))
        await transport.handleConnection(sessionID: b, connection: RetireConnection("b", log), authInfo: AuthenticatedInfo(playerID: "pb"))
        let joinB = Task { await transport.handleIncomingMessage(sessionID: b, data: queueJoin("join-b", playerID: "pb")) }
        try #require(await gate.waitForArrivals(1))
        // C's start waits behind B's running start; A's disconnect is queued behind C's.
        await transport.handleConnection(sessionID: c, connection: RetireConnection("c", log), authInfo: AuthenticatedInfo(playerID: "pc"))
        let joinC = Task { await transport.handleIncomingMessage(sessionID: c, data: queueJoin("join-c", playerID: "pc")) }
        try #require(await queued.waitForArrivals(3), "C's start did not reach the queue")
        await transport.handleDisconnection(sessionID: a)
        try #require(await queued.waitForArrivals(4), "A's disconnect did not reach the queue")
        outcome.open()
        try #require(await queued.waitForArrivals(5), "A's end did not reach the queue")
        gate.open()
        await joinA.value
        await joinB.value
        await joinC.value
        #expect(await adapter.staleJoinAttemptsRefused == 1, "A's end ran before A's disconnect")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("pa")).isEmpty)
        #expect(await land.keeper.entrySession(for: PlayerID("pa")) == nil)
        #expect(await adapter.membershipSessionIDs(for: PlayerID("pb")) == [b])
        #expect(await adapter.membershipSessionIDs(for: PlayerID("pc")) == [c])
        await land.keeper.forceShutdown()
    }

    private func startDirect(
        _ adapter: TransportAdapter, _ session: SessionID, player: String, client: ClientID
    ) -> Task<TransportAdapter.JoinResult?, any Error> {
        Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player, isVerified: true),
                clientID: client, sessionID: session, authInfo: nil
            )
        }
    }

    /// A join's end never passes a start of its own session (from a second reader's probe on
    /// #1196). On the direct adapter API (the router refuses an overlapping join frame before
    /// the queue) a session's second join is queued before its first join's end. The second
    /// start runs first, finds the first attempt's record and is refused (one attempt per
    /// session at a time), so the session can't be bound to a second player and its disconnect
    /// leaves the first player's entry.
    @Test("A direct second join queued before its own first end is refused: the session isn't rebound, and its disconnect leaves the first player")
    func joinEndDoesntPassItsOwnSessionsStart() async throws {
        let (_, _, manager) = try await retireRouter(disableBudget: true)
        let land = try await canJoinLand(manager)
        let adapter = land.transportAdapter
        let session = SessionID("same-\(UUID())"), client = ClientID("same")
        let blocker = SessionID("held-same-\(UUID())")
        let resolver = RetireHeldLoads.gate(for: blocker)
        let firstOutcome = TestGate(), queued = TestGate()
        queued.open()
        defer { resolver.open(); firstOutcome.open() }
        await adapter.installHolds(HoldRegistry()
            .on(.keeperJoinOutcome, arrival: 1) { await firstOutcome.arrive() }
            .on(.membershipQueued) { await queued.arrive() }
            .hook)

        let first = startDirect(adapter, session, player: "first", client: client)
        try #require(await firstOutcome.waitForArrivals(1))
        let running = startDirect(adapter, blocker, player: "blocker", client: ClientID("blocker"))
        try #require(await resolver.waitForArrivals(1))
        // The session's second start waits behind the blocker; then its first end is queued.
        let second = startDirect(adapter, session, player: "second", client: client)
        try #require(await queued.waitForArrivals(3))
        try #require(await adapter.joinBookkeepingForTesting(session).expectedAdmission)
        firstOutcome.open()
        try #require(await queued.waitForArrivals(4))
        resolver.open()

        #expect(try await first.value != nil)
        #expect(try await second.value == nil, "the end overtook its own session's earlier-queued second start")
        _ = try await running.value
        await adapter.onDisconnect(sessionID: session, clientID: client)
        #expect(await land.keeper.entrySession(for: PlayerID("first")) == nil, "the disconnect left the first player's entry in the keeper")
        await land.keeper.forceShutdown()
    }

    /// Two ends waiting behind a running start run in the order they were queued (from a
    /// second reader's probe on #1196). The second end's registration is held; by then only
    /// the first end has removed its record.
    @Test("Two queued join ends run in the order they entered the membership queue")
    func queuedJoinEndsKeepTheirOrder() async throws {
        let (_, _, manager) = try await retireRouter(disableBudget: true)
        let land = try await canJoinLand(manager)
        let adapter = land.transportAdapter
        let a = SessionID("ends-a-\(UUID())"), b = SessionID("ends-b-\(UUID())")
        let blocker = SessionID("held-ends-\(UUID())")
        let resolver = RetireHeldLoads.gate(for: blocker)
        let aOutcome = TestGate(), bOutcome = TestGate(), queued = TestGate(), secondRegistration = TestGate()
        queued.open()
        defer { aOutcome.open(); bOutcome.open(); resolver.open(); secondRegistration.open() }
        await adapter.installHolds(HoldRegistry()
            .on(.keeperJoinOutcome, arrival: 1) { await aOutcome.arrive() }
            .on(.keeperJoinOutcome, arrival: 2) { await bOutcome.arrive() }
            .on(.membershipQueued) { await queued.arrive() }
            .on(.registrationGeneration, arrival: 2) { await secondRegistration.arrive() }
            .hook)

        let first = startDirect(adapter, a, player: "a", client: ClientID("a"))
        try #require(await aOutcome.waitForArrivals(1))
        let second = startDirect(adapter, b, player: "b", client: ClientID("b"))
        try #require(await bOutcome.waitForArrivals(1))
        let running = startDirect(adapter, blocker, player: "blocker", client: ClientID("blocker"))
        try #require(await resolver.waitForArrivals(1))
        // A's end, then B's end, both behind the blocker's running start.
        aOutcome.open()
        try #require(await queued.waitForArrivals(4))
        bOutcome.open()
        try #require(await queued.waitForArrivals(5))
        resolver.open()

        try #require(await secondRegistration.waitForArrivals(1))
        #expect(await !adapter.joinBookkeepingForTesting(a).expectedAdmission, "the later-queued end ran before the earlier-queued end")
        #expect(await adapter.joinBookkeepingForTesting(b).expectedAdmission)
        secondRegistration.open()
        _ = try await first.value
        _ = try await second.value
        _ = try await running.value
        await land.keeper.forceShutdown()
    }
}
