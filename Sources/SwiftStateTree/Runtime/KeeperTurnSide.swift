// Sources/SwiftStateTree/Runtime/KeeperTurnSide.swift
//
// The turn side and the turn's staged outputs (#700 K1b-5a). A turn body changes keeper state
// inline and stages its effects: a recorder submission, a continuation to resume, a task to
// start. The keeper flushes them in the order they were staged, before the body's first
// suspension, and before every call out of the keeper during the body (`LandKeeper.callOut`),
// so code outside the keeper sees the effects in today's order.

import Foundation

/// One effect a turn staged.
package enum TurnEffect {
    /// A recorder submission: `apply` runs after every earlier submission. `label` names the
    /// entry for the submission trace in tests.
    case submission(label: String, apply: @Sendable () async -> Void)
    /// Anything else that must wait for the flush: a continuation's resume, a task's start.
    case action(() -> Void)
}

/// The effects a turn staged, in staging order. Owned by the keeper's `withTurn` for one body
/// call, passed to the body `inout`, and flushed exactly once.
package struct TurnOutputs {
    private var effects: [TurnEffect] = []
    /// The last submission any flush of this turn made, across every flush (one before each
    /// call out, and the final one): what `withTurnSubmitting` returns.
    package fileprivate(set) var lastSubmission: RecorderSubmission?

    package init() {}

    /// Nothing staged.
    package var isEmpty: Bool { effects.isEmpty }

    /// Stages a recorder submission. Its bookkeeping (the submission count, a stream index)
    /// is the caller's, done inline before this call.
    package mutating func stageSubmission(_ label: String, _ apply: @escaping @Sendable () async -> Void) {
        effects.append(.submission(label: label, apply: apply))
    }

    /// Stages an effect that must not run before the flush. The action must not enter the keeper
    /// synchronously, nor touch its model: a `callOut`'s flush runs it inside the hold. At a body's end it runs after the depth has dropped, where the guarded
    /// entries wouldn't refuse it; when a `callOut` flushes first it runs at depth 1, where they
    /// refuse it and the call out is refused before the call.
    package mutating func stage(_ action: @escaping () -> Void) {
        effects.append(.action(action))
    }

    /// Appends `other`'s staged effects after this one's, in their staging order: a flow
    /// entry's own staging, appended to the step's outputs when the entry committed (#954 plan
    /// §7.5, the maintainer's #159 (a)).
    package mutating func append(_ other: consuming TurnOutputs) {
        effects.append(contentsOf: other.takeAll())
    }

    /// Removes and returns every staged effect, in staging order.
    fileprivate mutating func takeAll() -> [TurnEffect] {
        defer { effects.removeAll(keepingCapacity: false) }
        return effects
    }
}

/// What a turn body reaches outside its state: the keeper's tables it changes inline and the
/// references its flush needs. A stored property of the keeper, borrowed `inout` by one body
/// call at a time (`LandKeeper.withTurn`), so a callback that re-enters the keeper during the
/// body can't reach it.
///
/// K1b-5a's first step holds only the recorder submission tracker. The continuation tables,
/// the services, the job handles and `drainTask` move in with the bodies that change them.
package struct KeeperTurnSide {
    private let submissions: ReevaluationSubmissionTracker
    /// The action flow's tables (#700 K1b-5 rev 2.3 D11): job handles, slot waiters, test
    /// waiters and watchers.
    var actions = KeeperActionTables()
    /// Errors held for callers that haven't read them, by the ID the model holds (`InputResult`'s
    /// `.failed`): a value the model's results name, beside it until K2 (#700).
    var failures: [FailureID: any Error] = [:]
    /// The callers of `debugDrain` and `waitForInFlightWorkForTesting`, by waiter ID. A drain
    /// caller is resumed with its outcome, decided in the segment that resolves it (the work's
    /// end, its deadline, the resume, the stop's end of the freeze), as the core decides it in
    /// the resolving step (Review r1 on #987); a test waiter (no generation) gets nil and
    /// re-checks.
    var debugDrainWaiters: [UInt64: DebugDrainWaiter] = [:]
    /// Tickless lands: callers waiting for their input's turn, by input sequence. Actions get
    /// their own response; other inputs get an empty one (or the handler's error).
    var inputTurnWaiters: [Int64: CheckedContinuation<InputOutcome, any Error>] = [:]
    /// A core's steps waiting for an input turn (#700 K2-1): `inputTurnWaiters` for a flow that
    /// can't await. Empty on the keeper's own side (`actionTableViolations`).
    var coreInputReplies = KeeperCoreInputReplies()
    /// The takeovers' leaves the join flow's intake started in this step (#954 5b-2b): the
    /// `.join` step drives each after the engine's entry returns.
    var joinTakeovers: [KeeperJoinTakeover] = []
    /// The OnLeave resolvers' inputs a leave flow's begin hands its resolve link (F4a), by the
    /// begin's attempt: set and emptied by the host around the begin, in one step.
    var leaveFlowResolverInputs: [UInt64: KeeperLeaveResolverInputs] = [:]
    /// `takeoverLeave`'s append answers (F4a), which no caller takes: the host continues them
    /// after the frame's step, in the same core turn.
    var leaveFlowCallerlessAnswers: [KeeperLeaveFlowAnswer] = []
    /// Tickless inputs waiting for `debugResume()`.
    var debugHeldInputs: [CheckedContinuation<Void, Never>] = []
    /// The replay fields (D17): set on a re-evaluation keeper, nil on a live one, so a body's
    /// write keeps its mode guard and unwraps inside it.
    var replay: ReplayFields?
    /// Tests: callers of `waitUntilDrainStartedForTesting`, resumed when the drain's handle is
    /// installed.
    var drainStartedWaitersForTesting: [Int: CheckedContinuation<Void, Never>] = [:]
    /// Tests: callers of `waitForFailureForTesting`, resumed when the land fails.
    var failureWaitersForTesting: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    /// An inside request: a turn asks for a sync-only turn right after it (a turn can't run
    /// inside a turn). One pending; a later inside request of the same binding joins it, one of a
    /// newer binding replaces it (the scheduled task reads the slot when it runs), and an outside
    /// request through the same port consumes it.
    var pendingSyncTurnAfterTurn: SyncTurnFollowUp?
    /// Server inputs in flight a land accepts (#387), from the environment at init; tests set it.
    /// Host configuration, not keeper state: off the model, as it was off the actor's.
    var serverInputMaxInFlight: Int = ServerInputLimits.maxInFlightPerLand()
    /// `forceShutdown` callers waiting for the shutdown turn (or for a drain that dropped its
    /// input), resumed when it completes.
    var shutdownTurnWaiters: [CheckedContinuation<Void, Never>] = []
    /// The empty-land destroy timer's ticket (D15.1, D16), beside the job handles.
    var destroyTicket: DestroyTicket?
    /// The empty-room timer fired while a join's reservation stood for a player on its way
    /// back in (#1097 step 6) or a leave was in flight (#1167), and the firing did nothing.
    /// That firing is spent, so the end of the last of them starts the timer over when the room
    /// is still empty. Cleared by a
    /// cancel and by a new arm: then a live timer, or a player, already answers for the room.
    var destroyFiringIgnored = false
    /// The core path's side (#1446): the empty-room timer is the core's `.destroyTimer` key, and
    /// a body records what it wants in `destroyTimerIntent` instead of a ticket. False: the
    /// reevaluation keeper's actor path, with its ticket and Task.
    var destroyTimerOnCore = false
    /// The core path's arm or cancel a body asked for in this entry (#1446, plan D2); the last
    /// one wins. The core's `applyDestroyTimerIntent` takes it at the entry's end.
    var destroyTimerIntent: DestroyTimerIntent?
    /// The core path's mirror of `.destroyTimer`'s liveness, kept by the core's arm and every
    /// end of the key, for the cancel's probe and the differential's "armed" witness.
    var destroyTimerArmedOnCore = false
    /// Tests (#700 K2-1's differential): the last ticket `replaceDestroyTicket` issued, kept
    /// after a cancel clears the slot, so a test can see whether its staged start installed a
    /// task and whether that task was cancelled. Kept only when `keepsLastDestroyTicketForTesting`
    /// is set, so a production keeper doesn't extend a cancelled ticket's (and its task's) life.
    var lastDestroyTicketForTesting: DestroyTicket?
    var keepsLastDestroyTicketForTesting = false
    /// Each player's services (#700 K1b-4; moved here by the move, D10): `LandServices` holds
    /// references. Written in the same synchronous segment as every insert and removal of the
    /// model's `players`, keyed by the entry's generation, so a late writer never removes a newer
    /// entry's services. K2 replaces it with the turn core's table.
    var playerServices: [PlayerID: (generation: Epoch, services: LandServices)] = [:]
    /// Tests only: called at the probe labels ("turn-begin", "turn-end", ...) on the keeper's
    /// executor.
    var probe: (@Sendable (String) -> Void)?
    /// Tests: called with the input's route name once a core step for it has ended (`handle`'s
    /// end), so a case waits for the step itself, not for the effect's result that comes before
    /// it (Review r2 on #969). Nil outside the differential harness.
    var onInputSteppedForTesting: (@Sendable (String) -> Void)?
    /// Tests only (#700 K2-1's ordered trace): called for each effect a flush runs, in order,
    /// before it runs: "submission <label>" or "staged action".
    var flushTraceForTesting: (@Sendable (String) -> Void)?
    /// Tests: the tracker of this side's record submissions, which a test core waits on.
    var submissionsForTesting: ReevaluationSubmissionTracker { submissions }
    /// Tests only: a copy of the keeper's hold points, which `installHolds` sets with the keeper's,
    /// for the tasks a body's staged starts begin.
    var holdPoints = HoldPoints<LandKeeperHoldPoint>()

    /// The shared references a body reaches (#700 K1b-5 move, §3.1): the very objects the keeper
    /// holds, so a body uses them without the actor.
    /// Named apart from the keeper's own members (the census reads a label stored twice as one
    /// field with two homes); each is a copy of the same reference.
    let sharedCollector: KeeperOutputCollector
    /// The keeper's sequence lease: a handler step lends the model's counter through it to the
    /// step's contexts (#700 K1b-5 D15.3).
    let sharedSequenceLease: KeeperSequenceLease
    let sharedDrainFlag: KeeperDrainFlag
    let sharedNotedFailure: KeeperNotedFailure
    /// The step's take of the core's `landFailure` mail (#1335 F5-0, plan §3.1), lent for a body's
    /// span by `withFailureTake`: it takes the mailbox and notes each failure into
    /// `sharedNotedFailure`. Nil outside such a span and on the actor path, whose writers note the
    /// box directly. Not plain: a step-scoped closure, never kept past its body.
    var failureTake: KeeperFailureTake?
    /// The attached transport: the keeper sets it with its own at both of its assignments.
    /// Every write also goes to `sharedAttachedGate` (K2-2 commit 4, plan §14.2), in the same
    /// statement, so no writer can miss the copy.
    var attachedTransport: (any LandKeeperTransport)? {
        // A new port carries no attachment until the attach step writes it (#1522 I6).
        didSet {
            sharedAttachedGate.port = attachedTransport
            sharedAttachedGate.attachment = nil
        }
    }
    /// The attached transport's copy, read without borrowing the side: the gate a refusal made
    /// during a step closes is `sharedAttachedGate.port`. Its own
    /// box per side (a core twin doesn't share the source's), written only through
    /// `attachedTransport`; a step's end checks the two agree in debug builds.
    let sharedAttachedGate: KeeperAttachedGate
    /// A core's stored binding (K2-2 commit 3a): the attached port's witness answer for its owner,
    /// read once by `.attachTransport`'s step (the adapter's answer is fixed per attachment: its
    /// `keeper` is a `let`). False with no port or the released stand-in. Unused on the keeper's
    /// side, which asks the port at each use.
    var attachedSyncsInTurn = false
    /// A core's released stand-in, made by the drain's end (`drainEnded`, the keeper's
    /// `releasedTransport`): it stays attached, as a later attach is refused (#1522).
    var releasedStandIn: ReleasedLandTransport?
    /// The drain flow's port (F5a, #698), captured by its begin, or by the land's failure for a
    /// failure start: its notice and `notify` links tell it.
    var teardownPort: (any LandKeeperTransport)?
    /// The drain flow's one detached generator (F5a), made by its begin: the destroy handlers
    /// and AfterFinalize continue one sequence.
    var teardownRandom: DeterministicRngService?

    /// The keeper, for a body's staged starts only (D14): a staged action that starts a task
    /// whose first await is a hold reaches the keeper through it. Weak, and never read by a body
    /// for anything else: a body changes only the model and the side.
    let keeperReference: KeeperReference
    /// The submitter a context's `serverInputs` gets: the keeper's.
    let serverInputs: ServerInputSubmitter
    /// The keeper's drain handle (`LandKeeper.drainHandle`), the same box.
    let sharedDrainHandle: KeeperDrainHandle
    /// The keeper's step-scope counters (`lateStepOutputs`, `destroyHandlerOutputsDropped`),
    /// the same counters.
    let sharedLateStepOutputs: LateStepOutputCounter
    let sharedDestroyHandlerOutputsDropped: LateStepOutputCounter
    /// The keeper's `readOnlyHandlerOutputsDropped`: CanJoin's and the sync handler's scopes count there.
    let sharedReadOnlyHandlerOutputsDropped: LateStepOutputCounter
    /// Tests: whether a late step output asserts (debug builds) instead of only counting.
    var lateStepOutputAssertsForTesting = true
    /// The land's abandoned-resolver counter (`LandKeeper.abandonmentCounter`), for the job caps.
    let sharedAbandonmentCounter: LandAbandonmentCounter

    /// The land's failure, readable from any isolation (`LandKeeper.failure`).
    var failure: LandFailure? { sharedDrainFlag.failure }
    /// Whether the land is draining (`LandKeeper.isDraining`).
    var isDraining: Bool { sharedDrainFlag.isSet }

    /// Removes the drain-start waiters, to resume once the drain's handle is installed.
    mutating func takeDrainStartedWaitersForTesting() -> [CheckedContinuation<Void, Never>] {
        defer { drainStartedWaitersForTesting.removeAll() }
        return Array(drainStartedWaitersForTesting.values)
    }

    /// Removes the failure waiters, to resume once the land's failure is applied.
    mutating func takeFailureWaitersForTesting() -> [CheckedContinuation<Bool, Never>] {
        defer { failureWaitersForTesting.removeAll() }
        return Array(failureWaitersForTesting.values)
    }

    /// Resumes the shutdown turn's waiters.
    mutating func resumeShutdownTurnWaiters() {
        let waiters = shutdownTurnWaiters
        shutdownTurnWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Cancels the empty-land destroy timer, and a start staged before this that hasn't
    /// installed its task yet (D16).
    mutating func cancelDestroy() {
        if destroyTimerOnCore {
            // The core path (#1446): the key ends at the entry's end (`applyDestroyTimerIntent`).
            if destroyTimerArmedOnCore || destroyTimerIntent.map({ if case .arm = $0 { true } else { false } }) == true {
                probe?("destroy-timer-cancelled")
            }
            destroyTimerIntent = .cancel
            destroyFiringIgnored = false
            return
        }
        if destroyTicket != nil { probe?("destroy-timer-cancelled") }
        destroyTicket?.cancel()
        destroyTicket = nil
        destroyFiringIgnored = false
    }

    /// A new ticket in the slot; the old one's timer is cancelled.
    mutating func replaceDestroyTicket() -> DestroyTicket {
        destroyTicket?.cancel()
        let ticket = DestroyTicket()
        destroyTicket = ticket
        destroyFiringIgnored = false
        if keepsLastDestroyTicketForTesting { lastDestroyTicketForTesting = ticket }
        return ticket
    }

    /// Removes the watchers of `key` and returns their continuations, to wake later.
    mutating func takeSlotWatchers(_ key: KeeperSlotWatchKey) -> [AsyncStream<Void>.Continuation] {
        guard !actions.slotWatchers.isEmpty else { return [] }
        return actions.slotWatchers.removeValue(forKey: key)?.map(\.continuation) ?? []
    }

    /// The services of `entry`, `playerID`'s entry read by the caller: the table's entry whose
    /// generation is the entry's.
    func currentPlayerServices(of playerID: PlayerID, entry: KeeperPlayerEntry) -> LandServices? {
        guard let services = playerServices[playerID], services.generation == entry.generation else { return nil }
        return services.services
    }

    /// Removes `playerID`'s services if they are the entry of `generation`'s: a newer entry's
    /// stay.
    mutating func removePlayerServices(of playerID: PlayerID, generation: Epoch) {
        if playerServices[playerID]?.generation == generation {
            playerServices.removeValue(forKey: playerID)
        }
    }

    /// Intake (and delivery) check: once the drain has started (`isDraining`, set in the same
    /// segment as the emptiness check), no input is accepted, so nothing is appended after the
    /// drain took the pending inputs.
    func rejectIfLandClosed() throws {
        guard isDraining else { return }
        throw LandInputRejection.landClosed
    }

    init(
        submissions: ReevaluationSubmissionTracker,
        keeperReference: KeeperReference,
        drainHandle: KeeperDrainHandle,
        lateStepOutputs: LateStepOutputCounter,
        destroyHandlerOutputsDropped: LateStepOutputCounter,
        readOnlyHandlerOutputsDropped: LateStepOutputCounter,
        abandonmentCounter: LandAbandonmentCounter,
        serverInputs: ServerInputSubmitter,
        collector: KeeperOutputCollector,
        sequenceLease: KeeperSequenceLease,
        drainFlag: KeeperDrainFlag,
        notedFailure: KeeperNotedFailure,
        transport: (any LandKeeperTransport)?,
        replay: ReplayFields? = nil
    ) {
        self.submissions = submissions
        self.keeperReference = keeperReference
        self.replay = replay
        self.sharedDrainHandle = drainHandle
        self.sharedLateStepOutputs = lateStepOutputs
        self.sharedDestroyHandlerOutputsDropped = destroyHandlerOutputsDropped
        self.sharedReadOnlyHandlerOutputsDropped = readOnlyHandlerOutputsDropped
        self.sharedAbandonmentCounter = abandonmentCounter
        self.serverInputs = serverInputs
        self.sharedCollector = collector
        self.sharedSequenceLease = sequenceLease
        self.sharedDrainFlag = drainFlag
        self.sharedNotedFailure = notedFailure
        self.sharedAttachedGate = KeeperAttachedGate(transport)
        self.attachedTransport = transport
    }

    /// Whether `sharedAttachedGate` holds the attached transport: the same instance for a class
    /// port, the same type for a value-type port (which has no identity), or both nil.
    var attachedGateMatches: Bool {
        switch (sharedAttachedGate.port, attachedTransport) {
        case (nil, nil): return true
        case let (copy?, port?):
            guard type(of: copy) == type(of: port) else { return false }
            guard type(of: port) is AnyObject.Type else { return true }
            return (copy as AnyObject) === (port as AnyObject)
        default: return false
        }
    }

    /// Whether the attached transport runs the sync phase in the turn (a live keeper only):
    /// the keeper's `syncsInTurn`, read from a body. A port call: a body reads it inside
    /// `callOut`.
    /// Whether a port other than the released stand-in is attached (a type check, no port call).
    var holdsLivePort: Bool { attachedTransport != nil && !(attachedTransport is ReleasedLandTransport) }
    /// A core's stored binding: a port attached and its witness's answer (no port call).
    var storedSyncsInTurn: Bool { attachedTransport != nil && attachedSyncsInTurn }

    func syncsInTurn(_ behavior: KeeperBehavior) -> Bool {
        guard behavior.config.mode == .live else { return false }
        // A core reads its stored binding (K2-2 commit 3a), set by `.attachTransport`'s step.
        if coreInputReplies.onCore { return storedSyncsInTurn }
        guard let keeper = keeperReference.keeper else { return false }
        return attachedTransport?.runsSyncPhaseInTurn(of: keeper) ?? false
    }

    /// Tells the attached transport which joins this pass consumed (a live keeper syncing in the
    /// turn only). A port call: a body makes it inside `callOut`.
    func noteJoinInputsConsumed(_ behavior: KeeperBehavior, _ results: [JoinInputResult]) {
        guard !results.isEmpty, syncsInTurn(behavior), let transport = attachedTransport else { return }
        transport.noteJoinInputsConsumed(results)
    }

    /// Whether the sync stream is recorded (the keeper's `recordsSyncStream`). A port call, as
    /// `syncsInTurn`.
    func recordsSyncStream(_ behavior: KeeperBehavior) -> Bool {
        behavior.config.mode == .live && behavior.reevaluationRecorder != nil && syncsInTurn(behavior)
    }

    /// Opens a handler call's scope (#700 K2-E) and binds it to a copy of `ctx`; the caller
    /// closes it when the handler returns. Outputs made through the copy before the close go
    /// where they go today, numbered at emit time; later ones are dropped and counted in
    /// `lateStepOutputs`. With `dropsOutputs` (a destroy handler, #893), every output is dropped
    /// and counted in `destroyHandlerOutputsDropped`.
    func openStepScope(_ ctx: LandContext, random: DeterministicRngService, droppingInto dropped: LateStepOutputCounter? = nil) -> (LandContext, StepScope) {
        let scope = StepScope(
            random: random,
            late: sharedLateStepOutputs,
            assertsOnLateOutput: lateStepOutputAssertsForTesting,
            dropsOutputs: dropped
        )
        var bound = ctx
        bound.stepScope = scope
        return (bound, scope)
    }

    /// Re-evaluation: notes that OnInitialize's `validate` threw on the recorded inputs (#593),
    /// once (the first error wins). A no-op on a live keeper, which has no replay fields.
    mutating func noteReplayedInitializeRefusal(_ error: any Error) {
        guard replay?.replayedInitializeRefusal == nil else { return }
        replay?.replayedInitializeRefusal = "OnInitialize's validate refused in replay: \(error)"
    }

    /// Submits to the recorder's serial sink now, in the body's segment (an entry whose count
    /// later code reads; §3.2's table keeps the rest staged).
    @discardableResult
    func submit(label: String, _ apply: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        submissions.submit(label: label, apply)
    }

    /// Applies the staged effects in staging order and empties `outputs`, keeping the last
    /// submission it made in `outputs.lastSubmission`. Not `mutating`: the keeper calls
    /// it on a copy of the side, so no access to its stored side is held while the actions run.
    package func flush(_ outputs: inout TurnOutputs) {
        for effect in outputs.takeAll() {
            switch effect {
            case let .submission(label, apply):
                flushTraceForTesting?("submission \(label)")
                outputs.lastSubmission = RecorderSubmission(task: submissions.submit(label: label, apply))
            case let .action(action):
                flushTraceForTesting?("staged action")
                action()
            }
        }
    }
}

/// A record submission the side's flush made to the recorder's serial sink: a handle a caller
/// awaits until the sink took the record. The side starts the work; a turn machine only carries
/// the handle to the effect that awaits it, so a machine's file names no task (lint-turns
/// `machine-file`: a machine's steps start no work).
package struct RecorderSubmission: Sendable {
    fileprivate let task: Task<Void, Never>

    /// Returns once the recorder's sink applied the submission.
    package func taken() async {
        await task.value
    }
}

#if DEBUG
extension RecorderSubmission {
    /// Tests: a submission around `task` (the initialization box's rows, F6c-2). In an extension,
    /// so the memberwise init the flush uses stays.
    init(forTesting task: Task<Void, Never>) { self.init(task: task) }
}
#endif

/// A weak reference to the keeper, set once in its init before anything reads it (#700 K1b-5
/// move, D14): the side holds it, so a staged start reaches the keeper without a body holding it.
final class KeeperReference: @unchecked Sendable {
    weak var keeper: AnyObject?
}

/// The side's attached transport, copied where a facade reads it during a step without
/// borrowing the side (#700 K2-2 commit 4, plan §14.2). Written only by
/// `KeeperTurnSide.attachedTransport`'s `didSet`, on the owner's executor, where it is read.
final class KeeperAttachedGate: @unchecked Sendable {
    var port: (any LandKeeperTransport)?
    /// The attachment the keeper handed `port` (#1522 I6), written by the attach step after the
    /// port; nil after a detach or with nothing attached.
    var attachment: KeeperAttachment?
    /// The sentinel closed this gate for a re-entry (#1522 I6): a later close of the attached
    /// gate in the land's life (a further refusal, `failLand`) is skipped. Set only by a close of
    /// the attached gate, never by another caller's.
    var closedForReentry = false
    init(_ port: (any LandKeeperTransport)?) { self.port = port }
}

/// The model's sequence counter, lent to a handler step's contexts while the handler runs
/// (#700 K1b-5 D15.3). The handler holds only `&m.state`, so the counter leaves the model for the
/// step and comes back when it ends, in the step's `defer`: an emit takes its number at emit
/// time, as before, and the body's watermarks after the step read numbers that include the
/// handler's. A sync request is staged here, keyed on the tick its context captured, and ORed
/// into the model's table when the step ends.
///
/// Only one step is lent to at a time: a handler step runs in one synchronous segment. An
/// output that finds nothing lent (a context outside any step that passes outputs) is dropped
/// and counted; no keeper path makes one.
final class KeeperSequenceLease: @unchecked Sendable {
    private let lock = NSLock()
    private var counter: KeeperSequenceCounter?
    private var requests: [Int64: KeeperSyncRequests] = [:]
    private var unlent = 0
    private var takenWhileLent = 0
    private var assertsOnTakeWhileLent = true

    /// Lends the counter for one step.
    func lend(_ lent: KeeperSequenceCounter) {
        lock.withLock {
            precondition(counter == nil, "a handler step's sequence counter was lent twice")
            counter = lent
            requests = [:]
        }
    }

    /// Ends the step's lend: the counter, with the step's takes, and its staged requests.
    func end() -> (counter: KeeperSequenceCounter, requests: [Int64: KeeperSyncRequests]) {
        lock.withLock {
            guard let lent = counter else { preconditionFailure("a handler step's lend ended twice") }
            counter = nil
            defer { requests = [:] }
            return (lent, requests)
        }
    }

    /// An emitted event, numbered from the lent counter.
    func emit(_ event: AnyServerEvent, to target: EventTarget, tickId: Int64, into collector: KeeperOutputCollector) {
        lock.withLock {
            guard var lent = counter else {
                unlent += 1
                assertionFailure("A LandContext event was emitted outside a handler step; it was dropped")
                return
            }
            let sequence = lent.take()
            counter = lent
            collector.emittedEvents.append(KeeperEmittedEvent(sequence: sequence, tickId: tickId, event: event, target: target))
        }
    }

    /// A sync request, staged for the step's end.
    func requestSync(broadcastOnly: Bool, tickId: Int64) {
        lock.withLock {
            guard counter != nil else {
                unlent += 1
                assertionFailure("A LandContext sync request was made outside a handler step; it was dropped")
                return
            }
            if broadcastOnly {
                requests[tickId, default: KeeperSyncRequests()].syncBroadcastOnly = true
            } else {
                requests[tickId, default: KeeperSyncRequests()].syncNow = true
            }
        }
    }

    /// The outputs that found nothing lent.
    var unlentCount: Int { lock.withLock { unlent } }

    /// Counts a take from the model's own counter while it was lent (its value then is lost
    /// when the lease's counter replaces it). Returns whether to assert: debug builds stop
    /// unless a test turned that off.
    func noteTakenWhileLent() -> Bool {
        lock.withLock {
            takenWhileLent += 1
            return assertsOnTakeWhileLent
        }
    }
    /// How many takes from the model's counter happened while it was lent.
    var takenWhileLentCount: Int { lock.withLock { takenWhileLent } }
    /// Tests only: count a take while lent without stopping a debug build.
    func setAssertsOnTakeWhileLentForTesting(_ asserts: Bool) { lock.withLock { assertsOnTakeWhileLent = asserts } }
}

/// The keeper's drain in progress (single-flight). A box the keeper and its side share, used
/// on the keeper's executor only, so `failLand`'s staged start installs the handle from a body
/// and the keeper's async entries read it.
final class KeeperDrainHandle: @unchecked Sendable {
    var task: Task<Void, Never>?
}

extension KeeperTurnSide {
    /// Takes the core's `landFailure` mail now, if a step lent its take (F5-0): a failure posted
    /// from another thread while this body runs is noted before the reader reads the box.
    func takeFailureMail() { failureTake?.call() }

    /// Runs `body` with `take` lent as the step's failure take (F5-0, plan §3.1). The take
    /// points at the step's `turn`; it never outlives `body`.
    mutating func withFailureTake<R>(_ take: KeeperFailureTake, _ body: (inout KeeperTurnSide) -> R) -> R {
        // One lend per step (#1425): every step lends its take for its whole body, and no step
        // body runs another step (the side store's borrow traps that first), so a lend inside a
        // lend is a broken step, not a nesting to restore.
        precondition(failureTake == nil, "KeeperTurnSide: a failure take lent inside another step's lend")
        let previous = failureTake
        failureTake = take
        defer { failureTake = previous }
        return body(&self)
    }
}

/// A step's lent failure take (F5-0): the step's `turn`, by pointer, held only while the step's
/// body runs on the core's executor, and never sent anywhere. A pointer, not a closure over
/// `&turn`: a closure stored in the side is boxed on the heap at every step, one allocation per
/// tick turn (CI's allocation budget on #1371). The take still goes through `Turn.takeMail`.
struct KeeperFailureTake: @unchecked Sendable {
    let turn: UnsafeMutablePointer<Turn<KeeperModel>>
    #if DEBUG
    /// Set while a flow engine entry holds the step's frame (`KeeperFlowFrame`). The entry holds
    /// the same `&turn` this take points at, so a take then is an exclusivity overlap that a
    /// pointer doesn't report: debug builds trap it. A debug member only: a release build keeps
    /// the one pointer and pays nothing.
    let entry = KeeperTakeEntryGuard()
    #endif

    func call() {
        #if DEBUG
        assertOutsideEngineEntry()
        #endif
        KeeperModel.takeFailureMail(turn.pointee.behavior, &turn.pointee)
    }

    #if DEBUG
    /// `fatalError`, not `precondition`: the message prints in an optimized debug-assert build too.
    func assertOutsideEngineEntry() {
        if entry.inEntry {
            fatalError("#1371: a failure take ran inside a flow engine entry; the entry holds the step's turn (the engine takes through its own hook)")
        }
    }
    #endif
}

#if DEBUG
/// A flag the engine entry's frame sets and clears (`KeeperFlowFrame`), shared by the take's copies.
final class KeeperTakeEntryGuard: @unchecked Sendable {
    var inEntry = false
}
#endif

/// What a body asks of the core's empty-room timer key (#1446, plan D2).
enum DestroyTimerIntent: Sendable, Equatable {
    /// Arm `.destroyTimer` at the entry's batch `now + delay`; a live key is superseded.
    case arm(Duration)
    /// End `.destroyTimer`, with a fire already on its way.
    case cancel
}
