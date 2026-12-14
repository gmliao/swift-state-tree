// Tests/SwiftStateTreeTests/RejoinHoldsPlaceTests.swift
//
// #852: a duplicate login kicks its player's old session across an await, and the player's
// entry is gone while the kick runs. The returning player keeps its place: a newcomer that joins
// during the kick is refused with `roomIsFull`, and the land never holds more than `maxPlayers`.
// The kick is held at its OnLeave resolver, never by timing: by the harness's OnLeave hold
// (`KeeperTestHarness.hold(.onLeave)`, #1319 M1), or, in the rows that stay on the keeper's own
// API, by a resolver that waits on a `TestGate`.

import Foundation
import Logging
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
import SwiftStateTurnsTesting
@testable import SwiftStateTree

@StateNodeBuilder
struct RejoinState: StateNodeProtocol {
    /// "join:<player>:<client>" in the order the OnJoin handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct RejoinResolverOutput: ResolverOutput {
    let value: Int
}

/// What an OnLeave resolver of one land does: waits on `gate` when `holdsKick` (the raw rows'
/// hold; a harness row holds with the harness instead), and then fails when `failsAfterGate`.
/// Keyed by the land's ID, so each test has its own.
private final class RejoinBox: @unchecked Sendable {
    let gate = TestGate()
    private let lock = NSLock()
    private var holds = true
    private var fails = false

    var holdsKick: Bool { get { lock.withLock { holds } } set { lock.withLock { holds = newValue } } }
    var failsAfterGate: Bool { get { lock.withLock { fails } } set { lock.withLock { fails = newValue } } }
}

private enum RejoinBoxes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var boxes: [String: RejoinBox] = [:]

    static func box(for landID: String) -> RejoinBox {
        lock.withLock {
            if let box = boxes[landID] { return box }
            let box = RejoinBox()
            boxes[landID] = box
            return box
        }
    }
}

private struct RejoinResolverFailure: Error {}

struct RejoinLeaveResolver: ContextResolver {
    typealias Output = RejoinResolverOutput

    static func resolve(ctx: ResolverContext) async throws -> RejoinResolverOutput {
        let box = RejoinBoxes.box(for: ctx.landID)
        if box.holdsKick { await box.gate.arrive() }
        if box.failsAfterGate { throw RejoinResolverFailure() }
        return RejoinResolverOutput(value: 0)
    }
}

/// A tick land with `maxPlayers = 2`. OnJoin has no resolvers, so a join returns once it is
/// inserted, without waiting for a tick; a join behind a leave waits for the tick that applies
/// that leave (#1097 step 6).
private func makeRejoinDefinition(withLeaveResolver: Bool = true) -> LandDefinition<RejoinState> {
    Land("rejoin-hold-test", using: RejoinState.self) {
        AccessControl { MaxPlayers(2) }
        Rules {
            OnJoin { state, ctx in
                state.log.append("join:\(ctx.playerID.rawValue):\(ctx.clientID.rawValue)")
            }
            if withLeaveResolver {
                OnLeave(resolvers: RejoinLeaveResolver.self) { _, _, _ in }
            } else {
                OnLeave { _, _ in }
            }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { _, _ in }
        }
    }
}

private enum Outcome: Equatable {
    case admitted
    case roomIsFull
}

private func join(_ keeper: LandKeeper<RejoinState>, _ player: String, client: String) async throws -> Outcome {
    do {
        let decision = try await keeper.join( // keeper-entry: allow the raw rows' join (listed on #1319 M1a)
            session: PlayerSession(playerID: player, isVerified: true),
            clientID: ClientID(client),
            sessionID: SessionID(client),
            services: LandServices()
        )
        guard case .allow = decision else { return .roomIsFull }
        return .admitted
    } catch JoinError.roomIsFull {
        return .roomIsFull
    }
}

/// A keeper holding p1 and p2, a tick stepped, and the box of its land: the raw rows' fixture.
private func makeFullKeeper(withLeaveResolver: Bool = true) async throws -> (LandKeeper<RejoinState>, RejoinBox) {
    let landID = "rejoin-hold:\(UUID().uuidString)"
    let keeper = LandKeeper<RejoinState>( // keeper-entry: allow the fixture of the rows that pin the keeper's own API (listed on #1319 M1a)
        definition: makeRejoinDefinition(withLeaveResolver: withLeaveResolver),
        initialState: RejoinState(),
        autoStartLoops: false,
        landID: landID
    )
    #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p1", client: "p1-a") } == .admitted)
    #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p2", client: "p2-a") } == .admitted)
    await keeper.stepTickOnce() // keeper-entry: allow the raw rows' fixture steps the keeper itself
    return (keeper, RejoinBoxes.box(for: landID))
}

/// A harness land holding p1 and p2, a tick stepped, and the box of its land. Its box doesn't
/// hold: a row holds the kick with `land.hold(.onLeave)`.
private func makeFullLand(withLeaveResolver: Bool = true, logger: Logger? = nil) async throws -> (KeeperTestHarness<RejoinState>, RejoinBox) {
    let landID = "rejoin-hold:\(UUID().uuidString)"
    let box = RejoinBoxes.box(for: landID)
    box.holdsKick = false
    let land = try await KeeperTestHarness(
        makeRejoinDefinition(withLeaveResolver: withLeaveResolver), initialState: RejoinState(),
        landID: landID, logger: logger, hangBound: testHangBound)
    #expect(try await outcome(land, land.begin(join: "p1", client: "p1-a", verified: true)) == .admitted)
    #expect(try await outcome(land, land.begin(join: "p2", client: "p2-a", verified: true)) == .admitted)
    try await land.advance(ticks: 1)
    return (land, box)
}

/// A harness join's outcome: its reply, with `roomIsFull` as an outcome.
private func outcome(_ land: KeeperTestHarness<RejoinState>, _ call: HarnessCall<JoinDecision>) async throws -> Outcome {
    do {
        guard case .allow = try await land.reply(of: call) else { return .roomIsFull }
        return .admitted
    } catch JoinError.roomIsFull {
        return .roomIsFull
    }
}

/// A harness join begun and answered.
private func join(_ land: KeeperTestHarness<RejoinState>, _ player: String, client: String) async throws -> Outcome {
    try await outcome(land, land.begin(join: player, client: client, verified: true))
}

/// A join made while a kick's OnLeave resolver is parked on the box's gate. A tick land
/// answers it at a tick (#954 5c), a refusal too, which the keeper's stepper steps when the join
/// waits for it; the parked resolver doesn't stop it (the stepper waits for no settle).
private func joinWhileKickHeld(_ keeper: LandKeeper<RejoinState>, _ player: String, client: String) async throws -> Outcome {
    try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, player, client: client) }
}

/// The log line of `player`'s leave whose OnLeave resolvers failed (#1326): the leave applies
/// with the failure, and OnLeave runs with `ctx.resolverFailure`.
private func onLeaveRanWithFailure(_ logs: ResolverReplayLogRecords, _ player: String) -> Bool {
    logs.all.contains { $0.message == "OnLeave resolvers failed: the leave applies with the failure" && $0.metadata["playerID"] == .string(player) }
}

@Suite("A duplicate login holds its player's place across the kick (#852)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RejoinHoldsPlaceTests {
    @Test("a newcomer during the kick is refused, the returning player keeps its place, and the land never holds more than maxPlayers")
    func newcomerDuringKickIsRefused() async throws {
        let (land, _) = try await makeFullLand()
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "p1-b", verified: true)
        #expect(await land.settle() == .settled, "the kick isn't held in OnLeave's resolver")
        // The old entry is gone and the rejoin hasn't inserted yet.
        #expect(await land.keeper.playerCount() == 1)
        let newcomer = try await join(land, "p3", client: "p3-a")
        await land.release(.onLeave)
        // The rejoin waits for the kick's leave to apply (#1097 step 6): the reply steps it.
        let returning = try await outcome(land, rejoin)
        try await land.advance(ticks: 1)
        let finalCount = await land.keeper.playerCount()
        #expect(finalCount <= 2, "the land holds more than maxPlayers: players.count == \(finalCount)")
        #expect(newcomer == .roomIsFull, "the place wasn't free: its owner was moving it to a new connection")
        #expect(returning == .admitted)
        #expect(finalCount == 2)
        #expect(try await land.state.log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
        try await land.finish()
    }

    /// The kick is a segment boundary: the insert runs after the kick returns, never during it.
    /// `join(playerID:)` forwards to `join(session:)` (#903), so it takes the same path.
    @Test("a join(playerID:) inserts only after its kick of the old session returns")
    func legacyJoinInsertsAfterItsKick() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        let rejoin = Task {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("p1-b"), sessionID: SessionID("p1-b")) // keeper-entry: allow the row's point is the keeper's join(playerID:) forward (#903)
        }
        #expect(await box.gate.waitForArrivals(1), "the kick is held in OnLeave's resolver")
        // The old entry is gone, and the join hasn't inserted yet.
        #expect(await keeper.playerCount() == 1)
        box.gate.open()
        // Not during the kick, and not before the kick's leave applied (#1097 step 6).
        try await joinSteppingTicks(keeper) { try await rejoin.value }
        #expect(await keeper.playerCount() == 2)
        await keeper.stepTickOnce() // keeper-entry: allow the join(playerID:) row steps the keeper itself
        #expect(await keeper.currentState().log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
    }

    @Test("control: without an OnLeave resolver the kick's leave still applies first; the newcomer is refused and the count stays 2")
    func noResolverNoSuspension() async throws {
        let (land, _) = try await makeFullLand(withLeaveResolver: false)
        // The kick's leave has no resolver to wait for, but its input still has to apply before
        // the rejoin goes on (#1097 step 6): one tick, which the reply steps.
        #expect(try await join(land, "p1", client: "p1-b") == .admitted)
        #expect(try await join(land, "p3", client: "p3-a") == .roomIsFull)
        #expect(await land.keeper.playerCount() == 2)
        try await land.finish()
    }

    /// On the join flow (#954 5c) the kick is the intake's, and a leave whose OnLeave resolvers
    /// fail still applies (OnLeave runs with the failure, #1326): nothing undoes the join's decision, so the
    /// rejoin is admitted and keeps p1's place (Review on F1).
    @Test("control: a rejoin whose kick's OnLeave resolver fails is admitted and keeps the place (#1326)")
    func failedKickReleasesTheHold() async throws {
        let logs = ResolverReplayLogRecords()
        let (land, box) = try await makeFullLand(logger: Logger(label: "rejoin-hold") { _ in ResolverReplayLogHandler(records: logs) })
        box.failsAfterGate = true
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "p1-b", verified: true)
        #expect(await land.settle() == .settled, "the kick isn't held in OnLeave's resolver")
        // Held while the kick runs.
        #expect(try await join(land, "p3", client: "p3-a") == .roomIsFull)
        await land.release(.onLeave)
        let failed: Bool
        do { _ = try await land.reply(of: rejoin); failed = false } catch { failed = true }
        #expect(!failed, "the rejoin failed: on the join flow the kick's leave applied, and the rejoin is admitted")
        #expect(onLeaveRanWithFailure(logs, "p1"), "the kick's leave didn't apply with the failure: \(logs.all.map(\.message))")
        #expect(await land.keeper.playerCount() == 2)
        #expect(try await join(land, "p3", client: "p3-b") == .roomIsFull, "p1's place was given away")
        #expect(await land.keeper.playerCount() == 2)
        try await land.finish()
    }

    /// #1348: the deadline fires at a point the row chooses. Under a 1 ms deadline its timer
    /// parks at `ResolverDeadline.deadlinePassedForTesting`, after the deadline and before it reads
    /// which resolvers still run, so only the row's open fires it: after the takeover's join
    /// parked behind its kick, while the kick's OnLeave resolver is still held. The leave applies
    /// with the timeout (#1326) and the rejoin is admitted before the resolver is released.
    @Test("the resolver deadline fires after the takeover's join parked, before the resolver is released (#1348)")
    func deadlineFiresInsideTheKickHold() async throws {
        let (keeper, box) = try await makeFullKeeper()
        let deadline = TestGate()
        let metrics = ResolverDeadlineMetrics()
        defer { box.gate.open(); deadline.open() }
        let rejoin = Task {
            try await ResolverDeadline.$overrideForTesting.withValue(.milliseconds(1)) {
                try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
                    try await ResolverDeadline.$deadlinePassedForTesting.withValue({ await deadline.arrive() }) {
                        try await joinWhileKickHeld(keeper, "p1", client: "p1-b")
                    }
                }
            }
        }
        #expect(await box.gate.waitForArrivals(1), "the kick is held in OnLeave's resolver")
        // A timer that never reaches the gate: fail at the bound, not hang.
        guard await deadline.waitForArrivals(1) else {
            Issue.record("the kick's deadline never reached its gate")
            rejoin.cancel()
            return
        }
        // Parked: the old entry is gone, the rejoin hasn't inserted, and no deadline has fired.
        #expect(await keeper.playerCount() == 1)
        #expect(metrics.snapshot.timeouts == 0)
        deadline.open()
        #expect(try await rejoin.value == .admitted, "the rejoin wasn't admitted after the kick's leave timed out")
        #expect(metrics.snapshot.timeouts == 1)
        #expect(metrics.snapshot.onLeaveResolverFailures == 1, "the kick's leave didn't apply with the timeout")
        #expect(await keeper.playerCount() == 2)
        await keeper.stepTickOnce() // keeper-entry: allow the raw rows step the keeper themselves
        #expect(await keeper.currentState().log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
    }

    /// The core's version of `secondLoginKeepsItsHold` (K2-3): the second login waits behind the
    /// first one's kick (the core's leave-end barrier, not a `.join` hold, which the core takes
    /// before the checks), and the first login's join fails when the kick returns.
    @Test("a later duplicate login keeps its place after the earlier login's kick fails: on the join flow both logins are admitted in turn (core)")
    func secondLoginKeepsItsPlaceAfterTheFirstFails() async throws {
        let logs = ResolverReplayLogRecords()
        let (land, box) = try await makeFullLand(logger: Logger(label: "rejoin-hold") { _ in ResolverReplayLogHandler(records: logs) })
        box.failsAfterGate = true
        land.hold(.onLeave)
        let first = land.begin(join: "p1", client: "p1-b", verified: true)
        #expect(await land.settle() == .settled, "the first login's kick isn't held in OnLeave's resolver")
        let second = land.begin(join: "p1", client: "p1-c", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1, "the second login isn't waiting for the kick's leave")
        #expect(try await join(land, "p3", client: "p3-a") == .roomIsFull, "p1's place was given away during the kick")
        // On the join flow the kick's leave applies though its OnLeave resolvers fail (#1326),
        // so the kick's failure doesn't fail the first login; the second arrived after it, so
        // the first is fenced out when its kick returns (#940, as in `newerLoginWaitsForTheKick`)
        // and the second is admitted. p1 keeps one place throughout.
        await land.release(.onLeave)
        do {
            let decision = try await land.reply(of: first)
            Issue.record("the first login: \(decision), not superseded")
        } catch JoinError.superseded {
            // expected
        }
        #expect(try await outcome(land, second) == .admitted)
        #expect(onLeaveRanWithFailure(logs, "p1"), "the first kick's leave didn't apply with the failure: \(logs.all.map(\.message))")
        #expect(await land.keeper.playerCount() == 2)
        #expect(try await join(land, "p3", client: "p3-b") == .roomIsFull)
        try await land.finish()
    }

    @Test("a newer login during the older one's kick waits for that leave (#943): the older one is fenced out, the newer one joins, and p1's place is never given away")
    func newerLoginWaitsForTheKick() async throws {
        let (land, _) = try await makeFullLand()
        land.hold(.onLeave)
        // Login A kicks the old session and parks in OnLeave's resolver.
        let older = land.begin(join: "p1", client: "p1-b", verified: true)
        #expect(await land.settle() == .settled, "the kick isn't held in OnLeave's resolver")
        // Login B finds the kick's leave in flight and waits for it: it neither inserts nor
        // kicks (before #943 it inserted into the empty slot).
        let newer = land.begin(join: "p1", client: "p1-c", verified: true)
        #expect(await land.settle() == .settled)
        #expect(await land.keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 1, "the newer login isn't waiting for the kick's leave")
        #expect(await land.keeper.playerCount() == 1)
        // Both logins hold p1's place: p2 plus that place fill the land.
        #expect(try await join(land, "p3", client: "p3-a") == .roomIsFull, "p1's place was given away during the kick")
        await land.release(.onLeave)
        // A is answered when its kick returns; B after the kick's leave applied (#1097 step 6).
        // B arrived after A, so A is fenced out when its kick returns, and B joins (#940).
        do {
            let decision = try await land.reply(of: older)
            Issue.record("the older login was \(decision), not superseded")
        } catch JoinError.superseded {
            // expected
        }
        #expect(try await outcome(land, newer) == .admitted)
        #expect(await land.keeper.playerCount() == 2)
        // B leaves: both p1 logins have ended, and no reservation is left behind.
        try await land.leave("p1", client: "p1-c")
        #expect(await land.keeper.playerCount() == 1)
        #expect(try await join(land, "p3", client: "p3-b") == .admitted, "a p1 login's reservation still holds p1's place")
        #expect(await land.keeper.playerCount() == 2)
        try await land.finish()
    }

    @Test("W7: a rejoin during its player's own OnLeave waits and holds the place: a newcomer meanwhile gets roomIsFull, and the count never passes maxPlayers (#943)")
    func rejoinDuringOwnLeaveHoldsThePlace() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        // p1 leaves and parks in OnLeave's resolver: its entry is gone.
        let leaving = Task { try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("p1-a"), sessionID: SessionID("p1-a")) } // keeper-entry: allow W7 leaves under the OnLeave hold, which the harness's leave refuses
        #expect(await box.gate.waitForArrivals(1))
        #expect(await keeper.playerCount() == 1)
        // p1 rejoins: it waits for its leave, holding a place.
        let rejoin = Task { try await join(keeper, "p1", client: "p1-b") }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }) else {
            Issue.record("the rejoin never waited for p1's leave")
            return
        }
        // The count reads the path's own waiters: the core's barrier on the default path
        // (Review r2 on #1074), where the `== 0` checks elsewhere would otherwise prove nothing.
        guard case let .finished(.success(parked)) = await raceDeadline(TestBounds.hang, { await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) }) else {
            Issue.record("the leave-end count never answered"); return
        }
        #expect(parked == 1, "the parked rejoin isn't counted")
        #expect(try await joinWhileKickHeld(keeper, "p3", client: "p3-a") == .roomIsFull, "the waiting rejoin's place was given to a newcomer")
        box.gate.open()
        try await leaving.value
        // The rejoin goes on once the leave applied (#1097 step 6).
        _ = try await joinSteppingTicks(keeper) { try await rejoin.value }
        #expect(try await rejoin.value == .admitted)
        #expect(await keeper.playerCount() == 2)
        await keeper.stepTickOnce() // keeper-entry: allow W7 steps the keeper itself
        #expect(await keeper.currentState().log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
    }

    /// Before #1097 step 6 a leave without resolvers opened no window (#943's window ended at
    /// the append). The window now runs to the leave input's apply, with or without resolvers.
    @Test("W8: a leave without OnLeave resolvers is in flight until its input applies: a rejoin right after it waits for that tick (#943, #1097 step 6)")
    func leaveWithoutResolversIsInFlightUntilItApplies() async throws {
        let (keeper, _) = try await makeFullKeeper(withLeaveResolver: false)
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("p1-a"), sessionID: SessionID("p1-a")) // keeper-entry: allow W8 pins leavesInFlight right after the keeper's own leave
        #expect(await keeper.leavesInFlightForTesting().keys.map(\.rawValue) == ["p1"])
        // The leave's tick, then the rejoin's own (#954 5c).
        let ticks = 2
        let (outcome, stepped) = try await ticksStepped(on: keeper) {
            try await joinSteppingTicks(keeper) { try await join(keeper, "p1", client: "p1-b") }
        }
        #expect(stepped == ticks, "the rejoin was answered without the leave's tick, or needed more than \(ticks)")
        #expect(outcome == .admitted)
        #expect(await keeper.leavesInFlightForTesting().isEmpty)
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        #expect(await keeper.playerCount() == 2)
    }

    @Test("a rejoin that succeeded leaves no reservation behind: after the player leaves, its place is free")
    func successfulRejoinReleasesItsReservation() async throws {
        let (land, _) = try await makeFullLand()
        land.hold(.onLeave)
        let rejoin = land.begin(join: "p1", client: "p1-b", verified: true)
        #expect(await land.settle() == .settled, "the kick isn't held in OnLeave's resolver")
        await land.release(.onLeave)
        #expect(try await outcome(land, rejoin) == .admitted)
        // p1 leaves (its OnLeave isn't held): nobody holds its place any more.
        try await land.leave("p1", client: "p1-b")
        #expect(await land.keeper.playerCount() == 1)
        #expect(try await join(land, "p3", client: "p3-a") == .admitted)
        #expect(await land.keeper.playerCount() == 2)
        try await land.finish()
    }

    @Test("teardown during a kick: a late newcomer is told the land is shutting down, not that it is full")
    func lateNewcomerDuringTeardownGetsShuttingDown() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        let rejoin = Task { _ = try? await join(keeper, "p1", client: "p1-b") }
        #expect(await box.gate.waitForArrivals(1))
        let shutdown = Task { await keeper.forceShutdown() }
        await keeper.waitUntilDrainStartedForTesting()
        do {
            _ = try await join(keeper, "p3", client: "p3-a")
            Issue.record("the join of a draining land was admitted")
        } catch JoinError.landShuttingDown {
            // expected
        } catch {
            Issue.record("expected landShuttingDown, got \(error)")
        }
        box.gate.open()
        await shutdown.value
        await rejoin.value
    }
}
