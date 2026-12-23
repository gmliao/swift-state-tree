// Tests/SwiftStateTreeTransportTests/RoutedJoinSupersededTests.swift
//
// A routed join whose keeper entry is replaced while its OnJoin resolvers run fails with
// `JoinError.superseded` (#860). The router answers it like the flip-stage supersede (#861): the
// `JOIN_DENIED` error is the session's last frame, with the 4017 `superseded` close behind it, so
// the client doesn't rejoin into a kick loop. That holds whoever answers: the join's handler, or
// the join budget's timer that the handler left the answer to; and whichever stage refused it:
// the pending OnJoin, or the kick's fence (J2c), when a later join arrived while the routed join
// waited in its kick. Hosted joins of one player are serialized by the adapter's membership
// queue, so here a direct keeper caller makes the newer join.

import Foundation
import Logging
import Synchronization
import Testing
@testable import SwiftStateTurns
@testable import SwiftStateTree
@_spi(Diagnostics) @testable import SwiftStateTreeTransport
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct RoutedSupersedeState: StateNodeProtocol {
    @Sync(.broadcast)
    var joins: [String] = []
}

@PlainData
struct RoutedSupersedeOutput: ResolverOutput {}

@Payload
struct RoutedSupersedeEvent: ServerEventPayload {
    let n: Int
}

/// Holds the OnJoin resolver of a session registered here.
private enum RoutedSupersedeHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

/// Holds the OnLeave resolver of a session registered here: the kick of that session's entry.
private enum RoutedLeaveHold {
    static let gates = KeyedGates<SessionID, TestGate> { TestGate() }
}

struct RoutedLeaveResolver: ContextResolver {
    typealias Output = RoutedSupersedeOutput

    static func resolve(ctx: ResolverContext) async throws -> RoutedSupersedeOutput {
        if let gate = RoutedLeaveHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        return RoutedSupersedeOutput()
    }
}

struct RoutedSupersedeResolver: ContextResolver {
    typealias Output = RoutedSupersedeOutput

    static func resolve(ctx: ResolverContext) async throws -> RoutedSupersedeOutput {
        if let gate = RoutedSupersedeHold.gates.registeredGate(ctx.sessionID) {
            await gate.arrive()
        }
        return RoutedSupersedeOutput()
    }
}

/// Records what the transport sends to one session and how it was closed, as one ordered log:
/// `error:<code>:<message>` for an error frame, `joinResponse` for a JoinResponse, `message` for
/// any other transport message, `frame` for any other frame (a firstSync), `close:<code>`. Tests
/// wait on the log (`waitFor`), not on time.
private actor RoutedSupersedeConnection: WebSocketConnection {
    private(set) var events: [String] = []
    private var waiters: [UInt64: (condition: @Sendable ([String]) -> Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var nextWaiter: UInt64 = 0

    func send(_ data: Data, kind: WebSocketFrameKind) async throws {
        guard let message = try? JSONDecoder().decode(TransportMessage.self, from: data) else {
            append("frame")
            return
        }
        switch message.payload {
        case .error(let payload): append("error:\(payload.code):\(payload.message)")
        case .joinResponse: append("joinResponse")
        default: append("message")
        }
    }

    func close() async throws { append("close:\(SessionClose.normal.code)") }
    func close(with close: SessionClose) async throws { append("close:\(close.code)") }

    private func append(_ event: String) {
        events.append(event)
        for (id, waiter) in waiters where waiter.condition(events) {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    /// Returns once `condition` holds, or once the task is cancelled (`withinHangBound`); the
    /// expectations after the wait then fail.
    func waitFor(_ condition: @escaping @Sendable ([String]) -> Bool) async {
        if condition(events) || Task.isCancelled { return }
        nextWaiter += 1
        let id = nextWaiter
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(); return }
                waiters[id] = (condition, continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        waiters.removeValue(forKey: id)?.continuation.resume()
    }
}

/// Everything a superseded session gets: the error as its only and last frame, then the 4017
/// close.
private let supersededAnswer = [
    "error:\(ErrorCode.joinDenied.rawValue):Join superseded by a newer join of the player",
    "close:\(SessionClose.Code.superseded)",
]

/// What a join whose budget ran out gets by mail: the timeout's error as its last frame, then a
/// plain close (the maintainer's decision join-timeout-answer, 2026-12-23).
private let timedOutAnswer = [
    "error:\(ErrorCode.joinDenied.rawValue):Join timed out waiting for admission",
    "close:1000",
]

/// What a commit seam saw of one session, inside the commit's segment (rows r23i-gate,
/// r23i-writer): whether its router answer was still owed and whether it still joined.
private final class SeamRecord: Sendable {
    let seen = Mutex<(owed: Bool, joining: Bool)?>(nil)

    func note(_ adapter: isolated TransportAdapter, _ session: SessionID) {
        let state = (owed: adapter.owedRouterAnswer(of: session) != nil, joining: adapter.isJoining(session))
        seen.withLock { $0 = state }
    }

    /// The commit took the answer and flipped the session before its enqueue.
    var tookAndFlipped: Bool { seen.withLock { $0.map { !$0.owed && !$0.joining } ?? false } }
}

/// By default the router has a refused-frame budget of 0, so a counted refusal closes with 1008 at once
/// (the router closes on count > budget), its transport, its manager and the land ("one").
private struct RoutedSupersedeHarness {
    /// Run by OnJoin for the joining session it is keyed by (session IDs are unique across the
    /// file's tests, which run in parallel): rows r23e (refused after admission) post a land
    /// failure there, so the keeper's recheck after OnJoin refuses the admitted join.
    static let onJoinHooks = Mutex<[SessionID: @Sendable () -> Void]>([:])
    let transport: WebSocketTransport
    let router: LandRouter<RoutedSupersedeState>
    let container: LandContainer<RoutedSupersedeState>
    let manager: LandManager<RoutedSupersedeState>

    /// The land: OnJoin and OnLeave each run a resolver a test can hold by session.
    /// `joinEvents`: how many targeted events OnJoin sends the joining session (r23c's held
    /// events, over a bound the row sets).
    static func definition(joinEvents: Int = 0) -> LandDefinition<RoutedSupersedeState> {
        Land("routed-supersede", using: RoutedSupersedeState.self) {
            AccessControl { UnverifiedTakeover() }  // these tests take over by name, without a token (#1097 step 6)
            ServerEvents { Register(RoutedSupersedeEvent.self) }
            Rules {
                OnJoin(resolvers: RoutedSupersedeResolver.self) { state, _, ctx in
                    Self.onJoinHooks.withLock { $0[ctx.sessionID] }?()
                    state.joins.append(ctx.clientID.rawValue)
                    for n in 0..<joinEvents {
                        ctx.emitEvent(RoutedSupersedeEvent(n: n), to: .session(ctx.sessionID))
                    }
                }
                OnLeave(resolvers: RoutedLeaveResolver.self) { _, _, _ in }
            }
        }
    }

    static func make(
        joinBudget: Duration? = nil, joinEvents: Int = 0, logger: Logger? = nil, refusedBudget: Int = 0
    ) async throws -> RoutedSupersedeHarness {
        let definition = definition(joinEvents: joinEvents)
        let transport = WebSocketTransport()
        let registry = try LandTypeRegistry(
            landFactory: { _, _ in definition },
            initialStateFactory: { _, _ in RoutedSupersedeState() }
        )
        let manager = LandManager<RoutedSupersedeState>(
            landFactory: { _ in definition },
            initialStateFactory: { _ in RoutedSupersedeState() },
            transport: transport,
            logger: logger
        )
        let router = LandRouter<RoutedSupersedeState>(
            landManager: manager,
            landTypeRegistry: registry,
            transport: transport,
            allowAutoCreateOnJoin: true,
            transportEncoding: .json,
            maxRefusedHandshakeFrames: refusedBudget
        )
        await transport.setDelegate(router)
        if let joinBudget { await router.setJoinTimeoutForTesting(joinBudget) }
        let landID = LandID(landType: "routed-supersede", instanceId: "one")
        let container = try await manager.getOrCreateLand(landID: landID, definition: definition, initialState: RoutedSupersedeState(), metadata: [:])
        return RoutedSupersedeHarness(transport: transport, router: router, container: container, manager: manager)
    }

    /// A connected session with a fresh key, and the gate its OnJoin resolver holds on.
    func connect() async -> (SessionID, RoutedSupersedeConnection, TestGate) {
        let session = RoutedSupersedeHold.gates.fresh { SessionID("s-routed-\($0)") }
        let connection = RoutedSupersedeConnection()
        await transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        return (session, connection, RoutedSupersedeHold.gates.gate(session))
    }

    /// The routed join of p1, sent from its own task: the transport handles the frame through
    /// the router's join, which parks at the held resolver. `ended` is arrived at once the
    /// router's handling returns.
    func startRoutedJoin(_ session: SessionID, ended: TestGate, playerID: String = "p1", instance: String = "one") throws -> Task<Void, Never> {
        let join = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-1", landType: "routed-supersede", landInstanceId: instance,
            playerID: playerID, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
        let transport = self.transport
        return Task {
            await transport.handleIncomingMessage(sessionID: session, data: join)
            await ended.arrive()
        }
    }

    /// A direct keeper join of p1, which kicks the routed join's pending entry and joins. It
    /// runs in its own task and reports its end through a gate: the test never awaits a call
    /// that a regression could park. True when it ended without an error.
    func directJoin() async -> Bool {
        let keeper = container.keeper
        let ended = TestGate()
        defer { ended.open() }
        let direct = Task { () -> (any Error)? in
            defer { Task { await ended.arrive() } }
            do {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c-direct"), sessionID: SessionID("s-direct"))
                return nil
            } catch {
                return error
            }
        }
        guard await ended.waitForArrivals(1) else {
            Issue.record("the direct join didn't end while the routed join was held")
            return false
        }
        let error = await direct.value
        #expect(error == nil, "the direct join threw \(String(describing: error))")
        return error == nil
    }

    /// Waits for the session's close, then checks that its whole log is the superseded answer
    /// (nothing else sent, nothing after the close) and that the direct join keeps the player:
    /// the land's OnJoin log is `joins`.
    func expectSupersededAnswer(_ connection: RoutedSupersedeConnection, joins: [String] = ["c-direct"], sourceLocation: SourceLocation = #_sourceLocation) async {
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed", sourceLocation: sourceLocation)
        // The events in the message (Review's ruling on the 1c-3 sort, row 86: confirm what the
        // older device hears by mail).
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)", sourceLocation: sourceLocation)
        #expect(await container.keeper.currentState().joins == joins, sourceLocation: sourceLocation)
    }

    /// After the superseded answer: the routed join's handler returns (`ended`), and nothing
    /// reaches the session behind the close. Once the handler and the adapter's writer are
    /// done, a probe frame is sent to the session: behind the close it is dropped, and the
    /// session's log stays the superseded answer; on a session left open it arrives.
    func expectHandlerEndedAndNothingAfterTheClose(_ session: SessionID, _ connection: RoutedSupersedeConnection, ended: TestGate, sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await ended.waitForArrivals(1), "the routed join's handler didn't return", sourceLocation: sourceLocation)
        await container.transportAdapter.waitForOutboundIdleForTesting()
        await transport.sendSessionFrames([SessionFrame(data: Data("probe".utf8), sessionID: session, connectionGeneration: nil, kind: .text)])
        await transport.flushSessionQueues()
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)", sourceLocation: sourceLocation)
    }
}

@Suite("A routed join superseded during its OnJoin resolvers (#860)", .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinSupersededTests {
    @Test("Its JOIN_DENIED is the session's last frame, with the 4017 superseded close behind it; the newer join keeps the player")
    func supersededJoinClosesWith4017() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let (session, connection, gate) = await h.connect()
        defer { gate.open() }
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await gate.waitForArrivals(1) else {
            Issue.record("the routed join's OnJoin resolver never ran")
            return
        }
        guard await h.directJoin() else { return }

        gate.open()
        await h.expectSupersededAnswer(connection)
        await h.expectHandlerEndedAndNothingAfterTheClose(session, connection, ended: routedEnded)
    }

    @Test("The budget runs out during the resolvers, and the handler leaves its supersede to the timer: the timer answers it with the 4017 close")
    func timerAnswersTheLeftSupersede() async throws {
        let h = try await RoutedSupersedeHarness.make(joinBudget: .milliseconds(20))
        let timer = TestGate(), answered = TestGate()
        defer { timer.open(); answered.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.joinBudgetAdmissionAnswered, arrival: 1) { await answered.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        defer { gate.open() }
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await gate.waitForArrivals(1) else {
            Issue.record("the routed join's OnJoin resolver never ran")
            return
        }
        // The timer is held until the admission is in the keeper's join (the resolver holds),
        // whenever the budget runs out: it asks the adapter only after that.
        guard await timer.waitForArrivals(1) else {
            Issue.record("the budget's timer never fired")
            return
        }
        timer.open()
        // The adapter said the admission is in the keeper's join, and the timer is held before
        // it re-checks the attempt (`expiring`).
        guard await answered.waitForArrivals(1) else {
            Issue.record("the budget's timer never asked the adapter")
            return
        }
        guard await h.directJoin() else { return }

        gate.open()
        // The handler saw `.superseded` while the attempt was expiring: it left the answer.
        guard await routedEnded.waitForArrivals(1) else {
            Issue.record("the routed join's handler didn't return")
            return
        }
        #expect(await connection.events.isEmpty, "the handler left its answer to the timer")

        answered.open()
        let adapter = h.container.transportAdapter
        guard adapter.membershipChannel == .mail else {
            await h.expectSupersededAnswer(connection)
            return
        }
        // By mail the budget's end is the join's answer, at once (the maintainer's decision
        // join-timeout-answer, 2026-12-23, in effect by mail with 1c-flip): the client is told the
        // join timed out, not superseded, and the takeover that comes later finds no join of it.
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed")
        let events = await connection.events
        #expect(events == timedOutAnswer, "\(events)")
        #expect(await h.container.keeper.currentState().joins == ["c-direct"], "the direct join keeps the player")
        #expect(await !adapter.isJoined(sessionID: session), "the takeover found the first join bound")
        #expect(await adapter.owedRouterAnswer(of: session) == nil, "an answer is still owed for the first join")
    }

    @Test("The budget's timer runs after the keeper threw, before the router resumed: the timer leaves it to the handler, which answers with the 4017 close")
    func timerAfterTheKeeperThrewLeavesItToTheHandler() async throws {
        let h = try await RoutedSupersedeHarness.make(joinBudget: .milliseconds(20))
        let timer = TestGate(), afterAdmit = TestGate(), leftToHandler = TestGate()
        // `leftToHandler` only signals: the timer passes it at once, as its last step.
        leftToHandler.open()
        defer { timer.open(); afterAdmit.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
            .on(.afterAdmit, arrival: 1) { await afterAdmit.arrive() }
            .on(.joinBudgetLeftToHandler, arrival: 1) { await leftToHandler.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        defer { gate.open() }
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await gate.waitForArrivals(1) else {
            Issue.record("the routed join's OnJoin resolver never ran")
            return
        }
        guard await timer.waitForArrivals(1) else {
            Issue.record("the budget's timer never fired")
            return
        }
        guard await h.directJoin() else { return }

        // The keeper throws `.superseded`; the adapter's admission has returned (its expected
        // admission is gone), and the router is held before it resumes.
        gate.open()
        guard await afterAdmit.waitForArrivals(1) else {
            Issue.record("the routed join's admission didn't return")
            return
        }
        timer.open()
        // The timer asks the adapter, which says the keeper's join started, finds nothing left
        // to answer, clears `expiring` and returns. Only the handler can answer after this.
        guard await leftToHandler.waitForArrivals(1) else {
            Issue.record("the budget's timer didn't leave the attempt to the handler")
            return
        }
        #expect(await connection.events.isEmpty, "the timer didn't take a finished join for one never started")

        afterAdmit.open()
        await h.expectSupersededAnswer(connection)
    }

    @Test("A routed join fenced out at its kick (J2c) by a later join gets the 4017 close, never reaches OnJoin or the admission, and leaves no join bookkeeping")
    func fencedAtTheKickClosesWith4017() async throws {
        // No join budget: no deadline is part of the ordering.
        let h = try await RoutedSupersedeHarness.make(joinBudget: .zero)
        let adapter = h.container.transportAdapter
        // A holds the player; its OnLeave (the routed join's kick of it) is held.
        let sessionA = RoutedLeaveHold.gates.fresh { SessionID("s-a-leave-\($0)") }
        let leaveA = RoutedLeaveHold.gates.gate(sessionA)
        defer { leaveA.open() }
        try await h.container.keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c-a"), sessionID: sessionA)

        let (session, connection, gate) = await h.connect()
        defer { gate.open() }
        let admissionsBefore = await adapter.inTurnAdmissionCountForTesting
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await leaveA.waitForArrivals(1) else {
            Issue.record("the routed join never kicked A")
            return
        }
        // The direct join arrives later and waits for the kick's leave (#943): A's entry is
        // gone, its OnLeave not yet appended.
        let keeper = h.container.keeper
        let direct = Task { () -> (any Error)? in
            do {
                try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c-direct"), sessionID: SessionID("s-direct"))
                return nil
            } catch {
                return error
            }
        }
        defer { direct.cancel() }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(PlayerID("p1"), count: 1) }) else {
            Issue.record("the direct join never waited for the kick's leave")
            return
        }

        // The kick returns: a later join arrived, so the routed join is fenced out, and the
        // direct join joins after A's OnLeave.
        // A is held in its OnLeave resolver: the parked joins haven't joined yet.
        #expect(await keeper.currentState().joins == ["c-a"], "a join got in during A's OnLeave")
        leaveA.open()
        let directEnded = EventLog()
        Task {
            _ = await direct.value
            directEnded.append("ended")
        }
        guard await directEnded.waitFor("ended") else {
            Issue.record("the direct join didn't end after the kick")
            return
        }
        let directError = await direct.value
        #expect(directError == nil, "the direct join threw \(String(describing: directError))")
        await h.expectSupersededAnswer(connection, joins: ["c-a", "c-direct"])
        await h.expectHandlerEndedAndNothingAfterTheClose(session, connection, ended: routedEnded)
        #expect(gate.arrivalCount == 0, "the routed join reached its OnJoin resolvers")
        #expect(await adapter.inTurnAdmissionCountForTesting == admissionsBefore, "the routed join was admitted")
        let bookkeeping = await adapter.joinBookkeepingForTesting(session)
        #expect(bookkeeping.expectedAdmission == false && bookkeeping.memberJoinAttempt == false, "left behind: \(bookkeeping)")
    }

    @Test("A routed join parked behind its player's leave in flight, and superseded by a later join parked behind it too, gets the 4017 close, never reaches OnJoin or the admission, and leaves no join bookkeeping (#943)")
    func parkedLoserClosesWith4017() async throws {
        let h = try await RoutedSupersedeHarness.make(joinBudget: .zero)
        let adapter = h.container.transportAdapter
        let keeper = h.container.keeper
        let player = PlayerID("p1")
        // A holds the player; its own leave is held in OnLeave's resolver.
        let sessionA = RoutedLeaveHold.gates.fresh { SessionID("s-a-leave-\($0)") }
        let leaveA = RoutedLeaveHold.gates.gate(sessionA)
        defer { leaveA.open() }
        try await keeper.join(playerID: player, clientID: ClientID("c-a"), sessionID: sessionA)
        let leaving = Task { try await keeper.leave(playerID: player, clientID: ClientID("c-a"), sessionID: sessionA) }
        guard await leaveA.waitForArrivals(1) else {
            Issue.record("A's leave never reached its OnLeave resolver")
            return
        }

        // The routed join parks behind A's leave.
        let (session, connection, gate) = await h.connect()
        defer { gate.open() }
        let admissionsBefore = await adapter.inTurnAdmissionCountForTesting
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }) else {
            Issue.record("the routed join never parked behind A's leave")
            return
        }
        // A later direct join for the same player: the latest arrival. On the join flow (#954 5c)
        // its intake supersedes the routed join at once (the intake's `player:<requested>`
        // scope), so the routed join ends while A's leave is still held, and the direct join is
        // the one parked behind the leave.
        let direct = Task { () -> (any Error)? in
            do {
                try await keeper.join(playerID: player, clientID: ClientID("c-direct"), sessionID: SessionID("s-direct"))
                return nil
            } catch {
                return error
            }
        }
        defer { direct.cancel() }
        guard await routedEnded.waitForArrivals(1) else {
            Issue.record("the routed join wasn't superseded by the direct join's intake")
            return
        }
        guard await withinHangBound({ await keeper.waitForLeaveEndWaitersForTesting(player, count: 1) }) else {
            Issue.record("the direct join never parked behind A's leave")
            return
        }

        // A's leave ends: both resume; the routed join is fenced out, and the direct one joins.
        // A is held in its OnLeave resolver: the parked joins haven't joined yet.
        #expect(await keeper.currentState().joins == ["c-a"], "a join got in during A's OnLeave")
        leaveA.open()
        // A task's value can't be bounded with a task group: bound it on an event its end
        // appends.
        let leaveEnded = EventLog()
        Task {
            _ = try? await leaving.value
            leaveEnded.append("ended")
        }
        guard await leaveEnded.waitFor("ended") else {
            Issue.record("A's leave didn't end after its release")
            return
        }
        try await leaving.value
        let directEnded = EventLog()
        Task {
            _ = await direct.value
            directEnded.append("ended")
        }
        guard await directEnded.waitFor("ended") else {
            Issue.record("the direct join didn't end after A's leave")
            return
        }
        let directError = await direct.value
        #expect(directError == nil, "the direct join threw \(String(describing: directError))")
        await h.expectSupersededAnswer(connection, joins: ["c-a", "c-direct"])
        #expect(gate.arrivalCount == 0, "the routed join reached its OnJoin resolvers")
        #expect(await adapter.inTurnAdmissionCountForTesting == admissionsBefore, "the routed join was admitted")
        let bookkeeping = await adapter.joinBookkeepingForTesting(session)
        #expect(bookkeeping.expectedAdmission == false && bookkeeping.memberJoinAttempt == false, "left behind: \(bookkeeping)")
    }
}

// The standalone adapter's legacy-join suite (#947) retired with the adapter's join frame
// (#1333 PR C, D1). Its two rows have routed counterparts above: "Its JOIN_DENIED is the
// session's last frame, with the 4017 superseded close behind it" (superseded during OnJoin's
// resolvers) and "A routed join fenced out at its kick (J2c) by a later join gets the 4017
// close" (fenced out at its kick). Both await their handler's return and keep the retired
// helper's probe behind the close (`expectHandlerEndedAndNothingAfterTheClose`).

@Suite("A routed join superseded at its flip (#1443)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinSupersededAtFlipTests {
    /// Admitted in turn, its flip held; a direct join supersedes it. The adapter decides the
    /// 4017 close, and the transport drops the session when it runs it, before the router's
    /// flip answer runs: the JOIN_DENIED goes in the close's writer element (#1443), as
    /// docs/core/failure-handling.md documents (JOIN_DENIED, then 4017). The router is held
    /// at its answer and the transport's report at the router's disconnect entry, so the
    /// router's answer runs after the close was decided and before it was reported.
    @Test("A flip-stage supersede's JOIN_DENIED is the session's last frame, before the 4017 close")
    func flipStageSupersedeOrder() async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 2)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipLimitsForTesting(timeout: .seconds(180), budget: nil)
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), failed = TestGate(), disconnect = TestGate()
        admitted.open()
        defer { failed.open(); disconnect.open() }
        // The transport's report of the 4017 close is held at the router's disconnect entry,
        // before it removes the session: otherwise it can end the attempt first, and the flip's
        // answer never reaches `.flipFailed` (Review-2 on #1346).
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .on(.flipFailed, arrival: 1) { await failed.arrive() }
            .on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let player = PlayerID("p1")
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(player))
        let writer = await adapter.outboundWriter
        await writer.waitForIdle()
        let held = TestGate()
        defer { held.open() }
        AdapterTestPort.holdWriter(writer) { await held.arrive() }
        try #require(await held.waitForArrivals(1))
        let deadlines = await adapter.retirementDeadlineCount()
        try #require(deadlines > 0)
        await adapter.trackDetachedClosesForTesting()
        guard await h.directJoin() else { return }
        // The duplicate kick has no membership to take and cannot split or repeat the element.
        await adapter.repeatKick(player, session, generation)
        #expect(await adapter.supersedeEntryRefusedAfterTake == 0)
        #expect(await adapter.eventsDroppedForJoiningSessions == 2)
        #expect(await adapter.retirementDeadlineCount() == deadlines - 1)
        #expect(await adapter.queuedClosesForTesting().count == 1)
        #expect(writer.backlog.elements == 1)
        #expect(writer.backlog.bytes > 0)
        #expect(writer.closeOnlyElements == 0)
        #expect(await connection.events.isEmpty)
        held.open()
        guard await failed.waitForArrivals(1) else { Issue.record("the router never answered the flip's failure: \(await connection.events)"); return }
        failed.open()
        let answered = await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }
        #expect(answered, "the router's flip answer didn't end")
        // The connection's 4017 close goes out after the transport's report returns, so it is
        // waited for only once the report is released.
        disconnect.open()
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the supersede didn't close the session")
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// The same supersede with no hold on the router: whenever its answer runs, the client
    /// gets JOIN_DENIED, then 4017, and nothing else (#1443).
    @Test("A flip-stage supersede, unheld: JOIN_DENIED is the session's last frame, before the 4017 close")
    func flipStageSupersedeOrderUnheld() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        guard await h.directJoin() else { return }
        // The routed join's OnJoin ran (it was admitted), so the land's log isn't checked here.
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// #1069 §6: admitted in turn, its flip held; the host then removes the player's entry on
    /// the keeper alone. The retire takes the owed router answer and sends the router's prebuilt
    /// JOIN_DENIED with the 4018 close as one writer element; the router's flip answer
    /// (`.removedByHost`) sends nothing. One answer, one close.
    @Test("A flip-stage retire: JOIN_DENIED is the session's last frame, before the 4018 close (#1069)")
    func flipStageRetireOrder() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the retire didn't close the session: \(await connection.events)"); return }
        guard await withinHangBound({ await h.router.waitForNoPendingFlipForTesting() }) else { Issue.record("the router's flip answer didn't end"); return }
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(events == [
            "error:\(ErrorCode.joinDenied.rawValue):Join ended: the host removed the player from the land",
            "close:\(SessionClose.Code.removedByHost)",
        ], "\(events)")
        #expect(await adapter.sessionsRemovedByHost == 1)
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// #1069 §6: admitted, the join answer's decision held before its step: the retire takes
    /// the router's answer (JOIN_DENIED with 4018), and the decision then lands in the retired
    /// cell: no second answer, no second close, one OnLeave.
    @Test("A retire before the join answer's decision: JOIN_DENIED and 4018 once; the decision adds nothing (#1069)")
    func retireBeforeTheDecision() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let decision = TestGate()
        defer { decision.open() }
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await decision.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await decision.waitForArrivals(1) else { Issue.record("the join answer's decision never came"); return }
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await adapter.sessionsRemovedByHost == 1, "control: the leave didn't retire the session")
        decision.open()
        #expect(await routedEnded.waitForArrivals(1), "the routed join's handler didn't return")
        guard await withinHangBound({ await h.router.waitForNoPendingFlipForTesting() }) else { Issue.record("the router's flip answer didn't end"); return }
        #expect(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
        await adapter.waitForOutboundIdleForTesting()
        await h.container.keeper.waitForInFlightWorkForTesting()
        let events = await connection.events
        #expect(events == [
            "error:\(ErrorCode.joinDenied.rawValue):Join ended: the host removed the player from the land",
            "close:\(SessionClose.Code.removedByHost)",
        ], "\(events)")
        #expect(await h.container.keeper.playerCount() == 0)
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// #1069 MF1: ownership exactly once, delivery best-effort. The writer refuses the retire's
    /// element (here: finished), so the 4018 close goes out detached, without the JOIN_DENIED;
    /// the router's later answer finds the answer taken and sends nothing.
    @Test("A flip-stage retire the writer refuses: one detached 4018, no JOIN_DENIED, nothing from the router (#1069)")
    func flipStageRetireWriterRefused() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        _ = await adapter.outboundWriter.finish(timeout: .seconds(1))
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the retire didn't close the session: \(await connection.events)"); return }
        guard await withinHangBound({ await h.router.waitForNoPendingFlipForTesting() }) else { Issue.record("the router's flip answer didn't end"); return }
        await h.transport.flushSessionQueues()
        let events = await connection.events
        #expect(events == ["close:\(SessionClose.Code.removedByHost)"], "\(events)")
        #expect(await adapter.sessionsRemovedByHost == 1)
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// #1069, the router's side: a retire's `.removedByHost` closes the session, so the router
    /// marks it refused when it answers the flip. A frame that arrives before the transport
    /// reports the 4018 close is dropped, never counted: with the budget at 0 a counted refusal
    /// would close with 1008 ahead of the queued denial.
    @Test("A frame after a flip-stage retire, before its close is reported: dropped, no 1008 (#1069)")
    func frameAfterARetireBeforeItsCloseIsDropped() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), disconnect = TestGate()
        admitted.open()
        defer { disconnect.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        guard await withinHangBound({ await h.router.waitForNoPendingFlipForTesting() }) else { Issue.record("the router's flip answer didn't end"); return }
        // Before the transport's report of the close reaches the router.
        let frame = try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-again", landType: "routed-supersede", landInstanceId: "one",
            playerID: "p1", deviceID: nil, metadata: StateUpdateFeature.joinMetadata))
        let droppedBefore = await h.router.framesDroppedAfterRefusalForTesting
        await h.router.onMessage(frame, from: session)
        // Dropped as a refused session's frame (`refusedSessions`, set because `.removedByHost`
        // closes the session), not handled in the handshake the attempt's end returned it to.
        #expect(await h.router.framesDroppedAfterRefusalForTesting == droppedBefore + 1, "the frame wasn't dropped as a refused session's")
        #expect(await h.router.refusedHandshakeFramesForTesting(session) == 0, "the frame was counted as a refusal")
        disconnect.open()
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the retire didn't close the session: \(await connection.events)"); return }
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(events.filter { $0.hasPrefix("close:") } == ["close:\(SessionClose.Code.removedByHost)"], "\(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// #1069, a takeover's worst exit: the kick removes the old session's entry (a
    /// `removed` notice after the binding is gone), then the newer join's connection goes before
    /// its admission. The old session must still end: the takeover's retirement at the kick
    /// ends it with 4017, whatever becomes of the newer join.
    @Test("A takeover whose joining connection goes after the kick, before its admission: the old session still ends with 4017 (#1069)")
    func takeoverJoinerGoneBeforeAdmissionStillEndsTheOldSession() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        let (old, oldConnection, oldGate) = await h.connect()
        oldGate.open()
        let oldEnded = TestGate()
        defer { oldEnded.open() }
        let oldJoin = try h.startRoutedJoin(old, ended: oldEnded)
        defer { oldJoin.cancel() }
        #expect(await oldEnded.waitForArrivals(1), "the old join's handler didn't return")
        #expect(await withinHangBound { await oldConnection.waitFor { $0.contains("joinResponse") } }, "control: the old join wasn't answered")
        // The newer join of p1 parks in its OnJoin resolvers: intake ran, so the kick did.
        let (new, _, newGate) = await h.connect()
        defer { newGate.open() }
        let newEnded = TestGate()
        defer { newEnded.open() }
        let newJoin = try h.startRoutedJoin(new, ended: newEnded)
        defer { newJoin.cancel() }
        guard await newGate.waitForArrivals(1) else {
            Issue.record("the newer join's OnJoin resolver never ran")
            return
        }
        await h.transport.handleDisconnection(sessionID: new)
        newGate.open()
        let closed = await withinHangBound { await oldConnection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the old session was never closed"); return }
        let oldEvents = await oldConnection.events
        #expect(oldEvents.last == "close:\(SessionClose.Code.superseded)", "\(oldEvents)")
        #expect(await adapter.isJoined(sessionID: old) == false, "the old session is still bound")
        #expect(await adapter.sessionsRemovedByHost == 0)
    }

    /// #1069 §6: flipped, then the host removes the player's entry: the router answered the
    /// join's success already, so the retire closes the session only, behind its frames.
    @Test("A retire after the flip: the join's frames, then the 4018 close, no JOIN_DENIED (#1069)")
    func retireAfterTheFlipClosesOnly() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        #expect(await routedEnded.waitForArrivals(1), "the routed join's handler didn't return")
        #expect(await withinHangBound { await connection.waitFor { $0.contains("joinResponse") } }, "the join wasn't answered")
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the retire didn't close the session: \(await connection.events)"); return }
        let events = await connection.events
        #expect(events.first == "joinResponse", "\(events)")
        #expect(events.last == "close:\(SessionClose.Code.removedByHost)", "\(events)")
        #expect(!events.contains { $0.hasPrefix("error:") }, "a JOIN_DENIED after the flip's success: \(events)")
        #expect(events.filter { $0.hasPrefix("close:") }.count == 1, "\(events)")
    }
}

// DEBUG only from here: these rows drive the adapter's test seams (commit seams, the writer-input
// recorder, the writer-drop and supersede seams), which release builds don't compile; CI's
// turns-release job builds this target in release.
#if DEBUG

/// #1451: a routed in-turn join whose flip already failed (timeout, or inbound overflow) and that
/// is then superseded before the router's failure answer goes out. Through the router the
/// session's last frame is `JOIN_DENIED`, then the 4017 close (docs/core/failure-handling.md),
/// whichever of the router's two hops back into the adapter the supersede lands in: before
/// `forgetFlipWaiter` (held at `.flipEnded`) or after it (held at `.flipFailed`). B3-3d PR 1b
/// (plan `Notes/plans/2026-12-13-b3-3d-one-join-chain.md` §R6.2, rows r23a–d).
@Suite("A routed join superseded after its flip failed (#1451)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinSupersededAfterFlipFailureTests {
    enum Window { case beforeForget, afterForget }
    enum Failure { case timeout, eventOverflow, inboundOverflow }

    /// Admits a routed join with its flip held, fails its flip, holds the router in `window`,
    /// supersedes the join with a direct one, then releases the router. Returns the session's
    /// frames once it closed and the router's flip answer ended.
    private func failThenSupersede(_ failure: Failure, at window: Window, evictEndedSessions: Bool = false) async throws -> [String] {
        var handed: [SessionFrame] = []
        return try await failThenSupersede(failure, at: window, evictEndedSessions: evictEndedSessions, handed: &handed)
    }

    /// `handed`: the frames handed to the adapter's outbound path for the session.
    private func failThenSupersede(_ failure: Failure, at window: Window, evictEndedSessions: Bool, handed: inout [SessionFrame]) async throws -> [String] {
        let h = try await RoutedSupersedeHarness.make(joinEvents: failure == .eventOverflow ? 3 : 0)
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        if failure == .eventOverflow { await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20) }
        if failure == .inboundOverflow { await adapter.setDeferredInboundLimitForTesting(count: 1, bytes: 1 << 20) }
        let admitted = TestGate(), held = TestGate()
        admitted.open()
        defer { held.open() }
        let point: LandRouterHoldPoint = window == .beforeForget ? .flipEnded : .flipFailed
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .on(point, arrival: 1) { await held.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return [] }
        switch failure {
        case .timeout:
            guard let fire = await adapter.flipTimeoutForTesting(session) else { Issue.record("no flip waiter"); return [] }
            await fire()
        case .eventOverflow:
            // The held events went over the bound in the commit that admitted the join.
            break
        case .inboundOverflow:
            for tag in ["a", "b"] {
                let frame = try JSONEncoder().encode(TransportMessage.action(
                    requestID: "a-\(tag)",
                    action: ActionEnvelope(typeIdentifier: "RoutedSupersedeAction", payload: AnyCodable(tag))
                ))
                await h.transport.handleIncomingMessage(sessionID: session, data: frame)
            }
        }
        guard await held.waitForArrivals(1) else { Issue.record("the router's flip answer never reached \(point): \(await connection.events)"); return [] }
        // The flip failed for this row's reason, and only once, before the supersede.
        let reason: JoinFlipError = switch failure {
        case .timeout: .timeout
        case .eventOverflow: .eventOverflow
        case .inboundOverflow: .inboundOverflow
        }
        let failures = await adapter.inTurnJoinFailures
        #expect(failures == [reason: 1], "the flip's failure before the supersede: \(failures)")
        guard await h.directJoin() else { return [] }
        // r23g: the supersede's entry in the bounded `endedSessions` is evicted before the router
        // resumes, so exactly once can't rest on that set.
        if evictEndedSessions { await adapter.setEndedSessionCapacityForTesting(1) }
        held.open()
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed")
        await adapter.setJoinFlipHeldForTesting(false)
        #expect(await adapter.owedRouterAnswer(of: session) == nil, "the router's answer is still owed")
        handed = await adapter.outboundInputForTesting?[session] ?? []
        return await connection.events
    }

    @Test("r23a: flip timed out, superseded before the router drops the waiter: JOIN_DENIED, then 4017")
    func timeoutThenSupersedeBeforeForget() async throws {
        let events = try await failThenSupersede(.timeout, at: .beforeForget)
        #expect(events == supersededAnswer, "\(events)")
    }

    @Test("r23b: flip timed out, superseded after the router dropped the waiter: JOIN_DENIED, then 4017")
    func timeoutThenSupersedeAfterForget() async throws {
        let events = try await failThenSupersede(.timeout, at: .afterForget)
        #expect(events == supersededAnswer, "\(events)")
    }

    /// #546 B3-3d 1c-2c (§R6.3 cell 4a, Codex C-M3): the overflow fails the waiter in the commit
    /// that admits the join, before the answer's decision, so the join is never bound: the newer
    /// join of the player has no bound session to supersede, and the router answers the join's
    /// own failure, as r30 does. Before 1c-2c the end bound it anyway and the supersede answered.
    @Test("r23c: held-event overflow in the admitting commit, then a newer join: the overflow's answer, then close 1000 (the join was never bound)")
    func overflowThenSupersedeBeforeForget() async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed")
        // The newer join of the player, after the answer: nothing of the old join to supersede.
        _ = await h.directJoin()
        await adapter.setJoinFlipHeldForTesting(false)
        let events = await connection.events
        #expect(events == ["error:JOIN_EVENT_OVERFLOW:Too many events were held for the joining session", "close:1000"], "\(events)")
    }

    /// r26h (plan §R6.3 "W before Z", #546 B3-3d 1c-2c): the overflow fails the waiter in the
    /// admitting commit (W), the answer is held before its step, and the teardown's ticket end
    /// (Z) comes first. W outranks Z: the overflow's answer, then close 1000, no land-closed
    /// answer.
    @Test("r26h: an overflow-failed waiter, then the teardown before the answer's step: the overflow's answer, no landClosed")
    func overflowFailedWaiterOutranksTheTeardown() async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let answer = TestGate()
        defer { answer.open() }
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.joinAnswerStep, arrival: 1) { await answer.arrive() }.hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        try #require(await answer.waitForArrivals(1, within: testHangBound), "the join's answer never reached its step")
        await adapter.endSessionTicketsForTeardown()
        answer.open()
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed")
        await adapter.setJoinFlipHeldForTesting(false)
        let events = await connection.events
        #expect(events == ["error:JOIN_EVENT_OVERFLOW:Too many events were held for the joining session", "close:1000"], "W didn't outrank Z: \(events)")
    }

    @Test("r23d: inbound overflow, superseded after the router dropped the waiter: JOIN_DENIED, then 4017")
    func overflowThenSupersedeAfterForget() async throws {
        let events = try await failThenSupersede(.inboundOverflow, at: .afterForget)
        #expect(events == supersededAnswer, "\(events)")
    }

    @Test("r23g: flip timed out, superseded, its endedSessions entry evicted before the router resumes: JOIN_DENIED once, then 4017")
    func timeoutThenSupersedeWithEviction() async throws {
        var handed: [SessionFrame] = []
        let events = try await failThenSupersede(.timeout, at: .afterForget, evictEndedSessions: true, handed: &handed)
        #expect(events == supersededAnswer, "\(events)")
        // At the writer's input: the wire can't show a late frame queued behind the 4017 close.
        // The timeout's error is a JOIN_DENIED too, so the rows compare the message.
        let errors = handed.compactMap(errorText)
        #expect(errors == [supersededAnswer[0]], "the error frames handed to the writer for the session: \(errors)")
    }

    /// r23i (plan §R6.2, rev 10): the flip commit enqueued A's JoinResponse and firstSync; the
    /// router is held before it handles the success, and a newer join of A's player supersedes
    /// A. The success was already answered on the wire, so the supersede sends no JOIN_DENIED:
    /// the session gets its join frames, then the 4017 close. Guards M-R10.1 (the commit not
    /// taking the router's answer, so the supersede answers again).
    @Test("r23i: flipped, superseded before the router handles the success: the join's frames, then 4017, no JOIN_DENIED")
    func successThenSupersedeAnswersOnce() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let held = TestGate()
        defer { held.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.flipEnded, arrival: 1) { await held.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await held.waitForArrivals(1) else { Issue.record("the flip's answer never started: \(await connection.events)"); return }
        guard await h.directJoin() else { return }
        held.open()
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the session wasn't closed")
        let events = await connection.events
        #expect(events.first == "joinResponse", "the JoinResponse went out first: \(events)")
        #expect(events.last == "close:\(SessionClose.Code.superseded)", "\(events)")
        #expect(!events.contains { $0.hasPrefix("error:") }, "no JOIN_DENIED after a JoinResponse: \(events)")
        #expect(events.filter { $0.hasPrefix("close:") }.count == 1, "\(events)")
    }
}

/// B3-3d plan §R6.2 rows r23k-2 and r23k-3 (rev 12): two routed joins, A (p1) and C (p2), ready
/// for the same flip commit; A is superseded inside the commit (the adapter's half), after its
/// plan holds A's JoinResponse and firstSync and before the flip loop, so the loop's guard skips
/// A (its joining record is gone). Expect nothing of A's join handed to the writer (no
/// JoinResponse, no firstSync, no held event): only the supersede's JOIN_DENIED; and C flips in
/// that commit. r23k-1, the failed take with A's record kept, comes with the take.
@Suite("A routed join superseded inside its flip commit (#546 B3-3d r23k)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinSupersededInCommitTests {
    enum InCommit { case failedTake, supersede, supersedeEvicted }

    private func supersedeInCommit(evictEnded: Bool) async throws -> (a: [String], c: [String]) {
        try await endInCommit(evictEnded ? .supersedeEvicted : .supersede)
    }

    private func endInCommit(_ mode: InCommit) async throws -> (a: [String], c: [String]) {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), forwarding = TestGate()
        admitted.open()
        // r23k-1 holds the lag close's forwarded disconnect, to read A's waiter before that
        // close's path resolves it.
        if mode != .failedTake { forwarding.open() }
        defer { forwarding.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await admitted.arrive() }
            .on(.disconnectForwarding, arrival: 1) { await forwarding.arrive() }
            .hook)
        let (a, aConnection, aGate) = await h.connect()
        let (c, cConnection, cGate) = await h.connect()
        aGate.open(); cGate.open()
        let aEnded = TestGate(), cEnded = TestGate()
        defer { aEnded.open(); cEnded.open() }
        let aJoin = try h.startRoutedJoin(a, ended: aEnded)
        defer { aJoin.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("A was never admitted"); return ([], []) }
        let cJoin = try h.startRoutedJoin(c, ended: cEnded, playerID: "p2")
        defer { cJoin.cancel() }
        guard await admitted.waitForArrivals(2) else { Issue.record("C was never admitted"); return ([], []) }
        // The joins' `sessionJoined` lines, and a frame A sent while joining (deferred to its flip).
        let joinedLines = Mutex<[String]>([])
        await adapter.attachLifecycleLog(LandLifecycleLog(write: { line in joinedLines.withLock { $0.append(line) } }), instance: 1)
        if mode == .failedTake {
            let frame = try JSONEncoder().encode(TransportMessage.action(
                requestID: "a-deferred",
                action: ActionEnvelope(typeIdentifier: "RoutedSupersedeAction", payload: AnyCodable("a"))
            ))
            await h.transport.handleIncomingMessage(sessionID: a, data: frame)
        }
        await adapter.setCommitSeamForTesting(.afterPlan) { adapter in
            switch mode {
            case .failedTake:
                // A production owner that takes A's answer and keeps A's joining record: the
                // lag close (`endAndCloseSession`). The loop's guard passes, and the failed take
                // is what stops A's flip. The close's path (its disconnect) resolves A's waiter.
                adapter.endAndCloseSessionForTesting(a, code: SessionClose.Code.slowConsumer)
            case .supersede, .supersedeEvicted:
                adapter.supersedeForTesting(a, of: PlayerID("p1"))
                if mode == .supersedeEvicted {
                    adapter.setEndedSessionCapacityForTesting(1)
                    adapter.insertEndedSessionForTesting(SessionID("s-evicts-a"))
                }
            }
        }
        await adapter.setJoinFlipHeldForTesting(false)
        if mode != .failedTake {
            #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the flips' answers didn't end")
        }
        #expect(await withinHangBound { await cConnection.waitFor { $0.contains("joinResponse") && $0.contains("frame") } }, "C never flipped: no JoinResponse and firstSync")
        let handed = await adapter.outboundInputForTesting?[a] ?? []
        if mode == .failedTake {
            #expect(handed.isEmpty, "A's frames handed to the writer: \(handed.count)")
            #expect(await adapter.isJoining(a), "A's joining record was removed: the failed take, not the guard, must stop the flip")
            #expect(await adapter.owedRouterAnswer(of: a) == nil)
            #expect(await adapter.failedCommitTakesForTesting == [a], "A passed the guard and its take failed")
            #expect(await adapter.isJoinFailedForTesting(a), "A's join isn't marked failed")
            #expect(await adapter.inTurnJoinFlips == 1, "only C's flip counts")
            #expect(await adapter.syncLagUnackedCountForTesting(a) == nil, "A is lag-tracked")
            #expect(await adapter.inboundAfterFlipCount(a) == nil, "A has an inbound drain for its deferred frame")
            // The commit left A's waiter alone: still unresolved while the close's disconnect is
            // held before it reaches the adapter.
            let atCommit = await adapter.flipWaiterResultForTesting(a)
            #expect(atCommit == "unresolved", "A's waiter after the commit: \(String(describing: atCommit))")
            let lines = joinedLines.withLock { $0 }.filter { $0.contains("\"sessionJoined\"") }
            #expect(!lines.contains { $0.contains("\"\(a.rawValue)\"") }, "A's join was logged: \(lines)")
            #expect(lines.contains { $0.contains("\"\(c.rawValue)\"") }, "control: C's join is logged: \(lines)")
            // The close's path: its disconnect reaches the adapter, which resolves A's waiter
            // (`.disconnected`), and the router's answer for A ends with no frame.
            #expect(await withinHangBound { await forwarding.waitForArrivals(1) }, "the lag close's disconnect was never forwarded")
            forwarding.open()
            #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "A's flip answer didn't end")
            let afterClose = await adapter.flipWaiterResultForTesting(a)
            #expect(afterClose == nil, "A's waiter outlived its close's path: \(String(describing: afterClose))")
            // Why it's gone: the close's disconnect failed A's join (`.disconnected`), once.
            let failures = await adapter.inTurnJoinFailures
            #expect(failures == [.disconnected: 1], "A's join failures: \(failures)")
            // The transport issues the connection close after the disconnect, so wait for it.
            #expect(await withinHangBound { await aConnection.waitFor { $0.contains { $0.hasPrefix("close:") } } }, "A's connection wasn't closed")
            #expect(!(await adapter.isJoining(a)), "A's joining record outlived its close's path")
            let aEvents = await aConnection.events
            #expect(aEvents == ["close:\(SessionClose.Code.slowConsumer)"], "A gets the lag close only: \(aEvents)")
            return (aEvents, await cConnection.events)
        }
        #expect(await withinHangBound { await aConnection.waitFor { $0.contains { $0.hasPrefix("close:") } } }, "A wasn't closed")
        #expect(handed.compactMap(errorText) == [supersededAnswer[0]] && handed.count == 1,
                "A's frames handed to the writer: \(handed.count), errors \(handed.compactMap(errorText))")
        #expect(await adapter.owedRouterAnswer(of: a) == nil, "A's answer is still owed")
        return (await aConnection.events, await cConnection.events)
    }

    @Test("r23k-1: A's answer taken by another owner inside the commit, its record kept: the failed take stops A's flip; C flips")
    func failedTakeInTheCommitDropsOnlyThatJoin() async throws {
        let (a, c) = try await endInCommit(.failedTake)
        #expect(!a.contains("joinResponse") && !a.contains("frame"), "A's join frames went out: \(a)")
        #expect(c.contains("joinResponse") && c.contains("frame") && !c.contains { $0.hasPrefix("close:") }, "\(c)")
    }

    @Test("r23k-2: superseded inside the commit, skipped by the flip loop: no JoinResponse or firstSync for A; C flips")
    func supersedeBeforeTheCommitSkipsThatJoin() async throws {
        let (a, c) = try await supersedeInCommit(evictEnded: false)
        #expect(!a.contains("joinResponse") && !a.contains("frame"), "A's join frames went out: \(a)")
        #expect(a.last == "close:\(SessionClose.Code.superseded)", "\(a)")
        #expect(!c.contains { $0.hasPrefix("close:") }, "\(c)")
    }

    @Test("r23k-3: superseded inside the commit, its endedSessions entry evicted: no JoinResponse or firstSync for A; C flips")
    func supersedeBeforeTheCommitWithEviction() async throws {
        let (a, c) = try await supersedeInCommit(evictEnded: true)
        #expect(!a.contains("joinResponse") && !a.contains("frame"), "A's join frames went out: \(a)")
        #expect(a.last == "close:\(SessionClose.Code.superseded)", "\(a)")
        #expect(!c.contains { $0.hasPrefix("close:") }, "\(c)")
    }
}

/// An error frame as the connection logs it (`error:<code>:<message>`), nil for any other frame.
private func errorText(_ frame: SessionFrame) -> String? {
    guard let message = try? JSONDecoder().decode(TransportMessage.self, from: frame.data),
          case .error(let payload) = message.payload else { return nil }
    return "error:\(payload.code):\(payload.message)"
}

/// B3-3d plan §R6.2 row r23h, the 4016 case: a close while a waiter-backed routed join is in
/// flight (admitted, its flip held). The land fails; its teardown closes every session with 4016.
/// Expect the 4016 close as the session's last event, with no frame after it: the router's later
/// answer to the failed flip sends nothing the client can see. The obligation-state half (the
/// close took the obligation; `routerAnswerOwed` empty) comes with the take.
@Suite("A routed join in flight when its land fails (#546 B3-3d r23h)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinInFlightAtLandFailureTests {
    @Test("r23h (4016): the land fails while the join's flip is held: the 4016 close, and nothing after it")
    func landFailureClosesTheJoinOnce() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        await h.container.keeper.failLandForTesting(LandFailure(
            kind: .syncPlan, detail: "r23h", position: LandFailurePosition(stage: .syncPhase)))
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the land's failure didn't close the session")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        #expect(await withinHangBound { await routedEnded.waitForArrivals(1) }, "the routed join's handling didn't end")
        let events = await connection.events
        #expect(events == ["close:\(SessionClose.Code.landFailed)"], "\(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }
}

/// B3-3d plan §R6.2 row r23i-gate (rev 11): the land's output gate closes between the flip loop
/// and the enqueue, after the commit resolved A's waiter with its success. The failure's teardown
/// then closes A with 4016. Expect no JoinResponse, the 4016 close, and no router frame. The
/// obligation-state half (the commit, not the close, took the answer) comes with the take.
@Suite("A flipped join whose land fails before its frames go out (#546 B3-3d r23i-gate)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinGateClosedAtCommitTests {
    @Test("r23i-gate: the gate closes after the flip loop, before the enqueue: no JoinResponse, the 4016 close, no router frame")
    func gateClosedBeforeTheEnqueue() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let failure = LandFailure(kind: .syncPlan, detail: "r23i-gate", position: LandFailurePosition(stage: .syncPhase))
        let atEnqueue = SeamRecord()
        await adapter.setCommitSeamForTesting(.beforeEnqueue) { adapter in
            atEnqueue.note(adapter, session)
            adapter.outputGate.close(failure)
        }
        await adapter.setJoinFlipHeldForTesting(false)
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        await h.container.keeper.failLandForTesting(failure)
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the land's failure didn't close the session")
        let events = await connection.events
        #expect(events == ["close:\(SessionClose.Code.landFailed)"], "\(events)")
        #expect((await adapter.outboundInputForTesting?[session] ?? []).isEmpty, "frames were handed to the writer for the session")
        #expect(atEnqueue.tookAndFlipped, "the commit hadn't taken the answer and flipped A before its enqueue: \(String(describing: atEnqueue.seen.withLock { $0 }))")
    }
}


/// B3-3d plan §R6.2 row r23f (rev 8): attempt A's flip-failure answer is held at `.flipFailed`
/// while a supersede answers A (JOIN_DENIED, 4017), `endedSessions` churns past A, and a new
/// connection under the same session ID starts attempt B, admitted with its flip held. Release
/// A's answer. Expect B's attempt intact (still joining, in the router and the adapter) and zero
/// frames and zero closes on B's connection from A's late answer.
@Suite("An old attempt's late answer after its session ID came back (#546 B3-3d r23f)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinLateAnswerAfterReconnectTests {
    @Test("r23f: A's late failure answer sends nothing to B's connection, and B stays joining")
    func lateAnswerLeavesTheNewerAttemptAlone() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), held = TestGate(), handled = TestGate()
        admitted.open()
        handled.open()
        defer { held.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await admitted.arrive() }
            .on(.flipFailed, arrival: 1) { await held.arrive() }
            .on(.flipFailureHandled, arrival: 1) { await handled.arrive() }
            .hook)
        let (session, aConnection, gate) = await h.connect()
        gate.open()
        let aEnded = TestGate()
        defer { aEnded.open() }
        let aJoin = try h.startRoutedJoin(session, ended: aEnded)
        defer { aJoin.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("A was never admitted"); return }
        guard let fire = await adapter.flipTimeoutForTesting(session) else { Issue.record("no flip waiter for A"); return }
        await fire()
        guard await held.waitForArrivals(1) else { Issue.record("A's answer never reached .flipFailed"); return }
        guard await h.directJoin() else { return }
        #expect(await withinHangBound { await aConnection.waitFor { $0.contains { $0.hasPrefix("close:") } } }, "A wasn't closed")
        // The server's callback for the 4017 close: the transport holds a server-closed ID until it.
        await h.transport.handleDisconnection(sessionID: session)
        // Churn `endedSessions` past A, then a new connection under A's ID joins as another player.
        await adapter.setEndedSessionCapacityForTesting(1)
        await adapter.insertEndedSessionForTesting(SessionID("s-evicts-a"))
        let bConnection = RoutedSupersedeConnection()
        await h.transport.handleConnection(sessionID: session, connection: bConnection, authInfo: nil)
        let bEnded = TestGate()
        defer { bEnded.open() }
        let bJoin = try h.startRoutedJoin(session, ended: bEnded, playerID: "p3")
        defer { bJoin.cancel() }
        guard await admitted.waitForArrivals(2, within: .seconds(5)) else {
            Issue.record("B was never admitted: B \(await bConnection.events), router joining \(await h.router.isJoining(session)), adapter joining \(await adapter.isJoining(session))")
            return
        }
        let bOwed = await adapter.owedRouterAnswer(of: session)
        #expect(bOwed != nil, "no answer owed for B")
        held.open()
        // A's flip answer runs in its own task: wait for its end, not for A's message handler.
        #expect(await withinHangBound { await handled.waitForArrivals(1) }, "A's flip answer didn't end")
        #expect(await adapter.owedRouterAnswer(of: session) === bOwed, "A's late answer took or replaced B's owed answer")
        let bEvents = await bConnection.events
        #expect(bEvents.isEmpty, "A's late answer reached B's connection: \(bEvents)")
        #expect(await h.router.isJoinPending(session), "B's attempt was ended by A's late answer")
        #expect(await adapter.isJoining(session), "B's joining record was torn down by A's late answer")
        await adapter.setJoinFlipHeldForTesting(false)
    }
}

/// B3-3d plan §R6.2 rows r23h (the writer's drop close) and r23i-writer (rev 11): the writer drops
/// an element over its ceiling (a one-shot seam answers the next element as dropped), and the drop
/// closes every session it addressed by ID. r23h: the element is a frame addressed to A while A's
/// routed join is in flight (admitted, its flip held). r23i-writer: the element is A's flip
/// commit (JoinResponse, firstSync). Expect A closed, no JoinResponse, and no router frame. The
/// obligation-state half (the close, or the commit, took the answer) comes with the take.
@Suite("A routed join whose writer element is dropped (#546 B3-3d r23h, r23i-writer)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinWriterDropTests {
    enum Dropped { case frameToTheJoiningSession, flipCommit }

    private func dropWhileJoining(_ dropped: Dropped) async throws -> [String] {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return [] }
        let atEnqueue = SeamRecord()
        await adapter.dropNextWriterElementForTesting()
        switch dropped {
        case .frameToTheJoiningSession:
            await adapter.enqueueOutbound(Data("{}".utf8), to: session, kind: .text)
        case .flipCommit:
            await adapter.setCommitSeamForTesting(.beforeEnqueue) { adapter in atEnqueue.note(adapter, session) }
            await adapter.setJoinFlipHeldForTesting(false)
        }
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the drop didn't close the session")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        #expect(await withinHangBound { await routedEnded.waitForArrivals(1) }, "the routed join's handling didn't end")
        #expect(await adapter.outboundCeilingDisconnectCount() == 1)
        if dropped == .flipCommit {
            #expect(atEnqueue.tookAndFlipped, "the commit hadn't taken the answer and flipped A before the drop: \(String(describing: atEnqueue.seen.withLock { $0 }))")
        }
        await adapter.setJoinFlipHeldForTesting(false)
        let events = await connection.events
        // The drop's close by ID (#1399 M2), and the land didn't fail (#1711 r1, kit #9: the owed
        // close, lost, would leave no close; a refused owe would fail the land).
        #expect(events.last == "close:\(SessionClose.normal.code)", "\(events)")
        #expect(adapter.outputGate.failure == nil, "the drop failed the land")
        return events
    }

    @Test("r23h (writer drop): a frame to the joining session is dropped over the ceiling: the close, and nothing after it")
    func writerDropClosesTheJoinOnce() async throws {
        let events = try await dropWhileJoining(.frameToTheJoiningSession)
        #expect(events.count == 1 && events.last?.hasPrefix("close:") == true, "\(events)")
    }

    @Test("r23i-writer: the flip commit's element is dropped over the ceiling: no JoinResponse, the close, no router frame")
    func flipCommitDroppedClosesTheJoinOnce() async throws {
        let events = try await dropWhileJoining(.flipCommit)
        #expect(events.count == 1 && events.last?.hasPrefix("close:") == true, "\(events)")
    }
}

/// B3-3d plan §R6.2 row r23h, the lag close (`endAndCloseSession`): a session is lag-tracked only
/// once its join flipped, so the close lands after the flip commit and before the router handles
/// the success (held at `.flipEnded`). Expect the join's frames, then the lag close, and no router
/// frame. The obligation-state half comes with the take.
@Suite("A flipped join lag-closed before the router answers (#546 B3-3d r23h)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinLagCloseTests {
    @Test("r23h (lag close): closed after the flip, before the router handles the success: the join's frames, then the close, no router frame")
    func lagCloseAfterTheFlipAnswersOnce() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        let held = TestGate()
        defer { held.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.flipEnded, arrival: 1) { await held.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await held.waitForArrivals(1) else { Issue.record("the flip's answer never started: \(await connection.events)"); return }
        await adapter.endAndCloseSessionForTesting(session, code: SessionClose.Code.slowConsumer)
        held.open()
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the lag close didn't close the session")
        let events = await connection.events
        #expect(events.first == "joinResponse", "\(events)")
        #expect(events.last == "close:\(SessionClose.Code.slowConsumer)", "\(events)")
        #expect(!events.contains { $0.hasPrefix("error:") }, "a router frame after the close: \(events)")
        #expect(events.filter { $0.hasPrefix("close:") }.count == 1, "\(events)")
    }
}


/// B3-3d plan §R6.2 row r23e: every exit of a waiter-backed routed attempt settles the router's
/// owed answer once. One case per exit on today's paths, each driven with the join's flip held:
/// the flip commit (a success), the router's final frame (a flip timeout), the disconnect, the
/// land's failure close (4016), the writer's drop close, and the teardown's `.landClosed`.
/// Expect `routerAnswerOwed` without the attempt once the attempt ended, and at most one answer
/// on the wire. The frame halves are pinned elsewhere (r23a–k, #911's rows, the TakeoverRetires
/// `landClosedWire` rows, `timerAnswersTheLeftSupersede`).
@Suite("Every router exit settles the owed answer (#546 B3-3d r23e)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RouterExitSettlesTheObligationTests {
    enum Exit: String, CaseIterable, Sendable { case success, flipTimeout, disconnect, landFailure, writerDrop, landClosed }

    @Test("r23e: each exit leaves no owed router answer", arguments: Exit.allCases)
    func everyRouterExitSettlesItsObligation(_ exit: Exit) async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        // The handler returned (its flip wait counted), so its stale-admission cleanup can't be
        // what settles the answer.
        #expect(await withinHangBound { await routedEnded.waitForArrivals(1) }, "the routed join's handling didn't return")
        #expect(await adapter.owedRouterAnswer(of: session) != nil, "no answer owed for a waiter-backed attempt")
        switch exit {
        case .success:
            await adapter.setJoinFlipHeldForTesting(false)
        case .flipTimeout:
            guard let fire = await adapter.flipTimeoutForTesting(session) else { Issue.record("no flip waiter"); return }
            await fire()
        case .disconnect:
            await h.transport.handleDisconnection(sessionID: session)
        case .landFailure:
            await h.container.keeper.failLandForTesting(LandFailure(
                kind: .syncPlan, detail: "r23e", position: LandFailurePosition(stage: .syncPhase)))
        case .writerDrop:
            await adapter.dropNextWriterElementForTesting()
            await adapter.enqueueOutbound(Data("{}".utf8), to: session, kind: .text)
        case .landClosed:
            await adapter.endSessionTicketsForTeardown()
        }
        // The handler's return first: its flip wait is counted before it returns, so the pending
        // flip count can't read 0 before the wait began.
        #expect(await withinHangBound { await routedEnded.waitForArrivals(1) }, "the routed join's handling didn't end")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        if exit == .disconnect { await h.router.waitForDisconnectForwardsForTesting() }
        if exit == .landFailure {
            // #546 B3-1c PR 4: the forwarded disconnect comes after the land's permanent end,
            // which took no transfer for it; its prepared waiter failure is still notified, once.
            await h.router.waitForDisconnectForwardsForTesting()
            #expect(await adapter.inTurnJoinFailures == [.disconnected: 1], "the routed join's flip didn't end once with .disconnected")
        }
        #expect(await adapter.owedRouterAnswer(of: session) == nil, "\(exit): the router's answer is still owed")
        let events = await connection.events
        #expect(events.filter { $0.hasPrefix("error:") }.count <= 1, "\(exit): \(events)")
        #expect(events.filter { $0.hasPrefix("close:") }.count <= 1, "\(exit): \(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }
}

/// B3-3d plan §R6.2 rows r23h, at the close's own decision (Codex T on #1497): a close that ends
/// an in-flight routed join takes its owed answer itself. The transport's disconnect that the
/// close causes would also clear it (its `.endSession` step), so the forwarded disconnect is held
/// before it reaches the adapter, and the obligation is read there.
@Suite("A close that ends a routed join takes its answer at its decision (#546 B3-3d r23h)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinCloseTakesTheAnswerTests {
    enum Close: CaseIterable, Sendable { case landFailure, writerDrop, lagClose }

    @Test("r23h: each close takes the owed answer before the disconnect reaches the adapter", arguments: Close.allCases)
    func closeTakesTheAnswerAtItsDecision(_ close: Close) async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), forwarding = TestGate()
        admitted.open()
        defer { forwarding.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .on(.disconnectForwarding, arrival: 1) { await forwarding.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        #expect(await withinHangBound { await routedEnded.waitForArrivals(1) }, "the routed join's handling didn't return")
        #expect(await adapter.owedRouterAnswer(of: session) != nil, "control: an answer is owed")
        switch close {
        case .landFailure:
            await h.container.keeper.failLandForTesting(LandFailure(
                kind: .syncPlan, detail: "r23h", position: LandFailurePosition(stage: .syncPhase)))
        case .writerDrop:
            await adapter.dropNextWriterElementForTesting()
            await adapter.enqueueOutbound(Data("{}".utf8), to: session, kind: .text)
        case .lagClose:
            await adapter.endAndCloseSessionForTesting(session, code: SessionClose.Code.slowConsumer)
        }
        #expect(await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }, "the \(close) didn't close the session")
        guard await forwarding.waitForArrivals(1, within: .seconds(10)) else { Issue.record("the close's disconnect was never forwarded"); return }
        #expect(await adapter.owedRouterAnswer(of: session) == nil, "\(close): the close didn't take the owed answer; only the disconnect would")
        forwarding.open()
        #expect(await withinHangBound { await routedEnded.waitForArrivals(1) }, "the routed join's handling didn't end")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        let events = await connection.events
        #expect(events.filter { $0.hasPrefix("close:") }.count == 1 && !events.contains { $0.hasPrefix("error:") }, "\(close): \(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }
}

/// B3-3d plan §R6.2 (Codex T1 on #1497): a final frame for an older attempt that passes the
/// connection generation guard (the same connection) still finds the newer attempt's obligation
/// by identity: it sends nothing, closes nothing, and leaves that obligation.
@Suite("A stale final frame past the generation guard (#546 B3-3d r23f)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinStaleFinalFrameTests {
    @Test("r23f-identity: a final frame naming another attempt, on the current connection, does nothing")
    func staleAttemptFinalFrameDoesNothing() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let owed = await adapter.owedRouterAnswer(of: session)
        #expect(owed != nil, "control: an answer is owed")
        let generation = try #require(await h.transport.connectionGeneration(for: session))
        await adapter.sendFinalFrameAndClose(Data("{}".utf8), kind: .text, to: session, generation: generation, attemptEnd: JoinAttemptEnd())
        #expect(await adapter.owedRouterAnswer(of: session) === owed, "the stale final frame took or replaced the owed answer")
        #expect((await adapter.outboundInputForTesting?[session] ?? []).isEmpty, "the stale final frame was handed to the writer")
        #expect(await adapter.isJoining(session), "the stale final frame ended the join")
        await adapter.setJoinFlipHeldForTesting(false)
        #expect(await withinHangBound { await connection.waitFor { $0.contains("joinResponse") } }, "the owed join never flipped")
        #expect(await adapter.owedRouterAnswer(of: session) == nil)
        let after = await connection.events
        #expect(!after.contains { $0.hasPrefix("close:") }, "\(after)")
    }
}

/// B3-3d #1497 M1, Review's ruling (ii): a join admitted (waiter and obligation installed) and
/// then refused by the keeper's recheck after OnJoin (a land failure posted from OnJoin) is
/// abandoned by the adapter, which takes the owed answer frameless. The land failed after the
/// admission, so the router's answer is its close, 4016, with no frame (#1775), also when the
/// budget's timer ran meanwhile. Expect one answer and the
/// obligation gone, after the answer and after the disconnect. The land's failure teardown is
/// held, so its close can't settle it first. PR 1c replaces this take with cell 4b's operation.
@Suite("A routed join refused after its admission settles its owed answer (#546 B3-3d r23e)", .serialized, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinRefusedAfterAdmissionTests {
    @Test("r23e (abandon): refused after admission: the handler answers with 4016, whether or not the budget's timer ran", arguments: [false, true])
    func refusedAfterAdmissionSettlesItsObligation(expiry: Bool) async throws {
        try await checkRefusal(expiry: expiry, disconnectFirst: true)
    }

    @Test("r23e: the router's 4016 comes before the failure's own close, which adds nothing")
    func refusedBeforeFailureClose() async throws {
        try await checkRefusal(expiry: false, disconnectFirst: false)
    }

    private func checkRefusal(expiry: Bool, disconnectFirst: Bool) async throws {
        // Allow one refusal in the close-order row. Otherwise the harness's
        // zero budget closes the connection with 1008 before teardown runs.
        let h = try await RoutedSupersedeHarness.make(
            joinBudget: expiry ? .milliseconds(20) : .zero, refusedBudget: disconnectFirst ? 0 : 1
        )
        let keeper = h.container.keeper, adapter = h.container.transportAdapter

        let teardown = TestGate(), outcome = TestGate(), timer = TestGate(), answered = TestGate()
        defer { teardown.open(); outcome.open(); timer.open(); answered.open() }
        await keeper.installHolds(HoldRegistry.at(.landFailedTeardown) { await teardown.arrive() })
        await adapter.installHolds(HoldRegistry.at(.keeperJoinOutcome) { await outcome.arrive() })
        if expiry {
            await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
                .on(.joinBudgetExpired, arrival: 1) { await timer.arrive() }
                .on(.joinBudgetAdmissionAnswered, arrival: 1) { await answered.arrive() }
                .hook)
        }
        let (session, connection, gate) = await h.connect()
        RoutedSupersedeHarness.onJoinHooks.withLock { hooks in
            hooks[session] = { [weak keeper] in
                keeper?.notePendingFailure(LandFailure(kind: .syncPlan, detail: "r23e-abandon", position: LandFailurePosition(stage: .syncPhase)))
            }
        }
        defer { _ = RoutedSupersedeHarness.onJoinHooks.withLock { $0.removeValue(forKey: session) } }
        gate.open()
        let ended = TestGate()
        defer { ended.open() }
        let routed = try h.startRoutedJoin(session, ended: ended)
        guard await outcome.waitForArrivals(1) else { Issue.record("the keeper's join outcome was never reached"); return }
        if expiry {
            guard await timer.waitForArrivals(1) else { Issue.record("the budget's timer never ran"); return }
            timer.open()
            guard await answered.waitForArrivals(1) else { Issue.record("the timer never found the admission answered"); return }
        }
        outcome.open()
        ended.open()
        await routed.value
        // The in-step bind's writes are undone with the admission (Codex M3 on #1564): the
        // session had no connection generation and no ended mark before it.
        #expect(await adapter.knownConnectionGeneration(of: session) == nil, "the in-step bind's generation outlived the refused admission")
        #expect(await !adapter.isEnded(session))
        let failureClose = ["close:\(SessionClose.Code.landFailed)"]
        #expect(await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }, "the refusal was never answered")
        answered.open()
        let events = await connection.events
        // The abandon's take and its mailbox probe are the calls path's mechanism; by mail the
        // permanent end's step answers the attempt (Review's ruling on the 1c-3 sort, rows 77
        // and 78, on top of #1790). The rest of the row holds in both modes.
        if adapter.membershipChannel == .calls {
            // The positive control: the abandon found the attempt's answer owed and took it, so the
            // obligation existed before the refusal and wasn't settled by anything else first.
            let abandonTook = await adapter.abandonTakesForTesting[session]
            #expect(abandonTook == true, "the abandon didn't take an owed answer: \(String(describing: abandonTook))")
            // No mailbox take between the abandon's start and its unbind (#546 B3-1c PR 1, #1069 r1;
            // its caller is the join answer's flush, in the segment).
            let probe = await adapter.takeProbeForTesting.filter { $0.hasPrefix("abandon ") }
            print("TAKE-PROBE abandon (flush): \(probe)")
            let counts = ["start", "step"].map { point in probe.last { $0.hasPrefix("abandon \(point) ") }.flatMap { UInt64($0.split(separator: " ").last ?? "") } }
            #expect(counts[0] != nil && counts[0] == counts[1], "the abandon took the mailbox before its unbind: \(probe)")
        }
        #expect(await adapter.owedRouterAnswer(of: session) == nil, "the owed answer outlived the refused attempt")
        #expect(events == failureClose, "\(events)")
        if !disconnectFirst {
            teardown.open()
            await keeper.waitForDrainTaskForTesting()
            let closed = await connection.events
            #expect(closed == failureClose, "\(closed)")
            return
        }
        await h.transport.handleDisconnection(sessionID: session)
        await h.router.waitForDisconnectForwardsForTesting()
        #expect(await adapter.owedRouterAnswer(of: session) == nil)
        let afterDisconnect = await connection.events
        #expect(afterDisconnect == failureClose, "after the answer: \(afterDisconnect)")
        teardown.open()
        await keeper.waitForDrainTaskForTesting()
    }
}

/// B3-3d #1497, Review's must on `.landClosed`: the refusal's frame and destination are fixed
/// before the take's hop. A's `.landClosed` refusal is held after its take, then released.
/// Expect A's refusal sent once, straight to A's connection at the generation it read, never
/// handed to an adapter's writer (where an admitted retry's frames would go). A retry on the
/// same connection in that window isn't admitted: the adapter still holds A's attempt and
/// refuses it `alreadyJoined`, whose counted refusal closes this harness's connection (budget
/// 0), so the row holds the window without one.
@Suite("A landClosed refusal after a retry on the same connection (#546 B3-3d)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RoutedJoinLandClosedRetryTests {
    /// The reconnect variant (Review): while A's refusal is held after its take, a new connection
    /// takes over the ID with a new generation and joins B. A real `.landClosed` comes from A's
    /// land's teardown, which denies any join of that land, so B joins another instance of the
    /// type and completes. A's refusal goes to A's generation, which the transport drops: B's
    /// connection never gets it. Sent through the current phase (the old `sendJoinError`), it
    /// would go out through B's land's writer.
    @Test("landClosed-reconnect: A's refusal, held after its take, never reaches B's connection under the same ID")
    func landClosedRefusalSkipsTheReconnectedSession() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), taken = TestGate(), handled = TestGate()
        admitted.open()
        handled.open()
        defer { taken.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await admitted.arrive() }
            .on(.landClosedTaken, arrival: 1) { await taken.arrive() }
            .on(.flipFailureHandled, arrival: 1) { await handled.arrive() }
            .hook)
        let (session, aConnection, gate) = await h.connect()
        gate.open()
        let aEnded = TestGate()
        defer { aEnded.open() }
        let aJoin = try h.startRoutedJoin(session, ended: aEnded)
        defer { aJoin.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("A was never admitted"); return }
        // A's land starts its teardown: A's flip ends `.landClosed`. B joins another land.
        await adapter.endSessionTicketsForTeardown()
        guard await taken.waitForArrivals(1) else { Issue.record("A's landClosed refusal never took its answer: \(await aConnection.events)"); return }
        // B's land, created ahead so its writer input is recorded: the old path enqueued A's
        // refusal through the bound land's adapter.
        let two = try await h.manager.getOrCreateLand(
            landID: LandID(landType: "routed-supersede", instanceId: "two"),
            definition: RoutedSupersedeHarness.definition(), initialState: RoutedSupersedeState(), metadata: [:])
        await two.transportAdapter.recordOutboundInputForTesting()
        // A's connection goes; a new one takes the ID (A's ended entry churned out) and joins.
        await h.transport.handleDisconnection(sessionID: session)
        await h.router.waitForDisconnectForwardsForTesting()
        await adapter.setEndedSessionCapacityForTesting(1)
        await adapter.insertEndedSessionForTesting(SessionID("s-evicts-a"))
        let bConnection = RoutedSupersedeConnection()
        await h.transport.handleConnection(sessionID: session, connection: bConnection, authInfo: nil)
        let bEnded = TestGate()
        defer { bEnded.open() }
        let bJoin = try h.startRoutedJoin(session, ended: bEnded, playerID: "p3", instance: "two")
        defer { bJoin.cancel() }
        guard await admitted.waitForArrivals(2, within: .seconds(10)) else {
            Issue.record("B was never admitted: B \(await bConnection.events)")
            return
        }
        // B's handler returned, and B's JoinResponse and firstSync reached its connection.
        #expect(await withinHangBound { await bEnded.waitForArrivals(1) }, "B's handling didn't return")
        #expect(await withinHangBound { await bConnection.waitFor { $0.contains("joinResponse") && $0.contains("frame") } }, "B never completed its join")
        let bBefore = await bConnection.events
        let staleDrops = await h.transport.framesDroppedStaleGeneration
        let bBound = await h.router.getBoundLandID(for: session)
        #expect(bBefore == ["joinResponse", "frame"] && bBound != nil,
                "control: B joined another land on this ID, so the current phase would route through B's writer: \(bBefore)")
        taken.open()
        #expect(await withinHangBound { await aEnded.waitForArrivals(1) }, "A's handling didn't end")
        #expect(await withinHangBound { await handled.waitForArrivals(1) }, "A's flip answer didn't end")
        await two.transportAdapter.waitForOutboundIdleForTesting()
        let bEvents = await bConnection.events
        #expect(!bEvents.contains { $0.contains("Land is shutting down") }, "A's refusal reached B's connection: \(bEvents)")
        let bHanded = await two.transportAdapter.outboundInputForTesting?[session] ?? []
        #expect(!bHanded.compactMap(errorText).contains { $0.contains("Land is shutting down") }, "A's refusal went through B's land's writer: \(bHanded.compactMap(errorText))")
        let handed = await adapter.outboundInputForTesting?[session] ?? []
        #expect(!handed.compactMap(errorText).contains { $0.contains("Land is shutting down") }, "A's refusal went through A's land's writer")
        #expect(await h.transport.framesDroppedStaleGeneration == staleDrops + 1, "A's refusal wasn't sent at A's generation (dropped by the transport)")
        #expect(await h.router.getBoundLandID(for: session) != nil, "A's refusal unbound B")
        await adapter.setJoinFlipHeldForTesting(false)
    }

    @Test("landClosed-direct: A's refusal, held after its take, reaches A's connection directly, once")
    func landClosedRefusalIsFixedBeforeItsHop() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.recordOutboundInputForTesting()
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate(), taken = TestGate()
        admitted.open()
        defer { taken.open() }
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await admitted.arrive() }
            .on(.landClosedTaken, arrival: 1) { await taken.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let aEnded = TestGate()
        defer { aEnded.open() }
        let aJoin = try h.startRoutedJoin(session, ended: aEnded)
        defer { aJoin.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("A was never admitted"); return }
        await adapter.endSessionTicketsForTeardown()
        guard await taken.waitForArrivals(1) else { Issue.record("A's landClosed refusal never took its answer: \(await connection.events)"); return }
        #expect(await adapter.owedRouterAnswer(of: session) == nil, "A's refusal took the answer")
        taken.open()
        let refusal = "error:\(ErrorCode.joinDenied.rawValue):Land is shutting down, retry the join"
        let reached = await withinHangBound { await connection.waitFor { $0.contains(refusal) } }
        let aEvents = await connection.events
        #expect(reached, "A's refusal never reached the connection: \(aEvents)")
        let handed = await adapter.outboundInputForTesting?[session] ?? []
        #expect(!handed.compactMap(errorText).contains { $0.contains("Land is shutting down") }, "A's refusal went through the adapter's writer: \(handed.compactMap(errorText))")
        #expect(aEvents.filter { $0 == refusal }.count == 1, "\(aEvents)")
        await adapter.setJoinFlipHeldForTesting(false)
    }
}

#endif

extension RoutedJoinSupersededAtFlipTests {
    /// Codex M1/M2 on #1564 (#546 B3-3d 1c-2b): a routed join that flipped in its OnJoin turn
    /// (its JoinResponse sent), then was superseded before its end ran. The end's answer must
    /// not read as a denial at the router: no JOIN_DENIED after the JoinResponse, no counted
    /// refusal (the router's budget is 0, so one would close with 1008), the flip's waiter not
    /// left behind, and the start's mapping hold settled once.
    @Test("A routed join that flipped, then was superseded before its end ran, gets its JoinResponse and the 4017 close, never JOIN_DENIED")
    func flippedThenSupersededBeforeItsEnd() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        let outcome = TestGate(), disconnect = TestGate()
        defer { outcome.open(); disconnect.open() }
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        // The supersede's report of its close is held at the router's disconnect entry, so the
        // routed attempt is still current when its end answers (Codex M1's interleaving).
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }.hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        try #require(await outcome.waitForArrivals(1), "the keeper's outcome never reached the adapter")
        let responded = await withinHangBound { await connection.waitFor { $0.contains("joinResponse") } }
        let afterFlip = await connection.events
        try #require(responded, "control: the join flipped in its OnJoin turn before its end: \(afterFlip)")
        guard await h.directJoin() else { return }
        try #require(await disconnect.waitForArrivals(1), "the supersede's close never reached the router")
        outcome.open()
        #expect(await routedEnded.waitForArrivals(1), "the routed join's handler never returned")
        // Read while the disconnect is held: the router drops the count with the session.
        #expect(await h.router.refusedHandshakeFramesForTesting(session) == 0, "the flipped join's end was counted as a refusal")
        #expect(await h.router.joinsDeniedForTesting == 0, "the router denied a join whose JoinResponse was sent")
        // The router's flip answer runs in a segment of its own (`armFlipEnd`): the waiter is
        // read once it has run.
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't run")
        #expect(await !adapter.joinEndStateForTesting(session).waiter, "the flip's waiter was left behind")
        disconnect.open()
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the supersede didn't close the session")
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(events.first == "joinResponse", "\(events)")
        #expect(!events.contains { $0.hasPrefix("error:") }, "a denial after the JoinResponse: \(events)")
        #expect(events.filter { $0.hasPrefix("close:") } == ["close:\(SessionClose.Code.superseded)"], "\(events)")
        // The hold is settled by the join answer's owed calls, which run after the answer: read
        // it once the fixture (its cores, the owed calls, the writer, the send drains) settles.
        let fixture = FixtureSettle(FixtureCores(keeper: h.container.keeper, adapter: adapter, webSocket: h.transport))
        let settled = await fixture.settle()
        try #require(settled.isSettled, "the fixture never settled: \(settled)")
    }
}

extension RoutedJoinSupersededAtFlipTests {
    /// Codex S1 on #1564: a land's destroy owns no close. A routed join that flipped, then whose
    /// land was destroyed before its end ran, gets its JoinResponse and nothing more from the
    /// join: no denial, no close. The session stays connected; its next frame is answered by
    /// the router as for any session of a destroyed land (#390).
    @Test("A routed join that flipped, then whose land was destroyed before its end ran, stays connected with no denial")
    func flippedThenLandDestroyedBeforeItsEnd() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        let outcome = TestGate()
        defer { outcome.open() }
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>().on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        try #require(await outcome.waitForArrivals(1), "the keeper's outcome never reached the adapter")
        let responded = await withinHangBound { await connection.waitFor { $0.contains("joinResponse") } }
        let afterFlip = await connection.events
        try #require(responded, "control: the join flipped in its OnJoin turn before its end: \(afterFlip)")
        await h.container.keeper.forceShutdown()
        outcome.open()
        #expect(await routedEnded.waitForArrivals(1), "the routed join's handler never returned")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't run")
        #expect(await h.router.joinsDeniedForTesting == 0, "the router denied a join whose JoinResponse was sent")
        #expect(await !adapter.joinEndStateForTesting(session).waiter, "the flip's waiter was left behind")
        let events = await connection.events
        #expect(events.first == "joinResponse", "\(events)")
        #expect(!events.contains { $0.hasPrefix("error:") || $0.hasPrefix("close:") }, "the destroy or the join's end answered the connection: \(events)")
    }
}

#if DEBUG
extension RoutedJoinSupersededAtFlipTests {
    /// Codex M1, round 2 on #1564: the end's ledger branch. The join flipped, then the
    /// transport removed its connection (its liveness ledger records the end) while the
    /// router's disconnect is held at its entry, so the attempt is still current when the end's
    /// bind reads the ledger. That branch answers the flip's success too, never `.success(nil)`,
    /// which the router counts as a denial. A probe at e084884e3, red at the denial count.
    @Test("A routed join that flipped, then whose connection the transport removed before its bind, keeps its success: no denial, no waiter left")
    func flippedThenConnectionRemovedBeforeItsBind() async throws {
        let h = try await RoutedSupersedeHarness.make(joinBudget: .zero)
        let adapter = h.container.transportAdapter
        let outcome = TestGate(), disconnect = TestGate(), ended = TestGate()
        defer { outcome.open(); disconnect.open(); ended.open() }
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.keeperJoinOutcome, arrival: 1) { await outcome.arrive() }.hook)
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.disconnectEntry, arrival: 1) { await disconnect.arrive() }.hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routed = try h.startRoutedJoin(session, ended: ended)
        defer { routed.cancel() }
        try #require(await outcome.waitForArrivals(1))
        try #require(await withinHangBound { await connection.waitFor { $0.contains("joinResponse") } })
        let removal = Task { await h.transport.handleDisconnection(sessionID: session) }
        defer { removal.cancel() }
        try #require(await disconnect.waitForArrivals(1))
        outcome.open()
        try #require(await ended.waitForArrivals(1))
        #expect(await h.router.joinsDeniedForTesting == 0, "the ledger branch turned the flip's success into a denial")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() })
        #expect(await !adapter.joinEndStateForTesting(session).waiter)
        disconnect.open()
        ended.open()
        await removal.value
        await routed.value
    }
}
#endif

/// #1069 r1: Codex's probes P1, P2 and P4 on #1623, as rows.
extension RoutedJoinSupersededAtFlipTests {
    /// P1 (H1): an overflow-refused join's owed leave, held at the keeper's `.leave` after the
    /// adapter marked it; the teardown, then the release. The decided answer stands: the
    /// overflow's error and close 1000, no 4018.
    @Test("A decided overflow's owed leave across the teardown: the overflow's answer and 1000, no 4018 (#1069 r1)")
    func decidedAnswerOwedLeaveAcrossTheTeardown() async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let leaving = TestGate()
        defer { leaving.open() }
        await h.container.keeper.installHolds(HoldRegistry.at(.leave) { await leaving.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        try #require(await leaving.waitForArrivals(1, within: testHangBound), "the owed leave never reached the keeper")
        await adapter.endSessionTicketsForTeardown()
        leaving.open()
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the session wasn't closed: \(await connection.events)"); return }
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(events == ["error:JOIN_EVENT_OVERFLOW:Too many events were held for the joining session", "close:1000"], "\(events)")
        #expect(await adapter.sessionsRemovedByHost == 0)
    }

    enum ListTiming: Sendable, CaseIterable { case listOnly, removalAndList, afterReturn }

    @Test("T5/T5b/T5c: an owed leave keeps its decided answer across a relist", arguments: ListTiming.allCases)
    func relistDuringOwedLeave(timing: ListTiming) async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        let keeper = h.container.keeper
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let leaving = TestGate()
        let returned = TestGate()
        let ended = TestGate()
        defer { leaving.open(); returned.open(); ended.open() }
        if timing == .afterReturn {
            await h.router.installHolds(HoldRegistry.at(.afterAdmit) { await returned.arrive() })
        }
        await keeper.installHolds(HoldRegistry.at(.leave) { await leaving.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routed = try h.startRoutedJoin(session, ended: ended)
        defer { routed.cancel() }
        try #require(await leaving.waitForArrivals(1, within: testHangBound))
        let player = PlayerID("p1")
        let generation = try #require(await keeper.entryGenerationForRetireTests(player))
        // By mail the join's reply unbinds the session in the step that posts its entry's end.
        let staysBound = adapter.membershipChannel == .calls
        try #require(await adapter.isJoined(sessionID: session) == staysBound)
        // Remove the same generation while the owed call is held. Its eventual
        // return finds no entry left. Control exactly which notices reach the mark.
        await keeper.installHolds(nil)
        let hold = adapter.holdEntryNoticesForTesting()
        try await keeper.leaveEntry(playerID: player, generation: generation)
        try #require(hold.park.takeAll() == [.removed(player, generation)])
        if timing == .removalAndList {
            adapter.entryNoticeSink.post(.removed(player, generation))
            _ = await adapter.waiterCountForTesting(.backgroundIdle)
        }
        if timing == .afterReturn {
            leaving.open()
            try #require(await returned.waitForArrivals(1, within: testHangBound))
            try #require(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() })
            #expect(await adapter.isJoined(sessionID: session) == staysBound, "by calls the failed session stays bound until disconnect")
        }
        adapter.entryNoticeSink.post(.listed([:], mark: generation))
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
        #expect(await adapter.sessionsRemovedByHost == 0)
        leaving.open()
        returned.open()
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        try #require(closed)
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        #expect(await connection.events == ["error:JOIN_EVENT_OVERFLOW:Too many events were held for the joining session", "close:1000"])
        #expect(await adapter.sessionsRemovedByHost == 0)
    }

    /// P2 (S1): a host's removal pending when the teardown latches, before the join answer's
    /// decision: the teardown owns the session's end, so the decision answers landClosed and
    /// nothing closes it with 4018.
    @Test("A host's removal pending at the teardown: the teardown's answer, no 4018 (#1069 r1)")
    func pendingRemovalAtTheTeardown() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let decision = TestGate()
        defer { decision.open() }
        await adapter.installHolds(HoldRegistry.at(.joinAnswerStep) { await decision.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await decision.waitForArrivals(1) else { Issue.record("the join answer's decision never came"); return }
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        let parked = adapter.holdEntryNoticesForTesting()
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        await adapter.releaseThenTeardownForRetireTests(parked)
        decision.open()
        #expect(await routedEnded.waitForArrivals(1), "the routed join's handler didn't return")
        #expect(await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }, "the router's flip answer didn't end")
        #expect(await withinHangBound { await adapter.waitForJoinAnswerOwedIdleForTesting() }, "the join answer's owed calls never ended")
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(!events.contains("close:\(SessionClose.Code.removedByHost)"), "\(events)")
        #expect(!events.contains { $0.contains("the host removed the player") }, "\(events)")
        #expect(await adapter.sessionsRemovedByHost == 0)
        await adapter.setJoinFlipHeldForTesting(false)
    }

    /// P4 (Q3): a newer admission supersedes the old session while the old session's removal is
    /// released into the mailbox from inside the admission (`setBeforeAdmissionAdvanceForTesting`).
    /// The supersede unbinds before its first core query, so the removal's retire finds nothing:
    /// one JOIN_DENIED and one 4017, one close element.
    @Test("A supersede raced by its session's pending removal: one denial, one 4017, one close (#1069 r1)")
    func supersedeRacedByAPendingRemoval() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
        let held = adapter.holdEntryNoticesForTesting()
        try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
        await adapter.trackDetachedClosesForTesting()
        await adapter.setBeforeAdmissionAdvanceForTesting { _ in held.release() }
        let (newer, _, newerGate) = await h.connect()
        newerGate.open()
        let newerEnded = TestGate()
        newerEnded.open()
        let newerJoin = try h.startRoutedJoin(newer, ended: newerEnded)
        defer { newerJoin.cancel() }
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the old session wasn't closed: \(await connection.events)"); return }
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)")
        #expect(await adapter.sessionsRemovedByHost == 0)
        #expect(await adapter.queuedClosesForTesting().filter { $0.sessionID == session }.count == 1, "two closes were queued for the old session")
    }
}

#if DEBUG
extension RoutedJoinSupersededAtFlipTests {
    /// M11 (#1625 PR C), on P4's race: the same player's old-generation removal, held, is released
    /// into the mailbox from inside the replacement's admission (the keeper's in-step admission),
    /// and the supersede ends the old session there. A retire that finds a bound session is
    /// recorded and stopped (`traceBorrows(_:interceptsMatches:)`). Unbind first: no retire finds
    /// a session, one JOIN_DENIED and one 4017, as with no removal.
    /// Paired control: with receipt and inline delivery restored together (M10 entry and M10
    /// delivery), unbind first still leaves no match; moving the supersede's first core query
    /// before its unbind then makes the nested retire find the old session, which the witness
    /// catches. Counting `retireSessions` calls can't tell the arms apart.
    @Test("M11: a supersede raced by its session's pending removal: no retire finds the old session", .callsOnly("the held removal is released from setBeforeAdmissionAdvanceForTesting (calls only); by mail: a new row, a removal's notice waits when a takeover supersedes the session"), arguments: [true, false])
    func supersedeRacedByAPendingRemovalNoMatch(_ removal: Bool) async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let trace = BorrowTrace()
        await adapter.traceBorrows(trace, interceptsMatches: true)
        let released = Mutex<Int?>(nil)
        if removal {
            let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(PlayerID("p1")), "control: no keeper entry")
            let held = adapter.holdEntryNoticesForTesting()
            try await h.container.keeper.leaveEntry(playerID: PlayerID("p1"), generation: generation)
            await adapter.setBeforeAdmissionAdvanceForTesting { _ in
                let count = held.release()
                released.withLock { $0 = count }
            }
        }
        await adapter.trackDetachedClosesForTesting()
        let (newer, _, newerGate) = await h.connect()
        newerGate.open()
        let newerEnded = TestGate()
        newerEnded.open()
        let newerJoin = try h.startRoutedJoin(newer, ended: newerEnded)
        defer { newerJoin.cancel() }
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        guard closed else { Issue.record("the old session wasn't closed: \(await connection.events)"); return }
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        #expect(trace.matches.isEmpty, "a retire found the session the supersede was ending: \(trace.matches)")
        // The held removal was released inside the admission and received on an own take; its
        // retire ran once and found nothing bound. (Without it, the kick's own removal of the old
        // entry is retired once the same way.)
        _ = await adapter.waiterCountForTesting(.backgroundIdle)
        if removal {
            #expect(released.withLock { $0 } == 1, "control: the held removal wasn't released inside the admission")
        }
        #expect(trace.ownReceipts >= 1, "the removal was never received: \(trace.takes)")
        #expect(trace.delivered("retireSessionsOfEntry(p1", nested: false) == 1, "\(trace.deliveries)")
        #expect(trace.delivered("retireSessionsOfEntry", nested: true) == 0, "\(trace.deliveries)")
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)")
        #expect(await adapter.sessionsRemovedByHost == 0)
        #expect(await adapter.queuedClosesForTesting().filter { $0.sessionID == session }.count == 1, "two closes were queued for the old session")
    }
}
#endif

private extension TransportAdapter {
    /// Releases the parked notices into the mailbox, then latches the teardown, in one segment:
    /// the removal is stepped after the latch.
    func releaseThenTeardownForRetireTests(_ parked: EntryNoticeHold) {
        parked.release()
        endSessionTicketsForTeardown()
    }
}

#if DEBUG
private extension TransportAdapter {
    // Test framework milestone: migrate this placement to the controlled scheduler.
    func parkOwnLeave(_ notices: EntryNoticeHold, at gate: TestGate, listed: Bool) {
        beforeOwnLeaveReceiveForTesting = { adapter in
            let domain = adapter.domain
            domain.preconditionIsolated()
            let delivery = domain.delivery
            delivery.hold = { await gate.arrive() }
            delivery.append {}
            delivery.drain(on: domain)
            #expect(delivery.scheduled)
            // No hop between posting the notice and the explicit receive.
            if listed {
                let parked = notices.park.takeAll()
                guard parked.count == 1, case .removed(_, let generation) = parked[0] else {
                    Issue.record("Expected one parked entry removal")
                    return
                }
                notices.sink.post(.listed([:], mark: generation))
            } else {
                #expect(notices.release() == 1)
            }
        }
    }
}

/// #1732: how many parked notices were posted at the own-leave mark's removal.
private final class OwnMarkPosts: Sendable {
    let count = Mutex(0)
}

private extension TransportAdapter {
    /// #1732: keeps the own leave's removal notice parked through the explicit take, then posts
    /// it at the own-leave mark's removal, so it is pending at the handoff's entry.
    func postParkedNoticesAtOwnMarkRemoval(_ notices: EntryNoticeHold, posted: OwnMarkPosts) {
        beforeOwnLeaveReceiveForTesting = { _ in }
        adapterTraceForTesting = { event in
            if case .ownLeaveMark(_, _, byRetire: false, _) = event {
                let count = notices.release()
                posted.count.withLock { $0 += count }
            }
            return false
        }
    }

    /// P6c's no-notice arm: the removal notice is lost (dropped from the hold) at the same point.
    func dropOwnLeaveNotice(_ notices: EntryNoticeHold) {
        beforeOwnLeaveReceiveForTesting = { _ in _ = notices.park.takeAll() }
    }
}

extension RoutedJoinSupersededAtFlipTests {
    /// P6c (own mark, #1625 PR C): a join answer's owed leave, its removal notice's delivery held
    /// through the explicit take (S-1's placement). With the notice: the mark is found by the
    /// notice's retire, which skips, then removed by the fallback after delivery. With the notice
    /// lost: only the fallback, which removes it. Mutant: discard the mark before the take; the
    /// retire then finds no mark, even though the wire output agrees.
    @Test("P6c: the owed leave's mark stops its notice's retire, and the fallback removes it", .callsOnly("the mark on the adapter's own owed leave, which mail doesn't have (the reply's step unbinds the session before it posts the end); by mail, MailedJoinPathTests \"4a: a join that fails after its admission leaves once, is told why after the leave, and may join again\" and MailedJoinPathTests \"4a: a lost notice, listed after the end's reply, closes no connection\""), arguments: [true, false])
    func ownLeaveMarkRemoval(_ notice: Bool) async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let trace = BorrowTrace()
        await adapter.traceBorrows(trace)
        let leaving = TestGate(), delivery = TestGate(), ended = TestGate()
        defer { leaving.open(); delivery.open(); ended.open() }
        await h.container.keeper.installHolds(HoldRegistry.at(.leave) { await leaving.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routed = try h.startRoutedJoin(session, ended: ended)
        defer { routed.cancel() }
        try #require(await leaving.waitForArrivals(1, within: testHangBound))
        let notices = adapter.holdEntryNoticesForTesting()
        if notice {
            await adapter.parkOwnLeave(notices, at: delivery, listed: false)
        } else {
            await adapter.dropOwnLeaveNotice(notices)
            delivery.open()
        }
        leaving.open()
        if notice {
            try #require(await delivery.waitForArrivals(1))
            #expect(trace.marks.isEmpty, "the mark was removed before the held delivery: \(trace.marks)")
            delivery.open()
        }
        await adapter.domain.waitForDelivery()
        try #require(await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } })
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        let expected: [BorrowTrace.Mark] = notice
            ? [.init(player: "p1", byRetire: true, removed: false), .init(player: "p1", byRetire: false, removed: true)]
            : [.init(player: "p1", byRetire: false, removed: true)]
        #expect(trace.marks == expected, "\(trace.marks)")
        #expect(await adapter.sessionsRemovedByHost == 0)
    }

    @Test("The owed leave keeps its own mark through deferred retirement (#1625 S-1)", .callsOnly("the mark on the adapter's own owed leave, which mail doesn't have (the reply's step unbinds the session before it posts the end); by mail, MailedJoinPathTests \"4a: a join that fails after its admission leaves once, is told why after the leave, and may join again\" and MailedJoinPathTests \"4a: a lost notice, listed after the end's reply, closes no connection\"; the wire, MailedJoinPathTests \"4a, routed: a second join sent before the answer is refused, and the first gets its one answer\""), arguments: [false, true])
    func deferredOwnLeave(listed: Bool) async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let leaving = TestGate(), delivery = TestGate(), ended = TestGate()
        defer { leaving.open(); delivery.open(); ended.open() }
        await h.container.keeper.installHolds(HoldRegistry.at(.leave) { await leaving.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routed = try h.startRoutedJoin(session, ended: ended)
        defer { routed.cancel() }
        try #require(await leaving.waitForArrivals(1, within: testHangBound))
        let notices = adapter.holdEntryNoticesForTesting()
        await adapter.parkOwnLeave(notices, at: delivery, listed: listed)
        leaving.open()
        try #require(await delivery.waitForArrivals(1))
        #expect(await adapter.domain.deferredWork.count >= 2)
        delivery.open()
        await adapter.domain.waitForDelivery()
        try #require(await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } })
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        let events = await connection.events
        #expect(events == ["error:JOIN_EVENT_OVERFLOW:Too many events were held for the joining session", "close:1000"])
        let retired = await adapter.sessionsRemovedByHost
        #expect(retired == 0)
    }

    /// #1732 (#1715 R2, a protection handoff): the own leave's removal notice is still pending
    /// when the owed leave hands protection from its mark to the model's `ownLeaveReturned`. It is
    /// posted at the mark's removal, the point a spent mailbox budget leaves it pending in
    /// production. The handoff's own entry then takes it first. Protection must be held by exactly
    /// one party at that take: the notice's retire finds the session protected and retires
    /// nothing. Mutant: drop the mark before `.markOwnLeaveReturned` (the old order); the
    /// retire then ends the session with 4018.
    @Test("The owed leave hands protection to ownLeaveReturned before dropping its mark (#1732)", .callsOnly("the mark on the adapter's own owed leave, which mail doesn't have (the reply's step unbinds the session before it posts the end); by mail, MailedJoinPathTests \"4a: a join that fails after its admission leaves once, is told why after the leave, and may join again\" and MailedJoinPathTests \"4a: a lost notice, listed after the end's reply, closes no connection\""))
    func ownLeaveHandoffHoldsProtection() async throws {
        let h = try await RoutedSupersedeHarness.make(joinEvents: 3)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        await adapter.setHeldEventsLimitForTesting(count: 2, bytes: 1 << 20)
        let leaving = TestGate(), ended = TestGate()
        defer { leaving.open(); ended.open() }
        await h.container.keeper.installHolds(HoldRegistry.at(.leave) { await leaving.arrive() })
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routed = try h.startRoutedJoin(session, ended: ended)
        defer { routed.cancel() }
        try #require(await leaving.waitForArrivals(1, within: testHangBound))
        let notices = adapter.holdEntryNoticesForTesting()
        let posted = OwnMarkPosts()
        await adapter.postParkedNoticesAtOwnMarkRemoval(notices, posted: posted)
        leaving.open()
        try #require(await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } })
        await adapter.domain.waitForDelivery()
        await adapter.setJoinFlipHeldForTesting(false)
        await adapter.waitForOutboundIdleForTesting()
        try #require(posted.count.withLock { $0 } == 1, "control: the own removal notice wasn't posted at the mark's removal")
        #expect(await adapter.sessionsRemovedByHost == 0, "the pending own removal retired the session in the handoff")
        let events = await connection.events
        #expect(events == ["error:JOIN_EVENT_OVERFLOW:Too many events were held for the joining session", "close:1000"], "\(events)")
    }
}
#endif


private extension TransportAdapter {
    func retirementDeadlineCount() -> Int { core.liveDeadlinesForTesting }

    func repeatKick(_ player: PlayerID, _ session: SessionID, _ generation: Epoch) {
        retireSessionIsolated(playerID: player, sessionID: session, entryGeneration: generation,
                              joiningSessionID: SessionID("s-direct"), clears: SyncStreamClearSink(recordsSyncStream: false))
    }
}

/// A log handler that, once, runs `onDrop` when the adapter logs the joining session's dropped
/// targeted events (#1705's probe).
private final class OneShot: Sendable {
    let body = Mutex<(@Sendable () -> Void)?>(nil)
}

private struct ReentryOnDropHandler: LogHandler {
    let onDrop: OneShot
    var logLevel: Logger.Level = .debug
    var metadata: Logger.Metadata = [:]
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
             source: String, file: String, function: String, line: UInt) {
        guard message.description == "Targeted events to a joining session were not delivered" else { return }
        let once = onDrop.body.withLock { body -> (@Sendable () -> Void)? in defer { body = nil }; return body }
        once?()
    }
}

/// #1705 (B3-1c PR 1's row): a user log handler re-enters the adapter from the supersede's
/// dropped-events line, calling the public `retireSessionInStep` for the same player and
/// generation. Before PR 1 the line ran between the owed answer's take and the unbind, so the
/// re-entered kick still found the binding and queued a close-only element ahead of the
/// denial: the wire saw only `close:4017`. Since commit 4c the supersede is one query and its
/// logs run after it, so the re-entered kick finds nothing: JOIN_DENIED, then 4017.
@Suite("A log handler that re-enters at the supersede's drop line doesn't cost the denial (#1705)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct SupersedeLogReentryTests {
    @Test("#1705: a one-shot handler on the drop line calls retireSessionInStep; JOIN_DENIED, then 4017")
    func reentryKeepsTheDenial() async throws {
        let reentry = OneShot()
        let fired = Mutex(false)
        let logger = Logger(label: "reentry") { _ in ReentryOnDropHandler(onDrop: reentry) }
        let h = try await RoutedSupersedeHarness.make(joinEvents: 2, logger: logger)
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipLimitsForTesting(timeout: .seconds(180), budget: nil)
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        let player = PlayerID("p1")
        let generation = try #require(await h.container.keeper.entryGenerationForRetireTests(player))
        reentry.body.withLock {
            $0 = {
                fired.withLock { $0 = true }
                _ = adapter.retireSessionInStep(playerID: player, sessionID: session, entryGeneration: generation,
                                                joiningSessionID: SessionID("s-direct"), recordsSyncStream: false)
            }
        }
        guard await h.directJoin() else { return }
        #expect(fired.withLock { $0 }, "control: the drop line never ran the handler")
        let answered = await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }
        #expect(answered, "the router's flip answer didn't end")
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the supersede didn't close the session")
        let events = await connection.events
        #expect(events == supersededAnswer, "\(events)")
        await adapter.setJoinFlipHeldForTesting(false)
    }
}

private extension TransportAdapter {
    func refuseSupersedesAfterTheTake(_ on: Bool) { supersedeRefusalForHarness = on ? .afterTake : nil }
}

/// Cloud review item 3 on #546 B3-1c PR 1: a routed join's supersede refused at its query
/// (a re-entry) writes nothing, and the land fails. The session still ends exactly once.
@Suite("A refused supersede, then the land fails: one end of the session (#546 B3-1c PR 1, cloud review item 3)", .joinBudgetOff, .timeLimit(.minutes(2)), .resolverDeadlinesOff)
struct RefusedSupersedeLandFailsTests {
    @Test("A supersede refused after its take: the land fails, and the session ends once")
    func refusedSupersedeThenTheLandFails() async throws {
        let h = try await RoutedSupersedeHarness.make()
        let adapter = h.container.transportAdapter
        await adapter.setJoinFlipHeldForTesting(true)
        let admitted = TestGate()
        admitted.open()
        await h.router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit, arrival: 1) { await admitted.arrive() }
            .hook)
        let (session, connection, gate) = await h.connect()
        gate.open()
        let routedEnded = TestGate()
        defer { routedEnded.open() }
        let routed = try h.startRoutedJoin(session, ended: routedEnded)
        defer { routed.cancel() }
        guard await admitted.waitForArrivals(1) else { Issue.record("the routed join was never admitted"); return }
        await adapter.refuseSupersedesAfterTheTake(true)
        let keeper = h.container.keeper
        // The supersede comes from the keeper's own direct join, as `directJoin`'s, whose
        // success this row doesn't require: the land fails under it.
        let direct = Task { try? await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c-direct"), sessionID: SessionID("s-direct")) } // keeper-entry: allow the kick that supersedes the routed join, in a land that fails under it
        let closed = await withinHangBound { await connection.waitFor { $0.contains { $0.hasPrefix("close:") } } }
        #expect(closed, "the land's failure never closed the session")
        #expect(await adapter.supersedeEntryRefusedAfterTake == 1, "control: the supersede wasn't refused")
        await adapter.refuseSupersedesAfterTheTake(false)
        await adapter.setJoinFlipHeldForTesting(false)
        _ = await withinHangBound { await h.router.waitForNoPendingFlipForTesting() }
        _ = await direct.value
        // The invariant first, the contract: exactly one end of the session, one close, at
        // most one router answer, nothing on the wire after the close, and the land failed with
        // `keeperReentry`. Drained first, so a second end's close would show (#1711 r1).
        await adapter.waitForOutboundIdleForTesting()
        await adapter.waitForDetachedClosesForTesting()
        #expect(await adapter.sessionsRemovedByHost == 1, "not one end by the removal")
        #expect(await adapter.supersededSessionCount == 0, "the refused supersede ended the session")
        let events = await connection.events
        #expect(events.filter { $0.hasPrefix("close:") }.count == 1, "\(events)")
        #expect(events.filter { $0.hasPrefix("error:") }.count <= 1, "\(events)")
        #expect(events.last?.hasPrefix("close:") == true, "\(events)")
        #expect(adapter.outputGate.failure?.kind == .keeperReentry, "the refused supersede didn't fail the land")
        // Then the sequence at head (Review's ruling (A), 2026-12-18), not a client contract:
        // a defect path that fails the land. Since commit 4c a refused supersede writes nothing,
        // so the session stays bound, and the kick's removal of the old entry ends it as a host
        // removal (its owed JOIN_DENIED, then 4018), winning over the land failure's async 4016
        // close. At main the refused prefix had unbound it, and the 4016 close ended it.
        #expect(events == ["error:\(ErrorCode.joinDenied.rawValue):Join ended: the host removed the player from the land",
                           "close:\(SessionClose.Code.removedByHost)"], "\(events)")
    }
}
