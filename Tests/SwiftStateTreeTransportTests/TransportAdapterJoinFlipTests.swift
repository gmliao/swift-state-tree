// Tests/SwiftStateTreeTransportTests/TransportAdapterJoinFlipTests.swift
//
// A join that completes in a turn (#69, PR 4a): on the in-turn path with a JoinResponse
// builder, the session flips to joined in the commit of the first full sync phase after its
// OnJoin input was consumed and it registered with the transport: on a land with periodic sync,
// the sync phase of the tick turn that consumed the input, or the sync-only turn its
// registration requests if it registers after that. Its JoinResponse and firstSync
// are frames of that commit, after everyone else's, and the firstSync is the turn's end state,
// so OnJoin's changes are in it. Failures resolve the join's waiter with a reason.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@_spi(Diagnostics) @testable import SwiftStateTreeTransport

@StateNodeBuilder
struct JoinFlipTestState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: Int = 0
    /// Written by a fixture's tick with `memberTicks` only (#1105).
    @Sync(.broadcast)
    var members: [JoinFlipMember: Int] = [:]
}

/// #1105: a user `Hashable` dictionary key whose `hash(into:)` runs `joinFlipMemberReentry`'s
/// armed body, standing in for a key whose hashing calls the keeper's facade. The commit's
/// typed-table write re-inserts every key (`syncTableOwnedCopy`), so it hashes there.
@PlainData
struct JoinFlipMember: Hashable, Sendable, CustomStringConvertible {
    var n: Int
    func hash(into hasher: inout Hasher) {
        _ = joinFlipMemberReentry.fire()
        hasher.combine(n)
    }
    var description: String { "m\(n)" }
}

/// Armed by the test that hashes a `JoinFlipMember` in the commit.
private let joinFlipMemberReentry = TickReentry()

@Payload
struct JoinFlipTestEvent: ServerEventPayload {
    let note: String
}

/// Records every frame with its target in `send`, in send order.
private actor FlipFrames: Transport {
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

    /// What `sessionID` received, in order: "joinResponse", "firstSync", "diff", "noChange",
    /// "event" or "other" (json encoding).
    func kinds(for sessionID: SessionID) -> [String] {
        frames.compactMap { frame -> String? in
            guard case .session(let s) = frame.target, s == sessionID else { return nil }
            let decoder = JSONDecoder()
            if let message = try? decoder.decode(TransportMessage.self, from: frame.data) {
                switch message.kind {
                case .joinResponse: return "joinResponse"
                case .event: return "event"
                default: return "other"
                }
            }
            if let update = try? decoder.decode(StateUpdate.self, from: frame.data) {
                switch update {
                case .noChange: return "noChange"
                case .firstSync: return "firstSync"
                case .diff: return "diff"
                }
            }
            return "other"
        }
    }

    /// The `joins` value in `sessionID`'s firstSync, if it has one.
    func firstSyncJoins(for sessionID: SessionID) -> Int? {
        for frame in frames {
            guard case .session(let s) = frame.target, s == sessionID,
                  let update = try? JSONDecoder().decode(StateUpdate.self, from: frame.data),
                  case .firstSync(let patches) = update else { continue }
            for patch in patches where patch.path == "/joins" {
                if case .set(let value) = patch.operation, case .int(let joins) = value { return joins }
            }
        }
        return nil
    }
}

/// A flag tests flip from outside the adapter (the back-pressure override reads it).
private final class BackPressureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.lock(); on = value; lock.unlock() }
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

private struct Fixture: Sendable {
    let keeper: LandKeeper<JoinFlipTestState>
    let adapter: TransportAdapter
    let sent: FlipFrames
}

private struct SyncPlanFault: Error {}
private struct FirstSyncFault: Error {}

/// A tick handler's one-shot body: armed by a test, run by the next tick, then disarmed.
private final class TickReentry: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (@Sendable () -> Void)?

    func arm(_ body: @escaping @Sendable () -> Void) { lock.withLock { self.body = body } }

    /// Drops a body armed and never fired: a process-wide one would otherwise outlive its test.
    func disarm() { lock.withLock { body = nil } }

    private var fires = 0

    /// Runs the armed body, if any; true when one ran.
    func fire() -> Bool {
        guard let body = lock.withLock({ () -> (@Sendable () -> Void)? in defer { self.body = nil }; return self.body }) else { return false }
        lock.withLock { fires += 1 }
        body()
        return true
    }

    /// How many armed bodies ran.
    var fired: Int { lock.withLock { fires } }
}

/// `tick`: a land with an hourly tick and its loops started (periodic sync, stepped by hand);
/// otherwise tickless with no periodic sync. `tickReentry`: the tick handler runs its armed body
/// and then emits an event, so a test sees whether that tick's events went out. `memberTicks`:
/// each tick adds a `JoinFlipMember` key, so every sync phase writes the map (#1105), and the
/// typed sync tables are pinned on: only their commit re-inserts the keys (`syncTableOwnedCopy`),
/// whatever `USE_SYNC_TABLES` says for the run.
private func makeFixture(tick: Bool, onJoin: Bool = true, tickReentry: TickReentry? = nil, memberTicks: Bool = false) async throws -> Fixture {
    let definition: LandDefinition<JoinFlipTestState>
    switch (tick, onJoin) {
    case (true, true):
        definition = Land("join-flip", using: JoinFlipTestState.self) {
            ServerEvents { Register(JoinFlipTestEvent.self) }
            Rules {
                OnJoin { state, ctx in
                    state.joins += 1
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, ctx in
                    if memberTicks { state.members[JoinFlipMember(n: state.members.count)] = state.members.count }
                    if tickReentry?.fire() == true { ctx.emitEvent(JoinFlipTestEvent(note: "after the re-entry"), to: .all) }
                }
            }
        }
    case (false, true):
        definition = Land("join-flip", using: JoinFlipTestState.self) {
            Rules {
                OnJoin { state, ctx in
                    state.joins += 1
                }
            }
        }
    case (true, false):
        definition = Land("join-flip", using: JoinFlipTestState.self) {
            Rules {}
            Lifetime {
                Tick(every: .seconds(3600)) { _, _ in }
            }
        }
    case (false, false):
        definition = Land("join-flip", using: JoinFlipTestState.self) { Rules {} }
    }
    let sent = FlipFrames()
    // Tick lands start their loops (hourly, so they never fire in a test) to have periodic
    // sync; without loops a keeper has none, and its tick turns run the phase for joins.
    // A tick land's fixture returns once its tick loop has written its first deadline, so a
    // test's stepped tick doesn't race the loop's first deadline write (#335).
    let firstTickSleep = FirstTickSleepSignal()
    let keeper = TickLoopClock.$forNewKeepers.withValue(tick ? firstTickSleep.tickLoopClock : .continuous) {
        LandKeeper(
            definition: definition,
            initialState: JoinFlipTestState(),
            autoStartLoops: tick
        )
    }
    var envConfig: TransportEnvConfig?
    if memberTicks {
        var pinned = TransportEnvConfig.fromEnvironment()
        pinned.useSyncTables = true
        envConfig = pinned
    }
    let adapter = TransportAdapter(
        keeper: keeper,
        transport: sent,
        landID: "join-flip",
        transportEnvConfig: envConfig
    )
    await sent.setDelegate(adapter)
    // The freeze tests assert, while frozen, that a ready join hasn't flipped: no deadline may
    // fire inside that window, or the auto-resume flips it first. No test here tests a deadline.
    await adapter.setDebugFreezeSettleDeadline(freezeWithoutDeadline)
    await adapter.setDebugFreezeAutoResumeTimeout(freezeWithoutDeadline)
    try await requireCompletion("the fixture never attached its transport") { await keeper.setTransport(adapter) }
    if tick {
        // A test past a timeout here would run into the race the wait rules out (#335).
        try await requireCompletion("the tick loop never wrote its first deadline") {
            await firstTickSleep.waitUntilReached()
        }
    }
    return Fixture(keeper: keeper, adapter: adapter, sent: sent)
}

private let joinResponseBuilder: @Sendable (PlayerID, Int32) -> Data? = { playerID, slot in
    try? JSONEncoder().encode(TransportMessage.joinResponse(
        requestID: "r-\(playerID.rawValue)",
        success: true,
        playerID: playerID.rawValue,
        playerSlot: slot,
        encoding: "json"
    ))
}


/// The same deadline race used by HangBound's gate helper, also for waits that return a value.
/// A structured race would still wait for a losing operation that ignores cancellation.
private func requireCompletion<Value: Sendable>(
    _ issue: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    let outcome = await raceDeadline(testHangBound, work)
    let result: Result<Value, any Error>? = if case .finished(let value) = outcome { value } else { nil }
    let completed = try #require(result, Comment(rawValue: issue), sourceLocation: sourceLocation)
    try Task.checkCancellation()
    return try completed.get()
}

private func requireArrival(
    _ gate: TestGate, _ issue: String, count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try #require(await gate.waitForArrivals(count, within: testHangBound),
                 Comment(rawValue: issue), sourceLocation: sourceLocation)
}

/// A pre-opened gate signals registration without holding the membership queue.
private func registrationSignal(_ fixture: Fixture) async -> TestGate {
    let gate = TestGate()
    gate.open()
    await fixture.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await gate.arrive() })
    return gate
}

/// The adapter core's parks, seen at each segment's end (`observeParksForTesting`): a gate's
/// park is an event here.
private final class ParkSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var last = 0
    private var waits: [(above: Int, gate: TestGate, fired: Bool)] = []

    /// The parked count at the latest segment end.
    var current: Int { lock.withLock { last } }

    /// A gate that gets one arrival at the first segment end with more than `above` parked.
    func whenAbove(_ above: Int) -> TestGate {
        let gate = TestGate()
        gate.open()
        lock.withLock { waits.append((above, gate, false)) }
        return gate
    }

    func note(_ parked: Int) {
        var fired: [TestGate] = []
        lock.withLock {
            last = parked
            for index in waits.indices where !waits[index].fired && parked > waits[index].above {
                waits[index].fired = true
                fired.append(waits[index].gate)
            }
        }
        for gate in fired { Task { await gate.arrive() } }
    }
}

private typealias JoinTask = Task<TransportAdapter.JoinResult, any Error>

/// On the join flow a tick land's join commits at a tick and its own registration requests the
/// sync turn that flips it (#954 5c), so a test that keeps the flip for a later point holds
/// flips until then (`releaseFlips`). The drive path flips at the next tick's sync phase.
private func holdFlipsOnJoinFlow(_ fixture: Fixture) async -> Bool {
    let flow = fixture.keeper.testPort.joinWaitsForTick
    if flow { await fixture.adapter.setJoinFlipHeldForTesting(true) }
    return flow
}

private func releaseFlips(_ fixture: Fixture, _ held: Bool) async {
    if held { await fixture.adapter.setJoinFlipHeldForTesting(false) }
}

/// Start a join that may be held across multiple steps. Its owner bounds the completion wait
/// after releasing the holds or driving the turn that should complete it.
private func startJoin(_ fixture: Fixture, session: SessionID, player: PlayerID) -> JoinTask {
    Task {
        let client = ClientID("c-\(session.rawValue)")
        try await requireCompletion("session \(session.rawValue) never connected") {
            await fixture.adapter.onConnect(sessionID: session, clientID: client)
        }
        let result = try await joinSteppingTicksOnTickLand(fixture.keeper) { try await fixture.adapter.performJoin(
            playerSession: PlayerSession(playerID: player.rawValue, deviceID: "dev", metadata: [:]),
            clientID: client,
            sessionID: session,
            authInfo: nil,
            joinResponse: joinResponseBuilder
        ) }
        return try #require(result, "session \(session.rawValue) got no join result")
    }
}

private func joinCompletion(
    _ join: JoinTask, _ issue: String = "the join's task never finished",
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> Result<TransportAdapter.JoinResult, any Error> {
    try await requireCompletion(issue, sourceLocation: sourceLocation) { await join.result }
}

/// A join through the in-turn path with no intervening test steps.
private func joinInTurn(_ fixture: Fixture, session: SessionID, player: PlayerID) async throws -> TransportAdapter.JoinResult {
    let join = startJoin(fixture, session: session, player: player)
    defer { join.cancel() }
    return try await joinCompletion(join, "session \(session.rawValue)'s join never finished").get()
}

/// One iteration of the keeper's sync loop on its core (`.syncDue`): with no tick deadline it is
/// a sync-only turn; with one inside the coincident window it folds the sync into that tick.
private func loopSync(_ fixture: Fixture, now: ContinuousClock.Instant? = nil, tickDeadline: ContinuousClock.Instant? = nil) async throws {
    let turns = try #require(fixture.keeper.liveTurns, "the keeper doesn't run on its core")
    try await requireCompletion("the loop sync never returned") {
        await turns.driveSyncDueForTesting(now: now, tickDeadline: tickDeadline)
    }
}

private func waitForOutboundIdle(_ fixture: Fixture, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try await requireCompletion("the outbound writer never went idle", sourceLocation: sourceLocation) {
        await fixture.adapter.waitForOutboundIdleForTesting()
    }
}

private func freezeLand(_ fixture: Fixture, sourceLocation: SourceLocation = #_sourceLocation) async throws -> DebugFreezeResponse {
    try await requireCompletion("the debug freeze never finished", sourceLocation: sourceLocation) {
        try await fixture.adapter.debugFreeze()
    }
}

private func resumeLand(_ fixture: Fixture, _ freeze: DebugFreezeResponse, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    _ = try await requireCompletion("the debug resume never finished", sourceLocation: sourceLocation) {
        await fixture.adapter.debugResume(freezeToken: freeze.freezeToken)
    }
}

@Suite(
    "Join completes in a turn (#69)"
)
struct TransportAdapterJoinFlipTests {
    @Test("Tickless land: the join returns after its flip; JoinResponse, then a firstSync with OnJoin applied")
    func ticklessJoinFlips() async throws {
        let fixture = try await makeFixture(tick: false)
        let s1 = SessionID("s1")
        let result = try await joinInTurn(fixture, session: s1, player: PlayerID("p1"))
        #expect(result.completedInTurn)
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
        #expect(await fixture.sent.firstSyncJoins(for: s1) == 1)
        #expect(await fixture.adapter.isJoining(s1) == false)
        #expect(await fixture.adapter.inTurnJoinFlips == 1)
        #expect(await fixture.keeper.currentState().joins == 1)
    }

    @Test("Tickless land without OnJoin: the join flips in the sync-only turn its registration requests")
    func ticklessJoinWithoutOnJoinFlips() async throws {
        let fixture = try await makeFixture(tick: false, onJoin: false)
        let s1 = SessionID("s1")
        _ = try await joinInTurn(fixture, session: s1, player: PlayerID("p1"))
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
    }

    /// The actor's `flipWaitsForRegistration` on the core (Review on #1089: the covering test,
    /// `registrationAfterOnJoinKeepsTheStamp`, lost its negative half). While the registration
    /// is held, neither the tick that consumes OnJoin nor a sync loop iteration flips the join.
    @Test("Not registered with the transport yet: a consumed join doesn't flip until it is; its registration then flips it in a sync-only turn (#1090)")
    func flipWaitsForRegistration() async throws {
        let fixture = try await makeFixture(tick: true)
        let gate = TestGate()
        defer { gate.open() }
        await fixture.adapter.installHolds(HoldRegistry.at(.keeperJoinReturned) { await gate.arrive() })
        let s1 = SessionID("s1")
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        try await requireArrival(gate, "the join never reached keeperJoinReturned")
        #expect(await fixture.adapter.admittedNotRegisteredForTesting(s1), "admitted, not registered (#555)")
        try await stepTick(fixture)
        try await loopSync(fixture)
        #expect(await fixture.adapter.isJoiningInTurn(s1), "flipped while its registration was held")
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == [], "a frame went to the unregistered joiner")
        // No periodic sync or tick runs from here on: the registration requests the sync-only
        // turn that flips it.
        gate.open()
        await fixture.adapter.installHolds(nil)
        _ = try await joinCompletion(join).get()
        #expect(await !fixture.adapter.admittedNotRegisteredForTesting(s1))
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
    }

    @Test("Periodic land: the tick that consumes OnJoin flips the join in that turn's sync phase, after everyone's frames")
    func periodicJoinFlipsInTheConsumingTick() async throws {
        let fixture = try await makeFixture(tick: true)
        let registered = await registrationSignal(fixture)
        let s0 = SessionID("s0"), s1 = SessionID("s1")
        // A first member, flipped by a sync of its own.
        let first = startJoin(fixture, session: s0, player: PlayerID("p0"))
        defer { first.cancel() }
        try await requireArrival(registered, "s0 never registered")
        try await stepTick(fixture)
        _ = try await joinCompletion(first, "the first join never finished").get()
        try await waitForOutboundIdle(fixture)

        let second = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { second.cancel() }
        try await requireArrival(registered, "s1 never registered", count: 2)
        // The tick consumes the OnJoin input; no sync is due by the cadence, and the ready join
        // runs the turn's sync phase, which flips it. No periodic sync runs in this test.
        let joinTicksBefore = await fixture.keeper.joinSyncTicks
        try await stepTick(fixture)
        #expect(await fixture.keeper.currentState().joins == 2)
        #expect(!(await fixture.adapter.isJoiningInTurn(s1)), "flipped by the tick turn itself")
        // On the join flow the consuming tick commits the join, and the registration after that
        // turn requests the sync-only turn that flips it: not a join sync tick (#954 5c).
        let joinSyncTick = fixture.keeper.testPort.joinWaitsForTick ? 0 : 1
        #expect(await fixture.keeper.joinSyncTicks == joinTicksBefore + joinSyncTick, "counted as a join sync tick on the drive path")
        _ = try await joinCompletion(second, "the second join never finished").get()
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
        #expect(await fixture.sent.firstSyncJoins(for: s1) == 2)
        // The member's diff of that commit comes before the joiner's frames.
        let frames = await fixture.sent.frames
        let s0Last = frames.lastIndex { if case .session(let s) = $0.target { return s == s0 } else { return false } }
        let s1First = frames.firstIndex { if case .session(let s) = $0.target { return s == s1 } else { return false } }
        let memberFrame = try #require(s0Last, "the member got no frame")
        let joinerFrame = try #require(s1First, "the joiner got no frame")
        #expect(memberFrame < joinerFrame)
    }

    @Test("No committed sync within the flip timeout: the join fails with timeout, and never flips later")
    func joinTimesOut() async throws {
        let fixture = try await makeFixture(tick: true)
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: .milliseconds(50), budget: nil)
        let held = await holdFlipsOnJoinFlow(fixture)
        let s1 = SessionID("s1")
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        let result = try await joinCompletion(join)
        #expect(throws: JoinFlipError.timeout) { try result.get() }
        // It never flips later.
        await releaseFlips(fixture, held)
        try await stepTick(fixture)
        try await loopSync(fixture)
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == [])
    }

    /// The flip timeout runs on its session's lane and `.membership` (#546 B3-2c), as its queue
    /// item did. Fired while the join's end holds both, it queues behind the end on both lanes
    /// and parks at its `wait`. The end only registers the join: on a tick land the flip is the
    /// next tick's. Rows: the timeout acts after the end and before that tick, and fails the
    /// join; held past the flip, it finds nothing to time out. On the join flow the join commits
    /// at its tick and the registration requests the flip's sync-only turn (#954 5c), so the
    /// flips are held until the row's flip point.
    @Test(
        "A flip timeout fired during the join's end queues behind it on both lanes and acts after it (#546 B3-2c)",
        arguments: [false, true]
    )
    func flipTimeoutWaitsForTheJoinEnd(heldPastTheFlip: Bool) async throws {
        let fixture = try await makeFixture(tick: true)
        // No timer: the test fires the timeout itself.
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        let held = await holdFlipsOnJoinFlow(fixture)
        let endGate = TestGate()
        let timeoutQueued = TestGate()
        defer { endGate.open(); timeoutQueued.open() }
        // Item 1 is the join's start, item 2 its end, item 3 the flip timeout.
        await fixture.adapter.installHolds(
            HoldRegistry<TransportAdapterHoldPoint>()
                .on(.keeperJoinReturned) { await endGate.arrive() }
                .on(.membershipQueued, arrival: 3) { await timeoutQueued.arrive() }
                .hook
        )
        let parks = ParkSignal()
        // Debug builds only: a release build has no park hook, and skips the park waits below.
        let parksObserved = await fixture.adapter.observeParksForTesting { parked, _ in parks.note(parked) }
        let s1 = SessionID("s1")
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        try await requireArrival(endGate, "the join's end never reached keeperJoinReturned")
        let fire = try #require(await fixture.adapter.flipTimeoutForTesting(s1), "the join has no flip waiter")
        let pendingBefore = await fixture.adapter.pendingChainRendezvousCountForTesting()
        let fired = Task { await fire() }
        try await requireArrival(timeoutQueued, "the flip timeout never queued on its lanes")
        // Queued behind the end on both lanes; its rendezvous pending; the join still joining.
        let lanes = await fixture.adapter.membershipLanesForTesting()
        #expect(lanes.sessions[s1]?.owner == 2 && lanes.sessions[s1]?.queue == [3], "\(lanes)")
        #expect(lanes.land.owner == 2 && lanes.land.queue == [3], "\(lanes)")
        #expect(await fixture.adapter.pendingChainRendezvousCountForTesting() == pendingBefore + 1, "the timeout acted during the end")
        #expect(await fixture.adapter.isJoiningInTurn(s1), "the timeout failed the join during its end")
        if heldPastTheFlip {
            endGate.open()
            await releaseFlips(fixture, held)
            try await stepTick(fixture)
            try await loopSync(fixture)
            _ = try await joinCompletion(join).get()
            timeoutQueued.open()
        } else {
            // Parked at its `wait` behind the end, then released with the end.
            let wait = parks.whenAbove(parks.current)
            timeoutQueued.open()
            if parksObserved { try await requireArrival(wait, "the flip timeout never parked at its wait") }
            #expect(await fixture.adapter.pendingChainRendezvousCountForTesting() == pendingBefore + 1, "the timeout acted before the end released its lanes")
            endGate.open()
            let result = try await joinCompletion(join)
            #expect(throws: JoinFlipError.timeout) { try result.get() }
            await releaseFlips(fixture, held)
        }
        try await requireCompletion("the flip timeout's chain never ended") { await fired.value }
        #expect(await fixture.adapter.pendingChainRendezvousCountForTesting() == 0)
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == (heldPastTheFlip ? ["joinResponse", "firstSync"] : []))
    }

    /// `timeOutJoin` compares the admission's ticket (#546 B3-2c, Review S2): an older
    /// admission's timeout that runs while a newer admission of the same session is joining
    /// leaves the newer one alone. The newer join reconnects on the same session ID after the
    /// older one joined and disconnected; its end holds the lanes until the old timeout queued.
    @Test("An older admission's flip timeout doesn't fail a newer join of the same session (#546 B3-2c)")
    func staleFlipTimeoutSparesTheNewerJoin() async throws {
        let fixture = try await makeFixture(tick: true)
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        let firstEnd = TestGate()
        let secondEnd = TestGate()
        defer { firstEnd.open(); secondEnd.open() }
        await fixture.adapter.installHolds(
            HoldRegistry<TransportAdapterHoldPoint>()
                .on(.keeperJoinReturned, arrival: 1) { await firstEnd.arrive() }
                .on(.keeperJoinReturned, arrival: 2) { await secondEnd.arrive() }
                .hook
        )
        let parks = ParkSignal()
        // Debug builds only: a release build has no park hook, and skips the park waits below.
        let parksObserved = await fixture.adapter.observeParksForTesting { parked, _ in parks.note(parked) }
        let s1 = SessionID("s1")
        // The older admission: its timeout captured, then joined (the tick consumes OnJoin, the
        // registration flips it).
        let older = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { older.cancel() }
        try await requireArrival(firstEnd, "the older join's end never reached keeperJoinReturned")
        let staleTimeout = try #require(await fixture.adapter.flipTimeoutForTesting(s1), "the older join has no flip waiter")
        try await stepTick(fixture)
        try await loopSync(fixture)
        firstEnd.open()
        _ = try await joinCompletion(older).get()
        try await requireCompletion("the disconnect never returned") {
            await fixture.adapter.onDisconnect(sessionID: s1, clientID: ClientID("c-s1"))
        }
        // The newer admission of the same session, held in its end. On the join flow its flip is
        // held too, so it is still joining when the stale timeout acts (#954 5c).
        let held = await holdFlipsOnJoinFlow(fixture)
        let newer = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { newer.cancel() }
        try await requireArrival(secondEnd, "the newer join's end never reached keeperJoinReturned")
        let wait = parks.whenAbove(parks.current)
        let fired = Task { await staleTimeout() }
        // In a release build the timeout may queue after the end released the lanes; it still
        // acts before the newer join's tick, which the outcome below needs.
        if parksObserved { try await requireArrival(wait, "the stale timeout never parked behind the newer join's end") }
        // The newer end releases the lanes before any tick: the stale timeout acts while the
        // newer join is still joining.
        secondEnd.open()
        try await requireCompletion("the stale timeout's chain never ended") { await fired.value }
        #expect(await fixture.adapter.isJoiningInTurn(s1), "the stale timeout failed the newer join")
        await releaseFlips(fixture, held)
        try await stepTick(fixture)
        try await loopSync(fixture)
        _ = try await joinCompletion(newer).get()
    }

    @Test("Flip budget: ready joins flip first in, first out, at most the budget per commit; the tick's commit is the first")
    func flipBudgetIsFIFO() async throws {
        let fixture = try await makeFixture(tick: true)
        let registered = await registrationSignal(fixture)
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: nil, budget: 2)
        let held = await holdFlipsOnJoinFlow(fixture)
        await fixture.adapter.captureJoinCommitsForTesting()
        let sessions = (1...5).map { SessionID("s\($0)") }
        var joins: [JoinTask] = []
        defer { joins.forEach { $0.cancel() } }
        for (index, session) in sessions.enumerated() {
            joins.append(startJoin(fixture, session: session, player: PlayerID("p\(index)")))
            try await requireArrival(registered, "\(session.rawValue) never registered", count: index + 1)
        }
        // The tick consumes all five OnJoin inputs; its sync phase flips the first two. The
        // leftovers wait for the periodic syncs (stepped here).
        var flippedPerCommit: [Int] = []
        let beforeTick = await fixture.adapter.inTurnJoinFlips
        await releaseFlips(fixture, held)
        try await stepTick(fixture)
        flippedPerCommit.append(await fixture.adapter.inTurnJoinFlips - beforeTick)
        for _ in 0..<2 {
            // A commit's frames still in the writer defer the next sync-only turn (back
            // pressure); a stepped sync after a drain always runs.
            try await waitForOutboundIdle(fixture)
            let before = await fixture.adapter.inTurnJoinFlips
            try await loopSync(fixture)
            flippedPerCommit.append(await fixture.adapter.inTurnJoinFlips - before)
        }
        if held {
            // The join flow flips the tick's leftovers in follow-up sync-only turns, as a
            // tickless land does (#954 5c), so the stepped windows don't line up with commits:
            // the budget is read per commit. The per-commit record is a debug witness, so a
            // release build checks only the FIFO order below.
            #if DEBUG
            let perCommit = await fixture.adapter.flipsPerCommitForTesting
            #expect(perCommit == [2, 2, 1], "flipped per commit: \(perCommit)")
            #endif
        } else {
            #expect(flippedPerCommit == [2, 2, 1], "flipped per commit: \(flippedPerCommit)")
        }
        for (session, join) in zip(sessions, joins) {
            _ = try await joinCompletion(join, "session \(session.rawValue)'s join never finished").get()
        }
        try await waitForOutboundIdle(fixture)
        // FIFO: each JoinResponse goes out in admission order.
        let frames = await fixture.sent.frames
        let order = sessions.map { session in
            frames.firstIndex { if case .session(let s) = $0.target { return s == session } else { return false } } ?? -1
        }
        #expect(order == order.sorted())
    }

    @Test("Periodic land under writer back-pressure: a deferred join sync isn't retried every tick; the next periodic sync flips it")
    func joinSyncUnderBackPressureWaitsForThePeriodicSync() async throws {
        let fixture = try await makeFixture(tick: true)
        let registered = await registrationSignal(fixture)
        let s0 = SessionID("s0"), s1 = SessionID("s1"), s2 = SessionID("s2")
        let first = startJoin(fixture, session: s0, player: PlayerID("p0"))
        defer { first.cancel() }
        try await requireArrival(registered, "s0 never registered")
        try await stepTick(fixture)
        _ = try await joinCompletion(first, "the first join never finished").get()
        try await waitForOutboundIdle(fixture)

        let pressured = BackPressureSwitch()
        pressured.set(true)
        await fixture.adapter.setWriterBackPressureOverrideForTesting { pressured.isOn }
        // Read before the join: on the join flow the joiner's own sync request, made at its
        // registration after the commit's tick, is the deferred join sync (#954 5c).
        let deferredBefore = await fixture.keeper.inTurnDeferredTurns
        let second = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { second.cancel() }
        try await requireArrival(registered, "s1 never registered", count: 2)
        // The tick's join sync is deferred: counted once, and the join waits.
        try await stepTick(fixture)
        let deferredAfterTick = await fixture.keeper.inTurnDeferredTurns
        #expect(deferredAfterTick == deferredBefore + 1, "deferred \(deferredBefore) → \(deferredAfterTick)")
        #expect(await fixture.keeper.joinSyncWaitsForCommit)
        #expect(await fixture.adapter.isJoiningInTurn(s1))
        // Neither later ticks nor another join's registration run a join sync again (each
        // would be deferred and counted).
        let third = startJoin(fixture, session: s2, player: PlayerID("p2"))
        defer { third.cancel() }
        try await requireArrival(registered, "s2 never registered", count: 3)
        try await stepTick(fixture)
        try await stepTick(fixture)
        #expect(await fixture.keeper.inTurnDeferredTurns == deferredBefore + 1, "one deferral per back-pressure episode")
        #expect(await fixture.adapter.isJoiningInTurn(s1))
        #expect(await fixture.adapter.isJoiningInTurn(s2))

        // The writer drains: the periodic sync commits and flips both, in admission order.
        pressured.set(false)
        try await loopSync(fixture)
        _ = try await joinCompletion(second, "the second join never finished").get()
        _ = try await joinCompletion(third, "the third join never finished").get()
        #expect(!(await fixture.keeper.joinSyncWaitsForCommit))
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
        #expect(await fixture.sent.kinds(for: s2) == ["joinResponse", "firstSync"])
        #expect(await fixture.sent.firstSyncJoins(for: s2) == 3)
    }

    @Test("Periodic land: a registration inside the fold window doesn't run the folded sync ahead of the tick; the tick flips the join")
    func registrationInFoldWindowWaitsForTheTick() async throws {
        let fixture = try await makeFixture(tick: true)
        let registered = await registrationSignal(fixture)
        let s0 = SessionID("s0"), s1 = SessionID("s1")
        let first = startJoin(fixture, session: s0, player: PlayerID("p0"))
        defer { first.cancel() }
        try await requireArrival(registered, "s0 never registered")
        try await stepTick(fixture)
        _ = try await joinCompletion(first, "the first join never finished").get()
        try await waitForOutboundIdle(fixture)

        // s1's OnJoin is consumed by a tick while its registration is held.
        let gate = TestGate()
        defer { gate.open() }
        await fixture.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinReturned) { await gate.arrive() }
            .on(.joinSyncRequested) { await registered.arrive() }
            .hook)
        let second = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { second.cancel() }
        try await requireArrival(gate, "the second join never reached keeperJoinReturned")
        try await stepTick(fixture)
        #expect(await fixture.keeper.currentState().joins == 2)
        #expect(await fixture.adapter.isJoiningInTurn(s1))

        // The sync loop fires inside the coincident window of the next tick: it folds.
        let foldsBefore = await fixture.keeper.foldedSyncs
        let now = ContinuousClock.now
        try await loopSync(fixture, now: now, tickDeadline: now + .milliseconds(1))
        #expect(await fixture.keeper.foldedSyncs == foldsBefore + 1)
        #expect(await fixture.keeper.inTurnSyncDueForTesting)
        try await waitForOutboundIdle(fixture)
        let beforeRegistration = await fixture.sent.frames.count

        // Registration finishes; its sync-only turn request (made again here, so the check
        // doesn't depend on when the adapter's own one runs) must not take the folded sync.
        gate.open()
        try await requireArrival(registered, "s1 never registered", count: 2)
        await fixture.adapter.installHolds(nil)
        try await requireCompletion("the join-sync request never returned") {
            await fixture.keeper.requestJoinSyncTurn()
        }
        #expect(await fixture.keeper.inTurnSyncDueForTesting, "the folded sync still waits for the tick")
        #expect(await fixture.adapter.isJoiningInTurn(s1))
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.frames.count == beforeRegistration, "no frame ahead of the tick")

        // The tick turn runs the folded (cadence) sync, which flips the join.
        let joinTicksBefore = await fixture.keeper.joinSyncTicks
        try await stepTick(fixture)
        _ = try await joinCompletion(second, "the second join never finished").get()
        #expect(!(await fixture.keeper.inTurnSyncDueForTesting))
        #expect(await fixture.keeper.joinSyncTicks == joinTicksBefore, "a cadence sync, not a join sync tick")
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
    }

    @Test("A disconnect while joining fails the join with disconnected")
    func disconnectWhileJoining() async throws {
        let fixture = try await makeFixture(tick: true)
        let registered = await registrationSignal(fixture)
        let s1 = SessionID("s1")
        _ = await holdFlipsOnJoinFlow(fixture)
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        try await requireArrival(registered, "s1 never registered")
        try await requireCompletion("the disconnect never returned") {
            await fixture.adapter.onDisconnect(sessionID: s1, clientID: ClientID("c-s1"))
        }
        let result = try await joinCompletion(join)
        #expect(throws: JoinFlipError.disconnected) { try result.get() }
    }

    @Test("Tickless land over the budget: leftover joins flip in follow-up sync-only turns")
    func ticklessLeftoversFlip() async throws {
        let fixture = try await makeFixture(tick: false)
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: nil, budget: 1)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<4 {
                group.addTask { _ = try await joinInTurn(fixture, session: SessionID("s\(index)"), player: PlayerID("p\(index)")) }
            }
            // Each child bounds its join, so the group cannot be held by a stranded join.
            try await group.waitForAll()
        }
        #expect(await fixture.adapter.inTurnJoinFlips == 4)
    }

    @Test("A failed flip commit ends the land (#535 row 15): nothing reaches the joiner, and its join fails")
    func failedFlipPlanEndsTheLand() async throws {
        let fixture = try await makeFixture(tick: true)
        let registered = await registrationSignal(fixture)
        let s1 = SessionID("s1")
        let held = await holdFlipsOnJoinFlow(fixture)
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        try await requireArrival(registered, "s1 never registered")
        // The tick's sync phase (run for the ready join) throws: the first throw ends the land.
        await fixture.adapter.setSyncPlanFaultForTesting { throw SyncPlanFault() }
        await releaseFlips(fixture, held)
        try await stepTick(fixture)
        #expect(fixture.keeper.failure?.kind == .syncPlan)
        #expect(fixture.keeper.destructionCause == .failed)
        try await requireCompletion("the land never drained") { await fixture.keeper.waitUntilDrained() }
        let result = try await joinCompletion(join)
        #expect(throws: (any Error).self) { try result.get() }
        #expect(await fixture.sent.kinds(for: s1) == [], "no joinResponse or firstSync from the failed plan")
    }

    @Test("Tickless land: a plan that throws while a join waits ends the land at once, with no retry (#535 row 15)")
    func failingPlanOnTicklessJoinEndsTheLand() async throws {
        let fixture = try await makeFixture(tick: false)
        await fixture.adapter.setSyncPlanFaultForTesting { throw SyncPlanFault() }
        let join = startJoin(fixture, session: SessionID("s1"), player: PlayerID("p1"))
        defer { join.cancel() }
        let result = try await joinCompletion(join)
        #expect(throws: (any Error).self) { try result.get() }
        #expect(fixture.keeper.failure?.kind == .syncPlan)
        #expect(await fixture.keeper.joinSyncTurnsForTesting == 0, "no join-sync retry turn")
    }

    @Test("At joinSyncRequested an in-turn join is registered and not flipped; its sync-only turn flips it after release (#555)")
    func joinSyncRequestedIsRegisteredNotFlipped() async throws {
        // Tickless: the join's own turn consumes its OnJoin, so only the sync turn is missing.
        let fixture = try await makeFixture(tick: false)
        // The join-commit observations record only in DEBUG builds (#748); the rest runs in release too.
        #if DEBUG
        await fixture.adapter.captureJoinCommitsForTesting()
        #endif
        let returned = TestGate(), gate = TestGate()
        defer {
            returned.open()
            gate.open()
        }
        await fixture.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinReturned) { await returned.arrive() }
            .on(.joinSyncRequested) { await gate.arrive() }
            .hook)
        let s1 = SessionID("s1")
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        // The turn that applies OnJoin ends before the registration: a turn after it would run
        // a sync phase that flips the registered join before `joinSyncRequested`.
        try await requireArrival(returned, "the join never reached keeperJoinReturned")
        try await requireCompletion("the OnJoin input drain never went idle") {
            await fixture.keeper.waitForInputDrainIdleForTesting()
        }
        returned.open()
        try await requireArrival(gate, "the join never reached joinSyncRequested")
        #expect(await fixture.adapter.isInTurnJoinRegisteredForTesting(s1), "registered with the transport")
        #expect(await fixture.adapter.isJoiningInTurn(s1), "not flipped")
        // The named observations (#555), keyed by the attempt (no router attempt number here).
        #expect(await !fixture.adapter.admittedNotRegisteredForTesting(s1), "registered")
        #if DEBUG
        let attempt = TransportAdapter.JoinAttemptKey(sessionID: s1, attempt: nil)
        #expect(await !fixture.adapter.joinFlippedForTesting(attempt))
        #expect(await !fixture.adapter.initialSyncCommittedForTesting(attempt))
        #endif
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == [])
        gate.open()
        await fixture.adapter.installHolds(nil)
        _ = try await joinCompletion(join).get()
        #expect(await !fixture.adapter.isJoiningInTurn(s1), "the sync-only turn flipped it")
        #if DEBUG
        #expect(await fixture.adapter.joinFlippedForTesting(attempt))
        #expect(await fixture.adapter.initialSyncCommittedForTesting(attempt))
        #expect(await !fixture.adapter.joinFlippedForTesting(.init(sessionID: s1, attempt: 7)), "keyed by the attempt")
        #endif

        // A session ticket token (#555): current while joined, not after a teardown.
        let ticket = try #require(await fixture.adapter.sessionTicketForTesting(s1), "the joined session has no ticket")
        #expect(await fixture.adapter.ticketIsCurrentForTesting(ticket))
        await fixture.adapter.endSessionTicketsForTeardown()
        #expect(await !fixture.adapter.ticketIsCurrentForTesting(ticket))
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
    }

    @Test("Tickless land: a join that becomes ready during a debug freeze flips after the resume")
    func joinReadyDuringFreezeFlipsAfterResume() async throws {
        let fixture = try await makeFixture(tick: false)
        // Disable the flip timeout while the join waits out the freeze.
        await fixture.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        let gate = TestGate(), registered = TestGate()
        defer { gate.open() }
        registered.open()
        await fixture.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinReturned) { await gate.arrive() }
            .on(.joinSyncRequested) { await registered.arrive() }
            .hook)
        let s1 = SessionID("s1")
        let join = startJoin(fixture, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        try await requireArrival(gate, "the join never reached keeperJoinReturned")

        let freeze = try await freezeLand(fixture)
        gate.open()
        try await requireArrival(registered, "s1 never registered during the freeze")
        await fixture.adapter.installHolds(nil)
        try #require(await fixture.adapter.hasJoinsAwaitingSyncForTesting(), "s1 isn't ready to flip")
        // The join's sync-only turn runs while frozen and is skipped.
        try await requireCompletion("the join-sync request never returned") {
            await fixture.keeper.requestJoinSyncTurn()
        }
        #expect(await fixture.adapter.isJoiningInTurn(s1))

        try await resumeLand(fixture, freeze)
        let result = try await joinCompletion(join, "the join never finished after the resume").get()
        #expect(result.completedInTurn)
        try await waitForOutboundIdle(fixture)
        #expect(await fixture.sent.kinds(for: s1) == ["joinResponse", "firstSync"])
    }
    // MARK: - The in-turn resume (#546 L2b, plan §3.4)

    @Test("Resume, writer free: the deferred sync's phase flips the ready join; no join-sync turn")
    func resumeFlipsReadyJoinInItsOwnPhase() async throws {
        let f = try await makeFixture(tick: false)
        let ready = try await readyUnflippedJoin(f, session: SessionID("s1"), player: PlayerID("p1"))
        defer { ready.cancel() }
        let freeze = try await freezeLand(f)
        try await requireCompletion("syncNow never returned") {
            await f.adapter.syncNow()
        }
        #expect(await f.adapter.debugFreezeState.deferredSyncNow, "the frozen sync is left to the resume")

        let before = await f.keeper.joinSyncRequestTurnsForTesting
        try await resumeLand(f, freeze)
        #expect(await f.keeper.joinSyncRequestTurnsForTesting == before, "step 1 flipped it: step 2 requested nothing")
        try #require(await !f.adapter.isJoiningInTurn(ready.session), "the resume didn't flip the join")

        #expect(try await ready.finish(f))

        try await waitForOutboundIdle(f)
        #expect(await f.sent.kinds(for: ready.session) == ["joinResponse", "firstSync"])
    }

    @Test("Resume, no deferred sync: step 2's join-sync turn flips the ready join")
    func resumeJoinSyncTurnFlipsReadyJoin() async throws {
        let f = try await makeFixture(tick: false)
        let ready = try await readyUnflippedJoin(f, session: SessionID("s1"), player: PlayerID("p1"))
        defer { ready.cancel() }
        let freeze = try await freezeLand(f)
        #expect(await !f.adapter.debugFreezeState.deferredSyncNow, "no sync was asked while frozen")

        let before = await f.keeper.joinSyncRequestTurnsForTesting
        try await resumeLand(f, freeze)
        #expect(await f.keeper.joinSyncRequestTurnsForTesting == before + 1, "step 2 ran its join-sync turn")
        try #require(await !f.adapter.isJoiningInTurn(ready.session), "the resume didn't flip the join")

        #expect(try await ready.finish(f))

        try await waitForOutboundIdle(f)
        #expect(await f.sent.kinds(for: ready.session) == ["joinResponse", "firstSync"])
    }

    @Test("Tickless land: a freeze's settle plans no joiner; a ready join stays unflipped until the resume flips it (#546 L2d-1)")
    func settlePlansNoJoiner() async throws {
        let f = try await makeFixture(tick: false)
        // A joined member, so the land isn't empty and the settle's phase runs.
        let member = SessionID("s0")
        _ = try await joinInTurn(f, session: member, player: PlayerID("p0"))
        let ready = try await readyUnflippedJoin(f, session: SessionID("s1"), player: PlayerID("p1"))
        defer { ready.cancel() }
        let freeze = try await freezeLand(f)

        try await waitForOutboundIdle(f)
        // The settle passes no joiners to its phase: the join is still joining, and its session
        // got neither a JoinResponse nor a firstSync.
        #expect(await f.adapter.isJoiningInTurn(ready.session), "the settle flipped the ready join")
        #expect(await f.sent.kinds(for: ready.session).isEmpty, "the settle sent frames to the joiner")

        try await resumeLand(f, freeze)
        try #require(await !f.adapter.isJoiningInTurn(ready.session), "the resume didn't flip the join")
        #expect(try await ready.finish(f))
        try await waitForOutboundIdle(f)
        #expect(await f.sent.kinds(for: ready.session) == ["joinResponse", "firstSync"])
    }

    @Test("Resume, writer held, no periodic sync: step 2 is skipped; the writer-drain retry flips the join")
    func resumeLeavesJoinToTheDrainRetry() async throws {
        let f = try await makeFixture(tick: false)
        let ready = try await readyUnflippedJoin(f, session: SessionID("s1"), player: PlayerID("p1"))
        defer { ready.cancel() }
        let freeze = try await freezeLand(f)
        try await requireCompletion("syncNow never returned") {
            await f.adapter.syncNow()
        }

        await f.adapter.setWriterBackPressureOverrideForTesting { true }
        let before = await f.keeper.joinSyncRequestTurnsForTesting
        try await resumeLand(f, freeze)
        #expect(await f.keeper.joinSyncRequestTurnsForTesting == before, "step 1 deferred: no second phase to defer again")
        #expect(await f.adapter.isJoiningInTurn(ready.session), "nothing flipped it yet")
        let retryArmed = try await requireCompletion("checking the writer-drain retry never returned") {
            await f.adapter.keeperHasRequestedSyncWorkForTesting()
        }
        #expect(retryArmed, "the writer-drain retry is armed")

        await f.adapter.setWriterBackPressureOverrideForTesting(nil)
        try await requireCompletion("the writer-drain retry never finished") {
            await f.adapter.waitForKeeperRequestedSyncWorkForTesting()
        }
        try #require(await !f.adapter.isJoiningInTurn(ready.session), "the retry's phase flipped the join")

        #expect(try await ready.finish(f))

        try await waitForOutboundIdle(f)
        #expect(await f.sent.kinds(for: ready.session) == ["joinResponse", "firstSync"])
    }

    @Test("Resume, writer held, periodic land: step 2 is skipped; the next periodic phase flips the join")
    func resumeLeavesJoinToThePeriodicPhase() async throws {
        let f = try await makeFixture(tick: true)
        // No flip wait: the join is held across the freeze and the resume.
        await f.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        let returned = TestGate(), joinGate = TestGate()
        defer {
            returned.open()
            joinGate.open()
        }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinReturned) { await returned.arrive() }
            .on(.joinSyncRequested) { await joinGate.arrive() }
            .hook)
        let s1 = SessionID("s1")
        let join = startJoin(f, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        // A tick land consumes the join's input in a tick turn: run it while the join is
        // admitted and not registered, so that tick's phase can't flip it.
        try await requireArrival(returned, "the keeper join didn't return")
        try await stepTick(f)
        returned.open()
        try await requireArrival(joinGate, "the join didn't register")
        try #require(await f.adapter.hasJoinsAwaitingSyncForTesting(), "a ready, unflipped join")
        let freeze = try await freezeLand(f)
        try await requireCompletion("syncNow never returned") {
            await f.adapter.syncNow()
        }

        await f.adapter.setWriterBackPressureOverrideForTesting { true }
        let before = await f.keeper.joinSyncRequestTurnsForTesting
        let resumesBefore = await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0]
        try await resumeLand(f, freeze)
        #expect(await f.keeper.requestedSyncTurnsForTesting[.resume, default: 0] == resumesBefore + 1, "step 1 ran")
        // Require the intermediate state so a failure is reported before stepping the next phase.
        try #require(await f.keeper.joinSyncRequestTurnsForTesting == before, "step 1 deferred: step 2 skipped")
        try #require(await f.adapter.isJoiningInTurn(s1), "the resume flipped the join before the periodic phase")

        await f.adapter.setWriterBackPressureOverrideForTesting(nil)
        try await stepTick(f)
        try #require(await !f.adapter.isJoiningInTurn(s1), "the periodic phase flipped the join")

        joinGate.open()
        await f.adapter.installHolds(nil)
        #expect(try await joinCompletion(join).get().completedInTurn)
    }

    @Test("Resume, frozen again between step 1 and step 2: step 2 waits for the next resume")
    func resumeSkipsJoinSyncAfterARefreeze() async throws {
        let f = try await makeFixture(tick: false)
        let resumeGate = TestGate()
        defer { resumeGate.open() }
        let ready = try await readyUnflippedJoin(f, session: SessionID("s1"), player: PlayerID("p1")) {
            $0.on(.resumeAfterSync, arrival: 1) { await resumeGate.arrive() }
        }
        defer { ready.cancel() }
        let first = try await freezeLand(f)

        let before = await f.keeper.joinSyncRequestTurnsForTesting
        let adapter = f.adapter
        let resume = Task { await adapter.debugResume(freezeToken: first.freezeToken) }
        defer { resume.cancel() }
        try await requireArrival(resumeGate, "the resume didn't reach step 2")
        let second = try await freezeLand(f)
        resumeGate.open()
        _ = try await requireCompletion("the first resume task never finished") { await resume.value }
        #expect(await f.keeper.joinSyncRequestTurnsForTesting == before, "no join-sync turn while frozen again")
        #expect(await f.adapter.isJoiningInTurn(ready.session))

        try await resumeLand(f, second)
        #expect(await f.keeper.joinSyncRequestTurnsForTesting == before + 1, "the next resume requested it")
        try #require(await !f.adapter.isJoiningInTurn(ready.session), "the resume didn't flip the join")

        #expect(try await ready.finish(f))
    }
}

/// An in-turn join on a land without periodic sync, registered and ready to flip but not
/// flipped: held at `.keeperJoinReturned` until the keeper's input drain (its OnJoin turn) is
/// idle, so no input turn's phase flips it after it registers, then held at
/// `.joinSyncRequested`, before its own join-sync request. `extra` adds holds to the same
/// registry. `finish` opens the hold, removes the holds and returns whether the join completed
/// in a turn.
private struct ReadyJoin {
    let session: SessionID
    let gate: TestGate
    let task: JoinTask

    func cancel() {
        gate.open()
        task.cancel()
    }

    func finish(_ f: Fixture) async throws -> Bool {
        try await completion(f).get().completedInTurn
    }

    func completion(_ f: Fixture) async throws -> Result<TransportAdapter.JoinResult, any Error> {
        gate.open()
        await f.adapter.installHolds(nil)
        return try await joinCompletion(task)
    }
}

private func readyUnflippedJoin(
    _ f: Fixture,
    session: SessionID,
    player: PlayerID,
    extra: (HoldRegistry<TransportAdapterHoldPoint>) -> HoldRegistry<TransportAdapterHoldPoint> = { $0 }
) async throws -> ReadyJoin {
    // Disable the flip timeout while the join is held across freezes and resumes.
    await f.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
    let returned = TestGate(), requested = TestGate()
    await f.adapter.installHolds(extra(HoldRegistry<TransportAdapterHoldPoint>()
        .on(.keeperJoinReturned) { await returned.arrive() }
        .on(.joinSyncRequested) { await requested.arrive() })
        .hook)
    let task = startJoin(f, session: session, player: player)
    var handedOff = false
    defer {
        returned.open()
        if !handedOff {
            requested.open()
            task.cancel()
        }
    }
    try await requireArrival(returned, "the keeper join didn't return")
    try await requireCompletion("the OnJoin input drain never went idle") {
        await f.keeper.waitForInputDrainIdleForTesting()
    }
    returned.open()
    try await requireArrival(requested, "the join didn't register")
    handedOff = true
    return ReadyJoin(session: session, gate: requested, task: task)
}

// MARK: - A failure noted outside a turn (#704)

/// A join on a tick land, held once it registered, and flipped by the tick that consumes its
/// OnJoin input.
private func joinOnTickLand(_ f: Fixture, session: SessionID, player: PlayerID) async throws {
    let registered = TestGate()
    await f.adapter.installHolds(HoldRegistry.at(.joinSyncRequested) { await registered.arrive() })
    let join = startJoin(f, session: session, player: player)
    // An early exit opens the hold and cancels the join, so nothing stays parked (#1105).
    defer {
        registered.open()
        join.cancel()
    }
    try await requireArrival(registered, "\(session.rawValue) never registered")
    try await stepTick(f)
    registered.open()
    await f.adapter.installHolds(nil)
    #expect(try await joinCompletion(join).get().completedInTurn, "the tick flipped the join")

    try await waitForOutboundIdle(f)
}


// Two minutes: past `testHangBound` (60 s), so a hang names its step before the limit ends the test.
@Suite("A join and a rebind after an adapter noted a failure (#704)", .serialized, .timeLimit(.minutes(2)))
struct JoinFlipAfterNotedFailureTests {
    @Test("a join waiting for its flip doesn't flip after an adapter noted a failure (#704, plan test 5)")
    func waitingJoinDoesNotFlip() async throws {
        let f = try await makeFixture(tick: false)
        let s1 = SessionID("s1")
        let submit = TestGate()
        defer { submit.open() }
        let ready = try await readyUnflippedJoin(f, session: s1, player: PlayerID("p1")) {
            $0.on(.failureSubmit) { await submit.arrive() }
        }
        defer { ready.cancel() }
        let failing = Task { await f.adapter.failOutsideTurn(notedFailure) }
        defer { failing.cancel() }
        try await requireArrival(submit, "the failure never reached its submit hold")
        // The join's own join-sync turn runs now: it ends the land before its phase.
        let result = try await ready.completion(f)
        let completed = try? result.get().completedInTurn
        #expect(completed != true, "the join didn't flip")
        #expect(f.keeper.failure?.kind == .responseEncode, "the noted failure: \(String(describing: f.keeper.failure))")
        #expect(await !f.sent.kinds(for: s1).contains("joinResponse"), "no JoinResponse")
        submit.open()
        try await requireCompletion("the failure submission never finished") { await failing.value }
        try await requireCompletion("the land never drained") { await f.keeper.waitUntilDrained() }
    }

    @Test("on a tick land, a join waiting for its flip doesn't flip after a noted failure, and the tick sends nothing (#704, plan test 5)")
    func waitingJoinDoesNotFlipOnATick() async throws {
        try await tickAfterNote(syncPlanThrows: false)
    }

    @Test("the noted failure stays the first cause when the sync plan would throw (#704, plan test 7)")
    func notedFailureIsTheFirstCause() async throws {
        try await tickAfterNote(syncPlanThrows: true)
    }

    /// A tick land with a join ready to flip; a closer notes its failure and holds before its
    /// submit; a tick runs. With `syncPlanThrows`, a phase that ran would fail with `syncPlan`.
    private func tickAfterNote(syncPlanThrows: Bool) async throws {
        let f = try await makeFixture(tick: true)
        await f.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        let returned = TestGate(), joinGate = TestGate(), submit = TestGate()
        defer {
            returned.open()
            joinGate.open()
            submit.open()
        }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinReturned) { await returned.arrive() }
            .on(.joinSyncRequested) { await joinGate.arrive() }
            .on(.failureSubmit) { await submit.arrive() }
            .hook)
        let s1 = SessionID("s1")
        let join = startJoin(f, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        // The join's input is consumed in a tick turn before it registers, so that tick's phase
        // can't flip it.
        try await requireArrival(returned, "the keeper join didn't return")
        try await stepTick(f)
        returned.open()
        try await requireArrival(joinGate, "the join didn't register")
        try #require(await f.adapter.hasJoinsAwaitingSyncForTesting(), "a ready, unflipped join")
        if syncPlanThrows { await f.adapter.setSyncPlanFaultForTesting { throw SyncPlanFault() } }

        let failing = Task { await f.adapter.failOutsideTurn(notedFailure) }
        defer { failing.cancel() }
        try await requireArrival(submit, "the failure never reached its submit hold")
        let framesBefore = await f.sent.frames.count
        try await stepTick(f)
        #expect(f.keeper.failure?.kind == .responseEncode, "A's failure, not the phase's: \(String(describing: f.keeper.failure))")
        #expect(await f.adapter.isJoiningInTurn(s1), "the join didn't flip")
        #expect(await f.sent.frames.count == framesBefore, "nothing of that tick went out")

        submit.open()
        try await requireCompletion("the failure submission never finished") { await failing.value }
        joinGate.open()
        await f.adapter.installHolds(nil)
        let result = try await joinCompletion(join)
        let completed = try? result.get().completedInTurn
        #expect(completed != true, "the join's waiter isn't resolved as joined")
        try await requireCompletion("the land never drained") { await f.keeper.waitUntilDrained() }
    }

    @Test("a tick handler that calls the facade ends the land before the tick's output step: no event, no phase, the ready join doesn't flip (#1089 r1, MF-1 and MF-2)")
    func handlerReentryEndsTheLandBeforeTheOutputStep() async throws {
        let reentry = TickReentry()
        let f = try await makeFixture(tick: true, tickReentry: reentry)
        // A joined member, which would get the tick's event and diff.
        let s0 = SessionID("s0"), s1 = SessionID("s1")
        try await joinOnTickLand(f, session: s0, player: PlayerID("p0"))
        // A second join, ready to flip in the next phase: its input was consumed in a tick turn
        // before it registered.
        await f.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
        let returned = TestGate(), joinGate = TestGate()
        defer {
            returned.open()
            joinGate.open()
        }
        await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinReturned) { await returned.arrive() }
            .on(.joinSyncRequested) { await joinGate.arrive() }
            .hook)
        let join = startJoin(f, session: s1, player: PlayerID("p1"))
        defer { join.cancel() }
        try await requireArrival(returned, "the keeper join didn't return")
        try await stepTick(f)
        returned.open()
        try await requireArrival(joinGate, "the join didn't register")
        try #require(await f.adapter.hasJoinsAwaitingSyncForTesting(), "a ready, unflipped join")

        // The next tick's handler calls the facade: the step refuses it and closes the gate.
        let keeper = f.keeper
        reentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: a tick handler calls the facade during its step, which refuses it
        let framesBefore = await f.sent.frames.count
        let flipsBefore = await f.adapter.inTurnJoinFlips
        let violationsBefore = await f.keeper.reentryViolationsForTesting
        let lateBefore = await f.keeper.lateReentriesAppliedForTesting
        let joinTicksBefore = await f.keeper.joinSyncTicks
        try await stepTick(f)
        #expect(f.keeper.failure?.kind == .keeperReentry, "\(String(describing: f.keeper.failure))")
        // One refusal, applied before the output step, not by the frame's backstop after it.
        #expect(await f.keeper.reentryViolationsForTesting - violationsBefore == 1)
        #expect(await f.keeper.lateReentriesAppliedForTesting == lateBefore)
        // Applied before the join-sync decision too: with a ready join waiting, a later
        // application would have counted this tick as a join-sync tick (#1090).
        #expect(await f.keeper.joinSyncTicks == joinTicksBefore, "the refused tick counted as a join-sync tick")
        // No phase ran: the ready join didn't flip, and no flip was committed.
        #expect(await f.adapter.isJoiningInTurn(s1), "the join didn't flip")
        #expect(await f.adapter.inTurnJoinFlips == flipsBefore, "no flip committed")
        try await waitForOutboundIdle(f)
        // Neither the tick's event nor a state frame went out, to the member or the joiner.
        #expect(await f.sent.frames.count == framesBefore, "nothing of that tick went out")
        #expect(await !f.sent.kinds(for: s1).contains("joinResponse"), "no JoinResponse")

        joinGate.open()
        await f.adapter.installHolds(nil)
        let result = try await joinCompletion(join)
        let completed = try? result.get().completedInTurn
        #expect(completed != true, "the join's waiter isn't resolved as joined")
        try await requireCompletion("the land never drained") { await f.keeper.waitUntilDrained() }
    }

    @Test("a joiner's first sync that fails notes its failure: the loop's next sync turn runs no phase (#704, plan test 9)")
    func failedFirstSyncNotesItsFailure() async throws {
        let f = try await makeFixture(tick: true)
        let p1 = PlayerID("p1"), s1 = SessionID("s1")
        try await joinOnTickLand(f, session: s1, player: p1)
        // Control: with nothing noted, a loop sync enters the phase.
        let controlBefore = await f.adapter.syncPhasesEnteredForTesting
        try await loopSync(f)
        #expect(await f.adapter.syncPhasesEnteredForTesting == controlBefore + 1, "control: a loop sync enters the phase")
        await f.adapter.setFirstSyncPlanFaultForTesting { throw FirstSyncFault() }
        // A phase that ran would fail with its own cause.
        await f.adapter.setSyncPlanFaultForTesting { throw SyncPlanFault() }
        let submit = TestGate()
        defer { submit.open() }
        await f.adapter.installHolds(HoldRegistry.at(.failureSubmit) { await submit.arrive() })
        let firstSync = Task { await f.adapter.syncStateForNewPlayer(playerID: p1, sessionID: s1) }
        defer { firstSync.cancel() }
        try await requireArrival(submit, "the first sync's failure never reached its submit hold")
        let phasesBefore = await f.adapter.syncPhasesEnteredForTesting
        try await loopSync(f)
        #expect(f.keeper.failure?.detail.contains("FirstSyncFault") == true,
                "the first sync's failure, not the phase's: \(String(describing: f.keeper.failure))")
        // The noted failure ends the land before the phase: a phase entered after it would leave
        // the first cause installed, so the cause alone can't tell.
        #expect(await f.adapter.syncPhasesEnteredForTesting == phasesBefore, "the loop's sync turn entered the phase")
        submit.open()
        try await requireCompletion("the first sync never returned") { await firstSync.value }
        await f.adapter.installHolds(nil)
        try await requireCompletion("the land never drained") { await f.keeper.waitUntilDrained() }
    }

    @Test("a sync plan whose user code calls the facade commits nothing: the ready join doesn't flip, no frame goes out (#1095)")
    func planTimeReentryCommitsNothing() async throws {
        let f = try await makeFixture(tick: true)
        let (s1, join, joinGate) = try await readyJoinBesideAMember(f)
        defer {
            joinGate.open()
            join.cancel()
        }

        // The next phase's plan runs user code that calls the facade (the plan's last step, as a
        // policy closure would): the refusal closes the gate while the plan is built.
        let reentry = TickReentry()
        let keeper = f.keeper
        reentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: user code a sync plan runs calls the facade, which refuses it
        await f.adapter.setSyncPlanFaultForTesting { _ = reentry.fire() }
        try await expectPhaseCommitsNothing(f, s1, join: join, joinGate: joinGate)
        await f.adapter.setSyncPlanFaultForTesting(nil)
    }

    /// #1101: the commit runs user code itself. The typed tables' writes re-insert each
    /// dictionary key and set element, so a user `Hashable` key's `hash(into:)` runs after
    /// the gate check before the commit (#1105: a real key, `JoinFlipMember`). The plan's end
    /// arms its hashing, so the first hash after that is the commit's, which calls the facade.
    @Test("user code in the commit's table writes that calls the facade commits nothing visible: the ready join doesn't flip, no frame goes out (#1101)")
    func commitTimeReentryCommitsNothing() async throws {
        let f = try await makeFixture(tick: true, memberTicks: true)
        try #require(await f.adapter.usesSyncTablesForTesting(), "the typed tables are pinned on: only their commit hashes the keys")
        defer { joinFlipMemberReentry.disarm() }
        let (s1, join, joinGate) = try await readyJoinBesideAMember(f)
        defer {
            joinGate.open()
            join.cancel()
        }
        let keeper = f.keeper
        let firedBefore = joinFlipMemberReentry.fired
        await f.adapter.setSyncPlanFaultForTesting {
            joinFlipMemberReentry.arm { keeper.assumeIsolated { _ = $0.currentState() } } // lint-allow: turns-isolated: a map key's hash(into:) in the commit's table writes calls the facade, which refuses it
        }
        try await expectPhaseCommitsNothing(f, s1, join: join, joinGate: joinGate)
        await f.adapter.setSyncPlanFaultForTesting(nil)
        #expect(joinFlipMemberReentry.fired == firedBefore + 1, "the key's hash didn't run in the commit")
    }

    @Test("a rebind to another adapter during the hold doesn't escape the noted failure (#704, plan test 8)")
    func rebindDoesNotEscapeTheNote() async throws {
        let f = try await makeFixture(tick: true)
        try await joinOnTickLand(f, session: SessionID("s1"), player: PlayerID("p1"))
        let submit = TestGate()
        defer { submit.open() }
        await f.adapter.installHolds(HoldRegistry.at(.failureSubmit) { await submit.arrive() })
        let failing = Task { await f.adapter.failOutsideTurn(notedFailure) }
        defer { failing.cancel() }
        try await requireArrival(submit, "the failure never reached its submit hold")
        let second = FlipFrames()
        let adapter2 = TransportAdapter(keeper: f.keeper, transport: second, landID: "join-flip")
        await second.setDelegate(adapter2)
        try await requireCompletion("the keeper never rebound its transport") {
            await f.keeper.setTransport(adapter2)
        }
        try await stepTick(f)
        #expect(f.keeper.failure?.kind == .responseEncode, "the note sits on the keeper: \(String(describing: f.keeper.failure))")
        #expect(await second.frames.isEmpty, "the second adapter sent nothing")
        submit.open()
        try await requireCompletion("the failure submission never finished") { await failing.value }
        await f.adapter.installHolds(nil)
        try await requireCompletion("the land never drained") { await f.keeper.waitUntilDrained() }
    }

}

/// Bound the test's wait for a tick. An in-flight `stepTickOnce` ignores cancellation, but the
/// bound throws on timeout, and the caller checks cancellation before and after each step.
private func stepTick(_ f: Fixture, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try await requireCompletion("the tick never returned", sourceLocation: sourceLocation) {
        await f.keeper.stepTickOnce()
    }
}

/// A joined member, which would get the phase's diff, and a second join held ready to flip in
/// the next phase (its join timeout off).
private func readyJoinBesideAMember(_ f: Fixture) async throws -> (SessionID, JoinTask, TestGate) {
    let s0 = SessionID("s0"), s1 = SessionID("s1")
    try await joinOnTickLand(f, session: s0, player: PlayerID("p0"))
    await f.adapter.setJoinFlipLimitsForTesting(timeout: .zero, budget: nil)
    let returned = TestGate(), joinGate = TestGate()
    await f.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
        .on(.keeperJoinReturned) { await returned.arrive() }
        .on(.joinSyncRequested) { await joinGate.arrive() }
        .hook)
    let join = startJoin(f, session: s1, player: PlayerID("p1"))
    // An early exit opens both holds and cancels the join, so nothing stays parked (#1105).
    var handedOff = false
    defer {
        returned.open()
        if !handedOff {
            joinGate.open()
            join.cancel()
        }
    }
    try await requireArrival(returned, "the keeper join didn't return")
    try await stepTick(f)
    returned.open()
    try await requireArrival(joinGate, "the join didn't register")
    try #require(await f.adapter.hasJoinsAwaitingSyncForTesting(), "a ready, unflipped join")
    handedOff = true
    return (s1, join, joinGate)
}

/// Steps the tick whose sync phase the armed user code refuses, then checks that the phase
/// committed nothing visible and the join ends `.landClosed`.
private func expectPhaseCommitsNothing(
    _ f: Fixture,
    _ s1: SessionID,
    join: JoinTask,
    joinGate: TestGate
) async throws {
    let framesBefore = await f.sent.frames.count
    let flipsBefore = await f.adapter.inTurnJoinFlips
    let commitsBefore = await f.adapter.syncPhaseCommitsForTesting
    let appliedBefore = await f.keeper.reentriesAppliedInCallForTesting
    try await stepTick(f)
    #expect(f.keeper.failure?.kind == .keeperReentry, "\(String(describing: f.keeper.failure))")
    #expect(await f.keeper.reentriesAppliedInCallForTesting == appliedBefore + 1, "the phase's call out applied the refusal")
    // What tells a commit that went on apart (the mutant): the commit count, the join still
    // joining, no flip committed, and the waiter not resolved as joined.
    #expect(await f.adapter.syncPhaseCommitsForTesting == commitsBefore, "the plan was committed")
    #expect(await f.adapter.isJoiningInTurn(s1), "the join didn't flip")
    #expect(await f.adapter.inTurnJoinFlips == flipsBefore, "no flip committed")
    // Gate invariants: `enqueueFrames` checks the gate on its own, so these hold whether or not
    // the commit stopped; they guard the send path, not the commit.
    try await waitForOutboundIdle(f)
    #expect(await f.sent.frames.count == framesBefore, "no frame of that phase went out")
    #expect(await !f.sent.kinds(for: s1).contains("joinResponse"), "no JoinResponse")

    joinGate.open()
    await f.adapter.installHolds(nil)
    // The join timeout is off, so a stranded waiter would hang: bounded, and it ends closed.
    let result = try await joinCompletion(join)
    #expect(throws: JoinFlipError.landClosed) { try result.get() }
    try await requireCompletion("the land never drained") { await f.keeper.waitUntilDrained() }
}
