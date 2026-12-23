import Foundation
import Logging
import Synchronization
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
@testable import SwiftStateTurns

@Suite("Join start commit (#546 B3-1c)")
struct JoinStartCommitTests {
    @Test("J1/J2 A direct join without a socket is refused only after disconnect", arguments: [false, true])
    func directStart(ended: Bool) async throws {
        let definition = Land("start-ledger", using: FlipTimeoutClockState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let harness = try await AdapterTestHarness(definition, initialState: FlipTimeoutClockState())
        let session = SessionID("s")
        await harness.adapter.onConnect(sessionID: session, clientID: ClientID("s"))
        if ended { await harness.adapter.onDisconnect(sessionID: session, clientID: ClientID("s")) }
        let result = try await harness.join("p", session: "s", connect: false)
        #expect((result == nil) == ended)
        #expect(await harness.adapter.joinStartsUnmapped == (ended ? 1 : 0))
        #expect(await harness.adapter.staleJoinAttemptsRefused == 0)
        #expect(try await harness.land.state.joins == (ended ? 0 : 1))
        try await harness.land.finish()
    }

    @Test("J4 The bound counts only started records and runs after session checks")
    func startBound() {
        var sessions = AdapterSessions()
        let session = SessionID("next")
        var item = MembershipItem(session: session, joinStart: true)
        item.key = 0
        item.playerID = PlayerID("next")
        let reads = StartReads(item: item, connectionLive: nil, attemptEnded: false)
        let start = JoinStartProjection(sessionID: session, clientID: ClientID("c"), connectionGeneration: nil, joinAttempt: nil)
        sessions.joinStarts[0] = start
        for i in 1...LandTurnCoreLimits.queueLimit {
            let id = SessionID("s-\(i)")
            var other = JoinStartProjection(sessionID: id, clientID: ClientID("c"), connectionGeneration: nil, joinAttempt: nil)
            other.started = true
            sessions.joinStarts[UInt64(i)] = other
        }
        guard case .refuse(JoinStartRefusal.queueFull) = sessions.validateStart(reads) else {
            Issue.record("The full set of started joins admitted another start")
            return
        }
        sessions.players[session] = PlayerID("other")
        guard case .refuse(JoinStartRefusal.alreadyJoined(let bound)) = sessions.validateStart(reads) else {
            Issue.record("The bound hid the existing membership")
            return
        }
        #expect(bound == PlayerID("other"))
        sessions.players[session] = nil
        // J10. A disconnect frees capacity even while the old answer is in transit.
        let old = SessionID("s-1")
        sessions.joinAttempts[old] = JoinAttemptProjection(
            attempt: nil, connectionGeneration: nil, requestedPlayer: PlayerID("old"), startKey: 1
        )
        _ = sessions.endSession(old, generation: nil, marksAttemptLeft: true)
        #expect(sessions.joinStarts[1] == nil)
        #expect(sessions.joinAttempts[old]?.left == true)
        guard case .accept = sessions.validateStart(reads) else {
            Issue.record("A pending start held the last slot")
            return
        }
    }
}

private enum StartOutcome: CaseIterable, Sendable { case success, denial, thrown, tick, cancelled }
private struct StartError: Error {}

@Suite("Join answer ownership (#1666)")
private struct JoinAnswerOwnershipTests {
    @Test("The fixture covers the transfer from keeper to join answer", .callsOnly("the calls-mode transfer from keeper to join answer, which mail doesn't have; by mail who keeps a settle open is MailedEndsTests' r7 rows"), arguments: StartOutcome.allCases)
    func transit(_ outcome: StartOutcome) async throws {
        let definition = Land("answer-transit", using: SettleFixtureState.self) {
            Rules {
                CanJoin { _, _, _ in
                    if outcome == .thrown { throw StartError() }
                    if outcome == .denial { return .deny(reason: "test") }
                    return .allow
                }
                OnJoin { state, _ in state.joins += 1 }
            }
            if outcome == .tick { Lifetime { Tick(every: .seconds(3600)) { _, _ in } } }
        }
        let h = try await AdapterTestHarness(definition, initialState: SettleFixtureState())
        let cores = FixtureCores(keeper: h.keeper, adapter: h.adapter)
        let fixture = FixtureSettle(cores)
        let gate = TestGate(), intake = TestGate(), published = TestGate()
        defer { gate.open(); intake.open(); published.open() }
        if outcome == .tick {
            await h.keeper.installHolds(HoldRegistry.at(.joinReplyPublished) { await published.arrive() })
        }
        await h.adapter.installHolds(HoldRegistry.at(.keeperJoinOutcomeBeforeReturn) { await gate.arrive() })
        if outcome == .cancelled {
            await h.keeper.installHolds(HoldRegistry.at(.join) { await intake.arrive() })
        }
        let call = h.begin(join: "p", session: "s")
        if outcome == .cancelled {
            try #require(await intake.waitForArrivals(1))
            #expect(await cores.inFlight.joinAnswerWork == 1)
            await h.adapter.cancelJoinAttemptForClose(SessionID("s"), generation: nil)
            intake.open()
        }
        if outcome == .tick {
            try #require(await h.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
            // Read directly, before any settle wait: the parked join's answer work is the
            // keeper's (handed off), so the adapter holds it outstanding but not busy. Without
            // the hand-off it stays busy and the settle below never sees rest; a `#require`
            // stops the row here instead of at the settle's hang bound (#1666, mutant `#1666`).
            #expect(await h.adapter.hostWork[.joinAnswer].outstanding == 1)
            try #require(await h.adapter.hostWork[.joinAnswer].busy == 0, "the parked join's answer work wasn't handed to the keeper")
            #expect(await fixture.settle().isSettled)
            #expect(await h.adapter.hostWork.outstanding == 1)
            #expect(await h.adapter.hostWork.busy == 0)
            await h.keeper.stepTickOnce() // keeper-entry: allow observe the transition before the held answer returns
            try #require(await published.waitForArrivals(1))
            #expect(await h.adapter.hostWork[.joinAnswer].busy == 1)
            published.open()
        }
        try #require(await gate.waitForArrivals(1))
        #expect(await cores.inFlight.joinAnswerWork == 1)
        #expect(await h.adapter.hostWork.busy == 1)
        #expect(!call.isEnded)
        gate.open()
        if outcome == .thrown {
            await #expect(throws: StartError.self) { _ = try await h.reply(of: call) }
        } else if outcome == .cancelled {
            await #expect(throws: CancellationError.self) { _ = try await h.reply(of: call) }
            #expect(call.isEnded)
        } else {
            let answer = try await h.reply(of: call)
            #expect((answer != nil) == (outcome != .denial))
        }
        #expect(await fixture.settle().isSettled)
        #expect(await h.adapter.hostWork.outstanding == 0)
        try await h.land.finish()
    }

    /// #1730 A2: the cancel doesn't end the keeper's ownership. The join waits as an input turn,
    /// which the cancel's wake leaves to the tick, so its answer stays exempt until then. Marked
    /// replied at the cancel, a driver that settles before it steps would wait for good.
    @Test("A cancelled join held for its tick stays the keeper's until the tick, then its answer is busy until posted", .callsOnly("the calls-mode transfer from keeper to join answer, which mail doesn't have; by mail who keeps a settle open is MailedEndsTests' r7 rows"))
    func cancelledTickJoinFollowsKeeperOwnership() async throws {
        let definition = Land("cancelled-tick-join", using: SettleFixtureState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let h = try await AdapterTestHarness(definition, initialState: SettleFixtureState())
        let fixture = FixtureSettle(FixtureCores(keeper: h.keeper, adapter: h.adapter))
        let gate = TestGate()
        defer { gate.open() }
        await h.adapter.installHolds(HoldRegistry.at(.keeperJoinOutcomeBeforeReturn) { await gate.arrive() })
        let call = h.begin(join: "p", session: "s")
        try #require(await h.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        try #require(await h.adapter.hostWork[.joinAnswer].busy == 0, "the parked join's answer work wasn't handed to the keeper")

        await h.adapter.cancelJoinAttemptForClose(SessionID("s"), generation: nil)
        let cancelled = await h.adapter.hostWork[.joinAnswer]
        #expect(cancelled.outstanding == 1)
        // Before any settle: a busy answer here would hold the settle to its hang bound.
        try #require(cancelled.busy == 0, "the cancel ended the keeper's ownership")
        #expect(await fixture.settle().isSettled)
        #expect(await h.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        #expect(gate.arrivalCount == 0)
        #expect(!call.isEnded)

        await h.keeper.stepTickOnce() // keeper-entry: allow the tick that ends the cancelled join
        try #require(await gate.waitForArrivals(1))
        #expect(await h.adapter.hostWork[.joinAnswer].busy == 1)
        #expect(!call.isEnded)
        gate.open()
        await #expect(throws: CancellationError.self) { _ = try await h.reply(of: call) }
        #expect(await fixture.settle().isSettled)
        #expect(await h.adapter.hostWork.outstanding == 0)
        #expect(try await h.land.state.joins == 0)
        try await h.land.finish()
    }

    /// #1730 A3, queued: the join's begin leaves it waiting in the keeper (here for its tick).
    @Test("A launched join's answer is busy until the keeper's intake takes the join, then the keeper's", .callsOnly("the calls-mode transfer from keeper to join answer, which mail doesn't have; by mail who keeps a settle open is MailedEndsTests \"r7: a join the keeper hasn't taken keeps the adapter's settle open\""))
    func launchStaysBusyUntilQueuedIntake() async throws {
        let definition = Land("queued-intake", using: SettleFixtureState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
            Lifetime { Tick(every: .seconds(3600)) { _, _ in } }
        }
        let h = try await AdapterTestHarness(definition, initialState: SettleFixtureState())
        let intake = TestGate()
        defer { intake.open() }
        await h.keeper.installHolds(HoldRegistry.at(.join) { await intake.arrive() })
        let call = h.begin(join: "p", session: "s")
        try #require(await intake.waitForArrivals(1))
        let launched = await h.adapter.hostWork
        #expect(launched[.joinAnswer].outstanding == 1)
        #expect(launched[.joinAnswer].busy == 1, "exempt before the keeper took the join")
        intake.open()
        try #require(await h.keeper.testPort.waitForJoinsAwaitingTick(atLeast: 1, within: testHangBound))
        let taken = await h.adapter.hostWork
        #expect(taken[.joinAnswer].outstanding == 1)
        #expect(taken[.joinAnswer].busy == 0)
        #expect(taken.progress == launched.progress + 1, "the acceptance is the one transfer")
        #expect(try await h.reply(of: call) != nil)
        try await h.land.finish()
    }

    /// #1730 A3, immediate: the join's begin ends it in the same step, so the keeper never owns
    /// its answer. The transfers count it: the reply alone, no acceptance before it.
    @Test("A join its own begin ends is never the keeper's: the reply is its answer's one transfer", .callsOnly("the calls-mode transfer from keeper to join answer, which mail doesn't have; by mail who keeps a settle open is MailedEndsTests' r7 rows"), arguments: [false, true])
    func immediateIntakeNeverAccepts(refused: Bool) async throws {
        let definition = Land("immediate-intake", using: SettleFixtureState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let h = try await AdapterTestHarness(definition, initialState: SettleFixtureState())
        let fixture = FixtureSettle(FixtureCores(keeper: h.keeper, adapter: h.adapter))
        if refused {
            // The player's entry is live: the next session's join is refused at intake.
            try #require(try await h.join("p", session: "s0") != nil)
            try #require(await fixture.settle().isSettled)
        }
        let intake = TestGate(), gate = TestGate()
        defer { intake.open(); gate.open() }
        await h.keeper.installHolds(HoldRegistry.at(.join) { await intake.arrive() })
        await h.adapter.installHolds(HoldRegistry.at(.keeperJoinOutcomeBeforeReturn) { await gate.arrive() })
        let call = h.begin(join: "p", session: "s")
        try #require(await intake.waitForArrivals(1))
        let launched = await h.adapter.hostWork
        #expect(launched[.joinAnswer].busy == 1)
        // Cancelled before its call steps, the join is void at its begin.
        if !refused { await h.adapter.cancelJoinAttemptForClose(SessionID("s"), generation: nil) }
        intake.open()
        try #require(await gate.waitForArrivals(1))
        let replied = await h.adapter.hostWork
        #expect(replied[.joinAnswer].busy == 1)
        #expect(replied.progress == launched.progress + 1, "the keeper accepted a join its begin had ended")
        gate.open()
        if refused {
            await #expect(throws: JoinError.self) { _ = try await h.reply(of: call) }
        } else {
            await #expect(throws: CancellationError.self) { _ = try await h.reply(of: call) }
        }
        #expect(await fixture.settle().isSettled)
        #expect(await h.adapter.hostWork.outstanding == 0)
        try await h.land.finish()
    }

    @Test("Two direct starts of one session retain independent answers across a fixture pass")
    func twoDirectStarts() async throws {
        let definition = Land("two-starts", using: SettleFixtureState.self) {
            Rules {
                CanJoin { _, session, _ in session.playerID == "deny" ? .deny(reason: "first") : .allow }
                OnJoin { state, _ in state.joins += 1 }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: SettleFixtureState())
        let cores = FixtureCores(keeper: h.keeper, adapter: h.adapter)
        let gate = TestGate()
        defer { gate.open() }
        let port = AdapterTestPort(adapter: h.adapter)
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) {
            await port.parked(on: gate)
        }.hook)
        let first = h.begin(join: "deny", session: "s")
        try #require(await gate.waitForArrivals(1))
        let held = await h.adapter.hostWork
        #expect(held.outstanding == 1 && held.isAtRest)
        var settle = FixtureSettle(cores)
        settle.afterMarkers = {
            gate.open()
            do { let answer = try await h.reply(of: first); #expect(answer == nil) } catch { Issue.record(error) }
        }
        // The busy interval fits between two observations. Even when both read idle,
        // the pass that crossed the transfer must retry.
        guard case .settled(let passes) = await settle.settle() else {
            Issue.record("first answer never settled")
            return
        }
        #expect(passes > 1)
        #expect(first.isEnded)
        #expect(await h.adapter.sessionsRead { $0.joinStarts.isEmpty && $0.joinAttempts.isEmpty })
        #expect(await h.adapter.joinAttemptHosts.isEmpty)
        #expect(await h.adapter.pendingChainRendezvousCountForTesting() == 0)
        // The harness keys its own calls by session, so submit the retry directly.
        let second = try await h.adapter.admitJoin( // keeper-entry: allow the same session twice
            playerSession: PlayerSession(playerID: "p"), clientID: ClientID("s"),
            sessionID: SessionID("s"), authInfo: nil, joinResponse: testJoinResponseBuilder(landID: "two-starts")
        )
        #expect(second?.playerID == PlayerID("p"))
        #expect(second?.sessionID == SessionID("s"))
        #expect(await h.adapter.sessionsRead { $0.joinStarts.isEmpty && $0.joinAttempts.isEmpty })
        #expect(await h.adapter.joinAttemptHosts.isEmpty)
        #expect(await FixtureSettle(cores).settle().isSettled)
        #expect(await h.adapter.hostWork.outstanding == 0)
        try await h.land.finish()
    }
}

#if DEBUG
private final class JoinStartLogProbe: Sendable {
    let check = Mutex<(@Sendable () -> Bool)?>(nil)
    let events = EventLog()
}

private struct JoinStartLog: LogHandler {
    let probe: JoinStartLogProbe
    var logLevel: Logger.Level = .info
    var metadata: Logger.Metadata = [:]
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        let name: String
        if event.message.description.hasPrefix("Session registered via Router:") {
            name = "bound"
        } else if event.message.description == "Join refused: the session is already joined as another player" {
            name = "refusal"
        } else { return }
        let check = probe.check.withLock { $0 }
        probe.events.append(check?() == true ? "unsafe " + name : name)
    }
}

extension JoinStartCommitTests {
    @Test("B6/J11: the bound log and the one alreadyJoined warning run outside model and command")
    func joinLogCallbacks() async throws {
        let probe = JoinStartLogProbe()
        let definition = Land("start-log", using: JoinAnswerSlotState.self) { Rules {} }
        let h = try await AdapterTestHarness(definition, initialState: JoinAnswerSlotState(),
                                             logger: Logger(label: "start") { _ in JoinStartLog(probe: probe) })
        probe.check.withLock { check in
            check = { [weak adapter = h.adapter] in
                guard let adapter else { return true }
                return adapter.assumeIsolated { isolated in // lint-allow: turns-isolated: inspect the synchronous adapter log callback
                    isolated.core.isStepping || (isolated.core.binding?.delivery.runningOwed ?? isolated.core.runningOwed)
                }
            }
        }
        try #require(try await h.join("p", session: "s") != nil)
        do {
            _ = try await h.adapter.admitJoin( // keeper-entry: allow the same session twice, outside the harness's unique client keys
                playerSession: PlayerSession(playerID: "other"), clientID: ClientID("s"),
                sessionID: SessionID("s"), authInfo: nil, joinResponse: { _, _ in Data() }
            )
            Issue.record("the second player joined on the same session")
        } catch JoinError.alreadyJoined {}
        #expect(probe.events.events == ["bound", "refusal"])
        #expect(await h.adapter.staleJoinAttemptsRefused == 0)
        #expect(await h.adapter.joinStartsUnmapped == 0)
        try await h.land.finish()
    }
}
#endif

@StateNodeBuilder
struct JoinKickState: StateNodeProtocol {
    @Sync(.perPlayerSlice()) var owners: [PlayerID: String] = [:]
    @Sync(.broadcast) var joins: Int = 0
}

extension JoinStartCommitTests {
    @Test("K4: two takeovers rebind the slot and sync the new owner before the last drain")
    func twoKicksAndDrain() async throws {
        let definition = Land("kick-rebind", using: JoinKickState.self) {
            AccessControl { UnverifiedTakeover() }
            Rules {
                OnJoin { state, ctx in
                    state.owners[ctx.playerID] = ctx.sessionID.rawValue
                    state.joins += 1
                }
                OnLeave { state, ctx in state.owners.removeValue(forKey: ctx.playerID) }
            }
        }
        let h = try await AdapterTestHarness(definition, initialState: JoinKickState())
        let player = PlayerID("p")
        let adapter = h.adapter
        let fixture = FixtureSettle(FixtureCores(keeper: h.keeper, adapter: adapter))
        try #require(try await h.join("p", session: "s0") != nil)
        let slot = try #require(await adapter.getPlayerSlot(for: player))
        var previous = try #require(await adapter.lastSentPerPlayerSnapshotForTesting(player))
        for n in 1...2 {
            let session = SessionID("s\(n)")
            try #require(try await h.join("p", session: session.rawValue) != nil)
            try #require(await fixture.settle().isSettled)
            #expect(await adapter.getPlayerSlot(for: player) == slot)
            #expect(await adapter.membershipSessionIDs(for: player) == [session])
            #expect(await adapter.sessionTicketForTesting(SessionID("s\(n-1)")) == nil)
            let current = try #require(await adapter.lastSentPerPlayerSnapshotForTesting(player))
            #expect(current != previous)
            previous = current
            #expect(try await h.land.state.owners[player] == session.rawValue)
            #expect(try await h.land.state.joins == n + 1)
        }
        await adapter.onDisconnect(sessionID: SessionID("s2"), clientID: ClientID("s2"))
        try #require(await fixture.settle().isSettled)
        #expect(await adapter.lastSentPerPlayerSnapshotForTesting(player) == nil)
        #expect(await adapter.getPlayerSlot(for: player) == nil)
        #expect(await adapter.membershipLanesForTesting().allFree)
        try await h.land.finish()
    }
}
