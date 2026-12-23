import Foundation
import SwiftStateTree
import SwiftStateTurns

/// `TransportAdapter`'s turn machine (#546; plans `Notes/plans/2026-12-05-adapter-b1-b2-on-the-turn-core.md`
/// §3 and `Notes/plans/2026-12-09-b2-adapter-chains.md`). The lag timer requests a sync through a flow.
/// Tests wait for its retirement on the machine's backgroundIdle and lagSyncRetired barriers.
///
/// Non-generic: it holds no `State`-typed value. B2's `State`-typed reads go through the land's
/// one erasure point (`LandOps`, #1097), not through this type. Its steps start no work and
/// share nothing; the flows' definitions, their workers and the access they act through are in
/// `TransportAdapter+Flows.swift`.
@PlainData
@TurnMachine
package struct AdapterMachine: FlowHost {
    @PlainData
    package enum Owed: Sendable {
        case startJoin(StartJoin)
        case flipTimedOut(session: SessionID, ticket: SessionTicket)
        case supersedeClose(SessionID, generation: UInt64?, denial: Data?)
        /// A final frame and its close, one writer element (`frame` nil: the close behind the
        /// queued frames); refused, the detached close (#546 B3-1c PR 1 commit 5, plan #1698 §4).
        case finalClose(SessionID, generation: UInt64?, frame: Data?, FinalCloseSpec)
        /// A session the writer dropped frames of: closed by ID, detached.
        case droppedWriterClose(SessionID)
        /// A joined session's disconnect commit (#546 B3-1c PR 4, plan D1, D4): the host's cleanup
        /// of the session's end, then its task: `.disconnectEnds`, the keeper leave and
        /// `.leaveCompleted`, in that order.
        case keeperLeave(DisconnectEnd)
        /// A disconnect commit with no player (plan D4): the host's cleanup, then its task's one
        /// entry, `.disconnectEnds`; no keeper call and no lane transfer.
        case endSessionKeys(DisconnectEnd)
        /// The land's permanent end decided these disconnect callers' keys `.ended` (plan D6,
        /// R4): each caller's answer slot gets it once, in the handoff; one answered already keeps
        /// its answer.
        case disconnectsEnded([UInt64])
        /// A failed land's 4016 closes, all of them one command (#1312 M3 step 2): the host
        /// launches them in one task, which `closeSessionsForLandFailure` awaits by the ticket.
        case landFailureClose(LandFailureClosePlan)
        /// What a step of the attempt records decided, in order (#546 cut 1, 1c-2): J's and E's
        /// posts, the router's answers. Only a mail-mode land owes it.
        case attempts(AttemptCommands, undone: UndoneAdmission?)
        /// A mail-mode disconnect's commit (#546 cut 1, A2): the host's cleanup of the session's end
        /// and the ends' posts, then one task for the lines and the failed waiter.
        case mailedDetach(MailedDetach)
        /// Mail-mode disconnects whose ends' replies all came: each caller's answer, after its line.
        case disconnectsDone([DisconnectDone])
    }

    package enum Input: Sendable {
        case supersedeCloseForHarness(SessionID)
        /// Begins the lag timer's sync request for `epoch` (`AdapterFlows.lagSync`), unless one of
        /// that epoch is live: one request in flight per epoch.
        case lagSync(epoch: UInt64)
        /// The lag timer's epoch moved (it started or stopped): every lag sync ends, so a kept
        /// worker of an older epoch acts on nothing.
        case endLagSyncs
        /// Starts the lag timer (#332) unless it runs: a new epoch, which ends every lag sync, and
        /// a wake one `interval` from now on the core's clock (B2-D4).
        case lagTimerStart(interval: Duration)
        /// Stops the lag timer: a new epoch, every lag sync ended, the wake dropped (a fire
        /// already on its way included: the key's end drops it).
        case lagTimerStop
        /// The lag timer's wake: `flush` runs the pass (`.lagViewNeeded`).
        case lagWake
        /// Arms an in-turn join's flip timeout (#1625 C3): a timer of `.flipTimer(arm)` on the
        /// core's clock, at `due`. `due` is read once when its waiter starts (the core clock's now
        /// plus what is left of the join's budget), so an arm the core takes later doesn't move it.
        case armFlipTimeout(arm: UInt64, SessionID, ticket: SessionTicket, due: TurnInstant)
        /// Drops an armed flip timeout: its waiter resolved (flipped, failed or superseded).
        case cancelFlipTimeout(arm: UInt64)
        /// The flip timeout's timer: `flush` runs the timeout's chain (`.flipTimeoutDue`), which
        /// acts only while `ticket` is the session's admission and the session still joins.
        case flipTimeoutDue(arm: UInt64, SessionID, ticket: SessionTicket)
        /// Sets the optional detail on recorded sync outputs; the next plan reads it (B2-D8).
        case setSyncStreamDetail(SyncStreamRecordingDetail)
        case result(FlowSeam, Result<any FlowValue, any Error>)
        case resume(FlowInstanceID)
        case timer(FlowInstanceID, at: TurnInstant)
        /// Begins a membership item's chain (B3-1; the definition by its kind,
        /// `AdapterFlowBehavior.membershipStart(for:)`): its caller is answered once the chain's
        /// last link ran, or refused if it never got its lanes.
        case membership(MembershipItem)
        /// Begins a disconnect's chain (`AdapterFlows.disconnect`, #546 B3-1c PR 4): its caller is
        /// answered at the chain's commit (`detach`) or its refusal; a committed end's caller then
        /// waits on its answer slot until the owed work finished (plan D5).
        case disconnect(MembershipItem)
        /// A join answer's owed leave of a closed admission's entry returned (#546 B3-3d 1c-2c,
        /// §R5.5 terminal): the player's last-session clear is its completion, made by the flush
        /// in a segment that reads the player's sessions then.
        case joinAnswerLeaveCompleted(SessionID, PlayerID)
        /// A router join's budget expired with its start not yet started (#1295): the start whose
        /// item has `itemKey` ends if it is still before its commit (it leaves its queues, and its
        /// caller is refused); the command checks the end marker again at its advance.
        case endQueuedJoinStart(itemKey: UInt64)
        /// The debug freeze (#1312 M4, `AdapterMachine+Freeze.swift`): a caller's second entry,
        /// answered once span `generation` settled, or with how it ended (plan §2.2).
        case freezeAwaitSettled(generation: UInt64)
        /// The last resume's second entry: answered once span `generation`'s resume chain ended.
        case freezeAwaitResumed(generation: UInt64)
        /// The settle's result for span `generation` (its request under `.freeze`).
        case freezeSettleResult(generation: UInt64, Result<FreezeSettled, FreezeOutcome>)
        /// The auto-resume: `.freeze`'s key timer.
        case freezeAutoResume
        /// After a release, from `flush` in the release's segment: whether events are kept that
        /// only the resume delivers (`debugFreezeKeepsEventsUnsent`). Starts the resume chain.
        case freezeResumeStart(generation: UInt64, keepsEvents: Bool)
        /// The resume chain's results (plan §2.4).
        case freezeKeeperResumed(generation: UInt64)
        case freezeResumeSynced(generation: UInt64, continues: Bool)
        case freezeJoinSynced(generation: UInt64)
        /// Tests: answers once span `generation`'s resume chain ended (or at once), counting no
        /// caller's second entry.
        case freezeAwaitResumedForTesting(generation: UInt64)
        /// Tests: answers once `count` freeze callers wait on `key` (at once when they do): the
        /// event a row waits for instead of polling the waiter count.
        case freezeAwaitParkedForTesting(BarrierKey, count: Int)
        /// Tests: answers once the core has dropped `count` late settle results (a released
        /// span's settle worker that returned after its key ended).
        case freezeAwaitLateSettlesForTesting(count: Int)
        /// Sets the freeze's durations; the next admission reads them (plan §2.1, Codex M5).
        case setFreezeDurations(autoResume: Duration?, settleDeadline: Duration?)
        /// A flipped session's deferred inbound frames (#1312 M1, `AdapterMachine+Inbound.swift`):
        /// sent by the sync commit that flipped it, after its flip element was enqueued. With
        /// `runs`, its drain starts in this step (the first pop and its dispatch's request);
        /// without it (the land's output gate is closed), the frames are only held.
        case inboundDrainStart(SessionID, frames: [Data], bytes: Int, runs: Bool)
        /// A frame of a session whose queue exists, appended behind it (the ingress's step 4,
        /// which checked the bound in the segment that sent it).
        case inboundQueued(SessionID, Data)
        /// A drain's dispatch returned (`Effect.inboundDispatch`): the next pop, or the drain's end.
        case inboundDispatched(drain: UInt64)
        case actionReceived(ActionContext)
        case actionSubmitted(UInt64, ActionContext, Result<ActionSubmission, any Error>)
        case actionResult(UInt64, ActionContext, Result<InputOutcome, any Error>)
        case actionEncodingFailed(LandFailure)
        /// Tests: answers once no drain of the session has a dispatch out (`.inboundDrainEnded`).
        case awaitInboundDrainEnded(SessionID)
        /// Tests: answers once at most `atMost` drains have a dispatch out (`.inboundDrainsOut`).
        case awaitInboundDrainsOut(atMost: Int)
        /// Tests: answers once no flow is live (`.backgroundIdle`).
        case awaitIdle
        /// Tests: answers once no lag sync of `epoch` is live (`.lagSyncRetired`).
        case awaitLagSyncRetired(epoch: UInt64)
        #if DEBUG
        /// Tests: the nested-entry probe (`TransportAdapter.nestedEntryProbeForTesting`). Its step
        /// runs the behavior's probe; with `emits`, it emits `.nestedEntryProbe` for `flush`.
        case nestedEntryProbe(emits: Bool)
        #endif
    }

    package enum Effect: Sendable {
        case flow(FlowSeam, FlowCall)
        /// The debug freeze's settle for span `generation` (plan §2.3).
        case freezeSettle(generation: UInt64, settleDeadline: Duration)
        /// The resume chain's three requests (plan §2.4).
        case freezeKeeperResume(generation: UInt64)
        case freezeResumeSync(generation: UInt64, runSyncNow: Bool)
        case freezeJoinSync(generation: UInt64)
        /// A drain's dispatch of one popped frame (#1312 M1, plan §2.2): the adapter routes it
        /// after its entry check, and answers `.inboundDispatched`.
        case inboundDispatch(drain: UInt64, SessionID, Data)
        case actionSubmit(UInt64, ActionContext)
        case actionAwait(UInt64, ActionContext, Int64)
        case landFailureSubmit(LandFailure)
    }

    package enum Output {
        case actionAnswer(ActionContext, Result<InputOutcome, any Error>)
        case actionFinished
        /// A freeze span was released: `flush` samples the events it kept and starts the resume.
        case freezeReleased(generation: UInt64)
        /// The auto-resume released a span of `count` references: `flush` logs it.
        case freezeAutoResumed(count: Int)
        /// The lag timer woke: `flush` runs one pass of `epoch` with the actor's facts, as a
        /// `.lagTick` query, and answers it with `.lagTimerAfterPass` (B2-D5).
        case lagViewNeeded(epoch: UInt64)
        /// Flush the overflow report after the mail step releases its write borrow.
        case recoverEntryNotices
        /// An in-turn join's flip timeout fired: `flush` runs its chain (`runFlipTimeout`).
        case flipTimeoutDue(SessionID, ticket: SessionTicket)
        /// A join attempt's answer was taken: `flush` decides it from the actor's state and
        /// applies the decision (plan §R5.4, §R6.11).
        case decideJoinAnswer(JoinAttemptIdentity)
        /// The closed admission's last-session clear after its owed leave (`clearPlayerAfterJoinLeave`).
        case clearPlayerAfterJoinLeave(SessionID, PlayerID)
        /// A disconnect's leave completed (#546 B3-1c PR 4, plan D5): `flush` clears the player's
        /// state if no session of the player is left, before the freed lanes' next items' effects.
        case clearPlayerAfterDisconnect(SessionID, PlayerID)
        /// The keeper removed `player`'s entry of this generation (#1069): `flush` ends every
        /// session the adapter holds bound to exactly that entry and closes it with 4018.
        case retireSessionsOfEntry(PlayerID, Epoch)
        case reconcileEntries([PlayerID: Epoch], mark: Epoch)
        #if DEBUG
        /// Tests: `flush` runs the nested-entry probe inside the core's segment.
        case nestedEntryProbe
        #endif
    }

    /// The actor's synchronous questions: the lag state's writes (`AdapterMachine+Lag.swift`).
    package enum Query: Sendable {
        /// A router join's budget ran out (#1746 §5.9, 1c-0 B1): the attempt's expiry, decided in
        /// this step against the adapter's records. Carries the attempt's shared end, whose
        /// lock-protected stage and `ended` the step writes (`JoinAttemptEnd.expire()`). A step
        /// that writes this shared object is the interim until 1c, which gives the attempt's
        /// stage its one writer in the adapter's record.
        case joinBudgetExpired(SessionID, JoinAttemptEnd)
        /// The same on a mail-mode land (#546 cut 1, A5): decided from the adapter's own records.
        /// `startKey`: the attempt's, nil before its admission arrived. `admissionInFlight`: the
        /// router's attempt number, when it has called `admitJoin`.
        case mailedJoinBudgetExpired(SessionID, startKey: UInt64?, admissionInFlight: UInt64?)
        /// The host's thresholds.
        case lagPolicy(SyncLagPolicy)
        /// A session's firstSync committed: its tracking starts.
        /// `at`: as `.lagClose`'s (the sync commit's part 3 passes its own instant).
        case lagStart(SessionID, seq: UInt64, at: TurnInstant? = nil)
        /// A sync ack; `.applied(false)` when the session has no lag state.
        case lagAck(SessionID, seq: UInt64)
        /// The session's lag state ends (a disconnect, a supersede, a re-registration).
        case lagEnd(SessionID)
        /// Every session's lag state ends (teardown).
        case lagEndAll
        /// A terminal lag close; `.applied(false)` when the session has none or is closing.
        /// `at`: the instant the close is stamped with; nil reads `turn.now`. The sync commit's
        /// part 3 passes its own instant, so it reads no clock (a `TurnClock` is public, so its
        /// `now` may be a host's code; Review on #1246).
        case lagClose(SessionID, code: UInt16, at: TurnInstant? = nil)
        /// The commit's lag step.
        case lagCommit(SyncLagCommit)
        /// A timer pass's decisions for the wake of `epoch`; `ended` are the sessions it skips.
        /// `.stopped` when the timer stopped or restarted since that wake (Review on #1231): a
        /// stop's key end drops a timer, not a `.lagViewNeeded` already emitted.
        case lagTick(epoch: UInt64, ended: Set<SessionID>)
        /// After a timer pass of `epoch`: the timer, still of that epoch and running, re-arms one
        /// interval from now when `goesOn`, and lapses otherwise (a later tracking starts it).
        case lagTimerAfterPass(epoch: UInt64, goesOn: Bool, at: TurnInstant)
        /// The debug freeze's first entries and in-step reads (plan §2.2, §2.6).
        case freezeAdmit(token: String)
        case freezeResume(token: String)
        case freezeIsCurrent(generation: UInt64)
        case freezeDeferSync
        /// Clean up the old identity and stage the close in the same step.
        /// `owedKey`: the attempt whose owed router answer `denial` answers; the denial goes only
        /// when that attempt still owes it here (#546 B3-1c PR 1).
        case endSuperseded(SessionID, denial: Data?, owedKey: UInt64?, arm: UInt64?)
        /// Tests: how many callers wait on `key` (`Turn.waiterCount(on:)`).
        case waiterCountForTesting(BarrierKey)
        /// A join answer's decision takes its answer (#546 B3-3d 1c-2c, §R5.4, §R6.11): removed
        /// from the table in this query's step, `.joinAnswer(nil)` when it isn't there.
        case takeJoinAnswer(JoinAttemptIdentity)
        case joinAnswered(JoinAnswer)
        /// The session's inbound queue ends (#1312 M1): `.count` of the frames it still held.
        case inboundQueueEnd(SessionID)
        /// Every inbound queue ends (the land's teardown): `.count` of the frames they held.
        case inboundQueueEndAll
        /// A committed disconnect's first answered entry (#546 B3-1c PR 4, plan D4, D9):
        /// acknowledges its transfer; a playerless end finishes here. `.applied(false)` when the
        /// transfer is gone. (Its flip timer and awaiting actions ended in the commit's step,
        /// #1679.)
        case disconnectEnds(ticket: UInt64)
        /// A joined disconnect's keeper leave returned, whatever its outcome (plan D5): frees both
        /// `.leaving(ticket)` owners together and owes the clear when no session of the player is
        /// left. `.applied(false)`, and nothing written, for a stale or duplicate ticket.
        case leaveCompleted(ticket: UInt64, player: PlayerID)
        /// Nothing but the entry's mailbox take (#1069): the keeper's notices posted before it
        /// are stepped, and their outputs flushed, when it returns. `.done`.
        case takeMailbox
        /// One site's writes to the adapter's sessions (#546 B3-1c PR 1, plan §2.1, §2.4): the
        /// whole write of the site, in this one step, with its guards.
        /// `endingFlipTimer`: a join waiter's flip timer the same step ends (a session end that
        /// failed its join with `prepare`, so no `.cancelFlipTimeout` send takes the mailbox
        /// before the unbind, #1069 r1).
        case sessions(SessionsWrite, endingFlipTimer: UInt64?)
        /// A session's end, one step (#546 B3-1c PR 1 commit 4c): `AdapterSessions.endSession`,
        /// the join waiter's flip timer `flipArm` (while live), its inbound queue and its lag.
        case endSession(SessionID, generation: UInt64?, marksAttemptLeft: Bool, flipArm: UInt64?, entry: EntryGuard?, clearsInboundClosed: Bool,
                        failing: AttemptAdmissionFailure? = nil)
        /// The named sessions' close ends (#546 B3-1c PR 1 commit 4d): each session's
        /// `AdapterSessions.closeEnd` and its inbound queue's end. `.closeEnds`.
        case closeEnds([SessionID])
        /// The land failed and no host closed its sessions (#1312 M3 step 2), one step: every
        /// connected or joined session, the set read here, gets its close end as in `.closeEnds`,
        /// and their closes are owed as one command (none for an empty set). `.landFailed`.
        case landFailed
        /// The land's teardown, one step (#546 B3-1c PR 1 commit 4d): every ticket, the
        /// membership epoch, every lag record and inbound queue, and the failed marks of the
        /// joins in `failing`. `.count` of the inbound frames dropped. `permanent`: the adapter's
        /// land was destroyed (#546 B3-1c PR 4, plan D6): the step first ends the membership for
        /// good (`endMembershipForLand`: every outstanding disconnect decided `.ended` once, its
        /// parked flow ended, no lane granted from here on); a second one does nothing more.
        /// `landFailed`: what the output gate says. An abandoned land's teardown can come before the
        /// failure's notice (#1775).
        case teardownEnds(failing: [SessionID], permanent: Bool, landFailed: Bool)
        /// The land failed (#1763), one step at the notice, before anything waits for a
        /// disconnect: the membership ends for good (`endMembershipForLand`), so the teardown's
        /// own permanent end does nothing more. `.done`.
        case landFailedEndsMembership
        /// A terminal lag close (4010, 4011) and the session's close end, one step (#1711 r1):
        /// the lag record's close, then `AdapterSessions.closeEnd` and the inbound queue's end.
        /// `.closeEnds`, empty when the lag close didn't apply (untracked, or closing already).
        case lagCloseEnd(SessionID, code: UInt16, at: TurnInstant?)
        /// An inbound overflow's close (#546 B3-1c PR 1 commit 4d): the session's inbound closed
        /// and its queue ended, one step. `.count` of the frames dropped.
        case closeInboundQueue(SessionID)
        /// A final frame's model part (plan #1698 §4, `finalClose`): the older-connection checks, the
        /// owed answer's take, the attempt's close mark and the ended mark, then the writer
        /// element owed. `.finalFrame`.
        /// `endsInbound`: the session's inbound closes and its queue ends in the same step (an
        /// inbound overflow's close, Review N10 on #546 B3-1c PR 1 commit 5). The inbound end
        /// runs before `finalFrame`'s guards, and a refused final frame (`.finalFrame(nil)`)
        /// drops the queue's count: unreachable for the one caller, which passes no generation
        /// and no owed key. A caller that passes either returns the count in the nil case too.
        case finalClose(SessionID, generation: UInt64?, owedBy: UInt64??, frame: Data, FinalCloseSpec, endsInbound: Bool)
        /// A writer drop's model part (plan #1698 §4, `writersDropped`): each session's owed answer
        /// ended, its attempt's close mark and its ended mark, and its close owed. `.closeEnds`.
        case writersDropped([SessionID])
    }

    /// The keeper's notices (#546, plan §3.0 row c), posted in the keeper's step that inserted or
    /// removed a player's entry, or cleared them all (`KeeperEntryNoticeSink`, which the adapter
    /// installs on its keeper).
    package enum Mail: Sendable {
        case entryRemoved(PlayerID, Epoch)
        case entriesListed([PlayerID: Epoch], mark: Epoch)
        /// The keeper's reply to an attempt's join or end (#546 cut 1, 1c-2), by the request's token.
        case attemptReplied(token: UInt64, KeeperAttemptReply)
    }

    package enum Answer: Sendable {
        case done
        case applied(Bool)
        case committed(SyncLagCommitted)
        case tick(SyncLagTick)
        /// The lag timer stopped or restarted since the wake the query answers.
        case stopped
        case count(Int)
        case freezeAdmitted(FreezeAdmission)
        case freezeResumed(FreezeResumeAnswer)
        case joinAnswer(JoinAnswer?)
        case sessions(SessionsAnswer)
        case sessionEnded(SessionEndFacts?)
        case closeEnds([CloseEndFacts])
        /// The ends `.landFailed` made, and the ticket of the closes it owed (nil: none).
        case landFailed([CloseEndFacts], ticket: UInt64?)
        case finalFrame(FinalFrameFacts?)
        /// `.joinBudgetExpired`'s decision, which the host carries out after the step.
        case joinBudget(JoinExpiryDecision)
    }

    @TurnKey
    package enum Key: Hashable, Sendable {
        /// The adapter's land: ended at the adapter's end (B5).
        case land
        /// A flow instance's key.
        case flow(FlowInstanceID)
        /// The lag timer's wake: live while the timer runs.
        case lagTimer
        /// An in-turn join's flip timeout (#1625 C3), by its arm: live while it is armed. A rejoin
        /// of the session arms a new one; the old waiter's resolve drops the old.
        case flipTimer(UInt64)
        /// The debug freeze: live while a span is held. Its request is the settle; its timer is
        /// the auto-resume (plan §2.1).
        case freeze
        /// A released span's resume chain.
        case freezeResume(UInt64)
        /// The join answers' decisions (plan §R6.11, rev 7/8): started by the first join start's
        /// step, never ended while the adapter lives, so an answer taken after the membership
        /// teardown still reaches its flush.
        case joinAnswers
        /// The retires of sessions whose keeper entry was removed (#1069): started by the first
        /// removal notice's step, never ended while the adapter lives (as `.joinAnswers`), so a
        /// retire's output is never dropped for a key that isn't live.
        case entryRetires
        /// An inbound drain (#1312 M1): live from its start until the result of its last
        /// dispatch, so it always has one dispatch out.
        case inboundDrain(UInt64)
        case action(UInt64)
        case actionCompletions
    }

    /// What the machine's own barrier waits wait for (tests only).
    @TurnKey
    package enum BarrierKey: Hashable, Sendable {
        /// No flow is live.
        case backgroundIdle
        /// No lag sync of the epoch is live.
        case lagSyncRetired(UInt64)
        /// A membership item waiting for its lanes (its session's and `.membership`), parked until
        /// one is handed to it (by item ID, unique across sessions): each waiter parks on its own
        /// key, so a handoff wakes exactly one, and its gate re-checks that it owns both.
        case lane(UInt64)
        /// The callers waiting for span `generation`'s settle.
        case freezeSettled(UInt64)
        /// The callers waiting for span `generation`'s resume chain to end.
        case freezeResumed(UInt64)
        /// Tests: the callers waiting for a freeze caller to park on `.freezeSettled(g)`
        /// (`resumed` false) or `.freezeResumed(g)` (true).
        case freezeParkProbe(UInt64, resumed: Bool)
        /// Tests: the callers waiting for late settle results (`.freezeAwaitLateSettlesForTesting`).
        case freezeLateSettleProbe
        /// Tests: the callers waiting until no drain of the session (its raw ID: a `SessionID`
        /// isn't a turn key) has a dispatch out.
        case inboundDrainEnded(String)
        /// Tests: the callers waiting until at most this many drains have a dispatch out.
        case inboundDrainsOut(Int)
    }

    /// A wait's answer: `true` once its condition holds.
    package typealias Reply = Bool
    /// The machine's own waits hold nothing.
    package typealias HostWait = Int
    package typealias BarrierPayload = FlowWait<Int>
    package typealias Behavior = AdapterFlowBehavior
    /// What a worker's value act gets from the adapter (D64).
    package typealias FlowAccess = AdapterAccess

    package var flows: FlowTable<AdapterMachine> = FlowTable()
    #if DEBUG
    // Input witness only. Neither replay nor the R1 oracle encodes or compares AdapterMachine's stored fields.
    private(set) var flipCancelsForTesting: Int = 0
    #endif
    /// Each lag sync's epoch, by instance, from its begin until its worker returned: a named end
    /// (`.endLagSyncs`) drops the record at once, but the worker is out until its result or its
    /// abandonment retires the request (`flows.retiring`).
    package var lagSyncEpochs: [FlowInstanceID: UInt64] = [:]
    /// Each tracked session's lag state (#332).
    package var lag: [SessionID: SyncLagSession] = [:]
    /// The lag thresholds: the environment's unless the host sets its own.
    package var lagPolicy: SyncLagPolicy = .fromEnvironment()
    /// What the lag steps applied.
    package var lagCounts: SyncLagCounts = SyncLagCounts()
    /// The lag timer's epoch: moved by each start and stop. A lag sync carries the epoch of the
    /// pass that requested it (B2-D1).
    package var lagTimerEpoch: UInt64 = 0
    /// The running lag timer's period; nil when it doesn't run.
    package var lagTimerInterval: Duration? = nil
    /// B3-1's session lanes (plan §3.1.1): each session's owner and FIFO queue, by item ID. A
    /// lane with no owner and no waiter has no entry.
    package var sessionLanes: [SessionID: MembershipLane] = [:]
    /// The land-wide `.membership` lane a disconnect takes after its session's, held through the
    /// keeper's leave: the order of disconnects against each other across sessions. Joins left
    /// it at #546 B3-3d D1 (1c-2d): a join held in the keeper held every other session's item
    /// behind it, and the order of a player's attempts rests on the attempt fence instead. A
    /// flip timeout left it for the same reason: a held leave delayed every session's timeout.
    package var landLane: MembershipLane = MembershipLane()
    /// Each membership instance's item: a link can't name its own instance, so the begin binds
    /// the instance to its item (the ID `flowBegin` assigns next, P-B3-3). Kept until the
    /// instance's record is gone and its worker is back.
    package var membershipInstances: [FlowInstanceID: MembershipItem] = [:]
    /// The outbox of lanes an exit freed (`flowReleaseAcquired` gets no turn): drained in the
    /// epilogue of every hook that has a turn (plan §3.0 row a).
    package var freedSessionLanes: [SessionID] = []
    /// Whether an exit freed the `.membership` lane; drained with the session lanes.
    package var landLaneFreed: Bool = false
    /// The land's end for the adapter (plan D6), never cleared: its permanent end
    /// (`.teardownEnds(permanent: true)`), its failure, or, in mail mode, its abandonment. No lane is
    /// granted and no membership item but a join's start is admitted after it.
    package var membershipEnded: Bool = false
    /// Steps that latched `membershipEnded` (plan D18c's witness: one, however many deliveries).
    package var membershipEndSteps: Int = 0
    /// Failed lands' close commands owed (#1312 M3 step 2): the last one's ticket.
    package var landFailureCloses: UInt64 = 0
    /// Disconnects whose `detach` committed (plan D16's witness): a playerless end counts too.
    package var disconnectsDecided: Int = 0
    /// Each session's armed flip timer (#1625 C3), by session: the arm its `.flipTimer` key
    /// carries. A disconnect's commit ends it (#1679 `endingKeys`); every other end forgets it.
    package var flipArms: SortedMap<SessionID, UInt64> = SortedMap()
    /// Committed disconnects not yet finished, by ticket (the item's ID; plan D9).
    package var disconnectTransfers: SortedMap<UInt64, DisconnectTransfer> = SortedMap()
    /// The membership epoch: moved by each teardown. The membership flow's `.generation` for a
    /// join start (G1's intake fence): the core stamps it at the start's admission (#1266).
    package var membershipEpoch: UInt64 = 0
    /// Join answers taken and not yet decided, by attempt (#546 B3-3d 1c-2c): the mail's step
    /// records one, its decision's query removes it (§R5.4, §R6.11).
    package var joinAnswers: [JoinAttemptIdentity: JoinAnswer] = [:]

    /// Flipped sessions' deferred inbound frames (#1312 M1, `AdapterMachine+Inbound.swift`).
    /// The adapter's sessions: membership as the one copy (#546 B3-1c PR 1).
    package var sessions: AdapterSessions = AdapterSessions()
    package var inboundQueues: [SessionID: InboundQueue] = [:]
    /// The last inbound drain ID the machine assigned.
    package var nextInboundDrain: UInt64 = 0
    /// Each running drain's session, from its start until its last dispatch's result: a drain
    /// always has one dispatch out while it is here.
    package var inboundDrainsOut: [UInt64: SessionID] = [:]
    /// Appends (`.inboundQueued`) that found no queue: none is expected, since the ingress reads
    /// the queue in the segment that sends the append. Counted, never routed (tests read it).
    package var inboundQueuedWithoutQueue: Int = 0

    package var actions: [UInt64: ActionInstance] = [:]
    package var actionsBySession: [SessionID: Set<UInt64>] = [:]
    package var nextActionID: UInt64 = 0

    /// The debug freeze (#1312 M4, `AdapterMachine+Freeze.swift`): the held span, if any.
    package var freeze: AdapterFreeze? = nil
    /// Bumped by each span's first admission; never reset.
    package var freezeGeneration: UInt64 = 0
    /// Each released span someone still needs, by generation (plan rev 1.1).
    package var freezeEnded: [UInt64: FreezeEnded] = [:]
    /// The freeze's durations: the next admission reads them (Codex M5).
    package var freezeAutoResumeTimeout: Duration = DebugFreezeDefaults.autoResumeTimeout()
    package var freezeSettleDeadline: Duration = .seconds(10)
    /// How many late settle results the core has dropped (a released span's worker returned
    /// after its key ended): what a row waits for before it reads the newer span.
    package var freezeLateSettles: Int = 0

    /// The last membership item ID the machine assigned (#1266 intake).
    package var nextMembershipItemID: UInt64 = 0
    /// #1295: join starts a budget's expiry ended before their commit, and those it found past
    /// their commit and kept (their body's `isEnded` check refuses them).
    package var joinStartsEndedByExpiry: Int = 0
    package var joinStartEndsKeptAfterCommit: Int = 0

    /// #1266: a membership, disconnect or registration input names the definition it begins, so the core
    /// stamps it at admission. The same choice as `beginMembership`'s
    /// (`AdapterFlowBehavior.membershipStartIndex`).
    package func flowBeginTarget(for input: Input) -> (definition: Int, value: any FlowValue)? {
        switch input {
        case .membership(let item), .disconnect(let item):
            (AdapterFlowBehavior.membershipStartIndex(for: item), item)
        default:
            nil
        }
    }
    /// The optional detail on recorded sync outputs: the environment's unless the host sets its
    /// own. Each plan reads it once and its commit records with the plan's copy (B2-D8).
    package var syncStreamDetail: SyncStreamRecordingDetail = .fromEnvironment()

    package init() {}

    package func inputPolicy(for input: Input) -> InputPolicy<Key> {
        switch input {
        case .actionReceived, .awaitIdle, .awaitLagSyncRetired, .membership, .disconnect, .awaitInboundDrainEnded, .awaitInboundDrainsOut,
             .freezeAwaitSettled, .freezeAwaitResumed, .freezeAwaitResumedForTesting, .freezeAwaitParkedForTesting, .freezeAwaitLateSettlesForTesting: .normal(waitsFor: nil, belongsTo: nil)
        default: .control
        }
    }

    package mutating func handle(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
        checkLanesDrained()
        switch input {
        case .supersedeCloseForHarness(let session):
            turn.owe(.supersedeClose(session, generation: nil, denial: nil))
        case .lagSync(let epoch):
            // A request of an older epoch (stopped or restarted since it was queued) begins
            // nothing, as the tick and the after-pass ignore one (Review on #1236).
            if epoch == lagTimerEpoch, !lagSyncLive(epoch: epoch) {
                if let begun = flowBegin(turn.behavior.lagSyncStart, value: epoch, &turn).begun {
                    lagSyncEpochs[begun] = epoch
                }
                pruneLagSyncEpochs()
            }
        case .endLagSyncs:
            endLagSyncs(&turn)
        case .lagTimerStart(let interval):
            if lagTimerInterval == nil {
                lagTimerEpoch += 1
                endLagSyncs(&turn)
                turn.start(.lagTimer)
                lagTimerInterval = interval
                turn.timer(at: turn.now + interval, for: .lagTimer, .lagWake)
            }
        case .setSyncStreamDetail(let detail):
            syncStreamDetail = detail
        case .lagTimerStop:
            lagTimerEpoch += 1
            endLagSyncs(&turn)
            turn.end(.lagTimer)
            lagTimerInterval = nil
        case .lagWake:
            if lagTimerInterval != nil { turn.emit(.lagViewNeeded(epoch: lagTimerEpoch), for: .lagTimer) }
        case let .armFlipTimeout(arm, session, ticket, due):
            flipArms[session] = arm
            _ = turn.start(.flipTimer(arm))
            turn.timer(at: due, for: .flipTimer(arm), .flipTimeoutDue(arm: arm, session, ticket: ticket))
        case .cancelFlipTimeout(let arm):
            #if DEBUG
            flipCancelsForTesting += 1
            #endif
            if turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }
            forgetFlipArm(arm)
        case let .flipTimeoutDue(arm, session, ticket):
            turn.emit(.flipTimeoutDue(session, ticket: ticket), for: .flipTimer(arm))
            turn.end(.flipTimer(arm))
            forgetFlipArm(arm)
        case .result, .resume, .timer:
            flowRoute(input, &turn)
        case .membership(let item), .disconnect(let item):
            beginMembership(item, &turn)
        case let .joinAnswerLeaveCompleted(session, player):
            if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
            turn.emit(.clearPlayerAfterJoinLeave(session, player), for: .joinAnswers)
        case .endQueuedJoinStart(let key):
            endQueuedJoinStart(itemKey: key, &turn)
        case .freezeAwaitSettled, .freezeAwaitResumed, .freezeSettleResult, .freezeAutoResume, .freezeResumeStart,
             .freezeKeeperResumed, .freezeResumeSynced, .freezeJoinSynced, .setFreezeDurations, .freezeAwaitResumedForTesting, .freezeAwaitParkedForTesting,
             .freezeAwaitLateSettlesForTesting:
            handleFreeze(input, &turn)
        case .actionReceived, .actionSubmitted, .actionResult, .actionEncodingFailed:
            handleActions(input, &turn)
        case .inboundDrainStart, .inboundQueued, .inboundDispatched, .awaitInboundDrainEnded, .awaitInboundDrainsOut:
            handleInbound(input, &turn)
        case .awaitIdle:
            park(on: .backgroundIdle, &turn)
        case .awaitLagSyncRetired(let epoch):
            park(on: .lagSyncRetired(epoch), &turn)
        #if DEBUG
        case .nestedEntryProbe(let emits):
            if emits {
                turn.start(.land)
                turn.emit(.nestedEntryProbe, for: .land)
            } else {
                turn.behavior.runNestedEntryProbe()
            }
        #endif
        }
        drainLanes(&turn)
        releaseSettledWaits(&turn)
    }

    /// Ends every lag sync, so a kept worker of an older epoch acts on nothing.
    private mutating func endLagSyncs(_ turn: inout Turn<AdapterMachine>) {
        flowEnd(where: { _, name in name == AdapterFlows.lagSync }, &turn)
    }

    /// After a timer pass (`.lagTimerAfterPass`): re-arms or lapses the timer of `epoch`.
    /// `endedAt` is the pass's end, sampled after it ran: the next wake is one interval after it
    /// (fixed delay), not after the wake's segment sample.
    private mutating func afterLagPass(epoch: UInt64, goesOn: Bool, endedAt: TurnInstant, _ turn: inout Turn<AdapterMachine>) {
        guard epoch == lagTimerEpoch, let interval = lagTimerInterval else { return }
        if goesOn {
            turn.timer(at: endedAt + interval, for: .lagTimer, .lagWake)
        } else {
            turn.end(.lagTimer)
            lagTimerInterval = nil
        }
    }

    /// Whether the lag timer runs.
    var lagTimerRuns: Bool { lagTimerInterval != nil }

    /// Whether a flow is live or an ended flow's worker is still out.
    var hasBackgroundWork: Bool {
        flows.records.keys.contains { membershipInstances[$0] == nil } // unordered: count-contains
            || flows.retiring.values.contains { membershipInstances[$0.instance] == nil } // unordered: count-contains
    }

    /// The epochs of the lag syncs that are live or whose ended worker is still out.
    func liveLagSyncEpochs() -> Set<UInt64> {
        Set(lagSyncEpochs.values) // unordered: into-set-or-dict
    }

    /// Whether a lag sync of `epoch` is live, or ended with its worker still out.
    func lagSyncLive(epoch: UInt64) -> Bool {
        lagSyncEpochs.values.contains(epoch) // unordered: count-contains
    }

    /// Drops the epochs of lag syncs that are neither live nor retiring.
    private mutating func pruneLagSyncEpochs() {
        guard !lagSyncEpochs.isEmpty else { return }
        let retiring = Set(flows.retiring.values.map(\.instance)) // unordered: into-set-or-dict
        lagSyncEpochs = lagSyncEpochs.filter { flows.records[$0.key] != nil || retiring.contains($0.key) } // unordered: into-set-or-dict
    }

    /// Whether the condition `key` waits for holds, given what is live now.
    private static func settled(_ key: BarrierKey, idle: Bool, liveEpochs: Set<UInt64>) -> Bool {
        switch key {
        case .backgroundIdle: idle
        case .lagSyncRetired(let epoch): !liveEpochs.contains(epoch)
        // A lane's waiter is released only by its handoff (`drainLanes`); a freeze waiter only
        // by the freeze's own steps.
        // An inbound barrier is released by `releaseSettledWaits`, which reads the model.
        case .lane, .freezeSettled, .freezeResumed, .freezeParkProbe, .freezeLateSettleProbe,
             .inboundDrainEnded, .inboundDrainsOut: false
        }
    }

    /// The caller waits on `key`, or is answered now when its condition already holds.
    private mutating func park(on key: BarrierKey, _ turn: inout Turn<AdapterMachine>) {
        guard let caller = turn.input else { return }
        pruneLagSyncEpochs()
        if Self.settled(key, idle: !hasBackgroundWork, liveEpochs: liveLagSyncEpochs()) {
            turn.reply(to: caller, .success(true))
            return
        }
        switch turn.wait(caller, on: key, holding: .host(0)) {
        case .waiting: break
        case .refused, .expired: turn.reply(to: caller, .failure(CancellationError()))
        }
    }

    /// After every step: the waits whose condition now holds are released and answered.
    mutating func releaseSettledWaits(_ turn: inout Turn<AdapterMachine>) {
        pruneLagSyncEpochs()
        let idle = !hasBackgroundWork
        let liveEpochs = liveLagSyncEpochs()
        let drainsOut = inboundDrainsOut
        let settled = flowHostRelease(where: { key in
            Self.settled(key, idle: idle, liveEpochs: liveEpochs) || Self.inboundSettled(key, drainsOut: drainsOut)
        }, &turn)
        for wait in settled where wait.payload.host != nil {
            turn.reply(to: wait.caller, .success(true))
        }
    }

    /// A session's close end and its inbound queue's, whose dropped frames the facts carry.
    private mutating func endForClose(_ session: SessionID, _ turn: inout Turn<AdapterMachine>) -> CloseEndFacts {
        var facts = sessions.closeEnd(session)
        endClosedAttempt(session, facts.cancelKey, &turn)
        facts.inboundDropped = endInboundQueue(session)
        return facts
    }

    package mutating func answer(_ query: Query, _ turn: inout Turn<AdapterMachine>) -> Answer {
        checkLanesDrained()
        switch query {
        case let .joinBudgetExpired(session, end):
            return .joinBudget(joinBudgetExpired(session, end, &turn))
        case let .mailedJoinBudgetExpired(session, startKey, admission):
            return .joinBudget(mailedJoinBudgetExpired(session, startKey: startKey, admissionInFlight: admission, &turn))
        case let .endSuperseded(session, prebuiltDenial, owedKey, arm):
            // The supersede's whole end, one step (#546 B3-1c PR 1 commit 4c): the unbind, the
            // session's own state and its owed answer (`AdapterSessions.endSession`), its flip
            // timer, inbound queue, lag and actions, and the close command. The denial goes
            // only when the attempt `owedKey` still owed the answer here.
            // Another owner ended it first (a removal stepped at this query's take, row D-mail):
            // nothing to end, no second denial or close.
            guard sessions.players[session] != nil,
                  var facts = sessions.endSession(session, generation: nil, marksAttemptLeft: false, clearsInboundClosed: false,
                                                      failing: .superseded) else { return .sessionEnded(nil) }
            let denial = owedKey != nil && facts.owedKey == owedKey ? prebuiltDenial : nil
            if let arm, turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }
            if let arm { forgetFlipArm(arm) }
            facts.inboundDropped = endInboundQueue(session)
            lag.removeValue(forKey: session)
            facts.actionsEnded = endActions(session, &turn)
            endRemovedEntry(session, facts, .superseded, &turn)
            turn.owe(.supersedeClose(session, generation: facts.closeGeneration, denial: denial))
            return .sessionEnded(facts)
        case .waiterCountForTesting(let key):
            return .count(turn.waiterCount(on: key))
        case .joinAnswered(let answer):
            let identity = answer.identity
            let session = identity.sessionID
            let start = sessions.joinStarts.removeValue(forKey: identity.key)
            if case .staleRefused = answer.ended,
               let start, let number = start.joinAttempt,
               sessions.joinAttempts[session]?.startKey == identity.key,
               sessions.memberJoinAttempts[session] == number {
                sessions.memberJoinAttempts[session] = start.priorMemberAttempt
            }
            // The decision must stay in this flush. Its session queries take no new mail.
            joinAnswers[identity] = answer
            if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
            turn.emit(.decideJoinAnswer(identity), for: .joinAnswers)
            return .done
        case .takeJoinAnswer(let identity):
            return .joinAnswer(joinAnswers.removeValue(forKey: identity))
        case .inboundQueueEnd(let sessionID):
            return .count(endInboundQueue(sessionID))
        case .inboundQueueEndAll:
            return .count(endAllInboundQueues())
        case .closeEnds(let named):
            return .closeEnds(named.map { endForClose($0, &turn) })
        case .landFailed:
            let targets = Set(sessions.clients.keys).union(sessions.players.keys).sorted { $0.rawValue < $1.rawValue }
            let ends = targets.map { endForClose($0, &turn) }
            guard !ends.isEmpty else { return .landFailed([], ticket: nil) }
            landFailureCloses += 1
            turn.owe(.landFailureClose(LandFailureClosePlan(
                ticket: landFailureCloses,
                closes: ends.map { LandFailureClosePlan.Close(session: $0.session, generation: $0.generation) })))
            return .landFailed(ends, ticket: landFailureCloses)
        case let .finalClose(s, generation, owedBy, frame, spec, endsInbound):
            var dropped = 0
            if endsInbound {
                _ = sessions.apply(.closeInbound(s))
                dropped = endInboundQueue(s)
            }
            guard var facts = sessions.finalFrame(s, generation: generation, owedBy: owedBy) else { return .finalFrame(nil) }
            facts.inboundDropped = dropped
            endClosedAttempt(s, facts.cancelKey, &turn)
            turn.owe(.finalClose(s, generation: facts.generation, frame: facts.wasEnded ? nil : frame, spec))
            return .finalFrame(facts)
        case .writersDropped(let dropped):
            return .closeEnds(dropped.map { s in
                let facts = sessions.writerDropEnd(s)
                endClosedAttempt(s, facts.cancelKey, &turn)
                turn.owe(.droppedWriterClose(s))
                return facts
            })
        case let .lagCloseEnd(s, code, at):
            guard case .applied(true) = answerLag(.lagClose(s, code: code, at: at), &turn) else { return .closeEnds([]) }
            return .closeEnds([endForClose(s, &turn)])
        case .closeInboundQueue(let s):
            _ = sessions.apply(.closeInbound(s))
            return .count(endInboundQueue(s))
        case .landFailedEndsMembership:
            endMembershipForLand(&turn)
            // From here nothing waits for that keeper, a join in flight included (O5).
            endAttemptsForLand(failed: true, &turn)
            drainLanes(&turn)
            releaseSettledWaits(&turn)
            return .done
        case let .teardownEnds(failing, permanent, landFailed):
            // In mail mode the abandoned form too: its keeper hangs, so no reply will come for a
            // disconnect that waits for one.
            if permanent || sessions.mailMembership { endMembershipForLand(&turn) }
            // Both forms, before the tickets go: every attempt in flight is answered here.
            endAttemptsForLand(failed: landFailed, &turn)
            _ = sessions.apply(.endAllTickets)
            endMembershipEpoch(&turn)
            lag.removeAll()
            let dropped = endAllInboundQueues()
            _ = sessions.apply(.markJoinsFailed(failing, .landClosed))
            // The epoch's end (G1) frees lanes, handed off here: this step runs the epilogue the
            // teardown's former input step ran.
            drainLanes(&turn)
            releaseSettledWaits(&turn)
            return .count(dropped)
        case let .endSession(s, generation, marks, arm, entry, clearsInboundClosed, failing):
            guard var facts = sessions.endSession(s, generation: generation, marksAttemptLeft: marks,
                                                  entry: entry, clearsInboundClosed: clearsInboundClosed, failing: failing) else { return .sessionEnded(nil) }
            if let arm, turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }
            if let arm { forgetFlipArm(arm) }
            facts.inboundDropped = endInboundQueue(s)
            lag.removeValue(forKey: s)
            // The session's actions end in this step too (#1711 r1 MF1), as `.endSuperseded`'s:
            // no second entry after the step.
            facts.actionsEnded = endActions(s, &turn)
            // Guarded by an entry: the host removed the player.
            if entry != nil { endRemovedEntry(s, facts, .removedByHost, &turn) }
            return .sessionEnded(facts)
        case let .sessions(write, arm):
            if let arm, turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }
            if let arm { forgetFlipArm(arm) }
            return .sessions(sessions.apply(write))
        case .takeMailbox:
            return .done
        case .disconnectEnds(let ticket):
            return disconnectEnds(ticket: ticket)
        case let .leaveCompleted(ticket, player):
            return leaveCompleted(ticket: ticket, player: player, &turn)
        case .lagTick(let epoch, _) where epoch != lagTimerEpoch:
            return .stopped
        case .lagTimerAfterPass(let epoch, let goesOn, let at):
            afterLagPass(epoch: epoch, goesOn: goesOn, endedAt: at, &turn)
            return .done
        case .freezeAdmit, .freezeResume, .freezeIsCurrent, .freezeDeferSync:
            return answerFreeze(query, &turn)
        default:
            break
        }
        // The lag steps read the core's clock (B2-D6), so a recorded query replays with its step's.
        return answerLag(query, &turn)
    }

    /// Recover on the mail's live key before its retirement or decision, even during teardown.
    package mutating func handleMail(_ mail: Mail, _ turn: inout MailTurn<AdapterMachine>) {
        switch mail {
        case .entriesListed(let entries, let mark):
            if !turn.isLive(.entryRetires) { _ = turn.start(.entryRetires) }
            turn.emit(.recoverEntryNotices, for: .entryRetires)
            turn.emit(.reconcileEntries(entries, mark: mark), for: .entryRetires)
        case .entryRemoved(let player, let generation):
            // Every removal, whoever made it: the flush finds no session when the adapter's own
            // leave, disconnect or supersede unbound it first (idempotent by generation).
            if !turn.isLive(.entryRetires) { _ = turn.start(.entryRetires) }
            turn.emit(.recoverEntryNotices, for: .entryRetires)
            turn.emit(.retireSessionsOfEntry(player, generation), for: .entryRetires)
        case .attemptReplied(let token, let reply):
            attemptReplied(token, reply, &turn)
        }
    }

    package mutating func handleAbandoned(_ request: RequestID, _ why: Abandonment, _ turn: inout Turn<AdapterMachine>) {
        checkLanesDrained()
        _ = flowAbandoned(request, why, &turn)
        drainLanes(&turn)
        releaseSettledWaits(&turn)
    }

    package mutating func handleLateResult(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
        checkLanesDrained()
        if case .freezeSettleResult = input { noteLateFreezeSettle(&turn) }
        if case .actionResult = input { turn.emit(.actionFinished, for: .actionCompletions) }
        retireLateInboundDispatch(input)
        flowRouteLate(input)
        drainLanes(&turn)
        // An ended flow's worker returned: the waits that counted it may be settled now.
        releaseSettledWaits(&turn)
    }

    package mutating func handleWaitEnded(_ ended: ReleasedWait<AdapterMachine>, _ why: WaitEnd, _ turn: inout Turn<AdapterMachine>) {
        checkLanesDrained()
        if flowWaitEnded(ended, why, &turn) {
            drainLanes(&turn)
            return
        }
        if let error = why.error { turn.reply(to: ended.caller, .failure(error)) }
        drainLanes(&turn)
    }

    package static func flowDefinitions(_ behavior: AdapterFlowBehavior) -> [FlowDefinition<AdapterMachine>] {
        behavior.definitions
    }
    package static func flowKey(_ instance: FlowInstanceID) -> Key { .flow(instance) }
    package static func flowResumeInput(_ instance: FlowInstanceID) -> Input { .resume(instance) }
    package static func flowTimerInput(_ instance: FlowInstanceID, at: TurnInstant) -> Input { .timer(instance, at: at) }
    package static func flowEvent(of input: Input) -> FlowEvent? {
        switch input {
        case let .resume(id): .resume(id)
        case let .timer(id, at): .timer(id, at: at)
        case let .result(seam, result): .result(seam, result)
        default: nil
        }
    }
    package static func flowEffect(_ seam: FlowSeam, _ call: FlowCall) -> Effect { .flow(seam, call) }
    /// The background syncs are triggers; a membership item's caller is answered `true` once its
    /// body ran (its exits refuse it instead).
    package static func flowReply(_ value: any FlowValue) -> Bool { true }
    package func flowIsDraining(_: AdapterFlowBehavior) -> Bool { false }
    package func flowFinalCheck(_: AdapterFlowBehavior) -> String? { nil }
    package func flowCallerFlag(_: InputID, _: AdapterFlowBehavior) -> Bool { false }
    package mutating func flowReleaseAcquired(_ hold: String, of instance: FlowInstanceID, call: any FlowValue) {
        // The begin's value is the item (#1266): no table lookup, so an exit in the begin's own
        // step, before the host could bind the instance, still frees its lane.
        guard let item = call as? MembershipItem else {
            assertionFailure("AdapterMachine: only a membership item's flow acquires a lane, got \(type(of: call))")
            return
        }
        releaseMembershipLane(hold, of: item)
    }
    package mutating func flowAppendInputTurn(_: UInt64) {}
    package mutating func flowTakePendingInputTurns() -> [UInt64] { [] }
}

extension AdapterMachine {
    /// The land's end for the attempts in flight (`AdapterSessions.endAttemptsForLand`), with the
    /// flip timers of the waiters it failed.
    mutating func endAttemptsForLand(failed: Bool, _ turn: inout Turn<AdapterMachine>) {
        let ended = sessions.endAttemptsForLand(failed: failed)
        for flip in ended.failedFlips {
            if let arm = flipArms.removeValue(forKey: flip.session), turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }
        }
        if !ended.effects.isEmpty || !ended.failedFlips.isEmpty { turn.owe(.attempts(ended, undone: nil)) }
    }

    /// The step of the keeper's reply to an attempt's message (#546 cut 1, 1c-2): the ledger's
    /// answer, the undo of an admission that isn't bound, and, at an end's reply, the clear of a
    /// player with no session left. Everything it reads is in the model.
    mutating func attemptReplied(_ token: UInt64, _ reply: KeeperAttemptReply, _ turn: inout MailTurn<AdapterMachine>) {
        let leaver = sessions.attempts.entryGone(by: reply, to: token)
        let (commands, attempt, undo) = sessions.attemptReplied(token, reply)
        var undone: UndoneAdmission?
        if let (session, plain) = attempt {
            if undo != .none, let arm = flipArms.removeValue(forKey: session), turn.isLive(.flipTimer(arm)) { turn.end(.flipTimer(arm)) }
            switch undo {
            case .none: break
            case .unbind:
                let before = sessions.membershipFacts(session)
                sessions.unbindAdmission(session, plain)
                let dropped = endInboundQueue(session)
                lag.removeValue(forKey: session)
                undone = UndoneAdmission(session: session, startKey: plain.startKey, undo: undo, facts: before, inboundDropped: dropped)
            case .wholeSession:
                var facts = sessions.endSession(session, generation: nil, marksAttemptLeft: false, clearsInboundClosed: true)
                facts?.inboundDropped = endInboundQueue(session)
                lag.removeValue(forKey: session)
                let actions = retireActionsForDisconnect(session)
                for key in actions.keys where turn.isLive(key) { turn.end(key) }
                facts?.actionsEnded = actions.ended
                undone = UndoneAdmission(session: session, startKey: plain.startKey, undo: undo, facts: facts, inboundDropped: 0)
            }
            _ = sessions.apply(.dropJoinAttempt(session))
            _ = sessions.apply(.releaseSlotIfUnused(plain.requestedPlayer, endingAttemptOf: nil))
        }
        if !commands.effects.isEmpty || undone != nil { turn.owe(.attempts(commands, undone: undone)) }
        settleDisconnects(token, reply, &turn)
        // The entry is gone: when no session of the player is left now, the player's state goes too,
        // as after a disconnect's leave. After a takeover the newer session is there, and keeps it.
        if let (session, player) = leaver, sessions.sessionIDs(for: player).isEmpty {
            if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
            turn.emit(.clearPlayerAfterJoinLeave(session, player), for: .joinAnswers)
        }
    }
}

// The adapter is the issuer of an attempt's two conversations (#546 cut 1, 1c-2): the keeper's
// replies come back as its mail, each with the token of the request it answers (#1767).
extension AdapterMachine.Mail: RepliesTo {
    package init(reply: KeeperAttemptReply, for token: UInt64) {
        self = .attemptReplied(token: token, reply)
    }
}
