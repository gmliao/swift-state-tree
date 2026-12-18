import Foundation
import Testing
import SwiftStateTreeTestSupport
import SwiftStateTreeTesting
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTurns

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
    @Test("The fixture covers the transfer from keeper to join answer", arguments: StartOutcome.allCases)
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
        let gate = TestGate(), intake = TestGate()
        defer { gate.open(); intake.open() }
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
            #expect(await fixture.settle().isSettled)
            #expect(await h.adapter.hostWork.outstanding == 1)
            #expect(await h.adapter.hostWork.busy == 0)
            await h.keeper.stepTickOnce() // keeper-entry: allow observe the transition before the held answer returns
        }
        try #require(await gate.waitForArrivals(1))
        #expect(await cores.inFlight.joinAnswerWork == 1)
        #expect(await h.adapter.hostWork.busy == 1)
        #expect(!call.isEnded)
        gate.open()
        if outcome == .thrown {
            await #expect(throws: StartError.self) { _ = try await h.reply(of: call) }
        } else if outcome == .cancelled {
            _ = try? await h.reply(of: call)
            #expect(call.isEnded)
        } else {
            let answer = try await h.reply(of: call)
            #expect((answer != nil) == (outcome != .denial))
        }
        #expect(await fixture.settle().isSettled)
        #expect(await h.adapter.hostWork.outstanding == 0)
        try await h.land.finish()
    }

    @Test("Two direct starts of one session retain independent answers across a fixture pass")
    func twoDirectStarts() async throws {
        let definition = Land("two-starts", using: SettleFixtureState.self) {
            Rules { OnJoin { state, _ in state.joins += 1 } }
        }
        let h = try await AdapterTestHarness(definition, initialState: SettleFixtureState())
        let cores = FixtureCores(keeper: h.keeper, adapter: h.adapter)
        let gate = TestGate()
        defer { gate.open() }
        let port = AdapterTestPort(adapter: h.adapter)
        await h.adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) {
            await port.parked(on: gate)
        }.hook)
        let first = h.begin(join: "p", session: "s")
        try #require(await gate.waitForArrivals(1))
        let held = await h.adapter.hostWork
        #expect(held.outstanding == 1 && held.isAtRest)
        var settle = FixtureSettle(cores)
        settle.afterMarkers = {
            gate.open()
            do { let answer = try await h.reply(of: first); #expect(answer?.playerID == PlayerID("p")) } catch { Issue.record(error) }
        }
        // The busy interval fits between two observations. Even when both read idle,
        // the pass that crossed the transfer must retry.
        guard case .settled(let passes) = await settle.settle() else {
            Issue.record("first answer never settled")
            return
        }
        #expect(passes > 1)
        #expect(first.isEnded)
        #expect(await FixtureSettle(cores).settle().isSettled)
        #expect(await h.adapter.hostWork.outstanding == 0)
        try await h.land.finish()
    }
}
