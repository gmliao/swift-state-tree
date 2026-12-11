// Tests/SwiftStateTreeTests/InTurnSyncFoldReportTests.swift
//
// The keeper reports each in-turn sync fold to its transport (`noteInTurnSyncFold`) when the tick
// turn that carries it starts, once per turn (#232): overdue when the tick's deadline had passed
// at the fold, and with the turn's lateness against that deadline. Only when the transport
// records folds (`recordsInTurnSyncFolds`, read when the transport is attached).

import Foundation
import Testing
@testable import SwiftStateTree
import SwiftStateTreeTestSupport

@StateNodeBuilder
struct FoldReportState: StateNodeProtocol {
    @Sync(.broadcast)
    var ticks: Int = 0

    public init() {}
}

/// Ticks and syncs hourly: the loops exist (the fold needs a tick task) but never fire.
/// Set once by a sync handler, read by the step's clock (L4's case).
private final class L4HandlerFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private func foldReportLand() -> LandDefinition<FoldReportState> {
    Land("fold-report-test", using: FoldReportState.self) {
        Lifetime {
            Tick(every: .seconds(3600)) { state, _ in
                state.ticks += 1
            }
            StateSync(every: .seconds(3600)) { _, _ in }
        }
    }
}

@Payload
struct FoldTickEvent: ServerEventPayload {
    let ticks: Int
}

/// `foldReportLand` whose tick handler emits an event: a replay that runs a tick the live
/// keeper skipped shows it as a server-event mismatch.
func foldReportLandEmitting() -> LandDefinition<FoldReportState> {
    Land("fold-report-test", using: FoldReportState.self) {
        ServerEvents { Register(FoldTickEvent.self) }
        Lifetime {
            Tick(every: .seconds(3600)) { state, ctx in
                state.ticks += 1
                ctx.emitEvent(FoldTickEvent(ticks: state.ticks), to: .all)
            }
            StateSync(every: .seconds(3600)) { _, _ in }
        }
    }
}

/// `foldReportLand` with an OnJoin: a join queues its OnJoin input, which the next tick turn
/// applies.
private func foldReportLandWithOnJoin() -> LandDefinition<FoldReportState> {
    Land("fold-report-test", using: FoldReportState.self) {
        Rules {
            OnJoin { _, _ in }
        }
        Lifetime {
            Tick(every: .seconds(3600)) { state, _ in
                state.ticks += 1
            }
            StateSync(every: .seconds(3600)) { _, _ in }
        }
    }
}

/// In-turn transport that records the folds it is told about.
final class FoldRecordingTransport: LandKeeperTransport, @unchecked Sendable {
    func admitJoiningSessionInStep(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, recordsSyncStream: Bool) -> InStepJoinAdmission {
        reenter(at: .joinAdmission)
        return InStepJoinAdmission(.notAdmitted)
    }
    /// The port call of a tick turn that calls back into the keeper, once armed (#700 K1b-5a
    /// step 2).
    enum Reentry {
        case none
        /// `noteInTurnSyncFold`, at the tick turn's start.
        case foldNote
        /// `hasJoinsAwaitingSync`, the tick's join-sync read.
        case joinsRead
        /// `noteInTurnJoinSyncTick`, once the tick counted a join sync.
        case joinSyncTickNote
        /// The nth port call made during a turn body, whichever it is (`armNthCallInBody`).
        case nthCallInBody
        /// `refusesStaleJoin`, a reporting join's stale-join refusal (#700 K1b-5b J2). The old
        /// drive path's join body is its only caller.
        case staleRefusal
        /// `admitJoiningSessionInStep`, the join flow's transport call in the join's commit
        /// (#954 5c), at the join's tick.
        case joinAdmission
    }

    private let lock = NSLock()
    private var notes: [InTurnSyncFold] = []
    private var eventSequences: [Int64?] = []
    private var deferNextSyncs = 0
    private var syncPhases: [InTurnSyncResult] = []
    private var phasesRun = 0
    private var reentry = Reentry.none
    private var joinsWait = false
    private var nthTarget = 0
    private var callsInBody = 0
    private var reenteredNth = false
    private weak var keeper: LandKeeper<FoldReportState>?
    private var reentersAtFirstPhaseQuery = false
    private var phaseQueriesToSkip = 0
    let records: Bool

    /// `reentersAtFirstPhaseQuery`: the first `runsSyncPhaseInTurn(of:)` asked during a turn body
    /// re-enters the keeper that asked, so a body that runs before the test holds the keeper
    /// (initialization, which the keeper starts from its `init`) can be refused (#901). The
    /// keeper's `init` asks once, off its actor, before it starts the initialization
    /// (`refuseTransportWithoutInTurnPhase`, LandKeeper.swift:636 at #896's head 1ea3b13b): that
    /// query is skipped, and every later one comes from the keeper's actor.
    init(records: Bool, reentersAtFirstPhaseQuery: Bool = false) {
        self.records = records
        self.reentersAtFirstPhaseQuery = reentersAtFirstPhaseQuery
        self.phaseQueriesToSkip = reentersAtFirstPhaseQuery ? 1 : 0
    }

    var folds: [InTurnSyncFold] { lock.withLock { notes } }
    /// The output sequence of every event a sync phase was given, in order.
    var receivedEventSequences: [Int64?] { lock.withLock { eventSequences } }
    /// How many sync phases the keeper ran, requested or not.
    var phaseCount: Int { lock.withLock { phasesRun } }

    /// From now on `reentry`'s call re-enters once, and joins wait when `joinsWait` (until the
    /// next committed phase).
    func arm(_ reentry: Reentry, keeper: LandKeeper<FoldReportState>, joinsWait: Bool) {
        lock.withLock {
            self.reentry = reentry
            self.keeper = keeper
            self.joinsWait = joinsWait
        }
    }

    /// From now on the `n`th port call made during a turn body re-enters, and joins wait when
    /// `joinsWait`.
    func armNthCallInBody(_ n: Int, keeper: LandKeeper<FoldReportState>, joinsWait: Bool) {
        lock.withLock {
            reentry = .nthCallInBody
            self.keeper = keeper
            self.joinsWait = joinsWait
            nthTarget = n
            callsInBody = 0
        }
    }
    /// Whether the armed nth call was made, and re-entered.
    var reenteredAtNth: Bool { lock.withLock { reenteredNth } }

    /// Counts a port call made during a turn body, and re-enters at the armed one.
    /// The port method of the call that re-entered, for the loop's pin.
    var reenteredCall: String? { lock.withLock { reenteredName } }
    private var reenteredName: String?

    private func noteCall(_ name: String = #function) {
        guard let keeper = lock.withLock({ reentry == .nthCallInBody ? self.keeper : nil }) else { return }
        guard keeper.assumeIsolated({ $0.bodyDepthForTesting > 0 }) else { return } // lint-allow: turns-isolated: the fake counts only the calls a body makes
        let due = lock.withLock {
            callsInBody += 1
            if callsInBody == nthTarget { reenteredNth = true; reenteredName = name }
            return callsInBody == nthTarget
        }
        if due { keeper.assumeIsolated { $0.submitSyncStream([]) } } // lint-allow: turns-isolated: the synchronous callback the sentinel refuses
    }

    /// The synchronous callback the sentinel refuses, if `call` is the armed one (one-shot).
    private func reenter(at call: Reentry) {
        let keeper: LandKeeper<FoldReportState>? = lock.withLock {
            guard reentry == call else { return nil }
            reentry = .none
            return self.keeper
        }
        keeper?.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the synchronous callback the sentinel refuses
    }

    var hasJoinsAwaitingSync: Bool {
        noteCall()
        reenter(at: .joinsRead)
        return lock.withLock { joinsWait }
    }
    func noteInTurnJoinSyncTick() {
        noteCall()
        reenter(at: .joinSyncTickNote)
    }
    func noteJoinInputsConsumed(_ results: [JoinInputResult]) { noteCall() }
    func refusesStaleJoin(playerID: PlayerID, sessionID: SessionID) -> Bool {
        noteCall()
        reenter(at: .staleRefusal)
        return false
    }
    /// What each sync phase the keeper ran returned.
    var syncResults: [InTurnSyncResult] { lock.withLock { syncPhases } }

    /// The next `count` sync phases defer on writer back-pressure.
    func deferNext(_ count: Int) { lock.withLock { deferNextSyncs = count } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func onLandDestroyed() async {}
    func runsSyncPhaseInTurn(of keeper: AnyObject) -> Bool {
        noteCall()
        // The flag first: only an armed fake past the `init`'s query assumes the keeper's actor.
        let armed = lock.withLock { () -> Bool in
            guard reentersAtFirstPhaseQuery else { return false }
            if phaseQueriesToSkip > 0 {
                phaseQueriesToSkip -= 1
                return false
            }
            return true
        }
        guard armed, let asking = keeper as? LandKeeper<FoldReportState>,
              asking.assumeIsolated({ $0.bodyDepthForTesting > 0 }) // lint-allow: turns-isolated: the fake re-enters only from a body
        else { return true }
        lock.withLock { reentersAtFirstPhaseQuery = false }
        asking.assumeIsolated { $0.submitSyncStream([]) } // lint-allow: turns-isolated: the synchronous callback the sentinel refuses
        return true
    }
    var recordsInTurnSyncFolds: Bool { records }
    func noteInTurnSyncFold(_ fold: InTurnSyncFold) {
        noteCall()
        lock.withLock { notes.append(fold) }
        reenter(at: .foldNote)
    }
    func runSyncPhaseInTurn<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        noteCall()
        lock.withLock {
            phasesRun += 1
            eventSequences.append(contentsOf: events.map(\.sequence))
        }
        return InTurnSyncOutput(syncPhaseResult(state: state, events: events, includeSync: includeSync))
    }

    private func syncPhaseResult<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool
    ) -> InTurnSyncResult {
        guard includeSync else { return .notRequested }
        return lock.withLock {
            let result: InTurnSyncResult
            if deferNextSyncs > 0 {
                deferNextSyncs -= 1
                result = .deferredBackPressure
            } else {
                result = .committed(clearDirtyFlags: true)
                // A committed phase flips the waiting joins, as the adapter's does: a wait that
                // never cleared would chain join-sync turns that never suspend (#1074).
                joinsWait = false
            }
            syncPhases.append(result)
            return result
        }
    }
    /// At once: it defers only the counted phases (`deferNext`), so a retry commits.
    func waitForWriterDrainForInTurnSync() async {}
}

/// A tick-loop clock on real time that reports the loop's first `sleepUntil`. The loop
/// publishes its first tick deadline (`noteNextTickDeadline`) in its own task, just before that
/// sleep; a test that set the deadline before then could have it overwritten by the loop's
/// (now + 1 h), and the next sync would then not fold. Once the sleep is reported, the loop
/// writes no deadline until the hour has passed. The sleep is real and ends on shutdown.
/// Shared with `KeeperCoreDifferentialTests`, whose fold case drives a keeper the same way.
final class FirstTickSleepSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var reached = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var tickLoopClock: TickLoopClock {
        TickLoopClock(
            now: { ContinuousClock.now },
            sleepFor: { try? await safeTaskSleep(for: $0) },
            sleepUntil: { deadline in
                self.markReached()
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
        )
    }

    private func markReached() {
        lock.lock()
        reached = true
        let resumed = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in resumed { waiter.resume() }
    }

    /// Returns once the tick loop has started its first sleep (at once if it has).
    func waitUntilReached() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if reached {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// The land's coincident-sync window: min(5 ms, tick / 4, sync / 4) with hourly loops.
private let window = Duration.milliseconds(5)

@Suite("In-turn sync: folds reported to the transport", .timeLimit(.minutes(1)))
struct InTurnSyncFoldReportTests {
    func makeKeeper(
        _ transport: FoldRecordingTransport,
        onJoin: Bool = false,
        definition: LandDefinition<FoldReportState>? = nil,
        recording: Bool = false,
        joinsPlayer: Bool = true
    ) async throws -> LandKeeper<FoldReportState> {
        let signal = FirstTickSleepSignal()
        let definition = definition ?? (onJoin ? foldReportLandWithOnJoin() : foldReportLand())
        // One land ID per recording keeper: parallel tests must not share a recorder spool.
        let landID = recording ? "\(definition.id):\(UUID().uuidString)" : nil
        let keeper = TickLoopClock.$forNewKeepers.withValue(signal.tickLoopClock) {
            LandKeeper<FoldReportState>(
                definition: definition,
                initialState: FoldReportState(),
                enableLiveStateHashRecording: recording,
                enableLoopPhaseOffset: false,
                landID: landID,
                transport: transport
            )
        }
        if recording, let landID {
            let recorder = try #require(await keeper.getReevaluationRecorder())
            await recorder.setMetadata(ReevaluationRecordMetadata(
                landID: landID,
                landType: definition.id,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                metadata: [:],
                landDefinitionID: definition.id,
                rngSeed: DeterministicSeed.fromLandID(landID),
                version: ReevaluationRecordVersion.current
            ))
        }
        #expect(await keeper.isUsingInTurnSync())
        try await Self.waitForLoops(keeper, signal, joinsPlayer: joinsPlayer)
        return keeper
    }

    /// The keeper initializes, and starts its loops, at `awaitInitialization`; the fold needs the
    /// tick task. Waits for the initialization, then for the tick loop's first sleep, after which
    /// the loop no longer writes the tick deadline the tests set (`FirstTickSleepSignal`). Then
    /// the player joins: a tick land's join completes at its next tick (#954 5c), stepped here,
    /// since the land's own tick is an hour away.
    private static func waitForLoops(
        _ keeper: LandKeeper<FoldReportState>,
        _ signal: FirstTickSleepSignal,
        joinsPlayer: Bool = true
    ) async throws {
        await keeper.awaitInitialization()
        try #require(await keeper.appliedTickPhaseOffset != nil, "the keeper's tick loop did not start")
        try #require(await keeper.appliedSyncPhaseOffset != nil, "the keeper's sync loop did not start")
        try #require(await withinHangBound { await signal.waitUntilReached() }, "the tick loop never reached its first sleep")
        guard joinsPlayer else { return }
        try await joinSteppingTicksOnTickLand(keeper) {
            try await keeper.join(
                playerID: PlayerID("fold-player"),
                clientID: ClientID("fold-client"),
                sessionID: SessionID("fold-session")
            )
        }
    }

    /// The folded sync, on the core: one `.syncDue` 1 ms before a tick deadline, so the keeper's
    /// next tick turn carries the fold.
    /// One sync at `deadline + syncAt`, the tick's deadline `tickIn` from now: inside the
    /// coincident window, so it folds. A positive `syncAt` makes the fold overdue at the fold.
    /// Returns the tick's deadline.
    @discardableResult
    private func foldNextTick(_ keeper: LandKeeper<FoldReportState>, tickIn: Duration = .seconds(1), syncAt: Duration = .milliseconds(-1)) async throws -> ContinuousClock.Instant {
        let deadline = ContinuousClock.now + tickIn
        let turns = try #require(keeper.liveTurns, "the keeper runs on its core")
        await turns.driveSyncDueForTesting(now: deadline + syncAt, tickDeadline: deadline)
        return deadline
    }

    /// The tick turn is a turn body (#700 K1b-5a step 2): its port calls go through `callOut`,
    /// so a synchronous callback from one ends the land in that tick, with no output step.
    @Test("a callback from a tick turn's port call ends the land in that tick", arguments: [
        FoldRecordingTransport.Reentry.foldNote, .joinsRead, .joinSyncTickNote,
    ])
    func tickTurnReentryEndsTheLand(_ reentry: FoldRecordingTransport.Reentry) async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await makeKeeper(transport)
        transport.arm(reentry, keeper: keeper, joinsWait: reentry != .foldNote)
        if reentry == .foldNote { try await foldNextTick(keeper) }
        let ticksBefore = await keeper.currentState().ticks
        let phasesBefore = transport.phaseCount
        await keeper.stepTickOnce()

        #expect(keeper.failure?.kind == .keeperReentry)
        #expect(await keeper.reentryViolationsForTesting == 1)
        #expect(await keeper.bodyDepthForTesting == 0)
        #expect(transport.phaseCount == phasesBefore, "an output step ran after the refusal")
        // The fold is reported before the inputs: the land ends there, and the tick handler
        // doesn't run. The join-sync calls come after the handler.
        #expect(await keeper.currentState().ticks == ticksBefore + (reentry == .foldNote ? 0 : 1))
        #expect((keeper.failure?.position.endsInputs == true) == (reentry == .foldNote))
        #expect(keeper.failure?.position.pass == nil)
        await keeper.forceShutdown()
    }

    /// A recorded tick that a port call's re-entry ends (#891 review): the record holds the
    /// terminal entry, then the tick's own record, and the failure's position says whether the
    /// tick's inputs ended (the fold report, before the handler) or not (the joins read, after
    /// it). Replay then runs the handler only where live did: no server-event mismatch.
    @Test("a recorded tick ended by a port call's re-entry replays as it ran", arguments: [
        FoldRecordingTransport.Reentry.foldNote, .joinsRead,
    ])
    func recordedTickRefusalReplays(_ reentry: FoldRecordingTransport.Reentry) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("fold-refusal-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await makeKeeper(transport, definition: foldReportLandEmitting(), recording: true)
        // The fixture's join stepped its own tick (#954 5c): the ticks are relative to it.
        let baseTicks = await keeper.currentState().ticks
        // One ordinary tick first, so the record has a handler's event to compare.
        await keeper.stepTickOnce()
        transport.arm(reentry, keeper: keeper, joinsWait: reentry != .foldNote)
        if reentry == .foldNote { try await foldNextTick(keeper) }
        let tracker = await keeper.recorderSubmissionsForTesting
        tracker.startTraceForTesting()
        await keeper.stepTickOnce()

        #expect(keeper.failure?.kind == .keeperReentry)
        #expect((keeper.failure?.position.endsInputs == true) == (reentry == .foldNote))
        #expect(await keeper.currentState().ticks == baseTicks + (reentry == .foldNote ? 1 : 2))
        await keeper.waitForRecorderSubmissionsForTesting()
        // The terminal entry, then the tick's own record (no sync phase ran, so no sync-stream
        // entry precedes them).
        #expect(tracker.traceForTesting == ["terminal", "turn-record"], "\(tracker.traceForTesting)")

        let recorder = try #require(await keeper.getReevaluationRecorder())
        try await recorder.save(to: path)
        await keeper.forceShutdown()
        let result = try await ReevaluationEngine.run(
            definition: foldReportLandEmitting(),
            initialState: FoldReportState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty, "\(result.serverEventMismatches.map(\.tickId))")
        #expect(result.serverEventVerification == .passed)
    }

    /// A re-entry at a reporting join's transport call ends the land, and the record replays with
    /// the server events verified (#896 round 1). On the join flow that call is the commit's
    /// `admitJoiningSessionInStep`, at the join's tick, while the tick's inputs apply: the
    /// tick's handler never runs, so the failure ends the tick's inputs, before the first tick
    /// and after it alike. (The drive path's stale-join refusal, J2, has no flow caller; the
    /// flow refuses a stale join on keeper state, #954 G1.)
    @Test("a recorded join-admission re-entry replays as it ran, before and after the first tick", arguments: [false, true])
    func recordedStaleRefusalReplays(afterFirstTick: Bool) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("stale-refusal-\(UUID().uuidString).sstr").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let transport = FoldRecordingTransport(records: true)
        // Before the first tick, the land has no member (a tick land's join commits at a tick,
        // #954 5c); after it, the fixture's join stepped its own tick, and the counts are relative.
        let keeper = try await makeKeeper(transport, definition: foldReportLandEmitting(), recording: true, joinsPlayer: afterFirstTick)
        let baseTicks = await keeper.currentState().ticks
        if afterFirstTick { await keeper.stepTickOnce() }
        transport.arm(.joinAdmission, keeper: keeper, joinsWait: false)

        // The join completes at a tick (#954 5c): stepped here, until the land answers it or ends.
        let stepper = await JoinTickStepper(keeper)
        let join = Task {
            try await keeper.joinReportingAdmission(
                session: PlayerSession(playerID: "p2"),
                clientID: ClientID("c2"),
                sessionID: SessionID("s2"),
                services: LandServices(),
                admitThroughTransport: true
            )
        }
        do {
            try await stepper.step(begun: 1)
        } catch is JoinTickStepperFailure where keeper.failure != nil {
            // The refusal's re-entry ended the land: it doesn't settle, which is the case here.
        }
        var refusal: JoinError?
        do {
            _ = try await withinDeadline("the stale join's answer") { try await join.value }
        } catch let error as JoinError {
            refusal = error
        }
        guard case .landShuttingDown = refusal else {
            Issue.record("the join's outcome: \(String(describing: refusal))")
            return
        }
        #expect(keeper.failure?.kind == .keeperReentry)
        #expect(keeper.failure?.position.endsInputs == true)
        // The join's tick ended before its handler: only the after arm's own tick counted.
        #expect(await keeper.currentState().ticks == baseTicks + (afterFirstTick ? 1 : 0))

        await keeper.waitForRecorderSubmissionsForTesting()
        let recorder = try #require(await keeper.getReevaluationRecorder())
        try await recorder.save(to: path)
        await keeper.forceShutdown()
        let result = try await ReevaluationEngine.run(
            definition: foldReportLandEmitting(),
            initialState: FoldReportState(),
            recordFilePath: path
        )
        #expect(result.serverEventMismatches.isEmpty, "\(result.serverEventMismatches.map(\.tickId))")
        #expect(result.serverEventVerification == .passed)
    }

    /// Every port call a tick turn's body makes goes through `callOut`: the fake re-enters at the
    /// nth call it gets during a body, for each n until the body makes no more, and each re-entry
    /// ends the land in that call; the late backstop applies none. Run on a folded tick, on a
    /// join-sync tick, and on a tick that applies a join's OnJoin (the join report).
    enum TickKind: CaseIterable { case folded, joinSync, appliesJoin }

    @Test("a re-entry at any port call of a tick turn ends the land in that call", arguments: TickKind.allCases)
    func tickTurnReentryAtEveryPortCall(kind: TickKind) async throws {
        var reentered: [Int] = []
        var calls: [String] = []
        var endedInputs: [Bool] = []
        for n in 1...30 {
            let transport = FoldRecordingTransport(records: true)
            // With OnJoin, a join queues its input for the tick below. A tick land's join commits
            // at a tick (#954 5c), so the fixture's own join, stepped at its tick, has applied by
            // the time it returns: the join that tick applies is begun here, settled, then armed.
            let keeper = try await makeKeeper(transport, onJoin: kind == .appliesJoin, joinsPlayer: kind != .appliesJoin)
            if kind == .appliesJoin {
                let arrived = await keeper.testPort.standing().joinsArrived
                // Its answer isn't read: the re-entry may end the land at its commit, and the
                // keeper's shutdown below ends the task either way.
                _ = Task {
                    try await keeper.join(playerID: PlayerID("fold-player"), clientID: ClientID("fold-client"), sessionID: SessionID("fold-session"))
                }
                let settled = await keeper.testPort.settle(joinsBegun: arrived + 1, within: testHangBound)
                try #require(settled == .settled, "the join never arrived: \(settled)")
            }
            transport.armNthCallInBody(n, keeper: keeper, joinsWait: kind == .joinSync)
            if kind == .folded { try await foldNextTick(keeper) }
            await keeper.stepTickOnce()
            defer { Task { await keeper.forceShutdown() } }
            guard transport.reenteredAtNth else {
                #expect(keeper.failure == nil, "past the last call (\(n))")
                break
            }
            reentered.append(n)
            calls.append(transport.reenteredCall ?? "?")
            endedInputs.append(keeper.failure?.position.endsInputs == true)
            #expect(keeper.failure?.kind == .keeperReentry, "call \(n)")
            #expect(await keeper.reentryViolationsForTesting == 1, "call \(n)")
            #expect(await keeper.lateReentriesAppliedForTesting == 0, "call \(n): failure: the backstop applied the refusal, not the call")
            #expect(await keeper.reentriesAppliedInCallForTesting == 1, "call \(n): not applied by its call's callOut")
            #expect(await keeper.bodyDepthForTesting == 0, "call \(n)")
        }
        // On the core, by name. Folded: the fold report, then the phase. Join sync: the joins read,
        // the join-sync count note, the phase. Applies a join: the join report, the joins read,
        // the phase, which syncs the join. The actor read the in-turn witness
        // (`runsSyncPhaseInTurn`) before the join report and the joins read too (4 and 5 calls);
        // the core reads it once, at the attach. With no recorder, the recording reads no port.
        let expected: [TickKind: [String]] = [
            .folded: ["noteInTurnSyncFold(_:)", "runSyncPhaseInTurn(state:events:includeSync:recording:)"],
            .joinSync: ["hasJoinsAwaitingSync", "noteInTurnJoinSyncTick()", "runSyncPhaseInTurn(state:events:includeSync:recording:)"],
            .appliesJoin: ["noteJoinInputsConsumed(_:)", "hasJoinsAwaitingSync", "runSyncPhaseInTurn(state:events:includeSync:recording:)"],
        ]
        #expect(reentered == Array(1...expected[kind]!.count), "calls that re-entered: \(reentered) \(calls)")
        #expect(calls == expected[kind]!, "\(calls)")
        // A refusal before the handler (the fold report, the join report) ended the tick's
        // inputs, so replay skips the handler as live did; the ones after the handler didn't.
        let ended: [TickKind: [Bool]] = [
            .folded: [true, false],
            .joinSync: [false, false, false],
            .appliesJoin: [true, false, false],
        ]
        #expect(endedInputs == ended[kind]!, "\(calls)")
    }

    @Test("a fold whose tick turn runs without a port ends with it: a later attach doesn't report it")
    func foldEndsWithAPortlessTickTurn() async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await makeKeeper(transport)
        try await foldNextTick(keeper)
        #expect(await keeper.foldedSyncs == 1)
        await keeper.setTransport(nil)
        await keeper.stepTickOnce()  // the folded tick, no port
        #expect(await !keeper.inTurnSyncDueForTesting, "the due sync ended with its tick turn")
        await keeper.setTransport(transport)
        await keeper.stepTickOnce()
        #expect(transport.folds.isEmpty, "the stale fold was reported by the next turn: \(transport.folds)")
        #expect(await keeper.lateFoldedSyncs == 0)
        await keeper.forceShutdown()
    }

    @Test("a fold pending when the land freezes isn't reported; a fold after the resume is")
    func freezeDropsPendingFold() async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await makeKeeper(transport)
        let foldedBefore = await keeper.foldedSyncs
        // The first fold is overdue at the fold, so a report of it can't pass for the second's.
        try await foldNextTick(keeper, syncAt: .milliseconds(1))
        #expect(await keeper.foldedSyncs == foldedBefore + 1)
        #expect(await keeper.debugFreeze(generation: 1, timeout: .seconds(1)))
        let turns = try #require(keeper.liveTurns, "the keeper runs on its core")
        // A frozen tick is answered on the core and reports nothing. It is sent without the
        // driver's held fold (`stepTickOnce` would take it before the core refuses the tick), so
        // only the freeze can drop that fold (Review r2 on #1092).
        await turns.driveTickWithoutTheHeldFoldForTesting()
        #expect(transport.folds.isEmpty, "a fold was reported while frozen: \(transport.folds)")
        await keeper.debugResume(generation: 1)
        // After the resume: a new fold, counted. A fold the freeze kept would make this sync
        // fold nothing (the driver passes `foldPending`).
        let deadline = try await foldNextTick(keeper, tickIn: .seconds(60))
        #expect(await keeper.foldedSyncs == foldedBefore + 2, "the sync after the resume made a new fold")
        // The tick that carries it starts at its deadline: lateness zero, read off no clock.
        let fold = await turns.driveTickWithHeldFoldForTesting(foldStart: deadline)
        #expect(fold != nil, "the driver held the new fold")
        #expect(transport.folds.count == 1, "only the fold after the resume: \(transport.folds)")
        #expect(transport.folds.first?.overdueAtFold == false, "the reported fold is the overdue one from before the freeze")
        #expect(transport.folds.first?.tickLateness == .zero && transport.folds.first?.isLate == false, "the freeze is not tick lateness: \(transport.folds)")
        #expect(await keeper.lateFoldedSyncs == 0)
        await keeper.forceShutdown()
    }

    @Test("the recording flag is read when the transport is attached with setTransport")
    func flagReadOnSetTransport() async throws {
        let signal = FirstTickSleepSignal()
        let keeper = TickLoopClock.$forNewKeepers.withValue(signal.tickLoopClock) {
            LandKeeper<FoldReportState>(
                definition: foldReportLand(),
                initialState: FoldReportState(),
                enableLoopPhaseOffset: false
            )
        }
        let transport = FoldRecordingTransport(records: true)
        await keeper.setTransport(transport)
        #expect(await keeper.isUsingInTurnSync())
        try await Self.waitForLoops(keeper, signal)
        // Overdue at the fold, as the actor's case was (its sync came 20 ms after the deadline).
        try await foldNextTick(keeper, syncAt: .milliseconds(20))
        await keeper.stepTickOnce()
        #expect(transport.folds.map { $0.overdueAtFold } == [true], "the fold attached late was reported: \(transport.folds)")
        await keeper.forceShutdown()
    }

    /// Review r1 on #1074, L4: a loop's sync step reads `now` after its sync handler, as the
    /// actor's `runSync` does. The step's clock (`setSyncNowForTesting`) answers far from the
    /// tick until the handler has run, and inside the coincident window after it: the sync folds
    /// only when the read comes after the handler.
    @Test("On the core, a loop sync reads its clock after the sync handler: a handler that moves time into the window folds")
    func loopSyncReadsNowAfterTheHandler() async throws {
        let handlerRan = L4HandlerFlag()
        let definition = Land("fold-report-test", using: FoldReportState.self) {
            Lifetime {
                Tick(every: .seconds(3600)) { state, _ in state.ticks += 1 }
                StateSync(every: .seconds(3600)) { _, _ in handlerRan.set() }
            }
        }
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await makeKeeper(transport, definition: definition)
        let core = try #require(keeper.liveTurns, "the default path is the core")
        let deadline = ContinuousClock.now + .seconds(60)
        await core.setSyncNowForTesting { handlerRan.isSet ? deadline - .milliseconds(1) : deadline - .seconds(30) }
        // `loopSync`'s own send (Review r2 on #1074): a loop that read `now` before sending
        // would read it before the handler, and not fold.
        #expect(await core.hasLoopsForTesting().tick, "the tick loop gives the sync its deadline")
        await core.runLoopSyncForTesting(tickDeadline: deadline)
        #expect(handlerRan.isSet, "the sync handler ran in the step")
        #expect(await keeper.foldedSyncs == 1, "the sync read its clock after the handler and folded")
        // Bounded (Review r2 on #1074).
        guard case .finished = await raceDeadline(.seconds(10), { await keeper.forceShutdown() }) else {
            Issue.record("the shutdown never returned"); return
        }
    }

    /// Review r1 on #1074 (C-M10): the fold counters a live keeper reports come from the core's
    /// model on the default path. One sync inside the window before a tick folds; the keeper's
    /// counters say so, and the overdue and late ones stay 0.
    @Test("On the default path, the keeper's fold counters read the core's model")
    func foldCountersReadTheCore() async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await makeKeeper(transport)
        let core = try #require(keeper.liveTurns, "the default path is the core")
        let deadline = ContinuousClock.now + .seconds(60)
        await core.driveSyncDueForTesting(now: deadline - .milliseconds(1), tickDeadline: deadline)
        #expect(await keeper.foldedSyncs == 1)
        #expect(await keeper.overdueFoldedSyncs == 0)
        #expect(await keeper.lateFoldedSyncs == 0)
        #expect(await keeper.cadenceCountersForTesting().foldedSyncs == 1)
        await keeper.forceShutdown()
    }

}

extension InTurnSyncFoldReportTests {
}

/// The fold report's exact values on the core (#1090: the actor-driven fold tests, ported). A
/// loop-less twin is stepped by the harness: `.syncDue` at a fixed reading decides the fold,
/// and `.tickDue(fold:foldStart:)` starts the tick turn at a fixed instant, so overdue and
/// lateness don't depend on scheduling. The fold a `.syncDue` flushes goes back in the next
/// `.tickDue`, as `LiveLandTurns` carries it.
@Suite("The fold report's values on the core harness (#232, #1090)", .timeLimit(.minutes(1)))
struct InTurnSyncFoldValueTests {
    /// A harness on a loop-less twin with `transport` attached and one joined player.
    private func makeHarness(_ transport: FoldRecordingTransport) async throws -> KeeperCoreHarness {
        let source = LandKeeper<FoldReportState>(definition: foldReportLandEmitting(), initialState: FoldReportState(), autoStartLoops: false, enableLoopPhaseOffset: false)
        // A tick land's join completes at its next tick (#954 5c); the loops are off, so it's stepped.
        try await joinSteppingTicksOnTickLand(source) {
            try await source.join(playerID: PlayerID("fold-player"), clientID: ClientID("fold-client"), sessionID: SessionID("fold-session"))
        }
        let harness = KeeperCoreHarness(await source.coreTwinForTesting(transport: transport))
        await harness.start()
        return harness
    }

    /// The fold `.syncDue` flushed since `before` folds were flushed, if any.
    private func newFold(_ harness: KeeperCoreHarness, after before: Int) async -> PendingFold? {
        let folds = await harness.flushedFolds
        return folds.count > before ? folds.last : nil
    }

    /// One sync loop iteration at `deadline + syncAt`, then the tick turn at `deadline + tickAt`.
    private func syncThenTick(_ harness: KeeperCoreHarness, syncAt: Duration, tickAt: Duration) async {
        let deadline = ContinuousClock.now
        let before = await harness.flushedFolds.count
        await harness.drive(.syncDue(now: deadline + syncAt, tickDeadline: deadline, foldPending: false))
        let fold = await newFold(harness, after: before)
        await harness.drive(.tickDue(fold: fold, foldStart: fold.map { _ in deadline + tickAt }))
    }

    private func counters(_ harness: KeeperCoreHarness) async -> (folded: Int, overdue: Int, late: Int) {
        let model = await harness.differentialRead().model
        return (model.foldedSyncs, model.overdueFoldedSyncs, model.lateFoldedSyncs)
    }

    @Test("each folded tick turn is reported once, with overdue at the fold and lateness at the turn's start")
    func foldsAreReported() async throws {
        let transport = FoldRecordingTransport(records: true)
        let harness = try await makeHarness(transport)
        // (sync at, tick at) relative to the tick deadline; expected overdue, late, lateness.
        let cases: [(Duration, Duration, Bool, Bool, Duration)] = [
            (.milliseconds(-1), .zero, false, false, .zero),                         // coincident, on time
            (.zero, .zero, false, false, .zero),                                       // exactly at the deadline
            (.milliseconds(1), .milliseconds(1), true, false, .milliseconds(1)),       // overdue by the race only
            (window, window, true, false, window),                                     // at the window: not late
            (.milliseconds(-1), .milliseconds(20), false, true, .milliseconds(20)),    // late, not overdue
            (.milliseconds(20), .milliseconds(20), true, true, .milliseconds(20)),     // overdue and late
        ]
        for (syncAt, tickAt, _, _, _) in cases {
            await syncThenTick(harness, syncAt: syncAt, tickAt: tickAt)
        }
        let expected = cases.map {
            InTurnSyncFold(overdueAtFold: $0.2, tickLateness: $0.4, coincidentWindow: window)
        }
        #expect(transport.folds == expected)
        #expect(transport.folds.map { $0.isLate } == cases.map { $0.3 })
        let counted = await counters(harness)
        #expect(counted.folded == 6)
        #expect(counted.overdue == 3)
        #expect(counted.late == 2)
    }

    @Test("a sync-only turn when the tick is far away is not a fold")
    func noFoldWhenTickFarAway() async throws {
        let transport = FoldRecordingTransport(records: true)
        let harness = try await makeHarness(transport)
        await syncThenTick(harness, syncAt: .seconds(-10), tickAt: .zero)
        #expect(await harness.flushedFolds.isEmpty)
        #expect(transport.folds.isEmpty)
        #expect(await counters(harness).folded == 0)
    }

    /// Through the live driver (Review on #1089): it derives `foldPending` from the fold it holds,
    /// and the tick turn takes that fold, so a driver that carried the wrong fold would fail.
    @Test("two sync iterations before one tick turn give one report, on the first fold's deadline")
    func lateTickCountsOneFold() async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await InTurnSyncFoldReportTests().makeKeeper(transport)
        let turns = try #require(keeper.liveTurns, "the keeper runs on its core")
        let before = await keeper.cadenceCountersForTesting()
        let deadline = ContinuousClock.now
        // Two sync iterations, 100 ms apart, before the late tick runs: one tick turn, one cycle.
        await turns.driveSyncDueForTesting(now: deadline + .milliseconds(1), tickDeadline: deadline)
        await turns.driveSyncDueForTesting(now: deadline + .milliseconds(101), tickDeadline: deadline + .milliseconds(50))
        #expect(await keeper.cadenceCountersForTesting().foldedSyncs == before.foldedSyncs + 1, "a fold already pending: the second sync doesn't fold again")
        let fold = await turns.driveTickWithHeldFoldForTesting(foldStart: deadline + .milliseconds(120))
        #expect(fold != nil, "the driver held the first sync's fold")
        // 120 ms late on the first fold's deadline; the second's would give 70 ms.
        #expect(transport.folds == [
            InTurnSyncFold(overdueAtFold: true, tickLateness: .milliseconds(120), coincidentWindow: window)
        ])
        let counted = await keeper.cadenceCountersForTesting()
        #expect(counted.foldedSyncs - before.foldedSyncs == 1)
        #expect(counted.overdueFoldedSyncs - before.overdueFoldedSyncs == 1)
        #expect(counted.lateFoldedSyncs - before.lateFoldedSyncs == 1)
        // The next tick turn, through the live driver: it holds no fold.
        await keeper.stepTickOnce()
        #expect(transport.folds.count == 1)
        await keeper.forceShutdown()
    }

    @Test("a fold is reported at the first tick turn after it, also when that turn's sync phase defers")
    func reportedAtFirstTurnWhenItsSyncDefers() async throws {
        let transport = FoldRecordingTransport(records: true)
        let keeper = try await InTurnSyncFoldReportTests().makeKeeper(transport)
        let turns = try #require(keeper.liveTurns, "the keeper runs on its core")
        let lateBefore = await keeper.cadenceCountersForTesting().lateFoldedSyncs
        let deadline = ContinuousClock.now
        await turns.driveSyncDueForTesting(now: deadline - .milliseconds(1), tickDeadline: deadline)
        transport.deferNext(1)
        let fold = await turns.driveTickWithHeldFoldForTesting(foldStart: deadline + .milliseconds(1))  // on time; sync defers
        #expect(fold != nil, "the sync folded")
        // Reported by the deferring turn itself, not by a later one (Review r2 on #1092).
        let expected = [InTurnSyncFold(overdueAtFold: false, tickLateness: .milliseconds(1), coincidentWindow: window)]
        #expect(transport.folds == expected, "back-pressure is not tick lateness: one report, from the first turn, not late")
        await keeper.stepTickOnce()                                                                      // the next tick turn
        #expect(transport.folds == expected, "the next tick turn reported again: \(transport.folds)")
        #expect(await keeper.cadenceCountersForTesting().lateFoldedSyncs == lateBefore)
        #expect(transport.syncResults.first == .deferredBackPressure, "the first turn's sync phase deferred")
        await keeper.forceShutdown()
    }

    @Test("a transport that doesn't record folds is not called; the keeper's own counters still count")
    func notCalledWhenNotRecording() async throws {
        let transport = FoldRecordingTransport(records: false)
        let harness = try await makeHarness(transport)
        await syncThenTick(harness, syncAt: .milliseconds(-1), tickAt: .zero)
        await syncThenTick(harness, syncAt: .milliseconds(20), tickAt: .milliseconds(20))
        #expect(transport.folds.isEmpty)
        let counted = await counters(harness)
        #expect(counted.folded == 2)
        #expect(counted.late == 1)
    }
}

extension LiveLandTurns {
    /// Tests: the tick turn the tick loop sends, with the fold the live driver holds
    /// (`takePendingFold`) and a fixed start, so the lateness is exact. Returns that fold.
    fileprivate func driveTickWithHeldFoldForTesting(foldStart: ContinuousClock.Instant) async -> PendingFold? {
        let (fold, _) = takePendingFold()
        _ = try? await callNoted(.tickDue(fold: fold, foldStart: fold.map { _ in foldStart }), cancellation: .ignoresCancel)
        return fold
    }

    /// Tests: a tick turn with no fold, leaving the fold the driver holds where it is.
    fileprivate func driveTickWithoutTheHeldFoldForTesting() async {
        _ = try? await callNoted(.tickDue(fold: nil, foldStart: nil), cancellation: .ignoresCancel)
    }
}
