// Tests/SwiftStateTreeTests/InitAndDrainSegmentTests.swift
//
// #700 K2-1b: the initialization and the destroy drain, held at each of their awaits. While the
// keeper is parked, a re-entrant call checks the state the segment before the await left; after
// the release, the end state is today's. They pin the current behavior, so they pass before and
// after the flows become segments; the mutants in the plan prove they bite.

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct SegmentState: StateNodeProtocol {
    /// What ran, in order: "init:<output>", "join:<player>", "input", "tick",
    /// "destroyWhenEmpty", "finalize:<the value its resolver read>".
    @Sync(.broadcast)
    var log: [String] = []

    /// Written by OnDestroyWhenEmpty, read by OnFinalize's resolver builder.
    @Sync(.broadcast)
    var value: Int = 0

    public init() {}
}

@PlainData
struct SegmentOutput: ResolverOutput {
    let value: Int
}

@Payload
struct SegmentInput: ServerInputPayload {
    let n: Int
}

struct SegmentResolverFailure: Error {}

/// One gate per test, keyed by the number in the land ID ("seg-<phase>:<key>"). Only the step
/// named by `<phase>` waits on it: "init", "initfail" and "reinit" (OnInitialize's resolver;
/// "initfail" throws after the release, and with "reinit" OnInitialize re-enters its keeper), "dwe" and "dwefail" (OnDestroyWhenEmpty's resolver; "dwefail" throws after the release), "fin" (OnFinalize's
/// resolver), "after" (AfterFinalize). Any other phase passes every step.
private let segmentGates = KeyedGates<Int, WatermarkGate>(firstKey: 12_000) { WatermarkGate() }

/// The keepers whose OnInitialize re-enters them ("reinit"), by land ID.
private final class SegmentReentryKeepers: @unchecked Sendable {
    private let lock = NSLock()
    private var keepers: [String: LandKeeper<SegmentState>] = [:]

    subscript(_ landID: String) -> LandKeeper<SegmentState>? {
        get { lock.withLock { keepers[landID] } }
        set { lock.withLock { keepers[landID] = newValue } }
    }
}

private let segmentReentryKeepers = SegmentReentryKeepers()

/// OnInitialize's body, after its log write: on a "reinit" land, a synchronous re-entry that the
/// sentinel refuses. With no transport, nothing in the body's output path applies the refusal,
/// so the turn's late backstop does, after the body.
private func reenterIfAsked(_ ctx: LandContext) {
    guard let keeper = segmentReentryKeepers[ctx.landID] else { return }
    keeper.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the synchronous callback the sentinel refuses
}

private func segmentGate(_ landID: String, phase: String) -> WatermarkGate? {
    let parts = landID.split(separator: ":")
    guard parts.count == 2, parts[0] == "seg-\(phase)", let key = Int(parts[1]) else { return nil }
    return segmentGates.registeredGate(key)
}

/// A fresh land ID for `phase`, with its gate registered.
private func segmentLandID(_ phase: String) -> (landID: String, gate: WatermarkGate) {
    let key = segmentGates.freshKey()
    return ("seg-\(phase):\(key)", segmentGates.gate(key))
}

@PlainData
struct SegmentInitResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = SegmentOutput
    let landID: String

    func resolve(_ deps: NoServices) async throws -> SegmentOutput {
        if let gate = segmentGate(landID, phase: "init") ?? segmentGate(landID, phase: "reinit") { await gate.enterAndWait() }
        if let gate = segmentGate(landID, phase: "initfail") {
            await gate.enterAndWait()
            throw SegmentResolverFailure()
        }
        return SegmentOutput(value: 1)
    }
}

@PlainData
struct SegmentFinalizeResolver: Resolver {
    typealias Dependencies = NoServices
    typealias Output = SegmentOutput
    let landID: String
    /// `state.value` when the resolver was built.
    let seen: Int

    func resolve(_ deps: NoServices) async throws -> SegmentOutput {
        if let gate = segmentGate(landID, phase: "fin") { await gate.enterAndWait() }
        return SegmentOutput(value: seen)
    }
}

/// OnDestroyWhenEmpty's resolver: the DSL has no resolver form for it, so the definition sets
/// its executors directly, as ReevaluationDrainTests does.
private final class SegmentDestroyExecutor: AnyResolverExecutor, @unchecked Sendable {
    let resolverName: String = "SegmentDestroyExecutor"

    func execute(ctx: ResolverContext) async throws -> (String, any ResolverOutput) {
        if let gate = segmentGate(ctx.landID, phase: "dwe") { await gate.enterAndWait() }
        if let gate = segmentGate(ctx.landID, phase: "dwefail") {
            await gate.enterAndWait()
            throw SegmentResolverFailure()
        }
        return ("segmentDestroy", SegmentOutput(value: 0))
    }
}

private func makeSegmentDefinition(tick: Bool) -> LandDefinition<SegmentState> {
    var definition: LandDefinition<SegmentState>
    if tick {
        definition = Land("seg", using: SegmentState.self) {
            Rules {
                OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
                HandleServerInput(SegmentInput.self) { (state: inout SegmentState, _: SegmentInput, _: LandContext) in
                    state.log.append("input")
                }
            }
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in state.log.append("tick") }
                OnInitialize(resolvers: { _, ctx in SegmentInitResolver(landID: ctx.landID) }) { state, output, ctx in
                    state.log.append("init:\(output?.value ?? -1)")
                    reenterIfAsked(ctx)
                }
                DestroyWhenEmpty(after: .seconds(3600)) { state, _ in
                    state.log.append("destroyWhenEmpty")
                    state.value = 7
                }
                OnFinalize(resolvers: { state, ctx in SegmentFinalizeResolver(landID: ctx.landID, seen: state.value) }) { state, output, _ in
                    state.log.append("finalize:\(output?.value ?? -1)")
                }
                AfterFinalize { _, ctx in
                    if let gate = segmentGate(ctx.landID, phase: "after") { await gate.enterAndWait() }
                    // An output after the await: dropped and counted, as every destroy
                    // handler's (#893); the core cases read the counter (Review r1 on #969, m12).
                    ctx.requestSyncNow()
                }
            }
        }
    } else {
        definition = Land("seg", using: SegmentState.self) {
            Rules {
                OnJoin { state, ctx in state.log.append("join:\(ctx.playerID.rawValue)") }
                HandleServerInput(SegmentInput.self) { (state: inout SegmentState, _: SegmentInput, _: LandContext) in
                    state.log.append("input")
                }
            }
            Lifetime {
                OnInitialize(resolvers: { _, ctx in SegmentInitResolver(landID: ctx.landID) }) { state, output, ctx in
                    state.log.append("init:\(output?.value ?? -1)")
                    reenterIfAsked(ctx)
                }
                DestroyWhenEmpty(after: .seconds(3600)) { state, _ in
                    state.log.append("destroyWhenEmpty")
                    state.value = 7
                }
                OnFinalize(resolvers: { state, ctx in SegmentFinalizeResolver(landID: ctx.landID, seen: state.value) }) { state, output, _ in
                    state.log.append("finalize:\(output?.value ?? -1)")
                }
                AfterFinalize { _, ctx in
                    if let gate = segmentGate(ctx.landID, phase: "after") { await gate.enterAndWait() }
                    // An output after the await: dropped and counted, as every destroy
                    // handler's (#893); the core cases read the counter (Review r1 on #969, m12).
                    ctx.requestSyncNow()
                }
            }
        }
    }
    definition.lifetimeHandlers.onDestroyWhenEmptyResolverExecutors = [SegmentDestroyExecutor()]
    return definition
}

/// `task.value`, bounded on an event its end appends (a task's value can't be bounded with a
/// task group); nil when it doesn't end.
private func valueWithinHangBound<T: Sendable>(_ task: Task<T, Never>) async -> T? {
    let ended = EventLog()
    Task {
        _ = await task.value
        ended.append("ended")
    }
    guard await ended.waitFor("ended") else { return nil }
    return await task.value
}

private func makeSegmentKeeper(
    tick: Bool,
    landID: String,
    recording: Bool = false,
    autoStartLoops: Bool = false,
    transport: (any LandKeeperTransport)? = nil
) -> LandKeeper<SegmentState> {
    LandKeeper<SegmentState>(
        definition: makeSegmentDefinition(tick: tick),
        initialState: SegmentState(),
        enableLiveStateHashRecording: recording,
        autoStartLoops: autoStartLoops,
        enableLoopPhaseOffset: false,
        landID: landID,
        transport: transport
    )
}

/// A transport that commits every in-turn sync phase and sends nothing. With a gate, its
/// `onLandDestroyed` waits on it. Counts its `onLandDestroyed` calls.
private final class SegmentTransport: LandKeeperTransport, @unchecked Sendable {
    let gate: WatermarkGate?
    private let lock = NSLock()
    private var destroyed = 0

    init(gate: WatermarkGate? = nil) { self.gate = gate }

    var destroyedCount: Int { lock.withLock { destroyed } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
    func onLandDestroyed() async {
        lock.withLock { destroyed += 1 }
        await gate?.enterAndWait()
    }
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

/// Holds the first `.turnRecord` arrival on `gate`. With `holdsStarter`, also holds the
/// initialization's starter after its task ended, on `starter`. `release()` ends both holds.
private final class SegmentHolds: @unchecked Sendable {
    let gate = WatermarkGate()
    let starter = WatermarkGate()
    var holdsStarter = false
    private let lock = NSLock()
    private var records = 0

    func install(on keeper: LandKeeper<SegmentState>) async {
        await keeper.installHolds { [self] point in
            switch point {
            case .turnRecord:
                let first = lock.withLock { records += 1; return records == 1 }
                if first { await gate.enterAndWait() }
            case .initializationStarterResumed:
                if holdsStarter { await starter.enterAndWait() }
            default:
                break
            }
        }
    }

    func release() {
        gate.release()
        starter.release()
    }
}

/// The flags a test read last, set from any task.
private final class SegmentLatestFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: LandKeeper<SegmentState>.LifecycleFlagsForTesting?
    func set(_ value: LandKeeper<SegmentState>.LifecycleFlagsForTesting) { lock.withLock { latest = value } }
    var value: LandKeeper<SegmentState>.LifecycleFlagsForTesting? { lock.withLock { latest } }
}

private let segP1 = PlayerID("p1")
private let segC1 = ClientID("c1")
private let segS1 = SessionID("s1")

/// A recording, auto-starting keeper whose initialization is held at its record. Its
/// initialization starts at creation, so OnInitialize's resolver is held first, and the record
/// hold is installed before it is released. `nil` holds when a hold was never reached.
private func keeperHeldAtInitializeRecord(tick: Bool, holdingStarter: Bool = false) async -> (LandKeeper<SegmentState>, SegmentHolds?) {
    let (landID, resolverGate) = segmentLandID("init")
    // The resolver is released on every exit; a caller releases the returned holds itself.
    defer { resolverGate.release() }
    let keeper = makeSegmentKeeper(tick: tick, landID: landID, recording: true, autoStartLoops: true)
    guard await resolverGate.waitUntilEntered("OnInitialize's resolver") else { return (keeper, nil) }
    let holds = SegmentHolds()
    holds.holdsStarter = holdingStarter
    await holds.install(on: keeper)
    resolverGate.release()
    guard await holds.gate.waitUntilEntered("the initialization's record") else {
        holds.release()
        return (keeper, nil)
    }
    return (keeper, holds)
}

@Suite("Initialization and drain held at each await (#700 K2-1b)", .timeLimit(.minutes(1)), .resolverDeadlinesOff)
struct InitAndDrainSegmentTests {
    // MARK: Initialization

    @Test("T1: held in OnInitialize's resolvers, the state is the initial one, didInitialize is false and a join waits", arguments: [false, true])
    func heldInInitializeResolvers(tick: Bool) async throws {
        let (landID, gate) = segmentLandID("init")
        defer { gate.release() }
        // The keeper starts its initialization at creation; the test never adds a waiter of
        // its own before the one it counts.
        let keeper = makeSegmentKeeper(tick: tick, landID: landID)
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }

        #expect(await keeper.currentState().log.isEmpty, "OnInitialize hasn't applied")
        #expect(await keeper.lifecycleFlagsForTesting().didInitialize == false)
        let join = Task { try await keeper.join(playerID: segP1, clientID: segC1, sessionID: segS1) }
        #expect(await keeper.waitForInitializationWaitersForTesting(1), "the join waits for the initialization")

        gate.release()
        try await join.value
        #expect(await keeper.currentState().log.first == "init:1")
        #expect(await keeper.lifecycleFlagsForTesting().didInitialize)
        await keeper.forceShutdown()
    }

    /// Review r2 on #1074: a stop that arrives during a started initialization is counted as an
    /// initialization waiter on both paths. The actor's `forceShutdown` counts when it enters
    /// `ensureInitialized`; the core's `.shutdown` parks in `stopsAwaitingInitialization`, where
    /// it was not counted, so a count that waited for it hung until the initialization ended.
    @Test("T1s: held in OnInitialize's resolvers, a stop that is the only waiter is counted as an initialization waiter", arguments: [LandKeeperPath.actor, .core])
    func stopDuringInitializationIsCounted(path: LandKeeperPath) async throws {
        let (landID, gate) = segmentLandID("init")
        defer { gate.release() }
        let keeper = LandKeeperTesting.$path.withValue(path) { makeSegmentKeeper(tick: false, landID: landID) }
        #expect((keeper.liveTurns != nil) == (path == .core))
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }
        let stop = Task { await keeper.forceShutdown() }
        guard case .finished(.success(true)) = await raceDeadline(.seconds(10), { await keeper.waitForInitializationWaitersForTesting(1) }) else {
            Issue.record("the stop waiting for the initialization was never counted"); gate.release(); return
        }
        gate.release()
        guard case .finished = await raceDeadline(.seconds(10), { await stop.value }) else {
            Issue.record("the stop never returned after the initialization"); return
        }
    }

    // `.actorPath`: holds at the initialization's record handoff, which the core doesn't take through `installHolds`
    @Test("T2: held at the initialization's record, OnInitialize is applied, didInitialize is false and no loop is configured yet", .actorPath, arguments: [false, true])
    func heldAtInitializeRecord(tick: Bool) async throws {
        let (keeper, holds) = await keeperHeldAtInitializeRecord(tick: tick)
        guard let holds else { return }
        defer { holds.release() }

        #expect(await keeper.currentState().log == ["init:1"])
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.didInitialize == false)
        #expect(held.initializationApplied, "OnInitialize applied before the record")
        #expect(held.tickLoopConfigured == false, "the loops start after the record")

        holds.gate.release()
        await keeper.awaitInitialization()
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.didInitialize)
        #expect(done.tickLoopConfigured == tick, "a tick land's loop is configured after the record")
        await keeper.forceShutdown()
    }

    // `.actorPath`: holds at the initialization's record handoff, which the core doesn't take through `installHolds`
    @Test("T2b: a land that fails while its initialization is held at the record configures no loop, and its drain, finished while the record is still held, runs the destroy handlers: OnInitialize had applied (Review on #966)", .actorPath)
    func failedAtInitializeRecordStartsNoLoop() async throws {
        let (keeper, holds) = await keeperHeldAtInitializeRecord(tick: true)
        guard let holds else { return }
        defer { holds.release() }
        // Held at the record: `applied` is true and `didInitialize` false (so in `.finishing` and
        // `.startingLoops`), and the drain's `stateIsSetUp` reads `applied`.
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.initializationApplied && !held.didInitialize, "held at the record: \(held)")

        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.isDraining)
        // The failure's staged teardown starts the drain; the test starts none of its own. The
        // drain doesn't wait for the initialization (#946): it finishes while the record is
        // still held. `waitUntilDrained` awaits the drain's task, which ignores cancellation:
        // bound it on an event its end appends, as T12 does.
        #expect(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the failure's teardown never started")
        let drained = EventLog()
        Task {
            await keeper.waitUntilDrained()
            drained.append("drained")
        }
        guard await drained.waitFor("drained") else {
            Issue.record("the drain didn't finish while the initialization was held at the record")
            return
        }
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished, "the failure's teardown ended")
        // OnInitialize applied before the record's hold: the state is set up, so the drain ran
        // the destroy handlers on it (#946's `initializationApplied`, read in `.recording`).
        let log = await keeper.currentState().log
        #expect(log.contains { $0.hasPrefix("init:") }, "log \(log)")
        #expect(log.contains { $0.hasPrefix("finalize:") }, "the drain skipped the destroy handlers of a land held at its record: \(log)")

        holds.gate.release()
        await keeper.awaitInitialization()
        #expect(await keeper.lifecycleFlagsForTesting().tickLoopConfigured == false, "the drain began during the record: no loop")
    }

    // `.actorPath`: resumes at the initialization's `.turnRecord` with `installResumedHoldsForTesting`, which traps on the core (the core's record is a step effect, with no resumed segment)
    @Test("T2c: the initialization waits for the recorder to take its record: with a submission held ahead of it in the recorder's queue, the segment that resumes after the record's hold ends with the initialization still at the record, and it ends only after the queue moves (966 mutant (a), Review r3 should 1)", .actorPath)
    func initializationWaitsForTheRecorder() async throws {
        let (landID, resolverGate) = segmentLandID("init")
        defer { resolverGate.release() }
        let keeper = makeSegmentKeeper(tick: false, landID: landID, recording: true, autoStartLoops: true)
        guard await resolverGate.waitUntilEntered("OnInitialize's resolver") else { return }
        // The recorder's queue applies in submit order (a FIFO): a held submission ahead of the
        // initialization's record keeps the record from being taken.
        let queueHold = WatermarkGate()
        defer { queueHold.release() }
        let log = EventLog()
        await keeper.recorderSubmissionsForTesting.submit(label: "held") {
            await queueHold.enterAndWait()
            log.append("queue moved")
        }
        // The read is forced after the segment that resumes at the record's hold: the resumed
        // hook runs in that segment, and the task it starts on the keeper runs only once the
        // segment ends, at the keeper's next suspension. The keeper suspends there on the
        // record's hand-off; a keeper that doesn't await it runs the initialization to its end
        // first.
        let afterSegment = SegmentLatestFlags()
        await keeper.installResumedHoldsForTesting { point, actor in
            guard point == .turnRecord else { return }
            Task {
                // Captures the isolated parameter, so the task starts on the keeper's executor.
                actor?.assertIsolated("the read's task runs on the keeper")
                afterSegment.set(await keeper.lifecycleFlagsForTesting())
                log.append("read")
            }
        }
        let initialized = Task {
            await keeper.awaitInitialization()
            log.append("initialized")
        }
        resolverGate.release()
        guard await log.waitFor("read") else { Issue.record("the read after the record's hold never ran"); return }
        let held = try #require(afterSegment.value)
        #expect(held.initializationApplied && !held.didInitialize, "after the segment that resumed at the record's hold: \(held)")
        #expect(log.events == ["read"], "the initialization ended before the recorder took its record: \(log.events)")

        queueHold.release()
        guard await valueWithinHangBound(initialized) != nil else {
            Issue.record("the initialization didn't end after the recorder's queue moved")
            return
        }
        #expect(log.events == ["read", "queue moved", "initialized"], "\(log.events)")
        #expect(await keeper.lifecycleFlagsForTesting().didInitialize)
        await keeper.installResumedHoldsForTesting(nil)
        await keeper.forceShutdown()
    }

    @Test("T3: OnInitialize's resolver throws (.failLand) after the hold: the initialization fails and the waiting join gets landShuttingDown", arguments: [false, true])
    func initializeResolverFailsAfterTheHold(tick: Bool) async throws {
        let (landID, gate) = segmentLandID("initfail")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: tick, landID: landID)
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }

        let join = Task { () -> (any Error)? in
            do {
                try await keeper.join(playerID: segP1, clientID: segC1, sessionID: segS1)
                return nil
            } catch {
                return error
            }
        }
        #expect(await keeper.waitForInitializationWaitersForTesting(1))
        #expect(await keeper.lifecycleFlagsForTesting().initializationFailed == false, "nothing failed before the release")

        gate.release()
        let error = await join.value
        if case .landShuttingDown? = error as? JoinError {} else {
            Issue.record("the join got \(String(describing: error)), not landShuttingDown")
        }
        let flags = await keeper.lifecycleFlagsForTesting()
        #expect(flags.initializationFailed)
        #expect(flags.didInitialize)
        #expect(await keeper.currentState().log.isEmpty, "OnInitialize never ran")
        // The failure's staged teardown starts the drain; the test starts none of its own, so a
        // failure that staged no teardown never drains (mutant 5).
        #expect(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the failure's teardown never started")
        await keeper.waitUntilDrained()
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished, "the teardown ended")
    }

    // `.actorPath`: holds at the initialization's record handoff, which the core doesn't take through `installHolds`
    @Test("T9: a waiter the initialization resumes sees it done and the tick loop configured, before the starter resumes (#934); so does a join right after", .actorPath)
    func initializationWaiterSeesTheLoop() async throws {
        let (keeper, holds) = await keeperHeldAtInitializeRecord(tick: true, holdingStarter: true)
        guard let holds else { return }
        defer { holds.release() }

        let waiter = Task { () -> LandKeeper<SegmentState>.LifecycleFlagsForTesting in
            await keeper.awaitInitialization()
            return await keeper.lifecycleFlagsForTesting()
        }
        #expect(await keeper.waitForInitializationWaitersForTesting(1))
        holds.gate.release()

        // The starter is held after the task ended, so the waiter reads the flags first. The
        // initialization's own last segment set `didInitialize`, after the loops (#934: the
        // starter used to set it after its wake, so a waiter that resumed first read false).
        guard await holds.starter.waitUntilEntered("the initialization's starter") else { return }
        let seen = await waiter.value
        #expect(seen.didInitialize, "a waiter sees the initialization done (#934)")
        #expect(seen.tickLoopConfigured, "the waiter wakes after the loops are configured")
        // A join while the starter is still held, its task still set, takes the `didInitialize`
        // fast path: it doesn't wait on the initialization.
        let waits = await keeper.initializationWaitsForTesting()
        try await keeper.join(playerID: segP1, clientID: segC1, sessionID: segS1)
        #expect(await keeper.initializationWaitsForTesting() == waits, "the join waited on the initialization")
        #expect(await keeper.lifecycleFlagsForTesting().tickLoopConfigured)
        holds.starter.release()
        await keeper.forceShutdown()
    }

    @Test("T10: a land failure submitted while OnInitialize's resolver is held takes a number and doesn't trap; the land fails and ends", arguments: [false, true])
    func landFailureDuringInitializeResolvers(tick: Bool) async throws {
        let (landID, gate) = segmentLandID("init")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: tick, landID: landID)
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }

        // `submitLandFailure` doesn't wait for the initialization: it takes a number now.
        let failure = LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase))
        await keeper.submitLandFailure(failure)
        if tick {
            // A tick land applies failures in its next tick: both stay pending through the
            // resolvers, and the check counts the two of them against the gap.
            await keeper.submitLandFailure(failure)
            #expect(await keeper.lifecycleFlagsForTesting().pendingInputs == 2)
        } else {
            // A tickless land applies it in its own turn, during the resolvers: the land is
            // draining before the release, so the check takes its drain branch.
            #expect(await keeper.waitForFailureForTesting(), "the failure ended the land")
            #expect(keeper.isDraining)
        }
        gate.release()
        await keeper.awaitInitialization()
        if tick { await keeper.stepTickOnce() }
        #expect(await keeper.waitForFailureForTesting(), "the failure ended the land")
        #expect(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the failure's teardown never started")
        await keeper.waitUntilDrained()
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.didInitialize)
        #expect(done.destructionFinished)
        #expect(done.tickLoopConfigured == false)
    }

    @Test("T12: a land failure whose drain destroys the land during OnInitialize's resolvers: whether the resolver then succeeds or throws, the initialization doesn't apply, no destroy handler runs, and every caller gets the land's failure (#946)", arguments: ["init", "initfail"])
    func drainFinishedDuringInitializeResolvers(phase: String) async throws {
        // A tickless land applies the failure at once, during the resolvers; a tick land would
        // only apply it in a tick, and no tick runs before the initialization ends. "initfail"'s
        // resolver throws after the release, under `.failLand`: the exit a timeout takes too.
        let (landID, gate) = segmentLandID(phase)
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: false, landID: landID, autoStartLoops: true)
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }
        // A caller that waits for the initialization from before the failure.
        let waitingLeave = Task { () -> (any Error)? in
            do {
                try await keeper.leave(playerID: PlayerID("p0"), clientID: ClientID("c0"), sessionID: SessionID("s0"))
                return nil
            } catch {
                return error
            }
        }
        #expect(await keeper.waitForInitializationWaitersForTesting(1), "the leave never waited for the initialization")

        let failure = LandFailure(kind: .syncPlan, detail: "#946", position: LandFailurePosition(stage: .syncPhase))
        await keeper.submitLandFailure(failure)
        #expect(await keeper.waitForFailureForTesting(), "the failure ended the land")
        // The drain doesn't wait for the initialization: it finishes while the resolver is held.
        // `waitUntilDrained` awaits the drain's task, which ignores cancellation: bound it on an
        // event its end appends.
        #expect(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the drain never started")
        let drained = EventLog()
        Task {
            await keeper.waitUntilDrained()
            drained.append("drained")
        }
        guard await drained.waitFor("drained") else {
            Issue.record("the drain didn't finish while OnInitialize's resolver was held")
            return
        }
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
        // The state was never set up: the drain ran none of the destroy handlers on it.
        let logAfterDrain = await keeper.currentState().log
        #expect(logAfterDrain.isEmpty, "\(phase): the drain ran on a state OnInitialize never set up: \(logAfterDrain)")

        // The resolver returns now, on a destroyed land.
        gate.release()
        await keeper.awaitInitialization()
        let flags = await keeper.lifecycleFlagsForTesting()
        let log = await keeper.currentState().log
        #expect(log.isEmpty, "\(phase): OnInitialize or a destroy handler applied to a destroyed land: \(log)")
        #expect(flags.initializationFailed, "the initialization ended without the land's failure")
        // Every caller gets the land's failure, not the resolver's error: the waiting leave and a
        // later one, as the initialization's waiters; a join, which maps it, is told the land is
        // shutting down.
        guard let waited = await valueWithinHangBound(waitingLeave) else {
            Issue.record("the waiting leave didn't end")
            return
        }
        #expect((waited as? LandInitializationError)?.underlying as? LandFailure == failure, "\(phase): waiting leave: \(String(describing: waited))")
        do {
            try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"))
            Issue.record("a leave of a land whose initialization ended without applying returned")
        } catch {
            #expect((error as? LandInitializationError)?.underlying as? LandFailure == failure, "\(phase): leave: \(error)")
        }
        do {
            try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1"))
            Issue.record("a join after the drain was admitted")
        } catch JoinError.landShuttingDown {
            // expected
        }
    }

    @Test("T11: OnInitialize's late re-entry fails the land in its own turn, before the loop guard: no loop is configured")
    func lateReentryInOnInitializeStartsNoLoop() async throws {
        let (landID, gate) = segmentLandID("reinit")
        defer { gate.release() }
        // No recorder and no transport, with loops on: the guard follows OnInitialize's turn.
        let keeper = makeSegmentKeeper(tick: true, landID: landID, autoStartLoops: true)
        segmentReentryKeepers[landID] = keeper
        defer { segmentReentryKeepers[landID] = nil }
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }

        gate.release()
        await keeper.awaitInitialization()
        #expect(await keeper.lateReentriesAppliedForTesting == 1)
        #expect(keeper.failure?.kind == .keeperReentry)
        // Under one turn, the guard ran before the backstop failed the land, and the driver
        // configured the loop; `tickLoopConfiguredAt` outlives the teardown.
        #expect(await keeper.lifecycleFlagsForTesting().tickLoopConfigured == false)
    }

    // MARK: Drain

    // `.actorPath`: trap: runs an actor turn body directly (`runInputTurnForTesting` / `applyPendingItemForTesting` / `runTestBodyForTesting` / `runEmptyRoomShutdownForTesting`)
    @Test("T4: a drain waiting for a tick in flight has closed intake and keeps the pending inputs until the tick ends", .actorPath)
    func drainHeldOnTickInFlight() async throws {
        let (landID, _) = segmentLandID("tick")
        let keeper = makeSegmentKeeper(tick: true, landID: landID)
        await keeper.awaitInitialization()
        let holds = SegmentHolds()
        defer { holds.release() }
        await holds.install(on: keeper)
        // Fired inside the drain's first segment, on the keeper: the test's next keeper call
        // runs only once the drain is parked at the tick wait.
        let probes = EventLog()
        await keeper.setInTurnProbeForTesting { label in
            if label == "drain-waits-for-tick" { probes.append(label) }
        }

        // The tick runs its handler, then is held at its record: still in flight.
        let tickTask = Task { await keeper.stepTickOnce() }
        guard await holds.gate.waitUntilEntered("the tick's record") else { return }
        guard case .accepted = await keeper.submitServerInput(SegmentInput(n: 1)) else {
            Issue.record("the server input wasn't queued")
            return
        }

        let drain = Task { await keeper.runEmptyRoomShutdownForTesting() }
        guard await probes.waitFor("drain-waits-for-tick") else {
            Issue.record("the drain never waited for the tick")
            return
        }
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(keeper.isDraining)
        #expect(held.pendingInputs == 1, "the pending input is dropped only after the tick")
        #expect(held.destroyHandlersStarted == false)
        #expect(await keeper.submitServerInput(SegmentInput(n: 2)) == .refused(.draining))

        holds.gate.release()
        await tickTask.value
        await drain.value
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.pendingInputs == 0)
        #expect(done.destructionFinished)
        #expect(await keeper.currentState().log == ["init:1", "tick", "destroyWhenEmpty", "finalize:7"], "the queued input is never applied")
    }

    @Test("T5: held in OnDestroyWhenEmpty's resolvers, the handlers have started, nothing is pending, and the state is the one before the handler")
    func heldInDestroyWhenEmptyResolvers() async throws {
        let (landID, gate) = segmentLandID("dwe")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: false, landID: landID)
        await keeper.awaitInitialization()
        let drain = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("OnDestroyWhenEmpty's resolver") else { return }

        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.destroyHandlersStarted)
        #expect(held.pendingInputs == 0)
        #expect(await keeper.currentState().log == ["init:1"])
        #expect(await keeper.currentState().value == 0)

        gate.release()
        await drain.value
        #expect(await keeper.currentState().log == ["init:1", "destroyWhenEmpty", "finalize:7"])
    }

    @Test("T6: held in OnFinalize's resolvers, OnDestroyWhenEmpty's write is applied and OnFinalize's isn't; its resolver read the written value")
    func heldInFinalizeResolvers() async throws {
        let (landID, gate) = segmentLandID("fin")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: false, landID: landID)
        await keeper.awaitInitialization()
        let drain = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("OnFinalize's resolver") else { return }

        #expect(await keeper.currentState().log == ["init:1", "destroyWhenEmpty"])
        #expect(await keeper.currentState().value == 7)

        gate.release()
        await drain.value
        #expect(await keeper.currentState().log == ["init:1", "destroyWhenEmpty", "finalize:7"], "OnFinalize's resolver was built from the state after OnDestroyWhenEmpty")
    }

    @Test("T7: held in AfterFinalize, OnFinalize is applied, the destruction hasn't finished and the transport is still attached")
    func heldInAfterFinalize() async throws {
        let (landID, gate) = segmentLandID("after")
        defer { gate.release() }
        let transport = SegmentTransport()
        let keeper = makeSegmentKeeper(tick: false, landID: landID, transport: transport)
        await keeper.awaitInitialization()
        let drain = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("AfterFinalize") else { return }

        #expect(await keeper.currentState().log == ["init:1", "destroyWhenEmpty", "finalize:7"])
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished == false)
        #expect((await keeper.transportForTesting as AnyObject?) === transport)
        #expect(transport.destroyedCount == 0)

        gate.release()
        await drain.value
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
        #expect(transport.destroyedCount == 1)
        #expect(await keeper.transportForTesting is ReleasedLandTransport)
    }

    @Test("T8: a transport attached during onLandDestroyed is replaced by the released stand-in and never told the land was destroyed")
    func attachDuringOnLandDestroyed() async throws {
        let (landID, gate) = segmentLandID("destroyed")
        defer { gate.release() }
        let transport = SegmentTransport(gate: gate)
        let keeper = makeSegmentKeeper(tick: false, landID: landID, transport: transport)
        await keeper.awaitInitialization()
        let drain = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("onLandDestroyed") else { return }

        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished == false)
        let late = SegmentTransport()
        await keeper.setTransport(late)
        #expect((await keeper.transportForTesting as AnyObject?) === late, "attached: the destruction hasn't finished")

        gate.release()
        await drain.value
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
        #expect(await keeper.transportForTesting is ReleasedLandTransport, "the destruction wins")
        #expect(late.destroyedCount == 0, "the late transport never hears of the destruction (#698)")
        #expect(transport.destroyedCount == 1)
    }

    @Test("T8, replay: a re-evaluation keeper's drain runs no destroy handler, and a transport attached during onLandDestroyed is replaced the same way")
    func replayAttachDuringOnLandDestroyed() async throws {
        let (landID, gate) = segmentLandID("destroyed")
        defer { gate.release() }
        let transport = SegmentTransport(gate: gate)
        let metadata = ReevaluationRecordMetadata(
            landID: landID,
            landType: "seg",
            createdAt: Date(timeIntervalSince1970: 0),
            metadata: [:],
            landDefinitionID: "seg",
            version: ReevaluationRecordVersion.current
        )
        let keeper = LandKeeper<SegmentState>(
            definition: makeSegmentDefinition(tick: false),
            initialState: SegmentState(),
            mode: .reevaluation,
            reevaluationSource: JSONReevaluationSource(metadata: metadata, frames: []),
            autoStartLoops: false,
            landID: landID,
            transport: transport
        )
        await keeper.awaitInitialization()
        let drain = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("onLandDestroyed") else { return }

        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.destroyHandlersStarted)
        #expect(held.destructionFinished == false)
        let late = SegmentTransport()
        await keeper.setTransport(late)
        #expect((await keeper.transportForTesting as AnyObject?) === late)

        gate.release()
        await drain.value
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
        #expect(await keeper.transportForTesting is ReleasedLandTransport)
        #expect(late.destroyedCount == 0)
        #expect(await keeper.currentState().log.isEmpty, "no land code ran (#826)")
    }

    @Test("T8b: a keeper with no transport tells its bound requester, which stays bound until onLandDestroyed returns")
    func boundRequesterClearedAfterOnLandDestroyed() async throws {
        let (landID, gate) = segmentLandID("destroyed")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: false, landID: landID)
        await keeper.awaitInitialization()
        let port = SegmentTransport(gate: gate)
        _ = await keeper.syncTurnNow(via: port, reason: .syncNow)
        #expect(await keeper.lifecycleFlagsForTesting().hasBoundRequester, "the sync request bound the port")

        let drain = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("the bound port's onLandDestroyed") else { return }
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.destructionFinished == false)
        #expect(held.hasBoundRequester)

        gate.release()
        await drain.value
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.destructionFinished)
        #expect(done.hasBoundRequester == false)
        #expect(port.destroyedCount == 1)
    }

    /// T5–T8 on the core (#700 K2-2 commit 1b): the twin shares the land ID, so the same gates hold
    /// its drain's effects. A tick land: the core refuses a tickless land with a transport until
    /// the binding token (K2-2). T8's late attach is the facade's (commit 4); here the hold
    /// pins that the notification is in flight and the destruction not yet finished.
    // `.actorPath`: trap: builds its core twin from an actor keeper (`coreTwinForTesting`)
    @Test("T5–T8 on the core: the drain held at each of its awaits (OnDestroyWhenEmpty's and OnFinalize's resolvers, AfterFinalize, onLandDestroyed) shows the same state as the keeper's, then finishes", .actorPath, arguments: ["dwe", "fin", "after", "destroyed"])
    func drainHeldAtEachAwaitOnTheCore(phase: String) async throws {
        let (landID, gate) = segmentLandID(phase)
        defer { gate.release() }
        let transport = SegmentTransport(gate: phase == "destroyed" ? gate : nil)
        let source = makeSegmentKeeper(tick: true, landID: landID)
        await source.awaitInitialization()
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: transport))
        await harness.start()
        let stop = Task { try await harness.call(.shutdown) }
        guard await gate.waitUntilEntered("the core's drain at \(phase)") else { return }

        let held = await harness.differentialRead().model
        #expect(held.destroyHandlersStarted && held.pendingItems.isEmpty && !held.destructionFinished, "\(phase)")
        switch phase {
        case "dwe":
            guard case .destroyResolving = held.drainPhase else { Issue.record("\(held.drainPhase)"); return }
            #expect(held.state.log == ["init:1"] && held.state.value == 0, "the state before the handler: \(held.state.log)")
        case "fin":
            guard case .destroyResolving = held.drainPhase else { Issue.record("\(held.drainPhase)"); return }
            #expect(held.state.log == ["init:1", "destroyWhenEmpty"] && held.state.value == 7, "\(held.state.log)")
        case "after":
            #expect(held.drainPhase == .afterFinalize)
            #expect(held.state.log == ["init:1", "destroyWhenEmpty", "finalize:7"])
            #expect(transport.destroyedCount == 0, "the port hears of the destruction after AfterFinalize")
        default:
            #expect(held.drainPhase == .notifyingTransport)
            #expect(transport.destroyedCount == 1)
        }

        gate.release()
        guard case .done?? = await valueWithinHangBound(Task { try? await stop.value }) else { Issue.record("the core's stop wasn't answered .done"); return }
        let done = await harness.differentialRead().model
        #expect(done.drainPhase == .finished && done.destructionFinished)
        #expect(done.state.log == ["init:1", "destroyWhenEmpty", "finalize:7"], "OnFinalize's resolver read OnDestroyWhenEmpty's write: \(done.state.log)")
        #expect(transport.destroyedCount == 1)
        // AfterFinalize's output after its await is dropped into the twin's counter (#893).
        #expect(await harness.destroyHandlerOutputsDropped() == 1, "the AfterFinalize's sync request is dropped and counted")
    }

    // `.actorPath`: trap: builds its core twin from an actor keeper (`coreTwinForTesting`)
    @Test("A destroy resolver that throws on the core: its handler is skipped and the drain goes on, OnFinalize then AfterFinalize, and the stop is answered, as on the keeper (Review r1 on #969)", .actorPath)
    func throwingDestroyResolverOnTheCore() async throws {
        // The keeper's run, released before its stop: the order to compare with.
        let (keeperLandID, keeperGate) = segmentLandID("dwefail")
        keeperGate.release()
        let keeper = makeSegmentKeeper(tick: true, landID: keeperLandID)
        await keeper.awaitInitialization()
        await keeper.forceShutdown()
        let keeperLog = await keeper.differentialReadForTesting().model.state.log

        let (landID, gate) = segmentLandID("dwefail")
        defer { gate.release() }
        let transport = SegmentTransport(gate: nil)
        let source = makeSegmentKeeper(tick: true, landID: landID)
        await source.awaitInitialization()
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: transport))
        await harness.start()
        let stop = Task { try await harness.call(.shutdown) }
        guard await gate.waitUntilEntered("the core's OnDestroyWhenEmpty resolver") else { return }
        gate.release()
        guard case .done?? = await valueWithinHangBound(Task { try? await stop.value }) else { Issue.record("the core's stop wasn't answered .done"); return }
        let done = await harness.differentialRead().model
        #expect(done.drainPhase == .finished && done.destructionFinished)
        // OnDestroyWhenEmpty's handler is skipped (no write of 7); OnFinalize runs on the state as it was.
        #expect(done.state.log == ["init:1", "finalize:0"], "\(done.state.log)")
        #expect(done.state.log == keeperLog, "keeper \(keeperLog), core \(done.state.log)")
        #expect(await harness.inputsSeen.filter { $0 == "destroyHandlerResolved" }.count == 2, "both resolver effects came back")
        #expect(await harness.inputsSeen.contains("afterFinalizeReturned"), "AfterFinalize ran after the skipped handler")
        #expect(transport.destroyedCount == 1)
    }
}
