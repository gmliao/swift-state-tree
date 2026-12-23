// Tests/SwiftStateTreeTransportTests/TransportAdapterRegisterSessionTests.swift
//
// The session lane, join deadlines and disconnects.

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
    /// Sessions whose OnLeave resolver throws (#546 B3-1c PR 4 D2: a keeper leave that fails).
    static let failing = KeyedGates<SessionID, TestGate> { TestGate() }
}

private struct LeaveChainHoldFailure: Error {}

struct LeaveChainHoldResolver: ContextResolver {
    typealias Output = LeaveChainHoldOutput

    static func resolve(ctx: ResolverContext) async throws -> LeaveChainHoldOutput {
        if let gate = LeaveChainHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        if LeaveChainHold.failing.registeredGate(ctx.sessionID) != nil { throw LeaveChainHoldFailure() }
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

    /// Installs `holds` on the adapter and returns the lanes' places as events (`LanePlaces`,
    /// #546 B3-1c PR 4 plan D7): its `waitForArrivals(n)` is "n items hold a lane place", read
    /// while a predecessor holds its lane.
    func queuedSignal(on holds: HoldRegistry<TransportAdapterHoldPoint> = HoldRegistry()) async -> LanePlaces {
        await adapter.installHolds(holds.hook)
        return LanePlaces(adapter: adapter)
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
        holds.on(.joinAnswerStep, arrival: 1) { await gate.arrive() }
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

    /// G1: teardown fences both the granted start before its act and the queued successor.
    @Test("G1 on the session lane: a join start queued behind its session's held item doesn't start after the teardown")
    func g1QueuedJoinStartAfterTeardownStartsNothing() async throws {
        let f = await RegisterSessionFixture()
        let read = TestGate()
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        holds.on(.joinStartEntry, arrival: 1) { await read.arrive() }
        let queued = await f.queuedSignal(on: holds)
        let owner = Task { [s2, c2] in
            try await f.adapter.performJoin( // keeper-entry: allow the direct owner of s2's lane
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await read.waitForArrivals(1), "s2's owner never took its lane")
        let second = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await queued.waitForArrivals(2), "s2's start never queued behind its owner")
        await f.adapter.endSessionTicketsForTeardown()
        read.open()
        #expect(try await owner.value == nil)
        let result = try await second.value
        #expect(result == nil, "the queued start ran after the teardown: \(String(describing: result))")
        #expect(await f.keeper.currentState().joins == 0, "the keeper ran the queued join after the teardown")
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }
}

// B3-1's interim kept join starts of different sessions in main's start order on `.membership`
// (#234). Since #546 B3-3d D1 (1c-2d) a start takes only its session's lane: router attempts of
// one player keep their order by the attempt fence (a newer one voids an older one short of its
// admission, LandRouterJoinAttemptTests r6b), and direct joins, which carry no attempt number,
// are ordered by their arrival at the keeper's intake (JoinStartSessionLaneTests'
// `directJoinKeepsNewestArrivalWins`, which replaces this file's start-order row).

/// #1262's review round (Review 6278187004, astra high): the lanes' places and the fencing token.
@Suite("#546 B3-1: lane places and the teardown's fencing token", .joinBudgetOff, .timeLimit(.minutes(2)))
struct B3LanePlacesTests {
    let player = PlayerID("p1")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")
    let s3 = SessionID("s3"), c3 = ClientID("c3")

    /// A join start parked at its gate behind a same-ID predecessor (a disconnect held at the
    /// keeper's leave, owning the lane as `.leaving`) is ended by the teardown's walk and starts
    /// no keeper join (#546 B3-1c PR 4 plan D7: no `queued` hold). The epoch fence after the
    /// grant is `teardownInTheHopToTheStartStartsNothing`'s case.
    @Test("A join start parked behind a held predecessor is ended by the teardown's walk and starts no keeper join", .callsOnly("a start parked behind its session's leave, which by mail holds no lane; by mail, MailedEndsTests \"a start before its commit when the land ends or fails is answered once and posts nothing\", abandoned"))
    func startHeldBeforeItsGateIsEndedByTheWalk() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: PlayerID("p0"))
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let places = LanePlaces(adapter: f.adapter)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let joinsBefore = await f.keeper.currentState().joins
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await places.waitFor { $0.sessions[SessionID("s1")]?.queue.count == 1 }, "the start never queued behind the leave")
        await f.adapter.endSessionTicketsForTeardown()
        // The walk ended the start in the teardown's step: it left s1's queue while the leave
        // still holds the lane. (Without the walk, the epoch fence after the grant still refuses
        // it, but only once it runs.)
        #expect(await f.adapter.membershipLanesForTesting().sessions[SessionID("s1")]?.queue.isEmpty == true, "the teardown's walk didn't end the parked start")
        leaveGate.open()
        await disconnect.value
        let result = try await join.value
        #expect(result == nil, "the start ran after the teardown: \(String(describing: result))")
        #expect(await f.keeper.currentState().joins == joinsBefore, "the keeper ran a join after the teardown")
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

    /// A disconnect behind a busy session owns the land lane before its detach can run.
    @Test("A disconnect keeps its membership place while its session lane is busy", .callsOnly("a land-lane place for a disconnect: by mail a disconnect takes only its session's lane; by mail: the S3 leave rows (Code-1's table)"))
    func disconnectKeepsItsPlaceBehindABusySession() async throws {
        let f = await RegisterSessionFixture()
        let entry = TestGate()
        defer { entry.open() }
        let holds = HoldRegistry<TransportAdapterHoldPoint>().on(.joinStartEntry, arrival: 1) { await entry.arrive() }
        let queued = await f.queuedSignal(on: holds)
        let owner = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the direct session lane owner
                playerSession: PlayerSession(playerID: player.rawValue), clientID: c1, sessionID: s1,
                authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
        }
        try #require(await entry.waitForArrivals(1))
        let first = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await queued.waitForArrivals(2))
        let firstPlace = await f.adapter.membershipLanesForTesting()
        #expect(firstPlace.land.owner != nil)
        #expect(firstPlace.sessions[s1]?.queue.first.map { MembershipLaneOwner.item($0) } == firstPlace.land.owner)
        let second = Task { await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        try #require(await queued.waitForArrivals(3))
        let lanes = await f.adapter.membershipLanesForTesting()
        #expect(lanes.land.owner == firstPlace.land.owner)
        #expect(lanes.land.queue.count == 1)
        let port = AdapterTestPort(adapter: f.adapter)
        #expect(await port.disconnectsDecided == 0, "a disconnect decided while its session lane was busy")
        await f.adapter.endSessionTicketsForTeardown()
        entry.open()
        #expect(try await owner.value == nil)
        await first.value
        await second.value
        // Both decided once they owned their lanes: playerless ends count too.
        #expect(await port.disconnectsDecided == 2)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("A withdrawn start between a held start and a queued disconnect hands the lane to the disconnect once", .callsOnly("the abandoned land's detach behind a queued disconnect: by mail the teardown's step ends the membership first; by mail: MailedJoinPathTests › replyWaitsAtTheLandsEnd (abandoned)"))
    func handoffSkipsTheWithdrawnStart() async throws {
        let f = await RegisterSessionFixture()
        let read = TestGate()
        let adapterHolds = HoldRegistry<TransportAdapterHoldPoint>()
        adapterHolds.on(.joinStartEntry, arrival: 1) { await read.arrive() }
        let queued = await f.queuedSignal(on: adapterHolds)
        let owner = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the direct session lane owner
                playerSession: PlayerSession(playerID: "p2"), clientID: c2, sessionID: s2,
                authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
        }
        try #require(await read.waitForArrivals(1))
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: "p2", deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await queued.waitForArrivals(2))
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        #expect(await queued.waitForArrivals(3))
        await f.adapter.endSessionTicketsForTeardown()
        read.open()
        #expect(try await owner.value == nil)
        #expect(try await join.value == nil, "the withdrawn start ran")
        await disconnect.value
        #expect(await AdapterTestPort(adapter: f.adapter).disconnectsDecided == 1, "the disconnect didn't decide once")
        #expect(await f.keeper.currentState().joins == 0)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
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
        // By mail the abandoned land's teardown answers the callers; the ends made before it still run.
        if f.adapter.membershipChannel == .mail {
            let port = AdapterTestPort(adapter: f.adapter)
            #expect(await withinHangBound { await port.waitForEndsAnswered() }, "an end never reached the keeper")
            // An end the keeper has taken is the keeper's to settle: the adapter's records went with its land.
            #expect(await f.keeper.testPort.settle(within: testHangBound) == .settled)
        }
        #expect(await f.keeper.currentState().leaves == 1, "OnLeave ran once")
        #expect(await f.adapter.membershipSessionIDs(for: player).isEmpty)
        #expect(await f.adapter.getPlayerSlot(for: player) == nil, "the chain's clear released the player's slot")
    }

    /// Plan §3.0.1, B3-1 case 6 (two chains on one player): a join of the player on s2 while
    /// s1's keeper leave is in flight. Since #546 B3-3d D1 the join's start takes only s2's lane,
    /// and the keeper's intake parks the join behind the player's leave in flight; the leave's
    /// clear re-reads membership (G6), so the player's state ends as the join's.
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
        _ = try #require(try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: c1, sessionID: s1, authInfo: nil, connectionGeneration: 2,
            joinResponse: RegisterSessionFixture.joinResponse
        ))
        try await f.libraryJoin(s3, c3, as: p3)
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leaveGate.arrive() }.hook)
        let held = Task { await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        #expect(await leaveGate.waitForArrivals(1))
        let queued = await f.queuedSignal()
        let late = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1, generation: 1) }
        let current = Task { await f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        if f.adapter.membershipChannel == .mail {
            // Nothing queues: the older connection's returns at once, and s3's end waits behind s2's.
            let port = AdapterTestPort(adapter: f.adapter)
            #expect(await withinHangBound { await port.waitForDisconnectsDecided(2) }, "s3's disconnect never decided")
        } else {
            #expect(await queued.waitForArrivals(2))
        }
        await f.adapter.endSessionTicketsForTeardown()
        leaveGate.open()
        await held.value
        await late.value
        await current.value
        // By mail the abandoned land's teardown answers the callers; the ends made before it still run.
        if f.adapter.membershipChannel == .mail {
            let port = AdapterTestPort(adapter: f.adapter)
            #expect(await withinHangBound { await port.waitForEndsAnswered() }, "an end never reached the keeper")
            // An end the keeper has taken is the keeper's to settle: the adapter's records went with its land.
            #expect(await f.keeper.testPort.settle(within: testHangBound) == .settled)
        }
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
        #expect(await withinHangBound { await disconnect.value }, "the disconnect's caller never returned")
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

    @Test("A join start the teardown sweeps before its commit is refused once and leaves no rendezvous behind", .callsOnly("a start parked behind its session's leave, which by mail holds no lane; by mail, MailedEndsTests \"a start before its commit when the land ends or fails is answered once and posts nothing\", abandoned"))
    func sweptStartIsRefusedOnceAndLeavesNoRendezvous() async throws {
        let f = await RegisterSessionFixture()
        // A same-ID predecessor held at the keeper's leave keeps the start parked at its gate
        // (#546 B3-1c PR 4 plan D7: no `queued` hold).
        try await f.libraryJoin(s1, c1, as: PlayerID("p0"))
        let leaveGate = TestGate()
        await f.keeper.installHolds(HoldRegistry.at(.leave) { await leaveGate.arrive() })
        let disconnect = Task { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        #expect(await leaveGate.waitForArrivals(1))
        let places = LanePlaces(adapter: f.adapter)
        let joinsBefore = await f.keeper.currentState().joins
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let join = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
                playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c1, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse
            )
        }
        #expect(await places.waitFor { $0.sessions[SessionID("s1")]?.queue.count == 1 }, "the start never queued behind the leave")
        // The start's rendezvous is on the actor since #546 B3-2b (`pendingJoinStarts`), no
        // longer a membership item's box.
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 1)
        await f.adapter.endSessionTicketsForTeardown()
        #expect(await f.adapter.membershipLanesForTesting().sessions[s1]?.queue.isEmpty == true, "the sweep didn't end the queued start")
        leaveGate.open()
        await disconnect.value
        #expect(try await join.value == nil)
        #expect(await f.keeper.currentState().joins == joinsBefore)
        #expect(await f.adapter.staleJoinAttemptsRefused == 1, "a refused start counts exactly once")
        #expect(await f.adapter.pendingChainRendezvousCountForTesting() == 0, "the refused start left its rendezvous behind")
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

@Suite("#1295: a queued join start ended with its attempt, and a direct join's deadline", .timeLimit(.minutes(2)))
struct JoinStartEndTests {
    let s3 = SessionID("s3"), c3 = ClientID("c3"), p3 = PlayerID("p3")

    private struct Scene {
        let f: RegisterSessionFixture
        let clock: HeldTurnClock
        let leaveGate: TestGate
        let holds: HoldRegistry<TransportAdapterHoldPoint>
        let queued: LanePlaces
        let owner: Task<Int, Never>
        let parks: CoreParks
        let parksObserved: Bool
        /// Whether the owner's join answered a result (nil: refused), once it returned.
        let ownerAnswered: OwnerAnswer
    }

    /// The owner's answer, set once its join returns.
    final class OwnerAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func set(_ answered: Bool) { lock.withLock { value = answered } }
        var answered: Bool? { lock.withLock { value } }
    }

    /// The owner is a direct start held on s3's lane. After release s1 and s3 have
    /// each joined once unless the router budget ended s3 before the owner acted.
    /// JoinStartSessionLaneTests r7/r7b cover cross-session progress.
    /// For rows admitting a successor, leave the owner's keeper entry before the next
    /// act (#1188) and park its notice until the successor has its own generation.
    private func scene() async throws -> Scene {
        let clock = HeldTurnClock()
        let f = await RegisterSessionFixture(clock: clock)
        // No flip timeout: it would sleep on this clock too (#1625 C3) and stay parked after its
        // flip until its due instant, which the parked-sleep counts here would take for a start's
        // deadline. FlipTimeoutCoreClockTests pins the flip timer.
        await f.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        try await f.libraryJoin(SessionID("s1"), ClientID("c1"), as: PlayerID("p1"))
        await f.adapter.onConnect(sessionID: s3, clientID: c3)
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        let entry = TestGate()
        holds.on(.joinStartEntry, arrival: 1) { await entry.arrive() }
        let queued = await f.queuedSignal(on: holds)
        let parks = CoreParks()
        let parksObserved = await f.adapter.observeParksForTesting { parked, live in parks.note(parked, live) }
        let ownerAnswered = OwnerAnswer()
        let owner = Task { [s3, c3, p3] in
            do {
                let result = try await f.adapter.performJoin( // keeper-entry: allow the fixture's direct session-lane owner
                    playerSession: PlayerSession(playerID: p3.rawValue, deviceID: "dev", metadata: [:]),
                    clientID: c3, sessionID: s3, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse
                )
                ownerAnswered.set(result != nil)
            } catch {
                Issue.record(error)
            }
            return await f.keeper.currentState().joins
        }
        #expect(await entry.waitForArrivals(1), "s3's owner never took the lane")
        return Scene(f: f, clock: clock, leaveGate: entry, holds: holds, queued: queued,
                     owner: owner, parks: parks, parksObserved: parksObserved, ownerAnswered: ownerAnswered)
    }

    private func prepareSuccessor(_ sc: Scene) -> EntryNoticeHold {
        let hold = sc.f.adapter.holdEntryNoticesForTesting()
        sc.holds.on(.joinStartEntry, arrival: 2) { [p3, owner = sc.owner, keeper = sc.f.keeper] in
            _ = await owner.value
            do {
                let generation = try #require(await keeper.entryGenerationForRetireTests(p3))
                try await keeper.leaveEntry(playerID: p3, generation: generation)
            } catch {
                Issue.record(error)
            }
        }
        return hold
    }

    /// One more core segment after the start took its place (#546 B3-1c PR 4 plan D7): the
    /// start now parks in the step that queues it, whose segment-end hook ran before its wait
    /// was counted; the next step's hook shows the park (the `queued` hold's resume did before).
    private func nextSegment(_ sc: Scene) async {
        await sc.f.adapter.waitForBackgroundIdleForTesting()
    }

    /// s3's admission, as the router runs it (`attemptEnd`) or as a direct caller does.
    fileprivate func admit(_ adapter: TransportAdapter, attemptEnd: JoinAttemptEnd?,
                           joinDeadline: ContinuousClock.Instant? = nil, connect: Bool = true,
                           generation: UInt64? = nil) -> Task<TransportAdapter.JoinResult?, any Error> {
        Task { [s3, c3, p3] in
            if connect { await adapter.onConnect(sessionID: s3, clientID: c3) }
            return try await adapter.admitJoin(
                playerSession: PlayerSession(playerID: p3.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c3, sessionID: s3, authInfo: nil, connectionGeneration: generation,
                joinResponse: RegisterSessionFixture.joinResponse,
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

    /// A mapping expiry ends the generation-less owner too. Read the count before a later
    /// admission when its row needs to distinguish the owner's join from the next one.
    @discardableResult
    private func release(_ sc: Scene, expired: Bool = false) async -> Int {
        sc.leaveGate.open()
        let count = await sc.owner.value
        #expect(count == (expired ? 1 : 2), "unexpected OnJoin count at owner completion")
        return count
    }

    @Test("R1-a: a router join's start queued behind its session's held owner ends at its budget's expiry: it leaves the queue, runs no keeper join")
    func expiryEndsAQueuedStart() async throws {
        let sc = try await scene()
        let end = JoinAttemptEnd()
        let join = admit(sc.f.adapter, attemptEnd: end)
        #expect(await sc.queued.waitForArrivals(2))
        #expect(end.membershipItemKey != nil, "the start's item key wasn't recorded")
        #expect(await sc.f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .ended)
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.sessions[s3]?.queue.isEmpty == true, "the ended start stayed queued on s3's lane: \(String(describing: lanes.sessions[s3]))")
        #expect(lanes.sessions[s3]?.owner != nil, "the held owner lost s3's lane")
        #expect(await sc.f.adapter.joinStartsEndedByExpiry == 1)
        // Answered before the owner's release: the start didn't wait for its turn.
        #expect(refused(await answer(join)), "the expired start didn't answer before the owner's release")
        await release(sc, expired: true)
        _ = try? await join.value
        #expect(await sc.f.keeper.currentState().joins == 1, "the ended start ran a keeper join")
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R1-b: an expiry after the grant ends the start before the ledger read")
    func expiryAfterTheGrantEndsTheStart() async throws {
        let f = await RegisterSessionFixture(clock: HeldTurnClock())
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
        let entry = TestGate()
        holds.on(.joinStartEntry) { await entry.arrive() }
        await f.adapter.installHolds(holds.hook)
        let end = JoinAttemptEnd()
        let join = admit(f.adapter, attemptEnd: end)
        #expect(await entry.waitForArrivals(1))
        #expect(await f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end) == .ended)
        // The lane grant now precedes the committing run link. Expiry releases it immediately.
        #expect(await f.adapter.joinStartEndsKeptAfterCommit == 0)
        #expect(await f.adapter.joinStartsEndedByExpiry == 1)
        #expect(await f.adapter.membershipLanesForTesting().sessions[s3]?.owner == nil)
        entry.open()
        #expect(try await join.value == nil)
        #expect(await f.adapter.staleJoinAttemptsRefused == 1)
        #expect(await f.keeper.currentState().joins == 0)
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
        // By mail the adapter's own record says it: the shared end has no such stage.
        if f.adapter.membershipChannel == .mail {
            let session = s3
            #expect(await f.adapter.sessionsRead { $0.joinAttempts[session]?.state == .started })
        } else {
            #expect(end.stage == .keeperStarted)
        }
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
        // R1-f deliberately reuses the ID. The router's expiry ends the generation-less
        // owner. The direct caller has its own accepted generation (#1178).
        let direct = admit(sc.f.adapter, attemptEnd: nil, generation: 2)
        #expect(await sc.queued.waitForArrivals(2))
        let end = JoinAttemptEnd()
        let routed = admit(sc.f.adapter, attemptEnd: end, connect: false)
        #expect(await sc.queued.waitForArrivals(3))
        #expect(await sc.f.adapter.answerJoinBudget(s3, finalFrame: nil, attemptEnd: end, connectionGeneration: 1) == .ended)
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.sessions[s3]?.queue.count == 1, "the router start stayed queued, or the direct one left, s3's lane: \(String(describing: lanes.sessions[s3]))")
        #expect(await sc.f.adapter.joinStartsEndedByExpiry == 1)
        #expect(refused(await answer(routed)), "the router start didn't answer before the owner's release")
        let baseline = await release(sc, expired: true)
        #expect(try await direct.value != nil, "the direct start, kept in its queue, didn't join after the owner")
        #expect(await sc.f.keeper.currentState().joins == baseline + 1)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R1-g: an expiry while the admission is before its enqueue: the start is never queued", .callsOnly("JoinAttemptEnd's item key, which mail records at arrival (S8); by mail: MailedBudgetTests › budgetRunsOut"))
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
        await release(sc, expired: true)
        #expect(try await join.value == nil)
        // Never queued: after the admission returned it still has no item key, so it was never
        // begun and took no lane place (the key is recorded right before the begin).
        #expect(end.membershipItemKey == nil, "the ended attempt's start was begun")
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
        #expect(lanes.sessions[s3]?.queue.isEmpty == true, "the refused start stayed queued: \(String(describing: lanes.sessions[s3]))")
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 1)
        await release(sc)
        #expect(await sc.f.keeper.currentState().joins == 2)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R2-b: a direct admitJoin without joinDeadline arms no sleep and is admitted after the owner")
    func directWithoutDeadlineWaits() async throws {
        let sc = try await scene()
        let notices = prepareSuccessor(sc)
        defer { notices.release() }
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let join = admit(sc.f.adapter, attemptEnd: nil)
        #expect(await sc.queued.waitForArrivals(2))
        await nextSegment(sc)
        // The gate's park, as an event; the deadlines live at the end of its segment.
        if sc.parksObserved {
            #expect(await parked.waitForArrivals(1), "the start's gate never parked")
            #expect(sc.parks.liveAtPark(1) == 0, "an unbounded start armed a deadline")
        }
        #expect(sc.clock.parkedSleeps == 0, "an unbounded start armed a sleep")
        sc.clock.advance(to: start + .seconds(60))
        #expect(await sc.f.adapter.membershipLanesForTesting().sessions[s3]?.queue.count == 1, "the start left the queue")
        await release(sc)
        #expect(try await join.value != nil)
    }

    @Test("R2-c: a router join's start arms no deadline at its park, joinDeadline or not")
    func routerStartArmsNoDeadline() async throws {
        let sc = try await scene()
        let notices = prepareSuccessor(sc)
        defer { notices.release() }
        let start = sc.clock.now
        let parked = sc.parks.whenParked(1)
        let join = admit(sc.f.adapter, attemptEnd: JoinAttemptEnd(), joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        await nextSegment(sc)
        if sc.parksObserved {
            #expect(await parked.waitForArrivals(1), "the router start's gate never parked")
            #expect(sc.parks.liveAtPark(1) == 0, "a router start armed a deadline")
        }
        #expect(sc.clock.parkedSleeps == 0, "a router start armed a sleep")
        sc.clock.advance(to: start + .seconds(60))
        #expect(await sc.f.adapter.membershipLanesForTesting().sessions[s3]?.queue.count == 1, "the router start left the queue")
        await release(sc)
        #expect(try await join.value != nil)
    }

    @Test("R2-f: release first under a due, undelivered joinDeadline: the hand-off wins and the start is admitted")
    func releaseFirstUnderADueJoinDeadline() async throws {
        let sc = try await scene()
        let notices = prepareSuccessor(sc)
        defer { notices.release() }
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
        #expect(await sc.owner.value == 2)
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
        #expect(await sc.f.adapter.membershipLanesForTesting().sessions[s3]?.queue.isEmpty == true)
        await release(sc)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("R2-e: a far-future joinDeadline doesn't wrap: behind a held owner it waits, and is admitted after the release")
    func farFutureDeadlineWaits() async throws {
        let sc = try await scene()
        let notices = prepareSuccessor(sc)
        defer { notices.release() }
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(Int64.max))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForSleep(until: TurnInstant(nanoseconds: .max)), "the start never parked until the saturated instant")
        #expect(await sc.f.adapter.membershipLanesForTesting().sessions[s3]?.queue.count == 1, "the start left the queue")
        await release(sc)
        #expect(try await join.value != nil)
    }

    // The registration deadline rows (#1291) on the join's `joinDeadline` (#1333 PR C §5.1, D7):
    // the subjects the two waits share. C-3 retires the registration's rows.

    /// The registration's "grant first, then the deadline passes while it runs".
    @Test("R2-g: grant first, then the joinDeadline passes while the start runs: it is admitted")
    func grantFirstThenTheJoinDeadlinePasses() async throws {
        let sc = try await scene()
        let notices = prepareSuccessor(sc)
        defer { notices.release() }
        let entry = TestGate()
        sc.holds.on(.joinStartEntry) { await entry.arrive() }
        let start = sc.clock.now
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForParked(1), "the start's gate armed no sleep")
        sc.leaveGate.open()
        // Handed the session lane: the start is past its gate, held at its entry.
        #expect(await entry.waitForArrivals(1), "the start didn't pass its gate after the release")
        sc.clock.advance(to: start + .seconds(60))
        entry.open()
        #expect(try await join.value != nil)
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 0)
        #expect(await sc.owner.value == 2)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    /// The registration's "deadline first: it leaves the queue unread, and the owner's release
    /// hands the lane to the next item", on s3's lane (#546 B3-3d D1: a start queues only there).
    /// It takes in R2-i's subject, a start's session's next item taking the lane, since a start
    /// no longer owns its session's lane while it waits on `.membership`.
    @Test("R2-h: joinDeadline first: the start leaves its session's queue, and the owner's release hands the lane to the next item")
    func joinDeadlineFirstHandsTheQueueOn() async throws {
        let sc = try await scene()
        let start = sc.clock.now
        let join = admit(sc.f.adapter, attemptEnd: nil, joinDeadline: .now + .seconds(5))
        #expect(await sc.queued.waitForArrivals(2))
        #expect(await sc.clock.waitForParked(1), "the start's gate armed no sleep")
        let next = Task { [s3, c3] in await sc.f.adapter.onDisconnect(sessionID: s3, clientID: c3) }
        #expect(await sc.queued.waitForArrivals(3))
        let before = await sc.f.adapter.membershipLanesForTesting()
        #expect(before.sessions[s3]?.queue.count == 2, "the start and s3's disconnect aren't both queued: \(String(describing: before.sessions[s3]))")
        sc.clock.advance(to: start + .seconds(5))
        #expect(refused(await answer(join)), "the start wasn't refused at its joinDeadline")
        let after = await sc.f.adapter.membershipLanesForTesting()
        #expect(after.sessions[s3]?.queue == before.sessions[s3].map { Array($0.queue.dropFirst()) }, "the start didn't leave s3's queue: \(String(describing: after.sessions[s3]))")
        // The owner's start commits and hands s3's lane to s3's disconnect. The land lane is free,
        // so the disconnect decides in that entry, before the owner's keeper join (an owed
        // command) lands, and voids it (#546 B3-1c PR 4 plan D7: no hold delays the detach any
        // more). So only s1's OnJoin ran; the refused start adds none. When another session's
        // leave holds the land lane the join completes first and the disconnect leaves normally
        // (`contendedStartThenDisconnectJoinsThenLeaves`): the land sees a consistent pair.
        sc.leaveGate.open()
        #expect(await sc.owner.value == 1, "the owner's join passed the disconnect queued behind it")
        #expect(sc.ownerAnswered.answered == false, "the voided owner's caller wasn't refused")
        await next.value
        #expect(await sc.f.keeper.currentState().leaves == 0, "s3's voided join ran an OnLeave")
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 1)
        #expect(await sc.f.keeper.currentState().joins == 1, "the refused start reached the keeper")
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }

    /// The registration's "a re-park keeps the caller's deadline", on s3's lane. X and R are two
    /// direct starts of s3 (R1-f: both queue), behind the owner. When X is refused, R stays
    /// parked, and the core sleeps again for R's own instant (about t0+7), not a fresh budget
    /// (about t0+10). (A start no longer has a second lane to be handed while it waits, #546
    /// B3-3d D1.)
    @Test("R2-j: two starts behind one owner: after the first's refusal, the second still ends at its own instant")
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
        // R stays queued on s3's lane; the core sleeps for its deadline.
        #expect(await sc.clock.waitForParked(2), "the core didn't sleep for R's deadline")
        let lanes = await sc.f.adapter.membershipLanesForTesting()
        #expect(lanes.sessions[s3]?.queue.count == 1, "R isn't queued on s3's lane: \(String(describing: lanes.sessions[s3]))")
        // Its own instant is before t0+7; a fresh budget from the re-park would be after it.
        sc.clock.advance(to: t0 + .seconds(7))
        #expect(refused(await answer(r)), "R didn't end at its own instant")
        await release(sc)
        #expect(await sc.f.adapter.joinStartDeadlineRefusals == 2)
        #expect(await sc.f.keeper.currentState().joins == 2)
        #expect(await sc.f.adapter.membershipLanesForTesting().allFree)
    }
}

/// #546 B3-1c PR 4 (plan `Notes/plans/2026-12-18-b3-1c-pr4-disconnect.md`): the land's permanent
/// end (D6, R4) against held and queued disconnects, and the disconnect's owed work balance
/// (D9, D13b). The keeper's leave is held at its hold point (`.leave`); destruction is the
/// adapter's own port callback (`onLandDestroyed`), so the keeper's leave stays held across it.
@Suite("#546 B3-1c PR 4: the disconnect at the land's permanent end", .timeLimit(.minutes(2)))
struct DisconnectPermanentEndTests {
    let p1 = PlayerID("p1"), p2 = PlayerID("p2")
    let s1 = SessionID("s1"), c1 = ClientID("c1")
    let s2 = SessionID("s2"), c2 = ClientID("c2")
    let c3 = ClientID("c3")

    /// A joined on s1, its disconnect held at the keeper's leave: `.leaving` owns s1's lane and
    /// `.membership`.
    private func heldLeave(_ f: RegisterSessionFixture, also second: Bool = false) async throws -> (leave: TestGate, disconnect: Task<Void, Never>) {
        try await f.libraryJoin(s1, c1, as: p1)
        if second { try await f.libraryJoin(s2, c2, as: p2) }
        let leave = TestGate()
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        let disconnect = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await leave.waitForArrivals(1), "control: A's leave never reached the keeper's hold")
        if f.adapter.membershipChannel == .mail {
            let answers = await AdapterTestPort(adapter: f.adapter).disconnectAnswers
            #expect(answers == ["pending"], "control: A's caller doesn't wait for the leave")
            return (leave, disconnect)
        }
        let lanes = await f.adapter.membershipLanesForTesting()
        guard case .leaving? = lanes.land.owner else {
            Issue.record("control: A's leave doesn't own .membership: \(lanes)")
            return (leave, disconnect)
        }
        return (leave, disconnect)
    }

    @Test("D18a: a joined disconnect held at the keeper's leave returns at the permanent end, its lanes free, and its late completion changes nothing")
    func heldLeaveAnsweredAtThePermanentEnd() async throws {
        let f = await RegisterSessionFixture()
        let (leave, disconnect) = try await heldLeave(f)
        defer { leave.open() }
        let port = AdapterTestPort(adapter: f.adapter)
        let calls = f.adapter.membershipChannel == .calls // by mail a leave is no host work
        if calls { #expect(await port.leaveWork == 1, "control: A's owed work isn't outstanding") }
        await f.adapter.onLandDestroyed()
        // Answered in the permanent end's handoff while the keeper's leave is still held: the
        // slot first, so a missing delivery fails here, not at the hang bound.
        #expect(await port.disconnectsEndedDelivered == 1, "the held disconnect's caller wasn't answered .ended in the handoff")
        #expect(await withinHangBound { await disconnect.value }, "the held disconnect's caller didn't return at the permanent end")
        #expect(await port.membershipEnded)
        #expect(await f.adapter.membershipLanesForTesting().allFree, "an owner or a queue outlived the permanent end")
        if calls { #expect(await port.leaveWork == 1, "A's task ended before its leave returned") }
        leave.open()
        #expect(await withinHangBound { await port.waitForEndsAnswered() }, "A's owed work never ended")
        #expect(await f.adapter.membershipLanesForTesting().allFree, "A's late completion took or granted a lane")
        #expect(await port.disconnectsDecided == 1)
    }

    @Test("D18b: a disconnect queued behind the held leave and a join start behind its session's lane: both callers return at the permanent end, no start runs")
    func queuedDisconnectAndStartAtThePermanentEnd() async throws {
        let f = await RegisterSessionFixture()
        let (leave, disconnect) = try await heldLeave(f, also: true)
        defer { leave.open() }
        let port = AdapterTestPort(adapter: f.adapter)
        let queuedDisconnect = Task { [s2, c2] in await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        await f.adapter.onConnect(sessionID: s1, clientID: c3)
        let start = Task { [s1, c3] in
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; a start behind s1's held leave
                playerSession: PlayerSession(playerID: "p3", deviceID: "dev", metadata: [:]),
                clientID: c3, sessionID: s1, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
        }
        let s1ID = s1
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.land.queue.count == 1 && $0.sessions[s1ID]?.queue.count == 1 },
                     "control: B's disconnect and the start didn't both queue")
        let joinsBefore = await f.keeper.currentState().joins
        await f.adapter.onLandDestroyed()
        #expect(await port.disconnectsEndedDelivered == 2, "the callers weren't both answered .ended in the handoff")
        #expect(await withinHangBound { await disconnect.value }, "A's caller didn't return")
        #expect(await withinHangBound { await queuedDisconnect.value }, "B's queued caller didn't return")
        try #require(await withinHangBound { _ = try? await start.value }, "the start's caller never returned")
        #expect(try await start.value == nil, "the start behind the held leave ran")
        // #1740 F3: no lane entry at all, not only free ones (the latched drain drops them).
        let atEnd = await f.adapter.membershipLanesForTesting()
        #expect(atEnd.sessions.isEmpty && atEnd.land.isFree, "a lane entry outlived the permanent end: \(atEnd)")
        #expect(await port.disconnectsDecided == 1, "B's disconnect decided after the permanent end")
        leave.open()
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await f.keeper.currentState().joins == joinsBefore, "the start reached the keeper")
        #expect(await port.disconnectsDecided == 1)
        let afterLeave = await f.adapter.membershipLanesForTesting()
        #expect(afterLeave.sessions.isEmpty && afterLeave.land.isFree, "a lane entry outlived the late completion: \(afterLeave)")
    }

    /// #1763 and #1746 §5.9 (`.joinBudgetExpired`). The membership ends when the failure is
    /// announced, and the epoch sweep comes only at the destroy. Between them a join start that
    /// was queued behind the held leave keeps its place, and its budget can run out there. The
    /// router ends the attempts of the sessions it took (`removeSession`) before it closes them:
    /// their expiry finds nothing to do. A live attempt's expiry ends the start, once.
    @Test("a join budget that runs out between the failure's notice and the destroy: nothing for an attempt the router ended; a live one ends once", .callsOnly("a start queued behind its session's leave, which by mail holds no lane; by mail, MailedEndsTests \"a budget that runs out between the land's failure and its destroy ends the start, once\" (a live attempt; the router doesn't ask for a session it removed)"), arguments: [true, false])
    func budgetExpiresAfterTheLandFailed(routerEnded: Bool) async throws {
        let f = await RegisterSessionFixture()
        let (leave, disconnect) = try await heldLeave(f)
        let hook = TestGate(), entered = TestGate()
        entered.open()
        defer { hook.open(); leave.open() }
        let port = AdapterTestPort(adapter: f.adapter)
        await f.adapter.onConnect(sessionID: s1, clientID: c3)
        let end = JoinAttemptEnd()
        let start = Task { [s1, c3] in
            try await f.adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p3"), clientID: c3, sessionID: s1,
                authInfo: nil, connectionGeneration: nil, joinResponse: RegisterSessionFixture.joinResponse,
                joinAttempt: 1, joinDeadline: nil, attemptEnd: end)
        }
        let s1ID = s1
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.sessions[s1ID]?.queue.count == 1 }, "control: the start isn't queued")
        let joinsBefore = await f.keeper.currentState().joins

        await f.adapter.setLandFailureHook { await entered.arrive(); await hook.arrive(); return true }
        let notice = Task { await f.adapter.landDidFail(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase))) }
        try #require(await entered.waitForArrivals(1), "the hook was entered")
        #expect(await port.membershipEnded)
        #expect(await withinHangBound { await disconnect.value }, "the held disconnect's caller still waits")
        #expect(await f.adapter.membershipLanesForTesting().sessions[s1ID]?.queue.count == 1, "control: the start left its place")

        if routerEnded { end.markEnded() }
        #expect(await f.adapter.endJoinBeforeAdmission(s1, finalFrame: nil, attemptEnd: end) == !routerEnded)
        #expect(end.stage == (routerEnded ? .ledgerRead : .timedOut))
        #expect(await f.adapter.membershipLanesForTesting().sessions[s1ID]?.queue.count == (routerEnded ? 1 : nil), "the expiry's effect on the start's place")
        #expect(await !f.adapter.endJoinBeforeAdmission(s1, finalFrame: nil, attemptEnd: end), "a second expiry ended it again")

        hook.open()
        #expect(await withinHangBound { await notice.value }, "the notice never returned")
        await f.adapter.onLandDestroyed()
        try #require(await withinHangBound { _ = try? await start.value }, "the start's caller never returned")
        #expect((try? await start.value) == nil, "the start ran on a failed land")
        #expect(await f.keeper.currentState().joins == joinsBefore, "the start reached the keeper")
        #expect(await f.adapter.membershipLanesForTesting().sessions.isEmpty, "a lane entry outlived the land")
        #expect(await port.membershipEndSteps == 1)
        leave.open()
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
    }

    @Test("D18c: a second .landEnded has no effect, and the epoch-only sweep latches nothing", .callsOnly("the epoch-only sweep latches nothing; by mail it ends an abandoned land's memberships: MailedEndsTests \"a disconnect that waits for its leave when the land ends or fails is answered at once, as cut\" and MailedEndsTests \"an abandoned land's permanent end, and a second one, do nothing more\""))
    func duplicatePermanentEndAndEpochOnlyControl() async throws {
        let f = await RegisterSessionFixture()
        let (leave, disconnect) = try await heldLeave(f)
        defer { leave.open() }
        let port = AdapterTestPort(adapter: f.adapter)
        await f.adapter.endSessionTicketsForTeardown()
        #expect(await !port.membershipEnded, "the epoch-only sweep latched the permanent end")
        if case .leaving? = await f.adapter.membershipLanesForTesting().land.owner {} else {
            Issue.record("the epoch-only sweep cleared the held leave's owner")
        }
        await f.adapter.onLandDestroyed()
        #expect(await withinHangBound { await disconnect.value })
        let decided = await port.disconnectsDecided
        // The production input again (plan D18c's explicit duplicate).
        await f.adapter.endSessionTicketsForTeardown(permanent: true)
        #expect(await port.membershipEnded)
        #expect(await port.membershipEndSteps == 1, "a second delivery latched the permanent end again")
        #expect(await port.disconnectsDecided == decided)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
        leave.open()
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
    }

    @Test("D18e: at the permanent end with .leaving owning .membership, the queued disconnect returns once and the late completion grants nothing")
    func permanentEndWhileLeavingOwnsMembership() async throws {
        let f = await RegisterSessionFixture()
        let (leave, disconnect) = try await heldLeave(f, also: true)
        defer { leave.open() }
        let port = AdapterTestPort(adapter: f.adapter)
        let queued = Task { [s2, c2] in await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.land.queue.count == 1 }, "control: B never queued")
        await f.adapter.onLandDestroyed()
        #expect(await port.disconnectsEndedDelivered == 2, "the callers weren't both answered .ended in the handoff")
        #expect(await withinHangBound { await queued.value }, "B's caller didn't return at the permanent end")
        #expect(await withinHangBound { await disconnect.value })
        leave.open()
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await port.disconnectsDecided == 1, "the late completion granted B's disconnect")
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("D18e control: epoch-only, the queued disconnect runs after the held leave completes")
    func epochOnlyQueuedDisconnectRunsAfterTheLeave() async throws {
        let f = await RegisterSessionFixture()
        let (leave, disconnect) = try await heldLeave(f, also: true)
        defer { leave.open() }
        let port = AdapterTestPort(adapter: f.adapter)
        let queued = Task { [s2, c2] in await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.land.queue.count == 1 }, "control: B never queued")
        await f.adapter.endSessionTicketsForTeardown()
        #expect(await port.disconnectsDecided == 1, "the epoch-only sweep granted B")
        leave.open()
        #expect(await withinHangBound { await disconnect.value }, "A's caller never returned")
        #expect(await withinHangBound { await port.waitForDisconnectsDecided(2) }, "B didn't run after A's leave")
        #expect(await withinHangBound { await queued.value }, "B's caller never returned")
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await f.keeper.currentState().leaves == 2)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    @Test("D6 point 1: a joined session's disconnect after the permanent end ends the session's own state, with no keeper call")
    func joinedDisconnectAfterTheLatch() async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        try await f.libraryJoin(s1, c1, as: p1)
        await f.adapter.onLandDestroyed()
        #expect(await port.membershipEnded)
        #expect(await withinHangBound { await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }, "the late disconnect's caller didn't return")
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await !f.adapter.isJoined(sessionID: s1), "the late disconnect left the session joined")
        #expect(await f.adapter.membershipSessionIDs(for: p1).isEmpty, "the late disconnect left the player's session map")
        #expect(await f.adapter.getPlayerSlot(for: p1) == nil, "the late disconnect left the player's state (#1740 s1)")
        #expect(await f.keeper.currentState().leaves == 0, "a disconnect after the permanent end called the keeper")
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// Review s4 on #1740: an older connection's disconnect after the permanent end. Its caller
    /// is answered `.ended`, and it ends nothing: the newer connection stays joined.
    @Test("An older connection's disconnect after the permanent end is answered .ended and leaves the newer one joined")
    func olderConnectionDisconnectAfterTheLatch() async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let joined = try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; a join under connection generation 2
            playerSession: PlayerSession(playerID: p1.rawValue, deviceID: "dev", metadata: [:]),
            clientID: c1, sessionID: s1, authInfo: nil, connectionGeneration: 2,
            joinResponse: RegisterSessionFixture.joinResponse)
        try #require(joined != nil, "control: not joined")
        await f.adapter.onLandDestroyed()
        #expect(await withinHangBound { await f.adapter._onDisconnectImpl(sessionID: self.s1, clientID: self.c1, generation: 1) },
                "the older connection's caller never returned")
        #expect(await f.adapter.isJoined(sessionID: s1), "an older connection's disconnect ended the newer one")
        #expect(await port.disconnectsDecided == 0)
        #expect(await port.disconnectAnswers.isEmpty, "a caller's slot outlived its answer")
    }

    /// Point 3: the disconnect committed and prepared the joining session's waiter failure; the
    /// permanent end then takes its transfer before the task's first entry. The prepared failure
    /// is still notified, once, with `.disconnected`: the teardown's own waiter sweep can't, the
    /// waiter is claimed. Mutant: notify only when the transfer was acknowledged (the waiter hangs).
    @Test("Point 3: a waiter failure prepared by a disconnect is notified once even when the permanent end took the transfer", .callsOnly("the owed disconnect task's .disconnectEndsEntry hold, which mail doesn't have; the end is covered by MailedJoinPathTests › replyWaitsAtTheLandsEnd (permanent)"))
    func preparedWaiterFailureNotifiedAfterThePermanentEnd() async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        await f.adapter.setJoinFlipHeldForTesting(true)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        // A router attempt: its flip's end is recorded on the attempt (`endFlip`), which only the
        // prepared failure's notify calls.
        let attempt = JoinAttemptEnd()
        let flipEnds = FlipEnds()
        attempt.armFlipEnd { flipEnds.note($0) }
        let admission = try await f.adapter.admitJoin(
            playerSession: PlayerSession(playerID: p1.rawValue), clientID: c1, sessionID: s1, authInfo: nil,
            connectionGeneration: nil, joinResponse: RegisterSessionFixture.joinResponse,
            joinAttempt: nil, joinDeadline: nil, attemptEnd: attempt)
        try #require(admission != nil, "control: not admitted")
        await f.adapter.waitForJoinAnswerOwedIdleForTesting()
        try #require(await f.adapter.joinEndStateForTesting(s1).waiter, "control: no join waiter")
        let entry = TestGate()
        defer { entry.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.disconnectEndsEntry, arrival: 1) { await entry.arrive() }.hook)
        let disconnect = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await entry.waitForArrivals(1), "control: the owed task never reached its first entry")
        #expect(flipEnds.all.isEmpty, "control: the flip ended before the task's first entry")
        await f.adapter.onLandDestroyed()
        entry.open()
        #expect(await withinHangBound { await disconnect.value })
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(flipEnds.all == ["failure(disconnected)"], "the prepared failure wasn't notified once: \(flipEnds.all)")
        #expect(await f.adapter.inTurnJoinFailures == [.disconnected: 1])
    }

    /// The flip ends an attempt saw, in order.
    final class FlipEnds: @unchecked Sendable {
        private let lock = NSLock()
        private var ends: [String] = []
        func note(_ outcome: Result<Void, JoinFlipError>) {
            lock.withLock { ends.append({ if case .failure(let e) = outcome { "failure(\(e))" } else { "success" } }()) }
        }
        var all: [String] { lock.withLock { ends } }
    }

    /// #1740 F1 (Codex's probe): join starts admitted after the permanent end. Start A finds
    /// s1's lane free and takes it; start B queues behind it. Under the latch `drainLanes`
    /// grants nothing, so B would wait for good once A exits. Both are refused before any lane:
    /// both callers return, no OnJoin runs and no lane entry is left. Starts admitted before
    /// `.landEnded` stay the epoch sweep's (`endSessionTicketsForTeardown`).
    @Test("F1: join starts admitted after the permanent end are refused before any lane; none is stranded")
    func joinStartsAfterThePermanentEndAreRefused() async throws {
        let f = await RegisterSessionFixture()
        await f.adapter.onLandDestroyed()
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        func start(_ player: String) -> Task<TransportAdapter.JoinResult?, any Error> {
            Task { [s1, c1] in
                try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; a start after the permanent end
                    playerSession: PlayerSession(playerID: player, deviceID: "dev", metadata: [:]),
                    clientID: c1, sessionID: s1, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
            }
        }
        let a = start("pa"), b = start("pb")
        try #require(await withinHangBound { _ = try? await a.value }, "start A never returned")
        try #require(await withinHangBound { _ = try? await b.value }, "start B was stranded behind A")
        // The keeper's answer on a destroyed land, so a router tells the client to retry.
        for (name, task) in [("A", a), ("B", b)] {
            await #expect(throws: JoinError.landShuttingDown, "start \(name)") { _ = try await task.value }
        }
        #expect(await f.keeper.currentState().joins == 0)
        let lanes = await f.adapter.membershipLanesForTesting()
        #expect(lanes.sessions.isEmpty && lanes.land.isFree, "a lane entry outlived the refused starts: \(lanes)")
    }

    @Test("D13b, D17: a joined and a playerless disconnect each decide once and balance their owed work")
    func ownedWorkBalances() async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        try await f.libraryJoin(s1, c1, as: p1)
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        #expect(await withinHangBound { await port.waitForEndsAnswered() }, "the joined disconnect's work never ended")
        #expect(await port.disconnectsDecided == 1)
        #expect(await f.keeper.currentState().leaves == 1)
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        await f.adapter.onDisconnect(sessionID: s2, clientID: c2)
        #expect(await withinHangBound { await port.waitForEndsAnswered() }, "the playerless disconnect's work never ended")
        #expect(await port.disconnectsDecided == 2)
        #expect(await f.keeper.currentState().leaves == 1, "a playerless disconnect ran OnLeave")
        // A second disconnect of the ended session: the older connection's (no client left).
        await f.adapter.onDisconnect(sessionID: s2, clientID: c2)
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }
}

/// #546 B3-1c PR 4 (plan rows D1, D5/D9, D19): the disconnect's ordering against a same-ID
/// reconnect, its completion's ticket and owner checks, and its flip timer's end.
@Suite("#546 B3-1c PR 4: the disconnect's order, ticket and flip timer", .timeLimit(.minutes(2)))
struct DisconnectFlowRowsTests {
    let p1 = PlayerID("p1"), p2 = PlayerID("p2")
    let s1 = SessionID("s1"), c1 = ClientID("c1"), c2 = ClientID("c2")
    let s2 = SessionID("s2")

    /// D1/D3/D4: the player reconnects on another session while its old session's leave is held
    /// at the keeper. The join doesn't wait for `.membership` (a start takes only its session's
    /// lane, #546 B3-3d D1); whatever order the two reach the keeper in, the old leave can't take
    /// the new session's entry or binding: the player ends bound to s2 alone. (A same session ID
    /// is refused while its tombstone lives, `EndedSessionSet`.) Mutant: let the old leave remove
    /// by player alone (D3), or free `.leaving` at the flow's exit (D1).
    /// By mail the old leave is always ahead of the reconnect's join in the keeper's mailbox, so only
    /// the first order exists, and the join reaches its hold once the leave has gone.
    @Test("D1/D3: a reconnect on another session while the old leave is held ends bound to the new session",
          arguments: MembershipChannel.environmentDefault == .mail ? [true] : [true, false])
    func reconnectWhileTheLeaveIsHeld(leaveFirst: Bool) async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: p1)
        let leave = TestGate(), keeperJoin = TestGate()
        defer { leave.open(); keeperJoin.open() }
        // The old leave and the reconnect's keeper join, each held at the keeper, so the row
        // picks their order (Review s4 on #1740): no scheduling decides it.
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>()
            .on(.leave, arrival: 1) { await leave.arrive() }
            .on(.join, arrival: 1) { await keeperJoin.arrive() }.hook)
        let disconnect = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await leave.waitForArrivals(1), "control: the leave never held")
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        // Both orders end with the join's own first sync, which marks the sync cache again. So the
        // second order lets the join finish first: nothing after the old leave's completion can
        // restore what a wrong clear took.
        // By mail the join is posted behind the held leave, and reaches its own hold after it.
        let mail = f.adapter.membershipChannel == .mail, port = AdapterTestPort(adapter: f.adapter)
        let posted = await port.attemptRequestsMade
        let join = Task { [s2, c2, p1] in
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; a reconnect beside the held leave
                playerSession: PlayerSession(playerID: p1.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
        }
        if mail {
            try #require(await pollUntil { await port.attemptRequestsMade == posted + 1 }, "control: the reconnect's join was never posted") // wall-clock: the count has no event to wait on
        } else {
            try #require(await keeperJoin.waitForArrivals(1), "control: the reconnect's join never reached the keeper")
        }
        if leaveFirst {
            leave.open()
            #expect(await withinHangBound { await disconnect.value }, "the old leave's caller never returned")
            keeperJoin.open()
        } else {
            keeperJoin.open()
            try #require(await withinHangBound { _ = try? await join.value }, "the reconnect's join waited for the held leave")
            try #require(await f.adapter.membershipSessionIDs(for: p1) == [s2], "control: s2 isn't the bound survivor before the old leave goes on")
            try #require(await f.adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(p1), "control: no sync cache before the old leave goes on")
            leave.open()
            #expect(await withinHangBound { await disconnect.value }, "the old leave's caller never returned")
            // D4, read before anything can sync again: the old leave's completion re-reads the
            // player's live sessions, finds s2, and keeps the player's state. Mutant: clear
            // unconditionally, in `leaveCompleted` and in the flush's own re-read (K2-M1). Only
            // this check sees it: leave first, the clear is due, and the slot's release re-reads
            // the sessions itself.
            #expect(await f.adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(p1), "the old leave's clear took the bound survivor's sync cache")
        }
        #expect(try await join.value != nil, "the reconnect's join was refused")
        #expect(await f.adapter.membershipSessionIDs(for: p1) == [s2], "the player isn't bound to s2 alone")
        #expect(await f.entrySessionID(of: p1) == s2, "the old leave took the reconnect's entry")
        #expect(await f.adapter.isJoined(sessionID: s2))
        // Both orders end with the player's state in place.
        #expect(await f.adapter.getPlayerSlot(for: p1) != nil, "the player has no slot")
        #expect(await f.adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(p1), "the player has no sync cache")
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// D2: the leave's OnLeave resolver throws. The keeper applies OnLeave with the failure
    /// (`KeeperLeaveFlowTests`), the completion runs once, the player's state is cleared and both
    /// lanes are freed, so a following item runs. A keeper port error other than `landClosed`
    /// isn't reachable through a live keeper; `landClosed` is `landClosesDuringOnLeaveResolver`.
    @Test("D2: a leave whose OnLeave resolver fails still completes once and frees the lanes")
    func failedKeeperLeaveCompletes() async throws {
        let f = await RegisterSessionFixture()
        let session = LeaveChainHold.failing.fresh { SessionID("leave-fails-\($0)") }
        _ = LeaveChainHold.failing.gate(session)
        let port = AdapterTestPort(adapter: f.adapter)
        try await f.libraryJoin(session, c1, as: p1)
        #expect(await withinHangBound { await f.adapter.onDisconnect(sessionID: session, clientID: c1) }, "the caller never returned")
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await f.keeper.currentState().leaves == 1, "OnLeave didn't apply once with its resolver's failure")
        #expect(await f.adapter.membershipLanesForTesting().allFree, "a failed leave kept its lanes")
        #expect(await f.adapter.getPlayerSlot(for: p1) == nil, "the failed leave's clear didn't run")
        // A following item runs: another session's disconnect takes `.membership`.
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        #expect(await withinHangBound { await f.adapter.onDisconnect(sessionID: self.s2, clientID: self.c2) })
        #expect(await port.disconnectsDecided == 2)
    }

    /// D2: the caller's task is cancelled while the leave is held. The caller ignores the
    /// cancel (`.ignoresCancel`): it returns only after the completion, which runs once.
    @Test("D2: a cancelled caller still returns after the one completion")
    func cancelledCallerWaitsForTheCompletion() async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        try await f.libraryJoin(s1, c1, as: p1)
        let leave = TestGate()
        defer { leave.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        // What the caller sees when it returns: OnLeave has run only if it waited for the
        // completion. Mutant: let the cancel resume the caller (it returns with leaves == 0).
        let disconnect = Task { [s1, c1] () -> Int in
            await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
            return await f.keeper.currentState().leaves
        }
        try #require(await leave.waitForArrivals(1))
        disconnect.cancel()
        #expect(await port.disconnectAnswers == ["pending"], "the cancel answered the caller's slot")
        if f.adapter.membershipChannel == .calls { #expect(await port.leaveWork == 1) } // by mail a leave is no host work
        leave.open()
        try #require(await withinHangBound { _ = await disconnect.value }, "the cancelled caller never returned")
        #expect(await disconnect.value == 1, "the cancelled caller returned before the completion")
        #expect(await withinHangBound { await port.waitForEndsAnswered() })
        #expect(await f.keeper.currentState().leaves == 1)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// #546 B3-1c PR 4 plan D13: a settle waiter registered before the commit. At every settle
    /// evaluation from the commit until the owed work ends, the disconnect is either pending in
    /// the model or outstanding as host work, so no settle can pass over it: held at the owed
    /// task's first entry, held at the keeper's leave, and at the end. Since #1743 no settle check
    /// runs before the owed hand-off has finished, and the leave's host work begins in it, so
    /// every evaluation that sees the end pending sees its host work outstanding (the trace's
    /// pin below). `harnessSettle` no longer reads the pending count; the trace still records it.
    /// Mutants: begin no host work for the leave (the waiter answers at the held first entry);
    /// drop the host work's guard from `harnessSettle` (it settles while the work is held).
    @Test("D13: every settle evaluation from the commit to the work's end sees the disconnect", .callsOnly("the owed disconnect task's .disconnectEndsEntry hold, which mail doesn't have; by mail: a new row, the settle stays open while a disconnect's leave is held"), arguments: [true, false])
    func settleSeesTheDisconnect(joined: Bool) async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        if joined { try await f.libraryJoin(s1, c1, as: p1) } else { await f.adapter.onConnect(sessionID: s1, clientID: c1) }
        let entry = TestGate(), leave = TestGate()
        defer { entry.open(); leave.open() }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.disconnectEndsEntry, arrival: 1) { await entry.arrive() }.hook)
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)

        let trace = LeaveSettleTrace()
        let watch = Task { await port.observeLeaveSettle { trace.note($0) } }
        await trace.waitForFirst()
        #expect(trace.views.allSatisfy { $0.decided == 0 }, "control: the waiter registered after the commit")
        let disconnect = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }

        try #require(await entry.waitForArrivals(1), "control: the owed task never reached its first entry")
        #expect(!trace.ended, "a settle evaluation missed the committed disconnect: \(trace.views)")
        #expect(trace.views.contains { $0.decided == 1 && $0.pending == 1 }, "control: no evaluation saw the pending end: \(trace.views)")
        // #1743: the settle evaluations run after the hand-off, so a pending end's work has begun.
        #expect(trace.views.allSatisfy { $0.pending == 0 || $0.outstanding >= 1 }, "an evaluation saw a pending end before its host work began: \(trace.views)")
        #expect(await port.settleNow == nil, "the harness settled before the owed task's first entry")
        entry.open()
        if joined {
            try #require(await leave.waitForArrivals(1), "control: the leave never held")
            #expect(!trace.ended, "a settle evaluation missed the held leave: \(trace.views)")
            #expect(await port.settleNow == nil, "the harness settled while the keeper's leave was held")
            #expect(trace.views.contains { $0.decided == 1 && $0.pending == 0 && $0.outstanding == 1 }, "control: no evaluation saw the acknowledged end: \(trace.views)")
            leave.open()
        }
        #expect(await withinHangBound { await disconnect.value }, "the caller never returned")
        #expect(await withinHangBound { await watch.value }, "no evaluation saw the work's end: \(trace.views)")
        #expect(await f.keeper.currentState().leaves == (joined ? 1 : 0))
        #expect(await port.settleNow == .settled)
    }

    /// The settle evaluations a D13 row saw, in order; it ends at the first one after the commit
    /// with neither a pending end nor host work outstanding.
    final class LeaveSettleTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [AdapterTestPort.LeaveSettleView] = []
        private var over = false
        private let first = AsyncStream<Void>.makeStream()
        func note(_ view: AdapterTestPort.LeaveSettleView) -> Bool {
            let ends = view.decided > 0 && view.pending == 0 && view.outstanding == 0
            lock.withLock { seen.append(view); over = over || ends }
            first.continuation.finish()
            return ends
        }
        func waitForFirst() async { for await _ in first.stream {} }
        var views: [AdapterTestPort.LeaveSettleView] { lock.withLock { seen } }
        var ended: Bool { lock.withLock { over } }
    }

    /// #546 B3-1c PR 4 plan D14, the delayed key-only cleanup: a playerless disconnect's owed
    /// `.endSessionKeys` task held at its first entry. The caller waits for it: its slot stays
    /// unanswered and its host work outstanding until the entry runs. Mutant: answer the slot in
    /// the handoff (before the task's entry); keep the acknowledged transfer.
    @Test("D14: a playerless disconnect's caller waits for its delayed key-only cleanup", .callsOnly("the owed disconnect task's .disconnectEndsEntry hold, which mail doesn't have; the end is covered by the nearest D13/D14 mail row"))
    func keyOnlyCleanupDelayed() async throws {
        let f = await RegisterSessionFixture()
        let port = AdapterTestPort(adapter: f.adapter)
        await f.adapter.onConnect(sessionID: s1, clientID: c1)
        let entry = TestGate(), returned = TestGate()
        defer { entry.open() }
        returned.open()
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.disconnectEndsEntry, arrival: 1) { await entry.arrive() }.hook)
        let disconnect = Task { [s1, c1] in
            await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
            await returned.arrive()
        }
        try #require(await entry.waitForArrivals(1), "control: the key-only task never reached its entry")
        #expect(await port.disconnectAnswers == ["pending"], "the caller was answered before its cleanup")
        #expect(await port.leaveWork == 1, "the key-only work isn't outstanding")
        #expect(returned.arrivalCount == 0, "the caller returned before its cleanup")
        entry.open()
        #expect(await withinHangBound { await disconnect.value }, "the caller never returned")
        #expect(await port.leaveWork == 0)
        #expect(await port.disconnectAnswers.isEmpty)
        #expect(await port.disconnectTransfers == 0, "the key-only end's transfer outlived its cleanup")
    }

    /// #546 B3-1c PR 4 plan D8: the last session's leave, after its keeper leave and the sync it
    /// triggers, clears the player: sync cache, slot, lanes; its caller returns. Mutant: skip
    /// the clear in `leaveCompleted` (the player's state outlives its last session).
    @Test("D8: the last session's leave clears the player's cache, slot and lanes")
    func lastSessionLeaveClearsThePlayer() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: p1)
        try #require(await f.adapter.getPlayerSlot(for: p1) != nil, "control: no slot")
        try #require(await f.adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(p1), "control: no sync cache")
        #expect(await withinHangBound { await f.adapter.onDisconnect(sessionID: self.s1, clientID: self.c1) }, "the caller never returned")
        #expect(await f.keeper.currentState().leaves == 1)
        #expect(await f.adapter.getPlayerSlot(for: p1) == nil, "the last session's leave kept the slot")
        #expect(await !f.adapter.syncEngineForTesting().hasReceivedFirstSyncForTesting(p1), "the last session's leave kept the sync cache")
        let lanes = await f.adapter.membershipLanesForTesting()
        #expect(lanes.sessions.isEmpty && lanes.land.isFree, "lanes left: \(lanes)")
    }

    /// D8's protection: a join of the player in flight (its keeper join held) when the last
    /// session's leave completes keeps the player's slot, which that join is about to use.
    @Test("D8: a join of the player in flight at the leave's completion keeps the player's slot")
    func liveJoinKeepsTheSlot() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: p1)
        let slot = try #require(await f.adapter.getPlayerSlot(for: p1))
        let leave = TestGate(), keeperJoin = TestGate()
        defer { leave.open(); keeperJoin.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>()
            .on(.leave, arrival: 1) { await leave.arrive() }
            .on(.join, arrival: 1) { await keeperJoin.arrive() }.hook)
        let disconnect = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await leave.waitForArrivals(1), "control: the leave never held")
        await f.adapter.onConnect(sessionID: s2, clientID: c2)
        // By mail the join is posted behind the held leave, and reaches its own hold after it.
        let mail = f.adapter.membershipChannel == .mail, port = AdapterTestPort(adapter: f.adapter)
        let posted = await port.attemptRequestsMade
        let join = Task { [s2, c2, p1] in
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; a rejoin in flight at the leave's completion
                playerSession: PlayerSession(playerID: p1.rawValue, deviceID: "dev", metadata: [:]),
                clientID: c2, sessionID: s2, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
        }
        if mail {
            try #require(await pollUntil { await port.attemptRequestsMade == posted + 1 }, "control: the rejoin was never posted") // wall-clock: the count has no event to wait on
        } else {
            try #require(await keeperJoin.waitForArrivals(1), "control: the rejoin never reached the keeper")
        }
        leave.open()
        #expect(await withinHangBound { await disconnect.value }, "the old leave's caller never returned")
        #expect(await f.adapter.getPlayerSlot(for: p1) == slot, "the leave's clear released the in-flight join's slot")
        keeperJoin.open()
        #expect(try await join.value != nil)
        #expect(await f.adapter.getPlayerSlot(for: p1) == slot)
    }

    /// #1740 MF2, the contended case of behaviour change 4 (maintainer's option 甲): another
    /// session's leave holds `.membership` (`.leaving`), so a disconnect queued behind a join
    /// start on session B gets B's lane at the start's exit but still waits for the land lane.
    /// The start's keeper join lands first and binds; the disconnect then decides a joined
    /// player and leaves normally: OnJoin, then OnLeave, as on main. The land sees a consistent
    /// pair either way (the uncontended case voids the join: R2-h).
    @Test("MF2: with the land lane held, a start then a disconnect on one session: OnJoin, then OnLeave", .callsOnly("the disconnect waits for the land's lane, so the join lands first; by mail it decides on its session's lane alone (decided on #546) and ends the join: TransportAdapterRegisterSessionTests \"R2-h: joinDeadline first: the start leaves its session's queue, and the owner's release hands the lane to the next item\" and MailedBudgetTests \"C6: a session the router removes while it joins never joins, as by calls\""))
    func contendedStartThenDisconnectJoinsThenLeaves() async throws {
        let f = await RegisterSessionFixture()
        let pB = PlayerID("pB"), sB = SessionID("sB"), cB = ClientID("cB")
        try await f.libraryJoin(s1, c1, as: p1)
        let leave = TestGate(), entry = TestGate()
        defer { leave.open(); entry.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        let leaveA = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await leave.waitForArrivals(1), "control: A's leave never held")
        await f.adapter.onConnect(sessionID: sB, clientID: cB)
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinStartEntry, arrival: 1) { await entry.arrive() }.hook)
        let start = Task {
            try await f.adapter.performJoin( // keeper-entry: allow the fixture's own adapter; a start beside a held leave
                playerSession: PlayerSession(playerID: pB.rawValue, deviceID: "dev", metadata: [:]),
                clientID: cB, sessionID: sB, authInfo: nil, joinResponse: RegisterSessionFixture.joinResponse)
        }
        try #require(await entry.waitForArrivals(1), "control: the start never took B's lane")
        let disconnectDone = TestGate()
        disconnectDone.open()
        let disconnectB = Task {
            await f.adapter.onDisconnect(sessionID: sB, clientID: cB)
            await disconnectDone.arrive()
        }
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.sessions[sB]?.queue.count == 1 }, "control: B's disconnect didn't queue behind the start")
        let before = await f.keeper.currentState()
        entry.open()
        let joined = try await start.value
        #expect(joined != nil, "the start wasn't bound while the land lane was held")
        #expect(await f.keeper.currentState().joins == before.joins + 1, "B's OnJoin didn't run")
        #expect(await AdapterTestPort(adapter: f.adapter).disconnectsDecided == 1, "B's disconnect decided while the land lane was held")
        #expect(disconnectDone.arrivalCount == 0, "B's disconnect answered before A's leave")
        leave.open()
        await leaveA.value
        #expect(await withinHangBound { await disconnectB.value }, "B's disconnect never returned")
        #expect(await f.keeper.currentState().leaves == before.leaves + 2, "A's and B's OnLeave didn't each run once")
        #expect(await f.adapter.membershipSessionIDs(for: pB).isEmpty)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    /// D5/D9: a completion with another ticket, or a second one with the right ticket after the
    /// first, changes nothing: no lane is freed, no replacement owner released. Mutant: skip the
    /// ticket or owner comparison in `leaveCompleted`.
    @Test("D5/D9: a wrong-ticket or duplicate completion frees nothing and releases no replacement", .callsOnly("the leave's completion and its ticket, which mail doesn't have; by mail a reply carries its token: AdapterAttemptsTests \"#1770: two attempts in a row, and their ends, never share a token\" and AdapterAttemptsTests \"a used token while another session's end is out settles nothing\""))
    func wrongAndDuplicateCompletions() async throws {
        let f = await RegisterSessionFixture()
        try await f.libraryJoin(s1, c1, as: p1)
        try await f.libraryJoin(s2, c2, as: p2)
        let leave = TestGate()
        defer { leave.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await leave.arrive() }.hook)
        let first = Task { [s1, c1] in await f.adapter.onDisconnect(sessionID: s1, clientID: c1) }
        try #require(await leave.waitForArrivals(1))
        guard case .leaving(let ticket)? = await f.adapter.membershipLanesForTesting().land.owner else {
            Issue.record("control: the leave doesn't own .membership"); return
        }
        let wrong = await f.adapter.modelQuery("test", .leaveCompleted(ticket: ticket &+ 1000, player: p1))
        #expect(wrong.map { if case .applied(false) = $0 { true } else { false } } == true, "a wrong ticket completed: \(String(describing: wrong))")
        #expect(await f.adapter.membershipLanesForTesting().land.owner == .leaving(ticket), "a wrong ticket freed the leave's lanes")
        leave.open()
        #expect(await withinHangBound { await first.value }, "the first disconnect never returned")
        // A replacement owner: s2's disconnect, held at its own keeper leave.
        let second = TestGate()
        defer { second.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.leave, arrival: 1) { await second.arrive() }.hook)
        let replacement = Task { [s2, c2] in await f.adapter.onDisconnect(sessionID: s2, clientID: c2) }
        try #require(await second.waitForArrivals(1))
        let owner = await f.adapter.membershipLanesForTesting().land.owner
        let duplicate = await f.adapter.modelQuery("test", .leaveCompleted(ticket: ticket, player: p1))
        #expect(duplicate.map { if case .applied(false) = $0 { true } else { false } } == true, "a duplicate completion applied")
        #expect(await f.adapter.membershipLanesForTesting().land.owner == owner, "a duplicate completion released the replacement's owner")
        second.open()
        #expect(await withinHangBound { await replacement.value }, "the replacement's disconnect never returned")
        #expect(await f.keeper.currentState().leaves == 2)
        #expect(await f.adapter.membershipLanesForTesting().allFree)
    }

    #if DEBUG
    /// D19: the disconnect's commit ends the join waiter's flip timer key (#1679 `endingKeys`),
    /// before its deadline; a later attempt under the same session ID arms its own, which lives.
    /// Mutant: don't end the arm in `detachApply` (the old key stays live).
    @Test("D19: the disconnect ends its flip timer key; a reused ID's new arm survives")
    func flipTimerEndedAndReplacementSurvives() async throws {
        let f = await RegisterSessionFixture()
        await f.adapter.setJoinFlipLimitsForTesting(timeout: .seconds(3600), budget: nil)
        await f.adapter.setJoinFlipHeldForTesting(true)
        func admit(_ client: ClientID) async throws -> UInt64 {
            await f.adapter.onConnect(sessionID: s1, clientID: client)
            let admission = try await f.adapter.admitJoin( // keeper-entry: allow a waiter held before its flip
                playerSession: PlayerSession(playerID: p1.rawValue), clientID: client, sessionID: s1, authInfo: nil,
                joinResponse: RegisterSessionFixture.joinResponse)
            try #require(admission != nil, "control: not admitted")
            await f.adapter.waitForJoinAnswerOwedIdleForTesting()
            return try #require(await f.adapter.flipArmForTesting(s1), "control: no flip arm")
        }
        // A reused session ID joins again only once the ended-session set evicted it.
        await f.adapter.setEndedSessionCapacityForTesting(1)
        let old = try await admit(c1)
        #expect(await f.adapter.isLiveKey(.flipTimer(old)), "control: the arm's key isn't live")
        await f.adapter.onDisconnect(sessionID: s1, clientID: c1)
        #expect(await !f.adapter.isLiveKey(.flipTimer(old)), "the disconnect left the old flip timer live")
        // Another session's end evicts s1's tombstone.
        await f.adapter.onConnect(sessionID: SessionID("evict"), clientID: ClientID("evict"))
        await f.adapter.onDisconnect(sessionID: SessionID("evict"), clientID: ClientID("evict"))
        let new = try await admit(c2)
        #expect(new != old)
        #expect(await f.adapter.isLiveKey(.flipTimer(new)), "the reused ID's new arm isn't live")
        #expect(await !f.adapter.isLiveKey(.flipTimer(old)))
        await f.adapter.setJoinFlipHeldForTesting(false)
    }
    #endif
}

