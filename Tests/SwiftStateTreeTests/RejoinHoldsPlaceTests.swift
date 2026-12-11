// Tests/SwiftStateTreeTests/RejoinHoldsPlaceTests.swift
//
// #852: a duplicate login kicks its player's old session across an await, and the player's
// entry is gone while the kick runs. The returning player keeps its place: a newcomer that joins
// during the kick is refused with `roomIsFull`, and the land never holds more than `maxPlayers`.
// The kick is held by an OnLeave resolver that waits on a `TestGate`, never by timing.

import Foundation
import Logging
import Testing
import SwiftStateTreeTestSupport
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

/// What an OnLeave resolver of one land does: waits on `gate` when `holdsKick`, and fails once
/// it is released when `failsAfterGate`. Keyed by the land's ID, so each test has its own.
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
        if box.holdsKick {
            await box.gate.arrive()
            if box.failsAfterGate { throw RejoinResolverFailure() }
        }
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
        let decision = try await keeper.join(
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

/// A keeper holding p1 and p2, a tick stepped, and the box of its land.
private func makeFullKeeper(withLeaveResolver: Bool = true, logger: Logger? = nil) async throws -> (LandKeeper<RejoinState>, RejoinBox) {
    let landID = "rejoin-hold:\(UUID().uuidString)"
    let keeper = LandKeeper<RejoinState>(
        definition: makeRejoinDefinition(withLeaveResolver: withLeaveResolver),
        initialState: RejoinState(),
        autoStartLoops: false,
        landID: landID,
        logger: logger
    )
    #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p1", client: "p1-a") } == .admitted)
    #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p2", client: "p2-a") } == .admitted)
    await keeper.stepTickOnce()
    return (keeper, RejoinBoxes.box(for: landID))
}

/// A join made while a kick's OnLeave resolver is parked on the box's gate. A tick land
/// answers it at a tick (#954 5c), a refusal too, which the stepper steps at a settled point; the
/// parked resolver is noted as held so the land can settle, and the note is undone before the
/// gate opens, on the failure path too.
private func joinWhileKickHeld(_ keeper: LandKeeper<RejoinState>, _ player: String, client: String) async throws -> Outcome {
    #expect(await keeper.testPort.noteHeldRuns(1))
    let outcome: Outcome
    do {
        outcome = try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, player, client: client) }
    } catch {
        await keeper.testPort.noteHeldRuns(-1)
        throw error
    }
    #expect(await keeper.testPort.noteHeldRuns(-1))
    return outcome
}

/// Steps a keeper's ticks at settled points until `done` holds, at most `maxTicks`. For joins
/// whose answers a `JoinTickStepper` can't count from a baseline (one already counted).
private func stepTicks(_ keeper: LandKeeper<RejoinState>, maxTicks: Int = 8, until done: @Sendable () -> Bool) async -> Bool {
    for _ in 0...maxTicks {
        guard await keeper.testPort.settle(joinsBegun: 0, within: testHangBound) == .settled else { return false }
        if done() { return true }
        await keeper.stepTickOnce()
    }
    return done()
}

/// How many of a test's tasks ended.
private final class EndedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func note() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// The OnLeave-dropped log line of `player` (#1326): a kick whose OnLeave resolvers fail still
/// applies its leave.
private func onLeaveDropped(_ logs: ResolverReplayLogRecords, _ player: String) -> Bool {
    logs.all.contains { $0.message == "OnLeave dropped: its resolvers failed" && $0.metadata["playerID"] == .string(player) }
}

@Suite("A duplicate login holds its player's place across the kick (#852)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct RejoinHoldsPlaceTests {
    @Test("a newcomer during the kick is refused, the returning player keeps its place, and the land never holds more than maxPlayers")
    func newcomerDuringKickIsRefused() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        let rejoin = Task { try await join(keeper, "p1", client: "p1-b") }
        #expect(await box.gate.waitForArrivals(1), "the kick is held in OnLeave's resolver")
        // The old entry is gone and the rejoin hasn't inserted yet.
        #expect(await keeper.playerCount() == 1)
        let newcomer = try await joinWhileKickHeld(keeper, "p3", client: "p3-a")
        // The rejoin waits for the kick's leave to apply (#1097 step 6): a tick, stepped here.
        let stepper = await JoinTickStepper(keeper)
        box.gate.open()
        try await stepper.step()
        let returning = try await rejoin.value
        await keeper.stepTickOnce()
        let finalCount = await keeper.playerCount()
        #expect(finalCount <= 2, "the land holds more than maxPlayers: players.count == \(finalCount)")
        #expect(newcomer == .roomIsFull, "the place wasn't free: its owner was moving it to a new connection")
        #expect(returning == .admitted)
        #expect(finalCount == 2)
        #expect(await keeper.currentState().log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
    }

    /// The kick is a segment boundary: the insert runs after the kick returns, never during it.
    /// `join(playerID:)` forwards to `join(session:)` (#903), so it takes the same path.
    @Test("a join(playerID:) inserts only after its kick of the old session returns")
    func legacyJoinInsertsAfterItsKick() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        let rejoin = Task {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("p1-b"), sessionID: SessionID("p1-b"))
        }
        #expect(await box.gate.waitForArrivals(1), "the kick is held in OnLeave's resolver")
        // The old entry is gone, and the join hasn't inserted yet.
        #expect(await keeper.playerCount() == 1)
        let stepper = await JoinTickStepper(keeper)
        box.gate.open()
        // Not during the kick, and not before the kick's leave applied (#1097 step 6).
        try await stepper.step()
        try await rejoin.value
        #expect(await keeper.playerCount() == 2)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
    }

    @Test("control: without an OnLeave resolver the kick's leave still applies first; the newcomer is refused and the count stays 2")
    func noResolverNoSuspension() async throws {
        let (keeper, _) = try await makeFullKeeper(withLeaveResolver: false)
        // The kick's leave has no resolver to wait for, but its input still has to apply before
        // the rejoin goes on (#1097 step 6): one tick.
        #expect(try await joinSteppingTicks(keeper) { try await join(keeper, "p1", client: "p1-b") } == .admitted)
        #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-a") } == .roomIsFull)
        #expect(await keeper.playerCount() == 2)
    }

    /// On the join flow (#954 5c) the kick is the intake's, and a leave whose OnLeave resolvers
    /// fail still applies (OnLeave dropped, #1326): nothing undoes the join's decision, so the
    /// rejoin is admitted and keeps p1's place (Review on F1). The drive path failed the rejoin
    /// and freed the place, until it is deleted.
    @Test("control: a rejoin whose kick's OnLeave resolver fails: on the join flow it is admitted and keeps the place; on drive it fails and a later newcomer is admitted")
    func failedKickReleasesTheHold() async throws {
        let logs = ResolverReplayLogRecords()
        let (keeper, box) = try await makeFullKeeper(logger: Logger(label: "rejoin-hold") { _ in ResolverReplayLogHandler(records: logs) })
        defer { box.gate.open() }
        box.failsAfterGate = true
        let rejoin = Task { () -> Bool in
            do { _ = try await join(keeper, "p1", client: "p1-b"); return false } catch { return true }
        }
        #expect(await box.gate.waitForArrivals(1))
        // Held while the kick runs.
        #expect(try await joinWhileKickHeld(keeper, "p3", client: "p3-a") == .roomIsFull)
        if keeper.testPort.joinWaitsForTick {
            let stepper = await JoinTickStepper(keeper)
            box.gate.open()
            try await stepper.step()
            guard case let .finished(.success(failed)) = await raceDeadline(TestBounds.hang, { await rejoin.value }) else {
                Issue.record("the rejoin was never answered"); return
            }
            #expect(!failed, "the rejoin failed: on the join flow the kick's leave applied, and the rejoin is admitted")
            #expect(onLeaveDropped(logs, "p1"), "the kick's OnLeave wasn't dropped: \(logs.all.map(\.message))")
            #expect(await keeper.playerCount() == 2)
            #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-b") } == .roomIsFull, "p1's place was given away")
            #expect(await keeper.playerCount() == 2)
            return
        }
        box.gate.open()
        #expect(await rejoin.value, "the kick's failure reaches the rejoin")
        // The rejoin ended without inserting: p1's place is free again, and nobody holds it.
        #expect(await keeper.playerCount() == 1)
        #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-a") } == .admitted)
        #expect(await keeper.playerCount() == 2)
    }

    /// The core's version of `secondLoginKeepsItsHold` (K2-3): the second login waits behind the
    /// first one's kick (the core's leave-end barrier, not a `.join` hold, which the core takes
    /// before the checks), and the first login's join fails when the kick returns.
    @Test("a later duplicate login keeps its place after the earlier login's kick fails: on the join flow both logins are admitted in turn (core)")
    func secondLoginKeepsItsPlaceAfterTheFirstFails() async throws {
        let logs = ResolverReplayLogRecords()
        let (keeper, box) = try await makeFullKeeper(logger: Logger(label: "rejoin-hold") { _ in ResolverReplayLogHandler(records: logs) })
        defer { box.gate.open() }
        box.failsAfterGate = true
        // The first login's error, or nil when it was admitted.
        let first = Task { () -> (any Error)? in
            do { _ = try await join(keeper, "p1", client: "p1-b"); return nil } catch { return error }
        }
        #expect(await box.gate.waitForArrivals(1))
        let second = Task { try await join(keeper, "p1", client: "p1-c") }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }) else {
            Issue.record("the second login never waited for the kick's leave")
            return
        }
        #expect(try await joinWhileKickHeld(keeper, "p3", client: "p3-a") == .roomIsFull, "p1's place was given away during the kick")
        if keeper.testPort.joinWaitsForTick {
            // On the join flow the kick's leave applies though its OnLeave resolvers fail (#1326),
            // so the kick's failure doesn't fail the first login; the second arrived after it, so
            // the first is fenced out when its kick returns (#940, as in `newerLoginWaitsForTheKick`)
            // and the second is admitted. p1 keeps one place throughout.
            let ended = EndedCount()
            let firstDone = Task { () -> (superseded: Bool, seen: String) in
                defer { ended.note() }
                let error = await first.value
                if case .superseded? = error as? JoinError { return (true, "superseded") }
                return (false, error.map { "\($0)" } ?? "admitted")
            }
            let secondDone = Task { () throws -> Outcome in
                defer { ended.note() }
                return try await second.value
            }
            box.gate.open()
            #expect(await stepTicks(keeper) { ended.value == 2 }, "both logins weren't answered within the ticks")
            let firstOutcome = await firstDone.value
            #expect(firstOutcome.superseded, "the first login: \(firstOutcome.seen), not superseded")
            #expect(try await secondDone.value == .admitted)
            #expect(onLeaveDropped(logs, "p1"), "the first kick's OnLeave wasn't dropped: \(logs.all.map(\.message))")
            #expect(await keeper.playerCount() == 2)
            #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-b") } == .roomIsFull)
            return
        }
        let stepper = await JoinTickStepper(keeper)
        box.gate.open()
        // The first fails when the kick returns; the second goes on once the kick's leave applied
        // and commits at a tick (#1097 step 6, #954 5c).
        try await stepper.step(untilAnswered: 2)
        #expect(await first.value != nil, "the first login's join failed")
        #expect(try await second.value == .admitted)
        #expect(await keeper.playerCount() == 2)
        #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-b") } == .roomIsFull)
    }

    @Test("a newer login during the older one's kick waits for that leave (#943): the older one is fenced out, the newer one joins, and p1's place is never given away")
    func newerLoginWaitsForTheKick() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        // Login A kicks the old session and parks in OnLeave's resolver (arrival 1).
        let older = Task { try await join(keeper, "p1", client: "p1-b") }
        #expect(await box.gate.waitForArrivals(1))
        // Login B finds the kick's leave in flight and waits for it: it neither inserts nor
        // kicks (before #943 it inserted into the empty slot).
        let newer = Task { try await join(keeper, "p1", client: "p1-c") }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }) else {
            Issue.record("the newer login never waited for the kick's leave")
            return
        }
        #expect(await keeper.playerCount() == 1)
        // Both logins hold p1's place: p2 plus that place fill the land.
        #expect(try await joinWhileKickHeld(keeper, "p3", client: "p3-a") == .roomIsFull, "p1's place was given away during the kick")
        let stepper = await JoinTickStepper(keeper)
        box.gate.open()
        // A is answered when its kick returns; B after the kick's leave applied (#1097 step 6).
        // On the join flow (#954 5c) one of the two joins already counts as finished before the
        // gate opens (arrived 5, finished 4 here), so the stepper's baseline holds it: one join is
        // left to answer. The outcomes below still pin both.
        try await stepper.step(untilAnswered: keeper.testPort.joinWaitsForTick ? 1 : 2)
        // B arrived after A, so A is fenced out when its kick returns, and B joins (#940).
        do {
            let outcome = try await older.value
            Issue.record("the older login was \(outcome), not superseded")
        } catch JoinError.superseded {
            // expected
        }
        #expect(try await newer.value == .admitted)
        #expect(await keeper.playerCount() == 2)
        // B leaves: both p1 logins have ended, and no reservation is left behind.
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("p1-c"), sessionID: SessionID("p1-c"))
        #expect(await keeper.playerCount() == 1)
        #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-b") } == .admitted, "a p1 login's reservation still holds p1's place")
        #expect(await keeper.playerCount() == 2)
    }

    @Test("W7: a rejoin during its player's own OnLeave waits and holds the place: a newcomer meanwhile gets roomIsFull, and the count never passes maxPlayers (#943)")
    func rejoinDuringOwnLeaveHoldsThePlace() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        // p1 leaves and parks in OnLeave's resolver: its entry is gone.
        let leaving = Task { try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("p1-a"), sessionID: SessionID("p1-a")) }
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
        let stepper = await JoinTickStepper(keeper)
        box.gate.open()
        try await leaving.value
        // The rejoin goes on once the leave applied (#1097 step 6).
        try await stepper.step()
        #expect(try await rejoin.value == .admitted)
        #expect(await keeper.playerCount() == 2)
        await keeper.stepTickOnce()
        #expect(await keeper.currentState().log == ["join:p1:p1-a", "join:p2:p2-a", "join:p1:p1-b"])
    }

    /// Before #1097 step 6 a leave without resolvers opened no window (#943's window ended at
    /// the append). The window now runs to the leave input's apply, with or without resolvers.
    @Test("W8: a leave without OnLeave resolvers is in flight until its input applies: a rejoin right after it waits for that tick (#943, #1097 step 6)")
    func leaveWithoutResolversIsInFlightUntilItApplies() async throws {
        let (keeper, _) = try await makeFullKeeper(withLeaveResolver: false)
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("p1-a"), sessionID: SessionID("p1-a"))
        #expect(await keeper.leavesInFlightForTesting().keys.map(\.rawValue) == ["p1"])
        let stepper = await JoinTickStepper(keeper)
        let rejoin = Task { try await join(keeper, "p1", client: "p1-b") }
        // The leave's tick; on the join flow (#954 5c) the rejoin then commits at the next one.
        let ticks = keeper.testPort.joinWaitsForTick ? 2 : 1
        #expect(try await stepper.step(begun: 1) == ticks, "the rejoin was answered without the leave's tick, or needed more than \(ticks)")
        #expect(try await rejoin.value == .admitted)
        #expect(await keeper.leavesInFlightForTesting().isEmpty)
        #expect(await keeper.leaveEndWaiterCountForTesting(PlayerID("p1")) == 0)
        #expect(await keeper.playerCount() == 2)
    }

    @Test("a rejoin that succeeded leaves no reservation behind: after the player leaves, its place is free")
    func successfulRejoinReleasesItsReservation() async throws {
        let (keeper, box) = try await makeFullKeeper()
        defer { box.gate.open() }
        let rejoin = Task { try await join(keeper, "p1", client: "p1-b") }
        #expect(await box.gate.waitForArrivals(1))
        let stepper = await JoinTickStepper(keeper)
        box.gate.open()
        try await stepper.step()
        #expect(try await rejoin.value == .admitted)
        // p1 leaves (its OnLeave passes the open gate): nobody holds its place any more.
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("p1-b"), sessionID: SessionID("p1-b"))
        #expect(await keeper.playerCount() == 1)
        #expect(try await joinSteppingTicksOnTickLand(keeper) { try await join(keeper, "p3", client: "p3-a") } == .admitted)
        #expect(await keeper.playerCount() == 2)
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
