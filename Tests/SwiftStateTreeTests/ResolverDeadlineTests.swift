// Tests/SwiftStateTreeTests/ResolverDeadlineTests.swift
//
// The resolver deadline (#104) and the OnJoin failure it makes routine: a join whose OnJoin
// resolvers throw or time out removes the player it inserted, and an empty land gets its destroy
// timer back. A stuck resolver waits on a gate that ignores cancellation, so it never ends on
// its own: its outcome doesn't depend on timing, only the deadline's length does.

import Foundation
import Testing
import SwiftStateTreeTestSupport
@testable import SwiftStateTree

@StateNodeBuilder
struct DeadlineTestState: StateNodeProtocol {
    /// What ran, in order: "join:<player>", "leave:<player>".
    @Sync(.broadcast)
    var log: [String] = []

    public init() {}
}

@PlainData
struct DeadlineResolverOutput: ResolverOutput {
    let value: Int
}

/// Behaviour by player ID: "stuck-<n>" waits on `DeliveryGates` gate n, a key from
/// `freshKey()` (ignoring cancellation), "sleep-<n>"
/// sleeps until cancelled, "gatesleep-<n>" waits on `DeliveryGates` gate n (ignoring
/// cancellation) and then sleeps until cancelled, "fail-<n>" throws; any other player passes. A client ID starting
/// with "sleep-" sleeps too, whatever the player; "gatefail-<n>" waits on `DeliveryGates` gate n
/// (ignoring cancellation), then throws.
private enum DeadlineBehaviour {
    static func run(_ ctx: ResolverContext) async throws -> DeadlineResolverOutput {
        let client = ctx.clientID.rawValue
        if client.hasPrefix("sleep-") {
            try await safeTaskSleep(for: .seconds(3600))
        } else if client.hasPrefix("gatefail-") {
            await DeliveryGates.gate(Int(client.split(separator: "-").last ?? "") ?? 0).enterAndWait()
            throw ResolverError.dataLoadFailed("gatefail")
        }
        let id = ctx.playerID.rawValue
        let key = Int(id.split(separator: "-").last ?? "") ?? 0
        if id.hasPrefix("stuck-") {
            await DeliveryGates.gate(key).enterAndWait()
        } else if id.hasPrefix("gatesleep-") {
            await DeliveryGates.gate(key).enterAndWait()
            try await safeTaskSleep(for: .seconds(3600))
        } else if id.hasPrefix("sleep-") {
            try await safeTaskSleep(for: .seconds(3600))
        } else if id.hasPrefix("fail-") {
            throw ResolverError.dataLoadFailed("fail")
        }
        return DeadlineResolverOutput(value: 0)
    }
}

struct DeadlineJoinResolver: ContextResolver {
    typealias Output = DeadlineResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> DeadlineResolverOutput {
        try await DeadlineBehaviour.run(ctx)
    }
}

/// OnLeave: "leaver-<n>" waits on `DeliveryGates` gate n, a key from `freshKey()`, ignoring
/// cancellation (its OnJoin passes); "leavefail-<n>" waits the same way, then throws.
struct DeadlineLeaveResolver: ContextResolver {
    typealias Output = DeadlineResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> DeadlineResolverOutput {
        let id = ctx.playerID.rawValue
        if id.hasPrefix("leaver-") {
            await DeliveryGates.gate(Int(id.split(separator: "-").last ?? "") ?? 0).enterAndWait()
        } else if id.hasPrefix("leavefail-") {
            await DeliveryGates.gate(Int(id.split(separator: "-").last ?? "") ?? 0).enterAndWait()
            throw ResolverError.dataLoadFailed("leavefail")
        }
        return DeadlineResolverOutput(value: 0)
    }
}

/// Tickless, OnJoin and OnLeave with resolvers; with `destroyWhenEmpty`, destroyed 1 ms after
/// it empties (only the destroy test: elsewhere a pause would let the land close under it).
private func makeDeadlineDefinition(destroyWhenEmpty: Bool) -> LandDefinition<DeadlineTestState> {
    guard destroyWhenEmpty else {
        return Land("deadline-test", using: DeadlineTestState.self) {
            Rules {
                OnJoin(resolvers: DeadlineJoinResolver.self) { state, _, ctx in
                    state.log.append("join:\(ctx.playerID.rawValue)")
                }
                OnLeave(resolvers: DeadlineLeaveResolver.self) { state, _, ctx in
                    state.log.append("leave:\(ctx.playerID.rawValue)")
                }
            }
        }
    }
    return Land("deadline-test", using: DeadlineTestState.self) {
        Rules {
            OnJoin(resolvers: DeadlineJoinResolver.self) { state, _, ctx in
                state.log.append("join:\(ctx.playerID.rawValue)")
            }
            OnLeave(resolvers: DeadlineLeaveResolver.self) { state, _, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue)")
            }
        }
        Lifetime {
            DestroyWhenEmpty(after: .milliseconds(1)) { _, _ in }
        }
    }
}

/// A resolver that returns at once (F-d's OnJoin half).
struct DeadlineQuickResolver: ContextResolver {
    typealias Output = DeadlineResolverOutput
    static func resolve(ctx: ResolverContext) async throws -> DeadlineResolverOutput {
        DeadlineResolverOutput(value: 1)
    }
}

/// Tickless; CanJoin's resolver is the deadline one, OnJoin's returns at once (F-d).
private func makeCanJoinStuckDefinition() -> LandDefinition<DeadlineTestState> {
    Land("deadline-test-canjoin", using: DeadlineTestState.self) {
        Rules {
            CanJoin(resolvers: DeadlineJoinResolver.self) { _, _, _, _ in .allow }
            OnJoin(resolvers: DeadlineQuickResolver.self) { state, _, ctx in
                state.log.append("join:\(ctx.playerID.rawValue)")
            }
        }
    }
}

/// Tickless, OnJoin and OnLeave with resolvers, destroyed 600 s after it empties: long enough
/// that no timer fires before a case reads it.
private func makeLongTimerDeadlineDefinition() -> LandDefinition<DeadlineTestState> {
    Land("deadline-test-long-timer", using: DeadlineTestState.self) {
        Rules {
            OnJoin(resolvers: DeadlineJoinResolver.self) { state, _, ctx in
                state.log.append("join:\(ctx.playerID.rawValue)")
            }
            OnLeave(resolvers: DeadlineLeaveResolver.self) { state, _, ctx in
                state.log.append("leave:\(ctx.playerID.rawValue)")
            }
        }
        Lifetime {
            DestroyWhenEmpty(after: .seconds(600)) { _, _ in }
        }
    }
}

/// OnInitialize: waits on `DeliveryGates` gate n of its land "deadline-init:<n>", a key from
/// `freshKey()`, ignoring cancellation.
@PlainData
struct DeadlineInitResolver: Resolver {
    typealias Dependencies = NoServices
    let landID: String

    typealias Output = DeadlineResolverOutput
    func resolve(_ deps: NoServices) async throws -> DeadlineResolverOutput {
        let key = Int(landID.split(separator: ":").last ?? "") ?? 0
        await DeliveryGates.gate(key).enterAndWait()
        return DeadlineResolverOutput(value: 0)
    }
}

/// Tickless, OnInitialize with a held resolver, and OnFinalize: "init", "join:<p>", "finalize".
private func makeInitDefinition() -> LandDefinition<DeadlineTestState> {
    Land("deadline-init", using: DeadlineTestState.self) {
        Rules {
            OnJoin { state, ctx in
                state.log.append("join:\(ctx.playerID.rawValue)")
            }
        }
        Lifetime {
            OnInitialize().prepare { _, ctx in DeadlineInitResolver(landID: ctx.landID) } apply: { state, _, _ in
                state.log.append("init")
            }
            OnFinalize { state, _ in
                state.log.append("finalize")
            }
        }
    }
}

/// Built in the caller's task: its eager initialization inherits the caller's deadline override
/// and metrics. The land ID is set at creation, before that initialization reads it.
private func makeInitKeeper(gateKey: Int, transport: DestroyRecorder) -> LandKeeper<DeadlineTestState> {
    LandKeeper<DeadlineTestState>(
        definition: makeInitDefinition(),
        initialState: DeadlineTestState(),
        autoStartLoops: false,
        landID: "deadline-init:\(gateKey)",
        transport: transport
    )
}

/// Records the end of the land's destruction.
private final class DestroyRecorder: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var flag = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var destroyed: Bool { lock.withLock { flag } }

    /// Returns once the land's destruction ended. A continuation, not a yield spin: a spin can
    /// starve the 1 ms destroy timer on a loaded runner.
    func waitUntilDestroyed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if flag { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            flag = true
            let all = waiters
            waiters = []
            return all
        }
        toResume.forEach { $0.resume() }
    }
    /// Opts in (#546 L2d): a live keeper's transport runs its sync phase in turn. Sends nothing.
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool { true }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        InTurnSyncOutput(includeSync ? .committed(clearDirtyFlags: true) : .notRequested)
    }
    func waitForWriterDrainForInTurnSync() async {}
}

private func makeKeeper(destroyWhenEmpty: Bool = false, transport: (any LandKeeperTransport)? = nil) -> LandKeeper<DeadlineTestState> {
    LandKeeper<DeadlineTestState>(
        definition: makeDeadlineDefinition(destroyWhenEmpty: destroyWhenEmpty),
        initialState: DeadlineTestState(),
        autoStartLoops: false,
        transport: transport
    )
}

/// Runs `body` with a resolver deadline of `deadline` and its own metrics.
private func withDeadline<T: Sendable>(
    _ deadline: Duration,
    metrics: ResolverDeadlineMetrics,
    _ body: () async throws -> T
) async rethrows -> T {
    try await ResolverDeadline.$overrideForTesting.withValue(deadline) {
        try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
            try await body()
        }
    }
}

private func join(_ keeper: LandKeeper<DeadlineTestState>, _ player: String) async throws {
    try await keeper.join(playerID: PlayerID(player), clientID: ClientID("c-\(player)"), sessionID: SessionID("s-\(player)"))
}

private func joinThroughSession(_ keeper: LandKeeper<DeadlineTestState>, _ player: String) async throws {
    _ = try await keeper.join(
        session: PlayerSession(playerID: player),
        clientID: ClientID("c-\(player)"),
        sessionID: SessionID("s-\(player)"),
        services: LandServices()
    )
}

/// The deadline for operations expected to finish: long, so a loaded machine doesn't time them out.
private let generous = Duration.seconds(30)
/// The deadline for operations stuck on purpose.
private let short = Duration.milliseconds(20)

/// Whether `error` is a resolver timeout naming `resolver`.
private func isTimeout(_ error: any Error, naming resolver: String) -> Bool {
    guard case .timedOut(let names, _)? = error as? ResolverExecutionError else { return false }
    return names == [resolver]
}

@Suite("Resolver deadline", .timeLimit(.minutes(1)))
struct ResolverDeadlineTests {
    @Test("An OnJoin resolver stuck past the deadline: the join fails, no player is left, and the keeper takes the next join")
    func stuckOnJoinResolver() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }
        await withDeadline(short, metrics: metrics) {
            do {
                try await join(keeper, "stuck-\(key)")
                Issue.record("Expected a resolver timeout")
            } catch {
                #expect(isTimeout(error, naming: "DeadlineJoinResolver"), "\(error)")
            }
        }
        #expect(await keeper.playerCount() == 0, "the inserted player is removed")
        #expect(metrics.snapshot == .init(timeouts: 1, abandoned: 1, onLeaveDropped: 0, abandonedOnJoin: 1))
        try await expectAbandoned(keeper, .onJoin, 1)

        try await withDeadline(generous, metrics: metrics) { try await join(keeper, "p-1") }
        #expect(await keeper.playerCount() == 1)

        // The abandoned resolver ends: the gauge comes down, and its late result changes nothing.
        gate.release()
        try await expectAbandoned(keeper, .onJoin, 0)
        #expect(metrics.snapshot.abandoned == 0)
        #expect(await keeper.playerCount() == 1)
        #expect(await keeper.currentState().log == ["join:p-1"])
    }

    /// F-d (#1278): a join's abandonment counts in the phase main would be in. Here CanJoin's
    /// resolver is the stuck one, so it is CanJoin's on both paths (on `.flow` the merged group
    /// still has a CanJoin-declared resolver running); `stuckOnJoinResolver` is OnJoin's half.
    @Test("A CanJoin resolver stuck past the deadline counts as an abandoned CanJoin group (F-d)")
    func stuckCanJoinResolverCountsAsCanJoin() async throws {
        let keeper = LandKeeper<DeadlineTestState>(
            definition: makeCanJoinStuckDefinition(), initialState: DeadlineTestState(), autoStartLoops: false
        )
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }
        await withDeadline(short, metrics: metrics) {
            do {
                try await keeper.join(playerID: PlayerID("p"), clientID: ClientID("gatefail-\(key)"), sessionID: SessionID("s-p"))
                Issue.record("Expected a resolver timeout")
            } catch {
                #expect(isTimeout(error, naming: "DeadlineJoinResolver"), "\(error)")
            }
        }
        #expect(await keeper.playerCount() == 0)
        #expect(metrics.snapshot == .init(timeouts: 1, abandoned: 1, onLeaveDropped: 0, abandonedCanJoin: 1))
        try await expectAbandoned(keeper, .canJoin, 1)
        gate.release()
        try await expectAbandoned(keeper, .canJoin, 0)
    }

    @Test("A timed-out resolver that honours cancellation is cancelled: the abandoned gauge comes down without a release")
    func timedOutResolverIsCancelled() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        _ = await withDeadline(short, metrics: metrics) {
            await #expect(throws: ResolverExecutionError.self) { try await join(keeper, "sleep-2") }
        }
        try await expectAbandoned(keeper, .onJoin, 0)
        #expect(metrics.snapshot.abandoned == 0)
        #expect(metrics.snapshot.timeouts == 1)
    }

    @Test("Resolvers that finish within the deadline: the join goes through, nothing is counted")
    func resolverWithinDeadline() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        try await withDeadline(generous, metrics: metrics) {
            try await join(keeper, "p-3")
        }
        #expect(await keeper.playerCount() == 1)
        #expect(metrics.snapshot == .init(timeouts: 0, abandoned: 0, onLeaveDropped: 0))
    }

    @Test("An OnJoin resolver that throws (no deadline): no player is left, and the empty land is still destroyed", arguments: [false, true])
    func throwingOnJoinResolver(throughSession: Bool) async throws {
        let transport = DestroyRecorder()
        let keeper = makeKeeper(destroyWhenEmpty: true, transport: transport)
        try await withDeadline(.zero, metrics: ResolverDeadlineMetrics()) {
            do {
                if throughSession {
                    try await joinThroughSession(keeper, "fail-4")
                } else {
                    try await join(keeper, "fail-4")
                }
                Issue.record("Expected the resolver's error")
            } catch {
                guard case .resolverFailed(let name, _)? = error as? ResolverExecutionError else {
                    Issue.record("Unexpected error: \(error)")
                    return
                }
                #expect(name == "DeadlineJoinResolver")
            }
        }
        #expect(await keeper.playerCount() == 0, "the inserted player is removed")
        // The insert cancelled the destroy timer; the failure reschedules it.
        _ = try await withinDeadline("the empty land is destroyed") { () async -> Void in
            await transport.waitUntilDestroyed()
        }
    }

    @Test("An OnLeave resolver stuck past the deadline: OnLeave is dropped and counted, and a rejoin's OnJoin has no stale OnLeave after it")
    func stuckOnLeaveResolver() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let player = PlayerID("leaver-\(key)"), client = ClientID("c-leaver-\(key)")
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }
        try await withDeadline(generous, metrics: metrics) {
            try await keeper.join(playerID: player, clientID: client, sessionID: SessionID("s-leaver-\(key)"))
        }
        #expect(await keeper.currentState().log == ["join:leaver-\(key)"])

        await withDeadline(short, metrics: metrics) {
            do {
                try await keeper.leave(playerID: player, clientID: client, sessionID: SessionID("s-leaver-\(key)"))
                Issue.record("Expected a resolver timeout")
            } catch {
                #expect(isTimeout(error, naming: "DeadlineLeaveResolver"), "\(error)")
            }
        }
        #expect(await keeper.playerCount() == 0)
        #expect(metrics.snapshot == .init(timeouts: 1, abandoned: 1, onLeaveDropped: 1, abandonedOnLeave: 1))
        try await expectAbandoned(keeper, .onLeave, 1)

        // The rejoin, while the old OnLeave resolver still runs.
        try await withDeadline(generous, metrics: metrics) {
            try await keeper.join(playerID: player, clientID: client, sessionID: SessionID("s-leaver-\(key)b"))
        }
        gate.release()
        try await expectAbandoned(keeper, .onLeave, 0)
        #expect(metrics.snapshot.abandoned == 0)
        #expect(await keeper.currentState().log == ["join:leaver-\(key)", "join:leaver-\(key)"], "no OnLeave, late or otherwise")
        #expect(await keeper.playerCount() == 1)
    }

    /// The core's join contract (plan §15, divergence (e), flipped at 4d-5): after the insert the
    /// join runs to completion, and a caller's cancel doesn't reach OnJoin's resolvers. A
    /// resolver that only ends when cancelled therefore runs to its deadline, which rolls the
    /// entry back, as any resolver timeout does.
    /// Drive path only, until F2 deletes it: on the join flow (#954 5c) CanJoin's and OnJoin's
    /// resolvers run as one merged run before the commit, so no entry exists while OnJoin's
    /// resolver runs; the flow's side is in KeeperJoinFlowTests and JoinReplacedDuringResolveFlowTests.
    @Test("Cancelling the caller after the insert doesn't cancel its OnJoin resolver: the resolver's deadline ends it, and the entry rolls back",
          .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: OnJoin's resolver runs after the insert only there (#954 5c)"))
    func callerCancellation() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }
        let joining = Task {
            // Short enough to wait out; the gate, not this deadline, orders the cancel first.
            try await withDeadline(.seconds(2), metrics: metrics) { try await join(keeper, "gatesleep-\(key)") }
        }
        // Inserted, and its OnJoin resolver held at the gate (Review r1 on #1074): the cancel
        // lands before the resolver's sleep, which a cancel that reached it would end at once.
        guard await gate.waitUntilEntered() else { return }
        #expect(await keeper.playerCount() == 1, "the join inserted before its resolver")
        joining.cancel()
        #expect(metrics.snapshot.timeouts == 0, "the deadline fired before the cancel: the case proves nothing")
        gate.release()
        _ = try await withinDeadline("the join returns at its resolver's deadline") { () async -> Void in
            _ = await joining.result
        }
        await #expect(throws: ResolverExecutionError.self) { try await joining.value }
        #expect(await keeper.playerCount() == 0, "the timeout rolled the entry back")
        #expect(metrics.snapshot.timeouts == 1, "the deadline ended the resolver, not the cancel")
        try await expectAbandoned(keeper, .onJoin, 0)
        #expect(metrics.snapshot.abandoned == 0)
    }

    /// The same contract with a resolver held at its gate: the cancel neither ends the join nor
    /// abandons the resolver; the join completes once the resolver does.
    /// Drive path only, until F2 deletes it: on the join flow (#954 5c) CanJoin's and OnJoin's
    /// resolvers run as one merged run before the commit, so no entry exists while OnJoin's
    /// resolver runs; the flow's side is in KeeperJoinFlowTests and JoinReplacedDuringResolveFlowTests.
    @Test("Cancelling the caller of a held OnJoin resolver after the insert: the join completes when the resolver does, nothing abandoned or timed out",
          .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: OnJoin's resolver runs after the insert only there (#954 5c)"))
    func callerCancellationWithStuckResolver() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }
        let joining = Task {
            try await withDeadline(generous, metrics: metrics) { try await join(keeper, "stuck-\(key)") }
        }
        guard await gate.waitUntilEntered() else { return }
        joining.cancel()
        gate.release()
        // Well before the 30 s deadline.
        _ = try await withinDeadline("the cancelled join returns", deadline: .seconds(10)) { () async -> Void in
            _ = await joining.result
        }
        try await joining.value
        #expect(await keeper.playerCount() == 1, "the join completed after the insert")
        #expect(metrics.snapshot == .init(timeouts: 0, abandoned: 0, onLeaveDropped: 0))
    }

    @Test("A caller cancelled before its resolvers start: the call throws CancellationError, it doesn't hang")
    func callerCancelledBeforeTheRace() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        let started = DeliveryGates.gate(DeliveryGates.freshKey())
        let joining = Task {
            // Cancelled before the join (and its race) begins.
            await started.enterAndWait()
            try await withDeadline(generous, metrics: metrics) { try await join(keeper, "p-9") }
        }
        guard await started.waitUntilEntered() else { return }
        joining.cancel()
        started.release()
        // A hang would be a continuation nobody resumes: stop here rather than await it.
        guard try await withinDeadline("the join returns", { () async -> Void in
            _ = await joining.result
        }) != nil else { return }
        await #expect(throws: (any Error).self) { try await joining.value }
        #expect(await keeper.playerCount() == 0)
    }

    /// P-B1 (Review r4 on #1037): an OnLeave resolver that fails after the drain started must not
    /// arm the empty-room timer, as its success branch doesn't (`guard !side.isDraining`). The
    /// drain is held right after `isDraining` is set; the resolver fails inside that window.
    @Test("An OnLeave resolver that fails after the drain started arms no destroy timer")
    func leaveFailureAfterDrainArmsNoTimer() async throws {
        let keeper = LandKeeper<DeadlineTestState>(definition: makeLongTimerDeadlineDefinition(), initialState: DeadlineTestState(), autoStartLoops: false)
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        let drainHold = TestGate()
        defer { gate.release(); drainHold.open() }
        await keeper.installHolds(holdsDrainStart: true) { point in
            guard point == .drainStart else { return }
            await drainHold.arrive()
        }
        let player = PlayerID("leavefail-\(key)"), client = ClientID("c-leavefail-\(key)")
        try await withDeadline(generous, metrics: metrics) {
            try await keeper.join(playerID: player, clientID: client, sessionID: SessionID("s-leavefail-\(key)"))
        }
        #expect(await keeper.destroyTimerForTesting() == nil, "no timer while the player is in")
        let leaving = Task {
            try await withDeadline(generous, metrics: metrics) {
                try await keeper.leave(playerID: player, clientID: client, sessionID: SessionID("s-leavefail-\(key)"))
            }
        }
        guard await gate.waitUntilEntered("the OnLeave resolver") else { return }
        let stopping = Task { await keeper.forceShutdown() }
        // Bounded at 10 s, inside the suite's one-minute limit: a missing hold fails by name.
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await drainHold.waitForArrivals(1) }) else {
            Issue.record("the drain never started while the OnLeave resolver was held"); return
        }
        #expect(keeper.isDraining)
        // The resolver throws now, inside the drain's window.
        gate.release()
        if case .timedOut = await raceDeadline(.seconds(10), { _ = await leaving.result }) {
            Issue.record("the leave never returned"); return
        }
        #expect(metrics.snapshot.onLeaveDropped == 1, "the failure branch ran")
        #expect(await keeper.destroyTimerForTesting() == nil, "a failed OnLeave after the drain armed a timer")
        drainHold.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await stopping.value }) {
            Issue.record("the shutdown never ended")
        }
    }

    /// P-B1's complement (Review r1 on #1063): with no drain, a failed OnLeave still arms the
    /// empty-room timer. A guard turned into an unconditional return fails here.
    @Test("An OnLeave resolver that fails with no drain arms the destroy timer")
    func leaveFailureWithoutDrainArmsTheTimer() async throws {
        let keeper = LandKeeper<DeadlineTestState>(definition: makeLongTimerDeadlineDefinition(), initialState: DeadlineTestState(), autoStartLoops: false)
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        gate.release()
        let player = PlayerID("leavefail-\(key)"), client = ClientID("c-leavefail-\(key)"), session = SessionID("s-leavefail-\(key)")
        try await withDeadline(generous, metrics: metrics) {
            try await keeper.join(playerID: player, clientID: client, sessionID: session)
        }
        _ = try? await withDeadline(generous, metrics: metrics) {
            try await keeper.leave(playerID: player, clientID: client, sessionID: session)
        }
        #expect(metrics.snapshot.onLeaveDropped == 1, "the failure branch ran")
        #expect(await keeper.destroyTimerForTesting() != nil, "a failed OnLeave with no drain armed no timer")
        await keeper.forceShutdown()
    }

    /// Review r1 on #1063: a tickless leave's L3 arm, after its input turn's record, finds a drain
    /// that started while the record was held: no timer is armed. The record's handoff is held
    /// at `.turnRecord`; a land failure starts the drain meanwhile (`isDraining` at once).
    @Test("A tickless leave whose record was held across the drain's start arms no destroy timer")
    func leaveRecordHeldAcrossTheDrainArmsNoTimer() async throws {
        let keeper = LandKeeper<DeadlineTestState>(definition: makeLongTimerDeadlineDefinition(), initialState: DeadlineTestState(),
                                      enableLiveStateHashRecording: true, autoStartLoops: false,
                                      landID: "leave-l3-core-\(UUID().uuidString)")
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        DeliveryGates.gate(key).release()
        let player = PlayerID("leavel3-\(key)"), client = ClientID("c-leavel3-\(key)"), session = SessionID("s-leavel3-\(key)")
        try await withDeadline(generous, metrics: metrics) {
            try await keeper.join(playerID: player, clientID: client, sessionID: session)
        }
        let record = TestGate()
        defer { record.open() }
        await keeper.installHolds { point in
            guard point == .turnRecord else { return }
            await record.arrive()
        }
        let leaving = Task { _ = try? await keeper.leave(playerID: player, clientID: client, sessionID: session) }
        guard await record.waitForArrivals(1) else { Issue.record("the leave's record never reached its handoff"); return }
        // A land failure starts the drain in its own step (`isDraining` from there); a stop would
        // wait for its input turn, behind the held record.
        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "leave-l3", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.isDraining)
        record.open()
        if case .timedOut = await raceDeadline(.seconds(10), { await leaving.value }) {
            Issue.record("the leave never returned"); return
        }
        #expect(await keeper.destroyTimerForTesting() == nil, "the leave's L3 armed a timer after the drain started")
        await keeper.waitUntilDrained()
    }


    /// Join A is held in its OnJoin resolver, after its insert, while join B replaces its entry;
    /// then A's resolver fails. The hold forces the order: a caller's cancel doesn't reach A's
    /// resolver on the core (plan section 15, divergence (e)), and a short deadline would race B.
    /// Drive path only, until F2 deletes it: on the join flow (#954 5c) CanJoin's and OnJoin's
    /// resolvers run as one merged run before the commit, so no entry exists while OnJoin's
    /// resolver runs; the flow's side is in KeeperJoinFlowTests and JoinReplacedDuringResolveFlowTests.
    @Test("A join that fails after a newer join of the player replaced its entry leaves the newer player alone",
          .enabled(if: KeeperJoinPath.current == .drive, "drive path only until F2: OnJoin's resolver runs after the insert only there (#954 5c)"))
    func failureAfterReplacement() async throws {
        let keeper = makeKeeper()
        let metrics = ResolverDeadlineMetrics()
        let player = PlayerID("p-7")
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }
        let joinA = Task {
            try await withDeadline(generous, metrics: metrics) {
                try await keeper.join(playerID: player, clientID: ClientID("gatefail-\(key)"), sessionID: SessionID("s-7a"))
            }
        }
        guard await gate.waitUntilEntered("join A is in its resolver") else { return }
        // Join B kicks A's entry and inserts its own.
        try await withDeadline(generous, metrics: metrics) {
            try await keeper.join(playerID: player, clientID: ClientID("c-7b"), sessionID: SessionID("s-7b"))
        }
        gate.release()
        _ = try await withinDeadline("join A fails once released") { () async -> Void in
            _ = await joinA.result
        }
        await #expect(throws: ResolverExecutionError.self) { try await joinA.value }
        #expect(await keeper.playerCount() == 1, "B's entry is not A's to remove")
        #expect(await keeper.currentState().log.last == "join:p-7")
        #expect(metrics.snapshot.timeouts == 0, "A failed on its own, not at a deadline")
    }

    @Test("An OnInitialize resolver stuck past the init deadline: the waiting join gets landShuttingDown, later calls fail, the land is torn down without its destroy handlers")
    func stuckInitialization() async throws {
        let transport = DestroyRecorder()
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }

        let keeper = try await ResolverDeadline.$initOverrideForTesting.withValue(short) {
            try await withDeadline(generous, metrics: metrics) { () async throws -> LandKeeper<DeadlineTestState> in
                let keeper = makeInitKeeper(gateKey: key, transport: transport)
                // The join waits for the initialization.
                do {
                    try await join(keeper, "p-1")
                    Issue.record("Expected landShuttingDown")
                } catch let error as JoinError {
                    if case .landShuttingDown = error {} else { Issue.record("Unexpected join error: \(error)") }
                }
                #expect(metrics.snapshot == .init(timeouts: 0, initTimeouts: 1, abandoned: 1, onLeaveDropped: 0, abandonedOnInitialize: 1))

                // Later calls fail at once, with the initialization's error.
                await #expect(throws: JoinError.self) { try await join(keeper, "p-2") }
                await #expect(throws: LandInitializationError.self) {
                    try await keeper.leave(playerID: PlayerID("p-1"), clientID: ClientID("c-p-1"), sessionID: SessionID("s-p-1"))
                }
                return keeper
            }
        }
        #expect(await keeper.playerCount() == 0)
        _ = try await withinDeadline("the land is torn down") { () async -> Void in
            await transport.waitUntilDestroyed()
        }
        #expect(await keeper.currentState().log == [], "neither OnInitialize nor OnFinalize ran")

        gate.release()
        try await expectAbandoned(keeper, .onInitialize, 0)
        #expect(metrics.snapshot.abandoned == 0)
        #expect(await keeper.currentState().log == [], "its late result changes nothing")
    }

    @Test("An OnInitialize resolver that finishes within the init deadline: the waiting join goes through")
    func initializationWithinDeadline() async throws {
        let transport = DestroyRecorder()
        let metrics = ResolverDeadlineMetrics()
        let key = DeliveryGates.freshKey()
        let gate = DeliveryGates.gate(key)
        defer { gate.release() }

        let keeper = await ResolverDeadline.$initOverrideForTesting.withValue(generous) {
            await withDeadline(generous, metrics: metrics) { makeInitKeeper(gateKey: key, transport: transport) }
        }
        let joining = Task {
            try await withDeadline(generous, metrics: metrics) { try await join(keeper, "p-1") }
        }
        // The join waits while the initialization is held, then goes through once released.
        guard await gate.waitUntilEntered("the initialization is held") else { return }
        gate.release()
        try await joining.value
        #expect(await keeper.currentState().log == ["init", "join:p-1"])
        #expect(metrics.snapshot == .init(timeouts: 0, abandoned: 0, onLeaveDropped: 0))
        #expect(!transport.destroyed)
    }

    @Test("RESOLVER_TIMEOUT_MS: default 5 s, 0 disables, invalid values give the default; .zero disables the test override")
    func environment() async {
        #expect(ResolverDeadline.parse(environment: [:]) == .milliseconds(5000))
        #expect(ResolverDeadline.parse(environment: ["RESOLVER_TIMEOUT_MS": "250"]) == .milliseconds(250))
        #expect(ResolverDeadline.parse(environment: ["RESOLVER_TIMEOUT_MS": "0"]) == nil)
        #expect(ResolverDeadline.parse(environment: ["RESOLVER_TIMEOUT_MS": "-3"]) == .milliseconds(5000))
        #expect(ResolverDeadline.parse(environment: ["RESOLVER_TIMEOUT_MS": "soon"]) == .milliseconds(5000))
        #expect(ResolverDeadline.parseInit(environment: [:]) == .milliseconds(30_000))
        #expect(ResolverDeadline.parseInit(environment: ["RESOLVER_INIT_TIMEOUT_MS": "1200"]) == .milliseconds(1200))
        #expect(ResolverDeadline.parseInit(environment: ["RESOLVER_INIT_TIMEOUT_MS": "0"]) == nil)
        #expect(ResolverDeadline.parseInit(environment: ["RESOLVER_INIT_TIMEOUT_MS": "-1"]) == .milliseconds(30_000))
        #expect(ResolverDeadline.parse(environment: ["RESOLVER_INIT_TIMEOUT_MS": "1200"]) == .milliseconds(5000), "the keys are separate")
        ResolverDeadline.$initOverrideForTesting.withValue(.zero) {
            #expect(ResolverDeadline.currentInit == nil)
        }
        ResolverDeadline.$overrideForTesting.withValue(.zero) {
            #expect(ResolverDeadline.current == nil)
        }
        ResolverDeadline.$overrideForTesting.withValue(.milliseconds(7)) {
            #expect(ResolverDeadline.current == .milliseconds(7))
        }
    }
}
