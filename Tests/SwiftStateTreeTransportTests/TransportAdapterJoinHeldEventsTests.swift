// Tests/SwiftStateTreeTransportTests/TransportAdapterJoinHeldEventsTests.swift
//
// Join PR 4b (#69): targeted events addressed to a session whose join completes in a turn are
// held from its admission to its flip, then sent right after its firstSync, in emission order.
// A join that ends without a flip discards them (counted). Over the bound, the join fails with
// `eventOverflow`, and a full plan never flips a join it also fails. A joiner whose firstSync
// doesn't encode is not flipped: it keeps its events to a later flip.

import Foundation
import Logging
import Testing
import SwiftStateTreeMessagePack
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct HeldEventsTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
}

@Payload
struct HeldEventsTestEvent: ServerEventPayload {
    let note: String
}

/// Records every frame with its target, in send order.
private actor HeldFrames: Transport {
    var delegate: TransportDelegate?
    private(set) var frames: [(data: Data, target: SwiftStateTreeTransport.EventTarget)] = []

    func setDelegate(_ delegate: TransportDelegate?) { self.delegate = delegate }
    func start() async throws {}
    func stop() async throws {}

    func send(_ message: Data, to target: SwiftStateTreeTransport.EventTarget) {
        frames.append((message, target))
    }

    func sendBatch(_ updates: [(Data, SwiftStateTreeTransport.EventTarget)]) async {
        for (data, target) in updates { frames.append((data, target)) }
    }

    private func own(_ sessionID: SessionID) -> [Data] {
        frames.compactMap { frame in
            guard case .session(let s) = frame.target, s == sessionID else { return nil }
            return frame.data
        }
    }

    /// How many times `note` appears in the frames `sessionID` received, with the index of each
    /// frame that holds it (an opcode 107 frame may merge an event into a state update).
    func occurrences(of note: String, for sessionID: SessionID) -> [Int] {
        let needle = Data("\"\(note)\"".utf8), packed = Data(note.utf8)
        return own(sessionID).enumerated().flatMap { index, data -> [Int] in
            var found: [Int] = []
            var from = data.startIndex
            // JSON quotes the string; MessagePack stores its bytes after a length prefix, so a
            // bare match there is bounded by the notes' distinct suffixes.
            let pattern = data.range(of: needle) != nil ? needle : packed
            while let range = data.range(of: pattern, in: from ..< data.endIndex) {
                found.append(index)
                from = range.upperBound
            }
            return found
        }
    }

    /// What `sessionID` received, in order: "joinResponse", "firstSync", "diff", "noChange",
    /// "event:<note>" or "other", in json or MessagePack.
    func kinds(for sessionID: SessionID) -> [String] {
        own(sessionID).map(heldFrameKind)
    }
}

private let notes = ["a", "b", "c", "d", "mid", "late", "q"].map { "note-\($0)" }

/// The event note a frame carries, found as raw bytes (json and MessagePack both store a
/// string's UTF-8 bytes as is).
private func noteIn(_ data: Data) -> String? {
    notes.first { data.range(of: Data($0.utf8)) != nil }
}

func heldFrameKind(_ data: Data) -> String {
    let decoder = JSONDecoder()
    if let message = try? decoder.decode(TransportMessage.self, from: data) {
        switch message.kind {
        case .joinResponse: return "joinResponse"
        case .event: return "event:\(noteIn(data) ?? "?")"
        default: return "other"
        }
    }
    if let update = try? decoder.decode(StateUpdate.self, from: data) {
        switch update {
        case .noChange: return "noChange"
        case .firstSync: return "firstSync"
        case .diff: return "diff"
        }
    }
    // An opcode JSON array state update (`jsonOpcode`): `[opcode, ...]`.
    if let array = try? JSONSerialization.jsonObject(with: data) as? [Any], let opcode = array.first as? Int {
        switch opcode {
        case Int(StateUpdateOpcode.noChange.rawValue): return "noChange"
        case Int(StateUpdateOpcode.firstSync.rawValue): return "firstSync"
        case Int(StateUpdateOpcode.diff.rawValue): return "diff"
        default: return "other"
        }
    }
    guard let value = try? unpack(data), case .array(let array) = value, case .int(let opcode)? = array.first else {
        return "other"
    }
    func updateKind(_ opcode: Int64) -> String {
        switch opcode {
        case Int64(StateUpdateOpcode.noChange.rawValue): return "noChange"
        case Int64(StateUpdateOpcode.firstSync.rawValue): return "firstSync"
        case Int64(StateUpdateOpcode.diff.rawValue): return "diff"
        default: return "other"
        }
    }
    switch opcode {
    case Int64(MessageKindOpcode.event.rawValue):
        return "event:\(noteIn(data) ?? "?")"
    case 107:
        if array.count > 1, case .array(let update) = array[1], case .int(let inner)? = update.first {
            return updateKind(inner)
        }
        return "other"
    default:
        return updateKind(opcode)
    }
}

enum HeldEncoding: String, CaseIterable, CustomStringConvertible {
    /// Opcode 107: events are queued and merged; a joiner's share is held by the plan.
    case messagepack
    /// Immediate mode: events are encoded when emitted; a joiner's is held by the target resolution.
    case json

    var description: String { rawValue }
}

/// Counts the registrations a test already waited for, so each wait takes the next arrival.
private final class RegistrationCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = 0
    func next() -> Int { lock.withLock { taken += 1; return taken } }
}

private struct Fixture {
    let keeper: LandKeeper<HeldEventsTestState>
    let adapter: TransportAdapter
    let sent: HeldFrames
    /// One arrival per in-turn join whose end reached its bind (`.joinAnswerStep`, #546 B3-3d 1c-2c); open,
    /// so an arrival never blocks the join. Since #546 B3-3d 1c-2b the admission's step registers
    /// the join, and a tick land's joiner flips in its commit tick; the end's bind comes after
    /// (before, the bind registered it and its sync request, `.joinSyncRequested`, flipped it).
    let registered: TestGate
    let cursor = RegistrationCursor()
    let deferrals = DeferralCursor()

    /// The settle over this fixture's keeper and adapter, with the owed calls and the writer
    /// (#1626 b), not the keeper's alone.
    var settle: FixtureSettle<HeldEventsTestState> { FixtureSettle(FixtureCores(keeper: keeper, adapter: adapter)) }

    /// Runs the land's next sync after a sync phase that writer back-pressure deferred (#1656,
    /// option (c)). A join flip that falls in a deferred phase goes out with the land's next
    /// periodic sync, and nothing retries it sooner (docs/core/runtime.md, Writer Back-Pressure).
    /// That sync is a sync-only turn of the sync loop; this fixture's loop runs at the hourly
    /// tick's interval, which no row reaches, so `syncNow()` (one sync-only turn) stands for it.
    /// A stepped tick doesn't: after a deferred join-only phase no join-only phase runs until a
    /// sync commits (`periodicJoinSyncAllowed`), and a tick that changes nothing commits none.
    /// It runs once the fixture settled (the writer drained), once per deferred phase it hasn't
    /// run for; without a deferral it runs nothing.
    func syncAfterADeferral() async {
        for _ in 0 ..< 4 {
            let settled = await settle.settle()
            if settled == .ended { return }
            #expect(settled.isSettled, "the fixture never settled: \(settled)")
            guard deferrals.advance(to: await keeper.inTurnDeferredTurns) else { return }
            await adapter.syncNow()
        }
        Issue.record("the next sync was deferred four times in a row")
    }

    /// Installs the registration hold, and `.joinAnswerStep` held by `gate` when given.
    func installHolds(returned gate: TestGate? = nil) async {
        let registered = self.registered
        let base = HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep) { await registered.arrive() }
        let holds = gate.map { gate in base.on(.joinAnswerStep) { await gate.arrive() } } ?? base
        await adapter.installHolds(holds.hook)
    }

    /// The registration signal, with the keepers' answers held. Since #546 B3-3d 1c-2b both
    /// joiners register in their admission's step, the budget flips one there, and the case
    /// holds the late joiner's flip itself (`setJoinFlipHeldForTesting`) after that step: a
    /// parked sync request would park the membership queue, and the other end behind it.
    func installHolds(outcomes: [TestGate]) async {
        let registered = self.registered
        let holds = HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinAnswerStep) { await registered.arrive() }
        // The keepers' answers, each held at its own arrival, so a case releases them in the
        // order it names (an outcome's arrival order isn't the joins' order on the join flow).
        for (index, gate) in outcomes.enumerated() {
            holds.on(.keeperJoinOutcome, arrival: index + 1) { await gate.arrive() }
        }
        await adapter.installHolds(holds.hook)
    }

    /// Waits until the next in-turn join registered with the transport: registered, not yet flipped.
    func awaitRegistered(_ what: String) async {
        #expect(await registered.waitForArrivals(cursor.next()), "\(what) did not register")
    }

    /// Waits until the outbound writer handed every queued frame to the transport.
    func idle() async {
        let adapter = self.adapter
        #expect(await withinHangBound { await adapter.waitForOutboundIdleForTesting() }, "the writer never went idle")
    }
}

/// The deferred sync phases a row has run the next sync for (`syncAfterADeferral`).
private final class DeferralCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0
    /// Records `count`; true when it is past the last count recorded.
    func advance(to count: Int) -> Bool {
        lock.withLock { defer { seen = max(seen, count) }; return count > seen }
    }
}

/// OnJoin sends `.session` "a" and `.player` "b" to the joiner; the player "many" also gets
/// "c", whose payload is over 8 KiB.
private func heldEventsOnJoin(_ state: inout HeldEventsTestState, _ ctx: LandContext) {
    state.joins += 1
    ctx.emitEvent(HeldEventsTestEvent(note: "note-a"), to: .session(ctx.sessionID))
    ctx.emitEvent(HeldEventsTestEvent(note: "note-b"), to: .player(ctx.playerID))
    if ctx.playerID.rawValue == "many" {
        ctx.emitEvent(HeldEventsTestEvent(note: "note-c" + String(repeating: "x", count: 8192)), to: .player(ctx.playerID))
    }
}

/// `tick`: a land with an hourly tick and its loops started (periodic sync, stepped by hand);
/// otherwise tickless with no periodic sync. OnJoin is `heldEventsOnJoin`. `logger`: the adapter's.
private func makeFixture(
    _ encoding: HeldEncoding, tick: Bool = true, logger: Logger? = nil,
    config override: TransportEncodingConfig? = nil, tickBroadcasts counter: TickCounter? = nil
) async -> Fixture {
    let definition: LandDefinition<HeldEventsTestState>
    if let counter {
        definition = Land("held-events", using: HeldEventsTestState.self) {
            AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
            ServerEvents { Register(HeldEventsTestEvent.self) }
            Rules {
                OnJoin { state, ctx in heldEventsOnJoin(&state, ctx) }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { _, ctx in
                    ctx.emitEvent(HeldEventsTestEvent(note: "cut-tick-\(counter.next())"), to: .all)
                }
            }
        }
    } else if tick {
        definition = Land("held-events", using: HeldEventsTestState.self) {
            AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
            ServerEvents { Register(HeldEventsTestEvent.self) }
            Rules {
                OnJoin { state, ctx in heldEventsOnJoin(&state, ctx) }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    } else {
        definition = Land("held-events", using: HeldEventsTestState.self) {
            AccessControl { UnverifiedTakeover() }  // these tests take over by name through the adapter, without a token (#1097 step 6)
            ServerEvents { Register(HeldEventsTestEvent.self) }
            Rules {
                OnJoin { state, ctx in heldEventsOnJoin(&state, ctx) }
            }
        }
    }
    let sent = HeldFrames()
    let keeper = LandKeeper(definition: definition, initialState: HeldEventsTestState(), autoStartLoops: tick)
    let base: TransportEncodingConfig = switch encoding {
    case .messagepack: .messagepack
    case .json: .json
    }
    let config = override ?? base
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: sent,
        landID: "held-events",
        encodingConfig: config,
        logger: logger
    )
    await sent.setDelegate(adapter)
    await keeper.setTransport(adapter)
    let registered = TestGate()
    registered.open()
    let fixture = Fixture(keeper: keeper, adapter: adapter, sent: sent, registered: registered)
    await fixture.installHolds()
    return fixture
}

private let joinResponseBuilder: @Sendable (PlayerID, Int32) throws -> Data = { playerID, slot in
    try JSONEncoder().encode(TransportMessage.joinResponse(
        requestID: "r-\(playerID.rawValue)",
        success: true,
        playerID: playerID.rawValue,
        playerSlot: slot,
        encoding: "json"
    ))
}

/// A join through the in-turn path: returns once it flipped.
private func joinInTurn(_ fixture: Fixture, session: SessionID, player: PlayerID) async throws {
    let client = ClientID("c-\(session.rawValue)")
    await fixture.adapter.onConnect(sessionID: session, clientID: client)
    _ = try await joinSteppingTicksOnTickLand(fixture.keeper) { try await fixture.adapter.performJoin(
        playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
        clientID: client,
        sessionID: session,
        authInfo: nil,
        joinResponse: joinResponseBuilder
    ) }
}

/// `joinInTurn` without stepping ticks: for a test that steps the tick its joins commit at
/// itself, so several joins share one tick (#954 5c: on a tick land a join commits at a tick).
private func joinInTurnUnstepped(_ fixture: Fixture, session: SessionID, player: PlayerID) async throws {
    let client = ClientID("c-\(session.rawValue)")
    await fixture.adapter.onConnect(sessionID: session, clientID: client)
    _ = try await fixture.adapter.performJoin(
        playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
        clientID: client,
        sessionID: session,
        authInfo: nil,
        joinResponse: joinResponseBuilder
    )
}

/// Begins two joins and waits until both arrived, unstepped; on the drive path each also
/// registers before the next begins, as before.
private func beginTwoJoins(
    _ fixture: Fixture, _ a: (SessionID, PlayerID), _ b: (SessionID, PlayerID), failSecond: Bool = false
) async -> (first: Task<Void, any Error>, second: Task<Void, any Error>) {
    let flow = fixture.keeper.testPort.isTickLand
    let first = Task { try await joinInTurnUnstepped(fixture, session: a.0, player: a.1) }
    if flow {
        // It waits for its tick at the keeper (#954 5c), then the land settles.
        #expect(await fixture.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        let settled = await fixture.settle.settle()
        #expect(settled.isSettled, "the fixture never settled: \(settled)")
    } else {
        await fixture.awaitRegistered(a.0.rawValue)
    }
    let second = Task<Void, any Error> {
        do {
            try await joinInTurnUnstepped(fixture, session: b.0, player: b.1)
        } catch where failSecond {
            // The test ends the land: the second join's failure is expected.
        }
    }
    if flow {
        #expect(await fixture.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 2, within: testHangBound))
        let settled = await fixture.settle.settle()
        #expect(settled.isSettled, "the fixture never settled: \(settled)")
    } else {
        await fixture.awaitRegistered(b.0.rawValue)
    }
    return (first, second)
}

/// A join task's result under the hang bound: a join that never returns fails the case by
/// name instead of hanging the test process (the main CI hang after #954 5c).
private struct JoinNeverReturned: Error, CustomStringConvertible {
    let what: String
    var description: String { "\(what) never returned within the hang bound" }
}

private func joined(_ task: Task<Void, any Error>, _ what: String) async throws {
    guard await withinHangBound({ _ = try? await task.value }) else { throw JoinNeverReturned(what: what) }
    try await task.value
}

/// Which of two joins returns first (0 or 1), with either outcome; nil when neither returns
/// within the hang bound.
private func firstToReturn(_ a: Task<Void, any Error>, _ b: Task<Void, any Error>) async -> Int? {
    let (stream, continuation) = AsyncStream<Int>.makeStream()
    let watchers = [Task { _ = try? await a.value; continuation.yield(0) }, Task { _ = try? await b.value; continuation.yield(1) }]
    defer { watchers.forEach { $0.cancel() } }
    let box = FirstReturned()
    let reached = await withinHangBound {
        for await index in stream { box.set(index); return }
    }
    continuation.finish()
    return reached ? box.value : nil
}

private final class FirstReturned: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?
    var value: Int? { lock.withLock { stored } }
    func set(_ index: Int) { lock.withLock { if stored == nil { stored = index } } }
}

/// Numbers the tick handler's broadcasts: "cut-tick-1", "cut-tick-2", ...
private final class TickCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var last: Int { lock.withLock { count } }
}

/// A joined member, so later joins have another recipient in their plans.
private func joinMember(_ fixture: Fixture) async throws {
    let s0 = SessionID("s0")
    let first = Task { try await joinInTurn(fixture, session: s0, player: PlayerID("p0")) }
    await fixture.awaitRegistered("s0")
    await fixture.keeper.stepTickOnce()
    try await joined(first, "s0's join")
    await fixture.idle()
}

// The time limit backs the hang bounds: a wait a bound doesn't cover ends the case, not the
// test process (the main CI hang after #954 5c).
@Suite(
    "Join holds targeted events until its firstSync (#69)", .joinBudgetOff, .timeLimit(.minutes(2))
)
struct TransportAdapterJoinHeldEventsTests {
    @Test("J the original deadline and session survive a held answer with one success pair",
          arguments: [false, true])
    func originalAdmission(_ holdAnswer: Bool) async throws {
        let fixture = await makeFixture(.json)
        try await joinMember(fixture)
        let adapter = fixture.adapter, session = SessionID("s1"), client = ClientID("c-s1")
        let gate = TestGate()
        defer { gate.open() }
        if !holdAnswer { gate.open() }
        await adapter.setJoinFlipHeldForTesting(true)
        await fixture.installHolds(returned: gate)
        await adapter.onConnect(sessionID: session, clientID: client)
        let deadline = ContinuousClock.now + .seconds(120)
        let join = Task {
            _ = try await joinSteppingTicksOnTickLand(fixture.keeper) {
                try await adapter.admitJoin( // keeper-entry: allow the fixture's in-turn admission
                    playerSession: PlayerSession(playerID: "p1", deviceID: "dev", metadata: [:]),
                    clientID: client, sessionID: session, authInfo: nil,
                    joinResponse: joinResponseBuilder, joinDeadline: deadline
                )
            }
            try await adapter.awaitJoined(sessionID: session)
        }
        try #require(await gate.waitForArrivals(1))
        let ticket = try #require(await adapter.sessionTicketForTesting(session))
        if holdAnswer {
            #expect(await adapter.admissionDeadline(session) == deadline)
        }
        #expect(TransportAdapter.flipDeadline(joinDeadline: deadline) == deadline)
        #expect(await adapter.flipTimeoutForTesting(session) != nil)
        await fixture.keeper.stepTickOnce() // keeper-entry: allow consume OnJoin while this adapter holds the flip
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: session).isEmpty)
        gate.open()
        await adapter.setJoinFlipHeldForTesting(false)
        await fixture.keeper.stepTickOnce() // keeper-entry: allow drive the same admission after releasing its flip
        try await joined(join, "same admission")
        await fixture.idle()
        #expect(await adapter.ticketIsCurrentForTesting(ticket))
        #expect(await fixture.sent.kinds(for: session) == ["joinResponse", "firstSync", "event:note-a", "event:note-b"])
    }

    @Test("OnJoin's .session and .player events reach the joiner after its firstSync, in order", arguments: HeldEncoding.allCases)
    func onJoinEventsFollowTheFirstSync(encoding: HeldEncoding) async throws {
        let fixture = await makeFixture(encoding)
        try await joinMember(fixture)
        let heldBefore = await fixture.adapter.eventsHeldForJoiningSessions
        let s1 = SessionID("s1")
        let join = Task { try await joinInTurn(fixture, session: s1, player: PlayerID("p1")) }
        await fixture.awaitRegistered("s1")
        await fixture.keeper.stepTickOnce()
        try await joined(join, "the join")
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync", "event:note-a", "event:note-b"])
        #expect(await fixture.adapter.eventsDroppedForJoiningSessions == 0)
        #expect(await fixture.adapter.eventsHeldForJoiningSessions == heldBefore + 2)
    }

    @Test("Registration held after OnJoin's events were queued: they are delivered, not lost to a stamp bump", arguments: HeldEncoding.allCases)
    func registrationAfterOnJoinKeepsTheStamp(encoding: HeldEncoding) async throws {
        let fixture = await makeFixture(encoding)
        try await joinMember(fixture)
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers s1, which would
        // otherwise flip in the tick that consumes OnJoin; held, s1 stays joining.
        await fixture.adapter.setJoinFlipHeldForTesting(true)
        let gate = TestGate()
        await fixture.installHolds(returned: gate)
        let s1 = SessionID("s1")
        let join = Task { try await joinInTurn(fixture, session: s1, player: PlayerID("p1")) }
        #expect(await gate.waitForArrivals(1), "the join did not reach its answer step")
        // The tick consumes OnJoin: its events are queued (107) or held (json) with the
        // admission's stamp, before the registration.
        await fixture.keeper.stepTickOnce()
        // Between the consumption and the flip, another targeted event.
        await fixture.adapter.sendEvent(AnyServerEvent(HeldEventsTestEvent(note: "note-mid")), to: .session(s1))
        gate.open()
        await fixture.installHolds()
        await fixture.adapter.setJoinFlipHeldForTesting(false)
        try await joined(join, "the join")
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync", "event:note-a", "event:note-b", "event:note-mid"])
        #expect(await fixture.adapter.eventsDroppedForJoiningSessions == 0)
    }

    @Test(".players([joining, joined]): the joined player gets it at once, the joiner after its firstSync", arguments: HeldEncoding.allCases)
    func playersTargetSplitsJoinedAndJoining(encoding: HeldEncoding) async throws {
        // One session per player (#92), so a joined and a joining session of the same player
        // can't coexist; the split is between players.
        let fixture = await makeFixture(encoding)
        try await joinMember(fixture)
        // The flip held (#546 B3-3d 1c-2b): the admission's step registers s1, which would
        // otherwise flip in the tick that consumes OnJoin; held, s1 stays joining.
        await fixture.adapter.setJoinFlipHeldForTesting(true)
        let gate = TestGate()
        await fixture.installHolds(returned: gate)
        let s0 = SessionID("s0"), s1 = SessionID("s1")
        let join = Task { try await joinInTurn(fixture, session: s1, player: PlayerID("p1")) }
        #expect(await gate.waitForArrivals(1), "the join did not reach its answer step")
        await fixture.keeper.stepTickOnce()
        await fixture.adapter.sendEvent(AnyServerEvent(HeldEventsTestEvent(note: "note-q")), to: .players([PlayerID("p1"), PlayerID("p0")]))
        await fixture.adapter.syncNow()
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: s0).contains("event:note-q"), "the joined player got it before the joiner's flip")
        #expect(await fixture.sent.kinds(for: s1) == [])
        gate.open()
        await fixture.installHolds()
        await fixture.adapter.setJoinFlipHeldForTesting(false)
        try await joined(join, "the join")
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync", "event:note-a", "event:note-b", "event:note-q"])
    }

    /// The two orders in which the keeper's answers are released. By mail the two replies are
    /// taken in the order they were posted, in one entry, so "the second outcome first" is a
    /// calls-only order, and a mail run doesn't hold the answers at all (Review's ruling on the
    /// 1c-3 sort, rows 102 and 103).
    static let outcomeOrders: [Bool] = MembershipChannel.environmentDefault == .mail ? [false] : [false, true]

    @Test("A joiner past the flip budget keeps its events to its own later flip", arguments: HeldEncoding.allCases, outcomeOrders)
    func joinerPastTheBudgetKeepsItsEvents(encoding: HeldEncoding, secondOutcomeFirst: Bool) async throws {
        let fixture = await makeFixture(encoding)
        try await joinMember(fixture)
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: nil, budget: 1)
        let s1 = SessionID("s1"), s2 = SessionID("s2")
        let flow = fixture.keeper.testPort.isTickLand
        let outcomes = [TestGate(), TestGate()]
        let holdsAnswers = flow && fixture.adapter.membershipChannel == .calls
        if holdsAnswers { await fixture.installHolds(outcomes: outcomes) }
        let (first, second) = await beginTwoJoins(fixture, (s1, PlayerID("p1")), (s2, PlayerID("p2")))
        // One tick consumes both OnJoins; the budget flips one joiner, and the other is the late one.
        await fixture.keeper.stepTickOnce()
        // The late joiner's flip held, so its end's own sync turn doesn't flip it.
        if flow { await fixture.adapter.setJoinFlipHeldForTesting(true) }
        let late: SessionID
        let lateJoin: Task<Void, any Error>
        if flow {
            // On the join flow each answer resumes its own join, in no fixed order, and the
            // joiner whose registration arrives first flips: the other's request is parked. The
            // case releases the two answers in both orders.
            if holdsAnswers {
                let held0 = await outcomes[0].waitForArrivals(1)
                let held1 = await outcomes[1].waitForArrivals(1)
                #expect(held0 && held1, "both keeper answers held")
                outcomes[secondOutcomeFirst ? 1 : 0].open()
                outcomes[secondOutcomeFirst ? 0 : 1].open()
            }
            guard let flipped = await firstToReturn(first, second) else {
                Issue.record("neither join returned"); await fixture.adapter.setJoinFlipHeldForTesting(false); return
            }
            (late, lateJoin) = flipped == 0 ? (s2, second) : (s1, first)
            await fixture.awaitRegistered("the flipped joiner")
            await fixture.awaitRegistered("the late joiner")
        } else {
            try await joined(first, "s1's join")
            (late, lateJoin) = (s2, second)
        }
        #expect(await fixture.adapter.isJoiningInTurn(late))
        await fixture.adapter.sendEvent(AnyServerEvent(HeldEventsTestEvent(note: "note-late")), to: .session(late))
        if flow {
            await fixture.adapter.setJoinFlipHeldForTesting(false)
        } else {
            await fixture.keeper.stepTickOnce()
        }
        await fixture.syncAfterADeferral()
        try await joined(lateJoin, "the late join")
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: late) == ["joinResponse", "firstSync", "event:note-a", "event:note-b", "event:note-late"])
        #expect(await fixture.adapter.eventsDroppedForJoiningSessions == 0)
    }

    @Test("A joiner's held event that fails to pack ends the land; nothing is dropped silently (#535 row 17)", arguments: outcomeOrders)
    func heldEventPackFailureEndsTheLand(secondOutcomeFirst: Bool) async throws {
        let fixture = await makeFixture(.messagepack)
        try await joinMember(fixture)
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: nil, budget: 1)
        let s1 = SessionID("s1"), s2 = SessionID("s2")
        let flow = fixture.keeper.testPort.isTickLand
        let outcomes = [TestGate(), TestGate()]
        let holdsAnswers = flow && fixture.adapter.membershipChannel == .calls
        if holdsAnswers { await fixture.installHolds(outcomes: outcomes) }
        let (first, second) = await beginTwoJoins(fixture, (s1, PlayerID("p1")), (s2, PlayerID("p2")), failSecond: true)
        // One tick consumes both OnJoins; the budget flips one joiner, and the late one holds
        // its events (on the join flow, whichever registers second: the case releases the two
        // answers in both orders, as `joinerPastTheBudgetKeepsItsEvents`).
        await fixture.keeper.stepTickOnce()
        // The late joiner's flip held, so its end's own sync turn doesn't flip it.
        if flow { await fixture.adapter.setJoinFlipHeldForTesting(true) }
        let late: SessionID
        let lateJoin: Task<Void, any Error>
        if flow {
            if holdsAnswers {
                let held0 = await outcomes[0].waitForArrivals(1)
                let held1 = await outcomes[1].waitForArrivals(1)
                #expect(held0 && held1, "both keeper answers held")
                outcomes[secondOutcomeFirst ? 1 : 0].open()
                outcomes[secondOutcomeFirst ? 0 : 1].open()
            }
            guard let flipped = await firstToReturn(first, second) else {
                Issue.record("neither join returned"); await fixture.adapter.setJoinFlipHeldForTesting(false); return
            }
            (late, lateJoin) = flipped == 0 ? (s2, second) : (s1, first)
            await fixture.awaitRegistered("the flipped joiner")
            await fixture.awaitRegistered("the late joiner")
        } else {
            try await joined(first, "s1's join")
            (late, lateJoin) = (s2, second)
        }
        #expect(await fixture.adapter.isJoiningInTurn(late))
        await fixture.adapter.sendEvent(AnyServerEvent(HeldEventsTestEvent(note: "note-late")), to: .session(late))

        // The next plan packs the late joiner's held events (`heldEventFrames`) and the pack
        // fails. A broadcast-only plan packs them the same way when it consumes targeted
        // events; the commit only takes what the plan packed (`heldEventFramesPacked`).
        await fixture.adapter.setEventFramePackFaultForTesting { $0 == late }
        if flow {
            // The released hold's sync turn runs the plan that packs the late joiner's held events.
            await fixture.adapter.setJoinFlipHeldForTesting(false)
        } else {
            await fixture.keeper.stepTickOnce()
        }
        await fixture.syncAfterADeferral()
        try #require(await fixture.keeper.waitForFailureForTesting(), "the land failed")
        #expect(fixture.keeper.failure?.kind == .eventEncode)
        // No drain wait: the held event is never enqueued, before the failure or after it (the gate).
        #expect(!(await fixture.sent.kinds(for: late)).contains("event:note-late"), "the event went nowhere, and the land ended for it")
        #expect(await withinHangBound { _ = try? await lateJoin.value }, "the late join never ended")
    }

    @Test("Over the held-event count or byte bound: the join fails with eventOverflow and is never flipped; another joiner of that commit flips", arguments: HeldEncoding.allCases, [true, false])
    func overflowFailsTheJoin(encoding: HeldEncoding, byCount: Bool) async throws {
        let fixture = await makeFixture(encoding)
        try await joinMember(fixture)
        // "many" gets 3 events (one over 8 KiB), "ok" 2 small ones: a bound of 2 events, or of 4 KiB.
        await fixture.adapter.setHeldEventsLimitForTesting(count: byCount ? 2 : 1000, bytes: byCount ? 1 << 20 : 4096)
        let sMany = SessionID("s-many"), sOK = SessionID("s-ok")
        let many = Task { try await joinInTurn(fixture, session: sMany, player: PlayerID("many")) }
        await fixture.awaitRegistered("many")
        let ok = Task { try await joinInTurn(fixture, session: sOK, player: PlayerID("ok")) }
        await fixture.awaitRegistered("ok")
        await fixture.keeper.stepTickOnce()
        await fixture.syncAfterADeferral()
        await #expect(throws: JoinFlipError.eventOverflow) { try await joined(many, "many's join") }
        try await joined(ok, "ok's join")
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: sMany) == [], "never flipped: no JoinResponse, no firstSync, no event")
        #expect(await fixture.sent.kinds(for: sOK) == ["joinResponse", "firstSync", "event:note-a", "event:note-b"])
        #expect(await fixture.adapter.eventsDroppedForJoiningSessions == 3, "the overflowing event and the ones held before it")
        #expect(await fixture.adapter.inTurnJoinFailures[.eventOverflow] == 1)
    }

    /// #1105: two log lines the sync commit writes before its frames are enqueued, each run by a
    /// handler that calls the keeper's facade:
    /// - the joining-event drop line: the overflow's discard counts the dropped events in the
    ///   commit's held-event loop, before the flips;
    /// - the lifecycle log's error line: the flip writes `sessionJoined`, and the write fails.
    ///
    /// Both wait for the commit's end, so the other joiner's flip goes out whole, and the
    /// refusal then fails the land. Logged at once, the handler would close the gate before the
    /// enqueue: the join would flip and resolve with no frame sent.
    @Test("A log handler that calls the facade runs after the sync commit: the other joiner's flip still goes out (#1105)", arguments: CommitLogSite.allCases)
    func commitLogHandlerRunsAfterTheCommit(site: CommitLogSite) async throws {
        let reentry = CommitLogReentry()
        let logger = Logger(label: "held-events-log") { _ in CommitLogReentryHandler(reentry: reentry, message: site.message) }
        let fixture = await makeFixture(.messagepack, logger: logger)
        try await joinMember(fixture)
        if site == .lifecycleLogError {
            struct WriteFault: Error {}
            let log = LandLifecycleLog(write: { _ in throw WriteFault() }, errorLogger: logger)
            await fixture.adapter.attachLifecycleLog(log, instance: 1)
        }
        // "many" goes over its held-event bound in the commit that flips "ok", and its join
        // fails with eventOverflow there. Drive: OnJoin's 3 events against a bound of 2, both
        // in the tick's commit. Join flow (#954 5c): the tick's own sync phase holds OnJoin's
        // events before either joiner is registered, and each joiner flips in a later sync
        // turn. So the flips are held, OnJoin's 3 fit a bound of 3, and a 4th event for
        // "many" goes over it in the one sync commit that flips "ok".
        let flow = fixture.keeper.testPort.isTickLand
        await fixture.adapter.setHeldEventsLimitForTesting(count: flow ? 3 : 2, bytes: 1 << 20)
        if flow { await fixture.adapter.setJoinFlipHeldForTesting(true) }
        let sMany = SessionID("s-many"), sOK = SessionID("s-ok")
        let (many, ok) = await beginTwoJoins(fixture, (sMany, PlayerID("many")), (sOK, PlayerID("ok")))
        let keeper = fixture.keeper
        if flow {
            await fixture.keeper.stepTickOnce()
            await fixture.awaitRegistered("many")
            await fixture.awaitRegistered("ok")
            await fixture.adapter.sendEvent(AnyServerEvent(HeldEventsTestEvent(note: "note-over")), to: .session(sMany))
        }
        reentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: a log handler run by the sync commit calls the facade, which refuses it
        if flow {
            await fixture.adapter.setJoinFlipHeldForTesting(false)
            await fixture.adapter.syncNow()
        } else {
            await fixture.keeper.stepTickOnce()
        }
        await #expect(throws: JoinFlipError.eventOverflow) { try await joined(many, "many's join") }
        try await joined(ok, "ok's join")
        #expect(reentry.fired == 1, "the \(site) didn't run the handler")
        #expect(fixture.keeper.failure?.kind == .keeperReentry, "\(String(describing: fixture.keeper.failure))")
        await fixture.idle()
        let kinds = await fixture.sent.kinds(for: sOK)
        #expect(Array(kinds.prefix(2)) == ["joinResponse", "firstSync"], "the flip sent nothing: the handler ran inside the commit (\(kinds))")
    }

    @Test("A joiner whose firstSync doesn't encode ends the land: nothing is sent to it, no retry (#535 row 13)", arguments: [true, false])
    func unencodableFirstSyncEndsTheLand(tick: Bool) async throws {
        let fixture = await makeFixture(.messagepack, tick: tick)
        await fixture.keeper.setTransport(fixture.adapter)
        let p1 = PlayerID("p1"), s1 = SessionID("s1")
        await fixture.adapter.setSyncEncodeFaultForTesting { $0 == p1 }
        // The admission's step flips s1 (#546 B3-3d 1c-2b), and its firstSync fails there: the
        // join's end never reaches its bind. `joinInTurn` steps a tick land's ticks.
        let join = Task { try await joinInTurn(fixture, session: s1, player: p1) }
        try #require(await fixture.keeper.waitForFailureForTesting(), "the land failed")
        #expect(fixture.keeper.failure?.kind == .syncEncode)
        #expect(await fixture.sent.kinds(for: s1) == [], "no JoinResponse, firstSync or event")
        join.cancel()
    }

    @Test("A disconnect or a newer join while events are held or queued: no event is sent, and the discard is counted", arguments: [true, false])
    func endedJoinDiscardsItsEvents(disconnect: Bool) async throws {
        let fixture = await makeFixture(.messagepack)
        try await joinMember(fixture)
        let heldBefore = await fixture.adapter.eventsHeldForJoiningSessions
        let s1 = SessionID("s1"), p1 = PlayerID("p1")
        // Its flip is held: it stays joining after the tick, holding OnJoin's two events.
        await fixture.adapter.setJoinFlipHeldForTesting(true)
        let join = Task { try await joinInTurn(fixture, session: s1, player: p1) }
        await fixture.awaitRegistered("s1")
        await fixture.keeper.stepTickOnce()
        #expect(await fixture.adapter.isJoiningInTurn(s1))
        // Queued for the next merged frame, not yet held when the join ends: counted too.
        await fixture.adapter.sendEvent(AnyServerEvent(HeldEventsTestEvent(note: "note-mid")), to: .session(s1))
        if disconnect {
            await fixture.adapter.onDisconnect(sessionID: s1, clientID: ClientID("c-s1"))
            await #expect(throws: JoinFlipError.disconnected) { try await joined(join, "the join") }
        } else {
            let s2 = SessionID("s2")
            let newer = Task { try await joinInTurn(fixture, session: s2, player: p1) }
            await #expect(throws: JoinFlipError.superseded) { try await joined(join, "the join") }
            await fixture.adapter.setJoinFlipHeldForTesting(false)
            await fixture.awaitRegistered("s2")
            await fixture.keeper.stepTickOnce()
            try await joined(newer, "the newer join")
        }
        await fixture.idle()
        #expect(await fixture.sent.kinds(for: s1) == [])
        #expect(await fixture.adapter.eventsDroppedForJoiningSessions == 3, "two held, one still queued")
        #expect(await fixture.adapter.eventsHeldForJoiningSessions == heldBefore + (disconnect ? 0 : 2), "only the newer join's own")
    }

    /// The joiner's firstSync is the cut (#1333): everything at or before its tick reaches the
    /// joiner as state. A broadcast reaches the members at its emit, and a joining session isn't
    /// one, so the `.all` event of the joiner's own join tick never reaches it, in any encoding
    /// (the not-in-turn join's MessagePack path delivered it after the snapshot: a double
    /// apply). An event that names the joiner is held and follows the firstSync, once.
    @Test("A broadcast emitted in the joiner's join tick doesn't reach it; OnJoin's targeted events follow its firstSync once", arguments: InTurnEncoding.allCases)
    func joinTickBroadcastStaysBeforeTheCut(encoding: InTurnEncoding) async throws {
        let counter = TickCounter()
        let held: HeldEncoding = encoding == .messagepack ? .messagepack : .json
        let fixture = await makeFixture(held, config: encoding.config, tickBroadcasts: counter)
        try await joinMember(fixture)
        let s0 = SessionID("s0"), s1 = SessionID("s1")
        let ticksBefore = counter.last
        let join = Task { try await joinInTurnUnstepped(fixture, session: s1, player: PlayerID("p1")) }
        // The join commits at a tick of its own (#954 5c): step exactly that one.
        #expect(await fixture.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        await fixture.keeper.stepTickOnce() // keeper-entry: allow exactly the join's tick, whose broadcast the row names
        try await joined(join, "the join")
        await fixture.idle()
        #expect(counter.last == ticksBefore + 1, "one tick: the join's")
        let joinTick = "cut-tick-\(counter.last)"
        #expect(await fixture.sent.occurrences(of: joinTick, for: s0).count == 1, "the member gets the join tick's broadcast")
        #expect(await fixture.sent.occurrences(of: joinTick, for: s1).isEmpty, "the joiner never does")
        #expect(Array(await fixture.sent.kinds(for: s1).prefix(2)) == ["joinResponse", "firstSync"])
        for note in ["note-a", "note-b"] {
            let at = await fixture.sent.occurrences(of: note, for: s1)
            #expect(at.count == 1 && at.allSatisfy { $0 >= 2 }, "\(note): once, after the firstSync: \(at)")
        }
        // After its flip the joiner is a member: the next broadcast reaches it once. (The tick
        // changes no state; with opcode 107 its event waits for a sync to carry it.)
        await fixture.keeper.stepTickOnce() // keeper-entry: allow the one tick after the flip, whose broadcast the row names
        await fixture.adapter.syncNow()
        await fixture.idle()
        let next = "cut-tick-\(counter.last)"
        #expect(await fixture.sent.occurrences(of: next, for: s1).count == 1)
        #expect(await fixture.sent.occurrences(of: next, for: s0).count == 1)
        // After the last sync: a pre-cut broadcast a later sync merged in (the not-in-turn join's
        // MessagePack defect) would show here, so the cut and the held events are checked again.
        #expect(await fixture.sent.occurrences(of: joinTick, for: s1).isEmpty, "the joiner never gets the join tick's broadcast, later either")
        #expect(await fixture.sent.occurrences(of: joinTick, for: s0).count == 1, "the member gets it once")
        for note in ["note-a", "note-b"] {
            #expect(await fixture.sent.occurrences(of: note, for: s1).count == 1, "\(note): once")
        }
    }
}

@Suite("Membership: a re-registration keeps its stamp only while bound (#69)")
struct MembershipKeptStampTests {
    @Test("The same session and player registered again keeps the stamp")
    func reRegistrationKeepsTheStamp() {
        var membership = AdapterSessions()
        let s = SessionID("s"), p = PlayerID("p")
        let first = membership.registerPlayer(s, p, ticket: .unfenced)
        let again = membership.registerPlayer(s, p, ticket: .unfenced)
        #expect(again == first)
        #expect(membership.isSessionCurrent(s, expected: first.version))
    }

    @Test("After a leave (unregister, remove, invalidate), a rejoin of the same session and player bumps the stamp", arguments: ["unregister", "remove", "invalidate"])
    func rejoinAfterLeaveBumps(end: String) {
        var membership = AdapterSessions()
        let s = SessionID("s"), p = PlayerID("p")
        let first = membership.registerPlayer(s, p, ticket: .unfenced)
        switch end {
        case "unregister": membership.unregisterSession(s)
        case "remove": membership.removeJoinedPlayer(s)
        default: membership.invalidateMembership(s, p)
        }
        let rejoined = membership.registerPlayer(s, p, ticket: .unfenced)
        #expect(rejoined.version > first.version)
        #expect(!membership.isSessionCurrent(s, expected: first.version), "an event stamped before the leave is rejected")
        #expect(!membership.isPlayerCurrent(p, expected: first.version))
    }
}

/// A log line the sync commit writes before its frames are enqueued (#1105).
enum CommitLogSite: String, CaseIterable, Sendable, CustomStringConvertible {
    case joiningEventDrop
    case lifecycleLogError

    var message: String {
        switch self {
        case .joiningEventDrop: "Targeted events to a joining session were not delivered"
        case .lifecycleLogError: "Land lifecycle log disabled: a write failed; later events are not logged"
        }
    }

    var description: String { rawValue }
}

/// Runs its armed body once, from a log handler (#1105).
private final class CommitLogReentry: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?
    private var fires = 0

    func arm(_ body: @escaping @Sendable () -> Void) { lock.withLock { self.body = body } }

    func fire() {
        guard let body = lock.withLock({ () -> (@Sendable () -> Void)? in defer { self.body = nil }; return self.body }) else { return }
        lock.withLock { fires += 1 }
        body()
    }

    var fired: Int { lock.withLock { fires } }
}

/// Fires `reentry` on the log line `message`: a handler that calls the keeper's facade.
private struct CommitLogReentryHandler: LogHandler {
    let reentry: CommitLogReentry
    let message: String
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        if message.description == self.message { reentry.fire() }
    }
}

private extension TransportAdapter {
    func admissionDeadline(_ session: SessionID) -> ContinuousClock.Instant? {
        joinAttempt(of: session)?.joinDeadline
    }
}
