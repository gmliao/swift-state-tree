// Sources/SwiftStateTree/Runtime/KeeperModel.swift
//
// The keeper's plain state (#700 K1b-4): every field a turn reads or writes, and nothing that
// holds a reference, a closure or an existential other than `any P` with `P: PlainData` (the
// queued payloads). `@PlainData` checks that at compile time.

import Logging
import SwiftStateTurns

/// The keeper's machine: the land's state and the keeper's plain bookkeeping. The keeper holds
/// it as `model`; field names are the ones the keeper's stored properties had.
@PlainData
@TurnMachine
struct KeeperModel: ConversationReplier {
    /// The land's generator: keeper state, advanced by the handlers that replay repeats from the
    /// record (#700 K1b-3, #765).
    var landRandom: DeterministicRng

    // The player table.
    /// The players in the land. Their services are beside the model, in the keeper's
    /// `playerServices`.
    var players: [PlayerID: KeeperPlayerEntry] = [:]
    /// The flow engine's table (#954): the keeper's flow instances, their requests and waits.
    var flows: FlowTable<KeeperModel> = FlowTable<KeeperModel>()
    /// A flow entry appended an `.inputTurn` result (#954 5b-2a): a marker only, which the entry's
    /// driver reads and clears to schedule a tickless drain (`flowKickInputTurns`). The items
    /// themselves wait in `pendingItems`. An entry inside a batch clears it at once
    /// (`flowInputTurnInBatch`): the drain's loop or the next tick takes what it appended.
    var flowInputTurnAppended: Bool = false
    /// The flow engine has a frame lent (`withFlowFrame`): a link body is running, and `callOut`
    /// traps (#954 plan §7.5, rule 6).
    var flowFrameLent: Bool = false
    /// Mints `KeeperPlayerEntry.generation`: every insert of a player entry gets a new one.
    var entryGenerations: EpochCounter = EpochCounter()
    /// The join and leave state (#954 F3): from F1 on, new join or leave state goes here, not
    /// into a new field of the model.
    var membership: KeeperMembership = KeeperMembership()

    /// The sync loop's fold counters and the join sync turns (#1382, group 5): a sub-model,
    /// changed only through its methods. The names below read it.
    var syncCounters: KeeperSync = KeeperSync()
    var joinSyncTurnBinding: SyncTurnTicket? { syncCounters.joinSyncTurnBinding }
    var joinSyncTicks: Int { syncCounters.joinSyncTicks }
    var joinSyncWaitsForCommit: Bool { syncCounters.joinSyncWaitsForCommit }
    /// Tests: requests that passed `requestJoinSyncTurn`'s own guards.
    var joinSyncRequestTurnsForTesting: Int { syncCounters.joinSyncRequests }
    /// Sync-only turns run for waiting joins (tests).
    var joinSyncTurnsForTesting: Int { syncCounters.joinSyncTurnsRun }
    /// Join sync turns scheduled after a committed phase (tests; #700 K1b-5a).
    var joinSyncTurnsScheduledForTesting: Int { syncCounters.joinSyncTurnsScheduled }

    // Queues, jobs and results.
    var pendingItems: [KeeperPendingItem] = []
    /// Server inputs accepted during a debug freeze, in submission order: queued at the resume
    /// (`releaseServerInputsHeldWhileFrozen`), dropped if the land drains first.
    var serverInputsHeldWhileFrozen: [KeeperPendingItem] = []
    /// Queue elements visited by whole-queue scans (removals, replay's frame reads): the work a
    /// frame's replay does on the queue, for a bound on it in tests.
    var pendingItemScans: Int = 0
    /// The input-turn outcome of each waiting caller, kept until the turn's record is submitted.
    var inputTurnResults: [Int64: InputResult] = [:]
    /// The held failures a core's record effect carries, by ID, with their input's sequence:
    /// their owner while the record is in flight (K2-2 plan, item 15, K22-Q5). Empty on the
    /// keeper's path, where `inputTurnResults` owns them.
    var inFlightRecordResults: [FailureID: Int64] = [:]
    /// The core's applied sequences whose record is in flight (`.awaitRecordTaken`), until
    /// `.recordTaken`: a wait registered for one of them meanwhile is answered with its result,
    /// not as an unknown sequence (Review on #948). Empty on the keeper's path.
    var inFlightRecordSequences: [Int64] = []
    /// Set when OnInitialize's resolvers timed out (#104): the land never initialized, every
    /// call that awaits the initialization throws it, and the drain skips the destroy handlers.
    var initializationFailure: FailureID?
    /// Mints failure IDs. Keeper-local: never reset, never restored from a record.
    var failureIDs: EpochCounter = EpochCounter()
    /// The input and output sequence numbers (#700 K1b-5 D15.3). A handler step lends it to the
    /// step's contexts (`KeeperSequenceLease`) and takes it back when the step ends.
    var sequence: KeeperSequenceCounter = KeeperSequenceCounter()
    /// The sync requests per tick. A handler step's requests are staged in the lease and ORed
    /// in when the step ends.
    var syncRequestsByTick: [Int64: KeeperSyncRequests] = [:]
    var actionJobs: [Int64: KeeperActionJob] = [:]
    var actionSlots: [Int64: KeeperActionSlot] = [:]
    /// Tickless jobs whose in-flight work (`debugBeginWork` at intake) ends when their slot is
    /// filled, on whichever path fills it: so `debugFreeze` waits for their responses.
    var ticklessJobWork: Set<Int64> = []
    /// Tickless jobs delivered (appended) and not yet applied: the input turn that applies one
    /// fills its slot with the handler's outcome, after the turn's record is in.
    var ticklessJobTurns: Set<Int64> = []
    /// Jobs started so far (tests).
    var actionJobsStarted: Int = 0
    /// Tests: lookups that found no entry (`FailureTableMiss`).
    var failureTableMisses: Int = 0
    /// Tests: alignment violations the call sites logged.
    var alignmentViolations: Int = 0

    // Sync bindings and sync output.
    /// Bumped when the binding changes (the attach, and a detach, #1522): a follow-up or a
    /// delayed request armed under an older binding is stale.
    var syncBinding: KeeperSyncBinding = KeeperSyncBinding()
    /// This keeper's attachment provenance (Codex M1 on #1556): every attachment it issues
    /// carries it, and a request is accepted only with it. A core twin takes its own.
    var attachmentProvenance: UInt64 = KeeperAttachment.issueProvenance()
    /// Interim (#700, #702): the follow-up slots below (this retry, the join-sync turn, the
    /// after-turn request) each keep the binding ticket they were armed under, and each job
    /// checks and retires only its own. That is TurnCore's request-per-key shape (#700), with the
    /// per-slot coalescing of a pending request per key (#702), kept by hand until the keeper's
    /// turns run on TurnCore. Known gap until then (#702 closes a superseded binding's follow-up
    /// at once): after a rebind, an older binding's retry still waiting on its writer outlives a
    /// teardown that reaches only the new binding's writer, and stays counted.
    ///
    /// A land without periodic sync: a sync-only turn waits for the writer to drain, at most one
    /// per binding. The binding generation it was armed under: a retry armed under an older binding
    /// neither blocks the current binding's nor clears its mark.
    var inTurnDrainRetryBinding: SyncTurnTicket?
    /// The last recorded output's `observedTickId` and how many outputs were recorded after it
    /// (`ReevaluationRecordedSyncOutput.index`).
    var syncOutputIndexCursor: SyncOutputIndexCursor = SyncOutputIndexCursor(observedTickId: nil, count: 0)
    /// The kind of turn whose sync phase is running, for the sync outputs it records.
    var inTurnSyncTurnKind: ReevaluationRecordedSyncOutput.TurnKind = .tick
    /// Position of the next sync-stream entry (output or marker). Advanced only while the land
    /// records its sync stream (a recorder and in-turn sync), in the same synchronous segment as
    /// the entry it numbers; replay orders the stream by it.
    var syncStreamCounter: UInt64 = 0

    // Counters and flags.
    var stateHashUnavailableTotal: Int = 0
    /// Server inputs submitted and not yet applied (`SERVER_INPUT_IN_FLIGHT_MAX_PER_LAND`).
    var serverInputsInFlight: Int = 0
    /// Server inputs refused because the in-flight cap was reached.
    var serverInputCapRejections: Int = 0
    /// The ordinal of a tickless land's last pass, 0 before its first (#563). Replay counts the
    /// same passes; a sync output records the value it read after (`afterPass`).
    var passOrdinal: Int64 = 0
    /// The fold counters and the deferred turns (`syncCounters`, diagnostics).
    var foldedSyncs: Int { syncCounters.foldedSyncs }
    var overdueFoldedSyncs: Int { syncCounters.overdueFoldedSyncs }
    var lateFoldedSyncs: Int { syncCounters.lateFoldedSyncs }
    var inTurnDeferredTurns: Int { syncCounters.inTurnDeferredTurns }
    /// Recorder submissions enqueued so far: a turn compares it with its start to know whether
    /// it recorded anything (a tickless sync-only turn then ends its turn record, #327).
    var recorderSubmissionCount: Int = 0
    /// Inputs `applyPendingItem` skipped because the destroy handlers had started (tests read it;
    /// every append path checks `isDraining`, so it stays 0).
    var inputsSkippedAfterDestroy: Int = 0
    /// Inputs rejected by `rejectSenderIfSuperseded` so far.
    var supersededSenderRejections: Int = 0
    /// The tick IDs and the ticks in flight (#1382, group 6): a sub-model, changed only through
    /// its methods.
    var tickCounters: KeeperTicks = KeeperTicks()
    /// The ID the next tick takes (`tickCounters.next`).
    var nextTickId: Int64 { tickCounters.next }
    /// The committed tick, which action and event handlers bind to; -1 before the first
    /// (`tickCounters.lastCommitted`).
    var lastCommittedTickId: Int64 { tickCounters.lastCommitted }
    /// The ticks with a handler running (`tickCounters.inFlight`).
    var ticksInFlight: Int { tickCounters.inFlight }
    /// Follow-ups armed and not yet run or retired: the writer-drain retry, the join-sync turn
    /// and a pending requested turn.
    var requestedSyncWork: Int = 0
    /// The test waits (`KeeperBarrierKey.test`) in the barrier, at most: the gate that lets a
    /// step skip `answerTestWaits` (#953 W4). Only incremented or decremented, never assigned:
    /// +1 when a wait parks, −1 when one leaves (a release, `endCore`'s, or `handleWaitEnded`
    /// for any end). Exact wherever no ended wait's hook is still queued (an input's step, a read
    /// between steps); between a removal and its hook it can be high, never low. Always 0 in
    /// production.
    var testWaitsParked: Int = 0
    /// The destruction made its last call to the transport (`notifyTransportDestroyedAndRelease`).
    var destructionFinished: Bool = false
    /// `transport?.recordsInTurnSyncFolds`, read when the transport is attached.
    var transportRecordsFolds: Bool = false
    /// Where the initialization is: its outcome on a live keeper (`.inFlight` while its flow
    /// instance runs, F6c-2), and the replay's phases on a re-evaluation keeper (#612).
    var initializationPhase: InitializationPhase = .notStarted
    /// A live keeper's OnInitialize applied in its flow (or the land has none and the flow
    /// passed that point): set by the segment that applies it, never cleared (F6c-2, plan D1).
    var initializationAppliedInFlight: Bool = false
    /// OnInitialize's turn's outputs, owed to the host after the entry that applied it (rule 6):
    /// set by `initializeApply`, taken by `initializationFlowAfterEntry` in that same entry
    /// (F6c-2, plan D2.2). The record is parked beside it (not plain).
    var initializationOwed: KeeperInitializeOwed?
    /// The end link decided to start the loops: the host's commit effect after the
    /// entry, taken in that entry (F6b; a model value since F6c-2, plan D2.3).
    var initializationOwesLoopStart: Bool = false
    /// The initialization flow's instance (#1335 F6a-1, plan §3.2 (c)): set by `.initialize`'s
    /// step, cleared once the acts owed to its end ran (`initializationFlowEndIfDue`). The engine
    /// runs two instances of one trigger side by side, so the host keeps it to one.
    var initializationInstance: FlowInstanceID?
    /// The initialization is over: done, failed, or ended by a drain.
    var didInitialize: Bool { initializationPhase.isOver }
    /// OnInitialize's body has applied (#946): the drain runs the destroy handlers only then (or
    /// on a land without OnInitialize). True from the record wait on, before `didInitialize`.
    /// Derived on both paths (F6c-2, Review r1 MF1 on #1441): the live flow's stored half, or a
    /// phase that says so, which is how a re-evaluation keeper (no `initializeApply`) says it.
    var initializationApplied: Bool { initializationAppliedInFlight || initializationPhase.applied }
    /// The next tick turn includes the sync phase: set when the sync loop fires within
    /// `coincidentSyncWindow` of the next tick (the coincident-sync rule).
    var inTurnSyncDue: Bool = false
    /// Tickless lands: an input drain is scheduled or running (one at a time).
    var inputDrainScheduled: Bool = false
    /// Set by a forced shutdown's turn arm, tick and tickless lands alike, in its first segment
    /// and before it ends a freeze: a tick land starts no tick from then on (#382), and every drain
    /// caller answered from then on answers `.closed` (#730, `debugDrainOutcome`).
    var shutdownRequested: Bool = false
    /// Whether the keeper's one attach happened (#1522): set by the `.attachTransport` step only,
    /// the init's own step included, and never cleared (a detach leaves it set). A later attach
    /// finds it set and is refused `.alreadyAttached`.
    var transportAttachConsumed: Bool = false
    /// Attaches refused (#1522 §3.2): `.alreadyAttached` and `.landEnded` alike. Tests.
    var transportAttachesRefused: Int = 0
    /// Set when the drain starts the destroy handlers; `applyPendingItem` applies nothing after.
    var destroyHandlersStarted: Bool = false
    /// The drain flow's begin is owed to the tick in flight (F5a): its record's step begins the
    /// teardown once no tick is in flight.
    var teardownOwedAfterTick: Bool = false
    /// A step prologue failed the land since its machine entry reset it (#1425 M2): the entries
    /// that don't end through `handle`'s epilogue (`handleAbandoned`, `handleWaitEnded`) then
    /// end their step on exit, once.
    var prologueFailedLand: Bool = false
    /// `endOfStep`'s runs, for those entries' once-check (#1425 M2).
    var endOfStepRuns: Int = 0
    /// The drain was started by the land's failure (`startFailureTeardownIfNeeded`, F5a): the
    /// drain flow's start carries the failure, and its notice link tells the port. An ordinary
    /// drain the land failed during makes no `landDidFail` call.
    var teardownStartsOnFailure: Bool = false
    /// Set by the shutdown turn (#382). In re-evaluation, the tick that replays it runs no
    /// tick handler, so its state hash is the last tick's, as live recorded it.
    var shutdownTurnApplied: Bool = false
    /// The ordinal the pass applying now will take, between `beginPass` and `takePassOrdinal`
    /// (one synchronous segment); nil otherwise.
    var passInProgress: Int64?
    /// While true, tick and sync bodies do not start and tickless inputs are held.
    var debugFrozen: Bool = false
    /// Tick bodies and tickless input processing currently running.
    var debugInFlightWork: Int = 0
    var debugNextWaiterID: UInt64 = 0
    /// Generation of the freeze in effect, if any.
    var debugActiveGeneration: UInt64?
    /// Highest generation released by `debugResume(generation:)`; such a generation cannot freeze again.
    var debugReleasedGeneration: UInt64 = 0
    /// The destroy drain's phase on the core (K2-2 commit 1b); the keeper's path leaves it.
    var drainPhase: DrainPhase = .notStarted
    /// The stop's phase on the core (K2-2 commit 1b); the keeper's path leaves it.
    var stopPhase: StopPhase = .notStarted
    /// A `.shutdown` arrived before the initialization ended: the stop begins at its end.
    var stopAwaitsInitialization: Bool = false
    /// A failure submitted as mail before `.startLand` (#1335 F5-0): queued as the `.landFailure`
    /// input once the land starts, as the submit's input stepped after `.startLand` before F5-0.
    /// The core steps a mail before the keeper binds its side store, so no input may step then.
    /// The first cause wins.
    var failureSubmittedBeforeStart: LandFailure?
    /// The noted failure's check is out or has run (#1498): set by the first `.landFailure`
    /// mail stepped on a started land, and never cleared. The land's first failure is the one
    /// that ends it, so one check per land is enough; a later failure is never applied (the
    /// first cause wins), so re-arming the check per failure would only add no-op steps.
    var landFailureCheckStarted: Bool = false
    /// A stop's callers kept past the core's end (#953 §3.1): a barrier wait can't outlive
    /// `endAll`, so `endCore` moves the `.drained` waiters here while the stop still waits for
    /// its tick, its shutdown turn or its record (`stopKeepsCallersAfterTheEnd`), and a late
    /// `.shutdown` after the end joins them. `answerStopCallers` answers them, in arrival order.
    var stopCallersAfterEnd: [InputID] = []
    /// The `.actionJobs` waits parked on the barrier (#953 W3): the gate of
    /// `answerActionJobWaits`, which has no single key. Only ever incremented (a wait parked) or
    /// decremented (released, or ended in `handleWaitEnded`), never assigned (MF-b's rule).
    var actionJobWaitsParked: Int = 0
    /// The drain finished before the initialization ended (a land failure during OnInitialize's
    /// resolvers): the core ends at the initialization's end instead, after its waiters and its
    /// parked stops are answered (`endCore`, 4d-4).
    var endsCoreAfterInitialization: Bool = false
    /// The drain's start was asked of the owner (`.drainStarting` or `.failureTeardown`): every
    /// later start joins it (the keeper's `drainTask`, set before its task's first await, and
    /// never cleared).
    var drainRequested: Bool = false
    /// The empty-room timer's instant while `.destroyTimer` is live (#1446): the arming batch's
    /// `now + delay`. Nil once the key ended. Tests read it (`destroyDeadlineForTesting`).
    var destroyTimerDeadline: TurnInstant?
    /// The empty-room timer's fires that stepped, whatever each decided (#1446): a row that
    /// expects no drain waits on this count, not on a quiet period.
    var destroyTimerFires: Int = 0
    /// The tick and sync loops' schedule (#762, F6d): nil while no loop runs. Their one timer is
    /// the `.loops` key's, armed at the earlier of the next sync and the next tick (`armLoops`).
    var loops: LoopSchedule?
    /// A sync folded into the next tick (the coincident-sync rule), handed to that tick's turn
    /// (`tickDueStep`); a freeze or the loops' end drops it.
    var loopFold: LoopFold?
    /// The core's instant at the loops' last start, kept after they end: the reference their
    /// phase offsets and first intervals are measured from (`tickLoopConfiguredAt`, tests).
    var loopsStartedAt: TurnInstant?
    /// Requests by reason, made so far (tests and diagnostics).
    var requestedSyncTurnsForTesting: [SyncTurnReason: Int] = [:]
#if DEBUG
    /// Debug only: the most recent filled slots, so a second fill is caught even after the
    /// first was read and the slot removed. A bounded ring: memory stays fixed.
    var filledActionSlotsForAssert: Set<Int64> = []
    var filledActionSlotsOrderForAssert: [Int64] = []
    var filledActionSlotsNextForAssert: Int = 0
#endif

    /// The land's state, erased (#1097 step 4): a handler's entry opens it (`&model.state`
    /// passed to a generic parameter, SE-0352), which is an access to the whole model: nothing
    /// may read another model field while it runs (one `inout` per step). The model is not
    /// generic, so every field's offset is fixed.
    ///
    /// The invariant: the machine's state is read only inside a step or through `TurnCore.read`.
    /// The core's storage is `@exclusivity(unchecked)` in release builds, so Swift doesn't check
    /// this on the live path. The core's entries that refuse during a step (`keeperReentry`; test
    /// entries and `submitLandFailure`, which queues behind the step on purpose, aside) do, and `TurnCore`'s own borrow check is the backstop: `read`, a step and
    /// `query` stop the process when entered from inside a step, in release builds too.
    var state: any StateNodeProtocol

    init(state: any StateNodeProtocol, landRandom: DeterministicRng) {
        self.state = state
        self.landRandom = landRandom
    }
}

/// What a keeper is fixed with at init (#700 K1b-4): its land's operations, its own
/// configuration and the outside world's services. Read-only, so the keeper holds it as a
/// `nonisolated let`.
struct KeeperBehavior: Sendable {
    /// The land's operations, built once from the definition when the keeper is (#1097 step 3):
    /// what the keeper runs its handlers' entries through. The typed definition stays on the
    /// facade (`LandKeeper.definition`).
    let ops: LandOps
    let config: KeeperConfig
    /// The land's services, without a `DeterministicRngService`: the land's generator is
    /// `model.landRandom`, and contexts get it per handler call (`withHandlerStep`).
    let services: LandServices
    /// The land's services value, which its `Resolver` values get (#769 §3.4): the one the typed
    /// entry point gave, `NoServices()` for a land without services, or nil for a land that
    /// declares services and was given none (its initialization fails).
    let resolverServices: (any Sendable)?
    /// The decoders a replay reads recorded client payloads with (#700 K1a, K1-Q6 (i)). A live
    /// keeper doesn't use them.
    let payloadDecoders: RecordPayloadDecoders
    let logger: Logger
    /// The live keeper's recorder, when recording is on (#700 K1b-5 rev 2.3 D12). Fixed at init.
    let reevaluationRecorder: ReevaluationRecorder?
    /// The re-entry sentinel (#865; #700 K1b-5 rev 2.3 D13). A reference, the one the behavior
    /// contract's advice (values and functions) makes an exception for: it is used on the
    /// keeper's executor only, written by the refusing entries and `withTurn`'s depth count, and
    /// read by a body only to end the land through its own model.
    let reentrySentinel: KeeperReentrySentinel
    /// Where the keeper's entry notices go (#546 row c): the slot an adapter installs its sink in
    /// (`installEntryNoticeSink`). A further stated exception to the advice above: a set-once,
    /// lock-guarded reference, posted to in the steps that insert, remove or clear entries.
    let entryNotices: KeeperEntryNoticeSlot
    /// A core-driven keeper's turn side (#700 K2-1, `KeeperSideStore`), the second stated
    /// exception to the advice above. Nil on the keeper, which borrows its own stored side.
    var sideStore: KeeperSideStore? = nil
    /// The keeper's flow definitions (#954), built with the behavior's operations; empty until
    /// the join flow is declared.
    var flowDefinitions: [FlowDefinition<KeeperModel>] = []
    /// What the flow engine's host predicates read outside a step frame (#954): the land's
    /// shared drain flag and failure mailbox, and the flow callers' flags. A third stated
    /// exception to the behavior's advice, set with `sideStore`.
    var flowReads: KeeperFlowReads? = nil
    /// The join flow's index in `flowDefinitions`, on a live keeper.
    var joinFlowIndex: Int?
    /// The join's answers when the land's end ended its flow at a link (#1278 F-b).
    var joinLandEndAnswers: KeeperJoinLandEndAnswers?
    /// The drain flow's index in `flowDefinitions` (F5a), on a live keeper.
    var drainFlowIndex: Int?
    /// The initialization flow's index in `flowDefinitions` (F6a-1), on a live keeper (a
    /// re-evaluation keeper declares none, #612).
    var initializationFlowIndex: Int?
    /// The leave flows' indices in `flowDefinitions` (F4a), on a live keeper (every live keeper
    /// since F4c): `leave` (a caller's) and `takeoverLeave` (no caller).
    var leaveFlowIndex: Int?
    var takeoverLeaveFlowIndex: Int?
}

/// What the behavior's fixed fields decide (#700 K1b-5 move, step 1): the reads a turn body made
/// through the actor, now on the behavior it is lent.
extension KeeperBehavior {
    /// A land without a tick handler: every turn records under one tick id.
    var isTickless: Bool { ops.tick == nil }
    /// Live keepers' inputs, ticks and initialization run as turns (#546 L2d).
    var routesThroughTurn: Bool { config.mode == .live }
    /// Something reads input records: a recorder, or a replay.
    var recordsInputs: Bool { reevaluationRecorder != nil || config.mode != .live }
    /// Whether passes are numbered: a tickless land that records (live, with a recorder) or
    /// replays.
    var countsPasses: Bool { isTickless && (reevaluationRecorder != nil || config.mode == .reevaluation) }
    /// Whether the land syncs on its own (a tick loop or a sync loop); mirrors the loop setup in
    /// `performInitialization`.
    var hasPeriodicSync: Bool {
        guard config.autoStartLoops else { return false }
        let tickLoop = ops.tickInterval != nil && ops.tick != nil
        let syncLoop = ops.syncInterval != nil || ops.tickInterval != nil
        return tickLoop || syncLoop
    }
    /// The coincident-sync window: min(5 ms, tick / 4, sync / 4).
    var coincidentSyncWindow: Duration {
        var window = Duration.milliseconds(5)
        if let tick = ops.tickInterval { window = min(window, tick / 4) }
        if let sync = ops.syncInterval { window = min(window, sync / 4) }
        return window
    }
}

/// The re-entry sentinel's state (#865): the body depth the guarded entries read, the refusals
/// they counted and the gate the first refusal closed. Used on the keeper's executor only.
final class KeeperReentrySentinel: @unchecked Sendable {
    /// Turn bodies running now (0 or 1; `withTurn` doesn't nest). The adapter-facing entries
    /// read it to refuse a synchronous re-entry during a body (`noteReentry`). Kept outside
    /// the turn side, which the body has borrowed.
    var bodyDepth = 0
    /// Re-entries refused so far (`noteReentry`). A call out of the keeper compares it before
    /// and after (`callOut`).
    var reentryViolations = 0
    /// The failure the first refused re-entry reported.
    var reentryFailure: LandFailure?
    /// Set while the sentinel closes the output gate, so a gate whose close calls back into the
    /// keeper can't recurse into it.
    var closingGateForReentry = false
    /// Whether the sentinel closed a gate (none is attached on a land without a transport).
    var reentryGateClosed = false
    /// Refused re-entries the backstop applied (tests).
    var lateReentriesApplied = 0
    /// How many refused re-entries a `callOut` applied in its own call (tests: a bare port call's
    /// refusal is applied by a later mailbox check or the backstop instead, and isn't counted).
    var reentriesAppliedInCall = 0
    /// Tests (the differential's twin, which shares its source keeper's sentinel): the twin's
    /// attached gate box, which a refusal on the source's facade closes while the twin steps.
    var twinGateForTesting: KeeperAttachedGate?

    init() {}

    /// A refused re-entry through `entry`: counts it, and keeps its failure as the reported one
    /// unless an earlier refusal set it. Returns the failure this refusal reports. The keeper's
    /// `noteReentry` and the core's facade entries (K2-2 commit 4d-1, plan §14.2) both call it,
    /// then `closeGate`.
    func noteRefusal(through entry: String) -> LandFailure {
        reentryViolations += 1
        let reported = LandFailure(
            kind: .keeperReentry,
            detail: "\(entry) was called while a turn body ran",
            position: LandFailurePosition(stage: .syncPhase)
        )
        if reentryFailure == nil { reentryFailure = reported }
        return reported
    }

    /// Closes the attached gate for `reported` (#1522 I6: a caller that is the attached gate by
    /// construction, or presents the keeper's current attachment), once: the box's
    /// `closedForReentry` flag skips a further close in the turn, and `failLand`'s. Skipped too
    /// while the sentinel is closing a gate now (a close that calls back).
    func closeAttachedGate(_ box: KeeperAttachedGate?, for reported: LandFailure) {
        guard let box, let gate = box.port, !box.closedForReentry, !closingGateForReentry else { return }
        closingGateForReentry = true
        defer { closingGateForReentry = false }
        box.closedForReentry = true
        gate.closeOutputs(for: reported)
        reentryGateClosed = true
    }

    /// Closes a caller's own gate for `reported` (#1522 I6): a caller that isn't the attached
    /// gate (an unattached adapter of this keeper). No dedupe, and the attached box's flag is
    /// left alone: such a gate is set-once itself (`LandOutputGate`). Skipped only while the
    /// sentinel is closing a gate now.
    func closeGate(_ gate: any LandKeeperTransport, for reported: LandFailure) {
        guard !closingGateForReentry else { return }
        closingGateForReentry = true
        defer { closingGateForReentry = false }
        gate.closeOutputs(for: reported)
        reentryGateClosed = true
    }

    /// The refusal of a caller that names its gate and its attachment (#1522 I6): the attached
    /// gate's rule when the attachment is the box's current one, else the caller's own gate.
    func closeCallerGate(_ gate: any LandKeeperTransport, attachment: KeeperAttachment?, box: KeeperAttachedGate, for reported: LandFailure) {
        if let attachment, box.port != nil, box.attachment == attachment {
            closeAttachedGate(box, for: reported)
        } else {
            closeGate(gate, for: reported)
        }
    }
}

/// The keeper's own configuration, fixed at init. Internal: the public `LandConfig` is the DSL's
/// configuration of the land, and holds none of these.
struct KeeperConfig: Sendable {
    let autoStartLoops: Bool
    /// Delay each loop's first iteration by `LandLoopPhase.offset` (see `loopPhaseOffset`).
    let enableLoopPhaseOffset: Bool
    let enableLiveStateHashRecording: Bool
    let mode: LandMode
    /// Actual land instance ID (e.g., "counter:550e8400-...")
    /// This is different from definition.id which is just the land type (e.g., "counter")
    let actualLandID: String?
    /// The seed `model.landRandom` started from: a caller-registered `DeterministicRngService`'s
    /// seed, else derived from the land ID. The record header holds it.
    let landRandomSeed: UInt64
    // The public system IDs from LandContext.
    let systemPlayerID: PlayerID = LandContext.systemPlayerID
    let systemClientID: ClientID = LandContext.systemClientID
    let systemSessionID: SessionID = LandContext.systemSessionID
}

/// The re-evaluation fields (#700 K1b-4, D2): set on a keeper that already exists
/// (`ReevaluationEngine`, `ReevaluationRunnerImpl`); a live keeper keeps the defaults. Not plain:
/// it holds the source, the sink and an observer closure. #612 removes the group with the replay
/// land's owner.
struct ReplayFields {
    /// Source for reading recorded inputs during re-evaluation (only in .reevaluation mode).
    var reevaluationSource: (any ReevaluationSource)?
    /// Optional sink for emitting recorded outputs during re-evaluation.
    var reevaluationSink: (any ReevaluationSink)?
    /// The encoding of a replayed entry that names none: the record header's (#700 K1a).
    var replayHeaderPayloadEncoding: RecordPayloadEncoding = .json
    /// Re-evaluation: OnInitialize was replayed before tick 0 from the record's initialize
    /// record, so tick 0 skips its `initialize` lifecycle event.
    var replayedInitializeBeforeTickZero: Bool = false
    /// Re-evaluation: OnInitialize's `validate` threw on the recorded inputs (#593), set once,
    /// naming the handler and the error. The record holds an initialize entry only when the live
    /// `validate` passed, so the replay contradicts it: `ReevaluationEngine.verifyInitialize`
    /// reports `.failed`. Nothing was written, as live.
    var replayedInitializeRefusal: String?
    /// Re-evaluation: where the recorded failure ended its turn among its inputs
    /// (`LandFailurePosition.endsInputs`): the tick (a tick land's tick handler is skipped and
    /// its events dropped) or, tickless, the pass whose events are dropped. Replay doesn't end
    /// the land (`failLand` returns early), so it ends that work by this instead.
    var replayFailureEnd: ReplayFailureEnd?
    /// Re-evaluation: the record is 3.4 or later, so every tickless pass carries its ordinal.
    var replayRecordsPassOrdinals: Bool = false
    /// Re-evaluation: the record is 3.5 or later, so its passes and tick frames list the inputs
    /// refused live (`rejected`, #586), and a missing list means none was.
    var replayRecordsRejected: Bool = false
    /// Re-evaluation: the inputs refused since the last `takeReplayRejected()`, in apply order.
    var replayRejected: [Int64] = []
    /// Re-evaluation: why each replayed tick's record can't be reproduced: its passes don't match
    /// its inputs (`replayRecordedPasses`), or it holds a server input the land doesn't declare.
    var recordedPassMismatches: [Int64: String] = [:]
}

// MARK: - The keeper's nested types the model holds (were private to `LandKeeper.swift`)

/// The tick and sync loops' schedule on the core's clock (#762, F6d). Fixed rate with skip: a
/// missed tick or sync is dropped, never run late.
@PlainData
struct LoopSchedule: Equatable, Sendable {
    /// `LandOps.tickLoopInterval`: nil on a land with no tick handler.
    let tickInterval: Duration?
    /// `LandOps.syncLoopInterval`.
    let syncInterval: Duration?
    /// The next tick's instant; nil while a loop tick is in flight, or with no tick loop.
    var nextTick: TurnInstant?
    /// The next sync's instant; nil with no sync loop.
    var nextSync: TurnInstant?
    /// The loop tick in flight: from its fire until its end re-arms the next one.
    var tickInFlight: LoopTickInFlight?
}

/// A loop tick in flight (F6d): the instant it was scheduled for, and its tick id once
/// `tickStart` gave one. Only the end of the tick it names re-arms the schedule, so the end of a
/// tick from before a restart changes nothing (ticks can overlap).
@PlainData
struct LoopTickInFlight: Equatable, Sendable {
    var tickId: Int64?
    let scheduled: TurnInstant
}

/// A sync folded into the next tick, on the core's clock: the deadline it had, and whether it
/// was already overdue (`PendingFold`, the keeper's type, on the continuous clock).
@PlainData
struct LoopFold: Equatable, Sendable {
    let deadline: TurnInstant
    let overdueAtFold: Bool
}

/// A player's entry in the land (was `InternalPlayerSession`), without its services: those are
/// references, so they live in the keeper's `playerServices`, keyed by this entry's generation.
@PlainData
struct KeeperPlayerEntry: Sendable {
    var clientID: ClientID?
    var lastSessionID: SessionID?
    /// This entry's generation, new on every insert (`KeeperModel.entryGenerations`). Client and
    /// session IDs can repeat across joins of the same player, so work that awaits after
    /// reading the entry compares this instead: a join whose resolvers end after the land started
    /// draining removes only its own entry, and an action is delivered only to the entry it was
    /// sent to (`LandKeeper.deliverResolvedAction`).
    var generation: Epoch = Epoch(rawValue: 0)
    // PlayerSession info (from join request)
    var deviceID: String?
    var isGuest: Bool
    var metadata: [String: String]
    /// The router's attempt number of the join that inserted this entry, nil for a join no router
    /// numbered (#548): an older attempt's intake is refused against it (`joinIntake`).
    var routerAttempt: UInt64?
    /// The adapter's name of the attempt that inserted this entry (#546 1b-3), nil for a join
    /// that carried none: an end that doesn't know the generation matches it.
    var attemptID: KeeperAttemptID?

    init(deviceID: String? = nil, isGuest: Bool = false, metadata: [String: String] = [:]) {
        clientID = nil
        lastSessionID = nil
        self.deviceID = deviceID
        self.isGuest = isGuest
        self.metadata = metadata
    }
}

/// The keeper's sync binding as a generation: each bind or rebind issues a new ticket, and a
/// ticket from an earlier binding is never current again (also after A → B → A).
@PlainData
struct KeeperSyncBinding: Sendable {
    private var table: GenerationTable<SyncBindingKey> = GenerationTable<SyncBindingKey>()
    private(set) var current: SyncTurnTicket

    init() { current = table.issue(.binding) }

    mutating func rebind() { current = table.issue(.binding) }

    func isCurrent(_ ticket: SyncTurnTicket) -> Bool { table.isCurrent(ticket) }
}

/// What an action captured at intake about its sender, checked when its resolvers' result
/// is delivered (`LandKeeper.deliverResolvedAction`).
@PlainData
struct KeeperActionTicket: Sendable {
    /// The sender's entry generation at intake; `nil` when the player had no entry (direct
    /// callers that send before or without a join) or the sender is exempt (the system
    /// player or client).
    let entryGeneration: Epoch?
}

/// An action whose resolvers run in their own task, keyed by its sequence: the part the
/// model keeps (#700 K1b-2). The task, the abandonment and the caller's cancellation flag are
/// in the keeper's `actionJobTasks`. Generic because `item` is a type nested in the generic
/// keeper.
@PlainData
struct KeeperActionJob: Sendable {
    /// The action as taken in; its resolver outputs are filled in at delivery.
    let item: KeeperPendingActionItem
    let ticket: KeeperActionTicket
    let input: String
    /// The completion ran; the job stays registered only while its abandoned resolvers run.
    var completed: Bool = false
    /// Cancelled by the keeper (the sender's entry ended, or the land is draining): its slot
    /// already holds the delivery checks' rejection, and its completion only removes it.
    var cancelledByKeeper: Bool = false
}

/// The outcome of a job, kept from `submitAction` until `awaitActionResult` reads it. It's
/// created in the intake's segment, so a reader that arrives after the completion still finds
/// it. A failure is held by its ID in the keeper's failure table.
@PlainData
struct KeeperActionSlot: Sendable {
    var result: InputResult?
}

/// The keeper's sequence counter: one number per input and per emitted event, in order.
@PlainData
struct KeeperSequenceCounter: Sendable, Equatable {
    var next: Int64 = 0
    /// Re-evaluation only: a take past `Int64.max` stops the replay instead of the process (#741).
    /// A live counter starts at 0 and traps first, so the live path keeps the plain increment.
    var checksOverflow: Bool = false
    /// Set by the first take that found no number left; read at the run's step boundaries.
    var exhausted: Bool = false

    mutating func take() -> Int64 {
        let s = next
        guard checksOverflow else {
            next += 1
            return s
        }
        let (following, overflow) = s.addingReportingOverflow(1)
        if overflow {
            // The counter stays at Int64.max and the number repeats: the run ends at its next
            // step boundary (`replaySequenceExhausted()`), and what it computed meanwhile is dropped.
            exhausted = true
        } else {
            next = following
        }
        return s
    }
}

/// A turn machine is `Sendable` (`TurnMachine`); its conformance has to be declared beside the
/// model (#700 K2-1). Every stored field is plain data.
extension KeeperModel: Sendable {}

@PlainData
/// The destroy drain's phase on the core (K2-2 commit 1b; since F5c the drain flow's phases).
enum DrainPhase: Equatable, Sendable {
    case notStarted
    /// A tick was in flight at `.drainStart`: its `.tickRecordTaken` begins the teardown.
    case waitingForTick
    /// The drain flow runs (F5a): the teardown instance, from its begin to its end.
    case flow
    case finished
}

/// The stop's phase on the core (K2-2 commit 1b, plan §11.1, §13.3).
@PlainData
enum StopPhase: Equatable, Sendable {
    case notStarted
    /// A tick land: `shutdownRequested` is set; `endTick` resumes the stop once no tick is in
    /// flight.
    case waitingForTick
    /// A tickless land: the shutdown item is queued; its input turn's step resumes the stop.
    case awaitingShutdownTurn
    /// A tick land's shutdown turn record is with the recorder.
    case recording
    /// The drain runs (or one already running is joined); its end (`drainEnded`) answers the callers.
    case draining
    /// The stop's flight returned (its drain finished, or it found players and ran none): a
    /// later stop is answered at once, as the keeper's finished `SingleFlight` returns.
    case ended
}

/// The initialization's flow, one case per await between its segments (K2-2 commit 1a). The
/// legacy re-evaluation path (#612) is a phase of its own, which a core never enters.
@PlainData
enum InitializationPhase: Equatable, Sendable {
    /// `initializeBegin` hasn't run.
    case notStarted
    /// A re-evaluation keeper's replay of the initialization (the keeper's own path, #612).
    case replaying
    /// A live keeper's initialization flow runs (F6c-2): where it is, is the instance's link
    /// (`initializationInstance`), and whether OnInitialize applied is
    /// `initializationAppliedInFlight`.
    case inFlight
    /// A re-evaluation keeper's owner configures the loops, then the initialization is done
    /// (the keeper's own path until #612; a live keeper stays `.inFlight`).
    case startingLoops
    /// Done: the land is open.
    case done
    /// Failed: the failure is held (`initializationFailure`) and the teardown staged.
    case failed
    /// A drain began before OnInitialize applied (before or during its resolvers): OnInitialize
    /// is dropped and the failure held, with no teardown of its own (#952, #955).
    case abandonedByDrain

    var isOver: Bool {
        switch self {
        case .done, .failed, .abandonedByDrain: true
        case .notStarted, .replaying, .inFlight, .startingLoops: false
        }
    }

    /// The phases that say OnInitialize applied (or the land has none) by themselves: a
    /// re-evaluation keeper's after its replay, and any done initialization. A live keeper's
    /// in-flight half is `KeeperModel.initializationAppliedInFlight` (F6c-2, plan D1).
    var applied: Bool {
        switch self {
        case .startingLoops, .done: true
        case .notStarted, .replaying, .inFlight, .failed, .abandonedByDrain: false
        }
    }
}

/// How a debug freeze's drain ended (#730): what `LandKeeper.debugDrain(generation:timeout:)`
/// returns and the core's `.freeze` reply carries.
package enum DebugDrainOutcome: Sendable, Equatable {
    /// The in-flight work finished with the caller's generation in effect.
    case drained
    /// The caller's deadline passed with work still in flight.
    case timedOut
    /// The caller's generation is no longer the freeze in effect (resumed or replaced).
    case released
    /// The land failed (its failure), is draining, or a forced shutdown has committed to stop it
    /// (nil).
    case closed(LandFailure?)
}

/// A parked keeper drain caller (#730): its generation (nil for a test waiter) and its
/// continuation, resumed with the outcome its resolver decided.
struct DebugDrainWaiter {
    let generation: UInt64?
    let continuation: CheckedContinuation<DebugDrainOutcome?, Never>
}

/// The land's end as a drain's answer reads it (#730): its failure and its drain flag. On the
/// core, read from the side store by the step frame and passed in, as no model step reaches it.
struct DebugDrainLandEnd: Sendable {
    let failure: LandFailure?
    let draining: Bool
}

extension KeeperModel {
    /// The answer to a drain caller whose wait ended as `base`, on both paths: closed comes
    /// first, so a land that ends while a drain waits names that, not a timeout or a release.
    /// `failure` and `draining` are the land's, read in the answering segment. The stop is keyed
    /// by its commitment (`shutdownRequested`), not by the generation it ended, so a freeze that
    /// arrives in the stop's window before the drain flag, and a superseded generation parked
    /// when the stop ends the active one, answer closed on both paths (Review on #987, MF2).
    ///
    /// A failed initialization closes too (`initializationFailure`): the keeper stages its
    /// teardown in a task, so the drain flag can come after the failing segment (Review r1 on
    /// #987).
    ///
    /// A failure or a drain flag doesn't wake a parked caller: it is answered when its work ends,
    /// its generation is released, or its deadline passes, and the answer is then `.closed`.
    func debugDrainOutcome(_ base: DebugDrainOutcome, failure: LandFailure?, draining: Bool) -> DebugDrainOutcome {
        debugDrainClosed(failure: failure, draining: draining) ?? base
    }

    /// `.closed(failure)` once the land is closing for a drain, else nil. A drain is refused with
    /// it at admission, before it freezes, installs its generation or parks: a closing land is
    /// never frozen again, so a resume can't put held inputs back ahead of the stop (Review r1
    /// on #987, MF).
    func debugDrainClosed(failure: LandFailure?, draining: Bool) -> DebugDrainOutcome? {
        failure != nil || draining || shutdownRequested || initializationFailure != nil ? .closed(failure) : nil
    }

    /// Resumes every parked keeper drain caller with the outcome `base` decides for its
    /// generation, through the closed-first rule, in the resolving segment; a test waiter gets
    /// nil. The table is emptied.
    func resumeDebugDrainWaiters(_ side: inout KeeperTurnSide, _ base: (UInt64) -> DebugDrainOutcome) {
        let waiters = side.debugDrainWaiters
        side.debugDrainWaiters.removeAll()
        let (failure, draining) = (side.failure, side.isDraining)
        for waiter in waiters.values {
            waiter.continuation.resume(returning: waiter.generation.map { debugDrainOutcome(base($0), failure: failure, draining: draining) })
        }
    }
}
