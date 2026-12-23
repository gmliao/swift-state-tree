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
    /// A flow instance's key (#954): the engine starts and ends it with the instance.
    case flow(FlowInstanceID)
    /// The tick and sync loops (#762, F6d): live while they run; its one timer is armed at the
    /// earlier of the next sync and the next tick (`armLoops`). The drain's start and the
    /// failure teardown end it (`endLoops`).
    case loops
    /// The empty-room destroy timer (#1446): live from an arm to its fire's step, a cancel (a
    /// rejoin's insert, the drain's start), the failure teardown or the core's end. One timer,
    /// at the arming batch's `now + delay`; a re-arm supersedes it. A fire already on its way
    /// is dropped with the key, which is what the ticket did by hand before.
    case destroyTimer
}

/// What a caller waits on in the core's barrier (#953, `Turn.wait`).
@TurnKey
enum KeeperBarrierKey: Hashable, Sendable {
    /// The end of `player`'s leave in flight of the entry `generation` (#943): released by the
    /// step that ends it, the leave's own (`endLeaveInFlight`) or the stop's shutdown turn
    /// (`completeShutdownTurn`'s `endAllLeavesInFlight`), by the release at the step's end (the
    /// barrier plan's §4).
    case leaveEnd(PlayerID, generation: Epoch)
    /// A test's wait (`.awaitTest`, #953 W4): one namespace for every test-only wait, so no
    /// production key or model field carries one. Released where each kind was answered before
    /// (`answerTestWaits`); a cancelled caller is withdrawn by the core and leaves no entry.
    case test(KeeperTestWait)
    /// The initialization's waiters (`.awaitInitialized`, #953 step 2): released when it ends
    /// (`answerInitializationWaits`) with its answer.
    case initialized
    /// `waitUntilDrained`'s callers and the empty-room timer's firing that started or found a
    /// drain (#953 step 2): released when the drain ends (`drainEnded`).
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

    var kind: KeeperTestWaitKind {
        switch self {
        case .inFlightWorkIdle: .inFlightWorkIdle
        case .inputDrainIdle: .inputDrainIdle
        case .requestedSyncWork: .requestedSyncWork
        case .waitCount: .waitCount
        }
    }
}

/// How a test harness's settle wait ended (`KeeperTestPort.settle`, #1154 D1).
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
    case inFlightWorkIdle, inputDrainIdle, requestedSyncWork, waitCount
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
    /// Joins a tick would move on (`KeeperTestPort.waitForJoinsAwaitingTick`): join input turns
    /// waiting now in the pending inputs, and leave inputs waiting there that a join is parked
    /// behind (a takeover's kick, a rejoin during the leave; `joinsAwaitingTick(leaveEndWaiters:)`).
    /// On a tick land a join's resolved input turn waits there for the next tick's apply (#954
    /// 5c). A runner that can't settle the land (it holds another input's resolver) learns that
    /// the join's tick is due.
    case joinsAwaitingTick
    /// The empty-room timer's fires that stepped (#1446, `destroyTimerFires`).
    case destroyTimerFires
}

/// What a waiting caller holds; it comes back once, released or ended.
enum KeeperBarrierPayload: Sendable {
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
    /// A leave of one entry (`.entry` ticket) whose entry has moved on falls to the identity
    /// checks with this caller's client and session IDs, in the same step (#1586).
    var entryOrIdentity: Bool = false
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
    /// A tick is due. Its step reads the stored binding (`KeeperTurnSide.syncsInTurn`, K2-2
    /// commit 3a) at its own point, as `runTick` reads the keeper's transport at its turn. The
    /// fold the last sync left (`KeeperModel.loopFold`) goes with it.
    /// `loop`: the instant a loop tick was scheduled for, queued by `.loopsDue` (F6d); nil for a
    /// manual tick (`stepTickOnce`, the tests' `drive`), which touches no schedule. A loop tick
    /// that isn't the schedule's in-flight one any more (the loops ended or restarted before it
    /// stepped: a queued input isn't withdrawn by its key's end) steps nothing.
    case tickDue(loop: TurnInstant? = nil)
    /// A sync is due outside the loops (tests), with fixed readings: the tick's next deadline
    /// (nil without one). `now` nil: the step reads the core's clock (`turn.now`) after the sync
    /// handler. The loops' own sync runs in `.loopsDue`.
    case syncDue(now: TurnInstant?, tickDeadline: TurnInstant?)
    /// The loops' timer fired at `at` (F6d, D4): the sync due by then runs first, then the tick
    /// due by then is queued as its own `.tickDue`, so a tick and a sync due at one instant run
    /// sync first whatever order their timers were armed in (the determinism contract, plan
    /// 2026-12-13 §D4). While a loop tick is still in flight (its record not yet taken), a sync
    /// due at the next instant runs alone and that tick is skipped (fixed rate with skip, as the
    /// loops before F6d). A fire after the keeper's owner was released ends `.loops` and steps
    /// nothing.
    case loopsDue(at: TurnInstant)
    /// A loop tick that ended in its own step (no record to wait for) places the next tick from
    /// a clock reading taken after its handler: its step arms this on `.loops` at once, and the
    /// next wake, a new entry that reads the clock fresh, steps it (Review on #1445, MF1). The
    /// batch that ran the tick read the clock before the handler (`Turn.now` is read once per
    /// batch), so placing the next tick there would skip against a time before the work.
    case loopTickEnded
    case freeze(generation: UInt64, timeout: Duration)
    case resume(generation: UInt64)
    case shutdown
    case awaitInitialized
    /// The keeper's `waitUntilDrained` (K2-2 commit 4d-4): answered `.done` at once when no
    /// drain was requested or the drain finished, else when the drain ends (`drainEnded`), once
    /// the port's `onLandDestroyed` returned. It starts nothing. A `.control` input, so the closed
    /// intake of a draining land never refuses it.
    case awaitDrained
    /// The keeper's `waitForActionJobs` (4d-5 PR B, B2): answered `.done` once every action job
    /// registered when it arrived has left the job table (its completion delivered it, or it was
    /// released), at once when there is none. Observation only: it releases nothing. A `.control`
    /// input, as `.awaitDrained`: a draining land's closed intake never refuses it.
    case awaitActionJobs
    /// Tests only: ends the core as the drain's end does (`endCore`), on a land whose
    /// drain hasn't finished, for the barrier arms a drain can't reach (b6, b7: no drain starts with
    /// a leave in flight, #1429). A `.control` input.
    case endCoreForTesting
    /// A join's caller cancelled (MF2 on #1004): sent by the facade's `onCancel`, after it set
    /// the call's flag. It only wakes a join parked on its player's leave, which the flag then
    /// voids; every other pre-insert step reads the flag itself. A `.control` input.
    case joinCallerCancelled
    case listEntries
    /// Drafts submitted by the adapter when it clears a session's sync stream.
    case syncStreamDraft([SyncStreamDraft], outsideTurn: Bool)

    // Results of `run`.
    /// A flow's input (#954): a parked instance's resume, its timer, or its request's result.
    case flowStep(KeeperFlowStep)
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
    /// The initialization (F6a-1): the owner sends `.initialize` once `.land` is started, and its
    /// step begins the initialization flow.
    case initialize
    /// The destroy drain: the owner held the drain's start and cancelled its loops (M7); the
    /// step begins the drain flow (F5c: the only drain path).
    case drainStart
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
    /// The owner attaches a transport: the keeper's `attachTransport` (and the deprecated
    /// `setTransport` with a port), as a step (K2-2 commit 3a; #1522 split the input). `owner`
    /// stands in for the keeper reference the witness is asked about. A caller is answered
    /// `.transportAttach`. A `.control` input, so a closed intake never drops it. The facade
    /// refuses a call made during a step, as the keeper's `noteReentry` does (a send from a step
    /// is queued); the harness sends it outside a step.
    case attachTransport(any LandKeeperTransport, owner: any AnyObject & Sendable)
    /// The owner detaches its transport: the keeper's `detachTransport` (and the deprecated
    /// `setTransport(nil)`), as a step. A caller is answered `.done`. A `.control` input.
    case detachTransport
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
    /// The empty-room timer fired (#1446): `.destroyTimer`'s timer input. It reaches the step
    /// only while the key is live with that timer: a rejoin, a re-arm, the drain's start, the
    /// failure teardown or the core's end dropped any fire on its way (#896's stale ticket, now
    /// by construction). The step ends the key, then drains an empty room with nothing in
    /// flight. A `.control` input.
    case destroyTimerFired
    /// A land failure found outside the keeper, queued by its `landFailure` mail's step
    /// (`handleMail`, #1335 F5-0), which noted it first. As the keeper's: on a live land not yet
    /// ending, a pending `.landFailure` item at the next sequence, applied by the next input turn
    /// (a tickless land's kick) or tick; a tick land still initializing fails at once, since no
    /// tick starts before its initialization ends (#999). A failure after the land started
    /// ending is dropped; the first cause stays.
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
    /// Tests only: starts the loops again, as a second start would (S2): `.loops` superseded with
    /// a fresh schedule. A `.control` input.
    case restartLoopsForTesting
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
    /// A join attempt's join (#546 1b-4) and its end (1b-3), taken as mail.
    case attemptRequested(KeeperAttemptJoin, token: UInt64)
    case attemptEnded(KeeperAttemptEnd, token: UInt64)
}

/// Which inputs `handle` routes (K2-1, then K2-2a), and where each of the rest is routed (Review,
/// 2026-11-27). `routeName` is exhaustive, so a new case must be named; the census test checks
/// that the two lists split the cases, and the differential that no deferred input is sent.
enum KeeperInputRoutes {
    static let routed: Set<KeeperInputRoute> = [
        .tickDue, .syncDue, .loopsDue, .loopTickEnded, .recordTaken, .inputDrainDue, .join, .flowStep, .leave, .action, .clientEvent, .startLand,
        .actionResolved, .actionJobReleased, .awaitActionResult,
        .freeze, .resume, .awaitInitialized, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .listEntries,
        .syncStreamDraft,
        .initialize,
        .shutdown, .drainStart,
        .tickRecordTaken, .shutdownRecorded, .attachTransport, .detachTransport, .requestJoinSyncTurn, .syncFollowUpDue,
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
        // F6d: the loops' restart (S2), as a step.
        .restartLoopsForTesting,
        // #954 F: a test flow's begin and release.
        .flowForTesting,
        // #546 1b-3, 1b-4: an attempt's end and its join.
        .attemptEnded, .attemptRequested,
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
    case action, clientEvent, join, leave, flowStep, tickDue, syncDue, loopsDue, loopTickEnded, freeze, resume, shutdown, awaitInitialized, awaitDrained, endCoreForTesting, joinCallerCancelled, listEntries, syncStreamDraft, actionResolved, actionJobReleased, awaitActionResult, initialize, recordTaken, inputDrainDue, startLand, drainStart, tickRecordTaken, shutdownRecorded, attachTransport, detachTransport, requestJoinSyncTurn, syncFollowUpDue, serverInput, destroyTimerFired, landFailure, awaitActionJobs, failLandForTesting, awaitTest, countLeaveEndWaiters, markDrainingForTesting, takeSequenceWhileLentForTesting, restartLoopsForTesting, flowForTesting, attemptEnded, attemptRequested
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
        case .loopsDue: .loopsDue
        case .loopTickEnded: .loopTickEnded
        case .freeze: .freeze
        case .resume: .resume
        case .shutdown: .shutdown
        case .awaitInitialized: .awaitInitialized
        case .awaitDrained: .awaitDrained
        case .awaitActionJobs: .awaitActionJobs
        case .endCoreForTesting: .endCoreForTesting
        case .joinCallerCancelled: .joinCallerCancelled
        case .listEntries: .listEntries
        case .syncStreamDraft: .syncStreamDraft
        case .flowStep: .flowStep
        case .actionResolved: .actionResolved
        case .actionJobReleased: .actionJobReleased
        case .awaitActionResult: .awaitActionResult
        case .initialize: .initialize
        case .recordTaken: .recordTaken
        case .inputDrainDue: .inputDrainDue
        case .startLand: .startLand
        case .drainStart: .drainStart
        case .tickRecordTaken: .tickRecordTaken
        case .shutdownRecorded: .shutdownRecorded
        case .attachTransport: .attachTransport
        case .detachTransport: .detachTransport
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
        case .restartLoopsForTesting: .restartLoopsForTesting
        case .flowForTesting: .flowForTesting
        case .attemptEnded: .attemptEnded
        case .attemptRequested: .attemptRequested
        }
    }

    /// The case's name.
    var routeName: String { route.rawValue }
}

/// Where a flow's answer goes when its last step ends (#700 K2-1, the reply plumbing): the
/// keeper's driver keeps this in its frame across the await; a core step carries it as a
/// value, out in the effect and back in the result input (a defunctionalized continuation,
/// as gen_server's `From`). Plain data, except the opaque `LandServices` payload a join's call
/// carries, which no step calls through; a request's `ResolverContext` or `LandContext` never
/// goes in.
enum KeeperContinuation: Sendable {
    /// The leave's own target gets the answer: its caller, a conversation, or nobody
    /// (`continueAfterLeave`, the one place that answers a leave). `left`: the entry that leaves,
    /// which a conversation's answer names.
    case reply(ReplyTarget, left: Epoch?)
}

/// What a core step does when an input turn its flow waits for is recorded (#700 K2-1, the
/// reply plumbing): the step that records the turn answers it right after
/// `resumeInputTurnWaiters` resumes the keeper's waiters, with the same result. Plain values:
/// a join's call carries its services only as an opaque payload (`KeeperJoinCall`).
enum KeeperCoreInputWait: Sendable {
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

/// Tests: `.endCoreForTesting` refused while the drain flow's teardown is live (F5a).
struct KeeperEndDuringTeardownRefusal: Error, Sendable, Equatable {}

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
    case syncTurnNow(attachment: KeeperAttachment?, owner: any AnyObject & Sendable, reason: SyncTurnReason, ticket: SyncTurnTicket?)
    case syncTurnTicket(attachment: KeeperAttachment?, owner: any AnyObject & Sendable)
    /// The settle's fence, as its two values.
    case settle(attachment: KeeperAttachment?, owner: any AnyObject & Sendable, generation: UInt64, deadline: ContinuousClock.Instant)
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
    /// An action job's resolvers (A1's start): `perform` installs its task in the start's box,
    /// runs the resolvers, and returns `.actionResolved`.
    case actionJob(KeeperActionJobStart)
    /// A completed job whose resolvers were abandoned: `perform` waits for them to end and
    /// returns `.actionJobReleased`.
    case actionJobRelease(sequence: Int64, ResolverAbandonment)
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
    /// A land failure noted from mail (#1498), untracked (`run`): `perform` returns
    /// `.landFailure(failure)` at once (after the `.landFailureCheck` hold). The result steps as
    /// a later entry, after the entry whose mail take started it, so a step of that entry
    /// whose prologue reads the noted box applies the failure first; the check then finds the
    /// land draining and changes nothing. An idle land, with no step to read the box, fails
    /// by the check.
    case landFailureCheck(LandFailure)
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
    case services(PlayerID, Epoch, LandServices?)
    /// The drain's flag is set (M7): the owner holds `.drainStart`, then sends `.drainStart`,
    /// whose step ends the loops.
    case drainStarting
    /// A land failure's teardown (M7, the keeper's `runFailureTeardown`): the owner holds
    /// `.landFailedTeardown`, then starts the drain. The drain flow's notice link calls
    /// `landDidFail` on the port (F5a).
    case failureTeardown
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
    /// `.attachTransport`'s answer (#1522): nil when the port was attached.
    case transportAttach(refused: TransportAttachRefusal?)
    /// A test count (`.countLeaveEndWaiters`).
    case count(Int)
    /// A tickless server input's outcome (`.serverInput`).
    case serverInput(ServerInputOutcome)
}

/// The keeper core's mail (#1335 F5-0): posted from any thread with no await, stepped before the
/// core's next step, or taken mid-step by a reader (`Turn.takeMail`).
enum KeeperMail: Sendable {
    /// A land failure found outside the keeper (an answer or event that didn't encode, a
    /// joiner's first sync that failed, a nested core entry refused outside a step), noted for
    /// the next step boundary (`notePendingFailure`).
    case landFailure(LandFailure)
    /// The transport's submit of a failure it noted (`submitLandFailure`): sequenced as a
    /// pending `.landFailure` item, as the keeper's awaited submit was.
    case landFailureSubmitted(LandFailure)
    /// A join caller was cancelled (#546 B3-3d PR 1a, §R5.3): posted through the keeper's
    /// standing void credit, at most one outstanding. Its consumer re-arms the credit and queues
    /// `.joinCallerCancelled`, whose scan ends each flagged join's instance (§R6.9).
    case joinVoided
    case relistEntries
    /// The first failure of a kind reported to a started keeper (§R6.10), posted through that
    /// kind's credit, which a full mailbox can't refuse. Taken as its kind: a claimed submit as
    /// `.landFailureSubmitted` (queued behind `.land`), a claimed note as `.landFailure` (noted,
    /// and applied by the check or by the step that reads it).
    case landFailureClaimed(LandFailure, KeeperFailureKind)
    /// A join attempt's join (#546 1b-4) and its end (1b-3): guaranteed mail, with a reply.
    case attemptRequested(KeeperAttemptJoin, token: UInt64)
    case attemptEnded(KeeperAttemptEnd, token: UInt64)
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
    typealias Mail = KeeperMail
    typealias Owed = KeeperOwed

    /// `.awaitInitialized` is `.control` too (4d-4): once the core's intake is closed (no step
    /// closes it yet; the cutover's drain will), every later caller must still get the
    /// initialization's answer, as the keeper's `ensureInitialized` gives it, not
    /// `TurnError.closed`.
    /// The resume, the teardown and the initialization's two owner sends are `.control`: a closed
    /// or full queue must never refuse the input that opens the freeze's barriers, ends the land,
    /// or answers the initialization's waiters (Review on #948, on #966). No keeper input waits
    /// behind a key (every `.normal` one has `waitsFor: nil`), so a full queue refuses nothing
    /// here; `.control` matters once the intake is closed. The empty-room timer's own fire never
    /// passes this policy (#1446): its key's timer steps it from the core's deadlines. Only a
    /// test's sent fire does (`fireDestroyTimerForTesting`), and `.control` admits it on a closed
    /// intake as the key's own fire is. The choice
    /// depends on the input alone, as `TurnMachine.inputPolicy` requires.
    func inputPolicy(for input: KeeperInput) -> InputPolicy<KeeperKey> {
        switch input {
        case .flowStep, .resume, .shutdown, .awaitDrained, .awaitActionJobs, .endCoreForTesting, .joinCallerCancelled, .listEntries, .awaitInitialized, .drainStart, .initialize, .attachTransport, .detachTransport, .requestJoinSyncTurn, .syncFollowUpDue, .destroyTimerFired, .loopsDue, .loopTickEnded, .failLandForTesting, .awaitActionResult, .awaitTest, .countLeaveEndWaiters, .markDrainingForTesting, .takeSequenceWhileLentForTesting, .restartLoopsForTesting, .flowForTesting: .control
        default: .normal(waitsFor: nil, belongsTo: nil)
        }
    }

    mutating func handle(_ input: KeeperInput, _ turn: inout Turn<KeeperModel>) {
        defer { reportSubModels(turn.behavior, route: input.routeName) }
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        // The step's own baseline, for `endOfStep`'s backstop (Review r1 on #997, MF1): step-local,
        // so it is no model state (r2, S1).
        let stepBaseline = behavior.reentrySentinel.reentryViolations
        let failureNotedBefore = behavior.flowReads?.notedFailure.failure != nil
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
        defer { stepEpilogue(behavior, store, &turn, since: stepBaseline, failureNotedBefore: failureNotedBefore, route: input.routeName) }
        // The entry's own prologue (#1425): a route reads the land's failure before its first
        // step (the empty-room firing's `startFailureTeardownIfNeeded`), so a failure already
        // noted fails the land before the route decides anything.
        _ = stepPrologue(behavior, store, &turn)
        switch input {
        case let .tickDue(loop):
            // A loop tick the schedule no longer waits for (plan §6.1, exit 8): the loops ended
            // or restarted after `.loopsDue` queued it. A queued input is pinned: the key's end
            // doesn't withdraw it, so this guard does.
            if let loop, loops?.tickInFlight != LoopTickInFlight(tickId: nil, scheduled: loop) { break }
            if behavior.isTickless {
                ticklessTickStep(behavior, store, &turn)
            } else {
                let end = tickDueStep(behavior, store, &turn)
                guard let loop else { break }
                switch end {
                case .ended:
                    // The next tick is placed at the next wake (`.loopTickEnded`), past the
                    // handler. The timer replaces the loops' armed one; `finishLoopTick` re-arms
                    // it, so a sync due meanwhile runs at that wake (plan §6.1, row n6).
                    if loops?.tickInFlight == LoopTickInFlight(tickId: nil, scheduled: loop) {
                        turn.timer(at: turn.now, for: .loops, .loopTickEnded)
                    }
                case let .awaitingRecord(tickId): loops?.tickInFlight?.tickId = tickId
                }
            }
        case let .loopsDue(at):
            loopsDueStep(behavior, store, &turn, at: at)
        case .loopTickEnded:
            // A new entry: `turn.now` is read after the ended tick's handler.
            finishLoopTick(store, &turn, tickId: nil)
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
            // The keeper's four credits, void, relist, note and submit (§R5.3, §R6.1): reserved here,
            // not at init, so a keeper that never starts holds none.
            behavior.flowReads?.credits.arm()
            if let failure = failureSubmittedBeforeStart {
                failureSubmittedBeforeStart = nil
                _ = turn.queue(.landFailure(failure), behind: .land)
            }
        case let .attachTransport(port, owner):
            let refused = stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.attachTransportBody(behavior, &side, &outputs, port, owner: owner) }
            if let caller = turn.input { turn.reply(to: caller, .success(.transportAttach(refused: refused))) }
        case .detachTransport:
            stepRunningOnFailure(behavior, store, &turn) { m, side, _ in m.detachTransportBody(&side) }
            // Nobody reads a reply after the detach, and an unspent credit holds the adapter
            // (#546 1b-3). The land lives on, so what the replies say has to be true (1b-4): the
            // mailed joins that haven't inserted end here, and one that steps later begins
            // nothing. Joins by call go on, and so does the leave of an attempt's end.
            membership.endAttemptReplies()
            let definitions = KeeperModel.flowDefinitions(behavior)
            let mailed = Set(flows.records.compactMap { $0.value.replyToken != nil && definitions[$0.value.definition].name == KeeperModel.joinFlowName ? $0.key : nil })
            if !mailed.isEmpty {
                flowEnd(where: { id, _ in mailed.contains(id) }, &turn)
                flowKickInputTurns(behavior, &turn)
            }
            turn.owe(.attemptRepliesEnd(keeping: []))
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .syncFollowUpDue(id):
            withUnsafeMutablePointer(to: &turn) { t in
                stepTakingOnFailure(behavior, store, t) { m, side, outputs in m.syncFollowUpDueBody(behavior, &side, &outputs, id: id) }
            }
        case .destroyTimerFired:
            // After the core ended (`endCore`, `.land` not live), nothing answers `drainEnded`
            // again: answered at once (Review r4 on #1037).
            guard turn.isLive(.land) else {
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
                break
            }
            // One fire, then the key ends, whatever the step decides: a later arm starts it fresh.
            // The fire reached this step only while the key was live with its timer (#1446), so it
            // is the current one.
            // Tests: whether the fire found its key live (a test's sent fire may not).
            let armed = turn.isLive(.destroyTimer)
            store.withSide { $0.probe?(armed ? "destroy-timer-fire-armed" : "destroy-timer-fire-unarmed") }
            endDestroyTimer(store, &turn)
            destroyTimerFires += 1
            var drains = false
            // A reservation is a player on its way back in (a takeover between its kick and its
            // insert, #1097 step 6): the room isn't empty for the timer while one is held. The
            // attempt's end re-arms the timer if it leaves the room empty (the step that prunes its row).
            // A leave in flight is the same (#1167): its player is out of `players` but its
            // OnLeave isn't applied yet, and a drain now would drop it. The leave's end re-arms
            // the timer (`rearmDestroyIfIdle`).
            // A join in flight is the same (#954 5c): on a tick land the join flow commits at the
            // next tick, and only the commit inserts the player and cancels the timer. The
            // attempt's end re-arms it (`endOfStep`, `pruneJoinRows`).
            if players.isEmpty, membership.rejoinReservations.isEmpty, membership.leavesInFlight.isEmpty, !hasJoinInFlight {
                startDrainIfIdle(behavior, store, &turn, cause: .emptyTimeout)
                drains = drainRequested && drainPhase != .finished
            } else if players.isEmpty {
                store.withSide { $0.destroyFiringIgnored = true }
            }
            // A caller of the fire (the test fire, `fireDestroyTimerForTesting`; the key's own
            // fire has none): a drain this firing started, or found running, answers once it
            // ends, as `.awaitDrained` does (Review r2 on #1037). A room no longer empty answers
            // at once.
            if let caller = turn.input {
                if drains {
                    parkPlainWait(caller, on: .drainEnded, behavior, store, &turn)
                } else {
                    turn.reply(to: caller, .success(.done))
                }
            }
        case let .landFailure(failure):
            let drainWasScheduled = inputDrainScheduled
            stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.landFailureBody(behavior, &side, &outputs, failure) }
            if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .serverInput(input):
            precondition(behavior.isTickless, "a tick land's server input is the .admitServerInput query")
            let drainWasScheduled = inputDrainScheduled
            let outcome = stepUnlessFailed(behavior, store, &turn) { m, side, outputs in m.serverInputBody(behavior, &side, &outputs, input) }
            // The kick's drain, as `.actionResolved` queues it: on a core the kick only sets the flag.
            if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
            // Nil: the step's prologue failed the land (#1425 M1), refused as a draining land.
            if let caller = turn.input { turn.reply(to: caller, .success(.serverInput(outcome ?? .refused(.draining)))) }
        case .requestJoinSyncTurn:
            withUnsafeMutablePointer(to: &turn) { t in
                stepTakingUnlessFailed(behavior, store, t) { m, side, outputs in m.requestJoinSyncTurnBody(behavior, &side, &outputs) }
            }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .action(envelope, who, cancelled, cancellation, enforcingLimits):
            let caller = turn.input
            actionStep(behavior, store, &turn, envelope, who, caller: caller, cancelled: cancelled, cancellation: cancellation, enforcingLimits: enforcingLimits)
        case let .clientEvent(event, who):
            let caller = turn.input
            clientEventStep(behavior, store, &turn, event, who, caller: caller)
        case let .join(call):
            let caller = turn.input
            // A `.join` is a call (Review's c2 on 5b-2b-1): its caller keys its cancel flag.
            // No early return: the step ends in `stepEpilogue` as every input's does, so its
            // `endOfStep` (the failure's teardown, the row prune) runs after the begin.
            guard let caller else { preconditionFailure("#954: a join flow begins only from a call") }
            joinFlowBegin(behavior, store, &turn, call, answers: .caller(caller))
        case let .attemptRequested(join, token):
            // Behind a detach, the reply table has answered it: it begins nothing.
            if !membership.attemptRepliesEnded {
                // Counted as an initialization waiter when it begins before the initialization
                // ended, as a call's join is when it parks on `.initialized` (C7 of the 1c-3
                // grouping): a test that waits for N waiters sees a mailed join too. The keeper's
                // own facade join sent as mail waited for the initialization before it was posted,
                // so it is never counted twice.
                if !didInitialize && initializationPhase != .notStarted { store.testHooks.initializationArrivals += 1 }
                var call = join.call
                #if DEBUG
                // The keeper's own join sent as mail for a test: with its harness marks and its intake.
                if let own = behavior.flowReads?.facadeJoins.withLock({ $0.take(token) }) { call = own }
                // An adapter's join carries values only; an attached harness still counts its arrival.
                if call.harnessMarks == nil { call.harnessMarks = behavior.flowReads?.mailedJoinMarks?(call.sessionID) }
                #endif
                joinFlowBegin(behavior, store, &turn, call, answers: .conversation(token: token))
            }
        case let .flowStep(step):
            let handoffs = withFlowFrameOnFailure(behavior, store, &turn, handsOff: true) { m, frame, turn in
                guard let entry = m.flowRoute(input, &frame, &turn) else {
                    preconditionFailure("#1238: a .flowStep input is the engine's")
                }
                return entry
            }
            // Read before any later entry clears it.
            let settled = flows.stepSettled
            // A `leave` flow's append hands its caller to the host (F4a): parked or answered
            // here, after the frame's step, in the same core turn.
            leaveFlowAnswers(behavior, store, &turn, handoffs)
            // An intake that waited for the initialization ran in this step (#546 1b-2).
            joinFlowDriveTakeovers(behavior, store, &turn)
            flowKickInputTurns(behavior, &turn)
            drainFlowEndIfDone(behavior, store, &turn)
            initializationFlowAfterEntry(behavior, store, &turn, settled: settled)
        case let .leave(who):
            let caller = turn.input
            let request = stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in
                if let sessionID = who.sessionID { m.membership.noteSessionLeft(of: who.playerID, sessionID: sessionID) }
                // A leave of one entry, by its generation (`leaveEntry`): the entry's own IDs
                // are used, and an entry of another generation is left alone.
                if case .entry(let generation) = who.ticket {
                    return m.leaveBegin(
                        behavior, &side, &outputs, playerID: who.playerID, clientID: who.clientID,
                        sessionID: who.sessionID, entryGeneration: generation, useEntryIdentity: true,
                        identityIfMoved: who.entryOrIdentity
                    )
                }
                return m.leaveBegin(behavior, &side, &outputs, playerID: who.playerID, clientID: who.clientID, sessionID: who.sessionID)
            }
            leaveDriveOrFlow(behavior, store, &turn, request, answers: caller.map { .caller($0) } ?? .nobody)
        case let .attemptEnded(end, token):
            attemptEndedStep(behavior, store, &turn, end, token: token)
        case let .syncDue(now, tickDeadline):
            syncDueStep(behavior, store, now: now, tickDeadline: tickDeadline, &turn)
        case let .actionResolved(sequence, resolved):
            // The worker's segment (A2), after the keeper's `.actionComplete` hold (the harness
            // holds the run instead).
            let drainWasScheduled = inputDrainScheduled
            stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in
                m.completeActionBody(behavior, &side, &outputs, sequence: sequence, resolved: resolved)
            }
            // A delivered tickless job kicks the drain (K2-2 plan §3.2): on the core that kick is
            // a queue entry, not the keeper's drain task (`scheduleInputDrain(_:_:)` stages none
            // on a core).
            if !drainWasScheduled, inputDrainScheduled { turn.queue(.inputDrainDue, behind: .land) }
        case let .actionJobReleased(sequence):
            stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.releaseCompletedActionJobBody(behavior, &side, &outputs, sequence) }
        case let .freeze(generation, timeout):
            let parked = freezeStep(&turn, generation: generation, timeout: timeout, assertsOnUnstartedLandKey: store.assertsOnUnstartedLandKey, landEnd: store.debugDrainLandEnd)
            // A registered freeze wait, counted for `.awaitWaitCount(.freezeRegistrations)` here,
            // outside the step's hold.
            if parked { store.testHooks.freezeArrivals += 1 }
        case let .resume(generation):
            if let kick = resumeStep(behavior, &turn, generation: generation, landEnd: store.debugDrainLandEnd) {
                // Tests: a failure posted here is the kick wait's step's prologue's to take.
                store.withSide { side in side.probe?("resume-kick-registration") }
                // The resume's kick wait (see `resumeStep`), on the side through the step frame.
                // Nil: the step's prologue failed the land and dropped the held inputs, so no
                // turn will answer the wait; the kick's work ends here (Codex r2 F5 on #1430).
                if stepUnlessFailed(behavior, store, &turn, { _, side, _ in side.coreInputReplies.waits[kick] = .serverInputKick }) == nil {
                    store.withSide { side in debugEndWork(&side) }
                }
            }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        // The initialization (F6a-1, the only path since F6c-1): `.initialize` begins its flow,
        // whose links run the segments; a drain during it ends the flow at the engine's seams.
        case .initialize:
            // The keeper's `performInitialization`, its first segment.
            switch initializationPhase {
            case .notStarted:
                guard initializationInstance == nil else {
                    preconditionFailure("the initialization runs once: .initialize while its flow instance is live")
                }
                guard let index = behavior.initializationFlowIndex else {
                    preconditionFailure("the initialization on a core that declared no initialization flow")
                }
                initializationFlowStart(behavior, store, &turn, index)
            case .replaying, .inFlight, .startingLoops, .done, .failed, .abandonedByDrain:
                preconditionFailure("the initialization runs once: .initialize in phase \(initializationPhase)")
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
        case .listEntries:
            // A failure take can run midway through an insert. Only this input reads the
            // complete player map and its generation watermark together.
            behavior.entryNotices.post(.listed(players.mapValues { $0.generation }, mark: entryGenerations.lastIssued))
        case .joinCallerCancelled:
            // D39: the engine ends each flagged join's instance through its own seam exit.
            let flagged = flows.records.sorted { $0.key.raw < $1.key.raw }.compactMap(\.value.caller).filter { flowCallerFlag($0, behavior) }
            // Tests (#546 B3-3d PR 1a, v1/v2): a void set here, after the flags were read, is
            // carried by its own mail to a later scan.
            store.testHooks.joinCallerCancelledScanned?()
            for caller in flagged { flowCallerWake(caller, &turn) }
        case let .awaitTest(wait):
            awaitTest(wait, behavior, &turn)
        case let .failLandForTesting(failure):
            stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.failLand(behavior, &side, &outputs, failure) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .markDrainingForTesting(cause):
            stepRunningOnFailure(behavior, store, &turn) { m, side, _ in
                side.sharedDrainFlag.set(cause: cause)
                m.players.removeAll()
                side.playerServices.removeAll()
                m.membership.clearForTeardown()
            }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case .takeSequenceWhileLentForTesting:
            stepRunningOnFailure(behavior, store, &turn) { m, side, _ in m.takeSequenceWhileLentForTesting(behavior, side) }
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case .restartLoopsForTesting:
            startLoops(behavior, &turn)
            if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
        case let .flowForTesting(command):
            // Tests: a failure posted here is the flow frame's prologue's to take (#1425).
            store.withSide { side in side.probe?("flow-for-testing") }
            switch command {
            case let .begin(definition, value):
                withFlowFrameUnlessFailed(behavior, store, &turn) { m, frame, turn in m.flowBegin(definition, caller: nil, value: value, &frame, &turn) }
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
            case let .beginCalled(definition, value):
                // The flow answers the caller when it ends.
                let caller = turn.input
                // Nil: the step's prologue failed the land and no flow began to answer the caller
                // (Codex r3 on #1430).
                if withFlowFrameUnlessFailed(behavior, store, &turn, { m, frame, turn in m.flowBegin(definition, caller: caller, value: value, &frame, &turn) }) == nil,
                   let caller {
                    turn.reply(to: caller, .failure(LandInputRejection.landClosed))
                }
            case .releaseAll:
                flowRelease(where: { _ in true }, &turn)
                if let caller = turn.input { turn.reply(to: caller, .success(.done)) }
            }
            flowKickInputTurns(behavior, &turn)
        case .endCoreForTesting:
            // The drain flow's teardown is live (F5a): the core ends only after it (F5-core's
            // `flowEndAll` precondition), so an early end is refused here, as a test-only answer,
            // never by the engine's trap.
            if flows.records.values.contains(where: { $0.isTeardown }) {
                if let caller = turn.input { turn.reply(to: caller, .failure(KeeperEndDuringTeardownRefusal())) }
                break
            }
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
            stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in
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
            let outcome = stepRunningOnFailure(behavior, store, &turn) { m, side, _ -> Result<InputOutcome, any Error>? in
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
                // A started drain is a requested one, whoever sent the start, so a later
                // claimer joins it (`startDrainIfIdle` keys on the request, as the keeper on
                // `drainTask`).
                // The loops end in the drain's first step: a fire already due is dropped with the
                // key (plan §D5).
                endLoops(&turn)
                drainRequested = true
                store.withSide { $0.sharedDrainFlag.noteDrainRequested() }
                drainFlowStart(behavior, store, &turn)
            case .waitingForTick, .flow, .finished:
                preconditionFailure("the drain starts once: .drainStart in phase \(drainPhase)")
            }
        case let .tickRecordTaken(tickId):
            // The tick-record hold (plan §13.1): the tick's in-flight work ends here, once.
            precondition(ticksInFlight > 0, "the record of tick \(tickId) was taken with no tick in flight")
            endTick(behavior, store, &turn)
            answerTickWaits(&turn, through: tickId)
            // A loop tick's end re-arms the schedule (plan §D4); another tick's record (a manual
            // tick's, or one from before a restart) leaves it as it is (§D5, row n9).
            finishLoopTick(store, &turn, tickId: tickId)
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
        }
    }

    /// A step's tail (#953 W7, §2.1): `endOfStep`, the stepped-input hook, then the debug
    /// mirror, in that order. Every input's step ends here (`handle`), and so does a freeze
    /// caller's timeout, which the barrier steps outside `handle` (`handleWaitEnded`).
    mutating func stepEpilogue(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, since stepBaseline: Int, failureNotedBefore: Bool = true, route: String) {
        if !failureNotedBefore { failureMailBackstop(behavior, store) }
        endOfStep(behavior, store, &turn, since: stepBaseline)
        store.withSide { side in side.onInputSteppedForTesting?(route) }
        updateDebugMirror(store.debugMirror, syncsInTurn: store.withSide { $0.syncsInTurn(behavior) })
    }

    /// The step-end backstop (#1335 F5-0, plan §3.1 (b)): a failure this step's take noted (the
    /// box was empty when the step began) that the land hasn't failed on yet, because its taker
    /// only refused on it (the flow engine's final check), fails the land in this step, before
    /// `endOfStep` starts its teardown. Each failure has one consumer: a taken mail is never
    /// stepped again. A failure noted before the step waits for its boundary reader, as before.
    /// Returns whether this backstop failed the land. On a land that has already failed (the
    /// drain flag holds its failure), it does nothing and returns false.
    @discardableResult
    mutating func failureMailBackstop(_ behavior: KeeperBehavior, _ store: KeeperSideStore) -> Bool {
        guard behavior.config.mode == .live else { return false }
        guard let reads = behavior.flowReads, reads.notedFailure.failure != nil, reads.drainFlag.failure == nil else { return false }
        // The take-less core: this step is the failure's own, and its body is the apply.
        return stepCore(behavior, store) { m, side, outputs in
            let before = side.failure == nil
            _ = m.applyPendingTransportFailure(behavior, &side, &outputs)
            return before && side.failure != nil
        }.result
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

    /// `withTestHooks` for a reader that runs at every step's end (#1382, `reportSubModels`):
    /// nil, without running `body`, while the side store isn't bound yet (a mail can step before
    /// `.startLand` binds it). It hands `body` the hooks only, never the side.
    func withTestHooksIfBound<R>(_ behavior: KeeperBehavior, _ body: (KeeperStoreTestHooks) -> R) -> R? {
        guard let store = behavior.sideStore else { return nil }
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
    /// The keeper's mail (#1335 F5-0, plan §3.1). `.landFailure` is noted in the land's set-once
    /// box, which the next step boundary reads (a reader mid-step takes it first). On a started
    /// land the first one also starts the check (`KeeperEffect.landFailureCheck`, #1498): a step
    /// may never come (an idle tickless land), and the check, a later entry, applies the box
    /// then. Queued here instead, the input would step in this entry's mail segment, ahead of
    /// the entry's own step, and take the failure from the step whose prologue applies it.
    /// `.landFailureSubmitted` queues the `.landFailure` input behind `.land`, which sequences it
    /// as a pending item, as the keeper's awaited submit did. A mail step has no turn of its own
    /// to fail the land in with the step's epilogue, so it queues the input.
    mutating func handleMail(_ mail: KeeperMail, _ turn: inout MailTurn<KeeperModel>) {
        defer { reportSubModels(turn.behavior, route: "mail") }
        switch mail {
        case let .landFailure(failure):
            guard let reads = turn.behavior.flowReads else { preconditionFailure("F5-0: a core-driven keeper's mail needs its flow reads") }
            reads.notedFailure.note(failure)
            // Before `.startLand` the start's steps read the box; the side store may be unbound,
            // so no input may step then (as `.landFailureSubmitted`'s stash says).
            // The check carries this mail's failure, which equals the box's first cause: this is
            // the first `.landFailure` mail on a started land, and a note from before the start was
            // applied by the start's own reader (Review on #1501).
            if turn.isLive(.land), !landFailureCheckStarted {
                landFailureCheckStarted = true
                turn.run(.landFailureCheck(failure))
            }
        case let .landFailureSubmitted(failure):
            // Before `.startLand` the side store may be unbound: the input waits for the start.
            // After the land's end (`.land` retired) the stash is never read: the land already
            // ended with its first cause, as a submit after the end went nowhere before F5-0.
            guard turn.isLive(.land) else {
                if failureSubmittedBeforeStart == nil { failureSubmittedBeforeStart = failure }
                return
            }
            _ = turn.queue(.landFailure(failure), behind: .land)
        case let .landFailureClaimed(failure, kind):
            // The claimed first failure of a kind (§R6.10): taken as that kind. A claimed note is
            // noted and applied through #1501's check (rev 16.1); a claimed submit is queued
            // behind `.land`, sequenced as a submit is. A claim exists only after `.startLand`.
            turn.behavior.flowReads?.credits.holdsForTesting.claimTaken?(kind, .mailStep)
            if kind == .submit {
                _ = turn.queue(.landFailure(failure), behind: .land)
                return
            }
            guard let reads = turn.behavior.flowReads else { preconditionFailure("F5-0: a core-driven keeper's mail needs its flow reads") }
            reads.notedFailure.note(failure)
            if turn.isLive(.land), !landFailureCheckStarted {
                landFailureCheckStarted = true
                turn.run(.landFailureCheck(failure))
            }
        case .relistEntries:
            turn.behavior.flowReads?.credits.relistTaken()
            _ = turn.queue(.listEntries, behind: .land)
        case .joinVoided:
            // Re-arm and clear first (§R5.3), then the scan's input (§R6.9). A void credit
            // exists only after `.startLand`, so `.land` was started; after its end the queue
            // returns false and there is no parked join left to wake.
            turn.behavior.flowReads?.credits.voidTaken(by: .mailStep)
            _ = turn.queue(.joinCallerCancelled, behind: .land)
        case let .attemptEnded(end, token):
            attemptEndTaken(end, token: token, &turn)
        case let .attemptRequested(join, token):
            attemptRequestTaken(join, token: token, &turn)
        }
    }

    /// A step's take of the `landFailure` mail (F5-0): every mail taken is noted in the land's
    /// set-once box, which the reader that took it reads next. Lent to a body through
    /// `KeeperTurnSide.withFailureTake`, and called before the flow engine's final check.
    static func takeFailureMail(_ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {
        guard let reads = behavior.flowReads else { return }
        for mail in turn.takeMail() {
            switch mail {
            case let .landFailure(failure): reads.notedFailure.note(failure)
            // A take runs in a step of a started land: `.land` is live.
            case let .landFailureSubmitted(failure): _ = turn.queue(.landFailure(failure), behind: .land)
            case let .landFailureClaimed(failure, kind):
                // As its kind: a claimed note is noted (the reader that took it reads it next),
                // then queued; a claimed submit is queued behind `.land`.
                reads.credits.holdsForTesting.claimTaken?(kind, .inStepTake)
                if kind == .note { reads.notedFailure.note(failure) }
                _ = turn.queue(.landFailure(failure), behind: .land)
            case .relistEntries:
                reads.credits.relistTaken()
                _ = turn.queue(.listEntries, behind: .land)
            case .joinVoided:
                reads.credits.voidTaken(by: .inStepTake)
                _ = turn.queue(.joinCallerCancelled, behind: .land)
            case let .attemptRequested(join, token):
                if !turn.queue(.attemptRequested(join, token: token), behind: .land) { turn.owe(.attemptReply(token: token, .join(.landClosed))) }
            case let .attemptEnded(end, token):
                if !turn.queue(.attemptEnded(end, token: token), behind: .land) { turn.owe(.attemptReply(token: token, .end(.landClosed))) }
            }
        }
    }

    /// The flow engine's take before its final check (F5-0): a failure posted during the step
    /// stops the commit.
    static func flowTakeBeforeFinalCheck(_ turn: inout Turn<KeeperModel>) {
        takeFailureMail(turn.behavior, &turn)
    }

    mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<KeeperModel>) {
        defer { reportSubModels(turn.behavior, route: "abandoned") }
        runEntryEndingFailedStep(&turn) { m, turn in m.handleAbandonedRoute(request, why, &turn) }
        // Defensive, as in `handleWaitEnded` (#1446 D2): no `endOfStep` here, so a staged intent
        // would be applied here; the same probe found none at this point (#1578).
        if let store = turn.behavior.sideStore { applyDestroyTimerIntent(store, &turn) }
    }

    private mutating func handleAbandonedRoute(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<KeeperModel>) {
        // A flow's request first (#954): the engine owns its abandonment.
        if flowAbandoned(request, why, &turn) { return }
        // A flow host's own request whose worker returned no input comes here as `.noResult`
        // (the core's #1213 contract). The keeper's own nil is the sync follow-up worker's stop
        // once its keeper is gone (`LiveLandTurns.perform`), which ends nothing: it keeps the
        // nil completion it had before the keeper hosted flows (#1234 MF2).
        if why == .noResult { return }
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        stepRunningOnFailure(behavior, store, &turn) { m, side, _ in
            guard let id = side.coreInputReplies.syncFollowUps.first(where: { $0.value.request == request })?.key else { return }
            m.endSyncFollowUp(&side, id: id)
        }
        // Not a step through `handle`, so no `endOfStep`: the work it ended answers its waiters
        // here (Review r2 on #1063, MF2). Only those: no later input may come to wake them.
        answerTestWaits(behavior, &turn, kinds: [.requestedSyncWork])
    }

    /// `.awaitTest`'s step (#953 W4): the caller is answered at once when its condition already
    /// holds or the core ended; otherwise it waits in the barrier under `.test(wait)`, counted
    /// in `testWaitsParked`, and is answered by the first step that leaves the condition true
    /// (`answerTestWaits`), or withdrawn when cancelled.
    mutating func awaitTest(_ wait: KeeperTestWait, _ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {
        guard let caller = turn.input else { return }
        if testWaitHolds(wait, behavior, &turn) || !turn.isLive(.land) {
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
                }
            }
        case .refused(_, .cancelled):
            turn.reply(to: caller, .failure(CancellationError()))
        case .refused(_, .ended):
            turn.reply(to: caller, .success(.done))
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
        case let .waitCount(kind, atLeast):
            waitCountReached(kind, atLeast: atLeast, arrivals: withTestHooks(behavior) { ($0.initializationArrivals, $0.freezeArrivals) }, &turn)
        }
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
            let work = requestedSyncWork, inFlight = debugInFlightWork, drainScheduled = inputDrainScheduled, fires = destroyTimerFires
            let arrivals = withTestHooks(behavior) { ($0.initializationArrivals, $0.freezeArrivals) }
            let initialization = (arrivals.0, didInitialize), freezes = arrivals.1
            if kind == .waitCount, leaveEndWaiters == nil { leaveEndWaiters = leaveEndWaiterCounts(&turn) }
            let counts = leaveEndWaiters ?? [:]
            let joinsAwaitingTick = joinsAwaitingTick(leaveEndWaiters: counts)
            let released = flowHostRelease(where: { key in
                guard case let .test(wait) = key, wait.kind == kind else { return false }
                switch wait {
                case .inFlightWorkIdle: return inFlight == 0
                case .inputDrainIdle: return !drainScheduled
                case let .requestedSyncWork(atMost): return work <= atMost
                case let .waitCount(count, atLeast):
                    return Self.waitCountReached(count, atLeast: atLeast, initialization: initialization, freezes: freezes, joinsAwaitingTick: joinsAwaitingTick, leaveEndWaiters: counts,
                                                 destroyTimerFires: fires)
                }
            }, &turn)
            endTestWaits(released, behavior)
            for wait in released { turn.reply(to: wait.caller, .success(.done)) }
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
        defer { reportSubModels(turn.behavior, route: "lateResult") }
        // No entry prologue (#1425): a late result only retires its closed request in the
        // engine's table; it runs no step and acts on no land, so a noted failure waits for the
        // next entry that does.
        // A flow's request closed before its worker returned (#954): it only retires.
        flowRouteLate(input)
        assert(turn.behavior.sideStore?.withSide({ $0.destroyTimerIntent }) == nil, "#1446: a late result ran a body that set the destroy timer's intent")
    }

    mutating func endOfStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, since stepBaseline: Int) {
        endOfStepRuns &+= 1
        // The step's backstop, before the failure's teardown starts: a refusal made during this
        // step (`handle` or `answer`, from `stepBaseline`) that no frame, `callOut` or site
        // backstop applied ends the land in this step (Review r1 on #997, MF1).
        applyLateReentryOutsideFrame(behavior, store, since: stepBaseline, endsTicklessTurn: true)
        // F4a: a leave flow's resolver inputs cross only within the step that begins it.
        assert(store.withSide { $0.leaveFlowResolverInputs.isEmpty && $0.leaveFlowCallerlessAnswers.isEmpty },
               "F4a: a leave flow's resolver inputs or callerless answer outlived its step")
        releaseCoreHeldIntakes(behavior, store, &turn)
        startFailureTeardownIfNeeded(behavior, store, &turn)
        resumeStopAfterShutdownTurn(behavior, store, &turn)
        // The join flows' takeover waits (#954 5b-2b): a join parked on its player's leave in
        // flight is released once that leave's marker is gone or replaced; each released
        // instance resumes in a later step, so the teardown and the stop's resume above see
        // nothing it stores in this step.
        if !flows.records.isEmpty {
            let inFlight = membership.leavesInFlight, initialized = didInitialize
            // Tests: a failure posted here is the release's engine take's (Codex r3 on #1430).
            store.withSide { side in side.probe?("end-of-step-flow-release") }
            flowRelease(where: { key in
                switch key {
                case let .leaveEnd(player, generation): inFlight[player] != generation
                // The joins parked at the initialization's gate (#546 1b-2).
                case .initialized: initialized
                default: false
                }
            }, &turn)
        }
        // The one end hook of the join rows (c1): an attempt with no record left, and not waiting
        // for the initialization, before its intake makes one (#546 1b-2).
        // The waiting ones are collected once, and only when some row has no record.
        var awaiting: Set<UInt64>?
        let ended = behavior.flowReads?.pruneJoinRows(live: { attempt in
            if membership.joinAttempts[attempt] != nil { return true }
            if awaiting == nil { awaiting = joinsAwaitingIntake }
            return awaiting?.contains(attempt) == true
        }) ?? 0
        // Intake, validation and resolver refusals all end a join row here (#1306).
        // A committed join has inserted its player and cancelled the timer.
        if ended > 0, players.isEmpty, behavior.ops.config.destroyWhenEmptyAfter != nil {
            stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
                m.rearmDestroyIfIdle(behavior, &side, &outputs, joinEnded: true)
            }
        }
        // The teardown's request again, after the last place in the step that can fail the land:
        // the takeover waits' release and the join rows' pruning (a failure posted from a reply),
        // and the re-arm (its prologue or its body), all after the request above (Codex r2 F3 and
        // r3 on #1430). The prologue's pair without its entry flag: the take, then the backstop,
        // which applies a failure only noted (an engine's take before its final check, in
        // `flowRelease`, notes the mail and latches it in the engine, but applies nothing).
        // A land already draining, or not failed, returns at once. Before the dropped inputs'
        // answers, the freeze and test waits and the staged follow-ups: the backstop's `failLand`
        // drops the pending inputs, whose callers this step answers (Review on #1430). Nothing
        // after this takes the mail.
        if behavior.config.mode == .live, turn.isLive(.land) {
            KeeperModel.takeFailureMail(behavior, &turn)
            _ = failureMailBackstop(behavior, store)
        }
        startFailureTeardownIfNeeded(behavior, store, &turn)
        // The empty-room timer's intent (#1446 D2), after its last producer (the join rows' re-arm
        // above) and the teardown's second request, so an arm on a land that just failed is
        // dropped.
        applyDestroyTimerIntent(store, &turn)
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
        answerTestWaits(behavior, &turn, kinds: [.waitCount, .inFlightWorkIdle, .inputDrainIdle])
        // The attached gate's copy agrees with the port (plan §14.2): a writer that bypassed
        // `attachedTransport` would leave a refusal during a step closing the wrong gate.
        assert(store.withSide { $0.attachedGateMatches }, "KeeperModel: the attached gate's copy differs from the attached transport")
        // Every failure a step's prologue applied has its teardown requested by the step's end
        // (Codex r2 F3 on #1430): a failed land with no drain requested never tears down.
        // A failure only noted, or latched by the flow engine, counts: the land is failed for the
        // engine (Codex r3 on #1430). A drain whose cause is set and isn't a failure (a stop's
        // shutdown turn) is the land's end, and that cause's own path requests it: a failure noted
        // after the cause isn't the land's (Codex r4 on #1430). An ended core asks no teardown.
        assert(!turn.isLive(.land) || !store.withSide { side in
            KeeperModel.failedWithoutTeardown(drainRequested: drainRequested, draining: side.isDraining, failure: side.failure,
                                              noted: behavior.flowReads?.notedFailure.failure, latched: flows.landFailure)
        }, "#1425: a step ended on a failed land with no teardown requested")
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
        // An older generation can't freeze over a newer one (#1312 M4 §2.9): a released span's
        // drain, submitted late (its caller's cancellation doesn't retract it), would replace the
        // active generation, and its resume would then thaw the newer freeze.
        guard generation > debugReleasedGeneration, generation >= (debugActiveGeneration ?? 0) else {
            if let caller { turn.reply(to: caller, .success(.frozen(drainOutcome(.released, landEnd)))) }
            return false
        }
        debugFrozen = true
        debugActiveGeneration = generation
        // The freeze drops the sync folded into the next tick (4e).
        loopFold = nil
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

    /// The owner's teardown of the core (plan §15, 4d-4): `Turn.endAll` closes the intake, so a
    /// later `.normal` call is refused `closed` (the facade answers each entry as the keeper's on
    /// a destroyed land), and ends the core's barrier waits (a rejoin parked on a leave steps
    /// `handleWaitEnded(.ended)`, b6; a later `wait` is refused `.ended`, b7). `endAll` would end the
    /// barrier's waits unanswered, so each kind is released and answered here first, in this
    /// step, in today's order (Review r3 and r4 on #1004; #953 §3): a freeze as its drain ended (`.closed` on a destroyed land),
    /// an initialization wait with its answer (or `closed` if it never ended), and the stops and
    /// drain waits `.done`.
    mutating func endCore(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        // An initialization instance still live (only a test's early end, `.endCoreForTesting`)
        // ends in `flowEndAll` without `initializationFlowEnded`: what it parked goes here, so a
        // submission or the resolvers' executors don't outlive the core (F6c-2 S3).
        behavior.flowReads?.initialization.clear()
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
        // An ended core takes no record and ends no drain: its ticks' callers return.
        done += releasePlainWaits(&turn, where: { if case .tick = $0 { true } else { false } })
        // `endAll` closes every follow-up: no requested sync work is left to wait for. Its
        // waits leave the core's barrier here, answered, before `endAll` would end them.
        done += endedTestWaits(.requestedSyncWork, behavior, &turn)
        // The waiter counts' test waits: an ended core answers them, as `.awaitTest` does.
        done += endedTestWaits(.waitCount, behavior, &turn)
        for caller in done { turn.reply(to: caller, .success(.done)) }
        // The inputs still pending are dropped first (#546 1b-1): the callers waiting for their
        // turns, and the readers parked on their slots, get `landClosed`. An in-flight record's
        // `.recordTaken` would otherwise go on to apply them on the ended core. A finished drain
        // dropped them already, so only an early end (`.endCoreForTesting`) finds one.
        store.withSide { side in dropPendingInputs(behavior, &side, reason: "the core ended") }
        answerDroppedCoreInputWaits(behavior, store, &turn)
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
        // The input-turn waits, by the same rule: one whose record is in flight stays, and
        // `.recordTaken` answers it after the end, since its input was applied. The drop above
        // answered the rest, so no other wait is left: a conversation's would never be answered.
        let unanswered: [KeeperCoreInputWait] = store.withSide { side in
            let sequences = side.coreInputReplies.waits.keys.filter { !inFlightRecords.contains($0) }.sorted()
            return sequences.compactMap { side.coreInputReplies.waits.removeValue(forKey: $0) }
        }
        assert(unanswered.isEmpty, "#546 1b-1: the core's end found \(unanswered.count) input-turn wait(s) whose input is neither pending nor in flight")
        for wait in unanswered { answerCoreInputWait(behavior, store, &turn, wait, .failure(LandInputRejection.landClosed)) }
        // The armed empty-room timer ends with every key (`endAll`, below): its fire is dropped
        // (#1446). The deadline and the mirror are cleared here, as the key's other ends do.
        destroyTimerDeadline = nil
        store.withSide { $0.destroyTimerArmedOnCore = false; $0.destroyTimerIntent = nil }
        // The engine's end (#954 5b-2a): it drops the flow items still pending, each in its own
        // step (MF-4), ends every instance, and calls `turn.endAll()` itself.
        flowEndAll(&turn)
        // Behind the replies this step owes, the instances' own included (#546 1b-3).
        turn.owe(.attemptRepliesEnd(keeping: attemptRepliesInFlight(store)))
    }

    /// Whether `kind`'s count is at least `atLeast` (`.awaitWaitCount`); `.initialization` also
    /// once the initialization has ended, as the keeper's watcher returns then.
    /// `arrivals`: the store's test counts, read by the caller outside the hold.
    func waitCountReached(_ kind: KeeperWaitCount, atLeast: Int, arrivals: (initialization: Int, freezes: Int), _ turn: inout Turn<KeeperModel>) -> Bool {
        let leaveEndWaiters = leaveEndWaiterCounts(&turn)
        return Self.waitCountReached(kind, atLeast: atLeast, initialization: (arrivals.initialization, didInitialize),
                                     freezes: arrivals.freezes, joinsAwaitingTick: joinsAwaitingTick(leaveEndWaiters: leaveEndWaiters), leaveEndWaiters: leaveEndWaiters,
                                     destroyTimerFires: destroyTimerFires)
    }

    /// The joins a tick would move on (`KeeperWaitCount.joinsAwaitingTick`): the join flow's input
    /// turns waiting in `pendingItems`, and each leave input waiting there that a join is parked
    /// behind (`leaveEndWaiters`: a takeover's kick, a rejoin during the player's leave). A tick
    /// applies that leave, and the leave's end lets the join go on (#954 F2: without the leave's
    /// item, `stepTicks` never stepped a takeover whose kicked leave ran OnLeave resolvers).
    func joinsAwaitingTick(leaveEndWaiters: [PlayerID: Int]) -> Int {
        pendingItems.reduce(0) { count, item in
            switch item {
            case let .flowInputTurn(flowItem):
                return flowInputTurnIsJoin(flowItem.engineSequence) ? count + 1 : count
            case let .lifecycle(lifecycle) where lifecycle.kind == .leave:
                let parked = lifecycle.playerID.flatMap { leaveEndWaiters[$0] } ?? 0
                return parked > 0 ? count + 1 : count
            default:
                return count
            }
        }
    }

    private static func waitCountReached(
        _ kind: KeeperWaitCount, atLeast: Int, initialization: (arrivals: Int, ended: Bool), freezes: Int, joinsAwaitingTick: Int, leaveEndWaiters: [PlayerID: Int],
        destroyTimerFires: Int
    ) -> Bool {
        switch kind {
        case .destroyTimerFires: destroyTimerFires >= atLeast
        case .initialization: initialization.arrivals >= atLeast || initialization.ended
        case .freezeRegistrations: freezes >= atLeast
        case let .leaveEnd(player): (leaveEndWaiters[player] ?? 0) >= atLeast
        case .joinsAwaitingTick: joinsAwaitingTick >= atLeast
        }
    }

    /// The joins waiting now on each leave in flight.
    private func leaveEndWaiterCounts(_ turn: inout Turn<KeeperModel>) -> [PlayerID: Int] {
        var counts: [PlayerID: Int] = [:]
        for (player, generation) in membership.leavesInFlight {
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
        defer { reportSubModels(turn.behavior, route: "query") }
        let behavior = turn.behavior
        guard let store = behavior.sideStore else { preconditionFailure("K2-1: a core-driven keeper needs its side store") }
        // A query reads the land too (a live land's admission, its state): a failure already
        // noted fails the land before the answer is read (#1425). A failure this prologue
        // applied is the query's own, answered as the query's body would have answered it.
        let failedBefore = store.withSide { $0.failure != nil }
        _ = stepPrologue(behavior, store, &turn)
        let appliedHere = failedBefore ? nil : store.withSide { $0.failure }
        let stepBaseline = behavior.reentrySentinel.reentryViolations
        // The facade's in-step debug reads answer from this copy (Review r4 on #1004).
        defer {
            store.debugMirror.debugFrozen = debugFrozen
            store.debugMirror.lastCommittedTickId = lastCommittedTickId
            store.debugMirror.syncsInTurn = store.withSide { $0.syncsInTurn(behavior) }
        }
        let answer = answerQuery(behavior, store, query, &turn, appliedHere: appliedHere)
        // A query step can fail the land (a refused `callOut` → `failLand`): its teardown, the
        // drop's failed waits and the rest of a step's end run here, as `handle`'s. A tick land's
        // job intake is this query's (`.admitAction`): its start runs here too.
        endOfStep(behavior, store, &turn, since: stepBaseline)
        return answer
    }

    private mutating func answerQuery(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ query: KeeperQuery, _ turn: inout Turn<KeeperModel>, appliedHere: LandFailure?) -> KeeperAnswer {
        switch query {
        case let .admitAction(envelope, caller, enforcingLimits, cancelled):
            // The keeper's `submit` on a tick land: the intake's segment, answered at once (the
            // append's ACK, or a job's `.pending`; jobs run on the core from K2-2).
            precondition(!behavior.isTickless, "K2-1: a tickless land's action is the .action input")
            let result = stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
                Result {
                    try m.actionIntakeBody(behavior, &side, &outputs, envelope, playerID: caller.playerID, clientID: caller.clientID,
                                           sessionID: caller.sessionID ?? behavior.config.systemSessionID, ticket: caller.ticket, enforcingLimits: enforcingLimits, isTickless: false,
                                           callerCancelled: cancelled)
                }
            }
            // A failure posted since the query's prologue failed the land in the step's own (#1425 M1).
            guard let result else { return .actionSubmission(.failure(LandInputRejection.landClosed)) }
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
            // Nil: the step's prologue failed the land (#1425 M1), which refuses as a draining land.
            return .serverInput(stepUnlessFailed(behavior, store, &turn) { m, side, outputs in m.serverInputIntake(behavior, &side, &outputs, input) } ?? .refused(.draining))
        case let .admitClientEvent(event, caller):
            // A tick land's event (the keeper's `handleClientEvent` with a tick handler): the
            // intake's segment C1, queued for the next tick. A tickless land's is `.clientEvent`.
            precondition(!behavior.isTickless, "a tickless land's event is the .clientEvent input")
            let result = stepUnlessFailed(behavior, store, &turn) { m, side, _ in
                Result {
                    let awaited = try m.clientEventIntake(behavior, &side, event, playerID: caller.playerID, clientID: caller.clientID,
                                                          sessionID: caller.sessionID ?? behavior.config.systemSessionID, ticket: caller.ticket)
                    precondition(awaited == nil, "a tick land's event doesn't wait")
                }
            }
            return .clientEventQueued(result ?? .failure(LandInputRejection.landClosed))
        case let .syncTurnTicket(attachment, owner):
            // The keeper's `syncTurnTicket(attachment:)`, in its order: a live land, not failed or
            // draining, then the attachment (#1522 §3.4: current, on an attached keeper), then
            // the attached port's witness for the owner. The witness is asked through `callOut` in
            // the step's frame (Review r1 on #997, MF1): a callback from it is refused by the
            // facade (`refusesDuringStep`), and the refusal ends the land here. A state refusal
            // runs no frame.
            guard acceptsSyncTurnState(behavior, store) else { return .syncTurnTicket(nil) }
            return .syncTurnTicket(stepUnlessFailed(behavior, store, &turn) { m, side, outputs -> SyncTurnTicket? in
                guard let port = m.attachedPort(side, presenting: attachment) else { return nil }
                guard m.syncWitness(behavior, &side, &outputs, port, owner) else { return nil }
                return m.syncBinding.current
            } ?? nil)
        case let .syncTurnNow(attachment, owner, reason, ticket):
            // The keeper's `syncTurnNow(attachment:reason:ticket:)`, in `acceptsSyncTurn`'s order:
            // the state's checks, then the attachment (#1522 §3.4), then the attached port's
            // witness, the ticket and one sync-only turn, all in the step. The witness goes through `callOut` (as `.syncTurnTicket`'s,
            // MF1). The body's own reads (`syncsInTurn`) read the stored binding (K2-2 commit
            // 3a), which the attach's witness set.
            let stateAccepts = acceptsSyncTurnState(behavior, store)
            return .syncTurn(stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
                m.requestedSyncTurnsForTesting[reason, default: 0] += 1
                // The failure the entry's prologue applied is this call's: its caller gets it, as
                // the sync-only turn's own read answered before the prologue (#1425).
                guard stateAccepts else { return appliedHere.map { .landFailed($0) } ?? .skipped }
                guard let port = m.attachedPort(side, presenting: attachment) else { return .skipped }
                guard m.syncWitness(behavior, &side, &outputs, port, owner) else {
                    // A re-entry from the witness ended the land in this call (`callOut`): its
                    // caller gets the failure, as a re-entry from the phase answers, not a skip
                    // (K2-3; the land accepted the turn, so any failure now is this call's).
                    if let failure = side.failure { return .landFailed(failure) }
                    return .skipped
                }
                if let ticket, !m.syncBinding.isCurrent(ticket) { return .skipped }
                // The keeper's consume (K2-2 commit 3c): an `.afterTurn` slot armed under this
                // attachment is taken before the phase, which may arm the next; the slot owns its
                // work, so it ends here and the slot's wake later finds nothing. Matched by the
                // binding generation (#1522 I4), not by port identity.
                if let pending = side.pendingSyncTurnAfterTurn, pending.binding == m.syncBinding.current {
                    side.pendingSyncTurnAfterTurn = nil
                    m.endRequestedSyncWorkOnCore()
                }
                return KeeperModel.syncOnlyTurnBody(&m, behavior, &side, &outputs, transport: port, joinSyncOnly: false)
            } ?? store.withSide { side in side.failure.map { .landFailed($0) } ?? .skipped })
        case let .settle(attachment, owner, generation, deadline):
            let fence = KeeperSettleFence(generation: generation, deadline: deadline)
            // The keeper's `settleTurn(attachment:fence:)`: the body checks the land, the deadline and
            // the generation, and only then asks the witness, through `callOut`, so a re-entry
            // from it ends the land in this step (#948 round 2). `owner` stands in for the
            // keeper reference, which a core's side leaves empty: its staged closures must not
            // reach the source keeper.
            // A failure this query's prologue applied is its own: answered `.failed`, as the
            // settle's own read answered before the prologue (#1425 S2), not `.closed`.
            if let appliedHere { return .settle(.failed(appliedHere)) }
            return .settle(stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
                m.settleBody(behavior, &side, &outputs, attachment: attachment, fence: fence, owner: owner)
            } ?? store.withSide { side in side.failure.map { .failed($0) } ?? .closed(nil) })
        }
    }
}

extension KeeperModel {
    /// The core's end that a drain finished during the initialization left for its end.
    mutating func endCoreAfterInitializationIfDue(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard endsCoreAfterInitialization else { return }
        endsCoreAfterInitialization = false
        endCore(behavior, store, &turn)
    }

    /// The drain's end on the host (the drain flow's end once its instance is gone, F5a): the
    /// released stand-in replaces the transport, then the stop callers and `.drainEnded` waits,
    /// and the core's end. (The step
    /// emitted a `.detachTransport` output no owner ever read, since #969; F5a removed it.)
    mutating func drainEnded(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        drainPhase = .finished
        // The credits' retirement (§R6.1): each stored credit holds the core through its wake, so
        // a destroyed keeper drops them here or is never freed. The only destruction site: every
        // live drain ends here through `drainFlowEndIfDone`, after `drainFinished` (the `end`
        // link's, or its own for a teardown link that failed before the `end`).
        behavior.flowReads?.credits.retire()
        // The keeper's two calls after `onLandDestroyed` (M10), in this step: the released
        // stand-in replaces the transport, so the adapter is let go (#346); a later attach is
        // refused and a later detach is a no-op (#1522), so the stand-in stays.
        store.withSide { side in
            let standIn = ReleasedLandTransport(landID: behavior.config.actualLandID ?? behavior.ops.landID, logger: behavior.logger)
            side.releasedStandIn = standIn
            store.releasedStandIn.transport = standIn
            side.attachedTransport = standIn
            side.attachedSyncsInTurn = false
        }
        transportRecordsFolds = false
        // Tests: the drain's end, in this step (the core differential's "drain finished").
        store.testHooks.drainEnded?()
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
    }

    /// The drain flow's start in `.drainStart`'s step (F5a, plan rev 0.2): the destroy timer is
    /// cancelled, then the teardown begins now, or at the tick in flight's record. The flow never
    /// waits on a key: a teardown has no caller to park.
    mutating func drainFlowStart(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let waitsForTick = stepRunningOnFailure(behavior, store, &turn) { m, side, _ in
            side.cancelDestroy()
            guard m.ticksInFlight > 0 else { return false }
            // Tests: fired in this segment, as the reevaluation drain's `drainBegin` fires it.
            side.probe?("drain-waits-for-tick")
            return true
        }
        if waitsForTick {
            teardownOwedAfterTick = true
            // The tick record's step begins the teardown (a settle doesn't count the drain as pending).
            drainPhase = .waitingForTick
        } else {
            drainFlowBeginTeardown(behavior, store, &turn)
        }
    }

    /// Begins the drain flow, with no tick in flight: the flow items are dropped first, in the
    /// engine's own drop steps (MF-4), so their callers have `landClosed` before any destroy
    /// handler; the begin link drops the other pending inputs. A host input's step that touched
    /// only the teardown commits, on a failed land too (F5-core rule a).
    mutating func drainFlowBeginTeardown(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard let index = behavior.drainFlowIndex else { preconditionFailure("F5a: a drain flow begun on a keeper that didn't declare it") }
        drainPhase = .flow
        let failure = teardownStartsOnFailure ? store.withSide { $0.failure } : nil
        // Class (b) of #1425 M1: these steps run on a failed land because they are its teardown,
        // and their prologues can't fail it: a drain's cause is set before it begins (the stop's
        // shutdown turn, the claim's step, the failure's own), and `failLand` keeps the first
        // cause, so a failure posted now only stays in the mailbox. The begin's failure is read
        // before the steps for that reason; a prologue that failed the land here would leave the
        // drain with no notice (`startFailureTeardownIfNeeded` skips a requested drain).
        let failedBefore = store.withSide { $0.failure != nil }
        store.withSide { side in side.probe?("drain-flow-begin") }
        withUnsafeMutablePointer(to: &turn) { t in
            stepTakingOnFailure(behavior, store, t) { m, _, _ in m.flowDropPendingInputTurns(&t.pointee) }
        }
        withFlowFrameOnFailure(behavior, store, &turn) { m, frame, turn in
            assert((frame.side.failure != nil) == failedBefore, "#1425: a prologue failed the land at a drain's begin; its notice would be lost")
            return m.flowBeginTeardown(index, value: KeeperDrainFlowStart(failure: failure), &frame, &turn)
        }
        drainFlowEndIfDone(behavior, store, &turn)
    }

    /// `.initialize`'s step on the flow path: the instance begins, and the host keeps its ticket
    /// (§3.2 (c)): no producer sends a second `.initialize`, which traps.
    mutating func initializationFlowStart(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ index: Int) {
        withFlowFrameOnFailure(behavior, store, &turn) { m, frame, turn in
            let result = m.flowBegin(index, caller: nil, value: KeeperInitializationStart(live: true), &frame, &turn)
            m.initializationInstance = result.begun
            return result
        }
        initializationFlowAfterEntry(behavior, store, &turn, settled: flows.stepSettled)
    }

    /// After an entry that may have stepped the initialization: OnInitialize's port calls and
    /// record, owed by the link that applied it (rule 6), in a step of the host's right after the
    /// entry, whose submission goes to the record link's worker; then the acts owed to the end,
    /// if due. The owed outputs are always taken, so the box never keeps them. A `settled`
    /// entry (its final check took a failure and refused the commit) keeps its links' writes, so
    /// OnInitialize's state stays: like a committed step on a land that failed after it (T11),
    /// it makes no port call and still stages its record (Review on #1413), as the drive, which
    /// applied OnInitialize and recorded it before the failure applied.
    mutating func initializationFlowAfterEntry(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, settled: Bool) {
        guard initializationInstance != nil else { return }
        // In this order within the entry (plan D2.3): the owed outputs and the parked record are
        // taken and the record staged, then the loop start, and only then the end's acts, whose
        // `initializationFlowEnded` clears what is still parked. Each is reset as it is taken.
        if let owed = initializationOwed {
            initializationOwed = nil
            let box = behavior.flowReads?.initialization
            let record = box?.takeOwedRecord()
            let submission = stepSubmittingOnFailure(behavior, store, &turn) { m, side, outputs in
                m.initializeOwedOutputs(behavior, &side, &outputs, owed, record: record, settled: settled)
            }.submission
            box?.fillSubmission(submission)
        }
        // The loops' start the end link decided (F6b), taken before the end's acts.
        let owedLoopStart = initializationOwesLoopStart
        initializationOwesLoopStart = false
        initializationFlowEndIfDue(behavior, store, &turn)
        // Started in this step, after the initialization is done (F6d: the loops' schedule and
        // timer are set here; their first fire steps after it). The guard reads
        // the step's final state, after the end's owed acts: none on a draining land, and none
        // once the end ended the core. Draining covers the rest (#1429): a settled step took a
        // recorded failure, a land that failed in it set the drain flag with the failure, and a
        // stop the end admitted drains from this step on (Codex S1 on #1420). The assert keeps
        // that implication checked in debug runs.
        // No step between the end's last one (`initializationFlowEndIfDue`'s first act is a step
        // whose prologue takes the mail, #1425) and this read: a failure posted after it is the
        // loops' first step's to take, which tears them down.
        guard owedLoopStart, turn.isLive(.land) else { return }
        let draining = store.withSide { side in
            assert(side.isDraining || (!settled && side.failure == nil), "a settled step or a failed land that is not draining (#1429)")
            return side.isDraining
        }
        if !draining { startLoops(behavior, &turn) }
    }

    /// The acts owed to the initialization's end (§3.2 (b)), once its instance has no request in
    /// flight left: it is gone (by its end link or an exit), or a failed land settled it at a
    /// result and it waits for the land's end. In the drive's order: the waiters, a failed
    /// initialization's teardown, the stop that waited, then the core's end a drain left for it.
    mutating func initializationFlowEndIfDue(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard let instance = initializationInstance else { return }
        if let record = flows.records[instance], !(record.awaitingEnd && record.inFlight == nil) { return }
        initializationInstance = nil
        stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.initializationFlowEnded(behavior, &side, &outputs) }
        answerInitializationWaits(behavior, store, &turn)
        if initializationPhase == .failed { tearDownAfterFailedInitialization(behavior, store, &turn) }
        beginStopAfterInitialization(behavior, store, &turn)
        endCoreAfterInitializationIfDue(behavior, store, &turn)
    }

    /// The drain flow's end on the host: once its instance is gone, the host's half of the end
    /// (`drainEnded`). A teardown that ended before its `end` link (a link that failed) still
    /// finishes the destruction here.
    mutating func drainFlowEndIfDone(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard drainPhase == .flow, !flows.records.values.contains(where: { $0.isTeardown }) else { return }
        if !destructionFinished {
            stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in m.drainFinished(behavior, &side, &outputs) }
        }
        drainEnded(behavior, store, &turn)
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
    /// request under `.land` (#1522: a keeper attaches once, so no attach leaves a writer-drain
    /// request waiting on an old port; a detach's are refused at their wake). A request the core can't make (`.land` not live) is undone: its
    /// slot or binding cleared and its work ended, as an abandonment would.
    /// Returns the test-only intake close, which `endOfStep` makes last.
    mutating func makeStagedSyncFollowUps(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) -> Bool {
        let (staged, closes): ([(UInt64, KeeperCoreSyncFollowUp)], Bool) = store.withSide { side in
            // The test-only close, read in this borrow so it costs a step's end nothing more.
            let closes = side.coreInputReplies.closesIntakeForTesting
            if closes { side.coreInputReplies.closesIntakeForTesting = false }
            let ids = side.coreInputReplies.stagedSyncFollowUps
            side.coreInputReplies.stagedSyncFollowUps.removeAll()
            return (ids.compactMap { id in side.coreInputReplies.syncFollowUps[id].map { (id, $0) } }, closes)
        }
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
            syncCounters.endJoinSyncTurn(binding: record.followUp.binding)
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
        // #999: a tick land's initialization holds back its ticks, so a pending item would wait
        // for a tick that never starts while OnInitialize's resolver hangs. It fails here, which
        // cancels that resolver run (`failLand`), and the initialization ends with the failure.
        // The core notes it here, as a taker: a failure noted earlier stays the first cause.
        // Not only while the resolvers run: a failure submitted before the start is queued at
        // `.startLand`, before `.initialize` (Codex on #1371). Applied then, `.initialize` sees
        // the drain and ends the initialization by it. Only before OnInitialize applied (the
        // links `.abandonedByDrain` ends): from the record gate on a tick comes soon, and a drain
        // begun at the loops' start would start before the owner configures the loops (Review r4).
        if !behavior.isTickless, !initializationApplied, !didInitialize {
            side.sharedNotedFailure.note(failure)
            _ = applyPendingTransportFailure(behavior, &side, &outputs)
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
            syncCounters.endJoinSyncTurn(binding: record.followUp.binding)
            endRequestedSyncWorkOnCore()
            guard !side.isDraining, let attached = side.attachedTransport else { return }
            let mark = recorderSubmissionCount
            guard let awaiting = joinsAwaitingSync(behavior, &side, &outputs, transport: attached) else {
                // A refused read ends a tickless land's turn record, as a refused join's turn does.
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return
            }
            guard awaiting, acceptsCoreFollowUp(behavior, side, record.followUp) else { return }
            syncCounters.noteJoinSyncTurnRan()
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: record.followUp.port, joinSyncOnly: false)
        }
    }

    /// The keeper's `acceptsSyncTurn(through:)` for a follow-up on a core: a live land, not failed
    /// or draining, a port attached, and the binding current (#1522 I3). The witness: the stored
    /// binding the attach step wrote.
    mutating func acceptsCoreFollowUp(_ behavior: KeeperBehavior, _ side: KeeperTurnSide, _ followUp: SyncTurnFollowUp) -> Bool {
        guard behavior.config.mode == .live, side.failure == nil, !side.isDraining else { return false }
        // #1522 I3: the binding alone. A follow-up was staged on the attached port under the
        // binding current then; a detach rebinds, so a follow-up from before it is refused here.
        guard side.attachedTransport != nil, side.storedSyncsInTurn else { return false }
        return syncBinding.isCurrent(followUp.binding)
    }

    /// The port a sync request runs on (#1522 §3.4): the attached port, when the request presents
    /// the keeper's current attachment; nil otherwise (no attachment, a retired one, or nothing
    /// attached), which the request answers as "not this keeper's port".
    func attachedPort(_ side: KeeperTurnSide, presenting attachment: KeeperAttachment?) -> (any LandKeeperTransport)? {
        // The whole token (Codex M1 on #1556): this keeper's provenance, and a current ticket.
        guard let attachment, attachment.provenance == attachmentProvenance, syncBinding.isCurrent(attachment.ticket) else { return nil }
        guard let port = side.attachedTransport, !(port is ReleasedLandTransport) else { return nil }
        return port
    }

    /// `LandKeeper.requestJoinSyncTurn` in a step frame, in the method's order: the drain guard,
    /// then whether joins wait (the binding, then the port's `hasJoinsAwaitingSync`), then, with
    /// periodic sync, `periodicJoinSyncAllowed` (which reads the joins again, for the keeper's
    /// trace) and the coincident-sync guard, then one sync-only turn. The port's reads go through
    /// `callOut`, so a re-entry from one ends the land here.
    mutating func requestJoinSyncTurnBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs) {
        guard !side.isDraining, side.failure == nil, let transport = side.attachedTransport else { return }
        // A refused read ends a tickless land's turn record, as a refused join's turn does.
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
            syncCounters.noteJoinSyncTurnRequested()
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: transport, joinSyncOnly: true)
        } else {
            syncCounters.noteJoinSyncTurnRequested()
            _ = Self.syncOnlyTurnBody(&self, behavior, &side, &outputs, transport: transport, joinSyncOnly: false)
        }
    }

    /// The `.attachTransport` step's body (#1522 §3.2): the keeper's one attach. In order, after
    /// the step's prologue: a land that ended (failed, draining or destroyed) refuses with
    /// `.landEnded`; a keeper whose attach happened (at init or later) refuses with
    /// `.alreadyAttached`; then the witness, its check (a trap on a live keeper) and the fold flag,
    /// each through `callOut`; then the commit. A refusal changes nothing and asks the port
    /// nothing. A refused `callOut` (the port re-entered the keeper) ended the land in this step:
    /// the port isn't committed, and the attach answers `.landEnded`.
    mutating func attachTransportBody(_ behavior: KeeperBehavior, _ side: inout KeeperTurnSide, _ outputs: inout TurnOutputs, _ port: any LandKeeperTransport, owner: any AnyObject & Sendable) -> TransportAttachRefusal? {
        if side.failure != nil || side.isDraining || destructionFinished {
            return refuseAttach(behavior, .landEnded)
        }
        if transportAttachConsumed {
            return refuseAttach(behavior, .alreadyAttached)
        }
        var answer = false, folds = false
        if !(port is ReleasedLandTransport) {
            // In the keeper's order: the witness, its check (a trap), then the fold flag. A
            // refused call ends a tickless land's turn record, as a refused join's turn does.
            let mark = recorderSubmissionCount
            switch callOut(behavior, &side, &outputs, { _, _ in port.runsSyncPhaseInTurn(of: owner) }) {
            case .refused:
                enqueueTicklessTurnEnd(behavior, side, since: mark)
                return refuseAttach(behavior, .landEnded)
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
                return refuseAttach(behavior, .landEnded)
            case let .answered(read):
                folds = read
            }
        }
        // The attachment (#1522 §3.4): the binding's new generation, handed to the port through
        // `callOut` before anything is committed. Refused (the port re-entered), the land ended in
        // this step: nothing is committed, and the generation issued is inert, as every request
        // on a failed land is refused before its attachment is read.
        syncBinding.rebind()
        let attachment = KeeperAttachment(ticket: syncBinding.current, provenance: attachmentProvenance)
        if let attachedPort = port as? any KeeperAttachedPort {
            let markBeforeAttachment = recorderSubmissionCount
            if case .refused = callOut(behavior, &side, &outputs, { _, _ in attachedPort.keeperAttached(attachment) }) {
                enqueueTicklessTurnEnd(behavior, side, since: markBeforeAttachment)
                return refuseAttach(behavior, .landEnded)
            }
        }
        side.attachedTransport = port
        side.sharedAttachedGate.attachment = attachment
        side.attachedSyncsInTurn = answer
        transportRecordsFolds = folds
        transportAttachConsumed = true
        // Row c (#1269): the attached adapter's entry notice sink is the keeper's from now on.
        bindEntryNoticeSink(behavior, of: port)
        return nil
    }

    /// A refused attach (#1522 §3.2): counted and logged, nothing else.
    private mutating func refuseAttach(_ behavior: KeeperBehavior, _ refusal: TransportAttachRefusal) -> TransportAttachRefusal {
        transportAttachesRefused += 1
        let landID = behavior.config.actualLandID ?? behavior.ops.landID
        behavior.logger.warning(
            "LandKeeper(\(landID)): attach refused (\(refusal)); a keeper's transport is attached once (#1522)",
            metadata: ["landID": .string(landID), "refusal": .string("\(refusal)")]
        )
        return refusal
    }

    /// The `.detachTransport` step's body (#1522 §3.3). On a land that ended (failed, draining or
    /// destroyed) it is a no-op, so the teardown finds the port the failure closed. Otherwise it
    /// clears the port and rebinds, which retires the attachment: a request presenting it after
    /// this is refused. It leaves `transportAttachConsumed` set: a later attach is refused.
    mutating func detachTransportBody(_ side: inout KeeperTurnSide) {
        guard side.failure == nil, !side.isDraining, !destructionFinished else { return }
        side.attachedTransport = nil
        side.attachedSyncsInTurn = false
        transportRecordsFolds = false
        syncBinding.rebind()
    }

    /// `acceptsSyncTurn`'s first guard, read before a sync query's frame: a live land, not
    /// failed or draining.
    func acceptsSyncTurnState(_ behavior: KeeperBehavior, _ store: KeeperSideStore) -> Bool {
        behavior.config.mode == .live && store.withSide { side in side.failure == nil && !side.isDraining }
    }

    /// A sync query's witness (`runsSyncPhaseInTurn(of: owner)`), asked through `callOut` in the
    /// query's frame (Review r1 on #997, MF1): false when the port doesn't sync in turn for the
    /// owner, or when the call was refused (a re-entry ended the land in it). A refused call ends a
    /// tickless land's turn record, as `attachTransportBody`'s does.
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

/// How a `.tickDue` step ended (plan 2026-12-13 §6.1): in the step, or with its record
/// submitted, ending once `.tickRecordTaken` steps. Every exit of `tickDueStep` names one, so
/// a loop tick re-arms its schedule on every path (`finishLoopTick`).
enum TickDueEnd: Equatable {
    case ended
    case awaitingRecord(Int64)
}

extension KeeperBehavior {
    /// A loop's phase offset: the land ID's slot within `interval` when the offset is enabled,
    /// else none (the keeper's `loopPhaseOffset(interval:)`).
    func loopPhaseOffset(interval: Duration) -> Duration {
        guard config.enableLoopPhaseOffset else { return .zero }
        return LandLoopPhase.offset(landID: config.actualLandID ?? ops.landID, interval: interval)
    }
}

// MARK: - The steps

extension KeeperModel {
    // The step helpers come in pairs (#1425 M1, Review's ruling on #1430): every site names its
    // choice. A step whose prologue fails the land runs no body (`…UnlessFailed`, nil when
    // skipped), so nothing decided before the step acts on a land that failed at its start. A
    // site whose body must run on a failed land (it reads the failure and acts on it: the
    // teardown, a record of what already applied, the doomed init and leave drives, the attach)
    // names `…OnFailure`. There is no third, plain helper: a new site has to choose.

    /// The step's body after its prologue, with the turn's failure take lent to it (#1335 F5-0,
    /// plan §3.1; #1425 MF3: a failure posted while the body runs is taken by the body's own
    /// reader before anything of the step goes out). Nil when `skips` and the prologue failed
    /// the land. `turn` points at the step's turn; the body reaches the turn only through it,
    /// and never while it may take, except through a flow engine entry, which withdraws the take
    /// (`applyInputs`).
    private mutating func stepAfterPrologue<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: UnsafeMutablePointer<Turn<KeeperModel>>,
        skips: Bool,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> (result: R, submission: RecorderSubmission?)? {
        if stepPrologue(behavior, store, &turn.pointee), skips { return nil }
        return stepCore(behavior, store) { m, side, outputs in
            side.withFailureTake(KeeperFailureTake(turn: turn)) { side in body(&m, &side, &outputs) }
        }
    }

    /// One turn body in a core step, in the frame the keeper's `withTurn` runs (`KeeperTurnFrame`):
    /// the body borrows the model and the store's side; the flush and the late re-entry run
    /// after that borrow ends. Nil when the step's prologue failed the land: the body didn't run.
    mutating func stepUnlessFailed<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> R? {
        stepSubmittingUnlessFailed(behavior, store, &turn, body)?.result
    }

    /// `stepUnlessFailed`'s pair: the body runs whether or not the prologue failed the land, and
    /// reads the failure itself.
    mutating func stepRunningOnFailure<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> R {
        stepSubmittingOnFailure(behavior, store, &turn, body).result
    }

    /// `stepUnlessFailed` for a caller that holds the turn's pointer already (its body's
    /// closures reach the turn through it).
    mutating func stepTakingUnlessFailed<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: UnsafeMutablePointer<Turn<KeeperModel>>,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> R? {
        stepAfterPrologue(behavior, store, turn, skips: true, body)?.result
    }

    /// `stepTakingUnlessFailed`'s pair: the body runs on a land its prologue failed.
    mutating func stepTakingOnFailure<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: UnsafeMutablePointer<Turn<KeeperModel>>,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> R {
        stepAfterPrologue(behavior, store, turn, skips: false, body)!.result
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

    /// With `handsOff`, returns the entry's handoffs: only a `leave` flow's append answer (F4a),
    /// which the caller parks or answers after this step returns. Only the `.flowStep` route
    /// takes them; every other entry hands none off, and a handoff there traps, so no caller can
    /// drop a leave's answer by ignoring the result (Review on #1422).
    /// Nil when the prologue failed the land: the engine isn't entered (#1425 M1).
    @discardableResult
    mutating func withFlowFrameUnlessFailed(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        handsOff: Bool = false,
        _ entry: (inout KeeperModel, inout KeeperFlowFrame, inout Turn<KeeperModel>) -> FlowEntryResult
    ) -> [FlowHandoff]? {
        if stepPrologue(behavior, store, &turn) { return nil }
        return withFlowFrameAfterPrologue(behavior, store, &turn, handsOff: handsOff, entry)
    }

    /// `withFlowFrameUnlessFailed`'s pair: the engine is entered on a land its prologue failed,
    /// and its seams read the failure.
    @discardableResult
    mutating func withFlowFrameOnFailure(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        handsOff: Bool = false,
        _ entry: (inout KeeperModel, inout KeeperFlowFrame, inout Turn<KeeperModel>) -> FlowEntryResult
    ) -> [FlowHandoff] {
        _ = stepPrologue(behavior, store, &turn)
        return withFlowFrameAfterPrologue(behavior, store, &turn, handsOff: handsOff, entry)
    }

    private mutating func withFlowFrameAfterPrologue(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        handsOff: Bool,
        _ entry: (inout KeeperModel, inout KeeperFlowFrame, inout Turn<KeeperModel>) -> FlowEntryResult
    ) -> [FlowHandoff] {
        // The entry reaches the turn through this pointer only: the step's own access is the
        // pointer's, so the entry's `&turn` doesn't overlap it.
        withUnsafeMutablePointer(to: &turn) { t in
            stepCore(behavior, store) { m, side, outputs in
                var frame = KeeperFlowFrame(held: consume side)
                m.flowFrameLent = true
                let result = entry(&m, &frame, &t.pointee)
                m.flowFrameLent = false
                side = frame.returnSide()
                if !m.flows.stepSettled { outputs.append(frame.outputs) }
                // The step whose final check settles applies the failure, as `applyInputs` does
                // (Review's ruling on #1278 case 4, fail-stop): the land fails where the failure is
                // detected, not at the step a later submit wakes, which may never come. After the
                // staging is dropped, so failLand's resumes go into this step's outputs.
                if m.flows.stepSettled, side.failure == nil {
                    guard let cause = side.sharedNotedFailure.failure else {
                        preconditionFailure("#954: a flow step settled with no failure in the mailbox or the drain flag")
                    }
                    // Outside a batch no input of this frame is the failure's (#1425 S3): its
                    // position doesn't end the inputs, so a tick committed before this step
                    // stays applied in the record. In a batch, `applyInputs` applies it instead.
                    m.failLand(behavior, &side, &outputs, cause, endsInputs: false, appliedInputs: false)
                }
                // A handoff comes only from a commit, and the join's commit runs in its input turn
                // (`applyInputs`, whose drain answers it): no join hands one off outside a batch. A
                // `leave` flow's append does (F4a): its caller is parked or answered by the host.
                precondition(handsOff || result.handoffs.isEmpty, "#954: a keeper flow handed off a reply outside applyInputs' flow item and the .flowStep route")
                for handoff in result.handoffs {
                    guard case let .done(value) = handoff.reply, value is KeeperLeaveFlowAnswer else {
                        preconditionFailure("#954: a keeper flow handed off a reply outside applyInputs' flow item")
                    }
                }
                return result.handoffs
            }.result
        }
    }

    /// `stepUnlessFailed`, also returning the frame's last recorder submission (from any of its
    /// flushes), as the keeper's `withTurnSubmitting` does for the submission its caller awaits.
    mutating func stepSubmittingUnlessFailed<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> (result: R, submission: RecorderSubmission?)? {
        withUnsafeMutablePointer(to: &turn) { t in stepAfterPrologue(behavior, store, t, skips: true, body) }
    }

    /// `stepSubmittingUnlessFailed`'s pair: the body runs on a land its prologue failed. A
    /// record's staging is one: it records what already applied.
    mutating func stepSubmittingOnFailure<R>(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ body: (inout KeeperModel, inout KeeperTurnSide, inout TurnOutputs) -> R
    ) -> (result: R, submission: RecorderSubmission?) {
        withUnsafeMutablePointer(to: &turn) { t in stepAfterPrologue(behavior, store, t, skips: false, body)! }
    }

    /// Every keeper step's prologue (#1425): the system message first, as Erlang's `sys`
    /// messages and Akka's `systemQueue` are handled before the next user message. A failure
    /// already posted is taken, and a noted failure the land hasn't failed on yet fails it in
    /// its own step, before this step's body acts on the land. It runs here, not in the core's
    /// mail step: a mail step (`handleMail`'s `MailTurn`) has no step of the land to fail it in.
    /// Not before `.startLand` (#999): the side store may be unbound, and the failure waits for
    /// the start (`failureSubmittedBeforeStart`).
    /// The prologue at a machine entry that reaches its side store only on some routes
    /// (`handleAbandoned`, `handleWaitEnded`): skipped while the store is unbound.
    /// Returns whether it failed the land: the entry then ends its step (`endOfStep`) on every
    /// exit (#1425 M2).
    mutating func entryPrologue(_ turn: inout Turn<KeeperModel>) -> Bool {
        guard let store = turn.behavior.sideStore else { return false }
        return stepPrologue(turn.behavior, store, &turn)
    }

    /// Returns whether this prologue failed the land (#1425 M1): a step whose prologue did runs
    /// no body, so nothing decided before the step acts on the failed land. On a land that
    /// failed earlier the prologue only takes the mail and returns false (the backstop's drain-
    /// flag guard), so the bodies that run on a failed land (its teardown) still run.
    mutating func stepPrologue(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) -> Bool {
        guard behavior.config.mode == .live, turn.isLive(.land) else { return false }
        KeeperModel.takeFailureMail(behavior, &turn)
        guard failureMailBackstop(behavior, store) else { return false }
        prologueFailedLand = true
        return true
    }

    /// Whether the land is failed (applied, noted from the mail, or latched by the flow engine)
    /// with no teardown on its way: none requested, and no cause but the failure's own. A cause
    /// that isn't a failure (a stop's shutdown turn) is the land's end, which its own path
    /// requests; an applied failure sets the drain flag too (`setFailed`), so `draining` with a
    /// failure is no teardown on its way (Review on #1430). The step's end asserts it false; an
    /// entry that ends its route with it true ends its step (Codex r4 on #1430).
    static func failedWithoutTeardown(drainRequested: Bool, draining: Bool, failure: LandFailure?, noted: LandFailure?, latched: String?) -> Bool {
        guard !drainRequested else { return false }
        if draining, failure == nil { return false }
        return failure != nil || noted != nil || latched != nil
    }

    /// The machine entries that don't end through `handle`'s epilogue (`handleAbandoned`,
    /// `handleWaitEnded`) run their route in this (#1425 M2): a prologue that failed the land on
    /// the way, the entry's own or a step's inside the route (`withFlowFrameUnlessFailed`), gets
    /// its step's end (`endOfStep`: the failure's teardown starts) on every exit, exactly once.
    /// A route that ended its step itself (a freeze timeout's epilogue) isn't ended again.
    mutating func runEntryEndingFailedStep(_ turn: inout Turn<KeeperModel>, _ route: (inout KeeperModel, inout Turn<KeeperModel>) -> Void) {
        let behavior = turn.behavior
        let stepBaseline = behavior.reentrySentinel.reentryViolations
        let endsBefore = endOfStepRuns
        prologueFailedLand = false
        _ = entryPrologue(&turn)
        route(&self, &turn)
        // A route that takes the mail outside a step's prologue (a flow's deadline, whose engine
        // latches the failure) leaves it pending too: the step's end applies it and requests the
        // teardown in this entry (Codex r4 on #1430).
        let pendingFailure = behavior.sideStore.map { store in
            store.withSide { side in
                KeeperModel.failedWithoutTeardown(drainRequested: drainRequested, draining: side.isDraining, failure: side.failure,
                                                  noted: behavior.flowReads?.notedFailure.failure, latched: flows.landFailure)
            }
        } ?? false
        guard prologueFailedLand || (pendingFailure && turn.isLive(.land)) else { return }
        prologueFailedLand = false
        if endOfStepRuns == endsBefore, let store = behavior.sideStore {
            endOfStep(behavior, store, &turn, since: stepBaseline)
        }
        assert(endOfStepRuns == endsBefore + 1, "#1425 M2: an entry whose prologue failed the land ended its step \(endOfStepRuns - endsBefore) times")
    }

    /// A step's frame with no failure take (#1425): only the step helpers in this file call it
    /// (`stepSubmitting`, `stepTaking`, `withFlowFrame`), and the backstop's own failing step
    /// (`failureMailBackstop`), so no keeper entry runs a body the mailbox's failure can't reach.
    fileprivate mutating func stepCore<R>(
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
    /// Returns how the tick ended (plan §6.1): in this step, or once its record is taken.
    mutating func tickDueStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) -> TickDueEnd {
        guard let handler = behavior.ops.tick else {
            preconditionFailure("K2-1: a tickless land's tick is routed with the input drain")
        }
        // The fold goes with the tick, taken at its start whatever the tick does next, as the
        // loop took it before its send (4e). Its diagnostics read the core's clock.
        let fold = loopFold.map { PendingFold(deadline: $0.deadline.continuous, overdueAtFold: $0.overdueAtFold) }
        let foldStart = fold.map { _ in turn.now.continuous }
        loopFold = nil
        // `stepTickOnce`'s call (a loop tick is queued without one): answered when the tick ended.
        let caller = turn.input
        guard tickAdmit() == .admitted else {
            if let caller { turn.reply(to: caller, .success(.done)) }
            return .ended
        }
        guard let tickId = store.withSide({ side in tickStart(side) }) else {
            store.withSide { side in debugEndWork(&side) }
            if let caller { turn.reply(to: caller, .success(.done)) }
            return .ended
        }
        // `runTick` fires it right before the turn; `tickTurnBody` fires only "turn-end".
        store.withSide { side in side.probe?("turn-begin") }
        let output = withUnsafeMutablePointer(to: &turn) { t in
            stepTakingUnlessFailed(behavior, store, t) { m, side, outputs in
                m.tickTurnBody(behavior, &side, &outputs, handler: handler, tickId: tickId,
                               transport: side.storedSyncsInTurn ? side.attachedTransport : nil, fold: fold, foldStart: foldStart,
                               flowInputTurn: { m, frame, item in m.flowInputTurnInBatch(item, &frame, &t.pointee) },
                               sendFlowReply: { reply in t.pointee.send(reply) })
            }
        }
        // Nil: a failure posted since the route began failed the land in the turn's prologue
        // (#1425 M1), and the tick's inputs and handler never ran: the tick ends here, unrecorded
        // (the failure's position ends its uncommitted frame's inputs).
        guard let output else {
            endTick(behavior, store, &turn)
            if let caller { turn.reply(to: caller, .success(.done)) }
            return .ended
        }
        let submission = stepSubmittingOnFailure(behavior, store, &turn) { m, _, outputs in
            m.stageRecorderSubmission(behavior, output.record, endsTurn: behavior.isTickless, outputs: &outputs)
        }.submission
        // The tick-record hold (K2-2 commit 1b, plan §13.1): as `runTick` holds `ticksInFlight`
        // and the work count across `submitTurnRecord`'s await, a tick with a submission ends in
        // `.tickRecordTaken`'s step. Without one it ends here, in this step, as before.
        if let submission {
            if let caller, parkPlainWait(caller, on: .tick(tickId), behavior, store, &turn) { store.testHooks.tickWaitParked?() }
            turn.run(.awaitTickRecord(submission: submission, tickId: tickId))
            return .awaitingRecord(tickId)
        } else {
            endTick(behavior, store, &turn)
            if let caller { turn.reply(to: caller, .success(.done)) }
            return .ended
        }
    }

    // MARK: The loops on the core's timer (#762, F6d)

    /// Starts the tick and sync loops (plan §D5): `.loops` (a restart supersedes it), each loop's
    /// first instant one phase offset and one interval from now, and the timer. A land with
    /// neither loop starts nothing.
    mutating func startLoops(_ behavior: KeeperBehavior, _ turn: inout Turn<KeeperModel>) {
        let ops = behavior.ops
        // One source for which loops run: `LandOps.tickLoopInterval` and `syncLoopInterval`,
        // which the flow's end link also reads for `initializeDone`'s flags (F6b).
        let tickInterval = ops.tickLoopInterval
        let syncInterval = ops.syncLoopInterval
        guard tickInterval != nil || syncInterval != nil else { return }
        if let syncInterval, ops.syncInterval == nil {
            behavior.logger.warning(
                "⚠️ Sync interval not configured for land '\(ops.landID)'. Auto-configuring sync to match tick interval (\(syncInterval)). Consider explicitly setting StateSync(every:) in Lifetime block for better control.",
                metadata: ["landID": .string(ops.landID), "tickInterval": .string("\(syncInterval)"), "autoSyncInterval": .string("\(syncInterval)")]
            )
        }
        _ = turn.start(.loops)
        let now = turn.now
        loops = LoopSchedule(
            tickInterval: tickInterval,
            syncInterval: syncInterval,
            nextTick: tickInterval.map { now + behavior.loopPhaseOffset(interval: $0) + $0 },
            nextSync: syncInterval.map { now + behavior.loopPhaseOffset(interval: $0) + $0 },
            tickInFlight: nil
        )
        // A restart's new schedule starts without the old one's fold, as `endLoops` leaves it.
        loopFold = nil
        loopsStartedAt = now
        armLoops(&turn)
    }

    /// Ends the empty-room timer's key (#1446), with a fire already on its way; clears its
    /// deadline and the side's mirror. A key that isn't live is left as it is.
    mutating func endDestroyTimer(_ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        if turn.isLive(.destroyTimer) { turn.end(.destroyTimer) }
        destroyTimerDeadline = nil
        store.withSide { $0.destroyTimerArmedOnCore = false }
    }

    /// The one consumer of a body's destroy-timer intent (#1446 D2), at its entry's end: a
    /// cancel ends the key; an arm starts it with a timer at the batch's `now + delay`, unless
    /// the land failed, a drain was requested, or `.land` isn't live, where the arm is dropped
    /// (the teardown ended the key in this step and nothing would end it again).
    mutating func applyDestroyTimerIntent(_ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        guard let intent = store.withSide({ side -> DestroyTimerIntent? in
            defer { side.destroyTimerIntent = nil }
            return side.destroyTimerIntent
        }) else { return }
        switch intent {
        case .cancel:
            endDestroyTimer(store, &turn)
        case let .arm(delay):
            let failedOrDraining = store.withSide { $0.failure != nil || $0.isDraining }
            guard turn.isLive(.land), !failedOrDraining, !drainRequested else { return }
            _ = turn.start(.destroyTimer)
            let deadline = turn.now + delay
            turn.timer(at: deadline, for: .destroyTimer, .destroyTimerFired)
            destroyTimerDeadline = deadline
            store.withSide { side in
                side.destroyTimerArmedOnCore = true
                side.probe?("destroy-timer-installed")
            }
        }
    }

    /// Ends the loops (plan §D5): the key, with a fire already on its way; the schedule; the fold.
    mutating func endLoops(_ turn: inout Turn<KeeperModel>) {
        turn.end(.loops)
        loops = nil
        loopFold = nil
    }

    /// Arms `.loops`' timer at the earlier of the next sync and the next tick; none while a tick
    /// is in flight and no sync loop runs. Nothing on a key that isn't live (`Turn.timer`).
    mutating func armLoops(_ turn: inout Turn<KeeperModel>) {
        guard let loops, let next = [loops.nextTick, loops.nextSync].compactMap({ $0 }).min() else { return }
        turn.timer(at: next, for: .loops, .loopsDue(at: next))
    }

    /// `x + interval`, then on by whole intervals past `now`: fixed rate with skip, a missed
    /// tick or sync dropped, never run late (`LiveLandTurns`' loops before F6d). In one step,
    /// whatever the gap (Review on #1445, MF2): the interval is taken in whole nanoseconds, at
    /// least one, so a sub-nanosecond or non-positive interval (refused at registration,
    /// `LandRegistrationError.loopIntervals`; a keeper built without that check still gets
    /// here) can't stall the step.
    static func nextLoopInstant(after x: TurnInstant, interval: Duration, now: TurnInstant) -> TurnInstant {
        // Whole nanoseconds as `TurnInstant.+` takes them: `Duration.components` traps on a
        // duration past `Int64.max` seconds.
        let step = max(interval.attoseconds / 1_000_000_000, 1)
        let first = Int128(x.nanoseconds) + step
        let current = Int128(now.nanoseconds)
        let next = first > current ? first : first + ((current - first) / step + 1) * step
        return TurnInstant(nanoseconds: Int64(clamping: next))
    }

    /// The loops' fire (plan §D4): the owner check, the sync due by `at`, then the tick due by
    /// `at`, queued as its own `.tickDue`, then the re-arm.
    mutating func loopsDueStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, at: TurnInstant) {
        guard turn.isLive(.loops), loops != nil else { return }
        // A released keeper's loops stop at their wake, so no handler runs on a land nobody
        // owns (Review r1 on #1074). A core with no owner (the differential's twin) is never
        // released.
        if store.ownerReleased?() == true {
            endLoops(&turn)
            return
        }
        if let schedule = loops, let nextSync = schedule.nextSync, nextSync <= at, let interval = schedule.syncInterval {
            // The tick's next instant: nil while a tick is in flight, as the loop's deadline was.
            syncDueStep(behavior, store, now: nil, tickDeadline: schedule.nextTick, &turn)
            // The sync's step may have ended the loops (a land it failed).
            loops?.nextSync = Self.nextLoopInstant(after: nextSync, interval: interval, now: turn.now)
        }
        if var schedule = loops, let nextTick = schedule.nextTick, nextTick <= at, schedule.tickInFlight == nil {
            schedule.tickInFlight = LoopTickInFlight(tickId: nil, scheduled: nextTick)
            schedule.nextTick = nil
            loops = schedule
            _ = turn.queue(.tickDue(loop: nextTick), behind: .loops)
        }
        armLoops(&turn)
    }

    /// A loop tick's end (plan §D4, §6.1): the next tick one interval after the one it was
    /// scheduled for, skipping instants past, then the re-arm. Only the end of the schedule's
    /// in-flight tick acts (`tickId` nil: a tick that ended in its own step), so a tick from
    /// before a restart, or a manual one, changes nothing (§D5).
    mutating func finishLoopTick(_ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, tickId: Int64?) {
        guard var schedule = loops, let inFlight = schedule.tickInFlight, inFlight.tickId == tickId,
              let interval = schedule.tickInterval else { return }
        schedule.nextTick = Self.nextLoopInstant(after: inFlight.scheduled, interval: interval, now: turn.now)
        schedule.tickInFlight = nil
        loops = schedule
        armLoops(&turn)
        store.testHooks.loopTickEnded?()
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
        if idle, drainPhase == .waitingForTick, teardownOwedAfterTick {
            // The drain flow's begin, owed to the tick (F5a).
            teardownOwedAfterTick = false
            drainFlowBeginTeardown(behavior, store, &turn)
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
            stepRunningOnFailure(behavior, store, &turn) { m, side, _ in
                m.players.removeAll()
                side.playerServices.removeAll()
                m.membership.clearForTeardown()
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
            // Nil: the step's prologue failed the land (#1425 M1): no shutdown item, and the stop
            // joins the failure's teardown.
            guard stepUnlessFailed(behavior, store, &turn, { m, side, _ -> Void in
                let sequence = m.sequence.take()
                m.pendingItems.append(.shutdown(KeeperPendingShutdownItem(sequence: sequence, resolvedAtTick: m.lastCommittedTickId)))
                side.probe?("shutdown-queued")
            }) != nil else {
                stopStartsDrain(behavior, store, &turn)
                return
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
        // Nil from the step (its prologue failed the land, #1425 M1) as a nil record: no shutdown
        // tick, and the stop joins the failure's teardown.
        let record = withUnsafeMutablePointer(to: &turn) { t in
            stepTakingUnlessFailed(behavior, store, t) { m, side, outputs in m.shutdownTurnBetweenTicksBody(behavior, &side, &outputs) }
        } ?? nil
        guard let record else {
            stopStartsDrain(behavior, store, &turn)
            return
        }
        let submission = stepSubmittingOnFailure(behavior, store, &turn) { m, _, outputs in
            m.stageRecorderSubmission(behavior, record, endsTurn: false, outputs: &outputs)
        }.submission
        if let submission {
            stopPhase = .recording
            turn.run(.shutdownRecord(submission: submission))
        } else {
            stopStartsDrain(behavior, store, &turn)
        }
    }

    /// `shutdownIfIdle(cause: .forceShutdown)` on the core: joins a started drain, or, on an
    /// empty land, sets the drain flag in this step, releases the held inputs, ends the action
    /// jobs (no leave is in flight by then, #1429), and asks the owner to start the drain (M7).
    /// Callers wait in the barrier's `.drained`.
    mutating func stopStartsDrain(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        stopPhase = .draining
        startDrainIfIdle(behavior, store, &turn, cause: .forceShutdown)
    }

    /// The failed initialization's teardown (`tearDownAfterFailedInitialization`), in the step
    /// that failed it, on the core (plan §13.2): the players are cleared, the pending inputs
    /// dropped, and the drain starts.
    mutating func tearDownAfterFailedInitialization(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        stepRunningOnFailure(behavior, store, &turn) { m, side, _ in
            m.players.removeAll()
            side.playerServices.removeAll()
            m.membership.clearForTeardown()
            m.dropPendingInputs(behavior, &side, reason: "initialization failed")
        }
        startDrainIfIdle(behavior, store, &turn, cause: .initializationFailed)
    }

    /// `shutdownIfIdle(cause:)` on the core.
    mutating func startDrainIfIdle(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, cause: LandDestructionCause) {
        // A drain in progress is joined: its end (`drainEnded`) answers the callers. Keyed on the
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
        // Tests: a failure posted here is the claim step's prologue's to take.
        store.withSide { side in side.probe?("drain-claim") }
        // Nil: the claim's prologue failed the land (#1425 M1, finding 9): the failure's
        // teardown is the drain, and this caller joins it, as above.
        guard stepUnlessFailed(behavior, store, &turn, { m, side, _ -> Void in
            side.sharedDrainFlag.set(cause: cause)
            m.releaseHeldInputsForDrain(behavior, &side)
            // Every path here comes with no leave in flight (#1429): the empty-room timer waits
            // for none, a stop's shutdown turn ends them in its own segment
            // (`completeShutdownTurn`), and a failed initialization never completed a join. A
            // path that reaches the drain's start with one is new, and fails a debug run here
            // instead of being swept a second time.
            assert(m.membership.leavesInFlight.isEmpty, "the drain started with a leave in flight: every path ends them before (#1429)")
            m.cancelAllActionJobs(behavior, &side)
        }) != nil else {
            startFailureTeardownIfNeeded(behavior, store, &turn)
            return
        }
        // The loops end in the step that claims the drain, as the owner's flush cancelled them
        // before F6d (M7): a hold on `.drainStart` sees no fire. The owner then holds
        // `.drainStart` and sends it.
        endLoops(&turn)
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
        guard let (failure, port) = store.withSide({ side in side.failure.map { ($0, side.attachedTransport) } }) else { return }
        // The failed land's loops end in the step that requests its teardown (plan §D5, S2), and
        // so does the empty-room timer (#1446 D3): a pending arm is dropped at the entry's end.
        endLoops(&turn)
        endDestroyTimer(store, &turn)
        drainRequested = true
        store.withSide { $0.sharedDrainFlag.noteDrainRequested() }
        // The drain flow tells the port itself, in its notice link (F5a).
        teardownStartsOnFailure = true
        // #698 on a failure start (Codex on #1362): the port `failLand` closed is the teardown's.
        // It is the attached port now (#1522 D3): no attach is accepted after a failure, and a
        // detach on a failed land is a no-op. The teardown drops it at the drain's end: the side
        // keeps no port past the land's end.
        store.withSide { side in side.teardownPort = port }
        turn.emit(.failureTeardown, for: .land)
    }

    /// `.syncDue`: the driver's `runSync` with the same segments. Returns the fold the driver keeps
    /// when the sync folds into the tick due next; nil otherwise.
    mutating func syncDueStep(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        now fixedNow: TurnInstant?,
        tickDeadline: TurnInstant?,
        _ turn: inout Turn<KeeperModel>
    ) {
        // The only sync while frozen is the settle cycle run by the transport.
        guard !debugFrozen else { return }
        // A failed land (the entry's prologue, or earlier) runs no StateSync and folds nothing
        // (Codex r2 F4 on #1430): the prologue after the handler only sees a failure it applies.
        guard store.withSide({ side in side.failure }) == nil else { return }
        if let handler = behavior.ops.sync {
            // The handler runs outside any frame: a refusal from a callback in it ends the land
            // here, before the sync-only turn below reads the failure (Review r1 on #997, MF1).
            // A failed land then ends its tickless turn record and neither folds nor syncs (Review
            // r2 on #997, S2).
            let violationsBefore = behavior.reentrySentinel.reentryViolations
            store.withSide { side in runSyncHandler(behavior, side, handler) }
            if applyLateReentryOutsideFrame(behavior, store, since: violationsBefore, endsTicklessTurn: true) { return }
            // The handler is user code outside any frame: a failure it posted fails the land
            // here, before the fold or the sync-only turn is decided (#1425 M1, finding 5).
            if stepPrologue(behavior, store, &turn) { return }
        }
        guard let transport = store.withSide({ side in side.storedSyncsInTurn ? side.attachedTransport : nil }) else { return }
        // Read after the sync handler, as `runSync` read it (Review r1 on #1074, L4). The core's
        // clock is read once per batch (`Turn.now`), so this is the batch's first read only when
        // no step before it read the clock. A fire's step (`.loopsDue`) reads none before the
        // sync: nothing in the prologue or the schedule's check reads it, and `at` is the timer's
        // instant, not a reading. So a slow handler still moves this reading toward the tick.
        // A batch that read the clock earlier (a manual `.syncDue` behind another step) serves
        // that earlier instant.
        let now = fixedNow ?? (store.testHooks.syncNowForTesting.map { TurnInstant($0()) }) ?? turn.now
        // The coincident-sync rule, as in `runSync`: a tick due within the window takes the sync.
        // A fold already pending keeps its deadline (`foldSyncIntoTick`).
        if let deadline = tickDeadline, deadline - now <= behavior.coincidentSyncWindow {
            if let fold = foldSyncIntoTick(now: now, deadline: deadline, foldPending: loopFold != nil) { loopFold = fold }
            return
        }
        // The sync-only turn's guard: a failed land sends nothing more.
        guard store.withSide({ side in side.failure }) == nil else { return }
        stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
            _ = KeeperModel.syncOnlyTurnBody(&m, behavior, &side, &outputs, transport: transport, joinSyncOnly: false)
        }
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
            let outcome = withUnsafeMutablePointer(to: &turn) { t in
                stepTakingUnlessFailed(behavior, store, t) { m, side, outputs in
                    m.inputTurnBody(behavior, &side, &outputs, batch, removingFromQueue: true, preparedRecordBytes: preparedRecordBytes,
                                    flowInputTurn: { m, frame, item in m.flowInputTurnInBatch(item, &frame, &t.pointee) },
                                    sendFlowReply: { reply in t.pointee.send(reply) })
                }
            }
            // Nil: a failure posted after the pick (the fallback encode above is user code) failed
            // the land in the step's prologue (#1425 M1). The batch never applied: its items stayed
            // queued through the pick (the body removes them), so the failure's
            // `dropPendingInputs` answered their callers. The drain then finds no batch and ends,
            // as after the late re-entry above.
            guard let outcome else { continue }
            if !outcome.record.isEmpty {
                let submission = stepSubmittingOnFailure(behavior, store, &turn) { m, _, outputs in
                    m.stageRecorderSubmission(behavior, outcome.record, endsTurn: behavior.isTickless, outputs: &outputs)
                }.submission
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
        let intake = stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
            Result {
                try m.actionIntakeBody(behavior, &side, &outputs, envelope, playerID: who.playerID, clientID: who.clientID,
                                       sessionID: who.sessionID ?? behavior.config.systemSessionID, ticket: who.ticket, enforcingLimits: enforcingLimits, isTickless: true,
                                       callerCancelled: callerCancelled)
            }
        }
        // Nil: a failure posted since the route's entry failed the land in the intake's prologue
        // (#1425 M1); nothing was appended, so the caller gets the closed land's answer.
        guard let intake else {
            reply(.failure(LandInputRejection.landClosed), &turn)
            return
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
        let intake = stepUnlessFailed(behavior, store, &turn) { m, side, _ in
            Result {
                try m.clientEventIntake(behavior, &side, event, playerID: who.playerID, clientID: who.clientID,
                                        sessionID: who.sessionID ?? behavior.config.systemSessionID, ticket: who.ticket)
            }
        }
        // Nil: as the action's intake above (#1425 M1).
        guard let intake else {
            reply(.failure(LandInputRejection.landClosed), &turn)
            return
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

    /// A barrier wait that ended without a release (#953): the join's reservation and arrival
    /// token end, as the keeper's `defer` ends them on every exit. A withdrawn caller has the
    /// core's `CancellationError` already; an ended core answers `landShuttingDown`.
    mutating func handleWaitEnded(_ ended: ReleasedWait<KeeperModel>, _ why: WaitEnd, _ turn: inout Turn<KeeperModel>) {
        defer { reportSubModels(turn.behavior, route: "waitEnded") }
        runEntryEndingFailedStep(&turn) { m, turn in m.handleWaitEndedRoute(ended, why, &turn) }
        // Defensive (#1446 D2): this entry runs no `endOfStep`, so an intent a body staged here
        // is applied here. None is known to: a gate `Turn.release` frees continues in the step
        // that released it, whose `endOfStep` applies the intent, and this entry runs only for a
        // wait that ended without a release. A probe over the SST, Testing, Transport and NIO
        // suites found no intent at this point (#1578).
        if let store = turn.behavior.sideStore { applyDestroyTimerIntent(store, &turn) }
    }

    private mutating func handleWaitEndedRoute(_ ended: ReleasedWait<KeeperModel>, _ why: WaitEnd, _ turn: inout Turn<KeeperModel>) {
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
                turn.reply(to: ended.caller, .success(.done))
            case .withdrawn, .answered: break
            case .timedOut: preconditionFailure("#953: a test wait has no timeout")
            }
            return
        }
        switch ended.payload.host {
        case .plain?, .freeze?, nil:
            preconditionFailure("#953: a plain or freeze wait is dispatched by its key above")
        }
    }

    /// A begun leave (`leaveBegin`'s request): only a leave whose OnLeave resolvers run begins a
    /// leave flow (F4a; the only leave path since F4c): `leave` when somebody gets its answer,
    /// `takeoverLeave` when nobody does. Every other request is answered here, in this step, by
    /// the leave's driver.
    mutating func leaveDriveOrFlow(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ request: KeeperLeaveRequest,
        answers: ReplyTarget,
        left: Epoch? = nil
    ) {
        guard case let .runOnLeaveResolvers(capture, resolverContext, landContext) = request else {
            leaveDrive(behavior, store, &turn, request, .reply(answers, left: left))
            return
        }
        // A core is a live keeper's, and a live keeper declares the leave flows (F4c).
        guard let index = answers == .nobody ? behavior.takeoverLeaveFlowIndex : behavior.leaveFlowIndex else {
            preconditionFailure("F4c: a live keeper's core declares the leave flows")
        }
        withFlowFrameOnFailure(behavior, store, &turn) { m, frame, turn in
            let attempt = m.membership.takeLeaveFlowNumber()
            frame.side.leaveFlowResolverInputs[attempt] = KeeperLeaveResolverInputs(
                resolverContext: resolverContext, landContext: landContext, counter: frame.side.sharedAbandonmentCounter)
            let start = KeeperLeaveFlowStart(attempt: attempt, capture: capture, callerless: answers == .nobody)
            let result = switch answers {
            case let .caller(caller): m.flowBegin(index, caller: caller, value: start, &frame, &turn)
            case let .conversation(token): m.flowBegin(index, replyToken: token, value: start, &frame, &turn)
            case .nobody: m.flowBegin(index, caller: nil, value: start, &frame, &turn)
            }
            // The resolve link's prepare took its inputs in this entry, or the begin ended
            // before it: either way the slot is empty at the step's end.
            frame.side.leaveFlowResolverInputs[attempt] = nil
            return result
        }
        flowKickInputTurns(behavior, &turn)
    }

    /// The leave flows' append answers (F4a): `leave`'s, handed to the host with its caller,
    /// and `takeoverLeave`'s, left on the step's side. Each continues as the drive continues the
    /// same request: a tick land's applied leave ends now, a tickless one waits on the item's
    /// input turn (the shared input turn reply, which also arms the empty-room timer), and a
    /// dropped one ends `landClosed`.
    mutating func leaveFlowAnswers(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ handoffs: [FlowHandoff]) {
        for handoff in handoffs {
            guard case let .done(value) = handoff.reply, let answer = value as? KeeperLeaveFlowAnswer else {
                preconditionFailure("F4a: a keeper handoff outside a batch is a leave flow's answer")
            }
            leaveDrive(behavior, store, &turn, answer.request, .reply(handoff.target, left: answer.entry))
        }
        let callerless = store.withSide { side in
            defer { side.leaveFlowCallerlessAnswers.removeAll() }
            return side.leaveFlowCallerlessAnswers
        }
        for answer in callerless { leaveDrive(behavior, store, &turn, answer.request, .reply(.nobody, left: answer.entry)) }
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
            // The caller of `leave` gets `landClosed` (#1167).
            continueAfterLeave(behavior, store, &turn, .failure(LandInputRejection.landClosed), continuation)
        case .runOnLeaveResolvers:
            preconditionFailure("F4c: a leave whose OnLeave resolvers run begins a leave flow (leaveDriveOrFlow)")
        case let .awaitInputTurn(sequence):
            awaitCoreInputTurn(behavior, store, &turn, sequence, .leave(continuation))
        }
    }

    /// A leave ended (`result`): its target gets the answer. (A join flow's takeover doesn't
    /// continue here: it waits on the leave's end, `.leaveEnd`, and resumes in its own step.)
    mutating func continueAfterLeave(
        _ behavior: KeeperBehavior,
        _ store: KeeperSideStore,
        _ turn: inout Turn<KeeperModel>,
        _ result: Result<Void, any Error>,
        _ continuation: KeeperContinuation
    ) {
        switch continuation {
        case let .reply(.caller(caller), _):
            turn.reply(to: caller, result.map { _ in KeeperReply.done })
        case .reply(.nobody, _):
            break
        case let .reply(.conversation(token), left):
            guard let left else { preconditionFailure("#546 1b-3: a mailed end's leave names its entry") }
            let reply: KeeperAttemptReply = switch result {
            case .success: .end(.leftEntry(left))
            case let .failure(error): error as? LandInputRejection == .landClosed ? .end(.landClosed) : .replierEnded(.failed)
            }
            turn.owe(.attemptReply(token: token, reply))
        }
    }

    /// The `.attemptEnded` step: the attempt's join, if it hasn't inserted, else its entry.
    mutating func attemptEndedStep(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ end: KeeperAttemptEnd, token: UInt64) {
        behavior.flowReads?.attemptReplies.accept(token)
        let entry = players[end.player]
        /// The entry's generation, when `match` names an entry, and whether the session's IDs may.
        let named: (generation: Epoch, orSessionIDs: Bool)?
        switch end.match {
        case let .attempt(attempt):
            // A join's instance is gone once it inserted: a live one hasn't.
            let joins = Set(flows.records.compactMap { ($0.value.call as? KeeperJoinFlowCall)?.attemptID == attempt ? $0.key : nil })
            if !joins.isEmpty {
                flowEnd(where: { id, _ in joins.contains(id) }, &turn)
                turn.owe(.attemptReply(token: token, .end(.voided)))
                flowKickInputTurns(behavior, &turn)
                return
            }
            named = entry.flatMap { $0.attemptID == attempt ? ($0.generation, false) : nil }
        case let .entry(generation, orSessionIDs):
            named = (generation, orSessionIDs)
        }
        var request = KeeperLeaveRequest.done
        if let named {
            request = stepRunningOnFailure(behavior, store, &turn) { m, side, outputs in
                m.leaveBegin(behavior, &side, &outputs, playerID: end.player, clientID: end.clientID, sessionID: end.sessionID,
                             entryGeneration: named.generation, useEntryIdentity: true, identityIfMoved: named.orSessionIDs)
            }
        }
        guard let left = entry?.generation, players[end.player] == nil else {
            // The drain flag covers a failed land too: the step that fails it sets the flag and
            // clears the players.
            let closing = store.withSide { side in side.isDraining }
            turn.owe(.attemptReply(token: token, .end(closing ? .landClosed : .nothing)))
            return
        }
        leaveDriveOrFlow(behavior, store, &turn, request, answers: .conversation(token: token), left: left)
    }

    /// The reply tokens whose leave has been applied and whose record is in flight: `.recordTaken`
    /// answers them after the core's end.
    func attemptRepliesInFlight(_ store: KeeperSideStore) -> [UInt64] {
        let waits = store.withSide { side in side.coreInputReplies.waits }
        return waits.values.compactMap { wait -> UInt64? in
            if case let .leave(.reply(.conversation(token), _)) = wait { token } else { nil }
        }.sorted()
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
                stepUnlessFailed(behavior, store, &turn) { m, side, outputs in m.scheduleDestroyIfNeeded(behavior, &side, &outputs) }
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
    /// The caller's `inserted` callback, then the harness's insert mark when one is attached
    /// (`KeeperHarnessSeams.joinInserted`), in the insert's step.
    static func joinInsertedCallback(_ call: KeeperJoinCall) -> (@Sendable () -> Void)? {
        guard let mark = call.harnessMarks?.inserted else { return call.inserted }
        let inserted = call.inserted
        return {
            inserted?()
            mark()
        }
    }

    /// The `.join` step on the flow path: the call's row and flag, the engine's begin (intake runs
    /// in this step, D51), the intake signal, then every takeover leave intake started, whatever
    /// the begin's outcome (Review's a1: an applied L1 always gets its OnLeave).
    mutating func joinFlowBegin(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>, _ call: KeeperJoinCall, answers: ReplyTarget) {
        guard let reads = behavior.flowReads, let index = behavior.joinFlowIndex else {
            preconditionFailure("#954: a flow-path keeper declares its join flow and its reads")
        }
        let flowCall = KeeperJoinFlowCall(attempt: membership.takeAttemptNumber(), call)
        let work = call.intake?.answerWork
        let mark = call.harnessMarks?.replied
        let publish: (@Sendable () -> Void)?
        if let work {
            publish = {
                work.replied()
                mark?()
            }
        } else {
            publish = mark
        }
        // A mailed join has no caller, so no cancel flag: its end is a message of its own.
        let caller: InputID? = if case let .caller(id) = answers { id } else { nil }
        reads.registerJoin(flowCall.attempt, KeeperJoinCallRow(caller: caller, services: call.services, inserted: Self.joinInsertedCallback(call), replied: publish, resolverInputs: nil),
                           cancelled: { call.callerCancelled })
        withFlowFrameOnFailure(behavior, store, &turn) { m, frame, turn in
            if case let .conversation(token) = answers { return m.flowBegin(index, replyToken: token, value: flowCall, &frame, &turn) }
            return m.flowBegin(index, caller: caller, value: flowCall, &frame, &turn)
        }
        // The join has its place in the keeper's order (#1097, I1; D51): intake ran or the begin
        // ended it, in this step.
        // A synchronous refusal never transfers ownership to a waiting keeper.
        // One parked at the initialization's gate has its record later (1b-2), and is the keeper's.
        if membership.joinAttempts[flowCall.attempt] != nil || joinsAwaitingIntake.contains(flowCall.attempt) {
            work?.accepted()
            if case let .conversation(token) = answers { reads.attemptReplies.accept(token) }
        }
        call.intake?.fire()
        call.harnessMarks?.taken()
        joinFlowDriveTakeovers(behavior, store, &turn)
        flowKickInputTurns(behavior, &turn)
    }

    /// The takeovers' leaves intake started (L1 on the frame's side): the old session's
    /// retirement at the transport (a port call, so here and not in the link, rule 6), then the
    /// leave's OnLeave, answered to no one; the join's gate waits for its end.
    mutating func joinFlowDriveTakeovers(_ behavior: KeeperBehavior, _ store: KeeperSideStore, _ turn: inout Turn<KeeperModel>) {
        let takeovers: [KeeperJoinTakeover] = store.withSide { side in
            defer { side.joinTakeovers = [] }
            if !side.joinTakeovers.isEmpty { side.probe?("join-takeovers-driven failed=\(side.failure != nil)") }
            // #1414: a failure the begin's step took (a mail posted while it ran, taken at the
            // flow engine's final check) failed the land after intake filed its takeovers.
            // `failLand` cleared the entries and the leaves in flight; the old session's
            // retirement and its OnLeave belong to a land that no longer runs, so neither starts.
            guard side.failure == nil else {
                KeeperModel.noteTakeoverLeavesDropped(side.joinTakeovers[...])
                return []
            }
            return side.joinTakeovers
        }
        for (index, takeover) in takeovers.enumerated() {
            // Nil, or a land an earlier step failed: no retirement (#1425 M1, Review on #1430).
            // A failure applied since the read above (this step's prologue, or an earlier
            // takeover's leave) ends the land the retirement belongs to, as #1414's guard says.
            if let old = takeover.oldSessionID, old != takeover.joiningSessionID {
                _ = stepUnlessFailed(behavior, store, &turn) { m, side, outputs in
                    guard side.failure == nil, m.players[takeover.player] == nil else { return }
                    m.retireKickedSessionBody(behavior, &side, &outputs, playerID: takeover.player, sessionID: old,
                                              joiningSessionID: takeover.joiningSessionID, entryGeneration: takeover.generation)
                }
            }
            // The failure read again before the leave, in a step whose prologue takes a failure
            // posted since (the retirement's port call can post one): a failed land starts no
            // OnLeave, and this takeover and the rest count as drops, as #1414's guard counts them.
            let failed = stepRunningOnFailure(behavior, store, &turn) { _, side, _ in side.failure != nil }
            guard !failed else {
                KeeperModel.noteTakeoverLeavesDropped(takeovers[index...])
                return
            }
            leaveDriveOrFlow(behavior, store, &turn, takeover.request, answers: .nobody)
        }
    }

    /// The takeovers' leaves a failed land never drives (#1414): each began (its entry is gone)
    /// and its OnLeave never runs, so it counts as a drop. A leave with no resolvers already
    /// appended its input, which `failLand`'s drop counted.
    static func noteTakeoverLeavesDropped(_ takeovers: ArraySlice<KeeperJoinTakeover>) {
        for takeover in takeovers {
            if case .runOnLeaveResolvers = takeover.request { noteLeaveDropped() }
        }
    }
}
