import Foundation
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
import Synchronization
@testable import SwiftStateTurns
import Testing

// #546 cut 1, step 1b-2: the join flow waits for the initialization at its own first gate. The
// facade still waits before its call, so these rows send `.join` to the core directly, as a mailed
// join (1b-4) will arrive.

private struct InitGateFailure: Error {}

/// A join that didn't wait at the gate.
private struct NotParked: Error { let who: String }

private enum InitGates {
    static let keys = KeyedGates(firstKey: 1) { TestGate() }
}

@PlainData
private struct InitGateResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = Int
    let key: Int
    let fails: Bool

    func resolve(_ deps: NoServices) async throws -> Int {
        await InitGates.keys.gate(key).arrive()
        if fails { throw InitGateFailure() }
        return key
    }
}

@StateNodeBuilder
private struct InitGateState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

/// The players CanJoin was asked about, by the land's gate key.
private enum InitGateCanJoin {
    private static let asked = Mutex<[Int: [String]]>([:])
    static func note(_ key: Int, _ player: String) { asked.withLock { $0[key, default: []].append(player) } }
    static func players(_ key: Int) -> [String] { asked.withLock { $0[key] ?? [] } }
}

private func makeInitGateLand(key: Int, fails: Bool, tick: Bool) -> LandDefinition<InitGateState> {
    Land("init-gate", using: InitGateState.self) {
        Rules {
            CanJoin { (_: InitGateState, session: PlayerSession, _: LandContext) in
                InitGateCanJoin.note(key, session.playerID)
                return .allow
            }
            OnJoin { (state: inout InitGateState, ctx: LandContext) in
                state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)")
            }
            OnLeave { (state: inout InitGateState, ctx: LandContext) in
                state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)")
            }
        }
        Lifetime {
            OnInitialize().prepare { _, _ in InitGateResolver(key: key, fails: fails) } apply: { (state: inout InitGateState, _: Int?, _: LandContext) in
                state.log.append("init")
            }
        }
        if tick { Lifetime { Tick(every: .seconds(3600)) { _, _ in } } }
    }
}

@Suite("#546 1b-2: a join waits for the initialization in its flow", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct JoinInitializationGateTests {
    /// A keeper whose initialization is held in its resolver.
    private static func held(fails: Bool = false, tick: Bool = false, key: Int = InitGates.keys.freshKey()) async throws -> (keeper: LandKeeper<InitGateState>, core: LiveLandTurns, gate: TestGate) {
        let keeper = LandKeeper<InitGateState>( // keeper-entry: allow the row holds the initialization, which the harness waits for
            definition: makeInitGateLand(key: key, fails: fails, tick: tick), initialState: InitGateState(), autoStartLoops: false,
            landID: "init-gate:\(UUID().uuidString)")
        let gate = InitGates.keys.gate(key)
        try #require(await gate.waitForArrivals(1), "the initialization never ran")
        return (keeper, try #require(keeper.liveTurns), gate)
    }

    /// `join`'s answer, or a note that it never came: a lost release must not hang the row.
    private static func answer(_ join: Task<String, Never>) async -> String {
        guard case .finished(.success(let answer)) = await raceDeadline(.seconds(10), { await join.value }) else { return "never answered" }
        return answer
    }

    /// Sends the core's `.join` and returns once it waits at the gate.
    private static func park(_ player: String, _ client: String, on core: LiveLandTurns, behind waiting: Int) async throws -> Task<String, Never> {
        let call = KeeperJoinCall(session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID(client),
                                  sessionID: SessionID("s-\(client)"), services: LandServices(), admitThroughTransport: false)
        let join = Task { () -> String in
            do {
                guard case let .join(result) = try await core.callNoted(.join(call), cancellation: .ignoresCancel) else { return "not a join's reply" }
                return try result.get().decision == .allow ? "joined" : "not joined"
            } catch {
                return "\(error)"
            }
        }
        let parked = await raceDeadline(.seconds(10), {
            await core.waitForSettle { view in
                view.machine.flows.records.values.count(where: { $0.waitKey == .initialized }) == waiting + 1 ? true : nil
            }
        })
        guard case .finished(.success(true?)) = parked else { throw NotParked(who: "\(player) \(client)") }
        return join
    }

    /// The parked join has no attempt record yet. Mutants: the gate always opens (the player is in
    /// before "init"); the end of the step prunes the row of a join without a record (its insert
    /// loses the services, and its resolvers' inputs are missing); the key isn't released;
    /// `hasJoinInFlight` doesn't count it (an empty land's timer could drain under it).
    @Test("a join that arrives during the initialization keeps its place, and runs after it")
    func waitsAndRuns() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let first = try await Self.park("p1", "c1", on: core, behind: 0)
        let second = try await Self.park("p2", "c2", on: core, behind: 1)
        #expect(await core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty && $0.hasJoinInFlight })
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 2, "a waiting join lost its row")
        gate.open()
        #expect(await Self.answer(first) == "joined")
        #expect(await Self.answer(second) == "joined")
        #expect(await keeper.currentState().log == ["init", "join p1 c1", "join p2 c2"])
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 0)
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    @Test("two joins of one player that waited are taken in arrival order: the later one wins")
    func laterJoinWins() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let older = try await Self.park("p1", "c1", on: core, behind: 0)
        let newer = try await Self.park("p1", "c2", on: core, behind: 1)
        gate.open()
        #expect(await Self.answer(older) == "\(JoinError.superseded)")
        #expect(await Self.answer(newer) == "joined")
        #expect(await keeper.currentState().log == ["init", "join p1 c2"])
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    /// The gate of 100 at once, past the core's 64 releases in a batch. Mutant: intake refuses the
    /// joins behind the first 64.
    @Test("100 joins that waited are taken in arrival order, and one player's later join wins over its first")
    func aHundredWaitingJoins() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let players = (0 ..< 99).map { "p\($0)" } + ["p0"]
        var joins: [Task<String, Never>] = []
        for (i, player) in players.enumerated() { joins.append(try await Self.park(player, "c\(i)", on: core, behind: i)) }
        gate.open()
        // One deadline over all of them: a gate that loses joins goes red at once, not one by one.
        let waiting = joins
        let answers = await raceDeadline(.seconds(10), {
            var answers: [String] = []
            for join in waiting { answers.append(await join.value) }
            return answers
        })
        guard case .finished(.success(let answers)) = answers else { Issue.record("a join was never answered"); return }
        #expect(answers == ["\(JoinError.superseded)"] + Array(repeating: "joined", count: 99))
        #expect(await keeper.currentState().log == ["init"] + (1 ..< 100).map { "join \(players[$0]) c\($0)" })
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    /// One batch steps 64 released waits. On a tick land the joins then wait for their tick, which
    /// the settle doesn't count, so only the core's own queue shows the ones left. Mutant: the
    /// settle doesn't read `hasReleasedInput`; it answers with 1 of 65, and 36 of 100, still
    /// waiting for their intake.
    @Test("the keeper isn't settled while a released join waits for a later batch", arguments: [65, 100])
    func notSettledBetweenBatches(count: Int) async throws {
        let (keeper, core, gate) = try await Self.held(tick: true)
        defer { gate.open() }
        for i in 0 ..< count { _ = try await Self.park("p\(i)", "c\(i)", on: core, behind: i) }
        let settled = Task {
            await core.waitForSettle { view in
                KeeperModel.harnessSettle(view) == .settled ? [view.machine.joinsAwaitingIntake.count, view.machine.pendingItems.count] : nil
            }
        }
        gate.open()
        guard case .finished(.success(let left)) = await raceDeadline(.seconds(10), { await settled.value }) else { Issue.record("never settled"); return }
        #expect(left == [0, count], "waiting for intake, and for the tick")
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    /// The core releases at most 64 waits in a batch, so on a tick land a tick can come between two
    /// batches: an earlier join is in, and a later one of the same player has its intake in a flow
    /// step, not in the join's own. That player's entry is set by hand here, in place of such a
    /// tick. Mutant: `.flowStep` doesn't drive the takeovers intake started; the old entry's
    /// OnLeave never runs, and the join waits for it forever.
    @Test("an intake that waited takes over a player who is in by then")
    func takesOverAfterTheWait() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let join = try await Self.park("p1", "c2", on: core, behind: 0)
        await Self.setEntry("p1", client: "c1", on: core)
        gate.open()
        #expect(await Self.answer(join) == "joined")
        #expect(await keeper.currentState().log == ["init", "leave p1 c1", "join p1 c2"])
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    private static func setEntry(_ player: String, client: String, on core: isolated LiveLandTurns) {
        var entry = KeeperPlayerEntry()
        entry.clientID = ClientID(client)
        entry.lastSessionID = SessionID("s-\(client)")
        entry.generation = core.core.machine.entryGenerations.next()
        core.core.machine.players[PlayerID(player)] = entry
    }

    /// Posts a join by mail, answered under `token`, and returns once it waits at the gate.
    private static func parkMailed(_ player: String, _ client: String, token: UInt64, replies: EventLog, on core: LiveLandTurns, behind waiting: Int) async throws {
        core.keeperBehavior.flowReads?.attemptReplies.register(RecordedCredit(token, replies))
        core.post(guaranteed: .requested(KeeperAttemptJoin(
            attempt: KeeperAttemptID(sessionID: SessionID("s-\(client)"), startKey: token), session: PlayerSession(playerID: player, isVerified: true),
            clientID: ClientID(client), services: LandServices(), admitThroughTransport: false, routerAttempt: nil), token: token))
        let parked = await raceDeadline(.seconds(10), {
            await core.waitForSettle { view in
                view.machine.flows.records.values.count(where: { $0.waitKey == .initialized }) == waiting + 1 ? true : nil
            }
        })
        guard case .finished(.success(true?)) = parked else { throw NotParked(who: "\(player) \(client)") }
    }

    private static func end(_ player: String, _ client: String, startKey: UInt64, token: UInt64, replies: EventLog, on core: LiveLandTurns) {
        core.keeperBehavior.flowReads?.attemptReplies.register(RecordedCredit(token, replies))
        core.post(guaranteed: .ended(KeeperAttemptEnd(
            match: .attempt(KeeperAttemptID(sessionID: SessionID("s-\(client)"), startKey: startKey)), reason: .timedOut,
            player: PlayerID(player), clientID: ClientID(client), sessionID: SessionID("s-\(client)")), token: token))
    }

    /// k0 and k1. One key holds two mailed joins, a called one and a plain initialization caller.
    /// The first mailed join is ended there; the others keep their order and get their own answers.
    /// Mutants: an end at the gate waits for the initialization; a parked join isn't accepted.
    @Test("k0, k1: a mailed join parked at the gate is the keeper's, and its end voids it alone")
    func endsOneOfSeveralWaiting() async throws {
        let key = InitGates.keys.freshKey()
        let (keeper, core, gate) = try await Self.held(key: key)
        defer { gate.open() }
        let replies = EventLog()
        try await Self.parkMailed("p1", "c1", token: 1, replies: replies, on: core, behind: 0)
        try await Self.parkMailed("p2", "c2", token: 2, replies: replies, on: core, behind: 1)
        let called = try await Self.park("p3", "c3", on: core, behind: 2)
        let plain = Task { await keeper.awaitInitialization(); return "initialized" }
        // The two mailed joins count as initialization waiters (C7 of the 1c-3 grouping) and the
        // called one doesn't: the third is the plain caller (Review on #1797).
        let waiting = await raceDeadline(.seconds(10), { await core.waitForWaitCountForTesting(.initialization, atLeast: 3, within: .seconds(10)) })
        guard case .finished = waiting else { Issue.record("the plain caller never waited"); return }
        #expect(replies.events == ["1 accepted", "2 accepted"])

        Self.end("p1", "c1", startKey: 1, token: 11, replies: replies, on: core)
        Self.end("p9", "c9", startKey: 9, token: 19, replies: replies, on: core)
        #expect(await replies.waitFor { $0.count == 7 }, "\(replies.events)")
        #expect(replies.events.filter { $0.hasPrefix("1 ") } == ["1 accepted", "1 landClosed"])
        #expect(replies.events.contains("11 voided") && replies.events.contains("19 nothing"))
        #expect(await core.readModelForTesting { $0.joinsAwaitingIntake.count == 2 }, "the end took another join with it")
        // Nothing of the ended join is left that the initialization's end could start: no flow, no attempt.
        #expect(await core.readModelForTesting {
            $0.flows.records.values.count(where: { $0.waitKey == .initialized }) == 2 && $0.membership.joinAttempts.isEmpty
        }, "the ended join left its flow or an attempt")

        gate.open()
        #expect(await Self.answer(called) == "joined")
        #expect(await Self.answer(plain) == "initialized")
        #expect(await replies.waitFor { $0.contains { $0.hasPrefix("2 inserted(") } })
        #expect(await keeper.currentState().log == ["init", "join p2 c2", "join p3 c3"])
        #expect(InitGateCanJoin.players(key) == ["p2", "p3"], "CanJoin was asked about the ended join")
        #expect(await core.readModelForTesting { $0.players[PlayerID("p1")] == nil && $0.membership.joinAttempts.isEmpty }, "an attempt was left")
        #expect(await withinHangBound { await keeper.forceShutdown() })
    }

    @Test("k2: a failed initialization answers a waiting mailed join landClosed, once")
    func failedInitializationByMail() async throws {
        let (keeper, core, gate) = try await Self.held(fails: true)
        defer { gate.open() }
        let replies = EventLog()
        try await Self.parkMailed("p1", "c1", token: 1, replies: replies, on: core, behind: 0)
        gate.open()
        #expect(await replies.waitFor("1 landClosed"))
        #expect(await withinHangBound { await keeper.waitUntilDrained() })
        #expect(replies.events == ["1 accepted", "1 landClosed"])
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 0)
    }

    @Test("a land failure posted during the initialization answers a waiting mailed join, once")
    func failsDuringTheInitialization() async throws {
        let (keeper, core, gate) = try await Self.held()
        defer { gate.open() }
        let replies = EventLog()
        try await Self.parkMailed("p1", "c1", token: 1, replies: replies, on: core, behind: 0)
        keeper.notePendingFailure(LandFailure(kind: .keeperReentry, detail: "the row's failure", position: LandFailurePosition(stage: .input)))
        #expect(await replies.waitFor { $0.count == 2 }, "\(replies.events)")
        #expect(await withinHangBound { await keeper.waitUntilDrained() })
        #expect(replies.events == ["1 accepted", "1 replierEnded teardown"])
        #expect(await !keeper.currentState().log.contains("join p1 c1"))
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 0)
    }

    @Test("a failed initialization refuses the waiting joins landShuttingDown and leaves nothing")
    func failedInitialization() async throws {
        let (keeper, core, gate) = try await Self.held(fails: true)
        defer { gate.open() }
        let join = try await Self.park("p1", "c1", on: core, behind: 0)
        gate.open()
        #expect(await Self.answer(join) == "\(JoinError.landShuttingDown)")
        #expect(await withinHangBound { await keeper.waitUntilDrained() })
        #expect(await core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty && $0.flows.records.isEmpty })
        #expect(core.keeperBehavior.flowReads?.joinRowCount == 0)
    }
}
