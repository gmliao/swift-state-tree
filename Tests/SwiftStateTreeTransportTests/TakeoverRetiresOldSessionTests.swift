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
import SwiftStateTurnsTesting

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
    // Off, the router passes no deadline, so a routed land's adapter would fall back to the
    // environment's budget for its flip wait: a land built here (`canJoinLand`) turns that off
    // too. A routed first join builds its land inside the join, so its flip wait keeps the
    // default; it is short only on a stalled runner.
    if disableBudget { await router.setJoinTimeoutForTesting(.zero) }
    await transport.setDelegate(router)
    return (transport, router, manager)
}

// Its tests hold resolvers behind gates and are about order; its budget tests use the router's
// join budget, not the resolver deadline, so both resolver deadlines are off (#1254).
@Suite("A takeover retires the old session at the kick (#1097 step 6)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct TakeoverRetiresOldSessionTests {
    /// The order is forced, not observed: the new session's OnJoin resolver is held, so its join
    /// can't go on. At that hold the old session is already retired (the kick's step did it):
    /// its socket's close is logged, the player has no session, and the new socket has no reply.
    @Test("A takeover that succeeds: the old session is retired before the join goes on (closed once, no member, no reply yet), and the new one then joins")
    func successfulTakeover() async throws {
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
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
        await container.transportAdapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // the takeover's flip wait: no wall-clock deadline (the router passes none)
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
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        let log = EventLog()
        let old = SessionID("s-old"), bad = SessionID("bad-new")
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        #expect(await log.waitFor("old join ok"))
        let landID = try #require(await router.getBoundLandID(for: old))
        let container = try #require(await manager.getLand(landID: landID))
        await container.transportAdapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // the takeover's flip wait: no wall-clock deadline (the router passes none)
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

    /// #1414: a land failure posted while the takeover join's `.join` step runs (here from the
    /// step's probe at the takeover's intake; in production from the adapter's own thread) is
    /// taken by that step, so the takeovers it filed belong to a failed land: the old session
    /// isn't retired (no `superseded` close; the failure's teardown closes it), and its OnLeave
    /// doesn't run.
    @Test("#1414: a land failure taken in a takeover join's intake step: the old session isn't retired and its OnLeave doesn't run")
    func failureInTakeoverIntakeRetiresNothing() async throws {
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        let log = EventLog()
        let old = SessionID("s-old"), new = SessionID("s-new-\(UUID().uuidString)")
        await transport.handleConnection(sessionID: old, connection: RetireConnection("old", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: old, data: retireJoin("join-old"))
        #expect(await log.waitFor("old join ok"))
        let landID = try #require(await router.getBoundLandID(for: old))
        let container = try #require(await manager.getLand(landID: landID))
        await container.transportAdapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // the takeover's flip wait: no wall-clock deadline (the router passes none)
        let keeper = container.keeper
        let probes = EventLog()
        await keeper.setInTurnProbeForTesting { [weak keeper] label in
            probes.append(label)
            if label == "join-takeover-intake" {
                keeper?.notePendingFailure(LandFailure(kind: .syncPlan, detail: "retire-1414", position: LandFailurePosition(stage: .syncPhase)))
            }
        }

        await transport.handleConnection(sessionID: new, connection: RetireConnection("new", log), authInfo: retireToken)
        await transport.handleIncomingMessage(sessionID: new, data: retireJoin("join-new"))
        #expect(await log.waitFor { $0.contains { $0.hasPrefix("new error") || $0 == "new join failed" } }, "the takeover join was never answered: \(log.events)")
        #expect(await log.waitFor { $0.contains { $0.hasPrefix("old close") } }, "the failed land never closed the old socket: \(log.events)")
        // The premise: the takeovers were driven after the failure was taken.
        #expect(probes.events.contains("join-takeovers-driven failed=true"), "premise: \(probes.events)")
        #expect(keeper.failure != nil, "control: the land failed")
        let events = log.events
        #expect(!events.contains("old close \(SessionClose.Code.superseded)"), "the old session was retired on a failed land: \(events)")
        #expect(await keeper.currentState().players == [PlayerID("p1"): old.rawValue], "the old session's OnLeave ran on a failed land")
    }

    /// Reusing a session ID across connections isn't a supported reconnect, and the stock
    /// transport doesn't let a routed join reach it: a connection whose ID is still held is
    /// closed at connect. The adapter's own guard for a transport that does reuse an ID is
    /// `SupersedeCloseOrderTests.reusedSessionIDKeepsTheJoiningConnection`.
    @Test("A connection that reuses a held session ID is refused at connect: the first session keeps the player")
    func reusedSessionIDIsRefusedAtConnect() async throws {
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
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
    if keeper.testPort.isTickLand {
        try await joinSteppingTicks(keeper) { await transport.handleIncomingMessage(sessionID: session, data: data) }
    } else {
        await transport.handleIncomingMessage(sessionID: session, data: data)
        await keeper.stepTickOnce()
    }
    return container
}

/// On the join flow a tick land's join commits at a tick (#954 5c): a stepper for the test to
/// step it, made before the join begins; nil on a tickless land. The join is named by its
/// session (#1154 D3): the keeper marks it through the harness seams when it takes it and when
/// it fixes its reply, so the stepper waits for that join, not for a count of every join.
private func joinTickStepper<State: StateNodeProtocol>(_ keeper: LandKeeper<State>, session: SessionID) -> SessionJoinStepper<State>? {
    guard keeper.testPort.isTickLand else { return nil }
    let stepper = SessionJoinStepper(keeper: keeper, session: session)
    keeper.testPort.attach(KeeperHarnessSeams(
        joinTaken: { [taken = stepper.taken] in if $0 == session { taken.open() } },
        joinReplied: { [replied = stepper.replied] in if $0 == session { replied.open() } }))
    return stepper
}

/// Steps a keeper's ticks at settled points until the keeper replied to one session's join.
private struct SessionJoinStepper<State: StateNodeProtocol>: Sendable {
    let keeper: LandKeeper<State>
    let session: SessionID
    let taken = HarnessGate()
    let replied = HarnessGate()

    /// Waits for the join to reach the keeper, then settles and steps a tick until the keeper
    /// replied to it, at most `maxTicks`.
    func step(maxTicks: Int = 8) async throws {
        let giveUp: @Sendable () async -> Void = { try? await safeTaskSleep(for: testHangBound) }
        guard await taken.wait(giveUp: giveUp) else { throw HarnessFailure("\(session)'s join never reached the keeper") }
        for _ in 0 ... maxTicks {
            let outcome = await keeper.testPort.settle(within: testHangBound)
            guard outcome == .settled else { throw HarnessFailure("the land answered \(outcome) instead of settling") }
            if replied.isOpen { return }
            await keeper.stepTickOnce() // keeper-entry: allow the session-marked stepper (#1154 D3)
        }
        throw HarnessFailure("\(session)'s join wasn't answered after \(maxTicks) tick(s)")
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
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // about order: no wall-clock flip deadline
        await keeper.awaitInitialization()
        // The flip held (#546 B3-3d 1c-2b): the first join flips in its OnJoin turn otherwise,
        // and this row retires it before its flip.
        await adapter.setJoinFlipHeldForTesting(true)
        let old = SessionID("first"), replacement = SessionID("held-replacement-\(UUID().uuidString)")
        let atRecord = TestGate(), atLoad = RetireHeldLoads.gate(for: replacement)
        defer { atRecord.open(); atLoad.open() }
        await keeper.installHolds(HoldRegistry.at(.turnRecord) { await atRecord.arrive() })
        let player = PlayerSession(playerID: "p", isVerified: true)
        await adapter.onConnect(sessionID: old, clientID: ClientID("c-first"))
        // The first join: admitted in its step, its return parked at the turn's record.
        let firstJoin = Task {
            try await adapter.performJoin( // keeper-entry: allow the row's in-turn join
                playerSession: player, clientID: ClientID("c-first"), sessionID: old, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "retire-returning"))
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
        // The first join ends superseded, the in-turn join's answer for a session a takeover retired
        // before its flip (#1333: the builder-less join answered nil, the stale refusal, instead),
        // and its session was superseded once.
        guard case .failure(let error) = first, case .superseded? = error as? JoinFlipError else {
            Issue.record("the returning join didn't end superseded: \(first)")
            return
        }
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
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // the later joins' flip wait: no wall-clock deadline (the router passes none)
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
        let otherStepper = joinTickStepper(keeper, session: other)
        let otherJoin = Task { await transport.handleIncomingMessage(sessionID: other, data: queueJoin("join-other", playerID: "p2")) }
        let joinWaitsForTick = keeper.testPort.isTickLand
        if let otherStepper {
            // The adapter's lane let p2's join through to the keeper while the takeover waits
            // (its intake mark, #1154 D3); the keeper holds it for the land's next tick, as any join.
            #expect(await otherStepper.taken.wait(giveUp: { try? await safeTaskSleep(for: testHangBound) }), "p2's join waited behind the parked takeover")
            #expect(await keeper.testPort.settle(within: testHangBound) == .settled)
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
        // These rows are about order, not the join budget: the flip wait has no wall-clock
        // deadline, so a stalled runner can't end a held join (Notes/solutions/2026-11-17).
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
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

    @Test("A teardown between the keeper's admission and the join's end: the join is answered the land's closing, and nothing is registered", arguments: [false, true])
    func teardownStateTwo(beforeDecide: Bool) async throws {
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("teardown"), client = ClientID("c"), player = PlayerID("p")
        // A live connection, so the in-step bind writes the mapped generation the end's undo
        // removes (Review on #1564 round 1: the teardown's exit).
        await transport.handleConnection(sessionID: id, connection: RetireConnection("teardown", EventLog()))
        let generation = try #require(await transport.connectionGeneration(for: id))
        let returned = TestGate()
        defer { returned.open() }
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it admitted and unflipped when the teardown comes.
        await adapter.setJoinFlipHeldForTesting(true)
        // Held after the end's decide (`.joinAnswerStep`: the teardown meets the bind's
        // ticket check) or before it (`.keeperJoinOutcome`: the decide meets it).
        await adapter.installHolds(HoldRegistry.at(beforeDecide ? .keeperJoinOutcome : .joinAnswerStep) { await returned.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: generation, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        try #require(await returned.waitForArrivals(1))
        try #require(await adapter.isJoining(id), "control: the held flip keeps the join unflipped")
        try #require(await adapter.connectionGenerations[id] != nil, "control: the in-step bind wrote the connection's generation")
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
        // The in-step bind's generation is undone at the end's ticket-ended exit (the not-flipped
        // branch; mini's M-2b-undo survivor on #1564): the teardown ends no session state.
        #expect(await adapter.connectionGenerations[id] == nil, "the in-step bind's generation outlived the ended admission")
        #expect(await !adapter.joinEndStateForTesting(id).waiter, "the end item read the waiter's failure and left the waiter behind")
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
                                        sessionID: id, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
        try #require(await queued.waitForArrivals(1))
        #expect(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        // The second join is answered while the first is still in flight (held in its CanJoin):
        // since #546 B3-3d D1 (1c-2d) the second start only queues on the session's lane, so a
        // first join that completed before it would refuse it differently (`.alreadyJoined`;
        // the implicit-order sweep's delay at the start, #1596).
        let second = try await direct.value
        gate.open()
        await routed.value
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

    /// Staged at both holds: `.keeperJoinOutcome` is the window a close really lands in (between
    /// the keeper's admitting step and the end item, an await in production);
    /// `.joinAnswerStep` is inside the end item, where production passes straight through.
    @Test("A final-frame close between the keeper's admission and the join's registration: the session isn't registered",
          arguments: [TransportAdapterHoldPoint.keeperJoinOutcome, .joinAnswerStep])
    func finalFrameClose(at point: TransportAdapterHoldPoint) async throws {
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("final-frame-\(point)"), player = PlayerID("p"), returned = TestGate()
        defer { returned.open() }
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it unflipped when the close comes, the order this row tests.
        await adapter.setJoinFlipHeldForTesting(true)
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
        // The leave by generation is an owed call of the join's answer: wait for it before reading the keeper.
        try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
        #expect(await keeper.entrySession(for: player) == nil, "the closed admission's entry stayed in the keeper")
        await keeper.forceShutdown()
    }

    /// #546 B3-3d 1c-1, Codex M1: the router's off-actor `removeSession` ends an attempt after the
    /// keeper read its flag clear and inserted, before the in-step admission. The admission
    /// refuses it (`advance(to: .admitted)` fails), and the join's end must not admit it through
    /// its fallback (`joinEndAdmit`), which read only the entry and `isLive`: the disconnect that
    /// sets `left` is a separate Task the router forwards later. Expect no admission, no
    /// membership, and the inserted entry left by its generation.
    @Test("An attempt ended between the keeper's insert and the in-step admission isn't admitted by the join's end")
    func endedBetweenInsertAndAdmissionIsNotAdmitted() async throws {
        let (keeper, adapter, _) = await direct()
        let id = SessionID("ended-after-insert"), player = PlayerID("p")
        let attemptEnd = JoinAttemptEnd()
        // In the insert's step, before the in-step admission: as `LandRouter.removeSession`
        // does, off the adapter's actor, before its disconnect's forwarded Task runs.
        keeper.testPort.attach(KeeperHarnessSeams(resolverDeadlinesOff: true, joinInserted: { session in
            if session == id { attemptEnd.markEnded() }
        }))
        let staleBefore = await adapter.staleJoinAttemptsRefused
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, connectionGeneration: nil,
                                        joinResponse: { _, _ in Data() }, joinAttempt: 1, joinDeadline: nil, attemptEnd: attemptEnd)
        }
        let ended = await withinHangBound { _ = try? await join.value }
        #expect(ended, "the join never ended")
        #expect(attemptEnd.isInserted, "the premise: the keeper inserted before the attempt ended")
        #expect(await adapter.membershipSessionIDs(for: player).isEmpty, "the ended attempt was admitted")
        #expect(await !adapter.isJoined(sessionID: id))
        #expect(await adapter.staleJoinAttemptsRefused == staleBefore + 1, "the end didn't refuse it as stale")
        #expect(await keeper.entrySession(for: player) == nil, "the inserted entry stayed in the keeper")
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
        // The voided join's outcome is held before its end item until the timer is back in
        // the router: otherwise the handler could record its answer first, and the timer would
        // answer it instead of leaving it.
        await land.transportAdapter.installHolds(HoldRegistry.at(.keeperJoinOutcome) { await outcome.arrive() })
        try #require(await expiry.waitForArrivals(1))
        expiry.open()
        try #require(await returned.waitForArrivals(1), "the budget's timer didn't leave the answer to the handler")
        // The void's wake, witnessed directly (Review on #1541): requested once, by the expiry.
        try #require(land.keeper.testPort.voidWakeRequests == 1, "the expiry didn't wake the keeper")
        #expect(land.keeper.testPort.joinTaskCancels == 0, "the expiry cancelled the join's task")
        returned.open()
        outcome.open()
        // The timer has returned: it voided the join in the keeper (the flag and the void's
        // wake, no cancel), and the join's handler answers the timeout once the voided join's end
        // item has run. No tick is stepped: the wake is the only progress (#546 B3-3d 1c-1).
        #expect(await withinHangBound { await join.value }, "the voided join waited for the tick")
        #expect(await log.waitFor("new close"), "\(log.events)")
        await land.transportAdapter.waitForOutboundIdleForTesting()
        #expect(log.events.filter { $0.hasPrefix("new error") || $0.hasPrefix("new close") } == ["new error JOIN_DENIED", "new close"], "\(log.events)")
        #expect(metrics.snapshot[.admission] == 1)
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        await transport.handleDisconnection(sessionID: id)
        await land.keeper.forceShutdown()
        #expect(await withinHangBound { await join.value }, "the join never ended")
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
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // about order: no wall-clock flip deadline
        await keeper.awaitInitialization()
        let id = SessionID("ceiling")
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it unflipped when the close comes, the order this row tests.
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await returned.arrive() })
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

    /// The teardown's ticket end against a join's answer, the decision placed by a hold (#546
    /// B3-3d 1c-2c: the join's end is its answer's decision, which runs when the answer's mail
    /// is stepped; the keeper's `.turnRecord` this row held comes after the commit point, so the
    /// decision could run before the teardown).
    /// - The teardown before the decision (`.joinAnswerStep`): the ticket is ended and the
    ///   teardown failed the waiter, so the join is answered the land's closing, nothing is
    ///   registered on the transport and the entry is left.
    /// - After a bound decision, before its owed commit (`.registrationBound`): the join was
    ///   answered bound, the commit registers the mapping, and the waiter carries the land's
    ///   closing; the session stays bound, consistently with the adapter's membership, until
    ///   the land's removal closes it.
    @Test("A teardown against a join's answer: before the decision nothing is registered; after a bound decision the commit lands and the flip answers landClosed", arguments: [true, false])
    func teardownBeforeEndCheck(beforeTheDecision: Bool) async throws {
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("before-end-\(beforeTheDecision)"), player = PlayerID("p"), held = TestGate()
        defer { held.open() }
        await transport.handleConnection(sessionID: id, connection: RetireConnection("joiner", EventLog()))
        // The flip held (#546 B3-3d 1c-2b): the tickless join flips in its OnJoin turn's sync
        // phase otherwise, before the teardown.
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.installHolds(HoldRegistry.at(beforeTheDecision ? .joinAnswerStep : .registrationBound) { await held.arrive() })
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound),
                joinAttempt: 1)
        }
        try #require(await held.waitForArrivals(1))
        try #require(await transport.playerSessionsForTesting(player).isEmpty)
        await adapter.endSessionTicketsForTeardown()
        #expect(await adapter.sessionTicketForTesting(id) == nil)
        held.open()
        if beforeTheDecision {
            await #expect(throws: JoinFlipError.landClosed) { _ = try await join.value }
            await adapter.waitForJoinAnswerOwedIdleForTesting()
            #expect(await transport.playerSessionsForTesting(player).isEmpty, "a join answered landClosed was registered")
            #expect(await keeper.entrySession(for: player) == nil, "the closed join's entry stayed")
        } else {
            #expect(try await join.value?.playerID == player)
            await adapter.waitForJoinAnswerOwedIdleForTesting()
            #expect(await transport.playerSessionsForTesting(player) == [id])
            await #expect(throws: JoinFlipError.landClosed) { try await adapter.awaitJoined(sessionID: id) }
        }
        await keeper.forceShutdown()
    }


    @Test("A close outside the membership queue after the keeper's admission: the join's end undoes the admission and leaves its entry", arguments: ["failure", "final-ended"])
    func stateTwoClose(site: String) async throws {
        let (keeper, adapter, transport) = await direct(recording: true, tick: true)
        let id = SessionID("" + site), player = PlayerID("p"), client = ClientID("c"), gate = TestGate()
        defer { gate.open() }
        // A live connection on the transport: the start maps it before the keeper's join, and a
        // start whose connection the transport's ledger says ended runs none (#546 B3-3d 1c-2a).
        await transport.handleConnection(sessionID: id, connection: RetireConnection(site, EventLog()))
        let generation = try #require(await transport.connectionGeneration(for: id))
        if site == "final-ended" {
            // Leave an old tombstone under an ID with no registered generation.
            await adapter.onDisconnect(sessionID: id, clientID: client)
        }
        // The flip held (#546 B3-3d 1c-2b): only a held flip keeps the in-step-registered join
        // admitted and unflipped when the close comes.
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await gate.arrive() })
        let stepper = joinTickStepper(keeper, session: id)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: generation,
                                        joinResponse: { _, _ in Data() }, joinAttempt: site == "final-ended" ? nil : 1)
        }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step()
        try #require(await gate.waitForArrivals(1))
        try #require(await adapter.isJoining(id), "control: the held flip keeps the join unflipped")
        switch site {
        case "failure":
            // Exercise the adapter fallback, not the real keeper drain.
            await adapter.closeSessionsForLandFailure(
                LandFailure(kind: .syncPlan, detail: "review", position: .init(tickId: 0, stage: .syncPhase)))
        default:
            await adapter.sendFinalFrameAndClose(Data(), kind: .text, to: id, generation: generation)
        }
        #expect(await adapter.joinEndStateForTesting(id).ended)
        gate.open()
        let outcome = try await join.value
        #expect(outcome == nil)
        // The leave by generation is an owed call of the join's answer: wait for it before reading the keeper.
        try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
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
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await returned.arrive() })
        let stepper = joinTickStepper(keeper, session: id)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client,
                                        sessionID: id, authInfo: nil, connectionGeneration: generation,
                                        joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step()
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
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it unflipped while the end's bind runs; the teardown then comes first.
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await gate.arrive() })
        let stepper = joinTickStepper(keeper, session: id)
        let join = Task {
            try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: ClientID("c"),
                                        sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }, joinAttempt: 1)
        }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step()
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
        // The flip held (#546 B3-3d 1c-2b): the teardown comes before the flip, as it did when
        // the registration came after the admission's step.
        await adapter.setJoinFlipHeldForTesting(true)
        let original = JoinErrorConnection(), replacement = JoinErrorConnection()
        await transport.handleConnection(sessionID: id, connection: original, authInfo: retireToken)
        let generation = try #require(await transport.connectionGeneration(for: id))
        let registration = TestGate(), sending = TestGate()
        defer { registration.open(); sending.open() }
        // The teardown ends the admission's ticket before the join's end registers it (the
        // admission then throws the flip waiter's failure), or during the registration's
        // transport call (the admission returns, and the flip's waiter answers).
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await registration.arrive() })
        // The answer is held after the router read the connection it is for, before the send.
        await router.installHolds(HoldRegistry.at(.flipFailed) { await sending.arrive() })
        let stepper = joinTickStepper(container.keeper, session: id)
        let join = Task { await transport.handleIncomingMessage(sessionID: id, data: retireJoin("land-closed-request")) }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step()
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

    /// A `registerSession` for another player while the session's join is open (#546 B3-3d
    /// 1c-2c: the join's end is the answer's decision, which runs when the answer's mail is
    /// stepped). The answer is held before its post, and the row places the registration on
    /// each side of the decision:
    /// - before it: the registration finds the open attempt and is refused as stale; the
    ///   session stays the player it joined as;
    /// - after it: the session is joined, and a registration for another player rebinds it, as
    ///   `registerSession` documents (outside its contract: one player per session).
    /// The old entry is the host's to clean up either way.
    @Test("A registerSession for another player: refused before the join's decision, rebinds after it", arguments: [true, false])
    func registerOnMainRebinds(beforeTheDecision: Bool) async throws {
        let (keeper, adapter, _) = await direct(tick: true)
        let id = SessionID("rebind"), client = ClientID("c"), p = PlayerID("p"), q = PlayerID("q")
        let end = TestGate(), queued = TestGate()
        defer { end.open(); queued.open() }
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await end.arrive() })
        let stepper = joinTickStepper(keeper, session: id)
        let join = Task { try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }
        ) }
        // On the join flow the tick land's join commits at a tick nobody steps: step it.
        try await stepper?.step()
        try #require(await end.waitForArrivals(1))
        #expect(await adapter.membershipSessionIDs(for: p) == [id])
        if beforeTheDecision {
            await adapter.registerSession(sessionID: id, clientID: client, playerID: q, authInfo: nil)
            end.open()
            _ = try #require(try await join.value)
            #expect(await adapter.staleRegistrationRefusals == 1, "the registration before the decision wasn't refused")
            #expect(await adapter.membershipSessionIDs(for: p) == [id])
            #expect(await adapter.membershipSessionIDs(for: q).isEmpty)
        } else {
            end.open()
            _ = try #require(try await join.value)
            await adapter.waitForJoinAnswerOwedIdleForTesting()
            await adapter.registerSession(sessionID: id, clientID: client, playerID: q, authInfo: nil)
            #expect(await adapter.staleRegistrationRefusals == 0)
            #expect(await adapter.membershipSessionIDs(for: q) == [id], "the registration after the decision didn't rebind")
            #expect(await adapter.membershipSessionIDs(for: p).isEmpty)
        }
        #expect(await keeper.entrySession(for: p) != nil, "the old entry is the host's to clean up")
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
        let stepper = joinTickStepper(keeper, session: id)
        let join = Task { try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil, joinResponse: { _, _ in Data() }
        ) }
        // On the join flow the tick land's join commits at a tick nobody steps: an admitted
        // join's is stepped now, a held one's once its resolver is released.
        if admitted { try await stepper?.step() }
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
        if !admitted { try await stepper?.step() }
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
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // about order: no wall-clock flip deadline
        await keeper.awaitInitialization()
        let id = SessionID("leave-\(UUID())"), client = ClientID("actual"), p = PlayerID("p")
        let load = RetireHeldLoads.gate(for: id), facade = TestGate(), done = TestGate()
        defer { load.open(); facade.open(); done.open() }
        done.open()
        // On the join flow the tick land's join commits at a tick: the stepper's tick stands for
        // the one the drive path steps after the join.
        if keeper.testPort.isTickLand {
            let joined = try #require(try await joinSteppingTicks(keeper) {
                try await adapter.admitJoin(playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
            })
            #expect(joined.completedInTurn, "the join took the not-in-turn path")
        } else {
            let joined = try #require(try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p"), clientID: client, sessionID: id, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound)))
            #expect(joined.completedInTurn, "the join took the not-in-turn path")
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
        let joined = try #require(try await adapter.admitJoin(
            playerSession: session, clientID: client, sessionID: id, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound)))
        #expect(joined.completedInTurn, "the join took the not-in-turn path")
        let old = try #require(await keeper.entrySession(for: PlayerID("p"))?.generation)
        let facade = TestGate()
        defer { facade.open() }
        await keeper.installHolds { point in if point == .leave { await facade.arrive() } }
        let leave = Task { try await keeper.leaveEntry(playerID: p, generation: old) }
        try #require(await facade.waitForArrivals(1))
        let replacement = try #require(try await adapter.admitJoin(
            playerSession: session, clientID: replacementClient, sessionID: replacementID, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound)))
        #expect(replacement.completedInTurn, "the replacement took the not-in-turn path")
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
        await adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil) // about order: no wall-clock flip deadline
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
        if !keeper.testPort.isTickLand { try #require(joiningBefore) }
        let g = try #require(await keeper.entrySession(for: p)?.generation)
        let admittedTicket = try #require(await adapter.sessionTicketForTesting(id))
        let intake = TestGate()
        defer { intake.open() }
        await keeper.installHolds { point in if point == .join { await intake.arrive() } }
        let stepper = joinTickStepper(keeper, session: id)
        let rejoin = Task { try await adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p", isVerified: true),
            clientID: client, sessionID: id, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound)) }
        try #require(await intake.waitForArrivals(1))
        try #require(await adapter.joinBookkeepingForTesting(id).expectedAdmission)
        try #require(await adapter.getPlayerSlot(for: p) != nil)
        intake.open()
        // On the join flow the refusal is answered at the tick the join would commit at.
        try await stepper?.step()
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
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it unflipped between its admission and its end, the window this row
        // tests.
        await adapter.setJoinFlipHeldForTesting(true)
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
                                                   authInfo: nil, joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound),
                joinAttempt: 1)
        #expect(admitted != nil, "an older attempt was refused as stale against an attempt whose session had left")
        #expect(admitted?.completedInTurn == true, "the older attempt took the not-in-turn path")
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
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it unflipped between its admission and its end, the window this row
        // tests.
        await adapter.setJoinFlipHeldForTesting(true)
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
        // The hold lifted without a sync turn: the second join's step retires the first before
        // its sync phase, which then flips only the second.
        await adapter.setJoinFlipHeldForTesting(false, requestingSync: false)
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
        let (keeper, adapter, transport) = await direct()
        let id = SessionID("older-late"), client = ClientID("c"), outcome = TestGate()
        defer { outcome.open() }
        // Connection 2 is the transport's live one: the start maps it before the keeper's join
        // (#546 B3-3d 1c-2a). The transport has no delegate here, so the adapter hears only the
        // calls below.
        await transport.handleConnection(sessionID: id, connection: RetireConnection("first", EventLog()))
        await transport.handleDisconnection(sessionID: id)
        await transport.handleConnection(sessionID: id, connection: RetireConnection("second", EventLog()))
        try #require(await transport.connectionGeneration(for: id) == 2)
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
        // The flip held (#546 B3-3d 1c-2b): the close comes between the admission and the flip.
        // After a flip the close answers nothing more (`JoinFlipBeforeCommitTests`).
        await adapter.setJoinFlipHeldForTesting(true)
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
        // The leave by generation is an owed call of the join's answer: wait for it before reading the keeper.
        try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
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
        // r29d (#546 B3-3d 1c, rev 12–13): the outcome is published to the attempt before the
        // budget's expiry reads it. Red until the completion advances the stage.
        let stage = await adapter.joinAttemptStage(id)
        #expect(stage == .outcomeReceived, "the stage at the hold: \(String(describing: stage))")
        // The budget ends now.
        expiry.open()
        try #require(await returned.waitForArrivals(1), "the budget's timer didn't leave the answer to the handler")
        returned.open()
        outcome.open()
        #expect(await withinHangBound { await join.value }, "the join never ended")
        #expect(await log.waitFor("new error JOIN_DENIED"), "\(log.events)")
        await adapter.waitForOutboundIdleForTesting()
        #expect(log.events.filter { $0.hasPrefix("new error") || $0.hasPrefix("new close") } == ["new error JOIN_DENIED"], "answered as the timeout, with its close: \(log.events)")
        #expect(metrics.snapshot[.admission] == 0, "a join that ended by its own cancellation was counted as an admission timeout")
        await land.keeper.forceShutdown()
    }
}

// MARK: - A join's decision against its session's other membership work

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
        // The router passes no deadline with its budget off, so the flip wait is turned off
        // here, not left to the environment's budget (Notes/solutions/2026-11-17).
        await land.transportAdapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        return land
    }

    /// A routed join's answer against its own session's disconnect, the decision placed by a hold
    /// (#546 B3-3d 1c-2c: the join's end is its answer's decision, which runs when the answer's
    /// mail is stepped, no lane item a disconnect queues ahead of; re-anchored in 1c-2d, Review
    /// M2 on #1596). A's answer is held before its post (`.joinAnswerStep`):
    /// - the disconnect before the decision (its forward done): the decision finds the binding
    ///   ended (cell 2), and A, flipped in its step (#546 B3-3d 1c-2b), answers the flip's own
    ///   success, not counted stale; the entry is left by its generation;
    /// - after it: A is bound, and its disconnect leaves it.
    /// Either way nothing of A stays. A gets a second disconnect item after its answer: the
    /// router's own (`handleJoinRequest` finds the attempt no longer current and undoes the
    /// admission by the attempt's generation, LandRouter), idempotent, so it changes nothing here.
    /// Before, this row read that second item as A's end, so it pinned no order.
    @Test("A routed join's answer and its own session's disconnect, in either order, leave nothing of the player", arguments: [true, false])
    func joinEndDoesntPassADisconnect(disconnectBeforeTheDecision: Bool) async throws {
        let (transport, router, manager) = try await retireRouter(disableBudget: true)
        let log = EventLog()
        let land = try await canJoinLand(manager)
        let adapter = land.transportAdapter
        let a = SessionID("order-a-\(UUID())"), pa = PlayerID("pa")
        let answer = TestGate(), forwarded = TestGate()
        forwarded.open()
        defer { answer.open() }
        await adapter.installHolds(HoldRegistry().on(.joinAnswerStep, arrival: 1) { await answer.arrive() }.hook)
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.disconnectForwarded) { await forwarded.arrive() }.hook)
        await transport.handleConnection(sessionID: a, connection: RetireConnection("a", log), authInfo: AuthenticatedInfo(playerID: "pa"))
        let joinA = Task { await transport.handleIncomingMessage(sessionID: a, data: queueJoin("join-a", playerID: "pa")) }
        try #require(await answer.waitForArrivals(1), "A's answer never reached its step")
        if disconnectBeforeTheDecision {
            await transport.handleDisconnection(sessionID: a)
            try #require(await forwarded.waitForArrivals(1), "A's disconnect was never forwarded")
            answer.open()
            await joinA.value
        } else {
            answer.open()
            await joinA.value
            await adapter.waitForJoinAnswerOwedIdleForTesting()
            try #require(await adapter.membershipSessionIDs(for: pa) == [a], "control: A is bound after its decision")
            await transport.handleDisconnection(sessionID: a)
            try #require(await forwarded.waitForArrivals(1), "A's disconnect was never forwarded")
        }
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        await router.waitForDisconnectForwardsForTesting()
        #expect(await adapter.staleJoinAttemptsRefused == 0, "A's flipped join was counted stale")
        #expect(await adapter.membershipSessionIDs(for: pa).isEmpty)
        #expect(await land.keeper.entrySession(for: pa) == nil)
        #expect(await adapter.getPlayerSlot(for: pa) == nil)
        await land.keeper.forceShutdown()
    }

    private func startDirect(
        _ adapter: TransportAdapter, _ session: SessionID, player: String, client: ClientID
    ) -> Task<TransportAdapter.JoinResult?, any Error> {
        Task {
            try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: player, isVerified: true),
                clientID: client, sessionID: session, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: await adapter.landIDForOutbound))
        }
    }

    /// A session's second direct join, against its first join's decision (from a second reader's
    /// probe on #1196). Since #546 B3-3d 1c-2c the first join's end is its answer's decision,
    /// which runs when the answer's mail is stepped, not a lane item behind the second start. So
    /// the row places the decision on each side of the second start, with the first answer held
    /// before its post (`.joinAnswerStep`):
    /// - before the decision: the second start finds the first attempt's record and is refused
    ///   (one attempt per session at a time), `nil`;
    /// - after it: the session is joined as the first player, and #1469's check refuses the
    ///   second as another player, `JoinError.alreadyJoined`.
    /// Either way the session isn't rebound, and its disconnect leaves the first player's entry.
    @Test("A direct second join of a session, before or after its first join's decision, is refused: the session isn't rebound, and its disconnect leaves the first player", arguments: [true, false])
    func joinEndDoesntPassItsOwnSessionsStart(secondBeforeTheDecision: Bool) async throws {
        let (_, _, manager) = try await retireRouter(disableBudget: true)
        let land = try await canJoinLand(manager)
        let adapter = land.transportAdapter
        let session = SessionID("same-\(UUID())"), client = ClientID("same")
        let firstAnswer = TestGate()
        defer { firstAnswer.open() }
        await adapter.installHolds(HoldRegistry().on(.joinAnswerStep, arrival: 1) { await firstAnswer.arrive() }.hook)

        let first = startDirect(adapter, session, player: "first", client: client)
        try #require(await firstAnswer.waitForArrivals(1))
        if secondBeforeTheDecision {
            let second = startDirect(adapter, session, player: "second", client: client)
            #expect(try await second.value == nil, "the second start wasn't refused while the first attempt was open")
            firstAnswer.open()
            #expect(try await first.value != nil)
        } else {
            firstAnswer.open()
            #expect(try await first.value != nil)
            let second = startDirect(adapter, session, player: "second", client: client)
            await #expect(throws: JoinError.alreadyJoined, "the joined session was rebound to another player") { _ = try await second.value }
        }
        await adapter.waitForJoinAnswerOwedIdleForTesting()
        await adapter.onDisconnect(sessionID: session, clientID: client)
        #expect(await land.keeper.entrySession(for: PlayerID("first")) == nil, "the disconnect left the first player's entry in the keeper")
        await land.keeper.forceShutdown()
    }

    /// Two join answers of different sessions decide independently, in whatever order their owed
    /// commands post (#546 B3-3d 1c-2c; it replaces the end items' queue-order row). Each answer
    /// is keyed by its attempt and its decision reads only its own session's records, so A's
    /// answer, held before its post, doesn't hold B's: B is decided and joined first, and A's
    /// later decision still joins A.
    @Test("Two join answers posted in reverse order are each decided on their own: the later join first, the earlier after it")
    func joinAnswersDecideIndependentlyOfPostOrder() async throws {
        let (_, _, manager) = try await retireRouter(disableBudget: true)
        let land = try await canJoinLand(manager)
        let adapter = land.transportAdapter
        let a = SessionID("rev-a-\(UUID())"), b = SessionID("rev-b-\(UUID())")
        let aAnswer = TestGate()
        defer { aAnswer.open() }
        await adapter.installHolds(HoldRegistry().on(.joinAnswerStep, arrival: 1) { await aAnswer.arrive() }.hook)

        let first = startDirect(adapter, a, player: "a", client: ClientID("a"))
        try #require(await aAnswer.waitForArrivals(1), "A's answer never reached its post")
        let second = startDirect(adapter, b, player: "b", client: ClientID("b"))
        #expect(try await second.value != nil, "B's answer waited for A's")
        #expect(await adapter.joinBookkeepingForTesting(a).expectedAdmission, "A was decided before its post")
        #expect(await adapter.membershipSessionIDs(for: PlayerID("b")) == [b])
        aAnswer.open()
        #expect(try await first.value != nil)
        #expect(await adapter.membershipSessionIDs(for: PlayerID("a")) == [a])
        await land.keeper.forceShutdown()
    }
}
