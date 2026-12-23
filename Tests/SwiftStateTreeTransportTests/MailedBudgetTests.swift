// #546 cut 1, 1c-2 (`Notes/plans/2026-12-22-cut1-1c-adapter-mail.md` A5, O3; rows C1 to C6): a routed
// join's budget and the router's own removal, on the wire, in both modes.

import Foundation
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport
import Testing

/// Where the join is when its budget runs out, or its session is removed.
enum JoinWindow: String, CaseIterable, Sendable {
    /// The router hasn't called the admission yet.
    case beforeTheAdmission
    /// The router has called it; it hasn't reached the adapter.
    case admissionOnItsWay
    /// Its start is before its commit.
    case startQueued
    /// The keeper runs OnJoin's resolver.
    case inTheKeeper
}

@Suite("#546 1c-2: a routed join's budget and removal", .timeLimit(.minutes(2)))
struct MailedBudgetTests {
    private struct Routed {
        let harness: RoutedLandHarness<MailPathState>
        let container: LandContainer<MailPathState>
        let connection = RecordingConnection()
        /// Holds the join at its window; holds the budget's timer at its start.
        let join = TestGate(), timer = TestGate()
        /// The budget's timer has its answer from the adapter.
        let answered = TestGate()
        let instance: String

        init(_ channel: MembershipChannel, window: JoinWindow?, budget: Duration?) async throws {
            harness = try await MembershipChannel.$testDefault.withValue(channel) {
                try await RoutedLandHarness<MailPathState>(landType: "mail-path", definition: { _ in MailPath.land(resolvesJoins: true) },
                                                           initialState: { _ in MailPathState() }, joinBudget: budget)
            }
            instance = "budget-\(channel)-\(UUID().uuidString)"
            container = try await harness.land(instance: instance)
            #expect(container.transportAdapter.membershipChannel == channel)
            let join = self.join, timer = self.timer, answered = self.answered
            let router = HoldRegistry<LandRouterHoldPoint>()
            router.on(.joinBudgetExpired) { await timer.arrive() }
            router.on(.joinBudgetAdmissionAnswered) { await answered.arrive() }
            answered.open()
            switch window {
            case .beforeTheAdmission: router.on(.beforeAdmit) { await join.arrive() }
            case .admissionOnItsWay: await container.transportAdapter.installHolds(HoldRegistry.at(.admitJoinEntry) { await join.arrive() })
            case .startQueued: await container.transportAdapter.installHolds(HoldRegistry.at(.joinStartEntry) { await join.arrive() })
            case .inTheKeeper: LeaveGates.set(join, "join \(LandID(landType: "mail-path", instanceId: instance))")
            case nil: router.on(.afterAdmit) { await join.arrive() }
            }
            await harness.installRouterHolds(router.hook)
            await harness.connect("s1", connection: connection)
        }

        func open() { join.open(); timer.open() }

        /// The attempts marked as ended before their admission arrived, the join still held.
        func marks() async -> Int {
            await container.transportAdapter.sessionsRead { $0.endedBeforeAdmission.count }
        }

        /// Lets the join go on, with the adapter's set of ended sessions empty: it is bounded, so it
        /// may have evicted this one. The start still asks the transport, and these connections are
        /// closed by then: what the mark alone refuses is `markAloneRefuses`' to show.
        func goOn() async {
            await container.transportAdapter.setEndedSessionCapacityForTesting(16)
            join.open()
        }

        /// What the client was told, and what the land saw.
        func outcome() async -> String {
            let errors = await connection.messages.compactMap { if case .error(let error) = $0.payload { "\(error.code): \(error.message)" } else { nil } }
            return "\(errors) close \(await connection.closeCode.map { "\($0)" } ?? "-") log \(await container.keeper.currentState().log)"
        }

        /// Nothing of the join is left in the adapter, the marks included.
        func leavesNothing() async -> Bool {
            let tables = await container.transportAdapter.joinHostTablesForTesting()
            return await container.transportAdapter.sessionsRead {
                $0.joinAttempts.isEmpty && $0.joining.isEmpty && $0.attempts.records.isEmpty && $0.endedBeforeAdmission.isEmpty && $0.joinStarts.isEmpty && $0.playerToSlot.isEmpty
            } && tables == ""
        }
    }

    /// C3, C5. One timeout wherever the join is before its admission. Mutants, by mail: the keeper's
    /// join isn't ended (never answered); its answer is a denial; no mark (the late admission joins).
    @Test("C3, C5: the budget runs out before the admission: one timeout, nobody joined, as by calls", arguments: JoinWindow.allCases)
    func budgetRunsOut(window: JoinWindow) async throws {
        var outcomes: [MembershipChannel: String] = [:]
        for channel in [MembershipChannel.calls, .mail] {
            let f = try await Routed(channel, window: window, budget: .milliseconds(1))
            defer { f.open() }
            let call = try await f.harness.begin(join: "p1", session: "s1", instance: f.instance, connect: false)
            try #require(await f.join.waitForArrivals(1))
            try #require(await f.timer.waitForArrivals(1))
            f.timer.open()
            try #require(await f.answered.waitForArrivals(1))
            // The order this window is about: the end is here, its admission isn't.
            #expect(await f.marks() == (channel == .mail && window == .admissionOnItsWay ? 1 : 0), "\(channel)")
            await f.goOn()
            #expect(await withinHangBound { await call.value }, "\(channel): the handler never returned")
            #expect(await f.connection.waitUntilClosed(), "\(channel): the session wasn't closed")
            #expect(await f.container.keeper.testPort.settle(within: .seconds(10)) == .settled)
            outcomes[channel] = await f.outcome()
            #expect(await f.leavesNothing(), "\(channel)")
            await f.container.keeper.forceShutdown()
        }
        #expect(outcomes[.mail] == outcomes[.calls])
        #expect(outcomes[.mail] == "[\"JOIN_DENIED: Join timed out waiting for admission\"] close 1000 log []")
    }

    /// C5's fourth case: the budget asked the adapter while the handler hadn't called the admission,
    /// and the handler goes on before the budget has its answer. Mutant: the call's segment checks
    /// only that the attempt is current.
    @Test("C5: a handler that finds its budget asking calls no admission")
    func handlerFindsTheBudgetAsking() async throws {
        let f = try await Routed(.mail, window: .beforeTheAdmission, budget: .milliseconds(1))
        defer { f.open() }
        let hold = TestGate(), router = HoldRegistry<LandRouterHoldPoint>()
        defer { hold.open() }
        let join = f.join, timer = f.timer
        router.on(.beforeAdmit) { await join.arrive() }
        router.on(.joinBudgetExpired) { await timer.arrive() }
        router.on(.joinBudgetAdmissionAnswered) { await hold.arrive() }
        await f.harness.installRouterHolds(router.hook)
        let admissions = TestGate()
        admissions.open()
        await f.container.transportAdapter.installHolds(HoldRegistry.at(.admitJoinEntry) { await admissions.arrive() })
        let call = try await f.harness.begin(join: "p1", session: "s1", instance: f.instance, connect: false)
        try #require(await f.join.waitForArrivals(1))
        try #require(await f.timer.waitForArrivals(1))
        f.timer.open()
        try #require(await hold.waitForArrivals(1))
        f.join.open()
        #expect(await withinHangBound { await call.value })
        #expect(admissions.arrivalCount == 0, "the handler called the admission")
        hold.open()
        #expect(await f.connection.waitUntilClosed())
        #expect(await f.outcome() == "[\"JOIN_DENIED: Join timed out waiting for admission\"] close 1000 log []")
        #expect(await f.leavesNothing())
        await f.container.keeper.forceShutdown()
    }

    /// C5's third case: the admission arrived and was refused at once, for a reserved ID, before its
    /// start; the budget asks while that answer is on its way to the router. The refusal is the one
    /// answer. Mutant: the key is recorded only at the start; a mark nobody reads stays.
    @Test("C5: an admission refused at once isn't the budget's")
    func refusedAtOnce() async throws {
        let f = await MailPath(channel: .mail)
        let end = JoinAttemptEnd()
        await #expect(throws: JoinError.self) {
            _ = try await f.adapter.admitJoin(
                playerSession: PlayerSession(playerID: "_system", isVerified: true), clientID: ClientID("c"), sessionID: SessionID("s1"),
                authInfo: nil, connectionGeneration: nil, joinResponse: testJoinResponseBuilder(landID: "mail-path"),
                joinAttempt: 3, joinDeadline: nil, attemptEnd: end)
        }
        #expect(await f.adapter.answerJoinBudget(SessionID("s1"), finalFrame: nil, attemptEnd: end, admissionInFlight: 3) == .leftToHandler)
        #expect(await f.adapter.sessionsRead { $0.endedBeforeAdmission.isEmpty })
        await f.keeper.forceShutdown()
    }

    /// The budget's mark refused the admission, and the router removes the session before it has
    /// handled that answer (Review). Mutant: the admission records its key only when it is let in;
    /// the removal's mark stays for the land's life.
    @Test("C5: an end after a marked admission was refused leaves no mark")
    func removalAfterTheMarkedAdmission() async throws {
        let f = await MailPath(channel: .mail)
        let end = JoinAttemptEnd(), session = SessionID("s1"), client = ClientID("c-s1")
        #expect(await f.adapter.answerJoinBudget(session, finalFrame: nil, attemptEnd: end, admissionInFlight: 3) == .ended)
        let refused = try await f.adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p1", isVerified: true), clientID: client, sessionID: session, authInfo: nil,
            connectionGeneration: nil, joinResponse: testJoinResponseBuilder(landID: "mail-path"), joinAttempt: 3, joinDeadline: nil, attemptEnd: end)
        #expect(refused == nil)
        await f.adapter.onDisconnect(sessionID: session, clientID: client, generation: nil, endedAdmission: EndedAdmission(attempt: 3, end: end))
        #expect(await f.adapter.sessionsRead { $0.endedBeforeAdmission.isEmpty })
        #expect(await f.log == [])
        await f.keeper.forceShutdown()
    }

    /// O3 with nothing else to refuse the join: this transport reports no connection's end, and the
    /// bounded set of ended sessions has evicted this one. Mutant: the end leaves no mark; the join
    /// is posted and lets in a session that is gone.
    @Test("O3: the mark alone refuses an admission that comes after its end")
    func markAloneRefuses() async throws {
        let f = await MailPath(channel: .mail)
        let end = JoinAttemptEnd(), session = SessionID("s1"), client = ClientID("c-s1")
        await f.adapter.onDisconnect(sessionID: session, clientID: client, generation: 1, endedAdmission: EndedAdmission(attempt: 3, end: end))
        await f.adapter.setEndedSessionCapacityForTesting(16)
        let answer = try await f.adapter.admitJoin(
            playerSession: PlayerSession(playerID: "p1", isVerified: true), clientID: client, sessionID: session, authInfo: nil,
            connectionGeneration: 1, joinResponse: testJoinResponseBuilder(landID: "mail-path"), joinAttempt: 3, joinDeadline: nil, attemptEnd: end)
        #expect(answer == nil)
        #expect(await f.adapter.sessionsRead { $0.attempts.lastToken } == 0, "a join was posted")
        #expect(await f.log == [])
        #expect(await f.adapter.sessionsRead { $0.endedBeforeAdmission.isEmpty })
        await f.keeper.forceShutdown()
    }

    /// Two connections under one session ID, which the contract forbids (#652) and the transport
    /// refuses, each ended while its admission is on its way. Each admission takes its own mark.
    /// Mutant: one mark per session; the second end overwrites the first one's, whose join is let in.
    @Test("O3: two ended attempts of one session ID are both refused, in either order", arguments: [[1, 2], [2, 1]] as [[UInt64]])
    func twoEndedAttempts(order: [UInt64]) async throws {
        let f = await MailPath(channel: .mail)
        let ends: [UInt64: JoinAttemptEnd] = [1: JoinAttemptEnd(), 2: JoinAttemptEnd()], session = SessionID("s1"), client = ClientID("c-s1")
        for attempt in [1, 2] as [UInt64] {
            await f.adapter.onDisconnect(sessionID: session, clientID: client, generation: nil,
                                         endedAdmission: EndedAdmission(attempt: attempt, end: try #require(ends[attempt])))
        }
        // The bounded set of ended sessions may have evicted this one.
        await f.adapter.setEndedSessionCapacityForTesting(16)
        for attempt in order {
            let answer = try await f.adapter.admitJoin(
                playerSession: PlayerSession(playerID: "p1", isVerified: true), clientID: client, sessionID: session, authInfo: nil,
                connectionGeneration: attempt, joinResponse: testJoinResponseBuilder(landID: "mail-path"), joinAttempt: attempt, joinDeadline: nil, attemptEnd: ends[attempt])
            #expect(answer == nil, "attempt \(attempt) was let in")
        }
        #expect(await f.log == [])
        #expect(await f.adapter.sessionsRead { $0.endedBeforeAdmission.isEmpty })
        await f.keeper.forceShutdown()
    }

    /// C4b. The timer fires while the admitted join's answer is on its way to the router. Mutant: the
    /// expiry ends an admitted attempt.
    @Test("C4b: an admitted join isn't the budget's to end", arguments: [MembershipChannel.calls, .mail])
    func budgetLeavesAnAdmittedJoin(channel: MembershipChannel) async throws {
        let f = try await Routed(channel, window: nil, budget: .milliseconds(1))
        defer { f.open() }
        let call = try await f.harness.begin(join: "p1", session: "s1", instance: f.instance, connect: false)
        try #require(await f.join.waitForArrivals(1))
        try #require(await f.timer.waitForArrivals(1))
        f.timer.open()
        try #require(await f.answered.waitForArrivals(1))
        f.join.open()
        #expect(await withinHangBound { await call.value })
        #expect(await f.outcome() == "[] close - log [\"join p1\"]")
        await f.harness.disconnect("s1")
        #expect(await f.container.keeper.currentState().log == ["join p1", "leave p1"])
        #expect(await f.leavesNothing())
        await f.container.keeper.forceShutdown()
    }

    /// C1, C6. The router removes the session itself (a shutdown), so its connection is still open
    /// and the start's own check of it refuses nothing. Mutants, by mail: the removal doesn't name
    /// the attempt (the late admission joins); the join in the keeper isn't ended.
    @Test("C6: a session the router removes while it joins never joins, as by calls", arguments: JoinWindow.allCases)
    func routerRemovesAJoiningSession(window: JoinWindow) async throws {
        var outcomes: [MembershipChannel: String] = [:]
        for channel in [MembershipChannel.calls, .mail] {
            let f = try await Routed(channel, window: window, budget: nil)
            defer { f.open() }
            let call = try await f.harness.begin(join: "p1", session: "s1", instance: f.instance, connect: false)
            try #require(await f.join.waitForArrivals(1))
            let progress = ShutdownLeaveProgress()
            let shutdown = Task { await f.harness.closeSessionsForShutdown(progress: progress) }
            // A start before its commit holds its session's lane, and the disconnect waits for it.
            if window != .startQueued { #expect(await withinHangBound { await shutdown.value }, "\(channel): the removal never ended") }
            #expect(await f.marks() == (channel == .mail && window == .admissionOnItsWay ? 1 : 0), "\(channel)")
            await f.goOn()
            #expect(await withinHangBound { await shutdown.value; await call.value }, "\(channel): never ended")
            #expect(await f.container.keeper.testPort.settle(within: .seconds(10)) == .settled)
            outcomes[channel] = "\(await f.outcome()) \(progress.snapshot)"
            #expect(await f.leavesNothing(), "\(channel)")
            await f.container.keeper.forceShutdown()
        }
        #expect(outcomes[.mail] == outcomes[.calls])
        #expect(outcomes[.mail]?.contains("log []") == true, "\(outcomes)")
    }

    /// r9 and 5c. The budget ended the join in the keeper; a shutdown's disconnect finds the end out,
    /// posts no other, and its leave counts as run.
    @Test("r9: a removal after the budget's end waits for that end and counts as run")
    func removalAfterTheBudgetsEnd() async throws {
        let f = try await Routed(.mail, window: .inTheKeeper, budget: .milliseconds(1))
        defer { f.open() }
        let call = try await f.harness.begin(join: "p1", session: "s1", instance: f.instance, connect: false)
        try #require(await f.join.waitForArrivals(1))
        try #require(await f.timer.waitForArrivals(1))
        #if DEBUG
        let wake = TestGate()
        defer { wake.open() }
        await f.container.transportAdapter.holdMailboxWakes(wake)
        #endif
        f.timer.open()
        try #require(await f.answered.waitForArrivals(1))
        let progress = ShutdownLeaveProgress()
        #expect(await withinHangBound { await f.harness.closeSessionsForShutdown(progress: progress) })
        #expect(progress.snapshot.leavesFinished == 1)
        #if DEBUG
        wake.open()
        #endif
        #expect(await withinHangBound { await call.value })
        #expect(await f.container.transportAdapter.sessionsRead { $0.attempts.lastToken } == 2, "a second end was posted")
        #expect(await f.container.keeper.currentState().log == [])
        #expect(await f.leavesNothing())
        await f.container.keeper.forceShutdown()
    }
}
