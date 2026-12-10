// Tests/SwiftStateTreeTests/InitializeResolverFailureTests.swift
//
// What a throwing OnInitialize resolver does (#238): with `.failLand`, the default, the land's
// initialization fails as for a timeout (#104); with `.continue`, OnInitialize runs without the
// group's outputs. A timeout fails the initialization either way. A cancellation is exempt only
// while the land is shutting down.

import Foundation
import Testing
@testable import SwiftStateTree

private struct InitFailureTestError: Error {}

/// OnInitialize's resolver. Behaviour by the land ID's mode, "init-failure:<mode>:<n>": "throw"
/// throws, "cancel" throws `CancellationError`, "multiple" throws `multipleResolversFailed`,
/// "throw-late" throws once the group has collected `InitOkResolver`'s output (`InitOrder`),
/// "stuck" sleeps until
/// cancelled; any other mode returns 7.
@PlainData
struct InitFailureResolver: Resolver {
    typealias Dependencies = NoServices
    let landID: String

    typealias Output = DeadlineResolverOutput
    func resolve(_ deps: NoServices) async throws -> DeadlineResolverOutput {
        let parts = landID.split(separator: ":")
        switch parts.count > 1 ? String(parts[1]) : "" {
        case "throw":
            throw InitFailureTestError()
        case "throw-late":
            InitOrder.shared.markThrowStarted()
            await InitOrder.shared.waitForOk()
            InitOrder.shared.record("throw")
            throw InitFailureTestError()
        case "cancel":
            throw CancellationError()
        case "multiple":
            throw ResolverExecutionError.multipleResolversFailed([
                (name: "A", error: InitFailureTestError()),
                (name: "B", error: InitFailureTestError()),
            ])
        case "stuck":
            while true { try await safeTaskSleep(for: .seconds(60)) } // wall-clock: not-a-poll: waits for the task to be cancelled, not for a condition
        default:
            return DeadlineResolverOutput(value: 7)
        }
    }
}

/// Orders `continueDropsTheWholeGroup`'s two resolvers without timing: "throw-late" waits until
/// the group has collected `InitOkResolver`'s output (`ResolverExecutor.outputCollectedForTesting`),
/// and the order is recorded. `InitOkResolver` in turn waits until "throw-late" has started, so
/// the failing sibling is always running when the output is collected, with no yield loop to
/// give it a head start. Only that test uses "throw-late" or runs `InitOkResolver`, so one
/// shared instance is enough.
final class InitOrder: @unchecked Sendable {
    static let shared = InitOrder()

    private let lock = NSLock()
    private var okDone = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var throwStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var events: [String] = []

    func record(_ event: String) { lock.withLock { events.append(event) } }
    var recorded: [String] { lock.withLock { events } }

    /// Records "ok" and lets "throw-late" through.
    func okCollected() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            events.append("ok")
            okDone = true
            defer { waiters = [] }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }

    /// Records that "throw-late" is running and lets `InitOkResolver` through.
    func markThrowStarted() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            throwStarted = true
            defer { startWaiters = [] }
            return startWaiters
        }
        resumed.forEach { $0.resume() }
    }

    func waitForThrowStarted() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if throwStarted { return true }
                startWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func waitForOk() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if okDone { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}

/// A resolver that succeeds with 5 (`ctx.initOk`). It waits until the failing sibling has started
/// (`InitOrder`), so without `InitOrder`'s other half the sibling would throw before this output
/// is collected.
@PlainData
struct InitOkResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = DeadlineResolverOutput
    func resolve(_ deps: NoServices) async throws -> DeadlineResolverOutput {
        await InitOrder.shared.waitForThrowStarted()
        return DeadlineResolverOutput(value: 5)
    }
}

/// OnInitialize logs "init:<output>" or "init:no-output"; OnJoin "join:<p>"; OnFinalize
/// "finalize"; OnDestroyWhenEmpty "destroyWhenEmpty".
private func makeDefinition(_ policy: InitializeResolverFailure?) -> LandDefinition<DeadlineTestState> {
    let body: @Sendable (inout DeadlineTestState, DeadlineResolverOutput?, LandContext) -> Void = { state, output, _ in
        state.log.append(output.map { "init:\($0.value)" } ?? "init:no-output")
    }
    let onJoin = OnJoin { (state: inout DeadlineTestState, ctx: LandContext) in
        state.log.append("join:\(ctx.playerID.rawValue)")
    }
    let onFinalize: LifetimeDirective<DeadlineTestState> = OnFinalize { state, _ in
        state.log.append("finalize")
    }
    let destroyWhenEmpty: LifetimeDirective<DeadlineTestState> = DestroyWhenEmpty(after: .seconds(3600)) { state, _ in
        state.log.append("destroyWhenEmpty")
    }
    guard let policy else {
        return Land("init-failure", using: DeadlineTestState.self) {
            Rules { onJoin }
            Lifetime {
                OnInitialize().prepare({ _, ctx in InitFailureResolver(landID: ctx.landID) }, apply: body)
                onFinalize
                destroyWhenEmpty
            }
        }
    }
    return Land("init-failure", using: DeadlineTestState.self) {
        Rules { onJoin }
        Lifetime {
            OnInitialize(onResolverFailure: policy).prepare({ _, ctx in InitFailureResolver(landID: ctx.landID) }, apply: body)
            onFinalize
            destroyWhenEmpty
        }
    }
}

private final class DestroyFlag: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var flag = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var destroyed: Bool { lock.withLock { flag } }

    /// Returns once the land's destruction ended: a continuation, not a yield spin.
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
            defer { waiters = [] }
            return waiters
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

/// A keeper for mode `mode`; its initialization runs on the first call, in that call's scope.
private func makeKeeper(mode: String, test: Int, policy: InitializeResolverFailure?, transport: DestroyFlag) -> LandKeeper<DeadlineTestState> {
    LandKeeper<DeadlineTestState>(
        definition: makeDefinition(policy),
        initialState: DeadlineTestState(),
        autoStartLoops: false,
        landID: "init-failure:\(mode):\(test)",
        transport: transport
    )
}

/// Runs `body` with its own resolver metrics and an init deadline of `initDeadline`: the
/// initialization runs in the scope of the first call that waits for it.
private func scoped(
    _ metrics: ResolverDeadlineMetrics,
    initDeadline: Duration = .seconds(30),
    _ body: () async throws -> Void
) async rethrows {
    try await ResolverDeadline.$initOverrideForTesting.withValue(initDeadline) {
        try await ResolverDeadline.$metricsForTesting.withValue(metrics) {
            try await body()
        }
    }
}

private func join(_ keeper: LandKeeper<DeadlineTestState>, _ player: String) async throws {
    try await keeper.join(playerID: PlayerID(player), clientID: ClientID("c-\(player)"), sessionID: SessionID("s-\(player)"))
}

/// The join is denied as retryable (the initialization failed).
private func expectJoinDenied(_ keeper: LandKeeper<DeadlineTestState>, _ player: String, sourceLocation: SourceLocation = #_sourceLocation) async {
    do {
        try await join(keeper, player)
        Issue.record("Expected landShuttingDown", sourceLocation: sourceLocation)
    } catch let error as JoinError {
        if case .landShuttingDown = error {} else { Issue.record("Unexpected join error: \(error)", sourceLocation: sourceLocation) }
    } catch {
        Issue.record("Unexpected error: \(error)", sourceLocation: sourceLocation)
    }
}

/// The initialization failed: joins are denied, a leave throws `LandInitializationError`, the
/// land is torn down, and neither OnInitialize nor a destroy handler ran.
private func expectInitializationFailed(
    _ keeper: LandKeeper<DeadlineTestState>,
    _ transport: DestroyFlag,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> LandInitializationError? {
    await expectJoinDenied(keeper, "p-1", sourceLocation: sourceLocation)
    var failure: LandInitializationError?
    do {
        try await keeper.leave(playerID: PlayerID("p-1"), clientID: ClientID("c-p-1"), sessionID: SessionID("s-p-1"))
        Issue.record("Expected LandInitializationError", sourceLocation: sourceLocation)
    } catch let error as LandInitializationError {
        failure = error
    }
    _ = try await withinDeadline("the land is torn down", sourceLocation: sourceLocation) { () async -> Void in
        await transport.waitUntilDestroyed()
    }
    #expect(await keeper.currentState().log == [], "neither OnInitialize nor a destroy handler ran", sourceLocation: sourceLocation)
    return failure
}

@Suite("OnInitialize resolver failure policy (#238)", .timeLimit(.minutes(1)))
struct InitializeResolverFailureTests {
    @Test("A throwing resolver fails the initialization by default, as a timeout does; counted as a failure, not a timeout")
    func throwFailsInitializationByDefault() async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        try await scoped(metrics) {
            let keeper = makeKeeper(mode: "throw", test: 1, policy: nil, transport: transport)
            let failure = try await expectInitializationFailed(keeper, transport)
            guard case .resolverFailed(let name, let underlying)? = failure?.underlying as? ResolverExecutionError else {
                Issue.record("Expected resolverFailed, got \(String(describing: failure?.underlying))")
                return
            }
            #expect(name == "InitFailureResolver")
            #expect(underlying is InitFailureTestError)
        }
        #expect(metrics.snapshot.initFailures == 1)
        #expect(metrics.snapshot.initTimeouts == 0)
    }

    @Test("With .continue, OnInitialize runs without the output and the land serves")
    func continueRunsWithoutTheOutput() async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        try await scoped(metrics) {
            let keeper = makeKeeper(mode: "throw", test: 2, policy: .continue, transport: transport)
            try await join(keeper, "p-1")
            #expect(await keeper.currentState().log == ["init:no-output", "join:p-1"])
        }
        #expect(metrics.snapshot.initFailures == 0)
        #expect(!transport.destroyed)
    }

    @Test("With .continue, OnInitialize gets none of the group's outputs: not the failing resolver's, nor the one that finished first")
    func continueDropsTheWholeGroup() async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        let definition = Land("init-failure", using: DeadlineTestState.self) {
            Lifetime {
                OnInitialize(onResolverFailure: .continue).prepare { _, ctx in (InitOkResolver(), InitFailureResolver(landID: ctx.landID)) } apply: { state, resolved, ctx in
                    let ok: DeadlineResolverOutput? = resolved.0
                    let failed: DeadlineResolverOutput? = resolved.1
                    state.log.append("ok:\(ok.map { "\($0.value)" } ?? "none") failed:\(failed.map { "\($0.value)" } ?? "none")")
                }
            }
        }
        let onCollected: @Sendable (String) -> Void = { name in
            if name == "initOk" { InitOrder.shared.okCollected() }
        }
        try await ResolverExecutor.$outputCollectedForTesting.withValue(onCollected) { try await scoped(metrics) {
            let keeper = LandKeeper<DeadlineTestState>(
                definition: definition,
                initialState: DeadlineTestState(),
                autoStartLoops: false,
                landID: "init-failure:throw-late:9",
                transport: transport
            )
            try await join(keeper, "p-1")
            // The group had collected the successful resolver's output before the other one
            // threw, so the output OnInitialize doesn't see is one that existed.
            #expect(InitOrder.shared.recorded == ["ok", "throw"])
            #expect(await keeper.currentState().log == ["ok:none failed:none"])
        } }
        #expect(metrics.snapshot.initFailures == 0)
    }

    @Test("A resolver that succeeds: OnInitialize gets its output, under either policy", arguments: [InitializeResolverFailure.failLand, .continue])
    func successGetsTheOutput(policy: InitializeResolverFailure) async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        try await scoped(metrics) {
            let keeper = makeKeeper(mode: "ok", test: policy == .failLand ? 3 : 4, policy: policy, transport: transport)
            try await join(keeper, "p-1")
            #expect(await keeper.currentState().log == ["init:7", "join:p-1"])
        }
        #expect(metrics.snapshot.initFailures == 0)
    }

    @Test("A timeout fails the initialization under .continue too; counted as a timeout, not a failure")
    func timeoutFailsUnderContinue() async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        try await scoped(metrics, initDeadline: .milliseconds(20)) {
            let keeper = makeKeeper(mode: "stuck", test: 5, policy: .continue, transport: transport)
            let failure = try await expectInitializationFailed(keeper, transport)
            guard case .timedOut? = failure?.underlying as? ResolverExecutionError else {
                Issue.record("Expected timedOut, got \(String(describing: failure?.underlying))")
                return
            }
        }
        #expect(metrics.snapshot.initTimeouts == 1)
        #expect(metrics.snapshot.initFailures == 0)
    }

    @Test("A resolver's own CancellationError, while the land isn't shutting down, follows .failLand: the initialization fails")
    func cancellationNotShuttingDownFails() async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        try await scoped(metrics) {
            let keeper = makeKeeper(mode: "cancel", test: 6, policy: .failLand, transport: transport)
            _ = try await expectInitializationFailed(keeper, transport)
        }
        #expect(metrics.snapshot.initFailures == 1)
    }

    @Test("multipleResolversFailed follows the policy", arguments: [InitializeResolverFailure.failLand, .continue])
    func multipleFailuresFollowThePolicy(policy: InitializeResolverFailure) async throws {
        let metrics = ResolverDeadlineMetrics(), transport = DestroyFlag()
        try await scoped(metrics) {
            let keeper = makeKeeper(mode: "multiple", test: policy == .failLand ? 7 : 8, policy: policy, transport: transport)
            switch policy {
            case .failLand:
                _ = try await expectInitializationFailed(keeper, transport)
            case .continue:
                try await join(keeper, "p-1")
                #expect(await keeper.currentState().log == ["init:no-output", "join:p-1"])
            }
        }
        #expect(metrics.snapshot.initFailures == (policy == .failLand ? 1 : 0))
    }

    @Test("The decision: .failLand fails unless a cancellation arrives while the land is shutting down; .continue never fails")
    func decision() {
        let cancelled = ResolverExecutionError.resolverFailed(name: "R", underlyingError: CancellationError())
        let failed = ResolverExecutionError.resolverFailed(name: "R", underlyingError: InitFailureTestError())
        let allCancelled = ResolverExecutionError.multipleResolversFailed([(name: "A", error: CancellationError()), (name: "B", error: CancellationError())])
        let mixed = ResolverExecutionError.multipleResolversFailed([(name: "A", error: CancellationError()), (name: "B", error: InitFailureTestError())])

        #expect(KeeperModel.initializeResolverFailureFailsLand(failed, policy: .failLand, shuttingDown: false))
        #expect(KeeperModel.initializeResolverFailureFailsLand(failed, policy: .failLand, shuttingDown: true))
        #expect(KeeperModel.initializeResolverFailureFailsLand(cancelled, policy: .failLand, shuttingDown: false))
        #expect(!KeeperModel.initializeResolverFailureFailsLand(cancelled, policy: .failLand, shuttingDown: true))
        #expect(!KeeperModel.initializeResolverFailureFailsLand(CancellationError(), policy: .failLand, shuttingDown: true))
        #expect(!KeeperModel.initializeResolverFailureFailsLand(allCancelled, policy: .failLand, shuttingDown: true))
        #expect(KeeperModel.initializeResolverFailureFailsLand(mixed, policy: .failLand, shuttingDown: true))
        for error in [failed, cancelled, allCancelled, mixed] as [any Error] {
            for shuttingDown in [false, true] {
                #expect(!KeeperModel.initializeResolverFailureFailsLand(error, policy: .continue, shuttingDown: shuttingDown))
            }
        }
    }

    @Test("The DSL: .failLand by default, and the choice reaches the definition, for each resolver count")
    func dsl() {
        #expect(makeDefinition(nil).lifetimeHandlers.onInitializeResolverFailure == .failLand)
        #expect(makeDefinition(.continue).lifetimeHandlers.onInitializeResolverFailure == .continue)
        let two = Land("init-failure-two", using: DeadlineTestState.self) {
            Lifetime {
                OnInitialize().prepare { _, ctx in (InitOkResolver(), InitFailureResolver(landID: ctx.landID)) } apply: { _, _, _ in }
            }
        }
        let three = Land("init-failure-three", using: DeadlineTestState.self) {
            Lifetime {
                OnInitialize(onResolverFailure: .continue).prepare { _, ctx in (InitOkResolver(), InitFailureResolver(landID: ctx.landID), DeadlineInitResolver(landID: ctx.landID)) } apply: { _, _, _ in }
            }
        }
        #expect(two.lifetimeHandlers.onInitializeResolverFailure == .failLand)
        #expect(three.lifetimeHandlers.onInitializeResolverFailure == .continue)
        let none = Land("init-failure-none", using: DeadlineTestState.self) {
            Lifetime { OnInitialize { _, _ in } }
        }
        #expect(none.lifetimeHandlers.onInitializeResolverFailure == .failLand)
    }
}
