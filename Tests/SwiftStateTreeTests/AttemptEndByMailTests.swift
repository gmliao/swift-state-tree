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

@StateNodeBuilder
private struct EndState: StateNodeProtocol {
    @Sync(.broadcast) var log: [String] = []
}

private enum LeaveShape: String, CaseIterable, Sendable { case none, plain, resolver }

private struct LandShape: Sendable {
    var tick = false
    var leave = LeaveShape.plain
    var joinResolver = false
}

private func makeEndLand(_ shape: LandShape) -> LandDefinition<EndState> {
    Land("attempt-end", using: EndState.self) {
        Rules {
            if shape.joinResolver {
                OnJoin(resolvers: EndJoinResolver.self) { state, _, ctx in
                    state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)")
                }
            } else {
                OnJoin { (state: inout EndState, ctx: LandContext) in state.log.append("join \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            }
            if shape.leave == .plain {
                OnLeave { (state: inout EndState, ctx: LandContext) in state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            }
            if shape.leave == .resolver {
                OnLeave(resolvers: EndLeaveResolver.self) { state, _, ctx in state.log.append("leave \(ctx.playerID.rawValue) \(ctx.clientID.rawValue)") }
            }
        }
        if shape.tick {
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
    }
}

/// A reply credit that records what happens to it, in place of the adapter's mailbox.
private final class RecordedCredit: ReplyCredit<KeeperAttemptReply>, @unchecked Sendable {
    let token: UInt64, log: EventLog
    init(_ token: UInt64, _ log: EventLog) { self.token = token; self.log = log; super.init() }
    override func accept() { log.append("\(token) accepted") }
    override func post(_ reply: KeeperAttemptReply) {
        switch reply {
        case let .end(end): log.append("\(token) \(end)")
        case let .join(join): log.append("\(token) unexpected \(join)")
        case let .replierEnded(end): log.append("\(token) replierEnded \(end)")
        }
    }
    override func cancel() { log.append("\(token) cancelled") }
}

/// A live keeper, joins named by an attempt, and ends by mail.
private struct EndFixture {
    let keeper: LandKeeper<EndState>
    let core: LiveLandTurns
    let shape: LandShape
    let replies = EventLog()

    /// `gate` holds the land's resolvers.
    init(_ shape: LandShape = LandShape(), records: Bool = false, gate: TestGate? = nil) async throws {
        self.shape = shape
        let landID = "attempt-end:\(UUID().uuidString)"
        if let gate { EndGates.set(gate, "join \(landID)"); EndGates.set(gate, "leave \(landID)") }
        keeper = LandKeeper<EndState>( // keeper-entry: allow the rows post the attempt's end to the core, which no harness call does
            definition: makeEndLand(shape), initialState: EndState(), enableLiveStateHashRecording: records, autoStartLoops: false,
            landID: landID)
        await keeper.awaitInitialization()
        core = try #require(keeper.liveTurns)
    }

    static func attempt(_ client: String, _ startKey: UInt64) -> KeeperAttemptID { KeeperAttemptID(sessionID: SessionID("s-\(client)"), startKey: startKey) }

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
        core.keeperBehavior.flowReads?.attemptReplies.register(token, RecordedCredit(token, replies))
        core.post(guaranteed: .ended(KeeperAttemptEnd(
            match: match, reason: .sessionEnded, player: PlayerID(player), clientID: ClientID(client),
            sessionID: SessionID("s-\(client)"), token: token)))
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
        core.keeperBehavior.flowReads?.attemptReplies.register(7, RecordedCredit(7, replies))
        core.post(guaranteed: .ended(KeeperAttemptEnd(
            match: .attempt(EndFixture.attempt("c1", 1)), reason: .timedOut, player: PlayerID("p1"), clientID: ClientID("c1"),
            sessionID: SessionID("s-c1"), token: 7)))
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
    @Test("k13: the core's end leaves an applied leave to its record, and answers a pending one landClosed")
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
