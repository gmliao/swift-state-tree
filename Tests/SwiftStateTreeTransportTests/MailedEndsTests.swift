// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` A2, A6): the ends of an attempt
// or a member, over the whole mail path. The fixture is `MailedJoinPathTests`'.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import Testing

private extension MailPath {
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

    var log: [String] { get async { await keeper.currentState().log } }

    /// Nothing of any session is left: both records, the host's tables, the disconnects.
    func isEmpty() async -> Bool {
        let records = await leftovers, tables = await adapter.joinHostTablesForTesting()
        let transfers = await AdapterTestPort(adapter: adapter).disconnectTransfers, slots = await adapter.openDisconnects
        return records == "attempts 0, joining 0, records []" && tables == "" && transfers == 0 && slots == 0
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
        await AdapterTestPort(adapter: f.adapter).waitForLeaveWorkDone()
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
    /// failure's note), so the end still steps before the insert, and voids the join. That an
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
        await port.waitForLeaveWorkDone()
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
}

#if DEBUG
private extension LandKeeper {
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
