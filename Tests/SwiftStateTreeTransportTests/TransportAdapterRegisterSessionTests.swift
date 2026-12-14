// Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift
//
// The public `registerSession` follows the realtime adapter's rule, newest wins (#531): it runs
// in the membership queue, supersedes the player's older sessions, refuses a registration whose
// session the keeper's entry doesn't name, and records the connection generation under a ticket.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTurns

@StateNodeBuilder
struct RegisterSessionTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    @Sync(.broadcast)
    var leaves: Int = 0
    @Sync(.broadcast)
    var bumps: Int = 0
}

@Payload
struct RegisterSessionBumpResponse: ResponsePayload {
    let bumps: Int
}

@Payload
struct RegisterSessionBumpAction: ActionPayload {
    typealias Response = RegisterSessionBumpResponse
    let by: Int
}

/// Records closed sessions; `closeSignal` counts the closes as arrivals.
private actor RegisterSessionTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var closed: [SessionID] = []
    /// Each close with its code, reason and grace (`closeSession(_:)` alone drops them).
    private(set) var closeCodes: [SessionID: SessionClose] = [:]
    let closeSignal = TestGate()

    init() { closeSignal.open() }

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        closed.append(sessionID)
        closeCodes[sessionID] = close
        await closeSignal.arrive()
    }
    nonisolated var supportsCloseSession: Bool { true }
}

@PlainData
struct LeaveChainHoldOutput: ResolverOutput {}

/// Holds the OnLeave resolver of a session registered here (B3-1b's land-close case).
private enum LeaveChainHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

struct LeaveChainHoldResolver: ContextResolver {
    typealias Output = LeaveChainHoldOutput

    static func resolve(ctx: ResolverContext) async throws -> LeaveChainHoldOutput {
        if let gate = LeaveChainHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        return LeaveChainHoldOutput()
    }
}

private struct RegisterSessionFixture {
    /// The JoinResponse the fixture's in-turn joins send (#1333).
    static let joinResponse = testJoinResponseBuilder(landID: "register-session")

    let keeper: LandKeeper<RegisterSessionTestState>
    let adapter: TransportAdapter
    let transport: RegisterSessionTransport

    init(clock: (any TurnClock)? = nil) async {
        let definition = Land("register-session", using: RegisterSessionTestState.self) {
            AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
            Rules {
                OnJoin { state, _ in
                    state.joins += 1
                }
                OnLeave(resolvers: LeaveChainHoldResolver.self) { state, _, _ in
                    state.leaves += 1
                }
                HandleAction(RegisterSessionBumpAction.self) {
                    state, action, _ in
                    state.bumps += action.by
                    return RegisterSessionBumpResponse(bumps: state.bumps)
                }
            }
        }
        transport = RegisterSessionTransport()
        keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        if let clock {
            // As the convenience init does (no router), on the case's clock.
            adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "register-session",
                                       joinsThroughRouter: false, clock: clock)
        } else {
            adapter = TransportAdapter(
                keeper: keeper, transport: transport, landID: "register-session"
            )
        }
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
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

    /// A host's registration of a session it joined in the keeper.
    func register(_ session: SessionID, _ client: ClientID, as player: PlayerID, generation: UInt64? = nil) async {
        await adapter.onConnect(sessionID: session, clientID: client)
        await adapter.registerSession(
            sessionID: session, clientID: client, playerID: player, authInfo: nil, connectionGeneration: generation
        )
    }

    /// The library's join (the router's path): keeper join and admission in the membership queue.
    func libraryJoin(_ session: SessionID, _ client: ClientID, as player: PlayerID) async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        let result = try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client, sessionID: session, authInfo: nil,
            joinResponse: RegisterSessionFixture.joinResponse
        )
        _ = try #require(result)
    }

    /// A bump sent to the keeper as the client and session given. Throws when the keeper's
    /// sender check rejects it.
    func bump(as player: PlayerID, _ client: ClientID, _ session: SessionID) async throws {
        let envelope = ActionEnvelope(
            typeIdentifier: String(describing: RegisterSessionBumpAction.self),
            payload: AnyCodable(RegisterSessionBumpAction(by: 1))
        )
        _ = try await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
    }

    func entrySessionID(of player: PlayerID) async -> SessionID? {
        await keeper.entrySession(for: player)?.sessionID ?? nil
    }

    /// Waits for `count` closes, then returns the closed sessions.
    func closes(_ count: Int) async -> [SessionID]? {
        guard await transport.closeSignal.waitForArrivals(count) else { return nil }
        return await transport.closed
    }

    /// Installs adapter holds whose `.membershipQueued` arrivals pass an open gate, and returns
    /// the gate: its `waitForArrivals(n)` is the n-th membership operation queued since.
    func queuedSignal(on holds: HoldRegistry<TransportAdapterHoldPoint> = HoldRegistry()) async -> TestGate {
        let queued = TestGate()
        queued.open()
        holds.on(.membershipQueued) { await queued.arrive() }
        await adapter.installHolds(holds.hook)
        return queued
    }
}

@Suite("registerSession follows newest wins and the keeper's entry (#531)")
struct TransportAdapterRegisterSessionTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")
    let s3 = SessionID("s3"), c3 = ClientID("c3")

    @Test("A host's second keeper join and registration supersede the first session: one member, OnJoin twice, OnLeave once")
    func secondRegistrationSupersedes() async throws {
        let f = await RegisterSessionFixture()
        try await f.keeperJoin(s1, c1, as: player)
        await f.register(s1, c1, as: player)
        try await f.keeperJoin(s2, c2, as: player)
        await f.register(s2, c2, as: player)

        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
        #expect(await f.adapter.supersededSessionCount == 1)
        #expect(await f.adapter.staleRegistrationRefusals == 0)
        #expect(await f.closes(1) == [s1])
        #expect(await f.transport.closeCodes[s1] == SessionClose(code: 4017, reason: "logged in elsewhere", closeGrace: .milliseconds(500)),
                "the superseded session's close is 4017")
        // The supersede is adapter-only: OnJoin and OnLeave are the keeper joins' own.
        let state = await f.keeper.currentState()
        #expect(state.joins == 2 && state.leaves == 1)
        try await f.bump(as: player, c2, s2)
        #expect(await f.keeper.currentState().bumps == 1)
    }

    @Test("A registration without its own keeper join is refused while the entry names another session: OnJoin once, OnLeave zero")
    func registrationWithoutKeeperJoinRefused() async throws {
        let f = await RegisterSessionFixture()
        try await f.keeperJoin(s1, c1, as: player)
        await f.register(s1, c1, as: player)
        await f.register(s2, c2, as: player)

        #expect(await f.adapter.membershipSessionIDs(for: player) == [s1])
        #expect(await f.adapter.staleRegistrationRefusals == 1)
        #expect(await f.closes(1) == [s2])
        // A refusal is not a supersede: it stays a plain 1000 with no reason (#861).
        #expect(await f.transport.closeCodes[s2] == SessionClose(code: 1000))
        #expect(await f.transport.closeCodes[s2]?.reason == "")
        let state = await f.keeper.currentState()
        #expect(state.joins == 1 && state.leaves == 0)
    }

    @Test("A host registration that lost to a library join is refused: the adapter and the keeper both keep the newer session")
    func hostRegistrationLosingToLibraryJoinRefused() async throws {
        let f = await RegisterSessionFixture()
        // 1. The host joins S2 in the keeper and hasn't registered it yet.
        try await f.keeperJoin(s2, c2, as: player)
        // 2. The library joins S3 through the queue: the keeper and the adapter name S3.
        try await f.libraryJoin(s3, c3, as: player)
        #expect(await f.entrySessionID(of: player) == s3)
        // 3. The host registers S2.
        await f.register(s2, c2, as: player)

        #expect(await f.adapter.membershipSessionIDs(for: player) == [s3])
        #expect(await f.entrySessionID(of: player) == s3)
        #expect(await f.adapter.staleRegistrationRefusals == 1)
        #expect(await f.closes(1) == [s2])
        try await f.bump(as: player, c3, s3)
        #expect(await f.keeper.currentState().bumps == 1)
    }

    /// Review on #1269 (MF1): the read named another session (S1), then a keeper takeover made the
    /// registering session (S2) the player's entry before the check. The marks are checked
    /// before the mismatch: the stale read refuses as `.entryReplaced` and closes nothing, so the
    /// keeper's new owner keeps its connection.
    @Test("A stale read naming another session refuses without closing the keeper's new owner")
    func staleMismatchedReadDoesNotCloseNewKeeperOwner() async throws {
        let f = await RegisterSessionFixture()
        try await f.keeperJoin(s1, c1, as: player)
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }.hook)
        let registration = Task { () -> SessionRegistrationOutcome in
            await f.adapter.onConnect(sessionID: s2, clientID: c2)
            return await f.adapter.registerSession(sessionID: s2, clientID: c2, playerID: player, authInfo: nil)
        }
        #expect(await gate.waitForArrivals(1))
        // The read named S1; the host's keeper join of S2 takes the player over now.
        try await f.keeperJoin(s2, c2, as: player)
        gate.open()
        #expect(await registration.value == .refused(.entryReplaced))
        #expect(await f.entrySessionID(of: player) == s2)
        await f.adapter.waitForDetachedClosesForTesting()
        #expect(!(await f.transport.closed.contains(s2)), "the keeper's new owner was closed")
        #expect(await f.adapter.isConnected(sessionID: s2))
    }

    /// Row c (#546 B3-1): main bound S2 here, a transient mismatch the newer registration ended
    /// (S2 superseded and closed). Now the keeper's takeover retires S2's entry, which raises
    /// row c's mark, and S2's bind is refused: no transient binding. S2 isn't closed: the entry
    /// it read is gone, and its connection may be a newer entry's (a named differential).
    @Test("A keeper join after the registration's keeper read retires the entry it read: the bind is refused")
    func keeperJoinAfterTheReadIsTransient() async throws {
        let f = await RegisterSessionFixture()
        try await f.keeperJoin(s2, c2, as: player)

        let gate = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        holds.on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }
        await f.adapter.installHolds(holds.hook)
        let registration = Task { () -> SessionRegistrationOutcome in
            await f.adapter.onConnect(sessionID: s2, clientID: c2)
            return await f.adapter.registerSession(sessionID: s2, clientID: c2, playerID: player, authInfo: nil)
        }
        #expect(await gate.waitForArrivals(1))
        // The read returned S2's entry; the host's keeper join of S3 moves it now.
        try await f.keeperJoin(s3, c3, as: player)
        gate.open()
        // A typed refusal reaches the host, which may close S2 (Review's ruling 2).
        #expect(await registration.value == .refused(.entryReplaced))

        // No transient binding: S2's bind was refused by row c's mark.
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.isJoined(sessionID: s2) == false)
        #expect(await f.adapter.staleRegistrationRefusals == 1)
        #expect(await f.entrySessionID(of: player) == s3)

        // The host registers S3: its check passes, and both name S3. Nothing to supersede.
        await f.register(s3, c3, as: player)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s3])
        #expect(await f.entrySessionID(of: player) == s3)
        // S3's supersede doesn't touch the unbound S2: nothing is closed, and S2 is no session of
        // the player's, so nothing sent to the player reaches it.
        #expect(await f.transport.closed.isEmpty)
        #expect(await f.adapter.getSessions(for: player) == [s3])
        #expect(await f.adapter.isConnected(sessionID: s2))
        try await f.bump(as: player, c3, s3)
        #expect(await f.keeper.currentState().bumps == 1)
    }

    /// On the core `.join` fires at the facade, inside the adapter's queued join, before the
    /// join's checks; the rule here, the queue's order, doesn't need the checks (K2-3).
    @Test("A registration issued while a library join holds the membership queue runs after it")
    func registrationWaitsForQueuedJoin() async throws {
        let f = await RegisterSessionFixture()
        let joinGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.join) { await joinGate.arrive() })

        let join = Task { try await f.libraryJoin(s1, c1, as: player) }
        #expect(await joinGate.waitForArrivals(1))
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        let registration = Task { await f.register(s2, c2, as: player) }
        // The registration is queued behind the held join, so it can't have run.
        #expect(await queued.waitForArrivals(1))
        #expect(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead) == 0)
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)

        joinGate.open()
        try await join.value
        await registration.value
        // The registration ran after the join: the keeper's entry named S1, so S2 was refused.
        #expect(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead) == 1)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s1])
        #expect(await f.adapter.staleRegistrationRefusals == 1)
    }

    @Test("A registration issued while a disconnect holds the queue at keeper.leave runs after the leave")
    func registrationWaitsForQueuedDisconnect() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: player)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })

        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        let registration = Task { await f.register(s2, c2, as: player) }
        #expect(await queued.waitForArrivals(1))
        #expect(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead) == 0)

        leaveGate.open()
        await disconnect.value
        await registration.value
        // The leave removed the entry first, so the registration found none and registered S2.
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
        #expect(await f.adapter.staleRegistrationRefusals == 0)
    }

    @Test("A teardown during the registration's generation step leaves no generation for the session")
    func endedTicketDropsTheGenerationWrite() async throws {
        for teardown in [true, false] {
            let f = await RegisterSessionFixture()
            try await f.keeperJoin(s1, c1, as: player)
            let gate = TestGate()
            let holds = HoldRegistry<TransportAdapterHoldPoint>()
            holds.on(.registrationGeneration, arrival: 1) { await gate.arrive() }
            await f.adapter.installHolds(holds.hook)

            let registration = Task { await f.register(s1, c1, as: player, generation: 7) }
            #expect(await gate.waitForArrivals(1))
            // Ended without the queue, which the registration holds.
            if teardown { await f.adapter.endSessionTicketsForTeardown() }
            gate.open()
            await registration.value

            let generation = await f.adapter.connectionGenerations[s1]
            #expect(generation == (teardown ? nil : 7), "teardown: \(teardown)")
        }
    }

    @Test(
        "A teardown during the registration's keeper read: nothing is registered, refused or closed, and no generation comes back",
        arguments: [false, true]
    )
    func teardownDuringKeeperReadRegistersNothing(entryNamesAnother: Bool) async throws {
        let f = await RegisterSessionFixture()
        // The keeper's entry names S1 (registered) or S2 itself (would register).
        if entryNamesAnother {
            try await f.keeperJoin(s1, c1, as: player)
            await f.register(s1, c1, as: player)
        } else {
            try await f.keeperJoin(s2, c2, as: player)
        }
        let gate = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        // Installed after the setup: the first read is S2's.
        holds.on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }
        await f.adapter.installHolds(holds.hook)

        let registration = Task { await f.register(s2, c2, as: player, generation: 7) }
        #expect(await gate.waitForArrivals(1))
        // Outside the membership queue, which the registration holds.
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        await registration.value

        #expect(await f.adapter.membershipSessionIDs(for: player) == (entryNamesAnother ? [s1] : []))
        #expect(await f.adapter.connectionGenerations[s2] == nil)
        #expect(await f.adapter.staleRegistrationRefusals == 0)
        #expect(await f.adapter.supersededSessionCount == 0)
        #expect(await f.transport.closed.isEmpty)
    }

    @Test("Two queued registrations that rebind one session: the later one wins")
    func queuedRebindsLaterWins() async throws {
        let f = await RegisterSessionFixture()
        let p2 = PlayerID("p2"), p3 = PlayerID("p3")
        await f.register(s1, c1, as: player)
        let gate = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        holds.on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }
        let queued = await f.queuedSignal(on: holds)

        // Both are enqueued with the session's ticket; the first renews it when it rebinds.
        let toP2 = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: p2, authInfo: nil, connectionGeneration: 5)
        }
        #expect(await gate.waitForArrivals(1))
        let toP3 = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: p3, authInfo: nil, connectionGeneration: 6)
        }
        #expect(await queued.waitForArrivals(2))
        gate.open()
        await toP2.value
        await toP3.value

        #expect(await f.adapter.membershipSessionIDs(for: p3) == [s1])
        #expect(await f.adapter.membershipSessionIDs(for: p2).isEmpty)
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.connectionGenerations[s1] == 6)
    }

    @Test(
        "A refused registration doesn't end the ticket under a later one of the session queued with it; the last refused one ends it",
        arguments: [false, true]
    )
    func refusedRegistrationLeavesQueuedOneItsTicket(laterRefusedToo: Bool) async throws {
        let f = await RegisterSessionFixture()
        let p2 = PlayerID("p2")
        // The keeper's entry for `player` names S2, so S1's registration as `player` is refused.
        try await f.keeperJoin(s2, c2, as: player)
        if laterRefusedToo { try await f.keeperJoin(s3, c3, as: p2) }
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let gate = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        holds.on(.registrationAfterKeeperRead, arrival: 1) { await gate.arrive() }
        let queued = await f.queuedSignal(on: holds)

        // R1 issues S1's ticket at its enqueue; R2, queued behind it, holds the same ticket.
        let r1 = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: player, authInfo: nil, connectionGeneration: 5)
        }
        #expect(await gate.waitForArrivals(1))
        let r2 = Task {
            await f.adapter.registerSession(sessionID: s1, clientID: c1, playerID: p2, authInfo: nil, connectionGeneration: 6)
        }
        #expect(await queued.waitForArrivals(2))
        gate.open()
        await r1.value
        await r2.value

        if laterRefusedToo {
            #expect(await f.adapter.staleRegistrationRefusals == 2)
            #expect(await f.adapter.membershipSessionIDs(for: p2).isEmpty)
            #expect(await !f.adapter.hasSessionTicketForTesting(s1), "the last holder ends the ticket")
        } else {
            #expect(await f.adapter.staleRegistrationRefusals == 1)
            #expect(await f.adapter.membershipSessionIDs(for: p2) == [s1])
            #expect(await f.adapter.connectionGenerations[s1] == 6)
            #expect(await f.adapter.hasSessionTicketForTesting(s1))
        }
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
    }

    @Test("A disconnect issued during the registration waits for it, then removes the session")
    func disconnectWaitsForRegistration() async throws {
        let f = await RegisterSessionFixture()
        try await f.keeperJoin(s1, c1, as: player)
        let gate = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        holds.on(.registrationGeneration, arrival: 1) { await gate.arrive() }
        let queued = await f.queuedSignal(on: holds)
        let keeperHolds = HoldRegistry<LandKeeperHoldPoint>()
        await f.keeper.installHolds(keeperHolds.hook)

        let registration = Task { await f.register(s1, c1, as: player, generation: 7) }
        #expect(await gate.waitForArrivals(1))
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        // The second queued operation: the disconnect, behind the held registration.
        #expect(await queued.waitForArrivals(2))
        #expect(keeperHolds.arrivalCount(at: .leave) == 0)
        // Before the transport's answer nothing is bound yet (#546 B3-1, Review's condition 1: every
        // write of the binding follows the answer; on main the binding preceded this step).
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)

        gate.open()
        await registration.value
        await disconnect.value
        #expect(keeperHolds.arrivalCount(at: .leave) == 1)
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.connectionGenerations[s1] == nil)
        #expect(await f.keeper.playerCount() == 0)
    }
}

/// Records each close and each final frame with the connection generation it was for, as
/// "<session>@<generation or any>".
private actor GenerationRecordingTransport: Transport {
    var delegate: TransportDelegate?
    private(set) var closes: [String] = []
    private(set) var queuedCloses: [String] = []
    private(set) var frames: [String] = []
    let closeSignal = TestGate()
    let queuedCloseSignal = TestGate()

    init() {
        closeSignal.open()
        queuedCloseSignal.open()
    }

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    func sendSessionFrames(_ batch: [SessionFrame]) async {
        frames += batch.map { Self.label($0.sessionID, $0.connectionGeneration) }
    }
    func closeSession(_ sessionID: SessionID, with close: SessionClose, generation: UInt64?) async {
        closes.append(Self.label(sessionID, generation))
        await closeSignal.arrive()
    }
    func closeSessionAfterQueuedFrames(_ sessionID: SessionID, generation: UInt64?) async {
        queuedCloses.append(Self.label(sessionID, generation))
        await queuedCloseSignal.arrive()
    }
    nonisolated var supportsCloseSession: Bool { true }

    static func label(_ sessionID: SessionID, _ generation: UInt64?) -> String {
        "\(sessionID.rawValue)@\(generation.map(String.init) ?? "any")"
    }
}

@Suite("The adapter's delayed closes carry the connection they were decided for (#531)")
struct TransportAdapterGenerationCloseTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")
    let s3 = SessionID("s3"), c3 = ClientID("c3")

    private func makeAdapter() async -> (TransportAdapter, LandKeeper<RegisterSessionTestState>, GenerationRecordingTransport) {
        let definition = Land("generation-close", using: RegisterSessionTestState.self) { Rules {} }
        let transport = GenerationRecordingTransport()
        let keeper = LandKeeper(definition: definition, initialState: RegisterSessionTestState(), autoStartLoops: false)
        let adapter = TransportAdapter(keeper: keeper, transport: transport, landID: "generation-close")
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        return (adapter, keeper, transport)
    }

    private func keeperJoinAndRegister(
        _ adapter: TransportAdapter, _ keeper: LandKeeper<RegisterSessionTestState>,
        _ session: SessionID, _ client: ClientID, as player: PlayerID, generation: UInt64?, keeperJoin: Bool = true
    ) async throws {
        if keeperJoin {
            _ = try await keeper.join(
                session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                clientID: client, sessionID: session, services: LandServices()
            )
        }
        await adapter.onConnect(sessionID: session, clientID: client)
        await adapter.registerSession(sessionID: session, clientID: client, playerID: player, authInfo: nil, connectionGeneration: generation)
    }

    @Test("A superseded session is closed for its own connection generation")
    func supersededCloseCarriesGeneration() async throws {
        let (adapter, keeper, transport) = await makeAdapter()
        try await keeperJoinAndRegister(adapter, keeper, s1, c1, as: player, generation: 5)
        try await keeperJoinAndRegister(adapter, keeper, s2, c2, as: player, generation: 6)
        #expect(await transport.closeSignal.waitForArrivals(1))
        #expect(await transport.closes == ["s1@5"])
    }

    @Test("A refused registration is closed for the registration's generation; without one, by ID")
    func refusedRegistrationCloseCarriesGeneration() async throws {
        let (adapter, keeper, transport) = await makeAdapter()
        try await keeperJoinAndRegister(adapter, keeper, s1, c1, as: player, generation: 5)
        try await keeperJoinAndRegister(adapter, keeper, s2, c2, as: player, generation: 9, keeperJoin: false)
        try await keeperJoinAndRegister(adapter, keeper, s3, c3, as: player, generation: nil, keeperJoin: false)
        #expect(await transport.closeSignal.waitForArrivals(2))
        #expect(await Set(transport.closes) == ["s2@9", "s3@any"])
        #expect(await adapter.staleRegistrationRefusals == 2)
    }

    @Test("A join ended before admission sends its final frame and closes for the router's connection")
    func joinEndedBeforeAdmissionCarriesGeneration() async throws {
        let (adapter, _, transport) = await makeAdapter()
        let withFrame = SessionID("timed-out-frame"), withoutFrame = SessionID("timed-out")
        #expect(await adapter.endJoinBeforeAdmission(
            withFrame, finalFrame: EncodedFrame(data: Data("error".utf8), kind: .text), attemptEnd: JoinAttemptEnd(), connectionGeneration: 4
        ))
        #expect(await adapter.endJoinBeforeAdmission(
            withoutFrame, finalFrame: nil, attemptEnd: JoinAttemptEnd(), connectionGeneration: 8
        ))
        // The writer sends the frame, then the queued close behind it.
        #expect(await transport.queuedCloseSignal.waitForArrivals(1))
        #expect(await transport.frames == ["timed-out-frame@4"])
        #expect(await transport.closeSignal.waitForArrivals(1))
        #expect(await transport.queuedCloses == ["timed-out-frame@4"])
        #expect(await transport.closes == ["timed-out@8"])
    }
}

/// B3's gaps (#546, `Notes/plans/2026-12-10-b3-membership-on-the-core.md` §2.3), as red tests on
/// main: each asserts what B3's design gives, and fails while the gap is open. Not fixes.
@Suite("#546 B3 gaps: membership after an await")
struct B3MembershipGapTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")

    @Test("G3: a teardown during the join's transport registration answers no join result: the join throws landClosed")
    func g3TeardownDuringJoinRegistrationAnswersNoJoin() async throws {
        let f = await RegisterSessionFixture()
        let gate = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        holds.on(.registrationGeneration, arrival: 1) { await gate.arrive() }
        await f.adapter.installHolds(holds.hook)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers the join, so only a
        // held flip keeps it unflipped while the end's bind runs; the teardown then comes first.
        await f.adapter.setJoinFlipHeldForTesting(true)
        let join = Task {
            try await f.adapter.performJoin(
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: testJoinResponseBuilder(landID: "register-session")
            )
        }
        // The join's registration holds where the WebSocket transport's `registerSession` awaits.
        #expect(await gate.waitForArrivals(1))
        await f.adapter.endSessionTicketsForTeardown()
        gate.open()
        // The in-turn join ends with the teardown's answer, `landClosed` (#1333: the builder-less
        // join returned nil here); either way the ended session gets no join result.
        let result = await join.result
        guard case .failure(let error) = result, case .landClosed? = error as? JoinFlipError else {
            Issue.record("the join answered \(result) for a session the teardown ended")
            return
        }
        // s1 stays in membership here, as it did on the builder-less join. That is harmless:
        // production calls `endSessionTicketsForTeardown` only from `onLandDestroyed`, after the
        // keeper's destroy, and then drops the adapter, so membership left here dies with it.
        // The row pins the join's answer, not membership.
    }

    @Test("G1: a join queued behind its session's held disconnect doesn't start after the teardown")
    func g1QueuedJoinAfterTeardownStartsNothing() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: player)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        // A disconnect holds s1's lane at the keeper's leave.
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        // The ID connects again and joins: its start queues on s1's lane, behind the disconnect.
        await f.adapter.onConnect(sessionID: s1, clientID: c2)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        // The hook was installed after the disconnect took its place: this arrival is the join's.
        #expect(await queued.waitForArrivals(1))
        await f.adapter.endSessionTicketsForTeardown()
        leaveGate.open()
        await disconnect.value
        let result = try await join.value
        #expect(result == nil, "the queued join ran after the teardown: \(String(describing: result))")
        #expect(await f.keeper.currentState().joins == 1, "the keeper ran a join after the teardown")
    }

    @Test("G1 on .membership: a join start queued behind another session's held start doesn't start after the teardown")
    func g1QueuedJoinStartAfterTeardownStartsNothing() async throws {
        let f = await RegisterSessionFixture()
        let joinGate = TestGate()
        // The first start holds `.membership` at the keeper's facade, before its join goes in.
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await joinGate.arrive() }.hook)
        let queued = await f.queuedSignal()
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        let first = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await joinGate.waitForArrivals(1))
        let second = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await queued.waitForArrivals(2))
        await f.adapter.endSessionTicketsForTeardown()
        joinGate.open()
        _ = try? await first.value
        let result = try await second.value
        #expect(result == nil, "the queued start ran after the teardown: \(String(describing: result))")
        #expect(await f.keeper.currentState().joins <= 1, "the keeper ran the queued join after the teardown")
    }
}

/// B3-1's interim (#546): membership items run on session lanes and the land-wide `.membership`
/// lane (a join's end placed by #1190's rule), a join start until the keeper's join has its
/// place in the keeper's order. So join starts of different sessions keep main's order (#234).
@Suite("#546 B3-1: join starts keep their order on .membership", .timeLimit(.minutes(2)))
struct B3JoinStartsOrderTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")

    @Test("Two sessions' join starts for one player, the first held before its keeper intake, keep their start order")
    func heldFirstStartKeepsOrder() async throws {
        let f = await RegisterSessionFixture()
        let joinGate = TestGate()
        // The keeper's `.join` hold is at its facade, before the join's call goes in: the first
        // start holds there, short of its place in the keeper's order.
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 1) { await joinGate.arrive() }.hook)
        let queued = await f.queuedSignal()
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        let session = PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:])
        // The first's answer may be nil: the second takes the player over before its end.
        let first = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: session, clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse)
        }
        #expect(await joinGate.waitForArrivals(1))
        let second = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: session, clientID: c2, sessionID: s2, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse)
        }
        // The second start is queued: its lane links ran in the step its begin was submitted in,
        // before its queued arrival, so its place on `.membership` is taken behind the held
        // first. Read from the lane, which that step wrote; its gate parks after the arrival.
        #expect(await queued.waitForArrivals(2))
        // Items are numbered in enqueue order: the second start is item 2.
        #expect(await f.adapter.membershipLanesForTesting().land.queue == [2], "the second start didn't wait for the first's place in the keeper's order")
        joinGate.open()
        _ = try? await first.value
        #expect(try await second.value != nil, "the later start joined")
        // Main's order: s1's keeper join first, then s2's, which takes the player over (newest
        // wins). A second start that passed the held first would be taken over by it instead.
        #expect(await f.entrySessionID(of: player) == s2, "the keeper's entry is the later start's")
        #expect(await f.adapter.isJoined(sessionID: s2))
        #expect(await f.adapter.isJoined(sessionID: s1) == false, "the earlier start was superseded")
    }
}

/// #1262's review round (Review 6278187004, astra high): the lanes' places and the fencing token.
@Suite("#546 B3-1: lane places and the teardown's fencing token", .joinBudgetOff, .timeLimit(.minutes(2)))
struct B3LanePlacesTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")
    let s3 = SessionID("s3"), c3 = ClientID("c3")

    /// A join start held before its gate (at `.membershipQueued`, the lane links' `queued` link
    /// since #1267) is ended by the teardown's walk and starts no keeper join. The epoch fence
    /// after the grant is `teardownInTheHopToTheStartStartsNothing`'s case.
    @Test("A join start held before its gate is ended by the teardown's walk and starts no keeper join")
    func startHeldBeforeItsGateIsEndedByTheWalk() async throws {
        let f = await RegisterSessionFixture()
        let queuedGate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.membershipQueued, arrival: 1) { await queuedGate.arrive() }.hook)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await queuedGate.waitForArrivals(1))
        #expect(await f.adapter.membershipLanesForTesting().allFree == false, "the start took no place")
        await f.adapter.endSessionTicketsForTeardown()
        // The walk ended the start in the teardown's step: its exit freed both lanes while it
        // is still held. (Without the walk, the epoch fence after the grant still refuses it,
        // but only once it runs, holding its lanes until then.)
        #expect(await f.adapter.membershipLanesForTesting().allFree, "the teardown's walk didn't end the held start")
        queuedGate.open()
        let result = try await join.value
        #expect(result == nil, "the start ran after the teardown: \(String(describing: result))")
        #expect(await f.keeper.currentState().joins == 0, "the keeper ran a join after the teardown")
    }

    /// Round 2's MF1: the start's operation is a nonisolated closure, so it hops onto the adapter
    /// after the item's grant and its epoch check; a teardown in that hop must still stop it. The
    /// hold at `startJoinQueued`'s entry stands in for the hop.
    @Test("A join start whose teardown runs in the hop onto the adapter doesn't start a keeper join")
    func teardownInTheHopToTheStartStartsNothing() async throws {
        let f = await RegisterSessionFixture()
        let entryGate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinStartEntry, arrival: 1) { await entryGate.arrive() }.hook)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await entryGate.waitForArrivals(1))
        await f.adapter.endSessionTicketsForTeardown()
        entryGate.open()
        let result = try await join.value
        #expect(result == nil, "the start ran after the teardown: \(String(describing: result))")
        #expect(await f.keeper.currentState().joins == 0, "the keeper ran a join after the teardown")
        // #1266 intake: past its commit, the start's own compare (the epoch its commit handed
        // it) refuses it, counted once.
        #expect(await f.adapter.staleJoinAttemptsRefused == 1)
    }

    /// MF2: a registration's `.membership` place is taken at its enqueue, not when its session's
    /// lane frees. A's registration, queued behind A's held join end, keeps its place ahead of
    /// B's later registration of the same player, so B registers last and wins (newest wins), as
    /// on main.
    @Test("A registration behind its session's busy lane keeps its .membership place ahead of a later registration of the player")
    func registrationKeepsItsPlaceBehindABusySession() async throws {
        let f = await RegisterSessionFixture()
        let endGate = TestGate(), queued = TestGate()
        queued.open()
        // A's join end holds at its registration, inside the end item; every queued item counts.
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.registrationGeneration, arrival: 1) { await endGate.arrive() }
            .on(.membershipQueued) { await queued.arrive() }
            .hook)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "pa", deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await endGate.waitForArrivals(1))
        let other = PlayerID("p-registered")
        let first = Task { await f.register(s1, c1, as: other) }
        // Items: 1 A's start, 2 A's end, 3 A's registration, 4 B's. Each one's lane links ran in
        // its begin's step, before its queued arrival: it waits, with its place taken.
        #expect(await queued.waitForArrivals(3))
        #expect(await f.adapter.membershipLanesForTesting().land.queue.contains(3))
        let second = Task { await f.register(s2, c2, as: other) }
        #expect(await queued.waitForArrivals(4))
        #expect(await f.adapter.membershipLanesForTesting().land.queue.contains(4))
        endGate.open()
        _ = try? await join.value
        await first.value
        await second.value
        #expect(await f.adapter.membershipSessionIDs(for: other) == [s2], "the later registration (B) must win, as on main")
    }

    /// MF3: a join's end never runs beside a running item. With s1's start held before its
    /// keeper intake (owning `.membership`), s2's end waits: it may pass only queued starts of
    /// other sessions, never a running one (#1190).
    @Test("A join's end waits behind another session's running start, as on main")
    func joinEndWaitsBehindARunningStart() async throws {
        let f = await RegisterSessionFixture()
        let outcomeGate = TestGate(), joinGate = TestGate(), queued = TestGate()
        queued.open()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcome, arrival: 1) { await outcomeGate.arrive() }
            .on(.membershipQueued) { await queued.arrive() }
            .hook)
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join, arrival: 2) { await joinGate.arrive() }.hook)
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        // Item 1: s2's start; its keeper join answers, held before its end is enqueued.
        let second = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await outcomeGate.waitForArrivals(1))
        // Item 2: s1's start, held at the keeper's facade, before its intake: it owns `.membership`.
        let first = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await joinGate.waitForArrivals(1))
        // Item 3: s2's end, enqueued now; it must wait behind the running start.
        outcomeGate.open()
        #expect(await queued.waitForArrivals(3))
        #expect(await f.adapter.membershipLanesForTesting().land.queue == [3], "s2's end ran beside s1's running start")
        joinGate.open()
        #expect(try await first.value != nil)
        #expect(try await second.value != nil)
    }

    /// Review's should: a handoff with a surviving waiter. The owner (s1's disconnect, held at
    /// the keeper's leave), a queued join start the teardown withdraws, and a queued registration
    /// behind both: the registration gets the lane and runs exactly once.
    @Test("A withdrawn start between a held owner and a queued registration: the registration runs exactly once")
    func handoffSkipsTheWithdrawnStart() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: player)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        let queued = await f.queuedSignal(on: adapterHolds)
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await queued.waitForArrivals(1))
        let registration = Task { await f.register(s3, c3, as: PlayerID("p3")) }
        #expect(await queued.waitForArrivals(2))
        await f.adapter.endSessionTicketsForTeardown()
        leaveGate.open()
        await disconnect.value
        #expect(try await join.value == nil, "the withdrawn start ran")
        await registration.value
        #expect(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead) == 1, "the registration ran \(adapterHolds.arrivalCount(at: .registrationAfterKeeperRead)) times")
    }
}

/// B3-1b (#546, plan `Notes/plans/2026-12-10-b3-membership-on-the-core.md` §3.1.2 "Leave"): a
/// disconnect is a leave chain on the adapter's core: its session's lane and `.membership`,
/// `detach` (a fenced act on the adapter's state), then `keeperLeave`, whose worker awaits the
/// keeper's leave and clears the player's state in one fenced act that re-reads membership.
@Suite("#546 B3-1b: the disconnect's leave chain", .timeLimit(.minutes(2)))
struct AdapterLeaveChainTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")

    /// Review's case for the interim exception: the teardown doesn't end a disconnect's chain,
    /// so `keeperLeave`'s worker isn't retired by it. Its clear runs after the keeper's leave and
    /// clears the player's state, as the queue's item did on main.
    @Test("A teardown during the keeper's leave doesn't retire the leave chain: its clear still clears the player")
    func teardownDuringKeeperLeaveStillClears() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: player)
        #expect(await f.adapter.getPlayerSlot(for: player) != nil)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        await f.adapter.endSessionTicketsForTeardown()
        leaveGate.open()
        await disconnect.value
        #expect(await f.keeper.currentState().leaves == 1, "OnLeave ran once")
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.getPlayerSlot(for: player) == nil, "the chain's clear released the player's slot")
    }

    /// Plan §3.0.1, B3-1 case 6 (two chains on one player): a join of the player on s2 while
    /// s1's keeper leave is in flight. On the interim's `.membership` lane the join's start waits
    /// for the disconnect's chain, which holds it across OnLeave; the leave's clear re-reads
    /// membership (G6), so the player's state ends as the join's.
    @Test("A join of the player on s2 while s1's keeper leave is in flight ends with s2 joined and the player's state kept")
    func joinDuringKeeperLeaveOfSamePlayer() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: player)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let queued = await f.queuedSignal()
        let join = Task { try await f.libraryJoin(s2, c2, as: player) }
        #expect(await queued.waitForArrivals(1))
        leaveGate.open()
        await disconnect.value
        try await join.value
        #expect(await f.keeper.currentState().joins == 2)
        #expect(await f.keeper.currentState().leaves == 1)
        #expect(await f.entrySessionID(of: player) == s2)
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s2])
        #expect(await f.adapter.getPlayerSlot(for: player) != nil, "the leave's clear kept the rejoined player's slot")
    }

    /// The lanes' order for disconnects (plan §3.1.1): a second disconnect of the same session
    /// waits on its session's lane behind the first; another session's disconnect waits on
    /// `.membership`. Both run after the held one, and the session's second finds nothing to
    /// leave (one OnLeave per joined session).
    @Test("Disconnects queue behind a held one, on the session's lane and on .membership, and each session leaves once")
    func disconnectsQueueBehindAHeldOne() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: player)
        try await f.libraryJoin(s2, c2, as: PlayerID("p2"))
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leaveGate.arrive() }.hook)
        let first = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let queued = await f.queuedSignal()
        let again = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        let other = Task { await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        #expect(await queued.waitForArrivals(2))
        // Neither queued disconnect ran: s2 is still a member.
        #expect(await f.adapter.membershipSessionIDs(for: PlayerID("p2")) == [s2])
        leaveGate.open()
        await first.value
        await again.value
        await other.value
        #expect(await f.keeper.currentState().leaves == 2, "each joined session left once")
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.membershipSessionIDs(for: PlayerID("p2")).isEmpty)
    }

    /// Review's S2 on #1267 (plan §3.3): a teardown withdraws queued join starts only. A
    /// disconnect queued under the old epoch still runs after it: it is the cleanup the teardown
    /// needs. What keeps it off a replacement is `disconnectDetach`'s connection-generation
    /// check, in the act's own segment: s1's late disconnect of connection 1 finds connection 2
    /// registered and changes nothing.
    @Test("Disconnects queued before a teardown run after it: a current one leaves once, an older connection's leaves the replacement alone")
    func queuedDisconnectsRunAcrossTeardown() async throws {
        let f = await RegisterSessionFixture()
        let s3 = SessionID("s3"), c3 = ClientID("c3"), p2 = PlayerID("p2"), p3 = PlayerID("p3")
        try await f.libraryJoin(s2, c2, as: p2)
        // s1's replacement: connection 2 under the ID, joined in turn as the player (#1333: this
        // was the keeper's join and the registration).
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let replacement = try #require(try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: c1, sessionID: s1, authInfo: nil, connectionGeneration: 2,
            joinResponse: RegisterSessionFixture.joinResponse
        ))
        #expect(replacement.completedInTurn)
        try await f.libraryJoin(s3, c3, as: p3)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leaveGate.arrive() }.hook)
        let held = Task { await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        #expect(await leaveGate.waitForArrivals(1))
        let queued = await f.queuedSignal()
        let late = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1) }
        let current = Task { await f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        #expect(await queued.waitForArrivals(2))
        await f.adapter.endSessionTicketsForTeardown()
        leaveGate.open()
        await held.value
        await late.value
        await current.value
        #expect(await f.keeper.currentState().leaves == 2, "s2 and s3 left once each; s1's replacement didn't leave")
        #expect(await f.adapter.membershipSessionIDs(for: p3).isEmpty, "the queued disconnect ran after the teardown")
        #expect(await f.adapter.membershipSessionIDs(for: player) == [s1], "the older connection's disconnect touched the replacement")
        #expect(await f.entrySessionID(of: player) == s1)
    }

    /// Review's S3 on #1267: the land closes while the chain's OnLeave resolver runs. The keeper
    /// leave answers `landClosed` (OnLeave never applies, as in `DrainTurnTests`'
    /// `leaveHeldAcrossForceShutdown`), and the error comes back as a value through
    /// `keeperLeave`; the clear still runs, and the chain's exit frees both lanes (a following
    /// item runs).
    @Test("A land that closes during the chain's OnLeave resolver: the leave is closed, the clear runs, both lanes are freed")
    func landClosesDuringOnLeaveResolver() async throws {
        let f = await RegisterSessionFixture()
        let session = LeaveChainHold.gates.fresh { SessionID("leave-close-\($0)") }
        let resolverGate = LeaveChainHold.gates.gate(session)
        defer { resolverGate.open() }
        try await f.libraryJoin(session, c1, as: player)
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: session, clientID: c1) }
        #expect(await resolverGate.waitForArrivals(1))
        // The core's forceShutdown ends the land without waiting for the held resolver (as in
        // `DrainTurnTests`' `leaveHeldAcrossForceShutdown`); `.drainStart` isn't reached while
        // the resolver is held, so the shutdown is awaited, then the resolver is released.
        await f.keeper.forceShutdown()
        resolverGate.open()
        await disconnect.value
        #expect(await f.keeper.currentState().leaves == 0, "OnLeave applied on a closed land")
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.getPlayerSlot(for: player) == nil, "the chain's clear didn't run")
        #expect(await f.adapter.membershipLanesForTesting().allFree, "the chain's exit left a lane held")
    }
}

/// #1266's intake (Review's conditions on the sketch): the machine stamps each membership item's
/// ID, and the core's admission stamps a join start's epoch (the flow's `.generation`). Only join
/// starts are fenced; the teardown's sweep (`flowEndStale`) ends those before their commit, and
/// the body compares the epoch the commit handed it in the segment of its act.
///
/// A begin admitted before a teardown and stepped after it can't be produced through the adapter:
/// `.membership` has no key, so its admission is its step (`TurnActor.admit`). #1270's
/// `beginAdmittedBeforeTheBumpEndsAtItsBegin` covers the engine's half.
@Suite("#1266 intake: membership items stamped by the machine", .timeLimit(.minutes(2)))
struct B3IntakeStampTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")

    @Test("A join start the teardown sweeps before its commit is refused once and leaves no rendezvous behind")
    func sweptStartIsRefusedOnceAndLeavesNoRendezvous() async throws {
        let f = await RegisterSessionFixture()
        let queuedGate = TestGate()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.membershipQueued, arrival: 1) { await queuedGate.arrive() }.hook)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await queuedGate.waitForArrivals(1))
        // The start's rendezvous is on the actor since #546 B3-2b (`pendingJoinStarts`), no
        // longer a membership item's box.
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 1)
        await f.adapter.endSessionTicketsForTeardown()
        #expect(await f.adapter.membershipLanesForTesting().allFree, "the sweep didn't end the queued start")
        queuedGate.open()
        #expect(try await join.value == nil)
        #expect(await f.keeper.currentState().joins == 0)
        #expect(await f.adapter.staleJoinAttemptsRefused == 1, "a refused start counts exactly once")
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 0, "the refused start left its rendezvous behind")
    }

    @Test("A join end queued before a teardown isn't ended by the teardown's sweep")
    func joinEndQueuedBeforeTeardownSurvivesTheSweep() async throws {
        let f = await RegisterSessionFixture()
        let endGate = TestGate()
        // Item 1 is the join's start, item 2 its end: hold the end before its gate.
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.membershipQueued, arrival: 2) { await endGate.arrive() }.hook)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await endGate.waitForArrivals(1))
        await f.adapter.endSessionTicketsForTeardown()
        let lanes = await f.adapter.membershipLanesForTesting()
        #expect(lanes.sessions[s1]?.owner == 2, "the sweep ended the join's end: \(lanes)")
        endGate.open()
        _ = try? await join.value
        #expect(await f.adapter.membershipLanesForTesting().allFree)
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 0)
    }
}

/// The adapter core's parks, seen at each segment's end (`observeParksForTesting`): a gate's
/// park is an event here, and the live deadlines at it say whether it armed one.
private final class CoreParks: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [(parked: Int, gate: TestGate, live: Int?)] = []
    private var last: (parked: Int, live: Int) = (0, 0)

    /// A gate that gets one arrival at the first segment end with at least `parked` callers
    /// parked; `liveAtPark(parked)` then holds the live deadlines seen there.
    func whenParked(_ parked: Int) -> TestGate {
        let gate = TestGate()
        gate.open()
        lock.withLock { waits.append((parked, gate, nil)) }
        return gate
    }

    func liveAtPark(_ parked: Int) -> Int? {
        lock.withLock { waits.first(where: { $0.parked == parked })?.live }
    }

    /// The live deadlines at the latest segment end.
    var liveNow: Int { lock.withLock { last.live } }

    func note(_ parked: Int, _ live: Int) {
        var fired: [TestGate] = []
        lock.withLock {
            last = (parked, live)
            for index in waits.indices where waits[index].live == nil && parked >= waits[index].parked {
                waits[index].live = live
                fired.append(waits[index].gate)
            }
        }
        for gate in fired { Task { await gate.arrive() } }
    }
}

/// #1291 (plan `Notes/plans/2026-12-11-registration-lane-deadline.md`): a registration's wait
/// for its membership lanes is bounded by its caller's deadline. The owner ahead of it is a
/// disconnect of s1 held in the keeper's leave; the clock is the adapter core's, moved by hand.
/// "Queued" is the `.membershipQueued` hold and the core's sleep until the exact instant;
/// "answered" is the `.registrationChainAnswered` hold, waited on with a hang bound, so a
/// registration that never answers fails an expectation.
@Suite("#1291: a registration's lane wait bounded by its caller's deadline", .timeLimit(.minutes(2)))
struct RegistrationLaneDeadlineTests {
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")
    let s3 = SessionID("s3"), c3 = ClientID("c3")
    let p3 = PlayerID("p3")

    /// The fixture with s1 joined and its disconnect held at the keeper's leave, owning s1's lane
    /// and `.membership`.
    fileprivate struct Scene {
        let f: RegisterSessionFixture
        let clock: HeldTurnClock
        let leaveGate: TestGate
        let holds: HoldRegistry<TransportAdapterHoldPoint>
        let queued: TestGate
        let answered: TestGate
        let read: TestGate
        let owner: Task<Void, Never>
        let parks: CoreParks
        /// Whether `parks` sees the core (debug builds): the checks on a park and its live
        /// deadlines run only then; a release build (CI's release job) runs the rest.
        let parksObserved: Bool
    }

    fileprivate func scene(holdRead: Bool = false, alsoJoin: [(SessionID, ClientID, PlayerID)] = []) async throws -> Scene {
        let clock = HeldTurnClock()
        let f = await RegisterSessionFixture(clock: clock)
        try await f.libraryJoin(s1, c1, as: PlayerID("p1"))
        for (session, client, player) in alsoJoin { try await f.libraryJoin(session, client, as: player) }
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        let answered = TestGate()
        answered.open()
        holds.on(.registrationChainAnswered) { await answered.arrive() }
        let read = TestGate()
        if !holdRead { read.open() }
        holds.on(.registrationAfterKeeperRead) { await read.arrive() }
        let queued = await f.queuedSignal(on: holds)
        let parks = CoreParks()
        let parksObserved = await f.adapter.observeParksForTesting { parked, live in parks.note(parked, live) }
        let owner = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        return Scene(f: f, clock: clock, leaveGate: leaveGate, holds: holds, queued: queued, answered: answered, read: read, owner: owner, parks: parks, parksObserved: parksObserved)
    }

    fileprivate func register(_ scene: Scene, budget: Duration?) -> Task<SessionRegistrationOutcome, Never> {
        let f = scene.f
        return Task { [s3, c3, p3] in
            await f.adapter.onConnect(sessionID: s3, clientID: c3)
            if let budget {
                return await f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: p3, authInfo: nil, waitBudget: budget)
            }
            return await f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: p3, authInfo: nil)
        }
    }

    @Test("Queued behind a held owner, a registration is refused at its deadline and leaves no lane, pending entry or ticket behind")
    func refusedAtItsDeadline() async throws {
        let sc = try await scene()
        let start = sc.clock.now
        let registration = register(sc, budget: .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: start + .seconds(5)))
        sc.clock.advance(to: start + .seconds(5))
        #expect(await sc.answered.waitForArrivals(1, within: .seconds(10)), "the registration never answered at its deadline")
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.land.queue.isEmpty, "the registration stayed queued on .membership: \(lanes.land)")
        #expect(lanes.sessions[s3] == nil, "s3's lane is still held: \(String(describing: lanes.sessions[s3]))")
        #expect(lanes.land.owner != nil, "the held owner lost .membership")
        if lanes.land.queue.isEmpty {
            #expect(await registration.value == .refused(.timedOut))
            #expect(await sc.f.adapter.pendingChainRendezvousCountForTesting() == 0)
            #expect(await sc.f.adapter.hasSessionTicketForTesting(s3) == false, "the registration's ticket wasn't released")
        }
        sc.leaveGate.open()
        await sc.owner.value
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
        let again = await sc.f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: p3, authInfo: nil)
        #expect(again == .registered)
        _ = await registration.value
    }

    @Test("Owning its session lane and waiting on .membership, a registration times out and its session's next item takes the lane")
    func ownsItsSessionLaneAndTimesOut() async throws {
        let sc = try await scene(alsoJoin: [(s3, c3, p3)])
        let start = sc.clock.now
        let registration = register(sc, budget: .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: start + .seconds(5)))
        let disconnect = Task { [s3, c3] in await sc.f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        #expect(await sc.queued.waitForArrivals(3))
        let before = await sc.f.adapter.membershipLanesForTesting()
        let registrationID = before.sessions[s3]?.owner
        #expect(before.sessions[s3]?.queue.count == 1, "the disconnect isn't queued behind the registration: \(String(describing: before.sessions[s3]))")
        sc.clock.advance(to: start + .seconds(5))
        #expect(await sc.answered.waitForArrivals(1, within: .seconds(10)), "the registration never answered at its deadline")
        let after = await sc.f.adapter.membershipLanesForTesting()
        let next = after.sessions[s3]?.owner
        #expect(next != nil && next != registrationID, "s3's lane didn't pass to the disconnect: \(String(describing: after.sessions[s3]))")
        #expect(after.land.queue == next.map { [$0] }, "the disconnect should wait on .membership only: \(after.land)")
        sc.leaveGate.open()
        await sc.owner.value
        await disconnect.value
        #expect(await registration.value == .refused(.timedOut))
        #expect(await sc.f.keeper.currentState().leaves == 2)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("Release first under a due, undelivered deadline: the release cancels the timer and the registration registers")
    func releaseFirstUnderADueDeadline() async throws {
        let sc = try await scene(holdRead: true)
        let start = sc.clock.now
        let registration = register(sc, budget: .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: start + .seconds(5)))
        // Due, not delivered: the core's sleeper isn't woken.
        sc.clock.move(to: start + .seconds(5))
        sc.leaveGate.open()
        // The release step hands the lane and queues the resume; the resume opens the gate.
        #expect(await sc.read.waitForArrivals(1, within: .seconds(10)), "the registration didn't pass its gate after the release")
        // The take cancelled the timer in the release's turn: no deadline is live, before the
        // due wake is delivered.
        if sc.parksObserved {
            #expect(sc.parks.liveNow == 0, "the release's take left the registration's deadline live")
        }
        // Now deliver the deadline: its wait was taken, so the wake is stale.
        sc.clock.advance(to: start + .seconds(5))
        sc.read.open()
        #expect(await sc.answered.waitForArrivals(1, within: .seconds(10)))
        #expect(await registration.value == .registered)
        #expect(sc.holds.arrivalCount(at: .registrationAfterKeeperRead) == 1)
        await sc.owner.value
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
        #expect(await sc.f.adapter.pendingChainRendezvousCountForTesting() == 0)
    }

    @Test("Grant first, then the deadline passes while the registration runs: it registers")
    func grantFirstSequential() async throws {
        let sc = try await scene(holdRead: true)
        let start = sc.clock.now
        let registration = register(sc, budget: .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        sc.leaveGate.open()
        #expect(await sc.read.waitForArrivals(1, within: .seconds(10)))
        sc.clock.advance(to: start + .seconds(60))
        sc.read.open()
        #expect(await registration.value == .registered)
        #expect(sc.holds.arrivalCount(at: .registrationAfterKeeperRead) == 1)
        await sc.owner.value
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("Deadline first: the registration leaves .membership's queue unread, and the owner's release hands it to the next item")
    func deadlineFirst() async throws {
        let sc = try await scene(alsoJoin: [(s2, c2, PlayerID("p2"))])
        let start = sc.clock.now
        let registration = register(sc, budget: .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: start + .seconds(5)))
        let next = Task { [s2, c2] in await sc.f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        #expect(await sc.queued.waitForArrivals(3))
        let before = await sc.f.adapter.membershipLanesForTesting()
        #expect(before.land.queue.count == 2, "the registration and s2's disconnect aren't both queued: \(before.land)")
        sc.clock.advance(to: start + .seconds(5))
        #expect(await sc.answered.waitForArrivals(1, within: .seconds(10)), "the registration never answered at its deadline")
        let after = await sc.f.adapter.membershipLanesForTesting()
        #expect(after.land.queue == Array(before.land.queue.dropFirst()), "the registration didn't leave .membership's queue: \(after.land)")
        // The owner is released before any outcome is awaited, so a registration that didn't
        // time out can't hang the case.
        sc.leaveGate.open()
        await sc.owner.value
        await next.value
        #expect(await registration.value == .refused(.timedOut))
        #expect(sc.holds.arrivalCount(at: .registrationAfterKeeperRead) == 0, "the timed-out registration read the keeper")
        #expect(await sc.f.keeper.currentState().leaves == 2, "s2's disconnect didn't run after the owner")
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("A re-park keeps the caller's deadline: handed one lane after the other's timeout, the registration still ends at its own instant")
    func reparkKeepsTheDeadline() async throws {
        let sc = try await scene()
        let t0 = sc.clock.now
        // X: owns s3's lane, waits on .membership; ends at t0+5.
        let x = register(sc, budget: .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: t0 + .seconds(5)))
        sc.clock.advance(to: t0 + .seconds(2))
        // R: behind X on s3's lane and on .membership; ends at t0+7.
        let bothParked = sc.parks.whenParked(2)
        let r = Task { [s3, c3, p3] in
            await sc.f.adapter.registerSession(sessionID: s3, clientID: c3, playerID: p3, authInfo: nil, waitBudget: .seconds(5))
        }
        #expect(await sc.queued.waitForArrivals(3))
        // R's first park, before X expires, already files its own deadline.
        if sc.parksObserved {
            #expect(await bothParked.waitForArrivals(1), "R never parked behind X")
            #expect(sc.parks.liveAtPark(2) == 2, "R's first park filed no deadline of its own")
        }
        sc.clock.advance(to: t0 + .seconds(5))
        let xAnswered = await sc.answered.waitForArrivals(1, within: .seconds(10))
        #expect(xAnswered, "X didn't answer at t0+5")
        // R was handed s3's lane and re-parked for .membership with its own instant.
        #expect(await sc.clock.waitForSleep(until: t0 + .seconds(7)), "R's re-park didn't keep t0+7")
        #expect(sc.clock.slept(until: t0 + .seconds(10)) == false, "R's re-park took a fresh budget (t0+10)")
        sc.clock.advance(to: t0 + .seconds(7))
        #expect(await sc.answered.waitForArrivals(2, within: .seconds(10)), "R didn't answer at t0+7")
        // The owner is released before any outcome is awaited (no hang when one didn't time out).
        sc.leaveGate.open()
        await sc.owner.value
        #expect(await x.value == .refused(.timedOut))
        #expect(await r.value == .refused(.timedOut))
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("A far-future deadline doesn't wrap into the past: behind a held owner it waits, and registers after the release")
    func farFutureDeadlineWaits() async throws {
        let sc = try await scene()
        let registration = register(sc, budget: .nanoseconds(Int64.max))
        #expect(await sc.queued.waitForArrivals(2))
        // The park, in every build: the core sleeps until the saturated instant (a wrapped one
        // would have expired at filing, with no sleep).
        #expect(await sc.clock.waitForSleep(until: TurnInstant(nanoseconds: .max)), "the registration's gate never parked until its far-future instant")
        // Not refused at once: no answer before the owner's release.
        #expect(sc.holds.arrivalCount(at: .registrationChainAnswered) == 0, "a far-future deadline answered at once")
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.count == 1, "the registration left the queue")
        sc.leaveGate.open()
        await sc.owner.value
        #expect(await registration.value == .registered)
    }

    @Test("A duration past Int64 seconds clamps to Int64.max nanoseconds, without a trap")
    func hugeDurationClamps() {
        #expect(TransportAdapter.nanoseconds(.seconds(Int64.max) * 4) == .max)
        #expect(TransportAdapter.nanoseconds(.seconds(Int64.min) * 4) == .min)
        #expect(TransportAdapter.nanoseconds(.milliseconds(1_500)) == 1_500_000_000)
    }

    @Test("With no deadline, a registration behind a held owner arms no sleep and still waits after 60 s")
    func noDeadlineNoBound() async throws {
        let sc = try await scene()
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let registration = register(sc, budget: nil)
        #expect(await sc.queued.waitForArrivals(2))
        // The gate's park, as an event; the deadlines live at the end of its segment.
        if sc.parksObserved {
            #expect(await parked.waitForArrivals(1), "the registration's gate never parked")
            #expect(sc.parks.liveAtPark(1) == 0, "an unbounded wait armed a deadline")
        }
        #expect(sc.clock.parkedSleeps == 0, "an unbounded wait armed a sleep")
        sc.clock.advance(to: start + .seconds(60))
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.count == 1, "the registration left the queue")
        #expect(sc.holds.arrivalCount(at: .registrationChainAnswered) == 0)
        sc.leaveGate.open()
        await sc.owner.value
        #expect(await registration.value == .registered)
    }

    @Test("A disconnect queued behind a held owner has no deadline")
    func disconnectsAreUnbounded() async throws {
        let sc = try await scene(alsoJoin: [(s3, c3, p3)])
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let disconnect = Task { [s3, c3] in await sc.f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        #expect(await sc.queued.waitForArrivals(2))
        if sc.parksObserved {
            #expect(await parked.waitForArrivals(1), "the disconnect's gate never parked")
            #expect(sc.parks.liveAtPark(1) == 0, "a disconnect's wait armed a deadline")
        }
        #expect(sc.clock.parkedSleeps == 0, "a disconnect's wait armed a sleep")
        sc.clock.advance(to: start + .seconds(60))
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.count == 1, "the disconnect left the queue")
        sc.leaveGate.open()
        await sc.owner.value
        await disconnect.value
        #expect(await sc.f.keeper.currentState().leaves == 2)
    }

    @Test("The public deadline: one already passed is refused with .timedOut behind a held owner")
    func publicDeadlineAlreadyPassed() async throws {
        let sc = try await scene()
        await sc.f.adapter.onConnect(sessionID: s3, clientID: c3)
        let call = Task { [s3, c3, p3] in
            await sc.f.adapter.registerSession(
                sessionID: s3, clientID: c3, playerID: p3, authInfo: nil, deadline: .now - .seconds(1)
            )
        }
        #expect(await sc.answered.waitForArrivals(1, within: .seconds(10)), "the passed deadline didn't refuse the registration")
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.isEmpty)
        sc.leaveGate.open()
        await sc.owner.value
        #expect(await call.value == .refused(.timedOut))
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }
}

@Suite("#1295: a queued join start ended with its attempt, and a direct join's deadline", .timeLimit(.minutes(2)))
struct JoinStartEndTests {
    let s3 = SessionID("s3"), c3 = ClientID("c3"), p3 = PlayerID("p3")

    /// #1291's scene: s1 joined, its disconnect held at the keeper's leave, owning s1's lane and
    /// `.membership`.
    fileprivate func scene(alsoJoin: [(SessionID, ClientID, PlayerID)] = []) async throws -> RegistrationLaneDeadlineTests.Scene {
        try await RegistrationLaneDeadlineTests().scene(alsoJoin: alsoJoin)
    }

    /// s3's admission, as the router runs it (`attemptEnd`) or as a direct caller does.
    fileprivate func admit(_ adapter: TransportAdapter, attemptEnd: JoinAttemptEnd?,
                           joinDeadline: ContinuousClock.Instant? = nil, connect: Bool = true) -> Task<TransportAdapter.JoinResult?, any Error> {
        Task { [s3, c3, p3] in
            if connect { await adapter.onConnect(sessionID: s3, clientID: c3) }
            return try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: p3.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c3, sessionID: s3, authInfo: nil, connectionGeneration: nil, joinResponse: nil,
                joinAttempt: nil, joinDeadline: joinDeadline, attemptEnd: attemptEnd
            )
        }
    }

    /// `task`'s outcome, or nil when it isn't in within `deadline`: a regression can leave a
    /// start queued behind the held owner, and the case then fails here instead of at the limit.
    fileprivate func answer(_ task: Task<TransportAdapter.JoinResult?, any Error>, within deadline: Duration = .seconds(10)) async -> Result<TransportAdapter.JoinResult?, any Error>? {
        let done = TestGate()
        done.open()
        Task {
            _ = try? await task.value
            await done.arrive()
        }
        guard await done.waitForArrivals(1, within: deadline) else { return nil }
        return await task.result
    }

    /// Whether `outcome` is an admission refused here (nil).
    fileprivate func refused(_ outcome: Result<TransportAdapter.JoinResult?, any Error>?) -> Bool {
        if case .success(nil)? = outcome { return true }
        return false
    }

    /// Opens the owner's leave and waits for it.
    fileprivate func release(_ sc: RegistrationLaneDeadlineTests.Scene) async {
        sc.leaveGate.open()
        await sc.owner.value
    }

    @Test("R1-a: a router join's start queued behind a held owner ends at its budget's expiry: it leaves both queues, runs no keeper join")
    func expiryEndsAQueuedStart() async throws {
        let sc = try await scene()
        let end = JoinAttemptEnd()
        let join = admit(sc.f.adapter, attemptEnd: end)
        #expect(await sc.queued.waitForArrivals(2))
        #expect(end.membershipItemKey != nil, "the start's item key wasn't recorded")
        #expect(await sc.f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .ended)
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.land.queue.isEmpty, "the ended start stayed queued on .membership: \(lanes.land)")
        #expect(lanes.sessions[s3] == nil, "s3's lane is still held: \(String(describing: lanes.sessions[s3]))")
        #expect(lanes.land.owner != nil, "the held owner lost .membership")
        #expect(await sc.f.adapter.joinStartsEndedByExpiry == 1)
        // Answered before the owner's release: the start didn't wait for its turn.
        #expect(refused(await answer(join)), "the expired start didn't answer before the owner's release")
        await release(sc)
        _ = try? await join.value
        #expect(await sc.f.keeper.currentState().joins == 1, "the ended start ran a keeper join")
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R1-b: an expiry after the grant keeps the start past its commit, which isEnded refuses: no keeper join")
    func expiryAfterTheGrantKeepsTheStart() async throws {
        let f = await RegisterSessionFixture(clock: HeldTurnClock())
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        let entry = TestGate()
        holds.on(.joinStartEntry) { await entry.arrive() }
        await f.adapter.installHolds(holds.hook)
        let end = JoinAttemptEnd()
        let join = admit(f.adapter, attemptEnd: end)
        #expect(await entry.waitForArrivals(1))
        #expect(await f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .ended)
        #expect(await f.adapter.joinStartEndsKeptAfterCommit == 1, "the granted start wasn't reported kept")
        #expect(await f.adapter.joinStartsEndedByExpiry == 0, "the granted start was ended past its commit")
        #expect(await f.adapter.membershipLanesForTesting().land.owner != nil, "the kept start lost .membership before its body ended")
        entry.open()
        #expect(try await join.value == nil)
        #expect(await f.keeper.currentState().joins == 0, "the kept start ran a keeper join after its attempt ended")
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R1-c: an expiry while the keeper's join runs takes the cancel path: no end input, nothing ended or kept")
    func expiryAfterTheKeeperJoinStartedSendsNoEnd() async throws {
        let f = await RegisterSessionFixture(clock: HeldTurnClock())
        // Held at the keeper's join entry: started, not returned, so the expiry cancels it.
        let keeperJoin = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.join) { await keeperJoin.arrive() })
        let end = JoinAttemptEnd()
        let join = admit(f.adapter, attemptEnd: end)
        #expect(await keeperJoin.waitForArrivals(1))
        #expect(end.stage == .keeperStarted)
        #expect(await f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .cancelled)
        #expect(await f.adapter.joinStartsEndedByExpiry == 0)
        #expect(await f.adapter.joinStartEndsKeptAfterCommit == 0, "an end input was sent once the keeper's join had started")
        keeperJoin.open()
        _ = try? await join.value
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R1-f: two starts of one session ID; the router attempt's expiry ends only its own")
    func expiryEndsOnlyItsOwnAttempt() async throws {
        let sc = try await scene()
        let direct = admit(sc.f.adapter, attemptEnd: nil)
        #expect(await sc.queued.waitForArrivals(2))
        let end = JoinAttemptEnd()
        let routed = admit(sc.f.adapter, attemptEnd: end, connect: false)
        #expect(await sc.queued.waitForArrivals(3))
        #expect(await sc.f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .ended)
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.land.queue.count == 1, "the direct start left .membership's queue: \(lanes.land)")
        #expect(lanes.sessions[s3]?.queue.isEmpty == true, "the router start stayed queued on s3's lane: \(String(describing: lanes.sessions[s3]))")
        #expect(await sc.f.adapter.joinStartsEndedByExpiry == 1)
        #expect(refused(await answer(routed)), "the router start didn't answer before the owner's release")
        await release(sc)
        #expect(try await direct.value != nil, "the direct start, kept in its queue, didn't join after the owner")
        #expect(await sc.f.keeper.currentState().joins == 2)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R1-g: an expiry while the admission is before its enqueue: the start is never queued")
    func expiryBeforeTheEnqueue() async throws {
        let sc = try await scene()
        let entry = TestGate()
        sc.holds.on(.admitJoinEntry) { await entry.arrive() }
        let end = JoinAttemptEnd()
        let join = admit(sc.f.adapter, attemptEnd: end)
        #expect(await entry.waitForArrivals(1))
        #expect(await sc.f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .ended)
        #expect(end.membershipItemKey == nil)
        entry.open()
        // The owner is released before the answer is awaited, so a start queued anyway still
        // answers; the arrivals tell it.
        await release(sc)
        #expect(try await join.value == nil)
        #expect(sc.holds.arrivalCount(at: .membershipQueued) == 1, "the ended attempt's start was queued")
        #expect(await sc.f.keeper.currentState().joins == 1)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R2-a: a direct admitJoin behind a held owner is refused at its joinDeadline on the core's clock and leaves no lane")
    func directDeadlineRefuses() async throws {
        let sc = try await scene()
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        // The gate's park, as an event: it armed the deadline (a missing stamp arms none, and
        // the case stops here rather than at the clock's hang bound).
        let armed = sc.parksObserved ? await parked.waitForArrivals(1) && sc.parks.liveAtPark(1) == 1 : true
        guard armed, await sc.clock.waitForParked(1) else {
            Issue.record("the direct start's gate armed no sleep")
            await release(sc)
            _ = try? await join.value
            return
        }
        // The budget, taken at the entry, is at most 5 s: the instant is at or before this.
        sc.clock.advance(to: start + .seconds(5))
        #expect(try await join.value == nil)
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.land.queue.isEmpty, "the refused start stayed queued: \(lanes.land)")
        #expect(lanes.sessions[s3] == nil)
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 1)
        await release(sc)
        #expect(await sc.f.keeper.currentState().joins == 1)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R2-b: a direct admitJoin without joinDeadline arms no sleep and is admitted after the owner")
    func directWithoutDeadlineWaits() async throws {
        let sc = try await scene()
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let join = admit(sc.f.adapter, attemptEnd: nil)
        #expect(await sc.queued.waitForArrivals(2))
        // The gate's park, as an event; the deadlines live at the end of its segment.
        if sc.parksObserved {
            #expect(await parked.waitForArrivals(1), "the start's gate never parked")
            #expect(sc.parks.liveAtPark(1) == 0, "an unbounded start armed a deadline")
        }
        #expect(sc.clock.parkedSleeps == 0, "an unbounded start armed a sleep")
        sc.clock.advance(to: start + .seconds(60))
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.count == 1, "the start left the queue")
        await release(sc)
        #expect(try await join.value != nil)
    }

    @Test("R2-c: a router join's start arms no deadline at its park, joinDeadline or not")
    func routerStartArmsNoDeadline() async throws {
        let sc = try await scene()
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let join = admit(sc.f.adapter, attemptEnd: JoinAttemptEnd(), joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        if sc.parksObserved {
            #expect(await parked.waitForArrivals(1), "the router start's gate never parked")
            #expect(sc.parks.liveAtPark(1) == 0, "a router start armed a deadline")
        }
        #expect(sc.clock.parkedSleeps == 0, "a router start armed a sleep")
        sc.clock.advance(to: start + .seconds(60))
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.count == 1, "the router start left the queue")
        await release(sc)
        #expect(try await join.value != nil)
    }

    @Test("R2-f: release first under a due, undelivered joinDeadline: the hand-off wins and the start is admitted")
    func releaseFirstUnderADueJoinDeadline() async throws {
        let sc = try await scene()
        let entry = TestGate()
        entry.open()
        sc.holds.on(.joinStartEntry) { await entry.arrive() }
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        let armed = sc.parksObserved ? await parked.waitForArrivals(1) && sc.parks.liveAtPark(1) == 1 : true
        guard armed, await sc.clock.waitForParked(1) else {
            Issue.record("the start's gate armed no deadline")
            await release(sc)
            _ = await answer(join)
            return
        }
        // Due, not delivered: the core's sleeper isn't woken.
        sc.clock.move(to: start + .seconds(5))
        sc.leaveGate.open()
        // The release hands the lanes and queues the resume; the resume passes the gate.
        #expect(await entry.waitForArrivals(1), "the start didn't pass its gate after the release")
        if sc.parksObserved {
            #expect(sc.parks.liveNow == 0, "the release's take left the start's deadline live")
        }
        // Now deliver the deadline: its wait was taken, so the wake is stale.
        sc.clock.advance(to: start + .seconds(5))
        #expect(try await join.value != nil)
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 0)
        await sc.owner.value
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R2-d: a joinDeadline already passed: admitted when both lanes are free")
    func passedDeadlineWithFreeLanesRuns() async throws {
        let f = await RegisterSessionFixture(clock: HeldTurnClock())
        let join = admit(f.adapter, attemptEnd: nil, joinDeadline: .now - .seconds(1))
        #expect(try await join.value != nil)
        #expect(await f.adapter.joinStartDeadlineRefusals == 0)
    }

    @Test("R2-d: a joinDeadline already passed, behind a held owner: refused at once, no lane")
    func passedDeadlineBehindAnOwnerIsRefused() async throws {
        let sc = try await scene()
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now - .seconds(1))
        // Before the owner's release: refused at its filing.
        #expect(refused(await answer(join)), "the passed deadline didn't refuse the start before the owner's release")
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 1)
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.isEmpty)
        await release(sc)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R2-e: a far-future joinDeadline doesn't wrap: behind a held owner it waits, and is admitted after the release")
    func farFutureDeadlineWaits() async throws {
        let sc = try await scene()
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(Int64.max))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: TurnInstant(nanoseconds: .max)), "the start never parked until the saturated instant")
        #expect(await sc.f.adapter.membershipLanesForTesting().land.queue.count == 1, "the start left the queue")
        await release(sc)
        #expect(try await join.value != nil)
    }

    // The registration deadline rows (#1291) on the join's `joinDeadline` (#1333 PR C §5.1, D7):
    // the subjects the two waits share. C-3 retires the registration's rows.

    /// The registration's "grant first, then the deadline passes while it runs".
    @Test("R2-g: grant first, then the joinDeadline passes while the start runs: it is admitted")
    func grantFirstThenTheJoinDeadlinePasses() async throws {
        let sc = try await scene()
        let entry = TestGate()
        sc.holds.on(.joinStartEntry) { await entry.arrive() }
        let start = sc.clock.now
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForParked(1), "the start's gate armed no sleep")
        sc.leaveGate.open()
        // Handed both lanes: the start is past its gate, held at its entry.
        #expect(await entry.waitForArrivals(1), "the start didn't pass its gate after the release")
        sc.clock.advance(to: start + .seconds(60))
        entry.open()
        #expect(try await join.value != nil)
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 0)
        await sc.owner.value
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    /// The registration's "deadline first: it leaves .membership's queue unread, and the owner's
    /// release hands it to the next item".
    @Test("R2-h: joinDeadline first: the start leaves .membership's queue, and the owner's release hands it to the next item")
    func joinDeadlineFirstHandsTheQueueOn() async throws {
        let s2 = SessionID("s2"), c2 = ClientID("c2")
        let sc = try await scene(alsoJoin: [(s2, c2, PlayerID("p2"))])
        let start = sc.clock.now
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForParked(1), "the start's gate armed no sleep")
        let next = Task { await sc.f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        #expect(await sc.queued.waitForArrivals(3))
        let before = await sc.f.adapter.membershipLanesForTesting()
        #expect(before.land.queue.count == 2, "the start and s2's disconnect aren't both queued: \(before.land)")
        sc.clock.advance(to: start + .seconds(5))
        #expect(refused(await answer(join)), "the start wasn't refused at its joinDeadline")
        let after = await sc.f.adapter.membershipLanesForTesting()
        #expect(after.land.queue == Array(before.land.queue.dropFirst()), "the start didn't leave .membership's queue: \(after.land)")
        await release(sc)
        await next.value
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 1)
        #expect(await sc.f.keeper.currentState().joins == 2, "the refused start reached the keeper")
        #expect(await sc.f.keeper.currentState().leaves == 2, "s2's disconnect didn't run after the owner")
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    /// The registration's "owning its session lane and waiting on .membership, it times out and
    /// its session's next item takes the lane". The start is a second one of the joined s3 (no
    /// new connection); its session's next item is s3's disconnect.
    @Test("R2-i: owning its session lane and waiting on .membership, a start is refused at its joinDeadline and its session's next item takes the lane")
    func ownsItsSessionLaneAndIsRefusedAtTheJoinDeadline() async throws {
        let sc = try await scene(alsoJoin: [(s3, c3, p3)])
        let start = sc.clock.now
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5), connect: false)
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForParked(1), "the start's gate armed no sleep")
        let disconnect = Task { [s3, c3] in await sc.f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        #expect(await sc.queued.waitForArrivals(3))
        let before = await sc.f.adapter.membershipLanesForTesting()
        let startID = before.sessions[s3]?.owner
        #expect(before.sessions[s3]?.queue.count == 1, "the disconnect isn't queued behind the start: \(String(describing: before.sessions[s3]))")
        sc.clock.advance(to: start + .seconds(5))
        #expect(refused(await answer(join)), "the start wasn't refused at its joinDeadline")
        let after = await sc.f.adapter.membershipLanesForTesting()
        let next = after.sessions[s3]?.owner
        #expect(next != nil && next != startID, "s3's lane didn't pass to the disconnect: \(String(describing: after.sessions[s3]))")
        #expect(after.land.queue == next.map { [$0] }, "the disconnect should wait on .membership only: \(after.land)")
        await release(sc)
        await disconnect.value
        #expect(await sc.f.keeper.currentState().leaves == 2)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    /// The registration's "a re-park keeps the caller's deadline". X and R are two direct starts
    /// of s3 (R1-f: both queue). X waits on .membership, R behind it on s3's lane. When X is
    /// refused, R is handed s3's lane and parks again for .membership with its own instant
    /// (about t0+7), not a fresh budget (about t0+10).
    @Test("R2-j: a re-park keeps the joinDeadline: handed one lane after the other start's refusal, a start still ends at its own instant")
    func reparkKeepsTheJoinDeadline() async throws {
        let sc = try await scene()
        let t0 = sc.clock.now
        let x = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForParked(1), "X's gate armed no sleep")
        sc.clock.advance(to: t0 + .seconds(2))
        // The core keeps one sleep, for its earliest deadline: R's park files its deadline
        // without a sleep of its own.
        let bothParked = sc.parks.whenParked(2)
        let r = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5), connect: false)
        #expect(await sc.queued.waitForArrivals(3))
        if sc.parksObserved {
            #expect(await bothParked.waitForArrivals(1), "R never parked behind X")
            #expect(sc.parks.liveAtPark(2) == 2, "R's first park filed no deadline of its own")
        }
        sc.clock.advance(to: t0 + .seconds(5))
        #expect(refused(await answer(x)), "X wasn't refused at t0+5")
        // R was handed s3's lane and parked again, for .membership; the core sleeps for it.
        #expect(await sc.clock.waitForParked(2), "the core didn't sleep for R's deadline")
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.land.queue.count == 1, "R isn't queued on .membership: \(lanes.land)")
        // Its own instant is before t0+7; a fresh budget from the re-park would be after it.
        sc.clock.advance(to: t0 + .seconds(7))
        #expect(refused(await answer(r)), "R didn't end at its own instant")
        await release(sc)
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 2)
        #expect(await sc.f.keeper.currentState().joins == 1)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }
}
