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
/// The keepers whose OnInitialize posts a land failure as mail instead (`notePendingFailure`,
/// no await): the step's final check takes it and settles the step (Review on #1413).
private let segmentPostingKeepers = SegmentReentryKeepers()

/// OnInitialize's body, after its log write: on a "reinit" land, a synchronous re-entry that the
/// sentinel refuses. With no transport, nothing in the body's output path applies the refusal,
/// so the turn's late backstop does, after the body.
private func reenterIfAsked(_ ctx: LandContext) {
    if let keeper = segmentPostingKeepers[ctx.landID] {
        keeper.notePendingFailure(LandFailure(kind: .syncPlan, detail: "posted in OnInitialize", position: LandFailurePosition(stage: .syncPhase)))
        return
    }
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
                OnInitialize().prepare { _, ctx in SegmentInitResolver(landID: ctx.landID) } apply: { state, output, ctx in
                    state.log.append("init:\(output?.value ?? -1)")
                    reenterIfAsked(ctx)
                }
                DestroyWhenEmpty(after: .seconds(3600)) { state, _ in
                    state.log.append("destroyWhenEmpty")
                    state.value = 7
                }
                OnFinalize().prepare { state, ctx in SegmentFinalizeResolver(landID: ctx.landID, seen: state.value) } apply: { state, output, _ in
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
                OnInitialize().prepare { _, ctx in SegmentInitResolver(landID: ctx.landID) } apply: { state, output, ctx in
                    state.log.append("init:\(output?.value ?? -1)")
                    reenterIfAsked(ctx)
                }
                DestroyWhenEmpty(after: .seconds(3600)) { state, _ in
                    state.log.append("destroyWhenEmpty")
                    state.value = 7
                }
                OnFinalize().prepare { state, ctx in SegmentFinalizeResolver(landID: ctx.landID, seen: state.value) } apply: { state, output, _ in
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
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    let gate: WatermarkGate?
    private let lock = NSLock()
    private var destroyed = 0
    private var failures = 0

    init(gate: WatermarkGate? = nil) { self.gate = gate }

    var destroyedCount: Int { lock.withLock { destroyed } }
    /// How many times the land told this transport it failed.
    var failureNotices: Int { lock.withLock { failures } }
    func landDidFail(_ failure: LandFailure) async { lock.withLock { failures += 1 } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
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
    private var latest: KeeperLifecycleFlagsForTesting?
    func set(_ value: KeeperLifecycleFlagsForTesting) { lock.withLock { latest = value } }
    var value: KeeperLifecycleFlagsForTesting? { lock.withLock { latest } }
}

private let segP1 = PlayerID("p1")
private let segC1 = ClientID("c1")
private let segS1 = SessionID("s1")

/// A recording, auto-starting keeper whose initialization is held at its record. Its
/// initialization starts at creation, so OnInitialize's resolver is held first, and the record
/// hold is installed before it is released. `nil` holds when a hold was never reached.
private func keeperHeldAtInitializeRecord(tick: Bool, holdingStarter: Bool = false, transport: (any LandKeeperTransport)? = nil) async -> (LandKeeper<SegmentState>, SegmentHolds?) {
    let (landID, resolverGate) = segmentLandID("init")
    // The resolver is released on every exit; a caller releases the returned holds itself.
    defer { resolverGate.release() }
    let keeper = makeSegmentKeeper(tick: tick, landID: landID, recording: true, autoStartLoops: true, transport: transport)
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
        // On a tick land the join completes at the next tick (#954 5c), stepped here.
        _ = try await joinSteppingTicksOnTickLand(keeper) { try await join.value }
        #expect(await keeper.currentState().log.first == "init:1")
        #expect(await keeper.lifecycleFlagsForTesting().didInitialize)
        await keeper.forceShutdown()
    }

    /// Review r2 on #1074: a stop that arrives during a started initialization is counted as an
    /// initialization waiter. The core's `.shutdown` parks in `stopsAwaitingInitialization`, where
    /// it was not counted, so a count that waited for it hung until the initialization ended.
    @Test("T1s: held in OnInitialize's resolvers, a stop that is the only waiter is counted as an initialization waiter")
    func stopDuringInitializationIsCounted() async throws {
        let (landID, gate) = segmentLandID("init")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: false, landID: landID)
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

    /// The core's version of T2 (K2-3, replacing `heldAtInitializeRecord`, in part): the
    /// initialization's record is held at `.turnRecord`, which the core's `.initializeRecord`
    /// effect takes once it has a submission. What T2 reads there: OnInitialize applied,
    /// `didInitialize` false, no loop configured; and after the record, the loop a tick land
    /// configures. The part not carried: T2's hold sits inside the actor's
    /// `performInitialization`, a segment the core doesn't have.
    @Test("T2 on the core: held at the initialization's record, OnInitialize is applied, didInitialize is false and no loop is configured yet", arguments: [false, true])
    func heldAtInitializeRecordOnTheCore(tick: Bool) async throws {
        let (keeper, holds) = await keeperHeldAtInitializeRecord(tick: tick)
        guard let holds else { return }
        defer { holds.release() }
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")

        #expect(await keeper.currentState().log == ["init:1"])
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.didInitialize == false)
        #expect(held.initializationApplied, "OnInitialize applied before the record")
        #expect(held.tickLoopConfigured == false, "the loops start after the record")

        holds.gate.release()
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.awaitInitialization() }) else {
            Issue.record("the initialization never ended after its record was released"); return
        }
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.didInitialize)
        #expect(done.tickLoopConfigured == tick, "a tick land's loop is configured after the record")
        await keeper.forceShutdown()
    }

    /// The core's version of T2b (K2-3, replacing `failedAtInitializeRecordStartsNoLoop`): a land
    /// failure while the initialization's record is held at `.turnRecord`. The failure's drain
    /// finishes while the record is still held and runs the destroy handlers (OnInitialize had
    /// applied); after the release no loop is configured.
    @Test("T2b on the core: a land that fails while its initialization is held at the record configures no loop, and its drain, finished while the record is still held, runs the destroy handlers", arguments: CoreDiffInitPath.both)
    func failedAtInitializeRecordStartsNoLoopOnTheCore(path: KeeperInitializationPath) async throws {
        // Both initialization paths (Review on #1413, S1): read at the keeper's init.
        let (keeper, holds) = await KeeperInitializationPath.$forNewKeepers.withValue(path) { await keeperHeldAtInitializeRecord(tick: true) }
        guard let holds else { return }
        defer { holds.release() }
        #expect(keeper.liveTurns != nil, "control: the keeper runs on the core")
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.initializationApplied && !held.didInitialize, "held at the record: \(held)")

        await keeper.failLandForTesting(LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase)))
        #expect(keeper.isDraining)
        #expect(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the failure's teardown never started")
        // `waitUntilDrained` is bounded on an event its end appends, as T2b does.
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
        let log = await keeper.currentState().log
        #expect(log.contains { $0.hasPrefix("init:") }, "log \(log)")
        #expect(log.contains { $0.hasPrefix("finalize:") }, "the drain skipped the destroy handlers of a land held at its record: \(log)")

        holds.gate.release()
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.awaitInitialization() }) else {
            Issue.record("awaitInitialization never returned after the record was released"); return
        }
        #expect(await keeper.lifecycleFlagsForTesting().tickLoopConfigured == false, "the drain began during the record: no loop")
    }

    /// #1425 MF2: T2b with a real failure instead of `failLandForTesting`. The transport notes and
    /// submits it while the initialization is held at its record (OnInitialize applied); the
    /// submit waits as a pending item for a tick that can't start yet. A stop then parks behind
    /// the initialization, and the record is released. The stop's shutdown batch must not drop
    /// the failure: the land ends as failed, and the transport hears it once.
    @Test("MF2 (#1425): a failure submitted while the initialization is held at its record, then a parked stop: the land ends as failed, with one failure notice")
    func submittedFailureAtTheRecordOutlivesAParkedStop() async throws {
        let transport = SegmentTransport()
        let (keeper, holds) = await keeperHeldAtInitializeRecord(tick: true, transport: transport)
        guard let holds else { return }
        defer { holds.release() }
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.initializationApplied && !held.didInitialize, "held at the record: \(held)")

        let failure = LandFailure(kind: .syncPlan, detail: "submitted at the record", position: LandFailurePosition(stage: .syncPhase))
        keeper.notePendingFailure(failure)
        await keeper.submitLandFailure(failure)
        let mailbox = try #require(keeper.liveTurns?.mailbox)
        let stepped = await raceDeadline(testHangBound) { while !mailbox.isEmpty { await Task.yield() } } // wall-clock: the mailbox has no drain event to wait on; a condition poll, bounded
        guard case .finished = stepped else { Issue.record("the mail never stepped"); return }

        let waiters = await keeper.initializationWaitsForTesting()
        let stopping = Task { await keeper.forceShutdown() }
        #expect(await keeper.waitForInitializationWaitersForTesting(waiters + 1), "the stop never parked behind the initialization")
        holds.gate.release()
        guard case .finished = await raceDeadline(.seconds(10), { await stopping.value }) else {
            Issue.record("the stop never returned after the record was released"); return
        }
        #expect(keeper.destructionCause == .failed, "cause \(String(describing: keeper.destructionCause))")
        #expect(keeper.failure?.detail == failure.detail, "\(String(describing: keeper.failure))")
        #expect(transport.failureNotices == 1, "failure notices: \(transport.failureNotices)")
        // A later `.landFailure` input on the failed land keeps the first cause (#1425 (c)).
        let later = LandFailure(kind: .eventEncode, detail: "submitted after the failure", position: LandFailurePosition(stage: .eventFlush))
        await keeper.submitLandFailure(later)
        let drained = await raceDeadline(testHangBound) { while !mailbox.isEmpty { await Task.yield() } } // wall-clock: the mailbox has no drain event to wait on; a condition poll, bounded
        guard case .finished = drained else { Issue.record("the later mail never stepped"); return }
        _ = await keeper.currentState() // a step after the later mail: its input, if any, applied
        #expect(keeper.failure?.detail == failure.detail, "the later failure replaced the first cause: \(String(describing: keeper.failure))")
        #expect(transport.failureNotices == 1, "the later failure was announced: \(transport.failureNotices)")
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

    @Test("T10: a land failure submitted while OnInitialize's resolver is held fails the land during the resolvers and doesn't trap; the land ends", arguments: [false, true])
    func landFailureDuringInitializeResolvers(tick: Bool) async throws {
        let (landID, gate) = segmentLandID("init")
        defer { gate.release() }
        let keeper = makeSegmentKeeper(tick: tick, landID: landID)
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }

        // `submitLandFailure` doesn't wait for the initialization: it takes a number now.
        let failure = LandFailure(kind: .syncPlan, detail: "test", position: LandFailurePosition(stage: .syncPhase))
        await keeper.submitLandFailure(failure)
        // Both land kinds apply it during the resolvers: a tickless land in its own turn, a tick
        // land at once, since no tick starts before its initialization ends (#999, #1335 F5-0;
        // before, a tick land kept it pending for a tick that never came). The land is draining
        // before the release, so the check takes its drain branch.
        #expect(await keeper.waitForFailureForTesting(), "the failure ended the land")
        #expect(keeper.isDraining)
        gate.release()
        await keeper.awaitInitialization()
        #expect(await keeper.waitForFailureForTesting(), "the failure ended the land")
        #expect(await withinHangBound { await keeper.waitUntilDrainStartedForTesting() }, "the failure's teardown never started")
        await keeper.waitUntilDrained()
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.didInitialize)
        #expect(done.destructionFinished)
        #expect(done.tickLoopConfigured == false)
    }

    @Test("T12: a land failure whose drain destroys the land during OnInitialize's resolvers: whether the resolver then succeeds or throws, the initialization doesn't apply, no destroy handler runs, and every caller gets the land's failure (#946)", arguments: ["init", "initfail"], CoreDiffInitPath.both)
    func drainFinishedDuringInitializeResolvers(phase: String, path: KeeperInitializationPath) async throws {
        // A tickless land applies the failure at once, during the resolvers; a tick land would
        // only apply it in a tick, and no tick runs before the initialization ends. "initfail"'s
        // resolver throws after the release, under `.failLand`: the exit a timeout takes too.
        let (landID, gate) = segmentLandID(phase)
        defer { gate.release() }
        // Both initialization paths (Review on #1413, S2): read at the keeper's init.
        let keeper = KeeperInitializationPath.$forNewKeepers.withValue(path) {
            makeSegmentKeeper(tick: false, landID: landID, autoStartLoops: true)
        }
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

    @Test("T11: OnInitialize's late re-entry fails the land in its own turn, before the loop guard: no loop is configured", arguments: CoreDiffInitPath.both)
    func lateReentryInOnInitializeStartsNoLoop(path: KeeperInitializationPath) async throws {
        let (landID, gate) = segmentLandID("reinit")
        defer { gate.release() }
        // No recorder and no transport, with loops on: the guard follows OnInitialize's turn.
        // Both initialization paths (Review on #1413, S1): read at the keeper's init.
        let keeper = KeeperInitializationPath.$forNewKeepers.withValue(path) {
            makeSegmentKeeper(tick: true, landID: landID, autoStartLoops: true)
        }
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

    @Test("T11 with a recorder: OnInitialize's record survives its late re-entry, the same on both paths: the drive stages it before the backstop fails the land (Review on #1413, Codex MF3)")
    func lateReentryInOnInitializeKeepsItsRecord() async throws {
        func run(_ path: KeeperInitializationPath) async throws -> [ReevaluationTickFrame]? {
            let (landID, gate) = segmentLandID("reinit")
            defer { gate.release() }
            let keeper = KeeperInitializationPath.$forNewKeepers.withValue(path) {
                makeSegmentKeeper(tick: true, landID: landID, recording: true, autoStartLoops: true)
            }
            segmentReentryKeepers[landID] = keeper
            defer { segmentReentryKeepers[landID] = nil }
            guard await gate.waitUntilEntered("OnInitialize's resolver") else { return nil }
            gate.release()
            await keeper.awaitInitialization()
            #expect(keeper.failure?.kind == .keeperReentry, "\(path)")
            await keeper.waitForRecorderSubmissionsForTesting()
            return await (try #require(await keeper.getReevaluationRecorder())).getAllFrames()
        }
        guard let drive = try await run(.drive), let flow = try await run(.flow) else { return }
        #expect(drive.contains { $0.initialize != nil }, "control: the drive keeps it: \(initFramesSummary(drive))")
        #expect(initFramesSummary(flow) == initFramesSummary(drive), "flow \(initFramesSummary(flow)) vs drive \(initFramesSummary(drive))")
    }

    /// The settled-step route (Review on #1413, line comment at the `settled` guard): OnInitialize
    /// posts a land failure as mail in its own step. On the flow path the engine's final check
    /// takes it and settles the step, which keeps the link's writes; the frames and the state are
    /// compared with the drive's.
    @Test("A land failure posted as mail inside OnInitialize's step: the same frames and state on both paths (Review on #1413)")
    func failurePostedInOnInitializeKeepsTheSameRecord() async throws {
        func run(_ path: KeeperInitializationPath) async throws -> (frames: [ReevaluationTickFrame], rest: [String])? {
            let (landID, gate) = segmentLandID("reinit")
            defer { gate.release() }
            let keeper = KeeperInitializationPath.$forNewKeepers.withValue(path) {
                makeSegmentKeeper(tick: true, landID: landID, recording: true, autoStartLoops: true)
            }
            segmentPostingKeepers[landID] = keeper
            defer { segmentPostingKeepers[landID] = nil }
            guard await gate.waitUntilEntered("OnInitialize's resolver") else { return nil }
            gate.release()
            await keeper.awaitInitialization()
            await keeper.waitForRecorderSubmissionsForTesting()
            // The flow's final check took the mail, so its land failed: the step settled, which
            // is the case the row is for (Review on #1413).
            if path == .flow { #expect(keeper.failure != nil, "the flow's step didn't settle on the posted failure") }
            // Read after the land's end: the failure's teardown runs the destroy handlers on both
            // paths, and a read before it races the teardown's progress (the drive's log had
            // `destroyWhenEmpty` or not, by timing; #1430).
            try #require(await withinHangBound { await keeper.waitUntilDrained() }, "the land never drained")
            let frames = await (try #require(await keeper.getReevaluationRecorder())).getAllFrames()
            return (frames, ["log \(await keeper.currentState().log)"])
        }
        guard let drive = try await run(.drive), let flow = try await run(.flow) else { return }
        // The initialization's record, by what it holds: the frames are read after the land's end,
        // so the teardown's later frames are left out of the compare (#1430; #1164's trap: a read
        // closes the open record).
        let driveRecord = drive.frames.filter { $0.initialize != nil }
        let flowRecord = flow.frames.filter { $0.initialize != nil }
        #expect(driveRecord.count == 1, "control: the drive records it once: \(initFramesSummary(drive.frames))")
        let driveSummary = initFramesSummary(driveRecord) + drive.rest
        let flowSummary = initFramesSummary(flowRecord) + flow.rest
        #expect(flowSummary == driveSummary, "flow \(flowSummary) vs drive \(driveSummary)")
    }

    private func initFramesSummary(_ frames: [ReevaluationTickFrame]) -> [String] {
        frames.map { "tick \($0.tickId) init=\($0.initialize.map { "seq \($0.sequence) events \($0.serverEvents.count) hash \($0.stateHash ?? "-")" } ?? "none") lifecycle=\($0.lifecycleEvents.map(\.kind))" }
    }

    // MARK: Drain

    /// T4 on the core (#1090; the actor drove its drain body directly). The empty-room timer's
    /// firing starts the drain while a tick is held at its record: the drain parks at the tick
    /// wait (`drainBegin`'s probe, fired in its step).
    @Test("T4: a drain waiting for a tick in flight has closed intake and keeps the pending inputs until the tick ends")
    func drainHeldOnTickInFlight() async throws {
        let (landID, _) = segmentLandID("tick")
        // Recording, so the tick's record is an effect the hold can catch.
        let keeper = makeSegmentKeeper(tick: true, landID: landID, recording: true)
        await keeper.awaitInitialization()
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: PlayerID("p1"), clientID: ClientID("c1"), sessionID: SessionID("s1")) }
        try await keeper.leave(playerID: PlayerID("p1"), clientID: ClientID("c1"))
        let core = try #require(keeper.liveTurns)
        let ticket = try #require(await core.destroyTicketForTesting(), "the last leave arms the timer")
        let holds = SegmentHolds()
        defer { holds.release() }
        await holds.install(on: keeper)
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

        let fire = Task { await core.destroyTimerFired(ticket) }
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
        guard await valueWithinHangBound(tickTask) != nil, await valueWithinHangBound(fire) != nil else {
            Issue.record("the tick or the timer's drain never ended"); return
        }
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(done.pendingInputs == 0)
        #expect(done.destructionFinished)
        // The join's tick (#954 5c), then the held one; the queued input never applies.
        // Read first, so a failure prints the log.
        let log = await keeper.currentState().log
        #expect(log == ["init:1", "join:p1", "tick", "tick", "destroyWhenEmpty", "finalize:7"], "the queued input is never applied")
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
        // AfterFinalize's sync request after its await: dropped and counted (#893, m12).
        #expect(keeper.destroyHandlerOutputsDropped.count == 1, "the output after AfterFinalize's await")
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
        // AfterFinalize's sync request after its await: dropped and counted (#893, m12).
        #expect(keeper.destroyHandlerOutputsDropped.count == 1, "the output after AfterFinalize's await")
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
        #expect(keeper.destroyHandlerOutputsDropped.count == 0, "held before its output")

        gate.release()
        await drain.value
        // AfterFinalize's sync request after its await: dropped and counted (#893, m12).
        #expect(keeper.destroyHandlerOutputsDropped.count == 1, "the output after AfterFinalize's await")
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
        // AfterFinalize's sync request after its await: dropped and counted (#893, m12).
        #expect(keeper.destroyHandlerOutputsDropped.count == 1, "the output after AfterFinalize's await")
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
        #expect(await keeper.transportForTesting is ReleasedLandTransport, "the destruction wins")
        #expect(late.destroyedCount == 0, "the late transport never hears of the destruction (#698)")
        #expect(transport.destroyedCount == 1)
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

}


// MARK: - The drain flow (#1335 F5a)

/// A transport that commits every in-turn sync phase, sends nothing, and counts its
/// `landDidFail` and `onLandDestroyed` calls.
private final class DrainFlowTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission { InStepJoinAdmission(.notAdmitted) }
    private let lock = NSLock()
    private var failed = 0
    private var destroyed = 0

    var failedCount: Int { lock.withLock { failed } }
    var destroyedCount: Int { lock.withLock { destroyed } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func landDidFail(_ failure: LandFailure) async { lock.withLock { failed += 1 } }
    func onLandDestroyed() async { lock.withLock { destroyed += 1 } }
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

private let drainFlowFailure = LandFailure(kind: .syncPlan, detail: "f5a", position: LandFailurePosition(stage: .syncPhase))

extension InitAndDrainSegmentTests {
    /// T4 on the drain flow: the empty-room timer's drain while a tick is held at its record
    /// owes the teardown's begin to that record (`teardownOwedAfterTick`); the record's step
    /// begins it, and it runs the handlers T4's drive runs.
    @Test("F5a: a drain while a tick is in flight owes the teardown's begin to the tick's record; a drained-wait parked meanwhile is answered after the destroy handlers")
    func drainFlowOwedToTheTickRecord() async throws {
        let (landID, _) = segmentLandID("tick")
        let keeper = makeSegmentKeeper(tick: true, landID: landID, recording: true)
        await keeper.awaitInitialization()
        try await joinSteppingTicksOnTickLand(keeper) { try await keeper.join(playerID: segP1, clientID: segC1, sessionID: segS1) } // keeper-entry: allow the flow's T4 twin joins as T4 does, on the drain path's own keeper
        try await keeper.leave(playerID: segP1, clientID: segC1) // keeper-entry: allow the flow's T4 twin's last leave arms the empty-room timer
        let core = try #require(keeper.liveTurns)
        let ticket = try #require(await core.destroyTicketForTesting(), "the last leave arms the timer")
        let holds = SegmentHolds()
        defer { holds.release() }
        await holds.install(on: keeper)
        let probes = EventLog()
        await keeper.setInTurnProbeForTesting { label in
            if label == "drain-waits-for-tick" { probes.append(label) }
        }

        let tickTask = Task { await keeper.stepTickOnce() } // keeper-entry: allow the tick is held at its record while the drain arrives
        guard await holds.gate.waitUntilEntered("the tick's record") else { return }
        let fire = Task { await core.destroyTimerFired(ticket) }
        guard await probes.waitFor("drain-waits-for-tick") else {
            Issue.record("the drain never waited for the tick"); return
        }
        let held = await keeper.lifecycleFlagsForTesting()
        #expect(held.teardownOwedAfterTick)
        #expect(held.destroyHandlersStarted == false, "the teardown began before the tick's record")
        // A caller of the drain's end parked in the owed window.
        let parked = EventLog()
        await core.onAwaitDrainedParkForTesting { parked.append("parked") }
        let drained = Task { () -> [String] in
            await keeper.waitUntilDrained()
            return await keeper.currentState().log
        }
        guard await parked.waitFor("parked") else { Issue.record("the drained-wait never parked"); return }

        holds.gate.release()
        guard await valueWithinHangBound(tickTask) != nil, await valueWithinHangBound(fire) != nil else {
            Issue.record("the tick or the timer's drain never ended"); return
        }
        guard let seen = await valueWithinHangBound(drained) else { Issue.record("the drained-wait was never answered"); return }
        #expect(seen.suffix(2) == ["destroyWhenEmpty", "finalize:7"], "answered before the destroy handlers: \(seen)")
        let done = await keeper.lifecycleFlagsForTesting()
        #expect(!done.teardownOwedAfterTick)
        #expect(done.destructionFinished)
        #expect(await keeper.currentState().log == ["init:1", "join:p1", "tick", "tick", "destroyWhenEmpty", "finalize:7"])
    }

    /// A tick in flight, then the land fails, then the record is taken: the failure's teardown
    /// is owed to the record, begins there, tells the port once and reaches the destroy handlers
    /// on the failed land (Review on F5-core; LandFailureTests pins the handlers on the drive).
    @Test("F5a: a land that fails while a tick is in flight begins its teardown at the tick's record and reaches the destroy handlers")
    func failureDuringATickReachesTheDestroyHandlers() async throws {
        let (landID, _) = segmentLandID("tickfail")
        let transport = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID, recording: true, transport: transport)
        await keeper.awaitInitialization()
        let holds = SegmentHolds()
        defer { holds.release() }
        await holds.install(on: keeper)
        let probes = EventLog()
        await keeper.setInTurnProbeForTesting { label in
            if label == "drain-waits-for-tick" { probes.append(label) }
        }
        let tickTask = Task { await keeper.stepTickOnce() } // keeper-entry: allow the tick is held at its record while the land fails
        guard await holds.gate.waitUntilEntered("the tick's record") else { return }
        await keeper.failLandForTesting(drainFlowFailure)
        guard await probes.waitFor("drain-waits-for-tick") else {
            Issue.record("the failure's teardown never waited for the tick"); return
        }
        #expect(await keeper.lifecycleFlagsForTesting().teardownOwedAfterTick)
        #expect(transport.failedCount == 0, "the port heard before the teardown began")
        holds.gate.release()
        guard await valueWithinHangBound(tickTask) != nil else { Issue.record("the tick never ended"); return }
        await keeper.waitUntilDrained()
        #expect(await keeper.currentState().log.suffix(2) == ["destroyWhenEmpty", "finalize:7"])
        #expect(transport.failedCount == 1)
        #expect(transport.destroyedCount == 1)
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
    }

    /// A failure start tells the port once (`landDidFail`, the notice link), before the
    /// destroy handlers' resolvers run; the transport's notice comes after them.
    @Test("F5a: a failure start calls landDidFail once, before the destroy handlers")
    func failureStartNotifiesOnceBeforeTheHandlers() async throws {
        let (landID, gate) = segmentLandID("fin")
        defer { gate.release() }
        let transport = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID, transport: transport)
        await keeper.awaitInitialization()
        await keeper.failLandForTesting(drainFlowFailure)
        guard await gate.waitUntilEntered("OnFinalize's resolver") else { return }
        #expect(transport.failedCount == 1, "landDidFail before the destroy handlers")
        #expect(transport.destroyedCount == 0)
        gate.release()
        await keeper.waitUntilDrained()
        #expect(transport.failedCount == 1)
        #expect(transport.destroyedCount == 1)
        #expect(await keeper.currentState().log.last == "finalize:7")
    }

    /// An ordinary drain the land fails during: the teardown already runs, so no `landDidFail`
    /// call is made (as on the drive, `startFailureTeardownIfNeeded` returns on the request),
    /// and the teardown's request result commits on the failed land: OnFinalize runs.
    @Test("F5a: a land that fails during an ordinary drain's OnFinalize resolvers still runs OnFinalize, and the port hears no landDidFail")
    func failureDuringAnOrdinaryDrainCommitsTheTeardown() async throws {
        let (landID, gate) = segmentLandID("fin")
        defer { gate.release() }
        let transport = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID, transport: transport)
        await keeper.awaitInitialization()
        let stop = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("OnFinalize's resolver") else { return }
        await keeper.failLandForTesting(drainFlowFailure)
        gate.release()
        guard await valueWithinHangBound(stop) != nil else { Issue.record("the stop never returned"); return }
        #expect(await keeper.currentState().log.last == "finalize:7", "the teardown's result didn't commit on the failed land")
        #expect(transport.failedCount == 0)
        #expect(transport.destroyedCount == 1)
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
    }

    /// A real failure during an ordinary drain (Codex on #1362): the transport posts one (the
    /// adapter closing its gate) while OnFinalize's resolvers are held. The post goes the way
    /// `failLandForTesting` goes: the step that takes it reaches `failLand`, whose `setFailed`
    /// keeps the stop as the first cause, so the land records no failure and the engine never
    /// enters fail-stop mid-drain. The teardown's results still commit with the box set:
    /// OnFinalize, then AfterFinalize, one transport notice and one end, and no `landDidFail`.
    @Test("F5a: a failure posted during an ordinary drain's OnFinalize resolvers keeps the stop as the cause, and the teardown still runs OnFinalize, AfterFinalize and one end")
    func failurePostedDuringAnOrdinaryDrainCommitsTheTeardown() async throws {
        let (landID, gate) = segmentLandID("fin")
        defer { gate.release() }
        let transport = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID, transport: transport)
        await keeper.awaitInitialization()
        let stop = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("OnFinalize's resolver") else { return }
        keeper.notePendingFailure(drainFlowFailure)
        gate.release()
        guard await valueWithinHangBound(stop) != nil else { Issue.record("the stop never returned"); return }
        #expect(keeper.failure == nil, "a failure posted after the stop replaced its cause: \(String(describing: keeper.failure))")
        #expect(await keeper.currentState().log.last == "finalize:7", "OnFinalize's result didn't commit after the posted failure")
        #expect(keeper.destroyHandlerOutputsDropped.count == 1, "AfterFinalize didn't run")
        #expect(transport.failedCount == 0, "the stop is the first cause, so the port hears no landDidFail")
        #expect(transport.destroyedCount == 1)
        #expect(await keeper.lifecycleFlagsForTesting().destructionFinished)
    }

    /// T10 on the drain flow (F5-0 + F5a): a failure mail taken before OnInitialize applies
    /// fails the land with its own cause at once, on a tick land and a tickless one (#999), and
    /// the failure's teardown is the drain flow: the port hears `landDidFail` once, no destroy
    /// handler runs on a state that was never set up, and the flow reaches its end.
    /// Limits: "no destroy handler" is read only through the state's log (the segment land's
    /// handlers write to it). On the tickless land the failure applies because its queued
    /// `.landFailure` input takes a turn while the resolvers are held; F5-0's at-once branch is
    /// the tick land's (`!behavior.isTickless`).
    @Test("F5a: a failure mail before OnInitialize applies fails the land with its cause, and the drain flow tears it down", arguments: [false, true])
    func failureMailBeforeOnInitializeAppliesOnTheDrainFlow(tick: Bool) async throws {
        let (landID, gate) = segmentLandID("init")
        defer { gate.release() }
        let transport = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: tick, landID: landID, transport: transport)
        guard await gate.waitUntilEntered("OnInitialize's resolver") else { return }
        await keeper.submitLandFailure(drainFlowFailure)
        #expect(await keeper.waitForFailureForTesting(), "the failure didn't end the land during the resolvers")
        // The submit stamps its own position, so the cause is matched by kind and detail.
        #expect(keeper.failure?.kind == drainFlowFailure.kind && keeper.failure?.detail == drainFlowFailure.detail, "the land's cause: \(String(describing: keeper.failure))")
        gate.release()
        await keeper.awaitInitialization()
        guard await withinHangBound({ await keeper.waitUntilDrained() }) else { Issue.record("the drain flow never ended"); return }
        let flags = await keeper.lifecycleFlagsForTesting()
        #expect(flags.destructionFinished)
        #expect(flags.tickLoopConfigured == false)
        let log = await keeper.currentState().log
        #expect(log.isEmpty, "OnInitialize applied, or a destroy handler ran on a state never set up: \(log)")
        #expect(transport.failedCount == 1, "landDidFail once for the failure start")
        #expect(transport.destroyedCount == 1)
    }

    /// #698 with no port at the drain's start (Codex nit on #1362): the begin captures none, and
    /// a transport attached while OnFinalize's resolver is held is the later port, told once.
    @Test("F5a (#698): a transport attached during a drain that began with none hears onLandDestroyed once")
    func transportAttachedDuringAPortlessDrainHears() async throws {
        let (landID, gate) = segmentLandID("fin")
        defer { gate.release() }
        let late = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID)
        await keeper.awaitInitialization()
        let stop = Task { await keeper.forceShutdown() }
        guard await gate.waitUntilEntered("OnFinalize's resolver") else { return }
        await keeper.setTransport(late)
        gate.release()
        guard await valueWithinHangBound(stop) != nil else { Issue.record("the stop never returned"); return }
        #expect(late.destroyedCount == 1, "the transport attached during the drain never heard of the end")
        #expect(late.failedCount == 0)
    }

    /// #698: a `setTransport` while the failed land's teardown runs binds another transport.
    /// The drive tells only the one bound at its notice, so the closed one never runs its
    /// destroy cleanup; the flow tells the port its begin captured and the later one, once each.
    @Test("F5a (#698): a transport bound during the teardown hears onLandDestroyed, and so does the one the teardown began with")
    func transportReboundDuringTheTeardownBothHear() async throws {
        let (landID, gate) = segmentLandID("fin")
        defer { gate.release() }
        let first = DrainFlowTransport()
        let second = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID, transport: first)
        await keeper.awaitInitialization()
        await keeper.failLandForTesting(drainFlowFailure)
        guard await gate.waitUntilEntered("OnFinalize's resolver") else { return }
        await keeper.setTransport(second)
        gate.release()
        await keeper.waitUntilDrained()
        #expect(first.failedCount == 1)
        #expect(first.destroyedCount == 1, "the transport the teardown began with never heard of the end")
        #expect(second.destroyedCount == 1)
    }
    /// #698 for a failure start (Codex on #1362): `failLand` closed the port bound at the
    /// failure, and a `setTransport` in the owner's window before the teardown begins (the
    /// `.landFailedTeardown` hold, `.drainStart`) binds another. The failed port still hears
    /// `landDidFail` and `onLandDestroyed`, as on the drive; the later one hears the end.
    @Test("F5a (#698): a transport bound before a failure's teardown begins doesn't take the failed port's notices")
    func transportReboundBeforeTheFailureTeardownBegins() async throws {
        let (landID, gate) = segmentLandID("rebind")
        defer { gate.release() }
        let first = DrainFlowTransport()
        let second = DrainFlowTransport()
        let keeper = makeSegmentKeeper(tick: true, landID: landID, transport: first)
        await keeper.awaitInitialization()
        let teardown = TestGate()
        defer { teardown.open() }
        await keeper.installHolds { point in
            guard point == .landFailedTeardown else { return }
            await teardown.arrive()
        }
        await keeper.failLandForTesting(drainFlowFailure)
        guard await teardown.waitForArrivals(1) else { Issue.record("the teardown never reached its hold"); return }
        await keeper.setTransport(second)
        teardown.open()
        await keeper.waitUntilDrained()
        #expect(first.failedCount == 1, "the failed port never heard landDidFail")
        #expect(first.destroyedCount == 1, "the failed port never heard of the end")
        #expect(second.failedCount == 0, "the later port heard the failure")
        #expect(second.destroyedCount == 1)
    }
}
