import Foundation
import Synchronization
@testable import SwiftStateTree
import SwiftStateTreeTestSupport
@testable import SwiftStateTurns
import Testing

// #546 cut 1, step 1b-3: a join attempt's end arrives as guaranteed mail and is answered once
// through its reply credit. The join still arrives by call (1b-4 mails it), named by the same
// attempt. Rows of `Notes/plans/2026-12-22-cut1-1b-keeper-side.md` §3 and #1746.

/// The resolvers' gates by land ID: a context resolver takes no value, so it finds its own.
private enum EndGates {
    private static let gates = Mutex<[String: TestGate]>([:])
    static func set(_ gate: TestGate, _ name: String) { gates.withLock { $0[name] = gate } }
    static func pass(_ name: String) async { await gates.withLock { $0[name] }?.arrive() }
}

private struct EndJoinResolver: ContextResolver {
    typealias Output = Int
    static func resolve(ctx: ResolverContext) async throws -> Int { await EndGates.pass("join \(ctx.landID)"); return 0 }
}

private struct EndLeaveResolver: ContextResolver {
    typealias Output = Int
    static func resolve(ctx: ResolverContext) async throws -> Int { await EndGates.pass("leave \(ctx.landID)"); return 0 }
}

/// The resolvers' failure once their gate opens (`LandShape.resolversThrow`).
private struct EndResolverError: Error, CustomStringConvertible {
    var description: String { "the held resolver threw" }
}

private struct EndThrowingJoinResolver: ContextResolver {
    typealias Output = Int
    static func resolve(ctx: ResolverContext) async throws -> Int { await EndGates.pass("join \(ctx.landID)"); throw EndResolverError() }
}

private struct EndThrowingLeaveResolver: ContextResolver {
    typealias Output = Int
    static func resolve(ctx: ResolverContext) async throws -> Int { await EndGates.pass("leave \(ctx.landID)"); throw EndResolverError() }
}

@StateNodeBuilder
private struct EndState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

private enum LeaveShape: String, CaseIterable, Sendable { case none, plain, resolver }

/// What the land's own CanJoin does: `everyTenth` denies the players whose number ends in 0;
/// `leavesAnswer` throws the error a leave's drain answers with.
private enum CanJoinShape: Sendable { case none, everyTenth, leavesAnswer, banned, otherError, cancelled, wrappedCancel }

private struct LandsOwnError: Error {}

private struct LandShape: Sendable {
    var tick = false
    var leave = LeaveShape.plain
    var joinResolver = false
    var canJoin = CanJoinShape.none
    var maxPlayers: Int?
    /// The join's and the leave's resolvers throw once their gate opens.
    var resolversThrow = false
}

private func makeEndLand(_ shape: LandShape) -> LandDefinition<EndState> {
    Land("attempt-end", using: EndState.self) {
        if let most = shape.maxPlayers { AccessControl { MaxPlayers(most) } }
        Rules {
            if shape.canJoin != .none {
                CanJoin { (_: EndState, session: PlayerSession, _: LandContext) throws -> JoinDecision in
                    switch shape.canJoin {
                    case .leavesAnswer: throw LandInputRejection.landClosed
                    case .banned: throw JoinError.banned
                    case .otherError: throw LandsOwnError()
                    case .cancelled: throw CancellationError()
                    case .wrappedCancel: throw ResolverExecutionError.resolverFailed(name: "R", underlyingError: CancellationError())
                    case .none, .everyTenth: break
                    }
                    return session.playerID.hasSuffix("0") ? .deny(reason: "tenth") : .allow
                }
            }
            if shape.joinResolver, shape.resolversThrow {
                // CanJoin's resolver, as the calls rows' (KeeperCoreDifferentialTests' "a cancel
                // wins over a CanJoin resolver's error").
                CanJoin(resolvers: EndThrowingJoinResolver.self) { _, _, _, _ in .allow }
                OnJoin { (state: inout EndState, ctx: LandContext) in state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            } else if shape.joinResolver {
                OnJoin(resolvers: EndJoinResolver.self) { state, _, ctx in
                    state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)")
                }
            } else {
                OnJoin { (state: inout EndState, ctx: LandContext) in state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            }
            if shape.leave == .plain {
                OnLeave { (state: inout EndState, ctx: LandContext) in state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            }
            if shape.leave == .resolver, shape.resolversThrow {
                OnLeave(resolvers: EndThrowingLeaveResolver.self) { state, _, ctx in state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            } else if shape.leave == .resolver {
                OnLeave(resolvers: EndLeaveResolver.self) { state, _, ctx in state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            }
        }
        if shape.tick {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
    }
}

/// A live keeper, joins named by an attempt, and ends by mail.
private struct EndFixture {
    let keeper: LandKeeper<EndState>
    let core: LiveLandTurns
    let shape: LandShape
    let replies = EventLog()

    /// `gate` holds the land's resolvers.
    init(_ shape: LandShape = LandShape(), records: Bool = false, gate: TestGate? = nil, transport: (any LandKeeperTransport)? = nil) async throws {
        self.shape = shape
        let landID = "attempt-end:\(UUID().uuidString)"
        if let gate { EndGates.set(gate, "join \(landID)"); EndGates.set(gate, "leave \(landID)") }
        keeper = LandKeeper<EndState>( // keeper-entry: allow the rows post the attempt's end to the core, which no harness call does
            definition: makeEndLand(shape), initialState: EndState(), enableLiveStateHashRecording: records, autoStartLoops: false,
            landID: landID, transport: transport)
        await keeper.awaitInitialization()
        core = try #require(keeper.liveTurns)
    }

    static func attempt(_ client: String, _ startKey: UInt64) -> KeeperAttemptID { KeeperAttemptID(sessionID: SessionID("s-\(client)"), startKey: startKey) }

    static func message(_ player: String, _ client: String, _ startKey: UInt64, admits: Bool = false, routerAttempt: UInt64? = nil, token: UInt64) -> KeeperAttemptMail {
        .requested(KeeperAttemptJoin(attempt: attempt(client, startKey), session: PlayerSession(playerID: player, isVerified: true),
                                     clientID: ClientID(client), services: LandServices(), admitThroughTransport: admits, routerAttempt: routerAttempt), token: token)
    }

    /// Posts the join of attempt `startKey`, answered under `token`.
    func mailJoin(_ player: String, _ client: String, _ startKey: UInt64, admits: Bool = false, routerAttempt: UInt64? = nil, token: UInt64) {
        guard case let .requested(join, _) = Self.message(player, client, startKey, admits: admits, routerAttempt: routerAttempt, token: token) else { return }
        keeper.postAttemptJoin(join, reply: RecordedCredit(token, replies))
    }

    /// Sends the join of attempt `startKey` and returns its call.
    func beginJoin(_ player: String, _ client: String, _ startKey: UInt64) -> Task<String, Never> {
        var call = KeeperJoinCall(session: PlayerSession(playerID: player, isVerified: true), clientID: ClientID(client),
                                  sessionID: SessionID("s-\(client)"), services: LandServices(), admitThroughTransport: false)
        call.attemptID = Self.attempt(client, startKey)
        let core = core, request = call
        return Task {
            do {
                guard case let .join(result) = try await core.callNoted(.join(request), cancellation: .ignoresCancel) else { return "not a join's reply" }
                return try result.get().decision == .allow ? "joined" : "not joined"
            } catch { return "\(error)" }
        }
    }

    func join(_ player: String, _ client: String, _ startKey: UInt64) async throws {
        let join = beginJoin(player, client, startKey)
        if shape.tick {
            try #require(await reached { $0.pendingItems.count == 1 })
            await tick()
        }
        try #require(await Self.answer(join) == "joined")
        if shape.tick { await tick() }
    }

    func tick() async {
        await keeper.stepTickOnce() // keeper-entry: allow the rows step the tick between an end and its reply
    }

    static func answer(_ task: Task<String, Never>) async -> String {
        guard case .finished(.success(let answer)) = await raceDeadline(.seconds(10), { await task.value }) else { return "never answered" }
        return answer
    }

    /// Posts an end of `client`'s session, answered under `token`.
    func end(_ player: String, _ client: String, _ match: KeeperAttemptEndMatch, token: UInt64) {
        keeper.postAttemptEnd(KeeperAttemptEnd(
            match: match, reason: .sessionEnded, player: PlayerID(player), clientID: ClientID(client),
            sessionID: SessionID("s-\(client)")), reply: RecordedCredit(token, replies))
    }

    /// Posts the end of `client`'s attempt `startKey`, whose join has no reply yet.
    func end(_ player: String, _ client: String, _ startKey: UInt64, token: UInt64) {
        end(player, client, .attempt(Self.attempt(client, startKey)), token: token)
    }

    /// Whether the core reaches `condition`, checked as its steps end.
    func reached(_ condition: @escaping @Sendable (KeeperModel) -> Bool) async -> Bool {
        if case .finished(.success(true?)) = await raceDeadline(.seconds(10), { await core.waitForSettle { condition($0.machine) ? true : nil } }) { true } else { false }
    }

    func generation(of player: String) async -> Epoch? { await core.readModelForTesting { $0.players[PlayerID(player)]?.generation } }
    func log() async -> [String] { await keeper.currentState().log }
    var counts: ReplyCreditTable<KeeperAttemptReply>.Counts { core.keeperBehavior.flowReads?.attemptReplies.counts ?? .init() }
}

@Suite("#546 1b-3: an attempt's end by mail", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct AttemptEndByMailTests {
    @Test("k3, j3: an end voids a join parked for its tick, before any tick")
    func voidsAJoinWaitingForItsTick() async throws {
        let f = try await EndFixture(LandShape(tick: true))
        let join = f.beginJoin("p1", "c1", 1)
        try #require(await f.reached { $0.pendingItems.count == 1 })
        f.end("p1", "c1", 1, token: 7)
        #expect(await f.replies.waitFor("7 voided"))
        #expect(await EndFixture.answer(join) == "\(JoinError.landShuttingDown)")
        await f.tick()
        #expect(await f.log().isEmpty)
        #expect(f.replies.events == ["7 accepted", "7 voided"])
        #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty })
        await f.keeper.forceShutdown()
    }

    @Test("k4: an end voids a join in its resolvers, and the keeper then settles")
    func voidsAJoinInItsResolvers() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(joinResolver: true), gate: gate)
        let join = f.beginJoin("p1", "c1", 1)
        try #require(await gate.waitForArrivals(1))
        f.end("p1", "c1", 1, token: 7)
        #expect(await f.replies.waitFor("7 voided"))
        #expect(await EndFixture.answer(join) == "\(JoinError.landShuttingDown)")
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.log().isEmpty)
        #expect(f.replies.events == ["7 accepted", "7 voided"])
        await f.keeper.forceShutdown()
    }

    @Test("k4: an end at the takeover gate voids the rejoin alone; the old entry leaves once and no place stays reserved")
    func voidsARejoinAtTheTakeoverGate() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(leave: .resolver), gate: gate)
        try await f.join("p1", "c1", 1)
        let rejoin = f.beginJoin("p1", "c2", 2)
        try #require(await gate.waitForArrivals(1))
        f.end("p1", "c2", 2, token: 7)
        #expect(await f.replies.waitFor("7 voided"))
        #expect(await EndFixture.answer(rejoin) == "\(JoinError.landShuttingDown)")
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.log() == ["join p1 c1", "leave p1 c1"])
        #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.rejoinReservations.isEmpty && $0.membership.joinAttempts.isEmpty })
        await f.keeper.forceShutdown()
    }

    /// The mail counterpart of the calls row "a cancel wins over a CanJoin resolver's error"
    /// (KeeperCoreDifferentialTests, Review on the 1c-3 plan): the end voided the join while its
    /// CanJoin resolver was held, and the resolver's later throw changes nothing. Mutant: the
    /// resolver's failure answers the join.
    @Test("k4: an end wins over CanJoin's resolver's error: the resolver throws after the end, and the join stays voided")
    func anEndWinsOverTheResolversError() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(joinResolver: true, resolversThrow: true), gate: gate)
        let join = f.beginJoin("p1", "c1", 1)
        try #require(await gate.waitForArrivals(1))
        f.end("p1", "c1", 1, token: 7)
        #expect(await f.replies.waitFor("7 voided"))
        gate.open()
        #expect(await EndFixture.answer(join) == "\(JoinError.landShuttingDown)", "the resolver's error answered the ended join")
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.log().isEmpty)
        #expect(f.replies.events == ["7 accepted", "7 voided"])
        #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty })
        await f.keeper.forceShutdown()
    }

    /// The mail counterpart of "a cancel wins over the kick's error": the rejoin is ended while
    /// the kick's OnLeave resolver is held, and that resolver then throws. The rejoin stays voided,
    /// and the old entry still leaves once. Mutant: the kick's failure answers the rejoin.
    @Test("k4: an end at the takeover gate wins over the kick's error: the OnLeave resolver throws after the end, and the rejoin stays voided")
    func anEndWinsOverTheKicksError() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(leave: .resolver, resolversThrow: true), gate: gate)
        try await f.join("p1", "c1", 1)
        let rejoin = f.beginJoin("p1", "c2", 2)
        try #require(await gate.waitForArrivals(1))
        f.end("p1", "c2", 2, token: 7)
        #expect(await f.replies.waitFor("7 voided"))
        gate.open()
        #expect(await EndFixture.answer(rejoin) == "\(JoinError.landShuttingDown)", "the kick's error answered the ended rejoin")
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.log() == ["join p1 c1", "leave p1 c1"], "the old entry's OnLeave applies with its resolver's failure (#1326)")
        #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.rejoinReservations.isEmpty && $0.membership.joinAttempts.isEmpty }, "a place stayed reserved")
        await f.keeper.forceShutdown()
    }

    /// j6, k6 and k7. With resolvers the leave runs in the `leave` flow and is answered after it.
    @Test("an end leaves the attempt's entry, named by the attempt or by its generation, and says which", arguments: LeaveShape.allCases, [false, true])
    fileprivate func leavesTheEntry(leave: LeaveShape, tick: Bool) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(tick: tick, leave: leave), gate: gate)
        try await f.join("p1", "c1", 1)
        try await f.join("p2", "c2", 2)
        let g1 = try #require(await f.generation(of: "p1")), g2 = try #require(await f.generation(of: "p2"))
        f.end("p1", "c1", 1, token: 7)
        if leave == .resolver {
            try #require(await gate.waitForArrivals(1))
            #expect(f.replies.events == ["7 accepted"], "answered before its leave decided")
            gate.open()
        }
        #expect(await f.replies.waitFor("7 \(KeeperAttemptReply.End.leftEntry(g1))"))
        // By the generation alone: the IDs are another session's, as they may be for a session bound
        // without a join start. Mutant: the IDs are compared though the generation matches.
        f.end("p2", "other", .entry(g2, orSessionIDs: false), token: 8)
        #expect(await f.replies.waitFor("8 \(KeeperAttemptReply.End.leftEntry(g2))"))
        if tick { await f.tick() }
        #expect(f.replies.events.count == 4, "\(f.replies.events)")
        #expect(await f.log() == ["join p1 c1", "join p2 c2"] + (leave == .none ? [] : ["leave p1 c1", "leave p2 c2"]))
        #expect(f.counts == .init(), "a credit is held, or a reply found none")
        await f.keeper.forceShutdown()
    }

    @Test("j4: a late end of an old attempt on a reused session ID leaves the new attempt's entry")
    func lateEndOfAnOldAttempt() async throws {
        let f = try await EndFixture()
        try await f.join("p1", "c1", 1)
        f.end("p1", "c1", 1, token: 7)
        try #require(await f.replies.waitFor { $0.count == 2 })
        try await f.join("p1", "c1", 2)
        f.end("p1", "c1", 1, token: 8)
        #expect(await f.replies.waitFor("8 nothing"))
        #expect(await f.log() == ["join p1 c1", "leave p1 c1", "join p1 c1"])
        await f.keeper.forceShutdown()
    }

    @Test("q3-7: two attempts of one connection, each end answered for its own attempt")
    func twoAttemptsOfOneConnection() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(joinResolver: true), gate: gate)
        let first = f.beginJoin("p1", "c1", 1)
        try #require(await gate.waitForArrivals(1))
        f.end("p1", "c1", 1, token: 7)
        #expect(await f.replies.waitFor("7 voided"))
        let second = f.beginJoin("p1", "c1", 2)
        gate.open()
        #expect(await EndFixture.answer(first) == "\(JoinError.landShuttingDown)")
        #expect(await EndFixture.answer(second) == "joined")
        let g = try #require(await f.generation(of: "p1"))
        f.end("p1", "c1", 2, token: 8)
        #expect(await f.replies.waitFor("8 \(KeeperAttemptReply.End.leftEntry(g))"))
        #expect(await f.log() == ["join p1 c1", "leave p1 c1"])
        await f.keeper.forceShutdown()
    }

    @Test("k5, q3-5: an end that finds nothing answers nothing, and landClosed once the land ended")
    func nothingAndLandClosed() async throws {
        let f = try await EndFixture()
        f.end("p1", "c1", 1, token: 7)
        #expect(await f.replies.waitFor("7 nothing"))
        await f.keeper.forceShutdown()
        await f.keeper.waitUntilDrained()
        f.end("p1", "c1", 1, token: 8)
        #expect(await f.replies.waitFor { $0.contains { $0.hasPrefix("8 ") } })
        // The table's teardown ran: a credit registered after it is answered at once.
        #expect(f.replies.events.filter { $0.hasPrefix("8 ") } == ["8 replierEnded teardown"])
        // The ended keeper took the mail and answered it in that step too: too late, and counted.
        let counted = await raceDeadline(.seconds(10), {
            while f.counts.afterTeardown == 0 { await Task.yield() } // wall-clock: not time: the table's count has no event to await; bounded by the deadline
        })
        guard case .finished = counted else { Issue.record("the late answer was never counted"); return }
        #expect(f.counts.afterTeardown == 1)
    }

    @Test("an end taken before the initialization began finds nothing")
    func beforeTheInitialization() async throws {
        let keeper = LandKeeperTesting.$defersInitialization.withValue(true) {
            LandKeeper<EndState>( // keeper-entry: allow the row posts to a core whose land hasn't initialized
                definition: makeEndLand(LandShape()), initialState: EndState(), autoStartLoops: false, landID: "attempt-end:\(UUID().uuidString)")
        }
        let core = try #require(keeper.liveTurns), replies = EventLog()
        // Bound, as the adapter's attach leaves it, and not initialized.
        await core.bindOwned()
        core.keeperBehavior.flowReads?.attemptReplies.register(RecordedCredit(7, replies))
        core.post(guaranteed: .ended(KeeperAttemptEnd(
            match: .attempt(EndFixture.attempt("c1", 1)), reason: .timedOut, player: PlayerID("p1"), clientID: ClientID("c1"),
            sessionID: SessionID("s-c1")), token: 7))
        #expect(await replies.waitFor("7 nothing"))
    }

    /// #1746 §5.3's match: the generation first; an entry that moved on is left by the session's own
    /// IDs, unless the session's own rejoin is in flight.
    @Test("an end whose generation has moved on leaves the entry by the session's own IDs, only when it may", arguments: [true, false])
    func theEntryMovedOn(matchesIdentity: Bool) async throws {
        let f = try await EndFixture()
        try await f.join("p1", "c1", 1)
        let old = try #require(await f.generation(of: "p1"))
        f.end("p1", "c1", 1, token: 7)
        try #require(await f.replies.waitFor { $0.count == 2 })
        try await f.join("p1", "c1", 2)
        let new = try #require(await f.generation(of: "p1"))
        f.end("p1", "c1", .entry(old, orSessionIDs: matchesIdentity), token: 8)
        #expect(await f.replies.waitFor(matchesIdentity ? "8 \(KeeperAttemptReply.End.leftEntry(new))" : "8 nothing"))
        #expect(await f.generation(of: "p1") == (matchesIdentity ? nil : new))
        await f.keeper.forceShutdown()
    }

    @Test("k9: the keeper isn't settled while an accepted end's OnLeave resolver is held")
    func notSettledWhileTheLeaveRuns() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(leave: .resolver), gate: gate)
        try await f.join("p1", "c1", 1)
        f.end("p1", "c1", 1, token: 7)
        try #require(await gate.waitForArrivals(1))
        // The bound only ends a wait for what the gate keeps from coming.
        #expect(await f.keeper.testPort.settle(within: .milliseconds(200)) == .hung)
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(f.replies.events.count == 2)
        await f.keeper.forceShutdown()
    }

    /// k8, k9 and k13: p1's leave has been applied and its record is held; p2's is still pending.
    @Test("k13 by mail: the core's end keeps the credit of an applied leave for its record, and answers a pending one landClosed")
    func theCoresEnd() async throws {
        let f = try await EndFixture(records: true)
        try await f.join("p1", "c1", 1)
        try await f.join("p2", "c2", 2)
        let g1 = try #require(await f.generation(of: "p1"))
        let record = TestGate()
        defer { record.open() }
        await f.keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        f.end("p1", "c1", 1, token: 7)
        try #require(await record.waitForArrivals(1))
        f.end("p2", "c2", 2, token: 8)
        try #require(await f.reached { $0.pendingItems.count == 1 && $0.inFlightRecordSequences.count == 1 })
        #expect(await f.keeper.testPort.settle(within: .milliseconds(200)) == .hung, "settled with two ends unanswered")
        await f.core.endCoreForTesting()
        #expect(await f.replies.waitFor("8 landClosed"))
        #expect(f.replies.events == ["7 accepted", "8 accepted", "8 landClosed"])
        #expect(f.counts.held == 1, "the teardown took p1's credit")
        record.open()
        #expect(await f.replies.waitFor("7 \(KeeperAttemptReply.End.leftEntry(g1))"))
        #expect(f.replies.events.count == 4)
        #expect(await f.log() == ["join p1 c1", "join p2 c2", "leave p1 c1"])
        #expect(f.counts == .init())
    }

    @Test("k11, k14: the detach answers an outstanding end, and the leave's own answer then posts nothing")
    func theDetach() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(leave: .resolver), gate: gate)
        try await f.join("p1", "c1", 1)
        f.end("p1", "c1", 1, token: 7)
        try #require(await gate.waitForArrivals(1))
        await f.core.detachTransport()
        #expect(await f.replies.waitFor("7 replierEnded teardown"))
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(f.replies.events.count == 2, "\(f.replies.events)")
        #expect(f.counts == .init(afterTeardown: 1))
        #expect(await f.log() == ["join p1 c1", "leave p1 c1"])
        await f.keeper.forceShutdown()
    }

    /// Mutant for the drain's end: the teardown runs in the step, before the replies it owes.
    @Test("a stop answers an end whose leave is in its resolvers landClosed, once")
    func theDrain() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(leave: .resolver), gate: gate)
        try await f.join("p1", "c1", 1)
        f.end("p1", "c1", 1, token: 7)
        try #require(await gate.waitForArrivals(1))
        // The drain is held before it starts. It doesn't wait for the leave above: with nothing held
        // it can finish first, and the end below gets the ended land's answer instead
        // (`nothingAndLandClosed` pins that one).
        let drain = TestGate()
        defer { drain.open() }
        await f.keeper.installHolds(holdsDrainStart: true) { point in
            guard point == .drainStart else { return }
            await drain.arrive()
        }
        let stop = Task { await f.keeper.forceShutdown() }
        try #require(await drain.waitForArrivals(1))
        f.end("p9", "c9", 9, token: 8)
        #expect(await f.replies.waitFor("8 landClosed"), "k5: no entry while the land drains")
        drain.open()
        await stop.value
        await f.keeper.waitUntilDrained()
        #expect(await f.replies.waitFor { $0.count >= 4 })
        #expect(f.replies.events == ["7 accepted", "8 accepted", "8 landClosed", "7 landClosed"])
        #expect(f.counts.held == 0)
    }

    @Test("G-Q3-1 on the keeper: 100 ends posted at once, each leaves its entry and is answered once")
    func aHundredEnds() async throws {
        let f = try await EndFixture()
        for i in 0 ..< 100 { try await f.join("p\(i)", "c\(i)", UInt64(i)) }
        for i in 0 ..< 100 { f.end("p\(i)", "c\(i)", UInt64(i), token: UInt64(i)) }
        #expect(await f.replies.waitFor { $0.count == 200 })
        #expect(f.replies.events.filter { $0.hasSuffix("accepted") } == (0 ..< 100).map { "\($0) accepted" }, "not taken in post order")
        #expect(f.replies.events.count(where: { $0.contains("leftEntry") }) == 100)
        #expect(await f.core.readModelForTesting { $0.players.isEmpty })
        #expect(f.counts == .init())
        await f.keeper.forceShutdown()
    }
}

/// The mail's order from inside a step (#1746 q3-6): posts what it's told while the keeper steps.
private extension LiveLandTurns {
    func postInOneSegment(_ mails: [KeeperAttemptMail]) { for mail in mails { post(guaranteed: mail) } }
}

@Suite("#546 1b-4: an attempt's join by mail", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct AttemptJoinByMailTests {
    private typealias Join = KeeperAttemptReply.Join

    @Test("a mailed join is accepted, inserted and answered once, with its entry", arguments: [false, true])
    func joins(tick: Bool) async throws {
        let f = try await EndFixture(LandShape(tick: tick))
        f.mailJoin("p1", "c1", 1, token: 7)
        if tick {
            try #require(await f.reached { $0.pendingItems.count == 1 })
            #expect(f.replies.events == ["7 accepted"])
            await f.tick()
        }
        #expect(await f.replies.waitFor { $0.count == 2 })
        let g = try #require(await f.generation(of: "p1"))
        #expect(f.replies.events == ["7 accepted", "7 \(Join.inserted(g, admitted: false))"])
        #expect(await f.log() == ["join p1 c1"])
        f.end("p1", "c1", 1, token: 8)
        #expect(await f.replies.waitFor("8 \(KeeperAttemptReply.End.leftEntry(g))"))
        #expect(f.counts == .init())
        await f.keeper.forceShutdown()
    }

    /// k10. A join refused in its begin step was never the keeper's to settle.
    @Test("k10: a join refused at its intake is answered and never accepted")
    func refusedAtIntake() async throws {
        let f = try await EndFixture()
        try await f.join("p1", "c1", 1)
        f.mailJoin("p1", "c1", 2, token: 7)
        #expect(await f.replies.waitFor("7 \(Join.refused(.join(.alreadyJoined)))"))
        #expect(f.replies.events.count == 1)
        await f.keeper.forceShutdown()
    }

    /// The land's own answers. A refusal by CanJoin comes in the commit's own step, so the host hands
    /// it off as it hands off a success (`flowReply`), and it reaches the join as a join's reply; it
    /// never passes `conversationAnswer`, whose flow names other rows pin (k10, `endWhileWaiting`,
    /// `stopWhileWaiting`).
    /// The second half pins the kind of the reply, a join's, not its cause: a land may say it's
    /// closed while it lives, and the reply answers that one client.
    @Test("a denial and a CanJoin that throws the leave's own answer reach the join as its reply")
    func theLandRefuses() async throws {
        let denies = try await EndFixture(LandShape(canJoin: .everyTenth))
        denies.mailJoin("p10", "c1", 1, token: 7)
        #expect(await denies.replies.waitFor("7 \(Join.denied(reason: "tenth"))"))
        await denies.keeper.forceShutdown()
        let throwing = try await EndFixture(LandShape(canJoin: .leavesAnswer))
        let kinds = EventLog()
        throwing.core.keeperBehavior.flowReads?.attemptReplies.register(KindCredit(token: 7, kinds))
        throwing.core.post(guaranteed: EndFixture.message("p1", "c1", 1, token: 7))
        #expect(await kinds.waitFor("join \(Join.landClosed)"), "\(kinds.events)")
        await throwing.keeper.forceShutdown()
    }

    /// Every reason the router tells apart, from the land's own CanJoin.
    @Test("a CanJoin that throws: the join gets the reason the router reads")
    func refusalReasons() async throws {
        for (shape, answer) in [(CanJoinShape.banned, Join.refused(.join(.banned))), (.otherError, .refused(.other("LandsOwnError()"))), (.cancelled, .refused(.cancelled("CancellationError()"))),
                                (.wrappedCancel, .refused(.cancelled("Resolver 'R' failed: CancellationError()")))] {
            let f = try await EndFixture(LandShape(canJoin: shape))
            f.mailJoin("p1", "c1", 1, token: 7)
            #expect(await f.replies.waitFor { $0.count == 2 })
            #expect(f.replies.events == ["7 accepted", "7 \(answer)"])
            #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty })
            await f.keeper.forceShutdown()
        }
    }

    @Test("a mailed join to a full land is refused roomIsFull, and an older router attempt is stale")
    func fullAndStale() async throws {
        let f = try await EndFixture(LandShape(maxPlayers: 1))
        f.mailJoin("p1", "c1", 1, routerAttempt: 5, token: 7)
        #expect(await f.replies.waitFor { $0.count == 2 })
        f.mailJoin("p2", "c2", 2, routerAttempt: 6, token: 8)
        #expect(await f.replies.waitFor("8 \(Join.refused(.join(.roomIsFull)))"))
        f.mailJoin("p1", "c3", 3, routerAttempt: 4, token: 9)
        #expect(await f.replies.waitFor("9 stale"))
        #expect(!f.replies.events.contains("9 accepted"))
        #expect(await f.log() == ["join p1 c1"])
        await f.keeper.forceShutdown()
    }

    /// The takeover gate: a mailed rejoin waits for the old entry's leave.
    @Test("a mailed takeover waits for the old entry's OnLeave, then joins")
    func takesOver() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(leave: .resolver), gate: gate)
        f.mailJoin("p1", "c1", 1, token: 7)
        #expect(await f.replies.waitFor { $0.count == 2 })
        f.mailJoin("p1", "c2", 2, token: 8)
        try #require(await gate.waitForArrivals(1))
        #expect(f.replies.events.last == "8 accepted", "answered before the old entry left")
        gate.open()
        #expect(await f.replies.waitFor { $0.count == 4 })
        let g = try #require(await f.generation(of: "p1"))
        #expect(f.replies.events.last == "8 \(Join.inserted(g, admitted: false))")
        #expect(await f.log() == ["join p1 c1", "leave p1 c1", "join p1 c2"])
        await f.keeper.forceShutdown()
    }

    /// k3, k4 and j3 with both halves of the conversation as mail: each is answered, once.
    @Test("an attempt's end voids its mailed join wherever it waits", arguments: ["resolvers", "takeover", "tick"])
    func endWhileWaiting(place: String) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let shape = switch place {
        case "resolvers": LandShape(joinResolver: true)
        case "takeover": LandShape(leave: .resolver)
        default: LandShape(tick: true)
        }
        let f = try await EndFixture(shape, gate: gate)
        if place == "takeover" {
            f.mailJoin("p1", "c1", 1, token: 6)
            #expect(await f.replies.waitFor { $0.count == 2 })
        }
        let before = f.replies.events.count
        f.mailJoin("p1", "c2", 2, token: 7)
        if place == "tick" { try #require(await f.reached { $0.pendingItems.count == 1 }) } else { try #require(await gate.waitForArrivals(1)) }
        f.end("p1", "c2", 2, token: 8)
        #expect(await f.replies.waitFor { $0.count == before + 4 })
        gate.open()
        if place == "tick" { await f.tick() }
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        let answers = f.replies.events.dropFirst(before)
        #expect(answers.filter { $0.hasPrefix("7 ") } == ["7 accepted", "7 \(Join.landClosed)"])
        #expect(answers.filter { $0.hasPrefix("8 ") } == ["8 accepted", "8 voided"])
        #expect(answers.count == 4)
        #expect(await f.log() == (place == "takeover" ? ["join p1 c1", "leave p1 c1"] : []))
        #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty && $0.membership.rejoinReservations.isEmpty })
        await f.keeper.forceShutdown()
    }

    /// The land's end at the places a join waits: its resolvers, the takeover gate, its tick.
    @Test("a stop answers a mailed join that still waits, once", arguments: ["resolvers", "takeover", "tick"])
    func stopWhileWaiting(place: String) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let shape = switch place {
        case "resolvers": LandShape(joinResolver: true)
        case "takeover": LandShape(leave: .resolver)
        default: LandShape(tick: true)
        }
        let f = try await EndFixture(shape, gate: gate)
        if place == "takeover" {
            f.mailJoin("p1", "c1", 1, token: 6)
            #expect(await f.replies.waitFor { $0.count == 2 })
        }
        let before = f.replies.events.count
        f.mailJoin("p1", "c2", 2, token: 7)
        if place == "tick" { try #require(await f.reached { $0.pendingItems.count == 1 }) } else { try #require(await gate.waitForArrivals(1)) }
        #expect(await withinHangBound { await f.keeper.forceShutdown() })
        #expect(await f.replies.waitFor { $0.count == before + 2 })
        #expect(Array(f.replies.events.dropFirst(before)) == ["7 accepted", place == "tick" ? "7 replierEnded ended" : "7 landClosed"])
        #expect(f.counts.held == 0)
        #expect(await !f.log().contains("join p1 c2"))
    }

    /// The failure at the same places. A failed land's steps owe nothing, so the table's teardown
    /// answers for the join (1c's row D2 reads that reply).
    @Test("a land that fails while a mailed join waits answers it, once", arguments: ["resolvers", "takeover", "tick"])
    func failsWhileWaiting(place: String) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let shape = switch place {
        case "resolvers": LandShape(joinResolver: true)
        case "takeover": LandShape(leave: .resolver)
        default: LandShape(tick: true)
        }
        let f = try await EndFixture(shape, gate: gate)
        if place == "takeover" {
            f.mailJoin("p1", "c1", 1, token: 6)
            #expect(await f.replies.waitFor { $0.count == 2 })
        }
        let before = f.replies.events.count
        f.mailJoin("p1", "c2", 2, token: 7)
        if place == "tick" { try #require(await f.reached { $0.pendingItems.count == 1 }) } else { try #require(await gate.waitForArrivals(1)) }
        f.keeper.notePendingFailure(LandFailure(kind: .keeperReentry, detail: "the row's failure", position: LandFailurePosition(stage: .input)))
        #expect(await f.replies.waitFor { $0.count == before + 2 })
        #expect(await withinHangBound { await f.keeper.waitUntilDrained() })
        #expect(Array(f.replies.events.dropFirst(before)) == ["7 accepted", "7 replierEnded teardown"])
        #expect(f.counts.held == 0)
        #expect(await !f.log().contains("join p1 c2"))
    }

    /// The land lives on after a detach, so a mailed join must not enter behind its answer: the
    /// player would have no session, and keep the land from emptying. Mutants: the detach ends no
    /// join; a join behind the detach begins.
    @Test("a detach ends the mailed joins that wait, and one posted later begins nothing; a called join goes on")
    func detachEndsMailedJoins() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(joinResolver: true), gate: gate)
        f.mailJoin("p1", "c1", 1, token: 7)
        try #require(await gate.waitForArrivals(1))
        let called = f.beginJoin("p2", "c2", 2)
        try #require(await gate.waitForArrivals(2))
        await f.keeper.detachTransport()
        #expect(await f.replies.waitFor { $0.count == 2 })
        f.mailJoin("p3", "c3", 3, token: 8)
        #expect(await f.replies.waitFor { $0.count == 3 })
        gate.open()
        #expect(await EndFixture.answer(called) == "joined")
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(f.replies.events == ["7 accepted", "7 \(Join.landClosed)", "8 replierEnded teardown"])
        #expect(await f.log() == ["join p2 c2"])
        #expect(await f.core.readModelForTesting {
            $0.players.keys.map(\.rawValue) == ["p2"] && $0.membership.joinAttempts.isEmpty && $0.membership.rejoinReservations.isEmpty
        })
        #expect(f.counts == .init())
        await f.keeper.forceShutdown()
    }

    /// k12. The side rows are keyed by the attempt, so the two entrances don't share one.
    @Test("k12: a mailed join and a called one for one player: the newer wins, each answered once", arguments: [true, false])
    func bothEntrances(mailFirst: Bool) async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(joinResolver: true), gate: gate)
        var called: Task<String, Never>?
        if mailFirst { f.mailJoin("p1", "c1", 1, token: 7) } else { called = f.beginJoin("p1", "c1", 1) }
        try #require(await gate.waitForArrivals(1))
        if mailFirst { called = f.beginJoin("p1", "c2", 2) } else { f.mailJoin("p1", "c2", 2, token: 7) }
        try #require(await gate.waitForArrivals(2))
        gate.open()
        let call = await EndFixture.answer(try #require(called))
        try #require(await f.replies.waitFor { $0.count == 2 })
        let g = try #require(await f.generation(of: "p1"))
        #expect(call == (mailFirst ? "joined" : "\(JoinError.superseded)"))
        #expect(f.replies.events == ["7 accepted", mailFirst ? "7 \(Join.refused(.join(.superseded)))" : "7 \(Join.inserted(g, admitted: false))"])
        #expect(await f.log() == ["join p1 c2"])
        await f.keeper.forceShutdown()
    }

    /// q3-6. A join and its end posted back to back: the end can't overtake it. Mutant: an end taken
    /// as mail steps at once, before the join queued behind `.land`.
    @Test("q3-6: an end posted right behind its join finds the join")
    func endBehindItsJoin() async throws {
        let gate = TestGate()
        defer { gate.open() }
        let f = try await EndFixture(LandShape(joinResolver: true), gate: gate)
        let table = f.core.keeperBehavior.flowReads?.attemptReplies
        table?.register(RecordedCredit(7, f.replies))
        table?.register(RecordedCredit(8, f.replies))
        await f.core.postInOneSegment([
            EndFixture.message("p1", "c1", 1, token: 7),
            .ended(KeeperAttemptEnd(match: .attempt(EndFixture.attempt("c1", 1)), reason: .timedOut, player: PlayerID("p1"),
                                    clientID: ClientID("c1"), sessionID: SessionID("s-c1")), token: 8),
        ])
        #expect(await f.replies.waitFor { $0.count == 4 })
        #expect(f.replies.events.first == "7 accepted")
        #expect(f.replies.events.filter { $0.hasPrefix("7 ") } == ["7 accepted", "7 \(Join.landClosed)"])
        #expect(f.replies.events.filter { $0.hasPrefix("8 ") } == ["8 accepted", "8 voided"])
        #expect(await f.core.readModelForTesting { $0.players.isEmpty && $0.membership.joinAttempts.isEmpty })
        gate.open()
        await f.keeper.forceShutdown()
    }

    @Test("a mailed join after the land ended is answered by the table")
    func afterTheEnd() async throws {
        let f = try await EndFixture()
        await f.keeper.forceShutdown()
        await f.keeper.waitUntilDrained()
        f.mailJoin("p1", "c1", 1, token: 7)
        #expect(f.replies.events == ["7 replierEnded teardown"])
    }

    /// Row 5a′ of #1746: the session ends while its join's insert is still in its step, seen here
    /// from the transport's admission. The end steps behind the join and leaves its entry.
    @Test("an end posted from the insert's own step leaves the entry that step inserted")
    func endDuringTheInsert() async throws {
        let port = AdmittingPort()
        let f = try await EndFixture(transport: port)
        port.onAdmit.withLock { $0 = { f.end("p1", "c1", 1, token: 8) } }
        f.mailJoin("p1", "c1", 1, admits: true, token: 7)
        #expect(await f.replies.waitFor { $0.count == 4 })
        let inserted = f.replies.events.compactMap { $0.hasPrefix("7 inserted(") ? $0 : nil }
        #expect(inserted.count == 1 && inserted[0].hasSuffix("admitted: true)"), "\(f.replies.events)")
        #expect(f.replies.events.last?.hasPrefix("8 leftEntry(") == true, "\(f.replies.events)")
        #expect(await f.log() == ["join p1 c1", "leave p1 c1"])
        port.onAdmit.withLock { $0 = nil }
        await f.keeper.forceShutdown()
    }

    /// Row 5c. Mutant: the answer names no entry (`landClosed`), so the adapter never undoes the
    /// admission.
    @Test("a land that fails after the admission tells the join which entry to undo; one not admitted gets landClosed", arguments: [true, false])
    func failsAfterTheAdmission(admits: Bool) async throws {
        let port = AdmittingPort(admits: admits)
        let f = try await EndFixture(transport: port)
        let keeper = f.keeper
        port.onAdmit.withLock { $0 = {
            keeper.notePendingFailure(LandFailure(kind: .keeperReentry, detail: "the row's failure", position: LandFailurePosition(stage: .input)))
        } }
        f.mailJoin("p1", "c1", 1, admits: true, token: 7)
        #expect(await f.replies.waitFor { $0.count == 2 })
        let entry = try #require(port.entries.withLock { $0["p1"] })
        #expect(f.replies.events.last == "7 \(admits ? Join.failedAfterAdmission(entry, .join(.landShuttingDown)) : .landClosed)")
        port.onAdmit.withLock { $0 = nil }
        #expect(await withinHangBound { await f.keeper.waitUntilDrained() })
        #expect(f.replies.events.count == 2)
    }

    /// Two joins applied by one tick; the second's admission fails the land. The first was already
    /// decided, and isn't told a success. Mutant: a mailed join's answer ignores that the turn
    /// closed the land; the first gets `inserted`.
    @Test("a join decided earlier in the turn that fails the land isn't told it's in", arguments: [true, false])
    func failsLaterInTheSameTurn(admits: Bool) async throws {
        let port = AdmittingPort(admits: admits), calls = EventLog()
        let f = try await EndFixture(LandShape(tick: true), transport: port)
        let keeper = f.keeper
        port.onAdmit.withLock { $0 = {
            calls.append("admit")
            guard calls.events.count == 2 else { return }
            keeper.notePendingFailure(LandFailure(kind: .keeperReentry, detail: "the row's failure", position: LandFailurePosition(stage: .input)))
        } }
        f.mailJoin("p1", "c1", 1, admits: true, token: 7)
        f.mailJoin("p2", "c2", 2, admits: true, token: 8)
        try #require(await f.reached { $0.pendingItems.count == 2 })
        await f.tick()
        #expect(await f.replies.waitFor { $0.count == 4 }, "\(f.replies.events)")
        let entries = port.entries.withLock { $0 }
        let first = try #require(entries["p1"]), second = try #require(entries["p2"])
        #expect(first != second)
        for (token, entry) in [(7, first), (8, second)] {
            let answer = f.replies.events.last { $0.hasPrefix("\(token) ") }
            #expect(answer == "\(token) \(admits ? Join.failedAfterAdmission(entry, .join(.landShuttingDown)) : .landClosed)")
        }
        port.onAdmit.withLock { $0 = nil }
        #expect(await withinHangBound { await f.keeper.waitUntilDrained() })
        #expect(f.replies.events.count == 4)
    }

    /// The gate G-J: past the core's 64 releases in a batch.
    @Test("G-J: 100 joins posted at once are taken in post order, and a CanJoin that denies every tenth still answers those denied")
    func aHundredJoins() async throws {
        let f = try await EndFixture(LandShape(canJoin: .everyTenth))
        let table = f.core.keeperBehavior.flowReads?.attemptReplies
        for i in 0 ..< 100 { table?.register(RecordedCredit(UInt64(i), f.replies)) }
        await f.core.postInOneSegment((0 ..< 100).map { EndFixture.message("p\($0)", "c\($0)", UInt64($0), token: UInt64($0)) })
        #expect(await f.replies.waitFor { $0.count(where: { !$0.hasSuffix("accepted") }) == 100 })
        #expect(f.replies.events.count(where: { $0.contains("denied") }) == 10)
        #expect(f.replies.events.count(where: { $0.contains("inserted") }) == 90)
        #expect(await f.log() == (0 ..< 100).filter { $0 % 10 != 0 }.map { "join p\($0) c\($0)" })
        #expect(f.counts == .init())
        await f.keeper.forceShutdown()
    }
}

/// Records which half of the reply type a reply is.
private final class KindCredit: ReplyCredit<KeeperAttemptReply>, @unchecked Sendable {
    let log: EventLog
    init(token: UInt64, _ log: EventLog) { self.log = log; super.init(token: token) }
    override func accept() {}
    override func post(_ reply: KeeperAttemptReply) {
        switch reply {
        case let .join(join): log.append("join \(join)")
        case let .end(end): log.append("end \(end)")
        case let .replierEnded(end): log.append("replierEnded \(end)")
        }
    }
    override func cancel() {}
}

/// A transport that answers the join's admission in its step, and calls `onAdmit` first.
private final class AdmittingPort: LandKeeperTransport, Sendable {
    let admits: Bool
    /// The generation each player was offered under.
    let entries = Mutex<[String: Epoch]>([:])
    let onAdmit = Mutex<(@Sendable () -> Void)?>(nil)
    init(admits: Bool = true) { self.admits = admits }

    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        entries.withLock { $0[playerID.rawValue] = entryGeneration }
        onAdmit.withLock { $0 }?()
        return InStepJoinAdmission(admits ? .admitted : .notAdmitted)
    }
    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S, events: [InTurnServerEvent], includeSync: Bool, recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput { InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested) }
    func waitForWriterDrainForInTurnSync() async {}
}
