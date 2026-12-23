// Tests/SwiftStateTreeNIOTests/GracefulShutdownTests.swift
//
// NIOLandHost's graceful shutdown (#351). Each bounded step's deadline is a gate the test opens
// (`GateDeadlines`), and the interleavings are forced with hold points and gates, never timing.

import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing
@testable import SwiftStateTree
@testable import SwiftStateTreeTransport
@testable import SwiftStateTreeNIO
import SwiftStateTreeTestSupport

@StateNodeBuilder
private struct ShutdownState: StateNodeProtocol {
    @Sync(.broadcast)
    var players: [String] = []
}

/// A wait for an event that never comes fails after this. A hang guard, not a timing
/// assumption: each wait returns as soon as its event happens.
private let hangBound: Duration = .seconds(60)

/// A gate for the tests here: code under test arrives, the test opens it.
private final class Gate: @unchecked Sendable {
    private struct ArrivalWaiter {
        let count: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var isOpen = false
    private var arrivals = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [Int: ArrivalWaiter] = [:]
    private var nextWaiterID = 0

    func arrive() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            arrivals += 1
            let reached = takeReachedArrivalWaiters()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
            reached.forEach { $0.resume(returning: true) }
        }
    }

    /// An arrival that doesn't wait: counts like `arrive()`, returns at once.
    func signal() {
        lock.lock()
        arrivals += 1
        let reached = takeReachedArrivalWaiters()
        lock.unlock()
        reached.forEach { $0.resume(returning: true) }
    }

    /// Under the lock: the arrival waiters `arrivals` has reached, removed.
    private func takeReachedArrivalWaiters() -> [CheckedContinuation<Bool, Never>] {
        let ids = arrivalWaiters.filter { $0.value.count <= arrivals }.map(\.key)
        return ids.compactMap { arrivalWaiters.removeValue(forKey: $0)?.continuation }
    }

    func open() {
        lock.lock()
        isOpen = true
        let resumed = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in resumed { waiter.resume() }
    }

    var arrivalCount: Int {
        lock.lock(); defer { lock.unlock() }
        return arrivals
    }

    /// Waits until `count` arrivals happened; resumed by the arrival itself, not by polling.
    /// `false` after `hangBound`, when the code never arrives.
    func waitForArrivals(_ count: Int) async -> Bool {
        let id = lock.withLock { () -> Int in
            defer { nextWaiterID += 1 }
            return nextWaiterID
        }
        let hangGuard = Task { [weak self] in
            try? await safeTaskSleep(for: hangBound)
            self?.expireArrivalWaiter(id)
        }
        defer { hangGuard.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            guard arrivals < count else {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            arrivalWaiters[id] = ArrivalWaiter(count: count, continuation: continuation)
            lock.unlock()
        }
    }

    private func expireArrivalWaiter(_ id: Int) {
        let waiter = lock.withLock { arrivalWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(returning: false)
    }
}

/// Counts arrivals per hold point, so a hook can hold only the nth.
private final class ArrivalCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [LandManagerHoldPoint: Int] = [:]

    func next(_ point: LandManagerHoldPoint) -> Int {
        lock.lock(); defer { lock.unlock() }
        counts[point, default: 0] += 1
        return counts[point]!
    }
}

/// Each step's deadline passes when its gate opens; a step without a gate never expires.
private struct GateDeadlines: ShutdownDeadlines {
    var gates: [ShutdownStep: Gate] = [:]
    /// The deadline each step was given.
    let recorded = RecordedDeadlines()

    func expire(_ step: ShutdownStep, at deadline: ContinuousClock.Instant) async {
        recorded.set(step, deadline)
        if let gate = gates[step] {
            await gate.arrive()
        } else {
            // Never: the step runs to its end.
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        }
    }
}

final class RecordedDeadlines: @unchecked Sendable {
    private let lock = NSLock()
    private var deadlines: [ShutdownStep: ContinuousClock.Instant] = [:]
    func set(_ step: ShutdownStep, _ deadline: ContinuousClock.Instant) { lock.lock(); deadlines[step] = deadline; lock.unlock() }
    subscript(step: ShutdownStep) -> ContinuousClock.Instant? { lock.lock(); defer { lock.unlock() }; return deadlines[step] }
}

/// What the land's handlers did, in order.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func append(_ event: String) { lock.lock(); list.append(event); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
    func count(_ event: String) -> Int { all.filter { $0 == event }.count }
}

private func errorCode(of message: TransportMessage) -> String? {
    if case .error(let payload) = message.payload { return payload.code } else { return nil }
}

private let landType = "shutdown-test"

/// A land whose handlers record into `events`; `afterFinalize`, if given, runs in AfterFinalize.
private func makeLand(
    events: Events,
    destroyWhenEmpty: Bool = false,
    afterFinalize: (@Sendable () async -> Void)? = nil,
    finalizePlayers: Events? = nil
) -> LandDefinition<ShutdownState> {
    Land(landType, using: ShutdownState.self) {
        Rules {
            CanJoin { _, session, _ in
                .allow
            }
            OnJoin { state, ctx in
                state.players.append(ctx.playerID.rawValue)
            }
            OnLeave { state, ctx in
                state.players.removeAll { $0 == ctx.playerID.rawValue }
                events.append("leave:\(ctx.playerID.rawValue)")
            }
        }
        Lifetime {
            // The builder has no `if`: without `destroyWhenEmpty` the delay is past any test.
            DestroyWhenEmpty(after: destroyWhenEmpty ? .milliseconds(1) : .seconds(3600)) { _, _ in
                events.append("destroyWhenEmpty")
            }
            OnFinalize { state, _ in
                events.append("finalize")
                // The players still in at the destroy: an instance whose sessions' leaves ran
                // on it has none (#390). Recorded apart, so the handler order above stays as is.
                finalizePlayers?.append(state.players.sorted().joined(separator: ","))
            }
            AfterFinalize { _, _ async in
                events.append("afterFinalize")
                await afterFinalize?()
            }
        }
    }
}

/// A started host with one land type, and that land type's server.
private struct Fixture {
    let host: NIOLandHost
    let server: NIOLandServer<ShutdownState>

    static func make(
        land: LandDefinition<ShutdownState>,
        deadlines: GateDeadlines = GateDeadlines(),
        middlewares: [any HostMiddleware] = [],
        shutdownTimeout: Duration = .seconds(8),
        start: Bool = true
    ) async throws -> Fixture {
        let host = NIOLandHost(configuration: NIOLandHostConfiguration(
            host: "127.0.0.1",
            port: 0,
            logger: Logger(label: "shutdown-test"),
            eventLoopThreads: 1,
            middlewares: middlewares,
            shutdownTimeout: shutdownTimeout
        ))
        try await host.register(
            landType: landType,
            land: land,
            initialState: ShutdownState(),
            webSocketPath: "/game/\(landType)",
            configuration: NIOLandServerConfiguration(
                logger: Logger(label: "shutdown-test"),
                allowAutoCreateOnJoin: true,
                transportEncoding: .json
            )
        )
        await host.setShutdownDeadlinesForTesting(deadlines)
        if start { try await host.start() }
        let server = try #require(await host.shutdownParticipantsForTesting.first as? NIOLandServer<ShutdownState>)
        // The join budget off, as the routed form sets it (#1319 §3.2.1, #1543): the router's
        // own budget here, and the adapter's fallback by the task-local `startJoin` sends under.
        await server.landRouter.setJoinTimeoutForTesting(.zero)
        return Fixture(host: host, server: server)
    }

    var landID: LandID { LandID(landType: landType, instanceId: "one") }

    func connect(_ session: SessionID) async -> RecordingConnection {
        let connection = RecordingConnection()
        await server.transport.handleConnection(sessionID: session, connection: connection, authInfo: nil)
        return connection
    }

    func joinFrame(player: String) throws -> Data {
        try JSONEncoder().encode(TransportMessage.join(
            requestID: "join-\(player)", landType: landType, landInstanceId: "one",
            playerID: player, deviceID: nil, metadata: StateUpdateFeature.joinMetadata
        ))
    }

    /// Connects a session and joins `player` to the land, and returns once the join is over:
    /// the router's join has returned, its flip wait has ended and the JoinResponse was sent.
    /// The land has the player from OnJoin on, but the router's join still checks its attempt
    /// after the admission (`.afterAdmit`): a stop that removed the session before that check
    /// makes the join undo itself with an OnLeave (#634). The flip wait runs after the router's
    /// join returns, and a rejoin while it runs is refused as a join in progress (#614).
    @discardableResult
    func join(_ player: String) async throws -> (SessionID, RecordingConnection) {
        let (session, connection, joined) = try await startJoin(player)
        let router = server.landRouter
        #expect(await bounded { await joined.value } != nil, "\(player)'s join returned")
        #expect(await bounded { await router.waitForNoPendingFlipForTesting() } != nil, "\(player)'s flip wait ended")
        #expect(await connection.waitUntilFrames { $0.contains { $0.kind == .joinResponse } }, "\(player)'s JoinResponse")
        #expect(await players().contains(player), "\(player) joined")
        return (session, connection)
    }

    /// Connects a session and starts `player`'s join; `joined` ends when the router's join returns.
    func startJoin(_ player: String) async throws -> (session: SessionID, connection: RecordingConnection, joined: Task<Void, Never>) {
        let session = SessionID("s-\(player)")
        let connection = await connect(session)
        let frame = try joinFrame(player: player)
        let router = server.landRouter
        return (session, connection, Task {
            await JoinTimeoutConfig.$budgetOverrideForTesting.withValue(.zero) { await router.onMessage(frame, from: session) }
        })
    }

    func keeper() async throws -> LandKeeper<ShutdownState> {
        try #require(await server.landManager.getLand(landID: landID)).keeper
    }

    func players() async -> [String] {
        guard let container = await server.landManager.getLand(landID: landID) else { return [] }
        return await container.keeper.currentState().players
    }

    func summary() async throws -> HostShutdownSummary {
        try #require(await host.lastShutdownSummary)
    }
}

/// A middleware whose `onShutdown` records, and optionally throws or waits on a gate.
private struct ProbeMiddleware: HostMiddleware {
    let events: Events
    let name: String
    var throwsOnShutdown = false
    var shutdownGate: Gate?
    var startGate: Gate?

    func onStart(context: HostContext) async throws -> Task<Void, Never>? {
        await startGate?.arrive()
        events.append("\(name):start")
        return nil
    }

    func onShutdown(context: HostContext) async throws {
        events.append("\(name):shutdown")
        await shutdownGate?.arrive()
        if throwsOnShutdown { throw ProbeError() }
    }
}

private struct ProbeError: Error {}

/// A middleware whose first `onStart` throws; later ones succeed.
private final class FailFirstStartMiddleware: HostMiddleware, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var starts: Int { lock.withLock { count } }

    func onStart(context: HostContext) async throws -> Task<Void, Never>? {
        let n = lock.withLock { () -> Int in count += 1; return count }
        if n == 1 { throw ProbeError() }
        return nil
    }

    func onShutdown(context: HostContext) async throws {}
}

@Suite("Shutdown budget (#351, decision C2a)")
struct ShutdownBudgetTests {
    @Test("the default 8 s: steps 1–2 get 2 s, the leaves end at 4 s, the destroy keeps a 4 s floor")
    func defaultSplit() {
        let start = ContinuousClock.now
        let budget = ShutdownBudget(total: .seconds(8), start: start)
        #expect(budget.deregisterDeadline == start + .milliseconds(1750))
        #expect(budget.stopAcceptingDeadline(startedAt: start + .milliseconds(100)) == start + .seconds(2))
        #expect(budget.leavesDeadline == start + .seconds(4))
        // Step 4 started on time: its deadline is the total's end.
        #expect(budget.destroyDeadline(startedAt: start + .seconds(4)) == start + .seconds(8))
    }

    @Test("a late step still gets its minimum: step 2 its 250 ms, the destroy its whole floor")
    func floorsHold() {
        let start = ContinuousClock.now
        let budget = ShutdownBudget(total: .seconds(8), start: start)
        // Step 1 overran (a stuck middleware cut at its deadline, then slack).
        #expect(budget.stopAcceptingDeadline(startedAt: start + .seconds(3)) == start + .milliseconds(3250))
        // Step 4 started past the total: it still gets the floor from its own start.
        #expect(budget.destroyDeadline(startedAt: start + .seconds(7)) == start + .seconds(11))
    }

    @Test("a short total keeps the same shares: 1 s gives 250 ms early, a 500 ms floor")
    func shortTotal() {
        let start = ContinuousClock.now
        let budget = ShutdownBudget(total: .seconds(1), start: start)
        #expect(budget.deregisterDeadline == start)
        #expect(budget.leavesDeadline == start + .milliseconds(500))
        #expect(budget.destroyDeadline(startedAt: start + .milliseconds(500)) == start + .seconds(1))
    }
}

// Two minutes: a `pollUntil` hang guard waits up to `testHangBound` (60 s), so a state that never
// comes fails at its named step, before the suite's limit.
@Suite("NIOLandHost graceful shutdown (#351)", .joinBudgetOff, .serialized, .timeLimit(.minutes(2)))
struct GracefulShutdownTests {
    @Test("shutdown closes every session with 1001 after its leave, then destroys the land through the normal path")
    func leavesThenDestroy() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, c1) = try await f.join("p1")
        let (_, c2) = try await f.join("p2")
        let keeper = try await f.keeper()

        try await f.host.shutdown()

        let all = events.all
        #expect(Set(all.prefix(2)) == ["leave:p1", "leave:p2"], "both leaves ran first: \(all)")
        // The destroy handlers in their order (onDestroyWhenEmpty runs at every destruction).
        #expect(Array(all.dropFirst(2)) == ["destroyWhenEmpty", "finalize", "afterFinalize"], "\(all)")
        #expect(keeper.destructionCause == .forceShutdown)
        #expect(await c1.closeCode == 1001)
        #expect(await c2.closeCode == 1001)
        let summary = try await f.summary()
        #expect(summary.leaves.leaves == 2)
        #expect(summary.leaves.leavesFinished == 2)
        #expect(summary.leaves.sessionsClosed == 2)
        #expect(summary.landsDestroyed == 1)
        #expect(summary.landsAbandoned.isEmpty)
        #expect(summary.timedOutSteps.isEmpty)
        #expect(await f.server.landManager.getLand(landID: f.landID) == nil, "removed by its own epoch")
    }

    @Test("the leaves are awaited: a held leave keeps the shutdown in its sessions step, and both OnLeaves run before OnFinalize")
    func leavesAwaited() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        try await f.join("p2")
        let keeper = try await f.keeper()
        let leaveGate = Gate()
        await keeper.installHolds { point in
            if point == .leave, leaveGate.arrivalCount == 0 { await leaveGate.arrive() }
        }

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await leaveGate.waitForArrivals(1), "the shutdown reached the first leave")
        // No deadline is opened: a shutdown that didn't await the leaves would destroy the land
        // now, and the held leave would then find no player and skip its OnLeave.
        leaveGate.open()
        try await shutdown.value

        let all = events.all
        #expect(Set(all.prefix(2)) == ["leave:p1", "leave:p2"], "\(all)")
        #expect(Array(all.dropFirst(2)) == ["destroyWhenEmpty", "finalize", "afterFinalize"], "\(all)")
        #expect(try await f.summary().leaves.leavesCut == 0)
    }

    @Test("at the sessions step's deadline the queued leaves are cut: the shutdown doesn't wait for them, and their OnLeave doesn't run")
    func leavesCutAtDeadline() async throws {
        let events = Events()
        let leavesDeadline = Gate()
        let f = try await Fixture.make(land: makeLand(events: events), deadlines: GateDeadlines(gates: [.leaves: leavesDeadline]))
        let (_, c1) = try await f.join("p1")
        let (_, c2) = try await f.join("p2")
        let keeper = try await f.keeper()
        let leaveGate = Gate()
        await keeper.installHolds { point in
            if point == .leave, leaveGate.arrivalCount == 0 { await leaveGate.arrive() }
        }

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await leaveGate.waitForArrivals(1), "the first leave is held")
        #expect(await leavesDeadline.waitForArrivals(1), "the sessions step is waiting on its deadline")
        leavesDeadline.open()
        // Returns while the first leave is still held: nothing waits on the cut leaves.
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.timedOutSteps == [.leaves])
        #expect(summary.leaves.leaves == 2)
        #expect(summary.leaves.leavesCut == 2)
        #expect(summary.landsDestroyed == 1)
        #expect(events.count("finalize") == 1)
        // Cut sessions are closed by the transport's stop, with 1001 as the others (A1).
        #expect(await c1.closeCode == 1001)
        #expect(await c2.closeCode == 1001)
        leaveGate.open()
        // The held leave resumes after the destruction: the player is gone, so no OnLeave.
        await keeper.waitUntilDrained()
        #expect(events.all.filter { $0.hasPrefix("leave:") }.isEmpty, "\(events.all)")
    }

    /// PROBE #1788 (not a row): the leaves-cut shutdown with the first router disconnect entry held.
    /// A cut session's close runs in the sessions step's task (`leaveAndClose`), after the
    /// destruction cuts its leave: `closeSession` removes the transport's queue, then awaits the
    /// router's `onDisconnect`, and closes the connection only after it. Held there, the
    /// transport's stop (the last step) no longer holds the session. Does `shutdown()` return
    /// before that session's 1001? Prints the codes after the return and after the release.
    @Test("PROBE #1788: does a shutdown return before a cut session's 1001?")
    func probeShutdownReturnsBeforeACutSessionsClose() async throws {
        let events = Events()
        let leavesDeadline = Gate()
        let f = try await Fixture.make(land: makeLand(events: events), deadlines: GateDeadlines(gates: [.leaves: leavesDeadline]))
        let (_, c1) = try await f.join("p1")
        let (_, c2) = try await f.join("p2")
        let keeper = try await f.keeper()
        let leaveGate = Gate()
        await keeper.installHolds { point in
            if point == .leave, leaveGate.arrivalCount == 0 { await leaveGate.arrive() }
        }
        let entry = Gate()
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.disconnectEntry, arrival: 1) { await entry.arrive() }.hook)

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await leaveGate.waitForArrivals(1), "the first leave is held")
        #expect(await leavesDeadline.waitForArrivals(1), "the sessions step is waiting on its deadline")
        leavesDeadline.open()
        let held = await entry.waitForArrivals(1)
        let returned = await withinHangBound { _ = try? await shutdown.value }
        print("PROBE #1788 entryHeld=\(held) shutdownReturned=\(returned) c1=\(String(describing: await c1.closeCode)) c2=\(String(describing: await c2.closeCode))")
        entry.open()
        leaveGate.open()
        _ = await c1.waitUntilClosed()
        _ = await c2.waitUntilClosed()
        print("PROBE #1788 after release c1=\(String(describing: await c1.closeCode)) c2=\(String(describing: await c2.closeCode))")
        await keeper.waitUntilDrained()
    }

    @Test("a destroy already in progress when the shutdown starts is joined, not run twice")
    func destroyInProgressJoined() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events, destroyWhenEmpty: true))
        let clock = HeldTurnClock()
        let (session, _) = try await KeeperTurnClock.$forNewKeepers.withValue(clock) {
            try await f.join("p1")
        }
        let keeper = try await f.keeper()
        let drainGate = Gate()
        await keeper.installHolds(holdsDrainStart: true) { point in
            if point == .drainStart { await drainGate.arrive() }
        }
        // The player leaves: the land empties and its empty-room timer starts the destruction.
        await f.server.transport.handleDisconnection(sessionID: session)
        await f.server.landRouter.waitForDisconnectForwardsForTesting()
        clock.advance(to: try #require(await keeper.destroyDeadlineForTesting()))
        #expect(await drainGate.waitForArrivals(1), "the empty-room destruction is held at its start")

        // The shutdown lists the land while its destruction is held; only then is it let go.
        let listed = Gate()
        await f.server.landManager.installHolds { point in
            if point == .shutdownListed { await listed.arrive() }
        }
        let shutdown = Task { try await f.host.shutdown() }
        #expect(await listed.waitForArrivals(1), "the shutdown listed the land mid-destruction")
        listed.open()
        drainGate.open()
        try await shutdown.value

        // Joined: the shutdown returned after the destruction's last handler, which ran once.
        #expect(events.count("afterFinalize") == 1, "\(events.all)")
        #expect(events.count("finalize") == 1, "\(events.all)")
        #expect(keeper.destructionCause == .emptyTimeout)
        #expect(try await f.summary().landsDestroyed == 1)
    }

    @Test("each step gets its budget's deadline: the sessions step ends by T - T/2, the destroy keeps at least T/2 after it")
    func stepDeadlinesFollowTheBudget() async throws {
        let events = Events()
        let deadlines = GateDeadlines(gates: [.deregister: Gate(), .leaves: Gate(), .destroy: Gate()])
        let f = try await Fixture.make(land: makeLand(events: events), deadlines: deadlines)
        try await f.join("p1")
        try await f.host.shutdown()
        let total = Duration.seconds(8)  // the default `shutdownTimeout`
        let deregister = try #require(deadlines.recorded[.deregister])
        let leaves = try #require(deadlines.recorded[.leaves])
        let destroy = try #require(deadlines.recorded[.destroy])
        // From the same start: deregister at start + min(T/4, 2 s) - 250 ms (stop-accepting's
        // minimum), leaves at start + T - T/2.
        #expect(leaves - deregister == total / 2 - (min(total / 4, .seconds(2)) - .milliseconds(250)))
        #expect(destroy - leaves >= total / 2, "the destroy floor: half the total after the sessions step")
    }

    @Test("a land detached by ID (detachLand) and still alive gets its destroy and its save")
    func detachedLandDestroyed() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let keeper = try await f.keeper()
        await f.server.landManager.detachLand(landID: f.landID)
        #expect(await f.server.landManager.getLand(landID: f.landID) == nil)

        try await f.host.shutdown()
        #expect(events.count("afterFinalize") == 1, "\(events.all)")
        #expect(try await f.summary().landsDestroyed == 1)
        withExtendedLifetime(keeper) {}
    }

    // MARK: - A session goes to the instance it joined (#390)

    @Test("after its ID is detached and stored again, each session's leave runs on the instance it joined (#390)")
    func detachedSessionLeavesOnItsInstance() async throws {
        let events = Events()
        let finalizePlayers = Events()
        let f = try await Fixture.make(land: makeLand(events: events, finalizePlayers: finalizePlayers))
        try await f.join("p1")
        let detachedKeeper = try await f.keeper()
        await f.server.landManager.detachLand(landID: f.landID)
        // A join for the ID creates a new stored instance beside the detached one.
        try await f.join("p2")
        let storedKeeper = try await f.keeper()
        #expect(storedKeeper !== detachedKeeper)

        try await f.host.shutdown()
        #expect(events.count("leave:p1") == 1, "\(events.all)")
        #expect(events.count("leave:p2") == 1, "\(events.all)")
        // Both instances destroyed with no player left: p1 left the detached one, not the new one.
        #expect(finalizePlayers.all == ["", ""], "\(finalizePlayers.all)")
        withExtendedLifetime((detachedKeeper, storedKeeper)) {}
    }

    @Test("after its ID is detached and stored again, a session's sync ack goes to the instance it joined (#390)")
    func detachedSessionAckReachesItsInstance() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (p1, p1Connection) = try await f.join("p1")
        // `join` returns once the land has p1; its first sync commits after.
        #expect(await p1Connection.waitForFirstSync(), "p1's first sync was sent")
        let detached = try #require(await f.server.landManager.getLand(landID: f.landID))
        await f.server.landManager.detachLand(landID: f.landID)
        try await f.join("p2")
        let stored = try #require(await f.server.landManager.getLand(landID: f.landID))
        // p1's first view is the newest entry of its lag FIFO on the instance it joined.
        let seq = try #require(await detached.transportAdapter.syncLagLastCommittedSeqForTesting(p1))

        await f.server.landRouter.onMessage(SyncAckFrame.encode(seq: seq, binary: false), from: p1)
        // The detached instance applied it: its FIFO for p1 is empty.
        #expect(await detached.transportAdapter.syncLagLastCommittedSeqForTesting(p1) == nil, "the joined instance got the ack")
        #expect(await detached.transportAdapter.syncLagDroppedAcks == 0)
        // The new instance never saw p1's session: an ack routed there is dropped and counted.
        #expect(await stored.transportAdapter.syncLagDroppedAcks == 0)
        try await f.host.shutdown()
        withExtendedLifetime(detached) {}
    }

    @Test("a session whose instance was destroyed gets \"land no longer exists\", is unbound, and can join again (#390)")
    func endedInstanceSessionRejoins() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (p1, connection) = try await f.join("p1")
        // Held for the whole test: the manager no longer having the epoch is what says the
        // instance ended, not its adapter going away.
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        await f.server.landManager.detachLand(landID: f.landID)
        await old.keeper.forceShutdown()
        // `forceShutdown` awaits the destroy through `onLandDestroyed`, which drops the epoch.
        #expect(await f.server.landManager.isLive(landID: f.landID, epoch: old.epoch) == false, "its destroy dropped the instance")
        #expect(await f.server.landRouter.isBound(sessionID: p1), "still bound until it sends")

        let action = try JSONEncoder().encode(TransportMessage.action(
            requestID: "a-1",
            action: ActionEnvelope(typeIdentifier: "Probe", payload: AnyCodable("x"))
        ))
        await f.server.landRouter.onMessage(action, from: p1)
        // The error goes out through the session's send queue, which drains on its own task.
        #expect(await connection.waitUntilFrames { $0.contains { errorCode(of: $0) == ErrorCode.joinRoomNotFound.rawValue } }, "JOIN_ROOM_NOT_FOUND sent")
        #expect(await f.server.landRouter.isBound(sessionID: p1) == false)

        // A join on the same connection is a join, not "already joined".
        await sendJoinBudgetOff(f.server.landRouter, try f.joinFrame(player: "p1"), from: p1)
        #expect(await connection.waitUntilFrames { $0.filter { $0.kind == .joinResponse }.count == 2 }, "a second JoinResponse")
        #expect(await f.players().contains("p1"), "rejoined a new instance")
        #expect(await connection.errorCodes.contains(ErrorCode.joinAlreadyJoined.rawValue) == false)
        withExtendedLifetime(old) {}
        try await f.host.shutdown()
    }

    @Test("a forward that finds its instance ended clears only that binding: a rebind during it survives (#390)")
    func endedInstanceClearKeepsNewerBinding() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (p1, connection) = try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        await f.server.landManager.detachLand(landID: f.landID)
        // Each await is bounded: a hang names its step instead of holding the run (#614).
        try #require(await bounded { await old.keeper.forceShutdown() } != nil, "the old instance's forced shutdown returned")
        let router = f.server.landRouter

        let gate = Gate()
        let registry = HoldRegistry<LandRouterHoldPoint>().on(.boundInstanceEnded, arrival: 1) { await gate.arrive() }
        await router.installHolds(registry.hook)
        let first = try JSONEncoder().encode(TransportMessage.action(
            requestID: "a-held", action: ActionEnvelope(typeIdentifier: "Probe", payload: AnyCodable("x"))
        ))
        let held = Task { await router.onMessage(first, from: p1) }
        #expect(await gate.waitForArrivals(1), "the first forward found the instance ended")

        // Meanwhile a second frame clears the binding, and the session joins a new instance.
        let second = try JSONEncoder().encode(TransportMessage.action(
            requestID: "a-second", action: ActionEnvelope(typeIdentifier: "Probe", payload: AnyCodable("x"))
        ))
        try #require(await bounded { await router.onMessage(second, from: p1) } != nil, "the second frame's forward returned")
        #expect(await router.isBound(sessionID: p1) == false)
        let rejoin = try f.joinFrame(player: "p1")
        try #require(await bounded { await sendJoinBudgetOff(router, rejoin, from: p1) } != nil, "the rejoin returned")
        #expect(await connection.waitUntilFrames { $0.filter { $0.kind == .joinResponse }.count == 2 }, "rejoined")
        #expect(await router.isBound(sessionID: p1))

        gate.open()
        try #require(await bounded { await held.value } != nil, "the held forward returned")
        // The held forward's epoch is the old one: it leaves the new binding alone.
        #expect(await router.isBound(sessionID: p1), "the newer binding survives")
        #expect(await f.players().contains("p1"))
        withExtendedLifetime(old) {}
        // This file's deadlines never expire a step without a gate: a step that never ends would
        // hold the shutdown forever.
        let host = f.host
        #expect(await bounded { (try? await host.shutdown()) != nil } == true, "the host shut down")
    }

    @Test("the router holds a session's instance weakly: a destroyed instance's adapter goes while the session is still bound (#390)")
    func boundSessionDoesNotRetainItsInstance() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (p1, _) = try await f.join("p1")
        weak var oldAdapter: TransportAdapter?
        do {
            // Scoped: the test holds the old instance only weakly once it is destroyed.
            let container = try #require(await f.server.landManager.getLand(landID: f.landID))
            oldAdapter = container.transportAdapter
            await f.server.landManager.detachLand(landID: f.landID)
            await container.keeper.forceShutdown()
        }
        #expect(await f.server.landRouter.isBound(sessionID: p1), "bound: nothing has cleared it")
        // wall-clock: a release has no event; the tasks that still hold the adapter end on their own
        #expect(await pollUntil { oldAdapter == nil }, "the destroyed instance's adapter is released")
        try await f.host.shutdown()
    }

    @Test("a creation that ignores cancellation doesn't hold the stored lands' destroy")
    func stuckCreationDoesNotHoldStoredLands() async throws {
        let events = Events()
        let destroyDeadline = Gate()
        let finalized = Gate()
        finalized.open()
        let f = try await Fixture.make(
            land: makeLand(events: events, afterFinalize: { await finalized.arrive() }),
            deadlines: GateDeadlines(gates: [.destroy: destroyDeadline])
        )
        try await f.join("p1")
        // The stored land's destroy is counted only once its `forceShutdown` returns, after
        // AfterFinalize (#508). Held there until the summary is reached, so the step's deadline
        // always opens first; the summary waits for that count.
        let destroyReturn = Gate()
        try await f.keeper().installHolds(
            HoldRegistry<LandKeeperHoldPoint>().on(.forceShutdownReturn) { await destroyReturn.arrive() }.hook
        )
        defer { destroyReturn.open() }
        await f.host.installBeforeShutdownSummaryForTesting { lands in
            destroyReturn.open()
            await lands.waitForFinished(1)
        }
        // Another land's creation, held at its start: the hold ignores cancellation.
        let creationGate = Gate()
        await f.server.landManager.installHolds { point in
            if point == .creation { await creationGate.arrive() }
        }
        let manager = f.server.landManager
        let creation = Task {
            try? await manager.getOrCreateLand(
                landID: LandID(landType: landType, instanceId: "two"),
                definition: makeLand(events: events),
                initialState: ShutdownState(),
                metadata: [:]
            )
        }
        #expect(await creationGate.waitForArrivals(1), "the creation is held")

        let shutdown = Task { try await f.host.shutdown() }
        // The stored land is destroyed while the creation still hangs.
        #expect(await finalized.waitForArrivals(1), "\(events.all)")
        #expect(await destroyReturn.waitForArrivals(1), "the destroy is held at its return")
        #expect(await destroyDeadline.waitForArrivals(1))
        destroyDeadline.open()
        try await shutdown.value
        #expect(try await f.summary().landsDestroyed == 1)
        creationGate.open()
        _ = await creation.value
    }

    @Test("a hung destroy holds no other land: a creation that ends during the destroy step gets its destroy")
    func hungDestroyHoldsNoCreation() async throws {
        let events = Events()
        let finalizeGate = Gate()
        let destroyDeadline = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events, afterFinalize: { await finalizeGate.arrive() }),
            deadlines: GateDeadlines(gates: [.destroy: destroyDeadline])
        )
        try await f.join("p1")
        let keeper = try await f.keeper()
        // Another land's creation, held before its publication.
        let publishGate = Gate()
        await f.server.landManager.installHolds { point in
            if point == .publish { await publishGate.arrive() }
        }
        let lateDestroyed = Gate()
        lateDestroyed.open()
        let manager = f.server.landManager
        let creation = Task {
            try? await manager.getOrCreateLand(
                landID: LandID(landType: landType, instanceId: "two"),
                definition: makeLand(events: Events(), afterFinalize: { await lateDestroyed.arrive() }),
                initialState: ShutdownState(),
                metadata: [:]
            )
        }
        #expect(await publishGate.waitForArrivals(1), "the creation is held")
        // The late land's AfterFinalize runs before its destroy is counted: the summary waits
        // for that count, so the step's deadline opening early can't race it.
        await f.host.installBeforeShutdownSummaryForTesting { lands in await lands.waitForFinished(1) }

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await finalizeGate.waitForArrivals(1), "the stored land's destroy hangs")
        // The creation ends while the stored land's destroy still hangs: its land is destroyed.
        publishGate.open()
        #expect(await lateDestroyed.waitForArrivals(1), "the late land got its destroy")
        #expect(await destroyDeadline.waitForArrivals(1))
        destroyDeadline.open()
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.landsDestroyed == 1)
        #expect(summary.landsAbandoned == [f.landID])
        #expect(summary.creationsUnfinished == 0)
        _ = await creation.value
        finalizeGate.open()
        await keeper.waitUntilDrained()
    }

    @Test("a creation that publishes after the listing goes out at once, not behind another creation that hangs")
    func publishedAfterListingNotBehindHungCreation() async throws {
        let events = Events()
        let destroyDeadline = Gate()
        let f = try await Fixture.make(land: makeLand(events: events), deadlines: GateDeadlines(gates: [.destroy: destroyDeadline]))
        try await f.join("p1")
        // A is held before its publication, B (started second) at its start; the shutdown is
        // held right after its listing.
        let aPublish = Gate()
        let bCreation = Gate()
        let listed = Gate()
        let arrivals = ArrivalCounter()
        await f.server.landManager.installHolds { point in
            switch point {
            case .publish where arrivals.next(.publish) == 1: await aPublish.arrive()
            case .creation where arrivals.next(.creation) == 2: await bCreation.arrive()
            case .shutdownListed: await listed.arrive()
            default: break
            }
        }
        let aDestroyed = Gate()
        aDestroyed.open()
        let manager = f.server.landManager
        let creationA = Task {
            try? await manager.getOrCreateLand(
                landID: LandID(landType: landType, instanceId: "a"),
                definition: makeLand(events: Events(), afterFinalize: { await aDestroyed.arrive() }),
                initialState: ShutdownState(),
                metadata: [:]
            )
        }
        #expect(await aPublish.waitForArrivals(1), "A is held before its publication")
        let creationB = Task {
            try? await manager.getOrCreateLand(
                landID: LandID(landType: landType, instanceId: "b"),
                definition: makeLand(events: Events()),
                initialState: ShutdownState(),
                metadata: [:]
            )
        }
        #expect(await bCreation.waitForArrivals(1), "B is held at its start")
        // The stored land and A are counted before the summary is read.
        await f.host.installBeforeShutdownSummaryForTesting { lands in await lands.waitForFinished(2) }

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await listed.waitForArrivals(1), "the listing is taken, without A")
        // A publishes and ends before the second batch looks at the creations.
        aPublish.open()
        #expect(await creationA.value != nil, "A published")
        listed.open()
        // A's land is destroyed while B still hangs.
        #expect(await aDestroyed.waitForArrivals(1), "A's land got its destroy")
        #expect(await destroyDeadline.waitForArrivals(1))
        destroyDeadline.open()
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.landsDestroyed == 2)
        #expect(summary.creationsUnfinished == 1)
        bCreation.open()
        _ = await creationB.value
    }

    @Test("abandoned lands are counted per instance: a stored and a detached instance of one ID are two")
    func abandonedCountedPerInstance() async throws {
        let events = Events()
        let finalizeGate = Gate()
        let destroyDeadline = Gate()
        let land = makeLand(events: events, afterFinalize: { await finalizeGate.arrive() })
        let f = try await Fixture.make(land: land, deadlines: GateDeadlines(gates: [.destroy: destroyDeadline]))
        try await f.join("p1")
        let detachedKeeper = try await f.keeper()
        let detachedAdapter = try #require(await f.server.landManager.getLand(landID: f.landID)).transportAdapter
        // Detached and still alive (it has a player), then a new stored instance of the same ID.
        await f.server.landManager.detachLand(landID: f.landID)
        let stored = try await f.server.landManager.getOrCreateLand(
            landID: f.landID, definition: land, initialState: ShutdownState(), metadata: [:]
        )

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await finalizeGate.waitForArrivals(2), "both instances' destroys hang")
        #expect(await destroyDeadline.waitForArrivals(1))
        destroyDeadline.open()
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.landsDestroyed == 0)
        #expect(summary.landsAbandoned == [f.landID, f.landID])
        // Each abandoned instance's sessions end by its epoch, the detached one included (#390).
        #expect(summary.abandonedSessionsEnded == 2)
        #expect(await detachedAdapter.teardownTicketEnds == 1, "the detached instance's own adapter")
        #expect(await stored.transportAdapter.teardownTicketEnds == 1)
        finalizeGate.open()
        await detachedKeeper.waitUntilDrained()
        await stored.keeper.waitUntilDrained()
    }

    @Test("the lands are counted at the summary: a destroy that finishes after its step's deadline counts as destroyed")
    func landsCountedAtTheEnd() async throws {
        let events = Events()
        let finalizeGate = Gate()
        let destroyDeadline = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events, afterFinalize: { await finalizeGate.arrive() }),
            deadlines: GateDeadlines(gates: [.destroy: destroyDeadline])
        )
        try await f.join("p1")
        // Before the summary is read, the abandoned destroy is let finish.
        await f.host.installBeforeShutdownSummaryForTesting { lands in
            finalizeGate.open()
            await lands.waitForFinished(1)
        }

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await finalizeGate.waitForArrivals(1), "the destroy hangs")
        #expect(await destroyDeadline.waitForArrivals(1))
        destroyDeadline.open()
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.timedOutSteps == [.destroy])
        #expect(summary.landsDestroyed == 1)
        #expect(summary.landsAbandoned.isEmpty)
    }

    @Test("a destroy that hangs is abandoned at its deadline: the shutdown returns, and the land's sessions are ended")
    func hangingDestroyAbandoned() async throws {
        let events = Events()
        let finalizeGate = Gate()
        let destroyDeadline = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events, afterFinalize: { await finalizeGate.arrive() }),
            deadlines: GateDeadlines(gates: [.destroy: destroyDeadline])
        )
        try await f.join("p1")
        let keeper = try await f.keeper()

        let shutdown = Task { try await f.host.shutdown() }
        #expect(await finalizeGate.waitForArrivals(1), "the destroy is hanging in AfterFinalize")
        #expect(await destroyDeadline.waitForArrivals(1))
        destroyDeadline.open()
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.timedOutSteps == [.destroy])
        #expect(summary.landsDestroyed == 0)
        #expect(summary.landsAbandoned == [f.landID])
        #expect(summary.abandonedSessionsEnded == 1)
        #expect(await f.host.serverForTesting == nil, "the server stopped")

        // The abandoned handler finishes later: its own callback removes only its own epoch.
        finalizeGate.open()
        // `waitUntilDrained` returns after the destruction's `onLandDestroyed`, which awaits the
        // manager's `removeLand`: the land is gone when it returns, nothing left to wait for.
        await keeper.waitUntilDrained()
        #expect(await f.server.landManager.getLand(landID: f.landID) == nil)
    }

    /// r25b (#546 B3-3d PR 1a; plan §R6.1, rev 8, Codex B5): a destroy cut by the shutdown's
    /// deadline (step 5, "abandoned") doesn't retire the keeper's stored credits: an abandoned
    /// land hasn't ended, and its hung destroy's task holds the keeper anyway. When the destroy
    /// returns, `drainEnded` retires them (no charge left), and the keeper is released.
    @Test("r25b: an abandoned destroy leaves the keeper's credits armed; its return retires them and the keeper is released")
    func abandonedLandRetiresWhenItsDestroyReturns() async throws {
        let events = Events()
        let finalizeGate = Gate()
        let destroyDeadline = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events, afterFinalize: { await finalizeGate.arrive() }),
            deadlines: GateDeadlines(gates: [.destroy: destroyDeadline])
        )
        try await f.join("p1")
        weak var released: LandKeeper<ShutdownState>?
        let credits: KeeperCredits
        do {
            // Scoped: the test holds the keeper only weakly once its destroy returns.
            let keeper = try await f.keeper()
            released = keeper
            credits = try #require(keeper.liveTurns?.keeperBehavior.flowReads?.credits)
            let shutdown = Task { try await f.host.shutdown() }
            #expect(await finalizeGate.waitForArrivals(1), "the destroy is hanging in AfterFinalize")
            #expect(await destroyDeadline.waitForArrivals(1))
            destroyDeadline.open()
            try await shutdown.value
            #expect(try await f.summary().landsAbandoned == [f.landID])
            let state = credits.stateForTesting
            #expect(!state.ended && state.voidArmed && state.noteArmed && state.submitArmed, "abandonment doesn't retire: \(state)")

            finalizeGate.open()
            await keeper.waitUntilDrained()
            #expect(credits.stateForTesting.ended, "the destroy's return didn't retire the credits")
            let counts = keeper.liveTurns?.mailbox?.creditCountsForTesting
            #expect(counts?.reservedUnspent == 0 && counts?.creditedQueued == 0, "a charge left after the retirement: \(String(describing: counts))")
        }
        // wall-clock: a release has no event; the tasks that still hold the keeper end on their own
        #expect(await pollUntil { released == nil }, "the keeper wasn't released once its destroy returned")
    }

    @Test("a throwing and a hanging middleware don't stop the rest: every land still gets its destroy and its save")
    func middlewaresBoundedAndErrorsCollected() async throws {
        let events = Events()
        let hang = Gate()
        let deregisterDeadline = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events),
            deadlines: GateDeadlines(gates: [.deregister: deregisterDeadline]),
            middlewares: [
                ProbeMiddleware(events: events, name: "hangs", shutdownGate: hang),
                ProbeMiddleware(events: events, name: "throws", throwsOnShutdown: true),
            ]
        )
        try await f.join("p1")

        let shutdown = Task { try await f.host.shutdown() }
        // Reverse order: "throws" runs first, then "hangs" waits.
        #expect(await hang.waitForArrivals(1))
        #expect(await deregisterDeadline.waitForArrivals(1))
        deregisterDeadline.open()
        try await shutdown.value

        let summary = try await f.summary()
        #expect(summary.timedOutSteps == [.deregister])
        #expect(summary.errors.count == 1)
        #expect(summary.errors.first?.contains("ProbeMiddleware") == true)
        // The later steps did more than start: the leave and the destroy completed.
        #expect(events.count("leave:p1") == 1)
        #expect(events.count("finalize") == 1)
        #expect(events.count("afterFinalize") == 1)
        #expect(summary.landsDestroyed == 1)
        hang.open()
    }

    @Test("two concurrent shutdowns run the steps once and both return after them")
    func concurrentShutdownsJoin() async throws {
        let events = Events()
        let gate = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events),
            middlewares: [ProbeMiddleware(events: events, name: "m", shutdownGate: gate)]
        )
        let first = Task { try await f.host.shutdown() }
        #expect(await gate.waitForArrivals(1))
        let second = Task { try await f.host.shutdown() }
        gate.open()
        try await first.value
        try await second.value
        #expect(events.count("m:shutdown") == 1)
        #expect(await f.host.lifecyclePhaseForTesting == .stopped)
    }

    @Test("a shutdown during the start runs after the start")
    func shutdownDuringStart() async throws {
        let events = Events()
        let startGate = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: events),
            middlewares: [ProbeMiddleware(events: events, name: "m", startGate: startGate)],
            start: false
        )
        let start = Task { try await f.host.start() }
        #expect(await startGate.waitForArrivals(1), "the start is held in a middleware's onStart")
        let shutdown = Task { try await f.host.shutdown() }
        // wall-clock: no event reports the host's phase; `pollUntil` is a hang guard (60 s), not a deadline
        #expect(await pollUntil { await f.host.lifecyclePhaseForTesting == .stopping })
        startGate.open()
        try await shutdown.value
        _ = await start.result
        #expect(events.all == ["m:start", "m:shutdown"], "\(events.all)")
        #expect(await f.host.serverForTesting == nil, "the server the start bound was shut down")
        // A stopped host isn't started again: run() returns at once without serving.
        try await f.host.run()
        #expect(await f.host.serverForTesting == nil)
        #expect(await f.host.lifecyclePhaseForTesting == .stopped)
    }

    @Test("A shutdown before any start: a later run() returns at once without serving or throwing")
    func shutdownBeforeStart() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events), start: false)
        try await f.host.shutdown()
        try await f.host.run()
        #expect(await f.host.serverForTesting == nil)
        #expect(await f.host.lifecyclePhaseForTesting == .stopped)
    }

    @Test("run() returns only after the shutdown finished, whether it was cancelled or shut down from elsewhere")
    func runAwaitsShutdown() async throws {
        for cancel in [true, false] {
            let events = Events()
            let f = try await Fixture.make(land: makeLand(events: events), start: false)
            let run = Task { try await f.host.run() }
            // wall-clock: no event reports the host's phase; `pollUntil` is a hang guard (60 s), not a deadline
            #expect(await pollUntil { await f.host.lifecyclePhaseForTesting == .running })
            try await f.join("p1")
            if cancel {
                run.cancel()
            } else {
                try await f.host.shutdown()
            }
            try await run.value
            // run() returned: the land was destroyed by then, not afterwards.
            #expect(events.count("afterFinalize") == 1, "cancel=\(cancel): \(events.all)")
            #expect(await f.host.lifecyclePhaseForTesting == .stopped)
        }
    }

    @Test("a start whose onStart throws returns the host to .idle, and a retry reaches .running (#833)")
    func aFailedStartReturnsTheHostToIdleAndARetryRuns() async throws {
        let failing = FailFirstStartMiddleware()
        let f = try await Fixture.make(land: makeLand(events: Events()), middlewares: [failing], start: false)
        await #expect(throws: ProbeError.self) { try await f.host.start() }
        #expect(failing.starts == 1)
        #expect(await f.host.lifecyclePhaseForTesting == .idle, "the failed start's finish wrote .idle")
        try await f.host.start()
        #expect(failing.starts == 2)
        #expect(await f.host.lifecyclePhaseForTesting == .running)
        try await f.host.shutdown()
    }

    @Test("a start returns with the phase .running, for the call that starts it and for one that joins it (#833)")
    func startReturnsAfterTheRunningPhase() async throws {
        let startGate = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: Events()),
            middlewares: [ProbeMiddleware(events: Events(), name: "m", startGate: startGate)],
            start: false
        )
        let runner = Task { () -> Lifecycle.Phase in
            try await f.host.start()
            return await f.host.lifecyclePhaseForTesting
        }
        #expect(await startGate.waitForArrivals(1), "the start is held in a middleware's onStart")
        #expect(await f.host.lifecyclePhaseForTesting == .starting)
        let joined = Gate()
        await f.host.installLifecycleJoinHookForTesting { joined.signal() }
        let joiner = Task { () -> Lifecycle.Phase in
            try await f.host.start()
            return await f.host.lifecyclePhaseForTesting
        }
        // The joiner is about to await the start's task: it can't have found the start finished.
        #expect(await joined.waitForArrivals(1), "the joiner joined the start in flight")
        startGate.open()
        // The start's task writes the phase before either call's wait ends.
        #expect(try await runner.value == .running, "the runner returned before the phase was written")
        #expect(try await joiner.value == .running, "the joiner returned before the phase was written")
        try await f.host.shutdown()
    }

    @Test("a shutdown returns with the phase .stopped, for the call that runs it, for one that joins it and for run() (#833)")
    func shutdownReturnsAfterTheStoppedPhase() async throws {
        let shutdownGate = Gate()
        let f = try await Fixture.make(
            land: makeLand(events: Events()),
            middlewares: [ProbeMiddleware(events: Events(), name: "m", shutdownGate: shutdownGate)]
        )
        // Installed before the stop begins: run() joins it the moment its wait is woken.
        let joined = Gate()
        await f.host.installLifecycleJoinHookForTesting { joined.signal() }
        let run = Task { () -> Lifecycle.Phase in
            try await f.host.run()
            return await f.host.lifecyclePhaseForTesting
        }
        let runner = Task { () -> Lifecycle.Phase in
            try await f.host.shutdown()
            return await f.host.lifecyclePhaseForTesting
        }
        #expect(await shutdownGate.waitForArrivals(1), "the shutdown is held in a middleware's onShutdown")
        #expect(await f.host.lifecyclePhaseForTesting == .stopping)
        let joiner = Task { () -> Lifecycle.Phase in
            try await f.host.shutdown()
            return await f.host.lifecyclePhaseForTesting
        }
        // Both the joiner and run() (woken by the stop beginning) are about to await the stop's task.
        #expect(await joined.waitForArrivals(2), "the joiner and run() joined the stop in flight")
        shutdownGate.open()
        // The stop's task writes the phase before any call's wait ends, whichever call ran it.
        #expect(try await runner.value == .stopped, "the shutdown returned before the phase was written")
        #expect(try await joiner.value == .stopped, "the joined shutdown returned before the phase was written")
        #expect(try await run.value == .stopped, "run() returned before the phase was written")
    }

    @Test("an upgrade whose auth finishes after the shutdown completes nothing on the shut-down loop")
    func lateAuthDropped() async throws {
        let authGate = Gate()
        let validator = GatedValidator(gate: authGate)
        let host = NIOLandHost(configuration: NIOLandHostConfiguration(
            host: "127.0.0.1", port: 0, logger: Logger(label: "shutdown-test"), eventLoopThreads: 1
        ))
        try await host.register(
            landType: landType,
            land: makeLand(events: Events()),
            initialState: ShutdownState(),
            webSocketPath: "/game/\(landType)",
            configuration: NIOLandServerConfiguration(
                logger: Logger(label: "shutdown-test"),
                jwtValidator: validator,
                transportEncoding: .json
            )
        )
        try await host.start()
        let server = try #require(await host.serverForTesting)
        let port = try #require(await server.localAddress?.port)

        // A raw WebSocket upgrade with a token: its auth waits on the gate.
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let client = try await ClientBootstrap(group: clientGroup)
            .connect(host: "127.0.0.1", port: port).get()
        var request = client.allocator.buffer(capacity: 256)
        request.writeString(
            "GET /game/\(landType)?token=t HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
            + "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )
        try await client.writeAndFlush(request).get()
        #expect(await authGate.waitForArrivals(1), "the upgrade is waiting for its auth")

        try await host.shutdown()
        // The auth finishes after the server stopped: the fence drops its completion.
        authGate.open()
        // wall-clock: no event reports the stop fence's drop; `pollUntil` is a hang guard (60 s), not a deadline
        #expect(await pollUntil { await server.stopFenceDropped >= 1 }, "the late auth was dropped")
        _ = try? await client.close()
        try await clientGroup.shutdownGracefully()
    }
}

/// A token validator that waits on a gate.
private struct GatedValidator: JWTAuthValidator {
    let gate: Gate
    func validate(token: String) async throws -> AuthenticatedInfo {
        await gate.arrive()
        return AuthenticatedInfo(playerID: "p-auth")
    }
}

// MARK: - Land stop (#102)

private let stopAPIKey = "stop-test-key"

/// The admin routes over the fixture's host realm, as `registerAdminRoutes` mounts them.
private func adminRouter(_ f: Fixture) async -> NIOHTTPRouter {
    let routes = NIOAdminRoutes(landRealm: await f.host.realm, adminAuth: NIOAdminAuth(apiKey: stopAPIKey))
    let router = NIOHTTPRouter()
    await routes.registerRoutes(on: router)
    return router
}

private func deleteLand(_ router: NIOHTTPRouter, _ landID: LandID) async throws -> NIOHTTPResponse {
    var headers = HTTPHeaders()
    headers.add(name: "X-API-Key", value: stopAPIKey)
    let request = NIOHTTPRequest(method: .DELETE, uri: "/admin/lands/\(landID.stringValue)", headers: headers, body: nil)
    return try #require(try await router.handle(request))
}

private func stopBody(_ response: NIOHTTPResponse) throws -> StopLandResponseBody {
    let decoded = try JSONDecoder().decode(AdminAPIResponse<StopLandResponseBody>.self, from: try #require(response.body))
    #expect(decoded.success)
    return try #require(decoded.data)
}

/// A stop's result, read after the task that sets it signalled.
private final class StopResultRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StopLandResult?
    func set(_ value: StopLandResult) { lock.lock(); stored = value; lock.unlock() }
    var value: StopLandResult? { lock.lock(); defer { lock.unlock() }; return stored }
}

@Suite("Land stop: the admin DELETE (#102)", .joinBudgetOff)
struct LandStopTests {
    @Test("a stop runs its sessions' leaves, closes them with 4014, then destroys the land")
    func stopLeavesClosesAndDestroys() async throws {
        let events = Events()
        let finalizePlayers = Events()
        let f = try await Fixture.make(land: makeLand(events: events, finalizePlayers: finalizePlayers))
        let (_, connection) = try await f.join("p1")
        let keeper = try await f.keeper()

        let response = try await deleteLand(await adminRouter(f), f.landID)
        #expect(response.status == .ok)
        #expect(try stopBody(response) == StopLandResponseBody(stopped: true, timedOut: nil))

        // The leave ran on the instance before its destroy, which then found no players.
        #expect(events.all.filter { !$0.hasPrefix("destroyWhenEmpty") } == ["leave:p1", "finalize", "afterFinalize"])
        #expect(finalizePlayers.all == [""])
        #expect(await connection.closeCode == SessionClose.Code.landStopped)
        #expect(keeper.destructionCause == .forceShutdown)
        #expect(await f.server.listLands().contains(f.landID) == false)
        try await f.host.shutdown()
    }

    @Test("a join after a stop gets a fresh instance; the stopped one sends nothing more")
    func rejoinAfterStopGetsFreshInstance() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, oldConnection) = try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(await f.server.stopLand(landID: f.landID) == .stopped(timedOut: false))
        let framesAtClose = await oldConnection.frames.count

        let session = SessionID("s-p1-again")
        let connection = await f.connect(session)
        let router = f.server.landRouter
        let frame = try f.joinFrame(player: "p1")
        await sendJoinBudgetOff(router, frame, from: session)
        #expect(await connection.waitUntilFrames { $0.contains { $0.kind == .joinResponse } }, "rejoined")
        let fresh = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(fresh.epoch != old.epoch)
        #expect(await oldConnection.frames.count == framesAtClose, "nothing from the stopped instance after its close")
        withExtendedLifetime(old) {}
        try await f.host.shutdown()
    }

    @Test("DELETE for an unknown land ID is a 404 and changes nothing")
    func unknownLandIsNotFound() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let unknown = LandID(landType: landType, instanceId: "missing")

        let response = try await deleteLand(await adminRouter(f), unknown)
        #expect(response.status == .notFound)
        #expect(await f.players() == ["p1"])
        #expect(events.all.isEmpty)
        try await f.host.shutdown()
    }

    @Test("two stops of one land share it: one destroy, the same result for both")
    func concurrentStopsShareOneStop() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let detached = Gate()
        await f.server.landManager.installHolds(HoldRegistry<LandManagerHoldPoint>().on(.stopDetached) { await detached.arrive() }.hook)
        let shared = Gate()
        shared.open()
        f.server.stopFlightsForTesting.onSharedForTesting { _ in Task { await shared.arrive() } }

        let server = f.server
        let landID = f.landID
        let first = Task { await server.stopLand(landID: landID) }
        #expect(await detached.waitForArrivals(1), "the first stop detached the land")
        let second = Task { await server.stopLand(landID: landID) }
        #expect(await shared.waitForArrivals(1), "the second stop shares the first")
        detached.open()

        #expect(await first.value == .stopped(timedOut: false))
        #expect(await second.value == .stopped(timedOut: false))
        #expect(events.count("finalize") == 1)
        #expect(detached.arrivalCount == 1, "one detach")
        try await f.host.shutdown()
    }

    @Test("a join that got the instance before its stop doesn't bind to it after the stop's snapshot")
    func joinRacingTheStopIsRefused() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let router = f.server.landRouter
        let joinHeld = Gate()
        let snapshot = Gate()
        snapshot.open()
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterLand) { await joinHeld.arrive() }
            .on(.stopSnapshot) { await snapshot.arrive() }
            .hook)

        let p2 = SessionID("s-p2")
        let connection = await f.connect(p2)
        let frame = try f.joinFrame(player: "p2")
        let join = Task { await sendJoinBudgetOff(router, frame, from: p2) }
        #expect(await joinHeld.waitForArrivals(1), "p2's join holds the instance's container")

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await snapshot.waitForArrivals(1), "the stop took its snapshot")
        joinHeld.open()
        await join.value

        // The error frame goes out through the session's send queue: waited for, not read.
        #expect(await connection.waitUntilFrames { $0.contains { errorCode(of: $0) == ErrorCode.joinDenied.rawValue } })
        #expect(await router.isBound(sessionID: p2) == false)
        #expect(await stop.value == .stopped(timedOut: false))
        try await f.host.shutdown()
    }

    @Test("a join held between the stop's detach and its destroy waits, then gets a fresh instance")
    func joinDuringStopWaitsForTheDestroy() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        let detached = Gate()
        let drainWait = Gate()
        drainWait.open()
        await f.server.landManager.installHolds(HoldRegistry<LandManagerHoldPoint>()
            .on(.stopDetached) { await detached.arrive() }
            .on(.drainWait) { await drainWait.arrive() }
            .on(.publish) { events.append("publish") }
            .hook)
        let parked = Gate()
        parked.open()
        await f.server.landManager.onDropWaitParkedForTesting { Task { await parked.arrive() } }

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await detached.waitForArrivals(1), "the land is detached, not yet destroyed")
        let p2 = SessionID("s-p2")
        let connection = await f.connect(p2)
        let frame = try f.joinFrame(player: "p2")
        let router = f.server.landRouter
        let join = Task { await sendJoinBudgetOff(router, frame, from: p2) }
        #expect(await drainWait.waitForArrivals(1), "p2's creation listed the stopping instance")
        // Released only once the creation is parked on the instance's drop: a creation that
        // didn't wait would publish while the stop is still held.
        #expect(await parked.waitForArrivals(1), "p2's creation waits for the stopping instance's drop")
        detached.open()

        #expect(await stop.value == .stopped(timedOut: false))
        await join.value
        #expect(await connection.waitUntilFrames { $0.contains { $0.kind == .joinResponse } }, "p2 joined")
        let fresh = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(fresh.epoch != old.epoch)
        // The fresh instance was published only after the stopped one's destroy ended.
        let order = events.all
        let finalized = try #require(order.firstIndex(of: "afterFinalize"))
        let published = try #require(order.firstIndex(of: "publish"))
        #expect(finalized < published, "\(order)")
        withExtendedLifetime(old) {}
        try await f.host.shutdown()
    }

    @Test("a session still joining at the stop is refused and closed with 4014; no join reaches the stopped instance")
    func joiningSessionAtStopIsRefused() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let router = f.server.landRouter
        let admitHeld = Gate()
        await router.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.beforeAdmit) { await admitHeld.arrive() }.hook)

        let p2 = SessionID("s-p2")
        let connection = await f.connect(p2)
        let frame = try f.joinFrame(player: "p2")
        let join = Task { await sendJoinBudgetOff(router, frame, from: p2) }
        #expect(await admitHeld.waitForArrivals(1), "p2 is bound and its admission pending")

        #expect(await f.server.stopLand(landID: f.landID) == .stopped(timedOut: false))
        admitHeld.open()
        await join.value

        #expect(await connection.closeCode == SessionClose.Code.landStopped)
        #expect(await connection.messages.contains { $0.kind == .joinResponse } == false)
        #expect(await router.isBound(sessionID: p2) == false)
        #expect(events.all.contains("leave:p1"))
        try await f.host.shutdown()
    }

    @Test("a stop past the host's shutdownTimeout answers timedOut, shared by a second DELETE; it finishes in the background")
    func stopPastItsBoundTimesOut() async throws {
        let events = Events()
        let finalized = Gate()
        finalized.open()
        let f = try await Fixture.make(
            land: makeLand(events: events, afterFinalize: { await finalized.arrive() }),
            shutdownTimeout: .milliseconds(200)
        )
        try await f.join("p1")
        let leavesHeld = Gate()
        defer { leavesHeld.open() }
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.stopSnapshot) { await leavesHeld.arrive() }.hook)
        let router = await adminRouter(f)

        // Success is the response itself: the bound passes while the leaves are held.
        let first = try await deleteLand(router, f.landID)
        #expect(first.status == .ok)
        #expect(try stopBody(first) == StopLandResponseBody(stopped: true, timedOut: true))
        #expect(leavesHeld.arrivalCount == 1)
        let second = try await deleteLand(router, f.landID)
        #expect(try stopBody(second) == StopLandResponseBody(stopped: true, timedOut: true))
        #expect(leavesHeld.arrivalCount == 1, "the second DELETE shared the stop")

        leavesHeld.open()
        #expect(await finalized.waitForArrivals(1), "the destroy finished in the background")
        #expect(events.all.contains("leave:p1"))
        #expect(events.count("finalize") == 1)
        try await f.host.shutdown()
    }

    @Test("a cancelled stop request doesn't cancel the stop: the land is destroyed and its ID is free")
    func cancelledRequestStillDestroys() async throws {
        let events = Events()
        let finalized = Gate()
        finalized.open()
        let f = try await Fixture.make(land: makeLand(events: events, afterFinalize: { await finalized.arrive() }))
        try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        let leavesHeld = Gate()
        defer { leavesHeld.open() }
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.stopSnapshot) { await leavesHeld.arrive() }.hook)

        let server = f.server
        let landID = f.landID
        let request = Task { await server.stopLand(landID: landID) }
        #expect(await leavesHeld.waitForArrivals(1), "the stop's leaves are held")
        request.cancel()
        // The request returns while the stop is still held: its wait ends, not the stop.
        let returned = Gate()
        returned.open()
        let result = StopResultRecorder()
        Task { result.set(await request.value); await returned.arrive() }
        #expect(await returned.waitForArrivals(1), "the cancelled request stops waiting before the stop ends")
        #expect(result.value == .stopped(timedOut: true))

        leavesHeld.open()
        #expect(await finalized.waitForArrivals(1), "the destroy ran")
        #expect(events.all.contains("leave:p1"))
        // The entry was dropped: a join gets a fresh instance at once, not a drain wait (which
        // would outlast the join's wait, `drainWaitTimeout` being 30 s).
        try await f.join("p2")
        let fresh = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(fresh.epoch != old.epoch)
        withExtendedLifetime(old) {}
        try await f.host.shutdown()
    }

    @Test("a host shutdown during a stop waits for the stop's leaves: OnLeave runs before the destroy")
    func shutdownDuringStopKeepsItsLeaves() async throws {
        let events = Events()
        // Whichever comes first: the shutdown waiting for in-flight leaves, or the destroy's
        // OnFinalize. Open, so neither blocks.
        let shutdownProgress = Gate()
        shutdownProgress.open()
        let f = try await Fixture.make(land: makeLand(events: events, afterFinalize: { await shutdownProgress.arrive() }))
        try await f.join("p1")
        let snapshot = Gate()
        defer { snapshot.open() }
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.stopSnapshot) { await snapshot.arrive() }
            .on(.waitingForDisconnectForwards) { await shutdownProgress.arrive() }
            .hook)

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await snapshot.waitForArrivals(1), "the stop removed its session from the router")
        let shutdown = Task { try await f.host.shutdown() }
        // The shutdown either waits for the stop's leave, or destroys the land under it.
        #expect(await shutdownProgress.waitForArrivals(1))
        snapshot.open()
        try await shutdown.value
        _ = await stop.value

        let all = events.all.filter { !$0.hasPrefix("destroyWhenEmpty") }
        #expect(all == ["leave:p1", "finalize", "afterFinalize"], "the leave ran before the destroy: \(all)")
    }

    @Test("a creation cancelled before its drop wait starts keeps no wait")
    func cancelledCreationKeepsNoDropWait() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let manager = f.server.landManager
        let detached = Gate()
        let drainWait = Gate()
        defer { detached.open(); drainWait.open() }
        await manager.installHolds(HoldRegistry<LandManagerHoldPoint>()
            .on(.stopDetached) { await detached.arrive() }
            .on(.drainWait) { await drainWait.arrive() }
            .hook)

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await detached.waitForArrivals(1))
        let p2 = SessionID("s-p2")
        _ = await f.connect(p2)
        let frame = try f.joinFrame(player: "p2")
        let router = f.server.landRouter
        let join = Task { await sendJoinBudgetOff(router, frame, from: p2) }
        #expect(await drainWait.waitForArrivals(1), "p2's creation listed the stopping instance")

        // Cancelled while held: its bounded wait sees the cancel before it starts the waiter.
        await manager.cancelCreationsForTesting()
        drainWait.open()
        await join.value
        #expect(await manager.dropWaitCountForTesting == 0, "the cancelled creation's wait left nothing behind")

        detached.open()
        #expect(await stop.value == .stopped(timedOut: false))
        #expect(await f.server.landRouter.closingEpochCountForTesting == 0, "the stop's closing mark went with the instance")
        try await f.host.shutdown()
    }

    @Test("a creation that listed a stopping instance and waits after its drop goes on at once")
    func dropBeforeTheWaitIsSeen() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        // Past the hang guard, and bounded: a missed drop fails the join's wait below, then
        // the creation gives up here and the test ends.
        await f.server.landManager.setDrainWaitTimeout(hangBound * 2)
        let detached = Gate()
        let drainWait = Gate()
        await f.server.landManager.installHolds(HoldRegistry<LandManagerHoldPoint>()
            .on(.stopDetached) { await detached.arrive() }
            .on(.drainWait) { await drainWait.arrive() }
            .hook)

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await detached.waitForArrivals(1))
        let p2 = SessionID("s-p2")
        let connection = await f.connect(p2)
        let frame = try f.joinFrame(player: "p2")
        let router = f.server.landRouter
        let join = Task { await sendJoinBudgetOff(router, frame, from: p2) }
        #expect(await drainWait.waitForArrivals(1), "p2's creation listed the stopping instance")

        // The stop finishes and drops the instance (its destroy awaits the drop) before the
        // creation's wait registers.
        detached.open()
        #expect(await stop.value == .stopped(timedOut: false))
        drainWait.open()
        #expect(await connection.waitUntilFrames { $0.contains { $0.kind == .joinResponse } }, "p2 joined at once")
        await join.value
        let fresh = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(fresh.epoch != old.epoch)
        withExtendedLifetime(old) {}
        try await f.host.shutdown()
    }
}

/// A string probe log, readable from the test.
private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    private var waiters: [Int: (entry: String, continuation: CheckedContinuation<Bool, Never>)] = [:]
    private var nextWaiterID = 0

    func append(_ entry: String) {
        let resumed: [CheckedContinuation<Bool, Never>] = lock.withLock {
            list.append(entry)
            let ids = waiters.filter { $0.value.entry == entry }.map(\.key)
            return ids.compactMap { waiters.removeValue(forKey: $0)?.continuation }
        }
        resumed.forEach { $0.resume(returning: true) }
    }

    /// Returns `true` once `entry` was appended; resumed by `append`, not by polling. `false`
    /// after `hangBound`: a suite's time limit doesn't resume a continuation, so without this a
    /// probe that never comes hangs the test process.
    func waitFor(_ entry: String) async -> Bool {
        let id = lock.withLock { () -> Int in
            defer { nextWaiterID += 1 }
            return nextWaiterID
        }
        let hangGuard = Task { [weak self] in
            try? await safeTaskSleep(for: hangBound)
            self?.expire(id)
        }
        defer { hangGuard.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let now: Bool = lock.withLock {
                if list.contains(entry) { return true }
                waiters[id] = (entry, continuation)
                return false
            }
            if now { continuation.resume(returning: true) }
        }
    }

    private func expire(_ id: Int) {
        let waiter = lock.withLock { waiters.removeValue(forKey: id) }
        waiter?.continuation.resume(returning: false)
    }
}

@Suite(
    "A hosted land that fails (#535), without the host's stop hook",
    .joinBudgetOff,
    .timeLimit(.minutes(2))
)
struct HostedLandFailureTests {
    private struct PlanFault: Error {}

    /// Makes the land's next in-turn sync plan throw, then joins `player`, whose join's sync
    /// phase is that plan: the first throw ends the land (#535 row 15).
    private func failTheLandThroughAJoin(_ f: Fixture, player: String) async throws {
        let container = try #require(await f.server.landManager.getLand(landID: f.landID))
        await container.transportAdapter.setSyncPlanFaultForTesting { throw PlanFault() }
        let session = SessionID("s-\(player)")
        _ = await f.connect(session)
        let frame = try f.joinFrame(player: player)
        let router = f.server.landRouter
        Task { await router.onMessage(frame, from: session) }
    }

    @Test("its sessions close with 4016, no OnLeave runs, the land is dropped, and a rejoin gets a new instance by epoch")
    func failedLandClosesAndIsReplaced() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, c1) = try await f.join("p1")
        let (_, c2) = try await f.join("p2")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        let keeper = old.keeper
        // An open gate at the teardown's hold: its arrival is the event that the land failed.
        let teardown = Gate()
        teardown.open()
        await keeper.installHolds(HoldRegistry.at(.landFailedTeardown) { await teardown.arrive() })

        try await failTheLandThroughAJoin(f, player: "p3")
        #expect(await teardown.waitForArrivals(1), "the land failed")
        #expect(keeper.failure?.kind == .syncPlan)
        #expect(keeper.destructionCause == .failed)
        await keeper.waitUntilDrained()

        #expect(await c1.closeCode == SessionClose.Code.landFailed)
        #expect(await c2.closeCode == SessionClose.Code.landFailed)
        #expect(!events.all.contains { $0.hasPrefix("leave:") }, "no OnLeave on a failed land: \(events.all)")
        #expect(events.count("finalize") == 1)
        // The drain awaited `onLandDestroyed`, which dropped the land by its epoch.
        #expect(await f.server.listLands().contains(f.landID) == false, "the manager dropped the land")

        // A rejoin builds a new instance: a different epoch, not the failed keeper.
        let session = SessionID("s-p1-again")
        let connection = await f.connect(session)
        await sendJoinBudgetOff(f.server.landRouter, try f.joinFrame(player: "p1"), from: session)
        #expect(await connection.waitUntilFrames { $0.contains { $0.kind == .joinResponse } }, "rejoined")
        let fresh = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(fresh.epoch != old.epoch)
        #expect(fresh.keeper !== keeper)
        #expect(fresh.keeper.failure == nil)
        try await f.host.shutdown()
    }

    @Test("an admin stop racing the teardown joins it: one destroy, the cause stays .failed")
    func adminStopJoinsTheFailedTeardown() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, c1) = try await f.join("p1")
        let keeper = try await f.keeper()
        let teardown = Gate()
        await keeper.installHolds(HoldRegistry.at(.landFailedTeardown) { await teardown.arrive() })
        let probes = ProbeLog()
        await keeper.setInTurnProbeForTesting { probes.append($0) }

        try await failTheLandThroughAJoin(f, player: "p2")
        #expect(await teardown.waitForArrivals(1), "the failed land's teardown is held")
        #expect(keeper.destructionCause == .failed)

        // The stop runs while the teardown is held; its forceShutdown joins the teardown's task.
        let stopped = StopResultRecorder()
        let server = f.server, landID = f.landID
        let stop = Task { stopped.set(await server.stopLand(landID: landID)) }
        let joined = await probes.waitFor("force-shutdown-joined")
        // On a regression, release the teardown so the stop and the test end instead of hanging.
        if !joined { teardown.open() }
        #expect(joined, "the stop reached forceShutdown")
        #expect(stopped.value == nil, "the stop waits for the held teardown")
        #expect(events.count("finalize") == 0)

        teardown.open()
        await stop.value
        #expect(stopped.value == .stopped(timedOut: false))
        #expect(events.count("finalize") == 1, "one destroy: \(events.all)")
        #expect(keeper.destructionCause == .failed, "the first cause stays")
        #expect(!events.all.contains { $0.hasPrefix("leave:") }, "no OnLeave on a failed land")
        // The stop's close came first here: the close code is decided per path until the host
        // hook (#535 part B) reads the cause at each close.
        #expect([SessionClose.Code.landStopped, SessionClose.Code.landFailed].contains(await c1.closeCode ?? 0))
        try await f.host.shutdown()
    }
}

// MARK: - A failed land's stop (#535 B2)

private func testFailure() -> LandFailure {
    LandFailure(kind: .syncEncode, detail: "test failure", position: LandFailurePosition(stage: .syncPhase))
}

/// `body`'s result, or nil after 10 s: a wait that hangs (a teardown waiting on itself) fails its
/// test, well inside the suite's time limit. A hang guard, not a timing assumption. The body
/// runs unstructured, so a body that never returns doesn't hold this call (a task group would
/// wait for it).
private func bounded<T: Sendable>(_ body: @escaping @Sendable () async -> T) async -> T? {
    let race = BoundedRace<T>()
    return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        race.install(continuation)
        // The timer is cancelled once the body wins, so a finished test holds no task.
        let timer = Task {
            try? await safeTaskSleep(for: .seconds(10))
            race.settle(nil)
        }
        Task {
            race.settle(await body())
            timer.cancel()
        }
    }
}

/// The first of `bounded`'s two outcomes.
private final class BoundedRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var outcome: T??

    func install(_ continuation: CheckedContinuation<T?, Never>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(returning: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func settle(_ value: T?) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = .some(value)
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

@Suite("Land stop: a failed land (#535 B2)", .joinBudgetOff, .serialized, .timeLimit(.minutes(2)))
struct FailedLandStopTests {
    @Test("a failed land is stopped by its host: sessions closed with 4016, no OnLeave, destroyed with .failed, detached")
    func failedLandIsStopped() async throws {
        let events = Events()
        let finalizePlayers = Events()
        let f = try await Fixture.make(land: makeLand(events: events, finalizePlayers: finalizePlayers))
        let (_, c1) = try await f.join("p1")
        let (_, c2) = try await f.join("p2")
        let keeper = try await f.keeper()

        await keeper.failLandForTesting(testFailure())
        // The host's stop joins the teardown: `forceShutdown` returns once both are done.
        guard await bounded({ await keeper.forceShutdown() }) != nil else {
            // A hung teardown would hang the host's shutdown too: end the test here.
            Issue.record("the teardown hung"); return
        }

        #expect(await c1.closeCode == SessionClose.Code.landFailed)
        #expect(await c2.closeCode == SessionClose.Code.landFailed)
        #expect(keeper.destructionCause == .failed)
        #expect(!events.all.contains { $0.hasPrefix("leave:") }, "no OnLeave on a failed land: \(events.all)")
        #expect(events.count("finalize") == 1)
        #expect(finalizePlayers.all == ["p1,p2"], "the state still holds the players OnLeave would have removed")
        _ = await f.server.stopLand(landID: f.landID)  // shares the failure's stop if it's still running
        #expect(await f.server.listLands().contains(f.landID) == false)
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        try await f.host.shutdown()
    }

    /// #1563, the host branch: the host's stop closes the sessions the router knew, and no close
    /// set is read. A join held before its bind (`.registrationTransportAnswered`) when the land
    /// fails: the stop waits for that chain, so nothing is closed while it is held. Released
    /// after the failure closed the gate, the join (whose bind is the join end's, not
    /// `registerBind`) ends closed with 4016, not joined, and the stop closes the joined
    /// session with 4016. A guard: this holds without #1563's door too.
    @Test("#1563: a router join held before its bind when the land fails ends closed with 4016, not joined; the host's stop closes the rest")
    func heldJoinAcrossTheHostStopIsClosed() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, c1) = try await f.join("p1")
        let container = try #require(await f.server.landManager.getLand(landID: f.landID))
        let keeper = container.keeper, adapter = container.transportAdapter
        let bind = Gate()
        defer { bind.open() }
        await adapter.installHolds(HoldRegistry<TransportAdapterHoldPoint>()
            .on(.joinAnswerStep, arrival: 1) { await bind.arrive() }
            .hook)
        let (s2, c2, joined) = try await f.startJoin("p2")
        try #require(await bind.waitForArrivals(1), "p2's join never reached its bind")

        await keeper.failLandForTesting(testFailure())
        try #require(adapter.outputGate.isClosed, "the failure closed the gate")
        let closedWhileHeld = (await c1.closed, await c2.closed)
        print("PROBE1563-host closedWhileHeld p1=\(closedWhileHeld.0) p2=\(closedWhileHeld.1)")
        bind.open()
        #expect(await bounded({ await joined.value }) != nil, "p2's join never returned")
        guard await bounded({ await keeper.forceShutdown() }) != nil else {
            Issue.record("the teardown hung"); return
        }
        let p1Close = await c1.closeCode, p2Close = await c2.closeCode
        #expect(p1Close == SessionClose.Code.landFailed, "p1's close: \(String(describing: p1Close))")
        #expect(p2Close == SessionClose.Code.landFailed, "p2's close: \(String(describing: p2Close))")
        #expect(await !adapter.isJoined(sessionID: s2), "the failed adapter joined p2")
        try await f.host.shutdown()
    }

    @Test("a land that fails while an admin stop is held after its snapshot: each later close request gives 4016, and the teardown waits for the stop's latch")
    func failureDuringAdminStopGives4016() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, connection) = try await f.join("p1")
        let keeper = try await f.keeper()
        let epoch = try #require(await f.server.landManager.getLand(landID: f.landID)).epoch
        let snapshot = Gate()
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.stopSnapshot) { await snapshot.arrive() }.hook)

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await snapshot.waitForArrivals(1), "the admin stop took its snapshot")
        let latch = try #require(f.server.stopFlightsForTesting.latch(for: epoch), "the detach created the epoch's latch")
        #expect(!latch.isSetForTesting)

        await keeper.failLandForTesting(testFailure())
        #expect(await keeper.waitForFailureForTesting())
        snapshot.open()

        // The teardown waits for the stop's latch, and the stop's destroy for the teardown.
        guard let result = await bounded({ await stop.value }) else {
            Issue.record("the stop and the teardown waited on each other"); return
        }
        #expect(result == .stopped(timedOut: false))
        #expect(await connection.closeCode == SessionClose.Code.landFailed, "the close request came after the failure")
        #expect(keeper.destructionCause == .failed)
        #expect(!events.all.contains { $0.hasPrefix("leave:") }, "no OnLeave on a failed land: \(events.all)")
        #expect(events.count("finalize") == 1)
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        try await f.host.shutdown()
    }

    @Test("a join whose session a stop removes before its post-admission check undoes itself with an OnLeave, before the land fails (#634)")
    func joinTailUndoneByAStop() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let admitted = Gate()
        let snapshot = Gate()
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>()
            .on(.afterAdmit) { await admitted.arrive() }
            .on(.stopSnapshot) { await snapshot.arrive() }
            .hook)
        let (_, connection, joined) = try await f.startJoin("p1")
        #expect(await admitted.waitForArrivals(1), "the join is held after its admission")
        // The land has the player once the join's input drain has run, still before the router's
        // join ends: a helper that returned at that point would return here. OnJoin runs in the
        // drain the keeper's join scheduled before it returned (a tickless in-turn join): wait for
        // that drain, not for the state.
        let keeper = try await f.keeper()
        #expect(await bounded { await keeper.waitForInputDrainIdleForTesting() } != nil, "the join's input drain ended")
        #expect(await f.players() == ["p1"], "OnJoin ran")

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await snapshot.waitForArrivals(1), "the stop removed the session and took its snapshot")
        admitted.open()
        guard await bounded({ await joined.value }) != nil else {
            Issue.record("the join's tail didn't return"); return
        }
        // The join undid itself: OnLeave ran while the stop was held. A failure here would come
        // after it, as in `failureDuringAdminStopGives4016` when its join hadn't returned.
        #expect(events.all == ["leave:p1"], "\(events.all)")

        snapshot.open()
        #expect(await stop.value == .stopped(timedOut: false))
        #expect(await connection.closeCode == SessionClose.Code.landStopped)
        try await f.host.shutdown()
    }

    /// `.afterAdmit`: before the router's join returns (#634). `.flipWaitResumed`: in the flip
    /// wait, after it returned (#614).
    @Test("the fixture's join returns only after the router's join and its flip wait have ended (#634, #614)", arguments: ["afterAdmit", "flipWaitResumed"])
    func fixtureJoinWaitsForTheRoutersJoin(point: String) async throws {
        let f = try await Fixture.make(land: makeLand(events: Events()))
        let admitted = Gate()
        let hold: LandRouterHoldPoint = point == "afterAdmit" ? .afterAdmit : .flipWaitResumed
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>().on(hold) { await admitted.arrive() }.hook)
        let returned = Events()
        let join = Task { try await f.join("p1"); returned.append("returned") }
        #expect(await admitted.waitForArrivals(1), "the join is held at \(point)")
        if point == "afterAdmit" {
            // OnJoin runs in the input drain the keeper's join scheduled; wait for it (see
            // `joinTailUndoneByAStop`). At `.flipWaitResumed` a turn has consumed OnJoin already.
            let keeper = try await f.keeper()
            #expect(await bounded { await keeper.waitForInputDrainIdleForTesting() } != nil, "the join's input drain ended")
        }
        #expect(await f.players() == ["p1"], "OnJoin ran")
        // The hold keeps the join from ending, so this can't fail on a correct
        // helper, whatever the timing. The pause only gives a helper that returns on the state
        // alone (it polls every 5 ms) the time to show it.
        try? await safeTaskSleep(for: .milliseconds(200))
        #expect(returned.all.isEmpty, "the fixture's join returned while the join was held at \(point)")
        admitted.open()
        try await join.value
        #expect(returned.all == ["returned"])
        try await f.host.shutdown()
    }

    @Test("a land that fails after an admin stop closed its sessions: the latch is set, the teardown doesn't wait, and the stop's destroy joins it")
    func failureAfterAdminStopClosedSessions() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, connection) = try await f.join("p1")
        let keeper = try await f.keeper()
        let closed = Gate()
        f.server.stopFlightsForTesting.onAfterSessionsClosedForTesting { _ in await closed.arrive() }

        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await closed.waitForArrivals(1), "the admin stop closed the sessions")
        await keeper.failLandForTesting(testFailure())
        // The stop is still held before its destroy: the teardown finishes on its own.
        guard await bounded({ await keeper.forceShutdown() }) != nil else {
            // A hung teardown would hang the host's shutdown too: end the test here.
            Issue.record("the teardown waited for the stop"); return
        }
        closed.open()

        #expect(await stop.value == .stopped(timedOut: false))
        #expect(await connection.closeCode == SessionClose.Code.landStopped, "closed before the failure")
        #expect(keeper.destructionCause == .failed)
        #expect(events.count("finalize") == 1)
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        f.server.stopFlightsForTesting.onAfterSessionsClosedForTesting(nil)
        try await f.host.shutdown()
    }

    @Test("a failure's stop and an admin DELETE racing at the detach share one stop: one detach, one destroy, 4016")
    func failureStopSharedWithAdminDelete() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, connection) = try await f.join("p1")
        let keeper = try await f.keeper()
        let detached = Gate()
        await f.server.landManager.installHolds(HoldRegistry<LandManagerHoldPoint>().on(.stopDetached) { await detached.arrive() }.hook)
        let shared = Gate()
        shared.open()
        f.server.stopFlightsForTesting.onSharedForTesting { _ in Task { await shared.arrive() } }

        await keeper.failLandForTesting(testFailure())
        #expect(await detached.waitForArrivals(1), "the failure's stop detached the land")
        let server = f.server
        let landID = f.landID
        let delete = Task { await server.stopLand(landID: landID) }
        #expect(await shared.waitForArrivals(1), "the DELETE shares the failure's stop")
        detached.open()

        #expect(await delete.value == .stopped(timedOut: false))
        guard await bounded({ await keeper.forceShutdown() }) != nil else {
            // A hung teardown would hang the host's shutdown too: end the test here.
            Issue.record("the teardown hung"); return
        }
        #expect(await connection.closeCode == SessionClose.Code.landFailed)
        #expect(detached.arrivalCount == 1, "one detach")
        #expect(events.count("finalize") == 1)
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        f.server.stopFlightsForTesting.onSharedForTesting(nil)
        try await f.host.shutdown()
    }

    @Test("a failure of an instance no longer stored stops nothing: the newer instance under its ID stays, the teardown doesn't wait, and the old instance's adapter closes its session with 4016")
    func oldEpochFailureDetachesNothing() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, oldConnection) = try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        await f.server.landManager.detachLand(landID: f.landID)
        try await f.join("p2")
        let fresh = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(fresh.epoch != old.epoch)

        await old.keeper.failLandForTesting(testFailure())
        guard await bounded({ await old.keeper.forceShutdown() }) != nil else {
            // A hung teardown would hang the host's shutdown too: end the test here.
            Issue.record("the hook waited although no latch exists for the old epoch"); return
        }
        #expect(old.keeper.destructionCause == .failed)
        #expect(await oldConnection.closeCode == SessionClose.Code.landFailed, "no host stop closed it: the adapter's fallback")
        #expect(await f.server.landManager.getLand(landID: f.landID)?.epoch == fresh.epoch)
        #expect(await f.players() == ["p2"])
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        try await f.host.shutdown()
    }

    @Test("a failure that shares another instance's stop still in flight waits for its end, then stops its own instance: 4016")
    func failureSharingAnotherEpochsStop() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        try await f.join("p1")
        let first = try #require(await f.server.landManager.getLand(landID: f.landID))
        // The first instance's admin stop is held after its destroy: its flight is still open.
        let destroyed = Gate()
        f.server.stopFlightsForTesting.onAfterDestroyForTesting { _ in await destroyed.arrive() }
        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await destroyed.waitForArrivals(1), "the first instance's stop is past its destroy")
        f.server.stopFlightsForTesting.onAfterDestroyForTesting(nil)

        // A second instance under the ID, which fails while the first stop's flight is open.
        let (_, connection) = try await f.join("p2")
        let second = try #require(await f.server.landManager.getLand(landID: f.landID))
        #expect(second.epoch != first.epoch)
        let shared = Gate()
        shared.open()
        f.server.stopFlightsForTesting.onSharedForTesting { _ in Task { await shared.arrive() } }
        await second.keeper.failLandForTesting(testFailure())
        // The failure's hook shares the first stop's flight, still open, before it ends.
        #expect(await shared.waitForArrivals(1), "the failure shares the first instance's stop")
        f.server.stopFlightsForTesting.onSharedForTesting(nil)
        destroyed.open()

        guard await bounded({ await second.keeper.forceShutdown() }) != nil else {
            Issue.record("the teardown hung"); return
        }
        #expect(await stop.value == .stopped(timedOut: false))
        #expect(await connection.closeCode == SessionClose.Code.landFailed, "the second instance's own stop closed its session")
        #expect(second.keeper.destructionCause == .failed)
        #expect(await f.server.listLands().contains(f.landID) == false)
        _ = await f.server.stopLand(landID: f.landID)
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        try await f.host.shutdown()
    }

    @Test("a failure of an instance no longer stored doesn't wait out another instance's stop in flight")
    func unstoredFailureDoesNotWaitForAnotherStop() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        let (_, oldConnection) = try await f.join("p1")
        let old = try #require(await f.server.landManager.getLand(landID: f.landID))
        await f.server.landManager.detachLand(landID: f.landID)
        try await f.join("p2")
        // The newer instance's admin stop, held after its snapshot: its flight stays open.
        let snapshot = Gate()
        await f.server.landRouter.installHolds(HoldRegistry<LandRouterHoldPoint>().on(.stopSnapshot) { await snapshot.arrive() }.hook)
        let server = f.server
        let landID = f.landID
        let stop = Task { await server.stopLand(landID: landID) }
        #expect(await snapshot.waitForArrivals(1), "the newer instance's stop is in flight")
        let shared = Gate()
        shared.open()
        f.server.stopFlightsForTesting.onSharedForTesting { _ in Task { await shared.arrive() } }

        await old.keeper.failLandForTesting(testFailure())
        #expect(await shared.waitForArrivals(1), "the old instance's failure shares the newer stop")
        f.server.stopFlightsForTesting.onSharedForTesting(nil)
        let finished = await bounded { await old.keeper.forceShutdown() }
        snapshot.open()
        guard finished != nil else {
            Issue.record("the old instance's teardown waited for the newer instance's stop"); return
        }
        #expect(old.keeper.destructionCause == .failed)
        #expect(await oldConnection.closeCode == SessionClose.Code.landFailed, "no host stop closed it: the adapter's fallback")
        #expect(await stop.value == .stopped(timedOut: false))
        #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0)
        try await f.host.shutdown()
    }

    @Test("stop and failure cycles of one land ID leave no latch behind")
    func cyclesLeaveNoLatch() async throws {
        let events = Events()
        let f = try await Fixture.make(land: makeLand(events: events))
        for cycle in 0..<4 {
            try await f.join("p\(cycle)")
            let keeper = try await f.keeper()
            if cycle.isMultiple(of: 2) {
                #expect(await f.server.stopLand(landID: f.landID) == .stopped(timedOut: false))
            } else {
                await keeper.failLandForTesting(testFailure())
                guard await bounded({ await keeper.forceShutdown() }) != nil else {
            // A hung teardown would hang the host's shutdown too: end the test here.
            Issue.record("the teardown hung"); return
        }
                _ = await f.server.stopLand(landID: f.landID)
            }
            #expect(f.server.stopFlightsForTesting.latchCountForTesting == 0, "cycle \(cycle)")
        }
        try await f.host.shutdown()
    }
}

@Suite("Land stop flights: the sessions-closed latch (#535 B2)", .joinBudgetOff)
struct StopLatchTests {
    @Test("latches are by epoch: removing an old epoch's latch keeps a newer one, and a waiter holding a removed latch still returns")
    func latchesAreByEpoch() async {
        let flights = LandStopFlights()
        let old = flights.createLatch(for: Epoch(rawValue: 1))
        let new = flights.createLatch(for: Epoch(rawValue: 2))
        #expect(flights.createLatch(for: Epoch(rawValue: 1)) === old, "created once per epoch")
        let waiter = Task { await old.wait() }
        flights.removeLatch(for: Epoch(rawValue: 1), ifIdenticalTo: old)
        flights.removeLatch(for: Epoch(rawValue: 2), ifIdenticalTo: old)
        #expect(flights.latch(for: Epoch(rawValue: 1)) == nil)
        #expect(flights.latch(for: Epoch(rawValue: 2)) === new, "another stop's latch stays")
        old.set()
        await waiter.value
        #expect(flights.latchCountForTesting == 1)
    }
}

// MARK: - A land that fails while a leave is held in its resolver (#1763)

@PlainData
private struct HeldLeaveOutput: ResolverOutput {}

/// The gates of the sessions whose OnLeave resolver is held.
private enum HeldLeaves {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [SessionID: Gate] = [:]
    static func gate(_ session: SessionID?) -> Gate? { lock.withLock { session.flatMap { gates[$0] } } }
    static func hold(_ session: SessionID, _ gate: Gate?) { lock.withLock { gates[session] = gate } }
}

private struct HeldLeaveResolver: ContextResolver {
    typealias Output = HeldLeaveOutput
    static func resolve(ctx: ResolverContext) async throws -> HeldLeaveOutput {
        await HeldLeaves.gate(ctx.sessionID)?.arrive()
        return HeldLeaveOutput()
    }
}

private func heldLeaveLand(_ events: Events) -> LandDefinition<ShutdownState> {
    Land(landType, using: ShutdownState.self) {
        Rules {
            OnJoin { state, ctx in state.players.append(ctx.playerID.rawValue) }
            OnLeave(resolvers: HeldLeaveResolver.self) { _, _, ctx in events.append("leave:\(ctx.playerID.rawValue)") }
        }
        Lifetime { OnFinalize { _, _ in events.append("finalize") } }
    }
}

/// Returns once no ended flow's worker is out: the held resolver's late result was taken.
private func waitForLateFlowResults(_ core: isolated LiveLandTurns) async {
    _ = await core.waitForSettle { view -> Bool? in view.machine.flows.retiring.isEmpty ? true : nil }
}

/// #1763. The keeper answers a leave whose resolver was running when the land failed only at the
/// land's end, and the land's end waits for the failure's notice. Nothing the notice waits for
/// may wait for that leave, or the land never ends.
@Suite("A land that fails while a leave is held in its resolver (#1763)", .joinBudgetOff, .resolverDeadlinesOff, .timeLimit(.minutes(2)))
struct FailedLandHeldLeaveTests {
    /// Who already waits for the held leave when the land fails.
    enum Waiting: String, CaseIterable {
        /// Only the client whose disconnect began it.
        case nobody
        /// An admin stop, queued behind a client's leave.
        case adminStop
        /// An admin stop whose own leave of the player is the held one: nothing is queued.
        case adminStopsOwnLeave
        /// The host's shutdown, whose steps have no deadline here. A guard: it held before #1763,
        /// because the shutdown had taken the sessions already.
        case hostShutdown
    }

    @Test("a held leave: the others are closed and the land ends without it, its late result changes nothing, and the ID takes a new instance",
          arguments: Waiting.allCases)
    func theLandEndsWithoutTheHeldLeave(_ waiting: Waiting) async throws {
        let events = Events()
        let f = try await Fixture.make(land: heldLeaveLand(events))
        let host = f.host, server = f.server, landID = f.landID
        let (leaver, leaverConnection) = try await f.join("held-leaver-\(waiting.rawValue)")
        let stays: RecordingConnection? = waiting == .adminStopsOwnLeave ? nil : try await f.join("held-stays-\(waiting.rawValue)").1
        let container = try #require(await server.landManager.getLand(landID: landID))
        let keeper = container.keeper
        let port = AdapterTestPort(adapter: container.transportAdapter)
        let gate = Gate()
        HeldLeaves.hold(leaver, gate)
        defer { gate.open(); HeldLeaves.hold(leaver, nil) }

        // The leave is in its resolver, and `waiter` waits for it.
        let stopped = StopResultRecorder()
        let waiter: Task<Void, Never>?
        if waiting != .adminStopsOwnLeave { await server.transport.handleDisconnection(sessionID: leaver) }
        switch waiting {
        case .nobody: waiter = nil
        case .adminStop, .adminStopsOwnLeave: waiter = Task { stopped.set(await server.stopLand(landID: landID)) }
        case .hostShutdown: waiter = Task { try? await host.shutdown() }
        }
        try #require(await gate.waitForArrivals(1), "control: the leave never reached its resolver")
        if waiting == .adminStop || waiting == .hostShutdown {
            try #require(await bounded { await port.waitForLanes { !$0.land.queue.isEmpty } } != nil, "control: the waiter isn't behind the held leave")
        }

        await keeper.failLandForTesting(testFailure())
        guard await bounded({ await keeper.forceShutdown() }) != nil else {
            // A hung teardown would hang the host's shutdown too: end the test here.
            Issue.record("the teardown waits for the held leave"); return
        }
        // The gate is still closed: all of this is before the resolver returns.
        #expect(events.all == ["finalize"], "one destroy, and no OnLeave on a failed land")
        let code = waiting == .hostShutdown ? SessionClose.goingAway.code : SessionClose.Code.landFailed
        let closing = stays ?? leaverConnection
        #expect(await closing.waitUntilClosed())
        #expect(await closing.closeCode == code)
        if let waiter { try #require(await bounded { await waiter.value } != nil, "the waiter still waits for the held leave") }
        if waiting == .adminStop || waiting == .adminStopsOwnLeave { #expect(stopped.value == .stopped(timedOut: false)) }
        #expect(await port.disconnectAnswers.isEmpty, "a disconnect's caller is still waiting")
        #expect(await port.membershipEndSteps == 1, "the teardown ended the membership a second time")
        let ended = await port.disconnectsEndedDelivered
        #expect(ended == (stays == nil ? 1 : 2), "each disconnect's caller is answered once")

        if waiting != .hostShutdown {
            try await f.join("held-new-\(waiting.rawValue)")
            #expect(await server.landManager.getLand(landID: landID)?.epoch != container.epoch, "the ID has a new instance")
        }

        // The resolver returns to a land that has ended: nothing of its leave runs.
        let core = try #require(keeper.liveTurns)
        #expect(await keeper.testPort.flowLateTables().retiring == 1, "control: the held resolver isn't out any more")
        let players = await keeper.currentState().players
        gate.open()
        try #require(await bounded { await waitForLateFlowResults(core) } != nil, "the late result was never taken")
        // The adapter's own work for the leave ends on another path than the keeper's worker.
        try #require(await bounded { await port.waitForLeaveWorkDone() } != nil, "the adapter's work for the leave never ended")
        #expect(await keeper.testPort.flowLateTables().lateUnmatched == 0)
        #expect(events.all == ["finalize"], "the late leave ran a handler")
        #expect(await keeper.currentState().players == players, "the late leave wrote the state")
        #expect(await port.disconnectsEndedDelivered == ended, "the late leave answered a caller again")
        #expect(await port.leaveWork == 0)
        if waiting != .hostShutdown { try await host.shutdown() }
    }
}
