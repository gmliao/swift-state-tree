// The keeper's model as a turn machine (#700 K2-1, plan
// `Notes/plans/2026-11-25-k2-cut-over-onto-the-turn-core.md` §4). Not wired: the keeper doesn't
// drive a core yet (K2-2). K2-1's differential drives a test core with it and compares the result
// with the keeper's own path, through the very bodies and segments both call.

import Foundation
import SwiftStateTurns

/// The keys the machine's work belongs to (plan §4.1). The ids are today's: an entry is named by
/// its player and its generation (the `Epoch` in `entryGenerations`).
@TurnKey
enum KeeperKey: Hashable, Sendable {
    case land
    case initialization
    case entry(PlayerID, Epoch)
    /// A flow instance's key (#954): the engine starts and ends it with the instance.
    case flow(FlowInstanceID)
}

/// What a caller waits on in the core's barrier (#953, `Turn.wait`).
@TurnKey
enum KeeperBarrierKey: Hashable, Sendable {
    /// The end of `player`'s leave in flight of the entry `generation` (#943): released by the
    /// step that ends it, the leave's own (`endLeaveInFlight`) or the drain's start
    /// (`endAllLeavesInFlight`), by the release at the step's end (the barrier plan's §4).
    case leaveEnd(PlayerID, generation: Epoch)
    /// A test's wait (`.awaitTest`, #953 W4): one namespace for every test-only wait, so no
    /// production key or model field carries one. Released where each kind was answered before
    /// (`answerTestWaits`); a cancelled caller is withdrawn by the core and leaves no entry.
    case test(KeeperTestWait)
    /// The initialization's waiters (`.awaitInitialized`, #953 step 2): released when it ends
    /// (`answerInitializationWaits`) with its answer.
    case initialized
    /// `waitUntilDrained`'s callers and the empty-room timer's firing that started or found a
    /// drain (#953 step 2): released by `.drainFinished`'s step.
    case drainEnded
    /// `stepTickOnce`'s callers (#953 step 2), by the tick's ID: answered once the tick's in-flight
    /// work ended, as the keeper's `runTick` returns. On a tick land that is the tick's
    /// `.tickRecordTaken` (`runTick` returns after `submitTurnRecord`); on a tickless land (`nil`)
    /// the end of the input drain the tick started (`runTick` awaits `runInputDrain`).
    case tick(Int64?)
    /// A stop's callers (a `.shutdown`, and a second one that joins it, #953 step 3): released
    /// by the stop's end (`answerStopCallers`), the drain's or the record's. At the core's end
    /// they move to `stopCallersAfterEnd` while the stop keeps them (§3.1), else are answered.
    case drained
    /// Stops that arrived before the initialization ended (`forceShutdown`'s
    /// `ensureInitialized`, #953 W2): released at its end (`beginStopAfterInitialization`), each
    /// then admitted and waited again on `.drained` in the same step. Never answered by a drain
    /// that ends before it (Review r1 on #969, MF4: a land failure's drain during OnInitialize's
    /// resolvers).
    case stopAfterInitialization
    /// `waitForActionJobs`' callers (`.awaitActionJobs`, #953 W3), keyed by the newest job in
    /// the table when the caller arrived: released by the first step after which no job at or
    /// below `through` is left, or by the core's end (4d-5 PR B, B2). A job that starts later
    /// has a larger sequence (the intake takes it and inserts the job in one segment), so it
    /// doesn't hold the caller.
    case actionJobs(through: Int64)
    /// A freeze's callers (`.freeze`, #953 W7), each with its own timeout (the barrier's), as
    /// `debugFreeze` gives each call its own deadline (Review on #948). The payload holds the
    /// generation: released at work 0 (`.drained` for the active one, `.released` for older
    /// ones), by the resume and the stop (`.released`), or by its timeout (`.timedOut`, or
    /// `.released` once a newer one replaced it); closed first throughout.
    case freeze

    /// The kind's name in the plain waits' exit witness (#953 §6, Review on #1100 MF-2).
    var witnessKind: String {
        switch self {
        case .leaveEnd: "leaveEnd"
        case .test: "test"
        case .initialized: "initialized"
        case .drainEnded: "drainEnded"
        case .tick: "tick"
        case .drained: "drained"
        case .stopAfterInitialization: "stopAfterInitialization"
        case .actionJobs: "actionJobs"
        case .freeze: "freeze"
        }
    }
}

/// The test-only waits (`.awaitTest`, #953 W4). Each is answered once its condition holds, at
/// once when it already does or the core ended.
@TurnKey
enum KeeperTestWait: Hashable, Sendable {
    /// Once no work is in flight (`debugInFlightWork == 0`): `waitForInFlightWorkForTesting`.
    case inFlightWorkIdle
    /// Once no input drain is scheduled or running (`inputDrainScheduled`):
    /// `waitForInputDrainIdleForTesting`.
    case inputDrainIdle
    /// Once the requested sync work is at most `atMost`: `waitForRequestedSyncTurnsForTesting`
    /// (also the adapter's `waitForBackgroundSyncsForTesting`). A level, not a crossing (Review
    /// r3 on #1063): a count that falls and rises inside one step answers nobody.
    case requestedSyncWork(atMost: Int)
    /// Once `KeeperWaitCount`'s count is at least `atLeast`; `.initialization` also when the
    /// initialization has ended (Review r1 on #1074).
    case waitCount(KeeperWaitCount, atLeast: Int)
    /// A test harness's settle (#1136): once the joins it began have arrived, no input drain is
    /// scheduled, no sync work is requested, and every untracked effect in flight is a resolver
    /// run parked on a harness hold. Answered `.settle`: settled, or ended when the core ended.
    case settled(joinsBegun: Int)
    /// A test harness's note (#1136), which never waits: it changes a count the settle reads, in
    /// a step, so the settle is re-checked at that step's end.
    case harnessNote(KeeperHarnessNote)

    var kind: KeeperTestWaitKind {
        switch self {
        case .inFlightWorkIdle: .inFlightWorkIdle
        case .inputDrainIdle: .inputDrainIdle
        case .requestedSyncWork: .requestedSyncWork
        case .waitCount: .waitCount
        case .settled, .harnessNote: .settled
        }
    }
}

/// What a test harness tells the keeper in a step of its own (`KeeperTestWait.harnessNote`).
@TurnKey
enum KeeperHarnessNote: Hashable, Sendable {
    /// Resolver runs that parked on a harness hold (positive) or were released from one.
    case heldRuns(Int)
    /// A join that returned without its input being taken: it arrived and ended.
    case joinNotTaken
}

/// How a test harness's settle wait ended (`KeeperTestWait.settled`).
package enum KeeperSettleOutcome: Sendable, Equatable {
    /// Nothing can run without the test.
    case settled
    /// The land's core ended.
    case ended
    /// The land is frozen (`debugFreeze`): it holds its intakes and steps no tick until a resume
    /// (a freeze's timeout answers its caller and leaves the land frozen). A harness has no
    /// resume, so it doesn't drive one.
    case frozen
    /// The caller's bound ran out first (the facade's answer; the core never gives it).
    case hung
}

/// A `KeeperTestWait`'s case, without its bound: what `answerTestWaits` releases at each of its
/// call sites, and the per-kind witness's key.
enum KeeperTestWaitKind: Hashable, Sendable {
    case inFlightWorkIdle, inputDrainIdle, requestedSyncWork, waitCount, settled
}

/// The waiter counts a test can wait for (`.awaitWaitCount`), each the core's twin of a keeper
/// test hook (Review r1 on #1074).
@TurnKey
enum KeeperWaitCount: Hashable, Sendable {
    /// Calls that parked on a running initialization, since the start
    /// (`waitForInitializationWaitersForTesting`).
    case initialization
    /// Freeze callers that parked on a drain wait, since the start
    /// (`waitUntilFreezeRegistrationsForTesting`).
    case freezeRegistrations
    /// Joins waiting now on `player`'s leave in flight (`waitForLeaveEndWaitersForTesting`).
    case leaveEnd(PlayerID)
    /// Join input turns waiting now in the pending inputs (`KeeperTestPort.waitForJoinsAwaitingTick`):
    /// on a tick land a join's resolved input turn waits there for the next tick's apply (#954
    /// 5c). A runner that can't settle the land (it holds another input's resolver) learns that
    /// the join's tick is due.
    case joinsAwaitingTick
}

/// What a waiting caller holds; it comes back once, released or ended.
enum KeeperBarrierPayload: Sendable {
    /// A join waiting for a leave in flight: J2c runs with it when the leave ends.
    case joinAfterLeave(KeeperJoinDecided, leavingGeneration: Epoch)
    /// A freeze caller's generation (`.freeze`).
    case freeze(generation: UInt64)
    /// A caller with nothing to carry (#953 W5): the test waits, and the waits its key says all
    /// of (`.initialized`, `.drainEnded`, `.tick`).
    case plain
}

/// Who an entry speaks for: the three identities every player entry takes, and the membership
/// the transport admitted the sender under (#1055), which the intake checks. It rides the
/// input, so a held intake (the freeze's barrier) keeps it until its step runs.
struct KeeperCaller: Sendable {
    let playerID: PlayerID
    let clientID: ClientID
    let sessionID: SessionID?
    let ticket: SenderTicket
}

/// The entries that `send` or `sendAndWait`, and the results that come back from `run`
/// (plan §4.1). A result input carries what its segment needs to resume and the ticket captured
/// when its request went out, which the step checks against the current state first.
enum KeeperInput: Sendable {
    // Entries.
    /// `cancelled`: the caller's task's cancellation, read by the sender (a core step runs on
    /// the core's driver task, so it can't read the caller's; Review on #948, as #944 did).
    /// `cancellation`: the set-once flag the caller's `onCancel` sets, synchronously, once it is
    /// cancelled after the send; the intake's step reads it where the keeper reads
    /// `Task.isCancelled`, after the freeze's barrier (#948 round 3, as `awaitActionResult`'s
    /// `box.callerCancelled`).
    /// `enforcingLimits`: the entry's choice, as `.admitAction`'s (`submitAction` enforces the
    /// job caps, `handleActionEnvelope` doesn't; Review on #1004).
    case action(ActionEnvelope, KeeperCaller, cancelled: Bool = false, cancellation: ActionJobCallerCancellation? = nil, enforcingLimits: Bool = true)
    case clientEvent(AnyClientEvent, KeeperCaller)
    /// A join. Its admission reads the stored binding at the `.admit` stage (K2-2 commit 3b).
    case join(KeeperJoinCall)
    case leave(KeeperCaller)
    /// The tick driver's input. The fold and its start instant are the two arguments
    /// `runTickTurn` takes from the actor today; the start is read only for a fold.
    /// A tick is due. Its step reads the stored binding (`KeeperTurnSide.syncsInTurn`, K2-2
    /// commit 3a) at its own point, as `runTick` reads the keeper's transport at its turn.
    /// `epoch`: the `loopEpoch` the owner's loop Task captured (plan §13.1); one that isn't
    /// current is a no-op. Nil: a driver without loops (the tests' `drive`), never stale.
    case tickDue(fold: PendingFold?, foldStart: ContinuousClock.Instant?, epoch: UInt64? = nil)
    /// The sync loop is due, with the driver's reads made outside the step, as `runSync` makes
    /// them: the tick loop's next deadline (nil without a tick loop) and whether a fold is already
    /// pending (the driver holds `pendingFold`); neither changes during the step's sync handler.
    /// `now` nil: the step reads the clock after the sync handler, as `runSync` does (Review r1
    /// on #1074, L4); a test passes a fixed reading. The binding is the stored one (see `.tickDue`).
    case syncDue(now: ContinuousClock.Instant?, tickDeadline: ContinuousClock.Instant?, foldPending: Bool, epoch: UInt64? = nil)
    case freeze(generation: UInt64, timeout: Duration)
    case resume(generation: UInt64)
    case shutdown
    case awaitInitialized
    /// The keeper's `waitUntilDrained` (K2-2 commit 4d-4): answered `.done` at once when no
    /// drain was requested or the drain finished, else by `.drainFinished`'s step, once the
    /// port's `onLandDestroyed` returned. It starts nothing. A `.control` input, so the closed
    /// intake of a draining land never refuses it.
    case awaitDrained
    /// The keeper's `waitForActionJobs` (4d-5 PR B, B2): answered `.done` once every action job
    /// registered when it arrived has left the job table (its completion delivered it, or it was
    /// released), at once when there is none. Observation only: it releases nothing. A `.control`
    /// input, as `.awaitDrained`: a draining land's closed intake never refuses it.
    case awaitActionJobs
    /// Tests only: ends the core as `.drainFinished`'s step does (`endCore`), on a land whose
    /// drain hasn't finished, for the barrier arms a drain can't reach (b6, b7: the drain's
    /// start ends every leave in flight first, `endAllLeavesInFlight`). A `.control` input.
    case endCoreForTesting
    /// A join's caller cancelled (MF2 on #1004): sent by the facade's `onCancel`, after it set
    /// the call's flag. It only wakes a join parked on its player's leave, which the flag then
    /// voids; every other pre-insert step reads the flag itself. A `.control` input.
    case joinCallerCancelled
    /// `submitSyncStream`'s drafts (the adapter's awaited callers: the `.legacyCycle` branch, the
    /// disconnect's clear). `outsideTurn`: the adapter's standalone registration and fallback
    /// admission, as the keeper's entry takes it (K2 §16 item 6).
    case syncStreamDraft([SyncStreamDraft], outsideTurn: Bool)

    // Results of `run`.
    /// A join's resolvers returned: the stage names the segment that resumes, with what it
    /// carries; `caller` is the join's. No ticket: the only check is the segments' own (the
    /// drain, and `appendOnJoin`'s on `capture.entryGeneration`), as on the keeper.
    case joinStepped(KeeperJoinStage, caller: InputID?, Result<[String: HeldResolverOutput], any Error>)
    /// A flow's input (#954): a parked instance's resume, its timer, or its request's result.
    case flowStep(KeeperFlowStep)
    /// A leave's OnLeave resolvers returned: L2 resumes with the capture L1 took, and the
    /// continuation says where the leave's answer goes. No ticket: L1 removed the entry, and L2
    /// re-reads only `isDraining`, as on the keeper.
    case leaveStepped(KeeperLeaveCapture, KeeperContinuation, Result<[String: HeldResolverOutput], any Error>)
    /// An action job's resolvers returned (`.actionJob`'s run): the worker's segment
    /// (`completeActionBody`) checks the job, its ticket and its caller's cancel, as on the keeper.
    case actionResolved(sequence: Int64, Result<[String: HeldResolverOutput], any Error>)
    /// A completed job's abandoned resolvers ended (`.actionJobRelease`'s run): the job leaves
    /// the caps, as the keeper's `releaseCompletedActionJob` does from the abandonment's `onEnded`.
    case actionJobReleased(sequence: Int64)
    /// A `sendAndWait` for the job's slot (`awaitActionResult`): the outcome at once when the
    /// slot holds it, or when the job fills it. The caller's cancel rides the job's box, which
    /// the waiting caller cancels itself (K2-2 plan, commit 0), not this input.
    case awaitActionResult(sequence: Int64)
    /// The initialization's driver (K2-2 commit 1a): the owner sends `.initialize` once `.land`
    /// is started; each later request comes back as one of these. `initializeResolved` carries
    /// what `initializeBegin` built for the resolvers (closures, a context: never the model's),
    /// their result, and the effect's task's cancellation, read where the resolvers ran.
    case initialize
    case initializeResolved(KeeperInitializeResolving, Result<LandContext, any Error>, initializationTaskCancelled: Bool)
    /// The initialize record was taken by the recorder.
    case initializeRecorded
    /// The owner configured its loops (`.startLoops`): the two flags it read.
    case initializeDone(tickLoopConfigured: Bool, syncLoopConfigured: Bool)
    /// The destroy drain (K2-2 commit 1b). `.drainStart`: the owner held the drain's start and
    /// cancelled its loops (M7); the step runs `drainBegin`. A destroy handler's resolvers
    /// returned, with the step `nextDestroyStep` built (closures, a context: never the model's).
    case drainStart
    case destroyHandlerResolved(KeeperDestroyHandlerStep, Result<LandContext, any Error>)
    /// AfterFinalize returned (its outputs dropped, #893).
    case afterFinalizeReturned
    /// A tick land's tick record was taken by the recorder: the tick's in-flight work ends here,
    /// not in the tick's step (the tick-record hold, plan §13.1).
    case tickRecordTaken(tickId: Int64)
    /// The stop's shutdown turn record was taken (plan §13.3).
    case shutdownRecorded
    /// A tickless input turn's record was taken by the recorder: its callers resume with the
    /// results the effect carried (K2-2 plan, item 15).
    /// `endsTickWork`: the drain was a tick's, whose in-flight work ends with it.
    case recordTaken(applied: [KeeperPendingItem], results: [Int64: InputResult], endsTickWork: Bool)
    /// An input drain a flow's wait scheduled (the keeper's `scheduleInputDrain` task), queued
    /// behind `.land`.
    case inputDrainDue
    /// `onLandDestroyed` returned (`.notifyTransport`'s run).
    case drainFinished
    /// The owner attaches a transport, or detaches it with nil: the keeper's `setTransport`, as a
    /// step (K2-2 commit 3a). `owner` stands in for the keeper reference the witness is asked
    /// about. A `.control` input, so a closed intake never drops it. Commit 4's facade is its
    /// sender, and refuses a call made during a step, as the keeper's `noteReentry` does (a send
    /// from a step is queued); the harness sends it outside a step.
    case setTransport((any LandKeeperTransport)?, owner: any AnyObject & Sendable)
    /// The transport's `requestJoinSyncTurn` (K2-2 commit 3b, rev 3's MF4): a sync-only turn for
    /// joins that became ready outside a turn, answered `.done` once its step ran. A `.control`
    /// input, as the keeper's method neither waits for the initialization nor is held by a
    /// freeze; on a draining or failed land its step does nothing, as the method's guard.
    case requestJoinSyncTurn
    /// A sync follow-up's request came back (K2-2 commit 3c): `id` names the follow-up its
    /// effect carried, since a request's result can't name its `RequestID` (rev 3's MF5).
    case syncFollowUpDue(id: UInt64)
    /// A tickless land's server input (K2-2 plan §3.2): the intake as a `.normal` call, since a
    /// query can't queue the drain its kick needs. Replies `.serverInput` with the outcome. A
    /// tick land keeps the `.admitServerInput` query.
    ///
    /// The sender's contract (commit 4's facade), as the keeper's `submitServerInputErased`:
    /// send `.awaitInitialized` first, and answer `.refused(.draining)` when the initialization
    /// failed; a closed intake (`TurnError.closed`) is `.refused(.draining)` too, not a throw.
    case serverInput(any ServerInputPayload)
    /// The empty-room timer fired (4d-5): the keeper's `destroyTimerFired`, on the core.
    /// Its step drains only while `ticket` is still the side's current one (#896). A stale ticket
    /// or a room that isn't empty answers `.done` at once; a firing that started a drain or found
    /// one running parks its caller in `drainEnded`, so the timer's task ends after that drain,
    /// as the keeper's `shutdownIfIdle` awaits it (Review r2 on #1037, MF-a). The core side's
    /// keeper reference is empty by design, so the timer reaches the core through this input,
    /// not the keeper.
    case destroyTimerFired(DestroyTicket)
    /// A land failure the transport found outside the keeper (`LandKeeper.submitLandFailure`,
    /// #700 K2-2 4d-5 PR B: core gap, the core had no input for it). As the keeper's: on a live
    /// land not yet ending, a pending `.landFailure` item at the next sequence, applied by the
    /// next input turn (a tickless land's kick) or tick. A failure after the land started ending
    /// is dropped; the first cause stays. Answers `.done` to a caller.
    case landFailure(LandFailure)
    /// Tests only: `failLandForTesting`'s failure, applied in this step (`failLand`), as the
    /// keeper's hook applies it in a turn, before it returns (Review r1 on #1063, MF2). Not the
    /// sequenced `.landFailure`: no pending item, no wait for a tick or a drain. A `.control`
    /// input.
    case failLandForTesting(LandFailure)
    /// Tests only: `markDrainingForTesting`'s body in this step, as the keeper's hook runs it in a
    /// turn: the drain flag set, and `players`, the player services and the rejoin reservations
    /// cleared, without starting the drain (Review r2 on #1074). A `.control` input.
    case markDrainingForTesting(LandDestructionCause)
    /// Tests only: `takeFromSequenceWhileLentForTesting`'s body in this step: a handler step
    /// whose body takes from the model's own counter while it is lent, so the lease counts the
    /// take (K2-3, replacing the actor-path case). A `.control` input.
    case takeSequenceWhileLentForTesting
    /// Tests only (#954 F, Review r0 on #1260): a test flow's begin, through `withFlowFrame` as
    /// the wake entries are, or a release of every flow wait. No production keeper declares a
    /// flow until the join's (5b-2). A `.control` input.
    case flowForTesting(KeeperFlowTestCommand)
    /// Tests (and the adapter's `waitForBackgroundSyncsForTesting`): a test-only wait
    /// (`KeeperTestWait`, #953 W4), answered once its condition holds, at once when it already
    /// does or the core ended. A barrier wait, so a cancelled caller is withdrawn. A `.control`
    /// input.
    case awaitTest(KeeperTestWait)
    /// Tests: the joins parked on `player`'s leave in flight, answered `.count` at once: the
    /// keeper's `leaveEndWaiterCountForTesting`, which read its own side on the core path
    /// (Review r2 on #1074). A `.control` input; the count is the core barrier's.
    case countLeaveEndWaiters(PlayerID)
    /// The owner starts `.land` at initialization, which a step's outputs for it need (K2-1: the
    /// test harness's start; K2-2: the core's initialization).
    case startLand
}

/// Which inputs `handle` routes (K2-1, then K2-2a), and where each of the rest is routed (Review,
/// 2026-11-27). `routeName` is exhaustive, so a new case must be named; the census test checks
/// that the two lists split the cases, and the differential that no deferred input is sent.
enum KeeperInputRoutes {
    static let routed: Set<KeeperInputRoute> = [
        .tickDue, .syncDue, .recordTaken, .inputDrainDue, .join, .joinStepped, .flowStep, .leave, .leaveStepped, .action, .clientEvent, .startLand,
        .actionResolved, .actionJobReleased, .awaitActionResult,
        .freeze, .resume, .awaitInitialized, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled,
        .syncStreamDraft,
        .initialize, .initializeResolved, .initializeRecorded, .initializeDone,
        .shutdown, .drainStart, .destroyHandlerResolved, .afterFinalizeReturned, .drainFinished,
        .tickRecordTaken, .shutdownRecorded, .setTransport, .requestJoinSyncTurn, .syncFollowUpDue,
        .serverInput,
        // 4d-5: the empty-room timer's firing (core gap: the core had no input for it).
        .destroyTimerFired,
        // 4d-5 PR B: the transport's land failure (core gap: the core had no input for it).
        .landFailure,
        // 4d-5 PR B, Review r1 MF2: the test hook's failure, applied in its step.
        .failLandForTesting,
        // #953 W4: the test-only waits, one input (they were four since 4d-5 PR B and C).
        .awaitTest,
        // 4d-5 PR C, Review r2: the leave-end count.
        .countLeaveEndWaiters,
        .markDrainingForTesting,
        // K2-3: the sequence lease's take-while-lent test.
        .takeSequenceWhileLentForTesting,
        // #954 F: a test flow's begin and release.
        .flowForTesting,
    ]
    /// Empty since K2-2 commit 1b: every input is routed.
    static let deferred: [KeeperInputRoute: String] = [:]
}

/// Each `KeeperQuery` case by name, as `KeeperInputRoute` is for the inputs.
enum KeeperQueryRoute: String, CaseIterable, Sendable {
    case admitAction, admitClientEvent, admitServerInput, syncTurnNow, syncTurnTicket, settle
}

/// The queries K2-1 answers, and where each other one is routed. A tickless land's server input
/// is the `.serverInput` input instead (K2-2 plan §3.2): `.admitServerInput` traps on one.
enum KeeperQueryRoutes {
    static let routed: Set<KeeperQueryRoute> = [.admitAction, .admitServerInput, .admitClientEvent, .syncTurnNow, .syncTurnTicket, .settle]
    static let deferred: [KeeperQueryRoute: String] = [:]
}

extension KeeperQuery {
    var route: KeeperQueryRoute {
        switch self {
        case .admitAction: .admitAction
        case .admitClientEvent: .admitClientEvent
        case .admitServerInput: .admitServerInput
        case .syncTurnNow: .syncTurnNow
        case .syncTurnTicket: .syncTurnTicket
        case .settle: .settle
        }
    }
}

/// Each `KeeperInput` case by name: `route` is exhaustive, so a new case needs a route here, and
/// the census checks that every route is routed or deferred.
enum KeeperInputRoute: String, CaseIterable, Sendable {
    case action, clientEvent, join, leave, flowStep, tickDue, syncDue, freeze, resume, shutdown, awaitInitialized, awaitDrained, endCoreForTesting, joinCallerCancelled, syncStreamDraft, joinStepped, leaveStepped, actionResolved, actionJobReleased, awaitActionResult, initialize, initializeResolved, initializeRecorded, initializeDone, destroyHandlerResolved, recordTaken, inputDrainDue, drainFinished, startLand, drainStart, afterFinalizeReturned, tickRecordTaken, shutdownRecorded, setTransport, requestJoinSyncTurn, syncFollowUpDue, serverInput, destroyTimerFired, landFailure, awaitActionJobs, failLandForTesting, awaitTest, countLeaveEndWaiters, markDrainingForTesting, takeSequenceWhileLentForTesting, flowForTesting
}

extension KeeperInput {
    /// The case's route, for `KeeperInputRoutes`.
    var route: KeeperInputRoute {
        switch self {
        case .action: .action
        case .clientEvent: .clientEvent
        case .join: .join
        case .leave: .leave
        case .tickDue: .tickDue
        case .syncDue: .syncDue
        case .freeze: .freeze
        case .resume: .resume
        case .shutdown: .shutdown
        case .awaitInitialized: .awaitInitialized
        case .awaitDrained: .awaitDrained
        case .awaitActionJobs: .awaitActionJobs
        case .endCoreForTesting: .endCoreForTesting
        case .joinCallerCancelled: .joinCallerCancelled
        case .syncStreamDraft: .syncStreamDraft
        case .joinStepped: .joinStepped
        case .flowStep: .flowStep
        case .leaveStepped: .leaveStepped
        case .actionResolved: .actionResolved
        case .actionJobReleased: .actionJobReleased
        case .awaitActionResult: .awaitActionResult
        case .initialize: .initialize
        case .initializeResolved: .initializeResolved
        case .initializeRecorded: .initializeRecorded
        case .initializeDone: .initializeDone
        case .destroyHandlerResolved: .destroyHandlerResolved
        case .recordTaken: .recordTaken
        case .inputDrainDue: .inputDrainDue
        case .drainFinished: .drainFinished
        case .startLand: .startLand
        case .drainStart: .drainStart
        case .afterFinalizeReturned: .afterFinalizeReturned
        case .tickRecordTaken: .tickRecordTaken
        case .shutdownRecorded: .shutdownRecorded
        case .setTransport: .setTransport
        case .requestJoinSyncTurn: .requestJoinSyncTurn
        case .syncFollowUpDue: .syncFollowUpDue
        case .serverInput: .serverInput
        case .destroyTimerFired: .destroyTimerFired
        case .landFailure: .landFailure
        case .failLandForTesting: .failLandForTesting
        case .awaitTest: .awaitTest
        case .countLeaveEndWaiters: .countLeaveEndWaiters
        case .markDrainingForTesting: .markDrainingForTesting
        case .takeSequenceWhileLentForTesting: .takeSequenceWhileLentForTesting
        case .flowForTesting: .flowForTesting
        }
    }

    /// The case's name.
    var routeName: String { route.rawValue }
}

/// Which of the join's awaits a `.joinStepped` result answers, with what its segment resumes
/// from (plan §4.3). The kick has no stage: its answer is the leave flow's own (`.leaveStepped`,
/// or its input-turn wait) under `.joinAfterKick`.
enum KeeperJoinStage: Sendable {
    /// J2 resumes: CanJoin with the resolvers' outputs.
    case canJoinResolvers(KeeperJoinCall)
    /// J4 resumes: the OnJoin append.
    case onJoinResolvers(KeeperJoinDecided, KeeperOnJoinCapture)
}

/// Where a flow's answer goes when its last step ends (#700 K2-1, the reply plumbing): the
/// keeper's driver keeps this in its frame across the await; a core step carries it as a
/// value, out in the effect and back in the result input (a defunctionalized continuation,
/// as gen_server's `From`). Plain data, except the opaque `LandServices` payload a join's call
/// carries, which no step calls through; a request's `ResolverContext` or `LandContext` never
/// goes in.
enum KeeperContinuation: Sendable {
    /// The flow's own caller gets the answer (nil: nobody waits).
    case reply(InputID?)
    /// A join's kick of the player's old session, the entry with `kickedGeneration`: when the
    /// leave ends, J2c runs for `decided` (a leave that fails fails the join, with the leave's
    /// own error), then the join goes on.
    case joinAfterKick(KeeperJoinDecided, kickedGeneration: Epoch, caller: InputID?)
}

/// What a core step does when an input turn its flow waits for is recorded (#700 K2-1, the
/// reply plumbing): the step that records the turn answers it right after
/// `resumeInputTurnWaiters` resumes the keeper's waiters, with the same result. Plain values:
/// a join's call carries its services only as an opaque payload (`KeeperJoinCall`).
enum KeeperCoreInputWait: Sendable {
    /// J4's wait: the join's caller gets `outcome`. `decided` ends the attempt's reservation,
    /// as the keeper's driver does on every exit.
    case join(KeeperJoinOutcome, KeeperJoinDecided?, caller: InputID?)
    /// L2's wait: L3 runs, then the leave's continuation.
    case leave(KeeperContinuation)
    /// A tickless delivered action's wait: the intake's work count ends, then the caller gets
    /// the turn's outcome as `.completed`.
    case action(caller: InputID?)
    /// A tickless client event's wait: the work count ends, then the caller gets `.done` or the
    /// handler's error.
    case clientEvent(caller: InputID?)
    /// The resume's kick (the keeper's `startServerInputKick`): its work count ends once the
    /// turn applying the last held server input is recorded.
    case serverInputKick
}

/// An action job's start, as a value an effect carries (K2-2 plan, commit 0): what the keeper's
/// staged start captures. Not plain data: the box (the task handle, the caller's cancel and the
/// abandonment) is shared with the side's job table and the waiting caller, as it is today; the
/// model never stores it. The contexts are the resolvers' own, as a join's request carries them.
struct KeeperActionJobStart: Sendable {
    let sequence: Int64
    let box: KeeperActionJobTask
    let executors: [any AnyResolverExecutor]
    let resolverContext: ResolverContext
    let landContext: LandContext
}

/// The core's slot waits (K2-2 plan, commit 0): `awaitActionResult`'s callers, by sequence, and
/// the answers a slot fill made, which the step's end replies (`runCoreJobEffects`). Kept
/// empty on the keeper's side, where `slotWaiters` holds the continuations.
struct KeeperCoreSlotReplies: Sendable {
    var waits: [Int64: InputID?] = [:]
    var ready: [(caller: InputID?, Result<InputOutcome, any Error>)] = []
}

/// The core's input-turn waits, by input sequence, and the ones a drop of the pending inputs
/// failed, which the next step's end answers (`KeeperModel.answerDroppedCoreInputWaits`).
struct KeeperCoreInputReplies: Sendable {
    /// Whether this side is a core's (`KeeperSideStore`). On the keeper's own side the table
    /// stays empty: its driver awaits `inputTurnWaiters` instead.
    var onCore = false
    var waits: [Int64: KeeperCoreInputWait] = [:]
    /// The sequence a tickless server input's kick began work for (K2-2 plan §3.2): set by
    /// `kickServerInputTurn` in the `.serverInput` step, which registers its wait and clears it.
    var serverInputKick: Int64?
    var dropped: [KeeperCoreInputWait] = []
    /// A core's job starts and releases a step made, which the step's end runs as effects
    /// (`runCoreJobEffects`), and its slot waits (K2-2 plan, commit 0). Empty on the keeper's
    /// side, where the start and the release are staged through the keeper reference.
    var jobStarts: [KeeperActionJobStart] = []
    var jobReleases: [(sequence: Int64, abandonment: ResolverAbandonment)] = []
    var slots = KeeperCoreSlotReplies()
    /// The routed inputs a core refused because they need the binding token (K2-2): each names
    /// the input and why. A core path that reaches one is a bug in K2-1; `actionTableViolations`
    /// reports each, so the differential's invariant fails on it.
    var refusals: [String] = []
    /// Tickless intakes held while frozen (the keeper's `debugWaitWhileFrozen`), in arrival
    /// order: the intake's own step is the barrier, so no freeze can settle between the wait
    /// and the intake (Review on #948). Each steps again when the land thaws or drains.
    var heldWhileFrozen: [KeeperHeldIntake] = []
    /// Sync follow-ups in flight by ID (K2-2 commit 3c), the IDs a step armed whose requests
    /// `endOfStep` makes next, and the next ID. A step body can't make a request (no turn), so
    /// the arm sites stage here, in `handle` and in `answer` alike.
    var syncFollowUps: [UInt64: KeeperCoreSyncFollowUp] = [:]
    var stagedSyncFollowUps: [UInt64] = []
    var nextSyncFollowUpID: UInt64 = 0
    /// Set by a port attach, which rebinds: the open writer-drain requests wait on a port that
    /// is no longer the binding's, and `endOfStep` cancels them (their workers with them, #988).
    /// A detach rebinds nothing and sets none.
    var cancelsWriterDrains = false
    /// Tests only: the step's end (`makeStagedSyncFollowUps`) closes the core's intake
    /// (`Turn.close`), so a case can check
    /// that the `.control` inputs still step on a closed intake. Nothing else closes it before
    /// commit 4's owner.
    var closesIntakeForTesting = false
}

/// A core's refusal of an input K2-1 doesn't route on the core (`KeeperCoreInputReplies.refusals`).
/// A tickless intake held at the freeze's barrier, with what its step needs to run again.
enum KeeperHeldIntake: Sendable {
    case action(ActionEnvelope, KeeperCaller, cancelled: Bool, cancellation: ActionJobCallerCancellation?, enforcingLimits: Bool, caller: InputID?)
    case clientEvent(AnyClientEvent, KeeperCaller, caller: InputID?)
}

struct KeeperCoreRefusal: Error, Sendable {
    let kind: KeeperCoreRefusalReason
    /// The refusal's message, as `refusals` records it.
    var reason: String { kind.message }
}

/// Why a core refuses an input, one case per refused shape (K2-2 plan §3.2): the commit that
/// lifts a refusal deletes its case, and commit 4's totality check requires the enum to be
/// empty, so the cut-over can't wire while a refused shape is in place.
enum KeeperCoreRefusalReason: CaseIterable, Sendable {

    /// The message the refusal carries and `refusals` records.
    var message: String {
        switch self {
        }
    }

    /// The K2-2 commit that lifts the refusal and deletes the case.
    var liftedIn: String {
        switch self {
        }
    }
}

/// The intakes answered at once, and the adapter's synchronous calls (plan §4.1).
enum KeeperQuery: Sendable {
    /// `enforcingLimits`: the entry's choice, as the keeper's two entries make it
    /// (`submitAction` enforces the job caps, `handleActionEnvelope` doesn't).
    case admitAction(ActionEnvelope, KeeperCaller, enforcingLimits: Bool, cancelled: Bool = false)
    case admitClientEvent(AnyClientEvent, KeeperCaller)
    case admitServerInput(any ServerInputPayload)
    /// The sync entries (K2-2 commit 3). Each carries its port and the owner's identity, the
    /// object the port's in-turn witness (`runsSyncPhaseInTurn(of:)`) is asked about: the keeper,
    /// or the facade (commit 4). Never a value read by the sender: each arm asks the witness at
    /// the keeper entry's point (K2-2 plan §9, #948 round 2). `bindSyncRequester` runs in the
    /// query's step.
    case syncTurnNow(port: any LandKeeperTransport, owner: any AnyObject & Sendable, reason: SyncTurnReason, ticket: SyncTurnTicket?)
    case syncTurnTicket(port: any LandKeeperTransport, owner: any AnyObject & Sendable)
    /// The settle's fence, as its two values.
    case settle(port: any LandKeeperTransport, owner: any AnyObject & Sendable, generation: UInt64, deadline: ContinuousClock.Instant)
}

/// Each query's answer.
enum KeeperAnswer: Sendable {
    case actionSubmission(Result<ActionSubmission, any Error>)
    /// A tick land's event was queued for its next tick: no value, as today (no caller reads a
    /// sequence; K2-2 plan, commit 2).
    case clientEventQueued(Result<Void, any Error>)
    case serverInput(ServerInputOutcome)
    case syncTurn(InTurnSyncResult)
    case syncTurnTicket(SyncTurnTicket?)
    case settle(KeeperSettleTurnOutcome)
}

/// The I/O a step asks for (plan §4.3): a case per flow, wrapping K1b-5's request. The
/// adopter's `perform` does the await off the actor and returns the result input.
enum KeeperEffect: Sendable {
    /// A flow's request (#954): `perform` runs its link's `run` (`flowRun`) and returns
    /// `.flowStep(.result)`.
    case flow(FlowSeam, FlowCall)
    /// A join's resolvers (`.runCanJoinResolvers` or `.runOnJoinResolvers`); `perform` returns
    /// `.joinStepped` with the stage and the caller.
    case join(KeeperJoinRequest, KeeperJoinStage, caller: InputID?)
    /// A leave's OnLeave resolvers (`.runOnLeaveResolvers`); `perform` returns `.leaveStepped`
    /// with the request's capture and the continuation.
    case leave(KeeperLeaveRequest, KeeperContinuation)
    /// An action job's resolvers (A1's start): `perform` installs its task in the start's box,
    /// runs the resolvers, and returns `.actionResolved`.
    case actionJob(KeeperActionJobStart)
    /// A completed job whose resolvers were abandoned: `perform` waits for them to end and
    /// returns `.actionJobReleased`.
    case actionJobRelease(sequence: Int64, ResolverAbandonment)
    /// OnInitialize's resolvers (`.runResolvers`): `perform` runs them and returns
    /// `.initializeResolved` with the cancellation of its own task. It runs them in a task it
    /// starts through the request's box (`KeeperInitializeResolving.cancellation.start`), which a land
    /// failure cancels (#955), and answers `CancellationError` when the box starts none; a driver
    /// that bypasses the box leaves the initialization's waiters to a resolver that may never
    /// return. The test harness does it today; #700's production driver must do the same.
    case initializeResolvers(KeeperInitializeResolving)
    /// The initialize record's submission, awaited off the core: `perform` returns
    /// `.initializeRecorded`.
    case initializeRecord(submission: RecorderSubmission?)
    /// A destroy handler's resolvers (`.runDestroyResolvers`): `perform` runs them without a
    /// deadline and returns `.destroyHandlerResolved` with the step (M8).
    case destroyResolvers(KeeperDestroyHandlerStep)
    /// AfterFinalize (`.runAfterFinalize`), in the scope its step opened with the side's drop
    /// counter (M9): `perform` runs the handler, closes the scope, returns `.afterFinalizeReturned`.
    case afterFinalize(KeeperAfterFinalizeStep, scoped: LandContext, scope: StepScope)
    /// `onLandDestroyed` on the port the step read, `transport ?? boundSyncRequester` (M10):
    /// `perform` returns `.drainFinished`.
    case notifyTransport(port: (any LandKeeperTransport)?)
    /// A tick land's tick record, awaited off the core (the tick-record hold): `perform` returns
    /// `.tickRecordTaken`.
    case awaitTickRecord(submission: RecorderSubmission?, tickId: Int64)
    /// The stop's shutdown turn record: `perform` returns `.shutdownRecorded`.
    case shutdownRecord(submission: RecorderSubmission?)
    /// A tickless input turn's record submission, awaited off the core; its applied inputs and
    /// their results come back in `.recordTaken` (K2-2 plan, item 15). The results are plain: a
    /// failure is its ID, owned meanwhile by the model's `inFlightRecordResults`.
    case awaitRecordTaken(submission: RecorderSubmission?, applied: [KeeperPendingItem], results: [Int64: InputResult], endsTickWork: Bool)
    /// A sync follow-up's wake (K2-2 commit 3c), a tracked request under `.land`: `perform`
    /// returns `.syncFollowUpDue(id)` at once (`.afterTurn`, a later job as the keeper's Task
    /// hop), after `delay` (`.joinSync`), or once `port`'s writer drained (`.writerDrain`). An
    /// abandoned one's worker is cancelled, so the wait honours cancellation.
    case syncFollowUp(id: UInt64, KeeperSyncFollowUpKind, port: any LandKeeperTransport)
}

/// Which sync follow-up a core request wakes (K2-2 commit 3c). The keeper's three staged Tasks.
enum KeeperSyncFollowUpKind: Sendable, Equatable {
    /// `requestSyncTurnAfterThisTurn`: the slot (`pendingSyncTurnAfterTurn`) owns the work; a
    /// request only wakes it, and finds nothing when `.syncTurnNow` consumed it.
    case afterTurn
    /// `retrySyncOnlyTurnAfterWriterDrain`: one per binding, owning one unit of work.
    case writerDrain
    /// `scheduleJoinSyncTurn`: one per binding, owning one unit of work.
    case joinSync(delay: Duration)
}

/// A core's sync follow-up in flight (K2-2 commit 3c): its kind and the port and binding it was
/// armed with. On the side: it holds the port.
struct KeeperCoreSyncFollowUp: Sendable {
    let kind: KeeperSyncFollowUpKind
    let followUp: SyncTurnFollowUp
    /// The request that wakes it, once `endOfStep` made it.
    var request: RequestID?
}

/// What a step leaves for the adopter's flush (plan §4.4, §4.5): record drafts, and the writes
/// to the binding token and the services table.
enum KeeperOutput: Sendable {
    case record(ReevaluationTickRecord, endsTurn: Bool)
    /// The initialization's `.startLoops`: the owner configures its loops, then sends
    /// `.initializeDone` with the two flags (K2-2 commit 1a). `epoch`: the `loopEpoch` its loop
    /// Tasks capture (K2-2 commit 1b, M5).
    case startLoops(epoch: UInt64)
    case services(PlayerID, Epoch, LandServices?)
    /// A sync folded into the tick due next (`.syncDue`): the driver keeps it, as the keeper's
    /// `pendingFold`, and passes it back on that tick's `.tickDue`.
    case fold(PendingFold)
    /// A freeze drops the fold the driver keeps (the keeper's `pendingFold = nil`, #232): the
    /// next sync iteration folds again.
    case dropFold
    /// The drain finished (M10): the owner sets the released stand-in, then `setTransport(nil)`.
    case detachTransport
    /// The drain's flag is set (M7): the owner holds `.drainStart`, cancels its loops, then
    /// sends `.drainStart`.
    case drainStarting
    /// A land failure's teardown (M7, the keeper's `runFailureTeardown`): the owner holds
    /// `.landFailedTeardown`, calls `landDidFail` on the port, then starts the drain.
    case failureTeardown(LandFailure, port: (any LandKeeperTransport)?)
}

/// Each `sendAndWait` entry's answer, and its failure as any error a caller gets today: a join
/// answers `.join` with its own result, a leave `.done` or its error.
enum KeeperReply: Sendable {
    case join(Result<KeeperJoinOutcome, any Error>)
    /// A tickless action's submission: a job's `.pending`, or the input turn's `.completed`.
    case action(Result<ActionSubmission, any Error>)
    case input(Result<InputOutcome, any Error>)
    /// `.freeze`'s answer: how the drain ended (#730), by the keeper's closed-first rule.
    case frozen(DebugDrainOutcome)
    case done
    /// A test count (`.countLeaveEndWaiters`).
    case count(Int)
    /// A test harness's settle (`.awaitTest(.settled)`).
    case settle(KeeperSettleOutcome)
    /// A tickless server input's outcome (`.serverInput`).
    case serverInput(ServerInputOutcome)
}

extension KeeperModel {
    typealias Input = KeeperInput
    typealias Effect = KeeperEffect
    typealias Output = KeeperOutput
    typealias Key = KeeperKey
    typealias Reply = KeeperReply
    typealias Query = KeeperQuery
    typealias Answer = KeeperAnswer
    typealias Behavior = KeeperBehavior
    typealias BarrierKey = KeeperBarrierKey
    typealias BarrierPayload = FlowWait<KeeperBarrierPayload>
    typealias HostWait = KeeperBarrierPayload

    /// `.awaitInitialized` is `.control` too (4d-4): once the core's intake is closed (no step
    /// closes it yet; the cutover's drain will), every later caller must still get the
    /// initialization's answer, as the keeper's `ensureInitialized` gives it, not
    /// `TurnError.closed`.
    /// The resume, the teardown and the initialization's two owner sends are `.control`: a closed
    /// or full queue must never refuse the input that opens the freeze's barriers, ends the land,
    /// or answers the initialization's waiters (Review on #948, on #966). The empty-room timer's
    /// firing too. No keeper input waits behind a key (every `.normal` one has `waitsFor: nil`),
    /// so a full queue refuses nothing here; `.control` matters once the intake is closed, where
    /// a refused firing would leave its ticket current with no timer left to run. Its step
    /// re-checks the ticket and the room (Review r4 on #1037). The choice
    /// depends on the input alone, as `TurnMachine.inputPolicy` requires.
    func inputPolicy(for input: KeeperInput) -> InputPolicy<KeeperKey> {
        switch input {
        case .flowStep, .resume, .shutdown, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .awaitInitialized, .drainStart, .drainFinished, .initialize, .initializeDone, .setTransport, .requestJoinSyncTurn, .syncFollowUpDue, .destroyTimerFired, .failLandForTesting, .awaitActionResult, .awaitTest, .countLeaveEndWaiters, .markDrainingForTesting, .takeSequenceWhileLentForTesting, .flowForTesting: .control
        default: .normal(waitsFor: nil, belongsTo: nil)
        }
    }

    mutating func handle(_ input: KeeperInput, _ turn: inout Turn<KeeperModel>) {
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        // The step's own baseline, for `endOfStep`'s backstop (Review r1 on #997, MF1): step-local,
        // so it is no model state (r2, S1).
        let stepBaseline = behavior.reentrySentinel.reentryViolations
        if let kind = coreRefusal(behavior, hasTransport: store.withSide({ side in side.holdsLivePort }), input) {
            store.withSide { side in side.coreInputReplies.refusals.append("\(input.routeName): \(kind.message)") }
            if let caller = turn.input { turn.reply(to: caller, .failure(KeeperCoreRefusal(kind: kind))) }
            store.withSide { side in side.onInputSteppedForTesting?(input.routeName) }
            updateDebugMirror(store.debugMirror, syncsInTurn: store.withSide { $0.syncsInTurn(behavior) })
            return
        }
        // Every step that got past the refusal ends in its epilogue, whatever way its case exits
        // (#1278: a `.join` case that returned early skipped `endOfStep`, so a land failed in that
        // step never started its teardown). A `defer`, so no early return can skip it.
        defer { stepEpilogue(behavior, store, &turn, since: stepBaseline, route: input.routeName) }
        switch input {
        case let .tickDue(fold, foldStart, epoch):
            // A tick from a loop the drain or a restart replaced: no step, no work (M5).
            if let epoch, epoch != loopEpoch {
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
                break
            }
            if behavior.isTickless {
                ticklessTickStep(behavior, store, &turn)
            } else {
                tickDueStep(behavior, store, &turn, fold: fold, foldStart: foldStart)
            }
        case let .recordTaken(applied, results, endsTickWork):
            // The keeper's drain after `submitTurnRecord`'s await: the callers resume (the
            // keeper's, then the core's waits), then the next batch. The carried results go back
            // for the resume, which takes each one, and leave the in-flight owners.
            for (sequence, result) in results {
                if case .failed(let id) = result { inFlightRecordResults.removeValue(forKey: id) }
                inputTurnResults[sequence] = result
            }
            let taken = Set(applied.map(\.sequence))
            inFlightRecordSequences.removeAll { taken.contains($0) }
            let waits = store.withSide { side in resumeInputTurnWaiters(behavior, &side, for: applied) }
            answerCoreInputWaits(behavior, store, &turn, waits)
            inputDrainStep(behavior, store, &turn, endsTickWork: endsTickWork)
        case .inputDrainDue:
            inputDrainStep(behavior, store, &turn, endsTickWork: false)
        case .startLand:
            _ = turn.start(.land)
        case let .setTransport(port, owner):
            step(behavior, store) { m, side, outputs in m.setTransportBody(behavior, &side, &outputs, port, owner: owner) }
        case let .syncFollowUpDue(id):
            step(behavior, store) { m, side, outputs in m.syncFollowUpDueBody(behavior, &side, &outputs, id: id) }
        case let .destroyTimerFired(ticket):
            // After the core ended (`endCore`, `.land` not live), nothing answers `drainEnded`
            // again: answered at once (Review r4 on #1037).
            guard turn.isLive(.land) else {
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
                break
            }
            // As the keeper's `destroyTimerFired`: the ticket check and the drain's start are one
            // step. A stale ticket (a rejoin cancelled it, a later leave replaced it) drains nothing.
            let current = store.withSide { $0.destroyTicket === ticket }
            var drains = false
            // A reservation is a player on its way back in (a takeover between its kick and its
            // insert, #1097 step 6): the room isn't empty for the timer while one is held. The
            // attempt's end re-arms the timer if it leaves the room empty (`finishJoin`).
            // A leave in flight is the same (#1167): its player is out of `players` but its
            // OnLeave isn't applied yet, and a drain now would drop it. The leave's end re-arms
            // the timer (`rearmDestroyAfterIgnoredFiring`).
            // A join in flight is the same (#954 5c): on a tick land the join flow commits at the
            // next tick, and only the commit inserts the player and cancels the timer. The
            // attempt's end re-arms it (`endOfStep`, `pruneJoinRows`).
            if current, players.isEmpty, rejoinReservations.isEmpty, leavesInFlight.isEmpty, !hasJoinInFlight {
                startDrainIfIdle(behavior, store, &turn, cause: .emptyTimeout)
                drains = drainRequested && drainPhase != .finished
            } else if current, players.isEmpty {
                store.withSide { $0.destroyFiringIgnored = true }
            }
            // The keeper's timer task ends after the destruction it started (`shutdownIfIdle`
            // awaits the drain), and callers rely on it (`destroyTimerForTesting`'s value): a
            // drain this firing started, or found running, answers once it ends, as
            // `.awaitDrained` does (Review r2 on #1037). A stale ticket or a room no longer
            // empty answers at once.
            if let caller = turn.input {
                if drains {
                    parkPlainWait(caller, on: .drainEnded, behavior, store, &turn)
                } else {
                    turn.reply(to: caller, .success(.done))
                }
            }
        case let .landFailure(failure):
            let drainWasScheduled = inputDrainScheduled
            step(behavior, store) { m, side, outputs in m.landFailureBody(behavior, &side, &outputs, failure) }
            if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .serverInput(input):
            precondition(behavior.isTickless, "a tick land's server input is the .admitServerInput query")
            let drainWasScheduled = inputDrainScheduled
            let outcome = step(behavior, store) { m, side, outputs in m.serverInputBody(behavior, &side, &outputs, input) }
            // The kick's drain, as `.actionResolved` queues it: on a core the kick only sets the flag.
            if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
            if let caller = turn.input { turn.reply(to: caller, .success(.serverInput(outcome))) }
        case .requestJoinSyncTurn:
            step(behavior, store) { m, side, outputs in m.requestJoinSyncTurnBody(behavior, &side, &outputs) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .action(envelope, who, cancelled, cancellation, enforcingLimits):
            let caller = turn.input
            actionStep(behavior, store, &turn, envelope, who, caller: caller, cancelled: cancelled, cancellation: cancellation, enforcingLimits: enforcingLimits)
        case let .clientEvent(event, who):
            let caller = turn.input
            clientEventStep(behavior, store, &turn, event, who, caller: caller)
        case let .join(call):
            let caller = turn.input
            withTestHooks(behavior) { $0.harnessJoinsArrived += 1 }
            if behavior.joinPath == .flow {
                // Every join is a call (Review's c2 on 5b-2b-1): its caller keys the flow's row.
                // No early return: the step ends in `stepEpilogue` as every input's does, so its
                // `endOfStep` (the failure's teardown, the row prune) runs after the begin.
                guard let caller else { preconditionFailure("#954: a join flow begins only from a call") }
                joinFlowBegin(behavior, store, &turn, call, caller: caller)
            } else {
                joinDrive(behavior, store, &turn, call: call, caller: caller, decided: nil) { m, side, outputs in
                    // Cancelled while queued or during the initialization's wait: void (MF2).
                    if call.callerCancelled { throw CancellationError() }
                    return try m.joinBegin(behavior, &side, &outputs, call)
                }
            }
        case let .flowStep(step):
            switch step {
            case let .resume(id): withFlowFrame(behavior, store) { m, frame in m.flowResume(id, &frame, &turn) }
            case let .timer(id, at): withFlowFrame(behavior, store) { m, frame in m.flowTimer(id, at: at, &frame, &turn) }
            case let .result(seam, result):
                withFlowFrame(behavior, store) { m, frame in
                    let entry = m.flowResult(seam, result, &frame, &turn)
                    // F-c: a join its resolvers' failure ended arms the empty-room check.
                    if m.joinResultArmsEmptyRoom(seam, result) {
                        frame.withSideAndOutputs { side, outputs in m.scheduleDestroyIfNeeded(behavior, &side, &outputs) }
                    }
                    return entry
                }
            }
            flowKickInputTurns(behavior, &turn)
        case let .joinStepped(stage, caller, result):
            joinStepped(behavior, store, &turn, stage, caller: caller, result)
        case let .leave(who):
            let caller = turn.input
            let request = step(behavior, store) { m, side, outputs in
                if behavior.joinPath == .flow, let sessionID = who.sessionID { m.joinAttemptsNoteLeave(of: who.playerID, sessionID: sessionID) }
                // A leave of one entry, by its generation (`leaveEntry`): the entry's own IDs
                // are used, and an entry of another generation is left alone.
                if case .entry(let generation) = who.ticket {
                    return m.leaveBegin(
                        behavior, &side, &outputs, playerID: who.playerID, clientID: who.clientID,
                        sessionID: who.sessionID, entryGeneration: generation, useEntryIdentity: true
                    )
                }
                return m.leaveBegin(behavior, &side, &outputs, playerID: who.playerID, clientID: who.clientID, sessionID: who.sessionID)
            }
            leaveDrive(behavior, store, &turn, request, .reply(caller))
        case let .leaveStepped(capture, continuation, result):
            switch result {
            case let .failure(error):
                step(behavior, store) { m, side, outputs in m.leaveResolversFailed(behavior, &side, &outputs, capture, error: error) }
                continueAfterLeave(behavior, store, &turn, .failure(error), continuation)
            case let .success(resolverOutputs):
                let request = step(behavior, store) { m, side, outputs in
                    // The resolvers' outputs, and the tick they finished at.
                    m.leaveAppend(behavior, &side, &outputs, capture, resolverOutputs: resolverOutputs, resolvedAtTick: m.lastCommittedTickId)
                }
                leaveDrive(behavior, store, &turn, request, continuation)
            }
        case let .syncDue(now, tickDeadline, foldPending, epoch):
            if let epoch, epoch != loopEpoch { break }
            if let fold = syncDueStep(behavior, store, now: now, tickDeadline: tickDeadline, foldPending: foldPending) {
                // `.land` is started by the owner at initialization (K2-1: the test harness's
                // init; K2-2: the core's init), never by a step. An emit before that is a bug:
                // loud in debug, and the core drops and counts it (`droppedOutputs`).
                assert(turn.isLive(.land) || !store.assertsOnUnstartedLandKey, "KeeperModel: a fold emitted before .land was started")
                turn.emit(.fold(fold), for: .land)
            }
        case let .actionResolved(sequence, resolved):
            // The worker's segment (A2), after the keeper's `.actionComplete` hold (the harness
            // holds the run instead).
            let drainWasScheduled = inputDrainScheduled
            step(behavior, store) { m, side, outputs in
                m.completeActionBody(behavior, &side, &outputs, sequence: sequence, resolved: resolved)
            }
            // A delivered tickless job kicks the drain (K2-2 plan §3.2): on the core that kick is
            // a queue entry, not the keeper's drain task (`scheduleInputDrain(_:_:)` stages none
            // on a core).
            if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
        case let .actionJobReleased(sequence):
            step(behavior, store) { m, side, outputs in m.releaseCompletedActionJobBody(behavior, &side, &outputs, sequence) }
        case let .freeze(generation, timeout):
            let parked = freezeStep(&turn, generation: generation, timeout: timeout, assertsOnUnstartedLandKey: store.assertsOnUnstartedLandKey, landEnd: store.debugDrainLandEnd)
            // A registered freeze wait, counted for `.awaitWaitCount(.freezeRegistrations)` here,
            // outside the step's hold.
            if parked { store.testHooks.freezeArrivals += 1 }
        case let .resume(generation):
            if let kick = resumeStep(behavior, &turn, generation: generation, landEnd: store.debugDrainLandEnd) {
                // The resume's kick wait (see `resumeStep`), on the side through the step frame.
                step(behavior, store) { _, side, _ in side.coreInputReplies.waits[kick] = .serverInputKick }
            }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        // The initialization's flow (K2-2 commit 1a). Each step switches over every phase: the
        // one its request left behind runs, and every other is named. Only this flow's own
        // effects and queue send these inputs, so another phase is a broken flow, not a race.
        // Since commit 1b a drain can start during the flow (a land failure during OnInitialize's
        // resolvers): the phase stays `.resolving`, and `initializeResolved`'s body ends the
        // flow itself (`initializeEndedByDrain`, `.abandonedByDrain`, #952). A stop waits for the
        // flow's end (`stopAwaitsInitialization`), as `forceShutdown` waits in
        // `ensureInitialized`.
        case .initialize:
            // The keeper's `performInitialization`, its first segment.
            switch initializationPhase {
            case .notStarted:
                let request = step(behavior, store) { m, side, outputs in m.initializeBegin(behavior, &side, &outputs) }
                initializeDrive(behavior, store, &turn, request)
            case .replaying, .resolving, .recording, .finishing, .startingLoops, .done, .failed, .abandonedByDrain:
                preconditionFailure("the initialization runs once: .initialize in phase \(initializationPhase)")
            }
        case let .initializeResolved(resolving, result, initializationTaskCancelled):
            switch initializationPhase {
            case let .resolving(sequence) where sequence == resolving.sequence:
                let request = step(behavior, store) { m, side, outputs in
                    m.initializeResolved(behavior, &side, &outputs, resolving, result, initializationTaskCancelled: initializationTaskCancelled)
                }
                initializeDrive(behavior, store, &turn, request)
            case .resolving, .notStarted, .replaying, .recording, .finishing, .startingLoops, .done, .failed, .abandonedByDrain:
                preconditionFailure("OnInitialize's resolvers ended in phase \(initializationPhase) (sequence \(resolving.sequence))")
            }
        case .initializeRecorded:
            switch initializationPhase {
            case .recording:
                let request = step(behavior, store) { m, side, outputs in m.initializeRecorded(behavior, &side, &outputs) }
                initializeDrive(behavior, store, &turn, request)
            case .notStarted, .replaying, .resolving, .finishing, .startingLoops, .done, .failed, .abandonedByDrain:
                preconditionFailure("the initialize record was taken in phase \(initializationPhase)")
            }
        case let .initializeDone(tickLoopConfigured, syncLoopConfigured):
            switch initializationPhase {
            case .startingLoops:
                step(behavior, store) { m, side, outputs in
                    m.initializeDone(behavior, &side, &outputs, tickLoopConfigured: tickLoopConfigured, syncLoopConfigured: syncLoopConfigured)
                }
                answerInitializationWaits(behavior, store, &turn)
                beginStopAfterInitialization(behavior, store, &turn)
                endCoreAfterInitializationIfDue(behavior, store, &turn)
            case .notStarted, .replaying, .resolving, .recording, .finishing, .done, .failed, .abandonedByDrain:
                preconditionFailure("the owner's loops were configured in phase \(initializationPhase)")
            }
        case .awaitInitialized:
            // Open once the initialization ended. A failed one throws its failure, as the keeper's
            // `ensureInitialized` does to every entry (K2 §3.3.1); the facade's
            // `awaitInitialization` drops it with `try?`, as the keeper's does. A caller that
            // arrives before is answered by the step that ends it (`answerInitializationWaits`).
            guard let caller = turn.input else { break }
            if didInitialize {
                turn.reply(to: caller, initializationAnswer(behavior, store))
            } else if !turn.isLive(.land) {
                // An ended core ends no initialization: `endCore`'s answer to its parked callers.
                turn.reply(to: caller, .failure(TurnError.closed))
            } else if parkPlainWait(caller, on: .initialized, behavior, store, &turn) {
                store.testHooks.initializationArrivals += 1
            }
        case .joinCallerCancelled:
            if behavior.joinPath == .flow {
                // D39: the engine ends each flagged join's instance through its own seam exit.
                let flagged = flows.records.sorted { $0.key.raw < $1.key.raw }.compactMap(\.value.caller).filter { flowCallerFlag($0, behavior) }
                for caller in flagged { flowCallerWake(caller, &turn) }
            }
            wakeCancelledLeaveWaits(behavior, store, &turn)
        case let .awaitTest(wait):
            awaitTest(wait, behavior, &turn)
        case let .failLandForTesting(failure):
            step(behavior, store) { m, side, outputs in m.failLand(behavior, &side, &outputs, failure) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .markDrainingForTesting(cause):
            step(behavior, store) { m, side, _ in
                side.sharedDrainFlag.set(cause: cause)
                m.players.removeAll()
                m.noteEntriesCleared(behavior)
                side.playerServices.removeAll()
                m.rejoinReservations.removeAll()
            }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case .takeSequenceWhileLentForTesting:
            step(behavior, store) { m, side, _ in m.takeSequenceWhileLentForTesting(behavior, side) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .flowForTesting(command):
            switch command {
            case let .begin(definition, value):
                withFlowFrame(behavior, store) { m, frame in m.flowBegin(definition, caller: nil, value: value, &frame, &turn) }
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
            case let .beginCalled(definition, value):
                // The flow answers the caller when it ends.
                let caller = turn.input
                withFlowFrame(behavior, store) { m, frame in m.flowBegin(definition, caller: caller, value: value, &frame, &turn) }
            case .releaseAll:
                flowRelease(where: { _ in true }, &turn)
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
            }
            flowKickInputTurns(behavior, &turn)
        case .endCoreForTesting:
            endCore(behavior, store, &turn)
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .countLeaveEndWaiters(player):
            guard let caller = turn.input else { break }
            turn.reply(to: caller, .success(.count(leaveEndWaiterCounts(&turn)[player] ?? 0)))
        case .awaitActionJobs:
            // The keeper's `waitForActionJobs`: the jobs registered now, answered once all left.
            guard let caller = turn.input else { break }
            // One rule with `endCore`: an ended core answers every caller at once, parked or late.
            guard let newest = actionJobs.keys.max(), turn.isLive(.land) else {
                turn.reply(to: caller, .success(.done))
                break
            }
            if parkPlainWait(caller, on: .actionJobs(through: newest), behavior, store, &turn) {
                actionJobWaitsParked += 1
                store.testHooks.actionJobsWaitParked?()
            }
        case .awaitDrained:
            // The keeper's `waitUntilDrained`: no `drainTask` returns at once, a finished one too;
            // a running one is awaited to its end.
            guard let caller = turn.input else { break }
            // An ended core ends no drain (`endCore` answered the parked callers): answered at once.
            if !drainRequested || drainPhase == .finished || !turn.isLive(.land) {
                turn.reply(to: caller, .success(.done))
            } else if parkPlainWait(caller, on: .drainEnded, behavior, store, &turn) {
                store.testHooks.awaitDrainedParked?()
            }
        case let .syncStreamDraft(drafts, outsideTurn):
            // The keeper's `submitSyncStream` body: the drafts' factories run in the step, and one
            // that re-entered ends the land in this body, in place, as the keeper's does (no late
            // backstop: Review on #948).
            step(behavior, store) { m, side, outputs in
                let before = behavior.reentrySentinel.reentryViolations
                m.recordSyncStream(behavior, side, drafts, outsideTurn: outsideTurn)
                if behavior.reentrySentinel.reentryViolations != before { _ = m.applyReentryFailure(behavior, &side, &outputs) }
            }
        case let .awaitActionResult(sequence):
            // `.control` (P-B8, Review r1 on #1063): after the core ended, the read answers as the
            // keeper's does. A slot the drain filled answers (its `landClosed`); none throws
            // `ActionResultUnavailable`. A slot still empty parks the caller only while its record
            // is in flight: that record's handoff (`.recordTaken`) still steps after the end and
            // fills it (Review r2 on #1063, :967, option (a)). Any other empty slot has nothing
            // left to fill it (an early `endCore` with the job held), so it throws.
            let caller = turn.input
            let ended = !turn.isLive(.land)
            let outcome = step(behavior, store) { m, side, _ -> Result<InputOutcome, any Error>? in
                if ended, let slot = m.actionSlots[sequence], slot.result == nil, !m.inFlightRecordSequences.contains(sequence) {
                    return .failure(ActionResultUnavailable(sequence: sequence))
                }
                return m.awaitActionResultBody(behavior, &side, sequence, caller: caller)
            }
            if let outcome, let caller { turn.reply(to: caller, .success(.input(outcome))) }
        // The destroy drain (K2-2 commit 1b, plan §13.2). Each result step switches over every
        // drain phase: only the drain's own effects send these inputs.
        case .drainStart:
            switch drainPhase {
            case .notStarted:
                // The owner held `.drainStart` and cancelled its loops (M7). No tick or sync
                // from before this step starts after it (`loopEpoch`). A started drain is a
                // requested one, whoever sent the start, so a later claimer joins it
                // (`startDrainIfIdle` keys on the request, as the keeper on `drainTask`).
                loopEpoch &+= 1
                drainRequested = true
                store.withSide { $0.sharedDrainFlag.noteDrainRequested() }
                let request = step(behavior, store) { m, side, outputs in
                    m.drainBegin(behavior, &side, &outputs, dropFlowInputs: { m in m.flowDropPendingInputTurns(&turn) })
                }
                drainDrive(behavior, store, &turn, request)
            case .waitingForTick, .destroyResolving, .afterFinalize, .notifyingTransport, .finished:
                preconditionFailure("the drain starts once: .drainStart in phase \(drainPhase)")
            }
        case let .destroyHandlerResolved(destroyStep, result):
            switch drainPhase {
            case let .destroyResolving(kind) where kind == destroyStep.kind.rawValue:
                let request = step(behavior, store) { m, side, outputs in
                    m.destroyHandlerResolved(behavior, &side, &outputs, destroyStep, result)
                }
                drainDrive(behavior, store, &turn, request)
            case .notStarted, .waitingForTick, .destroyResolving, .afterFinalize, .notifyingTransport, .finished:
                preconditionFailure("a destroy handler's resolvers ended in phase \(drainPhase) (kind \(destroyStep.kind.rawValue))")
            }
        case .afterFinalizeReturned:
            switch drainPhase {
            case .afterFinalize:
                let request = step(behavior, store) { m, side, outputs in m.drainAfterFinalize(behavior, &side, &outputs) }
                drainDrive(behavior, store, &turn, request)
            case .notStarted, .waitingForTick, .destroyResolving, .notifyingTransport, .finished:
                preconditionFailure("AfterFinalize returned in phase \(drainPhase)")
            }
        case .drainFinished:
            switch drainPhase {
            case .notifyingTransport:
                step(behavior, store) { m, side, outputs in m.drainFinished(behavior, &side, &outputs) }
                drainPhase = .finished
                // The keeper's two calls after `onLandDestroyed` (M10), in this step: the released
                // stand-in replaces the transport, so the adapter is let go (#346), and a later
                // `.setTransport` attaches the stand-in too (`setTransportBody`).
                store.withSide { side in
                    let standIn = ReleasedLandTransport(landID: behavior.config.actualLandID ?? behavior.ops.landID, logger: behavior.logger)
                    side.releasedStandIn = standIn
                    store.releasedStandIn.transport = standIn
                    side.attachedTransport = standIn
                    side.attachedSyncsInTurn = false
                }
                transportRecordsFolds = false
                turn.emit(.detachTransport, for: .land)
                answerStopCallers(&turn)
                for caller in releasePlainWaits(&turn, where: { $0 == .drainEnded }) { turn.reply(to: caller, .success(.done)) }
                // The land is destroyed: the core ends here (4d-4, the owner's teardown), or at
                // the initialization's end when the drain overtook it, whose waiters and parked
                // stops that end answers (`.stopAfterInitialization`, Review r1 on #969, MF4).
                if didInitialize {
                    endCore(behavior, store, &turn)
                } else {
                    endsCoreAfterInitialization = true
                }
            case .notStarted, .waitingForTick, .destroyResolving, .afterFinalize, .finished:
                preconditionFailure("onLandDestroyed returned in phase \(drainPhase)")
            }
        case let .tickRecordTaken(tickId):
            // The tick-record hold (plan §13.1): the tick's in-flight work ends here, once.
            precondition(ticksInFlight > 0, "the record of tick \(tickId) was taken with no tick in flight")
            endTick(behavior, store, &turn)
            answerTickWaits(&turn, through: tickId)
        case .shutdown:
            // The keeper's `forceShutdown`: `ensureInitialized` first, so a stop before the
            // initialization ended, done or failed, waits for it, whatever drain runs meanwhile.
            // An ended core runs no stop. A late caller joins a stop whose callers `endCore` kept
            // (its record not yet taken), as both stops share the keeper's `SingleFlight`, and
            // returns with them (Review r2 on #1063, MF3); otherwise it is answered at once.
            guard turn.isLive(.land) else {
                if let caller = turn.input {
                    if stopKeepsCallersAfterTheEnd { stopCallersAfterEnd.append(caller) } else { turn.reply(to: caller, .success(.done)) }
                }
                break
            }
            guard didInitialize else {
                if let caller = turn.input {
                    let parked = parkPlainWait(caller, on: .stopAfterInitialization, behavior, store, &turn)
                    // Counted as an initialization waiter, as the actor's `forceShutdown` counts
                    // when it enters `ensureInitialized` behind a started initialization (Review
                    // r2 on #1074); a stop that arrives before the start isn't, on either path.
                    if parked && initializationPhase != .notStarted { store.testHooks.initializationArrivals += 1 }
                }
                stopAwaitsInitialization = true
                break
            }
            admitStop(behavior, store, &turn, caller: turn.input)
        case .shutdownRecorded:
            switch stopPhase {
            case .recording:
                stopStartsDrain(behavior, store, &turn)
            case .notStarted, .waitingForTick, .awaitingShutdownTurn, .draining, .ended:
                preconditionFailure("the shutdown record was taken in phase \(stopPhase)")
            }
        default:
            // `KeeperInputRoutes.deferred` names where each of these is routed.
            preconditionFailure("K2-1: \(input.routeName) is routed in \(KeeperInputRoutes.deferred[input.route] ?? "an unnamed PR")")
        }
    }

    /// A step's tail (#953 W7, §2.1): `endOfStep`, the stepped-input hook, then the debug
    /// mirror, in that order. Every input's step ends here (`handle`), and so does a freeze
    /// caller's timeout, which the barrier steps outside `handle` (`handleWaitEnded`).
    mutating func stepEpilogue(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, since stepBaseline: Int, route: String) {
        endOfStep(behavior, store, &turn, since: stepBaseline)
        store.withSide { side in side.onInputSteppedForTesting?(route) }
        updateDebugMirror(store.debugMirror, syncsInTurn: store.withSide { $0.syncsInTurn(behavior) })
    }

    /// The facade's in-step debug reads answer from this copy (Review r4 on #1004). The frame
    /// reads the side's value and passes it, so this member never reaches the side store.
    func updateDebugMirror(_ mirror: KeeperDebugMirror, syncsInTurn: Bool) {
        mirror.debugFrozen = debugFrozen
        mirror.lastCommittedTickId = lastCommittedTickId
        mirror.syncsInTurn = syncsInTurn
    }

    /// The side store's test hooks, the one way the test-wait bookkeeping reaches them (#953,
    /// Review on #1100 MF-3). It hands `body` the hooks only, never the side, so no caller can
    /// borrow the side through it, inside a step body or outside one.
    func withTestHooks<R>(_ behavior: KeeperBehavior, _ body: (KeeperStoreTestHooks) -> R) -> R {
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        return body(store.testHooks)
    }

    /// What every step does at its end, an input's (`handle`) and a query's (`answer`) alike
    /// (Review r1 on #969, MF2: a query step can fail the land too).
    /// - The barrier's held intakes, when this step thawed or drained the land.
    /// - A land failure's teardown, before the stop goes on: the keeper's `failLand` installs the
    ///   failure's drain in the failing segment, so a stop resumed by the same step joins it
    ///   (MF3: a tickless `[join, shutdown]` batch whose join fails the land).
    /// - The tickless stop, once its shutdown turn applied or a drain dropped it.
    /// - The barrier's leave waits whose leave ended (#953).
    /// - The core's waits on inputs this step dropped, the job starts, and the freeze replies.
    /// A sync follow-up's request abandoned (K2-2 commit 3c): `.keyEnded` at the core's end, or
    /// `.cancelled` when an attach or detach left a writer-drain retry on the old port. Its
    /// worker is cancelled (#988); its slot or binding and its work end here.
    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<KeeperModel>) {
        // A flow's request first (#954): the engine owns its abandonment.
        if flowAbandoned(request, why, &turn) { return }
        // A flow host's own request whose worker returned no input comes here as `.noResult`
        // (the core's #1213 contract). The keeper's own nil is the sync follow-up worker's stop
        // once its keeper is gone (`LiveLandTurns.perform`), which ends nothing: it keeps the
        // nil completion it had before the keeper hosted flows (#1234 MF2).
        if why == .noResult { return }
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        step(behavior, store) { m, side, _ in
            guard let id = side.coreInputReplies.syncFollowUps.first(where: { $0.value.request == request })?.key else { return }
            m.endSyncFollowUp(&side, id: id)
        }
        // Not a step through `handle`, so no `endOfStep`: the work it ended answers its waiters
        // here (Review r2 on #1063, MF2). Only those: no later input may come to wake them. A
        // harness's settle reads the requested sync work too (#1136).
        answerTestWaits(behavior, &turn, kinds: [.requestedSyncWork, .settled])
    }

    /// `.awaitTest`'s step (#953 W4): the caller is answered at once when its condition already
    /// holds or the core ended; otherwise it waits in the barrier under `.test(wait)`, counted
    /// in `testWaitsParked`, and is answered by the first step that leaves the condition true
    /// (`answerTestWaits`), or withdrawn when cancelled.
    mutating func awaitTest(_ wait: KeeperTestWait, _ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {
        guard let caller = turn.input else { return }
        if case let .harnessNote(note) = wait {
            withTestHooks(behavior) { hooks in
                switch note {
                case let .heldRuns(delta): hooks.harnessHeldRuns += delta
                case .joinNotTaken:
                    hooks.harnessJoinsArrived += 1
                    hooks.harnessJoinsFinished += 1
                }
            }
            turn.reply(to: caller, .success(.done))
            return
        }
        if case .settled = wait {
            // The end first: an ended land has nothing in flight either, and a harness that read
            // it as settled would step a land that is gone.
            if !turn.isLive(.land) {
                turn.reply(to: caller, .success(.settle(.ended)))
                return
            }
            if testWaitHolds(wait, behavior, &turn) {
                turn.reply(to: caller, .success(.settle(debugFrozen ? .frozen : .settled)))
                return
            }
        } else if testWaitHolds(wait, behavior, &turn) || !turn.isLive(.land) {
            turn.reply(to: caller, .success(.done))
            return
        }
        switch turn.wait(caller, on: .test(wait), holding: .host(.plain)) {
        case .waiting:
            testWaitsParked += 1
            withTestHooks(behavior) { hooks in
                hooks.testWaitParks[wait.kind, default: 0] += 1
                switch wait.kind {
                case .requestedSyncWork: hooks.syncWorkWaitParked?()
                case .waitCount: hooks.waitCountWaitParked?()
                case .inFlightWorkIdle: hooks.inFlightWorkWaitParked?()
                case .inputDrainIdle: hooks.inputDrainIdleWaitParked?()
                case .settled: hooks.settleWaitParked?()
                }
            }
        case .refused(_, .cancelled):
            turn.reply(to: caller, .failure(CancellationError()))
        case .refused(_, .ended):
            if case .settled = wait { turn.reply(to: caller, .success(.settle(.ended))) } else { turn.reply(to: caller, .success(.done)) }
        case .refused(_, .noWaiter):
            break
        case .expired:
            preconditionFailure("#953: a test wait has no timeout")
        }
    }

    /// Whether `wait`'s condition holds now.
    func testWaitHolds(_ wait: KeeperTestWait, _ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) -> Bool {
        switch wait {
        case .inFlightWorkIdle: debugInFlightWork == 0
        case .inputDrainIdle: !inputDrainScheduled
        case let .requestedSyncWork(atMost): requestedSyncWork <= atMost
        case let .settled(joinsBegun):
            // A frozen land answers at once, as frozen: it holds its intakes until a resume.
            debugFrozen || Self.isSettled(joinsBegun: joinsBegun, arrived: withTestHooks(behavior) { $0.harnessJoinsArrived }, drainScheduled: inputDrainScheduled,
                           syncWork: requestedSyncWork, effects: turn.untrackedEffectsInFlight + flows.inFlight.count, held: withTestHooks(behavior) { $0.harnessHeldRuns },
                           teardownPending: drainRequested && drainPhase == .notStarted)
        case .harnessNote: true
        case let .waitCount(kind, atLeast):
            waitCountReached(kind, atLeast: atLeast, arrivals: withTestHooks(behavior) { ($0.initializationArrivals, $0.freezeArrivals) }, &turn)
        }
    }

    /// A test harness's settle condition (#1136): the joins it began arrived, no input drain is
    /// scheduled, no sync work is requested, every untracked effect in flight is a resolver run
    /// parked on a harness hold, and no teardown is pending.
    ///
    /// `teardownPending`: a drain was requested and hasn't started. The step that fails the land
    /// hands the teardown to an owner task, which sends `.drainStart` later; nothing else is
    /// non-zero in between, so the hand-off itself is counted, in the step that makes it
    /// (Notes/solutions/2026-12-08-a-settle-predicate-counts-a-hand-off-in-the-step-that-makes-it.md).
    static func isSettled(joinsBegun: Int, arrived: Int, drainScheduled: Bool, syncWork: Int, effects: Int, held: Int, teardownPending: Bool) -> Bool {
        arrived >= joinsBegun && !drainScheduled && syncWork == 0 && effects - held == 0 && !teardownPending
    }

    /// Answers the parked test waits of `kinds` whose condition now holds, kind by kind in the
    /// order given, each kind's callers in `InputID` order (#953 W4). Two call sites, as before:
    /// `.requestedSyncWork` right after the follow-ups are staged (and in `handleAbandoned`), the
    /// other kinds after the job effects. Test-only work, skipped while no test wait is parked:
    /// production pays the one compare. The count can be high (a removed entry whose hook hasn't
    /// stepped yet), never low, so the skip never strands a caller.
    mutating func answerTestWaits(_ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>, kinds: [KeeperTestWaitKind]) {
        guard testWaitsParked > 0 else { return }
        withTestHooks(behavior) { $0.testWaitReleaseScans += 1 }
        var leaveEndWaiters: [PlayerID: Int]?
        for kind in kinds {
            let work = requestedSyncWork, inFlight = debugInFlightWork, drainScheduled = inputDrainScheduled
            let arrivals = withTestHooks(behavior) { ($0.initializationArrivals, $0.freezeArrivals) }
            let initialization = (arrivals.0, didInitialize), freezes = arrivals.1, joinsAwaitingTick = pendingJoinInputTurns
            if kind == .waitCount, leaveEndWaiters == nil { leaveEndWaiters = leaveEndWaiterCounts(&turn) }
            let counts = leaveEndWaiters ?? [:]
            // A flow's requests are tracked (the engine owns them), so the core's untracked count
            // misses them; a join flow's resolvers are such a request (#954 5b-2b).
            let effects = turn.untrackedEffectsInFlight + flows.inFlight.count
            let harness = withTestHooks(behavior) { (arrived: $0.harnessJoinsArrived, held: $0.harnessHeldRuns) }
            let teardownPending = drainRequested && drainPhase == .notStarted
            let frozen = debugFrozen
            let released = flowHostRelease(where: { key in
                guard case let .test(wait) = key, wait.kind == kind else { return false }
                switch wait {
                case .inFlightWorkIdle: return inFlight == 0
                case .inputDrainIdle: return !drainScheduled
                case let .requestedSyncWork(atMost): return work <= atMost
                case let .settled(joinsBegun):
                    return frozen || Self.isSettled(joinsBegun: joinsBegun, arrived: harness.arrived, drainScheduled: drainScheduled, syncWork: work, effects: effects, held: harness.held, teardownPending: teardownPending)
                case .harnessNote: return true
                case let .waitCount(count, atLeast):
                    return Self.waitCountReached(count, atLeast: atLeast, initialization: initialization, freezes: freezes, joinsAwaitingTick: joinsAwaitingTick, leaveEndWaiters: counts)
                }
            }, &turn)
            endTestWaits(released, behavior)
            for wait in released { turn.reply(to: wait.caller, .success(kind == .settled ? .settle(debugFrozen ? .frozen : .settled) : .done)) }
        }
    }

    /// The bookkeeping of test waits that left the barrier, released or ended: the gate's count
    /// and the per-kind exit witness.
    mutating func endTestWaits(_ waits: [ReleasedWait<KeeperModel>], _ behavior: KeeperBehavior) {
        for wait in waits {
            guard case let .test(test) = wait.key else { continue }
            testWaitsParked -= 1
            assert(testWaitsParked >= 0, "#953: a test wait ended twice")
            withTestHooks(behavior) { $0.testWaitExits[test.kind, default: 0] += 1 }
        }
    }

    /// A follow-up's wake after its request was abandoned: already ended there.
    mutating func handleLateResult(_ input: KeeperInput, _ turn: inout Turn<KeeperModel>) {
        // A flow's request closed before its worker returned (#954): it only retires.
        if case let .flowStep(.result(seam, _)) = input { flowLateResult(seam) }
    }

    mutating func endOfStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, since stepBaseline: Int) {
        // The step's backstop, before the failure's teardown starts: a refusal made during this
        // step (`handle` or `answer`, from `stepBaseline`) that no frame, `callOut` or site
        // backstop applied ends the land in this step (Review r1 on #997, MF1).
        applyLateReentryOutsideFrame(behavior, store, since: stepBaseline, endsTicklessTurn: true)
        releaseCoreHeldIntakes(behavior, store, &turn)
        // To a fixpoint (Review on #983): a released join's J2c runs here, after the teardown
        // and the stop's resume, so whatever it stores that they read (a land failure, a leave
        // marker's end) is seen by another pass, not by a next step that may never come. The
        // loop ends: each release consumes its waits.
        repeat {
            startFailureTeardownIfNeeded(behavior, store, &turn)
            resumeStopAfterShutdownTurn(behavior, store, &turn)
        } while releaseEndedLeaveWaits(behavior, store, &turn)
        if behavior.joinPath == .flow {
            // The join flows' takeover waits (#954 5b-2b): the same predicate as the host's own
            // leave waits; each released instance resumes in a later step.
            if !flows.records.isEmpty {
                let inFlight = leavesInFlight
                flowRelease(where: { key in
                    if case let .leaveEnd(player, generation) = key { inFlight[player] != generation } else { false }
                }, &turn)
            }
            // The one end hook of the join rows (c1): an attempt with no record left.
            let attempts = joinAttempts
            let ended = behavior.flowReads?.pruneJoinRows(live: { attempts[$0] != nil }) ?? 0
            // A harness counts finished joins as `finishJoin` counts them on `.drive`.
            if ended > 0 { withTestHooks(behavior) { $0.harnessJoinsFinished += ended } }
            // A firing ignored for a join in flight starts over, with the full delay, once the
            // last attempt has ended without a player (#954 5c, as `finishJoin` for a
            // reservation). A committed join inserted its player: nothing is armed.
            if ended > 0, store.withSide({ $0.destroyFiringIgnored }) {
                step(behavior, store) { m, side, outputs in m.rearmDestroyAfterIgnoredFiring(behavior, &side, &outputs) }
            }
        }
        answerDroppedCoreInputWaits(behavior, store, &turn)
        let closesIntake = makeStagedSyncFollowUps(behavior, store, &turn)
        // After every place in the step that ends a follow-up's work, the staging included (a
        // request the core can't make ends its work there): the level the step leaves (Review
        // r3 on #1063).
        answerTestWaits(behavior, &turn, kinds: [.requestedSyncWork])
        runCoreJobEffects(store, &turn)
        // The side is read only when a freeze caller is parked: this runs after every step.
        if turn.waiterCount(on: .freeze) > 0 { answerCoreFreezeWaits(&turn, landEnd: store.debugDrainLandEnd) }
        if actionJobWaitsParked > 0 { answerActionJobWaits(&turn) }
        // Test-only, in the order they were answered before (#953 S-e).
        answerTestWaits(behavior, &turn, kinds: [.waitCount, .inFlightWorkIdle, .inputDrainIdle, .settled])
        // The attached gate's copy agrees with the port (plan §14.2): a writer that bypassed
        // `attachedTransport` would leave a refusal during a step closing the wrong gate.
        assert(store.withSide { $0.attachedGateMatches }, "KeeperModel: the attached gate's copy differs from the attached transport")
        // Tests only: the close comes last, after the step's cancels, requests and freeze replies.
        if closesIntake { turn.close() }
    }

    /// `debugDrain`'s decision as a step (K2-2 plan, commit 2): a released generation answers
    /// `.released`; otherwise the land freezes, the driver's fold drops, and the caller gets
    /// `.drained` at once when no work is in flight, or waits for the step that ends the last of
    /// it (`answerCoreFreezeWaits`), its timeout (the barrier's, `handleWaitEnded`) or the resume.
    /// Returns whether the caller waits. Each answer goes through the closed-first rule
    /// (`drainOutcome`). The generation's re-check after each await (#129) is gone: the step
    /// reads it.
    @discardableResult
    mutating func freezeStep(
        _ turn: inout Turn<KeeperModel>,
        generation: UInt64,
        timeout: Duration,
        assertsOnUnstartedLandKey: Bool,
        landEnd: DebugDrainLandEnd
    ) -> Bool {
        let caller = turn.input
        // A closing land isn't frozen again: refused before any state changes (Review r1 on #987).
        if let closed = debugDrainClosed(failure: landEnd.failure, draining: landEnd.draining) {
            if let caller { turn.reply(to: caller, .success(.frozen(closed))) }
            return false
        }
        guard generation > debugReleasedGeneration else {
            if let caller { turn.reply(to: caller, .success(.frozen(drainOutcome(.released, landEnd)))) }
            return false
        }
        debugFrozen = true
        debugActiveGeneration = generation
        // As `.syncDue`'s fold: an output for `.land` before it started is dropped silently.
        assert(turn.isLive(.land) || !assertsOnUnstartedLandKey, "KeeperModel: a fold drop emitted before .land was started")
        turn.emit(.dropFold, for: .land)
        guard debugInFlightWork > 0 else {
            if let caller { turn.reply(to: caller, .success(.frozen(drainOutcome(.drained, landEnd)))) }
            return false
        }
        guard let caller else { return false }
        // An expired budget with work in flight: `debugFreeze` returns false without waiting.
        guard timeout > .zero else {
            turn.reply(to: caller, .success(.frozen(drainOutcome(.timedOut, landEnd))))
            return false
        }
        // One timeout per caller, the barrier's (W7), as `debugFreeze` gives each call its own
        // deadline. A positive budget under 1 ns still parks: the barrier expires one at once,
        // so it is floored to 1 ns, and a release that steps first still wins (§2.1, MF-a).
        switch turn.wait(caller, on: .freeze, holding: .host(.freeze(generation: generation)), timeout: max(timeout, .nanoseconds(1))) {
        case .waiting:
            // The keeper numbers each drain wait (`debugFreeze`'s waiter ID): the same count here.
            debugNextWaiterID &+= 1
            return true
        case .refused(_, .cancelled):
            turn.reply(to: caller, .failure(CancellationError()))
        case .refused(_, .ended):
            // Unreachable: an ended core finished its drain, which `debugDrainClosed` refuses above.
            turn.reply(to: caller, .success(.frozen(drainOutcome(.released, landEnd))))
        case .refused(_, .noWaiter):
            break
        case .expired:
            // Unreachable under the floor; the barrier's answer for an expired budget.
            turn.reply(to: caller, .success(.frozen(drainOutcome(.timedOut, landEnd))))
        }
        return false
    }

    /// Releases every freeze caller, sorted by generation, then arrival (#953 S-f, S-2): one
    /// order at every bulk exit (the work's end, the resume, the stop and `endCore`), today's.
    /// `InputID` isn't `Comparable`, so arrival is the release's order (`InputID` order).
    mutating func releaseFreezeWaits(_ turn: inout Turn<KeeperModel>) -> [(generation: UInt64, caller: InputID)] {
        let released = flowHostRelease(where: { $0 == .freeze }, &turn)
        let keyed: [(generation: UInt64, offset: Int, caller: InputID)] = released.enumerated().map { offset, wait in
            guard case let .freeze(generation) = wait.payload.host else { preconditionFailure("#953: a .freeze wait holds its generation") }
            return (generation, offset, wait.caller)
        }
        let ordered = keyed.sorted { ($0.generation, $0.offset) < ($1.generation, $1.offset) }
        // The order the callers are answered in, for the cross-generation pin (#953 S-2).
        // Recorded only once a test installed the history (Review on #1100): unbounded otherwise.
        if !ordered.isEmpty { withTestHooks(turn.behavior) { $0.freezeReleaseGenerations?.append(contentsOf: ordered.map(\.generation)) } }
        return ordered.map { ($0.generation, $0.caller) }
    }

    /// `debugResume` as a step: the generation is released; when it is the one in effect, the
    /// land thaws, its held server inputs are appended (a tickless land's drain is scheduled, as
    /// the keeper's kick does), and the barrier's waiters are answered: the held intakes go on,
    /// and the freeze's callers get `.released` (or `.closed`).
    /// Returns the sequence the resume's kick waits on, which the caller registers.
    @discardableResult
    mutating func resumeStep(
        _ behavior: KeeperBehavior,
        _ turn: inout Turn<KeeperModel>,
        generation: UInt64,
        landEnd: DebugDrainLandEnd
    ) -> Int64? {
        debugReleasedGeneration = max(debugReleasedGeneration, generation)
        guard debugActiveGeneration == generation else { return nil }
        debugActiveGeneration = nil
        debugFrozen = false
        var kick: Int64?
        if !serverInputsHeldWhileFrozen.isEmpty {
            let last = serverInputsHeldWhileFrozen[serverInputsHeldWhileFrozen.count - 1].sequence
            pendingItems.append(contentsOf: serverInputsHeldWhileFrozen)
            serverInputsHeldWhileFrozen.removeAll()
            if behavior.isTickless {
                // The keeper's kick (`kickServerInputTurn`): a work count that ends once the turn
                // applying the last held input is recorded, so a freeze right after the resume
                // waits for it (Review on #948). On the core the kick's task is a wait on that
                // sequence, answered by the turn's step.
                debugBeginWork()
                kick = last
                if scheduleInputDrain() { turn.queue(.inputDrainDue, behind: .land) }
            }
        }
        // The held intakes go on at the handler's end (`releaseCoreHeldIntakes`).
        // As `debugResume`: every drain waiter is answered released (closed first), decided here.
        answerAllCoreFreezeWaits(&turn, landEnd, .released)
        return kick
    }

    /// The keeper's `endDebugFreezeForShutdown` (plan §11.1, arm 2): as `resumeStep`, except
    /// that the server inputs held while frozen stay out of the queue, for the drain to drop.
    /// The held intakes go on at the handler's end (`releaseCoreHeldIntakes`), behind the
    /// shutdown item this step appends on a tickless land (P11-2's batch order).
    mutating func endDebugFreezeForShutdown(_ turn: inout Turn<KeeperModel>, landEnd: DebugDrainLandEnd) {
        guard let generation = debugActiveGeneration else { return }
        debugReleasedGeneration = max(debugReleasedGeneration, generation)
        debugActiveGeneration = nil
        debugFrozen = false
        // Every parked waiter answers closed: the stop set `shutdownRequested` before this.
        answerAllCoreFreezeWaits(&turn, landEnd, .released)
    }

    /// Answers every parked freeze caller, `base` through the closed-first rule.
    mutating func answerAllCoreFreezeWaits(_ turn: inout Turn<KeeperModel>, _ landEnd: DebugDrainLandEnd, _ base: DebugDrainOutcome) {
        guard turn.waiterCount(on: .freeze) > 0 else { return }
        let outcome = drainOutcome(base, landEnd)
        for wait in releaseFreezeWaits(&turn) { turn.reply(to: wait.caller, .success(.frozen(outcome))) }
    }

    /// The keeper's closed-first rule (`KeeperModel.debugDrainOutcome`), with the land's end the
    /// step frame read from the side (`KeeperSideStore.debugDrainLandEnd`).
    func drainOutcome(_ base: DebugDrainOutcome, _ landEnd: DebugDrainLandEnd) -> DebugDrainOutcome {
        debugDrainOutcome(base, failure: landEnd.failure, draining: landEnd.draining)
    }

    /// The freeze callers whose wait a step ended: the in-flight work is 0 with their generation
    /// still in effect (the keeper's `debugEndWork` resumes its drain waiters at the same point).
    /// When the work reaches 0, `debugEndWork` answers every drain waiter, decided there:
    /// the generation in effect answers `.drained`, a stale one `.released` (Review on #948: a
    /// stale generation's caller is answered here, not at its timeout), both through the
    /// closed-first rule.
    /// `.joinCallerCancelled` (MF2 on #1004): a join parked on its player's leave whose caller's
    /// flag is set is voided, as at the release (`CancellationError`, its reservation and token
    /// ended); every other parked join waits again on its key. The flag decides, so a wake that
    /// lands after the join moved on finds nothing. `Turn.release` takes waits by key, not by
    /// caller, hence the re-wait (oldest first, as released).
    mutating func wakeCancelledLeaveWaits(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let released = flowHostRelease(where: { key in if case .leaveEnd = key { true } else { false } }, &turn)
        for wait in released {
            switch wait.payload.host {
            case .plain?, .freeze?, nil:
                preconditionFailure("K2-2: only leave waits are released here")
            case let .joinAfterLeave(decided, _)? where wait.cancelled || decided.call.callerCancelled:
                // As the release's check (`releaseEndedLeaveWaits`): the flag, or a raw
                // `.cancelsCall` join's own cancel.
                finishJoin(behavior, store, &turn, .failure(CancellationError()), decided: decided, caller: wait.caller)
            case let .joinAfterLeave(decided, _)?:
                // Each refusal as `joinDrive`'s first wait answers it (Review r8, should 1).
                switch turn.wait(wait.caller, on: wait.key, holding: wait.payload) {
                case .waiting:
                    break
                case .refused(_, .cancelled):
                    finishJoin(behavior, store, &turn, .failure(CancellationError()), decided: decided, caller: wait.caller)
                case .refused(_, .ended):
                    finishJoin(behavior, store, &turn, .failure(JoinError.landShuttingDown), decided: decided, caller: wait.caller)
                case .refused(_, .noWaiter):
                    finishJoin(behavior, store, &turn, .failure(CancellationError()), decided: decided, caller: nil)
                case .expired:
                    preconditionFailure("K2-2: a join's leave wait has no timeout")
                }
            }
        }
    }

    /// The owner's teardown of the core (plan §15, 4d-4): `Turn.endAll` closes the intake, so a
    /// later `.normal` call is refused `closed` (the facade answers each entry as the keeper's on
    /// a destroyed land), and ends the core's barrier waits (a rejoin parked on a leave steps
    /// `handleWaitEnded(.ended)`, b6; a later `wait` is refused `.ended`, b7). `endAll` would end the
    /// barrier's waits unanswered, so each kind is released and answered here first, in this
    /// step, in today's order (Review r3 and r4 on #1004; #953 §3): a freeze as its drain ended (`.closed` on a destroyed land),
    /// an initialization wait with its answer (or `closed` if it never ended), and the stops and
    /// drain waits `.done`.
    mutating func endCore(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let landEnd = store.debugDrainLandEnd
        for wait in releaseFreezeWaits(&turn) {
            let outcome = drainOutcome(wait.generation == debugActiveGeneration ? .drained : .released, landEnd)
            turn.reply(to: wait.caller, .success(.frozen(outcome)))
        }
        let initialized = releasePlainWaits(&turn, where: { $0 == .initialized })
        let initializedAnswer: Result<KeeperReply, any Error> = didInitialize ? initializationAnswer(behavior, store) : .failure(TurnError.closed)
        for caller in initialized { turn.reply(to: caller, initializedAnswer) }
        // A stop still waiting for its tick, its shutdown turn or its record keeps its callers:
        // `answerStopCallers` answers them once its record is taken, as the keeper returns only
        // after the record and the drain (Review r7 on #1004, should 1).
        // Only after a finished drain: an end before it (`.endCoreForTesting`, a teardown) would
        // strand them (Review r8, should 2).
        // A barrier wait can't outlive `endAll`, so the kept callers move to a plain array
        // (`stopCallersAfterEnd`, #953 §3.1), in arrival order.
        var done: [InputID] = []
        let stopCallers = releasePlainWaits(&turn, where: { $0 == .drained })
        if stopKeepsCallersAfterTheEnd { stopCallersAfterEnd += stopCallers } else { done = stopCallers }
        done += releasePlainWaits(&turn, where: { $0 == .drainEnded })
        done += releasePlainWaits(&turn, where: { $0 == .stopAfterInitialization })
        stopAwaitsInitialization = false
        // Every job wait is answered here, jobs still running or not: a job's result can still
        // step after `endAll` (`TurnActor`), but nothing waits on it. A caller that arrives later
        // is answered at once (`.awaitActionJobs`), the same rule.
        let jobWaiters = releasePlainWaits(&turn, where: { if case .actionJobs = $0 { true } else { false } })
        actionJobWaitsParked -= jobWaiters.count
        done += jobWaiters
        done += endedTestWaits(.inFlightWorkIdle, behavior, &turn)
        done += endedTestWaits(.inputDrainIdle, behavior, &turn)
        // A harness's settle is told the land ended, not that it settled (#1136).
        for caller in endedTestWaits(.settled, behavior, &turn) { turn.reply(to: caller, .success(.settle(.ended))) }
        // An ended core takes no record and ends no drain: its ticks' callers return.
        done += releasePlainWaits(&turn, where: { if case .tick = $0 { true } else { false } })
        // `endAll` closes every follow-up: no requested sync work is left to wait for. Its
        // waits leave the core's barrier here, answered, before `endAll` would end them.
        done += endedTestWaits(.requestedSyncWork, behavior, &turn)
        // The waiter counts' test waits: an ended core answers them, as `.awaitTest` does.
        done += endedTestWaits(.waitCount, behavior, &turn)
        for caller in done { turn.reply(to: caller, .success(.done)) }
        // A slot reader parked before the end, its slot with no record in flight (an early
        // `endCore` with the job held): nothing will fill the slot, so it throws now, as a read
        // arriving after the end does (`.awaitActionResult`, Review r1 on #1074). A reader whose
        // record is in flight keeps waiting: that record's handoff still steps and fills it.
        let inFlightRecords = inFlightRecordSequences
        let stranded: [(sequence: Int64, caller: InputID?)] = store.withSide { side in
            let sequences = side.coreInputReplies.slots.waits.keys.filter { !inFlightRecords.contains($0) }.sorted()
            return sequences.map { ($0, side.coreInputReplies.slots.waits.removeValue(forKey: $0) ?? nil) }
        }
        for (sequence, caller) in stranded {
            if let caller { turn.reply(to: caller, .success(.input(.failure(ActionResultUnavailable(sequence: sequence))))) }
        }
        // The armed empty-room timer would fire into an ended core: cancelled here, as the
        // keeper's deinit cancels its own (Review r4 on #1037). The ticket stays in its slot,
        // cancelled: the slot is the core's record of the last arm, which a test reads
        // (`destroyTimerForTesting()?.isCancelled`), and no step reads it after the end. A late
        // firing that was already in flight finds `.land` ended and returns.
        store.withSide { $0.destroyTicket?.cancel() }
        // The engine's end (#954 5b-2a): it drops the flow items still pending, each in its own
        // step (MF-4), ends every instance, and calls `turn.endAll()` itself.
        flowEndAll(&turn)
    }

    /// Whether `kind`'s count is at least `atLeast` (`.awaitWaitCount`); `.initialization` also
    /// once the initialization has ended, as the keeper's watcher returns then.
    /// `arrivals`: the store's test counts, read by the caller outside the hold.
    func waitCountReached(_ kind: KeeperWaitCount, atLeast: Int, arrivals: (initialization: Int, freezes: Int), _ turn: inout Turn<KeeperModel>) -> Bool {
        let leaveEndWaiters = leaveEndWaiterCounts(&turn)
        return Self.waitCountReached(kind, atLeast: atLeast, initialization: (arrivals.initialization, didInitialize),
                                     freezes: arrivals.freezes, joinsAwaitingTick: pendingJoinInputTurns, leaveEndWaiters: leaveEndWaiters)
    }

    /// The join flow's input turns waiting in `pendingItems` (`KeeperWaitCount.joinsAwaitingTick`).
    var pendingJoinInputTurns: Int {
        pendingItems.reduce(0) { count, item in
            guard case let .flowInputTurn(flowItem) = item else { return count }
            return flowInputTurnIsJoin(flowItem.engineSequence) ? count + 1 : count
        }
    }

    private static func waitCountReached(
        _ kind: KeeperWaitCount, atLeast: Int, initialization: (arrivals: Int, ended: Bool), freezes: Int, joinsAwaitingTick: Int, leaveEndWaiters: [PlayerID: Int]
    ) -> Bool {
        switch kind {
        case .initialization: initialization.arrivals >= atLeast || initialization.ended
        case .freezeRegistrations: freezes >= atLeast
        case let .leaveEnd(player): (leaveEndWaiters[player] ?? 0) >= atLeast
        case .joinsAwaitingTick: joinsAwaitingTick >= atLeast
        }
    }

    /// The joins waiting now on each leave in flight.
    private func leaveEndWaiterCounts(_ turn: inout Turn<KeeperModel>) -> [PlayerID: Int] {
        var counts: [PlayerID: Int] = [:]
        for (player, generation) in leavesInFlight {
            counts[player] = turn.waiterCount(on: .leaveEnd(player, generation: generation))
        }
        return counts
    }

    /// `endCore`'s release of one test-wait kind, before `endAll`: its callers, in `InputID`
    /// order, for the caller to answer `.done` in `endCore`'s order (#953 W1).
    mutating func endedTestWaits(_ kind: KeeperTestWaitKind, _ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) -> [InputID] {
        let released = flowHostRelease(where: { key in if case let .test(wait) = key { wait.kind == kind } else { false } }, &turn)
        endTestWaits(released, behavior)
        return released.map(\.caller)
    }

    /// Answers each `.awaitActionJobs` caller whose jobs have all left the job table, after a
    /// step (4d-5 PR B, B2): one release over every eligible key (#953 S-e), so callers come back
    /// in arrival order across keys. A key is eligible when its `through` is below every job
    /// left (W3).
    mutating func answerActionJobWaits(_ turn: inout Turn<KeeperModel>) {
        let oldestLeft = actionJobs.keys.min()
        let released = releasePlainWaits(&turn, where: { key in
            guard case let .actionJobs(through) = key else { return false }
            return oldestLeft.map { through < $0 } ?? true
        })
        actionJobWaitsParked -= released.count
        for caller in released { turn.reply(to: caller, .success(.done)) }
    }

    mutating func answerCoreFreezeWaits(_ turn: inout Turn<KeeperModel>, landEnd: DebugDrainLandEnd) {
        guard debugInFlightWork == 0, turn.waiterCount(on: .freeze) > 0 else { return }
        for wait in releaseFreezeWaits(&turn) {
            let outcome = drainOutcome(wait.generation == debugActiveGeneration ? .drained : .released, landEnd)
            turn.reply(to: wait.caller, .success(.frozen(outcome)))
        }
    }

    /// The job lane's effects and replies a step left on the core's side (K2-2 plan, commit 0):
    /// each start as `.actionJob`, each release as `.actionJobRelease`, then the slot waits a
    /// fill answered, in the order the step made them.
    mutating func runCoreJobEffects(_ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let (starts, releases, ready) = store.withSide { side in
            defer {
                side.coreInputReplies.jobStarts.removeAll()
                side.coreInputReplies.jobReleases.removeAll()
                side.coreInputReplies.slots.ready.removeAll()
            }
            return (side.coreInputReplies.jobStarts, side.coreInputReplies.jobReleases, side.coreInputReplies.slots.ready)
        }
        for start in starts { turn.run(.actionJob(start)) }
        for release in releases { turn.run(.actionJobRelease(sequence: release.sequence, release.abandonment)) }
        for (caller, outcome) in ready {
            if let caller { turn.reply(to: caller, .success(.input(outcome))) }
        }
    }

    mutating func answer(_ query: KeeperQuery, _ turn: inout Turn<KeeperModel>) -> KeeperAnswer {
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        let stepBaseline = behavior.reentrySentinel.reentryViolations
        // The facade's in-step debug reads answer from this copy (Review r4 on #1004).
        defer {
            store.debugMirror.debugFrozen = debugFrozen
            store.debugMirror.lastCommittedTickId = lastCommittedTickId
            store.debugMirror.syncsInTurn = store.withSide { $0.syncsInTurn(behavior) }
        }
        let answer = answerQuery(behavior, store, query)
        // A query step can fail the land (a refused `callOut` → `failLand`): its teardown, the
        // drop's failed waits and the rest of a step's end run here, as `handle`'s. A tick land's
        // job intake is this query's (`.admitAction`): its start runs here too.
        endOfStep(behavior, store, &turn, since: stepBaseline)
        return answer
    }

    private mutating func answerQuery(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ query: KeeperQuery) -> KeeperAnswer {
        switch query {
        case let .admitAction(envelope, caller, enforcingLimits, cancelled):
            // The keeper's `submit` on a tick land: the intake's segment, answered at once (the
            // append's ACK, or a job's `.pending`; jobs run on the core from K2-2).
            precondition(!behavior.isTickless, "K2-1: a tickless land's action is the .action input")
            let result = step(behavior, store) { m, side, outputs in
                Result {
                    try m.actionIntakeBody(behavior, &side, &outputs, envelope, playerID: caller.playerID, clientID: caller.clientID,
                                           sessionID: caller.sessionID ?? behavior.config.systemSessionID, ticket: caller.ticket, enforcingLimits: enforcingLimits, isTickless: false,
                                           callerCancelled: cancelled)
                }
            }
            return .actionSubmission(result.map { request in
                guard case let .done(submission) = request else { preconditionFailure("K2-1: a tick land's intake doesn't wait") }
                return submission
            })
        case let .admitServerInput(input):
            // A tickless land's intake is the `.serverInput` input (K2-2 plan §3.2): its kick
            // queues the drain, which a query can't.
            precondition(!behavior.isTickless, "a tickless land's server input is the .serverInput input")
            // The driver's segment S1 (`submitServerInputErased`): the check, the sequence and
            // the append in one body.
            return .serverInput(step(behavior, store) { m, side, outputs in m.serverInputIntake(behavior, &side, &outputs, input) })
        case let .admitClientEvent(event, caller):
            // A tick land's event (the keeper's `handleClientEvent` with a tick handler): the
            // intake's segment C1, queued for the next tick. A tickless land's is `.clientEvent`.
            precondition(!behavior.isTickless, "a tickless land's event is the .clientEvent input")
            let result = step(behavior, store) { m, side, _ in
                Result {
                    let awaited = try m.clientEventIntake(behavior, &side, event, playerID: caller.playerID, clientID: caller.clientID,
                                                          sessionID: caller.sessionID ?? behavior.config.systemSessionID, ticket: caller.ticket)
                    precondition(awaited == nil, "a tick land's event doesn't wait")
                }
            }
            return .clientEventQueued(result)
        case let .syncTurnTicket(port, owner):
            // The keeper's `syncTurnTicket(via:)`, in its order: a live land, not failed or
            // draining, then the port's witness for the owner, then the binding. The witness is
            // asked through `callOut` in the step's frame (Review r1 on #997, MF1): a callback
            // from it is refused by the facade (`refusesDuringStep`), and the refusal ends the land
            // here, before any binding. A state refusal runs no frame.
            guard acceptsSyncTurnState(behavior, store) else { return .syncTurnTicket(nil) }
            return .syncTurnTicket(step(behavior, store) { m, side, outputs in
                guard m.syncWitness(behavior, &side, &outputs, port, owner) else { return nil }
                guard m.bindSyncRequester(behavior, side, port) else { return nil }
                return m.syncBinding.current
            })
        case let .syncTurnNow(port, owner, reason, ticket):
            // The keeper's `syncTurnNow(via:reason:ticket:)`, in `acceptsSyncTurn`'s order: the
            // state's checks, then the witness, then the binding, the ticket and one sync-only
            // turn, all in the step. The witness goes through `callOut` (as `.syncTurnTicket`'s,
            // MF1). The body's own reads (`syncsInTurn`) read the stored binding (K2-2 commit
            // 3a), which the attach's witness set.
            let stateAccepts = acceptsSyncTurnState(behavior, store)
            return .syncTurn(step(behavior, store) { m, side, outputs in
                m.requestedSyncTurnsForTesting[reason, default: 0] += 1
                guard stateAccepts else { return .skipped }
                guard m.syncWitness(behavior, &side, &outputs, port, owner) else {
                    // A re-entry from the witness ended the land in this call (`callOut`): its
                    // caller gets the failure, as a re-entry from the phase answers, not a skip
                    // (K2-3; the land accepted the turn, so any failure now is this call's).
                    if let failure = side.failure { return .landFailed(failure) }
                    return .skipped
                }
                guard m.bindSyncRequester(behavior, side, port) else { return .skipped }
                if let ticket, !m.syncBinding.isCurrent(ticket) { return .skipped }
                // The keeper's consume (K2-2 commit 3c): an `.afterTurn` slot armed through this
                // port is taken before the phase, which may arm the next; the slot owns its work,
                // so it ends here and the slot's wake later finds nothing.
                if let pending = side.pendingSyncTurnAfterTurn,
                   ObjectIdentifier(pending.port as AnyObject) == ObjectIdentifier(port as AnyObject) {
                    side.pendingSyncTurnAfterTurn = nil
                    m.endRequestedSyncWorkOnCore()
                }
                return KeeperModel.syncOnlyTurnBody(&m, behavior, &side, &outputs, transport: port, joinSyncOnly: false)
            })
        case let .settle(port, owner, generation, deadline):
            let fence = KeeperSettleFence(generation: generation, deadline: deadline)
            // The keeper's `settleTurn(via:fence:)`: the body checks the land, the deadline and
            // the generation, and only then asks the witness, through `callOut`, so a re-entry
            // from it ends the land in this step (#948 round 2). `owner` stands in for the
            // keeper reference, which a core's side leaves empty: its staged closures must not
            // reach the source keeper.
            return .settle(step(behavior, store) { m, side, outputs in
                m.settleBody(behavior, &side, &outputs, port: port, fence: fence, owner: owner)
            })
        }
    }
}

extension KeeperModel {
    /// The keeper's `performInitialization` loop on the core (K2-2 commit 1a), one request at a
    /// time: an await becomes an effect whose result is the next input, and the finish, the
    /// keeper's turn of its own, is a second step in the same handler (`.finish`), never a
    /// queued input. The re-evaluation pair stays the keeper's (#612): a core keeper is live.
    mutating func initializeDrive(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ request: KeeperInitializeRequest) {
        switch request {
        case .checkReplayHeader, .runReplayBeforeTickZero:
            preconditionFailure("K2-2: a re-evaluation keeper's initialization stays on the keeper (#612)")
        case let .runResolvers(resolving):
            turn.run(.initializeResolvers(resolving))
        case let .submitRecord(record):
            let (_, submission) = stepSubmitting(behavior, store) { m, _, outputs in
                m.stageRecorderSubmission(behavior, record, endsTurn: behavior.isTickless, outputs: &outputs)
            }
            turn.run(.initializeRecord(submission: submission))
        case .finish:
            // A step of its own, right after OnInitialize's, in this same handler: the step that
            // returned `.finish` has ended, so its late backstop has run (T11), and nothing queued
            // steps in between, as on the keeper, whose `.finish` follows in the same actor turn
            // (Review on #966). No queue, so no refusal to drop.
            switch initializationPhase {
            case .finishing:
                let next = step(behavior, store) { m, side, outputs in m.initializeFinish(behavior, &side, &outputs) }
                initializeDrive(behavior, store, &turn, next)
            case .notStarted, .replaying, .resolving, .recording, .startingLoops, .done, .failed, .abandonedByDrain:
                preconditionFailure("the initialization's finish in phase \(initializationPhase)")
            }
        case .startLoops:
            // The loops are the owner's until #762: it configures them with this epoch (their
            // Tasks carry it on every `.tickDue` and `.syncDue`), then sends `.initializeDone`.
            // `.land` is started before `.initialize` is sent, as for every other emit on it
            // (`.syncDue`, `freezeStep`).
            assert(turn.isLive(.land) || !store.assertsOnUnstartedLandKey, "KeeperModel: .startLoops emitted before .land was started")
            loopEpoch &+= 1
            turn.emit(.startLoops(epoch: loopEpoch), for: .land)
        case .done:
            answerInitializationWaits(behavior, store, &turn)
            // A failed initialization tears down in this step, as the keeper's staged task does
            // (`initializeFail`'s stage finds no keeper on the core).
            if initializationPhase == .failed { tearDownAfterFailedInitialization(behavior, store, &turn) }
            beginStopAfterInitialization(behavior, store, &turn)
            endCoreAfterInitializationIfDue(behavior, store, &turn)
        }
    }

    /// The core's end that a drain finished during the initialization left for its end.
    mutating func endCoreAfterInitializationIfDue(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard endsCoreAfterInitialization else { return }
        endsCoreAfterInitialization = false
        endCore(behavior, store, &turn)
    }

    /// Maps one of the drain's requests (#944's `KeeperDrainRequest`) onto the core (plan §13.2), and
    /// sets the phase it leaves.
    mutating func drainDrive(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ request: KeeperDrainRequest) {
        switch request {
        case .waitForTick:
            // `.tickRecordTaken` resumes the drain once no tick is in flight.
            drainPhase = .waitingForTick
        case let .runDestroyResolvers(destroyStep):
            drainPhase = .destroyResolving(kind: destroyStep.kind.rawValue)
            turn.run(.destroyResolvers(destroyStep))
        case let .runAfterFinalize(finalizeStep):
            drainPhase = .afterFinalize
            // The scope opens here, with the side's drop counter (M9); the effect closes it.
            let (scoped, scope) = store.withSide { side in
                side.openStepScope(finalizeStep.ctx, random: finalizeStep.random, droppingInto: side.sharedDestroyHandlerOutputsDropped)
            }
            turn.run(.afterFinalize(finalizeStep, scoped: scoped, scope: scope))
        case .notifyTransport:
            drainPhase = .notifyingTransport
            let port = store.withSide { side in side.attachedTransport ?? side.sharedBoundRequester.port }
            turn.run(.notifyTransport(port: port))
        }
    }

    /// Parks `caller` on a production key with a `.plain` payload (#953 step 2): true when it
    /// waits. A refusal answers it as the core's end does (`answerEndedPlainWait`); its senders are
    /// `.ignoresCancel`, so a cancelled refusal is only answered, not expected.
    @discardableResult
    mutating func parkPlainWait(_ caller: InputID, on key: KeeperBarrierKey, _ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) -> Bool {
        switch turn.wait(caller, on: key, holding: .host(.plain)) {
        case .waiting:
            return true
        case .refused(_, .cancelled):
            turn.reply(to: caller, .failure(CancellationError()))
        case .refused(_, .ended):
            answerEndedPlainWait(caller, key, behavior, store, &turn)
        case .refused(_, .noWaiter):
            break
        case .expired:
            preconditionFailure("#953: \(key) has no timeout")
        }
        return false
    }

    /// Releases the `.plain` waits whose key matches, returning their callers in admission order
    /// (#953 step 2).
    mutating func releasePlainWaits(_ turn: inout Turn<KeeperModel>, where matches: (KeeperBarrierKey) -> Bool) -> [InputID] {
        let released = flowHostRelease(where: matches, &turn)
        // The exit witness (Review on #1100 MF-2): an explicit release, told apart from the
        // `.ended` backstop's answer (`handleWaitEnded`).
        if !released.isEmpty {
            withTestHooks(turn.behavior) { hooks in for wait in released { hooks.plainWaitReleases[wait.key.witnessKind, default: 0] += 1 } }
        }
        return released.map(\.caller)
    }

    /// A `.plain` wait the core's end refused or ended: a stop's caller is kept while its stop
    /// keeps its callers (`stopCallersAfterEnd`, #953 §3.1, the defensive way in), the rest are
    /// answered as `endCore` answers them.
    mutating func answerEndedPlainWait(_ caller: InputID, _ key: KeeperBarrierKey, _ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        if key == .drained && stopKeepsCallersAfterTheEnd {
            stopCallersAfterEnd.append(caller)
            return
        }
        // What an ended core answers a `.plain` production wait: the initialization's answer, or
        // `closed` if it never ended; `.done` for the rest (#953 §3).
        if key == .initialized {
            turn.reply(to: caller, didInitialize ? initializationAnswer(behavior, store) : .failure(TurnError.closed))
        } else {
            turn.reply(to: caller, .success(.done))
        }
    }

    /// The initialization ended (done or failed): its waiters are answered.
    mutating func answerInitializationWaits(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard turn.waiterCount(on: .initialized) > 0 else { return }
        let waiting = releasePlainWaits(&turn, where: { $0 == .initialized })
        let answer = initializationAnswer(behavior, store)
        for caller in waiting { turn.reply(to: caller, answer) }
    }

    /// The initialization's answer to a waiter, once it ended: `.done`, or its failure thrown, as
    /// the keeper's `ensureInitialized` throws `LandInitializationError` to every caller (K2
    /// §3.3.1, Review on #966). The error is the side's, looked up by the model's ID, as the
    /// keeper's `failure(for:path:sequence:)` does.
    mutating func initializationAnswer(_ behavior: KeeperBehavior, _ store: KeeperSideStore) -> Result<KeeperReply, any Error> {
        guard let id = initializationFailure else { return .success(.done) }
        if let error = store.withSide({ side in side.failures[id] }) { return .failure(error) }
        return .failure(noteFailureMiss(behavior, id, path: .initialization, sequence: nil))
    }

    /// A stop that arrived during the initialization begins at its end, after the waiters
    /// (`answerInitializationWaits`) and, on a failure, after the teardown's drain start, which
    /// it then joins.
    mutating func beginStopAfterInitialization(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard stopAwaitsInitialization else { return }
        stopAwaitsInitialization = false
        let waiting = releasePlainWaits(&turn, where: { $0 == .stopAfterInitialization })
        for caller in waiting { admitStop(behavior, store, &turn, caller: caller) }
        if waiting.isEmpty { admitStop(behavior, store, &turn, caller: nil) }
    }

    /// A stop after `ensureInitialized` (`forceShutdown`'s flight). A stop whose flight returned
    /// (`.ended`) is answered at once, as the keeper's finished `SingleFlight` returns (Review r1
    /// on #969, MF1, a late joiner after completion). Any other stop waits in `drained`: a stop
    /// in progress is joined, even when a drain that overtook it has finished (the keeper's
    /// second caller awaits the first's flight, which awaits its record; Review r2), and the
    /// first stop begins, whose arm 1 joins a drain already finished and is answered in the
    /// same step (`startDrainIfIdle`).
    mutating func admitStop(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, caller: InputID?) {
        if stopPhase == .ended {
            if let caller { turn.reply(to: caller, .success(.done)) }
            return
        }
        if let caller { parkPlainWait(caller, on: .drained, behavior, store, &turn) }
        guard stopPhase == .notStarted else { return }
        stopBegin(behavior, store, &turn)
    }

    /// `setTransport` as a step (K2-2 commit 3a), in the keeper's order. Once the destruction
    /// finished it attaches the released stand-in without asking the witness. Otherwise a live
    /// land asks `port`'s witness for `owner` through `callOut` (a re-entry from it ends the
    /// land in this step) and stops the process on a refusal, as the keeper's attach does. Then
    /// it stores the port and its answer, the fold flag and, for a port, `noteTransportBound`'s
    /// writes: a bound requester is let go and the binding rebinds. A detach doesn't rebind.
    /// The join's admission in a step frame (K2-2 commit 3b): `.notAdmitted` unless the stored
    /// binding says the attached port syncs in the turn; nil when the port's call was refused
    /// (a re-entry ended the land in it).
    mutating func admitJoiningBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ made: KeeperJoinDecided, joinSequence: Int64?, entryGeneration: Epoch) -> JoinAdmission? {
        guard side.storedSyncsInTurn, let port = side.attachedTransport else { return .notAdmitted }
        let mark = recorderSubmissionCount
        // The keeper's `recordsSyncStream`, read from the stored binding: the port can't ask the
        // keeper during the step (`admitJoiningSessionInStep`).
        let recordsSyncStream = behavior.config.mode == .live && behavior.reevaluationRecorder != nil
        switch callOut(behavior, &side, &outputs, { _, _ in
            port.admitJoiningSessionInStep(playerID: made.playerID, clientID: made.call.clientID, sessionID: made.call.sessionID, joinSequence: joinSequence, entryGeneration: entryGeneration, recordsSyncStream: recordsSyncStream)
        }) {
        case let .answered(answer):
            guard !answer.syncStreamDrafts.isEmpty else { return answer.admission }
            // Recorded here, before the join's seed, where the keeper records the entries its
            // admission submits. A factory that re-enters ends the land in this step, as
            // `submitSyncStream`'s body does.
            let before = behavior.reentrySentinel.reentryViolations
            recordSyncStream(behavior, side, answer.syncStreamDrafts)
            guard behavior.reentrySentinel.reentryViolations == before else {
                _ = applyReentryFailure(behavior, &side, &outputs)
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return nil
            }
            return answer.admission
        case .refused:
            // A tickless land's turn record ends here, as after `joinDecide`'s refusal.
            enqueueTicklessTurnEnd(behavior, side, since: mark)
            return nil
        }
    }

    /// The old session's retirement at the transport, in the step that removed its entry for a
    /// takeover (#1097 step 6, §4.7.4): through the attached port when it syncs in the turn (it
    /// shares the executor), never through the transport's membership queue, which the joining
    /// request holds across this join. The entries it made (the player's clear) are recorded
    /// here. A re-entry from the port ends the land in this step, as an admission's does; the
    /// kick's leave then finds the land draining.
    mutating func retireKickedSessionBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, playerID: PlayerID, sessionID: SessionID, joiningSessionID: SessionID, entryGeneration: Epoch) {
        guard side.storedSyncsInTurn, let port = side.attachedTransport else { return }
        let recordsSyncStream = behavior.config.mode == .live && behavior.reevaluationRecorder != nil
        guard case let .answered(retirement) = callOut(behavior, &side, &outputs, { _, _ in
            port.retireSessionInStep(playerID: playerID, sessionID: sessionID, entryGeneration: entryGeneration, joiningSessionID: joiningSessionID, recordsSyncStream: recordsSyncStream)
        }), !retirement.syncStreamDrafts.isEmpty else { return }
        // On a tickless land this step isn't an input turn, so the clear joins the recorder's
        // open record and is cut with the next turn's end: the kick's OnLeave input when it
        // queues one, else the join's own turn, else (the join failed and nothing was queued)
        // the next turn of the land, or a read of the frames or a save, which close the open
        // record. The clear is never lost; only where the record is cut differs.
        let before = behavior.reentrySentinel.reentryViolations
        recordSyncStream(behavior, side, retirement.syncStreamDrafts)
        if behavior.reentrySentinel.reentryViolations != before {
            _ = applyReentryFailure(behavior, &side, &outputs)
        }
    }

    /// Makes the requests of the follow-ups this step armed (K2-2 commit 3c), each a tracked
    /// request under `.land`, and cancels the open writer-drain requests a port attach left
    /// waiting on the old port. A request the core can't make (`.land` not live) is undone: its
    /// slot or binding cleared and its work ended, as an abandonment would.
    /// Returns the test-only intake close, which `endOfStep` makes last.
    mutating func makeStagedSyncFollowUps(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) -> Bool {
        let (staged, cancels, closes): ([(UInt64, KeeperCoreSyncFollowUp)], [RequestID], Bool) = store.withSide { side in
            // The test-only close, read in this borrow so it costs a step's end nothing more.
            let closes = side.coreInputReplies.closesIntakeForTesting
            if closes { side.coreInputReplies.closesIntakeForTesting = false }
            var cancels: [RequestID] = []
            if side.coreInputReplies.cancelsWriterDrains {
                side.coreInputReplies.cancelsWriterDrains = false
                cancels = side.coreInputReplies.syncFollowUps.values.compactMap { $0.kind == .writerDrain ? $0.request : nil }
            }
            let ids = side.coreInputReplies.stagedSyncFollowUps
            side.coreInputReplies.stagedSyncFollowUps.removeAll()
            return (ids.compactMap { id in side.coreInputReplies.syncFollowUps[id].map { (id, $0) } }, cancels, closes)
        }
        for request in cancels { turn.cancel(request) }
        for (id, record) in staged {
            if let request = turn.request(.syncFollowUp(id: id, record.kind, port: record.followUp.port), for: .land) {
                store.withSide { side in side.coreInputReplies.syncFollowUps[id]?.request = request }
            } else {
                // Unreachable until the core is first ended: `request` is nil only once `.land`
                // isn't live, and nothing ends it before commit 4's `endAll`.
                store.withSide { side in endSyncFollowUp(&side, id: id) }
            }
        }
        return closes
    }

    /// Ends a follow-up whose request was abandoned or never made: its record leaves, and the
    /// work it owns ends. An `.afterTurn` request only wakes the slot, which owns the work: the
    /// slot is cleared and its work ended if it is still armed (a second request then finds it
    /// gone). A binding follow-up owns its work: the binding clears if it is still the one.
    mutating func endSyncFollowUp(_ side: inout KeeperTurnSide, id: UInt64) {
        guard let record = side.coreInputReplies.syncFollowUps.removeValue(forKey: id) else { return }
        switch record.kind {
        case .afterTurn:
            guard side.pendingSyncTurnAfterTurn != nil else { return }
            side.pendingSyncTurnAfterTurn = nil
        case .writerDrain:
            if inTurnDrainRetryBinding == record.followUp.binding { inTurnDrainRetryBinding = nil }
        case .joinSync:
            if joinSyncTurnBinding == record.followUp.binding { joinSyncTurnBinding = nil }
        }
        endRequestedSyncWorkOnCore()
    }

    /// The core's `endRequestedSyncWork` (the keeper's also resumes its test waiters).
    mutating func endRequestedSyncWorkOnCore() {
        requestedSyncWork -= 1
        assert(requestedSyncWork >= 0, "requested sync work ended twice")
    }

    /// A follow-up's wake, in a step frame: the keeper's runner for its kind
    /// (`runPendingSyncTurnAfterTurn`, `runRetriedSyncOnlyTurn`, `runJoinSyncTurn`).
    /// The `.serverInput` step (K2-2 plan §3.2): the intake's segment S1 as it is, then the kick's
    /// wait. The kick began the work count (`kickServerInputTurn`); the wait ends it in the input
    /// turn that applies the sequence, as the resume's kick does. An input held by a freeze
    /// kicks nothing here, and the resume kicks it, so the work begins once per input.
    mutating func serverInputBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ input: any ServerInputPayload) -> ServerInputOutcome {
        let outcome = serverInputIntake(behavior, &side, &outputs, input)
        if let kick = side.coreInputReplies.serverInputKick {
            side.coreInputReplies.serverInputKick = nil
            side.coreInputReplies.waits[kick] = .serverInputKick
            scheduleInputDrain(side, &outputs)
        }
        return outcome
    }

    /// `.landFailure`'s body: the keeper's `submitLandFailure`, on the core.
    mutating func landFailureBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ failure: LandFailure) {
        guard behavior.config.mode == .live else { return }
        guard !side.isDraining else {
            behavior.logger.debug("A land failure after the land started ending; the first cause stays", metadata: [
                "failure": .string(failure.description),
            ])
            return
        }
        let sequence = self.sequence.take()
        pendingItems.append(.landFailure(KeeperPendingLandFailureItem(sequence: sequence, resolvedAtTick: lastCommittedTickId, failure: failure)))
        kickServerInputTurn(behavior, &side, &outputs, upTo: sequence)
        if let kick = side.coreInputReplies.serverInputKick {
            side.coreInputReplies.serverInputKick = nil
            side.coreInputReplies.waits[kick] = .serverInputKick
            scheduleInputDrain(side, &outputs)
        }
    }

    mutating func syncFollowUpDueBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, id: UInt64) {
        guard let record = side.coreInputReplies.syncFollowUps.removeValue(forKey: id) else { return }
        switch record.kind {
        case .afterTurn:
            // Consumed by an outside request meanwhile: retired without a turn.
            guard let followUp = side.pendingSyncTurnAfterTurn else { return }
            side.pendingSyncTurnAfterTurn = nil
            endRequestedSyncWorkOnCore()
            guard acceptsCoreFollowUp(behavior, side, followUp) else { return }
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: followUp.port, joinSyncOnly: false)
        case .writerDrain:
            if inTurnDrainRetryBinding == record.followUp.binding { inTurnDrainRetryBinding = nil }
            endRequestedSyncWorkOnCore()
            guard acceptsCoreFollowUp(behavior, side, record.followUp) else { return }
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: record.followUp.port, joinSyncOnly: false)
        case .joinSync:
            if joinSyncTurnBinding == record.followUp.binding { joinSyncTurnBinding = nil }
            endRequestedSyncWorkOnCore()
            guard !side.isDraining, let attached = side.attachedTransport else { return }
            let mark = recorderSubmissionCount
            guard let awaiting = joinsAwaitingSync(behavior, &side, &outputs, transport: attached) else {
                // A refused read ends a tickless land's turn record, as `joinDecide`'s does.
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return
            }
            guard awaiting, acceptsCoreFollowUp(behavior, side, record.followUp) else { return }
            joinSyncTurnsForTesting += 1
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: record.followUp.port, joinSyncOnly: false)
        }
    }

    /// The keeper's `acceptsSyncTurn(through:)` for a follow-up on a core: a live land, not failed
    /// or draining, the port this keeper syncs through (`bindSyncRequester`) and the binding
    /// current. The witness: for the attached port, the stored binding; a bound requester (never
    /// attached) passed its witness when `.syncTurnNow` bound it, and the answer is fixed.
    mutating func acceptsCoreFollowUp(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ followUp: SyncTurnFollowUp) -> Bool {
        guard behavior.config.mode == .live, side.failure == nil, !side.isDraining else { return false }
        if let attached = side.attachedTransport, ObjectIdentifier(attached as AnyObject) == ObjectIdentifier(followUp.port as AnyObject) {
            guard side.storedSyncsInTurn else { return false }
        }
        guard bindSyncRequester(behavior, side, followUp.port) else { return false }
        return syncBinding.isCurrent(followUp.binding)
    }

    /// `LandKeeper.requestJoinSyncTurn` in a step frame, in the method's order: the drain guard,
    /// then whether joins wait (the binding, then the port's `hasJoinsAwaitingSync`), then, with
    /// periodic sync, `periodicJoinSyncAllowed` (which reads the joins again, for the keeper's
    /// trace) and the coincident-sync guard, then one sync-only turn. The port's reads go through
    /// `callOut`, so a re-entry from one ends the land here.
    mutating func requestJoinSyncTurnBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs) {
        guard !side.isDraining, side.failure == nil, let transport = side.attachedTransport else { return }
        // A refused read ends a tickless land's turn record, as `joinDecide`'s refusal does.
        let mark = recorderSubmissionCount
        guard let awaiting = joinsAwaitingSync(behavior, &side, &outputs, transport: transport) else {
            enqueueTicklessTurnEnd(behavior, side, since: mark)
            return
        }
        guard awaiting else { return }
        if behavior.hasPeriodicSync {
            let syncPort = side.storedSyncsInTurn ? transport : nil
            guard let allowed = periodicJoinSyncAllowed(behavior, &side, &outputs, transport: syncPort) else {
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return
            }
            guard allowed, !inTurnSyncDue else { return }
            joinSyncRequestTurnsForTesting += 1
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: transport, joinSyncOnly: true)
        } else {
            joinSyncRequestTurnsForTesting += 1
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: transport, joinSyncOnly: false)
        }
    }

    /// The port's two reads go through `callOut`.
    mutating func setTransportBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ port: (any LandKeeperTransport)?, owner: any AnyObject & Sendable) {
        if destructionFinished {
            side.attachedTransport = side.releasedStandIn
            side.attachedSyncsInTurn = false
            transportRecordsFolds = false
            return
        }
        var answer = false, folds = false
        if let port, !(port is ReleasedLandTransport) {
            // In the keeper's order: the witness, its check (a trap), then the fold flag. A
            // refused call ends a tickless land's turn record, as `joinDecide`'s refusal does.
            let mark = recorderSubmissionCount
            switch callOut(behavior, &side, &outputs, { _, _ in port.runsSyncPhaseInTurn(of: owner) }) {
            case .refused:
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return
            case let .answered(read):
                answer = read
            }
            if behavior.config.mode == .live, !answer {
                fatalError(
                    "LandKeeper(\(behavior.config.actualLandID ?? behavior.ops.landID)): a live keeper's transport must run its sync phase in turn for this keeper; "
                        + "\(type(of: port)).runsSyncPhaseInTurn(of:) returned false. Attach the TransportAdapter built for this keeper, or no transport (#546 L2d)"
                )
            }
            switch callOut(behavior, &side, &outputs, { _, _ in port.recordsInTurnSyncFolds }) {
            case .refused:
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return
            case let .answered(read):
                folds = read
            }
        }
        side.attachedTransport = port
        side.attachedSyncsInTurn = answer
        transportRecordsFolds = folds
        // A detach rebinds nothing, as on the keeper: a retry bound to a requester stays current,
        // and one waiting on a detached port is refused at its wake (`acceptsCoreFollowUp`).
        // Only a port attach rebinds, so only it cancels the open writer-drain retries.
        guard port != nil else { return }
        if side.coreInputReplies.onCore { side.coreInputReplies.cancelsWriterDrains = true }
        hasHeldTransport = true
        side.sharedBoundRequester.object = nil
        syncBinding.rebind()
        // Row c (#1269): the attached adapter's entry notice sink is the keeper's from now on.
        if let port { bindEntryNoticeSink(behavior, of: port) }
    }

    /// `acceptsSyncTurn`'s first guard, read before a sync query's frame: a live land, not
    /// failed or draining.
    func acceptsSyncTurnState(_ behavior: KeeperBehavior, _ store: KeeperSideStore) -> Bool {
        behavior.config.mode == .live && store.withSide { side in side.failure == nil && !side.isDraining }
    }

    /// A sync query's witness (`runsSyncPhaseInTurn(of: owner)`), asked through `callOut` in the
    /// query's frame (Review r1 on #997, MF1): false when the port doesn't sync in turn for the
    /// owner, or when the call was refused (a re-entry ended the land in it). A refused call ends a
    /// tickless land's turn record, as `setTransportBody`'s does.
    mutating func syncWitness(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ port: any LandKeeperTransport, _ owner: any AnyObject & Sendable) -> Bool {
        let mark = recorderSubmissionCount
        switch callOut(behavior, &side, &outputs, { _, _ in port.runsSyncPhaseInTurn(of: owner) }) {
        case .refused:
            enqueueTicklessTurnEnd(behavior, side, since: mark)
            return false
        case let .answered(answer):
            return answer
        }
    }
}

// MARK: - The refusals

extension KeeperModel {
    /// Why a core refuses `input`, or nil: none since K2-2 commit 3c, whose follow-ups lifted the
    /// last shape (a tickless land with a transport, rev 3's MF6). Commit 4 deletes the check.
    func coreRefusal(_ behavior: KeeperBehavior, hasTransport: Bool, _ input: KeeperInput) -> KeeperCoreRefusalReason? {
        nil
    }
}

// MARK: - The steps

extension KeeperModel {
    /// One turn body in a core step, in the frame the keeper's `withTurn` runs (`KeeperTurnFrame`):
    /// the body borrows the model and the store's side; the flush and the late re-entry run
    /// after that borrow ends.
    mutating func step<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> R {
        stepSubmitting(behavior, store, body).result
    }

    /// One flow engine entry in a step's frame (#954 plan §7.5): the step's side is moved into
    /// the flow's frame (`consume`, P22) for the entry, with a fresh staging. After the entry the
    /// side is moved back, on every path (a reinitializing `defer` is refused at SIL, P22), and the
    /// staging is appended to the step's outputs if the entry committed, or dropped if it settled
    /// (`flows.stepSettled`). While the engine has the frame, `callOut` traps (rule 6: no link
    /// body makes an effectful port call).
    /// A flow item's input turn inside `applyInputs` (#954 5b-2a): the engine's entry in the
    /// batch's frame, and what it did. A settled step ends the batch; otherwise its commit
    /// answers go back to `applyInputs`, which sends them at the batch's end.
    mutating func flowInputTurnInBatch(
        _ item: KeeperPendingFlowInputTurnItem, _ frame: inout KeeperFlowFrame, _ turn: inout Turn<KeeperModel>
    ) -> KeeperFlowInputDisposition {
        let result = flowInputTurn(item.engineSequence, &frame, &turn)
        // The tickless drain's loop takes what this entry appended, or the next tick does.
        flowInputTurnAppended = false
        return flows.stepSettled ? .settled : .committed(handoffs: result.handoffs)
    }

    /// The drain's drop of the flow items still pending (#954 5b-2a, Review r1 MF1): each in the
    /// engine's own drop step, which answers its caller `landClosed` (MF-4).
    mutating func flowDropPendingInputTurns(_ turn: inout Turn<KeeperModel>) {
        for sequence in flowTakePendingInputTurns() { flowInputDropped(sequence, &turn) }
    }

    /// After a flow entry outside a batch: a tickless land's appended input turns get their
    /// drain (a tick land's next tick takes them). The engine appended them from its commit,
    /// where a forward has no frame (`flowAppendInputTurn`).
    mutating func flowKickInputTurns(_ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {
        guard flowInputTurnAppended else { return }
        flowInputTurnAppended = false
        guard behavior.isTickless else { return }
        if scheduleInputDrain() { turn.queue(.inputDrainDue, behind: .land) }
    }

    mutating func withFlowFrame(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ entry: (inout KeeperModel, inout KeeperFlowFrame) -> FlowEntryResult
    ) {
        step(behavior, store) { m, side, outputs in
            var frame = KeeperFlowFrame(held: consume side)
            m.flowFrameLent = true
            let result = entry(&m, &frame)
            m.flowFrameLent = false
            side = frame.held.take()!
            if !m.flows.stepSettled { outputs.append(frame.outputs) }
            // The step whose final check settles applies the failure, as `applyInputs` does
            // (Review's ruling on #1278 case 4, fail-stop): the land fails where the failure is
            // detected, not at the step a later submit wakes, which may never come. After the
            // staging is dropped, so failLand's resumes go into this step's outputs.
            if m.flows.stepSettled, side.failure == nil {
                guard let cause = side.sharedTransportFailure.failure else {
                    preconditionFailure("#954: a flow step settled with no failure in the mailbox or the drain flag")
                }
                m.failLand(behavior, &side, &outputs, cause, endsInputs: true, appliedInputs: false)
            }
            // A handoff comes only from a commit, and the join's commit runs in its input turn
            // (`applyInputs`, whose drain answers it): no entry outside a batch hands one off.
            precondition(result.handoffs.isEmpty, "#954: a keeper flow handed off a reply outside applyInputs' flow item")
        }
    }

    /// `step`, also returning the frame's last recorder submission (from any of its flushes), as
    /// the keeper's `withTurnSubmitting` does for the submission its caller awaits.
    mutating func stepSubmitting<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> (result: R, submission: RecorderSubmission?) {
        // The frame's isolation is nil here statically (a synchronous model method the core
        // calls), so the step checks its executor once at entry: the flush below then runs on
        // the owner's executor, checked, not assumed. The keeper's frame is isolated to the
        // keeper statically and has no such check.
        store.preconditionOnOwner()
        var violationsBefore = 0
        var submission: RecorderSubmission?
        let result = KeeperTurnFrame.run(
            behavior.reentrySentinel,
            flush: { outputs in
                // A copy, flushed after the borrow ends: a staged action finds neither the model
                // nor the side borrowed (KeeperTurnFrame's rule), as `flushOutsideTurn` does.
                let side = store.withSide { $0 }
                side.flush(&outputs)
                submission = outputs.lastSubmission ?? submission
            },
            lateReentry: { violationsBefore = $0 }
        ) { outputs in
            store.withSide { side in body(&self, &side, &outputs) }
        }
        // The keeper's `applyLateReentry`, after the frame: the closures above can't both hold
        // the model.
        applyLateReentryOutsideFrame(behavior, store, since: violationsBefore)
        return (result, submission)
    }

    /// The frame's backstop (`applyLateReentry`) applied outside a frame: a refusal counted since
    /// `violationsBefore` that nothing applied fails the land now, and its outputs are flushed
    /// after the side's borrow ends. Used after a frame, after a call made outside any frame (the
    /// sync handler, the fallback record encode) and at a step's end. Returns whether it failed
    /// the land.
    ///
    /// `endsTicklessTurn`: applied outside a body, it also ends a tickless land's turn record
    /// after the failure's record, as a body's refused call does (Review r2 on #997, S2). After a
    /// frame the frame's body decides that, so the frame passes false.
    @discardableResult
    mutating func applyLateReentryOutsideFrame(_ behavior: KeeperBehavior, _ store: KeeperSideStore, since violationsBefore: Int, endsTicklessTurn: Bool = false) -> Bool {
        guard behavior.reentrySentinel.reentryViolations != violationsBefore else { return false }
        let mark = recorderSubmissionCount
        guard var late = store.withSide({ side in applyLateReentry(behavior, &side, since: violationsBefore) }) else { return false }
        let side = store.withSide { $0 }
        side.flush(&late.outputs)
        KeeperModel.noteLateReentry(behavior, late.applied)
        if endsTicklessTurn { store.withSide { side in enqueueTicklessTurnEnd(behavior, side, since: mark) } }
        return true
    }

    /// A tick land's `.tickDue`: the driver's live tick (`runTick`) with the same segments, and
    /// the record's submission flushed in the step, where the keeper awaits it (plan §4.4: the
    /// recorder's serial sink keeps the order).
    mutating func tickDueStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, fold: PendingFold?, foldStart: ContinuousClock.Instant?) {
        guard let handler = behavior.ops.tick else {
            preconditionFailure("K2-1: a tickless land's tick is routed with the input drain")
        }
        // `stepTickOnce`'s call (a loop sends without one): answered when the tick ended.
        let caller = turn.input
        guard tickAdmit() == .admitted else {
            if let caller { turn.reply(to: caller, .success(.done)) }
            return
        }
        guard let tickId = store.withSide({ side in tickStart(side) }) else {
            store.withSide { side in debugEndWork(&side) }
            if let caller { turn.reply(to: caller, .success(.done)) }
            return
        }
        // `runTick` fires it right before the turn; `tickTurnBody` fires only "turn-end".
        store.withSide { side in side.probe?("turn-begin") }
        let output = step(behavior, store) { m, side, outputs in
            m.tickTurnBody(behavior, &side, &outputs, handler: handler, tickId: tickId,
                           transport: side.storedSyncsInTurn ? side.attachedTransport : nil, fold: fold, foldStart: foldStart,
                           flowInputTurn: { m, frame, item in m.flowInputTurnInBatch(item, &frame, &turn) },
                           sendFlowReply: { caller, reply in turn.reply(to: caller, reply) })
        }
        let (_, submission) = stepSubmitting(behavior, store) { m, _, outputs in
            m.stageRecorderSubmission(behavior, output.record, endsTurn: behavior.isTickless, outputs: &outputs)
        }
        // The tick-record hold (K2-2 commit 1b, plan §13.1): as `runTick` holds `ticksInFlight`
        // and the work count across `submitTurnRecord`'s await, a tick with a submission ends in
        // `.tickRecordTaken`'s step. Without one it ends here, in this step, as before.
        if let submission {
            if let caller, parkPlainWait(caller, on: .tick(tickId), behavior, store, &turn) { store.testHooks.tickWaitParked?() }
            turn.run(.awaitTickRecord(submission: submission, tickId: tickId))
        } else {
            endTick(behavior, store, &turn)
            if let caller { turn.reply(to: caller, .success(.done)) }
        }
    }

    /// Answers the `stepTickOnce` callers whose tick ended (4d-5 PR B): on a tick land the caller
    /// of `tickId` only, since each tick's `.awaitTickRecord` is its own effect and overlapping
    /// ticks' records can be taken out of order (Review r2 on #1063, MF1); on a tickless land
    /// (`tickId` nil) the one whose drain ended.
    mutating func answerTickWaits(_ turn: inout Turn<KeeperModel>, through tickId: Int64?) {
        // By its one key: O(1) when nobody waits on this tick, as the array's `isEmpty` was.
        guard turn.waiterCount(on: .tick(tickId)) > 0 else { return }
        for caller in releasePlainWaits(&turn, where: { $0 == .tick(tickId) }) { turn.reply(to: caller, .success(.done)) }
    }

    /// A tick land's tick ends: its in-flight count, then its work (`runTick`'s two `defer`s, in
    /// their order), then the waits that read either: the drain's `.waitForTick` and the freeze.
    mutating func endTick(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let idle = tickEnd()
        store.withSide { side in debugEndWork(&side) }
        // Plan §13.1's order: the freeze's work wait is answered at the count's zero, before the
        // drain or the stop goes on in this step (Review r1 on #969). The side is read only when
        // a freeze caller is parked.
        if turn.waiterCount(on: .freeze) > 0 { answerCoreFreezeWaits(&turn, landEnd: store.debugDrainLandEnd) }
        if idle, drainPhase == .waitingForTick {
            let request = step(behavior, store) { m, side, outputs in
                m.drainAfterTicks(behavior, &side, &outputs, dropFlowInputs: { m in m.flowDropPendingInputTurns(&turn) })
            }
            drainDrive(behavior, store, &turn, request)
        }
        if idle, stopPhase == .waitingForTick {
            stopAfterTicks(behavior, store, &turn)
        }
    }

    /// `runForceShutdown`'s first segment (plan §11.1, arms 1 and 2).
    mutating func stopBegin(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let draining = store.withSide { side in side.isDraining }
        // Arm 1: no turn when the drain has started, the initialization failed (#104), or in
        // re-evaluation. The players are cleared and the drain runs or is joined.
        guard drainPhase == .notStarted, !draining, initializationFailure == nil, behavior.config.mode == .live else {
            step(behavior, store) { m, side, _ in
                m.players.removeAll()
                m.noteEntriesCleared(behavior)
                side.playerServices.removeAll()
                m.rejoinReservations.removeAll()
                m.dropPendingInputs(behavior, &side, reason: "forceShutdown")
            }
            stopStartsDrain(behavior, store, &turn)
            return
        }
        // Arm 2: the stop commits first, tick and tickless lands alike (`shutdownRequested`: no
        // tick starts, and every drain caller answered from here on answers closed, #730). Then
        // the freeze ends; its held intakes re-enter behind the shutdown, at this step's end
        // (`releaseCoreHeldIntakes`), and the server inputs held while frozen stay out of the
        // queue for the drain to drop.
        shutdownRequested = true
        endDebugFreezeForShutdown(&turn, landEnd: store.debugDrainLandEnd)
        if behavior.ops.tick != nil {
            store.withSide { side in side.probe?("shutdown-stop-gate") }
            if ticksInFlight > 0 {
                stopPhase = .waitingForTick
            } else {
                stopAfterTicks(behavior, store, &turn)
            }
        } else {
            step(behavior, store) { m, side, _ in
                let sequence = m.sequence.take()
                m.pendingItems.append(.shutdown(KeeperPendingShutdownItem(sequence: sequence, resolvedAtTick: m.lastCommittedTickId)))
                side.probe?("shutdown-queued")
            }
            // The input turn that applies the item resumes the stop (`resumeStopAfterShutdownTurn`
            // at the handler's end), or a drain that dropped the item, which the stop joins.
            stopPhase = .awaitingShutdownTurn
            if scheduleInputDrain() { _ = turn.queue(.inputDrainDue, behind: .land) }
        }
    }

    /// A tickless land's stop, at the end of any step: the shutdown item's input turn applied
    /// (`completeShutdownTurn` set `shutdownTurnApplied`), or a drain that started dropped it.
    /// The keeper's `shutdownTurnWaiters`, as model state read after each step instead of a
    /// continuation. The keeper's `.shutdownTurnApplied` window is the owner's held drain start
    /// here (the harness's `armedDrainStartGate`); the facade's own hold is commit 4's.
    mutating func resumeStopAfterShutdownTurn(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard stopPhase == .awaitingShutdownTurn, shutdownTurnApplied || drainPhase != .notStarted else { return }
        stopStartsDrain(behavior, store, &turn)
    }

    /// A tick land's stop once no tick is in flight: the shutdown turn between ticks, unless a
    /// drain started during the wait, which is joined instead.
    mutating func stopAfterTicks(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let draining = store.withSide { side in side.isDraining }
        guard drainPhase == .notStarted, !draining else {
            stopStartsDrain(behavior, store, &turn)
            return
        }
        let record = step(behavior, store) { m, side, outputs in m.shutdownTurnBetweenTicksBody(behavior, &side, &outputs) }
        guard let record else {
            stopStartsDrain(behavior, store, &turn)
            return
        }
        let (_, submission) = stepSubmitting(behavior, store) { m, _, outputs in
            m.stageRecorderSubmission(behavior, record, endsTurn: false, outputs: &outputs)
        }
        if let submission {
            stopPhase = .recording
            turn.run(.shutdownRecord(submission: submission))
        } else {
            stopStartsDrain(behavior, store, &turn)
        }
    }

    /// `shutdownIfIdle(cause: .forceShutdown)` on the core: joins a started drain, or, on an
    /// empty land, sets the drain flag in this step, releases the held inputs, ends the leaves in
    /// flight and the action jobs, and asks the owner to start the drain (M7). Callers wait in
    /// the barrier's `.drained`.
    mutating func stopStartsDrain(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        stopPhase = .draining
        startDrainIfIdle(behavior, store, &turn, cause: .forceShutdown)
    }

    /// The failed initialization's teardown (`tearDownAfterFailedInitialization`), in the step
    /// that failed it, on the core (plan §13.2): the players are cleared, the pending inputs
    /// dropped, and the drain starts.
    mutating func tearDownAfterFailedInitialization(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        step(behavior, store) { m, side, _ in
            m.players.removeAll()
            m.noteEntriesCleared(behavior)
            side.playerServices.removeAll()
            m.rejoinReservations.removeAll()
            m.dropPendingInputs(behavior, &side, reason: "initialization failed")
        }
        startDrainIfIdle(behavior, store, &turn, cause: .initializationFailed)
    }

    /// `shutdownIfIdle(cause:)` on the core.
    mutating func startDrainIfIdle(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, cause: LandDestructionCause) {
        // A drain in progress is joined: its `.drainFinished` answers the callers. Keyed on the
        // drain's request, as the keeper's on `drainTask`, not on `isDraining`: the shutdown turn
        // (`completeShutdownTurn`) sets the flag before any drain runs.
        guard !drainRequested else {
            // A drain that already finished answers its joiners now (MF1).
            if drainPhase == .finished { answerStopCallers(&turn) }
            return
        }
        // A stored land failure takes precedence over an ordinary drain, whoever claims one (a
        // stop admitted in the step that failed the land, such as OnInitialize's late re-entry):
        // the failure's teardown is the drain, and this caller joins it, as the keeper's stop
        // joins the drain `failLand` staged in the failing segment (Review r2 on #969, MF1).
        startFailureTeardownIfNeeded(behavior, store, &turn)
        guard !drainRequested else { return }
        guard players.isEmpty else {
            // As the keeper: `shutdownIfIdle` returns without a drain, and so does the stop.
            answerStopCallers(&turn)
            return
        }
        step(behavior, store) { m, side, _ in
            side.sharedDrainFlag.set(cause: cause)
            m.releaseHeldInputsForDrain(behavior, &side)
            m.endAllLeavesInFlight(&side)
            m.cancelAllActionJobs(behavior, &side)
        }
        // The owner holds `.drainStart`, cancels its loops, then sends `.drainStart` (M7).
        drainRequested = true
        store.withSide { $0.sharedDrainFlag.noteDrainRequested() }
        turn.emit(.drainStarting, for: .land)
    }

    /// The drain's callers are answered; a stop that was draining has returned (`.ended`), so a
    /// later one is answered at once. A stop still before its drain (waiting for its tick, its
    /// shutdown turn or its record) isn't answered here: the keeper's `forceShutdown` awaits
    /// that step first, so its callers stay in `drained`, and the step that moves it on
    /// (`stopAfterTicks`, `resumeStopAfterShutdownTurn`, `.shutdownRecorded`) reaches
    /// `stopStartsDrain`, which joins the finished drain and answers them. In 1b no drain can
    /// finish under such a stop (a land failure after the shutdown turn is refused by
    /// `setFailed`); commit 4's empty-room timer can start one during a tick stop's record
    /// (Review r3 on #969).
    /// Whether a stop still waiting for its tick, its shutdown turn or its record keeps its
    /// callers past the core's end (`endCore`), for `answerStopCallers` once its record is taken.
    /// Only after a finished drain: an end before it would strand them.
    var stopKeepsCallersAfterTheEnd: Bool {
        switch stopPhase {
        case .waitingForTick, .awaitingShutdownTurn, .recording: drainPhase == .finished
        case .notStarted, .draining, .ended: false
        }
    }

    mutating func answerStopCallers(_ turn: inout Turn<KeeperModel>) {
        switch stopPhase {
        case .waitingForTick, .awaitingShutdownTurn, .recording: return
        case .notStarted, .draining, .ended: break
        }
        if stopPhase == .draining { stopPhase = .ended }
        // After the core's end the barrier holds none: its callers are the kept ones (§3.1).
        let waiting = stopCallersAfterEnd + releasePlainWaits(&turn, where: { $0 == .drained })
        stopCallersAfterEnd.removeAll()
        for caller in waiting { turn.reply(to: caller, .success(.done)) }
    }

    /// A land failure's teardown on the core (the keeper's `runFailureTeardown`, which
    /// `failLand` stages through `keeperReference`, empty on the core): at the end of the step
    /// that failed the land, the owner tells the port (`landDidFail`), then starts the drain
    /// (M7). An initialization that only failed (a `validate` throw or a resolver's
    /// `.failLand`) stores no land failure, so its own teardown
    /// (`tearDownAfterFailedInitialization`) claims an ordinary drain. One that also failed the
    /// land (OnInitialize's `validate` re-enters, then throws) takes the failure's teardown, as
    /// the keeper's `failLand` stages it as the drain in that segment; the drain still skips the
    /// destroy handlers on the initialization's failure (Review r3 on #969).
    mutating func startFailureTeardownIfNeeded(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard !drainRequested else { return }
        guard let (failure, port) = store.withSide({ side in side.failure.map { ($0, side.attachedTransport ?? side.sharedBoundRequester.port) } }) else { return }
        drainRequested = true
        store.withSide { $0.sharedDrainFlag.noteDrainRequested() }
        turn.emit(.failureTeardown(failure, port: port), for: .land)
    }

    /// `.syncDue`: the driver's `runSync` with the same segments. Returns the fold the driver keeps
    /// when the sync folds into the tick due next; nil otherwise.
    mutating func syncDueStep(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        now fixedNow: ContinuousClock.Instant?,
        tickDeadline: ContinuousClock.Instant?,
        foldPending: Bool
    ) -> PendingFold? {
        // The only sync while frozen is the settle cycle run by the transport.
        guard !debugFrozen else { return nil }
        if let handler = behavior.ops.sync {
            // The handler runs outside any frame: a refusal from a callback in it ends the land
            // here, before the sync-only turn below reads the failure (Review r1 on #997, MF1).
            // A failed land then ends its tickless turn record and neither folds nor syncs (Review
            // r2 on #997, S2).
            let violationsBefore = behavior.reentrySentinel.reentryViolations
            store.withSide { side in runSyncHandler(behavior, side, handler) }
            if applyLateReentryOutsideFrame(behavior, store, since: violationsBefore, endsTicklessTurn: true) { return nil }
        }
        guard let transport = store.withSide({ side in side.storedSyncsInTurn ? side.attachedTransport : nil }) else { return nil }
        // Read after the sync handler, as `runSync` reads it: a slow handler moves time toward
        // the tick (Review r1 on #1074, L4).
        let now = fixedNow ?? store.testHooks.syncNowForTesting?() ?? ContinuousClock.now
        // The coincident-sync rule, as in `runSync`: a tick due within the window takes the sync.
        if let deadline = tickDeadline, deadline - now <= behavior.coincidentSyncWindow {
            return foldSyncIntoTick(now: now, deadline: deadline, foldPending: foldPending)
        }
        // The sync-only turn's guard: a failed land sends nothing more.
        guard store.withSide({ side in side.failure }) == nil else { return nil }
        step(behavior, store) { m, side, outputs in
            _ = KeeperModel.syncOnlyTurnBody(&m, behavior, &side, &outputs, transport: transport, joinSyncOnly: false)
        }
        return nil
    }

    /// A tickless land's `.tickDue`: the driver's tickless branch of `runTick`. The tick counts as
    /// in-flight work until the drain it scheduled ends (`inputDrainStep`); a tick that finds a
    /// drain scheduled ends its work at once, as `runTick`'s defer does.
    /// `stepTickOnce`'s caller returns at once when no drain started here, and at the end of the
    /// drain it started otherwise, as `runTick` returns after `runInputDrain`.
    mutating func ticklessTickStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let caller = turn.input
        guard tickAdmit() == .admitted else {
            if let caller { turn.reply(to: caller, .success(.done)) }
            return
        }
        guard scheduleInputDrain() else {
            store.withSide { side in debugEndWork(&side) }
            if let caller { turn.reply(to: caller, .success(.done)) }
            return
        }
        // Parked before the drain's step, which can release it (#953 S2).
        let parked = caller.map { parkPlainWait($0, on: .tick(nil), behavior, store, &turn) } ?? false
        inputDrainStep(behavior, store, &turn, endsTickWork: true)
        // The park signal only for a caller still waiting after the drain's step: a drain that
        // ended in it answered the caller already (Review r2 on #1063). One tickless tick runs at
        // a time (a second finds the drain scheduled and returns), so the key's count is this
        // caller's.
        if parked, turn.waiterCount(on: .tick(nil)) > 0 { store.testHooks.tickWaitParked?() }
    }

    /// One pass of the keeper's `runInputDrain` loop. A batch whose record holds entries is
    /// submitted, and its callers resume once the recorder took it (`.awaitRecordTaken`, then
    /// `.recordTaken`); a batch with an empty record resumes them in this step. With no batch
    /// left, the drain ends, and so does the tick's in-flight work when the drain was a tick's
    /// (`endsTickWork`; a drain a flow's wait scheduled has none, as the keeper's task).
    mutating func inputDrainStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, endsTickWork: Bool) {
        while true {
            // A drain requested (`startDrainIfIdle`) closed intake in its step; the owner starts
            // it later (`.drainStart`). A step in between applies no new batch: the drain's start
            // drops the pending inputs (`dropPendingInputs`), and callers still waiting for theirs
            // to apply get `.landClosed` (#1092).
            let batch = drainRequested ? [] : nextInputTurnBatch(limit: KeeperModel.inputTurnBatchLimit)
            guard !batch.isEmpty else {
                // The keeper's drain end: the flag, then the probe. Its idle waiters are answered
                // at the step's end (`.awaitInputDrainIdle`, Review r2 on #1074). The drain's
                // `.inputDrain` hold is the actor's alone: the core never takes it.
                endInputDrain()
                store.withSide { side in side.probe?("input-drain-end") }
                if endsTickWork {
                    store.withSide { side in debugEndWork(&side) }
                    answerTickWaits(&turn, through: nil)
                }
                return
            }
            let mark = recorderSubmissionCount
            // The encode runs the payloads' own `encode(to:)`, user code, outside any frame: a
            // refusal from a callback in it ends the land here, before the batch's turn, which the
            // failure dropped (Review r2 on #997, MF1). The drain then finds no batch and ends.
            let violationsBeforeEncode = behavior.reentrySentinel.reentryViolations
            let preparedRecordBytes = KeeperModel.prepareFallbackRecordBytes(behavior, batch)
            if applyLateReentryOutsideFrame(behavior, store, since: violationsBeforeEncode, endsTicklessTurn: true) { continue }
            let outcome = step(behavior, store) { m, side, outputs in
                m.inputTurnBody(behavior, &side, &outputs, batch, removingFromQueue: true, preparedRecordBytes: preparedRecordBytes,
                                flowInputTurn: { m, frame, item in m.flowInputTurnInBatch(item, &frame, &turn) },
                                sendFlowReply: { caller, reply in turn.reply(to: caller, reply) })
            }
            if !outcome.record.isEmpty {
                let (_, submission) = stepSubmitting(behavior, store) { m, _, outputs in
                    m.stageRecorderSubmission(behavior, outcome.record, endsTurn: behavior.isTickless, outputs: &outputs)
                }
                // The results ride the effect (item 15): out of `inputTurnResults`, with each held
                // failure owned by `inFlightRecordResults` until `.recordTaken` (K22-Q5).
                var results: [Int64: InputResult] = [:]
                for item in outcome.appliedItems {
                    guard let result = inputTurnResults.removeValue(forKey: item.sequence) else { continue }
                    if case .failed(let id) = result { inFlightRecordResults[id] = item.sequence }
                    results[item.sequence] = result
                }
                inFlightRecordSequences.append(contentsOf: outcome.appliedItems.map(\.sequence))
                turn.run(.awaitRecordTaken(submission: submission, applied: outcome.appliedItems, results: results, endsTickWork: endsTickWork))
                return
            }
            let waits = store.withSide { side in
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return resumeInputTurnWaiters(behavior, &side, for: outcome.appliedItems)
            }
            answerCoreInputWaits(behavior, store, &turn, waits)
        }
    }
}

// MARK: - The join and leave flows (plan §4.3, the reply plumbing)

extension KeeperModel {
    typealias KeeperSegment<R> = (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) throws -> R

    /// The keeper's `joinReportingAdmission` loop from `segment` on, in this step, until the
    /// join's next await (a `run`, or an input-turn wait) or its end. `decided`: the attempt's
    /// decision once J2 made it; its reservation and arrival token are ended on every exit
    /// (`finishJoin`), as the keeper's `defer` does. The `.join` hold is the keeper's test
    /// hold, not a step's.
    mutating func joinDrive(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        call: KeeperJoinCall,
        caller: InputID?,
        decided: KeeperJoinDecided?,
        _ segment: KeeperSegment<KeeperJoinRequest>
    ) {
        var decided = decided
        var next = step(behavior, store) { m, side, outputs in Result { try segment(&m, &side, &outputs) } }
        while true {
            let request: KeeperJoinRequest
            switch next {
            case let .failure(error):
                finishJoin(behavior, store, &turn, .failure(error), decided: decided, caller: caller)
                return
            case let .success(value):
                request = value
            }
            switch request {
            case .runCanJoinResolvers:
                turn.run(.join(request, .canJoinResolvers(call), caller: caller))
                return
            case let .holdThenKickCheck(made):
                // J2 took the reservation and the arrival in the segment that just ended.
                decided = made
                // No flag check here: on the core J2 and J2b run in the step that read the flag
                // (the `.join` step or CanJoin's completion), so a check here could only see a
                // cancel set during J2 from another thread (Review r8 on #1004).
                next = step(behavior, store) { m, side, outputs in Result { try m.joinKickCheck(behavior, &side, &outputs, made) } }
            case let .awaitLeave(made, leavingGeneration):
                // A join waiting for its player's leave in flight (#943) waits in the core's
                // barrier (#953) on the leave's end; the step that ends the leave releases it
                // (`releaseEndedLeaveWaits`), and J2c runs with the payload. The reservation and
                // the arrival token stay with the payload until the join ends.
                guard let caller else {
                    // Every core join is a call (`.join`'s step has its input's caller).
                    preconditionFailure("K2-2: a join that waits for a leave has a caller")
                }
                let payload = KeeperModel.BarrierPayload.host(.joinAfterLeave(made, leavingGeneration: leavingGeneration))
                switch turn.wait(caller, on: .leaveEnd(made.playerID, generation: leavingGeneration), holding: payload) {
                case .waiting:
                    store.withSide { side in side.probe?("join-awaits-leave") }
                case .refused(_, .cancelled):
                    // A join already cancelled never registers.
                    finishJoin(behavior, store, &turn, .failure(CancellationError()), decided: made, caller: caller)
                case .refused(_, .ended):
                    // After the core ended (`endCore`, 4d-4): only `Turn.endAll()` makes `wait`
                    // refuse `.ended`. A drain can't reach it (its start ends every leave in
                    // flight first); `.endCoreForTesting` does. The keeper's answer (barrier plan
                    // §4.1, b7).
                    finishJoin(behavior, store, &turn, .failure(JoinError.landShuttingDown), decided: made, caller: caller)
                case .refused(_, .noWaiter):
                    // Its caller has no waiter (cancelled while the join's resolvers ran, or
                    // answered): no reply, the reservation and the token end.
                    finishJoin(behavior, store, &turn, .failure(CancellationError()), decided: made, caller: nil)
                case .expired:
                    preconditionFailure("K2-2: a join's leave wait has no timeout")
                }
                return
            case let .kick(made, oldClientID, oldSessionID, kickedGeneration):
                // The kick is the leave flow, nested, of the kicked entry alone: L1 in this
                // step; J2c runs when it ends.
                // The removal segment also retires the old session at the transport (#1097 step
                // 6, §4.7.4): from here on it owns no player, so no later sync addresses it,
                // whether or not this join succeeds.
                let leave = step(behavior, store) { m, side, outputs in
                    let request = m.leaveBegin(behavior, &side, &outputs, playerID: made.playerID, clientID: oldClientID, sessionID: oldSessionID, entryGeneration: kickedGeneration)
                    // A session's own rejoin (the kicked entry's session is the one joining) has
                    // no old session to retire: its socket is the joiner's.
                    if let oldSessionID, oldSessionID != made.call.sessionID, m.players[made.playerID] == nil {
                        m.retireKickedSessionBody(behavior, &side, &outputs, playerID: made.playerID, sessionID: oldSessionID, joiningSessionID: made.call.sessionID, entryGeneration: kickedGeneration)
                    }
                    return request
                }
                leaveDrive(behavior, store, &turn, leave, .joinAfterKick(made, kickedGeneration: kickedGeneration, caller: caller))
                return
            case let .admit(made, joinSequence, entryGeneration):
                // The transport's admission (K2-2 commit 3b), in its own step frame: the stored
                // binding says whether the port syncs in the turn, and the port is called through
                // `callOut`. A re-entry from the admission ends the land in this step (plan
                // §3.6), and the join ends `landShuttingDown`, its reservation and arrival token
                // with it (`finishJoin`).
                let admitted: JoinAdmission? = step(behavior, store) { m, side, outputs in
                    m.admitJoiningBody(behavior, &side, &outputs, made, joinSequence: joinSequence, entryGeneration: entryGeneration)
                }
                guard let admission = admitted else {
                    finishJoin(behavior, store, &turn, .failure(JoinError.landShuttingDown), decided: made, caller: caller)
                    return
                }
                guard let joinSequence else {
                    // J3b: no OnJoin input.
                    finishJoin(behavior, store, &turn, .success(.inserted(entryGeneration: entryGeneration, admitted: admission.isAdmitted)), decided: decided, caller: caller)
                    return
                }
                // An admission that completes in the turn schedules the input drain in the step
                // (`joinAfterAdmission`); on a core the flag's setter queues `.inputDrainDue`.
                let drainWasScheduled = inputDrainScheduled
                next = .success(step(behavior, store) { m, side, outputs in
                    m.joinAfterAdmission(behavior, &side, &outputs, made, sequence: joinSequence, entryGeneration: entryGeneration, admission: admission)
                })
                if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
            case let .runOnJoinResolvers(made, capture, _, _):
                turn.run(.join(request, .onJoinResolvers(made, capture), caller: caller))
                return
            case let .awaitInputTurn(outcome, sequence):
                awaitCoreInputTurn(behavior, store, &turn, sequence, .join(outcome, decided, caller: caller))
                return
            case let .done(outcome):
                finishJoin(behavior, store, &turn, .success(outcome), decided: decided, caller: caller)
                return
            }
        }
    }

    /// The keeper's `debugWaitWhileFrozen` in the intake's step: while frozen and not draining,
    /// the intake is held (re-checked each time it steps, as the keeper's loop re-checks).
    func holdAtFreezeBarrier(_ store: KeeperSideStore, _ intake: KeeperHeldIntake) -> Bool {
        let frozen = debugFrozen
        return store.withSide { side in
            guard frozen, !side.isDraining else { return false }
            side.coreInputReplies.heldWhileFrozen.append(intake)
            side.probe?("input-held-frozen")
            return true
        }
    }

    /// The held intakes step again once the barrier opens: the resume thawed the land, or the
    /// land drains (the keeper's `debugResume` and `releaseHeldInputsForDrain` resume them).
    /// Run at the end of every step, in arrival order; each re-checks the barrier.
    mutating func releaseCoreHeldIntakes(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let frozen = debugFrozen
        let held: [KeeperHeldIntake] = store.withSide { side in
            guard !side.coreInputReplies.heldWhileFrozen.isEmpty, !frozen || side.isDraining else { return [] }
            defer { side.coreInputReplies.heldWhileFrozen.removeAll() }
            return side.coreInputReplies.heldWhileFrozen
        }
        for intake in held {
            switch intake {
            case let .action(envelope, who, cancelled, cancellation, enforcingLimits, caller):
                actionStep(behavior, store, &turn, envelope, who, caller: caller, cancelled: cancelled, cancellation: cancellation, enforcingLimits: enforcingLimits, held: true)
            case let .clientEvent(event, who, caller):
                clientEventStep(behavior, store, &turn, event, who, caller: caller, held: true)
            }
        }
    }

    /// A tickless land's action (`.action`), as the keeper's `submit` runs it: the closed-land
    /// check, the freeze's barrier, the intake's segment, then the input turn's wait for a
    /// delivered action. `held`: the step runs again after the barrier held it, so the
    /// closed-land check, which the keeper makes once before its wait, is not made again.
    mutating func actionStep(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ envelope: ActionEnvelope,
        _ who: KeeperCaller,
        caller: InputID?,
        cancelled: Bool,
        cancellation: ActionJobCallerCancellation?,
        enforcingLimits: Bool,
        held: Bool = false
    ) {
        precondition(behavior.isTickless, "K2-1: a tick land's action is the .admitAction query")
        func reply(_ result: Result<ActionSubmission, any Error>, _ turn: inout Turn<KeeperModel>) {
            if let caller { turn.reply(to: caller, .success(.action(result))) }
        }
        if !held {
            do {
                try store.withSide { side in try side.rejectIfLandClosed() }
            } catch {
                reply(.failure(error), &turn)
                return
            }
        }
        if holdAtFreezeBarrier(store, .action(envelope, who, cancelled: cancelled, cancellation: cancellation, enforcingLimits: enforcingLimits, caller: caller)) { return }
        // The keeper reads `Task.isCancelled` here, after `debugWaitWhileFrozen`: the send's read,
        // or the flag the caller's `onCancel` set since, synchronously (#948 round 3).
        let callerCancelled = cancelled || cancellation?.isSet == true
        let intake = step(behavior, store) { m, side, outputs in
            Result {
                try m.actionIntakeBody(behavior, &side, &outputs, envelope, playerID: who.playerID, clientID: who.clientID,
                                       sessionID: who.sessionID ?? behavior.config.systemSessionID, ticket: who.ticket, enforcingLimits: enforcingLimits, isTickless: true,
                                       callerCancelled: callerCancelled)
            }
        }
        switch intake {
        case let .failure(error):
            reply(.failure(error), &turn)
        case let .success(.done(submission)):
            reply(.success(submission), &turn)
        case let .success(.awaitInputTurn(sequence)):
            // `rejectIfAppendedInputDropped`: the land failed in the segment and the failure
            // dropped the input it appended.
            let failed = store.withSide { side in side.failure } != nil
            if failed, inputTurnResults[sequence] == nil, !pendingItems.contains(where: { $0.sequence == sequence }) {
                store.withSide { side in debugEndWork(&side) }
                reply(.failure(LandInputRejection.landClosed), &turn)
                return
            }
            awaitCoreInputTurn(behavior, store, &turn, sequence, .action(caller: caller))
        }
    }

    /// A tickless land's client event (`.clientEvent`), as the keeper's `handleClientEvent` runs
    /// it: the closed-land check, the intake's segment, then the input turn's wait. A tick land's
    /// event is the `.admitClientEvent` query, routed in K2-2.
    mutating func clientEventStep(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ event: AnyClientEvent,
        _ who: KeeperCaller,
        caller: InputID?,
        held: Bool = false
    ) {
        precondition(behavior.isTickless, "K2-1: a tick land's client event is the .admitClientEvent query")
        func reply(_ result: Result<Void, any Error>, _ turn: inout Turn<KeeperModel>) {
            if let caller { turn.reply(to: caller, result.map { _ in KeeperReply.done }) }
        }
        if !held {
            do {
                try store.withSide { side in try side.rejectIfLandClosed() }
            } catch {
                reply(.failure(error), &turn)
                return
            }
        }
        if holdAtFreezeBarrier(store, .clientEvent(event, who, caller: caller)) { return }
        let intake = step(behavior, store) { m, side, _ in
            Result {
                try m.clientEventIntake(behavior, &side, event, playerID: who.playerID, clientID: who.clientID,
                                        sessionID: who.sessionID ?? behavior.config.systemSessionID, ticket: who.ticket)
            }
        }
        switch intake {
        case let .failure(error):
            reply(.failure(error), &turn)
        case .success(nil):
            reply(.success(()), &turn)
        case let .success(sequence?):
            let failed = store.withSide { side in side.failure } != nil
            if failed, inputTurnResults[sequence] == nil, !pendingItems.contains(where: { $0.sequence == sequence }) {
                store.withSide { side in debugEndWork(&side) }
                reply(.failure(LandInputRejection.landClosed), &turn)
                return
            }
            awaitCoreInputTurn(behavior, store, &turn, sequence, .clientEvent(caller: caller))
        }
    }

    /// `.joinStepped`: the segment after the join's resolvers, as the keeper's loop runs it.
    mutating func joinStepped(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ stage: KeeperJoinStage,
        caller: InputID?,
        _ result: Result<[String: HeldResolverOutput], any Error>
    ) {
        switch stage {
        case let .canJoinResolvers(call):
            switch result {
            case let .failure(error):
                // Before J2: no reservation yet. Before the insert a cancel voids, so a cancelled
                // caller gets CancellationError over the resolver's own error (Codex on #1004, C2).
                finishJoin(behavior, store, &turn, .failure(call.callerCancelled ? CancellationError() : error), decided: nil, caller: caller)
            case let .success(resolverOutputs):
                joinDrive(behavior, store, &turn, call: call, caller: caller, decided: nil) { m, side, outputs in
                    // Cancelled during CanJoin's resolvers: void before J2 (MF2), with no
                    // reservation taken yet.
                    if call.callerCancelled { throw CancellationError() }
                    // Rebuilt after the resolvers (only their outputs come back, plan §4.3); the
                    // keeper reuses J1's. The two read the model in one place only:
                    // `lastCommittedTickId` for the emit closures, whose outputs CanJoin's scope
                    // drops (K2-E2). CanJoin's context reads no player entry (#1309).
                    let ctx = m.canJoinContext(behavior, side, call, resolverOutputs: resolverOutputs)
                    return try m.joinDecide(behavior, &side, &outputs, call, canJoinContext: ctx)
                }
            }
        case let .onJoinResolvers(decided, capture):
            switch result {
            case let .failure(error):
                // `runOnJoinResolvers`' catch: the entry's rollback, in its own segment.
                step(behavior, store) { m, side, outputs in m.onJoinResolversFailed(behavior, &side, &outputs, capture) }
                finishJoin(behavior, store, &turn, .failure(error), decided: decided, caller: caller)
            case let .success(resolverOutputs):
                joinDrive(behavior, store, &turn, call: decided.call, caller: caller, decided: decided) { m, side, outputs in
                    try m.joinAppend(behavior, &side, &outputs, decided, capture, resolverOutputs: resolverOutputs, resolvedAtTick: m.lastCommittedTickId)
                }
            }
        }
    }

    /// The release of the joins parked on a leave (#943), at the end of any step: a join waiting on a leave
    /// whose marker is gone (its own end, `endLeaveInFlight`, or the drain's, `endAllLeavesInFlight`)
    /// or replaced by another generation's is released, and J2c runs with it. Oldest first by
    /// `InputID`.
    /// Returns whether it released a wait.
    @discardableResult
    mutating func releaseEndedLeaveWaits(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) -> Bool {
        let inFlight = leavesInFlight
        let released = flowHostRelease(where: { key in
            switch key {
            case let .leaveEnd(player, generation): inFlight[player] != generation
            case .test, .initialized, .drainEnded, .tick, .drained, .stopAfterInitialization, .actionJobs, .freeze: false
            }
        }, &turn)
        guard !released.isEmpty else { return false }
        for wait in released {
            switch wait.payload.host {
            case .plain?, .freeze?, nil:
                preconditionFailure("K2-2: only leave waits are released here")
            case let .joinAfterLeave(decided, leavingGeneration)?:
                // Barrier plan §4.1's invariant: no step ends a player's leave and starts a newer
                // one, since the newer leave needs an entry only this released join can insert.
                // So a released wait's player has no marker left (b3 is equivalent by it).
                assert(inFlight[decided.playerID] == nil, "a newer leave of \(decided.playerID.rawValue) began in the step that ended generation \(leavingGeneration)")
                // The facade's join carries its caller's flag (MF2) and ignores the core's cancel; a
                // raw `.cancelsCall` join (the barrier cases) still has the core's.
                let cancelledWhileWaiting = wait.cancelled || decided.call.callerCancelled
                joinDrive(behavior, store, &turn, call: decided.call, caller: wait.caller, decided: decided) { m, side, outputs in
                    // The keeper's order after the wait: the drain first, then the cancel, then J2c.
                    // The one place a cancel doesn't win before the insert: a drain that started
                    // answers landShuttingDown (W6d, b4; plan §15's precedence).
                    guard !side.isDraining else { throw JoinError.landShuttingDown }
                    if cancelledWhileWaiting { throw CancellationError() }
                    return try m.joinAfterKick(behavior, &side, &outputs, decided, kickedGeneration: leavingGeneration)
                }
            }
        }
        return true
    }

    /// A barrier wait that ended without a release (#953): the join's reservation and arrival
    /// token end, as the keeper's `defer` ends them on every exit. A withdrawn caller has the
    /// core's `CancellationError` already; an ended core answers `landShuttingDown`.
    mutating func handleWaitEnded(_ ended: ReleasedWait<KeeperModel>, _ why: WaitEnd, _ turn: inout Turn<KeeperModel>) {
        // The flows' waits first (FlowHost's rule): the engine ends its own, the rest are ours.
        if flowWaitEnded(ended, why, &turn) { return }
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        // By key, not payload (#953 §3): `.plain` doesn't tell the waits apart.
        switch ended.key {
        case .initialized, .drainEnded, .tick, .drained, .stopAfterInitialization, .actionJobs:
            // −1 whatever the end (W3's counter, MF-b's rule).
            if case .actionJobs = ended.key { actionJobWaitsParked -= 1 }
            // The backstop for a wait that slipped past `endCore`'s releases: what `endCore`
            // answers (#953 §3). Their senders are `.ignoresCancel`, so nothing withdraws them.
            switch why {
            case .ended:
                withTestHooks(behavior) { $0.plainWaitBackstops[ended.key.witnessKind, default: 0] += 1 }
                answerEndedPlainWait(ended.caller, ended.key, behavior, store, &turn)
            case .withdrawn, .answered: break
            case .timedOut: preconditionFailure("#953: \(ended.key) has no timeout")
            }
            return
        case .freeze:
            // A freeze caller's wait that ended without a release (#953 W7). Its timeout is a step
            // of its own, as `.freezeTimedOut` was: answered `.timedOut`, or `.released` when a
            // newer freeze replaced its generation (the keeper's `debugWakeDrainWaiter`, Review on
            // #987, MF1), closed first; then `handle`'s epilogue under the route name
            // `freezeTimedOut` (§2.1). The other generation's callers keep their own deadline. An
            // end answers as `endCore` does.
            guard case let .freeze(generation) = ended.payload.host else { preconditionFailure("#953: a .freeze wait holds its generation") }
            switch why {
            case .timedOut:
                // The step's own baseline, as `handle` takes it on entry.
                let stepBaseline = behavior.reentrySentinel.reentryViolations
                let base: DebugDrainOutcome = debugActiveGeneration == generation ? .timedOut : .released
                turn.reply(to: ended.caller, .success(.frozen(drainOutcome(base, store.debugDrainLandEnd))))
                stepEpilogue(behavior, store, &turn, since: stepBaseline, route: "freezeTimedOut")
            case .ended:
                let base: DebugDrainOutcome = debugActiveGeneration == generation ? .drained : .released
                turn.reply(to: ended.caller, .success(.frozen(drainOutcome(base, store.debugDrainLandEnd))))
            case .withdrawn, .answered:
                break
            }
            return
        case .leaveEnd, .test:
            break
        }
        if case .test = ended.key {
            // −1 whatever the end (#953 MF-b): a withdrawn caller has its `CancellationError`;
            // `endCore` releases these before `endAll`, so an end answers one only if a wait
            // slipped past it; no test wait is answered through a published reply, but one so
            // answered would be counted here too.
            endTestWaits([ended], behavior)
            switch why {
            case .ended:
                // A harness's settle is told the land ended, in its own reply's type (#1136).
                if case .test(.settled) = ended.key { turn.reply(to: ended.caller, .success(.settle(.ended))) } else { turn.reply(to: ended.caller, .success(.done)) }
            case .withdrawn, .answered: break
            case .timedOut: preconditionFailure("#953: a test wait has no timeout")
            }
            return
        }
        switch ended.payload.host {
        case .plain?, .freeze?, nil:
            preconditionFailure("#953: a plain or freeze wait is dispatched by its key above")
        case let .joinAfterLeave(decided, _)?:
            switch why {
            case .withdrawn, .answered:
                finishJoin(behavior, store, &turn, .failure(CancellationError()), decided: decided, caller: nil)
            case .ended:
                // The core ended (`endCore`, 4d-4) with the join parked: reachable through
                // `.endCoreForTesting` only, as a drain's start ends every leave in flight first.
                // The keeper's answer (barrier plan §4.1, b6).
                finishJoin(behavior, store, &turn, .failure(JoinError.landShuttingDown), decided: decided, caller: ended.caller)
            case .timedOut:
                preconditionFailure("K2-2: a join's leave wait has no timeout")
            }
        }
    }

    /// The join's end, success or failure: its reservation and its arrival token end (the
    /// keeper's `defer`, in a segment of its own), then the caller gets the join's own result.
    mutating func finishJoin(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ result: Result<KeeperJoinOutcome, any Error>,
        decided: KeeperJoinDecided?,
        caller: InputID?
    ) {
        if let decided {
            step(behavior, store) { m, side, outputs in
                if let reservation = decided.reservation {
                    m.endRejoinReservation(reservation, of: decided.playerID)
                    // The plan's MF7: a firing ignored for the reservation starts over.
                    m.rearmDestroyAfterIgnoredFiring(behavior, &side, &outputs)
                }
                m.endJoinArrival(decided.arrival, of: decided.playerID)
            }
        }
        withTestHooks(behavior) { $0.harnessJoinsFinished += 1 }
        if let caller { turn.reply(to: caller, .success(.join(result))) }
    }

    /// The keeper's `driveLeave` from `request` on, in this step, until the leave's next await
    /// or its end, which goes to `continuation`.
    mutating func leaveDrive(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ request: KeeperLeaveRequest,
        _ continuation: KeeperContinuation
    ) {
        switch request {
        case .done:
            continueAfterLeave(behavior, store, &turn, .success(()), continuation)
        case .droppedByDrain:
            // The caller of `leave` gets `landClosed` (#1167). A join's kick goes on to J2c,
            // which answers the draining land with `landShuttingDown`.
            if case .reply = continuation {
                continueAfterLeave(behavior, store, &turn, .failure(LandInputRejection.landClosed), continuation)
            } else {
                continueAfterLeave(behavior, store, &turn, .success(()), continuation)
            }
        case .runOnLeaveResolvers:
            turn.run(.leave(request, continuation))
        case let .awaitInputTurn(sequence):
            awaitCoreInputTurn(behavior, store, &turn, sequence, .leave(continuation))
        }
    }

    /// A leave ended (`result`): its caller gets the answer, or, for a join's kick, J2c runs
    /// (the fence and the slot check) and the join goes on; a failed kick fails the join with
    /// the leave's own error.
    mutating func continueAfterLeave(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ result: Result<Void, any Error>,
        _ continuation: KeeperContinuation
    ) {
        switch continuation {
        case let .reply(caller):
            if let caller { turn.reply(to: caller, result.map { _ in KeeperReply.done }) }
        case let .joinAfterKick(decided, kickedGeneration, caller):
            switch result {
            case let .failure(error):
                // The kick failed before the insert: a cancelled caller gets CancellationError over
                // the kick's own error (Codex on #1004, C2).
                finishJoin(behavior, store, &turn, .failure(decided.call.callerCancelled ? CancellationError() : error), decided: decided, caller: caller)
            case .success:
                joinDrive(behavior, store, &turn, call: decided.call, caller: caller, decided: decided) { m, side, outputs in
                    // J2c inserts: a caller cancelled during the kick voids the join, after the
                    // kick's OnLeave ran to completion (MF2; the keeper drops it until 4d-5).
                    if decided.call.callerCancelled { throw CancellationError() }
                    return try m.joinAfterKick(behavior, &side, &outputs, decided, kickedGeneration: kickedGeneration)
                }
            }
        }
    }

    /// The keeper's `awaitInputTurn` for a core's flow: an input neither pending nor applied
    /// answers `.none` now; otherwise the wait is kept on the side, answered when the input's
    /// turn is recorded, and the drain is scheduled (queued behind `.land`, as the keeper starts
    /// its task).
    mutating func awaitCoreInputTurn(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ sequence: Int64,
        _ wait: KeeperCoreInputWait
    ) {
        guard inputTurnResults[sequence] != nil || pendingItems.contains(where: { $0.sequence == sequence })
                || inFlightRecordSequences.contains(sequence) else {
            answerCoreInputWait(behavior, store, &turn, wait, .success(.none))
            return
        }
        store.withSide { side in side.coreInputReplies.waits[sequence] = wait }
        if scheduleInputDrain() { turn.queue(.inputDrainDue, behind: .land) }
    }

    /// Answers the core's waits `resumeInputTurnWaiters` returned, in batch order.
    mutating func answerCoreInputWaits(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ waits: [(KeeperCoreInputWait, Result<InputOutcome, any Error>)]
    ) {
        for (wait, result) in waits { answerCoreInputWait(behavior, store, &turn, wait, result) }
    }

    /// One wait's answer: J4's join ends with its outcome or the turn's error; a leave runs L3
    /// (skipped when the turn threw, as on the keeper) and goes to its continuation.
    mutating func answerCoreInputWait(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ wait: KeeperCoreInputWait,
        _ result: Result<InputOutcome, any Error>
    ) {
        switch wait {
        case let .join(outcome, decided, caller):
            finishJoin(behavior, store, &turn, result.map { _ in outcome }, decided: decided, caller: caller)
        case let .action(caller):
            // The keeper's `defer { debugEndWork() }` after the input turn, on success and on a throw.
            store.withSide { side in debugEndWork(&side) }
            if let caller { turn.reply(to: caller, .success(.action(result.map { .completed($0) }))) }
        case let .clientEvent(caller):
            store.withSide { side in debugEndWork(&side) }
            if let caller { turn.reply(to: caller, result.map { _ in KeeperReply.done }) }
        case .serverInputKick:
            store.withSide { side in debugEndWork(&side) }
        case let .leave(continuation):
            switch result {
            case let .failure(error):
                continueAfterLeave(behavior, store, &turn, .failure(error), continuation)
            case .success:
                step(behavior, store) { m, side, outputs in m.scheduleDestroyIfNeeded(behavior, &side, &outputs) }
                continueAfterLeave(behavior, store, &turn, .success(()), continuation)
            }
        }
    }

    /// The waits a drop of the pending inputs failed (`dropPendingInputs`), answered
    /// `landClosed` at the end of the step that dropped them, as the keeper resumes its waiters
    /// there; an answer that drops more is answered in the same loop.
    mutating func answerDroppedCoreInputWaits(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>
    ) {
        while true {
            let dropped = store.withSide { side in
                defer { side.coreInputReplies.dropped.removeAll() }
                return side.coreInputReplies.dropped
            }
            guard !dropped.isEmpty else { return }
            for wait in dropped { answerCoreInputWait(behavior, store, &turn, wait, .failure(LandInputRejection.landClosed)) }
        }
    }
}

// MARK: - The `.join` step under `.flow`

extension KeeperModel {
    /// The `.join` step on the flow path: the call's row and flag, the engine's begin (intake runs
    /// in this step, D51), the intake signal, then every takeover leave intake started, whatever
    /// the begin's outcome (Review's a1: an applied L1 always gets its OnLeave).
    mutating func joinFlowBegin(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ call: KeeperJoinCall, caller: InputID) {
        guard let reads = behavior.flowReads, let index = behavior.joinFlowIndex else {
            preconditionFailure("#954: a flow-path keeper declares its join flow and its reads")
        }
        joinAttemptNumbers += 1
        let flowCall = KeeperJoinFlowCall(attempt: joinAttemptNumbers, caller: caller, call)
        reads.registerJoin(caller, KeeperJoinCallRow(attempt: flowCall.attempt, services: call.services, inserted: call.inserted, resolverInputs: nil),
                           cancelled: { call.callerCancelled })
        withFlowFrame(behavior, store) { m, frame in m.flowBegin(index, caller: caller, value: flowCall, &frame, &turn) }
        // The join has its place in the keeper's order (#1097, I1; D51): intake ran or the begin
        // ended it, in this step.
        call.intake?.fire()
        joinFlowDriveTakeovers(behavior, store, &turn)
        flowKickInputTurns(behavior, &turn)
    }

    /// The takeovers' leaves intake started (L1 on the frame's side): the old session's
    /// retirement at the transport (a port call, so here and not in the link, rule 6), then the
    /// leave's OnLeave, answered to no one; the join's gate waits for its end.
    mutating func joinFlowDriveTakeovers(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let takeovers: [KeeperJoinTakeover] = store.withSide { side in
            defer { side.joinTakeovers = [] }
            return side.joinTakeovers
        }
        for takeover in takeovers {
            if let old = takeover.oldSessionID, old != takeover.joiningSessionID {
                step(behavior, store) { m, side, outputs in
                    guard m.players[takeover.player] == nil else { return }
                    m.retireKickedSessionBody(behavior, &side, &outputs, playerID: takeover.player, sessionID: old,
                                              joiningSessionID: takeover.joiningSessionID, entryGeneration: takeover.generation)
                }
            }
            leaveDrive(behavior, store, &turn, takeover.request, .reply(nil))
        }
    }
}
