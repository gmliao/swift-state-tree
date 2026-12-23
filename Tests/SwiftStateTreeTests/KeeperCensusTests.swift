// Tests/SwiftStateTreeTests/KeeperCensusTests.swift
//
// Every stored property of `LandKeeper` has exactly one home (#700 K1b-4): the model
// (`KeeperModel`, plain), the behavior (`KeeperBehavior`, fixed at init), the replay fields, a
// named group that stays on the actor, a later slice that replaces it, or a test hook. A new field
// fails this test until it has a row; a row whose field is gone fails it until it is removed.
// Rows are keyed by storage path (`model.players`, `behavior.config.mode`, `actor.transport`), so
// a field in the wrong container fails too. A lazy field (label `$__lazy_storage_$_x`) fails even
// with a row: stricter than the plan's table, on purpose; the keeper has none, and a new one
// should be placed by hand. A property-wrapped field's label is `_x`, and its row names it so.

import Foundation
import SwiftStateTurns
import Testing
@testable import SwiftStateTree

enum KeeperFieldHome: Hashable, CustomStringConvertible {
    case model
    case behavior
    case replay
    /// On the actor, in a named group, until a later slice moves it.
    case outside(OutsideGroup)
    /// On the actor until the named slice replaces it (a task, a continuation table).
    case replaced(by: String)
    case testHook
    /// `model`, `behavior`, `behavior.config` and `replay` themselves: their fields have rows of
    /// their own.
    case container

    enum OutsideGroup: String {
        case bindingToken, recorder, drainFlag, loopDriver, resolverAbandonment, serverInputCap, playerServices, failureTable, reentrySentinel, stepScope
        /// The land's serial executor host, shared by the keeper and its core (4d-5, plan rev 4),
        /// and the core the keeper builds on the core path (4d-5 step 3a).
        case executor
        /// The typed declaration the facade keeps (#1097 step 4); the machine reads `ops`.
        case facade
    }

    var description: String {
        switch self {
        case .model: "model"
        case .behavior: "behavior"
        case .replay: "replay"
        case .outside(let group): "outside(\(group.rawValue))"
        case .replaced(let slice): "replaced(by: \(slice))"
        case .testHook: "testHook"
        case .container: "container"
        }
    }
}

/// Fields whose home breaks a rule of that home, until the named slice ends the exception.
struct KeeperCensusException {
    let fields: [String]
    let home: KeeperFieldHome
    let why: String
    let endsIn: String
}

enum KeeperCensus {
    /// The groups `censusLabelsForTesting()` reflects.
    static let groups: Set<String> = [
        "actor", "model", "model.membership", "model.tickCounters", "model.syncCounters", "behavior", "behavior.config", "turnSide", "turnSide.actions", "turnSide.replay", "behavior.reentrySentinel",
    ]

    /// Every stored property, by storage path, with its home.
    static let homes: [String: KeeperFieldHome] = {
        var homes: [String: KeeperFieldHome] = [
            "actor.abandonmentCounter": .outside(.resolverAbandonment),
            "actor.actorSyncPhaseOffset": .outside(.loopDriver),
            "actor.domain": .outside(.executor),
            "actor.failedInitializationTeardown": .replaced(by: "K7"),
            "actor.liveTurns": .outside(.executor),
            "actor.actorTickPhaseOffset": .outside(.loopDriver),
            "actor.behavior": .container,
            "actor.drainFlag": .outside(.drainFlag),
            "actor.drainHandle": .replaced(by: "K7"),
            "actor.forceShutdownFlight": .replaced(by: "K7"),
            "actor.freezeWaitWatchersForTesting": .replaced(by: "K2"),
            "actor.freezeRegistrationsForTesting": .replaced(by: "K2"),
            "actor.nextFreezeWatcherForTesting": .replaced(by: "K2"),
            "actor.holds": .testHook,
            "actor.inTurnYieldForTesting": .testHook,
            "actor.landFailuresForTwinForTesting": .testHook,
            "actor.pendingItemsForTwinForTesting": .testHook,
            "actor.initializationTask": .replaced(by: "K5"),
            "actor.initializationWaitWatchers": .replaced(by: "K2"),
            "actor.initializationWaits": .replaced(by: "K2"),
            "actor.inputDrainIdleWaitersForTesting": .replaced(by: "K2"),
            "actor.lateStepOutputs": .outside(.stepScope),
            "actor.destroyHandlerOutputsDropped": .outside(.stepScope),
            "actor.readOnlyHandlerOutputsDropped": .outside(.stepScope),
            "actor.model": .container,
            "actor.nextDrainStartedWaiterForTesting": .replaced(by: "K2"),
            "actor.nextFailureWaiterForTesting": .replaced(by: "K2"),
            "actor.nextRequestedSyncWorkWaiterForTesting": .replaced(by: "K2"),
            "actor.nextTickDeadline": .outside(.loopDriver),
            "actor.outputCollector": .replaced(by: "K2"),
            "actor.pendingFold": .outside(.loopDriver),
            "actor.replayPassObserver": .replaced(by: "#612"),
            "actor.landNotedFailure": .outside(.drainFlag),
            "actor.postedFailureForTesting": .testHook,
            "actor.recorderSubmissions": .outside(.recorder),
            "actor.releasedTransport": .outside(.bindingToken),
            "actor.requestedSyncWorkWaitersForTesting": .replaced(by: "K2"),
            "actor.testDrainWaiterIDForTesting": .replaced(by: "K2"),
            "actor.syncTask": .replaced(by: "K2"),
            "actor.tickIdleWaiters": .replaced(by: "K2"),
            "actor.actorTickLoopConfiguredAt": .outside(.loopDriver),
            "actor.tickTask": .replaced(by: "K2"),
            "actor.transport": .outside(.bindingToken),
            "actor.definition": .outside(.facade),
            "actor.turnSide": .container,
            "behavior.config": .container,
            "model.membership": .container,
            "model.tickCounters": .container,
            "model.syncCounters": .container,
            "behavior.config.actualLandID": .behavior,
            "behavior.config.autoStartLoops": .behavior,
            "behavior.config.enableLiveStateHashRecording": .behavior,
            "behavior.config.enableLoopPhaseOffset": .behavior,
            "behavior.config.landRandomSeed": .behavior,
            "behavior.config.mode": .behavior,
            "behavior.config.systemClientID": .behavior,
            "behavior.config.systemPlayerID": .behavior,
            "behavior.config.systemSessionID": .behavior,
            "behavior.logger": .behavior,
            "behavior.ops": .behavior,
            "behavior.payloadDecoders": .behavior,
            "behavior.resolverServices": .behavior,
            "behavior.services": .behavior,
            // The sentinel is a class the behavior holds (#700 K1b-5 rev 2.3 D13, a listed
            // exception below); its fields are rows under its own path.
            "behavior.reentrySentinel": .behavior,
            "behavior.sideStore": .behavior,
            // #954 step 5b: the flow definitions (closures built with the behavior) and the flow
            // host's reads outside a step frame.
            "behavior.flowDefinitions": .behavior,
            "behavior.flowReads": .behavior,
            // #954 5b-2b: the join path switch and the join flow's index.
            "behavior.joinFlowIndex": .behavior,
            "behavior.drainFlowIndex": .behavior,
            "behavior.initializationFlowIndex": .behavior,
            "behavior.joinLandEndAnswers": .behavior,
            // #1335 F4a: the leave flows' indices, every live keeper's since F4c.
            "behavior.leaveFlowIndex": .behavior,
            "behavior.takeoverLeaveFlowIndex": .behavior,
            // #546 row c (#1269): the entry notices' sink slot, a set-once, lock-guarded
            // reference (a listed exception below).
            "behavior.entryNotices": .behavior,
            "behavior.reentrySentinel.bodyDepth": .outside(.reentrySentinel),
            "behavior.reentrySentinel.closingGateForReentry": .outside(.reentrySentinel),
            "behavior.reentrySentinel.lateReentriesApplied": .outside(.reentrySentinel),
            "behavior.reentrySentinel.reentriesAppliedInCall": .outside(.reentrySentinel),
            "behavior.reentrySentinel.reentryFailure": .outside(.reentrySentinel),
            "behavior.reentrySentinel.reentryGateClosed": .outside(.reentrySentinel),
            "behavior.reentrySentinel.reentryViolations": .outside(.reentrySentinel),
            "behavior.reentrySentinel.twinGateForTesting": .outside(.reentrySentinel),
            // The turn side and its action tables (#700 K1b-5 rev 2.3 D11): moved paths, homes
            // unchanged.
            "turnSide.submissions": .outside(.recorder),
            "turnSide.actions": .container,
            "turnSide.failures": .outside(.failureTable),
            "turnSide.debugDrainWaiters": .replaced(by: "K7"),
            "turnSide.probe": .testHook,
            "turnSide.onInputSteppedForTesting": .testHook,
            "turnSide.flushTraceForTesting": .testHook,
            "turnSide.keepsLastDestroyTicketForTesting": .testHook,
            "turnSide.holdPoints": .testHook,
            // Copies of the keeper's references, for the bodies (#700 K1b-5 move): the homes of
            // the members they copy.
            "turnSide.sharedCollector": .replaced(by: "K2"),
            "turnSide.sharedSequenceLease": .outside(.stepScope),
            "turnSide.sharedDrainFlag": .outside(.drainFlag),
            "turnSide.sharedNotedFailure": .outside(.drainFlag),
            "turnSide.failureTake": .outside(.stepScope),
            "turnSide.attachedTransport": .outside(.bindingToken),
            "turnSide.attachedSyncsInTurn": .outside(.bindingToken),
            "turnSide.releasedStandIn": .outside(.bindingToken),
            "turnSide.teardownPort": .outside(.bindingToken),
            "turnSide.teardownRandom": .outside(.stepScope),
            "turnSide.sharedAttachedGate": .outside(.bindingToken),
            "turnSide.keeperReference": .replaced(by: "K2"),
            "turnSide.destroyTicket": .replaced(by: "K7"),
            "turnSide.destroyTimerOnCore": .replaced(by: "K7"),
            "turnSide.destroyTimerIntent": .replaced(by: "K2"),
            "turnSide.destroyTimerArmedOnCore": .replaced(by: "K7"),
            "turnSide.destroyFiringIgnored": .replaced(by: "K7"),
            "turnSide.lastDestroyTicketForTesting": .testHook,
            "turnSide.replay": .container,
            "turnSide.lateStepOutputAssertsForTesting": .testHook,
            "turnSide.sharedLateStepOutputs": .outside(.stepScope),
            "turnSide.sharedDestroyHandlerOutputsDropped": .outside(.stepScope),
            "turnSide.sharedReadOnlyHandlerOutputsDropped": .outside(.stepScope),
            "turnSide.pendingSyncTurnAfterTurn": .outside(.bindingToken),
            "turnSide.serverInputMaxInFlight": .outside(.serverInputCap),
            "turnSide.drainStartedWaitersForTesting": .replaced(by: "K2"),
            "turnSide.failureWaitersForTesting": .replaced(by: "K2"),
            "turnSide.sharedDrainHandle": .replaced(by: "K7"),
            "turnSide.debugHeldInputs": .replaced(by: "K7"),
            "turnSide.inputTurnWaiters": .replaced(by: "K2"),
            "turnSide.coreInputReplies": .replaced(by: "K2"),
            // #954 5b-2b: the takeovers' leaves intake started, driven by the `.join` step.
            "turnSide.joinTakeovers": .replaced(by: "K2"),
            // #1335 F4a: a leave flow's resolver inputs and its callerless answers, within a step.
            "turnSide.leaveFlowResolverInputs": .replaced(by: "K2"),
            "turnSide.leaveFlowCallerlessAnswers": .replaced(by: "K2"),
            "turnSide.shutdownTurnWaiters": .replaced(by: "K2"),
            "turnSide.sharedAbandonmentCounter": .outside(.resolverAbandonment),
            "turnSide.serverInputs": .replaced(by: "K2"),
            "turnSide.playerServices": .outside(.playerServices),
            // K2-2 routes the job lane on the core before it wires the keeper (plan §16 item 17).
            "turnSide.actions.jobTasks": .replaced(by: "K2"),
            "turnSide.actions.removalWaiters": .replaced(by: "K2"),
            "turnSide.actions.slotWaiters": .replaced(by: "K2"),
            "turnSide.actions.slotWatchers": .replaced(by: "K2"),
            "turnSide.actions.auditOn": .testHook,
            "behavior.reevaluationRecorder": .behavior,
            "model.actionJobs": .model,
            "model.actionJobsStarted": .model,
            "model.actionSlots": .model,
            "model.alignmentViolations": .model,
            "model.debugActiveGeneration": .model,
            "model.debugFrozen": .model,
            "model.debugInFlightWork": .model,
            "model.debugNextWaiterID": .model,
            "model.debugReleasedGeneration": .model,
            "model.destroyHandlersStarted": .model,
            "model.destructionFinished": .model,
            "model.initializationPhase": .model,
            // K2-2 commit 1b: the drain's and the stop's phases, the drain's start, the loops' epoch.
            "model.drainPhase": .model,
            // F5a: the drain flow's begin owed to the tick in flight, and its failure start.
            "model.teardownOwedAfterTick": .model,
            "model.teardownStartsOnFailure": .model,
            "model.stopPhase": .model,
            "model.stopAwaitsInitialization": .model,
            "model.failureSubmittedBeforeStart": .model,
            "model.landFailureCheckStarted": .model,
            "model.stopCallersAfterEnd": .model,
            "model.actionJobWaitsParked": .model,
            "model.endsCoreAfterInitialization": .model,
            "model.initializationInstance": .model,
            "model.initializationAppliedInFlight": .model,
            "model.initializationOwed": .model,
            "model.initializationOwesLoopStart": .model,
            "model.drainRequested": .model,
            "model.destroyTimerDeadline": .model,
            "model.destroyTimerFires": .model,
            "model.loops": .model,
            "model.loopFold": .model,
            "model.loopsStartedAt": .model,
            "model.entryGenerations": .model,
            "model.failureIDs": .model,
            "model.sequence": .model,
            "model.syncRequestsByTick": .model,
            "model.failureTableMisses": .model,
            "model.syncCounters.foldedSyncs": .model,
            "model.transportAttachConsumed": .model,
            "model.transportAttachesRefused": .model,
            "model.attachmentProvenance": .model,
            "model.inFlightRecordResults": .model,
            "model.inFlightRecordSequences": .model,
            "model.syncCounters.inTurnDeferredTurns": .model,
            "model.inTurnDrainRetryBinding": .model,
            "model.inTurnSyncDue": .model,
            "model.inTurnSyncTurnKind": .model,
            "model.initializationFailure": .model,
            "model.inputDrainScheduled": .model,
            "model.inputTurnResults": .model,
            "model.inputsSkippedAfterDestroy": .model,
            "model.syncCounters.joinSyncRequests": .model,
            "model.syncCounters.joinSyncTicks": .model,
            "model.syncCounters.joinSyncTurnBinding": .model,
            "model.syncCounters.joinSyncTurnsRun": .model,
            "model.syncCounters.joinSyncTurnsScheduled": .model,
            "model.syncCounters.joinSyncWaitsForCommit": .model,
            "model.landRandom": .model,
            "model.tickCounters.lastCommitted": .model,
            "model.syncCounters.lateFoldedSyncs": .model,
            "model.tickCounters.next": .model,
            "model.syncCounters.overdueFoldedSyncs": .model,
            "model.passInProgress": .model,
            "model.passOrdinal": .model,
            "model.pendingItemScans": .model,
            "model.pendingItems": .model,
            "model.players": .model,
            // #954 step 5b: the flow engine's table and the appended `.inputTurn` results.
            "model.flows": .model,
            "model.flowInputTurnAppended": .model,
            "model.flowFrameLent": .model,
            // #1425 M2: bookkeeping, no land state. The core's count of step ends, for the
            // entry's once check, and that check's flag, set and cleared within one entry.
            "model.endOfStepRuns": .model,
            "model.prologueFailedLand": .model,
            "model.recorderSubmissionCount": .model,
            "model.membership.attemptRepliesEnded": .model,
            "model.membership.leavesInFlight": .model,
            // #954 5b-2b: the join flow's attempts.
            "model.membership.joinAttempts": .model,
            "model.membership.joinAttemptNumbers": .model,
            // #1335 F4a: the leave flows' windows and their numbers.
            "model.membership.leaveFlowWindows": .model,
            "model.membership.leaveFlowNumbers": .model,
            // The dropped leaves by reason: bookkeeping, no land state.
            "model.membership.leaveDrops": .model,
            "model.membership.joinInputTurnTakesSequence": .model,
            "model.membership.rejoinReservationEpochs": .model,
            "model.membership.rejoinReservations": .model,
            "model.requestedSyncTurnsForTesting": .model,
            "model.requestedSyncWork": .model,
            "model.testWaitsParked": .model,
            "model.serverInputCapRejections": .model,
            "model.serverInputsHeldWhileFrozen": .model,
            "model.serverInputsInFlight": .model,
            "model.shutdownRequested": .model,
            "model.shutdownTurnApplied": .model,
            "model.state": .model,
            "model.stateHashUnavailableTotal": .model,
            "model.supersededSenderRejections": .model,
            "model.syncBinding": .model,
            "model.syncOutputIndexCursor": .model,
            "model.syncStreamCounter": .model,
            "model.ticklessJobTurns": .model,
            "model.ticklessJobWork": .model,
            "model.tickCounters.inFlight": .model,
            "model.transportRecordsFolds": .model,
            "turnSide.replay.recordedPassMismatches": .replay,
            "turnSide.replay.reevaluationSink": .replay,
            "turnSide.replay.reevaluationSource": .replay,
            "turnSide.replay.replayFailureEnd": .replay,
            "turnSide.replay.replayHeaderPayloadEncoding": .replay,
            "turnSide.replay.replayRecordsPassOrdinals": .replay,
            "turnSide.replay.replayRecordsRejected": .replay,
            "turnSide.replay.replayRejected": .replay,
            "turnSide.replay.replayedInitializeBeforeTickZero": .replay,
            "turnSide.replay.replayedInitializeRefusal": .replay,
        ]
        // The filled-slot ring exists in debug builds only; a release run expects it absent.
        #if DEBUG
        homes["model.filledActionSlotsForAssert"] = .model
        homes["model.filledActionSlotsNextForAssert"] = .model
        homes["model.filledActionSlotsOrderForAssert"] = .model
        #endif
        return homes
    }()

    static let exceptions: [KeeperCensusException] = [
        // F4: `ContinuousClock.Instant` isn't plain. K2 passes the time in as the turn's input.
        .init(
            fields: ["actor.nextTickDeadline", "actor.pendingFold", "actor.actorTickLoopConfiguredAt"],
            home: .outside(.loopDriver), why: "F4: instants", endsIn: "K2"
        ),
        // D13: the behavior holds one reference with mutable state, the re-entry sentinel, used on
        // the keeper's executor only. K2 draft 7 keeps it there; #773's behavior lint allows it.
        .init(
            fields: ["behavior.reentrySentinel"],
            home: .behavior, why: "D13: the re-entry sentinel, a reference", endsIn: "#773"
        ),
        // K2-1: a core-driven keeper's turn side, a reference the behavior carries (nil on the
        // keeper). It holds a whole `KeeperTurnSide`; `sideStoreDestinations` names where each
        // field goes in K2-2, which deletes the box.
        .init(
            fields: ["behavior.sideStore"],
            home: .behavior, why: "K2-1: the core's side store, a reference", endsIn: "K2-2"
        ),
        // #954 step 5b: the flow host's predicates (drain, caller flag, final check) run outside
        // a step frame, so they read the shared drain flag and failure mailbox through this
        // reference, not the side store.
        .init(
            fields: ["behavior.flowReads"],
            home: .behavior, why: "#954: the flow host's reads, a reference", endsIn: "#700"
        ),
        // #546 row c (#1269): the slot the keeper's entry notices go through, a reference whose
        // lock orders the bound adapter's install against every post (KeeperEntryNotices.swift).
        .init(
            fields: ["behavior.entryNotices"],
            home: .behavior, why: "#546 row c: the entry notices' sink slot, a reference", endsIn: "#700"
        ),
        // S3 (F8): `runSync` writes these outside a turn, until K2's `.syncDue` step.
        .init(
            fields: ["model.syncCounters.foldedSyncs", "model.syncCounters.overdueFoldedSyncs", "model.inTurnSyncDue"],
            home: .model, why: "S3: written by runSync outside a turn", endsIn: "K2"
        ),
    ]
}

extension KeeperCensus {
    /// Where K2-2 moves each field of the turn side a core keeps in its `KeeperSideStore`
    /// (#700 K2-1). Each row names its destination: K2-2 moves most, and a row whose destination is
    /// a later step (K3's follow-up slot, K4's mail, K7's drain keys) stays on the side until that
    /// step. The box goes once its last row has moved; this table is the checklist.
    static let sideStoreDestinations: [String: String] = [
        "turnSide.submissions": "the recorder hand-off: outputs that the core's flush submits",
        "turnSide.actions": "action jobs, keeper-only in K2-1: K2-2 routes them (jobTasks: one run per job, the box and the release as inputs; slotWaiters: coreSlotReplies, then replies); K5 keys them",
        "turnSide.failures": "the effect and the reply carry the failure (§4.3); the table only when nobody waits; while its record is in flight, model.inFlightRecordResults owns it (K22-Q5)",
        "turnSide.debugDrainWaiters": ".freeze's sendAndWait reply",
        "turnSide.inputTurnWaiters": "sendAndWait replies, answered in .recordTaken's step",
        "turnSide.leaveFlowResolverInputs": "a leave flow's OnLeave resolver inputs (#1335 F4a), set by the host around the begin and taken by the resolve link's prepare in the same step; it goes with the side store (#700)",
        "turnSide.leaveFlowCallerlessAnswers": "`takeoverLeave`'s append answers (#1335 F4a), left on the frame's side and continued by the host in the same step; it goes with the side store (#700)",
        "turnSide.joinTakeovers": "the join flow's takeover leaves (#954 5b-2b), filled by intake on the frame's side and drained by the `.join` step in the same step; it goes with the side store (#700)",
        "turnSide.coreInputReplies": "the core's waits, slot replies, job lane, refusals and held intakes, on the side until commit 4; the results ride .awaitRecordTaken and .recordTaken (§16 item 15)",
        "turnSide.debugHeldInputs": "the intake's own step is the barrier: coreInputReplies.heldWhileFrozen, stepped again at the thaw or the drain",
        "turnSide.shutdownTurnWaiters": ".shutdown's sendAndWait reply",
        "turnSide.pendingSyncTurnAfterTurn": "staged until K3's follow-up slot",
        "turnSide.destroyTicket": "a keyed core timer (.land)",
        "turnSide.destroyTimerOnCore": "the path flag the facade's arm and cancel read (#1446): on the core they stage an intent instead of a task; it goes with the actor path's timer (#612)",
        "turnSide.destroyTimerIntent": "the facade's arm or cancel (#1446), staged during a step and taken by the step's end, which starts or ends the `.destroyTimer` key; it goes with the side store (#700)",
        "turnSide.destroyTimerArmedOnCore": "the `.destroyTimer` key's live mirror for the facade's `holdsDestroyTicket` read (#1446); it goes with the actor path's ticket (#612)",
        "turnSide.destroyFiringIgnored": "goes with the slot: a model flag beside the keyed core timer, set by a firing ignored for a reservation or a leave in flight and cleared by a cancel or an arm (#1097 step 6, #1167)",
        "turnSide.lastDestroyTicketForTesting": "goes with the slot: the core timer's own test read",
        "turnSide.playerServices": "in-step side writes (K2-2 plan §9): the join's insert, the leave's remove and the two removeAll sites move with the slot in commit 4; the teardown's and the no-turn shutdown's go in commit 1",
        "turnSide.attachedTransport": "the binding token on the inputs that need the port",
        "turnSide.attachedSyncsInTurn": "the binding token: the stored witness answer, set by .attachTransport's step (K2-2 commit 3a)",
        "turnSide.releasedStandIn": "the binding token: the released stand-in the drain's end (drainEnded) makes; it stays attached, as a later attach is refused (#1522)",
        "turnSide.teardownPort": "the binding token: the port the drain flow's begin captured, which its notify link tells (F5a, #698)",
        "turnSide.teardownRandom": "the step scope's generator: the drain flow's one detached copy, which its destroy handlers and AfterFinalize continue (F5a)",
        "turnSide.sharedAttachedGate": "the binding token: the attached transport's copy a facade reads during a step (K2-2 commit 4, plan §14.2), written through attachedTransport's didSet",
        "turnSide.drainStartedWaitersForTesting": "test waiters on replies",
        "turnSide.failureWaitersForTesting": "test waiters on replies",
        "turnSide.replay": "dropped: nil on the live keepers the core serves; the replay owner keeps the actor's path until #612",
        "turnSide.probe": "a test hook on the behavior",
        "turnSide.onInputSteppedForTesting": "a test hook: the differential harness's post-step event (#969)",
        "turnSide.flushTraceForTesting": "a test hook on the behavior, with the probe",
        "turnSide.keepsLastDestroyTicketForTesting": "goes with the slot: the core timer's own test read",
        "turnSide.holdPoints": "a test hook on the behavior",
        "turnSide.lateStepOutputAssertsForTesting": "a test hook on the behavior",
        "turnSide.serverInputMaxInFlight": "the behavior's config",
        "turnSide.sharedCollector": "the step scope's list (§4.4)",
        "turnSide.sharedSequenceLease": "the behavior, a reference shared with the step scope",
        "turnSide.sharedDrainFlag": "the behavior, written only in a step (§16 item 3)",
        "turnSide.sharedNotedFailure": "the land's noted failure, written only by the core's takers (#1335 F5-0)",
        "turnSide.failureTake": "a step's lent take of the core's mail, set only for a body's span (#1335 F5-0)",
        "turnSide.keeperReference": "the facade's owner reference",
        "turnSide.sharedDrainHandle": "a keyed core timer and K7's drain",
        "turnSide.sharedLateStepOutputs": "the behavior, a counter shared with the step scope",
        "turnSide.sharedDestroyHandlerOutputsDropped": "the behavior, a counter shared with the step scope",
        "turnSide.sharedReadOnlyHandlerOutputsDropped": "the behavior, a counter shared with the step scope",
        "turnSide.sharedAbandonmentCounter": "the behavior, a counter shared with the resolvers",
        "turnSide.serverInputs": "the facade's submitter",
    ]
}

@StateNodeBuilder
struct CensusState: StateNodeProtocol {
    @Sync(.broadcast)
    var n: Int = 0

    public init() {}
}

@Suite("The keeper's census: every stored field has one home (#700 K1b-4)")
struct KeeperCensusTests {
    private func keeper() -> LandKeeper<CensusState> {
        let land = Land("census", using: CensusState.self) {
            Rules {}
        }
        return LandKeeper(definition: land, initialState: CensusState(), autoStartLoops: false)
    }

    @Test("Every stored label has exactly one row, by storage path")
    func everyStoredFieldHasOneHome() async throws {
        let keeper = keeper()
        // Read inside the keeper's isolation: a Mirror's children load their fields lazily.
        let labelsByGroup = await keeper.censusLabelsForTesting()
        #expect(Set(labelsByGroup.keys) == KeeperCensus.groups)
        var stored: [String] = []
        for (group, labels) in labelsByGroup {
            for label in labels where !(group == "actor" && label == "$defaultActor") {
                stored.append("\(group).\(label)")
            }
        }
        // A label stored in two places (`actor.x` beside `model.x`) is one field with two homes.
        let bareLabel = { (path: String) in String(path.split(separator: ".").last!) }
        let duplicates = Dictionary(grouping: stored, by: bareLabel).filter { $0.value.count > 1 }
        #expect(duplicates.isEmpty, "labels stored twice: \(duplicates.values.map { $0.sorted() })")
        #expect(!stored.contains { $0.hasSuffix(".?") }, "an unnamed stored label")
        #expect(!stored.contains { $0.contains(".$") }, "a synthetic label other than the actor's $defaultActor")

        let storedSet = Set(stored)
        let rows = Set(KeeperCensus.homes.keys)
        #expect(storedSet.subtracting(rows).isEmpty, "unplaced: \(storedSet.subtracting(rows).sorted())")
        #expect(rows.subtracting(storedSet).isEmpty, "stale rows: \(rows.subtracting(storedSet).sorted())")
    }

    @Test("Each row's home matches the container its path names")
    func homesMatchPaths() {
        for (path, home) in KeeperCensus.homes {
            // The longest group that prefixes the path names its container.
            let container = KeeperCensus.groups.filter { path.hasPrefix($0 + ".") }.max { $0.count < $1.count }
                ?? String(path.prefix { $0 != "." })
            switch (container, home) {
            case ("model", .model), ("model.membership", .model), ("model.tickCounters", .model), ("model.syncCounters", .model), ("behavior", .behavior), ("behavior.config", .behavior), ("turnSide.replay", .replay):
                continue
            case ("model", .container) where path == "model.membership" || path == "model.tickCounters" || path == "model.syncCounters":
                continue
            case ("behavior", .container) where path == "behavior.config":
                continue
            case ("turnSide", .container) where path == "turnSide.actions" || path == "turnSide.replay":
                continue
            // The side's rows keep the homes they had on the actor: outside, replaced or a hook.
            case ("turnSide", .outside), ("turnSide", .replaced), ("turnSide", .testHook),
                 ("turnSide.actions", .outside), ("turnSide.actions", .replaced), ("turnSide.actions", .testHook),
                 ("behavior.reentrySentinel", .outside(.reentrySentinel)):
                continue
            case ("actor", .model), ("actor", .behavior), ("actor", .replay):
                Issue.record("\(path): a \(home) field still on the actor")
            case ("actor", _):
                continue
            default:
                Issue.record("\(path): home \(home) doesn't match its container")
            }
        }
    }

    @Test("Each known exception names fields that are still stored in its home")
    func exceptionsAreCurrent() {
        for exception in KeeperCensus.exceptions {
            for field in exception.fields {
                #expect(KeeperCensus.homes[field] == exception.home, "\(field) (\(exception.why), until \(exception.endsIn))")
            }
        }
    }

    @Test("Every field of the turn side names its K2-2 destination out of the core's side store")
    func sideStoreFieldsHaveDestinations() {
        let sideFields = Set(KeeperCensus.homes.keys.filter {
            $0.hasPrefix("turnSide.") && $0.split(separator: ".").count == 2
        })
        let named = Set(KeeperCensus.sideStoreDestinations.keys)
        #expect(sideFields.subtracting(named).isEmpty, "no destination: \(sideFields.subtracting(named).sorted())")
        #expect(named.subtracting(sideFields).isEmpty, "not a side field: \(named.subtracting(sideFields).sorted())")
    }

    @Test("LandKeeperTesting.defersInitialization is test-only: no source sets it, and its one read is the keeper's init (K2-2 commit 1a)")
    func defersInitializationIsTestOnly() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        var uses: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() where line.contains("defersInitialization") {
                let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line)
                guard code.contains("defersInitialization") else { continue }
                uses.append("\(file.lastPathComponent):\(index + 1): \(code.trimmingCharacters(in: .whitespaces))")
            }
        }
        // The declaration and the init's read; a `$defersInitialization.withValue` in Sources
        // would let a production path skip its eager initialization.
        #expect(uses.count == 2, "\(uses)")
        #expect(!uses.contains { $0.contains("$defersInitialization") }, "\(uses)")
        #expect(uses.contains { $0.contains("if LandKeeperTesting.defersInitialization { return }") }, "\(uses)")
    }

    @Test("init(withoutEagerInitialization:) has one caller in Sources: the keeper's test harness (#1136)")
    func initWithoutEagerInitializationHasOneCaller() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var uses: [String] = []
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Sources"), includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let path = String(file.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line)
                // The entry's label, the opt-out's type (which any reference to the entry spells,
                // a typed `.init` without labels included), and the shared init's parameter
                // with any argument.
                guard code.contains("withoutEagerInitialization") || code.contains("KeeperEagerInitializationOptOut")
                    || code.contains("startsInitialization") else { continue }
                uses.append("\(path):\(index + 1): \(code.trimmingCharacters(in: .whitespaces))")
            }
        }
        // In LandKeeper.swift: the opt-out's declaration, the entry's label and its opt-out
        // parameter, the `startsInitialization: false` it passes, the shared init's parameter
        // and its read. Elsewhere: the harness's one call. Another use would be a production
        // path that builds a land without its eager initialization.
        let keeper = "Sources/SwiftStateTree/Runtime/LandKeeper.swift:"
        let harness = "Sources/SwiftStateTreeTesting/KeeperTestHarness.swift:"
        #expect(uses.filter { $0.hasPrefix(keeper) }.count == 6, "\(uses)")
        #expect(uses.filter { !$0.hasPrefix(keeper) }.count == 1, "\(uses)")
        #expect(uses.contains { $0.hasPrefix(harness) && $0.contains("LandKeeper(withoutEagerInitialization: definition, optOut: KeeperEagerInitializationOptOut(),") }, "\(uses)")
        #expect(uses.contains { $0.hasPrefix(keeper) && $0.contains("startsInitialization: false") }, "\(uses)")
    }

    /// K2-3 deleted the actor path's test selector: a live keeper always builds its core. No
    /// source or test names the selector, its enum or the suite trait that set it.
    @Test("Nothing names the deleted keeper-path selector (#700 K2-3)")
    func keeperPathSelectorIsGone() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // Spelled in parts, so this file's own lines don't match.
        let names = ["LandKeeper" + "Path", "LandKeeperTesting." + "path", "LandKeeperTesting.$" + "path", ".actor" + "Path"]
        var hits: [String] = []
        for dir in ["Sources", "Tests"] {
            let files = FileManager.default.enumerator(at: root.appendingPathComponent(dir), includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift" else { continue }
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                for (index, line) in lines.enumerated() where names.contains(where: { line.contains($0) }) {
                    hits.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(hits.isEmpty, "the keeper-path selector is named: \(hits)")
    }

    @Test("The machine's inputs and queries split into the routed set (K2-1, K2-2a, K2-2 commits 1 and 4d-4: `.awaitDrained`; 4d-5: `.destroyTimerFired`, `.landFailure`, `.awaitActionJobs`; K2-3: `.takeSequenceWhileLentForTesting`) and the deferred ones, each named, and together every case; since commit 1b none is deferred (#700)")
    func inputRoutesSplitTheCases() {
        let routed = KeeperInputRoutes.routed, deferred = Set(KeeperInputRoutes.deferred.keys)
        #expect(routed.isDisjoint(with: deferred), "both: \(routed.intersection(deferred).map(\.rawValue).sorted())")
        #expect(routed.union(deferred) == Set(KeeperInputRoute.allCases), "neither: \(Set(KeeperInputRoute.allCases).subtracting(routed.union(deferred)).map(\.rawValue).sorted())")
        // #953: five routes left and one came, 48 → 44. `.freezeTimedOut` left with the freeze's
        // timer, now the barrier's (W7); the four test waits (`.awaitRequestedSyncWork`,
        // `.awaitInFlightWork`, `.awaitWaitCount`, `.awaitInputDrainIdle`) became `.awaitTest` (W4).
        // #954 step 5b: `.flowStep` came, 44 → 45. #954 F: the test-only `.flowForTesting`, 45 → 46.
        // #954 F2: the drive's `.joinStepped` left with the drive, 46 → 45. #1335 F5c: the drain
        // drive's `.destroyHandlerResolved`, `.afterFinalizeReturned` and `.drainFinished`, 45 → 42.
        // #1335 F6c-1: the initialization drive's `.initializeResolved`, `.initializeRecorded` and
        // `.initializeDone`, 42 → 39.
        // #1335 F4c: the drive leave's `.leaveStepped` left with the drive, 39 → 38.
        // #762 F6d: the loops' fire `.loopsDue`, an unrecorded loop tick's end `.loopTickEnded` and
        // the test-only `.restartLoopsForTesting`, 38 → 41.
        // #1522: `.setTransport` split into `.attachTransport` and `.detachTransport`, 41 → 42.
        // #1622: the credited relist queues .listEntries, 42 → 43.
        #expect(routed.contains(.listEntries))
        // #546 1b-3: an attempt's end, `.attemptEnded`, 43 → 44; 1b-4: its join, `.attemptRequested`, → 45.
        #expect(routed.count == 45 && deferred.isEmpty, "routed \(routed.map(\.rawValue).sorted()), deferred \(deferred.map(\.rawValue).sorted())")
        #expect(KeeperInputRoutes.deferred.values.allSatisfy { !$0.isEmpty })
        let queries = KeeperQueryRoutes.routed, deferredQueries = Set(KeeperQueryRoutes.deferred.keys)
        #expect(queries.isDisjoint(with: deferredQueries))
        #expect(queries.union(deferredQueries) == Set(KeeperQueryRoute.allCases))
        #expect(queries.count == 6 && deferredQueries.isEmpty)
        #expect(KeeperQueryRoutes.deferred.values.allSatisfy { !$0.isEmpty })
    }

    @Test("The model is plain at compile time")
    func modelIsPlain() {
        // Compiles only while `KeeperModel` is `@PlainData` and every field it holds is plain.
        requirePlain(KeeperModel.self)
    }
}

/// Compiles only when `T` is `PlainData`.
private func requirePlain<T: PlainData>(_: T.Type) {}
