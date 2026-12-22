// Tests/SwiftStateTreeTests/KeeperMembershipOrderTests.swift
//
// #546, the gate before end-to-end cut 1 (maintainer decision, 2026-12-21): the keeper alone
// orders one player's joins and leaves. No adapter and no transport is attached, so no
// membership lane exists: each row submits the next call while the earlier leave is held in its
// OnLeave resolver, and the handlers' log shows the order the keeper applied them in.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct MembershipOrderState: StateNodeProtocol {
    /// "join:<client>" and "leave:<client>", in the order the handlers ran.
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct MembershipOrderOutput: ResolverOutput {
    let value: Int
}

/// One gate per OnLeave resolver run of a land, by the run's order.
private final class LeaveRuns: @unchecked Sendable {
    let first = TestGate(), second = TestGate()
    private let lock = NSLock()
    private var runs = 0

    var count: Int { lock.withLock { runs } }

    func arrive() async {
        let run = lock.withLock { runs += 1; return runs }
        if run == 1 { await first.arrive() } else if run == 2 { await second.arrive() }
    }

    func openAll() {
        first.open()
        second.open()
    }
}

private enum LeaveRunsByLand {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lands: [String: LeaveRuns] = [:]

    static func runs(of landID: String) -> LeaveRuns {
        lock.withLock {
            if let runs = lands[landID] { return runs }
            let runs = LeaveRuns()
            lands[landID] = runs
            return runs
        }
    }
}

struct MembershipOrderResolver: ContextResolver {
    typealias Output = MembershipOrderOutput

    static func resolve(ctx: ResolverContext) async throws -> MembershipOrderOutput {
        await LeaveRunsByLand.runs(of: ctx.landID).arrive()
        return MembershipOrderOutput(value: 1)
    }
}

private func membershipOrderDefinition(tick: Bool) -> LandDefinition<MembershipOrderState> {
    Land("membership-order", using: MembershipOrderState.self) {
        Rules {
            OnJoin { state, ctx in state.log.append("join:\(ctx.clientID.rawValue)") }
            OnLeave(resolvers: MembershipOrderResolver.self) { state, _, ctx in
                state.log.append("leave:\(ctx.clientID.rawValue)")
            }
        }
        if tick {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
    }
}

@Suite("The keeper alone orders one player's joins and leaves (#546, cut 1's gate)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct KeeperMembershipOrderTests {
    typealias Keeper = LandKeeper<MembershipOrderState>
    let p1 = PlayerID("p1")

    /// A keeper with no transport, p1 joined as `c1`, and its first leave held in its resolver.
    private func heldFirstLeave(tick: Bool) async throws -> (keeper: Keeper, runs: LeaveRuns, leaving: Task<Void, any Error>) {
        let landID = "membership-order:\(UUID().uuidString)"
        let keeper = Keeper( // keeper-entry: allow the next call is submitted while a leave is held, which the harness's awaited leave can't do
            definition: membershipOrderDefinition(tick: tick), initialState: MembershipOrderState(), autoStartLoops: false, landID: landID)
        let runs = LeaveRunsByLand.runs(of: landID)
        _ = try await joinSteppingTicksOnTickLand(keeper) { try await Self.join(keeper, "c1") }
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the rows step the raw keeper themselves
        try #require(await keeper.currentState().log == ["join:c1"], "control: c1's OnJoin didn't apply")
        let leaving = try await leave(keeper, "c1")
        guard await runs.first.waitForArrivals(1) else {
            runs.openAll()
            throw HeldLeaveMissing()
        }
        return (keeper, runs, leaving)
    }

    private struct HeldLeaveMissing: Error {}

    /// A verified join of p1 on `client`'s own session.
    private static func join(_ keeper: Keeper, _ client: String) async throws -> JoinDecision {
        try await keeper.join( // keeper-entry: allow the next call is submitted while a leave is held, which the harness's awaited leave can't do
            session: PlayerSession(playerID: "p1", isVerified: true),
            clientID: ClientID(client), sessionID: SessionID(client), services: LandServices())
    }

    /// The leave the adapter makes for a bound session: its entry's generation, with the
    /// session's own IDs as the fallback (`leaveEntryOrIdentity`).
    private func leave(_ keeper: Keeper, _ client: String) async throws -> Task<Void, any Error> {
        let entry = try #require(await keeper.entrySession(for: p1), "control: \(client) has no entry to leave")
        try #require(entry.sessionID == SessionID(client), "control: the entry isn't \(client)'s")
        let generation = entry.generation
        return Task { [p1] in
            try await keeper.leaveEntryOrIdentity( // keeper-entry: allow the adapter's leave, submitted with no adapter
                playerID: p1, generation: generation, clientID: ClientID(client), sessionID: SessionID(client))
        }
    }

    /// What a join submitted during the held leave did first.
    enum JoinEvent: String, Sendable {
        case waitsOnTheLeave, waitsForATick, finished
    }

    /// Submits p1's join on `client` and returns once it waits on the leave in flight, or went on
    /// without it (it waits for a tick, or finished): the row fails on which came first, not on
    /// a hang bound.
    private func joinDuringTheLeave(_ keeper: Keeper, _ client: String) async throws -> Task<JoinDecision, any Error> {
        let join = Task { try await Self.join(keeper, client) }
        let (events, sink) = AsyncStream.makeStream(of: JoinEvent.self)
        let watchers = [
            Task { [p1] in
                await keeper.waitForLeaveEndWaitersForTesting(p1, count: 1)
                sink.yield(.waitsOnTheLeave)
            },
            Task { if await keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound) { sink.yield(.waitsForATick) } },
            Task {
                _ = await join.result
                sink.yield(.finished)
            },
        ]
        defer { watchers.forEach { $0.cancel() } }
        let first = await raceDeadline(testHangBound) { await events.first { _ in true } }
        guard case let .finished(.success(event?)) = first else {
            Issue.record("\(client)'s join neither waited nor finished")
            return join
        }
        #expect(event == .waitsOnTheLeave, "\(client)'s join went on during the leave")
        return join
    }

    /// Runs a second leave made while the first is held: it answers, with no error, meanwhile.
    private func leaveMeanwhile(_ keeper: Keeper, _ client: String) async throws {
        let second = Task { [p1] in
            try await keeper.leave(playerID: p1, clientID: ClientID(client), sessionID: SessionID(client)) // keeper-entry: allow a leave submitted while another is held, which the harness's awaited leave can't do
        }
        guard case let .finished(.success(result)) = await raceDeadline(testHangBound, { await second.result }) else {
            Issue.record("the second leave waited for the first")
            return
        }
        #expect(throws: Never.self, "the second leave") { try result.get() }
    }

    private func finish<T: Sendable>(_ task: Task<T, any Error>, on keeper: Keeper) async throws -> T {
        try await joinSteppingTicksOnTickLand(keeper) { try await task.value }
    }

    /// O1. p1's leave is held in its resolver, its entry already gone, when p1 joins on another
    /// session. The keeper keeps that join behind the leave: its OnJoin runs only after the
    /// leave's OnLeave. Mutant: the join flow's takeover gate opens with the leave in flight.
    @Test("O1: a same-player join submitted during that player's leave applies after its OnLeave", arguments: [false, true])
    func joinStaysBehindTheLeave(tick: Bool) async throws {
        let (keeper, runs, leaving) = try await heldFirstLeave(tick: tick)
        defer { runs.openAll() }
        let join = try await joinDuringTheLeave(keeper, "c2")
        #expect(await keeper.currentState().log == ["join:c1"], "a handler ran while the leave was held")
        #expect(await keeper.playerCount() == 0, "the join inserted its entry before the leave ended")

        runs.first.open()
        try await finish(leaving, on: keeper)
        guard case .allow = try await finish(join, on: keeper) else { Issue.record("c2's join was denied"); return }
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the rows step the raw keeper themselves
        #expect(await keeper.currentState().log == ["join:c1", "leave:c1", "join:c2"], "tick \(tick)")
        #expect(await keeper.entrySession(for: p1)?.sessionID == SessionID("c2"))
    }

    /// O2a. Two leaves of p1, one per entry. The second entry can't exist until the first leave
    /// applied, so its leave can't overtake: the handlers run as two whole pairs. On a tick land
    /// the second leave is submitted before the tick that applies c2's OnJoin.
    @Test("O2a: the leaves of a player's two entries apply in order, each after its own join", arguments: [false, true])
    func leavesOfTwoEntriesApplyInOrder(tick: Bool) async throws {
        let (keeper, runs, leaving) = try await heldFirstLeave(tick: tick)
        defer { runs.openAll() }
        let join = try await joinDuringTheLeave(keeper, "c2")
        runs.first.open()
        try await finish(leaving, on: keeper)
        guard case .allow = try await finish(join, on: keeper) else { Issue.record("c2's join was denied"); return }

        let second = try await leave(keeper, "c2")
        try #require(await runs.second.waitForArrivals(1), "control: c2's leave never held")
        runs.second.open()
        try await finish(second, on: keeper)
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the rows step the raw keeper themselves
        #expect(await keeper.currentState().log == ["join:c1", "leave:c1", "join:c2", "leave:c2"], "tick \(tick)")
        #expect(await keeper.playerCount() == 0)
        #expect(await keeper.leavesInFlightForTesting().isEmpty)
    }

    /// O2b. Two leaves of p1 with the first still held: c2's join waits behind it, and c2's
    /// session ends too. The second leave has no entry to remove. It marks c2's attempt, which
    /// the join flow then refuses, so the land sees neither OnJoin nor OnLeave for c2. The second
    /// leave's own answer comes at once, before the first leave applied: the calls' answers
    /// aren't in the leaves' order, only their effects are. Mutant: drop `noteSessionLeft`
    /// (c2 joins with nobody left to end it).
    @Test("O2b: a second session's leave during the first leave voids that session's waiting join", arguments: [false, true])
    func leaveOfTheWaitingSessionVoidsItsJoin(tick: Bool) async throws {
        let (keeper, runs, leaving) = try await heldFirstLeave(tick: tick)
        defer { runs.openAll() }
        let join = try await joinDuringTheLeave(keeper, "c2")
        // By the session's own IDs. Today's adapter sends no keeper leave for a session that isn't
        // bound yet; cut 1's posted "session ended" fact is what this call stands for.
        try await leaveMeanwhile(keeper, "c2")
        #expect(await keeper.currentState().log == ["join:c1"], "a handler ran while the first leave was held")

        runs.first.open()
        try await finish(leaving, on: keeper)
        await #expect(throws: JoinError.superseded) { _ = try await finish(join, on: keeper) }
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the rows step the raw keeper themselves
        #expect(await keeper.currentState().log == ["join:c1", "leave:c1"], "tick \(tick)")
        #expect(await keeper.playerCount() == 0, "c2 joined after its session left")
        #expect(runs.count == 1, "OnLeave's resolver ran for c2")
    }

    /// O2c. The same entry left twice, the second while the first is held by the same
    /// session's IDs. The entry is gone, so it removes nothing and is counted `notFound`: one
    /// OnLeave. No mutant: an entry kept past its leave's begin stops the process at the keeper's
    /// "a second leave in flight" assertion first.
    @Test("O2c: a second leave of the same entry during the first adds no OnLeave", arguments: [false, true])
    func secondLeaveOfOneEntryAddsNothing(tick: Bool) async throws {
        let (keeper, runs, leaving) = try await heldFirstLeave(tick: tick)
        defer { runs.openAll() }
        let dropsBefore = await keeper.leaveDrops.notFound
        try await leaveMeanwhile(keeper, "c1")
        #expect(await keeper.leaveDrops.notFound == dropsBefore + 1, "the second leave found an entry")
        runs.first.open()
        try await finish(leaving, on: keeper)
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the rows step the raw keeper themselves
        #expect(await keeper.currentState().log == ["join:c1", "leave:c1"], "tick \(tick)")
        #expect(runs.count == 1, "OnLeave's resolver ran twice for one entry")
    }

    /// O3 pins today's behaviour, a limit and not a guarantee: a leave that reaches the keeper
    /// before its own session's join is lost. The mark a leave makes (`noteSessionLeft`) reaches
    /// only attempts already there, so the join is admitted and its entry stays with no session
    /// to end it. Cut 1 must post each session's facts in order, which makes this order
    /// unreachable; if the keeper learns to refuse such a join instead, this row changes with it.
    @Test("O3 (today's limit): a session's leave that arrives before its join doesn't stop the join", arguments: [false, true])
    func leaveBeforeItsOwnJoinIsLost(tick: Bool) async throws {
        let (keeper, runs, leaving) = try await heldFirstLeave(tick: tick)
        defer { runs.openAll() }
        let dropsBefore = await keeper.leaveDrops.notFound
        try await leaveMeanwhile(keeper, "c2")
        #expect(await keeper.leaveDrops.notFound == dropsBefore + 1, "c2's early leave found something to end")
        let join = try await joinDuringTheLeave(keeper, "c2")
        runs.first.open()
        try await finish(leaving, on: keeper)
        guard case .allow = try await finish(join, on: keeper) else { Issue.record("c2's join was denied"); return }
        if tick { await keeper.stepTickOnce() } // keeper-entry: allow the rows step the raw keeper themselves
        #expect(await keeper.currentState().log == ["join:c1", "leave:c1", "join:c2"], "tick \(tick)")
        #expect(await keeper.entrySession(for: p1)?.sessionID == SessionID("c2"), "c2's entry is gone")
    }
}
