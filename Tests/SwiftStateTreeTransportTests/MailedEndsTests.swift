// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` A2, A6): the ends of an attempt
// or a member, over the whole mail path. The fixture is `MailedJoinPathTests`'.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import Testing

extension MailPath {
    /// Holds `session`'s OnLeave resolver, or its OnJoin's.
    func hold(leaveOf session: String) -> TestGate {
        let gate = TestGate()
        LeaveGates.set(gate, "\(landID) \(session)")
        return gate
    }

    func hold(joinOf session: String) -> TestGate {
        let gate = TestGate()
        LeaveGates.set(gate, "join \(landID) \(session)")
        return gate
    }

    /// The session's disconnect: whether its leave ran to its result.
    func disconnect(_ session: String) async -> Bool {
        await adapter.disconnectRanToResult(sessionID: SessionID(session), clientID: ClientID("c-\(session)"))
    }

    func disconnectBounded(_ session: String) async -> String {
        guard case .finished(.success(let ran)) = await raceDeadline(.seconds(10), { await disconnect(session) }) else { return "never returned" }
        return ran ? "ran" : "cut"
    }

    /// Takes the adapter's mail, what that sent to the keeper, and the keeper's replies to it.
    func deliverMail() async {
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await keeper.testPort.settle(within: .seconds(10)) == .settled)
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
    }

    var log: [String] { get async { await keeper.currentState().log } }

    /// Takes the flip's resolved waiter of a direct caller's join, as its `awaitJoined` does. It outlives
    /// the disconnect in both channels until its caller asks; the router drops a routed one itself.
    func takeFlipWaiter(_ session: String) async { try? await adapter.awaitJoined(sessionID: SessionID(session)) }

    /// What `isEmpty` reads, for a failure's text.
    var left: String {
        get async {
            let port = AdapterTestPort(adapter: adapter), slots = await adapter.sessionsRead { $0.playerToSlot.count }
            return "\(await leftovers); tables \(await adapter.joinHostTablesForTesting()); transfers \(await port.disconnectTransfers); callers \(await adapter.openDisconnects); slots \(slots)"
        }
    }

    /// Nothing of any session is left: both records, the host's tables, the disconnects, the marks and
    /// the players' slots.
    func isEmpty() async -> Bool {
        let records = await leftovers, tables = await adapter.joinHostTablesForTesting()
        let transfers = await AdapterTestPort(adapter: adapter).disconnectTransfers, slots = await adapter.openDisconnects
        let clean = await adapter.sessionsRead { $0.endedBeforeAdmission.isEmpty && $0.playerToSlot.isEmpty }
        return clean && records == "attempts 0, joining 0, records []" && tables == "" && transfers == 0 && slots == 0
    }
}

private extension TransportAdapter {
    /// Disconnect callers with no answer yet.
    var openDisconnects: Int { disconnectSlots.values.count { $0.result == nil } } // unordered: count-contains
}

@Suite("#546 1c-2: an end over the mail path", .timeLimit(.minutes(2)))
struct MailedEndsTests {
    /// Mutant: the caller is answered at the commit.
    @Test("1a: a member's disconnect unbinds it at once, and returns after its one OnLeave")
    func memberDisconnects() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        let gate = f.hold(leaveOf: "s1")
        defer { gate.open() }
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await gate.waitForArrivals(1))
        // Decided, not answered: its E's OnLeave is held.
        await AdapterTestPort(adapter: f.adapter).waitForDisconnectsDecided(1)
        #expect(await !f.adapter.isJoined(sessionID: SessionID("s1")))
        #expect(await f.adapter.openDisconnects == 1, "the caller was answered before the leave's result")
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } != nil, "the player was cleared before the leave's result")
        gate.open()
        #expect(await ended.value == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } == nil)
        #expect(await f.adapter.sessionsRemovedByHost == 0)
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        // A second disconnect finds nothing to wait for.
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        await f.keeper.forceShutdown()
    }

    /// The join is still in OnJoin's resolver, not inserted. Mutant: the disconnect ends the members only.
    @Test("1b: a disconnect during the join voids it: one answer, nobody joined or left")
    func disconnectDuringTheJoin() async throws {
        let f = await MailPath(channel: .mail, resolvesJoins: true)
        let gate = f.hold(joinOf: "s1")
        defer { gate.open() }
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await join.value == "nil")
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.log == [])
        #expect(await f.isEmpty())
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } == nil)
        await f.keeper.forceShutdown()
    }

    #if DEBUG
    /// 5a, as the keeper runs it: the end waits in its mailbox behind more mail than one entry takes
    /// when OnJoin's resolver returns. The step of that result takes the whole mailbox (for a
    /// failure's note), so the end still steps before the insert, and voids the join. So does a join with
    /// no resolver, taken in one wake with 200 mails and its end behind it (tried once). That an
    /// admission refuses an ended attempt, whatever the order, is `noAdmissionAfterTheEnd`'s.
    @Test("1b: an end behind 200 mails still comes before the insert")
    func disconnectBehindMuchMail() async throws {
        let f = await MailPath(channel: .mail, resolvesJoins: true)
        let gate = f.hold(joinOf: "s1"), wake = TestGate()
        defer { gate.open(); wake.open() }
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        try #require(await f.keeper.holdMailboxWakes(wake))
        await f.adapter.postJunkEnds(200, to: f.keeper)
        let ended = Task { await f.disconnectBounded("s1") }
        await AdapterTestPort(adapter: f.adapter).observeLeaveSettle { $0.decided == 1 }
        #expect(wake.arrivalCount == 1 && !wake.isOpened, "control: the keeper's wake isn't held")
        #expect(await f.adapter.openDisconnects == 1, "control: the end was taken already")
        gate.open()
        #expect(await ended.value == "ran")
        #expect(await join.value == "nil")
        #expect(await f.adapter.inTurnAdmissionCountForTesting == 0)
        #expect(await f.log == [])
        wake.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.isEmpty())
        await f.keeper.forceShutdown()
    }
    #endif

    #if DEBUG
    /// The second join of a session that is a member is refused by the keeper, so it is in flight
    /// only until the keeper takes it. Mutant: the disconnect waits for the first end only.
    @Test("1d: a member with a second join in flight: two ends, and the disconnect waits for both")
    func memberWithASecondJoin() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        let leave = f.hold(leaveOf: "s1"), wake = TestGate()
        defer { leave.open(); wake.open() }
        try #require(await f.keeper.holdMailboxWakes(wake))
        let second = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await wake.waitForArrivals(1))
        let ended = Task { await f.disconnectBounded("s1") }
        let port = AdapterTestPort(adapter: f.adapter)
        await port.observeLeaveSettle { $0.decided == 1 }
        #expect(await f.adapter.sessionsRead { $0.attempts.endTokens(of: SessionID("s1")).count } == 2)
        wake.open()
        #expect(await second.value == "nil", "the refused join is answered after its own end")
        try #require(await leave.waitForArrivals(1))
        await port.waitForDisconnectsDecided(1)
        #expect(await f.adapter.openDisconnects == 1, "answered with the member's leave still running")
        leave.open()
        #expect(await ended.value == "ran")
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        #expect(await f.log == ["join p1", "leave p1"])
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        #expect(await f.adapter.openDisconnects == 0)
        await f.keeper.forceShutdown()
    }
    #endif

    /// The land's end answers the disconnect in both modes, before the keeper's `landClosed` can.
    @Test("5c: a leave the closing land cuts is told so, as by calls", arguments: [MembershipChannel.calls, .mail])
    func keeperClosesDuringTheLeave(channel: MembershipChannel) async throws {
        let f = await MailPath(channel: channel)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        let gate = f.hold(leaveOf: "s1")
        defer { gate.open() }
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await gate.waitForArrivals(1))
        await f.keeper.forceShutdown()
        #expect(await ended.value == "cut")
        #expect(await f.adapter.openDisconnects == 0)
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } == nil)
    }

    /// Its failure is the land's log line, not the disconnect's; the keeper has the player gone.
    @Test("a leave whose OnLeave resolver throws ran to its result, as by calls", arguments: [MembershipChannel.calls, .mail])
    func failingLeave(channel: MembershipChannel) async throws {
        let f = await MailPath(channel: channel)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        LeaveGates.fail("\(f.landID) s1")
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } == nil)
        await f.keeper.forceShutdown()
    }

    /// Mutant: the mail-mode disconnect takes the land lane.
    @Test("1e: another session's held OnLeave doesn't delay a disconnect")
    func heldLeaveDelaysNoOther() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        #expect(await f.joinBounded("p2", session: "s2").hasPrefix("joined"))
        let gate = f.hold(leaveOf: "s1")
        defer { gate.open() }
        let first = Task { await f.disconnectBounded("s1") }
        try #require(await gate.waitForArrivals(1))
        #expect(await f.adapter.membershipLanesForTesting().allFree)
        #expect(await f.disconnectBounded("s2") == "ran")
        #expect(await f.log == ["join p1", "join p2", "leave p2"])
        gate.open()
        #expect(await first.value == "ran")
        #expect(await f.log == ["join p1", "join p2", "leave p2", "leave p1"])
        await f.keeper.forceShutdown()
    }

    /// Mutant: `detach` doesn't compare the generation.
    @Test("1f: an older connection's disconnect ends nothing")
    func olderConnection() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1", generation: 2).hasPrefix("joined"))
        await f.adapter.onDisconnect(sessionID: SessionID("s1"), clientID: ClientID("c-s1"), generation: 1)
        #expect(await f.adapter.isJoined(sessionID: SessionID("s1")))
        #expect(await f.leftovers == "attempts 0, joining 0, records [\"member\"]")
        await f.adapter.onDisconnect(sessionID: SessionID("s1"), clientID: ClientID("c-s1"), generation: 2)
        #expect(await f.log == ["join p1", "leave p1"])
        await f.keeper.forceShutdown()
    }

    /// D1, D3 and the abandoned land, whose keeper never answers: the caller is told the leave was
    /// cut, in the step that ends the land. Mutant: the abandoned form keeps the disconnect waiting.
    @Test("a disconnect that waits for its leave when the land ends or fails is answered at once, as cut", arguments: LandEnding.allCases)
    func landEndsDuringTheLeave(ending: LandEnding) async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        let gate = f.hold(leaveOf: "s1")
        defer { gate.open() }
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await gate.waitForArrivals(1))
        await ending.end(f.adapter)
        #expect(await ended.value == "cut")
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } == nil, "the player outlived the land")
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        // One that comes later ends its session and waits for nobody.
        #expect(await f.disconnectBounded("s1") == "cut")
        gate.open()
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        _ = await f.adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await f.adapter.sessionsRead { $0.attempts.counts.lateReplies } == 1)
        await f.keeper.forceShutdown()
    }

    /// r8. The keeper decides: the second join waits there for the first entry's leave. Calls mode
    /// makes it wait on the session's lane. Mutant: the adapter refuses a start while an end is out.
    @Test("r8: a join sent while the session's old entry is leaving is admitted after the leave", arguments: [MembershipChannel.calls, .mail])
    func joinsAgainDuringTheLeave(channel: MembershipChannel) async throws {
        let f = await MailPath(channel: channel)
        #expect(await f.joinBounded("p1", session: "s1", generation: 1).hasPrefix("joined"))
        let gate = f.hold(leaveOf: "s1")
        defer { gate.open() }
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await gate.waitForArrivals(1))
        let again = Task { await f.joinBounded("p1", session: "s1", generation: 2) }
        #expect(await f.log == ["join p1"])
        gate.open()
        #expect(await ended.value == "ran")
        #expect(await again.value.hasPrefix("joined p1 s1"))
        #expect(await f.log == ["join p1", "leave p1", "join p1"])
        #expect(await f.adapter.isJoined(sessionID: SessionID("s1")))
        await f.keeper.forceShutdown()
    }

    /// G-J and r7's load: more joins, then more ends, than one release batch (64) or one entry's
    /// mail (8). No bound per call: on a loaded machine the 100 take more than 10 s, and the suite's
    /// limit ends a hang. Mutant: a post is dropped.
    @Test("100 joins at once, then 100 disconnects at once: each is answered, each player joins and leaves once")
    func manyAtOnce() async throws {
        let f = await MailPath(channel: .mail)
        let answers = await withTaskGroup(of: String.self) { group in
            for n in 0 ..< 100 { group.addTask { await f.join("p\(n)", session: "s\(n)") } }
            return await group.reduce(into: [String: Int]()) { $0[$1.hasPrefix("joined") ? "joined" : $1, default: 0] += 1 }
        }
        #expect(answers == ["joined": 100])
        #expect(await FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter)).settle().isSettled)
        let ran = await withTaskGroup(of: Bool.self) { group in
            for n in 0 ..< 100 { group.addTask { await f.disconnect("s\(n)") } }
            return await group.reduce(into: 0) { if $1 { $0 += 1 } }
        }
        #expect(ran == 100)
        let log = await f.log
        #expect(log.count == 200)
        #expect(Set(log).count == 200, "a player joined or left twice")
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        #expect(await f.adapter.openDisconnects == 0)
        #expect(await f.adapter.sessionsRead { $0.attempts.counts.lateReplies } == 0)
        await f.keeper.forceShutdown()
    }

    #if DEBUG
    // MARK: the keeper's hold points, by both entrances

    /// Mutant: the mail passes no hold; the gate is never reached by mail.
    @Test("the keeper's .join and .leave hold a routed join and its disconnect in both modes", arguments: [MembershipChannel.calls, .mail])
    func keeperHoldsBothEntrances(channel: MembershipChannel) async throws {
        let f = await MailPath(channel: channel)
        let join = TestGate(), leave = TestGate()
        defer { join.open(); leave.open() }
        await f.keeper.installHolds(HoldRegistry<LandKeeperHoldPoint>().on(.join) { await join.arrive() }.on(.leave) { await leave.arrive() }.hook)
        let joining = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await join.waitForArrivals(1), "the join never held")
        #expect(await f.log == [])
        join.open()
        #expect(await joining.value.hasPrefix("joined"))
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await leave.waitForArrivals(1), "the leave never held")
        #expect(await f.log == ["join p1"])
        leave.open()
        #expect(await ended.value == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        #expect(join.arrivalCount == 1 && leave.arrivalCount == 1)
        await f.keeper.forceShutdown()
    }

    /// The adapter counts a held mail as on its way: its reply is owed from the post's step on. Mutant:
    /// the count is taken where the mail reaches the mailbox.
    @Test("mail held at .join keeps the adapter's settle open until it is taken and answered")
    func heldMailKeepsTheSettleOpen() async throws {
        let f = await MailPath(channel: .mail)
        let gate = TestGate(), port = AdapterTestPort(adapter: f.adapter)
        defer { gate.open() }
        #expect(await port.settleNow == .settled, "control")
        await f.keeper.installHolds(HoldRegistry.at(.join) { await gate.arrive() })
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled, "control: the keeper has the join")
        #expect(await port.settleNow == nil)
        gate.open()
        #expect(await join.value.hasPrefix("joined"))
        #expect(await FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter)).settle().isSettled)
        await f.keeper.forceShutdown()
    }

    /// Two sessions' joins, the first held. In production both are in one mailbox, in the order the
    /// adapter posted them, so the second can't pass. Mutant: one chain per session; it reaches the hold.
    @Test("mail posted behind a held join waits behind it, another session's too")
    func heldMailKeepsThePostsOrder() async throws {
        let f = await MailPath(channel: .mail)
        let gate = TestGate(), port = AdapterTestPort(adapter: f.adapter)
        defer { gate.open() }
        await f.keeper.installHolds(HoldRegistry.at(.join) { await gate.arrive() })
        let first = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        let posted = await port.attemptRequestsMade
        let second = Task { await f.joinBounded("p2", session: "s2") }
        try #require(await pollUntil { await port.attemptRequestsMade == posted + 1 }) // wall-clock: the count has no event to wait on
        #expect(await !gate.waitForArrivals(2, within: .milliseconds(200)), "the second join passed the first") // wall-clock: a slow machine can only miss the mutant, never fail the row
        gate.open()
        #expect(await first.value.hasPrefix("joined"))
        #expect(await second.value.hasPrefix("joined"))
        #expect(await f.log == ["join p1", "join p2"])
        await f.keeper.forceShutdown()
    }

    /// The end is posted while its join is held. Mutant: the end isn't kept behind it; it finds
    /// nothing, and the join then lets in a session that is gone.
    @Test("an end posted while its join is held stays behind it")
    func endStaysBehindItsHeldJoin() async throws {
        let f = await MailPath(channel: .mail)
        let gate = TestGate()
        defer { gate.open() }
        await f.keeper.installHolds(HoldRegistry.at(.join) { await gate.arrive() })
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        let ended = Task { await f.disconnectBounded("s1") }
        await AdapterTestPort(adapter: f.adapter).observeLeaveSettle { $0.decided == 1 }
        #expect(await f.adapter.openDisconnects == 1, "the end overtook its join")
        gate.open()
        #expect(await ended.value == "ran")
        #expect(await join.value == "nil")
        // Whether the join inserts before its end is taken is the keeper's; nobody stays either way.
        let log = await f.log
        #expect(log == [] || log == ["join p1", "leave p1"], "\(log)")
        #expect(await f.isEmpty())
        await f.keeper.forceShutdown()
    }
    #endif

    // MARK: r7, a settle over both cores

    #if DEBUG
    /// Mutant: the adapter's settle ignores the requests on their way.
    @Test("r7: a join the keeper hasn't taken keeps the adapter's settle open")
    func requestOnItsWay() async throws {
        let f = await MailPath(channel: .mail)
        let wake = TestGate(), port = AdapterTestPort(adapter: f.adapter)
        defer { wake.open() }
        #expect(await port.settleNow == .settled, "control")
        try #require(await f.keeper.holdMailboxWakes(wake))
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await wake.waitForArrivals(1))
        #expect(await port.settleNow == nil)
        wake.open()
        #expect(await join.value.hasPrefix("joined"))
        #expect(await FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter)).settle().isSettled)
        await f.keeper.forceShutdown()
    }
    #endif

    /// The join is posted after the settle's last look at the keeper, which then runs OnJoin's
    /// resolver. A mailed join is no host work of the adapter's, so only its token tells. Mutant: the
    /// pass doesn't compare the requests made.
    @Test("r7: a request that crosses between the two cores' reads takes another pass")
    func requestCrossesTheReads() async throws {
        let f = await MailPath(channel: .mail, resolvesJoins: true)
        let gate = f.hold(joinOf: "s1"), settled = TestGate()
        defer { gate.open() }
        settled.open()
        var settle = FixtureSettle(FixtureCores(keeper: f.keeper, adapter: f.adapter))
        settle.betweenFinalReads = {
            Task { await f.join("p1", session: "s1") }
            _ = await gate.waitForArrivals(1)
        }
        let crossing = settle
        let outcome = Task { let outcome = await crossing.settle(); await settled.arrive(); return outcome }
        try #require(await gate.waitForArrivals(1))
        #expect(await !settled.waitForArrivals(1, within: .milliseconds(200)), "settled while the join ran") // wall-clock: gives a settle that is wrong the time to return; a right one can't before the gate opens
        gate.open()
        let done = await outcome.value
        #expect(done.isSettled && done != .settled(passes: 1), "\(done)")
        #expect(await f.log == ["join p1"])
        await f.keeper.forceShutdown()
    }

    /// The land ends while the start is in its ledger read: no record exists yet, and none is made.
    /// Mutant: the start doesn't ask whether the attempts ended with the land; it stops the process.
    @Test("a start before its commit when the land ends or fails is answered once and posts nothing", arguments: LandEnding.allCases)
    func landEndsBeforeTheStart(ending: LandEnding) async throws {
        let f = await MailPath(channel: .mail)
        let gate = TestGate()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry.at(.joinStartEntry) { await gate.arrive() })
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        await ending.end(f.adapter)
        gate.open()
        // A failed land's start keeps its lane and is told to retry; a teardown ends it in its step.
        #expect(await join.value == (ending == .failure ? "threw landShuttingDown" : "nil"))
        #expect(await f.isEmpty())
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == 0)
        #expect(await f.log == [])
        await f.keeper.forceShutdown()
    }

    /// The start kept its place through the land's failure, and its budget runs out before the destroy.
    /// Mutant: the expiry finds no start; its caller waits for an answer that never comes.
    @Test("a budget that runs out between the land's failure and its destroy ends the start, once")
    func budgetExpiresAfterTheLandFailed() async throws {
        let f = await MailPath(channel: .mail)
        let gate = TestGate(), end = JoinAttemptEnd()
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry.at(.joinStartEntry) { await gate.arrive() })
        let join = Task {
            try await f.adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p1", isVerified: true), clientID: ClientID("c-s1"), sessionID: SessionID("s1"), authInfo: nil,
                connectionGeneration: nil, joinResponse: testJoinResponseBuilder(landID: "mail-path"), joinAttempt: 1, joinDeadline: nil, attemptEnd: end)
        }
        try #require(await gate.waitForArrivals(1))
        await LandEnding.failure.end(f.adapter)
        let expiry = await f.adapter.answerJoinBudget(SessionID("s1"), finalFrame: nil, attemptEnd: end)
        #expect(expiry == .ended)
        await LandEnding.permanent.end(f.adapter)
        gate.open()
        try #require(await withinHangBound { _ = await join.result }, "the start was never answered")
        #expect(try await join.value == nil)
        #expect(await f.isEmpty())
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == 0)
        await f.keeper.forceShutdown()
    }

    /// By mail a disconnect waits for a lane only behind its own session's start.
    @Test("a disconnect queued behind its session's start at the permanent end: both are answered, nothing is posted")
    func disconnectBehindItsStartAtTheEnd() async throws {
        let f = await MailPath(channel: .mail)
        let gate = TestGate(), session = SessionID("s1")
        defer { gate.open() }
        await f.adapter.installHolds(HoldRegistry.at(.joinStartEntry) { await gate.arrive() })
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await gate.waitForArrivals(1))
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await LanePlaces(adapter: f.adapter).waitFor { $0.sessions[session]?.queue.count == 1 }, "control: the disconnect didn't queue")
        await LandEnding.permanent.end(f.adapter)
        #expect(await ended.value == "cut")
        gate.open()
        #expect(await join.value == "nil")
        #expect(await f.isEmpty())
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == 0)
        #expect(await f.log == [])
        await f.keeper.forceShutdown()
    }

    /// Mutant: the second end isn't latched; it ends the memberships again.
    @Test("an abandoned land's permanent end, and a second one, do nothing more")
    func secondPermanentEndDoesNothing() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        let gate = f.hold(leaveOf: "s1"), port = AdapterTestPort(adapter: f.adapter)
        defer { gate.open() }
        let ended = Task { await f.disconnectBounded("s1") }
        try #require(await gate.waitForArrivals(1))
        await LandEnding.abandoned.end(f.adapter)
        #expect(await ended.value == "cut")
        for _ in 0 ..< 2 { await LandEnding.permanent.end(f.adapter) }
        #expect(await port.membershipEndSteps == 1)
        #expect(await port.disconnectsEndedDelivered == 1)
        await f.takeFlipWaiter("s1")
        let left = await f.left
        #expect(await f.isEmpty(), "left behind: \(left)")
        gate.open()
        await f.keeper.forceShutdown()
    }

    // MARK: the keeper's own removals

    /// The kick's step ends the old session's record; the keeper finds nothing left of it. Mutants:
    /// no end is posted (the old record stays until the disconnect); the end may match the
    /// session's own IDs.
    @Test("2a: a takeover of a member: one OnLeave, the old record settles, the player keeps its slot")
    func takeoverOfAMember() async throws {
        let f = await MailPath(channel: .mail)
        let first = await f.joinBounded("p1", session: "s1")
        let gate = f.hold(leaveOf: "s1")
        defer { gate.open() }
        let newer = Task { await f.joinBounded("p1", session: "s2") }
        try #require(await gate.waitForArrivals(1))
        #expect(await f.adapter.supersededSessionCount == 1)
        // Two joins and the kick's end; the old session's disconnect posts no other.
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == 3)
        #expect(await f.disconnectBounded("s1") == "ran", "the old session's disconnect waited for the leave")
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == 3)
        #expect(await f.leftovers == "attempts 1, joining 0, records [\"open\"]", "the kicked session's record is still there")
        gate.open()
        #expect(await newer.value == first.replacingOccurrences(of: "s1", with: "s2"), "the player's slot moved")
        #expect(await f.log == ["join p1", "leave p1", "join p1"])
        #expect(await f.leftovers == "attempts 0, joining 0, records [\"member\"]")
        #expect(await f.disconnectBounded("s2") == "ran")
        #expect(await f.log == ["join p1", "leave p1", "join p1", "leave p1"])
        await f.keeper.forceShutdown()
    }

    /// Mutant: the removal's step posts no end; the member's record stays for the land's life when
    /// no disconnect follows.
    @Test("3a: the host removes a member: closed as removed, one OnLeave, the record settles with no disconnect")
    func hostRemovesAMember() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        try await f.keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c-s1")) // keeper-entry: allow the host's own removal, which the adapter learns from the keeper's notice
        await f.deliverMail()
        #expect(await f.leftovers == "attempts 0, joining 0, records []", "the member's record is still there")
        #expect(await f.adapter.sessionsRemovedByHost == 1)
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        #expect(await f.adapter.sessionsRead { $0.playerSlot(for: PlayerID("p1")) } == nil)
        await f.keeper.forceShutdown()
    }

    /// The removal's notice is lost and the listing finds the entry gone. Mutant: the listing's end
    /// asks for a second one.
    @Test("3b: a lost removal notice, then the listing, then the disconnect: one end in all")
    func removalFoundByTheListing() async throws {
        let f = await MailPath(channel: .mail)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        let hold = f.adapter.holdEntryNoticesForTesting()
        try await f.keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c-s1")) // keeper-entry: allow the host's own removal, which the adapter learns from the keeper's notice
        #expect(await f.leftovers == "attempts 0, joining 0, records [\"member\"]", "control: the removal is known already")
        let before = await f.adapter.sessionsRead { $0.attempts.lastToken }
        let refused = await f.adapter.fillThenRelease(hold)
        #expect(refused.after == refused.before + 1, "control: the notice wasn't refused")
        // The sink recovers and asks for the listing; the listing ends the session.
        await f.deliverMail()
        await f.deliverMail()
        #expect(await f.leftovers == "attempts 0, joining 0, records []")
        #expect(await f.adapter.sessionsRemovedByHost == 1)
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == before + 1)
        #expect(await f.log == ["join p1", "leave p1"])
        await f.keeper.forceShutdown()
    }

    #if DEBUG
    // MARK: 7, a close the server makes

    enum ServerClose: CaseIterable, Sendable { case finalFrame, closeEnd, writerDrop }

    /// The join waits in the keeper for the leave of the entry it takes over, and the transport
    /// reports no disconnect after the close. Mutant: the close only marks the attempt.
    @Test("7a: a server's close ends a join that waits in the keeper, as by calls", arguments: ServerClose.allCases)
    func serverClosesAParkedJoin(close: ServerClose) async throws {
        var answers: [MembershipChannel: String] = [:]
        for channel in [MembershipChannel.calls, .mail] {
            let f = await MailPath(channel: channel)
            #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
            let gate = f.hold(leaveOf: "s1")
            defer { gate.open() }
            let parked = Task { await f.joinBounded("p1", session: "s2") }
            try #require(await gate.waitForArrivals(1))
            await f.adapter.close(SessionID("s2"), by: close)
            answers[channel] = "\(await parked.value), counted stale \(await f.adapter.staleJoinAttemptsRefused)"
            #expect(await f.log == ["join p1"], "control: the join didn't wait for the leave")
            if channel == .mail { #expect(await f.leftovers == "attempts 0, joining 0, records []") }
            gate.open()
            #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
            #expect(await f.log == ["join p1", "leave p1"])
            await f.keeper.forceShutdown()
        }
        #expect(answers[.mail] == answers[.calls])
        #expect(answers[.mail]?.hasPrefix("never") == false)
    }

    /// Mutant: the close posts an end for a member too.
    /// `replyWaits`: the join's reply is in the mailbox at the close, which takes it first. A join
    /// answered then is bound like any other (the maintainer, 2026-12-23).
    @Test("7b: a server's close leaves a member to its disconnect, which ends it once", arguments: ServerClose.allCases, [false, true])
    func serverClosesAMember(close: ServerClose, replyWaits: Bool) async throws {
        let f = await MailPath(channel: .mail)
        let wake = TestGate()
        defer { wake.open() }
        if replyWaits { await f.adapter.holdMailboxWakes(wake) }
        let join = Task { await f.joinBounded("p1", session: "s1") }
        if replyWaits {
            try #require(await wake.waitForArrivals(1))
            #expect(await f.leftovers == "attempts 1, joining 0, records [\"open\"]", "control: the reply has stepped")
        } else {
            _ = await join.value
        }
        await f.adapter.close(SessionID("s1"), by: close)
        wake.open()
        #expect(await join.value.hasPrefix("joined"))
        #expect(await f.leftovers == "attempts 0, joining 0, records [\"member\"]")
        #expect(await f.log == ["join p1"])
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        #expect(await f.adapter.sessionsRead { $0.attempts.counts.secondEnds } == 0)
        await f.takeFlipWaiter("s1")
        let left = await f.left
        #expect(await f.isEmpty(), "left behind: \(left)")
        await f.keeper.forceShutdown()
    }

    /// The control for the waiter that `takeFlipWaiter` takes above: by calls it stays too.
    @Test("7b, by calls: after a server's close and the disconnect only the direct caller's flip waiter is left")
    func serverClosesAMemberByCalls() async throws {
        let f = await MailPath(channel: .calls)
        #expect(await f.joinBounded("p1", session: "s1").hasPrefix("joined"))
        await f.adapter.close(SessionID("s1"), by: .finalFrame)
        _ = await f.disconnectBounded("s1")
        #expect(await f.log == ["join p1", "leave p1"])
        let before = await f.adapter.joinHostTablesForTesting()
        #expect(before == "waiters 1")
        await f.takeFlipWaiter("s1")
        let after = await f.adapter.joinHostTablesForTesting()
        #expect(after == "")
        await f.keeper.forceShutdown()
    }

    /// The join hasn't flipped when the close takes its waiting reply: it is bound, and its flip comes
    /// after the final frame. Mutant: the flip doesn't ask whether the session's connection has ended.
    @Test("7b: a final frame closes a join that hasn't flipped: nothing is sent after it, and its disconnect ends it")
    func finalFrameBeforeTheFlip() async throws {
        let f = await MailPath(channel: .mail)
        let wake = TestGate()
        defer { wake.open() }
        await f.adapter.setJoinFlipHeldForTesting(true)
        await f.adapter.holdMailboxWakes(wake)
        let join = Task { await f.joinBounded("p1", session: "s1") }
        try #require(await wake.waitForArrivals(1))
        #expect(await f.leftovers == "attempts 1, joining 1, records [\"open\"]", "control: the reply has stepped, or the join has flipped")
        await f.adapter.close(SessionID("s1"), by: .finalFrame)
        wake.open()
        #expect(await join.value.hasPrefix("joined"))
        await f.adapter.waitForOutboundIdleForTesting()
        let closed = await f.transport.recordedMessages()
        await f.adapter.setJoinFlipHeldForTesting(false)
        #expect(await f.keeper.testPort.settle(within: .seconds(10)) == .settled)
        await f.adapter.waitForOutboundIdleForTesting()
        let after = await f.transport.recordedMessages()
        #expect(after == closed, "sent after the final frame: \(after.dropFirst(closed.count).map { String(decoding: $0, as: UTF8.self) })")
        #expect(await f.disconnectBounded("s1") == "ran")
        #expect(await f.log == ["join p1", "leave p1"])
        await f.takeFlipWaiter("s1")
        let left = await f.left
        #expect(await f.isEmpty(), "left behind: \(left)")
        await f.keeper.forceShutdown()
    }
    #endif
}

#if DEBUG
private extension TransportAdapter {
    func close(_ session: SessionID, by close: MailedEndsTests.ServerClose) {
        switch close {
        case .finalFrame: _ = sendFinalFrameAndClose(Data("{}".utf8), kind: .text, to: session)
        case .closeEnd: endAndCloseSessionForTesting(session, code: 4010)
        case .writerDrop: writersDropped([session])
        }
    }
}

extension LandKeeper {
    func holdMailboxWakes(_ gate: TestGate) async -> Bool {
        guard let core = liveTurns else { return false }
        await core.holdWakes(gate)
        return true
    }
}

private extension LiveLandTurns {
    func holdWakes(_ gate: TestGate) { core.hooks.onEdgeWakeHoldForTesting = { { await gate.arrive() } } }
}

private extension TransportAdapter {
    /// Ends that name no attempt, ahead of the next mail to the keeper.
    func postJunkEnds(_ count: Int, to keeper: LandKeeper<MailPathState>) {
        for n in 0 ..< count {
            let token = UInt64(1) << 40 + UInt64(n)
            keeper.postAttemptEnd(
                KeeperAttemptEnd(match: .attempt(KeeperAttemptID(sessionID: SessionID("junk"), startKey: token)), reason: .timedOut,
                                 player: PlayerID("junk"), clientID: ClientID("junk"), sessionID: SessionID("junk")),
                reply: reserveGuaranteedReply(for: token))
        }
    }
}
#endif
