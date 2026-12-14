// Sources/SwiftStateTree/Runtime/KeeperSideStore.swift
//
// Where a core-driven keeper keeps its turn side between steps (#700 K2-1, plan
// `Notes/plans/2026-11-25-k2-cut-over-onto-the-turn-core.md` §4.5). Part of `KeeperTurnSide`
// outlives a step: the failure table, the waiters, the pending follow-up sync turn, the destroy
// ticket, the per-player services, the test waiters and the attached transport. A core step gets
// only the model, the turn and the input, so a side built fresh in each step would lose them.
// Until K2-2 moves each field to its home (replies, outputs, the binding token, the behavior),
// the core reaches the side through this box, which the behavior carries.
//
// This is a stated exception to the behavior's advice (values and functions), as the re-entry
// sentinel is. It is bounded the same way: one box per core, used on that core's executor only,
// and borrowed by one step at a time, for one body call.

import Foundation

/// A core's turn side, borrowed `inout` by each step's body call (`withSide`), as the keeper's
/// `withTurn` borrows its stored `turnSide`.
///
/// Confinement is checked, not only stated: `withSide` asserts that it runs on the owner's
/// executor before the borrow. That is why the class can be `@unchecked Sendable` with no lock:
/// it travels in the `Sendable` behavior, but is read and written only on one executor.
final class KeeperSideStore: @unchecked Sendable {
    private var side: KeeperTurnSide
    /// The actor that owns the core this box serves, set once, right after the owner's init.
    /// Weak: the owner holds the core, which holds the behavior, which holds this box.
    private weak var owner: (any Actor)?
    /// Whether a step holds the borrow; a nested borrow is a bug.
    private var borrowed = false

    /// Whether an output for `.land` before the owner started that key stops a debug build;
    /// the test that pins the counted drop turns it off.
    var assertsOnUnstartedLandKey = true
    /// Whether the keeper that owns this core has been released (`LiveLandTurnsOwnerBox`), set
    /// once by the core's init: the loops' fire reads it and ends them (F6d). Nil: never released.
    var ownerReleased: (@Sendable () -> Bool)?

    /// A box for one core. `side` is the core's own fresh side, never the keeper's `turnSide`.
    init(side: KeeperTurnSide) {
        var side = side
        side.coreInputReplies.onCore = true
        self.side = side
        abandonmentCounter = side.sharedAbandonmentCounter
        attachedGate = side.sharedAttachedGate
        boundRequester = side.sharedBoundRequester
        drainFlag = side.sharedDrainFlag
    }

    /// The side's abandoned-resolver counter, a `let` reference: readable before `bind(to:)`
    /// and off the owner's executor, for the core's resolver effects (`LiveLandTurns.perform`).
    let abandonmentCounter: LandAbandonmentCounter
    /// The side's gate boxes and drain flag, the same references the side holds: what a facade
    /// entry refused during a step reads (K2-2 commit 4d-1, plan §14.2), with no borrow. Each is
    /// a `let` of the side, and the side is never replaced in the box, so the two stay one box.
    /// Read and written on the owner's executor only.
    let attachedGate: KeeperAttachedGate
    let boundRequester: KeeperBoundRequester
    let drainFlag: KeeperDrainFlag
    /// The model's public debug reads (and the sync binding) as of the last core step's end: what
    /// `isDebugFrozen` and `debugLastCommittedTickId` answer while a step runs, when the core
    /// can't be read (Review r4 on #1004). Owner's executor only.
    let debugMirror = KeeperDebugMirror()
    /// The released stand-in once the drain finished, readable with no borrow: the late-call
    /// count is read even from a port's callback during a step, as the keeper's read touches no
    /// model (Review r1 on #1063, nit). Owner's executor only.
    let releasedStandIn = KeeperReleasedStandInBox()
    /// Tests only: hooks a core step calls, readable with no borrow (a machine stepped without
    /// an owner, as the differential's, calls them too). Owner's executor only.
    let testHooks = KeeperStoreTestHooks()

    /// Binds the box to the actor whose executor runs the core's steps. Once.
    func bind(to owner: any Actor) {
        precondition(self.owner == nil, "KeeperSideStore: bound twice")
        self.owner = owner
    }

    /// Stops unless the caller runs on the owner's executor. A core step calls it once at its
    /// entry (`KeeperModel.step`), so where the step runs is a property of the frame, not an
    /// assumption about the core's adopter; `withSide` checks it again per borrow.
    func preconditionOnOwner() {
        guard let owner else { preconditionFailure("KeeperSideStore: used before bind(to:)") }
        owner.preconditionIsolated("KeeperSideStore: a core step off its owner's executor")
    }

    /// The owner's deinit (#700 4d-5): cancels the armed empty-room timer, whose sleeping task
    /// holds its ticket. Nothing holds the owner then, so no step can run, and the side is read
    /// without the executor check.
    func cancelDestroyTimerAtRelease() {
        side.destroyTicket?.cancel()
    }

    /// Runs `body` with the side borrowed `inout`. Only on the owner's executor, and never
    /// nested: the borrow ends when `body` returns, and `body` can't keep it.
    func withSide<R>(_ body: (inout KeeperTurnSide) throws -> R) rethrows -> R {
        guard let owner else { preconditionFailure("KeeperSideStore: used before bind(to:)") }
        owner.preconditionIsolated("KeeperSideStore: a side borrowed off its core's executor")
        precondition(!borrowed, "KeeperSideStore: a nested borrow")
        borrowed = true
        defer { borrowed = false }
        return try body(&side)
    }
}

/// What #700 K2-1's differential compares from a model and its side: a copy of the model, the
/// action tables' violations, and the side's per-player service generations.
struct KeeperDifferentialRead: Sendable {
    let model: KeeperModel
    let violations: [String]
    let serviceGenerations: [PlayerID: UInt64]
    let coreWaitsLeft: Int
    /// Whether the destroy slot holds a ticket, and the last issued ticket (tests only).
    let holdsDestroyTicket: Bool
    let lastDestroyTicket: DestroyTicket?
    /// The drain flag's failure, when the land failed.
    let failure: LandFailure?
    /// The events still in the side's collector (a keeper's tick flushes its own), and the
    /// lease's count of outputs that found nothing lent.
    let collectedEventSequences: [Int64]
    let unlentCount: Int
    /// The side's failure table's IDs, the drain flag, the transport-failure mailbox and the
    /// pending follow-up sync turn (Review round 1 on #938: state a diverging core could change).
    let failureIDs: [String]
    let isDraining: Bool
    let mailboxFailure: LandFailure?
    let pendingSyncTurnAfterTurn: String
    /// Whether OnInitialize's resolving (with its #955 cancel) is parked in the initialization
    /// flow's box: only while its resolvers run (F6c-2).
    let holdsInitializeResolversTask: Bool
    /// Nothing is parked in the initialization flow's box (F6c-2).
    let initializationParkedIsEmpty: Bool
    /// The attached transport's type name ("-" with none), and a core's stored binding (K2-2
    /// commit 3a; always false on the keeper's side, which asks the port).
    let attachedTransport: String
    let attachedSyncsInTurn: Bool

    /// `barrier` is the core's barrier as the harness reads it (`TurnCore.barrierKeysForTesting`):
    /// every waiter, and the parked `.test` and `.actionJobs` waits among them. The actor's own read
    /// has no barrier.
    init(model: KeeperModel, side: KeeperTurnSide, barrier: (waiters: Int, tests: Int, actionJobs: Int) = (0, 0, 0),
         initialization: KeeperInitializationFlowBox? = nil) {
        self.model = model
        attachedTransport = side.attachedTransport.map { String(describing: type(of: $0)) } ?? "-"
        attachedSyncsInTurn = side.attachedSyncsInTurn
        violations = model.actionTableViolations(side)
        serviceGenerations = side.playerServices.mapValues(\.generation.rawValue)
        // Every core table a step can leave a caller or an effect in: the input-turn waits, the
        // dropped ones, the job slots' waits and ready replies, the job lane, the held intakes,
        // and the model's barrier waits (the freeze's and the initialization's: Review on #966;
        // the stop's two lists: Review r2 on #969; `waitUntilDrained`'s, 4d-4; the in-flight work
        // and input-drain idle waits: Review r3 on #1074). Waits that moved onto the core's barrier
        // (#953) are counted there, so the barrier's count is added (Review on #1100): a caller
        // left parked on `.tick`, `.drained` or the rest shows here, not only in `expectClean`.
        // The two gate counters count waits the barrier already holds, so they aren't added
        // (#1105): each one's distance from its barrier count is. A counter left high, or driven
        // below its count, shows here, and the signed counters can't cancel a leaked waiter.
        let replies = side.coreInputReplies
        coreWaitsLeft = replies.waits.count + replies.dropped.count + replies.slots.waits.count + replies.slots.ready.count
            + replies.jobStarts.count + replies.jobReleases.count + replies.heldWhileFrozen.count
            + model.stopCallersAfterEnd.count
            + replies.syncFollowUps.count + replies.stagedSyncFollowUps.count
            + barrier.waiters
            + abs(model.testWaitsParked - barrier.tests) + abs(model.actionJobWaitsParked - barrier.actionJobs)
        holdsDestroyTicket = side.destroyTicket != nil
        lastDestroyTicket = side.lastDestroyTicketForTesting
        failure = side.failure
        collectedEventSequences = side.sharedCollector.emittedEvents.map(\.sequence)
        unlentCount = side.sharedSequenceLease.unlentCount
        failureIDs = side.failures.keys.map { "\($0)" }.sorted()
        isDraining = side.isDraining
        mailboxFailure = side.sharedNotedFailure.failure
        pendingSyncTurnAfterTurn = side.pendingSyncTurnAfterTurn.map { "\($0)" } ?? "-"
        holdsInitializeResolversTask = initialization?.holdsResolving ?? false
        initializationParkedIsEmpty = initialization?.isEmpty ?? true
    }
}

extension KeeperSideStore {
    /// The land's failure and drain flag, for a freeze answer's closed-first rule (#730).
    var debugDrainLandEnd: DebugDrainLandEnd {
        withSide { side in DebugDrainLandEnd(failure: side.failure, draining: side.isDraining) }
    }
}

/// Tests only (`KeeperSideStore.testHooks`). Written and read on the owner's executor only.
/// `KeeperSideStore.releasedStandIn`: set once, by the step that finishes the drain.
final class KeeperReleasedStandInBox: @unchecked Sendable {
    var transport: ReleasedLandTransport?
}

final class KeeperStoreTestHooks: @unchecked Sendable {
    /// The clock a loop's sync step reads after its sync handler (`.syncDue` with no `now`), when
    /// set: lets a case tell a read before the handler from one after it (Review r1 on #1074, L4).
    var syncNowForTesting: (@Sendable () -> ContinuousClock.Instant)?
    /// A `waitForInputDrainIdleForTesting` caller parked in the core barrier (Review r2 on #1074).
    var inputDrainIdleWaitParked: (@Sendable () -> Void)?
    /// The callers that parked on a running initialization, and on a freeze's drain, since the
    /// start (`KeeperWaitCount`, `.awaitTest(.waitCount)`). Counters on the core's executor only; kept
    /// out of the model, so the differential's digest doesn't see a count the actor path never
    /// keeps (Review r1 on #1074).
    var initializationArrivals = 0
    var freezeArrivals = 0
    /// Called in the step that parks a `waitUntilDrained` caller on the drain's end, so a case
    /// can tell a waiter the core holds from one that returned without reaching it.
    var awaitDrainedParked: (@Sendable () -> Void)?
    /// The `.joinCallerCancelled` scan, after it read the callers' flags, before it wakes them.
    var joinCallerCancelledScanned: (@Sendable () -> Void)?
    /// Called in the step that ends the drain on the host (`drainEnded`).
    var drainEnded: (@Sendable () -> Void)?
    /// A `stepTickOnce` caller parked in the core barrier `ticks` (Review r1 on #1063, MF1).
    var tickWaitParked: (@Sendable () -> Void)?
    /// Called in the step where the schedule's in-flight loop tick ends (`finishLoopTick`): a
    /// recorded tick's `.tickRecordTaken`, an unrecorded one's `.loopTickEnded`. A row that
    /// steps the clock waits for it before the next instant (F6d n1).
    var loopTickEnded: (@Sendable () -> Void)?
    /// A `waitForActionJobs` caller parked in the core barrier `actionJobs` (Review r1 on #1063).
    var actionJobsWaitParked: (@Sendable () -> Void)?
    /// A requested-sync-work caller parked in the core's barrier (Review r1 on #1063).
    var syncWorkWaitParked: (@Sendable () -> Void)?
    /// A `waitForInFlightWorkForTesting` caller parked in the core (Review r1 on #1074, MF2).
    var inFlightWorkWaitParked: (@Sendable () -> Void)?
    /// A waiter-count test wait (`.awaitTest(.waitCount)`) parked in the core's barrier.
    var waitCountWaitParked: (@Sendable () -> Void)?
    /// Called at the end of every core step with the model's sub-models and their broken
    /// invariants (#1382). Nil in production: the step then reads nothing.
    var subModelReport: (@Sendable (KeeperSubModelReport) -> Void)?
    /// The per-kind witness of the test waits (#953 §6): parks, and exits (released, withdrawn
    /// or ended), since the start. Tests read these, never the current waiters.
    var testWaitParks: [KeeperTestWaitKind: Int] = [:]
    var testWaitExits: [KeeperTestWaitKind: Int] = [:]
    /// Steps that passed `answerTestWaits`' gate and scanned the barrier (#953 §4): flat once no
    /// test wait is parked, so a gate left high shows here.
    var testWaitReleaseScans = 0
    /// The generations of the freeze callers each bulk release answered, in answer order
    /// (`releaseFreezeWaits`, #953 S-2): generation first, then arrival. Nil until a test installs
    /// it (`[]`), so a land frozen and resumed again and again keeps no history (Review on #1100).
    var freezeReleaseGenerations: [UInt64]?
    /// The plain waits' exit witness, by `KeeperBarrierKey.witnessKind` (#953 §6, Review on #1100
    /// MF-2): the callers an explicit release answered (`releasePlainWaits`, `endCore`'s included)
    /// and the ones the barrier's `.ended` backstop answered (`handleWaitEnded`). Tests read these
    /// to tell the two apart: both answer an ended core's caller the same.
    var plainWaitReleases: [String: Int] = [:]
    var plainWaitBackstops: [String: Int] = [:]
    /// `waitForDrainTaskForTesting` about to await the core's failure teardown task (Review r2 on
    /// #1063): a wait that returns without awaiting it never calls this.
    var teardownWaitParked: (@Sendable () -> Void)?
}

/// The model's public debug reads, copied at each core step's end (`KeeperSideStore.debugMirror`).
/// Written and read on the owner's executor only.
final class KeeperDebugMirror: @unchecked Sendable {
    var debugFrozen = false
    var lastCommittedTickId: Int64 = -1
    /// Whether the attached transport syncs in turn (the stored binding), for the adapter's
    /// `recordsSyncStream` read during a step (4d-5 step 3b).
    var syncsInTurn = false
}
