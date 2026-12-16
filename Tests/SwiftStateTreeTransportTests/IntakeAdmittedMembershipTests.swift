// Tests/SwiftStateTreeTransportTests/IntakeAdmittedMembershipTests.swift
//
// #1055: a frame the adapter checked against its sender's membership (#1039) reaches the
// keeper's intake later. A leave in between removes the entry, and the intake's sender check
// passed a player with no entry (the direct-caller rule), so the frame was applied. A leave and
// a join under the same IDs passed the client and session compare, so the frame was applied as
// the new membership. The fix carries the keeper entry generation the session was admitted under
// (`SenderTicket`) with the input, and the intake checks it.
//
// The windows are forced with real suspensions, never timing:
// - the tickless freeze: the core's freeze barrier, which holds the input and steps its intake
//   at the resume;
// - the adapter's `.inboundRouteCall` hold, at the routing table's nonisolated async call;
// - a kick's leave whose OnLeave resolvers run, after the kicked entry is removed.
// During the window only the keeper changes: an adapter leave invalidates the stamp first, and
// #1053's check then drops the frame before the intake.
//
// Each test is in one of four classes (the PR body lists them):
// - fails first on main, through today's API: T1, T2, T2k, T6, T6r;
// - red under m1 (the intake treats `.entry` as `.unfenced`, main's check), shown on this
//   branch instead of on main: T4c and T1d, written after the fix (T4c's control is the
//   route-call gate), and Tk, whose control waits for the intake's probe label, which main doesn't have;
// - lands with the fix (it needs `SenderTicket` or the probe labels): T4a, T4b, T5, T6t, T6d,
//   T8, T8d, and the membership coordinator's ticket cases;
// - guards, green before and after: T7, T9, and the unfenced pin.

import Foundation
import Synchronization
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTreeTransport

@StateNodeBuilder
struct IntakeFenceState: StateNodeProtocol {
    @Sync(.broadcast) var total: Int = 0
    @Sync(.broadcast) var log: [String] = []
}

@Payload
struct IntakeFenceAdd: ActionPayload {
    typealias Response = IntakeFenceAddResponse
    let amount: Int
}

@Payload
struct IntakeFenceAddResponse: ResponsePayload {
    let total: Int
}

@Payload
struct IntakeFenceBump: ClientEventPayload {
    let amount: Int
}

/// An action whose resolver waits at the gate keyed `key` when one is set.
@Payload
struct IntakeFenceResolved: ActionPayload {
    typealias Response = IntakeFenceAddResponse
    let amount: Int
    let key: String
}

@PlainData
struct IntakeFenceGateOutput: ResolverOutput {}

/// A join or leave resolver that waits at its land's gate when one is set.
struct IntakeFenceGateResolver: ContextResolver {
    typealias Output = IntakeFenceGateOutput
    static let gates = Mutex<[String: TestGate]>([:])
    static func resolve(ctx: ResolverContext) async throws -> IntakeFenceGateOutput {
        if let gate = gates.withLock({ $0[ctx.landID] }) { await gate.arrive() }
        return IntakeFenceGateOutput()
    }
}

/// The resolver of `IntakeFenceResolved`: it waits at the gate keyed by the action's key.
@PlainData
struct IntakeFenceActionResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = IntakeFenceGateOutput
    let key: String

    func resolve(_ deps: NoServices) async throws -> IntakeFenceGateOutput {
        let key = key
        if let gate = IntakeFenceGateResolver.gates.withLock({ $0[key] }) { await gate.arrive() }
        return IntakeFenceGateOutput()
    }
}

/// The client input a case sends.
enum IntakeFenceInput: String, Sendable, CaseIterable, CustomTestStringConvertible {
    case action
    case clientEvent

    var testDescription: String { rawValue }
}

/// The land a fixture runs.
enum IntakeFenceLand: String, Sendable, CustomTestStringConvertible {
    /// No Tick: an intake waits while the keeper is frozen.
    case tickless
    /// An hour's tick, stepped by nobody: an intake answers at once and its input waits.
    case tick
    /// Tickless, with OnJoin and OnLeave resolvers that wait at the land's gate when one is set.
    case resolvers

    var testDescription: String { rawValue }
}

private func makeIntakeFenceLand(_ kind: IntakeFenceLand, id: String) -> LandDefinition<IntakeFenceState> {
    switch kind {
    case .tickless:
        return Land(id, using: IntakeFenceState.self) {
            AccessControl { UnverifiedTakeover() }  // takes over by name through the adapter, without a token (#1097 step 6)
            ClientEvents { Register(IntakeFenceBump.self) }
            Rules {
                OnJoin { state, _ in state.log.append("join") }
                OnLeave { state, _ in state.log.append("leave") }
                HandleAction(IntakeFenceAdd.self) { state, action, _ in
                    state.total += action.amount
                    state.log.append("action")
                    return IntakeFenceAddResponse(total: state.total)
                }
                HandleEvent(IntakeFenceBump.self) { state, event, _ in
                    state.total += event.amount
                    state.log.append("event")
                }
            }
        }
    case .tick:
        return Land(id, using: IntakeFenceState.self) {
            AccessControl { UnverifiedTakeover() }  // takes over by name through the adapter, without a token (#1097 step 6)
            ClientEvents { Register(IntakeFenceBump.self) }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
            Rules {
                OnJoin { state, _ in state.log.append("join") }
                OnLeave { state, _ in state.log.append("leave") }
                HandleAction(IntakeFenceAdd.self) { state, action, _ in
                    state.total += action.amount
                    state.log.append("action")
                    return IntakeFenceAddResponse(total: state.total)
                }
                HandleEvent(IntakeFenceBump.self) { state, event, _ in
                    state.total += event.amount
                    state.log.append("event")
                }
            }
        }
    case .resolvers:
        return Land(id, using: IntakeFenceState.self) {
            AccessControl { UnverifiedTakeover() }  // takes over by name through the adapter, without a token (#1097 step 6)
            ClientEvents { Register(IntakeFenceBump.self) }
            Rules {
                OnJoin(resolvers: IntakeFenceGateResolver.self) { state, _, _ in state.log.append("join") }
                OnLeave(resolvers: IntakeFenceGateResolver.self) { state, _, _ in state.log.append("leave") }
                HandleAction(IntakeFenceResolved.self).prepare { _, action, _ in IntakeFenceActionResolver(key: action.key) } apply: {
                    state, action, _, _ in
                    state.total += action.amount
                    state.log.append("resolved")
                    return IntakeFenceAddResponse(total: state.total)
                }
                HandleAction(IntakeFenceAdd.self) { state, action, _ in
                    state.total += action.amount
                    state.log.append("action")
                    return IntakeFenceAddResponse(total: state.total)
                }
                HandleEvent(IntakeFenceBump.self) { state, event, _ in
                    state.total += event.amount
                    state.log.append("event")
                }
            }
        }
    }
}

private actor IntakeFenceTransport: Transport {
    var delegate: TransportDelegate?

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}
    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {}
    let closed = TestGate()

    init() { closed.open() }

    /// The close codes sent, per session (#1069: T4d reads the retire's 4018).
    private(set) var closeCodes: [SessionID: [UInt16]] = [:]
    func closeSession(_ sessionID: SessionID, with close: SessionClose) async {
        closeCodes[sessionID, default: []].append(close.code)
        await closed.arrive()
    }
    nonisolated var supportsCloseSession: Bool { true }
}

extension LiveLandTurns {
    /// Sets the core side's probe (the facade's `setInTurnProbeForTesting` sets the actor's).
    func setProbeForIntakeFence(_ probe: @escaping @Sendable (String) -> Void) {
        store.withSide { $0.probe = probe }
    }
}

extension LiveLandTurns {
    func stateForIntakeFence() -> IntakeFenceState { core.read { $0.state as! IntakeFenceState } }
    func generationForIntakeFence(_ playerID: PlayerID) -> Epoch? { core.read { $0.players[playerID]?.generation } }
}

/// Where a fixture keeps its notice hold (#1069).
private final class NoticeHoldBox: Sendable {
    let hold = Mutex<EntryNoticeHold?>(nil)
}

private struct IntakeFenceFixture {
    let landID: String
    let keeper: LandKeeper<IntakeFenceState>
    let adapter: TransportAdapter
    private let transport: IntakeFenceTransport
    /// Every probe label the keeper emits, in order.
    let probes = EventLog()
    let player = PlayerID("p1")
    let client = ClientID("c1")
    let session = SessionID("s1")

    /// `recording`: the keeper records (the core's record effects then take `.turnRecord`).
    init(land: IntakeFenceLand = .tickless, recording: Bool = false) async {
        let landID = "intake-fence-\(UUID().uuidString)"
        self.landID = landID
        transport = IntakeFenceTransport()
        let definition = makeIntakeFenceLand(land, id: landID)
        keeper = LandKeeper(definition: definition, initialState: IntakeFenceState(), enableLiveStateHashRecording: recording, autoStartLoops: false, landID: landID)
        adapter = TransportAdapter(keeper: keeper, transport: transport, landID: landID)
        FixtureKeepers.register(keeper)
        await transport.setDelegate(adapter)
        await keeper.setTransport(adapter)
        let probes = probes
        let probe: @Sendable (String) -> Void = { probes.append($0) }
        await keeper.liveTurns!.setProbeForIntakeFence(probe)
    }

    /// The library's join: the keeper's join and the in-turn admission, in the membership queue.
    func libraryJoin(_ session: SessionID? = nil, _ client: ClientID? = nil) async throws {
        let session = session ?? self.session, client = client ?? self.client
        await adapter.onConnect(sessionID: session, clientID: client)
        let response = testJoinResponseBuilder(landID: await adapter.landIDForOutbound)
        let result = try await joinSteppingTicksOnTickLand(keeper) { try await adapter.performJoin( // keeper-entry: allow the fixture's own adapter; the in-turn join with a JoinResponse (#1333)
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client, sessionID: session, authInfo: nil, joinResponse: response
        ) }
        _ = try #require(result)
    }

    /// A host's join: the keeper's join, then the public `registerSession`.
    func hostJoin() async throws {
        await adapter.onConnect(sessionID: session, clientID: client)
        try await keeperJoin()
        await adapter.registerSession(sessionID: session, clientID: client, playerID: player, authInfo: nil)
    }

    /// The keeper's join alone, under the fixture's IDs unless told otherwise: a change the
    /// adapter doesn't see. On the tick land it steps the ticks the join flow commits at (and a
    /// rejoin's wait for the leave's apply, #1097 step 6).
    /// `steppingTicks`: step the ticks even off the tick land's plain join (a rejoin waits for
    /// the leave's tick).
    func keeperJoin(_ player: PlayerID? = nil, _ client: ClientID? = nil, steppingTicks: Bool = false) async throws {
        let player = player ?? self.player, client = client ?? self.client
        let keeper = keeper, session = session
        let join: @Sendable () async throws -> JoinDecision = {
            try await keeper.join(
                session: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:], isVerified: true),
                clientID: client, sessionID: session, services: LandServices()
            )
        }
        let decision = steppingTicks
            ? try await joinSteppingTicks(keeper, join)
            : try await joinSteppingTicksOnTickLand(keeper, join)
        guard case .allow = decision else {
            Issue.record("the keeper's join was denied")
            return
        }
    }

    /// The keeper's entry notices, parked from the first keeper-only leave on (#1069).
    let noticeHold = NoticeHoldBox()

    /// The keeper's leave alone: a change the adapter doesn't see. Since #1069 the keeper's
    /// removal notice retires a session bound to the entry and closes it with 4018; these rows
    /// test the intake's stamp fence, which covers the frames stepped between the removal and
    /// that retire, so the notices are parked from here on (`holdEntryNoticesForTesting`): the
    /// adapter's marks and bindings stay as they were before the leave. `releaseNotices` steps
    /// them.
    func keeperLeave(_ player: PlayerID? = nil, _ client: ClientID? = nil) async throws {
        let player = player ?? self.player, client = client ?? self.client
        let adapter = adapter
        noticeHold.hold.withLock { if $0 == nil { $0 = adapter.holdEntryNoticesForTesting() } }
        let before = await adapter.entryMarksForRetireTests(player)
        try await keeper.leave(playerID: player, clientID: client, sessionID: session)
        #expect(await generation(of: player) == nil, "control: the leave removed the entry")
        #expect(await adapter.entryMarksForRetireTests(player) == before, "control: the removal notice wasn't parked")
    }

    var closed: TestGate { transport.closed }

    /// The close codes the transport sent the session.
    func closeCodes(_ session: SessionID) async -> [UInt16] { await transport.closeCodes[session] ?? [] }

    /// Posts the parked notices and steps them (#1069): returns how many sessions they retired.
    func releaseNotices() async -> Int {
        let before = await adapter.sessionsRemovedByHost
        noticeHold.hold.withLock { $0.take() }?.release()
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
        return await adapter.sessionsRemovedByHost - before
    }

    func frame(_ input: IntakeFenceInput, amount: Int) throws -> Data {
        switch input {
        case .action:
            let envelope = ActionEnvelope(
                typeIdentifier: String(describing: IntakeFenceAdd.self),
                payload: AnyCodable(IntakeFenceAdd(amount: amount))
            )
            return try JSONEncoder().encode(TransportMessage.action(requestID: "a-\(amount)", action: envelope))
        case .clientEvent:
            return try JSONEncoder().encode(
                TransportMessage.event(event: .fromClient(event: AnyClientEvent(IntakeFenceBump(amount: amount))))
            )
        }
    }

    /// Sends a frame through the adapter, from the fixture's session unless told otherwise.
    func send(_ input: IntakeFenceInput, amount: Int, from session: SessionID? = nil) throws -> Task<Void, Never> {
        let adapter = adapter, session = session ?? self.session
        let data = try frame(input, amount: amount)
        return Task { await adapter.onMessage(data, from: session) }
    }

    /// Freezes the keeper and sends a frame through the adapter. Returns once the frame passed
    /// the adapter's membership check and its intake waits in the freeze: the window.
    func sendHeldInFreeze(_ input: IntakeFenceInput, amount: Int) async throws -> Task<Void, Never> {
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(600)), "control: the keeper froze")
        let sender = try send(input, amount: amount)
        #expect(await probes.waitFor { $0.contains("input-held-frozen") }, "control: the intake waits in the freeze")
        return sender
    }

    /// Resumes the freeze from a `defer`: a test that throws before its release doesn't leave
    /// the held input parked until the time limit. A second resume of the generation is a no-op.
    func resumeOnExit() {
        let keeper = keeper
        Task { await keeper.debugResume(generation: 1) }
    }

    /// Releases the freeze and waits for the held frame's handling to end.
    func release(_ sender: Task<Void, Never>) async {
        await keeper.debugResume(generation: 1)
        await sender.value
    }

    /// Waits until an intake took a frame in.
    func waitForIntake() async -> Bool {
        await probes.waitFor { $0.contains { $0.hasPrefix("intake-ticket ") } }
    }

    /// The player's entry generation, nil without an entry (the core's, on the core path).
    var generation: Epoch? {
        get async { await generation(of: player) }
    }

    func generation(of player: PlayerID) async -> Epoch? {
        if let core = keeper.liveTurns { return await core.generationForIntakeFence(player) }
        return await keeper.entrySession(for: player)?.generation
    }

    var state: IntakeFenceState {
        get async {
            if let core = keeper.liveTurns { return await core.stateForIntakeFence() }
            return await keeper.currentState()
        }
    }

    /// The tickets the intakes saw, in order (`"intake-ticket <ticket>"`).
    var intakeTickets: [String] { labels("intake-ticket ") }
    /// The intake's refusals, by reason (`"sender-refused <reason>"`).
    var refusals: [String] { labels("sender-refused ") }

    private func labels(_ prefix: String) -> [String] {
        probes.events.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
}

@Suite(
    "#1055: the keeper's intake refuses a frame whose admitted membership ended",
    .timeLimit(.minutes(2)), .resolverDeadlinesOff, .drainsFixtureKeepers
)
struct IntakeAdmittedMembershipTests {
    // MARK: Fails first on main

    @Test(
        "T1: a frame whose sender leaves (keeper only) while its intake waits in the freeze isn't applied",
        arguments: IntakeFenceInput.allCases
    )
    func leaveInFreezeWindow(_ input: IntakeFenceInput) async throws {
        let f = await IntakeFenceFixture()
        try await f.libraryJoin()
        defer { f.resumeOnExit() }
        let sender = try await f.sendHeldInFreeze(input, amount: 7)
        try await f.keeperLeave()
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the frame of a membership that ended isn't applied")
        #expect(state.log == ["join", "leave"])
        #expect(f.refusals == ["left"])
    }

    @Test(
        "T1d: a frame parked in the freeze whose session disconnects through the adapter (unbind, then the keeper's leave) isn't applied",
        arguments: IntakeFenceInput.allCases
    )
    func adapterDisconnectInFreezeWindow(_ input: IntakeFenceInput) async throws {
        // The adapter case of the freeze window: the frame passed #1053's check before the
        // disconnect invalidated the stamp, so only the keeper's intake can refuse it.
        let f = await IntakeFenceFixture()
        try await f.libraryJoin()
        defer { f.resumeOnExit() }
        let sender = try await f.sendHeldInFreeze(input, amount: 7)
        await f.adapter.onDisconnect(sessionID: f.session, clientID: f.client)
        #expect(await f.generation == nil, "control: the disconnect's keeper leave removed the entry")
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the frame of a session that disconnected isn't applied")
        #expect(state.log == ["join", "leave"])
        #expect(f.refusals == ["left"])
    }

    @Test(
        "T2: a frame whose sender leaves and joins again under the same IDs in the freeze window isn't applied as the new membership",
        arguments: IntakeFenceInput.allCases
    )
    func rejoinInFreezeWindow(_ input: IntakeFenceInput) async throws {
        let f = await IntakeFenceFixture()
        try await f.libraryJoin()
        defer { f.resumeOnExit() }
        let sender = try await f.sendHeldInFreeze(input, amount: 7)
        try await f.keeperLeave()
        try await f.keeperJoin()
        #expect(await f.generation != nil, "control: the rejoin inserted an entry")
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the old membership's frame isn't applied as the new one's")
        #expect(state.log == ["join", "leave", "join"])
        #expect(f.refusals == ["replaced"])
    }

    @Test(
        "T4c: a frame held at the routing call (a real suspension) whose sender's keeper entry ends there isn't applied",
        arguments: IntakeFenceInput.allCases
    )
    func keeperChangeAtRouteCall(_ input: IntakeFenceInput) async throws {
        // `@Test(arguments:)` takes at most two collections: the rejoin axis is a loop, one
        // fixture per row.
        for rejoins in [false, true] {
            let f = await IntakeFenceFixture()
            try await f.libraryJoin()
            let gate = TestGate()
            defer { gate.open() }
            let holds = HoldRegistry<TransportAdapterHoldPoint>().on(.inboundRouteCall, arrival: 1) { await gate.arrive() }
            await f.adapter.installHolds(holds.hook)
            let sender = try f.send(input, amount: 7)
            #expect(await gate.waitForArrivals(1), "control: the frame passed the stamp's capture and waits at the route call")
            // Only the keeper changes: the adapter keeps the session's stamp, so #1053's check
            // after the route passes and the intake decides.
            try await f.keeperLeave()
            if rejoins { try await f.keeperJoin() }
            gate.open()
            await sender.value

            #expect(await f.state.total == 0, "the frame of a membership that ended isn't applied (rejoins: \(rejoins))")
            #expect(f.refusals == [rejoins ? "replaced" : "left"])
            // #1069: the removal, stepped now, retires the session still bound to the ended entry.
            #expect(await f.releaseNotices() == 1, "the session wasn't retired (rejoins: \(rejoins))")
            #expect(await f.adapter.isJoined(sessionID: f.session) == false)
        }
    }

    @Test(
        "Tk: a frame of a session whose entry a second session's join kicked, sent while the kick's OnLeave resolvers run, never reaches the keeper", .joinBudgetOff,
        arguments: IntakeFenceInput.allCases
    )
    func kickWindowOfSecondSessionJoin(_ input: IntakeFenceInput) async throws {
        // The core runs the kicked player's OnLeave resolvers as effects, the join waiting at
        // the join flow's takeover gate: the same window.
        let f = await IntakeFenceFixture(land: .resolvers)
        try await f.libraryJoin()
        let gate = TestGate()
        IntakeFenceGateResolver.gates.withLock { $0[f.landID] = gate }
        defer {
            gate.open()
            _ = IntakeFenceGateResolver.gates.withLock { $0.removeValue(forKey: f.landID) }
        }

        // The player's second session joins: the keeper kicks the first session's entry, and the
        // kick's leave waits in its OnLeave resolvers, after the removal. The removal step
        // retires the first session at the adapter (#1097 step 6, §4.7.4), where before it stayed
        // bound until the second session's admission and the keeper's intake had to refuse it.
        let s2 = SessionID("s2"), c2 = ClientID("c2")
        let second = Task { try await f.libraryJoin(s2, c2) }
        #expect(await gate.waitForArrivals(1), "control: the kick's leave waits in OnLeave's resolvers")
        #expect(await f.generation == nil, "control: the kicked entry is removed")
        #expect(await f.adapter.membershipSessionIDs(for: f.player).isEmpty, "the kicked session is still a member during the kick")
        let sender = try f.send(input, amount: 7)
        // The adapter finds no player for the session and drops the frame: no intake sees it.
        await sender.value
        #expect(f.intakeTickets.isEmpty, "the kicked session's frame reached the keeper's intake")
        gate.open()
        try await second.value

        #expect(await f.state.total == 0, "the kicked session's frame isn't applied")
        #expect(f.refusals.isEmpty)
    }

    @Test(
        "T6: a frame of a session registered through the public registerSession, whose keeper entry ends in the freeze window, isn't applied",
        arguments: IntakeFenceInput.allCases
    )
    func registeredSessionLeaveInWindow(_ input: IntakeFenceInput) async throws {
        // Both paths since #700 4d-5 PR C: the public `registerSession` reads `entrySession`,
        // which the facade forwards to the core.
        let f = await IntakeFenceFixture()
        try await f.hostJoin()
        defer { f.resumeOnExit() }
        let sender = try await f.sendHeldInFreeze(input, amount: 7)
        try await f.keeperLeave()
        await f.release(sender)

        let state = await f.state
        #expect(state.total == 0, "the frame of a membership that ended isn't applied")
        #expect(state.log == ["join", "leave"])
        #expect(f.refusals == ["left"])
    }

    // MARK: Lands with the fix

    @Test("T4a: the library's in-turn admission binds the session to the inserted entry's generation")
    func inTurnAdmissionPublishesTheGeneration() async throws {
        let f = await IntakeFenceFixture()
        try await f.libraryJoin()
        let generation = try #require(await f.generation)
        try await f.send(.action, amount: 7).value

        #expect(f.intakeTickets == ["\(SenderTicket.entry(generation))"])
        #expect(await f.state.total == 7)
    }

    /// The core's version of T4b (K2-3, replacing `nonDeferringJoinGapFrameCarriesTheGeneration`):
    /// the core has no `.inputDrain` hold, so the join is held at its OnJoin input turn's record
    /// (`.turnRecord`, on a recording land): the admission has bound the session, the OnJoin turn
    /// has stepped, and the join hasn't returned, since it returns once that record is taken.
    @Test("T4b on the core: a frame sent while a non-deferring join waits for its OnJoin input turn's record carries the inserted entry's generation")
    func nonDeferringJoinGapFrameCarriesTheGenerationOnTheCore() async throws {
        let f = await IntakeFenceFixture(recording: true)
        // The initialization's record takes `.turnRecord` too: it is over before the hold goes in.
        await f.keeper.awaitInitialization()
        let record = TestGate()
        defer { record.open() }
        let arrivals = IntakeFenceArrivals()
        await f.keeper.installHolds { point in
            guard point == .turnRecord, arrivals.next() == 1 else { return }
            await record.arrive()
        }
        let join = Task { try await f.libraryJoin() }
        #expect(await record.waitForArrivals(1), "control: the join waits for its OnJoin input turn's record")
        let generation = try #require(await f.generation)
        let sender = try f.send(.action, amount: 7)
        #expect(await f.waitForIntake(), "control: the frame reached the intake")

        #expect(f.intakeTickets == ["\(SenderTicket.entry(generation))"], "the admission published the generation, not the join's return")
        record.open()
        try await join.value
        await sender.value
    }

    /// One row of the differential: a ticket against the keeper's state when it is sent.
    enum TicketRow: String, Sendable, CaseIterable, CustomTestStringConvertible {
        /// The current entry's generation.
        case matching
        /// The generation of an entry the player left.
        case staleAfterLeave
        /// The generation of an entry a same-ID rejoin replaced.
        case staleAfterRejoin
        /// `.unfenced` after the player left: a direct caller, today's rule.
        case unfencedAfterLeave

        var testDescription: String { rawValue }
    }

    /// The facade's ticketed entries (the adapter's two) and its unfenced public one.
    enum FacadeEntry: String, Sendable, CaseIterable {
        case submitAction
        case handleClientEvent
        case handleActionEnvelope
    }

    @Test(
        "T5: each intake site answers a ticket the same way on both paths, on tickless and tick lands",
        arguments: TicketRow.allCases
    )
    func ticketDifferential(_ row: TicketRow) async throws {
        // `@Test(arguments:)` takes at most two collections: the land axis is a loop.
        for land in [IntakeFenceLand.tickless, .tick] {
            for entry in FacadeEntry.allCases {
                // `handleActionEnvelope` is public and unfenced: only its unfenced row applies.
                if entry == .handleActionEnvelope, row != .unfencedAfterLeave { continue }
                let f = await IntakeFenceFixture(land: land)
                try await f.keeperJoin()
                let first = try #require(await f.generation)
                let ticket: SenderTicket
                switch row {
                case .matching:
                    ticket = .entry(first)
                case .staleAfterLeave:
                    try await f.keeperLeave()
                    ticket = .entry(first)
                case .staleAfterRejoin:
                    try await f.keeperLeave()
                    // On the tick land the rejoin waits for the leave's apply (#1097 step 6).
                    try await f.keeperJoin(steppingTicks: land == .tick)
                    ticket = .entry(first)
                case .unfencedAfterLeave:
                    try await f.keeperLeave()
                    ticket = .unfenced
                }
                let envelope = ActionEnvelope(typeIdentifier: String(describing: IntakeFenceAdd.self), payload: AnyCodable(IntakeFenceAdd(amount: 7)))
                var answer = "accepted"
                do {
                    switch entry {
                    case .submitAction:
                        _ = try await f.keeper.submitAction(envelope, playerID: f.player, clientID: f.client, sessionID: f.session, ticket: ticket)
                    case .handleClientEvent:
                        try await f.keeper.handleClientEvent(AnyClientEvent(IntakeFenceBump(amount: 7)), playerID: f.player, clientID: f.client, sessionID: f.session, ticket: ticket)
                    case .handleActionEnvelope:
                        _ = try await f.keeper.handleActionEnvelope(envelope, playerID: f.player, clientID: f.client, sessionID: f.session)
                    }
                } catch LandInputRejection.senderSuperseded {
                    answer = "refused \(f.refusals.joined(separator: ","))"
                } catch {
                    answer = "threw \(error)"
                }
                let expected: String
                switch row {
                case .matching, .unfencedAfterLeave: expected = "accepted"
                case .staleAfterLeave: expected = "refused left"
                case .staleAfterRejoin: expected = "refused replaced"
                }
                #expect(answer == expected, "\(entry.rawValue) on \(land.rawValue)")
                let sent = entry == .handleActionEnvelope ? SenderTicket.unfenced : ticket
                #expect(f.intakeTickets == ["\(sent)"], "\(entry.rawValue) on \(land.rawValue): the intake saw the ticket sent")
            }
        }
    }

    @Test(
        "T8: a ticketed input from the system player or client ID is refused with no entry; an unfenced one from another session reaches the exemption",
        arguments: ["player", "client"]
    )
    func noSystemExemptionForTicketedInput(_ which: String) async throws {
        let f = await IntakeFenceFixture()
        let playerID = which == "player" ? LandContext.systemPlayerID : f.player
        let clientID = which == "client" ? LandContext.systemClientID : f.client
        let event = AnyClientEvent(IntakeFenceBump(amount: 7))
        let keeper = f.keeper, session = f.session
        await #expect(throws: LandInputRejection.senderSuperseded) {
            try await keeper.handleClientEvent(event, playerID: playerID, clientID: clientID, sessionID: session, ticket: .entry(Epoch(rawValue: 1)))
        }
        #expect(f.refusals == ["left"])

        // The unfenced control reaches the exemption: the system ID has an entry (joined under
        // it, #1062), and the input comes from another session. Without the exemption it is
        // refused as another sender.
        try await f.keeperJoin(playerID, clientID)
        try await keeper.handleClientEvent(event, playerID: playerID, clientID: clientID, sessionID: SessionID("s-other"), ticket: .unfenced)
        #expect(await f.state.total == 7)
        #expect(f.refusals == ["left"], "the exemption passed the unfenced input")
    }

    @Test("T6t: the public registerSession binds the entry's generation, and a rebind to a player with no entry is unfenced")
    func registerSessionTickets() async throws {
        let f = await IntakeFenceFixture()
        try await f.hostJoin()
        let generation = try #require(await f.generation)
        try await f.send(.action, amount: 7).value
        #expect(f.intakeTickets == ["\(SenderTicket.entry(generation))"])

        // The session rebound to a player the keeper has no entry for: unfenced, today's rule.
        await f.adapter.registerSession(sessionID: f.session, clientID: f.client, playerID: PlayerID("p2"), authInfo: nil)
        try await f.send(.action, amount: 100).value
        #expect(f.intakeTickets.last == "\(SenderTicket.unfenced)")
        #expect(await f.state.total == 107)
    }

    /// #1069: the removal notice stepped before the frame: the retire ended the session, so the
    /// frame is dropped as an ended session's at the adapter and never reaches the intake.
    @Test("T4d: the retire runs first: a frame sent after a keeper-only leave is dropped at the adapter, and the session is closed (#1069)")
    func retireBeforeTheFrame() async throws {
        let f = await IntakeFenceFixture()
        try await f.libraryJoin()
        try await f.keeper.leave(playerID: f.player, clientID: f.client, sessionID: f.session) // keeper-entry: allow the row is about a host's keeper-only leave
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        try #require(await f.closed.waitForArrivals(1), "the session never closed")
        #expect(await f.adapter.sessionsRemovedByHost == 1, "control: the leave didn't retire the session")
        try await f.send(.action, amount: 7).value
        #expect(f.intakeTickets.isEmpty, "the frame of a retired session reached the intake: \(f.intakeTickets)")
        #expect(f.refusals.isEmpty)
        #expect(await f.state.total == 0)
        try #require(await withinHangBound { await f.adapter.waitForOutboundIdleForTesting() }, "the writer never went idle")
        #expect(await f.closeCodes(f.session) == [SessionClose.Code.removedByHost], "the client didn't get 4018")
    }

    @Test("T6d: never-downgrade keeps a dead generation: after a keeper-only leave, a registration with no entry and a keeper rejoin, the frame is refused until a re-registration")
    func neverDowngradeKeepsDeadGeneration() async throws {
        // Both paths since #700 4d-5 PR C (`entrySession`, as T6).
        let f = await IntakeFenceFixture()
        try await f.hostJoin()
        let first = try #require(await f.generation)
        try await f.keeperLeave()
        // No entry: the registration is unfenced, and the session keeps its fenced ticket.
        await f.adapter.registerSession(sessionID: f.session, clientID: f.client, playerID: f.player, authInfo: nil)
        try await f.keeperJoin()
        let second = try #require(await f.generation)
        #expect(second != first, "control: the rejoin inserted a new generation")
        try await f.send(.action, amount: 7).value
        #expect(f.intakeTickets == ["\(SenderTicket.entry(first))"])
        #expect(f.refusals == ["replaced"], "the documented choice: a dead generation is kept")
        #expect(await f.state.total == 0)

        // A registration after the insert binds the new generation.
        await f.adapter.registerSession(sessionID: f.session, clientID: f.client, playerID: f.player, authInfo: nil)
        try await f.send(.action, amount: 100).value
        #expect(f.intakeTickets.last == "\(SenderTicket.entry(second))")
        #expect(await f.state.total == 100)
        // #1069: the first entry's removal, stepped now, finds the session bound to the second.
        #expect(await f.releaseNotices() == 0, "the first entry's removal retired the session bound to the second")
        #expect(await f.adapter.isJoined(sessionID: f.session))
    }

    // MARK: Guards

    @Test("T7: a member whose join ran OnJoin resolvers sends after the join: applied")
    func onJoinResolverMemberIsApplied() async throws {
        let f = await IntakeFenceFixture(land: .resolvers)
        try await f.libraryJoin()
        try await f.send(.action, amount: 7).value

        #expect(await f.state.total == 7)
        #expect(f.refusals.isEmpty)
    }

    @Test(
        "T9: a ticketed input whose generation matches but whose client or session is another is refused (otherSender)",
        arguments: ["client", "session"]
    )
    func matchingGenerationOtherSender(_ which: String) async throws {
        let f = await IntakeFenceFixture()
        try await f.keeperJoin()
        let generation = try #require(await f.generation)
        let clientID = which == "client" ? ClientID("c-other") : f.client
        let sessionID = which == "session" ? SessionID("s-other") : f.session
        let keeper = f.keeper, player = f.player
        await #expect(throws: LandInputRejection.senderSuperseded) {
            try await keeper.handleClientEvent(AnyClientEvent(IntakeFenceBump(amount: 7)), playerID: player, clientID: clientID, sessionID: sessionID, ticket: .entry(generation))
        }
        #expect(f.refusals == ["otherSender"])
    }

    // Fails first on main too (the old frame is applied: 107); kept beside the guards it extends.
    @Test(
        "T6r: after a same-ID rejoin in the window, the old frame isn't applied and a new one is",
        arguments: IntakeFenceInput.allCases
    )
    func reregistrationAfterRejoin(_ input: IntakeFenceInput) async throws {
        let f = await IntakeFenceFixture()
        try await f.libraryJoin()
        defer { f.resumeOnExit() }
        let sender = try await f.sendHeldInFreeze(input, amount: 7)
        try await f.keeperLeave()
        // The rejoin in the window is the in-turn join of the same session and player (#1333:
        // this was the keeper's join and a re-registration).
        try await f.libraryJoin()
        await f.release(sender)
        // The re-registered membership's own frame, after the window.
        try await f.send(input, amount: 100).value

        #expect(await f.state.total == 100, "only the new membership's frame is applied")
    }

    @Test(
        "Pin: a direct keeper call with no join is applied after the player leaves in the window (the direct-caller rule)",
        arguments: IntakeFenceInput.allCases
    )
    func directCallerKeepsTodaysRule(_ input: IntakeFenceInput) async throws {
        let f = await IntakeFenceFixture()
        try await f.keeperJoin()
        defer { f.resumeOnExit() }
        #expect(await f.keeper.debugFreeze(generation: 1, timeout: .seconds(600)))
        let keeper = f.keeper
        let (player, client, session) = (f.player, f.client, f.session)
        let sender = Task {
            switch input {
            case .action:
                let envelope = ActionEnvelope(
                    typeIdentifier: String(describing: IntakeFenceAdd.self),
                    payload: AnyCodable(IntakeFenceAdd(amount: 7))
                )
                _ = try? await keeper.handleActionEnvelope(envelope, playerID: player, clientID: client, sessionID: session)
            case .clientEvent:
                try? await keeper.handleClientEvent(
                    AnyClientEvent(IntakeFenceBump(amount: 7)), playerID: player, clientID: client, sessionID: session
                )
            }
        }
        #expect(await f.probes.waitFor { $0.contains("input-held-frozen") })
        try await f.keeperLeave()
        await f.release(sender)

        #expect(await f.state.total == 7, "an unfenced caller keeps today's rule")
    }
}

@Suite("#1055: the membership coordinator's sender tickets")
struct MembershipSenderTicketTests {
    let s = SessionID("s"), p = PlayerID("p")
    let g1 = SenderTicket.entry(Epoch(rawValue: 1)), g2 = SenderTicket.entry(Epoch(rawValue: 2))

    @Test("A re-registration of the same membership takes the new ticket: written before the early return that keeps the stamp")
    func reRegistrationOverwrites() {
        let membership = MembershipCoordinator()
        let first = membership.registerPlayer(sessionID: s, playerID: p, authInfo: nil, ticket: g1)
        let again = membership.registerPlayer(sessionID: s, playerID: p, authInfo: nil, ticket: g2)
        #expect(again == first, "control: the early return kept the stamp")
        #expect(membership.admittedTicket(for: s) == g2)
    }

    @Test("An unfenced registration never replaces a fenced ticket of the same player; another player's is replaced")
    func neverDowngrades() {
        let membership = MembershipCoordinator()
        _ = membership.registerPlayer(sessionID: s, playerID: p, authInfo: nil, ticket: g1)
        _ = membership.registerPlayer(sessionID: s, playerID: p, authInfo: nil, ticket: .unfenced)
        #expect(membership.admittedTicket(for: s) == g1)
        _ = membership.registerPlayer(sessionID: s, playerID: PlayerID("p2"), authInfo: nil, ticket: .unfenced)
        #expect(membership.admittedTicket(for: s) == .unfenced)
    }

    @Test("Every end of the binding removes the ticket", arguments: ["unregister", "remove", "invalidate"])
    func removedWithTheBinding(end: String) {
        let membership = MembershipCoordinator()
        _ = membership.registerPlayer(sessionID: s, playerID: p, authInfo: nil, ticket: g1)
        switch end {
        case "unregister": membership.unregisterSession(sessionID: s)
        case "remove": membership.removeJoinedPlayer(sessionID: s)
        default: membership.invalidateMembership(sessionID: s, playerID: p)
        }
        #expect(membership.admittedTicket(for: s) == nil)
    }
}

/// Counts arrivals at a hold point, from any task.
private final class IntakeFenceArrivals: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}
