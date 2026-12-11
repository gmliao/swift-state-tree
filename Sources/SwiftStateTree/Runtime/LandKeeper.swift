import Foundation
import Logging
import SwiftStateTurns

// MARK: - Helper for Replay Mode

// Note: HeldResolverOutput and RecordedResolverOutput are defined in LandContext.swift, beside the subscript that reads them

/// The runtime executor for a Land instance.
///
/// `LandKeeper` is an actor that manages the authoritative state and executes the handlers
/// defined in a `LandDefinition`. It handles:
/// - Player join/leave lifecycle
/// - Action and event processing
/// - Periodic ticks
/// - Automatic shutdown when empty
/// - State synchronization using snapshot model
///
/// All state mutations are serialized through the actor, ensuring thread-safety.
/// Sync operations use snapshot model - they take a snapshot at the start and work with it,
/// allowing mutations to proceed concurrently without blocking.
///
/// **Sync Model**: Snapshot-based, non-blocking
/// - Sync takes a snapshot of state at the start
/// - Mutations can proceed concurrently (not blocked by sync)
/// - Each sync gets a consistent snapshot (actor serialization ensures this)
/// - Sync deduplication prevents redundant concurrent sync operations
///
///     /// TODO: Performance considerations:
///     /// - When Resolver mechanism is implemented and Action Handlers become synchronous,
///     ///   we may be able to directly modify state without copying
///     /// - Consider sync queue or debouncing for high-frequency sync scenarios
package enum LandMode: Sendable {
    case live
    case reevaluation
}


/// The one key of a keeper's sync binding generations (#546 L2a).
@TurnKey
package enum SyncBindingKey: Hashable, Sendable {
    case binding
}

/// A requested sync turn's ticket: the binding it was taken under.
package typealias SyncTurnTicket = Ticket<SyncBindingKey>

/// Where a `LandKeeper` awaits its test hold hook (`installHolds`).
enum LandKeeperHoldPoint: Hashable, Sendable {
    /// `forceShutdown`, right after its shutdown turn applied and before the destroy (#382).
    case shutdownTurnApplied
    /// The start of the destruction, after `isDraining` is set and before any destroy handler.
    case drainStart
    /// The empty-land destroy timer after its sleep and its cancellation check, before it hops
    /// to the keeper: the window in which its ticket can stop being current.
    case destroyTimerFired
    /// The start of a failed land's teardown task (#535), before it tells the transport: the
    /// failing segment has already cleared the players and installed `drainTask`.
    case landFailedTeardown
    /// A join, before its call goes in. On the core (every live keeper) it fires at the facade,
    /// before the join's checks: a join that will be denied arrives here too, and nothing is
    /// reserved yet. The core's steps are synchronous, so no hold can sit between a join's checks
    /// and its insert. The actor's join, until K2-3 removes it, fires it after its checks and
    /// before the insert.
    case join
    /// The start of `leave(playerID:clientID:sessionID:)`.
    case leave
    /// The initialization's starter (the caller that created its task), after the task ended
    /// and before the starter clears it (#934): a waiter that resumes first runs here.
    case initializationStarterResumed
    /// The start of each input drain, before its first turn.
    case inputDrain
    /// A tickless server input's task, before it waits for (or runs) the turn applying it.
    case serverInputKick
    /// After an input turn's record is enqueued (in the turn's synchronous segment), or, on a
    /// re-evaluation tick, after its inputs are applied: their callers wait only for the record.
    case turnRecord
    /// The start of an action job's completion (`completeAction`), before its segment.
    case actionComplete
    /// The start of an action job's task, before its resolvers run. The values were built in
    /// the intake segment (#769 §3.2); a test changes the State here and checks they don't see it.
    case actionJobStart
    /// The core's tick loop, woken from its sleep, before it takes the core for its tick (4e,
    /// L8). The actor path's loop has no such seam.
    case tickLoopWake
    /// The end of `submitAction`, before it returns or throws to its caller: its intake (and
    /// a job's registration) is done.
    /// On the core it fires at the facade (`KeeperOwner.submitAction`).
    case actionSubmitted
    /// The end of `forceShutdown`, after its flight finished and before it returns to its
    /// caller: a caller that records the destroy as finished does so after this point.
    case forceShutdownReturn
    /// A drain caller's deadline timer (`debugDrain`), after its sleep and before it hops to the
    /// keeper to wake its waiter; a cancelled timer doesn't stop here.
    case drainTimerFired
    /// A drain caller (`debugDrain`) after its resolver resumed it with the decided answer,
    /// before it returns: a later segment (a stop's commitment) can run here first.
    case drainWoken
    /// The start of the teardown a failed initialization stages in a task, before it drops the
    /// land's inputs and starts the destroy: the drain flag isn't set yet.
    case failedInitializationTeardown
    /// The start of `waitForActionJobs`, before it reads the job table (#854).
    case waitForActionJobs
}

/// What `LandKeeper.submitAction` did with an action.
package enum ActionSubmission: Sendable {
    /// Handled through: its outcome (an ACK on a tick land, the handler's response on a
    /// tickless one).
    case completed(InputOutcome)
    /// Its resolvers run in a job: `LandKeeper.awaitActionResult(sequence:)` returns its outcome.
    case pending(sequence: Int64)
}

/// `LandKeeper.awaitActionResult(sequence:)` was called for a sequence with no unread slot: no
/// job was submitted under it, or its outcome was already read.
package struct ActionResultUnavailable: Error, Equatable {
    package let sequence: Int64
}

/// The empty-land destroy timer's handle (D16). A start staged in a turn body installs its task
/// here at the flush; a cancel before that marks the ticket, and the install then cancels the
/// task. Decided under the lock, cancelled after it: `cancel()` can run cancellation handlers
/// synchronously, and the lock isn't recursive.
final class DestroyTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func install(_ newTask: Task<Void, Never>) {
        let cancelNow = lock.withLock { () -> Bool in
            task = newTask
            return cancelled
        }
        if cancelNow { newTask.cancel() }
    }

    func cancel() {
        let installed = lock.withLock { () -> Task<Void, Never>? in
            if let task { return task }
            cancelled = true
            return nil
        }
        installed?.cancel()
    }

    var installedTask: Task<Void, Never>? {
        lock.withLock { task }
    }
}

public actor LandKeeper<State: StateNodeProtocol>: LandKeeperProtocol {
    /// The land's serial executor (#700 K2-2 4d-5, plan rev 4): this keeper borrows its host's,
    /// and a core built for it borrows the same one, so the keeper, its core and its adapter
    /// share one default actor's executor.
    package nonisolated let executorHost = LandExecutorHost()
    public nonisolated var unownedExecutor: UnownedSerialExecutor { executorHost.unownedExecutor }
    /// The turn core that owns a live land's state (#700 K2-2 4d-5; every live keeper since
    /// K2-3): nil on a re-evaluation keeper. The entries with a facade twin forward to it
    /// (`KeeperOwner.swift`).
    nonisolated let liveTurns: LiveLandTurns?

    /// The keeper's plain state (#700 K1b-4): every field a turn reads or writes. A step takes
    /// it with one `inout` access and reaches each field through that binding.
    var model: KeeperModel
    /// The re-evaluation fields; a live keeper keeps their defaults.
    /// Re-evaluation: called after each replayed tickless pass with its ordinal and the state after
    /// it (#563), so the sync-output check locates what the record read after that pass. On the
    /// actor, not in the side's `ReplayFields`: the only field typed by `State`, and read off a body.
    var replayPassObserver: (@Sendable (Int64, State) async -> Void)?

    // The model's fields that tests and diagnostics read, under their old names.
    /// Server inputs refused because the in-flight cap was reached.
    public var serverInputCapRejections: Int {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.serverInputCapRejections() } }
        return model.serverInputCapRejections
    }
    // On the core path these read the core's model (4d-5 PR C); the keeper's own model is
    // never stepped there.
    var foldedSyncs: Int { modelCounter("foldedSyncs", refused: 0) { $0.foldedSyncs } }
    var overdueFoldedSyncs: Int { modelCounter("overdueFoldedSyncs", refused: 0) { $0.overdueFoldedSyncs } }
    var lateFoldedSyncs: Int { modelCounter("lateFoldedSyncs", refused: 0) { $0.lateFoldedSyncs } }
    var inTurnDeferredTurns: Int { modelCounter("inTurnDeferredTurns", refused: 0) { $0.inTurnDeferredTurns } }
    var inputsSkippedAfterDestroy: Int { modelCounter("inputsSkippedAfterDestroy", refused: 0) { $0.inputsSkippedAfterDestroy } }
    var joinSyncTicks: Int { modelCounter("joinSyncTicks", refused: 0) { $0.joinSyncTicks } }
    var supersededSenderRejections: Int { modelCounter("supersededSenderRejections", refused: 0) { $0.supersededSenderRejections } }
    var joinSyncWaitsForCommit: Bool { modelCounter("joinSyncWaitsForCommit", refused: false) { $0.joinSyncWaitsForCommit } }

    /// A test read of the model on either path, with no refused value: a read from inside a step
    /// is a test bug, a crash.
    private func modelOrTrap<R: Sendable>(_ name: String, _ body: @escaping @Sendable (borrowing KeeperModel) -> R) -> R {
        let value: R?? = modelCounter(name, refused: R??.none) { .some(.some(body($0))) }
        guard case let .some(.some(read)) = value else { preconditionFailure("\(name): read from inside a step") }
        return read
    }

    /// One of the model's plain counters, from the core's model on the core path; `refused`
    /// when read from inside a step.
    private func modelCounter<R: Sendable>(_ name: String, refused: R, _ body: @escaping @Sendable (borrowing KeeperModel) -> R) -> R {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.modelCounter(name, refused: refused, body) } }
        return body(model)
    }
    package var joinSyncRequestTurnsForTesting: Int { modelCounter("joinSyncRequestTurnsForTesting", refused: 0) { $0.joinSyncRequestTurnsForTesting } }
    var joinSyncTurnsForTesting: Int { modelCounter("joinSyncTurnsForTesting", refused: 0) { $0.joinSyncTurnsForTesting } }
    var requestedSyncTurnsForTesting: [SyncTurnReason: Int] { modelCounter("requestedSyncTurnsForTesting", refused: [:]) { $0.requestedSyncTurnsForTesting } }

    /// What the keeper is fixed with at init: the definition and its own configuration.
    nonisolated let behavior: KeeperBehavior

    /// The land's typed declaration. The facade's alone (#1097 step 4, plan §4.4): the machine
    /// reads `behavior.ops`, built from it once.
    public nonisolated let definition: LandDefinition<State>


    var transport: LandKeeperTransport?


    /// Whether this keeper is live. A `TransportAdapter` binds only a live keeper: a
    /// reevaluation keeper runs headless, with no adapter (#612).
    package nonisolated var isLive: Bool { behavior.config.mode == .live }


    let outputCollector = KeeperOutputCollector()

    /// Recorder for deterministic re-evaluation (only in .live mode). Written once, in `init`, so
    /// the behavior holds it (#700 K1b-5 rev 2.3 D12).
    var reevaluationRecorder: ReevaluationRecorder? { behavior.reevaluationRecorder }




    /// Set the transport interface (called after TransportAdapter is created). A keeper whose
    /// destruction has finished keeps its released placeholder instead: a transport attached
    /// after it (a land whose initialization failed before it was wired) would never be
    /// released (#346).
    ///
    /// On a live keeper, a transport whose `runsSyncPhaseInTurn(of:)` is `false` for this keeper
    /// stops the process (`fatalError`, every build): a live keeper syncs only in its turns, so it
    /// would get no output (#546 L2d). An adapter built for another keeper is refused the same
    /// way. `nil` is exempt. A re-evaluation keeper takes no transport (K2-3, decision A): handing
    /// it a non-`nil` one stops the process (`precondition`).
    ///
    /// Called synchronously while one of the keeper's turn bodies runs (a callback during a port
    /// call), it is refused and changes nothing, and the land ends with
    /// `LandFailure.Kind.keeperReentry` (#700 K1b-5a), as the other adapter-facing entries are.
    /// On a live keeper the refusal covers the whole step that runs the turn, not only its body:
    /// a callback from any part of the step is refused the same way.
    public func setTransport(_ transport: LandKeeperTransport?) {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.setTransport(transport) } }
        guard sentinel.bodyDepth == 0 else {
            noteReentry(through: "setTransport")
            return
        }
        // Only a re-evaluation keeper gets here (a live one forwarded above), and it takes no
        // transport (K2-3, decision A): its replay runs headless.
        precondition(transport == nil, "LandKeeper: a re-evaluation keeper takes no transport (K2-3, decision A)")
        if !model.destructionFinished {
            Self.refuseTransportWithoutInTurnPhase(transport, mode: behavior.config.mode, landID: behavior.config.actualLandID ?? definition.id, keeper: self)
        }
        let attached = model.destructionFinished ? releasedTransport : transport
        self.transport = attached
        turnSide.attachedTransport = attached
        model.transportRecordsFolds = attached?.recordsInTurnSyncFolds ?? false
        if transport != nil, !model.destructionFinished { noteTransportBound() }
    }

    /// Stops the process if a live keeper is handed a transport that can't run its sync phase in
    /// turn for it (#546 L2d): every live keeper syncs through its turns, so such a transport would
    /// get no output at all. Exempt: no transport, the released placeholder, a re-evaluation keeper.
    /// A `fatalError`, not a `precondition`: it must stop, with its message, in every build.
    private nonisolated static func refuseTransportWithoutInTurnPhase(
        _ transport: LandKeeperTransport?,
        mode: LandMode,
        landID: String,
        keeper: AnyObject
    ) {
        guard mode == .live, let transport, !(transport is ReleasedLandTransport) else { return }
        guard !transport.runsSyncPhaseInTurn(of: keeper) else { return }
        fatalError(
            "LandKeeper(\(landID)): a live keeper's transport must run its sync phase in turn for this keeper; "
                + "\(type(of: transport)).runsSyncPhaseInTurn(of:) returned false. Attach the TransportAdapter "
                + "built for this keeper, or no transport (#546 L2d)"
        )
    }


    /// The transport of a destroyed keeper: it holds nothing (so the adapter is released) and
    /// counts the calls late keeper work still makes, which a released adapter would otherwise
    /// never see. Set when the destruction finishes.
    var releasedTransport: ReleasedLandTransport?

    /// Transport calls made after the destruction finished, dropped (events, sync requests).
    /// The adapter counted such late frames as dropped (`droppedAfterFinish`) while it was
    /// attached; once it is released the keeper counts them here (#346).
    package var transportCallsAfterDestruction: Int {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.transportCallsAfterDestruction() } }
        return releasedTransport?.dropped ?? 0
    }


    /// Tests: the transport attached now (after the destruction, the released placeholder,
    /// `ReleasedLandTransport`, #346).
    var transportForTesting: LandKeeperTransport? {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.attachedTransportForTesting() } }
        return transport
    }

    /// Tests: the land's generator now.
    var landRandomForTesting: DeterministicRng { modelOrTrap("landRandomForTesting") { $0.landRandom } }

    /// The seed the land's generator started from, for the record header: a caller-registered
    /// `DeterministicRngService`'s seed, else the one derived from the land ID. Never `nil`.
    public func getRngSeed() -> UInt64? {
        behavior.config.landRandomSeed
    }

    var tickTask: Task<Void, Never>?
    var syncTask: Task<Void, Never>?
    /// The destruction in progress (single-flight): `shutdownIfIdle` runs it once. Held in a box
    /// the side shares, so `failLand`'s staged start installs it from a body.
    private nonisolated let drainHandle: KeeperDrainHandle
    /// The failed initialization's teardown task (the actor path), set once by the failing
    /// initialization's staged start: kept so a test can await its end (`waitForFailedInitialization
    /// TeardownForTesting`). A plain task box, as `drainHandle`.
    nonisolated let failedInitializationTeardown = KeeperDrainHandle()

    /// Kept, so a test can await it: it holds the keeper until it returns, after the drain it
    /// runs (the release cases, Review S1 on #1017).
    nonisolated func beginFailedInitializationTeardown() {
        failedInitializationTeardown.task = Task { await self.tearDownAfterFailedInitialization() }
    }

    /// Tests: waits until the failed initialization's teardown task, if one was started, has
    /// returned (it holds the keeper until then).
    package func waitForFailedInitializationTeardownForTesting() async {
        // Actor-only: the actor's teardown task; the core's is `waitForDrainTaskForTesting`'s
        // (Review r3 on #1074).
        precondition(liveTurns == nil, "waitForFailedInitializationTeardownForTesting waits on the actor path's teardown task")
        await failedInitializationTeardown.task?.value
    }

    /// Tests: waits until this keeper's drain task (the actor path's teardown) has ended.
    /// `waitUntilDrained` returns when the drain finished, which can be before its task returns
    /// and releases the keeper (a release case reads the keeper's weak reference after it).
    package func waitForDrainTaskForTesting() async {
        // The core path: the core's failure teardown task. The effect worker that notified the
        // transport is covered by the caller's order (see `waitForTeardownTasksForTesting`).
        if let liveTurns { return await liveTurns.waitForTeardownTasksForTesting() }
        await drainHandle.task?.value
    }

    /// The task in `drainHandle`.
    var drainTask: Task<Void, Never>? {
        get { drainHandle.task }
        set { drainHandle.task = newValue }
    }
    let drainFlag = KeeperDrainFlag()

    /// Tests: the waiters parked on the shared drain flag (the core path's failure and
    /// drain-start waits), so a case can order its event after a waiter parked.
    package nonisolated var drainFlagWaitersForTesting: (failure: Int, drainStarted: Int) { drainFlag.waiterCountsForTesting }
    /// Tests: `hook` runs each time a failure or drain-start waiter parks on the shared flag.
    package nonisolated func onDrainFlagWaiterParkedForTesting(_ hook: (@Sendable () -> Void)?) { drainFlag.onWaiterParkedForTesting(hook) }

    /// The land is being destroyed, or was: it became empty and its destruction started.
    ///
    /// Set synchronously right after the emptiness check, before the first await of the
    /// destruction, and never cleared. A draining keeper rejects joins
    /// (`JoinError.landShuttingDown`), and `LandManager` treats it as absent. Readable without
    /// awaiting the keeper, so a caller can check it in the same synchronous segment as its act.
    public nonisolated var isDraining: Bool { drainFlag.isSet }

    /// Why this land's destruction started, once it has (`nil` before). Set in the same
    /// synchronous segment as `isDraining`, by the first caller only, and never changed.
    public nonisolated var destructionCause: LandDestructionCause? { drainFlag.cause }

    /// The failure that ended this land (#535), once one has (`nil` otherwise). Set in the same
    /// synchronous segment as `destructionCause` becomes `.failed`, and never changed: the first
    /// failure wins.
    public nonisolated var failure: LandFailure? { drainFlag.failure }

    /// A failure a transport found outside a turn, noted for this keeper's next step boundary
    /// (#704). See `notePendingFailure(_:)`.
    private nonisolated let pendingTransportFailure = LandFailureMailbox()

    /// Notes a failure that a transport found outside a keeper turn, in the same segment as it
    /// closed the land's output gate (#704). The keeper's next step reads it before anything of
    /// that step goes out (`finishApply`, the sync-only turn, `runTurnOutputs`) and ends the land
    /// with it. The transport still submits it (`submitLandFailure`), which wakes a keeper with no
    /// turn due; by then the land has usually failed, and the first cause stays.
    ///
    /// The first failure noted wins. A keeper in re-evaluation never gets one: replay has no
    /// transport.
    package nonisolated func notePendingFailure(_ failure: LandFailure) {
        guard behavior.config.mode == .live else { return }
        pendingTransportFailure.note(failure)
    }

    /// Tests: the failure noted by `notePendingFailure(_:)`, if any.
    package nonisolated var pendingFailureForTesting: LandFailure? { pendingTransportFailure.failure }

    /// Waits until this keeper's destruction has finished, handlers and the transport's
    /// `onLandDestroyed` included. Returns at once when no destruction started.
    ///
    /// `LandManager` awaits it before creating a new instance for the same LandID, so the old
    /// instance's finalize never overlaps the new one's initialize.
    public func waitUntilDrained() async {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.bindOwned(); return await liveTurns.waitUntilDrained() }
        if let drainTask {
            await drainTask.value
        }
    }

    private var nextDrainStartedWaiterForTesting = 0

    /// Test hook: returns once this keeper's destruction has started, `drainTask` installed, so a
    /// `waitUntilDrained()` after it waits for the whole destruction. Keyed on `drainTask`, not
    /// `isDraining`: `forceShutdown` sets the flag before the task exists, and in that window
    /// `waitUntilDrained()` returns at once. Also returns when its task is cancelled; a test
    /// bounds it with that (`withinHangBound`), since no destruction may ever start.
    package func waitUntilDrainStartedForTesting() async {
        // The core path (4d-5 PR B, 3c): the waiter parks on the shared flag, which the core's
        // drain request resumes.
        if liveTurns != nil { return await drainFlag.waitUntilDrainRequestedForTesting() }
        guard drainTask == nil else { return }
        let id = nextDrainStartedWaiterForTesting
        nextDrainStartedWaiterForTesting += 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                turnSide.drainStartedWaitersForTesting[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelDrainStartedWaiterForTesting(id) }
        }
    }

    private func cancelDrainStartedWaiterForTesting(_ id: Int) {
        turnSide.drainStartedWaitersForTesting.removeValue(forKey: id)?.resume()
    }

    /// Resumes `waitUntilDrainStartedForTesting` callers; call right after installing `drainTask`.
    func resumeDrainStartedWaitersForTesting() {
        guard !turnSide.drainStartedWaitersForTesting.isEmpty else { return }
        let waiters = turnSide.drainStartedWaitersForTesting.values
        turnSide.drainStartedWaitersForTesting.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Forced-interleaving hold points (tests only; a no-op unless installed).
    var holds = HoldPoints<LandKeeperHoldPoint>()

    /// Installs (or, with `nil`, removes) the hold hook for every `LandKeeperHoldPoint` (tests).
    /// On the core, `.drainStart` is reached only with `holdsDrainStart`: its seam moves the
    /// drain's start into a task, which a test holding other points must not get.
    func installHolds(holdsDrainStart: Bool = false, _ hook: (@Sendable (LandKeeperHoldPoint) async -> Void)?) {
        holds.install(hook)
        turnSide.holdPoints.install(hook)
        // The core path: the core's side takes the side's hold points (the empty-room timer's).
        if let liveTurns { forwardSync(to: liveTurns) { core in core.store.withSide { $0.holdPoints.install(hook) } } }
        // The core path: the core's action-job effect takes `.actionComplete` (4d-5 PR B, 3c).
        liveTurns?.keeperHolds.install(hook, holdsDrainStart: holdsDrainStart)
    }

    var initializationTask: Task<Void, Never>?


    // MARK: In-turn sync state (see `docs/core/runtime.md`, In-Turn Sync)

    /// Whether this keeper's inputs, ticks and initialization run as turns: every live keeper,
    /// whatever its transport (#546 L2d). Fixed at init. Re-evaluation keepers replay recorded
    /// passes instead.
    private var routesThroughTurn: Bool { behavior.routesThroughTurn }

    /// Whether this keeper's turns run the sync phase, through the attached transport: live, and
    /// the transport runs it for this keeper (`LandKeeperTransport.runsSyncPhaseInTurn(of:)`).
    /// Never true for a transport attached to another keeper, so no turn reaches an
    /// `assumeIsolated` that would trap. False with no transport: the turns then record their
    /// outputs and deliver them nowhere.
    private var syncsInTurn: Bool {
        behavior.config.mode == .live && (transport?.runsSyncPhaseInTurn(of: self) ?? false)
    }


    /// The fold waiting for its tick turn: the tick deadline it folded on and whether that
    /// deadline had passed. Set with `inTurnSyncDue` by a fold, taken when a tick turn starts.
    private var pendingFold: PendingFold?


    /// The tick loop's next deadline: set by the loop after each tick, cleared when the tick starts.
    var nextTickDeadline: ContinuousClock.Instant?

    /// The coincident-sync window: min(5 ms, tick / 4, sync / 4). A sync loop firing this close
    /// to the next tick folds into that tick turn instead of overtaking it.
    private var coincidentSyncWindow: Duration { behavior.coincidentSyncWindow }


    /// `KeeperModel.inputTurnBatchLimit`, for the tests that name it here.
    static var inputTurnBatchLimit: Int { KeeperModel.inputTurnBatchLimit }


    /// The last recorder submission. Each submission awaits the one before it, so turn records
    /// reach the recorder in turn order.
    /// Orders recorder submissions and lets the shutdown saver wait for them.
    private let recorderSubmissions = ReevaluationSubmissionTracker()

    /// The turn side (#700 K1b-5a): borrowed `inout` by one body call at a time (`withTurn`).
    /// Nothing else touches it while a body runs.
    var turnSide: KeeperTurnSide
    /// The re-entry sentinel (`KeeperReentrySentinel`), held by the behavior so a body on the
    /// model reaches it (#700 K1b-5, rev 2.3 D13).
    var sentinel: KeeperReentrySentinel { behavior.reentrySentinel }

    /// A land without a tick handler: every turn records under one tick id, so the keeper
    /// closes each turn's record itself (`ReevaluationRecorder.endTurn()`, #327).
    var isTickless: Bool { behavior.isTickless }

    /// Tests only: called with turn markers ("turn-begin", "sync-committed", "turn-end"), the
    /// input drain's end ("input-drain-end"), intake points ("action-queued", "input-held-frozen"),
    /// the forced shutdown's steps ("force-shutdown-joined", "shutdown-stop-gate",
    /// "shutdown-queued") and labels passed to `recordInTurnProbeForTesting`.

    /// Tests only (the probe's negative control): one `await Task.yield()` inside the tick turn,
    /// after "turn-begin" and before the synchronous core.
    private var inTurnYieldForTesting = false

    /// Installs the side's probe (tests only).
    func setInTurnProbeForTesting(_ probe: (@Sendable (String) -> Void)?) {
        // The core path: the core side's probe, which its steps fire (Review r1 on #1074, MF1).
        if let liveTurns { forwardSync(to: liveTurns) { $0.setInTurnProbeForTesting(probe) }; return }
        turnSide.probe = probe
    }

    /// Keeps the last destroy ticket after a cancel (tests only; #700 K2-1's differential).
    func keepLastDestroyTicketForTesting() {
        // Actor-only: the keeper's own state, which the core path never steps (Review r2 on #1074).
        precondition(liveTurns == nil, "keepLastDestroyTicketForTesting reads or writes the actor path's own state")
        turnSide.keepsLastDestroyTicketForTesting = true
    }

    /// Tests only: a job on this keeper's executor that records `label`.
    func recordInTurnProbeForTesting(_ label: String) {
        // Actor-only: the keeper's own state, which the core path never steps (Review r2 on #1074).
        precondition(liveTurns == nil, "recordInTurnProbeForTesting reads or writes the actor path's own state")
        turnSide.probe?(label)
    }


    /// Tests only: the ticks with sync requests still in the output collector.
    func syncRequestTicksForTesting() -> [Int64] {
        modelCounter("syncRequestTicksForTesting", refused: []) { $0.syncRequestsByTick.keys.sorted() }
    }

    /// Tests only: the ticks of the events still in the output collector, one entry per event.
    func emittedEventTicksForTesting() -> [Int64] {
        outputCollector.emittedEvents.map(\.tickId).sorted()
    }


    /// The empty-room destroy timer, if one is armed (tests only): awaiting its value waits for
    /// the timer and the destruction it starts, or returns at once once it was cancelled.
    func destroyTimerForTesting() -> Task<Void, Never>? {
        if let liveTurns {
            // A read: `forwardSync` binds, and like the actor accessor it initializes nothing.
            return forwardSync(to: liveTurns) { core in
                core.store.withSide { $0.destroyTicket?.installedTask }
            }
        }
        return turnSide.destroyTicket?.installedTask
    }

    /// Whether the tick loop has been started (tests only).
    func hasTickLoopForTesting() -> Bool {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.hasLoopsForTesting().tick } }
        return tickTask != nil
    }

    /// Whether the sync loop has been started (tests only).
    func hasSyncLoopForTesting() -> Bool {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.hasLoopsForTesting().sync } }
        return syncTask != nil
    }

    /// Installs `inTurnYieldForTesting` (tests only).
    func setInTurnYieldForTesting(_ enabled: Bool) {
        // Actor-only: the actor's tick turn reads it (Review r3 on #1074).
        precondition(liveTurns == nil, "setInTurnYieldForTesting sets the actor path's tick turn flag")
        inTurnYieldForTesting = enabled
    }

    /// Tests only: runs `body` as a job on this keeper's executor.
    func runIsolatedForTesting(_ body: @Sendable () -> Void) {
        body()
    }

    /// Whether a sync is folded into the next tick turn (tests only).
    var inTurnSyncDueForTesting: Bool { modelCounter("inTurnSyncDueForTesting", refused: false) { $0.inTurnSyncDue } }

    /// Tests only: the cadence diagnostics in one call, without copying the state (a sampler's
    /// probe on the keeper's executor stays small).
    func cadenceCountersForTesting() -> (deferredTurns: Int, foldedSyncs: Int, overdueFoldedSyncs: Int, lateFoldedSyncs: Int, ticksStarted: Int64) {
        modelCounter("cadenceCountersForTesting", refused: (0, 0, 0, 0, 0)) {
            ($0.inTurnDeferredTurns, $0.foldedSyncs, $0.overdueFoldedSyncs, $0.lateFoldedSyncs, $0.nextTickId)
        }
    }

    /// Tests only: the sequences of the queued inputs, in queue order.
    func pendingItemSequencesForTesting() -> [Int64] {
        modelCounter("pendingItemSequencesForTesting", refused: []) { $0.pendingItems.map(\.sequence) }
    }

    /// Tests only: see `KeeperLifecycleFlagsForTesting`.
    func lifecycleFlagsForTesting() -> KeeperLifecycleFlagsForTesting {
        // The core path reads the core's model and loop driver (Review r1 on #1074).
        let tickLoopConfigured = liveTurns.map { core in forwardSync(to: core) { $0.tickLoopConfiguredAt != nil } } ?? (actorTickLoopConfiguredAt != nil)
        let hasBoundRequester = boundRequester.object != nil
        return modelOrTrap("lifecycleFlagsForTesting") { m in
            KeeperLifecycleFlagsForTesting(
                didInitialize: m.didInitialize,
                initializationApplied: m.initializationApplied,
                initializationFailed: m.initializationFailure != nil,
                destroyHandlersStarted: m.destroyHandlersStarted,
                destructionFinished: m.destructionFinished,
                pendingInputs: m.pendingItems.count,
                tickLoopConfigured: tickLoopConfigured,
                hasBoundRequester: hasBoundRequester
            )
        }
    }

    /// Tests only: the queued inputs, in queue order (#700 K1a: whether each holds its bytes).
    func pendingItemsForTesting() -> [KeeperPendingItem] {
        modelCounter("pendingItemsForTesting", refused: []) { $0.pendingItems }
    }

    /// Tests only: how many input-turn outcomes are kept for callers (`inputTurnResults`).
    func inputTurnResultCountForTesting() -> Int {
        modelCounter("inputTurnResultCountForTesting", refused: 0) { $0.inputTurnResults.count }
    }

    /// Whether this keeper runs its sync phases in its turns (tests and diagnostics).
    public func isUsingInTurnSync() -> Bool {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.isUsingInTurnSync() } }
        return syncsInTurn
    }

    // MARK: Debug freeze state (see `debugFreeze(generation:timeout:)`)

    /// `debugFreeze` callers waiting for the drain, by waiter ID (resumed on drain, release or deadline).


    /// Initializes a new LandKeeper with the given definition and initial state.
    ///
    /// - Parameters:
    ///   - definition: The Land definition containing all handlers and configuration.
    ///   - initialState: The initial state of the Land.
    ///   - enableLoopPhaseOffset: Delay the first tick and the first sync by a per-land offset in
    ///     `[0, min(interval, 100 ms))` (`LandLoopPhase`), keeping the period, so lands created together do not
    ///     run their loops in phase. Defaults to on unless
    ///     `LAND_LOOP_PHASE_OFFSET` is false.
    ///   - landID: The land instance ID (e.g. "counter:550e8400-..."), when known at creation.
    ///     Set before the eager initialization can start, so OnInitialize, the default RNG seed
    ///     and the loop phase offset all use the instance ID instead of the land type. Without
    ///     it, they use the land type. There is no setter: the init starts the initialization
    ///     eagerly, so an ID set later would race with it (#593).
    ///   - transport: Optional transport interface for sending events and syncing state.
    ///                If not provided, a live keeper still runs its turns and records their
    ///                outputs, but delivers none. On a live keeper a transport that can't run the
    ///                sync phase in turn for it stops the process, as `setTransport(_:)` does; a
    ///                `TransportAdapter` needs the keeper first, so attach it with
    ///                `setTransport(_:)`.
    ///   - logger: Optional logger instance. If not provided, a default logger will be created.
    public init(
        definition: LandDefinition<State>,
        initialState: State,
        services: LandServices = LandServices(),
        enableLiveStateHashRecording: Bool = false,
        autoStartLoops: Bool = true,
        enableLoopPhaseOffset: Bool = LandLoopPhase.isEnabled(),
        landID: String? = nil,
        transport: LandKeeperTransport? = nil,
        logger: Logger? = nil
    ) {
        self.init(
            building: definition,
            resolverServices: nil,
            initialState: initialState,
            mode: .live,
            reevaluationSource: nil,
            payloadDecoders: .jsonOnly,
            reevaluationSink: nil,
            services: services,
            enableLiveStateHashRecording: enableLiveStateHashRecording,
            autoStartLoops: autoStartLoops,
            enableLoopPhaseOffset: enableLoopPhaseOffset,
            landID: landID,
            transport: transport,
            logger: logger
        )
    }

    /// A re-evaluation keeper, the shape the replay runner builds (`ReevaluationEngine`,
    /// `ReevaluationRunnerImpl`): it replays `source` through the land's handlers and writes its
    /// outputs to `sink`. `source` is optional for tests only: the runner always passes one, and
    /// a keeper with none replays nothing (a test of what a re-evaluation keeper refuses). It has no transport and runs no loops; the runner steps it. Only the
    /// runner builds one (K2-3, decision A), so a test of replay builds this shape and nothing
    /// a production replay can't reach.
    package init(
        reevaluating definition: LandDefinition<State>,
        initialState: State,
        source: (any ReevaluationSource)?,
        payloadDecoders: RecordPayloadDecoders = .jsonOnly,
        sink: (any ReevaluationSink)? = nil,
        services: LandServices = LandServices(),
        landID: String? = nil,
        logger: Logger? = nil
    ) {
        self.init(
            building: definition,
            resolverServices: nil,
            initialState: initialState,
            mode: .reevaluation,
            reevaluationSource: source,
            payloadDecoders: payloadDecoders,
            reevaluationSink: sink,
            services: services,
            enableLiveStateHashRecording: false,
            autoStartLoops: false,
            enableLoopPhaseOffset: LandLoopPhase.isEnabled(),
            landID: landID,
            transport: nil,
            logger: logger
        )
    }

    /// A live keeper for a land that declares services (`Land(_:using:services:)`, #769 §3.4):
    /// its resolvers get `resolverServices`. A keeper built from such a land's `.definition` with
    /// `init(definition:…)` has no services value, and fails its initialization with the
    /// registration error.
    public init<Services: Sendable>(
        land: TypedLand<State, Services>,
        resolverServices: Services,
        initialState: State,
        services: LandServices = LandServices(),
        enableLiveStateHashRecording: Bool = false,
        autoStartLoops: Bool = true,
        enableLoopPhaseOffset: Bool = LandLoopPhase.isEnabled(),
        landID: String? = nil,
        transport: LandKeeperTransport? = nil,
        logger: Logger? = nil
    ) {
        self.init(
            building: land.definition,
            resolverServices: resolverServices,
            initialState: initialState,
            mode: .live,
            reevaluationSource: nil,
            payloadDecoders: .jsonOnly,
            reevaluationSink: nil,
            services: services,
            enableLiveStateHashRecording: enableLiveStateHashRecording,
            autoStartLoops: autoStartLoops,
            enableLoopPhaseOffset: enableLoopPhaseOffset,
            landID: landID,
            transport: transport,
            logger: logger
        )
    }

    /// A live keeper whose land's services value comes from the caller's factory (`LandManager`):
    /// `resolverServices` is that value, or nil when the factory gave none.
    package init(
        definition: LandDefinition<State>,
        resolverServices: (any Sendable)?,
        initialState: State,
        services: LandServices = LandServices(),
        enableLiveStateHashRecording: Bool = false,
        autoStartLoops: Bool = true,
        enableLoopPhaseOffset: Bool = LandLoopPhase.isEnabled(),
        landID: String? = nil,
        transport: LandKeeperTransport? = nil,
        logger: Logger? = nil
    ) {
        self.init(
            building: definition,
            resolverServices: resolverServices,
            initialState: initialState,
            mode: .live,
            reevaluationSource: nil,
            payloadDecoders: .jsonOnly,
            reevaluationSink: nil,
            services: services,
            enableLiveStateHashRecording: enableLiveStateHashRecording,
            autoStartLoops: autoStartLoops,
            enableLoopPhaseOffset: enableLoopPhaseOffset,
            landID: landID,
            transport: transport,
            logger: logger
        )
    }

    /// A live keeper whose initialization the caller starts: no eager start, loops off. For the
    /// keeper's test harness alone (`KeeperTestHarness`, #1136), which attaches its seams first
    /// and then starts and awaits `initialize()` itself. `KeeperCensusTests` pins the harness as
    /// this entry's one caller in Sources: any other would be a production path that builds a
    /// land without its eager initialization. `optOut` makes any reference to the entry name
    /// its type, even a typed `.init` without labels, so the census sees every use.
    /// `recording`: a live record, as `enableLiveStateHashRecording`. `transport`: attached at
    /// construction, before the initialization the harness starts (#1319 H1).
    package init(
        withoutEagerInitialization definition: LandDefinition<State>,
        optOut: KeeperEagerInitializationOptOut,
        initialState: State,
        services: LandServices = LandServices(),
        landID: String? = nil,
        recording: Bool = false,
        transport: LandKeeperTransport? = nil
    ) {
        self.init(
            building: definition,
            resolverServices: nil,
            initialState: initialState,
            mode: .live,
            reevaluationSource: nil,
            payloadDecoders: .jsonOnly,
            reevaluationSink: nil,
            services: services,
            enableLiveStateHashRecording: recording,
            autoStartLoops: false,
            enableLoopPhaseOffset: false,
            landID: landID,
            transport: transport,
            logger: nil,
            startsInitialization: false
        )
    }

    /// Tests only (#954 F, Review r0 on #1260): a live keeper with flow definitions, which no
    /// production land declares until the join's flow (5b-2). Loops off; the initialization
    /// starts eagerly, as on the live inits.
    init(
        flowTesting definition: LandDefinition<State>,
        initialState: State,
        flowDefinitions: [FlowDefinition<KeeperModel>]
    ) {
        self.init(
            building: definition,
            resolverServices: nil,
            initialState: initialState,
            mode: .live,
            reevaluationSource: nil,
            payloadDecoders: .jsonOnly,
            reevaluationSink: nil,
            services: LandServices(),
            enableLiveStateHashRecording: false,
            autoStartLoops: false,
            enableLoopPhaseOffset: false,
            landID: nil,
            transport: nil,
            logger: nil,
            flowDefinitions: flowDefinitions
        )
    }

    /// The designated init, private (K2-3, decision A): a live keeper comes from the live inits
    /// above, a re-evaluation keeper only from `init(reevaluating:…)`, the runner's shape with no
    /// transport and no loops. So no keeper reaches the actor body's live-shaped members a
    /// re-evaluation keeper still compiles (the plan's Appendix A (b3)); #612 deletes them.
    private init(
        building definition: LandDefinition<State>,
        resolverServices: (any Sendable)?,
        initialState: State,
        mode: LandMode,
        reevaluationSource: (any ReevaluationSource)?,
        payloadDecoders: RecordPayloadDecoders,
        reevaluationSink: (any ReevaluationSink)?,
        services: LandServices,
        enableLiveStateHashRecording: Bool,
        autoStartLoops: Bool,
        enableLoopPhaseOffset: Bool,
        landID: String?,
        transport: LandKeeperTransport?,
        logger: Logger?,
        startsInitialization: Bool = true,
        flowDefinitions: [FlowDefinition<KeeperModel>] = []
    ) {
        precondition(mode == .live || (transport == nil && !autoStartLoops),
                     "LandKeeper: a re-evaluation keeper has no transport and runs no loops (K2-3, decision A)")

        // The land's generator starts from a caller-registered service's seed (replay registers
        // the recorded one), else from the instance ID when known, else from definition.id. The
        // service itself is removed: only its seed is used, and contexts get the land's
        // generator per handler call.
        let rngSeed = services.get(DeterministicRngService.self)?.seed
            ?? DeterministicSeed.fromLandID(landID ?? definition.id)
        self.model = KeeperModel(state: initialState, landRandom: DeterministicRng(seed: rngSeed))
        self.model.sequence.checksOverflow = mode == .reevaluation
        var resolvedServices = services.removing(DeterministicRngService.self)
        // A replaying keeper never calls a sink (#855): the land's own bag is filtered once here,
        // and an override's or a player's bag where a context merges them (`makeContext`).
        if mode == .reevaluation { resolvedServices = resolvedServices.removingSinks() }

        self.transport = transport
        if transport != nil { model.hasHeldTransport = true }
        self.model.transportRecordsFolds = transport?.recordsInTurnSyncFolds ?? false
        let resolvedLogger = logger ?? createColoredLogger(
            loggerIdentifier: "com.swiftstatetree.runtime",
            scope: "LandKeeper"
        )
        let keeperReference = KeeperReference()
        let drainHandle = KeeperDrainHandle()
        self.drainHandle = drainHandle
        let lateStepOutputs = LateStepOutputCounter()
        self.lateStepOutputs = lateStepOutputs
        let destroyHandlerOutputsDropped = LateStepOutputCounter()
        self.destroyHandlerOutputsDropped = destroyHandlerOutputsDropped
        let readOnlyHandlerOutputsDropped = LateStepOutputCounter()
        self.readOnlyHandlerOutputsDropped = readOnlyHandlerOutputsDropped
        let boundRequester = KeeperBoundRequester()
        self.boundRequester = boundRequester
        let abandonmentCounter = LandAbandonmentCounter()
        self.abandonmentCounter = abandonmentCounter
        let replayFields = mode == .reevaluation ? ReplayFields(reevaluationSink: reevaluationSink) : nil
        // D17: the side's replay fields exist exactly on a re-evaluation keeper. A precondition,
        // not an assert: the writes' `replay!` rely on it in release builds too.
        precondition((replayFields != nil) == (mode == .reevaluation), "replay fields on a live keeper, or none on a re-evaluation one")
        self.turnSide = KeeperTurnSide(
            submissions: recorderSubmissions,
            keeperReference: keeperReference,
            drainHandle: drainHandle,
            lateStepOutputs: lateStepOutputs,
            destroyHandlerOutputsDropped: destroyHandlerOutputsDropped,
            readOnlyHandlerOutputsDropped: readOnlyHandlerOutputsDropped,
            boundRequester: boundRequester,
            abandonmentCounter: abandonmentCounter,
            serverInputs: ServerInputSubmitter { [weak keeperReference] input in
                guard let keeper = keeperReference?.keeper as? LandKeeper<State> else { return .refused(.draining) }
                return await keeper.submitServerInputErased(input)
            },
            collector: outputCollector,
            sequenceLease: KeeperSequenceLease(),
            drainFlag: drainFlag,
            transportFailure: pendingTransportFailure,
            transport: transport,
            replay: replayFields
        )

        // Initialize recorder if in live mode AND recording is enabled
        // This prevents unnecessary recorder creation in load tests or when recording is not needed
        var reevaluationRecorder: ReevaluationRecorder?
        if mode == .live && enableLiveStateHashRecording {
            // The record carries the land's schema fingerprint (#521 D15), cached on the
            // definition value: a land whose factory returns the registered value (NIOLandHost's)
            // reads what registration computed, and a factory that builds a definition per land
            // computes it here, once per land, at creation. A keeper whose definition has none
            // records without it, and its record is refused at replay.
            let schemaFingerprint: String?
            do {
                schemaFingerprint = try ReevaluationSchemaFingerprint.cached(for: definition)
            } catch {
                schemaFingerprint = nil
                resolvedLogger.warning(
                    "The land has no record schema fingerprint; its record won't replay",
                    metadata: ["landDefinitionID": .string(definition.id), "error": .string("\(error)")]
                )
            }
            let recorder = ReevaluationRecorder(flushInterval: 60, schemaFingerprint: schemaFingerprint)
            reevaluationRecorder = recorder

            // Register recorder service
            resolvedServices.register(
                ReevaluationRecorderService(recorder: recorder, submissions: recorderSubmissions),
                as: ReevaluationRecorderService.self
            )
        }
        self.definition = definition
        self.behavior = KeeperBehavior(
            ops: LandOps(definition),
            config: KeeperConfig(
                autoStartLoops: autoStartLoops,
                // Live lands only: re-evaluation replays recorded ticks, its timing is not live load.
                enableLoopPhaseOffset: (mode == .live) ? enableLoopPhaseOffset : false,
                enableLiveStateHashRecording: (mode == .live) ? enableLiveStateHashRecording : false,
                mode: mode,
                actualLandID: landID,
                landRandomSeed: rngSeed
            ),
            services: resolvedServices,
            // A land without services gets `NoServices()`: its resolvers depend on it (#769).
            resolverServices: resolverServices ?? (definition.servicesType == nil ? NoServices() : nil),
            payloadDecoders: payloadDecoders,
            logger: resolvedLogger,
            reevaluationRecorder: reevaluationRecorder,
            reentrySentinel: KeeperReentrySentinel(),
            entryNotices: KeeperEntryNoticeSlot(),
            flowDefinitions: flowDefinitions
        )

        // Initialize source if in re-evaluation mode
        if mode == .reevaluation {
            self.turnSide.replay!.reevaluationSource = reevaluationSource
        }

        // Execute OnInitialize handler and then start tick/sync loops.
        // Initialization is performed lazily (first entry point call) to avoid escaping self in init.

        // The core path (4d-5 step 3a): the core takes the model and a side built from this
        // keeper's (the shared boxes: drain flag, collector, mailbox; its own gate box), and
        // borrows this keeper's executor host. It holds the keeper weakly, filled once `self`
        // exists.
        // Every live keeper is built on the core (K2-3).
        if mode == .live {
            // The core's own side, built as the differential's twin builds it: a fresh keeper
            // reference (a failure in a core step must not stage the keeper's actor-path
            // teardown, which would hold the keeper), its own drain handle and gate box. It
            // shares the boxes the keeper's nonisolated reads answer from: the drain flag, the
            // failure mailbox, the bound requester, the output counters and the abandonment
            // counter. A body's server inputs reach the core through a weak reference, filled
            // once the core exists (PR B, B5).
            // The transport moves to the core's side, whose drain detaches it (M10). Kept on the
            // keeper too, the keeper would hold it after that detach: the adapter holds the
            // keeper, so the two would never be released (Review S1 on #1017).
            let coreReference = LiveLandTurnsReference()
            var coreSide = KeeperTurnSide(
                submissions: recorderSubmissions,
                keeperReference: KeeperReference(),
                drainHandle: KeeperDrainHandle(),
                lateStepOutputs: lateStepOutputs,
                destroyHandlerOutputsDropped: destroyHandlerOutputsDropped,
                readOnlyHandlerOutputsDropped: readOnlyHandlerOutputsDropped,
                boundRequester: boundRequester,
                abandonmentCounter: abandonmentCounter,
                // The box is held strongly (nothing else holds it); it holds the core weakly.
                serverInputs: ServerInputSubmitter { [coreReference] input in
                    guard let core = coreReference.core else { return .refused(.draining) }
                    return await core.submitServerInput(input)
                },
                collector: outputCollector,
                sequenceLease: KeeperSequenceLease(),
                drainFlag: drainFlag,
                transportFailure: pendingTransportFailure,
                transport: transport
            )
            // The empty-room timer reports to the core (the side's keeper reference stays empty),
            // reached through a weak reference filled once the core exists.
            coreSide.destroyTimerTarget = { [coreReference] ticket in
                guard let core = coreReference.core else { return }
                await core.destroyTimerFired(ticket)
            }
            self.transport = nil
            self.turnSide.attachedTransport = nil
            let store = KeeperSideStore(side: coreSide)
            var coreBehavior = behavior
            coreBehavior.sideStore = store
            coreBehavior.flowReads = KeeperFlowReads(drainFlag: drainFlag, transportFailure: pendingTransportFailure)
            coreBehavior.joinPath = KeeperJoinPath.current
            if coreBehavior.joinPath == .flow {
                // Built from the behavior with its store and reads set (plan rev 0.5.8): the link
                // bodies capture this copy.
                coreBehavior.joinFlowIndex = coreBehavior.flowDefinitions.count
                coreBehavior.flowDefinitions.append(KeeperModel.joinFlowDefinition(coreBehavior))
                coreBehavior.joinLandEndAnswers = KeeperJoinLandEndAnswers(coreBehavior.flowDefinitions[coreBehavior.joinFlowIndex!], isTickless: coreBehavior.isTickless)
            }
            // A join's input turn takes a record number only when it will be OnJoin's (#954
            // 5b-2b, case 12): a land without OnJoin records nothing for a join, as on `.drive`.
            self.model.joinInputTurnTakesSequence = coreBehavior.ops.onJoin != nil && coreBehavior.config.mode != .reevaluation
            let liveTurns = LiveLandTurns(owned: model, behavior: coreBehavior, store: store, executorHost: executorHost)
            coreReference.core = liveTurns
            self.liveTurns = liveTurns
        } else {
            self.liveTurns = nil
        }
        liveTurns?.ownerBox.keeper = self

        // The bodies' staged starts reach the keeper through the side (D14), weakly: the
        // reference box the side was built with, set once here.
        keeperReference.keeper = self

        // Before OnInitialize can run: a refused transport stops the process here (#546 L2d).
        Self.refuseTransportWithoutInTurnPhase(transport, mode: mode, landID: landID ?? definition.id, keeper: self)

        // Kick off initialization eagerly to preserve existing semantics:
        // - OnInitialize runs when Land is created
        // - Tick/sync loops start automatically when configured
        // A failed initialization (#104) tears the land down itself; its callers get the error.
        // Tests that copy a model before its initialization defer it (`LandKeeperTesting`).
        if LandKeeperTesting.defersInitialization { return }
        // The test harness's entry (`init(withoutEagerInitialization:)`) starts it itself.
        guard startsInitialization else { return }
        if let liveTurns {
            // The core path's eager start, weak as the actor path's `[weak self]`: the keeper holds
            // its core, so a keeper dropped before this runs initializes nothing (Review r2 on
            // #1037).
            Task { [weak liveTurns] in await liveTurns?.startOwned() }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            try? await self.ensureInitialized()
        }
    }

    /// Waits until OnInitialize has run (re-evaluation: before the first tick is stepped).
    /// Waits for the initialization (re-evaluation). A failed one is not reported here: re-
    /// evaluation replays recorded resolver outputs, so its initialization has no deadline.
    package func awaitInitialization() async {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return await liveTurns.awaitInitialization() }
        try? await ensureInitialized()
    }

    /// Waits for the initialization and throws its `LandInitializationError` if it failed (#104).
    /// `SwiftStateTreeTesting`'s determinism check uses it, so a land whose OnInitialize fails
    /// fails the check instead of comparing its initial state (#854).
    package func initialize() async throws {
        // The core path: the core's initialization wait, which throws its failure.
        if let liveTurns { await liveTurns.startOwned(); return try await liveTurns.ensureInitialized() }
        try await ensureInitialized()
    }


    /// Tests: how many calls have waited on a running initialization, and the tests waiting for
    /// a count (`waitForInitializationWaitersForTesting`).
    var initializationWaits = 0
    var initializationWaitWatchers: [(id: UUID, count: Int, continuation: CheckedContinuation<Void, Never>)] = []


    /// Tests: returns once `count` calls have waited on a running initialization, so a test can
    /// end the initialization with its waiters in place (#593). Also returns when the
    /// initialization ends first or the waiting task is cancelled, so a wrong count fails its
    /// test instead of hanging it (#447). True when `count` calls waited.
    /// `registered` runs once the watcher is in place, so a test can cancel a registered one.
    /// On the core path the count is the core's: each `.awaitInitialized` and each stop that
    /// parks behind a started initialization (Review r2 on #1074). One difference remains: under
    /// `defersInitialization`, the actor doesn't count the entry that starts the initialization,
    /// while the core counts that entry's `.awaitInitialized` if it parks, and a first
    /// `forceShutdown`'s `.shutdown`, which starts the initialization and then parks counted.
    package func waitForInitializationWaitersForTesting(
        _ count: Int,
        registered: (@Sendable () -> Void)? = nil
    ) async -> Bool {
        if let liveTurns {
            // The core counts its own parked initialization waiters (`.awaitTest(.waitCount)`). The
            // watcher's own registration seam is the actor's: a crash on the core, not a skip.
            precondition(registered == nil, "waitForInitializationWaitersForTesting(registered:) watches the actor's watcher table")
            await liveTurns.waitForWaitCountForTesting(.initialization, atLeast: count)
            return initializationWaitsForTesting() >= count
        }
        if initializationWaits >= count { return true }
        if model.didInitialize { return false }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                initializationWaitWatchers.append((id: id, count: count, continuation: continuation))
                registered?()
            }
        } onCancel: {
            Task { await self.cancelInitializationWaitWatcher(id) }
        }
        return initializationWaits >= count
    }

    /// Tests: how many calls have waited on a running initialization so far.
    package func initializationWaitsForTesting() -> Int {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.waitArrivalsForTesting().initialization } }
        return initializationWaits
    }

    private func cancelInitializationWaitWatcher(_ id: UUID) {
        resumeInitializationWaitWatchers { $0.id == id }
    }

    /// `ensureInitialized` for a join: a failed initialization is a retryable
    /// `JoinError.landShuttingDown` (JOIN_DENIED, "retry the join"), as for a land closing. The
    /// land is being torn down, so a retry gets a new one.
    private func ensureInitializedForJoin() async throws {
        do {
            try await ensureInitialized()
        } catch {
            throw JoinError.landShuttingDown
        }
    }




    /// The tick and sync loops, once OnInitialize has completed. Synchronous: `initializeDone`
    /// follows with no await between (#700 K2-1b).
    func configureLoops() {
        let tickInterval = definition.lifetimeHandlers.tickInterval
        let syncInterval = definition.lifetimeHandlers.syncInterval

        // Start tick loop if configured
        if let interval = tickInterval,
           definition.lifetimeHandlers.tickHandler != nil
        {
            configureTickLoop(interval: interval)
        }

        // Start sync loop: use configured interval, or fallback to tick interval if not configured
        let effectiveSyncInterval: Duration?
        if let sync = syncInterval {
            effectiveSyncInterval = sync
        } else if let tick = tickInterval {
            // Auto-configure sync to match tick interval if sync is not explicitly set
            effectiveSyncInterval = tick
            behavior.logger.warning(
                "⚠️ Sync interval not configured for land '\(definition.id)'. Auto-configuring sync to match tick interval (\(tick)). Consider explicitly setting StateSync(every:) in Lifetime block for better control.",
                metadata: [
                    "landID": .string(definition.id),
                    "tickInterval": .string("\(tick)"),
                    "autoSyncInterval": .string("\(tick)"),
                ]
            )
        } else {
            effectiveSyncInterval = nil
        }

        if let interval = effectiveSyncInterval {
            configureSyncLoop(interval: interval)
        }
    }

    /// Returns the current state snapshot.
    ///
    /// This is a read-only view of the state. Mutations should be done through action/event handlers.
    public func currentState() -> State {
        // The core path (4d-5 step 3b): the facade twin answers.
        // The one cast at the edge (#1097 step 4): the keeper built the state from `State`. A
        // read refused during a step answers nil, and the facade's empty state.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.currentState() }.map { $0 as! State } ?? State() }
        return model.state as! State
    }

    /// `LandKeeperProtocol.stateSnapshot()`: the broadcast fields of `currentState()`'s state. A
    /// read refused during a step throws, where `currentState()` answers the empty state.
    public func stateSnapshot() throws -> StateSnapshot {
        let state: State
        if let liveTurns {
            guard let read = forwardSync(to: liveTurns, { $0.currentState() }) else { throw LandStateReadRefusal.duringStep }
            state = read as! State
        } else {
            state = model.state as! State
        }
        return try SyncEngine(for: State.self).extractBroadcastSnapshot(from: state, mode: .all)
    }

    /// `currentState()`, with where it was read and whether the sync stream is recorded, from
    /// the same job.
    package func currentStateLocated() -> (state: State, position: SyncReadPosition, recordsSyncStream: Bool) {
        if let liveTurns {
            let read = forwardSync(to: liveTurns) { $0.currentStateLocated() }
            return (read.state.map { $0 as! State } ?? State(), read.position, read.recordsSyncStream)
        }
        return (model.state as! State, model.syncReadPosition(behavior, turnSide), recordsSyncStream)
    }

    /// Whether this keeper syncs the land periodically on its own: its loops auto-start and either
    /// the tick loop is configured (`tickInterval` and `tickHandler`) or a sync loop runs (an explicit
    /// `syncInterval`, or the tick interval as fallback). Mirrors the loop setup in
    /// `performInitialization`. When `false`, the land syncs only when someone requests it.
    public nonisolated var hasPeriodicSync: Bool { behavior.hasPeriodicSync }

    /// The player's entry as the keeper's joins left it: its client and its last session, or
    /// nil when the player has no entry. The realtime adapter's `registerSession` reads it to
    /// refuse a registration whose session the entry doesn't name (#531), by the rule of
    /// `rejectSenderIfSuperseded`, and binds the session's input to the entry's `generation`
    /// (#1055). A synchronous read: the adapter shares this executor, so the read and its bind
    /// are one segment. The core forward (`forwardSync`, `assumeIsolated`) keeps it synchronous;
    /// it must stay so.
    package func entrySession(for playerID: PlayerID) -> (clientID: ClientID?, sessionID: SessionID?, generation: Epoch)? {
        if let liveTurns {
            let entry = forwardSync(to: liveTurns) { $0.entrySession(for: playerID) }
            return entry.map { (clientID: $0.clientID, sessionID: $0.sessionID, generation: $0.generation) }
        }
        return model.players[playerID].map { (clientID: $0.clientID, sessionID: $0.lastSessionID, generation: $0.generation) }
    }

    /// `AdapterKeeperPort.installEntryNoticeSink`: an adapter's init installs its sink only into
    /// an empty slot (Review on #1269: building an adapter never disables the bound one). False:
    /// the sink stays unbound until a binding change binds its adapter.
    package nonisolated func installEntryNoticeSink(_ sink: KeeperEntryNoticeSink) -> Bool {
        behavior.entryNotices.installIfEmpty(sink)
    }

    /// How many binding changes replaced another adapter's entry notice sink.
    package nonisolated var entryNoticeSinkReplacements: Int { behavior.entryNotices.replacements }

    /// The player's entry, as `entrySession(for:)`, and the last entry generation issued in the
    /// land, from one synchronous read (#546 row c: an absent entry binds only while the adapter
    /// knows no entry of the player above it).
    package func entryRead(for playerID: PlayerID) -> KeeperEntryRead {
        if let liveTurns {
            let read = forwardSync(to: liveTurns) { $0.entryRead(for: playerID) }
            return KeeperEntryRead(
                entry: read.entry.map { (clientID: $0.clientID, sessionID: $0.sessionID, generation: $0.generation) },
                lastIssued: read.lastIssued
            )
        }
        return KeeperEntryRead(
            entry: model.players[playerID].map { (clientID: $0.clientID, sessionID: $0.lastSessionID, generation: $0.generation) },
            lastIssued: model.entryGenerations.lastIssued
        )
    }

    /// Returns the current number of players in the land.
    ///
    /// This counts unique players (not connections), as a player can have multiple connections.
    public func playerCount() -> Int {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.playerCount() } }
        return model.players.count
    }

    /// Get the ReevaluationRecorder instance (for testing/debugging).
    /// Returns nil if not in live mode or recorder is not available.
    public func getReevaluationRecorder() -> ReevaluationRecorder? {
        reevaluationRecorder
    }

    /// Get the current LandMode (for testing/debugging).
    package func getMode() -> LandMode {
        behavior.config.mode
    }

    deinit {
        tickTask?.cancel()
        syncTask?.cancel()
        turnSide.destroyTicket?.cancel()
    }

    // MARK: - Debug Freeze

    /// Pause the land for a debug state check and wait until in-flight work has finished.
    ///
    /// While frozen:
    /// - no tick body and no sync-loop body starts;
    /// - in tickless lands, `handleActionEnvelope` and `handleClientEvent` wait until the freeze
    ///   is released (in tick lands they only queue, and ticks do not run);
    /// - joins and leaves still run (callers detect them separately);
    /// - server inputs are accepted with their sequence and held until the resume. In a
    ///   tickless land a join or leave during the freeze is applied before a held server input
    ///   with a lower sequence; the record keeps the applied order, and replay follows it.
    ///
    /// The freeze belongs to `generation` (the caller's, increasing per freeze). A generation that
    /// was already released does not freeze again, so a late call cannot re-pause the land.
    ///
    /// - Returns: `true` once tick bodies and tickless input processing that were already running
    ///   (including their resolvers) have finished; `false` when `timeout` passes first, the
    ///   generation is released meanwhile, or the land failed, is draining or a forced shutdown was
    ///   called (#730: even if the work finished; `debugDrain` says which). A land that is already
    ///   closing (failed, draining, a failed initialization, or a forced shutdown called) isn't
    ///   frozen: the call returns false at once and changes nothing. Otherwise the land stays
    ///   frozen until `debugResume(generation:)` either way. Debug tooling only; the transport layer owns
    ///   reference counting.
    public func debugFreeze(generation: UInt64, timeout: Duration) async -> Bool {
        // The core path reaches the core through `debugDrain`'s forward.
        return await debugDrain(generation: generation, timeout: timeout) == .drained
    }

    /// `debugFreeze(generation:timeout:)` with how the drain ended (#730): `.drained` where that
    /// returns true; otherwise `.timedOut`, `.released`, or `.closed` when the land failed, is
    /// draining, or a forced shutdown has committed to stop it, before or during this drain
    /// (closed comes first, `KeeperModel.debugDrainOutcome`).
    package func debugDrain(generation: UInt64, timeout: Duration) async -> DebugDrainOutcome {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.bindOwned(); return await liveTurns.debugDrain(generation: generation, timeout: timeout) }
        // A closing land isn't frozen again: refused before any state changes (Review r1 on #987).
        if let closed = model.debugDrainClosed(failure: failure, draining: isDraining) { return closed }
        guard generation > model.debugReleasedGeneration else { return debugDrainAnswer(.released) }
        model.debugFrozen = true
        model.debugActiveGeneration = generation
        // A pending fold's tick turn doesn't run while frozen; reported after the resume, the
        // freeze would count as tick lateness (#232). The next sync iteration folds again.
        pendingFold = nil

        // This generation is in effect: with no work in flight it has drained.
        guard model.debugInFlightWork > 0 else { return debugDrainAnswer(.drained) }
        guard timeout > .zero else { return debugDrainAnswer(.timedOut) }
        model.debugNextWaiterID &+= 1
        let waiterID = model.debugNextWaiterID
        let timer = Task { [weak self, holds] in
            try? await safeTaskSleep(for: timeout)
            guard !Task.isCancelled else { return }
            await holds.at(.drainTimerFired)
            await self?.debugWakeDrainWaiter(waiterID)
        }
        // One wait: the resolver that ends it (the work's end, the deadline, the resume, the
        // stop's end of the freeze) decides the answer in its own segment, and this resumes with
        // it, whatever ran on the keeper since.
        let decided = await withCheckedContinuation { (continuation: CheckedContinuation<DebugDrainOutcome?, Never>) in
            turnSide.debugDrainWaiters[waiterID] = DebugDrainWaiter(generation: generation, continuation: continuation)
            freezeRegistrationsForTesting += 1
            let registered = freezeRegistrationsForTesting
            let ready = freezeWaitWatchersForTesting.filter { $0.value.count <= registered }
            ready.keys.forEach { freezeWaitWatchersForTesting[$0] = nil }
            ready.values.forEach { $0.continuation.resume(returning: true) }
        }
        timer.cancel()
        await holds.at(.drainWoken)
        // A drain waiter carries its generation, so every resolver decides an answer for it;
        // nil is only for the tests' waiters without one (`waitForInFlightWorkForTesting`).
        guard let decided else { preconditionFailure("a drain waiter was resumed without an answer") }
        return decided
    }

    /// The drain's answer, read in the answering segment: the shared closed-first rule.
    private func debugDrainAnswer(_ base: DebugDrainOutcome) -> DebugDrainOutcome {
        model.debugDrainOutcome(base, failure: failure, draining: isDraining)
    }

    /// Release the freeze of `generation`: held tickless inputs continue and ticks start again.
    /// A stale generation (not the one in effect) only marks that generation released.
    public func debugResume(generation: UInt64) {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.debugResume(generation: generation) } }
        model.debugReleasedGeneration = max(model.debugReleasedGeneration, generation)
        guard model.debugActiveGeneration == generation else { return }
        model.debugActiveGeneration = nil
        model.debugFrozen = false
        let held = turnSide.debugHeldInputs
        turnSide.debugHeldInputs.removeAll()
        held.forEach { $0.resume() }
        // Every parked drain caller answers `.released` (or `.closed`), decided here.
        model.resumeDebugDrainWaiters(&turnSide) { _ in .released }
    }

    /// Whether a debug freeze is in effect.
    public func isDebugFrozen() -> Bool {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.isDebugFrozen() } }
        return model.debugFrozen
    }

    /// The most recent committed tick ID (-1 before the first tick).
    public func debugLastCommittedTickId() -> Int64 {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.debugLastCommittedTickId() } }
        return model.lastCommittedTickId
    }

    /// The debug freeze settle as a sync-only turn (#546 L2d-1): the fence, then the settle
    /// phase through `port`, in one synchronous segment.
    ///
    /// The fence, in order; a failing check returns without a phase or a state change: the land
    /// is live and neither failed nor drains (`.closed`), the deadline (`.timedOut`), the
    /// frozen generation (`.released`), `port` runs in-turn here, is this keeper's sync port (the
    /// attached transport or, never attached, its bound requester, as `acceptsSyncTurn`) and is a
    /// settle port (`.refused(.notCurrent)`).
    ///
    /// The settle's own bookkeeping, not a requested turn's: it doesn't consume the pending
    /// sync-only turn (which runs later, skips as frozen and leaves its sync to the resume),
    /// doesn't reset the sync cadence or the join state, and arms no follow-up (the resume and
    /// the adapter's kept-events check own those). A plan that throws ends the land in this turn,
    /// as does a callback into the keeper during the settle's port calls (`.failed`); a settle
    /// requested from such a callback is refused (#700 K1b-5a).
    package func settleTurn(via port: any LandKeeperTransport, fence: KeeperSettleFence) -> LandSettleTurnOutcome<State> {
        LandSettleTurnOutcome(coreSettleTurn(via: port, fence: fence))
    }

    /// `settleTurn(via:fence:)` with the state erased, for `AdapterKeeperPort`.
    package func settleTurnErased(via port: any LandKeeperTransport, fence: KeeperSettleFence) -> KeeperSettleTurnOutcome {
        FlowTripwire.userCode("LandKeeper.settleTurnErased")
        return coreSettleTurn(via: port, fence: fence)
    }

    private func coreSettleTurn(via port: any LandKeeperTransport, fence: KeeperSettleFence) -> KeeperSettleTurnOutcome {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.settleTurn(via: port, fence: fence) } }
        // A settle requested while a turn body runs (a callback during a port call) would nest a
        // second body: refused, changing nothing here, and the land ends (`noteReentry`).
        guard sentinel.bodyDepth == 0 else {
            noteReentry(through: "settleTurn")
            return .closed(failure)
        }
        return withTurn { m, side, outputs in
            m.settleBody(behavior, &side, &outputs, port: port, fence: fence)
        }
    }


    /// A drain caller's deadline: timed out with its generation in effect, else released (a
    /// newer freeze replaced it), decided in this segment, as the core's freeze timeout (`handleWaitEnded`).
    private func debugWakeDrainWaiter(_ waiterID: UInt64) {
        guard let waiter = turnSide.debugDrainWaiters.removeValue(forKey: waiterID) else { return }
        let base: DebugDrainOutcome = waiter.generation == model.debugActiveGeneration ? .timedOut : .released
        waiter.continuation.resume(returning: waiter.generation.map { _ in model.debugDrainOutcome(base, failure: failure, draining: isDraining) })
    }

    // MARK: - Player Lifecycle

    /// Joins `playerID` through the land's admission (CanJoin, `MaxPlayers`), as
    /// `join(session:clientID:sessionID:services:)` with a `PlayerSession` of that player ID (no
    /// device ID, not a guest, no metadata). A denial throws `JoinError.custom` with CanJoin's
    /// reason; a join past the player limit throws `JoinError.roomIsFull`. The player admitted is
    /// `playerID` (CanJoin allows or denies, #1309); a caller that needs the decision uses
    /// `join(session:clientID:sessionID:services:)`.
    ///
    /// On a tick land the join commits at the land's next tick (#954 5c). With the land's loops
    /// off (`autoStartLoops: false`), that tick comes only from `stepTickOnce()`: await the join
    /// through `stepTicks(until:maxTicks:)`, or step ticks concurrently, or it never returns.
    ///
    /// - Parameters:
    ///   - playerID: The player's unique identifier.
    ///   - clientID: The client instance identifier.
    ///   - sessionID: The session/connection identifier.
    ///   - services: Services to inject into the LandContext.
    public func join(
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices = LandServices()
    ) async throws {
        // The core path (4d-5 step 3a) reaches the core through `join(session:)`, then
        // `joinReportingAdmission`'s forward.
        // The server names the player: verified (#1097 step 6).
        let decision = try await join(
            session: PlayerSession(playerID: playerID.rawValue, isVerified: true),
            clientID: clientID,
            sessionID: sessionID,
            services: services
        )
        if case .deny(let reason) = decision { throw JoinError.custom(reason ?? "join denied") }
    }


    /// Handles a player joining the Land with session-based validation.
    ///
    /// This method supports the CanJoin handler for pre-validation before adding
    /// the player to the authoritative state.
    ///
    /// On a tick land the join commits at the land's next tick (#954 5c). With the land's loops
    /// off (`autoStartLoops: false`), that tick comes only from `stepTickOnce()`: await the join
    /// through `stepTicks(until:maxTicks:)`, or step ticks concurrently, or it never returns.
    ///
    /// - Parameters:
    ///   - session: The player session information.
    ///   - clientID: The client instance identifier.
    ///   - sessionID: The session/connection identifier.
    ///   - services: Services to inject into the LandContext.
    /// - Returns: JoinDecision indicating if the join was allowed or denied.
    /// - Throws: Errors from the CanJoin handler if join validation fails.
    public func join(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices
    ) async throws -> JoinDecision {
        // The core path reaches the core through `joinReportingAdmission`'s forward.
        return try await joinReportingAdmission(
            session: session,
            clientID: clientID,
            sessionID: sessionID,
            services: services,
            admitThroughTransport: false
        ).decision
    }

    /// `join(session:clientID:sessionID:services:)`, and, when `admitThroughTransport` and this
    /// keeper's turns run the sync phase in the turn (`syncsInTurn`), the transport's
    /// `admitJoiningSessionInStep` in the same step as the player's insert (or as its
    /// OnJoin input's append, for a first join with OnJoin). Off that path, or for a non-live
    /// keeper, nothing is admitted here (`admitted == false`).
    /// `joinReportingAdmission` as a handle (#1097, I1). Synchronous: the join's task exists
    /// when this returns, so its caller can record the handle before any await. The task
    /// fires the intake signal when the join publishes its arrival token, and on every return
    /// and throw, so `waitForIntake()` can't outlast the join.
    package nonisolated func makeJoin(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices,
        admitThroughTransport: Bool,
        routerAttempt: UInt64? = nil,
        attemptEnded: (@Sendable () -> Bool)? = nil,
        inserted: (@Sendable () -> Void)? = nil
    ) -> KeeperJoinHandle {
        let intake = KeeperJoinIntake()
        let task = Task {
            defer { intake.fire() }
            return try await self.joinReportingAdmission(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, intake: intake, routerAttempt: routerAttempt, attemptEnded: attemptEnded, inserted: inserted)
        }
        return KeeperJoinHandle(task: task, intake: intake)
    }

    package func joinReportingAdmission(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices,
        admitThroughTransport: Bool
    ) async throws -> KeeperJoinOutcome {
        try await joinReportingAdmission(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, intake: nil, attemptEnded: nil, inserted: nil)
    }

    func joinReportingAdmission(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices,
        admitThroughTransport: Bool,
        intake: KeeperJoinIntake?,
        routerAttempt: UInt64? = nil,
        attemptEnded: (@Sendable () -> Bool)?,
        inserted: (@Sendable () -> Void)?
    ) async throws -> KeeperJoinOutcome {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return try await liveTurns.joinReportingAdmission(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, intake: intake, routerAttempt: routerAttempt, attemptEnded: attemptEnded, inserted: inserted) }
        try await ensureInitializedForJoin()
        let call = KeeperJoinCall(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, intake: intake, attemptEnded: attemptEnded, inserted: inserted)
        var request = try withTurn { m, side, outputs in try m.joinBegin(behavior, &side, &outputs, call) }
        // The attempt's rejoin reservation, ended on every exit (the insert ends it too), and its
        // arrival token, removed on every exit if no later attempt replaced it.
        var reserved: (epoch: Epoch, playerID: PlayerID)?
        var arrived: (arrival: Epoch, playerID: PlayerID)?
        defer {
            if reserved != nil || arrived != nil {
                withTurn { m, _, _ in
                    if let reserved { m.endRejoinReservation(reserved.epoch, of: reserved.playerID) }
                    if let arrived { m.endJoinArrival(arrived.arrival, of: arrived.playerID) }
                }
            }
        }
        while true {
            switch request {
            case let .runCanJoinResolvers(resolverContext, landContext):
                let ctx = try await ResolverExecutor.executeResolvers(
                    executors: definition.lifetimeHandlers.canJoinResolverExecutors,
                    resolverContext: resolverContext,
                    landContext: landContext,
                    abandonment: resolverAbandonment(.canJoin)
                )
                request = try withTurn { m, side, outputs in try m.joinDecide(behavior, &side, &outputs, call, canJoinContext: ctx) }
            case let .holdThenKickCheck(decided):
                // J2 took the reservation and the arrival in the segment that just ended: no
                // suspension since.
                reserved = decided.reservation.map { ($0, decided.playerID) }
                arrived = (decided.arrival, decided.playerID)
                await holds.at(.join)
                request = try withTurn { m, side, outputs in try m.joinKickCheck(behavior, &side, &outputs, decided) }
            case .awaitLeave:
                // Unreachable off the core: only a live keeper sets a leave marker
                // (`leaveBegin` returns before it in reevaluation mode), and a live keeper joins
                // on its core. Refused rather than parked, since nothing here would release it;
                // a throw, not a trap, so the regression case records it as a failure.
                throw JoinError.custom("Unexpected leave in flight during re-evaluation")
            case let .kick(decided, oldClientID, oldSessionID, kickedGeneration):
                // Kick old connection by calling leave
                // This will call OnLeave handler and clean up state
                try await leave(playerID: decided.playerID, clientID: oldClientID, sessionID: oldSessionID, entryGeneration: kickedGeneration)
                request = try withTurn { m, side, outputs in
                    try m.joinAfterKick(behavior, &side, &outputs, decided, kickedGeneration: kickedGeneration)
                }
            case let .admit(decided, joinSequence, entryGeneration):
                // Only a re-evaluation keeper joins here, and it has no transport (decision A):
                // nothing admits the session. A live join admits in its step on the core (K2-3).
                let admission = JoinAdmission.notAdmitted
                guard let joinSequence else {
                    // J3b: no OnJoin input.
                    return KeeperJoinOutcome.inserted(entryGeneration: entryGeneration, admitted: admission.isAdmitted)
                }
                request = withTurn { m, side, outputs in
                    m.joinAfterAdmission(behavior, &side, &outputs, decided, sequence: joinSequence, entryGeneration: entryGeneration, admission: admission)
                }
            case .runOnJoinResolvers, .awaitInputTurn:
                // Only a live join has an OnJoin input, and a live keeper's join runs on its core;
                // a re-evaluation keeper's join has none (K2-3).
                preconditionFailure("LandKeeper: a re-evaluation keeper's join has no OnJoin input")
            case let .done(outcome):
                return outcome
            }
        }
    }





    /// Whether the transport has joins that wait for a committed sync phase, read in a turn.
    private var transportHasJoinsAwaitingSync: Bool {
        guard syncsInTurn, behavior.config.mode == .live, let transport else { return false }
        return transport.hasJoinsAwaitingSync
    }

    /// A sync-only turn for joins that wait for a committed sync phase (#69). Called by the
    /// transport when a join became ready outside a turn (its session registered with the
    /// transport after its OnJoin was consumed). Does nothing when no join waits, so a burst of
    /// such requests shares the first one's turn: it flips every ready join (up to the budget).
    package func requestJoinSyncTurn() async {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.bindOwned(); return await liveTurns.requestJoinSyncTurn() }
        // A re-evaluation keeper has no transport with joins that wait for a sync (K2-3).
    }


    /// Intake (and delivery) check: once the drain has started (`isDraining`, set in the same
    /// segment as the emptiness check), no input is accepted, so nothing is appended after the
    /// drain took the pending inputs.
    private func rejectIfLandClosed() throws {
        guard isDraining else { return }
        throw LandInputRejection.landClosed
    }


    /// Delivers an action whose resolvers finished: the only code that runs after their
    /// await, one synchronous segment. The result is an input like any other; it is validated
    /// against the current state with the intake's ticket, and appended only when it holds:
    /// - no entry at intake: accepted (nothing to compare);
    /// - the sender's entry at intake, the same generation now: accepted;
    /// - the sender's entry at intake, gone or replaced now (the player left, or a newer join
    ///   replaced it): rejected with `LandInputRejection.senderSuperseded`;
    /// - the land draining or shut down now: rejected with `LandInputRejection.landClosed`
    ///   (finalize doesn't remove entries, so the sender check alone would accept it).
    ///
    /// The input is bound to the tick current now (`resolvedAtTick`), so it applies in the
    /// first turn after its resolvers finish, as recorded. A rejected input has taken a
    /// sequence number and is never recorded; replay advances past the gap through the
    /// recorded watermarks.

    /// The delivery checks (`deliverResolvedAction`): the land isn't draining, and the sender's
    /// entry is still the one the ticket names.

    // MARK: - Action jobs

    // MARK: - The failure table (#700 K1b-2). Outside the model: `any Error` isn't plain.


    // MARK: - The alignment check (returns its violations; never asserts)

    /// What doesn't line up between the job table and its side table, the slots and their
    /// waiters, and the failure table and the IDs the model holds. Each call site logs and counts
    /// what this returns: an assertion inside a function a mutant changes would trap before a test
    /// could observe it.

    /// Runs the check after a completed pair, logging and counting what it found, when a test
    /// turned it on. In production it reads one flag and returns.

    package func failureTableCountForTesting() -> Int {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.modelAndSideForTesting("failureTableCountForTesting") { $1.failures.count } } }
        return turnSide.failures.count
    }
    package func failureTableMissesForTesting() -> Int { modelCounter("failureTableMissesForTesting", refused: 0) { $0.failureTableMisses } }
    package func alignmentViolationsForTesting() -> Int { modelCounter("alignmentViolationsForTesting", refused: 0) { $0.alignmentViolations } }
    /// Turns the alignment check at the call sites on or off (off by default).
    package func setActionTableAuditForTesting(_ enabled: Bool) {
        if let liveTurns { forwardSync(to: liveTurns) { $0.setActionTableAuditForTesting(enabled) }; return }
        turnSide.actions.auditOn = enabled
    }
    package func actionTableViolationsForTesting() -> [String] {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.modelAndSideForTesting("actionTableViolationsForTesting") { $0.actionTableViolations($1) } } }
        return model.actionTableViolations(turnSide)
    }

    /// Tests (#700 K2-1's differential): a test core's machine and behavior, from this keeper's
    /// model and behavior, with a fresh side of the core's own boxed in a `KeeperSideStore`. A
    /// live keeper with no transport; the keeper isn't used after (its behavior's references go
    /// with the twin, its recorder included, which then takes the core's submissions through the
    /// twin's own tracker). `owner` is the keeper itself, whose executor a test core shares, as the
    /// facade will (plan §3), so a callback that re-enters the keeper runs on the right executor. `transport` is attached to the twin's side only, with the
    /// model's transport fields set as the keeper's `init` sets them; its port calls that need a
    /// keeper find none. Waits for the initialization first: a waiter of the eager
    /// initialization task returns before that task's starter sets `didInitialize` (#934).
    /// `initialized`: false copies a keeper built under `LandKeeperTesting.defersInitialization`,
    /// before its initialization, so the core runs it (K2-2 commit 1a).
    func coreTwinForTesting(transport twinTransport: (any LandKeeperTransport)? = nil, initialized: Bool = true) async -> (model: KeeperModel, behavior: KeeperBehavior, store: KeeperSideStore, owner: LandKeeper<State>) {
        precondition(behavior.config.mode == .live, "coreTwinForTesting: a live keeper")
        // The source's state: its own core's model and side (K2-3: the source is a core keeper,
        // driven through its facade before the copy), or the actor's own until the actor goes.
        guard let liveTurns else { preconditionFailure("coreTwinForTesting: a live keeper has a core") }
        if initialized { await liveTurns.startOwned(); await liveTurns.awaitInitialization() }
        let source = await liveTurns.twinSourceForTesting()
        if !initialized {
            precondition(!source.model.didInitialize && source.model.initializationPhase == .notStarted, "coreTwinForTesting: a keeper whose initialization was deferred and never started")
        }
        precondition(!source.hasTransport, "coreTwinForTesting: the source keeper has no transport (attach one to the twin instead); land \(behavior.config.actualLandID ?? definition.id)")
        let model = source.model
        if initialized { precondition(model.didInitialize, "coreTwinForTesting: an initialized keeper") }
        precondition(model.initializationFailure == nil, "coreTwinForTesting: the initialization failed")
        // A drain still scheduled would be copied as scheduled, and the core would never run one.
        precondition(!model.inputDrainScheduled, "coreTwinForTesting: an input drain is still scheduled; wait for the keeper's work first")
        // The model's slots would be copied without the side's failure table and job tasks.
        precondition(model.actionSlots.isEmpty && model.actionJobs.isEmpty, "coreTwinForTesting: the source holds action jobs or slots")
        // A leave in flight would be copied as a marker whose OnLeave completion only the source
        // sees, so a twin's rejoin would wait for it until the drain (Review on #983).
        precondition(model.leavesInFlight.isEmpty, "coreTwinForTesting: the source has a leave in flight")
        // The twin shares the source's mailbox and sentinel (Review round 2 on #938): it starts
        // from an empty mailbox, and one source closes at most one twin's gate, so a second twin
        // with a transport can't replace the first one's gate unseen.
        precondition(pendingTransportFailure.failure == nil, "coreTwinForTesting: the source's mailbox holds a failure")
        // The twin shares the source's sentinel: a refusal stored there would end the twin's
        // first output step (Review r2 on #1089).
        precondition(behavior.reentrySentinel.reentryFailure == nil, "coreTwinForTesting: the source's sentinel holds a refusal")
        precondition(twinTransport == nil || behavior.reentrySentinel.twinGateForTesting == nil, "coreTwinForTesting: one twin with a transport per source")
        var twinModel = model
        twinModel.pendingItems.append(contentsOf: pendingItemsForTwinForTesting)
        pendingItemsForTwinForTesting = []
        for failure in landFailuresForTwinForTesting {
            twinModel.pendingItems.append(.landFailure(KeeperPendingLandFailureItem(
                sequence: twinModel.sequence.take(), resolvedAtTick: twinModel.lastCommittedTickId, failure: failure)))
        }
        landFailuresForTwinForTesting = []
        twinModel.initializationPhase = initialized ? .done : .notStarted
        twinModel.hasHeldTransport = twinTransport != nil
        twinModel.transportRecordsFolds = twinTransport?.recordsInTurnSyncFolds ?? false
        var side = KeeperTurnSide(
            submissions: ReevaluationSubmissionTracker(),
            keeperReference: KeeperReference(),
            drainHandle: KeeperDrainHandle(),
            lateStepOutputs: LateStepOutputCounter(),
            destroyHandlerOutputsDropped: LateStepOutputCounter(),
            readOnlyHandlerOutputsDropped: LateStepOutputCounter(),
            boundRequester: KeeperBoundRequester(),
            abandonmentCounter: LandAbandonmentCounter(),
            serverInputs: .unavailable,
            collector: KeeperOutputCollector(),
            sequenceLease: KeeperSequenceLease(),
            drainFlag: KeeperDrainFlag(),
            // The source's mailbox: a guarded entry refused on the source while the core steps
            // notes its failure there (`noteReentry`), and the core's body reads it, as the
            // keeper's own body reads its keeper's (plan §4.2 (a) point 2).
            transportFailure: pendingTransportFailure,
            transport: twinTransport
        )
        // The twin's stored binding, as `.setTransport`'s step would store it: the witness for
        // this keeper, the core's owner (K2-2 commit 3a).
        side.attachedSyncsInTurn = twinTransport?.runsSyncPhaseInTurn(of: self) ?? false
        // The players' services live on the side, beside the entries the model copy carries.
        side.playerServices = source.playerServices
        // The source's test holds, so a staged start on the core reaches the same hold points.
        side.holdPoints = source.holdPoints
        // The source's mid-step audit of the action tables (tests turn it on for both paths).
        side.actions.auditOn = source.auditOn
        // A guarded entry refused on this keeper while the core steps (they share the sentinel)
        // closes the twin's gate, as the keeper's own refusal closes its transport's.
        // Only a twin with a transport sets the gate, so a later twin without one can't clear it.
        if twinTransport != nil { behavior.reentrySentinel.twinGateForTesting = twinTransport }
        let store = KeeperSideStore(side: side)
        var twin = behavior
        twin.sideStore = store
        twin.flowReads = KeeperFlowReads(drainFlag: side.sharedDrainFlag, transportFailure: side.sharedTransportFailure)
        return (twinModel, twin, store, self)
    }

    /// Tests (#700 K2-1's differential): this keeper's model, its action tables' violations, and
    /// its side's per-player service generations. Always the actor's own model and side, on
    /// either path: a core-path case calls it on purpose, to show the actor stayed idle (Review
    /// r3 on #1074); a core's read is the test harness's `differentialRead()`.
    func differentialReadForTesting() -> KeeperDifferentialRead {
        KeeperDifferentialRead(model: model, side: turnSide)
    }

    // MARK: - The player-services table (#700 K1b-4)

    /// The player-services table's generations, and the player table's (tests: they must match).
    package func playerServiceGenerationsForTesting() -> (services: [PlayerID: Epoch], players: [PlayerID: Epoch]) {
        if let liveTurns {
            return forwardSync(to: liveTurns) {
                $0.modelAndSideForTesting("playerServiceGenerationsForTesting") { ($1.playerServices.mapValues(\.generation), $0.players.mapValues(\.generation)) }
            }
        }
        return (turnSide.playerServices.mapValues(\.generation), model.players.mapValues(\.generation))
    }

    /// The stored labels of the keeper and of each container it holds, by storage path, for the
    /// census test (#700 K1b-4). Read inside the keeper's isolation: a `Mirror`'s children load
    /// their fields lazily, so only the label arrays leave it. Present in release builds too, so
    /// a release run checks that the debug-only fields are absent.
    package func censusLabelsForTesting() -> [String: [String]] {
        func labels(_ value: Any) -> [String] { Mirror(reflecting: value).children.map { $0.label ?? "?" } }
        return [
            "actor": labels(self),
            "model": labels(model),
            "behavior": labels(behavior),
            "behavior.config": labels(behavior.config),
            "turnSide": labels(turnSide),
            "turnSide.actions": labels(turnSide.actions),
            "turnSide.replay": labels(turnSide.replay ?? ReplayFields()),
            "behavior.reentrySentinel": labels(behavior.reentrySentinel),
        ]
    }
    /// This land's abandoned resolver groups still running, per kind (#364). Shared by its
    /// groups' abandonments, which update it inside their transitions; read at intake.
    package nonisolated let abandonmentCounter: LandAbandonmentCounter

    /// A new abandonment for one of this land's resolver groups.
    private nonisolated func resolverAbandonment(
        _ kind: ResolverAbandonment.Kind,
        onEnded: (@Sendable () -> Void)? = nil
    ) -> ResolverAbandonment {
        ResolverAbandonment(kind: kind, counter: abandonmentCounter, metrics: ResolverDeadline.metrics, onEnded: onEnded)
    }

    /// Registers the job and its slot, and starts its resolvers' task. Called in the intake's
    /// segment (`actionIntake`), which writes the tables inline. The task starts inline, as
    /// before: it reaches the keeper only through an await (`completeAction`), so nothing of it
    /// runs on the keeper before this segment ends, and its handle is installed here.


    /// The caps on action jobs (`ActionJobLimits`), checked at intake before the sequence is
    /// taken: the session's jobs still registered (abandoned ones included), this land's
    /// abandoned action groups (#364: only actions count, so an outage behind the join
    /// resolvers doesn't stop the actions of players already in), and the process's abandoned
    /// action jobs.


    /// The outcome of the job `submitAction` returned `.pending(sequence)` for: the ACK, or the
    /// rejection or resolver error. Read once; the slot is removed after, and a second read (or
    /// one for a sequence that had no job) throws `ActionResultUnavailable`.
    ///
    /// Cancelling the caller cancels the job's task through its box (no actor hop) and marks the job,
    /// so a completion that hasn't run yet fails with `CancellationError` instead of delivering.
    package func awaitActionResult(sequence: Int64) async throws -> InputOutcome {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.bindOwned(); return try await liveTurns.awaitActionResult(sequence: sequence) }
        // A re-evaluation keeper starts no action jobs (its `submit` returns before one), so it
        // has no slot to read (K2-3).
        throw ActionResultUnavailable(sequence: sequence)
    }


    /// Test hook: the jobs still running and the slots not yet read.
    package func actionJobCountsForTesting() -> (jobs: Int, slots: Int, started: Int) {
        modelCounter("actionJobCountsForTesting", refused: (0, 0, 0)) { ($0.actionJobs.count, $0.actionSlots.count, $0.actionJobsStarted) }
    }

    /// Test hook: the players with a join attempt in flight, by their latest arrival token.
    package func latestJoinArrivalsForTesting() -> [PlayerID: Epoch] {
        modelCounter("latestJoinArrivalsForTesting", refused: [:]) { $0.latestJoinArrivals }
    }

    /// Test hook: the players with a leave in flight, by the leaving entry's generation (#943).
    package func leavesInFlightForTesting() -> [PlayerID: Epoch] {
        modelCounter("leavesInFlightForTesting", refused: [:]) { $0.leavesInFlight }
    }

    /// Test hook: the joins waiting for `player`'s leave in flight.
    package func leaveEndWaiterCountForTesting(_ player: PlayerID) async -> Int {
        // The core path: the joins parked in the core's barrier (Review r2 on #1074).
        // A re-evaluation keeper (`liveTurns == nil`) parks no join on a leave: only a live
        // keeper's `leaveBegin` sets the leave marker (it returns before the marker in
        // reevaluation mode), and a live keeper joins on its core.
        guard let liveTurns else { return 0 }
        return await liveTurns.leaveEndWaiterCountForTesting(player)
    }

    /// Test hook: returns once `count` joins wait for `player`'s leave in flight, or when its
    /// task is cancelled (a test bounds it with `withinHangBound`).
    package func waitForLeaveEndWaitersForTesting(_ player: PlayerID, count: Int) async {
        // The core path: the joins parked on the player's leave in the core's barrier.
        guard let liveTurns else {
            // Off the core no join parks (`leaveEndWaiterCountForTesting`): a positive count
            // would never be reached, so it is refused instead of hanging.
            precondition(count <= 0, "waitForLeaveEndWaitersForTesting: a re-evaluation keeper parks no join on a leave")
            return
        }
        await liveTurns.waitForWaitCountForTesting(.leaveEnd(player), atLeast: count)
    }

    /// Test hook: whether the slot of `sequence` holds its outcome, unread.
    package func actionSlotIsFilledForTesting(_ sequence: Int64) -> Bool {
        modelCounter("actionSlotIsFilledForTesting", refused: false) { $0.actionSlots[sequence]?.result != nil }
    }

    /// Test hook: the in-flight work count `debugFreeze` waits on.
    package func debugInFlightWorkForTesting() -> Int {
        modelCounter("debugInFlightWorkForTesting", refused: 0) { $0.debugInFlightWork }
    }

    /// Test hook: whether the land is frozen.
    /// Test hook, observation only: returns once a freeze caller waits for in-flight work, or
    /// has waited (the count is of registrations; it registered its waiter in the same segment
    /// that checked the work). False if none registered within `bound`.
    @discardableResult
    package func waitUntilFreezeWaitsForTesting(within bound: Duration = .seconds(30)) async -> Bool {
        await waitUntilFreezeRegistrationsForTesting(1, within: bound)
    }

    /// Returns true once `count` freeze callers have registered as waiting, ever: a monotonic
    /// count of registration events, so a caller that registered and timed out before this was
    /// called still counts (#948 round 3: a watcher counts events, it doesn't read state).
    /// False once `bound` passes first: a caller that never registers (it answered without
    /// waiting) fails the case instead of hanging it (Review r4 on #948). The bound orders
    /// nothing; it only ends a wait that correct code never reaches.
    @discardableResult
    package func waitUntilFreezeRegistrationsForTesting(_ count: Int, within bound: Duration = .seconds(30)) async -> Bool {
        // The core path: the freeze callers parked on a drain wait in the core.
        if let liveTurns {
            await liveTurns.waitForWaitCountForTesting(.freezeRegistrations, atLeast: count, within: bound)
            return forwardSync(to: liveTurns) { $0.waitArrivalsForTesting().freezes } >= count
        }
        guard freezeRegistrationsForTesting < count else { return true }
        nextFreezeWatcherForTesting += 1
        let id = nextFreezeWatcherForTesting
        let timer = Task { [weak self] in
            try? await safeTaskSleep(for: bound)
            await self?.expireFreezeWatcherForTesting(id)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            freezeWaitWatchersForTesting[id] = (count, continuation)
        }
    }

    private func expireFreezeWatcherForTesting(_ id: Int) {
        freezeWaitWatchersForTesting.removeValue(forKey: id)?.continuation.resume(returning: false)
    }

    /// How many freeze callers have registered as waiting (tests).
    private var freezeRegistrationsForTesting = 0
    private var nextFreezeWatcherForTesting = 0
    /// Callers of `waitUntilFreezeRegistrationsForTesting` waiting for a registration count,
    /// by watcher.
    private var freezeWaitWatchersForTesting: [Int: (count: Int, continuation: CheckedContinuation<Bool, Never>)] = [:]

    package func debugIsFrozenForTesting() -> Bool {
        modelCounter("debugIsFrozenForTesting", refused: false) { $0.debugFrozen }
    }

    /// Test hook: whether an input drain is scheduled or running (`runInputDrain`).
    package func inputDrainScheduledForTesting() -> Bool {
        modelCounter("inputDrainScheduledForTesting", refused: false) { $0.inputDrainScheduled }
    }

    /// Callers of `waitForInputDrainIdleForTesting`, resumed when the drain ends.
    private var inputDrainIdleWaitersForTesting: [CheckedContinuation<Void, Never>] = []

    /// Test hook: returns once no input drain is scheduled or running, so the next input starts
    /// a drain of its own (and passes its `.inputDrain` hold).
    package func waitForInputDrainIdleForTesting() async {
        // The core path: the core's input drain (Review r2 on #1074).
        if let liveTurns { return await liveTurns.waitForInputDrainIdleForTesting() }
        guard model.inputDrainScheduled else { return }
        await withCheckedContinuation { inputDrainIdleWaitersForTesting.append($0) }
    }

    /// Test hook: whether a caller waits on the slot of `sequence`.
    package func actionResultHasWaiterForTesting(_ sequence: Int64) -> Bool {
        // The core path: a caller parked on the core's slot (`coreInputReplies.slots`).
        if let liveTurns {
            return forwardSync(to: liveTurns) {
                $0.modelAndSideForTesting("actionResultHasWaiterForTesting") { _, side in
                    side.actions.slotWaiters[sequence] != nil || side.coreInputReplies.slots.waits[sequence] != nil
                }
            }
        }
        return turnSide.actions.slotWaiters[sequence] != nil
    }

    /// Test hook, observation only: registers a watcher on the slot of `sequence` in this call,
    /// and returns its stream. The stream yields once and finishes when the slot is filled
    /// (`waiter: false`) or a caller waits on it (`waiter: true`), or at once if that is already
    /// so. A test registers before it releases what fills the slot, so the event can't come
    /// first. A consumer that is cancelled ends its iteration, and the watcher is removed
    /// (`onTermination`), so a bound that cancels the consumer can't leave it behind.
    package func watchActionSlotForTesting(_ sequence: Int64, waiter: Bool) -> AsyncStream<Void> {
        // The core path: the same watchers on the core side, fired by the shared model bodies.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.watchActionSlotForTesting(sequence, waiter: waiter) } }
        let key = KeeperSlotWatchKey(waiter: waiter, sequence: sequence)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let already = waiter
            ? turnSide.actions.slotWaiters[sequence] != nil || turnSide.coreInputReplies.slots.waits[sequence] != nil
            : model.actionSlots[sequence]?.result != nil
        if already {
            continuation.yield()
            continuation.finish()
            return stream
        }
        let id = UUID()
        turnSide.actions.slotWatchers[key, default: []].append((id: id, continuation: continuation))
        continuation.onTermination = { _ in Task { await self.removeSlotWatcherForTesting(key, id: id) } }
        return stream
    }

    private func removeSlotWatcherForTesting(_ key: KeeperSlotWatchKey, id: UUID) {
        guard var watchers = turnSide.actions.slotWatchers[key],
              let index = watchers.firstIndex(where: { $0.id == id }) else { return }
        watchers.remove(at: index)
        turnSide.actions.slotWatchers[key] = watchers.isEmpty ? nil : watchers
    }


    /// Test hook, observation only: waits until every job registered so far has left the job
    /// table through the production paths (its completion, or the release once its abandoned
    /// resolvers ended). It never releases a job itself; a job that is never released keeps it
    /// waiting, so callers bound it.
    package func waitForActionJobsForTesting() async {
        await waitForActionJobs()
    }

    /// Waits until every action job registered so far has left the job table: its resolvers
    /// ran and its completion delivered the action, which a tick land then applies at its next
    /// tick (or the job was released). `SwiftStateTreeTesting`'s determinism check calls it
    /// after each action, so every keeper it compares steps with the same actions queued and
    /// takes the next action with the same jobs pending (#854).
    /// Observation only: it never releases a job, and a job that never ends keeps it waiting.
    package func waitForActionJobs() async {
        await holds.at(.waitForActionJobs)
        // The core path (4d-5 PR B, B2): the hold above is the facade's too, then the core's wait.
        // Bound, not started: a read-only wait starts no initialization (Review r1 on #1063).
        if let liveTurns { await liveTurns.bindOwned(); return await liveTurns.waitForActionJobs() }
        // Captured after the hold, before the next await: the tables change while this waits.
        for (sequence, side) in turnSide.actions.jobTasks {
            let task = side.installedTask, abandonment = side.abandonment
            await task?.value
            await abandonment.waitUntilEnded()
            // The release is its own turn (`onEnded` hops to the keeper); wait for it without
            // spinning.
            guard model.actionJobs[sequence] != nil else { continue }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                turnSide.actions.removalWaiters[sequence, default: []].append(continuation)
            }
        }
    }

    /// Handles a player/client leaving the Land.
    ///
    /// If this is the player's last connection, the `OnLeave` handler is called.
    /// If the Land becomes empty, automatic shutdown may be scheduled.
    ///
    /// If the land starts draining while `OnLeave`'s resolvers run, the `OnLeave` input is
    /// dropped (and logged) and the leave returns normally: its caller isn't told. The player
    /// is removed either way.
    ///
    /// - Parameters:
    ///   - playerID: The player's unique identifier.
    ///   - clientID: The client instance identifier.
    public func leave(playerID: PlayerID, clientID: ClientID) async throws {
        try await leave(playerID: playerID, clientID: clientID, sessionID: nil)
    }

    /// `leave(playerID:clientID:)` for one session: when `sessionID` is given and the player's
    /// entry records a session, the leave applies only to that session. Client IDs are short and
    /// can collide, so a client's leave can't remove another client's entry that shares its ID.
    public func leave(playerID: PlayerID, clientID: ClientID, sessionID: SessionID?) async throws {
        // The core path (4d-5 step 3a): the facade twin answers, and takes `.leave` after its
        // initialization wait, as the actor path below does (Review r1 on #1074).
        if let liveTurns {
            await liveTurns.startOwned()
            return try await liveTurns.leave(playerID: playerID, clientID: clientID, sessionID: sessionID)
        }
        try await leave(playerID: playerID, clientID: clientID, sessionID: sessionID, entryGeneration: nil)
    }

    /// The leave of one entry, named by its generation (#1097, I1): for a caller that inserted
    /// or admitted that entry and must undo it, whatever client and session IDs the player's
    /// slot carries by now. An entry of another generation (a replacement, even one that
    /// reuses both IDs) is left alone, and so is a player with no entry. The entry's own IDs
    /// are used for its OnLeave; there is no read before the leave's turn. Otherwise the
    /// ordinary leave: the `.leave` hold, OnLeave and its resolvers, the leave's sync.
    package func leaveEntry(playerID: PlayerID, generation: Epoch) async throws {
        if let liveTurns {
            await liveTurns.startOwned()
            return try await liveTurns.leaveEntry(playerID: playerID, generation: generation)
        }
        try await ensureInitialized()
        await holds.at(.leave)
        let request = withTurn { m, side, outputs in
            m.leaveBegin(behavior, &side, &outputs, playerID: playerID, clientID: behavior.config.systemClientID, sessionID: nil,
                         entryGeneration: generation, useEntryIdentity: true)
        }
        driveLeave(request)
    }

    /// The leave, applying only to the entry of `entryGeneration` when given: a join's kick
    /// names the entry it decided to kick (#860), since the leave can suspend at its hold before
    /// its checks, and a replacement with the same client and session IDs may hold the slot by
    /// then. That entry is the kick's re-check's to handle (`joinAfterKick`).
    private func leave(playerID: PlayerID, clientID: ClientID, sessionID: SessionID?, entryGeneration: Epoch?) async throws {
        try await ensureInitialized()
        await holds.at(.leave)
        let request = withTurn { m, side, outputs in
            m.leaveBegin(behavior, &side, &outputs, playerID: playerID, clientID: clientID, sessionID: sessionID, entryGeneration: entryGeneration)
        }
        driveLeave(request)
    }

    /// The leave flow's driver (#700 K1b-5b §4.3): performs each request's await and runs the
    /// next segment in a turn body. A segment never awaits.
    private func driveLeave(_ first: KeeperLeaveRequest) {
        // A re-evaluation keeper's leave applies no OnLeave input: `leaveBegin` answers `.done`.
        // A live keeper's leave runs on its core (K2-3).
        guard case .done = first else {
            preconditionFailure("LandKeeper: a re-evaluation keeper's leave has no OnLeave input")
        }
    }


    /// Shuts the land down now: the players still in it are cleared without OnLeave, the
    /// inputs not yet applied are dropped, and the destroy runs as for an empty land (#382).
    ///
    /// The clear, the drop and the drain flag are one keeper turn, the shutdown turn, recorded
    /// as the lifecycle event `"shutdown"`; replay stops at it.
    /// - Tickless: the shutdown is an input taken in arrival order. Inputs queued before it are
    ///   applied first (a leave with its OnLeave); inputs after it get `.landClosed`.
    /// - Tick land: no tick starts from the call on. The tick in flight finishes, then the
    ///   shutdown turn runs between ticks, as a frame of its own; the pending inputs would only
    ///   have applied in the next tick, so they are dropped. A join reaching intake after the
    ///   turn gets `.landShuttingDown`.
    ///
    /// A debug freeze is ended first, so held intake re-enters behind the shutdown and is
    /// rejected. Concurrent calls share one shutdown. If the empty-room drain has started (or
    /// starts before the turn), no shutdown turn runs and the call waits for that drain.
    ///
    /// Not to be awaited from inside this land's own tick or input turn (a resolver or handler
    /// waiting for its land's removal): it would wait for that turn.
    public func forceShutdown() async {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return await liveTurns.forceShutdown() }
        try? await ensureInitialized()
        // A land shuts down once: the flight is never finished, so a later call waits for the
        // same (completed) task.
        let flight = forceShutdownFlight.flight(for: 0) { _ in
            Task { () async throws -> Void in await self.runForceShutdown() }
        }
        turnSide.probe?("force-shutdown-joined")
        _ = try? await SingleFlight<Int, Void>.value(of: flight)
        await holds.at(.forceShutdownReturn)
    }

    /// `forceShutdown`'s one flight.
    private var forceShutdownFlight = SingleFlight<Int, Void>()


    private func runForceShutdown() async {
        // A re-evaluation keeper (the only one this path serves since K2-3) takes no shutdown
        // turn: the players are cleared and the drain runs or is awaited, as before.
        model.players.removeAll()
        turnSide.playerServices.removeAll()
        model.rejoinReservations.removeAll()
        model.dropPendingInputs(behavior, &turnSide, reason: "forceShutdown")
        await shutdownIfIdle(cause: .forceShutdown)
    }


    // MARK: - Action & Event Handling

    /// Handles an action envelope by decoding and dispatching to the registered handler.
    ///
    /// This is used by transport adapters that receive type-erased `ActionEnvelope` payloads.
    /// A tick land acknowledges the action at intake and applies it in its next tick; a tickless
    /// land applies it in an input turn and returns its response. A re-evaluation keeper
    /// (`init(reevaluating:)`) has no transport, so no adapter calls this on one: it applies only
    /// its recorded inputs.
    ///
    /// `submitAction` followed by `awaitActionResult` for an action whose resolvers run in a job.
    public func handleActionEnvelope(
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID
    ) async throws -> AnyCodable {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return try await liveTurns.handleActionEnvelope(envelope, playerID: playerID, clientID: clientID, sessionID: sessionID) }
        // An awaiting caller holds its own wait: the action-job caps aren't applied, so direct
        // callers that send concurrently (tests, benchmarks) behave as before. A direct caller
        // is unfenced (#1055): today's sender rule.
        switch try await submit(envelope, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: .unfenced, enforcingLimits: false) {
        case .completed(let outcome):
            return outcome.boundaryValue
        case .pending(let sequence):
            return try await awaitActionResult(sequence: sequence).boundaryValue
        }
    }

    /// Takes an action in: decodes it, runs the intake checks, takes its sequence and ticket.
    ///
    /// An action whose `prepare` stage builds at least one value becomes a job, on tick
    /// and tickless lands: its resolvers run in their own task, and the call returns `.pending`
    /// without waiting for them. The job's completion is a keeper turn (`completeAction`) that
    /// delivers the result like any input, and its outcome is kept in a slot created here,
    /// until `awaitActionResult` reads it.
    ///
    /// Every other action (no resolvers, or a closure that built no value) is delivered here
    /// and returns `.completed`: on a tickless land with the handler's response, after the
    /// input turn that applies it; on a tick land with an empty acknowledgement.
    ///
    /// A job is subject to the caps (`ActionJobLimits`): over one, the action is rejected at
    /// intake with `ActionLimitRejection`. A caller cancelled before it submits starts no job;
    /// an action delivered here is delivered whatever the caller's cancellation, as before.
    ///
    /// `ticket` is the membership the transport admitted the sender under (#1055): with
    /// `.entry`, the intake refuses the action when the player's entry is gone or is another
    /// generation. Direct callers use the overload without it, which is `.unfenced`.
    package func submitAction(
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket
    ) async throws -> ActionSubmission {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return try await liveTurns.submitAction(envelope, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: ticket) }
        let submission: ActionSubmission
        do {
            submission = try await submit(envelope, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: ticket, enforcingLimits: true)
        } catch {
            await holds.at(.actionSubmitted)
            throw error
        }
        await holds.at(.actionSubmitted)
        return submission
    }

    /// `submitAction(_:playerID:clientID:sessionID:ticket:)` for a direct caller (tests,
    /// benchmarks, the determinism check): `.unfenced`, today's sender rule.
    package func submitAction(
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID
    ) async throws -> ActionSubmission {
        try await submitAction(envelope, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: .unfenced)
    }

    private func submit(
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket,
        enforcingLimits: Bool
    ) async throws -> ActionSubmission {
        try await ensureInitialized()
        // Live actions run on the keeper's core (K2-3); a re-evaluation keeper's come from its
        // source, not from a transport.
        return .completed(.none)
    }

    /// The action intake's segment (A1): the handler lookup, the decode, the sender check, the
    /// limits, the sequence and the ticket, then the job's registration or the append. On a
    /// tickless land it begins the work count; a throw ends it here, and so does a job's
    /// registration hand it to the job (`ticklessJobWork`).


    /// Handles a client event from a player.
    ///
    /// A tick land queues the event for its next tick and returns. A tickless land applies it in
    /// an input turn and returns once that turn applied it, as `sendAction` does (#55). A
    /// re-evaluation keeper has no transport, so no adapter calls this on one.
    ///
    /// - Parameters:
    ///   - event: The client event (type-erased).
    ///   - playerID: The player sending the event.
    ///   - clientID: The client instance.
    ///   - sessionID: The session identifier.
    /// - Throws: Errors from event validation (e.g., event not registered)
    ///
    /// **Error Handling**:
    /// - On a tickless land, a handler's error is thrown to the caller, once: the event fails
    ///   alone and is not run again.
    /// - On a tick land a handler's error is logged where the event is applied (the tick); this
    ///   call has already returned.
    /// - The caller (TransportAdapter) sends a thrown error to the client.
    public func handleClientEvent(
        _ event: AnyClientEvent,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID
    ) async throws {
        // A direct caller: unfenced (#1055), today's sender rule.
        try await handleClientEvent(event, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: .unfenced)
    }

    /// `handleClientEvent(_:playerID:clientID:sessionID:)` with the membership the transport
    /// admitted the sender under (#1055): with `.entry`, the intake refuses the event when the
    /// player's entry is gone or is another generation.
    package func handleClientEvent(
        _ event: AnyClientEvent,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket
    ) async throws {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return try await liveTurns.handleClientEvent(event, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: ticket) }
        try await ensureInitialized()
        // Live events run on the keeper's core (K2-3); a re-evaluation keeper's come from its
        // source, not from a transport.
    }


    // MARK: - Server inputs (#387)

    /// Submits a server input: a value the server delivers to the land as a turn input, outside
    /// any client (the result of work a turn requested, for example).
    ///
    /// In one synchronous segment it checks the land can take it, takes the input's sequence from
    /// the counter actions and client events use, and queues it; the keeper applies it in a turn
    /// of its own, in `(resolvedAtTick, sequence)` order with the land's other inputs, with the
    /// system identity, and records it. It doesn't wait for that turn, but doesn't promise to
    /// return before it either: on a tickless land with no input drain running, the turn may
    /// run in the submitting call, before it returns. Don't rely on either order.
    ///
    /// - Returns: `.accepted(sequence:)`, or `.refused(_)` with nothing queued: the keeper isn't
    ///   live, the land declares no `HandleServerInput` for `I`, it is draining, the input has no
    ///   record form or its record form doesn't decode back to `I` (`.unencodable`), or the land
    ///   already holds `SERVER_INPUT_IN_FLIGHT_MAX_PER_LAND` unapplied server inputs. A debug
    ///   freeze doesn't refuse: the input is held and applied after the resume.
    public func submitServerInput<I: ServerInputPayload>(_ input: I) async -> ServerInputOutcome {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { await liveTurns.startOwned(); return await liveTurns.submitServerInput(input) }
        return await submitServerInputErased(input)
    }


    /// The server input intake's segment (S1): the checks, the decode, the sequence and the
    /// append, or the hold while frozen. Exempt from the freeze; its kick starts the turn.


    /// Tests only: overrides `SERVER_INPUT_IN_FLIGHT_MAX_PER_LAND` for this keeper.
    package func setServerInputMaxInFlightForTesting(_ limit: Int) {
        turnSide.serverInputMaxInFlight = limit
        // The core path: the core's side counts the in-flight inputs (Review r1 on #1063).
        if let liveTurns {
            forwardSync(to: liveTurns) { core in
                core.bindOwned()
                core.store.withSide { $0.serverInputMaxInFlight = limit }
            }
        }
    }

    /// Tests only: server inputs submitted and not yet applied.
    package func serverInputsInFlightForTesting() -> Int {
        modelCounter("serverInputsInFlightForTesting", refused: 0) { $0.serverInputsInFlight }
    }


    // MARK: - Helpers



    /// Opens a handler call's scope (#700 K2-E) and binds it to a copy of `ctx`; the caller
    /// closes it when the handler returns. Outputs made through the copy before the close go
    /// where they go today, numbered at emit time; later ones are dropped and counted in
    /// `lateStepOutputs`. With `droppingInto`, every output is dropped and counted there: a
    /// destroy handler's in `destroyHandlerOutputsDropped` (#893), CanJoin's and the sync
    /// handler's in `readOnlyHandlerOutputsDropped` (#700 K2-E2).
    func openStepScope(
        _ ctx: LandContext,
        random: DeterministicRngService,
        droppingInto dropped: LateStepOutputCounter? = nil
    ) -> (LandContext, StepScope) {
        turnSide.openStepScope(ctx, random: random, droppingInto: dropped)
    }

    /// Outputs dropped because their `LandContext` outlived its handler call (#700 K2-E).
    package nonisolated let lateStepOutputs: LateStepOutputCounter

    /// The destroy handlers' outputs (OnDestroyWhenEmpty, OnFinalize, AfterFinalize), all
    /// dropped (#893). They run after the drain began, when no tick, sync or input turn will
    /// take an event or a sync request again.
    package nonisolated let destroyHandlerOutputsDropped: LateStepOutputCounter

    /// CanJoin's and the sync handler's outputs, all dropped (#700 K2-E2). Both get the state by
    /// value, and replay reruns neither, so an output of theirs could only be sent unrecorded;
    /// keyed on `lastCommittedTickId`, it was taken by no turn and stayed in the tables (#66).
    package nonisolated let readOnlyHandlerOutputsDropped: LateStepOutputCounter

    /// Tests only: runs one handler step whose body takes from the model's own sequence counter
    /// while the counter is lent, with the assert off, and returns how many such takes the lease
    /// counted (#914 review).
    package func takeFromSequenceWhileLentForTesting() -> Int {
        // The core path (K2-3): the same handler step in a core step, stepped before the send
        // returns, with the lease's assert turned off around it.
        if let liveTurns {
            return forwardSync(to: liveTurns) { core in
                core.bindOwned()
                let lease = core.store.withSide { $0.sharedSequenceLease }
                lease.setAssertsOnTakeWhileLentForTesting(false)
                defer { lease.setAssertsOnTakeWhileLentForTesting(true) }
                core.sendNoted(.takeSequenceWhileLentForTesting)
                return lease.takenWhileLentCount
            }
        }
        turnSide.sharedSequenceLease.setAssertsOnTakeWhileLentForTesting(false)
        defer { turnSide.sharedSequenceLease.setAssertsOnTakeWhileLentForTesting(true) }
        let ctx = model.makeContext(behavior, turnSide,
            playerID: behavior.config.systemPlayerID,
            clientID: behavior.config.systemClientID,
            sessionID: behavior.config.systemSessionID
        )
        model.withHandlerStep(behavior, turnSide, ctx) { m, _ in
            _ = m.sequence.take()
        }
        return turnSide.sharedSequenceLease.takenWhileLentCount
    }

    /// Tests only: lets a late output be dropped and counted without stopping a debug build.
    func setLateStepOutputAssertsForTesting(_ asserts: Bool) {
        // The core path: the core side's flag, which its steps' scopes read (Review r1 on #1074).
        if let liveTurns { forwardSync(to: liveTurns) { $0.setLateStepOutputAssertsForTesting(asserts) }; return }
        turnSide.lateStepOutputAssertsForTesting = asserts
    }


    // MARK: - Tick & Lifetime

    /// Offsets the tick and sync loops captured when they were configured (nil: not started).
    private(set) var actorTickPhaseOffset: Duration?

    /// When the tick loop was last configured: the reference its phase offset and first
    /// interval are measured from (tests).
    private(set) var actorTickLoopConfiguredAt: ContinuousClock.Instant?
    private(set) var actorSyncPhaseOffset: Duration?

    /// The tick loop's phase offset, as applied when it was configured (nil: not started). On the
    /// core path the core's loops (4d-5 PR C, 4e); else this keeper's.
    var appliedTickPhaseOffset: Duration? {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.appliedTickPhaseOffset } }
        return actorTickPhaseOffset
    }

    /// When the tick loop was last configured (tests), on the path that owns the loops.
    var tickLoopConfiguredAt: ContinuousClock.Instant? {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.tickLoopConfiguredAt } }
        return actorTickLoopConfiguredAt
    }

    /// The sync loop's phase offset, as applied (nil: not started), on the path that owns it.
    var appliedSyncPhaseOffset: Duration? {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.appliedSyncPhaseOffset } }
        return actorSyncPhaseOffset
    }

    /// Delay before the first iteration of a loop with `interval`: `LandLoopPhase.offset` of
    /// this land's instance ID, or `.zero` when disabled. A keeper created without `landID:`
    /// uses the land type.
    func loopPhaseOffset(interval: Duration) -> Duration {
        guard behavior.config.enableLoopPhaseOffset else { return .zero }
        return LandLoopPhase.offset(landID: behavior.config.actualLandID ?? definition.id, interval: interval)
    }

    /// The clock the tick loop reads and sleeps on: `TickLoopClock.forNewKeepers` when this
    /// keeper was created (the continuous clock, unless a test bound a manual one).
    private let tickLoopClock = TickLoopClock.forNewKeepers

    private func configureTickLoop(interval: Duration) {
        tickTask?.cancel()
        let phaseOffset = loopPhaseOffset(interval: interval)
        let clock = tickLoopClock
        actorTickPhaseOffset = phaseOffset
        actorTickLoopConfiguredAt = clock.now()
        // The loop holds the keeper only for each iteration's work, never across its sleep: a
        // keeper dropped without a drain then ends its loop and is released, with its recorder
        // and the recorder's spool file (#910). The deinit's cancel can't run while a strong
        // reference waits in the loop.
        tickTask = Task { [weak self] in
            if phaseOffset > .zero {
                await clock.sleepFor(phaseOffset)
            }

            var nextTickTime = clock.now() + interval
            // `if let`, not `guard let`: a guard's binding would hold the keeper for the whole loop.
            if let keeper = self { await keeper.noteNextTickDeadline(nextTickTime) } else { return }

            while !Task.isCancelled {
                // If we're already past the scheduled time, execute immediately
                // Otherwise, sleep until the scheduled time
                if clock.now() < nextTickTime {
                    await clock.sleepUntil(nextTickTime)
                }
                guard let keeper = self else { return }

                await keeper.runTick(allowWhenNoTickTask: false)

                // Fixed-rate scheduling: calculate next time from the scheduled time, not from now
                // This maintains a consistent tick rate even if execution takes longer than interval
                // If execution time exceeds interval, we skip ahead to maintain the rate
                nextTickTime = nextTickTime + interval

                // If we're still behind schedule after skipping, continue skipping
                // This prevents the loop from getting stuck if execution time consistently exceeds interval
                while nextTickTime <= clock.now() {
                    nextTickTime = nextTickTime + interval
                }
                await keeper.noteNextTickDeadline(nextTickTime)
            }
        }
    }

    private func noteNextTickDeadline(_ deadline: ContinuousClock.Instant) {
        nextTickDeadline = deadline
    }

    /// Manually execute a single tick (for deterministic tests/tools).
    ///
    /// This bypasses the internal tick loop guard and allows stepping a land deterministically
    /// without relying on wall-clock time.
    ///
    /// With in-turn sync this is one tick turn: ready inputs, the tick handler,
    /// the emitted events and, only when a sync is due (coincident-sync rule) or a handler
    /// requested one, the sync phase. The phase can be deferred by writer back-pressure, and
    /// returning does not mean the writer has sent the frames. On a tickless land it runs the
    /// ready inputs as input turns; when an input drain is already scheduled but has not run
    /// yet, it can return before those inputs are applied (the drain applies them).
    public func stepTickOnce() async {
        // The core path (4d-5 PR B, B2): the core steps a `.tickDue` (until 4e's loop driver
        // owns ticks).
        if let liveTurns { await liveTurns.startOwned(); return await liveTurns.stepTickOnce() }
        guard (try? await ensureInitialized()) != nil else { return }
        await runTick(allowWhenNoTickTask: true)
    }

    /// Tests: queues `item` as pending without a drain, as an input queued before the land
    /// recorded would be (its `recorded` nil), for a core twin copied after it. The item is
    /// synthetic: its sequence is the caller's, not taken from the allocator.
    package func appendPendingItemForTesting(_ item: KeeperPendingItem) {
        // On the core, the item waits for the differential's twin, which copies it into its
        // model's queue (`coreTwinForTesting`): a core's queue is written only in its steps.
        if liveTurns != nil { pendingItemsForTwinForTesting.append(item); return }
        model.pendingItems.append(item)
    }

    /// Tests: items `appendPendingItemForTesting` queued on a core keeper, for its twin.
    private var pendingItemsForTwinForTesting: [KeeperPendingItem] = []

    /// Tests: queues `failure` for the differential's twin, which copies it into its model's
    /// queue unapplied, with a sequence and tick taken as `submitLandFailure` takes them.
    package func queueLandFailureForTwinForTesting(_ failure: LandFailure) {
        landFailuresForTwinForTesting.append(failure)
    }

    /// Tests: failures `queueLandFailureForTwinForTesting` queued, for the twin.
    private var landFailuresForTwinForTesting: [LandFailure] = []

    /// Tests only: `pendingItemScans` so far.
    func pendingItemScansForTesting() -> Int {
        modelCounter("pendingItemScansForTesting", refused: 0) { $0.pendingItemScans }
    }


    // MARK: - In-turn sync: turns




    /// Ticks (and initialize) whose live state hash could not be computed and were recorded as
    /// `ReevaluationEngine.unavailableHash`.
    public var stateHashUnavailableCount: Int {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.stateHashUnavailableCount() } }
        return model.stateHashUnavailableTotal
    }


    // MARK: - Sync stream (record format 2.1), for the adapter while in-turn sync is on

    /// Whether this keeper records its sync stream: live, with a recorder, and in-turn sync on.
    /// The adapter asks it (through `assumeIsolated`, on the shared executor) before planning.
    package var recordsSyncStream: Bool {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.recordsSyncStream() } }
        return behavior.config.mode == .live && reevaluationRecorder != nil && syncsInTurn
    }


    // MARK: - Turn bodies: the side, the staged outputs, calls out (#700 K1b-5a)


    /// Refuses a synchronous re-entry during a turn body, from an adapter-facing entry. The
    /// entry changes nothing; this:
    /// 1. notes the failure in the set-once mailbox (the first cause noted wins);
    /// 2. closes the output gate (the attached transport, or else the bound requester), as the
    ///    adapter's own failure path does, so nothing of the interrupted turn goes out;
    /// 3. counts it.
    /// It calls nothing outside the keeper but the gate's close: the log line is written when
    /// the keeper applies the failure (`applyReentryFailure`), after control is back. The body's
    /// `callOut` sees the count grow and ends the land before the body reads the call's answer;
    /// `withTurn`'s backstop does it for any other path.
    private func noteReentry(through entry: String) {
        let reported = sentinel.noteRefusal(through: entry)
        notePendingFailure(reported)
        sentinel.closeGate(transport ?? boundSyncRequester, for: reported)
    }



    /// Tests: re-entries refused so far.
    package var reentryViolationsForTesting: Int { sentinel.reentryViolations }

    /// Tests: refused re-entries the backstop applied (`applyLateReentry`).
    package var lateReentriesAppliedForTesting: Int { sentinel.lateReentriesApplied }
    /// Tests: how many refused re-entries a `callOut` applied in its own call.
    package var reentriesAppliedInCallForTesting: Int { sentinel.reentriesAppliedInCall }

    /// Tests: turn bodies running now (0 outside a body).
    package var bodyDepthForTesting: Int { sentinel.bodyDepth }

    /// Tests: the recorder submission tracker (its count and trace).
    package var recorderSubmissionsForTesting: ReevaluationSubmissionTracker { recorderSubmissions }

    /// Tests: join sync turns scheduled, counted where they are scheduled (before the turn's own
    /// guards could retire it).
    package var joinSyncTurnsScheduledForTesting: Int { modelCounter("joinSyncTurnsScheduledForTesting", refused: 0) { $0.joinSyncTurnsScheduledForTesting } }

    /// Tests: marks the land draining with `cause`, as the land's stop does first, without
    /// starting the drain. In one turn, as every production drain start does, it also clears
    /// `players`, the player services and the rejoin reservations, so no test reaches a state
    /// production can't (Review on #966: the OnJoin append's drain branch asserts the clears).
    package func markDrainingForTesting(cause: LandDestructionCause) {
        // The core path: the same body in a core step, stepped before the send returns, as
        // `failLandForTesting` (Review r2 on #1074).
        if let liveTurns {
            forwardSync(to: liveTurns) { core in
                core.bindOwned()
                core.sendNoted(.markDrainingForTesting(cause))
            }
            return
        }
        withTurn { m, side, _ in
            side.sharedDrainFlag.set(cause: cause)
            m.players.removeAll()
            m.noteEntriesCleared(behavior)
            side.playerServices.removeAll()
            m.rejoinReservations.removeAll()
        }
    }

    /// Tests: only the drain flag, from inside a turn body, where `markDrainingForTesting`'s own
    /// turn would nest: a transport's re-entry during a sync phase (`KeeperTurnSkeletonTests`).
    /// No join's OnJoin resolvers run across it, so it never reaches the OnJoin append's drain
    /// branch, whose assert expects the clears.
    package func setDrainFlagInBodyForTesting(cause: LandDestructionCause) {
        drainFlag.set(cause: cause)
    }

    /// Numbers and submits sync-stream drafts in order: an in-turn phase's (returned from
    /// `runSyncPhaseInTurn`, in the same turn), and those the adapter makes outside a phase in
    /// turn: a legacy cycle's or an initial sync's commit, a disconnect's or a superseded
    /// session's clear, each in the synchronous segment of what it describes. `outsideTurn`: as
    /// `recordSyncMarker`'s.
    ///
    /// The sync stream ends at the land failure (#535 D9): once `failure` is set nothing more
    /// is numbered or recorded, outputs, seeds and clears alike (the clears of the sessions the
    /// failure's teardown closes included). Replay stops at the failure's tick, so nothing after
    /// it is verified. The failing turn's drafts submitted before `failLand` are kept.
    ///
    /// The adapter's entry. A call made while a turn body runs (a callback during one of the
    /// keeper's port calls) is refused and ends the land (`noteReentry`); the bodies record
    /// through `recordSyncStream`.
    package func submitSyncStream(_ drafts: [SyncStreamDraft], outsideTurn: Bool = false) {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.submitSyncStream(drafts, outsideTurn: outsideTurn) } }
        guard sentinel.bodyDepth == 0 else {
            noteReentry(through: "submitSyncStream")
            return
        }
        withTurn { m, side, outputs in
            // The drafts' factories run here; one that re-entered ends the land in this body.
            let before = sentinel.reentryViolations
            m.recordSyncStream(behavior, side, drafts, outsideTurn: outsideTurn)
            if sentinel.reentryViolations != before { _ = m.applyReentryFailure(behavior, &side, &outputs) }
        }
    }


    /// Submits `record` after every earlier submission, without waiting for it; returns the
    /// submission (nil without a recorder).
    @discardableResult


    /// Tests only: waits until every recorder submission so far is recorded.
    func waitForRecorderSubmissionsForTesting() async {
        await recorderSubmissions.waitForAll()
    }

    private var testDrainWaiterIDForTesting = UInt64.max

    /// Tests only. Doesn't wait for launched effects (resolvers, action jobs); to read what they
    /// applied, use `testPort.settle`.
    ///
    /// Waits until no tickless input task is in flight (`debugBeginWork`, counted before the
    /// call that started it returned), then until its recorder submissions are in: idle, not
    /// drained. An input a launched effect appends is applied by a later drain step (#954 5c,
    /// MF2(c)). Widening this wait to launched effects would hang the tests that hold a job on
    /// purpose; the callers' audit is #1327.
    func waitForInFlightWorkForTesting() async {
        // The core path: the core's own count (Review r1 on #1074, MF2); the keeper's model is
        // idle there. The recorder's tracker is the one the core submits through.
        if let liveTurns {
            await liveTurns.bindOwned()
            await liveTurns.waitForInFlightWorkForTesting()
            await recorderSubmissions.waitForAll()
            return
        }
        while model.debugInFlightWork > 0 {
            // Its own ID space, counting down from the top: a test's wait leaves the model's
            // `debugNextWaiterID` alone, so the differential cases' digests don't depend on
            // whether the work was still in flight when the case waited (K2-2 commit 3).
            let waiterID = testDrainWaiterIDForTesting
            testDrainWaiterIDForTesting &-= 1
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<DebugDrainOutcome?, Never>) in
                turnSide.debugDrainWaiters[waiterID] = DebugDrainWaiter(generation: nil, continuation: continuation)
            }
        }
        await recorderSubmissions.waitForAll()
    }

    /// Tests only: the next sync-stream position (how many entries were numbered).
    func syncStreamCounterForTesting() -> UInt64 {
        modelCounter("syncStreamCounterForTesting", refused: 0) { $0.syncStreamCounter }
    }




    // MARK: - Requested sync turns (#546 L2a)

    /// The adapter bound by the first sync request of a keeper never attached. Weak: the adapter
    /// holds this keeper. Cleared at the destruction's end.
    /// A box the side holds too, so a body and the refusing entries read one binding.
    private nonisolated let boundRequester: KeeperBoundRequester
    var boundSyncRequester: (any LandKeeperTransport)? { boundRequester.port }

    private func noteTransportBound() {
        model.hasHeldTransport = true
        boundRequester.object = nil
        model.syncBinding.rebind()
    }


    /// The adapter refused a call into its own turn core that would nest in that core's work
    /// (#546 B2-1, `TransportAdapter.refusesNestedCoreEntry`): a re-entry, counted and reported
    /// as one, so the land ends. Inside a keeper step the step's `callOut` sees the count move
    /// and fails the land there; outside one the pending failure is taken at the next step
    /// boundary. `gate`, the refusing adapter, closes now either way, also before the keeper is
    /// attached or a requester bound.
    package func refuseNestedQuery(through entry: String, closing gate: any LandKeeperTransport) {
        if let liveTurns {
            let reported = forwardSync(to: liveTurns) { $0.refuseNestedQuery(through: entry, closing: gate) }
            notePendingFailure(reported)
            return
        }
        let reported = sentinel.noteRefusal(through: entry)
        notePendingFailure(reported)
        sentinel.closeGate(gate, for: reported)
    }

    /// A request's ticket: the binding generation, captured by a delayed request before its delay
    /// (the repair, the lag timer's). `nil` when `port` may not request on this keeper. Failure
    /// and the drain are final, so the job reads them directly.
    package func syncTurnTicket(via port: any LandKeeperTransport) -> SyncTurnTicket? {
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.syncTurnTicket(via: port) } }
        // A failed or draining land binds no late requester (it would get `onLandDestroyed` without
        // its outputs closed); the job would reject the request anyway.
        // A re-evaluation keeper binds no requester: its sync phases are replayed (K2-3).
        return nil
    }

    /// One requested sync-only turn through `port`, now, in this job: an outside request
    /// (`syncNow()`, the adapter's lag timer and behind-commit repair, the resume). Validated, run and retired here; it never returns early because an
    /// earlier request is pending: it consumes that one (same port) before its phase runs, so the
    /// phase can arm a successor. `ticket`: a delayed request's binding generation, `nil` for an
    /// immediate one. Returns the phase's outcome, which names who delivers (`.committed`: this
    /// phase; `.deferredBackPressure`: the writer-drain retry, or the next periodic phase;
    /// `.skipped` while frozen: the resume).
    package func syncTurnNow(
        via port: any LandKeeperTransport,
        reason: SyncTurnReason,
        ticket: SyncTurnTicket? = nil
    ) -> InTurnSyncResult {
        FlowTripwire.userCode("LandKeeper.syncTurnNow")
        // The core path (4d-5 step 3a): the facade twin answers.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.syncTurnNow(via: port, reason: reason, ticket: ticket) } }
        // A request made while a turn body runs (a callback during a port call) would nest a
        // second body: refused, changing nothing here, and the land ends (`noteReentry`).
        guard sentinel.bodyDepth == 0 else {
            noteReentry(through: "syncTurnNow")
            return .skipped
        }
        model.requestedSyncTurnsForTesting[reason, default: 0] += 1
        // A re-evaluation keeper runs no requested sync-only turn: its sync phases are replayed
        // (K2-3).
        return .skipped
    }


    /// Tests: the binding a pending writer-drain retry was armed under, and the current binding.
    package var inTurnDrainRetryBindingForTesting: SyncTurnTicket? { modelCounter("inTurnDrainRetryBindingForTesting", refused: nil) { $0.inTurnDrainRetryBinding } }
    package var syncBindingForTesting: SyncTurnTicket {
        let current: SyncTurnTicket? = modelCounter("syncBindingForTesting", refused: nil) { $0.syncBinding.current }
        guard let current else { preconditionFailure("syncBindingForTesting: read from inside a step") }
        return current
    }


    // MARK: Requested sync work, for the test wait

    /// Test waiters, by id: each returns once at most its `atMost` follow-ups are pending, or when
    /// its task is cancelled (a test bounds the wait with `withinHangBound`).
    private var requestedSyncWorkWaitersForTesting: [Int: (atMost: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var nextRequestedSyncWorkWaiterForTesting = 0


    /// Tests: returns once no requested sync work is pending: no writer-drain retry, join-sync
    /// turn or requested turn armed and not yet run (its frames then are with the
    /// writer) or retired. Also returns when its task is cancelled.
    package func waitForRequestedSyncTurnsForTesting() async {
        await waitForRequestedSyncTurnsForTesting(atMost: 0)
    }

    /// Tests only. Returns once at most `count` requested follow-ups are pending (one still held,
    /// for example, while another retires), or when its task is cancelled. Interim: the core's
    /// quiescence wait (#702) replaces this.
    package func waitForRequestedSyncTurnsForTesting(atMost count: Int) async {
        // The core path (Review r1 on #1063): the core's count, not this keeper's idle model.
        if let liveTurns { await liveTurns.bindOwned(); return await liveTurns.waitForRequestedSyncWorkForTesting(atMost: count) }
        guard model.requestedSyncWork > count else { return }
        let id = nextRequestedSyncWorkWaiterForTesting
        nextRequestedSyncWorkWaiterForTesting += 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || model.requestedSyncWork <= count {
                    continuation.resume()
                    return
                }
                requestedSyncWorkWaitersForTesting[id] = (count, continuation)
            }
        } onCancel: {
            Task { await self.cancelRequestedSyncWorkWaiterForTesting(id) }
        }
    }

    private func cancelRequestedSyncWorkWaiterForTesting(_ id: Int) {
        requestedSyncWorkWaitersForTesting.removeValue(forKey: id)?.continuation.resume()
    }

    /// Tests: whether requested sync work is pending, without waiting.
    package var hasRequestedSyncWorkForTesting: Bool {
        // The core path (Review r1 on #1063): the core's count.
        if let liveTurns { return forwardSync(to: liveTurns) { $0.hasRequestedSyncWorkForTesting() } }
        return model.requestedSyncWork > 0
    }

    // MARK: - In-turn sync: tickless input turns

    var tickIdleWaiters: [CheckedContinuation<Void, Never>] = []


    /// Ends the land on a failure it can't recover from (#535). Synchronous, and called only
    /// inside a turn, in the segment where the failure is seen, so no await separates any of
    /// this from the failure:
    /// - the mark: the drain flag is set with cause `.failed` and the failure stored (the first
    ///   failure wins; a land already draining for another cause keeps that cause), so every
    ///   `isDraining` check refuses from here and no tick starts;
    /// - the settle: every queued input is dropped (its caller gets `.landClosed`), action jobs
    ///   in their resolvers are cancelled, held intake is released to be rejected, and
    ///   `forceShutdown` waiters are resumed;
    /// - the teardown's synchronous part: the players are cleared without OnLeave (decision D4),
    ///   and `drainTask` is installed, so a later `forceShutdown` or `shutdownIfIdle` joins it.
    ///   The task tells the transport (`landDidFail`, which returns once the sessions are
    ///   closed) and then runs the existing drain: destroy handlers and save see `.failed`.
    ///
    /// The position's tick is filled here when the reporter didn't know it.
    /// The transport reports a failure that ends the land (#535), from outside a turn: the legacy
    /// sync path's plan throw, or an output it couldn't encode. The failure is queued as a turn
    /// input; the turn that applies it ends the land (`failLand`), so keeper state changes only in
    /// a turn. Dropped when the land is already draining: the first cause stays.
    ///
    /// The plan's lifecycle ticket isn't needed: a transport serves one keeper instance, and a
    /// further failure of the same instance is a no-op (the first failure wins).
    package func submitLandFailure(_ failure: LandFailure) {
        if let liveTurns { return forwardSync(to: liveTurns) { $0.submitLandFailure(failure) } }
        // A re-evaluation keeper's failures come from its replay, not from a transport (K2-3).
    }

    private var nextFailureWaiterForTesting: UInt64 = 0

    /// Test hook: returns true once the land has failed (at once if it already has), or false
    /// after `hangBound` if it never does, so a test of a failure that doesn't happen fails
    /// instead of hanging. Event-driven: a submitted failure is applied by a turn that runs
    /// after the submitter returns; the bound is only a hang guard.
    @discardableResult
    package func waitForFailureForTesting(hangBound: Duration = .seconds(30)) async -> Bool {
        // The core path (4d-5 PR B, 3c): the waiter parks on the shared flag the core sets.
        if liveTurns != nil { return await drainFlag.waitForFailureForTesting(hangBound: hangBound) }
        guard failure == nil else { return true }
        nextFailureWaiterForTesting += 1
        let id = nextFailureWaiterForTesting
        let expiry = Task { [weak self] in
            try? await safeTaskSleep(for: hangBound)
            await self?.expireFailureWaiterForTesting(id)
        }
        defer { expiry.cancel() }
        return await withCheckedContinuation { turnSide.failureWaitersForTesting[id] = $0 }
    }

    private func expireFailureWaiterForTesting(_ id: UInt64) {
        turnSide.failureWaitersForTesting.removeValue(forKey: id)?.resume(returning: false)
    }

    /// Test hook: reports `failure` as a further producer would (part A has one producer, the
    /// in-turn plan throw), so a test can drive a second failure or one after a stop began.
    package func failLandForTesting(_ failure: LandFailure) {
        // The core path (4d-5 PR B, Review r1 MF2): the test-only `.failLandForTesting`, whose step
        // calls `failLand`, stepped before the send returns, as this hook applies the failure
        // before it returns. Bound, not started: the hook starts no initialization.
        if let liveTurns {
            forwardSync(to: liveTurns) { core in
                core.bindOwned()
                core.sendNoted(.failLandForTesting(failure))
            }
            return
        }
        // In a turn, as every failure is applied: a callback from the gate close is refused.
        withTurn { m, side, outputs in m.failLand(behavior, &side, &outputs, failure) }
    }


    /// `forceShutdown` on a tickless land, waiting for its shutdown input's turn, or for the
    /// input to be dropped by a drain that started first.



    private func configureSyncLoop(interval: Duration) {
        syncTask?.cancel()
        let phaseOffset = loopPhaseOffset(interval: interval)
        actorSyncPhaseOffset = phaseOffset
        // Weak across the sleep, as the tick loop (#910).
        syncTask = Task { [weak self] in
            if phaseOffset > .zero {
                try? await safeTaskSleep(for: phaseOffset)
            }

            var nextSyncTime = ContinuousClock.now + interval

            while !Task.isCancelled {
                let now = ContinuousClock.now

                // If we're already past the scheduled time, execute immediately
                // Otherwise, sleep until the scheduled time
                if now < nextSyncTime {
                    try? await safeTaskSleep(until: nextSyncTime)
                }

                guard let keeper = self else { return }
                await keeper.runSync()

                // Fixed-rate scheduling: calculate next time from the scheduled time, not from now
                // This maintains a consistent sync rate even if execution takes longer than interval
                // If execution time exceeds interval, we skip ahead to maintain the rate
                nextSyncTime = nextSyncTime + interval

                // If we're still behind schedule after skipping, continue skipping
                // This prevents the loop from getting stuck if execution time consistently exceeds interval
                while nextSyncTime <= ContinuousClock.now {
                    nextSyncTime = nextSyncTime + interval
                }
            }
        }
    }

    private func runSync() async {
        // Check if task was cancelled before executing sync
        // This prevents sync from running after shutdown has started
        guard !Task.isCancelled else { return }

        // Double-check: if syncTask is nil, we're in shutdown, don't run
        guard syncTask != nil else { return }

        // The only sync while frozen is the settle cycle run by the transport.
        guard !model.debugFrozen else { return }

        // Execute optional read-only callback if provided
        // This callback is read-only and should NOT modify state
        if let handler = behavior.ops.sync {
            model.runSyncHandler(behavior, turnSide, handler)
        }

        // A re-evaluation keeper has no transport to sync through (decision A): only the sync
        // handler above runs. A live keeper syncs on its core (K2-3).
    }




    /// The timer's drain, only while its ticket is still the current one: a timer whose ticket
    /// was cancelled or replaced after its own check would drain on a stale deadline. The check
    /// and `shutdownIfIdle`'s emptiness check and drain flag are one synchronous segment.
    func destroyTimerFired(_ ticket: DestroyTicket) async {
        guard turnSide.destroyTicket === ticket else { return }
        // A leave in flight or a reservation is a player not yet done with the room (#1167): the
        // firing is spent, and the end of the last of them starts the timer over.
        if model.players.isEmpty, !model.leavesInFlight.isEmpty || !model.rejoinReservations.isEmpty || model.hasJoinInFlight {
            turnSide.destroyFiringIgnored = true
            return
        }
        await shutdownIfIdle(cause: .emptyTimeout)
    }


    // Note: isEventAllowed is no longer needed as we use registry-based validation
}

// MARK: - The keeper's types (#1097 step 1: hoisted from `LandKeeper`)

/// Unified pending item for every input kind (`package`: nothing public takes or returns it).
@PlainData
package enum KeeperPendingItem: Sendable {
    case action(KeeperPendingActionItem)
    case clientEvent(KeeperPendingClientEventItem)
    case lifecycle(PendingLifecycleItem)
    case serverInput(KeeperPendingServerInputItem)
    /// `forceShutdown`'s turn (#382): recorded as the lifecycle event kind `"shutdown"`.
    case shutdown(KeeperPendingShutdownItem)
    /// A failure the transport reported from outside a turn (`submitLandFailure`, #535): the
    /// turn that applies it ends the land. Not an input: it isn't recorded as one.
    case landFailure(KeeperPendingLandFailureItem)
    /// A flow's `.inputTurn` result (#954 plan rev 0.5.8, 5b-2a): the turn that applies pending
    /// items in order runs the flow's link at this place (`flowInputTurn`). Its own record is
    /// the flow's (the join's, 5b-2b); the item itself isn't recorded.
    case flowInputTurn(KeeperPendingFlowInputTurnItem)
}

/// A flow's appended `.inputTurn` result (#954 5b-2a): the engine's input-turn number, under the
/// keeper's sequence taken when it was appended.
@PlainData
package struct KeeperPendingFlowInputTurnItem: Sendable {
    /// The item's identity in the pending list. Its record number when `numbered`; otherwise
    /// `-(engineSequence + 1)`, unique and never recorded (#954 5b-2b, case 12).
    package let sequence: Int64
    package let engineSequence: UInt64
    package let resolvedAtTick: Int64
    /// Whether the item took a record number (`sequence`): a join's does when the land has
    /// OnJoin, whose input it becomes.
    package var numbered: Bool = true
    /// An unnumbered item's place: after the number last taken before it was appended.
    package var orderAfter: Int64 = 0
}

/// A transport-reported failure (#535), queued as a turn input so it is applied in a turn.
@PlainData
package struct KeeperPendingLandFailureItem: Sendable {
    package let sequence: Int64
    package let resolvedAtTick: Int64
    package let failure: LandFailure
}

/// A server input (#387), taken at submit: the system identity applies it.
@PlainData
package struct KeeperPendingServerInputItem: Sendable {
    package let sequence: Int64
    package let typeIdentifier: String
    /// The record form's canonical MessagePack bytes: what the record writes, never a
    /// re-encode of `decoded`, which can differ from it (#700 K1a, K1-Q4 (a)).
    package let bytes: Data
    /// `payload` decoded as the handler's type, once: at submit live (where a failure is
    /// refused, so live holds a value), when the item is built in replay (where a failure is
    /// kept, and thrown when the item is applied).
    package let decoded: DecodedServerInput
    package let resolvedAtTick: Int64
}

/// The forced shutdown's input (#382). Its turn clears the players without OnLeave, drops
/// every input still queued and starts the drain, in one synchronous segment
/// (`applyInputs`).
@PlainData
package struct KeeperPendingShutdownItem: Sendable {
    package let sequence: Int64
    package let resolvedAtTick: Int64
}

@PlainData
public enum LifecycleKind: String, Codable, Sendable {
    case initialize
    case join
    case leave
}

@PlainData
public struct PendingLifecycleItem: Sendable {
    public let sequence: Int64
    public let kind: LifecycleKind
    public let playerID: PlayerID?
    public let clientID: ClientID?
    public let sessionID: SessionID?
    public let deviceID: String?
    public let isGuest: Bool?
    public let metadata: [String: String]
    /// The resolver outputs: produced live, or read from a record in replay.
    package let heldResolverOutputs: [String: HeldResolverOutput]
    public let resolvedAtTick: Int64

    public init(
        sequence: Int64,
        kind: LifecycleKind,
        playerID: PlayerID?,
        clientID: ClientID?,
        sessionID: SessionID?,
        deviceID: String?,
        isGuest: Bool?,
        metadata: [String: String],
        resolverOutputs: [String: any ResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.init(
            sequence: sequence, kind: kind, playerID: playerID, clientID: clientID, sessionID: sessionID,
            deviceID: deviceID, isGuest: isGuest, metadata: metadata,
            heldResolverOutputs: resolverOutputs.mapValues { .live($0) }, resolvedAtTick: resolvedAtTick
        )
    }

    /// An item whose outputs are held as they were produced or read.
    package init(
        sequence: Int64,
        kind: LifecycleKind,
        playerID: PlayerID?,
        clientID: ClientID?,
        sessionID: SessionID?,
        deviceID: String?,
        isGuest: Bool?,
        metadata: [String: String],
        heldResolverOutputs: [String: HeldResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.sequence = sequence
        self.kind = kind
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.deviceID = deviceID
        self.isGuest = isGuest
        self.metadata = metadata
        self.heldResolverOutputs = heldResolverOutputs
        self.resolvedAtTick = resolvedAtTick
    }
}

@PlainData
package struct KeeperPendingActionItem: Sendable {
    package let sequence: Int64
    /// The action as the apply step runs it (#521, #700 K1a): decoded at intake live, and
    /// when replay builds the item. A recorded payload that doesn't decode is kept as its
    /// failure, thrown when the item is applied, where a decode at apply threw before.
    package let decoded: DecodedAction
    /// The handler's position in `definition.actionHandlers` (#700 K1b-1, F9): found at
    /// intake, or by the recorded type identifier in replay, so it is known even when the
    /// payload didn't decode. Nil on a hand-built item, whose handler is found by its value's
    /// type when it is applied.
    package let handlerIndex: ActionHandlerIndex?
    /// The bytes the record keeps (#700 K1a): set only when the land records inputs, and on
    /// a hand-built item, whose init computes them to decode its action.
    package let recorded: RecordedPayloadBytes?
    package let playerID: PlayerID
    package let clientID: ClientID
    package let sessionID: SessionID
    /// The resolver outputs: produced live, or read from a record in replay.
    package let heldResolverOutputs: [String: HeldResolverOutput]
    package let resolvedAtTick: Int64

    /// A hand-built action (K1-Q8 (a)): it has no client bytes, so it is encoded once as
    /// canonical JSON, and the item holds the value those bytes decode to, recording or not.
    package init<A: ActionPayload>(
        sequence: Int64,
        action: A,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        resolverOutputs: [String: any ResolverOutput],
        resolvedAtTick: Int64
    ) throws {
        let recorded = try RecordedPayloadBytes(typed: action)
        self.init(
            sequence: sequence,
            decoded: .value(try JSONDecoder().decode(A.self, from: recorded.bytes)),
            handlerIndex: nil,
            recorded: recorded,
            playerID: playerID,
            clientID: clientID,
            sessionID: sessionID,
            heldResolverOutputs: resolverOutputs.mapValues { .live($0) },
            resolvedAtTick: resolvedAtTick
        )
    }

    package init(
        sequence: Int64,
        decoded: DecodedAction,
        handlerIndex: ActionHandlerIndex?,
        recorded: RecordedPayloadBytes?,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        heldResolverOutputs: [String: HeldResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.sequence = sequence
        self.decoded = decoded
        self.handlerIndex = handlerIndex
        self.recorded = recorded
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.heldResolverOutputs = heldResolverOutputs
        self.resolvedAtTick = resolvedAtTick
    }

    /// This item with other resolver outputs and tick, its value and bytes kept.
    package func with(heldResolverOutputs: [String: HeldResolverOutput], resolvedAtTick: Int64) -> KeeperPendingActionItem {
        KeeperPendingActionItem(
            sequence: sequence,
            decoded: decoded,
            handlerIndex: handlerIndex,
            recorded: recorded,
            playerID: playerID,
            clientID: clientID,
            sessionID: sessionID,
            heldResolverOutputs: heldResolverOutputs,
            resolvedAtTick: resolvedAtTick
        )
    }
}

/// A client event's payload as its item holds it.
@PlainData
package enum KeeperPendingClientEventPayload: Sendable {
    /// Decoded at intake live, or when replay built the item (#521, #700 K1a).
    case decoded(any ClientEventPayload)
    /// A payload that didn't decode: a recorded one when replay built the item, or, live, one
    /// whose descriptor has no decode (the public descriptor init's), decoded with the
    /// descriptor's type at intake. The event is dropped at apply, as its handler dropped it
    /// when it decoded there (a nesting refusal is also logged and counted, #362).
    case failed(RecordedPayloadDecodeFailure)
}

@PlainData
package struct KeeperPendingClientEventItem: Sendable {
    package let sequence: Int64
    /// The event's wire type, its descriptor's name.
    package let typeIdentifier: String
    package let payload: KeeperPendingClientEventPayload
    /// The bytes the record keeps (#700 K1a): set only when the land records inputs.
    package let recorded: RecordedPayloadBytes?
    package let playerID: PlayerID
    package let clientID: ClientID
    package let sessionID: SessionID
    package let resolvedAtTick: Int64

    package init(
        sequence: Int64,
        typeIdentifier: String,
        payload: KeeperPendingClientEventPayload,
        recorded: RecordedPayloadBytes?,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        resolvedAtTick: Int64
    ) {
        self.sequence = sequence
        self.typeIdentifier = typeIdentifier
        self.payload = payload
        self.recorded = recorded
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.resolvedAtTick = resolvedAtTick
    }
}

public struct PendingAction<ID: Hashable & Sendable>: Sendable {
    public let id: ID
    public let action: AnyCodable
    public let actionType: any ActionPayload.Type
    public let playerID: PlayerID
    public let clientID: ClientID
    public let sessionID: SessionID
    public let resolverOutputs: [String: any ResolverOutput]
    public let resolvedAtTick: Int64

    public init(
        id: ID,
        action: AnyCodable,
        actionType: any ActionPayload.Type,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        resolverOutputs: [String: any ResolverOutput],
        resolvedAtTick: Int64
    ) {
        self.id = id
        self.action = action
        self.actionType = actionType
        self.playerID = playerID
        self.clientID = clientID
        self.sessionID = sessionID
        self.resolverOutputs = resolverOutputs
        self.resolvedAtTick = resolvedAtTick
    }
}

/// Tests only (#700 K2-1b): the initialization's and the drain's flags, read while a test
/// holds one of their awaits.
struct KeeperLifecycleFlagsForTesting: Sendable, Equatable {
    var didInitialize: Bool
    /// `InitializationPhase.applied`: OnInitialize set the state up. It differs from
    /// `didInitialize` in `.recording`, `.finishing` and `.startingLoops` (applied, not
    /// over), where the drain's `stateIsSetUp` reads it, and in `.failed` and
    /// `.abandonedByDrain` (over, not applied), where `initializationFailure` guards the
    /// drain first.
    var initializationApplied: Bool
    var initializationFailed: Bool
    var destroyHandlersStarted: Bool
    var destructionFinished: Bool
    var pendingInputs: Int
    var tickLoopConfigured: Bool
    var hasBoundRequester: Bool
}

/// The fence of a settle turn: the freeze generation it settles and its deadline.
package struct KeeperSettleFence: Sendable {
    package let generation: UInt64
    package let deadline: ContinuousClock.Instant

    package init(generation: UInt64, deadline: ContinuousClock.Instant) {
        self.generation = generation
        self.deadline = deadline
    }
}

/// What the core's settle did (#1097 step 4: not generic; the facade's
/// `LandSettleTurnOutcome<State>` gives the state back typed).
package enum KeeperSettleTurnOutcome: Sendable {
    /// The settle phase ran on `state`, the copy taken in the turn, with the last committed
    /// tick and the transport's membership epoch read in the same segment. `planned`: false
    /// for a land with no members (nothing was planned and the dirty flags stay).
    case settled(state: any StateNodeProtocol, tickId: Int64, membershipEpoch: UInt64, planned: Bool)
    /// The settle's deadline passed.
    case timedOut
    /// `generation` is no longer the active freeze, or the land isn't frozen.
    case released
    /// The land isn't live, failed (its failure) or is draining (nil).
    case closed(LandFailure?)
    /// The transport refused the settle; nothing was planned.
    case refused(InTurnSettleRefusal)
    /// The settle's plan threw; the land ended in this turn on this failure.
    case failed(LandFailure)
}

/// What `LandKeeper.settleTurn(via:fence:)` did: the core's outcome with the state typed.
package enum LandSettleTurnOutcome<State: StateNodeProtocol>: Sendable {
    /// See `KeeperSettleTurnOutcome.settled`.
    case settled(state: State, tickId: Int64, membershipEpoch: UInt64, planned: Bool)
    /// The settle's deadline passed.
    case timedOut
    /// `generation` is no longer the active freeze, or the land isn't frozen.
    case released
    /// The land isn't live, failed (its failure) or is draining (nil).
    case closed(LandFailure?)
    /// The transport refused the settle; nothing was planned.
    case refused(InTurnSettleRefusal)
    /// The settle's plan threw; the land ended in this turn on this failure.
    case failed(LandFailure)

    /// The core's outcome, one case for one; the only map. The core's state is this land's.
    init(_ outcome: KeeperSettleTurnOutcome) {
        switch outcome {
        case let .settled(state, tickId, membershipEpoch, planned):
            self = .settled(state: state as! State, tickId: tickId, membershipEpoch: membershipEpoch, planned: planned)
        case .timedOut: self = .timedOut
        case .released: self = .released
        case let .closed(failure): self = .closed(failure)
        case let .refused(refusal): self = .refused(refusal)
        case let .failed(failure): self = .failed(failure)
        }
    }
}

/// What a join carries from its insert to its OnJoin append (J3 → J4).
struct KeeperOnJoinCapture: Sendable {
    let playerID: PlayerID
    let clientID: ClientID
    let sessionID: SessionID
    let services: LandServices
    /// The identity the OnJoin input gets.
    let deviceID: String?
    let isGuest: Bool
    let metadata: [String: String]
    /// Whether the resolvers' context gets the identity too (the reporting join's does).
    let contextCarriesIdentity: Bool
    let entryGeneration: Epoch
    let sequence: Int64
    let resolvedAtTick: Int64
}

/// The drain's requests (#700 K2-1b): each segment returns the await it needs.
enum KeeperDrainRequest: Sendable {
    case waitForTick
    case runDestroyResolvers(KeeperDestroyHandlerStep)
    case runAfterFinalize(KeeperAfterFinalizeStep)
    /// `onLandDestroyed`, then `drainFinished` and the detach.
    case notifyTransport
}

/// The destroy handlers in their order; the drain runs those the land declares.
enum KeeperDestroyHandlerKind: Int, Sendable {
    case onDestroyWhenEmpty
    case onFinalize
    case afterFinalize

    var name: String {
        switch self {
        case .onDestroyWhenEmpty: return "onDestroyWhenEmpty"
        case .onFinalize: return "OnFinalize"
        case .afterFinalize: return "AfterFinalize"
        }
    }
}

/// A destroy handler (OnDestroyWhenEmpty, OnFinalize) whose resolvers run: built in the
/// segment the handler's turn follows, from the State it will see. The handler itself is looked
/// up in `LandOps` by `kind` when the step applies (#1097 step 4).
struct KeeperDestroyHandlerStep: Sendable {
    let kind: KeeperDestroyHandlerKind
    let ctx: LandContext
    let resolvers: [any AnyResolverExecutor]
    let resolverContext: ResolverContext
    /// The drain's one detached generator (`drainAfterTicks`).
    let random: DeterministicRngService
}

/// AfterFinalize, with the snapshot it gets.
struct KeeperAfterFinalizeStep: Sendable {
    let snapshot: any StateNodeProtocol
    let ctx: LandContext
    let random: DeterministicRngService
    let handler: @Sendable (any StateNodeProtocol, LandContext) async -> Void
}

/// The initialization's requests (#700 K2-1b): each segment returns the await it needs.
enum KeeperInitializeRequest {
    /// `initializeFinish`, in a turn of its own after OnInitialize's.
    case finish
    /// Re-evaluation: the record's header checks (the legacy replay path, until #612).
    case checkReplayHeader(any ReevaluationSource)
    /// Re-evaluation: OnInitialize replayed before tick 0 (legacy, until #612).
    case runReplayBeforeTickZero
    case runResolvers(KeeperInitializeResolving)
    case submitRecord(ReevaluationTickRecord)
    /// The driver configures the loops, then runs `initializeDone`.
    case startLoops
    case done
}

/// A live OnInitialize whose resolvers run: what `initializeBegin` built for it.
/// OnInitialize's stages are read from `LandOps.initialize` when the turn applies (#1097 step 4).
struct KeeperInitializeResolving: Sendable {
    let ctx: LandContext
    let sequence: Int64
    /// `sequence.next` right after the take. During the resolvers only a failure the
    /// transport reports takes a number; every intake awaits `ensureInitialized` first, and
    /// no loop runs yet (`numbersTakenOnlyByLandFailures`).
    let sequenceAfterTake: Int64
    let executors: [any AnyResolverExecutor]
    let resolverContext: ResolverContext
    /// The run's cancel handle (#955): the driver starts the task the resolvers run in through
    /// it (`start`), and a land failure during them cancels it, so the resolvers' await returns
    /// even if a resolver never does; a failure before the start starts no task. The side
    /// holds it until the resolvers' segment.
    let cancellation: KeeperInitializeResolversTask
}

/// The reporting join's requests (#700 K1b-5b §4.1): each segment returns the await it needs.
enum KeeperJoinRequest: Sendable {
    case runCanJoinResolvers(ResolverContext, LandContext)
    /// J2 decided and reserved: the driver ends the reservation on every exit, runs the
    /// `.join` hold, then J2b.
    case holdThenKickCheck(KeeperJoinDecided)
    /// The old session's leave (§4.3's flow), of the entry with `kickedGeneration`; J2c
    /// follows it.
    case kick(KeeperJoinDecided, oldClientID: ClientID, oldSessionID: SessionID?, kickedGeneration: Epoch)
    /// A leave of the player is in flight (#943), of the entry with `leavingGeneration`: the
    /// join waits for its window to end, then runs J2c, as after its own kick.
    case awaitLeave(KeeperJoinDecided, leavingGeneration: Epoch)
    /// The transport's admission, between two segments; `joinSequence` is nil without an
    /// OnJoin input (J3a), else the appended input's (J4). `entryGeneration` is the inserted
    /// entry's, which the admission publishes with the session's binding (#1055).
    case admit(KeeperJoinDecided, joinSequence: Int64?, entryGeneration: Epoch)
    case runOnJoinResolvers(KeeperJoinDecided, KeeperOnJoinCapture, ResolverContext, LandContext)
    case awaitInputTurn(KeeperJoinOutcome, sequence: Int64)
    case done(KeeperJoinOutcome)
}

/// Where a failure is read from, for the miss's log.
enum KeeperFailurePath: String {
    case slot, inputTurn, initialization
}

/// What `coreTwinForTesting` copies from its source keeper.
struct KeeperTwinSource {
    var model: KeeperModel
    var hasTransport: Bool
    var playerServices: [PlayerID: (generation: Epoch, services: LandServices)]
    var holdPoints: HoldPoints<LandKeeperHoldPoint>
    var auditOn: Bool
}

/// The leave flow's requests (#700 K1b-5b §4.3): each segment returns the await it needs.
enum KeeperLeaveRequest: Sendable {
    case runOnLeaveResolvers(KeeperLeaveCapture, ResolverContext, LandContext)
    /// The OnLeave input's turn, on a tickless land; L3 follows it.
    case awaitInputTurn(sequence: Int64)
    case done
    /// The OnLeave was dropped because a drain started during its resolvers (#1167): the
    /// caller gets `LandInputRejection.landClosed`, not a success.
    case droppedByDrain
}

/// What the leave carries across its awaits: the outgoing entry, read in L1.
struct KeeperLeaveCapture: Sendable {
    let playerID: PlayerID
    /// The leaving entry's generation: the leave in flight's marker (#943).
    let entryGeneration: Epoch
    let clientID: ClientID
    let sessionID: SessionID
    let deviceID: String?
    let isGuest: Bool
    let metadata: [String: String]
    let sequence: Int64
    let resolvedAtTick: Int64
}

/// What the action intake's segment hands its driver (#700 K1b-5b, plan §4.4).
enum KeeperActionIntakeRequest {
    /// Tickless and delivered: the driver awaits the input turn that applies it, then ends
    /// the work count the segment began.
    case awaitInputTurn(sequence: Int64)
    /// Answered without an await: a job started (`.pending`), or a tick land's ACK.
    case done(ActionSubmission)
}

/// Where a handler call's `ctx.random` draws from.
enum KeeperHandlerRandom {
    /// The land's generator: a handler that replay repeats from the record. The draws are
    /// written back to `landRandom` when the call returns.
    case step
    /// A service that isn't written back: a handler that replay doesn't repeat (CanJoin,
    /// the sync handler, the drain's handlers).
    case detached(DeterministicRngService)
}

/// What applying pending items produced, for recording and output.
struct KeeperAppliedInputs {
    let executingTickId: Int64
    var recordedActions: [ReevaluationRecordedAction] = []
    var recordedClientEvents: [ReevaluationRecordedClientEvent] = []
    var recordedLifecycleEvents: [ReevaluationRecordedLifecycleEvent] = []
    var recordedServerInputs: [ReevaluationRecordedServerInput] = []
    /// The recorded inputs' sequences in apply order, across the four lists (a tickless
    /// land's pass, `ReevaluationRecordedPass`).
    var appliedOrder: [Int64] = []
    /// A leave ran: the legacy path follows with a broadcast-only sync.
    var shouldSyncBroadcastOnly = false
    /// The inputs whose handler refused them (`validate` threw), in apply order (#586).
    var rejected: [Int64] = []

    init(executingTickId: Int64) {
        self.executingTickId = executingTickId
    }

    var isEmpty: Bool {
        recordedActions.isEmpty && recordedClientEvents.isEmpty && recordedLifecycleEvents.isEmpty
            && recordedServerInputs.isEmpty
    }
}

enum KeeperAppliedItem {
    case action(response: any ResponsePayload)
    case other
    case skipped
}

/// What `applyInputs` did: the records (failed inputs included) and each input's outcome.
struct KeeperInputApplication {
    var applied: KeeperAppliedInputs
    /// Every input's outcome, by sequence: its response (empty for non-actions) or its error.
    var outcomes: [Int64: Result<InputOutcome, any Error>]
    var failureCount: Int
    /// How many of the batch's items were consumed: the batch ends at a shutdown or a land
    /// failure (#535), and the items after it were dropped by the settle, not applied.
    var consumed: Int
    /// The flow items' commit answers (#954 5b-2a), for the turn body to send last
    /// (`answerFlowHandoffs`), once the turn has decided whether it ended the land.
    var flowHandoffs: [FlowHandoff] = []
    /// The join drains' refusals (#954 5b-2b, plan §7.5): `landShuttingDown`, sent as they are,
    /// since the land's failure they answer is the batch end's own.
    var flowRefusals: [FlowHandoff] = []
}

/// What a tick turn leaves for the work after it (the recorder).
struct KeeperTickTurnOutput {
    let record: ReevaluationTickRecord
}

/// What initialization's turn body leaves for the work after it.
fileprivate struct KeeperInitializeTurnOutput {
    let record: ReevaluationRecordedInitialize?
    let marker: ReevaluationRecordedSyncMarker?
}

/// What a call out of the keeper returned: its answer, or, when the callee re-entered the
/// keeper and was refused, only the failure. A refused call's answer is never readable.
enum KeeperCallOutcome<Answer> {
    case answered(Answer)
    case refused(LandFailure)
}

/// How a turn goes on after its apply segment (#704; #716 adds its depth check).
enum KeeperApplyEnd: Equatable {
    /// Nothing ended the land: the turn's outputs go out.
    case proceed
    /// The land ended in this step: the turn takes its failure branch, with no events and
    /// no sync.
    case ended
}

/// What an input turn did: its record and the inputs it applied (a failed one included).
struct KeeperInputTurnOutcome {
    var record: ReevaluationTickRecord
    var appliedItems: [KeeperPendingItem]
    /// Whether a leave asks for a broadcast-only sync (the legacy path's flag).
    var syncBroadcastOnly: Bool
}

/// Set-once flag readable from any isolation (`LandKeeper.isDraining`).
final class KeeperDrainFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var setCause: LandDestructionCause?
    private var setFailure: LandFailure?
    // Tests only (the core path's twins of the keeper's failure and drain-start waits, 4d-5
    // PR B, 3c). Each waiter is registered after a check of the flag in the same lock section,
    // and each continuation leaves its table under the lock before it is resumed, outside it:
    // no lost wakeup, no double resume.
    private var drainWasRequested = false
    private var failureWaiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var drainStartedWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    /// Waiters whose bound or cancel came before they parked: they return at once.
    private var endedBeforeParking: Set<UInt64> = []
    private var nextWaiter: UInt64 = 0

    var isSet: Bool { cause != nil }

    /// Tests: called after a failure or drain-start waiter parked, outside the lock: the park's
    /// event, so a test needs no spin (Review r1 on #1063).
    private var onWaiterParked: (@Sendable () -> Void)?
    func onWaiterParkedForTesting(_ hook: (@Sendable () -> Void)?) { lock.withLock { onWaiterParked = hook } }

    /// Tests: the parked failure and drain-start waiters.
    var waiterCountsForTesting: (failure: Int, drainStarted: Int) {
        lock.withLock { (failureWaiters.count, drainStartedWaiters.count) }
    }

    var cause: LandDestructionCause? {
        lock.lock()
        defer { lock.unlock() }
        return setCause
    }

    var failure: LandFailure? {
        lock.lock()
        defer { lock.unlock() }
        return setFailure
    }

    /// Sets the flag; the first cause stays.
    func set(cause: LandDestructionCause) {
        lock.lock()
        if setCause == nil { setCause = cause }
        lock.unlock()
    }

    /// Sets the flag with cause `.failed` and stores `failure`, if no cause was set yet.
    /// Returns whether this call set it.
    func setFailed(_ failure: LandFailure) -> Bool {
        let waiters: [CheckedContinuation<Bool, Never>]? = lock.withLock {
            guard setCause == nil else { return nil }
            setCause = .failed
            setFailure = failure
            defer { failureWaiters.removeAll() }
            return Array(failureWaiters.values)
        }
        guard let waiters else { return false }
        for waiter in waiters { waiter.resume(returning: true) }
        return true
    }

    /// The core's drain was requested (its `drainRequested`, set where the keeper installs its
    /// `drainTask`): resumes the drain-start waiters once.
    func noteDrainRequested() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !drainWasRequested else { return [] }
            drainWasRequested = true
            defer { drainStartedWaiters.removeAll() }
            return Array(drainStartedWaiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }

    private func newWaiterID() -> UInt64 {
        lock.withLock {
            nextWaiter &+= 1
            return nextWaiter
        }
    }

    /// Tests (the core path's `waitForFailureForTesting`): true once a failure is set, false at
    /// `hangBound`. A cancelled caller still waits for one of the two, as the keeper's does.
    func waitForFailureForTesting(hangBound: Duration) async -> Bool {
        let id = newWaiterID()
        let expiry = Task {
            try? await safeTaskSleep(for: hangBound)
            guard !Task.isCancelled else { return }
            self.endFailureWaiter(id)
        }
        defer { expiry.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let (answer, parked): (Bool?, (@Sendable () -> Void)?) = lock.withLock {
                if setFailure != nil { return (true, nil) }
                if endedBeforeParking.remove(id) != nil { return (false, nil) }
                failureWaiters[id] = continuation
                return (nil, onWaiterParked)
            }
            if let answer { continuation.resume(returning: answer) }
            parked?()
        }
    }

    private func endFailureWaiter(_ id: UInt64) {
        let waiter: CheckedContinuation<Bool, Never>? = lock.withLock {
            if let waiter = failureWaiters.removeValue(forKey: id) { return waiter }
            if setFailure == nil { endedBeforeParking.insert(id) }
            return nil
        }
        waiter?.resume(returning: false)
    }

    /// Tests (the core path's `waitUntilDrainStartedForTesting`): returns once the core's drain
    /// was requested, or when the caller is cancelled, as the keeper's.
    func waitUntilDrainRequestedForTesting() async {
        let id = newWaiterID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let (ready, parked): (Bool, (@Sendable () -> Void)?) = lock.withLock {
                    if drainWasRequested || endedBeforeParking.remove(id) != nil { return (true, nil) }
                    drainStartedWaiters[id] = continuation
                    return (false, onWaiterParked)
                }
                if ready { continuation.resume() }
                parked?()
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                if let waiter = drainStartedWaiters.removeValue(forKey: id) { return waiter }
                if !drainWasRequested { endedBeforeParking.insert(id) }
                return nil
            }
            waiter?.resume()
        }
    }
}

/// Why a land's destruction started (`LandKeeper.destructionCause`).
public enum LandDestructionCause: String, Codable, Sendable, Hashable {
    /// The land stayed empty for its `DestroyWhenEmpty` delay.
    case emptyTimeout
    /// `forceShutdown`: a server shutdown (`LandManager.shutdownAllLands`) or a test harness.
    case forceShutdown
    /// Its initialization failed (#104): torn down without the destroy handlers.
    case initializationFailed
    /// A failure it couldn't recover from ended it (#535, `LandKeeper.failure`): its sessions
    /// closed with 4016, and no OnLeave ran.
    case failed
}

extension KeeperPendingItem {
    /// The input's sequence number (shared counter across inputs and server events).
    var sequence: Int64 {
        switch self {
        case let .action(item): return item.sequence
        case let .clientEvent(item): return item.sequence
        case let .lifecycle(item): return item.sequence
        case let .serverInput(item): return item.sequence
        case let .shutdown(item): return item.sequence
        case let .landFailure(item): return item.sequence
        case let .flowInputTurn(item): return item.sequence
        }
    }

    /// Where the item runs among its tick's items: its sequence, or for an unnumbered flow item
    /// the number before it, ranked after that number's own item, then by engine order.
    var orderKey: (Int64, Int, UInt64) {
        if case let .flowInputTurn(item) = self, !item.numbered { return (item.orderAfter, 1, item.engineSequence) }
        return (sequence, 0, 0)
    }

    /// Whether this is the forced shutdown's input (#382).
    var isShutdown: Bool {
        if case .shutdown = self { return true }
        return false
    }

    /// The committed tick the input is bound to; it runs in the first tick after it.
    var resolvedAtTick: Int64 {
        switch self {
        case let .action(item): return item.resolvedAtTick
        case let .clientEvent(item): return item.resolvedAtTick
        case let .lifecycle(item): return item.resolvedAtTick
        case let .serverInput(item): return item.resolvedAtTick
        case let .shutdown(item): return item.resolvedAtTick
        case let .landFailure(item): return item.resolvedAtTick
        case let .flowInputTurn(item): return item.resolvedAtTick
        }
    }
}

// MARK: - Keeper fields as plain structs (#700 K1b-1, F3)

/// The last recorded sync output's `observedTickId`, and how many outputs were recorded after it.
@PlainData
struct SyncOutputIndexCursor: Sendable {
    var observedTickId: Int64?
    var count: Int
}

/// Where a replayed record's land failure ended it: its tick, and on a tickless land its pass.
@PlainData
struct ReplayFailureEnd: Sendable {
    let tickId: Int64
    let pass: Int64?
}

/// A sync folded into the next tick: the deadline it had, and whether it was already overdue.
/// Not plain: `ContinuousClock.Instant` (F4's exception, until K2 passes the time in).
struct PendingFold: Sendable {
    let deadline: ContinuousClock.Instant
    let overdueAtFold: Bool
}

// MARK: - Turn bodies on the model (#700 K1b-5 move)

extension KeeperModel {
    /// Counts a tickless input as in-flight work until it is applied (`debugFreeze` drains it).
    mutating func debugBeginWork() {
        debugInFlightWork += 1
    }

    /// Ends one unit of in-flight work; at zero, wakes `debugFreeze`'s and the tests' waiters.
    mutating func debugEndWork(_ side: inout KeeperTurnSide) {
        debugInFlightWork -= 1
        guard debugInFlightWork == 0, !side.debugDrainWaiters.isEmpty else { return }
        // The generation in effect is drained, a stale one released, decided here.
        let active = debugActiveGeneration
        resumeDebugDrainWaiters(&side) { $0 == active ? .drained : .released }
    }

    /// The server input intake's segment (S1, #700 K1b-5b), on the model.
    mutating func serverInputIntake(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ input: any ServerInputPayload
    ) -> ServerInputOutcome {
        let ops = behavior.ops
        guard behavior.config.mode == .live else { return .refused(.notLive) }
        let typeIdentifier = String(describing: type(of: input))
        // Declared by identity, not by name alone: a same-named type from another module or
        // scope isn't the declared one.
        guard let handler = ops.serverInput(named: typeIdentifier, declaring: type(of: input))
        else { return .refused(.unknownType) }
        guard !side.isDraining else { return .refused(.draining) }
        // Live applies the form the record holds, so replay applies the same value (#387).
        let bytes: Data
        do {
            bytes = try ServerInputCodec.recordedForm(of: input)
        } catch {
            behavior.logger.error("Server input refused: its payload has no record form", metadata: [
                "landID": .string(behavior.config.actualLandID ?? ops.landID),
                "inputType": .string(typeIdentifier),
                "error": .string("\(error)"),
            ])
            return .refused(.unencodable)
        }
        let maxInFlight = side.serverInputMaxInFlight
        if maxInFlight > 0, serverInputsInFlight >= maxInFlight {
            serverInputCapRejections += 1
            behavior.logger.debug("Server input refused: the land's in-flight limit is reached", metadata: [
                "landID": .string(behavior.config.actualLandID ?? ops.landID),
                "inputType": .string(typeIdentifier),
                "limit": .stringConvertible(maxInFlight),
            ])
            return .refused(.overCap)
        }
        // Decoded once, here: the value live applies is the one replay decodes from the record.
        // After the cap, so an input refused for the cap costs no decode; before the sequence, so
        // a refused input leaves no gap in it.
        let decoded: any ServerInputPayload
        do {
            decoded = try handler.decode(bytes)
        } catch {
            behavior.logger.error("Server input refused: its record form doesn't decode back to its type", metadata: [
                "landID": .string(behavior.config.actualLandID ?? ops.landID),
                "inputType": .string(typeIdentifier),
                "error": .string("\(error)"),
            ])
            return .refused(.unencodable)
        }

        let sequence = sequence.take()
        let item = KeeperPendingItem.serverInput(KeeperPendingServerInputItem(
            sequence: sequence,
            typeIdentifier: typeIdentifier,
            bytes: bytes,
            decoded: .value(decoded),
            resolvedAtTick: lastCommittedTickId
        ))
        serverInputsInFlight += 1
        // A debug freeze doesn't refuse: the input keeps its sequence and waits outside the
        // queue until the resume. In the queue, a drain or pass already running would apply it
        // (they apply every ready input and don't stop for a freeze).
        if debugFrozen {
            serverInputsHeldWhileFrozen.append(item)
            return .accepted(sequence: sequence)
        }
        pendingItems.append(item)
        kickServerInputTurn(behavior, &side, &outputs, upTo: sequence)
        return .accepted(sequence: sequence)
    }

    /// The client event intake's segment (C1): the descriptor, the decode, the bytes, the sender
    /// check, the sequence and the append. On a tickless land it begins the event's work count
    /// and returns the sequence the driver waits for; nil on a tick land.
    mutating func clientEventIntake(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ event: AnyClientEvent,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket
    ) throws -> Int64? {
        let ops = behavior.ops
        // Check if event is registered in the client event registry
        guard let descriptor = ops.clientEventRegistry.findDescriptor(for: event.type) else {
            behavior.logger.error(
                "Client event type '\(event.type)' is not registered in ClientEvents { Register(...) }",
                metadata: [
                    "eventType": .string(event.type),
                    "landID": .string(ops.landID),
                    "playerID": .string(playerID.rawValue),
                ]
            )
            throw LandError.eventNotRegistered
        }

        // One handler per event type (#586).
        guard behavior.ops.clientEvent(for: descriptor.type) != nil else {
            behavior.logger.error(
                "No handler found for client event type '\(event.type)'",
                metadata: [
                    "eventType": .string(event.type),
                    "landID": .string(ops.landID),
                    "playerID": .string(playerID.rawValue),
                ]
            )
            throw LandError.eventNotRegistered
        }

        //
        // A descriptor with a decode refuses a payload that doesn't decode (#521, #537); a
        // recording land makes the bytes the record keeps (#700 K1a) first, since it decodes from
        // them (#1155).
        // One without (the public descriptor init's) takes the bytes first, so their refusal of a
        // payload the record can't hold (too deep, a non-finite number) stays ahead of the decode,
        // as before. Then it decodes with the descriptor's type, as its handler did at apply, and
        // holds a failure as `.failed`: the event is recorded and dropped at apply, with no error
        // to the client, as before (#700 K1b-1, F11).
        func recordedBytes() throws -> RecordedPayloadBytes? {
            do {
                return behavior.recordsInputs ? try RecordedPayloadBytes(of: event.source) : nil
            } catch {
                throw ClientEventPayloadError(eventType: event.type, underlying: error)
            }
        }
        let payload: KeeperPendingClientEventPayload
        let recorded: RecordedPayloadBytes?
        // A recording land decodes the event from the recorded bytes when they are JSON (#1155),
        // as an action is; not recording, from its source, as before.
        if let decode = descriptor.decodeClientEvent {
            do {
                try event.source.validateRecordable()
            } catch {
                throw ClientEventPayloadError(eventType: event.type, underlying: error)
            }
            recorded = try recordedBytes()
            do {
                payload = .decoded(try decode(recorded?.appliedSource ?? event.source))
            } catch {
                throw ClientEventPayloadError(eventType: event.type, underlying: error)
            }
        } else {
            recorded = try recordedBytes()
            payload = KeeperModel.decodeWithDescriptorType(descriptor, recorded?.appliedSource ?? event.source)
        }

        try side.rejectIfLandClosed()
        // Tests read the ticket each intake saw (#1055); the argument isn't built without a probe.
        side.probe?("intake-ticket \(ticket)")
        try rejectSenderIfSuperseded(behavior, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: ticket, input: event.type, probe: side.probe)

        // Allocate sequence number (shared across Action + ClientEvent + ServerEvent)
        let sequence = sequence.take()

        // Bind event to lastCommittedTickId for replay logging
        let resolvedAtTick = lastCommittedTickId

        // Create pending item and add to queue
        let pendingItem = KeeperPendingItem.clientEvent(
            KeeperPendingClientEventItem(
                sequence: sequence,
                typeIdentifier: event.type,
                payload: payload,
                recorded: recorded,
                playerID: playerID,
                clientID: clientID,
                sessionID: sessionID,
                resolvedAtTick: resolvedAtTick
            )
        )
        pendingItems.append(pendingItem)

        guard ops.tick == nil else { return nil }
        // Counted as in-flight from now until the event is applied, so `debugFreeze` drains it.
        debugBeginWork()
        // The waiter is registered right after this segment, before any suspension, so a drain
        // started by another input can't apply the event before anyone waits for it. The probe
        // is synchronous: a test learns the event is queued without a suspension between the
        // append and the waiter's registration.
        side.probe?("client-event-queued")
        return sequence
    }

    /// Intake check for actions and client events. Called on `.live` keepers only (the intake
    /// returns earlier otherwise), at intake. An action's resolvers lie between its intake and
    /// its append; its delivery checks the entry's generation instead (`deliverResolvedAction`).
    ///
    /// - `.entry(g)`, a sender the transport admitted (#1055): refused when the player has no
    ///   entry (`left`) or its entry is another generation (`replaced`): the membership the
    ///   transport checked ended between that check and this intake. No exemption for the
    ///   system IDs: a member that joined under them is fenced like any other (#1062).
    /// - `.unfenced`, a direct caller (#92, unchanged): a player with no entry passes (callers
    ///   that send before or without a join), as do the system player and client.
    ///
    /// Both then refuse a sender whose client or session differs from the entry's
    /// (`otherSender`, newest wins): a newer join of the player replaced the sender's session,
    /// or a re-registration changed the session's client without a new entry.
    ///
    /// `probe` (tests): told `"sender-refused <reason>"` for each refusal.
    mutating func rejectSenderIfSuperseded(
        _ behavior: KeeperBehavior,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket,
        input: String,
        probe: (@Sendable (String) -> Void)?
    ) throws {
        let reason: String
        let message: String
        switch (ticket, players[playerID]) {
        case (.unfenced, nil):
            return
        case (.unfenced, _) where playerID == behavior.config.systemPlayerID || clientID == behavior.config.systemClientID:
            return
        case (.entry, nil):
            reason = "left"
            message = "Input rejected: the sender's membership ended (the player left) before its intake"
        case let (.entry(generation), entry?) where entry.generation != generation:
            reason = "replaced"
            message = "Input rejected: the sender's membership ended (a later join of the player replaced it) before its intake"
        case let (_, entry?):
            let otherClient = entry.clientID.map { $0 != clientID } ?? false
            let otherSession = entry.lastSessionID.map { $0 != sessionID } ?? false
            guard otherClient || otherSession else { return }
            reason = "otherSender"
            message = "Input rejected: a newer session of the player replaced the sender's"
        }
        supersededSenderRejections += 1
        probe?("sender-refused \(reason)")
        // A refusal of a ticketed input (`left`, `replaced`) is a transport race the counter
        // records, and it repeats for every frame of a session the transport keeps bound after
        // a keeper-only leave: debug, so such a session can't flood the log. A newer session's
        // replacement (`otherSender`) stays a warning, as before #1055.
        behavior.logger.log(level: reason == "otherSender" ? .warning : .debug, "\(message)", metadata: [
            "playerID": .string(playerID.rawValue),
            "clientID": .string(clientID.rawValue),
            "sessionID": .string(sessionID.rawValue),
            "ticket": .string(ticket.description),
            "reason": .string(reason),
            "input": .string(input),
            "rejectedTotal": .stringConvertible(supersededSenderRejections),
        ])
        throw LandInputRejection.senderSuperseded
    }

    func makeContext(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        servicesOverride: LandServices? = nil,
        deviceID: String? = nil,
        isGuest: Bool? = nil,
        metadata: [String: String] = [:],
        tickId: Int64? = nil,
        resolverOutputs: [String: HeldResolverOutput] = [:],
        readsEntry: Bool = true
    ) -> LandContext {
        let ops = behavior.ops
        let baseServices = servicesOverride ?? LandServices()
        // One lookup of the entry: its services are the table's only for its generation.
        let playerSession = readsEntry ? players[playerID] : nil
        let playerServices = playerSession.flatMap { side.currentPlayerServices(of: playerID, entry: $0) }
        // A `DeterministicRngService` registered in an override or in a player's services is
        // removed too, so no context or resolver reaches an RNG instance: handlers draw from the
        // one `withHandlerStep` binds.
        var resolvedServices = behavior.services.merging(baseServices).merging(playerServices ?? LandServices())
            .removing(DeterministicRngService.self)
        // A replaying keeper drops the sinks an override or a player's join services bring
        // (#855); the land's own bag was filtered at init. A live keeper doesn't filter.
        if behavior.config.mode == .reevaluation, servicesOverride != nil || playerServices != nil {
            resolvedServices = resolvedServices.removingSinks()
        }
        // Use actual land instance ID if available, otherwise fall back to ops.landID (land type)
        let landID = behavior.config.actualLandID ?? ops.landID
        let eventRecordingTickId = tickId ?? lastCommittedTickId
        let collector = side.sharedCollector
        let lease = side.sharedSequenceLease
        return LandContext(
            landID: landID,
            playerID: playerID,
            clientID: clientID,
            sessionID: sessionID,
            services: resolvedServices,
            logger: behavior.logger,
            deviceID: deviceID ?? playerSession?.deviceID,
            isGuest: isGuest ?? playerSession?.isGuest ?? false,
            metadata: metadata.isEmpty ? (playerSession?.metadata ?? [:]) : metadata,
            tickId: tickId,
            emitEventHandler: { anyEvent, target in
                lease.emit(anyEvent, to: target, tickId: eventRecordingTickId, into: collector)
            },
            requestSyncNowHandler: {
                lease.requestSync(broadcastOnly: false, tickId: eventRecordingTickId)
            },
            requestSyncBroadcastOnlyHandler: {
                lease.requestSync(broadcastOnly: true, tickId: eventRecordingTickId)
            },
            resolverOutputs: resolverOutputs,
            serverInputs: side.serverInputs
        )
    }

    /// The context a resolver group runs with: the land's services value for `Resolver` values
    /// (#769), and today's fields for the `ContextResolver`s of CanJoin, OnJoin and OnLeave.
    func makeResolverContext(_ behavior: KeeperBehavior, _ ctx: LandContext) -> ResolverContext {
        var resolverContext = ResolverContext(landContext: ctx, currentState: state)
        resolverContext.resolverServices = behavior.resolverServices
        return resolverContext
    }

    /// Refuses a job over the session's in-flight limit or the land's or process's abandoned-
    /// resolver limit.
    func rejectIfOverActionJobLimits(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        sessionID: SessionID,
        input: String
    ) throws {
        let metrics = ResolverDeadline.metrics
        if let limit = ActionJobLimits.inFlightPerSession,
           actionJobs.values.lazy.filter({ $0.item.sessionID == sessionID }).count >= limit {
            metrics.noteInFlightLimitRejection()
            behavior.logger.warning("Action rejected: the session's in-flight limit is reached", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "input": .string(input),
                "limit": .stringConvertible(limit),
            ])
            throw ActionLimitRejection.inFlightLimit(limit: limit)
        }
        if let limit = ActionJobLimits.abandonedActionsPerLand, side.sharedAbandonmentCounter.count(.action) >= limit {
            metrics.noteLandAbandonedLimitRejection()
            behavior.logger.warning("Action rejected: the land's abandoned-resolver limit is reached", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "input": .string(input),
                "limit": .stringConvertible(limit),
            ])
            throw ActionLimitRejection.landAbandonedResolverLimit(limit: limit)
        }
        if let limit = ActionJobLimits.abandonedActions, metrics.snapshot.abandonedActions >= limit {
            metrics.noteAbandonedLimitRejection()
            behavior.logger.warning("Action rejected: the process's abandoned-resolver limit is reached", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "input": .string(input),
                "limit": .stringConvertible(limit),
            ])
            throw ActionLimitRejection.abandonedResolverLimit(limit: limit)
        }
    }

    /// The ticket an action carries: its sender's entry generation, which its delivery checks
    /// after the resolvers. A ticketed sender's is the generation it was admitted under, which
    /// the intake's check just matched, with no exemption: a member that joined under the system
    /// IDs is fenced in the resolver window too (#1055). An unfenced sender's is the entry's,
    /// none for the system sender (today's rule).
    func actionTicket(_ behavior: KeeperBehavior, for playerID: PlayerID, clientID: ClientID, sender: SenderTicket) -> KeeperActionTicket {
        if case .entry(let generation) = sender { return KeeperActionTicket(entryGeneration: generation) }
        guard playerID != behavior.config.systemPlayerID, clientID != behavior.config.systemClientID else {
            return KeeperActionTicket(entryGeneration: nil)
        }
        return KeeperActionTicket(entryGeneration: players[playerID]?.generation)
    }

    func actionTableViolations(_ side: KeeperTurnSide) -> [String] {
        let actions = side.actions
        var violations: [String] = []
        if Set(actions.jobTasks.keys) != Set(actionJobs.keys) {
            violations.append("job tasks \(actions.jobTasks.keys.sorted()) != jobs \(actionJobs.keys.sorted())")
        }
        for sequence in actions.slotWaiters.keys {
            if actionSlots[sequence] == nil { violations.append("waiter \(sequence) without a slot") }
            if actionSlots[sequence]?.result != nil { violations.append("slot \(sequence) holds a result and a waiter") }
        }
        var owners: [FailureID: Int] = [:]
        if let id = initializationFailure { owners[id, default: 0] += 1 }
        for slot in actionSlots.values { if case .failed(let id)? = slot.result { owners[id, default: 0] += 1 } }
        for result in inputTurnResults.values { if case .failed(let id) = result { owners[id, default: 0] += 1 } }
        for id in inFlightRecordResults.keys { owners[id, default: 0] += 1 }
        if !side.coreInputReplies.onCore, !inFlightRecordResults.isEmpty {
            violations.append("in-flight record results \(inFlightRecordResults.values.sorted()) on the keeper's side")
        }
        for (id, count) in owners where count > 1 { violations.append("\(id) has \(count) owners") }
        for id in owners.keys where side.failures[id] == nil { violations.append("\(id) has no table entry") }
        for id in side.failures.keys where owners[id] == nil { violations.append("\(id) has no owner") }
        // The core's input-turn waits live on a core's side only (#700 K2-1).
        let coreReplies = side.coreInputReplies
        if !coreReplies.onCore, !coreReplies.waits.isEmpty || !coreReplies.dropped.isEmpty {
            violations.append("core input waits \(coreReplies.waits.keys.sorted()) (\(coreReplies.dropped.count) dropped) on the keeper's side")
        }
        // The core's job lane (K2-2 plan, commit 0): its starts, releases and slot waits live on
        // a core's side only, and a slot wait has its slot, as a keeper's waiter does.
        if !coreReplies.onCore, !coreReplies.jobStarts.isEmpty || !coreReplies.jobReleases.isEmpty
            || !coreReplies.slots.waits.isEmpty || !coreReplies.slots.ready.isEmpty {
            violations.append("core job lane entries on the keeper's side")
        }
        for sequence in coreReplies.slots.waits.keys {
            if actionSlots[sequence] == nil { violations.append("core slot wait \(sequence) without a slot") }
            if actionSlots[sequence]?.result != nil { violations.append("slot \(sequence) holds a result and a core wait") }
            if actions.slotWaiters[sequence] != nil { violations.append("slot \(sequence) has a keeper waiter and a core wait") }
        }
        for refusal in coreReplies.refusals { violations.append("core side: refused \(refusal)") }
        // A core's sync work is owned by its follow-ups (K2-2 commit 3c): the slot by its
        // wakes, each binding retry by its own record. Work or a slot with no follow-up has
        // nothing that runs or ends it.
        if coreReplies.onCore {
            let records = coreReplies.syncFollowUps.values
            let wakes = records.filter { $0.kind == .afterTurn }.count
            let owned = records.filter { $0.kind != .afterTurn }.count + (side.pendingSyncTurnAfterTurn != nil ? 1 : 0)
            if requestedSyncWork != owned || (side.pendingSyncTurnAfterTurn != nil && wakes == 0) {
                violations.append("core side: requested sync work \(requestedSyncWork), owned \(owned), pending follow-up \(side.pendingSyncTurnAfterTurn != nil), wakes \(wakes)")
            }
        }
        return violations
    }

    /// Counts and logs the action tables' misalignments at `site`, when the audit is on.
    mutating func checkActionTables(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ site: StaticString) {
        guard side.actions.auditOn else { return }
        let violations = actionTableViolations(side)
        guard !violations.isEmpty else { return }
        alignmentViolations += violations.count
        behavior.logger.error("The keeper's action tables don't line up", metadata: [
            "site": .string("\(site)"),
            "violations": .string(violations.joined(separator: "; ")),
        ])
    }

    /// Starts an action's job (A1): the slot, the job and its box inline, the task that runs the
    /// resolvers a staged start (D14, D16), through the side's keeper reference. The box takes
    /// the task at the flush and cancels it if a cancel came first.
    mutating func startActionJob(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ item: KeeperPendingActionItem,
        executors: [any AnyResolverExecutor],
        ctx: LandContext,
        ticket: KeeperActionTicket,
        input: String
    ) {
        let sequence = item.sequence
        let resolverContext = makeResolverContext(behavior, ctx)
        // Action jobs start on a core only (K2-3): the release is an effect its completion starts
        // (`.actionJobRelease`).
        precondition(side.coreInputReplies.onCore, "LandKeeper: an action job starts on a core")
        let abandonment = ResolverAbandonment(
            kind: .action,
            counter: side.sharedAbandonmentCounter,
            metrics: ResolverDeadline.metrics
        ) {}
        actionSlots[sequence] = KeeperActionSlot()
        actionJobs[sequence] = KeeperActionJob(item: item, ticket: ticket, input: input)
        let box = side.actions.insertJobTask(sequence, abandonment: abandonment)
        actionJobsStarted += 1
        // The step's end runs it as `.actionJob` (K2-2 plan, commit 0); `perform` installs its
        // task in the box.
        side.coreInputReplies.jobStarts.append(KeeperActionJobStart(
            sequence: sequence, box: box, executors: executors, resolverContext: resolverContext, landContext: ctx))
        checkActionTables(behavior, side, #function)
    }

    /// Appends a resolved action after `validateDelivery` (A1's delivery, and a job's
    /// completion).
    mutating func deliverResolvedAction(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ item: KeeperPendingActionItem,
        ticket: KeeperActionTicket,
        input: String
    ) throws {
        try validateDelivery(behavior, side, of: item, ticket: ticket, input: input)
        pendingItems.append(.action(item.with(heldResolverOutputs: item.heldResolverOutputs, resolvedAtTick: lastCommittedTickId)))
        side.probe?("action-queued")
    }

    /// The delivery check: the land isn't closed and the sender's entry is the ticket's.
    mutating func validateDelivery(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        of item: KeeperPendingActionItem,
        ticket: KeeperActionTicket,
        input: String
    ) throws {
        // The land started draining during the resolvers: nothing is appended any more.
        try side.rejectIfLandClosed()
        if let generation = ticket.entryGeneration, players[item.playerID]?.generation != generation {
            supersededSenderRejections += 1
            side.probe?("delivery refused")
            behavior.logger.warning("Action rejected at delivery: the sender's entry ended during its resolvers", metadata: [
                "playerID": .string(item.playerID.rawValue),
                "clientID": .string(item.clientID.rawValue),
                "sessionID": .string(item.sessionID.rawValue),
                "input": .string(input),
                "rejectedTotal": .stringConvertible(supersededSenderRejections),
            ])
            throw LandInputRejection.senderSuperseded
        }
        // Tests (#1055): the delivery's outcome; the argument isn't built without a probe.
        side.probe?("delivery accepted")
    }

    mutating func actionIntakeBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket: SenderTicket,
        enforcingLimits: Bool,
        isTickless: Bool,
        callerCancelled: Bool
    ) throws -> KeeperActionIntakeRequest {
        guard isTickless else {
            return try actionIntake(behavior, &side, &outputs, envelope, playerID: playerID, clientID: clientID, sessionID: sessionID,
                                    ticket: ticket, enforcingLimits: enforcingLimits, isTickless: false, callerCancelled: callerCancelled)
        }
        debugBeginWork()
        do {
            let request = try actionIntake(behavior, &side, &outputs, envelope, playerID: playerID, clientID: clientID,
                                           sessionID: sessionID, ticket: ticket, enforcingLimits: enforcingLimits, isTickless: true, callerCancelled: callerCancelled)
            // Kept on return: a job's work ends when its response exists (`fillActionSlot`), a
            // delivered action's after its input turn (the driver).
            return request
        } catch {
            debugEndWork(&side)
            throw error
        }
    }

    fileprivate mutating func actionIntake(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        ticket sender: SenderTicket,
        enforcingLimits: Bool,
        isTickless: Bool,
        callerCancelled: Bool
    ) throws -> KeeperActionIntakeRequest {
        let typeIdentifier = envelope.typeIdentifier

        guard let handlerPosition = behavior.ops.actions.firstIndex(where: { handler in
            let actionType = handler.actionType
            let actionTypeName = String(describing: actionType)

            // Direct type name match (e.g., "AddGoldAction" == "AddGoldAction")
            if actionTypeName == typeIdentifier {
                return true
            }

            // Match last component (e.g., "Module.AddGoldAction" == "AddGoldAction")
            if actionTypeName.split(separator: ".").last == typeIdentifier.split(separator: ".").last {
                return true
            }

            // Match schema format (camelCase, without "Action" suffix)
            // e.g., "AddGoldAction" -> "AddGold" matches "AddGold"
            let schemaActionID = payloadActionName(for: actionType)
            if schemaActionID == typeIdentifier {
                return true
            }

            // Also support case-insensitive matching for backward compatibility
            if schemaActionID.lowercased() == typeIdentifier.lowercased() {
                return true
            }

            return false
        }) else {
            throw LandError.actionNotRegistered
        }
        let handler = behavior.ops.actions[handlerPosition]

        let actionType = handler.actionType
        guard let actionPayloadType = actionType as? any ActionPayload.Type else {
            throw LandError.actionNotRegistered
        }

        // Decoded once, here (#521): the apply step runs this value. The source refuses what
        // today's round trip refuses in the whole tree first, so nothing is refused at apply.
        let source = envelope.source
        try source.validateRecordable()
        // The bytes the record keeps (#700 K1a), only when something reads records: those of the
        // decoder the action is decoded with. A recording land decodes the action from them when
        // they are JSON (#1155): a hand-built tree is encoded to make them, and the handler must
        // apply the value they hold, not one from a second encode. Not recording, the action is
        // decoded from its source, as before.
        let recorded = behavior.recordsInputs ? try RecordedPayloadBytes(of: source) : nil
        let decodedAction = try (recorded?.appliedSource ?? source).decodeAction(actionPayloadType)

        // Intake segment: the sender check, the sequence and the ticket (the sender's entry
        // generation). After the resolvers' await, only `deliverResolvedAction` runs, which
        // validates the ticket against the current state and appends the input.
        try side.rejectIfLandClosed()
        // Tests read the ticket each intake saw (#1055); the argument isn't built without a probe.
        side.probe?("intake-ticket \(sender)")
        try rejectSenderIfSuperseded(behavior, playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: sender, input: typeIdentifier, probe: side.probe)
        // The resolver values are built first, here in the intake segment, from the State the
        // action is admitted against (#769 §3.2). The closure reads the State and must not mutate
        // it (a reference-backed State is not stopped from it). It runs for every admitted action
        // with resolvers, so also for one the job caps then refuse. An action whose closure built
        // no value (a cache hit) has nothing to wait for: it is delivered here, as an action
        // without resolvers, outside the job lane and its caps (#825).
        var job: (executors: [any AnyResolverExecutor], ctx: LandContext)?
        if handler.entry.declaration != nil {
            let ctx = makeContext(behavior, side,
                playerID: playerID,
                clientID: clientID,
                sessionID: sessionID,
                tickId: lastCommittedTickId
            )
            let executors = handler.entry.prepare(state, decodedAction, ValidateContext(ctx))
            if !executors.isEmpty { job = (executors, ctx) }
        }
        let becomesJob = job != nil
        if becomesJob, enforcingLimits {
            try rejectIfOverActionJobLimits(behavior, side, sessionID: sessionID, input: typeIdentifier)
        }

        // Allocate sequence number (shared across Action + ClientEvent + ServerEvent)
        let sequence = sequence.take()
        let ticket = actionTicket(behavior, for: playerID, clientID: clientID, sender: sender)

        // An action with built resolver values runs them in a job (`startActionJob`), off the
        // caller's wait; one without is delivered here.
        if let job {
            // A cancelled caller's job is never started or delivered, as when its resolvers ran
            // in the caller's task: the job's task wouldn't inherit the cancellation. An action
            // delivered below isn't checked: one whose closure built nothing is handled like an
            // action without resolvers, which a cancelled caller's submit still delivers.
            // The caller's cancellation, read in the caller's segment and passed in: a core step
            // runs on the core's driver task, whose own cancellation isn't the caller's.
            if callerCancelled { throw CancellationError() }
            // A tickless job's work ends when its response exists (`fillActionSlot`).
            if isTickless { ticklessJobWork.insert(sequence) }
            startActionJob(behavior, &side, &outputs,
                KeeperPendingActionItem(
                    sequence: sequence,
                    decoded: .value(decodedAction),
                    handlerIndex: ActionHandlerIndex(handlerPosition),
                    recorded: recorded,
                    playerID: playerID,
                    clientID: clientID,
                    sessionID: sessionID,
                    heldResolverOutputs: [:],
                    resolvedAtTick: lastCommittedTickId
                ),
                executors: job.executors,
                ctx: job.ctx,
                ticket: ticket,
                input: typeIdentifier
            )
            return .done(.pending(sequence: sequence))
        }

        try deliverResolvedAction(behavior, &side,
            KeeperPendingActionItem(
                sequence: sequence,
                decoded: .value(decodedAction),
                handlerIndex: ActionHandlerIndex(handlerPosition),
                recorded: recorded,
                playerID: playerID,
                clientID: clientID,
                sessionID: sessionID,
                heldResolverOutputs: [:],
                // Rebound to the tick current at delivery (`deliverResolvedAction`).
                resolvedAtTick: lastCommittedTickId
            ),
            ticket: ticket,
            input: typeIdentifier
        )

        // A tickless land's delivered action waits for the input turn that applies it; a tick
        // land's is acknowledged now (its handler runs in a tick).
        return isTickless ? .awaitInputTurn(sequence: sequence) : .done(.completed(.none))
    }

    /// At most this many items are removed by a linear match; more go through a set of sequences.
    /// An input turn's batch is at most `inputTurnBatchLimit` (64) and usually one or a few;
    /// replay removes a whole tick's inputs at once.
    static var linearPendingRemovalLimit: Int { 16 }

    /// Removes `items` from the pending queue (by sequence). The queue isn't in sequence order
    /// (held items are appended back, a resolved action is re-queued), and `items` needn't be a
    /// prefix of it, so the match is by sequence.
    ///
    /// Written as loops over `Array` and `ArraySlice` on purpose: `removeAll(where:)`,
    /// `contains(where:)` and `map` run unspecialized here (the queue's element is generic over
    /// `State`) and allocate inside the standard library, `contains` once per queued item; a key
    /// path literal is a runtime key path, two more (LandKeeperAllocationBudgetTests counts
    /// them). A small batch is matched by a linear scan, which allocates nothing while the queue's
    /// storage is unique (a kept copy of `pendingItems` makes the first swap copy it); a larger
    /// batch builds a set.
    mutating func removePendingItems(_ items: ArraySlice<KeeperPendingItem>) {
        guard !items.isEmpty else { return }
        pendingItemScans += pendingItems.count
        if items.count <= Self.linearPendingRemovalLimit {
            compactPendingItems { sequence in
                for item in items where item.sequence == sequence { return true }
                return false
            }
        } else {
            var executed = Set<Int64>(minimumCapacity: items.count)
            for item in items { executed.insert(item.sequence) }
            compactPendingItems { executed.contains($0) }
        }
    }

    /// Drops the pending items whose sequence `isRemoved` names, keeping the others in order.
    private mutating func compactPendingItems(_ isRemoved: (Int64) -> Bool) {
        var kept = 0
        for index in pendingItems.indices where !isRemoved(pendingItems[index].sequence) {
            if kept != index { pendingItems.swapAt(kept, index) }
            kept += 1
        }
        if kept < pendingItems.count { pendingItems.removeSubrange(kept...) }
    }

    /// The pending items ready to execute (`resolvedAtTick < nextTickId`), in execution order:
    /// by `resolvedAtTick`, then by sequence. An unnumbered flow item (#954 5b-2b, case 12)
    /// goes right after the number taken last before its append, in append order.
    func readyPendingItemsInOrder() -> [KeeperPendingItem] {
        pendingItems
            .filter { $0.resolvedAtTick < nextTickId }
            .sorted { lhs, rhs in
                if lhs.resolvedAtTick != rhs.resolvedAtTick {
                    return lhs.resolvedAtTick < rhs.resolvedAtTick
                }
                return lhs.orderKey < rhs.orderKey
            }
    }

    /// Marks a tickless pass as applying, so a failure while it applies names it (`failLand`).
    /// `takePassOrdinal` ends it in the same segment.
    mutating func beginPass(_ behavior: KeeperBehavior) {
        passInProgress = behavior.countsPasses ? passOrdinal + 1 : nil
    }

    /// Numbers a tickless land's pass (#563): called in the synchronous segment that applied
    /// `applied`, before anything reads the state after it, never after an await. Nil for a pass
    /// that applied nothing (no pass is recorded) and on a tick land (no passes).
    mutating func takePassOrdinal(_ behavior: KeeperBehavior, applied: KeeperAppliedInputs) -> Int64? {
        passInProgress = nil
        guard behavior.countsPasses, !applied.appliedOrder.isEmpty else { return nil }
        passOrdinal += 1
        return passOrdinal
    }

    /// Sets `inputTurnResults[sequence]`, taking out of the table any failure the write displaces.
    /// Live sequencing never displaces one; a manual replay step (`stepTickOnce` has no
    /// single-flight) could, so the setter is safe anyway.
    mutating func setInputTurnResult(
        _ side: inout KeeperTurnSide,
        _ sequence: Int64,
        _ result: Result<InputOutcome, any Error>?
    ) {
        if case .failed(let displaced)? = inputTurnResults[sequence] {
            side.failures.removeValue(forKey: displaced)
        }
        // `held` writes the model. Split as a precaution, in the shape of the slot fill's
        // (`fillActionSlot`); whether a subscript set begins its access first is unproven.
        let entry = result.map { held(&side, $0) }
        inputTurnResults[sequence] = entry
    }

    mutating func noteFailureMiss(_ behavior: KeeperBehavior, _ id: FailureID, path: KeeperFailurePath, sequence: Int64?) -> any Error {
        failureTableMisses += 1
        // A miss changes what a client sees (a sentinel takes the generic error frame, where an
        // event's `LandInputRejection` sends none) while the land keeps running: log it.
        behavior.logger.error("The keeper's failure table has no entry for a held failure", metadata: [
            "landID": .string(behavior.config.actualLandID ?? "-"),
            "path": .string(path.rawValue),
            "sequence": .string(sequence.map(String.init) ?? "-"),
            "failureID": .string(id.description),
        ])
        return FailureTableMiss(id: id, path: path.rawValue, sequence: sequence)
    }

    /// Removes the entry and returns its error; a miss returns `FailureTableMiss`, logged and counted.
    fileprivate mutating func takeFailure(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ id: FailureID,
        path: KeeperFailurePath,
        sequence: Int64?
    ) -> any Error {
        if let error = side.failures.removeValue(forKey: id) { return error }
        return noteFailureMiss(behavior, id, path: path, sequence: sequence)
    }

    mutating func recordFailure(_ side: inout KeeperTurnSide, _ error: any Error) -> FailureID {
        let id = FailureID(failureIDs.next())
        side.failures[id] = error
        return id
    }

    func detachedRandom(_ behavior: KeeperBehavior) -> DeterministicRngService {
        DeterministicRngService(continuing: landRandom, seed: behavior.config.landRandomSeed)
    }

    /// The job leaves the job table (and the caps); the resume of its test waiters is staged.
    mutating func removeActionJob(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ sequence: Int64
    ) {
        actionJobs.removeValue(forKey: sequence)
        let waiters = side.actions.removeJobTask(sequence)
        if !waiters.isEmpty {
            outputs.stage { waiters.forEach { $0.resume() } }
        }
        checkActionTables(behavior, side, #function)
    }

    /// The full-state hash of the current state for live recording (#180). A conversion that
    /// throws never stops the tick: the hash is recorded as unavailable, logged and counted, and
    /// replay reports that tick as unverifiable.
    mutating func liveStateHash(_ behavior: KeeperBehavior, tickId: Int64) -> (hash: String, snapshot: StateSnapshot) {
        let (hash, snapshot) = ReevaluationEngine.calculateStateHashAndSnapshot(state)
        if ReevaluationEngine.isUnavailableHash(hash) {
            stateHashUnavailableTotal += 1
            behavior.logger.error("State hash unavailable; tick recorded without a hash", metadata: [
                "tickId": .stringConvertible(tickId),
                "reason": .string(hash),
                "unavailableCount": .stringConvertible(stateHashUnavailableTotal),
            ])
        }
        return (hash, snapshot)
    }

    /// Removes one attempt's arrival token if it is still the player's latest; a later attempt's
    /// token stays.
    mutating func endJoinArrival(_ arrival: Epoch, of playerID: PlayerID) {
        if latestJoinArrivals[playerID] == arrival { latestJoinArrivals[playerID] = nil }
    }

    /// Ends the leave of the entry with `generation` (#943), in the segment that ends its window
    /// (the OnLeave input's apply, its drop, its resolvers' failure; #1097 step 6, §4.7.1). The
    /// joins that wait for it are parked in the core's barrier and released by the step's
    /// `.leaveEnd(player, generation)` path (`KeeperMachine`); each re-checks in its own J2c. A marker of another generation is left alone.
    mutating func endLeaveInFlight(_ side: inout KeeperTurnSide, of playerID: PlayerID, generation: Epoch) {
        guard leavesInFlight[playerID] == generation else { return }
        leavesInFlight[playerID] = nil
        // Tests: the leave's end, in its step, before a waiting join is released.
        side.probe?("leave-ended")
    }

    /// The drain's start ends every leave in flight (#943), once the drain flag is set: the
    /// waiters resume and find the land draining (J2c). Called in the segment that sets the
    /// flag, after it: `failLand`, the live shutdown turn (`completeShutdownTurn`) and the idle
    /// drain's start (`startDrainIfIdle`); the core releases the parked joins. A re-evaluation
    /// keeper's `shutdownIfIdle` calls it too, where no join parks. A teardown that clears
    /// `players` before the flag leaves them to it. Idempotent.
    mutating func endAllLeavesInFlight(_ side: inout KeeperTurnSide) {
        leavesInFlight.removeAll()
        // Tests: the drain's end of the leaves, in its step, before a waiting join is released.
        side.probe?("leaves-ended-for-drain")
    }

    /// Ends one attempt's reservation; idempotent, and it leaves the player's other attempts' ones.
    mutating func endRejoinReservation(_ reservation: Epoch, of playerID: PlayerID) {
        guard var epochs = rejoinReservations[playerID] else { return }
        epochs.remove(reservation)
        rejoinReservations[playerID] = epochs.isEmpty ? nil : epochs
    }

    /// Skips `item` once the destroy handlers have started. Every append path checks
    /// `isDraining`; this guard keeps the guarantee if one doesn't.
    mutating func skipsAfterDestroy(_ behavior: KeeperBehavior, _ item: KeeperPendingItem) -> Bool {
        guard destroyHandlersStarted else { return false }
        inputsSkippedAfterDestroy += 1
        behavior.logger.error("Input skipped: the land's destroy handlers have started", metadata: [
            "sequence": .stringConvertible(item.sequence),
        ])
        return true
    }

    /// The next sync-stream position. Callers take it only while the land records its sync
    /// stream, in the same synchronous segment as the entry.
    mutating func takeSyncStreamIndex() -> UInt64 {
        let index = syncStreamCounter
        syncStreamCounter += 1
        return index
    }

    /// The tick a tickless drain (or a pending-items pass) records under: `nextTickId - 1`,
    /// advancing `nextTickId` first when no tick has been taken yet, so records never use -1.
    mutating func executingTickIdForPendingItems() -> Int64 {
        var executingTickId = nextTickId - 1
        if executingTickId < 0 {
            nextTickId = max(lastCommittedTickId + 1, 0)
            executingTickId = nextTickId - 1
            // If still negative (lastCommittedTickId was -1), use 0
            if executingTickId < 0 {
                nextTickId = 1
                executingTickId = 0
            }
        }
        return executingTickId
    }

    /// The held result as its caller gets it, taking the failure out of the table.
    mutating func taken(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ held: InputResult,
        path: KeeperFailurePath,
        sequence: Int64
    ) -> Result<InputOutcome, any Error> {
        switch held {
        case .outcome(let outcome): return .success(outcome)
        case .failed(let id): return .failure(takeFailure(behavior, &side, id, path: path, sequence: sequence))
        }
    }

    /// The result to hold: a success as is, a failure recorded in the table.
    mutating func held(_ side: inout KeeperTurnSide, _ result: Result<InputOutcome, any Error>) -> InputResult {
        switch result {
        case .success(let outcome): return .outcome(outcome)
        case .failure(let error): return .failed(recordFailure(&side, error))
        }
    }

    /// `scheduleInputDrain()` in a turn body: the flag inline, the drain's task staged.
    mutating func scheduleInputDrain(_ side: KeeperTurnSide, _ outputs: inout TurnOutputs) {
        guard !inputDrainScheduled else { return }
        inputDrainScheduled = true
        // The step that set the flag queues `.inputDrainDue` itself (K2-2 commit 0). Only a live
        // land drains inputs, and a live land runs on its core (K2-3).
        precondition(side.coreInputReplies.onCore, "LandKeeper: an input drain is scheduled on a core")
    }

    /// The events emitted for `tickId` (with a sequence below `sequenceBound`, when given), in
    /// sequence order, removed from the collector.
    mutating func takeEmittedEvents(_ side: KeeperTurnSide, forTick tickId: Int64, before sequenceBound: Int64? = nil) -> [KeeperEmittedEvent] {
        let taken: (KeeperEmittedEvent) -> Bool = { item in
            item.tickId == tickId && (sequenceBound.map { item.sequence < $0 } ?? true)
        }
        let emitted = side.sharedCollector.emittedEvents
            .filter(taken)
            .sorted { $0.sequence < $1.sequence }
        if !emitted.isEmpty {
            side.sharedCollector.emittedEvents.removeAll(where: taken)
        }
        return emitted
    }

    /// Cancels every job: the land is draining.
    mutating func cancelAllActionJobs(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide) {
        for sequence in actionJobs.keys {
            cancelActionJob(behavior, &side, sequence)
        }
    }

    /// Cancels the jobs whose ticket names the entry `generation` (a leave ended it). Only the
    /// ticket selects them, never the player or session key: a newer entry's jobs stay.
    mutating func cancelActionJobs(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        ofEntryGeneration generation: Epoch
    ) {
        for (sequence, job) in actionJobs where job.ticket.entryGeneration == generation {
            cancelActionJob(behavior, &side, sequence)
        }
    }

    /// The caller gets the delivery checks' rejection now (they also count and log it), not
    /// when the resolvers end; the job stays registered until its task ends.
    mutating func cancelActionJob(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ sequence: Int64) {
        // A completed job (kept only while its abandoned resolvers run) already has its outcome.
        guard let job = actionJobs[sequence], !job.cancelledByKeeper, !job.completed else { return }
        actionJobs[sequence]?.cancelledByKeeper = true
        let outcome: Result<InputOutcome, any Error>
        do {
            try validateDelivery(behavior, side, of: job.item, ticket: job.ticket, input: job.input)
            // Unreachable from the callers (a leave or a failed join ended the entry, or the land
            // drains).
            outcome = .failure(CancellationError())
        } catch {
            outcome = .failure(error)
        }
        let box = side.actions.jobTask(sequence)
        fillActionSlot(behavior, &side, sequence, with: outcome)
        box?.cancel()
        checkActionTables(behavior, side, #function)
    }

    /// Fills the job's slot with its one outcome. A tickless job's in-flight work ends here, on
    /// every path: the applying turn, a rejection or failure at completion, a cancellation, the drain.
    mutating func fillActionSlot(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ sequence: Int64,
        with outcome: Result<InputOutcome, any Error>
    ) {
        fillActionSlot(behavior, &side, sequence, with: outcome) { resume in resume() }
    }

    /// `fillActionSlot` in a turn body whose resumes wait for the flush (§3.3: the waiter's
    /// removal and its outcome inline, the resume staged).
    mutating func fillActionSlot(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ sequence: Int64,
        with outcome: Result<InputOutcome, any Error>
    ) {
        fillActionSlot(behavior, &side, sequence, with: outcome) { resume in outputs.stage(resume) }
    }

    /// The slot fill, with `resume` deciding when its continuations resume: inline (the call
    /// sites that resume at today's point, such as `cancelActionJob`'s ordered cancel) or staged.
    mutating func fillActionSlot(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ sequence: Int64,
        with outcome: Result<InputOutcome, any Error>,
        resume: (@escaping () -> Void) -> Void
    ) {
        if ticklessJobWork.remove(sequence) != nil {
            debugEndWork(&side)
        }
        rememberFilledSlotForAssert(sequence)
        side.probe?("action-slot-filled")
        guard actionSlots[sequence] != nil else { return }
        // The waiter leaves before the slot does: a slot holds at most one of a result and a
        // waiter. A waiting caller gets the value itself; only an unread result is held.
        if let waiter = side.actions.slotWaiters.removeValue(forKey: sequence) {
            actionSlots.removeValue(forKey: sequence)
            resume { waiter.resume(with: outcome) }
        } else if let caller = side.coreInputReplies.slots.waits.removeValue(forKey: sequence) {
            // A core's waiting caller: the step's end replies (K2-2 plan, commit 0).
            actionSlots.removeValue(forKey: sequence)
            side.coreInputReplies.slots.ready.append((caller, outcome))
        } else {
            // `held` writes the model, and an optional-chain assignment begins its access to the
            // model before it evaluates its right side: run it first, or the two accesses overlap.
            let result = held(&side, outcome)
            actionSlots[sequence]?.result = result
        }
        checkActionTables(behavior, side, #function)
        // The watchers leave inline; their wake is the resume.
        let watchers = side.takeSlotWatchers(KeeperSlotWatchKey(waiter: false, sequence: sequence))
        if !watchers.isEmpty {
            resume { watchers.forEach { $0.yield(); $0.finish() } }
        }
    }

    /// Debug only: remembers a filled slot in the ring, forgetting the oldest once it's full.
    mutating func rememberFilledSlotForAssert(_ sequence: Int64) {
        #if DEBUG
        let firstFill = filledActionSlotsForAssert.insert(sequence).inserted
        assert(firstFill, "Action job \(sequence)'s slot was filled twice")
        let capacity = KeeperModel.filledActionSlotsCapacityForAssert
        if filledActionSlotsOrderForAssert.count < capacity {
            filledActionSlotsOrderForAssert.append(sequence)
        } else {
            filledActionSlotsForAssert.remove(filledActionSlotsOrderForAssert[filledActionSlotsNextForAssert])
            filledActionSlotsOrderForAssert[filledActionSlotsNextForAssert] = sequence
            filledActionSlotsNextForAssert = (filledActionSlotsNextForAssert + 1) % capacity
        }
        #endif
    }

    /// The abandoned resolvers of a completed job ended: it leaves the caps (the keeper's
    /// `releaseCompletedActionJob`, and a core's `.actionJobReleased`).
    mutating func releaseCompletedActionJobBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ sequence: Int64
    ) {
        guard actionJobs[sequence]?.completed == true else { return }
        removeActionJob(behavior, &side, &outputs, sequence)
    }

    /// A core's `awaitActionResult` (K2-2 plan, commit 0), as the keeper's runs it in its one
    /// segment: the outcome when the slot holds it (the slot leaves), nil when the caller now
    /// waits on it, or `ActionResultUnavailable` (no slot, or a waiter already). The caller's
    /// cancel is its own: it cancels the job's box, as the keeper's handler does, so this body
    /// doesn't read `Task.isCancelled` (a core step runs on the core's task).
    mutating func awaitActionResultBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ sequence: Int64,
        caller: InputID?
    ) -> Result<InputOutcome, any Error>? {
        guard let slot = actionSlots[sequence], side.actions.slotWaiters[sequence] == nil,
              side.coreInputReplies.slots.waits[sequence] == nil else {
            return .failure(ActionResultUnavailable(sequence: sequence))
        }
        if let result = slot.result {
            actionSlots.removeValue(forKey: sequence)
            let outcome = taken(behavior, &side, result, path: .slot, sequence: sequence)
            checkActionTables(behavior, side, "awaitActionResult(sequence:)")
            return outcome
        }
        side.coreInputReplies.slots.waits[sequence] = caller
        checkActionTables(behavior, side, "awaitActionResult(sequence:)")
        // The waiter's watchers (tests), as the keeper's handler wakes them once it waits. They
        // wake inline: a test stream's yield runs no keeper code.
        for watcher in side.takeSlotWatchers(KeeperSlotWatchKey(waiter: true, sequence: sequence)) {
            watcher.yield()
            watcher.finish()
        }
        return nil
    }

    /// The worker's segment (A2): delivers the result like any input, with the intake's ticket
    /// checked against the current state, and fills the job's slot with the outcome. The slot's
    /// resume and the drain's task are staged.
    mutating func completeActionBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        sequence: Int64,
        resolved: Result<[String: HeldResolverOutput], any Error>
    ) {
        guard var job = actionJobs[sequence], !job.completed else { return }
        // Read before `removeActionJob` removes it. The two tables are written together, so it
        // is there; an optional read keeps the guard above the only early return.
        let jobTask = side.actions.jobTasks[sequence]
        // The job's place in the caps lasts until its resolvers' task ends.
        if let jobTask, jobTask.abandonment.isRunning {
            job.completed = true
            actionJobs[sequence] = job
            // A core's release is the effect's: it waits for the abandoned resolvers to end.
            if side.coreInputReplies.onCore {
                side.coreInputReplies.jobReleases.append((sequence, jobTask.abandonment))
            }
        } else {
            removeActionJob(behavior, &side, &outputs, sequence)
        }
        guard !job.cancelledByKeeper else {
            checkActionTables(behavior, side, #function)
            return
        }
        let outcome: Result<InputOutcome, any Error>
        switch resolved {
        case .failure(let error):
            outcome = .failure(error)
        case .success where jobTask?.callerCancelled.isSet == true:
            outcome = .failure(CancellationError())
        case .success(let resolverOutputs):
            let item = job.item
            do {
                try deliverResolvedAction(behavior, &side,
                    item.with(heldResolverOutputs: resolverOutputs, resolvedAtTick: item.resolvedAtTick),
                    ticket: job.ticket,
                    input: job.input
                )
                if behavior.ops.tick == nil {
                    // Tickless: the turn or pass that applies it answers, after its record.
                    // Delivered, it is out of the job table's cancellations (`completed`).
                    ticklessJobTurns.insert(sequence)
                    scheduleInputDrain(side, &outputs)
                    checkActionTables(behavior, side, #function)
                    return
                }
                // Tick land: acknowledged now; the handler runs in a tick.
                outcome = .success(.none)
            } catch {
                outcome = .failure(error)
            }
        }
        fillActionSlot(behavior, &side, &outputs, sequence, with: outcome)
    }

    /// A join between its intake and its commit or end: a player not yet in `players` on its
    /// way into the room, so the empty-room timer doesn't drain while one is live (#954 5c).
    /// Read from the join flow's own attempt records (`joinAttempts`), which every exit of a
    /// join instance ends (`flowReleaseAcquired`). The `.drive` path keeps no such record: it
    /// keeps its pre-existing window during CanJoin's resolvers until F2 deletes it.
    var hasJoinInFlight: Bool { !joinAttempts.isEmpty }

    /// A firing of the empty-room timer was ignored because a leave was in flight, a join was
    /// in flight or a reservation stood (#1097 step 6, #1167, #954 5c): that firing is spent, so when the last of them
    /// ends the timer starts over if the room is empty. Only then: without an ignored firing,
    /// the timer another path armed (or didn't) still answers.
    mutating func rearmDestroyAfterIgnoredFiring(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) {
        guard side.destroyFiringIgnored, leavesInFlight.isEmpty, rejoinReservations.isEmpty, !hasJoinInFlight else { return }
        scheduleDestroyIfNeeded(behavior, &side, &outputs)
    }

    /// `scheduleDestroyIfNeeded` in a turn body: the decision inline, the timer's start staged
    /// (D15.1, through the side's keeper reference). A `cancelDestroy` before the flush stops it.
    mutating func scheduleDestroyIfNeeded(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) {
        // A draining land is destroyed by its drain: no empty-room timer is armed after the drain
        // started, from any site (a failed OnLeave, a tickless leave's L3 after its record, a
        // leave or a failed OnJoin; Review r1 on #1063, extending P-B1). The drain's start
        // cancelled any armed ticket (`drainBegin`).
        guard !side.isDraining else { return }
        guard players.isEmpty, let delay = behavior.ops.config.destroyWhenEmptyAfter else { return }
        let ticket = side.replaceDestroyTicket()
        // A copy, so the timer doesn't hop to the keeper for it.
        let holds = side.holdPoints
        let keeperReference = side.keeperReference
        let probe = side.probe
        if let target = side.destroyTimerTarget {
            // The core path: the firing is the core's input, after the side's hold point.
            outputs.stage {
                ticket.install(KeeperModel.destroyTimer(after: delay, ticket: ticket, holds: holds, target: target))
                probe?("destroy-timer-installed")
            }
            return
        }
        outputs.stage { [weak keeperReference] in
            let keeper = keeperReference?.keeper as? any KeeperOwnerIdentity
            ticket.install(KeeperModel.destroyTimer(after: delay, keeper: keeper, ticket: ticket, holds: holds))
            probe?("destroy-timer-installed")
        }
    }

    /// L1: the identity checks, the entry's removal, its services by value and its jobs'
    /// cancel, and the OnLeave sequence. Without resolvers it goes on to L2 in this segment.
    mutating func leaveBegin(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID?,
        entryGeneration: Epoch? = nil,
        // With `entryGeneration`: the entry is named by its generation alone, so the caller's
        // client and session IDs aren't compared, and the entry's own are used (`leaveEntry`).
        useEntryIdentity: Bool = false
    ) -> KeeperLeaveRequest {
        // Without a generation, the entry's own identity would skip every check below and
        // remove by the player's key alone.
        precondition(!useEntryIdentity || entryGeneration != nil, "a leave by the entry's identity names the entry's generation")
        guard let session = players[playerID] else {
            if behavior.logger.logLevel <= .debug {
                behavior.logger.debug("Leave called for player \(playerID.rawValue) but not found in players dictionary")
            }
            return .done
        }
        // A kick's leave of an entry that a newer one replaced meanwhile: the slot is no longer
        // the kicked entry, whatever IDs it carries (#860).
        if let entryGeneration, session.generation != entryGeneration {
            if behavior.logger.logLevel <= .debug {
                behavior.logger.debug("Kick's leave for player \(playerID.rawValue) found a newer entry: left to the kick's re-check")
            }
            return .done
        }

        // Verify this is the correct client (should always match since we only allow one client per playerID)
        guard useEntryIdentity || session.clientID == clientID else {
            if behavior.logger.logLevel <= .debug {
                behavior.logger.debug("Leave called for player \(playerID.rawValue) with mismatched clientID: expected=\(session.clientID?.rawValue ?? "nil"), received=\(clientID.rawValue)")
            }
            return .done
        }
        if !useEntryIdentity, let sessionID, let recorded = session.lastSessionID, recorded != sessionID {
            if behavior.logger.logLevel <= .debug {
                behavior.logger.debug("Leave called for player \(playerID.rawValue) with mismatched session: expected=\(recorded.rawValue), received=\(sessionID.rawValue)")
            }
            return .done
        }

        if behavior.logger.logLevel <= .debug {
            behavior.logger.debug("Player \(playerID.rawValue) leave: clientID=\(clientID.rawValue)")
        }

        let clientID = useEntryIdentity ? session.clientID ?? behavior.config.systemClientID : clientID

        // Since we only allow one client per playerID, always call OnLeave handler
        // The OnLeave resolvers get the outgoing entry's services, read before it goes.
        let outgoingServices = side.currentPlayerServices(of: playerID, entry: session) ?? LandServices()
        players.removeValue(forKey: playerID)
        side.removePlayerServices(of: playerID, generation: session.generation)
        // Row c's notice, in the step of the removal (#546): posted to the adapter's sink.
        behavior.entryNotices.post(.removed(playerID, session.generation))
        // Its pending actions can't be delivered any more (the ticket names this entry).
        cancelActionJobs(behavior, &side, &outputs, ofEntryGeneration: session.generation)

        // The entry's OnJoin hasn't been appended (its resolvers still run): no OnLeave either,
        // decided before a sequence is taken. The join's append drops its OnJoin (#860).
        if session.onJoinPending {
            behavior.logger.info("Player \(playerID.rawValue) left before its OnJoin was appended: OnJoin and OnLeave are both dropped")
            scheduleDestroyIfNeeded(behavior, &side, &outputs)
            return .done
        }

        // In reevaluation mode, replay viewers never ran OnJoin so skip OnLeave (no game state to clean).
        guard behavior.ops.onLeave != nil, behavior.config.mode != .reevaluation else {
            scheduleDestroyIfNeeded(behavior, &side, &outputs)
            return .done
        }

        behavior.logger.info("Player \(playerID.rawValue) leaving, enqueuing OnLeave lifecycle item")

        // Allocate sequence number (shared across Action + ClientEvent + ServerEvent + Lifecycle)
        let capture = KeeperLeaveCapture(
            playerID: playerID,
            entryGeneration: session.generation,
            clientID: clientID,
            sessionID: session.lastSessionID ?? behavior.config.systemSessionID,
            deviceID: session.deviceID,
            isGuest: session.isGuest,
            metadata: session.metadata,
            sequence: sequence.take(),
            // Snapshot tick at request time; update after resolver completion for async determinism.
            resolvedAtTick: lastCommittedTickId
        )

        // The window opens, in the segment that removes the entry (#1097 step 6, §4.7.1): a join
        // of the player waits for the leave's end, which is its apply or its drop, never its
        // append (#943 waited for the append). Every leave that queues an input opens it, with
        // or without resolvers. One at a time: no join inserts for the player while it is open,
        // so no second entry can start a leave.
        assert(leavesInFlight[playerID] == nil, "a second leave in flight for player \(playerID.rawValue)")
        leavesInFlight[playerID] = session.generation

        // Execute resolvers in parallel if any are declared
        guard !behavior.ops.onLeaveResolverExecutors.isEmpty else {
            return leaveAppend(behavior, &side, &outputs, capture, resolverOutputs: [:], resolvedAtTick: capture.resolvedAtTick)
        }
        let ctx = makeContext(behavior, side,
            playerID: playerID,
            clientID: clientID,
            sessionID: capture.sessionID,
            servicesOverride: outgoingServices,
            deviceID: capture.deviceID,
            isGuest: capture.isGuest,
            metadata: capture.metadata
        )
        let resolverContext = ResolverContext(
            landContext: ctx,
            actionPayload: nil,
            eventPayload: nil,
            currentState: state
        )
        return .runOnLeaveResolvers(capture, resolverContext, ctx)
    }

    /// The OnLeave resolvers failed. The player is already removed: its OnLeave is dropped (its
    /// sequence is a gap replay steps over), and the player's game state stays behind.
    mutating func leaveResolversFailed(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ capture: KeeperLeaveCapture,
        error: any Error
    ) {
        endLeaveInFlight(&side, of: capture.playerID, generation: capture.entryGeneration)
        ResolverDeadline.metrics.noteOnLeaveDropped()
        behavior.logger.warning("OnLeave dropped: its resolvers failed", metadata: [
            "playerID": .string(capture.playerID.rawValue),
            "error": .string("\(error)"),
        ])
        // A drain that started during the resolvers destroys the land: `scheduleDestroyIfNeeded`
        // arms no timer then (Review r4 on #1037; P-B1).
        scheduleDestroyIfNeeded(behavior, &side, &outputs)
    }

    /// L2: the OnLeave input's append. A tickless land waits for its input turn (L3 follows it);
    /// a tick land is done.
    mutating func leaveAppend(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ capture: KeeperLeaveCapture,
        resolverOutputs: [String: HeldResolverOutput],
        resolvedAtTick: Int64
    ) -> KeeperLeaveRequest {
        // The window stays open across the append (#1097 step 6, §4.7.1): it ends when the
        // OnLeave's input is applied or dropped (`applyLifecycleItem`, `dropPendingInputs`), so a
        // join waiting for it starts its resolvers only after the leave's write.
        // Same synchronous segment as the append: a drain that started during the resolvers
        // has taken the pending inputs and runs the destroy handlers, so this OnLeave is dropped
        // (its sequence is a gap replay steps over). The player was already removed.
        guard !side.isDraining else {
            // Dropped here: the window ends in this segment.
            endLeaveInFlight(&side, of: capture.playerID, generation: capture.entryGeneration)
            behavior.logger.warning("OnLeave dropped: the land started closing during its resolvers", metadata: [
                "playerID": .string(capture.playerID.rawValue),
            ])
            return .droppedByDrain
        }

        let pendingItem = KeeperPendingItem.lifecycle(
            PendingLifecycleItem(
                sequence: capture.sequence,
                kind: .leave,
                playerID: capture.playerID,
                clientID: capture.clientID,
                sessionID: capture.sessionID,
                deviceID: capture.deviceID,
                isGuest: capture.isGuest,
                metadata: capture.metadata,
                heldResolverOutputs: resolverOutputs,
                resolvedAtTick: resolvedAtTick
            )
        )
        pendingItems.append(pendingItem)

        // A tickless land applies it now, in an input turn the caller waits for.
        if behavior.ops.tick == nil {
            return .awaitInputTurn(sequence: capture.sequence)
        }

        scheduleDestroyIfNeeded(behavior, &side, &outputs)
        return .done
    }

    /// J2b: the kick target, after the hold, which is an await: a later attempt of the player
    /// may have reached J2, and even inserted, since this join's J2. So the fence comes first,
    /// as at J2c: with a later token, this join throws `.superseded` before it picks a kick
    /// target or inserts. Without a kick target it goes on to J3 in this segment.
    mutating func joinKickCheck(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ decided: KeeperJoinDecided
    ) throws -> KeeperJoinRequest {
        // A drain clears `players` in the segment that sets the flag, so this is reached only
        // through a test's flag (`markDrainingForTesting`); the join isn't inserted then either.
        guard !side.isDraining else { throw JoinError.landShuttingDown }
        guard latestJoinArrivals[decided.playerID] == decided.arrival else {
            behavior.logger.info("Join of player \(decided.playerID.rawValue) superseded before its kick check by a later join: the later join keeps the player")
            throw JoinError.superseded
        }
        // A leave of the player is in flight: its entry is gone, but its OnLeave isn't appended
        // yet. The join waits for it, then re-checks at J2c (#943). Keyed on the leave's marker,
        // not on `players`, which no longer lists the leaving entry.
        if let leavingGeneration = leavesInFlight[decided.playerID] {
            return .awaitLeave(decided, leavingGeneration: leavingGeneration)
        }
        // Check for duplicate playerID login (Kick Old strategy)
        if let existingSession = players[decided.playerID], let oldClientID = existingSession.clientID {
            behavior.logger.info("Duplicate playerID login detected: \(decided.playerID.rawValue), kicking old client: \(oldClientID.rawValue)")
            return .kick(decided, oldClientID: oldClientID, oldSessionID: existingSession.lastSessionID, kickedGeneration: existingSession.generation)
        }
        return try joinInsert(behavior, &side, &outputs, decided)
    }

    /// J2c: after the kick's leave, which awaited. Other joins of the player may have run
    /// meanwhile, so the checks follow, in this order:
    /// - **The drain.** A land that is ending answers `landShuttingDown`, as at J2b and the
    ///   append.
    /// - **The fence.** A later attempt reached J2 (`latestJoinArrivals` holds another token, or
    ///   none: a later attempt that ended removed its own): this join throws `.superseded`, the
    ///   way a stale fencing token is refused (Kleppmann 2016, "How to do distributed locking";
    ///   ZooKeeper's zxid epochs). The token is the attempt's arrival, not the slot's entry: the
    ///   slot can be empty while a later attempt waits in its own kick (#940). So the last
    ///   attempt to arrive keeps the player, whichever kick returns first.
    /// - **A leave in flight** (#943): the join waits for it (`.awaitLeave`) and runs J2c again
    ///   when it ends, at J2b's decision and here, after the kick or a wait: each is an acting
    ///   segment that would insert.
    /// - **The slot, by identity** (the kicked entry's generation), not by key. Every insert is
    ///   behind the fence (J2b and here), so while this join holds the latest token no other
    ///   attempt inserts, and the kick's leave removed the kicked entry: another entry there is
    ///   a broken invariant. It is refused, never taken over, since taking it over would keep
    ///   its join's pending OnJoin (#860).
    mutating func joinAfterKick(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ decided: KeeperJoinDecided,
        kickedGeneration: Epoch
    ) throws -> KeeperJoinRequest {
        // A drain answers first, as at J2b and the append: the land is ending, not superseded.
        guard !side.isDraining else { throw JoinError.landShuttingDown }
        guard latestJoinArrivals[decided.playerID] == decided.arrival else {
            behavior.logger.info("Join of player \(decided.playerID.rawValue) superseded during its kick by a later join: the later join keeps the player")
            throw JoinError.superseded
        }
        // A leave of the player is in flight (#943): the player's own leave can start between
        // J2b's kick decision and the kick's leave, which then finds no entry and returns at
        // once. The join waits for that leave, as at J2b, and comes back here when it ends.
        if let leavingGeneration = leavesInFlight[decided.playerID] {
            return .awaitLeave(decided, leavingGeneration: leavingGeneration)
        }
        if let entry = players[decided.playerID], entry.generation != kickedGeneration {
            assertionFailure("Player \(decided.playerID.rawValue)'s slot holds an entry inserted while this join held the latest token")
            throw JoinError.superseded
        }
        return try joinInsert(behavior, &side, &outputs, decided)
    }

    /// J3: the insert, after the kick if there was one, the reservation's end, and the OnJoin
    /// request. Without an OnJoin input the admission follows (J3a).
    /// Row c (#1269): a binding change installs the bound adapter's entry notice sink, if the
    /// port owns one (`KeeperEntryNoticeSinkOwner`); the sink it replaces is no longer current.
    func bindEntryNoticeSink(_ behavior: KeeperBehavior, of port: any LandKeeperTransport) {
        guard behavior.config.mode == .live, let owner = port as? any KeeperEntryNoticeSinkOwner else { return }
        if behavior.entryNotices.bind(owner.entryNoticeSink) { // lint-allow: bare-port: a package requirement whose one conformer (TransportAdapter) answers a stored reference; no host code runs
            behavior.logger.debug("Entry notice sink replaced by the bound adapter's: the earlier adapter's registrations refuse (.entryReplaced)", metadata: [
                "replacements": .stringConvertible(behavior.entryNotices.replacements),
            ])
        }
    }

    /// Row c's land-wide notice (#546): every entry was cleared in this step (the land's shutdown
    /// or failure). A live keeper only; a re-evaluation keeper has no adapter.
    func noteEntriesCleared(_ behavior: KeeperBehavior) {
        guard behavior.config.mode == .live else { return }
        behavior.entryNotices.post(.cleared)
    }

    mutating func joinInsert(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ decided: KeeperJoinDecided
    ) throws -> KeeperJoinRequest {
        let playerID = decided.playerID
        let session = decided.call.session
        // Proceed with join
        var playerSession = players[playerID] ?? KeeperPlayerEntry(
            deviceID: session.deviceID,
            isGuest: session.isGuest,
            metadata: session.metadata
        )
        // An entry whose OnJoin is still pending never joined: this join runs its own OnJoin,
        // and the flag isn't carried over (#860). J2c kicks such an entry before this point, or
        // refuses this join when a later attempt arrived.
        let isFirst = playerSession.clientID == nil || playerSession.onJoinPending
        playerSession.onJoinPending = false

        playerSession.clientID = decided.call.clientID
        playerSession.lastSessionID = decided.call.sessionID
        // Update deviceID, isGuest, and metadata if provided (for reconnection scenarios)
        if let deviceID = session.deviceID {
            playerSession.deviceID = deviceID
        }
        playerSession.isGuest = session.isGuest
        if !session.metadata.isEmpty {
            playerSession.metadata = session.metadata
        }
        // Checked in the same synchronous segment as the insert: a destruction that started
        // during this join's awaits must not get a player after it stopped the loops.
        guard !side.isDraining else { throw JoinError.landShuttingDown }
        let entryGeneration = entryGenerations.next()
        playerSession.generation = entryGeneration
        players[playerID] = playerSession
        side.playerServices[playerID] = (generation: entryGeneration, services: decided.call.services)
        // Row c's notice, in the step of the insert (#546): posted to the adapter's sink.
        behavior.entryNotices.post(.inserted(playerID, entryGeneration))
        // The join's commit point, marked once, in the segment of the insert (#1097, I1): a
        // cancel that is answered without this mark voided the join before its own insert. (A
        // takeover voided while it waited for the old entry's leave has applied its kick: that
        // OnLeave stays.)
        decided.call.inserted?()
        if let reservation = decided.reservation { endRejoinReservation(reservation, of: playerID) }

        side.cancelDestroy()

        // In reevaluation mode, replay viewers are observers: add to players for sync but skip OnJoin
        // so they are not added to game state (which would create an extra player in the replay).
        guard isFirst, behavior.ops.onJoin != nil, behavior.config.mode != .reevaluation else {
            // No OnJoin input: admitted in the same segment as the insert.
            guard decided.call.admitThroughTransport else {
                return .done(.inserted(entryGeneration: entryGeneration, admitted: false))
            }
            return .admit(decided, joinSequence: nil, entryGeneration: entryGeneration)
        }

        let capture = KeeperOnJoinCapture(
            playerID: playerID,
            clientID: decided.call.clientID,
            sessionID: decided.call.sessionID,
            services: decided.call.services,
            deviceID: session.deviceID,
            isGuest: session.isGuest,
            metadata: session.metadata,
            contextCarriesIdentity: true,
            entryGeneration: entryGeneration,
            // Allocate sequence number (shared across Action + ClientEvent + ServerEvent + Lifecycle)
            sequence: sequence.take(),
            // Snapshot tick at request time; update after resolver completion for async determinism.
            resolvedAtTick: lastCommittedTickId
        )
        // Execute resolvers in parallel if any are declared
        if let (resolverContext, landContext) = onJoinResolverRequest(behavior, &side, &outputs, capture) {
            // Its OnJoin input comes after an await: a leave of this entry before then appends no
            // OnLeave (`onJoinPending`, #860). A join without resolvers appends in this segment.
            players[playerID]?.onJoinPending = true
            return .runOnJoinResolvers(decided, capture, resolverContext, landContext)
        }
        return try joinAppend(behavior, &side, &outputs, decided, capture, resolverOutputs: [:], resolvedAtTick: capture.resolvedAtTick)
    }

    /// J4: the OnJoin append, then the admission (or, when the transport doesn't admit, J4b in
    /// this segment).
    mutating func joinAppend(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ decided: KeeperJoinDecided,
        _ capture: KeeperOnJoinCapture,
        resolverOutputs: [String: HeldResolverOutput],
        resolvedAtTick: Int64
    ) throws -> KeeperJoinRequest {
        try appendOnJoin(behavior, &side, &outputs, capture, resolverOutputs: resolverOutputs, resolvedAtTick: resolvedAtTick)
        // Admitted in the same segment as the append, before the OnJoin turn can run.
        guard decided.call.admitThroughTransport else {
            return joinAfterAdmission(behavior, &side, &outputs, decided, sequence: capture.sequence, entryGeneration: capture.entryGeneration, admission: .notAdmitted)
        }
        return .admit(decided, joinSequence: capture.sequence, entryGeneration: capture.entryGeneration)
    }

    /// J4b: after the admission of a join with an OnJoin input.
    mutating func joinAfterAdmission(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ decided: KeeperJoinDecided,
        sequence: Int64,
        entryGeneration: Epoch,
        admission: JoinAdmission
    ) -> KeeperJoinRequest {
        let outcome = KeeperJoinOutcome.inserted(entryGeneration: entryGeneration, admitted: admission.isAdmitted)
        // If there's no tick handler, process lifecycle immediately (backward-compatible mode)
        guard behavior.ops.tick == nil else { return .done(outcome) }
        if admission == .admittedCompletesInTurn {
            // Admitted in the turn: the transport completes the join when a turn consumes
            // the input (`noteJoinInputsConsumed`) and a sync phase commits for it. Nobody
            // awaits the input turn here, so it is scheduled in this segment.
            scheduleInputDrain(side, &outputs)
            return .done(outcome)
        }
        return .awaitInputTurn(outcome, sequence: sequence)
    }

    /// The OnJoin input's append (J4), with the drain check in the same segment.
    fileprivate mutating func appendOnJoin(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ capture: KeeperOnJoinCapture,
        resolverOutputs: [String: HeldResolverOutput],
        resolvedAtTick: Int64
    ) throws {
        // Same synchronous segment as the append: a drain that started during the resolvers
        // must not get an OnJoin input after it took the pending inputs. The entry this join
        // inserted is already gone: every drain start clears `players` and the player services
        // first (the shutdown turn, `failLand`, `shutdownIfIdle` on an empty land, the failed
        // initialization's teardown).
        guard !side.isDraining else {
            // Every drain start clears players in the segment that sets the flag, the test hook
            // `markDrainingForTesting` included.
            assert(players[capture.playerID]?.generation != capture.entryGeneration,
                   "a drain start clears players before a resolved join's append runs")
            // Actions submitted for this entry during the resolvers can't be delivered, as after
            // a leave (their tickets name the entry).
            cancelActionJobs(behavior, &side, &outputs, ofEntryGeneration: capture.entryGeneration)
            throw JoinError.landShuttingDown
        }
        // Same segment as the append: a newer join of the player replaced this entry, or a leave
        // removed it, during the resolvers. That leave appended no OnLeave (`onJoinPending`), so
        // this OnJoin is dropped too and the join had no effect (#860). Its sequence is a gap
        // replay steps over.
        guard players[capture.playerID]?.generation == capture.entryGeneration else {
            throw JoinError.superseded
        }
        players[capture.playerID]?.onJoinPending = false

        let pendingItem = KeeperPendingItem.lifecycle(
            PendingLifecycleItem(
                sequence: capture.sequence,
                kind: .join,
                playerID: capture.playerID,
                clientID: capture.clientID,
                sessionID: capture.sessionID,
                deviceID: capture.deviceID,
                isGuest: capture.isGuest,
                metadata: capture.metadata,
                heldResolverOutputs: resolverOutputs,
                resolvedAtTick: resolvedAtTick
            )
        )
        pendingItems.append(pendingItem)
    }

    /// The OnJoin resolvers failed: the rollback of the entry, if it is still this join's.
    mutating func onJoinResolversFailed(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ capture: KeeperOnJoinCapture
    ) {
        if players[capture.playerID]?.generation == capture.entryGeneration {
            players.removeValue(forKey: capture.playerID)
            side.removePlayerServices(of: capture.playerID, generation: capture.entryGeneration)
            behavior.entryNotices.post(.removed(capture.playerID, capture.entryGeneration))
            scheduleDestroyIfNeeded(behavior, &side, &outputs)
        }
        // Actions submitted for this entry during the resolvers can't be delivered, as after a
        // leave: their jobs release their slots now, not when their resolvers end. A leave or a
        // kick that removed the entry first already cancelled them, so this finds none then.
        cancelActionJobs(behavior, &side, &outputs, ofEntryGeneration: capture.entryGeneration)
    }

    /// The OnJoin resolvers' request, nil when the land declares none.
    fileprivate mutating func onJoinResolverRequest(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ capture: KeeperOnJoinCapture
    ) -> (ResolverContext, LandContext)? {
        guard !behavior.ops.onJoinResolverExecutors.isEmpty else { return nil }
        let ctx = capture.contextCarriesIdentity
            ? makeContext(behavior, side,
                playerID: capture.playerID,
                clientID: capture.clientID,
                sessionID: capture.sessionID,
                servicesOverride: capture.services,
                deviceID: capture.deviceID,
                isGuest: capture.isGuest,
                metadata: capture.metadata
            )
            : makeContext(behavior, side,
                playerID: capture.playerID,
                clientID: capture.clientID,
                sessionID: capture.sessionID,
                servicesOverride: capture.services
            )
        let resolverContext = ResolverContext(
            landContext: ctx,
            actionPayload: nil,
            eventPayload: nil,
            currentState: state
        )
        return (resolverContext, ctx)
    }

    /// Numbers and records one marker: `make` gets its `streamIndex`. A seed goes into the frame
    /// of its `observedTickId`, a clear into the current tick's.
    ///
    /// `outsideTurn`: the marker is recorded outside any keeper turn (a disconnect's or a
    /// superseded session's clear). On a tickless land it is then its own turn record, so no
    /// later turn has to close it (#327).
    mutating func recordSyncMarker(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        outsideTurn: Bool = false,
        _ make: (_ streamIndex: UInt64) -> ReevaluationRecordedSyncMarker
    ) {
        guard behavior.reevaluationRecorder != nil else { return }
        let marker = make(takeSyncStreamIndex())
        enqueueRecorderSubmission(behavior, side, ReevaluationTickRecord(
            tickId: max(marker.observedTickId ?? lastCommittedTickId, 0),
            syncMarkers: [marker]
        ), endsTurn: outsideTurn && behavior.isTickless)
    }

    /// Numbers and records one sync output: `make` gets its `streamIndex` and `index`. Called in
    /// the same synchronous segment as the commit it describes; the record is submitted after
    /// every earlier submission without waiting.
    mutating func recordSyncOutput(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        observedTickId: Int64?,
        _ make: (_ streamIndex: UInt64, _ index: Int) -> ReevaluationRecordedSyncOutput
    ) {
        guard behavior.reevaluationRecorder != nil else { return }
        let index: Int
        if let cursorTick = syncOutputIndexCursor.observedTickId, cursorTick == observedTickId {
            index = syncOutputIndexCursor.count
        } else {
            index = 0
        }
        syncOutputIndexCursor = SyncOutputIndexCursor(observedTickId: observedTickId, count: index + 1)
        let output = make(takeSyncStreamIndex(), index)
        enqueueRecorderSubmission(behavior, side, ReevaluationTickRecord(
            tickId: max(observedTickId ?? lastCommittedTickId, 0),
            syncOutputs: [output]
        ))
    }

    /// The end of an apply segment, before anything of the turn goes out: its events, its sync
    /// phase and its record entry with the hash. Called only when the apply hasn't already
    /// failed the land. It ends the land with a failure a transport noted outside the turn
    /// (`applyPendingTransportFailure`). `appliedInputs`: the segment applied inputs, so the
    /// failure's position names this pass.
    mutating func finishApply(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, appliedInputs: Bool) -> KeeperApplyEnd {
        applyPendingTransportFailure(behavior, &side, &outputs, endsInputs: true, appliedInputs: appliedInputs) ? .ended : .proceed
    }

    /// Ends the land with the failure a transport noted outside a turn (`notePendingFailure`), if
    /// there is one and the land hasn't failed yet. The failure keeps its own stage
    /// (`actionResponse`, `syncPhase` or `eventFlush`). Returns whether the land has failed.
    /// `applyPendingTransportFailure` on the model a turn body holds.
    mutating func applyPendingTransportFailure(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        endsInputs: Bool = false,
        appliedInputs: Bool = false
    ) -> Bool {
        if side.failure == nil, let noted = side.sharedTransportFailure.failure {
            failLand(behavior, &side, &outputs, noted, endsInputs: endsInputs, appliedInputs: appliedInputs)
        }
        return side.failure != nil
    }

    /// Ends the land on a refused re-entry: the mailbox's first failure (the sentinel's, unless
    /// a transport noted one before it). Returns the failure to report: the land's, or the
    /// sentinel's on a land that was already draining (`failLand` keeps the first cause, so
    /// `failure` stays nil there; the gate is closed all the same).
    /// `endsInputs` and `appliedInputs` are `failLand`'s: the refusal ended its turn's inputs
    /// (the fold report, before them; the join report, after the pass applied its joins), and
    /// whether inputs were applied before it, so the position says what replay must skip.
    mutating func applyReentryFailure(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, endsInputs: Bool = false, appliedInputs: Bool = false) -> LandFailure {
        let reported = behavior.reentrySentinel.reentryFailure ?? LandFailure(
            kind: .keeperReentry,
            detail: "a call was refused while a turn body ran",
            position: LandFailurePosition(stage: .syncPhase)
        )
        behavior.logger.error("A transport re-entered the keeper during a turn; ending the land", metadata: [
            "landID": .string(behavior.config.actualLandID ?? "-"),
            "failure": .string(reported.description),
            "gateClosed": .stringConvertible(behavior.reentrySentinel.reentryGateClosed),
        ])
        if side.failure == nil {
            failLand(behavior, &side, &outputs, side.sharedTransportFailure.failure ?? reported, endsInputs: endsInputs, appliedInputs: appliedInputs)
        }
        return side.failure ?? reported
    }

    /// Ends the land on `reported` (#535). `endsInputs`: applied as an input (`applyInputs`),
    /// the failure ended its turn's batch there; `appliedInputs`: the batch applied inputs
    /// before it. The recorded position says so (`LandFailurePosition.endsInputs`), so replay
    /// ends that tick or pass the same way.
    mutating func failLand(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ reported: LandFailure, endsInputs: Bool = false, appliedInputs: Bool = false) {
        // A tickless land counts by pass (#535 D9): the pass that applied inputs before the
        // failure, else the last one recorded. A pass that applied nothing is never recorded.
        let lastPass: Int64? = passOrdinal > 0 ? passOrdinal : nil
        let pass: Int? = behavior.isTickless ? ((endsInputs && appliedInputs ? passInProgress : nil) ?? lastPass).map(Int.init) : nil
        // The terminal entry's frame: the executing tick's (frame 0 on a tickless land).
        let frame = behavior.isTickless ? 0 : max(nextTickId - 1, 0)
        // A tick land's frame that hasn't committed never ran its handler: a failure before the
        // first tick, outside any turn, lands in frame 0 and must end its inputs, or replay runs
        // the handler (#901). Inside a tick turn before its commit, every site passes `true`.
        let frameUncommitted = !behavior.isTickless && lastCommittedTickId < frame
        // On a tickless land a failure ends work only in a pass that applied something; on a
        // tick land it also skips the tick handler.
        let ended = (endsInputs || frameUncommitted) && (!behavior.isTickless || appliedInputs)
        let base = reported.position
        let position = LandFailurePosition(
            tickId: base.tickId == nil && base.pass == nil ? (lastCommittedTickId >= 0 ? lastCommittedTickId : nil) : base.tickId,
            pass: base.tickId == nil && base.pass == nil ? pass : base.pass,
            sequence: base.sequence,
            stage: base.stage,
            endsInputs: ended ? true : nil
        )
        let failure = LandFailure(kind: reported.kind, field: reported.field, detail: reported.detail, position: position)
        guard behavior.config.mode == .live else {
            behavior.logger.error("A land failure in re-evaluation; replay doesn't end the land", metadata: [
                "failure": .string(failure.description),
            ])
            return
        }
        guard side.sharedDrainFlag.setFailed(failure) else {
            behavior.logger.debug("A further land failure after the land started ending; the first cause stays", metadata: [
                "failure": .string(failure.description),
            ])
            return
        }
        behavior.logger.error("Land failed; ending it", metadata: [
            "landID": .string(behavior.config.actualLandID ?? "-"),
            "kind": .string(failure.kind.rawValue),
            "field": .string(failure.field ?? "-"),
            "position": .string(failure.position.description),
            "error": .string(failure.detail),
        ])
        // The terminal entry (#535 D9), in the failing segment: before every teardown entry. It
        // goes into the frame of the executing tick (frame 0 on a tickless land), where replay
        // stops.
        enqueueRecorderSubmission(behavior, side, ReevaluationTickRecord(tickId: frame, landFailure: failure))
        dropPendingInputs(behavior, &side, reason: "landFailed")
        cancelAllActionJobs(behavior, &side)
        // OnInitialize's resolvers, if they run (#955): their await returns now, and the
        // segment after it ends the initialization with this failure (`initializeEndedByDrain`).
        side.initializeResolversTask?.cancel()
        releaseHeldInputsForDrain(behavior, &side)
        side.resumeShutdownTurnWaiters()
        players.removeAll()
        noteEntriesCleared(behavior)
        side.playerServices.removeAll()
        rejoinReservations.removeAll()
        endAllLeavesInFlight(&side)
        // A keeper never attached reaches the adapter bound by its first sync request (#546 L2a).
        let transport = side.attachedTransport ?? side.sharedBoundRequester.port
        // The output gate closes in the mark: no new state or event frame from here (§3.2 step 4).
        // The sentinel already closed it for a re-entry when it is the same gate; a second close
        // outside the sentinel's guard could nest a re-entry through a misbehaving port.
        if let transport, !(KeeperModel.gateObject(transport).map { $0 === behavior.reentrySentinel.reentryClosedGate } ?? false) {
            transport.closeOutputs(for: failure) // lint-allow: bare-port: the gate close a land failure performs; a re-entry from it finds the land already failed
        }
        // The teardown runs on the core, from its `.failureTeardown` output (K2-2 commit 1b): a
        // live land fails on its core, and a re-evaluation keeper returned before this (K2-3).
        // The waiters leave inline; their resume is staged (§3.3).
        let drainStarted = side.takeDrainStartedWaitersForTesting()
        let failureWaiters = side.takeFailureWaitersForTesting()
        outputs.stage {
            drainStarted.forEach { $0.resume() }
            failureWaiters.forEach { $0.resume(returning: true) }
        }
    }

    /// `enqueueRecorderSubmission` for a turn body: the count moves now, the submission is
    /// staged into `outputs`.
    mutating func stageRecorderSubmission(_ behavior: KeeperBehavior, _ record: ReevaluationTickRecord, endsTurn: Bool, outputs: inout TurnOutputs) {
        guard let recorder = behavior.reevaluationRecorder else { return }
        recorderSubmissionCount += 1
        outputs.stageSubmission(KeeperModel.submissionLabel(of: record)) {
            await recorder.recordTick(record, endsTurn: endsTurn)
        }
    }

    /// Ends a tickless land's turn record after every earlier submission, if the turn enqueued
    /// anything since `mark` (`recorderSubmissionCount` at its start). Called in the turn's
    /// synchronous segment, as its last enqueue.
    mutating func enqueueTicklessTurnEnd(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, since mark: Int) {
        guard behavior.isTickless, recorderSubmissionCount != mark, let recorder = behavior.reevaluationRecorder else { return }
        recorderSubmissionCount += 1
        side.submit(label: "endTurn") { await recorder.endTurn() }
    }

    mutating func enqueueRecorderSubmission(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ record: ReevaluationTickRecord, endsTurn: Bool = false) -> Task<Void, Never>? {
        guard let recorder = behavior.reevaluationRecorder else { return nil }
        recorderSubmissionCount += 1
        return side.submit(label: KeeperModel.submissionLabel(of: record)) {
            await recorder.recordTick(record, endsTurn: endsTurn)
        }
    }

    /// Removes every pending input and fails the callers waiting for those inputs' turns with
    /// `LandInputRejection.landClosed`. Callers of inputs already applied (their outcome in
    /// `inputTurnResults`, waiting for the turn's record) are left to that turn.
    mutating func dropPendingInputs(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, reason: String) {
        // A flow item stays: the engine owns it, and drops it at the end (`flowEndAll`, MF-4) or
        // runs it, where its seam checks see the drain (#954 5b-2a).
        let dropped = pendingItems.filter { if case .flowInputTurn = $0 { false } else { true } }
        guard !dropped.isEmpty else { return }
        pendingItems.removeAll { if case .flowInputTurn = $0 { false } else { true } }
        // A drain that started before the shutdown turn: `forceShutdown` waits for it instead.
        if dropped.contains(where: \.isShutdown) { side.resumeShutdownTurnWaiters() }
        let droppedServerInputs = dropped.filter { if case .serverInput = $0 { true } else { false } }.count
        serverInputsInFlight = max(0, serverInputsInFlight - droppedServerInputs)
        var failed: [CheckedContinuation<InputOutcome, any Error>] = []
        for item in dropped {
            // A dropped leave's window ends here (#1097 step 6, §4.7.1).
            if case let .lifecycle(lifecycle) = item, lifecycle.kind == .leave,
               let playerID = lifecycle.playerID, let generation = leavesInFlight[playerID] {
                endLeaveInFlight(&side, of: playerID, generation: generation)
            }
            if let waiter = side.inputTurnWaiters.removeValue(forKey: item.sequence) {
                failed.append(waiter)
            } else if let wait = side.coreInputReplies.waits.removeValue(forKey: item.sequence) {
                // Failed with `landClosed` at the end of this step (`answerDroppedCoreInputWaits`).
                side.coreInputReplies.dropped.append(wait)
            }
            if ticklessJobTurns.remove(item.sequence) != nil {
                fillActionSlot(behavior, &side, item.sequence, with: .failure(LandInputRejection.landClosed))
            }
        }
        behavior.logger.info("Pending inputs dropped: the land is closing", metadata: [
            "reason": .string(reason),
            "dropped": .stringConvertible(dropped.count),
            "failedWaiters": .stringConvertible(failed.count),
        ])
        failed.forEach { $0.resume(throwing: LandInputRejection.landClosed) }
    }

    /// Lets tickless intake held by a freeze (`debugWaitWhileFrozen`) continue when the drain
    /// starts: each re-checks `rejectIfLandClosed` and gets `.landClosed`, instead of waiting for
    /// a resume that never comes.
    mutating func releaseHeldInputsForDrain(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide) {
        dropServerInputsHeldWhileFrozen(behavior)
        let held = side.debugHeldInputs
        side.debugHeldInputs.removeAll()
        held.forEach { $0.resume() }
    }

    /// When the land drains: the server inputs held during a freeze are never applied.
    mutating func dropServerInputsHeldWhileFrozen(_ behavior: KeeperBehavior) {
        guard !serverInputsHeldWhileFrozen.isEmpty else { return }
        serverInputsInFlight -= serverInputsHeldWhileFrozen.count
        behavior.logger.info("Server inputs dropped: the land is closing during a debug freeze", metadata: [
            "dropped": .stringConvertible(serverInputsHeldWhileFrozen.count),
        ])
        serverInputsHeldWhileFrozen.removeAll()
    }

    /// A call out of the keeper during a turn body (a port call, a transport's property read).
    /// The body's staged outputs flush first, so the callee sees today's order. If the flush's
    /// actions re-entered the keeper and were refused (`noteReentry`), the land ends there and
    /// the call isn't made. If the callee re-entered, the land ends after the call, before the
    /// body could read the answer. Either way the outcome is `.refused`.
    ///
    /// The flush's re-entry branch is unreachable today (#1090). The effects a step stages before
    /// a port call are continuation resumes and recorder submissions, which run no user code, so
    /// nothing in them can call back into the keeper; the destroy timer's install, the one staged
    /// effect that calls a probe, is staged only in steps that make no port call after it. Debug
    /// builds trip deliberately when the branch is reached, so the first step that stages a
    /// user-code effect before a port call fails every test that reaches it and gets a test that
    /// pins the order. Release builds keep the refusal.
    mutating func callOut<Answer>(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        endsInputs: Bool = false,
        appliedInputs: Bool = false,
        _ call: (KeeperModel, KeeperTurnSide) -> Answer
    ) -> KeeperCallOutcome<Answer> {
        // #954 plan §7.5, handler-principles rule 6: no link body makes an effectful port call.
        // A call the commit needs is made by the host after the entry, in the same step.
        // A release build traps too: the check is one Bool read, and a port call that re-enters
        // the keeper with a flow's effects staged but not committed is a correctness bug.
        precondition(!flowFrameLent, "#954 rule 6 (handler-principles.md): callOut from a flow link body; the host makes the call after the entry")
        let before = behavior.reentrySentinel.reentryViolations
        side.flush(&outputs)
        guard behavior.reentrySentinel.reentryViolations == before else {
            assertionFailure("#954 D23: a step staged an effect before a port call; pin the order with a test")
            behavior.reentrySentinel.reentriesAppliedInCall += 1
            return .refused(applyReentryFailure(behavior, &side, &outputs, endsInputs: endsInputs, appliedInputs: appliedInputs))
        }
        let answer = call(self, side)
        guard behavior.reentrySentinel.reentryViolations == before else {
            behavior.reentrySentinel.reentriesAppliedInCall += 1
            return .refused(applyReentryFailure(behavior, &side, &outputs, endsInputs: endsInputs, appliedInputs: appliedInputs))
        }
        return .answered(answer)
    }

    /// Where a plan reading the state now reads it, on the model a turn body holds.
    func syncReadPosition(_ behavior: KeeperBehavior, _ side: KeeperTurnSide) -> SyncReadPosition {
        SyncReadPosition(
            observedTickId: lastCommittedTickId,
            sequence: sequence.next,
            afterPass: behavior.isTickless ? passOrdinal : nil
        )
    }

    /// What the sync stream records of the current turn's sync phase, nil when it isn't
    /// recorded: the turn's kind (`tick` or `syncOnly`) and where the phase reads the state.
    func inTurnSyncRecording(_ behavior: KeeperBehavior, _ side: KeeperTurnSide) -> InTurnSyncRecording? {
        guard side.recordsSyncStream(behavior) else { return nil } // lint-allow: bare-port: every caller calls this inside callOut
        return InTurnSyncRecording(turnKind: inTurnSyncTurnKind, position: syncReadPosition(behavior, side))
    }

    /// `submitSyncStream`'s work, for the keeper's own turns.
    mutating func recordSyncStream(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ drafts: [SyncStreamDraft], outsideTurn: Bool = false) {
        guard behavior.reevaluationRecorder != nil, side.failure == nil else { return }
        for draft in drafts {
            switch draft.entry {
            case let .output(observedTickId, make):
                recordSyncOutput(behavior, side, observedTickId: observedTickId, make)
            case let .marker(make):
                let position = syncReadPosition(behavior, side)
                recordSyncMarker(behavior, side, outsideTurn: outsideTurn) { make($0, position) }
            }
        }
    }

    /// The rest of the shutdown turn (#382), in the segment that applied its input
    /// (`applyInputs`): the players are cleared there; here every input still queued is
    /// dropped (its caller gets `.landClosed`), the drain flag is set, so intake is closed and
    /// no tick starts, and intake held by a freeze is released to be rejected. The destroy
    /// follows in `forceShutdown`. The turn changes no land state and requests no sync.
    ///
    /// In re-evaluation the shutdown only ends the replay: the recorded inputs left are dropped,
    /// the tick that replays it runs no tick handler, and no later tick runs (`runTick`). The
    /// viewers stay, the land stays open, and its own empty-room destroy still applies. The
    /// destroy runs, but runs no handlers (#826).
    mutating func completeShutdownTurn(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide) {
        shutdownTurnApplied = true
        guard behavior.config.mode == .live else {
            pendingItems.removeAll()
            return
        }
        dropPendingInputs(behavior, &side, reason: "forceShutdown")
        side.sharedDrainFlag.set(cause: .forceShutdown)
        releaseHeldInputsForDrain(behavior, &side)
        // The flag is set in this segment: the joins waiting for a leave in flight resume into
        // a draining land (#943).
        endAllLeavesInFlight(&side)
        side.resumeShutdownTurnWaiters()
    }

    /// `bindSyncRequester`'s answer without its binding: whether `port` is, or would become, the
    /// port this keeper syncs through.
    func isSyncPort(_ side: KeeperTurnSide, _ port: any LandKeeperTransport) -> Bool {
        let identity = ObjectIdentifier(port as AnyObject)
        if let transport = side.attachedTransport { return ObjectIdentifier(transport as AnyObject) == identity }
        guard !hasHeldTransport else { return false }
        guard let bound = side.sharedBoundRequester.object else { return true }
        return ObjectIdentifier(bound) == identity
    }

    /// `bindSyncRequester` on the model a turn body holds.
    mutating func bindSyncRequester(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ port: any LandKeeperTransport) -> Bool {
        let identity = ObjectIdentifier(port as AnyObject)
        if let transport = side.attachedTransport {
            return ObjectIdentifier(transport as AnyObject) == identity
        }
        guard !hasHeldTransport else { return false }
        if let bound = side.sharedBoundRequester.object {
            return ObjectIdentifier(bound) == identity
        }
        side.sharedBoundRequester.object = port as AnyObject
        syncBinding.rebind()
        // Row c (#1269): the bound requester's entry notice sink is the keeper's from now on.
        bindEntryNoticeSink(behavior, of: port)
        return true
    }

    mutating func beginRequestedSyncWork() {
        requestedSyncWork += 1
    }

    /// `transportHasJoinsAwaitingSync` in a turn body, one `callOut` per witness: whether the
    /// transport runs this keeper's phase, then whether joins wait. Nil when either call was
    /// refused (the land ended in it).
    mutating func joinsAwaitingSync(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        transport: any LandKeeperTransport
    ) -> Bool? {
        guard case .answered(let runsPhase) = callOut(behavior, &side, &outputs, { _, side in side.syncsInTurn(behavior) }) else { return nil }
        guard runsPhase, behavior.config.mode == .live, let attached = side.attachedTransport else { return false }
        guard case .answered(let awaiting) = callOut(behavior, &side, &outputs, { _, _ in attached.hasJoinsAwaitingSync }) else { return nil }
        return awaiting
    }

    /// `periodicJoinSyncAllowed` in a turn body, with the joins read through `callOut`. Nil when
    /// that read was refused (the land ended in it). `transport` is the turn's port, nil when
    /// this keeper's turns don't run the phase, where the read is false.
    mutating func periodicJoinSyncAllowed(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        transport: (any LandKeeperTransport)?
    ) -> Bool? {
        guard behavior.hasPeriodicSync, !side.isDraining, !joinSyncWaitsForCommit, let transport else { return false }
        return joinsAwaitingSync(behavior, &side, &outputs, transport: transport)
    }

    /// Applies what an in-turn sync phase did, in the same turn.
    ///
    /// - committed: the dirty flags are cleared now when the plan diffed every synced field.
    /// - deferred by back-pressure: nothing was planned, so the dirty flags and the adapter's
    ///   queued events stay. A land with periodic sync relies on its next sync-only turn; one
    ///   without gets one sync-only turn once the writer drains.
    /// - failed or landFailed: the land ends in this turn (#535); nothing was committed.
    ///
    /// `joinSyncOnly`: the phase ran only for ready joins, outside a periodic land's cadence; if
    /// back-pressure defers it, such phases stop until a sync commits (`periodicJoinSyncAllowed`).
    ///
    /// `joinsAwaitingSync` asks the transport whether joins are left over a commit's budget; nil
    /// means the ask was refused as a re-entry and the land has ended (`callOut`), so no
    /// follow-up turn is requested.
    mutating func applyInTurnSyncResult(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ result: InTurnSyncResult,
        transport: any LandKeeperTransport,
        joinSyncOnly: Bool = false,
        keepsEvents: Bool = false,
        joinsAwaitingSync: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> Bool?
    ) {
        switch result {
        case let .committed(clearDirtyFlags):
            if clearDirtyFlags {
                state.clearDirty()
            }
            inTurnSyncDue = false
            joinSyncWaitsForCommit = false
            side.probe?("sync-committed")
            // Joins left over a commit's budget: the next sync-only turn completes them.
            if !behavior.hasPeriodicSync {
                guard let awaiting = joinsAwaitingSync(&self, &side, &outputs) else { return }
                if awaiting { scheduleJoinSyncTurn(&side, &outputs, after: .zero, transport: transport) }
            }
            // Events still queued after the commit (kept by it, or queued after it): on a land
            // without periodic sync nothing else would deliver them, so one sync-only turn does,
            // right after this turn (the legacy follow-up's rule, #546 L2a).
            if keepsEvents && !behavior.hasPeriodicSync {
                requestSyncTurnAfterThisTurn(&side, &outputs, transport: transport, reason: .keptEvents)
            }
        case .skipped:
            inTurnSyncDue = false
        case .deferredBackPressure:
            inTurnSyncDue = false
            inTurnDeferredTurns += 1
            if joinSyncOnly { joinSyncWaitsForCommit = true }
            if !behavior.hasPeriodicSync {
                retrySyncOnlyTurnAfterWriterDrain(&side, &outputs, transport: transport)
            }
        case .failed:
            // A transport that reports a thrown plan without its failure: the first throw ends
            // the land, as `.landFailed` does (#535).
            inTurnSyncDue = false
            failLand(behavior, &side, &outputs, LandFailure(
                kind: .syncPlan,
                detail: "the transport reported a failed sync plan",
                position: LandFailurePosition(stage: .syncPhase)
            ))
        case let .landFailed(reported):
            inTurnSyncDue = false
            failLand(behavior, &side, &outputs, reported)
        case .notRequested, .unsupported:
            break
        }
    }

    mutating func requestSyncTurnAfterThisTurn(
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        transport: any LandKeeperTransport,
        reason: SyncTurnReason
    ) {
        requestedSyncTurnsForTesting[reason, default: 0] += 1
        if let pending = side.pendingSyncTurnAfterTurn {
            if pending.binding != syncBinding.current {
                side.pendingSyncTurnAfterTurn = SyncTurnFollowUp(port: transport, binding: syncBinding.current)
            }
            return
        }
        side.pendingSyncTurnAfterTurn = SyncTurnFollowUp(port: transport, binding: syncBinding.current)
        beginRequestedSyncWork()
        // On a core (K2-2 commit 3c) a request wakes the slot (`stageCoreSyncFollowUp`).
        if stageCoreSyncFollowUp(&side, .afterTurn, SyncTurnFollowUp(port: transport, binding: syncBinding.current)) { return }
        preconditionFailure("LandKeeper: a sync follow-up is staged on a core (K2-3)")
    }

    /// After a deferred phase on a land without periodic sync: one sync-only turn once the writer
    /// has drained its sync cycle elements (at most one pending per binding), through the same port.
    mutating func retrySyncOnlyTurnAfterWriterDrain(
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        transport: any LandKeeperTransport
    ) {
        guard inTurnDrainRetryBinding != syncBinding.current else { return }
        inTurnDrainRetryBinding = syncBinding.current
        beginRequestedSyncWork()
        let followUp = SyncTurnFollowUp(port: transport, binding: syncBinding.current)
        if stageCoreSyncFollowUp(&side, .writerDrain, followUp) { return }
        preconditionFailure("LandKeeper: a writer-drain retry is staged on a core (K2-3)")
    }

    /// On a core (K2-2 commit 3c): stages `followUp`'s request, which `endOfStep` makes, and
    /// returns true; the keeper's side returns false and stages its Task. The slot or binding
    /// and the work count are set by the caller, inline, on both sides.
    mutating func stageCoreSyncFollowUp(_ side: inout KeeperTurnSide, _ kind: KeeperSyncFollowUpKind, _ followUp: SyncTurnFollowUp) -> Bool {
        guard side.coreInputReplies.onCore else { return false }
        let id = side.coreInputReplies.nextSyncFollowUpID
        side.coreInputReplies.nextSyncFollowUpID += 1
        side.coreInputReplies.syncFollowUps[id] = KeeperCoreSyncFollowUp(kind: kind, followUp: followUp)
        side.coreInputReplies.stagedSyncFollowUps.append(id)
        return true
    }

    /// One sync-only turn for joins waiting on a committed sync phase, after `delay` (at most one
    /// pending per binding). It runs only if joins still wait then.
    mutating func scheduleJoinSyncTurn(
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        after delay: Duration,
        transport port: any LandKeeperTransport
    ) {
        guard joinSyncTurnBinding != syncBinding.current else { return }
        joinSyncTurnBinding = syncBinding.current
        joinSyncTurnsScheduledForTesting += 1
        beginRequestedSyncWork()
        let followUp = SyncTurnFollowUp(port: port, binding: syncBinding.current)
        if stageCoreSyncFollowUp(&side, .joinSync(delay: delay), followUp) { return }
        preconditionFailure("LandKeeper: a join sync turn is staged on a core (K2-3)")
    }

    /// Applies a refusal stored earlier in this step (a re-entry outside `callOut`, such as a
    /// handler calling the facade) before the step's output step, and returns whether it did.
    /// Same guard as the frame's backstop (`applyLateReentry`): not on a land that already
    /// failed or is draining, where `failLand` can't take it (Review r2 on #1089, S-C).
    mutating func applyStoredRefusal(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> Bool {
        guard side.failure == nil, !side.isDraining, behavior.reentrySentinel.reentryFailure != nil else { return false }
        _ = applyReentryFailure(behavior, &side, &outputs)
        return true
    }

    /// The output step of a turn, synchronous: the turn's events, then (when `wantsSync`) the sync
    /// phase, handed to the transport in this actor turn, and the result applied in it.
    /// `runTurnOutputs` for a turn body: the transport's phase and the joins-awaiting read go
    /// through `callOut`, so a re-entry in either ends the land in that call and its answer is
    /// never read; the phase's draft factories run in the body, with the sync-only turn's check.
    mutating func runTurnOutputs(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        transport: any LandKeeperTransport,
        events: [KeeperEmittedEvent],
        wantsSync: Bool,
        joinSyncOnly: Bool = false
    ) {
        // A failure a transport noted since this turn's apply ended ends the land here, as a
        // failed phase would (#704): no event and no phase.
        guard !applyPendingTransportFailure(behavior, &side, &outputs) else { return }
        // A refusal earlier in this step (a re-entry outside `callOut`, such as a handler calling
        // the facade) closed the output gate and posted no mail: the land ends here, before the
        // events and the sync phase, as the actor's mailbox ended it. A phase on the closed gate
        // would still commit its join flips, sync lag and recorded drafts for frames no client
        // gets (Review r1 on #1089, MF-1).
        if applyStoredRefusal(behavior, &side, &outputs) {
            inTurnSyncDue = false
            return
        }
        // A land without periodic sync runs the phase for joins waiting on it (#69): the turn
        // that consumed a join's input completes it in its own output step.
        var includeSync = wantsSync
        if !includeSync && !behavior.hasPeriodicSync {
            guard let awaiting = joinsAwaitingSync(behavior, &side, &outputs, transport: transport) else {
                // Refused: the land ended in the call, as after a failed phase.
                inTurnSyncDue = false
                return
            }
            includeSync = awaiting
        }
        guard case .answered(let recording) = callOut(behavior, &side, &outputs, { m, side in m.inTurnSyncRecording(behavior, side) }) else {
            // Refused: the land ended in the call, before the phase.
            inTurnSyncDue = false
            return
        }
        let inTurnEvents = events.map { InTurnServerEvent(event: $0.event, target: $0.target, sequence: $0.sequence) }
        switch callOut(behavior, &side, &outputs, { m, side in
            transport.runSyncPhaseInTurn(state: m.state, events: inTurnEvents, includeSync: includeSync, recording: recording)
        }) {
        case .refused:
            // The land ended in the call; nothing of the phase is recorded or applied.
            inTurnSyncDue = false
        case .answered(let output):
            let beforeRecording = behavior.reentrySentinel.reentryViolations
            recordSyncStream(behavior, side, output.syncStream)
            guard behavior.reentrySentinel.reentryViolations == beforeRecording else {
                _ = applyReentryFailure(behavior, &side, &outputs)
                inTurnSyncDue = false
                return
            }
            var refusedRead = false
            applyInTurnSyncResult(
                behavior,
                &side,
                &outputs,
                output.result,
                transport: transport,
                joinSyncOnly: joinSyncOnly,
                keepsEvents: output.keepsEvents,
                joinsAwaitingSync: { m, side, outputs in
                    let awaiting = m.joinsAwaitingSync(behavior, &side, &outputs, transport: transport)
                    if awaiting == nil { refusedRead = true }
                    return awaiting
                }
            )
            if refusedRead { inTurnSyncDue = false }
        }
    }

    /// Runs a handler on the model's state, in place, with `ctx.random` bound for this call:
    /// handlers are synchronous, so the body can't suspend and the model is mutated directly.
    ///
    /// The body gets the model `inout`, once per step, and passes `&m.state` to the handler: the
    /// access covers the whole model, so the body reaches any other field through `m`, never
    /// through `model`, and nothing the handler calls may read the keeper's model: on the live
    /// keeper, the entries that reach the core during a step (test entries aside) refuse it
    /// (`keeperReentry`), with `TurnCore`'s borrow check as the backstop; on the replay keeper's
    /// actor-stored model it is a dynamic exclusivity trap, in release builds too. Calls don't nest.
    ///
    /// `m` is the model its caller holds: an input turn's body passes its own binding (#700
    /// K1b-5a), other callers `&model`. With `.step`, the service is built from `m.landRandom`
    /// and its generator is written back in the same segment, after the body returns; a `defer`
    /// keeps draws made before a throw.
    ///
    /// Handlers throw only from `validate`, before they write: the input handlers (#586) and
    /// OnInitialize (#593). The destroy handlers don't throw.
    mutating func withHandlerStep<R>(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        _ ctx: LandContext,
        random: KeeperHandlerRandom = .step,
        dropsOutputs: Bool = false,
        _ body: (inout KeeperModel, LandContext) throws -> R
    ) rethrows -> R {
        // The counter is lent to a step that passes outputs (#700 K1b-5 D15.3); a destroy
        // handler's scope drops every output and borrows nothing.
        let lease = dropsOutputs ? nil : side.sharedSequenceLease
        switch random {
        case .detached(let service):
            let (bound, scope) = side.openStepScope(ctx, random: service, droppingInto: dropsOutputs ? side.sharedDestroyHandlerOutputsDropped : nil)
            let lentAt = sequence
            lease?.lend(sequence)
            defer {
                scope.close()
                endLease(lease, lentAt: lentAt)
            }
            return try body(&self, bound)
        case .step:
            let service = DeterministicRngService(continuing: landRandom, seed: behavior.config.landRandomSeed)
            let (bound, scope) = side.openStepScope(ctx, random: service, droppingInto: dropsOutputs ? side.sharedDestroyHandlerOutputsDropped : nil)
            let lentAt = sequence
            lease?.lend(sequence)
            // After the body's access to the model ends: it doesn't overlap. The scope closes
            // first, so no output runs after the counter is back.
            defer {
                scope.close()
                endLease(lease, lentAt: lentAt)
                landRandom = service.generator
            }
            return try body(&self, bound)
        }
    }

    /// Tests only (`.takeSequenceWhileLentForTesting`): a handler step whose body takes from the
    /// model's own counter while it is lent, which `endLease` counts.
    mutating func takeSequenceWhileLentForTesting(_ behavior: KeeperBehavior, _ side: KeeperTurnSide) {
        let ctx = makeContext(behavior, side,
            playerID: behavior.config.systemPlayerID,
            clientID: behavior.config.systemClientID,
            sessionID: behavior.config.systemSessionID
        )
        withHandlerStep(behavior, side, ctx) { m, _ in
            _ = m.sequence.take()
        }
    }

    /// Takes the counter back from a step's lease and ORs the step's staged sync requests into
    /// the table, before the body reads them (`takeSyncRequest`). `lentAt` is the model's
    /// counter when it was lent: a take from the model's own copy while lent would be lost when
    /// the lease's counter replaces it, so it is counted and asserted against (#914 review). The
    /// whole counter is compared: a re-evaluation take at `Int64.max` sets `exhausted` without
    /// moving `next`.
    private mutating func endLease(_ lease: KeeperSequenceLease?, lentAt: KeeperSequenceCounter) {
        guard let lease else { return }
        if sequence != lentAt, lease.noteTakenWhileLent() {
            assertionFailure("the model's sequence counter was taken from while lent to a handler step")
        }
        let (counter, requests) = lease.end()
        sequence = counter
        for (tickId, staged) in requests {
            var merged = syncRequestsByTick[tickId] ?? KeeperSyncRequests()
            merged.syncNow = merged.syncNow || staged.syncNow
            merged.syncBroadcastOnly = merged.syncBroadcastOnly || staged.syncBroadcastOnly
            syncRequestsByTick[tickId] = merged
        }
    }

    /// Applies a lifecycle input: recorded, then its handler. It can't fail: OnJoin and OnLeave
    /// don't throw (#586), and a replayed OnInitialize whose `validate` throws writes nothing and
    /// is noted for the initialize check (#593).
    mutating func applyLifecycleItem(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ lifecycleItem: PendingLifecycleItem, executingTickId: Int64, into applied: inout KeeperAppliedInputs) {
        // A leave's input ends its window in the segment that applies or skips it (#1097 step 6,
        // §4.7.1): the joins waiting for it resume after this segment, so after its write. One
        // leave is in flight per player, so the open marker is this item's.
        if lifecycleItem.kind == .leave, let playerID = lifecycleItem.playerID, let generation = leavesInFlight[playerID] {
            endLeaveInFlight(&side, of: playerID, generation: generation)
        }
        if skipsAfterDestroy(behavior, .lifecycle(lifecycleItem)) { return }
        // Recorded before the handler runs (see the action case). Its outputs are projected only
        // when something reads records, as the action case's are.
        let resolverOutputsDict = behavior.recordsInputs ? lifecycleItem.heldResolverOutputs.recordedEntries : [:]
        let recordedLifecycleEvent = ReevaluationRecordedLifecycleEvent(
            kind: lifecycleItem.kind.rawValue,
            sequence: lifecycleItem.sequence,
            tickId: executingTickId,
            playerID: lifecycleItem.playerID?.rawValue,
            clientID: lifecycleItem.clientID?.rawValue,
            sessionID: lifecycleItem.sessionID?.rawValue,
            deviceID: lifecycleItem.deviceID,
            isGuest: lifecycleItem.isGuest,
            metadata: lifecycleItem.metadata,
            resolverOutputs: resolverOutputsDict,
            resolvedAtTick: lifecycleItem.resolvedAtTick
        )
        applied.recordedLifecycleEvents.append(recordedLifecycleEvent)
        applied.appliedOrder.append(recordedLifecycleEvent.sequence)

        switch lifecycleItem.kind {
        case .initialize:
            guard let entry = behavior.ops.initialize,
                  !(side.replay?.replayedInitializeBeforeTickZero ?? false) else { break }
            // Only a record without an initialize record reaches this fallback, and a live run
            // writes one whenever it records: records before 2.1 no longer open
            // (`minimumReplayable`), so it is a crafted record. `ctx.tickId` is the executing tick
            // (0 for an item in tick 0, later for one a crafted record puts later), so the
            // outputs flush with that frame. The live run had the tick before it: with that ID,
            // OnInitialize's events would go to a tick whose outputs are already flushed (#593).
            let ctx = makeContext(behavior, side,
                playerID: behavior.config.systemPlayerID,
                clientID: behavior.config.systemClientID,
                sessionID: behavior.config.systemSessionID,
                tickId: executingTickId,
                resolverOutputs: lifecycleItem.heldResolverOutputs
            )
            // Execute handler synchronously (resolver outputs already injected). Only
            // re-evaluation queues an initialize item, for a record without an initialize record
            // (a live run writes one whenever it records). `invoke` throws only from `validate`,
            // before `apply` writes and with nothing emitted (#593).
            do {
                try withHandlerStep(behavior, side, ctx) { m, ctx in
                    try runInitialize(entry, &m.state, ctx)
                }
            } catch {
                behavior.logger.error("❌ OnInitialize's validate refused during re-evaluation: nothing is written", metadata: [
                    "error": .string(String(describing: error)),
                ])
                side.noteReplayedInitializeRefusal(error)
            }
        case .join:
            guard
                let playerID = lifecycleItem.playerID,
                let clientID = lifecycleItem.clientID,
                let sessionID = lifecycleItem.sessionID,
                let entry = behavior.ops.onJoin
            else { break }
            let ctx = makeContext(behavior, side,
                playerID: playerID,
                clientID: clientID,
                sessionID: sessionID,
                deviceID: lifecycleItem.deviceID,
                isGuest: lifecycleItem.isGuest,
                metadata: lifecycleItem.metadata,
                tickId: executingTickId,
                resolverOutputs: lifecycleItem.heldResolverOutputs
            )
            withHandlerStep(behavior, side, ctx) { m, ctx in
                runLifecycle(entry, &m.state, ctx)
            }
        case .leave:
            guard
                let playerID = lifecycleItem.playerID,
                let clientID = lifecycleItem.clientID,
                let sessionID = lifecycleItem.sessionID,
                let entry = behavior.ops.onLeave
            else { break }
            let ctx = makeContext(behavior, side,
                playerID: playerID,
                clientID: clientID,
                sessionID: sessionID,
                deviceID: lifecycleItem.deviceID,
                isGuest: lifecycleItem.isGuest,
                metadata: lifecycleItem.metadata,
                tickId: executingTickId,
                resolverOutputs: lifecycleItem.heldResolverOutputs
            )
            // The player is gone: the broadcast-only sync follows the pass, deferred until after
            // the pending items' removal.
            applied.shouldSyncBroadcastOnly = true
            withHandlerStep(behavior, side, ctx) { m, ctx in
                runLifecycle(entry, &m.state, ctx)
            }
        }
    }

    /// Applies one pending item to the state (synchronous) and appends its record to `applied`.
    /// The record is appended before the handler runs, so an item whose `validate` throws is
    /// recorded too (replay refuses it the same way); the error propagates to `applyInputs`.
    fileprivate mutating func applyPendingItem(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ item: KeeperPendingItem,
        executingTickId: Int64,
        into applied: inout KeeperAppliedInputs,
        preparedRecordBytes: [Int64: Result<Data, any Error>] = [:]
    ) throws -> KeeperAppliedItem {
        // A server input leaves the in-flight count once it is taken out to apply, whatever the
        // outcome (replay's items were never counted).
        if case .serverInput = item, serverInputsInFlight > 0 {
            serverInputsInFlight -= 1
        }
        if skipsAfterDestroy(behavior, item) { return .skipped }
        switch item {
        case let .action(actionItem):
            // The handler at the item's position (#700 K1b-1, F9); a hand-built item's is found
            // by its value's type.
            let handler: LandOps.Action
            if let index = actionItem.handlerIndex {
                guard behavior.ops.actions.indices.contains(index.position) else {
                    behavior.logger.error("Handler index out of range", metadata: [
                        "sequence": .stringConvertible(actionItem.sequence),
                        "position": .stringConvertible(index.position),
                    ])
                    return .skipped
                }
                handler = behavior.ops.actions[index.position]
            } else {
                let valueType = type(of: try actionItem.decoded.get())
                guard let found = behavior.ops.action(for: valueType) else {
                    behavior.logger.error("Handler not found for action type", metadata: [
                        "actionType": .string(String(describing: valueType)),
                    ])
                    return .skipped
                }
                handler = found
            }

            // Decoded at intake (#521), or when replay built the item (#700 K1a). A recorded
            // payload that didn't decode throws here, before the record, where its decode threw.
            let decodedAction = try actionItem.decoded.get()

            // Create context with resolver outputs
            let ctx = makeContext(behavior, side,
                playerID: actionItem.playerID,
                clientID: actionItem.clientID,
                sessionID: actionItem.sessionID,
                tickId: executingTickId,
                resolverOutputs: actionItem.heldResolverOutputs
            )

            // Recorded before the handler runs: an input whose `validate` throws is recorded too, so
            // replay runs it again and it fails the same way (`applyInputs`). Built only when
            // something reads records (#521): the payload's tree may have to be built for it.
            if behavior.recordsInputs {
                let resolverOutputsDict = actionItem.heldResolverOutputs.recordedEntries
                applied.recordedActions.append(ReevaluationRecordedAction(
                    kind: "action",
                    sequence: actionItem.sequence,
                    typeIdentifier: String(describing: handler.actionType),
                    payload: try actionItem.recorded?.bytes
                        ?? KeeperModel.recordBytes(actionItem.sequence, prepared: preparedRecordBytes) { try KeeperModel.fallbackRecordBytes(decodedAction) },
                    payloadEncoding: actionItem.recorded?.encoding ?? .json,
                    playerID: actionItem.playerID.rawValue,
                    clientID: actionItem.clientID.rawValue,
                    sessionID: actionItem.sessionID.rawValue,
                    resolverOutputs: resolverOutputsDict,
                    resolvedAtTick: actionItem.resolvedAtTick
                ))
            }
            applied.appliedOrder.append(actionItem.sequence)

            // Execute handler and capture response
            // Throws only from the type check or `validate`, before anything is written (#586).
            let response = try withHandlerStep(behavior, side, ctx) { m, ctx in
                try handler.run(&m.state, decodedAction, ctx)
            }
            return .action(response: response)


        case let .clientEvent(eventItem):
            // Find handlers for this event type
            guard let descriptor = behavior.ops.clientEventRegistry.findDescriptor(for: eventItem.typeIdentifier) else {
                behavior.logger.error("Event descriptor not found", metadata: [
                    "eventType": .string(eventItem.typeIdentifier),
                ])
                return .skipped
            }

            // One handler per event type (#586).
            guard let handler = behavior.ops.clientEvent(for: descriptor.type) else {
                behavior.logger.error("No handler found for client event", metadata: [
                    "eventType": .string(eventItem.typeIdentifier),
                ])
                return .skipped
            }

            // Create context (client events don't have resolver outputs)
            let ctx = makeContext(behavior, side,
                playerID: eventItem.playerID,
                clientID: eventItem.clientID,
                sessionID: eventItem.sessionID,
                tickId: executingTickId,
                resolverOutputs: [:]
            )

            // Recorded before the handlers run (see the action case).
            if behavior.recordsInputs {
                applied.recordedClientEvents.append(ReevaluationRecordedClientEvent(
                    kind: "clientEvent",
                    sequence: eventItem.sequence,
                    typeIdentifier: eventItem.typeIdentifier,
                    payload: try eventItem.recorded?.bytes
                        ?? KeeperModel.recordBytes(eventItem.sequence, prepared: preparedRecordBytes) { try KeeperModel.fallbackRecordBytes(eventItem.payload) },
                    payloadEncoding: eventItem.recorded?.encoding ?? .json,
                    playerID: eventItem.playerID.rawValue,
                    clientID: eventItem.clientID.rawValue,
                    sessionID: eventItem.sessionID.rawValue,
                    resolvedAtTick: eventItem.resolvedAtTick
                ))
            }
            applied.appliedOrder.append(eventItem.sequence)

            // An event runs the value decoded at intake (#521) or when replay built it (#700 K1a).
            // A payload that didn't decode is dropped, as its handler dropped it (#362 counts a
            // too-deep one), without entering the state wrapper: only a handler call does
            // (#700 K1b-1, S6).
            let decoded: any ClientEventPayload
            switch eventItem.payload {
            case .decoded(let value):
                decoded = value
            case .failed(let failure):
                if case .tooDeep(let limit) = failure {
                    PayloadNesting.noteDroppedClientEvent(
                        type: String(describing: handler.eventType), PayloadNesting.TooDeep(limit: limit)
                    )
                }
                return .other
            }
            // Throws only from `validate`, before anything is written (#586).
            var ranHandler = true
            try withHandlerStep(behavior, side, ctx) { m, ctx in
                ranHandler = try handler.run(&m.state, decoded, ctx)
            }
            if !ranHandler {
                // A hand-built handler whose type differs from its descriptor's: skipped, as when
                // the handler decoded it (A7's land stop comes with A8's registration refusal).
                behavior.logger.error("Client event skipped: its handler's type differs from its descriptor's", metadata: [
                    "eventType": .string(eventItem.typeIdentifier),
                    "handlerType": .string(String(describing: handler.eventType)),
                ])
            }

        case let .serverInput(inputItem):
            guard let handler = behavior.ops.serverInputs[inputItem.typeIdentifier] else {
                // Only replay gets here: live refuses an undeclared type at submit.
                behavior.logger.warning("Server input skipped: the land declares no handler for its type", metadata: [
                    "inputType": .string(inputItem.typeIdentifier),
                    "sequence": .stringConvertible(inputItem.sequence),
                ])
                return .skipped
            }
            let ctx = makeContext(behavior, side,
                playerID: LandContext.systemPlayerID,
                clientID: LandContext.systemClientID,
                sessionID: LandContext.systemSessionID,
                tickId: executingTickId
            )
            // Recorded before the handlers run (see the action case).
            let recorded = ReevaluationRecordedServerInput(
                sequence: inputItem.sequence,
                typeIdentifier: inputItem.typeIdentifier,
                payload: inputItem.bytes,
                resolvedAtTick: inputItem.resolvedAtTick
            )
            applied.recordedServerInputs.append(recorded)
            applied.appliedOrder.append(recorded.sequence)
            // A recorded payload that failed to decode when replay built the item throws here,
            // after its record append and before the state wrapper: only a handler call enters
            // it (#700 K1b-1, S5).
            let input = try inputItem.decoded.get()
            // Throws only from `validate`, before anything is written (#586).
            try withHandlerStep(behavior, side, ctx) { m, ctx in
                try handler.run(&m.state, input, ctx)
            }

        case .landFailure:
            // Not an input: nothing is applied or recorded. The batch ends at it, and the
            // failure ends the land after the loop (`applyInputs`).
            return .other

        case .flowInputTurn:
            preconditionFailure("#954: a flow item is applied by `applyInputs` in the batch's frame, not here")

        case let .shutdown(shutdownItem):
            // Recorded like any input. No handler runs: a forced shutdown runs no OnLeave (#382).
            let recorded = ReevaluationRecordedLifecycleEvent(
                kind: KeeperModel.shutdownLifecycleKind,
                sequence: shutdownItem.sequence,
                tickId: executingTickId,
                playerID: nil,
                clientID: nil,
                sessionID: nil,
                deviceID: nil,
                isGuest: nil,
                metadata: [:],
                resolverOutputs: [:],
                resolvedAtTick: shutdownItem.resolvedAtTick
            )
            applied.recordedLifecycleEvents.append(recorded)
            applied.appliedOrder.append(recorded.sequence)
            // In re-evaluation `players` holds the replay's viewers: the shutdown only ends the
            // replay (`completeShutdownTurn`).
            // The leaves in flight stay open until the drain flag is set (`completeShutdownTurn`
            // in a live turn; `shutdownIfIdle` on the turnless paths): a join resumed before it
            // would find the land not yet draining and insert after the shutdown turn (#943).
            if behavior.config.mode == .live {
                players.removeAll()
                noteEntriesCleared(behavior)
                side.playerServices.removeAll()
                rejoinReservations.removeAll()
            }

        case let .lifecycle(lifecycleItem):
            applyLifecycleItem(behavior, &side, lifecycleItem, executingTickId: executingTickId, into: &applied)
        }
        return .other
    }

    /// Applies `items` in order (synchronous), on every path (input turn, tick turn, a
    /// re-evaluation tick's inputs), and removes them all from the queue in the same segment.
    ///
    /// An input P whose `validate` throws (or whose payload doesn't decode) is refused alone
    /// (#586): its outcome is its error (its caller gets it), and the inputs after it continue in
    /// the same pass with their own outcomes. P wrote nothing and emitted nothing: handlers throw
    /// only before they write. P is not run again and blocks nothing. P is recorded like the
    /// others, in order (`applyPendingItem` records before the handler runs), and listed as
    /// rejected (`KeeperAppliedInputs.rejected`, record format 3.5), so replay runs it again and checks
    /// it is refused the same way. Lifecycle inputs can't fail: OnJoin and OnLeave don't throw.
    ///
    /// A flow item (#954 5b-2a) runs through `flowInputTurn`, in this batch's frame; its commit's
    /// answers come back in `flowHandoffs`, which the turn body sends last through its
    /// `sendFlowReply` (`answerFlowHandoffs`). A driver that holds a `Turn` passes `turn.reply`;
    /// one without passes `noFlowReply`. A new driver needs its own case in
    /// `KeeperFlowFrameTests` reading `flowCallersWaiting`: nothing else shows that its closure
    /// delivers the reply.
    mutating func applyInputs(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ items: [KeeperPendingItem],
        executingTickId: Int64,
        removingFromQueue: Bool = true,
        preparedRecordBytes: [Int64: Result<Data, any Error>] = [:],
        reportJoins: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs, [JoinInputResult]) -> Void,
        flowInputTurn: (inout KeeperModel, inout KeeperFlowFrame, KeeperPendingFlowInputTurnItem) -> KeeperFlowInputDisposition
    ) -> KeeperInputApplication {
        var applied = KeeperAppliedInputs(executingTickId: executingTickId)
        var outcomes: [Int64: Result<InputOutcome, any Error>] = [:]
        var failureCount = 0
        var joinResults: [JoinInputResult] = []
        // The shutdown is the last input a land applies (#382): the batch ends at it.
        var consumed = items.count
        var appliedShutdown = false
        // A transport-reported failure (#535) ends the batch too: the inputs behind it are
        // dropped with `landClosed` by the settle.
        var appliedFailure: LandFailure?
        // A flow item's commit answers (#954 5b-2a), sent at the batch's end, each once.
        var flowHandoffs: [FlowHandoff] = []
        // A flow item whose step settled ends the batch there (#954 plan §7.5, MF2).
        var flowSettled = false
        // A join's drain found the land failing (#954 5b-2b): the batch ends at its item, and its
        // caller's refusal is sent as it is.
        var joinDrainRefused = false
        var flowRefusals: [FlowHandoff] = []
        for (index, item) in items.enumerated() {
            if case let .landFailure(failureItem) = item {
                consumed = index + 1
                appliedFailure = failureItem.failure
                break
            }
            if case let .flowInputTurn(flowItem) = item {
                // The flow's link runs in this step's frame (plan §7.5): the side moves into the
                // frame and back on every path (P22: no `defer` after a `consume`), and the
                // flow's own staging joins the step's outputs only when its step committed.
                var frame = KeeperFlowFrame(held: consume side)
                flowFrameLent = true
                let disposition = flowInputTurn(&self, &frame, flowItem)
                flowFrameLent = false
                side = frame.held.take()!
                switch disposition {
                case .committed(let handoffs):
                    outputs.append(frame.outputs)
                    outcomes[item.sequence] = .success(.none)
                    // The join's drain, per handoff, in this step (plan §7.5 item 4).
                    for handoff in handoffs {
                        switch joinFlowDrain(behavior, &side, handoff, itemSequence: item.sequence, executingTickId: executingTickId, applied: &applied, joinResults: &joinResults) {
                        case let .answer(answered): flowHandoffs.append(answered)
                        case let .refused(answered):
                            flowRefusals.append(answered)
                            joinDrainRefused = true
                        }
                    }
                    guard joinDrainRefused else { continue }
                    consumed = index + 1
                case .settled:
                    // The final check saw the land's failure, so the rest of the batch would be
                    // refused: it ends here, and the failure is applied after the loop.
                    consumed = index + 1
                    flowSettled = true
                }
                break
            }
            // A lifecycle input can't fail: OnJoin and OnLeave don't throw (#586).
            if case let .lifecycle(lifecycle) = item {
                applyLifecycleItem(behavior, &side, lifecycle, executingTickId: executingTickId, into: &applied)
                // The leave's window ended at its apply: a firing ignored for it starts over.
                if lifecycle.kind == .leave { rearmDestroyAfterIgnoredFiring(behavior, &side, &outputs) }
                if lifecycle.kind == .join { joinResults.append(JoinInputResult(sequence: item.sequence)) }
                outcomes[item.sequence] = .success(.none)
                continue
            }
            do {
                switch try applyPendingItem(behavior, &side, item, executingTickId: executingTickId, into: &applied, preparedRecordBytes: preparedRecordBytes) {
                case .action(let response): outcomes[item.sequence] = .success(.response(response))
                case .other, .skipped: outcomes[item.sequence] = .success(.none)
                }
            } catch {
                // Thrown by `validate` (or a payload check) before anything was written (#586).
                failureCount += 1
                outcomes[item.sequence] = .failure(error)
                // Listed only when it was recorded: a payload that doesn't decode throws before its
                // record, and the rejected list names recorded inputs only.
                if applied.appliedOrder.last == item.sequence {
                    applied.rejected.append(item.sequence)
                    if behavior.config.mode == .reevaluation { side.replay!.replayRejected.append(item.sequence) }
                }
                behavior.logger.error("Input refused by its validate; the inputs after it continue", metadata: [
                    "sequence": .stringConvertible(item.sequence),
                    "error": .string(String(describing: error)),
                ])
            }
            if item.isShutdown {
                consumed = index + 1
                appliedShutdown = true
                break
            }
        }
        if removingFromQueue { removePendingItems(items.prefix(consumed)) }
        // A failure noted on the mailbox came first, even when another closer's submit queued its
        // item ahead of the noted one's (#704): the noted failure stays the cause. Applied before
        // the join report, so a re-entry refused in that report can't outrank it. (A batch holds
        // a failure item or a shutdown, never both: each ends it.)
        if let appliedFailure {
            failLand(behavior, &side, &outputs, side.sharedTransportFailure.failure ?? appliedFailure, endsInputs: true, appliedInputs: !applied.appliedOrder.isEmpty)
        } else if joinDrainRefused {
            // The admission re-entered (the sentinel posted it) or the mailbox holds a failure:
            // applied after the prefix, as the settle's (plan §7.5 item 5).
            if side.failure == nil {
                if let cause = side.sharedTransportFailure.failure {
                    failLand(behavior, &side, &outputs, cause, endsInputs: true, appliedInputs: !applied.appliedOrder.isEmpty)
                } else {
                    _ = applyReentryFailure(behavior, &side, &outputs, endsInputs: true, appliedInputs: !applied.appliedOrder.isEmpty)
                }
            }
        } else if flowSettled {
            // The settle's cause is the land's first typed failure: the final check reads the
            // drain flag, then the mailbox, both set-once (the engine records a failure only
            // from that check, so its text always names one of them; case 1).
            guard let cause = side.failure ?? side.sharedTransportFailure.failure else {
                preconditionFailure("#954: a flow step settled with no failure in the mailbox or the drain flag")
            }
            failLand(behavior, &side, &outputs, cause, endsInputs: true, appliedInputs: !applied.appliedOrder.isEmpty)
        }
        // A port call: in a turn body the caller reports through `callOut` (`reportJoinsInTurn`).
        // After a failure item the gate is closed already; the report still goes to the
        // transport, which only marks the joins consumed.
        reportJoins(&self, &side, &outputs, joinResults)
        if appliedShutdown { completeShutdownTurn(behavior, &side) }
        return KeeperInputApplication(applied: applied, outcomes: outcomes, failureCount: failureCount, consumed: consumed, flowHandoffs: flowHandoffs, flowRefusals: flowRefusals)
    }

    /// `runTickTurn`'s body, on the model the turn holds (#700 K1b-5a step 2). The tick handler
    /// runs in the hold, as an input's handler does (`withHandlerStep`); so does the state hash,
    /// whose conversion is the sync phase's.
    mutating func tickTurnBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        handler: any StagedEntry,
        tickId: Int64,
        transport: (any LandKeeperTransport)?,
        fold: PendingFold?,
        foldStart: ContinuousClock.Instant?,
        flowInputTurn: (inout KeeperModel, inout KeeperFlowFrame, KeeperPendingFlowInputTurnItem) -> KeeperFlowInputDisposition,
        sendFlowReply: (InputID, Result<KeeperReply, any Error>) -> Void
    ) -> KeeperTickTurnOutput {
        // No port: no fold to report and no sync phase; the tick's events and sync request are
        // still taken below and recorded, so the collector is drained (#546 L2d). A sync folded
        // into this tick ends with it: kept, it would be reported, and its due sync run, by the
        // first tick turn after a later attach, as that turn's.
        // A refused fold report ends the land in the call; its inputs are dropped then, so the
        // failure branch below records the tick with none.
        if let transport {
            takePendingFold(behavior, &side, &outputs, fold: fold, start: foldStart, transport: transport)
        } else {
            inTurnSyncDue = false
        }
        // Sequence watermark W1 (before inputs).
        let sequenceBeforeInputs = sequence.next
        // A failing input fails alone; the others and the tick handler still run (`applyInputs`).
        let application = applyInputs(behavior, &side, &outputs, readyPendingItemsInOrder(), executingTickId: tickId, reportJoins: { m, side, outputs, results in
            m.reportJoinsInTurn(behavior, &side, &outputs, results)
        }, flowInputTurn: flowInputTurn)
        let applied = application.applied
        // Last, on every return path: by then the turn has decided whether it ended the land.
        defer { answerFlowHandoffs(behavior, side, application.flowHandoffs, refusals: application.flowRefusals, sendFlowReply) }
        // A failure a transport noted outside the turn ends this tick's inputs here, before the
        // handler (#704), as a failure item in the batch does: the record then matches what replay
        // does at a failure that ended a tick's inputs, which skips the handler.
        if side.failure == nil { _ = finishApply(behavior, &side, &outputs, appliedInputs: !applied.appliedOrder.isEmpty) }
        if side.failure != nil {
            // The land failed in this batch (#535): no tick handler, no events, no sync. The
            // inputs applied before it are recorded; no state hash and no W2 (it never ran).
            lastCommittedTickId = tickId
            // The prefix's events and sync requests are taken and not sent: no output after a
            // failure (§3.2 step 4).
            _ = takeEmittedEvents(side, forTick: tickId)
            _ = takeSyncRequest(side, forTick: tickId, applied: applied)
            var record = makeTurnRecord(behavior, tickId: tickId, applied: applied, emitted: [])
            record.sequenceBeforeInputs = sequenceBeforeInputs
            return KeeperTickTurnOutput(record: record)
        }

        let ctx = makeContext(behavior, side,
            playerID: behavior.config.systemPlayerID,
            clientID: behavior.config.systemClientID,
            sessionID: behavior.config.systemSessionID,
            tickId: tickId
        )
        // Sequence watermark W2 (before the tick handler).
        let sequenceBeforeTickHandler = sequence.next
        withHandlerStep(behavior, side, ctx) { m, ctx in
            runLifecycle(handler, &m.state, ctx)
        }
        lastCommittedTickId = tickId

        var stateHash: String?
        var stateSnapshot: StateSnapshot?
        if behavior.config.enableLiveStateHashRecording, behavior.reevaluationRecorder != nil {
            let (hash, snapshot) = liveStateHash(behavior, tickId: tickId)
            stateHash = hash
            if EnvHelpers.getEnvBool(key: EnvKeys.Runtime.stateSnapshotRecording, defaultValue: false) {
                stateSnapshot = snapshot
            }
        }

        let emitted = takeEmittedEvents(side, forTick: tickId)
        // Always take this tick's requests, so a folded sync does not leave them in the collector.
        let requested = takeSyncRequest(side, forTick: tickId, applied: applied)
        // A join this turn made ready (its OnJoin consumed, its session registered) flips in
        // this turn's sync phase rather than at the next periodic sync (#69): its JoinResponse
        // then waits for the tick that applies OnJoin only. The turn's sync is a full one, so
        // the members get this turn's changes now too, one sync earlier than the cadence.
        // (A land without periodic sync runs the phase for joins anyway: `runTurnOutputs`.)
        let cadenceSync = inTurnSyncDue || requested
        // A refused port call ends the land in that call: no output step follows, as after a
        // failed phase. The tick's events are recorded, taken and not sent.
        // A handler's refusal ends the land before the join-sync decision, so a refused tick
        // counts no join-sync tick and reports none (Review r2 on #1089). With no transport no
        // output step follows, and the frame's backstop applies it, as on a portless turn.
        var refused = false
        if transport != nil { refused = applyStoredRefusal(behavior, &side, &outputs) }
        var joinSync = false
        if !refused, !cadenceSync {
            if let allowed = periodicJoinSyncAllowed(behavior, &side, &outputs, transport: transport) {
                joinSync = allowed
            } else {
                refused = true
            }
        }
        if joinSync {
            // Tick and sync work in one turn that is not a fold: counted apart, so turn timing
            // can tell these turns from folded ones.
            joinSyncTicks += 1
            if transportRecordsFolds, let transport,
               case .refused = callOut(behavior, &side, &outputs, { _, _ in transport.noteInTurnJoinSyncTick() }) {
                refused = true
            }
        }
        if refused {
            inTurnSyncDue = false
        } else if let transport {
            runTurnOutputs(behavior, &side, &outputs, transport: transport, events: emitted, wantsSync: cadenceSync || joinSync, joinSyncOnly: joinSync)
        }
        side.probe?("turn-end")

        var record = makeTurnRecord(behavior, tickId: tickId, applied: applied, emitted: emitted)
        record.stateHash = stateHash
        record.stateSnapshot = stateSnapshot
        record.sequenceBeforeInputs = sequenceBeforeInputs
        record.sequenceBeforeTickHandler = sequenceBeforeTickHandler
        return KeeperTickTurnOutput(record: record)
    }

    /// At a tick turn's start: the fold it carries, if any, with how late the turn started
    /// against the deadline the sync folded on (#232). Once per turn. A fold whose sync already
    /// ran in a sync-only turn (`inTurnSyncDue` cleared) is not this turn's and is dropped.
    mutating func takePendingFold(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        fold: PendingFold?,
        start: ContinuousClock.Instant?,
        transport: any LandKeeperTransport
    ) {
        guard let fold, let start else { return }
        guard inTurnSyncDue else { return }
        let report = InTurnSyncFold(
            overdueAtFold: fold.overdueAtFold,
            tickLateness: start - fold.deadline,
            coincidentWindow: behavior.coincidentSyncWindow
        )
        if report.isLate { lateFoldedSyncs += 1 }
        // A refusal ends the land in the call (`callOut`), before the tick's inputs: the caller's
        // failure branch skips them and the handler, so the position says the failure ended
        // the tick's inputs (`endsInputs`), with none applied, and replay skips them too.
        if transportRecordsFolds {
            _ = callOut(behavior, &side, &outputs, endsInputs: true, appliedInputs: false, { _, _ in transport.noteInTurnSyncFold(report) })
        }
    }

    /// The record of a turn's inputs and server events for `tickId`.
    fileprivate func makeTurnRecord(
        _ behavior: KeeperBehavior,
        tickId: Int64,
        applied: KeeperAppliedInputs,
        emitted: [KeeperEmittedEvent]
    ) -> ReevaluationTickRecord {
        ReevaluationTickRecord(
            tickId: tickId,
            actions: applied.recordedActions,
            clientEvents: applied.recordedClientEvents,
            lifecycleEvents: applied.recordedLifecycleEvents,
            serverEvents: emitted.map { item in
                ReevaluationRecordedServerEvent(
                    kind: "serverEvent",
                    sequence: item.sequence,
                    tickId: item.tickId,
                    typeIdentifier: item.event.type,
                    payload: item.event.payload,
                    target: ReevaluationEventTargetRecord.from(item.target)
                )
            },
            serverInputs: applied.recordedServerInputs,
            // A tickless land records them on its pass instead (#586).
            rejected: behavior.isTickless ? [] : applied.rejected
        )
    }

    /// Whether the sync requests handlers made for `tickId` (taken from the collector) or a
    /// leave in `applied` ask for a sync phase. A broadcast-only request runs the full phase in a
    /// turn: the leave's effects go out with the turn's frames.
    fileprivate mutating func takeSyncRequest(_ side: KeeperTurnSide, forTick tickId: Int64, applied: KeeperAppliedInputs?) -> Bool {
        let requests = syncRequestsByTick.removeValue(forKey: tickId)
        return requests?.syncNow == true
            || requests?.syncBroadcastOnly == true
            || applied?.shouldSyncBroadcastOnly == true
    }

    /// `applyInputs`' join report outside a turn body: only re-evaluation's paths
    /// (`processPendingActions`, the replay passes), where `noteJoinInputsConsumed` returns before
    /// the port. Every live path applies inputs in a turn body (`reportJoinsInTurn`).
    mutating func reportJoinsOutsideTurn(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ results: [JoinInputResult]) {
        side.noteJoinInputsConsumed(behavior, results) // lint-allow: bare-port: re-evaluation only; noteJoinInputsConsumed returns before the port on a keeper that isn't live
    }

    /// `applyInputs`' join report in a turn body: through `callOut`, so a re-entry from the port
    /// ends the land in that call. The report comes after the pass applied its joins and before
    /// its number is taken, so a refusal names the pass in progress.
    mutating func reportJoinsInTurn(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ results: [JoinInputResult]
    ) {
        guard !results.isEmpty else { return }
        // Non-empty results: the pass applied at least one join before the report.
        _ = callOut(behavior, &side, &outputs, endsInputs: true, appliedInputs: true, { _, side in side.noteJoinInputsConsumed(behavior, results) })
    }

    // MARK: Drain segments (#700 K2-1b)

    /// D1: no destroy timer from now on; then the tick in flight, if any.
    mutating func drainBegin(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        dropFlowInputs: (inout KeeperModel) -> Void
    ) -> KeeperDrainRequest {
        side.cancelDestroy()
        if ticksInFlight > 0 {
            // Tests: fired in this segment, so a test's next keeper call runs once the drain
            // is parked at the tick wait.
            side.probe?("drain-waits-for-tick")
            return .waitForTick
        }
        return drainAfterTicks(behavior, &side, &outputs, dropFlowInputs: dropFlowInputs)
    }

    /// D2: no tick runs. Intake has been closed since `isDraining` was set, so the pending
    /// inputs are all there will be: they are dropped and their waiting callers get
    /// `.landClosed`. Then the destroy handlers, except on a land whose initialization failed
    /// (#104: they would act on, or save, a state never set up) or hasn't applied OnInitialize
    /// (#946: the drain began during its resolvers), or a re-evaluation keeper (#826:
    /// the record holds no destroy or finalize event to verify them against, and their resolvers
    /// and AfterFinalize could reach outside services).
    mutating func drainAfterTicks(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        dropFlowInputs: (inout KeeperModel) -> Void
    ) -> KeeperDrainRequest {
        // The flow items first, each in the engine's own drop step (MF-4), so their callers
        // have `landClosed` before any destroy handler, as the other inputs' callers do (#954
        // 5b-2a, Review r1 MF1). The queue is then empty for `assertDrainIsClosed`.
        dropFlowInputs(&self)
        dropPendingInputs(behavior, &side, reason: "drain")
        destroyHandlersStarted = true
        // OnInitialize must have applied (#946): a drain that beat it (a land failure during its
        // resolvers) would otherwise run the handlers on, and save, a state never set up.
        let stateIsSetUp = initializationApplied || behavior.ops.initialize == nil
        guard initializationFailure == nil, stateIsSetUp, behavior.config.mode == .live else { return .notifyTransport }
        // The drain's handlers aren't repeated from the record, so their draws come from one
        // copy of the land's generator, never written back: OnDestroyWhenEmpty, OnFinalize and
        // AfterFinalize continue one sequence instead of repeating each other's.
        return nextDestroyStep(behavior, &side, &outputs, from: .onDestroyWhenEmpty, random: detachedRandom(behavior))
    }

    /// The destroy handlers after the tick wait run with no ticket: nothing else can change the
    /// state across their awaits.
    private func assertDrainIsClosed(_ side: KeeperTurnSide) {
        assert(side.isDraining && ticksInFlight == 0 && pendingItems.isEmpty, "the drain's handlers run with intake closed, no tick and nothing pending")
    }

    /// The next destroy handler the land declares, from `kind` on. One with resolvers returns
    /// them, built from the State it will see; one without runs in this segment and the drain
    /// goes on. AfterFinalize returns its snapshot. Then `onLandDestroyed`.
    private mutating func nextDestroyStep(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        from kind: KeeperDestroyHandlerKind,
        random: DeterministicRngService
    ) -> KeeperDrainRequest {
        assertDrainIsClosed(side)
        let handlers = behavior.ops
        var next: KeeperDestroyHandlerKind? = kind
        while let current = next {
            next = KeeperDestroyHandlerKind(rawValue: current.rawValue + 1)
            let ctx = makeContext(behavior, side,
                playerID: behavior.config.systemPlayerID,
                clientID: behavior.config.systemClientID,
                sessionID: behavior.config.systemSessionID
            )
            let resolvers: [any AnyResolverExecutor]
            switch current {
            case .onDestroyWhenEmpty:
                guard behavior.ops.onDestroyWhenEmpty != nil else { continue }
                resolvers = handlers.onDestroyWhenEmptyResolverExecutors
            case .onFinalize:
                guard let entry = behavior.ops.onFinalize else { continue }
                // Built from the State the handler will see: OnDestroyWhenEmpty's write is in.
                resolvers = entry.prepare(state, NoEntryInput(), ValidateContext(ctx))
            case .afterFinalize:
                guard let afterFinalize = behavior.ops.afterFinalize else { continue }
                return .runAfterFinalize(KeeperAfterFinalizeStep(snapshot: state, ctx: ctx, random: random, handler: afterFinalize))
            }
            if !resolvers.isEmpty {
                return .runDestroyResolvers(KeeperDestroyHandlerStep(
                    kind: current,
                    ctx: ctx,
                    resolvers: resolvers,
                    resolverContext: makeResolverContext(behavior, ctx),
                    random: random
                ))
            }
            applyDestroyHandler(behavior, side, current, ctx: ctx, random: random)
        }
        return .notifyTransport
    }

    /// A destroy handler in one synchronous segment. It can't throw (#593): the land is ending,
    /// so nothing would act on a refusal. Its outputs are dropped: nothing takes them after the
    /// drain began (#893).
    private mutating func applyDestroyHandler(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        _ kind: KeeperDestroyHandlerKind,
        ctx: LandContext,
        random: DeterministicRngService
    ) {
        guard let entry = behavior.ops.destroyEntry(kind) else {
            preconditionFailure("the drain applies a destroy handler the land doesn't declare: \(kind.name)")
        }
        withHandlerStep(behavior, side, ctx, random: .detached(random), dropsOutputs: true) { m, ctx in
            runLifecycle(entry, &m.state, ctx)
        }
    }

    /// D3: a destroy handler's resolvers ended. A failure is logged and skips the handler; the
    /// drain goes on.
    mutating func destroyHandlerResolved(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ step: KeeperDestroyHandlerStep,
        _ result: Result<LandContext, any Error>
    ) -> KeeperDrainRequest {
        assertDrainIsClosed(side)
        switch result {
        case let .success(ctx):
            applyDestroyHandler(behavior, side, step.kind, ctx: ctx, random: step.random)
        case let .failure(error):
            behavior.logger.error("❌ \(step.kind.name) resolvers failed: the handler is skipped", metadata: [
                "error": .string(String(describing: error)),
            ])
        }
        guard let next = KeeperDestroyHandlerKind(rawValue: step.kind.rawValue + 1) else { return .notifyTransport }
        return nextDestroyStep(behavior, &side, &outputs, from: next, random: step.random)
    }

    /// D4: AfterFinalize returned.
    mutating func drainAfterFinalize(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> KeeperDrainRequest {
        assertDrainIsClosed(side)
        return .notifyTransport
    }

    /// D5: `onLandDestroyed` returned. The destruction is finished (a later `setTransport`
    /// attaches the released stand-in), and the bound requester is dropped (#546 L2a). Ends
    /// #522's exception: this bookkeeping is a turn's.
    mutating func drainFinished(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) {
        assertDrainIsClosed(side)
        side.sharedBoundRequester.object = nil
        destructionFinished = true
    }

    // MARK: Initialization segments (#700 K2-1b)

    /// I1: the registration checks, then the replay header, OnInitialize's resolvers, or
    /// OnInitialize itself in this segment when it has none.
    mutating func initializeBegin(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> KeeperInitializeRequest {
        let ops = behavior.ops
        // The backstop for a keeper no registration checked (#535 §4): a state type that fails
        // the synced-state rows, a definition with two handlers for one client-event or
        // server-input type, or a node it declares once declared twice (#586, #796), one whose
        // client event registrations and handlers disagree (#771), or one holding a node its
        // builder doesn't recognize (#794), fails initialization, as an OnInitialize resolver
        // timeout does, before any handler runs. One cached lookup per state type.
        let registration = behavior.ops.registration
        let problems = registration.syncProblems
        // #769 §3.4: a live keeper for a land that declares services needs its services value; a
        // replay never calls `resolve`.
        let missingServices = behavior.config.mode == .live && behavior.resolverServices == nil
            ? registration.servicesType.map { String(reflecting: $0) } : nil
        // A value of another type would fail every resolving input with `servicesMismatch`. A land
        // that declares no services takes `NoServices`, which an erased factory can replace too.
        var wrongServices: String?
        if behavior.config.mode == .live, let value = behavior.resolverServices {
            let declared: Any.Type = registration.servicesType ?? NoServices.self
            let accepts = registration.acceptsServices ?? { $0 is NoServices }
            if !accepts(value) {
                wrongServices = "declared \(String(reflecting: declared)), given \(String(reflecting: type(of: value)))"
            }
        }
        if registration.hasProblems || missingServices != nil || wrongServices != nil {
            let error = LandRegistrationError(
                landType: behavior.ops.landID,
                payload: nil,
                sync: problems.isEmpty ? nil : SyncRegistrationError(problems: problems),
                duplicateHandlers: registration.duplicateHandlers,
                clientEventMismatches: registration.clientEventMismatches,
                unrecognizedNodes: registration.unrecognizedNodes,
                missingServices: missingServices,
                wrongServices: wrongServices,
                resolverDeclarations: registration.resolverDeclarationProblems
            )
            behavior.logger.error("❌ The land fails the registration check: the land is torn down", metadata: [
                "error": .string(error.description),
            ])
            return initializeFail(behavior, &side, &outputs, error)
        }
        if behavior.config.mode == .reevaluation {
            initializationPhase = .replaying
            if let source = side.replay?.reevaluationSource { return .checkReplayHeader(source) }
            return .runReplayBeforeTickZero
        }
        // Execute OnInitialize immediately in live mode (preserve existing semantics). Record it
        // as a lifecycle event under tick 0 so replay can apply it deterministically before the
        // first tick handler runs.
        guard behavior.config.mode == .live, behavior.ops.initialize != nil else {
            initializationPhase = .finishing
            return initializeFinish(behavior, &side, &outputs)
        }
        let taken = sequence.take()
        let ctx = makeContext(behavior, side,
            playerID: behavior.config.systemPlayerID,
            clientID: behavior.config.systemClientID,
            sessionID: behavior.config.systemSessionID,
            tickId: lastCommittedTickId
        )
        // A land failure applied before this segment (a core step before `.initialize`, or a
        // deferred keeper initialization) has started the drain: no resolver may start then.
        // `failLand` found no box to cancel, and the next drain check would be
        // `initializeResolved`'s, after resolvers that may never return (Review r1 on #996).
        // Both branches below come after this check.
        guard !side.isDraining else { return initializeEndedByDrain(behavior, &side, &outputs) }
        // The resolvers' values are built from the initial State, here, before the group runs
        // (#769). A closure that built none has no group to run.
        if let entry = ops.initialize,
           case let executors = entry.prepare(state, NoEntryInput(), ValidateContext(ctx)), !executors.isEmpty {
            initializationPhase = .resolving(sequence: taken)
            let cancellation = KeeperInitializeResolversTask()
            side.initializeResolversTask = cancellation
            return .runResolvers(KeeperInitializeResolving(
                ctx: ctx,
                sequence: taken,
                sequenceAfterTake: sequence.next,
                executors: executors,
                resolverContext: makeResolverContext(behavior, ctx),
                cancellation: cancellation
            ))
        }
        return initializeApply(behavior, &side, &outputs, ctx: ctx, sequence: taken)
    }

    /// Re-evaluation, after the header's reads: the payload encoding the record declares, or the
    /// failure that refuses the record.
    mutating func initializeAfterReplayHeader(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        encoding: RecordPayloadEncoding?,
        failure: (any Error)?
    ) -> KeeperInitializeRequest {
        if let encoding { side.replay!.replayHeaderPayloadEncoding = encoding }
        if let failure {
            behavior.logger.error("❌ The record can't be read, or this replay can't decode its payloads: the land is torn down", metadata: [
                "error": .string(String(describing: failure)),
            ])
            return initializeFail(behavior, &side, &outputs, failure)
        }
        return .runReplayBeforeTickZero
    }

    /// I2: OnInitialize's resolvers ended. A timeout, or a failure under `.failLand`, fails the
    /// initialization; otherwise OnInitialize runs, without the group's outputs on a failure.
    /// `initializationTaskCancelled`: the initialization's task was cancelled, which the
    /// shutdown exemption of `.failLand` reads. No current path cancels that task, so the case
    /// is defensive; a draining land ends here first, by the guard below (#946). A land failure
    /// cancels the resolvers' own run instead (#955), so their result can be a cancellation; the
    /// same guard ends it.
    mutating func initializeResolved(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ resolving: KeeperInitializeResolving,
        _ result: Result<LandContext, any Error>,
        initializationTaskCancelled: Bool
    ) -> KeeperInitializeRequest {
        // No intake that waits for the initialization took a number during the resolvers:
        // every join, leave, action, client event, server input and `forceShutdown` awaits
        // `ensureInitialized` first, and the loops aren't configured yet. A failure the
        // transport reported meanwhile is the one exception (`numbersTakenOnlyByLandFailures`).
        assert(
            numbersTakenOnlyByLandFailures(since: resolving.sequenceAfterTake, side),
            "an intake took a sequence number during OnInitialize's resolvers"
        )
        // The run has ended: a later failure has nothing to cancel, and the initialization's
        // record hand-off that may follow is never cut by one.
        side.initializeResolversTask = nil
        // The segment after the resolvers' await, before any of its exits (the apply, a
        // timeout, a `.failLand` throw): a drain that began during the resolvers (a land failure
        // the transport reported, #946) ends the initialization with the land's failure, and
        // owns the teardown.
        guard !side.isDraining else { return initializeEndedByDrain(behavior, &side, &outputs) }
        var ctx = resolving.ctx
        switch result {
        case let .success(resolved):
            ctx = resolved
        case let .failure(error):
            if case ResolverExecutionError.timedOut = error {
                // Timed out (#104): the initialization fails. OnInitialize doesn't run, and the
                // land is torn down; its waiters get the error from `ensureInitialized`.
                behavior.logger.error("❌ OnInitialize resolvers timed out: the land is torn down", metadata: [
                    "error": .string(String(describing: error)),
                ])
                return initializeFail(behavior, &side, &outputs, error)
            }
            if KeeperModel.initializeResolverFailureFailsLand(
                error,
                policy: behavior.ops.onInitializeResolverFailure,
                shuttingDown: initializationTaskCancelled
            ) {
                // A resolver threw, with `.failLand` (#238): the same as a timeout.
                ResolverDeadline.metrics.noteInitFailed()
                behavior.logger.error("❌ OnInitialize resolvers failed: the land is torn down", metadata: [
                    "error": .string(String(describing: error)),
                ])
                return initializeFail(behavior, &side, &outputs, error)
            }
            // `.continue`, or cancelled by the land's shutdown with the land not yet draining:
            // OnInitialize runs without the group's outputs. A draining land never gets here
            // (the guard above, #946).
            behavior.logger.error("❌ OnInitialize resolvers failed", metadata: [
                "error": .string(String(describing: error)),
            ])
        }
        return initializeApply(behavior, &side, &outputs, ctx: ctx, sequence: resolving.sequence)
    }

    /// Whether every sequence number taken since `start` was taken by a failure the transport
    /// reported from outside a turn (`submitLandFailure`), the one taker that doesn't wait for
    /// the initialization. While the land is open the check is exact: each pending
    /// `.landFailure` item at or after `start` accounts for one number. Once a failure has
    /// applied, the land is draining and any gap is accepted, so an unrelated take before that
    /// drain would go unnoticed; no caller can make one today, since every other taker waits
    /// for the initialization.
    private func numbersTakenOnlyByLandFailures(since start: Int64, _ side: KeeperTurnSide) -> Bool {
        let gap = sequence.next - start
        if gap == 0 || side.isDraining { return true }
        let taken = pendingItems.filter { $0.sequence >= start }
        return taken.count == gap && taken.allSatisfy {
            if case .landFailure = $0 { return true }
            return false
        }
    }

    /// OnInitialize's turn body; then its record, if the land records. Not on a land that is
    /// ending: a land failure the transport reported (`submitLandFailure`, the one taker that
    /// doesn't wait for the initialization) starts the drain, which doesn't wait for the
    /// initialization and may have destroyed the land by now (#946). `initializeBegin` checks
    /// before either branch and `initializeResolved` after the resolvers end, so this check is
    /// defensive from both callers.
    private mutating func initializeApply(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        ctx: LandContext,
        sequence taken: Int64
    ) -> KeeperInitializeRequest {
        guard !side.isDraining else { return initializeEndedByDrain(behavior, &side, &outputs) }
        let output: KeeperInitializeTurnOutput
        switch initializeTurnBody(behavior, &side, &outputs, ctx: ctx, sequence: taken) {
        case let .failure(error):
            // A refusal fails the initialization, as a resolver failure with `.failLand` does:
            // nothing was written, `validate` emitted nothing, and nothing is recorded.
            behavior.logger.error("❌ OnInitialize's validate refused: the land is torn down", metadata: [
                "error": .string(String(describing: error)),
            ])
            return initializeFail(behavior, &side, &outputs, error)
        case let .success(initialized):
            output = initialized
        }
        // OnInitialize has applied: the drain's handlers may run from here, also during the
        // record wait, before `didInitialize` (#946). The phase set next says so
        // (`InitializationPhase.applied`).
        // Without a record, the guard runs in a turn of its own: this turn's late re-entry
        // backstop (`withTurn`'s defer) can fail the land after the body (#944).
        guard behavior.reevaluationRecorder != nil else {
            initializationPhase = .finishing
            return .finish
        }
        initializationPhase = .recording
        let recorded = ReevaluationRecordedLifecycleEvent(
            kind: LifecycleKind.initialize.rawValue,
            sequence: taken,
            tickId: 0,
            playerID: nil,
            clientID: nil,
            sessionID: nil,
            deviceID: nil,
            isGuest: nil,
            metadata: [:],
            resolverOutputs: ctx.getAllResolverOutputs().recordedEntries,
            resolvedAtTick: lastCommittedTickId
        )
        // Only a live keeper runs OnInitialize here, and its initialization goes through the
        // turn (`routesThroughTurn` is `mode == .live`): the record is the turn's.
        assert(behavior.routesThroughTurn)
        // OnInitialize's server events belong to tick -1, which no frame's `serverEvents`
        // records; the initialize record keeps them for verification.
        return .submitRecord(ReevaluationTickRecord(
            tickId: 0,
            lifecycleEvents: [recorded],
            syncMarkers: output.marker.map { [$0] } ?? [],
            initialize: output.record
        ))
    }

    /// I3: after the record's await.
    mutating func initializeRecorded(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> KeeperInitializeRequest {
        initializationPhase = .finishing
        return initializeFinish(behavior, &side, &outputs)
    }

    /// Then the tick and sync loops, if configured. Not on a land that is ending: a refusal in
    /// initialization's turn failed it, or a drain began during the record's await, and the
    /// drain has stopped (or will not see) the loops.
    mutating func initializeFinish(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> KeeperInitializeRequest {
        guard behavior.config.autoStartLoops, !side.isDraining else {
            initializeDone(behavior, &side, &outputs, tickLoopConfigured: false, syncLoopConfigured: false)
            return .done
        }
        initializationPhase = .startingLoops
        return .startLoops
    }

    /// I4: the initialization is done. Runs after the driver configured the loops, so
    /// `didInitialize` follows the loops, and it is set before the initialization's task ends,
    /// so a waiter that resumes before the starter sees it (#934). The two flags say whether
    /// the tick and sync loops are configured (`actorTickLoopConfiguredAt`, `syncTask`: actor
    /// fields).
    mutating func initializeDone(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        tickLoopConfigured: Bool,
        syncLoopConfigured: Bool
    ) {
        let handlers = behavior.ops
        let startsNoLoop = !behavior.config.autoStartLoops || side.isDraining
        if handlers.tick != nil, handlers.tickInterval != nil {
            assert(startsNoLoop || tickLoopConfigured, "didInitialize before the tick loop was configured")
        }
        // The sync loop runs at the sync interval, or else at the tick interval (`configureLoops`).
        if handlers.syncInterval != nil || handlers.tickInterval != nil {
            assert(startsNoLoop || syncLoopConfigured, "didInitialize before the sync loop was configured")
        }
        initializationPhase = .done
    }

    /// The land began draining during OnInitialize's resolvers (#946), or before they started
    /// (#955): OnInitialize doesn't run,
    /// nothing is recorded and no loop starts. The initialization ends with the land's failure,
    /// which every waiter of `ensureInitialized` gets, as `LandInitializationError`. The drain
    /// owns the teardown, so none is staged here.
    private mutating func initializeEndedByDrain(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> KeeperInitializeRequest {
        behavior.logger.warning("OnInitialize dropped: the land started closing before or during its resolvers", metadata: [
            "failure": .string(side.failure.map { "\($0)" } ?? "none"),
        ])
        let underlying: any Error = side.failure ?? LandInputRejection.landClosed
        let failure = recordFailure(&side, LandInitializationError(underlying: underlying))
        initializationFailure = failure
        checkActionTables(behavior, side, #function)
        initializationPhase = .abandonedByDrain
        return .done
    }

    /// The initialization failed: its failure is held as every caller gets it (#700 K1b-2), the
    /// initialization is over, and the land's teardown is staged, to start once this turn's
    /// segment ends, in a Task of its own (the drain's `forceShutdown` path would otherwise wait
    /// for the initialization it is part of).
    private mutating func initializeFail(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ error: any Error
    ) -> KeeperInitializeRequest {
        // Minting the ID writes the model. A plain assignment evaluates its right side first, so
        // this split is a precaution, kept in the shape of the slot fill's (`fillActionSlot`).
        let failure = recordFailure(&side, LandInitializationError(underlying: error))
        initializationFailure = failure
        checkActionTables(behavior, side, #function)
        initializationPhase = .failed
        let keeperReference = side.keeperReference
        outputs.stage { [weak keeperReference] in
            guard let keeper = keeperReference?.keeper as? any KeeperOwnerIdentity else { return }
            keeper.beginFailedInitializationTeardown()
        }
        return .done
    }

    /// Initialization's turn, from OnInitialize's step through its output step, on the model the
    /// turn holds (#700 K1b-5a step 2). The failure is the error `validate` threw: nothing was
    /// written then. Each port call goes through `callOut`; a refusal ends the land in that call,
    /// and the turn then runs no output step, as after a failed phase.
    fileprivate mutating func initializeTurnBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        ctx: LandContext,
        sequence: Int64
    ) -> Result<KeeperInitializeTurnOutput, any Error> {
        guard let entry = behavior.ops.initialize else {
            preconditionFailure("OnInitialize's turn on a land that declares none")
        }
        do {
            // Throws only from `validate`, before `apply` writes (#593).
            try withHandlerStep(behavior, side, ctx) { m, ctx in
                try runInitialize(entry, &m.state, ctx)
            }
        } catch {
            return .failure(error)
        }
        let tickId = ctx.tickId ?? lastCommittedTickId
        // Recorded in the same synchronous segment as the state write: sync outputs before
        // this point read the state before OnInitialize, outputs after it the state after.
        let record = behavior.reevaluationRecorder == nil ? nil : makeInitializeRecord(behavior, side, sequence: sequence, tickId: tickId)
        // The marker reads the port's witness (`recordsSyncStream`).
        var refused = false
        var marker: ReevaluationRecordedSyncMarker?
        switch callOut(behavior, &side, &outputs, { _, side in side.recordsSyncStream(behavior) }) {
        case .refused:
            refused = true
        case .answered(true):
            marker = ReevaluationRecordedSyncMarker(
                kind: .initialize, streamIndex: takeSyncStreamIndex(), sequence: sequence,
                afterPass: behavior.isTickless ? passOrdinal : nil
            )
        case .answered(false):
            break
        }
        // OnInitialize is a turn on every live keeper: its events and sync request are taken
        // here, after its record read them. With a port they go out in this turn; without one
        // (not attached yet) they are delivered nowhere (#546 L2d).
        if behavior.routesThroughTurn {
            let emitted = takeEmittedEvents(side, forTick: tickId)
            let wantsSync = takeSyncRequest(side, forTick: tickId, applied: nil)
            if !refused, let transport = side.attachedTransport {
                switch callOut(behavior, &side, &outputs, { _, side in side.syncsInTurn(behavior) }) {
                case .refused:
                    refused = true
                case .answered(true):
                    runTurnOutputs(behavior, &side, &outputs, transport: transport, events: emitted, wantsSync: wantsSync)
                case .answered(false):
                    break
                }
            }
            if refused { inTurnSyncDue = false }
        }
        return .success(KeeperInitializeTurnOutput(record: record, marker: marker))
    }

    /// What OnInitialize did, read right after it: the server events emitted for `tickId` after
    /// its lifecycle `sequence` (not removed from the collector) and the state hash.
    mutating func makeInitializeRecord(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, sequence: Int64, tickId: Int64) -> ReevaluationRecordedInitialize {
        let events = side.sharedCollector.emittedEvents
            .filter { $0.tickId == tickId && $0.sequence > sequence }
            .sorted { $0.sequence < $1.sequence }
        return ReevaluationRecordedInitialize(
            sequence: sequence,
            serverEvents: events.map { item in
                ReevaluationRecordedServerEvent(
                    kind: "serverEvent",
                    sequence: item.sequence,
                    tickId: item.tickId,
                    typeIdentifier: item.event.type,
                    payload: item.event.payload,
                    target: ReevaluationEventTargetRecord.from(item.target)
                )
            },
            stateHash: behavior.config.enableLiveStateHashRecording ? liveStateHash(behavior, tickId: tickId).hash : nil
        )
    }

    /// `runInputTurn`'s body, on the model the turn holds. The handlers run inside the hold, as
    /// they have since #877 (`withHandlerStep`); the transport's phase goes through `callOut`.
    mutating func inputTurnBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ batch: [KeeperPendingItem],
        removingFromQueue: Bool,
        preparedRecordBytes: [Int64: Result<Data, any Error>],
        flowInputTurn: (inout KeeperModel, inout KeeperFlowFrame, KeeperPendingFlowInputTurnItem) -> KeeperFlowInputDisposition,
        sendFlowReply: (InputID, Result<KeeperReply, any Error>) -> Void
    ) -> KeeperInputTurnOutcome {
        side.probe?("turn-begin")
        side.probe?("input-batch-\(batch.count)")
        let failedBefore = side.failure != nil
        let executingTickId = executingTickIdForPendingItems()
        let sequenceBefore = sequence.next
        beginPass(behavior)
        // A failing input fails alone (its caller gets its error); the rest of the batch goes
        // on (`applyInputs`). Its events were dropped there.
        let application = applyInputs(behavior, &side, &outputs,
            batch, executingTickId: executingTickId, removingFromQueue: removingFromQueue,
            preparedRecordBytes: preparedRecordBytes,
            reportJoins: { m, side, outputs, results in m.reportJoinsInTurn(behavior, &side, &outputs, results) },
            flowInputTurn: flowInputTurn
        )
        let applied = application.applied
        // Last: after the output step and the stored refusal, where `endedInTurn` is decided.
        defer { answerFlowHandoffs(behavior, side, application.flowHandoffs, refusals: application.flowRefusals, sendFlowReply) }
        // Numbered in the segment that applied it, before this turn's sync phase reads (#563).
        let passOrdinal = takePassOrdinal(behavior, applied: applied)
        // After the ordinal is taken, so a failure noted outside the turn names this pass (#704).
        if side.failure == nil { _ = finishApply(behavior, &side, &outputs, appliedInputs: !applied.appliedOrder.isEmpty) }
        // Only the consumed prefix is this turn's: the suffix was dropped (`landClosed`) by a
        // failure's settle, and its callers must not be resumed again with a success (#535).
        let consumedItems = Array(batch.prefix(application.consumed))
        var emitted: [KeeperEmittedEvent] = []
        if side.failure != nil {
            // The land failed in this turn: no events and no sync (§3.2 step 4).
            _ = takeEmittedEvents(side, forTick: executingTickId)
            _ = takeSyncRequest(side, forTick: executingTickId, applied: applied)
        } else if !batch.isEmpty, behavior.routesThroughTurn {
            // A live turn takes them whatever the delivery, so the turn record holds them and the
            // collector is drained; delivered only through a port (#546 L2d). A replayed pass
            // leaves them for the replay's flush to the sink.
            emitted = takeEmittedEvents(side, forTick: executingTickId)
            let wantsSync = takeSyncRequest(side, forTick: executingTickId, applied: applied)
            var ranOutputs = false
            if let transport = side.attachedTransport {
                switch callOut(behavior, &side, &outputs, { _, side in side.syncsInTurn(behavior) }) {
                case .refused:
                    // The land ended in the call: no output step, and the consumed callers get
                    // `landClosed` below.
                    inTurnSyncDue = false
                case .answered(true):
                    runTurnOutputs(behavior, &side, &outputs, transport: transport, events: emitted, wantsSync: wantsSync)
                    ranOutputs = true
                case .answered(false):
                    break
                }
            }
            // With no output step (no port yet), a refusal stored earlier in this step (a handler
            // calling the facade) still ends the land here, before the consumed outcomes are
            // chosen: left to the frame's backstop, it would end the land after the callers got
            // their handlers' results (Review on #1089, #1090).
            if !ranOutputs, applyStoredRefusal(behavior, &side, &outputs) {
                inTurnSyncDue = false
            }
        }
        side.probe?("turn-end")
        // A turn that ended the land answers every consumed caller with `landClosed`, a caller
        // whose handler threw included: none of the turn's outputs went out, so a success would
        // promise effects the land never sends (#704, #716). The failure item has no caller.
        let endedInTurn = !failedBefore && side.failure != nil
        for item in consumedItems {
            setInputTurnResult(&side, item.sequence, endedInTurn
                ? .failure(LandInputRejection.landClosed)
                : application.outcomes[item.sequence])
        }
        checkActionTables(behavior, side, #function)
        var record = makeTurnRecord(behavior, tickId: executingTickId, applied: applied, emitted: emitted)
        // A tickless land's turn is one pass (#325, #321).
        if !applied.appliedOrder.isEmpty {
            record.passes = [ReevaluationRecordedPass(sequenceBefore: sequenceBefore, inputs: applied.appliedOrder, ordinal: passOrdinal, rejected: applied.rejected.isEmpty ? nil : applied.rejected)]
        }
        return KeeperInputTurnOutcome(record: record, appliedItems: consumedItems, syncBroadcastOnly: applied.shouldSyncBroadcastOnly)
    }

    /// `applyShutdownTurnBetweenTicks`' turn body (#700 K1b-5a step 2). Its record, when this
    /// keeper records.
    mutating func shutdownTurnBetweenTicksBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs
    ) -> ReevaluationTickRecord? {
        let tickId = nextTickId
        nextTickId += 1
        let item = KeeperPendingItem.shutdown(KeeperPendingShutdownItem(
            sequence: sequence.take(),
            resolvedAtTick: lastCommittedTickId
        ))
        // A shutdown alone: no join to report, no flow item.
        let applied = applyInputs(behavior, &side, &outputs, [item], executingTickId: tickId, reportJoins: { m, side, outputs, results in
            m.reportJoinsInTurn(behavior, &side, &outputs, results)
        }, flowInputTurn: Self.noFlowInputTurn).applied
        lastCommittedTickId = tickId
        guard behavior.reevaluationRecorder != nil else { return nil }
        var record = makeTurnRecord(behavior, tickId: tickId, applied: applied, emitted: [])
        if behavior.config.enableLiveStateHashRecording {
            record.stateHash = liveStateHash(behavior, tickId: tickId).hash
        }
        return record
    }

    /// `settleTurn`'s body, on the model the turn holds. Its two port calls (the in-turn check
    /// and the settle phase) go through `callOut`: a re-entry in either ends the land in that
    /// call, and its answer is never read.
    mutating func settleBody(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        port: any LandKeeperTransport,
        fence: KeeperSettleFence,
        owner: (any AnyObject & Sendable)? = nil
    ) -> KeeperSettleTurnOutcome {
        requestedSyncTurnsForTesting[.settle, default: 0] += 1
        // The drain's closing rule (Review r2 on #987): a failed initialization whose teardown
        // hasn't set the drain flag yet is closed too.
        guard behavior.config.mode == .live, debugDrainClosed(failure: side.failure, draining: side.isDraining) == nil else { return .closed(side.failure) }
        // A failure a transport noted outside a turn ends the land first (#704): no phase runs,
        // and a tickless land's turn still ends its record, as after a failed phase.
        let markBeforeNote = recorderSubmissionCount
        if applyPendingTransportFailure(behavior, &side, &outputs), let failure = side.failure {
            enqueueTicklessTurnEnd(behavior, side, since: markBeforeNote)
            return .failed(failure)
        }
        guard ContinuousClock.now < fence.deadline else { return .timedOut }
        guard debugFrozen, debugActiveGeneration == fence.generation else { return .released }
        // The requested turns' rule (`acceptsSyncTurn`): the attached transport or, on a keeper
        // never attached, its sync requester (#546 L2d). Checked without binding; a settle binds
        // the requester only once every check has passed, so a refused one changes nothing.
        let markBeforePort = recorderSubmissionCount
        // `owner`: a core's query names the owner, whose side has no keeper reference.
        let runsInTurn: Bool
        switch callOut(behavior, &side, &outputs, { _, side in
            let witnessOwner: AnyObject? = owner ?? side.keeperReference.keeper
            return witnessOwner.map { port.runsSyncPhaseInTurn(of: $0) } ?? false
        }) {
        case .refused(let refused):
            enqueueTicklessTurnEnd(behavior, side, since: markBeforePort)
            return .failed(side.failure ?? refused)
        case .answered(let answer):
            runsInTurn = answer
        }
        guard runsInTurn, let settlePort = port as? any LandKeeperSettlePort, isSyncPort(side, port) else {
            return .refused(.notCurrent)
        }
        _ = bindSyncRequester(behavior, side, port)
        side.probe?("turn-begin")
        inTurnSyncTurnKind = .syncOnly
        defer { inTurnSyncTurnKind = .tick }
        let mark = recorderSubmissionCount
        let copy = state
        let tickId = lastCommittedTickId
        // The recording reads the port's witness (`recordsSyncStream`): through `callOut`, as the
        // sync-only body's, so a re-entry there ends the land before the phase runs.
        let recording: InTurnSyncRecording?
        switch callOut(behavior, &side, &outputs, { m, side in m.inTurnSyncRecording(behavior, side) }) {
        case .refused(let refused):
            enqueueTicklessTurnEnd(behavior, side, since: mark)
            side.probe?("turn-end")
            return .failed(side.failure ?? refused)
        case .answered(let answer):
            recording = answer
        }
        let outcome: KeeperSettleTurnOutcome
        switch callOut(behavior, &side, &outputs, { _, _ in
            settlePort.runSettlePhaseInTurn(state: copy, settle: InTurnSettle(generation: fence.generation), recording: recording)
        }) {
        case .refused(let refused):
            outcome = .failed(side.failure ?? refused)
        case .answered(let output):
            // The transport's draft factories run here, outside any call out: a factory that
            // re-entered ends the land before the settle's result is applied. The batch is
            // recorded whole first, as the sync-only turn's is.
            let beforeRecording = behavior.reentrySentinel.reentryViolations
            recordSyncStream(behavior, side, output.syncStream)
            if behavior.reentrySentinel.reentryViolations != beforeRecording {
                let refused = applyReentryFailure(behavior, &side, &outputs)
                outcome = .failed(side.failure ?? refused)
            } else {
                switch output.settle ?? .refused(.notCurrent) {
                case let .committed(membershipEpoch, clearDirtyFlags):
                    if clearDirtyFlags { state.clearDirty() }
                    outcome = .settled(state: copy, tickId: tickId, membershipEpoch: membershipEpoch, planned: true)
                case let .empty(membershipEpoch):
                    outcome = .settled(state: copy, tickId: tickId, membershipEpoch: membershipEpoch, planned: false)
                case let .refused(refusal):
                    outcome = .refused(refusal)
                case let .failed(reported):
                    failLand(behavior, &side, &outputs, reported)
                    outcome = .failed(side.failure ?? reported)
                }
            }
        }
        // A tickless land's sync-only turn is its own turn record (#327); a tick land's settle
        // output stays with the last committed tick's.
        enqueueTicklessTurnEnd(behavior, side, since: mark)
        side.probe?("turn-end")
        return outcome
    }

    /// J2: CanJoin, the stale-join refusal (#234), the drain refusal, the player limit counting
    /// rejoin reservations, and the reservation (#852). `canJoinContext` is nil when the land
    /// has no CanJoin.
    mutating func joinDecide(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ call: KeeperJoinCall,
        canJoinContext: LandContext?
    ) throws -> KeeperJoinRequest {
        var decision: JoinDecision = .allow
        if let canJoinEntry = behavior.ops.canJoin, let ctx = canJoinContext {
            // Execute handler synchronously (resolvers already executed above). CanJoin isn't
            // repeated from the record (a viewer joining a reevaluation keeper runs it live), so
            // its draws come from a copy of the land's generator, never written back.
            let (scoped, scope) = side.openStepScope(ctx, random: detachedRandom(behavior), droppingInto: side.sharedReadOnlyHandlerOutputsDropped)
            defer { scope.close() }
            decision = try canJoinEntry.decide(state, call.session, scoped)
        }

        // If denied, return early
        guard decision == .allow else {
            return .done(.notInserted(decision))
        }
        // The join joins as the player it requested (#1309).
        let playerID = PlayerID(call.session.playerID)

        // A stale join attempt is refused by its player, in this segment,
        // before the player limit, the kick of its old session and the insert (#234). A
        // refused call out ended the land: the drain check below refuses the join.
        if call.admitThroughTransport {
            // Before a tick land's first tick, `failLand` ends frame 0's inputs itself (#901).
            let mark = recorderSubmissionCount
            switch callOut(behavior, &side, &outputs, { _, side in
                side.refusesStaleJoinInTurn(behavior, playerID: playerID, sessionID: call.sessionID)
            }) {
            case .answered(true):
                return .done(.notInserted(decision, refusedStale: true))
            case .answered(false):
                break
            case .refused:
                // A tickless land's turn record ends here, as after the settle's and the
                // sync-only turn's refusals.
                enqueueTicklessTurnEnd(behavior, side, since: mark)
            }
        }

        // A destroyed land refuses a late join as shutting down (retryable elsewhere), not as full.
        guard !side.isDraining else { throw JoinError.landShuttingDown }

        // Eligibility again, where it is used: in the segment that publishes the token and
        // picks the kick target. CanJoin's resolvers are an await: the player's entry or
        // another attempt may have appeared since intake.
        if refusesUnverifiedJoin(behavior, call, of: playerID) {
            throw JoinError.alreadyJoined
        }

        // Check maxPlayers limit after CanJoin handler
        // Skip check if player is already in the room (reconnection scenario)
        // A player whose old session is being kicked has no entry for a while, but still has a reservation.
        let isReconnection = players[playerID] != nil || !(rejoinReservations[playerID]?.isEmpty ?? true)

        if let maxPlayers = behavior.ops.config.maxPlayers, !isReconnection {
            // Reserved places count too: their owners are about to come back with a new connection.
            let reservedPlaces = rejoinReservations.reduce(0) { $0 + ($1.value.isEmpty || players[$1.key] != nil ? 0 : 1) }
            let currentPlayerCount = players.count + reservedPlaces
            guard currentPlayerCount < maxPlayers else {
                behavior.logger.info("Join rejected: room is full", metadata: [
                    "currentPlayers": .stringConvertible(currentPlayerCount),
                    "maxPlayers": .stringConvertible(maxPlayers),
                ])
                throw JoinError.roomIsFull
            }
        }

        // Reserve the returning player's place until its entry is back or this join fails. Each
        // attempt ends only its own reservation, at the insert and on every other exit.
        // A join that will wait for the player's leave in flight (#943) holds a place too, so a
        // newcomer can't take it while it waits; the cap above still applied to it.
        let reservation = (isReconnection || leavesInFlight[playerID] != nil) ? rejoinReservationEpochs.next() : nil
        if let reservation { rejoinReservations[playerID, default: []].insert(reservation) }
        // The attempt's fencing token: every attempt that reaches this point is a later arrival
        // than every one before it (#940).
        let arrival = joinArrivals.next()
        latestJoinArrivals[playerID] = arrival
        // The join has its place in the keeper's order (#1097, I1).
        call.intake?.fire()
        return .holdThenKickCheck(KeeperJoinDecided(call: call, playerID: playerID, reservation: reservation, arrival: arrival))
    }

    /// Who may take a player another session holds (#1097 step 6, §4.7.3). A session that isn't
    /// verified, on a land that didn't opt in, is refused when `playerID`:
    /// - has an entry (a join by name doesn't push a player out), or
    /// - has an active join attempt (`refusesSecondUnverifiedAttempt`).
    ///
    /// One function for both sites, so they can't drift: intake and the decision call it with
    /// the player the session names, on either side of CanJoin's resolvers. A verified join isn't
    /// refused: it takes over, and supersedes an active attempt by newest-wins.
    func refusesUnverifiedJoin(_ behavior: KeeperBehavior, _ call: KeeperJoinCall, of playerID: PlayerID) -> Bool {
        guard !call.session.isVerified, !behavior.ops.config.unverifiedTakeover else { return false }
        return players[playerID] != nil || refusesSecondUnverifiedAttempt(for: playerID)
    }

    /// The first unverified attempt keeps its claim (decided on #1097): `playerID` has an
    /// active join attempt, one that published its arrival token and hasn't ended. Every exit
    /// of an attempt ends its token (`endJoinArrival`), so the claim ends with the attempt.
    /// The one switch for this rule: returning false gives back newest-wins among unverified
    /// joins.
    func refusesSecondUnverifiedAttempt(for playerID: PlayerID) -> Bool {
        latestJoinArrivals[playerID] != nil
    }

    /// CanJoin's context, under the player the join requested (#1309: CanJoin and its resolvers
    /// see the player that joins): `PlayerSession.playerID`, verified or not as the session's
    /// `isVerified` says. It reads no keeper session entry of that player (`players[id]`, the
    /// keeper's membership record, not the land's game state): a returning player's entry is
    /// its old session's, whose services and device must not stand in for the joining call's.
    /// A core's J2 builds it again with the resolvers' outputs (#700 K2-1), since only the
    /// outputs come back from the effect; the one difference, the tick its emits are keyed
    /// on, is the read-only scope's to drop.
    func canJoinContext(
        _ behavior: KeeperBehavior,
        _ side: KeeperTurnSide,
        _ call: KeeperJoinCall,
        resolverOutputs: [String: HeldResolverOutput] = [:]
    ) -> LandContext {
        makeContext(behavior, side,
            playerID: PlayerID(call.session.playerID),
            clientID: call.clientID,
            sessionID: call.sessionID,
            servicesOverride: call.services,
            resolverOutputs: resolverOutputs,
            readsEntry: false
        )
    }

    /// J1: the CanJoin request. Without resolvers it goes on to J2 in this segment.
    mutating func joinBegin(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        _ call: KeeperJoinCall
    ) throws -> KeeperJoinRequest {
        // Eligibility, at intake (#1097 step 6, §4.7.3), on the player the session names: before
        // any resolver, before the arrival token and before anything is displaced. An early
        // refusal that saves CanJoin and its resolvers; the decision's check is the one that
        // guards the act.
        if refusesUnverifiedJoin(behavior, call, of: PlayerID(call.session.playerID)) {
            throw JoinError.alreadyJoined
        }
        // Call CanJoin handler if defined
        guard behavior.ops.canJoin != nil else {
            return try joinDecide(behavior, &side, &outputs, call, canJoinContext: nil)
        }
        let ctx = canJoinContext(behavior, side, call)

        // Execute resolvers in parallel if any are declared
        guard !behavior.ops.canJoinResolverExecutors.isEmpty else {
            return try joinDecide(behavior, &side, &outputs, call, canJoinContext: ctx)
        }
        let resolverContext = ResolverContext(
            landContext: ctx,
            actionPayload: nil,
            eventPayload: nil,
            currentState: state
        )
        return .runCanJoinResolvers(resolverContext, ctx)
    }

    /// A tickless land applies server inputs in an input turn, as it does client events: the
    /// work count begins inline, and the task that waits for the turn applying `sequence` is a
    /// staged start (D14), through the side's keeper reference.
    mutating func kickServerInputTurn(
        _ behavior: KeeperBehavior,
        _ side: inout KeeperTurnSide,
        _ outputs: inout TurnOutputs,
        upTo sequence: Int64
    ) {
        guard behavior.isTickless else { return }
        debugBeginWork()
        // The `.serverInput` step registers the kick's wait (K2-2 plan §3.2). Server inputs are
        // live-only, and a live land runs on its core (K2-3).
        precondition(side.coreInputReplies.onCore, "LandKeeper: a server input is kicked on a core")
        assert(side.coreInputReplies.serverInputKick == nil, "one kick per server input step")
        side.coreInputReplies.serverInputKick = sequence
    }
}

// The keeper's output collector (#700 K1b-5 move): a reference the side holds a copy of, so a
// turn body reaches it without the actor.
struct KeeperEmittedEvent: Sendable {
    let sequence: Int64
    let tickId: Int64
    let event: AnyServerEvent
    let target: EventTarget
}

@PlainData
struct KeeperSyncRequests: Sendable {
    var syncNow: Bool = false
    var syncBroadcastOnly: Bool = false
}

final class KeeperOutputCollector: @unchecked Sendable {
    /// The emitted events, numbered from the model's counter (lent to the step, `KeeperSequenceLease`).
    var emittedEvents: [KeeperEmittedEvent] = []
}

/// A follow-up a turn armed (the writer-drain retry, the join-sync turn, a requested turn
/// after this one): the port of the turn that armed it, and the binding it was armed under. It
/// runs only while that binding holds. Top level, so the turn side holds the pending one.
struct SyncTurnFollowUp {
    let port: any LandKeeperTransport
    let binding: SyncTurnTicket
}

/// The argument of `LandKeeper.init(withoutEagerInitialization:optOut:...)`, the keeper test
/// harness's entry (#1136). It carries nothing: its type is spelled at every use of the entry,
/// a typed `.init` reference included, and `KeeperCensusTests` counts those spellings.
package struct KeeperEagerInitializationOptOut: Sendable {
    package init() {}
}

/// Test switches read when a keeper is built (not in a step). Test-only: `package`, so no
/// module outside this package can set it, and `KeeperCensusTests.defersInitializationIsTestOnly`
/// checks that no source in the package sets it either (its only writers are tests).
package enum LandKeeperTesting {
    /// A keeper built under this skips its eager initialization: the first entry that awaits it
    /// starts it, and a core twin copied before then runs it on the core (K2-2 commit 1a).
    @TaskLocal package static var defersInitialization = false
}


/// The record-bytes helpers and the batch limit (#1097 step 4): on the non-generic model, so the
/// turn bodies call them without the facade's `State`.
extension KeeperModel {
    /// Maximum inputs applied in one tickless input turn, so continuous input cannot starve the
    /// sync loop (other jobs run between turns).
    static var inputTurnBatchLimit: Int { 64 }

    /// The record's bytes for an item that holds none, which only an item queued before the land
    /// recorded can be: the value's canonical JSON, the bytes of a typed value with no source
    /// (K1-Q8 (a)).
    /// The fallback bytes `prepareFallbackRecordBytes` encoded for `sequence`, or else (a caller
    /// outside an input turn's hold) the encode run now.
    static func recordBytes(
        _ sequence: Int64,
        prepared: [Int64: Result<Data, any Error>],
        encode: () throws -> Data
    ) throws -> Data {
        if let prepared = prepared[sequence] { return try prepared.get() }
        return try encode()
    }

    /// The record's bytes for the inputs of `batch` that hold none, encoded before the body holds
    /// the model: the encode runs the payload's own `encode(to:)` (#700 K1b-5a, MF1). Static, so a
    /// core step (#700 K2-1) encodes them the same way, before its body.
    static func prepareFallbackRecordBytes(_ behavior: KeeperBehavior, _ batch: [KeeperPendingItem]) -> [Int64: Result<Data, any Error>] {
        guard behavior.recordsInputs else { return [:] }
        var prepared: [Int64: Result<Data, any Error>] = [:]
        for item in batch {
            switch item {
            case let .action(actionItem) where actionItem.recorded == nil:
                guard let decoded = try? actionItem.decoded.get() else { continue }
                prepared[actionItem.sequence] = Result { try Self.fallbackRecordBytes(decoded) }
            case let .clientEvent(eventItem) where eventItem.recorded == nil:
                prepared[eventItem.sequence] = Result { try Self.fallbackRecordBytes(eventItem.payload) }
            default:
                continue
            }
        }
        return prepared
    }

    static func fallbackRecordBytes(_ action: any ActionPayload) throws -> Data {
        try RecordPayloadEncoding.canonicalJSON(AnyCodable(action))
    }

    /// A client event whose descriptor has no decode (the public descriptor init's), decoded with
    /// the descriptor's type: the decode its handler ran when applied, before #700 K1b-1. A
    /// failure is held, not thrown: apply drops the event, and counts one nested too deep (#362).
    static func decodeWithDescriptorType(
        _ descriptor: AnyEventDescriptor,
        _ source: any PayloadDecodingSource
    ) -> KeeperPendingClientEventPayload {
        guard let decode = AnyEventDescriptor.clientEventDecoder(for: descriptor.type) else {
            // Not a `ClientEventPayload`: no handler can match it, so apply skips it at the
            // handler lookup and never reads this.
            return .failed(.undecodable("\(descriptor.type) isn't a ClientEventPayload"))
        }
        do {
            try source.validateRecordable()
            return .decoded(try decode(source))
        } catch {
            return .failed(RecordedPayloadDecodeFailure(error))
        }
    }

    static func fallbackRecordBytes(_ payload: KeeperPendingClientEventPayload) throws -> Data {
        switch payload {
        case .decoded(let event): return try RecordPayloadEncoding.canonicalJSON(AnyCodable(event))
        case .failed: return Data()
        }
    }

    /// The empty-land destroy timer. Its cancellation check runs before the hop to the keeper,
    /// so a rejoin (which cancels the ticket) and a new leave (which arms another) can both land
    /// between the check and the hop. The keeper then checks the ticket itself, in the segment
    /// that starts the drain (`destroyTimerFired`).
    static func destroyTimer(
        after delay: Duration,
        keeper: (any KeeperOwnerIdentity)?,
        ticket: DestroyTicket,
        holds: HoldPoints<LandKeeperHoldPoint>
    ) -> Task<Void, Never> {
        Task { [weak keeper] in
            do {
                try await safeTaskSleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await holds.at(.destroyTimerFired)
            await keeper?.destroyTimerFired(ticket)
        }
    }

    /// The core path's timer (4d-5): the same sleep and cancellation check, the side's hold
    /// point, then `target`, which sends the core `.destroyTimerFired`.
    static func destroyTimer(
        after delay: Duration,
        ticket: DestroyTicket,
        holds: HoldPoints<LandKeeperHoldPoint>,
        target: @escaping @Sendable (DestroyTicket) async -> Void
    ) -> Task<Void, Never> {
        Task {
            do {
                try await safeTaskSleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await holds.at(.destroyTimerFired)
            await target(ticket)
        }
    }

    /// A gate as an object when it is a class instance (`KeeperReentrySentinel.gateObject`).
    static func gateObject(_ gate: any LandKeeperTransport) -> AnyObject? {
        KeeperReentrySentinel.gateObject(gate)
    }

    /// The submission trace's name for `record` (tests).
    static func submissionLabel(of record: ReevaluationTickRecord) -> String {
        if record.landFailure != nil { return "terminal" }
        if !record.syncOutputs.isEmpty { return "sync-output" }
        if !record.syncMarkers.isEmpty { return "sync-marker" }
        return "turn-record"
    }

    /// The recorded lifecycle event kind of the shutdown turn (`KeeperPendingItem.shutdown`).
    static var shutdownLifecycleKind: String { "shutdown" }

    /// Whether a throwing OnInitialize resolver group fails the initialization (#238): with
    /// `.failLand`, unless it is a cancellation while the land is shutting down. A cancellation
    /// a resolver raises for its own reasons (a cancelled HTTP request) follows the policy.
    ///
    /// The exemption is defensive: today no shutdown reaches a running initialization.
    /// `forceShutdown` waits for it, the empty-room timer is scheduled only after a leave or a
    /// join that didn't complete (both wait for it), and nothing cancels the initialization's task.
    /// A land failure cancels only the resolvers' own run (#955), and that run ends at
    /// `initializeResolved`'s drain guard, before the policy is read.
    static func initializeResolverFailureFailsLand(
        _ error: any Error,
        policy: InitializeResolverFailure,
        shuttingDown: Bool
    ) -> Bool {
        guard policy == .failLand else { return false }
        return !(shuttingDown && ResolverExecutionError.isCancellation(error))
    }

    #if DEBUG
    static var filledActionSlotsCapacityForAssert: Int { 1024 }
    #endif
}
