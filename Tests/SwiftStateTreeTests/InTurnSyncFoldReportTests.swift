// Tests/SwiftStateTreeTests/InTurnSyncFoldReportTests.swift
//
// The keeper reports each in-turn sync fold to its transport (`noteInTurnSyncFold`) when the tick
// turn that carries it starts, once per turn (#232): overdue when the tick's deadline had passed
// at the fold, and with the turn's lateness against that deadline. Only when the transport
// records folds (`recordsInTurnSyncFolds`, read when the transport is attached).

import Foundation
import Testing
@testable import SwiftStateTree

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
        /// `refusesResolvedJoin`, a reporting join's stale-join refusal (#700 K1b-5b J2).
        case staleRefusal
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
    func refusesResolvedJoin(playerID: PlayerID, sessionID: SessionID) -> Bool {
        noteCall()
        reenter(at: .staleRefusal)
        return false
    }
    /// What each sync phase the keeper ran returned.
    var syncResults: [InTurnSyncResult] { lock.withLock { syncPhases } }

    /// The next `count` sync phases defer on writer back-pressure.
    func deferNext(_ count: Int) { lock.withLock { deferNextSyncs = count } }

    func sendEventToTransport(_ event: AnyServerEvent, to target: EventTarget) async {}
    func syncNowFromTransport() async {}
    func syncBroadcastOnlyFromTransport() async {}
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
        recording: Bool = false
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
        try await Self.waitForLoops(keeper, signal)
        return keeper
    }

    /// The keeper initializes, and starts its loops, on the first join; the fold needs the tick
    /// task. Waits for the initialization, then for the tick loop's first sleep, after which the
    /// loop no longer writes the tick deadline the tests set (`FirstTickSleepSignal`).
    private static func waitForLoops(
        _ keeper: LandKeeper<FoldReportState>,
        _ signal: FirstTickSleepSignal
    ) async throws {
        try await keeper.join(
            playerID: PlayerID("fold-player"),
            clientID: ClientID("fold-client"),
            sessionID: SessionID("fold-session")
        )
        await keeper.awaitInitialization()
        try #require(await keeper.appliedTickPhaseOffset != nil, "the keeper's tick loop did not start")
        try #require(await keeper.appliedSyncPhaseOffset != nil, "the keeper's sync loop did not start")
        await signal.waitUntilReached()
    }

    /// One sync loop iteration at `deadline + syncAt`, then the tick turn at `deadline + tickAt`.
    /// Fixed clock readings make the fold, overdue and lateness decisions independent of
    /// scheduling.
    private func syncThenTick(
        _ keeper: LandKeeper<FoldReportState>,
        syncAt: Duration,
        tickAt: Duration
    ) async {
        let deadline = ContinuousClock.now
        await keeper.setNextTickDeadlineForTesting(deadline)
        await keeper.runSyncLoopIterationForTesting(at: deadline + syncAt)
        await keeper.stepTickOnceForTesting(at: deadline + tickAt)
    }

    /// Every port call a tick turn's body makes goes through `callOut`: the fake re-enters at the
    /// nth call it gets during a body, for each n until the body makes no more, and each re-entry
    /// ends the land in that call; the late backstop applies none. Run on a folded tick (the
    /// fold report and a cadence sync), on a join-sync tick (the joins read, its count note, and
    /// the joins' sync), and on a tick that applies a join's OnJoin (the join report).
    enum TickKind: CaseIterable { case folded, joinSync, appliesJoin }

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

/// A tick-loop clock whose phase-offset sleep (`sleepFor`) waits until `release()`: the test
/// decides when the loop's task goes on to write its first tick deadline. Like
/// `FirstTickSleepSignal`, it reports the loop's first `sleepUntil`.
private final class HeldLoopStartClock: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    let firstSleep = FirstTickSleepSignal()

    var tickLoopClock: TickLoopClock {
        let sleeping = firstSleep.tickLoopClock
        return TickLoopClock(
            now: sleeping.now,
            sleepFor: { _ in await self.waitForRelease() },
            sleepUntil: sleeping.sleepUntil
        )
    }

    private func waitForRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                startWaiter = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let waiter = startWaiter
        startWaiter = nil
        lock.unlock()
        waiter?.resume()
    }
}

extension InTurnSyncFoldReportTests {
}
