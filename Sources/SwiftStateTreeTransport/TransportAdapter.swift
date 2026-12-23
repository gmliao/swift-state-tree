import Foundation
import Synchronization
import SwiftStateTree
import SwiftStateTreeMessagePack
import Logging
import SwiftStateTurns

/// Where a `TransportAdapter` awaits its test hold hook (`installHolds`).
enum TransportAdapterHoldPoint: Hashable, Sendable {
    /// An in-turn join (#69) after `keeper.joinReportingAdmission` returned with its admission,
    /// before the session is registered with the transport: admitted, its OnJoin may be
    /// consumed, but it can't flip yet. Taken only when the join completes in the turn.
    case keeperJoinReturned
    /// An in-turn join registered with the transport, before it asks the keeper for its sync
    /// turn (`requestJoinSyncTurn`), which can flip it (#555): registered, not yet flipped.
    case joinSyncRequested
    /// `admitJoin` on entry, before the join is queued on the membership queue (#97).
    case admitJoinEntry
    /// `admitJoin` with the keeper's outcome in hand, before the join's end is queued on the
    /// membership queue (#1097, I1): the join inserted or failed, and the adapter hasn't acted.
    case keeperJoinOutcome
    /// `admitJoin`'s completion, after the keeper's outcome arrived and before the adapter marks
    /// it returned (#546 B3-3d 1c, r29f): the join admitted (or refused), its outcome not yet
    /// published to the attempt.
    case keeperJoinOutcomeBeforeReturn
    /// The owed command with its answer in hand, before its answered query (#546 B3-3d 1c-2c,
    /// §R16.4.7). The answer's decision runs after the post.
    case joinAnswerStep
    /// A join answer's owed leave by generation (#546 B3-3d 1c-2c), before its keeper call: the
    /// entry the answer leaves is still the keeper's.
    case joinAnswerOwedLeave
    /// A join answer's owed last-session clear (#546 B3-3d 1c-2e), before its completion input
    /// (`.joinAnswerLeaveCompleted`) is sent: a closed admission's or cell 7's clear, after its
    /// leave.
    case joinAnswerLeaveCompleted
    /// The debug freeze (#1312 M4): a `debugFreeze()` caller between its admission and its
    /// wait entry, so a test runs the settle's result (or a release) between them.
    case freezeBetweenEntries
    /// The last `debugResume` between its release and its wait entry.
    case resumeBetweenEntries
    /// The resume chain's keeper resume, before it calls the keeper.
    case freezeKeeperResume
    /// A pending action's answer after the keeper returns and before the worker files it.
    case actionResponse
    /// A failure found outside a keeper turn (an answer or an event that didn't encode, a
    /// joiner's first sync that failed), after the output gate closed and the failure was noted
    /// on the keeper, before it is submitted (`submitNotedFailure`, #701, #704).
    case failureSubmit
    /// The land failure's close of every session (`closeSessionsForLandFailure`), before it
    /// ends them: a frame that arrives while it waits here reaches the adapter's intake, and one
    /// that arrives after it is dropped there as the closed session's (#1610).
    case landFailureClose
    /// An in-turn freeze settle after its writer wait, before its keeper turn
    /// (`LandKeeper.settleTurn`): a release, refreeze, shutdown or expiry here is caught by the
    /// turn's fence (#546 L2d-1).
    case settleBeforeCommit
    /// An in-turn freeze settle after its keeper turn committed, before it checks its ticket
    /// and publishes: work that arrives here comes after the settle's copy (#546 L2b).
    case settleBeforePublish
    /// An in-turn resume after its deferred sync's request returned, before it checks for a
    /// refreeze and decides on the join-sync request (#546 L2b).
    case resumeAfterSync
    /// A flipped session's deferred-inbound drain, in its dispatch's effect after the core
    /// popped the frame, before the dispatch's entry check (#69; #1312 M1, row m2).
    case inboundDrainDispatch
    /// A flipped session's deferred-inbound drain, after a frame's dispatch returned and before
    /// its result steps the next pop (#1033).
    case inboundDrainDispatched
    /// A decoded inbound frame in `dispatchInbound`, after it read the sender's membership stamp
    /// and before the routing table's call (#1039): the first point of the window in which the
    /// sender can leave and join again before its frame is handled.
    case inboundRouteCall
    /// A routed player message (an action or a client event) at `handlePlayerMessage`'s entry,
    /// before it looks its sender up: after the routing table's call returned to the adapter
    /// (#1039), the last point of that window.
    case playerMessageRouted
    /// A client event whose handling threw, after `handleClientEvent`'s await and before the
    /// error reply is checked against the event's membership and enqueued (#1039).
    case clientEventErrorReply
    /// The sync the lag timer requested (#332), before its `syncNow()`.
    case syncLagTimerSync
    /// A terminal lag close's Task (#332), before it asks the transport to close.
    case syncLagClose
    /// A terminal lag close's Task (#332), after the transport's close returned.
    case syncLagClosed
    /// Worker entry after the session lane grant and before the ledger read.
    case joinStartEntry
    /// A successful bind has handed off its follow-up work.
    case joinFollowUpStarted
    /// A disconnect's owed task, before its first answered entry (`.disconnectEnds`, #546 B3-1c
    /// PR 4): the commit has prepared the join waiter's failure, and the land's permanent end
    /// can take the transfer in between.
    case disconnectEndsEntry
    /// A mail-mode adapter's held join-reply wake (DEBUG, `installJoinReplyWakeHolds`), after its
    /// answer holds and before it takes the mail: a row that checks no later answer hold was
    /// passed waits for this first.
    case joinReplyWakeEnded
}

/// The session policy applied at admission (#531).
package enum SessionPerPlayerPolicy: Sendable, Equatable {
    /// Newest wins: a newer session of the player replaces the older ones, which are logged out
    /// (superseded and closed), as in typical games.
    case replaceOld
}

/// `TransportAdapter.syncLagAckDiagnostics()`: a snapshot of one adapter's sync-lag ack state.
@_spi(Diagnostics) public struct SyncLagAckDiagnostics: Sendable, Equatable {
    /// Acks this adapter received and dropped since it was created: the session has ended, or it
    /// has no lag state (still joining, its firstSync not committed yet, or closing), or sync-lag
    /// tracking is off (no sync sequence). The last is counted only for an ack a router forwards:
    /// with tracking off, the adapter doesn't read its own inbound frames as acks. An ack is
    /// either form (`SyncAckFrame.parse`), whatever the session's message encoding. Not counted:
    /// an ack a router drops before it reaches the adapter (its session isn't bound to a live
    /// instance), and a frame that doesn't parse as an ack (it isn't one).
    public let droppedAcks: Int
    /// Tracked sessions with at least one committed state frame not yet acked, now.
    public let sessionsWithUnackedFrames: Int
}

/// Adapts Transport events to LandKeeper calls.
package actor TransportAdapter: TransportDelegate, DomainMember {
    package nonisolated let domain: TurnDomain

    private let keeper: any AdapterKeeperPort

    /// The adapter's turn core (#546 B1, `TransportAdapter+TurnActor.swift`). Its machine is empty
    /// until B2, so nothing steps it yet. It runs on the keeper's executor (`unownedExecutor`), and
    /// its limits are the keeper core's (`LiveLandTurns`).
    package let core: TurnCore<AdapterMachine>
    /// The core's mailbox, for the keeper's entry notices (#546 row c, `post`).
    package nonisolated let mailbox: TurnMailbox<AdapterMachine.Mail>?
    /// The keeper's entry notices' sink (#546 row c; Review on #1269), held by the machine's
    /// behavior (its core recovers it from an overflow when it takes its mailbox). Installed at
    /// init into an empty slot and when the keeper attaches this adapter.
    package nonisolated var entryNoticeSink: KeeperEntryNoticeSink { flowBehavior.entryNoticeSink }
    /// Tests: where the deliver parks the keeper's entry notices while held (#1069,
    /// `holdEntryNoticesForTesting`). In every build, as the adapter's hold points are
    /// (`installHolds`): a row's hold works in the release run too; unheld, the deliver's check
    /// is one lock read.
    nonisolated let entryNoticePark = EntryNoticePark()

    /// Tests (#1069): parks this adapter's entry notices from now until the hold's `release()`
    /// (`EntryNoticePark`).
    nonisolated func holdEntryNoticesForTesting() -> EntryNoticeHold {
        entryNoticePark.hold()
        return EntryNoticeHold(park: entryNoticePark, sink: entryNoticeSink)
    }
    /// The core's clock (`init(clock:)`), which the lag decisions read (B2-D6): the machine's lag
    /// steps read it as `turn.now`, and the plan's classification here.
    private let coreClock: any TurnClock
    /// The core's behavior: the adapter's flows (B2-1, `TransportAdapter+Flows.swift`).
    let flowBehavior: AdapterFlowBehavior

    /// How this adapter plans its syncs, for the record header (`ReevaluationSyncConfig`).
    public nonisolated var syncConfigForRecord: ReevaluationSyncConfig {
        ReevaluationSyncConfig(
            mergedBroadcastFrame: useStateUpdateWithEvents,
            fullSnapshot: syncStrategy == .fullSnapshot
        )
    }

    /// The encoding of the payload bytes a record of this adapter's land keeps, for the record
    /// header (`ReevaluationRecordMetadata.payloadEncoding`, #700 K1a): `messagepack` when the
    /// codec's frames are MessagePack, whose payloads decode through the MessagePack decoder, and
    /// `json` otherwise (`json` and `opcodeJsonArray` frames carry JSON payloads).
    public nonisolated var payloadEncodingForRecord: RecordPayloadEncoding {
        codec.encoding == .messagepack ? .messagepack : .json
    }

    /// Whether `keeper` is this adapter's keeper (identity).
    nonisolated func isAttached(to keeper: AnyObject) -> Bool {
        keeper === self.keeper
    }

    /// Tests only: runs `body` as a job on this adapter's executor.
    func runIsolatedForTesting(_ body: @Sendable () -> Void) {
        body()
    }

    /// One-shot test seam inside the keeper's step on the shared executor.
    var beforeSyncPhaseForHarness: (@Sendable (isolated TransportAdapter) -> Void)?

    /// Tests only: forces the in-turn back-pressure check on (in addition to the real one).
    private var writerBackPressureOverrideForTesting: (@Sendable () -> Bool)?

    /// Installs `writerBackPressureOverrideForTesting` (tests only).
    func setWriterBackPressureOverrideForTesting(_ override: (@Sendable () -> Bool)?) {
        writerBackPressureOverrideForTesting = override
    }

    /// Forced-interleaving hold points (tests only; a no-op unless installed).
    private var holds = HoldPoints<TransportAdapterHoldPoint>()

    /// Installs (or, with `nil`, removes) the hold hook for every `TransportAdapterHoldPoint`
    /// (tests).
    func installHolds(_ hook: (@Sendable (TransportAdapterHoldPoint) async -> Void)?) {
        holds.install(hook)
        flowBehavior.holds.install(hook)
        #if DEBUG
        if membershipChannel == .mail { installJoinReplyWakeHolds(hook != nil) }
        #endif
    }

    #if DEBUG
    private var joinReplyWakeHoldsInstalled = false

    /// The calls path's answer holds on the mail path (#546 cut 1, 1c-3, S5/S6; Review on the S0
    /// grouping). By calls the answer passes `.keeperJoinOutcomeBeforeReturn`, `.keeperJoinOutcome`
    /// and `.joinAnswerStep` before the adapter acts on it. By mail it is the keeper's reply, which
    /// waits in this core's mailbox until the core's next entry takes it, and the step that takes
    /// it is synchronous. So the three holds are passed where production can wait: in the
    /// mailbox's edge wake, before it takes the mail, once for each join reply waiting there. An
    /// entry that comes meanwhile takes the reply first, as it will in production; no reply is
    /// kept out of the mailbox or reordered. Installed with the hold hook; a row's own wake hold
    /// installed later replaces it.
    private func installJoinReplyWakeHolds(_ installed: Bool) {
        guard installed, let mailbox else {
            // Clears the wake hook only if this adapter set it. A row that sets its own wake hold
            // after `installHolds` must not call `installHolds(nil)` after that: it would clear
            // the row's hold too (the hooks hold one closure, which can't be compared).
            if joinReplyWakeHoldsInstalled { core.hooks.onEdgeWakeHoldForTesting = nil }
            joinReplyWakeHoldsInstalled = false
            return
        }
        // A row's own wake hold set before this would be replaced without a word: fail instead.
        precondition(joinReplyWakeHoldsInstalled || core.hooks.onEdgeWakeHoldForTesting == nil,
                     "installHolds on a mail-mode adapter replaces a wake hold the test set earlier: set it after installHolds")
        joinReplyWakeHoldsInstalled = true
        // Nothing here outlives the row (#546 cut 1, 1c-3): the hook sits in the core's hooks
        // until it is taken out, so it holds the adapter and its mailbox only weakly, and a wake
        // reads the adapter's holds when it runs, never a copy kept with the hook. A strong
        // capture kept a finished row's keeper and recorder alive (its spool file stayed,
        // `recipientlessPlanSeedsEveryField`, `aFinishedRunReleasesItsRecorder`). The land's end
        // takes the hook out (`removeJoinReplyWakeHoldsAtLandEnd`).
        // The hook can't decline a wake (its type returns a closure, not an optional), so a wake
        // with no join reply waiting awaits an empty closure: one hop off the actor more than a
        // run without holds.
        core.hooks.onEdgeWakeHoldForTesting = { [weak self, weak mailbox] in
            guard let mailbox, Self.joinRepliesWaiting(in: mailbox) > 0 else { return {} }
            return { [weak self, weak mailbox] in
                guard let self, let mailbox else { return }
                let holds = await self.holds
                let waiting = { Self.joinRepliesWaiting(in: mailbox) }
                // The answer's work for a settle (`HostWorkCategory.joinReplyWake`): busy while
                // held, at rest while a row's `parked` hold parks it, ended with the wake.
                let work = await self.beginHostWork(category: .joinReplyWake)
                await JoinWorkContext.$current.withValue(work) {
                    // Each point only while a reply this wake hasn't passed yet still waits: an entry
                    // that comes while the wake is held takes the reply first, and then no later
                    // point may report an answer in hand (Review on 200d3b1cd).
                    var passed = 0
                    while waiting() > passed {
                        await holds.at(.keeperJoinOutcomeBeforeReturn)
                        guard waiting() > passed else { break }
                        await holds.at(.keeperJoinOutcome)
                        guard waiting() > passed else { break }
                        await holds.at(.joinAnswerStep)
                        passed += 1
                    }
                }
                await self.endHostWork(work)
                await holds.at(.joinReplyWakeEnded)
            }
        }
    }

    /// The join replies waiting in `mailbox` (tests).
    private static func joinRepliesWaiting(in mailbox: TurnMailbox<AdapterMachine.Mail>) -> Int {
        mailbox.queuedCountForTesting { mail in
            if case .attemptReplied(_, .join) = mail { return true }
            return false
        }
    }

    /// The land has ended: the reply-wake hook goes with it, if this adapter set it.
    func removeJoinReplyWakeHoldsAtLandEnd() {
        installJoinReplyWakeHolds(false)
    }
    #endif

    /// Whether a test forces the in-turn back-pressure check on.
    func writerBackPressureForcedForTesting() -> Bool {
        writerBackPressureOverrideForTesting?() ?? false
    }

    /// The back-pressure rule for in-turn sync phases: the writer still holds a sync cycle
    /// element from an earlier phase (`hasPendingStateElement`). Event elements are
    /// not counted, so the turn's own event frames never trigger it.
    private func writerHoldsEarlierElementForInTurnSync() -> Bool {
        hasPendingStateElement || (writerBackPressureOverrideForTesting?() ?? false)
    }
    let transport: any Transport
    /// How this land's join attempts reach the keeper (#546 cut 1, O1), fixed for its life.
    package nonisolated let membershipChannel: MembershipChannel
    /// Ordered FIFO for every frame this adapter sends (#60). See `OutboundWriter`.
    let outboundWriter: OutboundWriter

    package func runOwed(_ owed: [AdapterMachine.Owed]) {
        for command in owed {
            switch command {
            case .startJoin(let start) where start.joinToken != nil:
                postAttemptJoin(start)
            case .startJoin(let start):
                let key = start.key
                guard let host = flowBehavior.joinStartHosts.withLock({ $0[key] }) else {
                    preconditionFailure("a committed join start has no caller")
                }
                let identity = JoinAttemptIdentity(sessionID: start.session, attempt: start.attempt, key: key)
                let slot = JoinAnswerSlot()
                answerSlots[key] = slot
                // #1703 D4: cover the launch itself, including the lost advance.
                let work = beginHostWork(category: .joinAnswer)
                let end = host.attemptEnd
                let handle: KeeperJoinHandle?
                #if DEBUG
                commitSeamsForTesting.removeValue(forKey: .beforeJoinAdvance)?(self)
                #endif
                if end?.advance(to: .keeperStarted) == false {
                    handle = nil
                } else {
                    let attemptEnded: (@Sendable () -> Bool)?
                    let inserted: (@Sendable () -> Void)?
                    if let end {
                        attemptEnded = { end.isEnded }
                        inserted = { end.markInserted() }
                    } else {
                        attemptEnded = nil
                        inserted = nil
                    }
                    handle = keeper.makeJoin(
                        session: host.playerSession, clientID: start.client, sessionID: start.session,
                        services: LandServices(), admitThroughTransport: true, attemptEnded: attemptEnded,
                        inserted: inserted, routerAttempt: start.attempt, answerWork: work
                    )
                }
                joinAttemptHosts[key] = JoinAttemptHost(
                    handle: handle, authInfo: host.authInfo, joinResponse: host.joinResponse,
                    joinDeadline: host.joinDeadline, attemptEnd: end
                )
                let completion = Task { () async throws -> JoinResult? in
                    defer { self.endHostWork(work) }
                    let ended: JoinAnswerEnd
                    var thrown: (any Error)?
                    if let handle {
                        do {
                            let outcome = try await handle.outcome()
                            ended = .answered(allowed: outcome.decision == .allow, admitted: outcome.admitted,
                                              refusedStale: outcome.refusedStale, entryGeneration: outcome.entryGeneration)
                        } catch {
                            let failure = JoinEndFailure(error, onCensusMiss: self.joinEndCensusMiss)
                            if failure == .thrown { thrown = error }
                            ended = .failed(failure)
                        }
                    } else {
                        ended = .staleRefused
                    }
                    let answer = JoinAnswer(identity: identity, playerID: start.player, ended: ended)
                    return try await self.joinAnswered(answer, thrown: thrown, end: end, work: work, slot: slot)
                }
                flowBehavior.joinStartHosts.withLock { $0[key]?.completion = completion }
                #if DEBUG
                commitSeamsForTesting.removeValue(forKey: .afterJoinLaunch)?(self)
                #endif
            case .keeperLeave(let end):
                let run = startDisconnect(end)
                Task {
                    defer { self.endHostWork(run.work) }
                    guard await self.disconnectEnds(run) else { return }
                    let failure = await self.leaveKeeper(run)
                    await self.finishDisconnectLeave(run, failure: failure)
                }
            case .endSessionKeys(let end):
                let run = startDisconnect(end)
                Task {
                    defer { self.endHostWork(run.work) }
                    await self.disconnectEnds(run)
                }
            case .disconnectsEnded(let keys):
                // The land's permanent end (plan D6): each still-unanswered caller gets `.ended`
                // here, in the handoff; its owed task, if any, finds its transfer gone.
                for key in keys {
                    guard let slot = disconnectSlots[key], slot.result == nil else { continue }
                    disconnectsEndedDelivered += 1
                    slot.resume(with: .failure(MembershipItemRefused.ended))
                }
            case .mailedDetach(let detach):
                let run = startDisconnect(detach.end)
                for effect in detach.posts.effects { runAttemptEffect(effect) }
                Task {
                    defer { self.endHostWork(run.work) }
                    self.finishMailedDetach(run, waits: detach.waits)
                }
            case .disconnectsDone(let done):
                let answered = done.map { ($0, $0.key.flatMap { disconnectSlots[$0] }) }
                let work = beginHostWork(category: .leave)
                Task {
                    defer { self.endHostWork(work) }
                    for (end, slot) in answered { self.answerMailedDisconnect(end, slot) }
                }
            case let .attempts(commands, undone):
                if let undone { finishUndoneAdmission(undone) }
                if !commands.failedFlips.isEmpty { failFlips(commands.failedFlips) }
                for effect in commands.effects { runAttemptEffect(effect) }
            case .landFailureClose(let plan):
                // On this actor, so it starts after the caller's segment: the canceled joins and
                // the log line come before the first close. The caller awaits it by the ticket.
                // Not counted as host work: the keeper's drain already waits for it through
                // `landDidFail`, and a transport's slow close isn't a step this adapter still owes.
                landFailureCloseLaunches += 1
                landFailureCloseTasks[plan.ticket] = Task { await self.closeFailedSessions(plan.closes) }
            case let .flipTimedOut(session, ticket):
                #if DEBUG
                commitSeamsForTesting.removeValue(forKey: .beforeFlipTimeoutDelivery)?(self)
                flipTimeoutDeliveriesForTesting?[ticket, default: 0] += 1
                #endif
                // The commit marked the record failed. Only discard this admission's buffers.
                let dropped: Int
                if joiningHosts[session]?.ticket == ticket {
                    dropped = takeHeldEventCount(of: session, includingQueued: false)
                    eventsDroppedForJoiningSessions += dropped
                    discardDeferredInbound(of: session)
                } else {
                    dropped = 0
                }
                // Even a missing waiter may have discarded events to report. A user log handler
                // can enter a core, so emit both lines on this actor after the handoff (C5).
                var timedOut = false
                defer {
                    if dropped > 0 || timedOut {
                        let total = eventsDroppedForJoiningSessions
                        Task { [timedOut] in
                            if dropped > 0 { self.logJoiningEventDrop(dropped, total: total) }
                            if timedOut { self.logFailedJoin(session, reason: .timeout) }
                        }
                    }
                }
                guard let waiter = joinWaiters[session], waiter.ticket == ticket, waiter.result == nil else { continue }
                inTurnJoinFailures[.timeout, default: 0] += 1
                timedOut = true
                noteLandFailureClose(of: waiter, session)
                waiter.settle(.failure(.timeout))
            case let .finalClose(session, generation, frame, spec):
                let kind = spec.kind, close = spec.close
                // A final frame and the close behind it, one writer element; with no frame, the
                // close behind what is queued (#911). Refused: the detached close.
                let closing = ClosingSession(sessionID: session, generation: generation, close: close)
                guard let frame else {
                    closeSessionBehindQueuedFrames(session, generation: generation, with: close)
                    continue
                }
                let element = SessionFrame(data: frame, sessionID: session, connectionGeneration: generation, kind: kind)
                #if DEBUG
                noteOutboundInputForTesting([element])
                #endif
                // A configured log handler can call back, so no user log line runs inside the
                // command (#1705, 0a C5): the writer's ceiling line, if any, runs in its own job
                // after the hand-off, as supersedeClose's (0b G1).
                var ceilingLog: (() -> Void)?
                let result = outboundWriter.enqueue([element], closingSessions: [closing], log: { ceilingLog = $0 })
                if let ceilingLog { Task { ceilingLog() } }
                if result != .accepted {
                    closeSessionDetached(session, generation: generation, with: close)
                }
            case .droppedWriterClose(let session):
                // Through the adapter's detached close (a plain close by ID), so a test that
                // tracks detached closes can await this one too (#1399 M2).
                closeSessionDetached(session, generation: nil)
            case let .supersedeClose(session, generation, denial):
                let closing = ClosingSession(sessionID: session, generation: generation, close: .superseded)
                let result: OutboundEnqueueResult
                // A configured log handler can call back. Run it after handoff on refusal.
                var ceilingLog: (() -> Void)?
                if let denial {
                    let frame = SessionFrame(data: denial, sessionID: session, connectionGeneration: generation, kind: .text)
                    #if DEBUG
                    noteOutboundInputForTesting([frame])
                    #endif
                    result = outboundWriter.enqueue([frame], closingSessions: [closing], log: { ceilingLog = $0 })
                } else {
                    result = outboundWriter.enqueueClose([closing])
                }
                if result == .accepted {
                    if tracksDetachedClosesForTesting { queuedCloses.append((session, generation)) }
                    continue
                }
                // The refusal policy is fixed. Never retry the denial or look up the connection again.
                detachedClosesInFlight += 1
                let id = tracksDetachedClosesForTesting ? nextDetachedCloseID : nil
                // Keep the log on this actor after handoff. Only the short launch job owns self.
                let task = Task { [ceilingLog] in
                    ceilingLog?()
                    self.launchSupersedeClose(session, generation: generation, id: id)
                }
                if let id {
                    nextDetachedCloseID += 1
                    detachedCloses[id] = task
                }
            }
        }
    }

    /// A failed land's closes in flight, by their plan's ticket: put here by the command, taken
    /// once by the call that awaits them (`closeSessionsForLandFailure`).
    private(set) var landFailureCloseTasks: [UInt64: Task<Void, Never>] = [:]
    /// `.landFailureClose` commands run, counted where they launch: a row reads it.
    private(set) var landFailureCloseLaunches = 0

    /// Closes every session of the plan with 4016, at once and side by side; returns once every
    /// close returned.
    private func closeFailedSessions(_ closes: [LandFailureClosePlan.Close]) async {
        let transport = self.transport
        await withTaskGroup(of: Void.self) { group in
            for close in closes {
                group.addTask {
                    await transport.closeSession(close.session, with: .landFailed, generation: close.generation)
                }
            }
        }
    }

    private func launchSupersedeClose(_ session: SessionID, generation: UInt64?, id: UInt64?) {
        let transport = self.transport
        let close = Task { [weak self] in
            await transport.closeWithoutThrowing(session, generation: generation)
            if let id {
                await self?.detachedCloseEnded(id)
            } else {
                await self?.detachedCloseReturned()
            }
        }
        // Replace the launch handle before completion can hop back, so a waiter always sees a task.
        if let id { detachedCloses[id] = close }
    }

    package func refusedOwed(_ dropped: [AdapterMachine.Owed]) {
        closeAndNoteOutsideTurn(LandFailure(
            kind: .keeperReentry, detail: "Lost adapter decisions (\(dropped.count)) during nested handoff",
            position: LandFailurePosition(stage: .input)
        ))
    }

    /// Transport connection generation per joined session, stamped on every frame so the
    /// transport drops frames for an ended connection. Read when the connection was accepted
    /// (`LandRouter` passes it to `performJoin`), else when the session registers.
    ///
    /// Defence in depth: `NIOWebSocketServer` gives every connection a fresh `UUID` SessionID, so
    /// this matters only for transports or tests that reuse SessionIDs.
    /// Sessions that ended (disconnected, or disconnected by the server after a writer ceiling
    /// drop). Frames for them are dropped before the writer, also unstamped ones.

    /// Closed once when the land fails (#535): no new state or event frame is enqueued after it.
    /// Lock-protected and set once, so the keeper closes it from its own isolation without an
    /// await, and every send point reads it in the segment that enqueues. Best effort against a
    /// close from another executor: the read and the enqueue aren't one atomic step, so a frame
    /// whose check passed just before the close still goes out; none is enqueued after.
    package nonisolated let outputGate = LandOutputGate()

    /// Tests only: replaces `endedSessions` with an empty set of `capacity`.
    func setEndedSessionCapacityForTesting(_ capacity: Int) {
        sessionsQuery("setEndedSessionCapacityForTesting", .resetEnded(capacity: capacity))
    }
    /// The router join attempt (`LandRouter`'s attempt number, #97) each member session joined
    /// with. An attempt older than the one its player's member session came from isn't admitted
    /// (`staleJoinAttempt`).
    /// Sessions the server disconnected after a writer ceiling drop.
    var outboundCeilingDisconnects = 0
    /// The no-op-`closeSession` warning was logged (once per adapter).
    var warnedNoCloseSession = false
    /// `transport.supportsCloseSession`, read at init.
    let transportSupportsCloseSession: Bool
    /// Sync phases skipped before they plan (see `SyncSkipCounts`).
    var syncSkips = SyncSkipCounts()
    /// `landID` for the outbound extension's logs.
    var landIDForOutbound: String { landID }
    /// Logger for the outbound extension.
    var outboundLogger: Logger { logger }

    /// Holds every in-turn join before its flip while set (tests only): the sync phase plans and
    /// commits without them, so a join stays admitted and unflipped without a plan that throws
    /// (a throw ends the land since #535). A held join isn't awaiting a sync turn
    /// (`hasJoinsAwaitingSyncIsolated`): no turn could flip it, so a committed phase must not
    /// re-arm the keeper's join sync for it. The release asks for that turn instead.
    /// `requestingSync: false` lifts the hold without the sync turn (#546 B3-3d 1c-2b): a row
    /// that holds the flip only until a join's end requests its own sync turn, which then flips it.
    func setJoinFlipHeldForTesting(_ held: Bool, requestingSync: Bool = true) async {
        joinFlipHeldForTesting = held
        guard !held, requestingSync, hasJoinsAwaitingSyncIsolated() else { return }
        await keeper.requestJoinSyncTurn()
    }

    #if DEBUG
    /// Where a commit seam runs in the next flip commit (#546 B3-3d): after its plan is built,
    /// before its flip loop (rows r23k); or after the loop, before the gate check that guards the
    /// enqueue (row r23i-gate). `beforeFlipTimerArm` runs in the next flip waiter's start instead,
    /// after it read its timeout's due instant and before the arm reaches the adapter's core
    /// (#1625 C3): a row moves its clock there to stand for an arm the core takes later than the
    /// read (a deferred nested entry, #1625 PR B).
    /// The timeout seam sees the committed record before any host work or waiter notification.
    package enum CommitSeamPoint: Hashable, Sendable {
        case afterPlan, beforeEnqueue, beforeFlipTimerArm, beforeFlipTimeoutDelivery
        case beforeJoinAdvance, afterJoinLaunch
    }

    /// Tests only: each runs once, synchronously, at its point, on the adapter's actor. Nothing
    /// can await there, so what it does happens inside that segment.
    private var commitSeamsForTesting: [CommitSeamPoint: @Sendable (isolated TransportAdapter) -> Void] = [:]

    /// Tests only (#546 B3-3d rows r23g, r23k): the frames handed to the outbound path for each
    /// session, before `enqueueFrames`' `endedSessions` filter, and the final frames enqueued
    /// with a close (the supersede's answer, `sendFinalFrameAndClose`). The wire can't show a
    /// frame queued behind a close, which the transport drops; this can. Nil until
    /// `recordOutboundInputForTesting()`.
    private(set) var outboundInputForTesting: [SessionID: [SessionFrame]]?

    /// Starts recording `outboundInputForTesting` (tests only).
    package func recordOutboundInputForTesting() {
        if outboundInputForTesting == nil { outboundInputForTesting = [:] }
    }

    func noteOutboundInputForTesting(_ frames: [SessionFrame]) {
        guard outboundInputForTesting != nil else { return }
        for frame in frames { outboundInputForTesting?[frame.sessionID, default: []].append(frame) }
    }

    /// Tests only (#546 B3-3d rows r23h, r23i-writer): the next element `writeElement` hands the
    /// writer is answered as dropped over the writer's ceiling, without reaching it; the drop's
    /// close then runs as for a real one.
    private var dropsNextWriterElementForTesting = false

    /// Arms `dropsNextWriterElementForTesting` (tests only).
    package func dropNextWriterElementForTesting() { dropsNextWriterElementForTesting = true }

    func takeWriterDropForTesting() -> Bool {
        defer { dropsNextWriterElementForTesting = false }
        return dropsNextWriterElementForTesting
    }

    /// Tests only (#1625 PR C): nested entries into the adapter's core whose step emitted an
    /// output. None does today (a census over the Transport, NIO, SwiftStateTree and Testing
    /// tests: zero); `note()` stops a debug build at the first, unless a test seam sanctioned it.
    package nonisolated let nestedOutputCountForTesting = NestedOutputCount()

    /// What `adapterTraceForTesting` sees (#1625 PR C rows).
    package enum AdapterTraceEvent {
        /// An output the adapter's `flush` delivers, before it runs (the M10 delivery row).
        case delivery(AdapterMachine.Output)
        /// A retire found sessions bound to the removed entry, before it ends any (the M11 row).
        case retireMatch(PlayerID, Epoch, [SessionID])
        /// A session's actions were ended (an `.endSession` or `.endSuperseded` step, the P6b and
        /// P12 rows): the step's count (nil when refused), then the session's action index and
        /// the action records of the session, read right after, before the session's close is
        /// enqueued.
        case actionsEnded(SessionID, cause: String, returned: Int?, index: [UInt64], records: [UInt64])
        /// A join answer's own-leave mark at work (the P6c row): its notice's retire found it and
        /// skipped (`byRetire`, `removed` false), or the leave's fallback after delivery removed
        /// it (`removed`: whether it was still there).
        case ownLeaveMark(PlayerID, Epoch, byRetire: Bool, removed: Bool)
        /// A flip timeout sent to the core (the P11 rows): armed due `due`, or cancelled (nil).
        case flipTimer(arm: UInt64, due: TurnInstant?)
    }

    /// Tests only (#1625 PR C): sees the adapter's deliveries and retire matches, on its actor.
    /// Returns true to stop a matched retire before it ends a session (the M11 row's intercept:
    /// a mutant's nested retire would otherwise clear into the keeper's step). A delivery's
    /// answer is ignored.
    package var adapterTraceForTesting: ((AdapterTraceEvent) -> Bool)?

    /// `adapterTraceForTesting`'s `.actionsEnded`: the query's count, then both indexes, read in
    /// the same segment.
    private func traceActionsEnded(_ sessionID: SessionID, cause: String, _ answer: AdapterMachine.Answer?) {
        guard let trace = adapterTraceForTesting else { return }
        var returned: Int?
        if case .count(let count)? = answer { returned = count }
        let read = lagRead("traceActionsEnded") { model in
            (model.actionsBySession[sessionID].map { $0.sorted() } ?? [],
             model.actions.filter { $0.value.sessionID == sessionID }.keys.sorted())
        }
        _ = trace(.actionsEnded(sessionID, cause: cause, returned: returned, index: read?.0 ?? [], records: read?.1 ?? []))
    }

    /// Installs a `commitSeamsForTesting` entry (tests only).
    package func setCommitSeamForTesting(_ point: CommitSeamPoint, _ seam: (@Sendable (isolated TransportAdapter) -> Void)?) {
        commitSeamsForTesting[point] = seam
    }

    /// Tests only: the adapter's half of a supersede of `sessionID` by a newer join of
    /// `playerID`, in the caller's segment (`endSupersededSession`, with no newer session ID):
    /// no keeper takeover runs, so no row should read it as a full supersede.
    package func supersedeForTesting(_ sessionID: SessionID, of playerID: PlayerID) {
        _ = endSupersededSession(sessionID, of: playerID, newSessionID: nil)
    }

    /// Tests only: marks `sessionID` ended, as a later supersede or close of another session
    /// would churn the bounded `endedSessions` past it.
    package func insertEndedSessionForTesting(_ sessionID: SessionID) {
        sessionsQuery("insertEndedSessionForTesting", .markEnded(sessionID))
    }

    /// Tests only (#546 B3-3d row r23k-1): the sessions whose flip commit found their router
    /// answer taken by another owner, in commit order.
    private(set) var failedCommitTakesForTesting: [SessionID] = []

    /// Tests only (#546 B3-3d row r23e, abandon): for each session whose in-turn join was
    /// abandoned with a routed attempt, whether that abandon took the owed answer.
    private(set) var abandonTakesForTesting: [SessionID: Bool] = [:]

    // Count actual deliveries separately from waiter failures. A stale command can miss its waiter.
    var flipTimeoutDeliveriesForTesting: [SessionTicket: Int]?

    func flipArmForTesting(_ session: SessionID) -> UInt64? { joinWaiters[session]?.timeoutArm }

    /// Whether `sessionID`'s in-turn join is marked failed while its record stays (tests only).
    func isJoinFailedForTesting(_ sessionID: SessionID) -> Bool {
        joiningSession(of: sessionID)?.inTurn.failed == true
    }

    /// `sessionID`'s flip waiter's result, described: "unresolved" before it has one; nil with
    /// no waiter (tests only).
    func flipWaiterResultForTesting(_ sessionID: SessionID) -> String? {
        joinWaiters[sessionID].map { waiter in waiter.result.map { "\($0)" } ?? "unresolved" }
    }
    #endif

    /// Installs `syncPlanFaultForTesting` (tests only).
    func setSyncPlanFaultForTesting(_ fault: (@Sendable () throws -> Void)?) {
        syncPlanFaultForTesting = fault
    }

    /// Sets the optional detail on recorded sync outputs, in place of the environment's.
    package func setSyncStreamDetail(_ detail: SyncStreamRecordingDetail) {
        coreSend("setSyncStreamDetail", .setSyncStreamDetail(detail))
    }

    /// Which encodings of an event fail (tests only).
    enum EventEncodingFault: Sendable {
        /// Every encoding: the event is lost.
        case all
    }


    /// Makes every action's error reply fail to encode while set (tests only, #691).
    func setErrorReplyEncodingFaultForTesting(_ fault: Bool) {
        errorReplyEncodingFaultForTesting = fault
    }

    /// Installs `eventEncodingFaultForTesting` (tests only).
    func setEventEncodingFaultForTesting(_ fault: (@Sendable (String) -> EventEncodingFault?)?) {
        eventEncodingFaultForTesting = fault
    }

    /// Installs `syncOutputDigestFaultForTesting` (tests only).
    func setSyncOutputDigestFaultForTesting(_ fault: (@Sendable (inout SyncOutputDigestInput) -> Void)?) {
        syncOutputDigestFaultForTesting = fault
    }

    /// Whether the next committed full plan resets the key scopes (tests and diagnostics).
    func isKeyScopeResetPending() -> Bool {
        keyScopeResetPending
    }

    /// Tests only: whether dirty tracking is on now.
    func dirtyTrackingEnabledForTesting() -> Bool {
        enableDirtyTracking
    }

    /// Whether `sessionID` has a current session ticket (tests).
    func hasSessionTicketForTesting(_ sessionID: SessionID) -> Bool {
        sessionTicket(of: sessionID) != nil
    }

    /// Dirty fields of failed plans, merged into the next plan's (tests).
    func carriedDirtyFieldsForTesting() -> Set<String> {
        carriedDirtyFields
    }

    /// The broadcast diff runs on the sync tables.
    func usesSyncTablesForTesting() -> Bool {
        broadcastTables != nil
    }

    /// Sync plans that extracted per-player snapshots (tests): none with the per-player tables,
    /// which read the fields they diff themselves (#514).
    private(set) var perPlayerExtractionsForTesting = 0

    /// Per-player fields are diffed on the per-player tables (#514).
    func usesPerPlayerTablesForTesting() -> Bool {
        perPlayerTables != nil
    }

    /// Whether the per-player tables are in effect (#514): the broadcast tables are, and
    /// `PER_PLAYER_SYNC_TABLES` is on. For diagnostics and equivalence tests outside this package.
    @_spi(Diagnostics) public func perPlayerSyncTablesInEffect() -> Bool {
        perPlayerTables != nil
    }

    /// What `playerID`'s client was last sent for the per-player fields (tests): the per-player
    /// tables' committed boxes when they are in effect, the engine's per-player cache otherwise.
    func lastSentPerPlayerSnapshotForTesting(_ playerID: PlayerID) -> StateSnapshot? {
        perPlayerTables.map { $0.lastSentSnapshot(for: playerID) } ?? syncEngine.cachedPerPlayerSnapshotForTesting(playerID)
    }

    /// The sync tables convert leaf fields by their typed form (`TYPED_LEAF_VALUES`).
    func usesTypedLeafValuesForTesting() -> Bool {
        broadcastTables?.typedLeafValues ?? false
    }

    /// The slot and generation of each row of the root field `name` by key string, in the tables.
    func rowSlotsForTesting(_ name: String) -> [String: SyncRowSlotForTesting]? {
        broadcastTables?.rowSlotsForTesting(name)
    }

    /// The sync engine's caches (tests).
    func syncEngineForTesting() -> SyncEngine {
        syncEngine
    }

    /// How the typed tables diff each broadcast root field (a typed kind, or `.fallback` for
    /// today's snapshot diff), or nil when the broadcast diff doesn't run on the tables. For
    /// diagnostics and equivalence tests only, with no stability promise: a field that takes the
    /// fallback gains nothing from the tables.
    @_spi(Diagnostics) public func syncTableFieldKinds() -> [String: SyncTableFieldKind]? {
        broadcastTables?.kinds
    }

    /// How the per-player tables (#514) diff each per-player root field, or nil when they aren't
    /// in effect. Diagnostics and equivalence tests only, as `syncTableFieldKinds()`: a field on
    /// `.fallback` gains nothing from the tables.
    @_spi(Diagnostics) public func perPlayerSyncTableFieldKinds() -> [String: SyncTableFieldKind]? {
        perPlayerTables?.kinds
    }

    /// How many sync phases committed (tests): `commitSyncPhase` is the only writer of a sync
    /// phase's caches, lag entries and join flips, and it counts each commit first.
    var syncPhaseCommitsForTesting: UInt64 { syncPhaseCommits }

    /// What clients were last sent for the broadcast fields (tests): the typed tables as a
    /// snapshot when the broadcast diff runs on them, the engine's broadcast cache otherwise.
    func lastSentBroadcastSnapshotForTesting() -> StateSnapshot? {
        broadcastTables.map(\.lastSentSnapshot) ?? syncEngine.cachedBroadcastSnapshotForTesting
    }

    /// Installs `syncEncodeFaultForTesting` (tests only).
    func setSyncEncodeFaultForTesting(_ fault: (@Sendable (PlayerID) -> Bool)?) {
        syncEncodeFaultForTesting = fault
    }

    /// Installs `eventFramePackFaultForTesting` (tests only).
    package func setEventFramePackFaultForTesting(_ fault: (@Sendable (SessionID) -> Bool)?) {
        eventFramePackFaultForTesting = fault
    }

    /// Installs `mergedBroadcastFrameFaultForTesting` (tests only).
    func setMergedBroadcastFrameFaultForTesting(_ fault: (@Sendable () -> Bool)?) {
        mergedBroadcastFrameFaultForTesting = fault
    }

    /// Installs `mergedEventsPackFaultForTesting` (tests only).
    func setMergedEventsPackFaultForTesting(_ fault: (@Sendable () -> Bool)?) {
        mergedEventsPackFaultForTesting = fault
    }

    /// How long teardown waits for queued frames to reach the transport.
    static var outboundTeardownTimeout: Duration { .seconds(2) }
    private let landID: String
    private let codec: any TransportCodec
    private let messageEncoder: any TransportMessageEncoder
    /// `messageEncoder`'s reply encode from the keeper's outcome (#700 K1a), when it has one: an
    /// action's response reaches the frame without being boxed into `AnyCodable`. Cast once here,
    /// not per reply.
    private let actionResponseEncoder: (any ActionResponseFrameEncoder)?
    /// Replies sent through the boxed fallback, because `messageEncoder` has no outcome entry
    /// (tests only: every built-in encoder has one, so this stays 0, and a lost cast shows).
    package private(set) var boxedActionResponsesForTesting = 0
    private let stateUpdateEncoder: any StateUpdateEncoder
    /// Sync-lag tracking (#332): on with the encoding's `syncSequence`, which also makes the
    /// feature required at join.
    private let tracksSyncLag: Bool
    /// The last sync sequence a plan took (#332). Per land, increasing; a plan that doesn't
    /// commit leaves a gap.
    private var lastSyncSeq: UInt64 = 0
    /// Mirrors of the plan being built's `syncSeq` and `syncLag.resyncPlayers`, read by the
    /// state-update encodes (which don't take the plan). Read only between `makePlan` and the
    /// encodes, in one synchronous segment; cleared when `runSyncPhase` returns.
    private var planSyncSeq: UInt64?
    private var planResyncPlayers: Set<PlayerID> = []
    // The sync-lag thresholds, each tracked session's lag state and the lag counters are the
    // adapter machine's (#546 B2-1, `AdapterMachine+Lag.swift`).
    /// Counters (#332): the machine's (`SyncLagCounts`), and the drops the actor counts.
    package var syncLagResyncs: Int { lagRead("syncLagCounts") { $0.lagCounts.resyncs } ?? 0 }
    package var syncLagResyncsAlongside: Int { lagRead("syncLagCounts") { $0.lagCounts.resyncsAlongside } ?? 0 }
    package var syncLagPendingMarks: Int { lagRead("syncLagCounts") { $0.lagCounts.pendingMarks } ?? 0 }
    package var syncLagKeyScopeResets: Int { lagRead("syncLagCounts") { $0.lagCounts.keyScopeResets } ?? 0 }
    package var syncLagKeyScopeResetBytes: Int { lagRead("syncLagCounts") { $0.lagCounts.keyScopeResetBytes } ?? 0 }
    package var syncLagSlowConsumerCloses: Int { lagRead("syncLagCounts") { $0.lagCounts.slowConsumerCloses } ?? 0 }
    package var syncLagUnresponsiveCloses: Int { lagRead("syncLagCounts") { $0.lagCounts.unresponsiveCloses } ?? 0 }
    package private(set) var syncLagDroppedAcks = 0
    package private(set) var syncLagDroppedEvents = 0
    /// The lag timer (#332) runs on the adapter's core (`AdapterMachine`'s `.lagTimer` key, B2-D4)
    /// while a session is tracked. Read-only: it closes what is due and requests a sync on a land
    /// without periodic sync; the plan does the rest.
    package private(set) var syncLagTimerSyncRequests = 0
    /// The timer's period; tests shorten it.
    package var syncLagTimerInterval: Duration = .milliseconds(250)
    private let pathHashes: [String: UInt32]?
    private var syncEngine: SyncEngine
    /// The land's state type, for a fresh `SyncEngine` (`debugProjection`).
    private let stateType: any StateNodeProtocol.Type
    /// The broadcast diff on the typed tables (`TransportEnvConfig.useSyncTables`, delta strategy
    /// only), or nil: today's snapshot diff. With it, the sync path never reads the engine's
    /// broadcast cache (`SyncEngine.broadcastCacheRetired`); per-player fields stay on the engine.
    private let broadcastTables: (any SyncTableBroadcastDiffing)?
    /// The per-player diff on typed per-player tables (#514): in effect where the broadcast
    /// tables are, unless `PER_PLAYER_SYNC_TABLES` is off. With it, the sync path never reads the
    /// engine's per-player cache (`SyncEngine.perPlayerCacheRetired`).
    private let perPlayerTables: (any SyncTablePerPlayerDiffing)?
    private let logger: Logger
    
    /// Message decoding pipeline (centralizes all decoding logic).
    private let decodingPipeline: MessageDecodingPipeline
    
    /// Message routing table (centralizes all routing logic).
    private let routingTable: MessageRoutingTable
    
    /// Encoding pipeline (centralizes all encoding logic).
    private let encodingPipeline: EncodingPipeline
    
    /// Event sending pipeline (centralizes event sending logic: queue vs immediate).
    private let eventSendingPipeline: EventSendingPipeline

    /// Dirty tracking toggle - default is enabled.
    ///
    /// When disabled, sync will:
    /// - Always use `.all` snapshot mode (no dirty-field filtering)
    /// - Skip the sync phase's `clearDirty()` to avoid recursive reset cost
    ///
    /// Performance: With high update ratio (most fields changing every frame), disabling dirty tracking may be faster.
    /// With low-to-medium update ratio (typical game usage), keep it enabled to save serialization and diff cost.
    private var enableDirtyTracking: Bool
    
    /// When true, use one-pass extraction (state.snapshotForSync) instead of separate broadcast + per-player extractions.
    /// Default is true; set USE_SNAPSHOT_FOR_SYNC=false to use the legacy path.
    private let useSnapshotForSync: Bool

    /// Sync strategy: `.delta` (dirty-field diffing, default) or `.fullSnapshot` (always send the full view).
    /// Overridable at runtime via `SYNC_STRATEGY`.
    private let syncStrategy: SyncStrategy



    /// The state-update features this adapter's frames use (`TransportEncodingConfig
    /// .stateUpdateFeatures`): a join must declare each in its metadata's `stateUpdateFeatures`,
    /// and `joinResponse` echoes them.
    package nonisolated let stateUpdateFeatures: [String]

    /// `stateUpdateFeatures`, for a tool outside the package that records what a land had in
    /// effect (a benchmark): the list this land's `joinResponse` echoes, `rowAddressing`
    /// included only where it is in effect.
    @_spi(Diagnostics) public nonisolated var effectiveStateUpdateFeatures: [String] {
        stateUpdateFeatures
    }

    /// Row entries (`TransportEncodingConfig.rowAddressing`) are in effect: requested, with
    /// their required features, in-turn sync and joins through the router. Fixed at init.
    package nonisolated let rowAddressing: Bool

    /// Patches dropped because their path has no schema pattern (with `pathIndex` on; see
    /// `UnmappedPathCounter`). Each new pattern is logged once.
    private let unmappedPathCounter: UnmappedPathCounter

    /// The number of patches dropped for a path outside the schema (`unmappedPathCounter`): the
    /// rest of each update was sent without them.
    public var unmappedPathPatches: Int { unmappedPathCounter.droppedPatches }

    /// Membership coordinator (centralizes all membership management).
    /// The authentication each connect carried (#1159), the host part of the membership (plan
    /// §1.1): no decision reads it. Removed with the session's end.
    private(set) var authInfoBySession: [SessionID: AuthenticatedInfo] = [:]

    /// The adapter's sessions, read between steps: a copy of the model's value (its tables are
    /// copy-on-write, so the copy shares their storage).
    var members: AdapterSessions { sessionsRead { $0 } }
    
    /// Tests can exclude a player from the sync recipients across cycles.
    private var initialSyncingPlayers: Set<PlayerID> = []

    /// One generation per admitted session: issued in the admission segment (`admitJoining`),
    /// ended when the session disconnects, is superseded or its join is abandoned. Work that
    /// awaits after the admission captures the ticket and acts only while it
    /// is current, so it never acts for a session that ended meanwhile, also when a later
    /// connection reuses the SessionID.
    /// Tests only: pending answers finished (sent or dropped), and the waiters for a count.
    private var actionResponsesFinished = 0
    private var actionResponsesFinishedWaiters: [Int: (count: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var nextActionResponsesFinishedWaiter = 0

    /// A session admitted by a join (#69) whose initial sync hasn't started yet.
    /// An in-turn join's host part (plan §1.2): what no decision reads. Checked against the
    /// model's ticket for the session (#546 B3-1c PR 1 commit 4b-3).
    struct JoiningHost {
        let ticket: SessionTicket
        let attemptEnd: JoinAttemptEnd?
        var heldEvents: [EncodedFrame] = []
        var heldBytes = 0
        var deferredInbound: [Data] = []
        var deferredInboundBytes = 0
    }

    /// An in-turn join as one value: its decision, read from the model, and its host part.
    @dynamicMemberLookup
    struct JoiningSession {
        let decision: JoiningDecision
        let host: JoiningHost
        subscript<T>(dynamicMember path: KeyPath<JoiningDecision, T>) -> T { decision[keyPath: path] }
        subscript<T>(dynamicMember path: KeyPath<JoiningHost, T>) -> T { host[keyPath: path] }
        var ticket: SessionTicket { decision.ticket }
    }

    /// Sessions closed for an inbound overflow after their flip, until their disconnect: their
    /// later frames are dropped and counted, never dispatched (#69). The close only ends the
    /// outbound side, and its disconnect can take up to the final-frame timeout to arrive.
    /// Inbound frames deferred while their session's join waited for its flip (#69).
    private(set) var inboundDeferredForJoiningSessions = 0
    /// Writer drops whose model part a refused nested entry deferred to a task (plan #1698 §4, row O6).
    var writersDroppedDeferred = 0
    /// Deferred writer drops whose task's answered entry ran (row O6).
    var writersDroppedLaterRuns = 0
    #if DEBUG
    /// Tests (row O6): the drop handler's `checkedQuery` answers nil, as a refused nested entry.
    var writersDroppedRefusedForTesting = false
    /// Tests (row O6): the deferred writer drops' tasks, so a row can wait for them to end
    /// whether or not they ran the answered entry.
    var writersDroppedLaterTasks: [Task<Void, Never>] = []

    /// Tests (row O6): returns once every deferred writer drop's task has ended. It never waits
    /// for a task that wasn't made, so a row reads `writersDroppedLaterRuns` after it and fails
    /// by assertion when a task skipped the entry (#1105).
    func waitForDeferredWriterDropsForTesting() async {
        while !writersDroppedLaterTasks.isEmpty {
            await writersDroppedLaterTasks.removeFirst().value
        }
    }
    #endif
    /// Deferred inbound frames dropped: their join failed, or their session ended first (#69).
    /// Inbound frames dropped for a session whose inbound is closed: a join that failed or was
    /// superseded, a drain that stopped, or a lag close (#332). The name predates the last ones.
    private(set) var inboundDroppedForJoiningSessions = 0
    /// Sessions closed because their inbound queue went over the bound after their flip (#69).
    private(set) var inboundOverflowClosures = 0
    /// Test override of the deferred-inbound bound (`JoinFlipConfig.deferredInboundMax(Bytes)`).
    private var deferredInboundLimitOverride: (count: Int, bytes: Int)?

    /// Frames waiting in the session's drain after its flip (tests): nil when the session has
    /// no queue (#1312 M1: the core's `inboundQueues`).
    func inboundAfterFlipCount(_ sessionID: SessionID) -> Int? {
        core.read { $0.inboundQueues[sessionID]?.frames.count }
    }

    /// Tests only: returns once no drain of the session has a dispatch out (its last dispatch's
    /// result stepped, or it found its session ended), or at once when none runs; also when the
    /// caller's task is cancelled. Production never awaits it: work that must follow a
    /// session's drained frames goes through the membership queue.
    func waitForInboundDrainForTesting(_ sessionID: SessionID) async {
        _ = try? await sendAndWait(.awaitInboundDrainEnded(sessionID), cancellation: .cancelsCall)
    }

    /// Tests only: returns once at most `atMost` drains have a dispatch out (a drain's end has
    /// stepped), or when the caller's task is cancelled.
    func waitForInboundDrainsOutForTesting(atMost: Int) async {
        _ = try? await sendAndWait(.awaitInboundDrainsOut(atMost: atMost), cancellation: .cancelsCall)
    }

    /// Tests only: how many drains run (each has one dispatch out).
    func inboundDrainsRunningForTesting() -> Int {
        core.read { $0.inboundDrainsOut.count }
    }

    /// The session's inbound queue ends (#1312 M1): the frames it still held are counted as
    /// dropped. A drain whose dispatch is out ends at its result, and a frame it popped but
    /// hasn't checked yet is dropped at its entry check.
    private func endInboundQueue(_ sessionID: SessionID) {
        if case .count(let dropped)? = lagQuery("endInboundQueue", .inboundQueueEnd(sessionID)) {
            inboundDroppedForJoiningSessions += dropped
        }
    }

    func setDeferredInboundLimitForTesting(count: Int, bytes: Int) {
        deferredInboundLimitOverride = (count, bytes)
    }

    private var deferredInboundLimit: (count: Int, bytes: Int) {
        deferredInboundLimitOverride ?? (JoinFlipConfig.deferredInboundMax, JoinFlipConfig.deferredInboundMaxBytes)
    }

    /// A join that completes in a turn (#69): its JoinResponse and firstSync are frames of the
    /// first committed full sync phase after it is ready (`isReadyToFlip`).
    typealias InTurnJoin = InTurnJoinDecision

    /// The waiter of a join that completes in a turn (`awaitJoined`), created at admission. The
    /// flip or a failure resolves it; it may resolve before the join's caller awaits it.
    final class JoinWaiter {
        let ticket: SessionTicket
        /// The router's attempt mailbox: told the outcome when the waiter resolves, so the
        /// router answers the flip without a task waiting for it (#546 B3-3c).
        let attemptEnd: JoinAttemptEnd?
        var result: Result<Void, JoinFlipError>?
        var continuation: CheckedContinuation<Void, any Error>?
        /// The waiter's flip timeout on the adapter's core (#1625 C3): its arm, dropped when the
        /// waiter resolves. Stored, not a closure: an asserts compiler crashes in SIL
        /// verification on an actor-isolated closure capturing `unowned self` here (#1673).
        var timeoutArm: UInt64?

        init(ticket: SessionTicket, attemptEnd: JoinAttemptEnd?) {
            self.ticket = ticket
            self.attemptEnd = attemptEnd
        }

        /// Resolves the waiter, on its adapter (`adapter` drops the flip timeout on its core).
        func resolve(_ outcome: Result<Void, JoinFlipError>, on adapter: isolated TransportAdapter) {
            guard let delivery = prepare(outcome) else { return }
            if let arm = delivery.arm {
                adapter.coreSend("cancelFlipTimeout", .cancelFlipTimeout(arm: arm))
                #if DEBUG
                _ = adapter.adapterTraceForTesting?(.flipTimer(arm: arm, due: nil))
                #endif
            }
            delivery.notify()
        }

        /// The timer already fired. Notify without sending a cancellation back into the core.
        func settle(_ outcome: Result<Void, JoinFlipError>) {
            prepare(outcome)?.notify()
        }

        /// Separate the decision from notification so supersession can end the timer in its cleanup turn.
        func prepare(_ outcome: Result<Void, JoinFlipError>) -> (arm: UInt64?, notify: () -> Void)? {
            guard result == nil else { return nil }
            result = outcome
            let arm = timeoutArm
            timeoutArm = nil
            let resume = continuation
            continuation = nil
            return (arm, { [attemptEnd] in
                attemptEnd?.endFlip(outcome)
                resume?.resume(with: outcome.mapError { $0 as any Error })
            })
        }
    }

    /// Waiters of joins that complete in a turn, by session (`awaitJoined` removes them).
    private var joinWaiters: [SessionID: JoinWaiter] = [:]
    /// Next admission order of an in-turn join.
    private var nextInTurnJoinOrder: UInt64 = 0
    /// Joins flipped in a committed sync phase so far, and failures by reason (diagnostics).
    private(set) var inTurnJoinFlips = 0
    /// Targeted events (`.session`, `.client`, `.player`, `.players`) addressed to a joining
    /// session that failed before its flip, including the event that overflowed the queue.
    private(set) var eventsDroppedForJoiningSessions = 0
    /// Frames dropped at the writer's door because the land's output gate was closed (#696): an
    /// action's answer, an error or join reply, or a router frame after the land failed.
    package internal(set) var framesDroppedLandFailed = 0
    private var syncPhaseCommits: UInt64 = 0
    /// Targeted events held for an in-turn join and sent after its firstSync at its flip (#69).
    private(set) var eventsHeldForJoiningSessions = 0
    /// In-turn joins whose held events went over the bound in a target resolution
    /// (`sessionIDs(for:holding:)`); they fail with `eventOverflow` after the emit returns.
    private var heldEventOverflows: [SessionID] = []
    /// Tests only: replaces `JoinFlipConfig.heldEventsMax` / `heldEventsMaxBytes`.
    private var heldEventsLimitForTesting: (count: Int, bytes: Int)?
    private var lastJoiningEventDropLog: ContinuousClock.Instant?
    private(set) var inTurnJoinFailures: [JoinFlipError: Int] = [:]

    /// Tests only: replaces the flip wait (what is left of the join budget, #104) for joins
    /// admitted from now on. `.zero`: no flip timeout.
    private var joinFlipTimeoutForTesting: Duration?
    /// Tests only: replaces `JoinFlipConfig.budget`.
    private var joinFlipBudgetForTesting: Int?

    /// Tests only: see `joinFlipTimeoutForTesting` and `joinFlipBudgetForTesting`.
    func setJoinFlipLimitsForTesting(timeout: Duration?, budget: Int?) {
        joinFlipTimeoutForTesting = timeout
        joinFlipBudgetForTesting = budget
    }

    /// Sessions admitted by a join and not yet in their initial sync (`.joining`). Recorded in
    /// the admission segment (`admitJoining`), together with the membership and the player
    /// slot, and removed at the flip or when the attempt ends. A joining
    /// session is not a sync recipient and not reached by `.player` or `.broadcast` frames (it
    /// still gets frames addressed to it, such as its JoinResponse), so it can't get a diff or an
    /// event before its JoinResponse and firstSync.
    private var joiningHosts: [SessionID: JoiningHost] = [:]

    func joiningSession(of sessionID: SessionID) -> JoiningSession? {
        guard let decision = sessionsRead({ $0.joining[sessionID] }), let host = joiningHosts[sessionID],
              host.ticket == decision.ticket else { return nil }
        return JoiningSession(decision: decision, host: host)
    }

    func isJoiningRecorded(_ sessionID: SessionID) -> Bool { sessionsRead { $0.joining[sessionID] != nil } }

    /// Every in-turn join, ascending by session ID.
    func allJoining() -> [(sessionID: SessionID, joining: JoiningSession)] {
        sessionsRead { sessions in sessions.joining.map { (sessionID: $0.key, decision: $0.value) } }
            .compactMap { entry in
                guard let host = joiningHosts[entry.sessionID], host.ticket == entry.decision.ticket else { return nil }
                return (entry.sessionID, JoiningSession(decision: entry.decision, host: host))
            }
    }
    /// The lifecycle log and this land instance's number in it (`LandManager` attaches them
    /// when the log is on): a completed join writes `sessionJoined`.
    private var lifecycleLog: LandLifecycleLog?
    private var lifecycleInstance: UInt64?

    /// Attaches the lifecycle log, before the land is published (`LandManager.buildLand`).
    func attachLifecycleLog(_ log: LandLifecycleLog, instance: UInt64) {
        lifecycleLog = log
        lifecycleInstance = instance
    }

    /// A join completed: called in the segment that ends the session's joining, where its
    /// player mapping is current. Written after the sync commit in progress (`logAfterCommit`):
    /// a failed write logs an error line, which runs a log handler (#1105).
    private func noteSessionJoined(_ sessionID: SessionID, playerID: PlayerID) {
        guard let log = lifecycleLog else { return }
        let landID = self.landID, instance = lifecycleInstance
        logAfterCommit {
            log.logSessionJoined(sessionID: sessionID, playerID: playerID, landID: landID, instance: instance)
        }
    }

    /// Join attempts between their start item and their end item (#1097, I1), by session ID:
    /// one record per session, written by the start, removed by the end. Its presence is the
    /// attempt's identity: a second start for the session is refused while it exists.
    /// A join attempt's host part (plan §1.2), by its start key: what no decision reads. Its
    /// plain part is `AdapterSessions.joinAttempts` (#546 B3-1c PR 1 commit 4b-2).
    struct JoinAttemptHost {
        let handle: KeeperJoinHandle?
        let authInfo: AuthenticatedInfo?
        let joinResponse: @Sendable (PlayerID, Int32) throws -> Data
        let joinDeadline: ContinuousClock.Instant?
        let attemptEnd: JoinAttemptEnd?
    }

    var joinAttemptHosts: [UInt64: JoinAttemptHost] = [:]

    /// A join attempt as one value: its plain part, read from the model, and its host part. A
    /// read view: writes go through the `sessions` query, field by field.
    @dynamicMemberLookup
    struct JoinAttemptRecord {
        typealias State = JoinAttemptProjection.State
        let plain: JoinAttemptProjection
        let host: JoinAttemptHost
        subscript<T>(dynamicMember path: KeyPath<JoinAttemptProjection, T>) -> T { plain[keyPath: path] }
        subscript<T>(dynamicMember path: KeyPath<JoinAttemptHost, T>) -> T { host[keyPath: path] }
        var isLive: Bool { plain.isLive }
        var mayBeAdmitted: Bool { plain.isLive && host.attemptEnd?.isEnded != true }
        func names(_ playerID: PlayerID) -> Bool { plain.names(playerID) }
    }

    func joinAttempt(of sessionID: SessionID) -> JoinAttemptRecord? {
        guard let plain = sessionsRead({ $0.joinAttempts[sessionID] }), let host = joinAttemptHosts[plain.startKey] else { return nil }
        return JoinAttemptRecord(plain: plain, host: host)
    }

    func hasJoinAttempt(_ sessionID: SessionID) -> Bool { sessionsRead { $0.joinAttempts[sessionID] != nil } }

    /// Admissions made by the keeper's in-turn callback (tests only).
    private(set) var inTurnAdmissionCountForTesting = 0
    /// Tests: how many in-turn sync phases the keeper entered (`runSyncPhaseInTurnIsolated`),
    /// whether or not planning ran.
    private(set) var syncPhasesEnteredForTesting = 0

    /// Set when a sync plan failed (its encodes may have allocated key slots in the encoders'
    /// dynamic key tables that no client learned, the frames were never sent).
    ///
    /// The next committed full plan types every recipient's update `.firstSync`, even when empty:
    /// the encoders reset the scope's key table and the client clears its key map for that scope,
    /// then the frame defines every key it uses. Its patches are the plan's normal diff against
    /// the cache (dirty-only with dirty tracking); clients apply a firstSync's patches onto their
    /// view like a diff. Cleared by that commit (one with at least one recipient).
    ///
    /// Limit: the reset covers the plan's recipients only. A player in initial sync
    /// (`initialSyncingPlayers`) is not one, so its broadcast key map is not reset by that commit;
    /// its per-player scope is reset by its own firstSync, and the broadcast scope of joiners is
    /// #90's.
    private var keyScopeResetPending = false
    /// Whether the shared broadcast key table may hold slots: a committed merged broadcast frame
    /// carried state patches since the last key scope reset. Until then a joiner's firstSync
    /// needs no reset (#90), so the first player of a land gets plain diffs.
    /// Conservative: a plan that fails after encoding leaves it unchanged, and a failed plan
    /// requests a reset anyway.
    private var broadcastKeysMayBeDefined = false

    /// Dirty fields of full plans that failed: their phase cleared the flags, but nothing was
    /// committed. Merged into every plan's dirty fields (`planDirtyFields(of:)`) until a full
    /// plan commits, so a failed plan loses no change.
    private var carriedDirtyFields: Set<String> = []

    /// Where the plan being run read its state, set for one plan + commit (`runSyncPhase`) when
    /// the keeper records its sync stream; nil otherwise, and then no plan fills a digest.
    private var syncOutputRead: SyncOutputRead?
    /// Players seeded in the sync stream so far: a later seed is a rejoin. Never pruned (a
    /// leave keeps the player, so its next seed is a rejoin); it grows by one entry per distinct
    /// player over the adapter's life, only while the sync stream is recorded.
    private var syncStreamSeededPlayers: Set<PlayerID> = []
    /// Players whose latest seed was not verifiable (`viewDrops` not empty), until a verifiable
    /// seed or a clear: left out of `perPlayerHash` (`perPlayerUnverified`).
    private var syncStreamUnverifiedPlayers: Set<PlayerID> = []
    /// Players with a view in the sync stream: seeded, and not cleared since. One whose sessions
    /// have all ended before its clear (a leave's turn runs before the clear, #553) isn't
    /// addressed by an output in between: that output lists it in `perPlayerUnverified`.
    private var syncStreamViewPlayers: Set<PlayerID> = []
    /// Opcode 107: sequences of in-turn events with no recipient, until the next recorded output
    /// lists them (`eventsNotQueued`).
    private var syncStreamUnqueuedEvents: [Int64] = []
    /// Opcode 107: sequences of in-turn events that had recipients but were not merged (sent
    /// alone, or lost), until the next recorded output lists them (`eventsNotMerged`).
    private var syncStreamUnmergedEvents = ReevaluationUnmergedEvents()
    /// Tests only: plans that filled a `SyncOutputDigestInput`.
    private(set) var syncOutputDigestCountForTesting = 0


    /// Tests only: per-player state updates of a player for which this returns `true` fail to
    /// encode (any update type, any encoding).
    private var syncEncodeFaultForTesting: (@Sendable (PlayerID) -> Bool)?
    /// Tests only: while this returns `true`, the opcode 107 merged broadcast frame fails to
    /// encode.
    private var mergedBroadcastFrameFaultForTesting: (@Sendable () -> Bool)?
    /// Tests only: while this returns `true`, merging the broadcast events into the opcode 107
    /// frame fails, as a pack failure would (#535 row 17).
    private var mergedEventsPackFaultForTesting: (@Sendable () -> Bool)?
    /// Fails the pack of an opcode 103 event frame for a session (tests only, #535 row 17).
    private var eventFramePackFaultForTesting: (@Sendable (SessionID) -> Bool)?
    /// The phase times of the last committed full plan; nil while profiling is off.
    private(set) var lastSyncPhaseTimesForTesting: SyncPhaseTimes?

    /// Sync plans that failed (threw) since the adapter started (diagnostics).
    private(set) var syncFailedPlans = 0

    /// When the last "sync plan failed" error was logged (rate limit).
    private var lastSyncFailureLog: ContinuousClock.Instant?

    /// Tests only: called at the end of every sync plan, after its diffs were staged and its
    /// frames encoded. A throw fails the plan there.
    private var syncPlanFaultForTesting: (@Sendable () throws -> Void)?
    /// The log lines of the sync commit in progress, emitted when it ends (`logAfterCommit`);
    /// nil outside a commit.
    private var commitLogs: [() -> Void]?
    /// Whether the sync commit in progress is in its part 3 (`commitSyncPhaseAfterCheck`), in
    /// every build: a lag timer start asked for there waits for its end (`lagTimerStartAfterCommit`).
    private var syncCommitInPart3 = false
    /// A lag timer start part 3 asked for, run when the commit ends.
    private var lagTimerStartAfterCommit = false
    /// `setJoinFlipHeldForTesting`.
    private var joinFlipHeldForTesting = false

    /// Sets the sync-lag thresholds (the host, before any session joins). Tracking runs only
    /// with an encoding that carries the sync sequence (`TransportEncodingConfig.syncSequence`).
    package func setSyncLagPolicy(_ policy: SyncLagPolicy) {
        _ = lagQuery("setSyncLagPolicy", .lagPolicy(policy))
    }

    /// Benchmarks: one start and one stop of the lag timer, through the adapter's own paths
    /// (`.lagTimerStart`, `.lagTimerStop`): two sends, each stepped in a segment of its own
    /// (`KeeperStepBench`'s adapter mode, B2-D10). Needs a lag policy with decisions on.
    package func cycleSyncLagTimerForBenchmark() {
        startSyncLagTimerIfNeeded()
        stopSyncLagTimer()
    }

    /// Segments the adapter's core entered; counted only with assertions on
    /// (`TurnCore.segmentsEnteredForTesting`).
    package var coreSegmentsEnteredForTesting: Int { core.segmentsEnteredForTesting }

    /// The sync-lag policy in effect (tests).
    func syncLagPolicyForTesting() -> SyncLagPolicy { lagRead("syncLagPolicyForTesting") { $0.lagPolicy } ?? .default }

    /// The sync-lag thresholds in effect (the machine's); nil when the read was refused.
    private var syncLagPolicy: SyncLagPolicy? { lagRead("syncLagPolicy") { $0.lagPolicy } }

    /// The ack side of sync-lag tracking, for a tool outside the package that acks as a client
    /// (a benchmark): whether its acks were taken. See `SyncLagAckDiagnostics`.
    @_spi(Diagnostics) public func syncLagAckDiagnostics() -> SyncLagAckDiagnostics {
        SyncLagAckDiagnostics(
            droppedAcks: syncLagDroppedAcks,
            sessionsWithUnackedFrames: lagRead("syncLagAckDiagnostics") { $0.lag.values.filter { $0.unackedCount > 0 }.count } ?? 0 // unordered: count-contains
        )
    }

    /// Tests only: rewrites a committed plan's digest before it is hashed, standing in for a
    /// diff that sent something else (the sync-output verifier must report it).
    private var syncOutputDigestFaultForTesting: (@Sendable (inout SyncOutputDigestInput) -> Void)?
    /// Optional detail on recorded sync outputs (`REEVALUATION_RECORD_SYNC_DETAILS`,
    /// `REEVALUATION_RECORD_SYNC_PATCHES`).
    /// Tests only: makes an event's encoding fail, by event type.
    private var eventEncodingFaultForTesting: (@Sendable (String) -> EventEncodingFault?)?
    /// Tests only: makes an action's error reply fail to encode (#691).
    private var errorReplyEncodingFaultForTesting = false

    /// Manager for pending server events (targeted and broadcast).
    /// Encoded once when queued to avoid per-session re-encoding. Cleared after each sync.
    private var pendingEventManager = PendingEventManager()


    /// Whether to merge server events with state update (opcode 107): the state update encoding
    /// is `opcodeMessagePack`. Decided once at init (#521 D10): `StateUpdateEncoder.encoding` is a
    /// protocol getter, and the record header (`syncConfigForRecord`), the sync path and the event
    /// path must read one decision.
    private nonisolated let useStateUpdateWithEvents: Bool

    /// Whether an event's body can be merged into the opcode 107 frame: opcode 107 is on and
    /// messages are MessagePack, the only encoding whose event body is a MessagePack value.
    /// Decided once at init (#521 D10). In a hybrid configuration (`json` or `opcodeJsonArray`
    /// messages with `opcodeMessagePack` state updates) every event goes as its own frame, with
    /// no body attempt.
    private nonisolated let eventsMerge: Bool

    /// `useStateUpdateWithEvents` and `eventsMerge` for these encoders, decided once at init.
    private static func mergeDecisions(
        _ stateUpdateEncoder: any StateUpdateEncoder,
        _ messageEncoder: any TransportMessageEncoder
    ) -> (useStateUpdateWithEvents: Bool, eventsMerge: Bool) {
        let merged = stateUpdateEncoder.encoding == .opcodeMessagePack
        return (merged, merged && messageEncoder is MessagePackTransportMessageEncoder)
    }

    /// Merged broadcast frames with a shared broadcast key table: a late joiner needs a key scope
    /// reset (#90). Without key compression there is no table, and a reset would only cost every
    /// member an empty per-player firstSync frame.
    private var usesBroadcastKeyTable: Bool {
        useStateUpdateWithEvents
            && ((stateUpdateEncoder as? any DynamicKeyTableReporting)?.keepsDynamicKeyTables ?? true)
    }

    /// Optional transport profiler (when TRANSPORT_PROFILE_JSONL_PATH is set). Low-overhead: counters use atomics; latency uses sampling.
    /// Internal for TransportAdapter+Profiling extension access.
    let profiler: TransportProfilingActor?
    let profilerCounters: TransportProfilerCounters?
    /// Where the sync-lag counts go in the transport profile: `profilerCounters`, or a test's.
    private lazy var syncLagProfilerCounters: TransportProfilerCounters? = profilerCounters
    /// Where a disconnect's count goes in the transport profile: `profilerCounters`, or a
    /// test's (plan D16, `AdapterTestPort.countDisconnects`).
    package lazy var disconnectProfilerCounters: TransportProfilerCounters? = profilerCounters
    /// Sample 1 in N latency measurements to reduce overhead. Used only when profiler is set.
    var latencySampleCounter: UInt64 = 0

    /// Closure to create PlayerSession for guest users (when JWT validation is enabled but no token is provided).
    /// Only used when JWT validation is enabled, allowGuestMode is true, and no JWT token is provided.
    /// Default implementation uses the sessionID as playerID for deterministic guest identities.
    public var createGuestSession: @Sendable (SessionID, ClientID) -> PlayerSession = { sessionID, clientID in
        return PlayerSession(
            playerID: sessionID.rawValue,
            deviceID: clientID.rawValue,
            isGuest: true
        )
    }

    /// Callback to notify when land has been destroyed.
    /// Called after all destroy handlers (OnFinalize, AfterFinalize) have completed.
    var onLandDestroyedCallback: (@Sendable () async -> Void)?
    /// The host's stop of this instance on a land failure (#535 B2), set by `LandManager` at
    /// creation with the instance's epoch. It returns once the instance's sessions are closed
    /// (the stop's sessions-closed latch), never after the destroy, and false if no host
    /// stopped it (its server is gone). Without it, or on false, `landDidFail` closes the
    /// sessions itself.
    private(set) var landFailureHook: (@Sendable () async -> Bool)?

    /// Sets the host's stop for a land failure (`LandManager`, at creation).
    package func setLandFailureHook(_ hook: @escaping @Sendable () async -> Bool) {
        landFailureHook = hook
    }

    /// Creates a TransportAdapter that connects a LandKeeper to a Transport.
    ///
    /// **Core**: `keeper`, `transport`, `landID` (`transportSendQueue` is ignored and deprecated:
    /// every send goes through the adapter's ordered `OutboundWriter`)
    /// **Join / lifecycle**: `createGuestSession`, `onLandDestroyed`
    /// **Encoding**: Prefer `encodingConfig` (message + state encoding); otherwise use `codec`, `stateUpdateEncoder`, and optional `pathHashes` / `eventHashes` / `clientEventHashes`
    /// **Tuning**: `enableDirtyTracking`, `syncStrategy`; `transportEnvConfig` replaces the env lookup (tests/benchmarks), except `USE_SYNC_TABLES`, which a config takes from the environment unless it sets the property
    /// **Logging**: `logger` (optional). When provided, uses the same logger as the app (e.g. LandManager) for unified logging; when nil, creates a default colored logger. Benchmarks often pass a high log-level logger (e.g. .error) to reduce noise.
    ///
    /// Many options can be overridden at runtime via environment variables (e.g. `ENABLE_DIRTY_TRACKING`, `USE_SNAPSHOT_FOR_SYNC`).
    public init<State: StateNodeProtocol>(
        keeper: LandKeeper<State>,
        transport: any Transport,
        transportSendQueue: (any TransportSendQueue)? = nil,
        landID: String,
        createGuestSession: (@Sendable (SessionID, ClientID) -> PlayerSession)? = nil,
        onLandDestroyed: (@Sendable () async -> Void)? = nil,
        enableDirtyTracking: Bool = true,
        syncStrategy: SyncStrategy = .delta,
        transportEnvConfig: TransportEnvConfig? = nil,
        codec: any TransportCodec = JSONTransportCodec(),
        stateUpdateEncoder: any StateUpdateEncoder = JSONStateUpdateEncoder(),
        encodingConfig: TransportEncodingConfig? = nil,
        pathHashes: [String: UInt32]? = nil,
        eventHashes: [String: Int]? = nil,
        clientEventHashes: [String: Int]? = nil,
        suppressMissingPathHashesWarning: Bool = false,
        logger: Logger? = nil
    ) {
        self.init(
            keeper: keeper, transport: transport, transportSendQueue: transportSendQueue, landID: landID,
            createGuestSession: createGuestSession,
            onLandDestroyed: onLandDestroyed,
            enableDirtyTracking: enableDirtyTracking, syncStrategy: syncStrategy,
            transportEnvConfig: transportEnvConfig, codec: codec,
            stateUpdateEncoder: stateUpdateEncoder, encodingConfig: encodingConfig, pathHashes: pathHashes,
            eventHashes: eventHashes, clientEventHashes: clientEventHashes,
            suppressMissingPathHashesWarning: suppressMissingPathHashesWarning,
            logger: logger, joinsThroughRouter: false
        )
    }

    /// The land manager enables row addressing only for lands that join through the router.
    package init<State: StateNodeProtocol>(
        keeper: LandKeeper<State>,
        transport: any Transport,
        transportSendQueue: (any TransportSendQueue)? = nil,
        landID: String,
        createGuestSession: (@Sendable (SessionID, ClientID) -> PlayerSession)? = nil,
        onLandDestroyed: (@Sendable () async -> Void)? = nil,
        enableDirtyTracking: Bool = true,
        syncStrategy: SyncStrategy = .delta,
        transportEnvConfig: TransportEnvConfig? = nil,
        codec: any TransportCodec = JSONTransportCodec(),
        stateUpdateEncoder: any StateUpdateEncoder = JSONStateUpdateEncoder(),
        encodingConfig: TransportEncodingConfig? = nil,
        pathHashes: [String: UInt32]? = nil,
        eventHashes: [String: Int]? = nil,
        clientEventHashes: [String: Int]? = nil,
        suppressMissingPathHashesWarning: Bool = false,
        logger: Logger? = nil,
        joinsThroughRouter: Bool,
        eventEncodeCountsForTesting: EventEncodeCountsForTesting? = nil,
        clock: any TurnClock = SystemTurnClock(),
        membershipChannel: MembershipChannel? = nil
    ) {
        // A replay runs in a headless reevaluation keeper; no adapter serves one (#612).
        precondition(keeper.isLive, "TransportAdapter binds only a live LandKeeper")
        let channel = membershipChannel ?? MembershipChannel.testDefault
        self.membershipChannel = channel
        self.keeper = keeper
        self.domain = keeper.domain
        self.syncEngine = SyncEngine(for: State.self)
        self.stateType = State.self
        // The keeper core's limits (`LandTurnCoreLimits`). The lag timer and the lag decisions read
        // the core's clock (B2-D4, B2-D6), so a test passes its clock here.
        self.coreClock = clock
        let flowBehavior = AdapterFlowBehavior(keeper: keeper, transport: transport)
        self.flowBehavior = flowBehavior
        self.core = TurnCore(
            machine: Self.machine(mail: channel == .mail), behavior: flowBehavior, queueLimit: LandTurnCoreLimits.queueLimit,
            maxReleasesPerBatch: LandTurnCoreLimits.maxReleasesPerBatch, clock: clock,
            // A refused removal notice can leave a session bound. Match the core queue capacity.
            mailboxCapacity: LandTurnCoreLimits.queueLimit
        )
        core.bind(to: domain)
        #if DEBUG
        let nestedOutputs = nestedOutputCountForTesting
        core.hooks.onNestedOutputForTesting = { nestedOutputs.note() }
        #endif
        self.mailbox = core.mailbox
        self.transport = transport
        // A capability, read once: a custom transport's getter is user code, which the sync
        // commit's part 3 doesn't run (Review on #1246).
        self.transportSupportsCloseSession = transport.supportsCloseSession
        _ = transportSendQueue
        self.landID = landID
        let adapterScope = "TransportAdapter"
        let adapterLogger = logger.map { $0.withScope(adapterScope) } ?? createColoredLogger(
            loggerIdentifier: "com.swiftstatetree.transport",
            scope: adapterScope
        )
        #if DEBUG
        // D27's log check: a line this logger emits in a commit's part 3 traps.
        self.logger = CommitTripwireLogHandler.wrapping(adapterLogger)
        #else
        self.logger = adapterLogger
        #endif

        let unmappedPathLogger = self.logger
        let unmappedLandID = landID
        self.unmappedPathCounter = UnmappedPathCounter { path in
            unmappedPathLogger.error("State update patch dropped: its path has no schema pattern (no path index)", metadata: [
                "landID": .string(unmappedLandID),
                "path": .string(path),
            ])
        }

        let envConfig = transportEnvConfig ?? TransportEnvConfig.fromEnvironment(
            enableDirtyTrackingDefault: enableDirtyTracking,
            syncStrategyDefault: syncStrategy
        )
        // `rowAddressing` takes effect only where every join completes in a turn: joins through
        // the router. Its rows are the sync tables' slots, so it turns the tables on (their
        // frames are today's, byte for byte), which needs the delta strategy.
        let rowAddressingRequested = encodingConfig?.effective(pathHashes: pathHashes).rowAddressing ?? false
        let rowAddressing = rowAddressingRequested && joinsThroughRouter
            && envConfig.syncStrategy == .delta
        let usesSyncTables = (envConfig.useSyncTables || rowAddressing) && envConfig.syncStrategy == .delta
        self.rowAddressing = rowAddressing
        if let encodingConfig = encodingConfig?.withRowAddressing(rowAddressing) {
            self.codec = encodingConfig.makeCodec()
            let madeMessageEncoder = encodingConfig.makeMessageEncoder(
                eventHashes: eventHashes,
                clientEventHashes: clientEventHashes
            )
            self.messageEncoder = madeMessageEncoder
            self.actionResponseEncoder = madeMessageEncoder as? any ActionResponseFrameEncoder
            // Built here, at registration, and kept on the encoder: frames go out in the land's
            // canonical order (`CanonicalPatchOrder`).
            let madeStateUpdateEncoder = applyingCanonicalOrder(CanonicalPatchOrder.forState(State.self), to: encodingConfig.makeStateUpdateEncoder(
                pathHashes: pathHashes,
                warnIfMissingPathHashes: !suppressMissingPathHashesWarning,
                atomicLayout: AtomicLayoutTable.forState(State.self),
                unmappedPaths: unmappedPathCounter
            ))
            self.stateUpdateEncoder = madeStateUpdateEncoder
            (self.useStateUpdateWithEvents, self.eventsMerge) = Self.mergeDecisions(madeStateUpdateEncoder, madeMessageEncoder)
            self.pathHashes = pathHashes
            // The router requires the same list (from the same effective config).
            self.stateUpdateFeatures = encodingConfig.effective(pathHashes: pathHashes).stateUpdateFeatures
            self.tracksSyncLag = encodingConfig.syncSequence
            
            // Validate: Warn if opcodeJsonArray is used without pathHashes
            if !suppressMissingPathHashesWarning,
               encodingConfig.stateUpdate == .opcodeJsonArray,
               pathHashes == nil
            {
                self.logger.warning(
                    "⚠️ opcodeJsonArray encoding without pathHashes detected",
                    metadata: [
                        "landID": .string(landID),
                        "encoding": .string(encodingConfig.stateUpdate.rawValue),
                        "issue": .string("PathHash compression disabled (falling back to Legacy format)"),
                        "solution": .string("Provide pathHashes from your Land schema to enable full compression")
                    ]
                )
            }
        } else {
            self.codec = codec
            let madeMessageEncoder = JSONTransportMessageEncoder()
            let madeStateUpdateEncoder = applyingCanonicalOrder(CanonicalPatchOrder.forState(State.self), to: stateUpdateEncoder)
            self.messageEncoder = madeMessageEncoder
            self.actionResponseEncoder = madeMessageEncoder as? any ActionResponseFrameEncoder
            self.stateUpdateEncoder = madeStateUpdateEncoder
            (self.useStateUpdateWithEvents, self.eventsMerge) = Self.mergeDecisions(madeStateUpdateEncoder, madeMessageEncoder)
            self.pathHashes = pathHashes
            self.tracksSyncLag = false
            self.stateUpdateFeatures = []
        }


        self.enableDirtyTracking = envConfig.enableDirtyTracking
        self.useSnapshotForSync = envConfig.useSnapshotForSync
        self.syncStrategy = envConfig.syncStrategy
        if usesSyncTables {
            // The encoder's own path trie, so the diff's patches carry the splits it would compute.
            let hasher = (self.stateUpdateEncoder as? any PathSplittingStateUpdateEncoder)?.splittingPathHasher
            let tables = SyncTableBroadcastDiff<State>(pathCursor: hasher?.rootCursor, typedLeafValues: envConfig.typedLeafValues, logger: logger)
            tables.emitsRowCreates = rowAddressing
            self.broadcastTables = tables
            self.syncEngine.broadcastCacheRetired = true
            // Once per state type: which fields gain nothing from the tables, and why.
            if SyncTableFallbackLog.shared.isFirst(State.self) {
                let fallbacks = syncTableFallbackFields(of: State.self)
                if !fallbacks.isEmpty {
                    self.logger.warning("Sync tables: fields diffed by the snapshot fallback", metadata: [
                        "state": .string("\(State.self)"),
                        "fields": .array(fallbacks.map { .string("\($0.field): \($0.reason)") })
                    ])
                }
            }
        } else {
            self.broadcastTables = nil
        }
        if usesSyncTables && envConfig.perPlayerSyncTables {
            self.perPlayerTables = SyncTablePerPlayerDiff<State>(typedLeafValues: envConfig.typedLeafValues, logger: logger)
            self.syncEngine.perPlayerCacheRetired = true
        } else {
            self.perPlayerTables = nil
        }
        self.onLandDestroyedCallback = onLandDestroyed

        if let createGuestSession = createGuestSession {
            self.createGuestSession = createGuestSession
        }

        if let config = envConfig.profilingConfig, config.isEnabled {
            let p = TransportProfilingActor.shared(config: config)
            self.profiler = p
            self.profilerCounters = p.getCounters()
        } else {
            self.profiler = nil
            self.profilerCounters = nil
        }

        // Send latency is measured by the writer's consumer (dequeue to transport return),
        // sampled 1 in 100 like before. Not comparable with the pre-writer numbers, which
        // timed the producer's own send call.
        let onSent: (@Sendable (Duration, Int) -> Void)?
        if let profiler = self.profiler {
            let sampler = OutboundSendSampler(every: 100)
            onSent = { duration, _ in
                guard sampler.shouldSample() else { return }
                let ms = Double(duration.components.seconds) * 1000
                    + Double(duration.components.attoseconds) / 1e15
                Task { await profiler.recordSend(durationMs: ms) }
            }
        } else {
            onSent = nil
        }
        self.outboundWriter = OutboundWriter(
            transport: transport,
            maxBytes: envConfig.outboundWriterMaxBytes,
            logger: self.logger,
            onSent: onSent
        )

        self.decodingPipeline = MessageDecodingPipeline(
            codec: self.codec,
            opcodeDecoder: OpcodeTransportMessageDecoder()
        )
        self.routingTable = MessageRoutingTable()
        self.encodingPipeline = EncodingPipeline(
            stateUpdateEncoder: self.stateUpdateEncoder,
            messageEncoder: self.messageEncoder,
            landID: landID,
            encodeCounts: eventEncodeCountsForTesting
        )
        
        // Initialize event sending pipeline
        self.eventSendingPipeline = EventSendingPipeline(
            messageEncoder: self.messageEncoder,
            codec: self.codec,
            landID: landID,
            logger: self.logger,
            encodeCounts: eventEncodeCountsForTesting
        )

        // Warn about a typo'd SYNC_STRATEGY only when the env lookup actually happened
        // (transportEnvConfig == nil): tests/benchmarks that inject transportEnvConfig
        // explicitly bypass that parsing, so there is nothing to warn about. (An injected config
        // still takes `USE_SYNC_TABLES` from the environment unless it sets the property.)
        if transportEnvConfig == nil,
           let rawSyncStrategy = ProcessInfo.processInfo.environment[SyncStrategy.environmentKey]
        {
            let trimmed = rawSyncStrategy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty, !SyncStrategy.isRecognised(rawSyncStrategy) {
                self.logger.warning("Unrecognised SYNC_STRATEGY value; using init default", metadata: [
                    "landID": .string(landID),
                    "value": .string(rawSyncStrategy),
                    "default": .string(self.syncStrategy.rawValue)
                ])
            }
        }

        self.logger.info("Transport encoding configured", metadata: [
            "landID": .string(landID),
            "messageEncoding": .string(self.messageEncoder.encoding.rawValue),
            "stateUpdateEncoding": .string(self.stateUpdateEncoder.encoding.rawValue),
            "dirtyTracking": .string(envConfig.enableDirtyTracking ? "on" : "off"),
            "snapshotForSync": .string(envConfig.useSnapshotForSync ? "on" : "off"),
            "syncTables": .string(usesSyncTables ? "on" : "off"),
            "rowAddressing": .string(rowAddressing ? "on" : "off"),
            "typedLeafValues": .string(usesSyncTables && envConfig.typedLeafValues ? "on" : "off"),
            "perPlayerSyncTables": .string(usesSyncTables && envConfig.perPlayerSyncTables ? "on" : "off"),
            "syncStrategy": .string(envConfig.syncStrategy.rawValue),
            "stateUpdateFeatures": .string(self.stateUpdateFeatures.joined(separator: ","))
        ])
        // Taken only by a logger that prints warnings, so a quiet adapter (a benchmark's) doesn't
        // use up the process's one report.
        let removedKeys = self.logger.logLevel <= .warning ? TransportRemovedEnvKeys.shared.takeFirst() : []
        if !removedKeys.isEmpty {
            self.logger.warning("Removed environment keys are set and ignored: each named key no longer exists (dirty tracking follows ENABLE_DIRTY_TRACKING; in-turn sync is always on)", metadata: [
                "keys": .string(removedKeys.joined(separator: ","))
            ])
        }
        // Row addressing needs the tables, so it keeps them on with `USE_SYNC_TABLES=false`:
        // say so, once per land, and how to reach the snapshot-diff path (the flag is a temporary
        // fallback).
        if rowAddressing && !envConfig.useSyncTables {
            self.logger.warning("USE_SYNC_TABLES=false is ignored: row addressing is in effect and needs the sync tables. Set ROW_ADDRESSING=false too for the snapshot-diff (legacy) path.", metadata: [
                "landID": .string(landID),
            ])
        }
        // Info, not a warning: the request is the default, so a land that can't have rows by
        // design (`fullSnapshot`, or a join that doesn't go through the router) logs this too.
        if rowAddressingRequested && !rowAddressing {
            self.logger.info("Row addressing requested but not in effect: it needs joins through the router and the delta sync strategy; this land sends today's entries", metadata: [
                "landID": .string(landID),
                "joinsThroughRouter": .string(joinsThroughRouter ? "yes" : "no"),
                "syncStrategy": .string(envConfig.syncStrategy.rawValue),
            ])
        }
        // Row c's notices reach this core from the keeper's steps, attached or not. Weak: the
        // keeper's slot outlives no adapter it would keep alive.
        let noticeLogger = logger
        entryNoticeSink.setDeliver({ [weak self] notice in
            guard let self else { return false }
            if self.entryNoticePark.parks(notice) { return true }
            switch notice {
            case .listed(let entries, let mark): return self.post(.entriesListed(entries, mark: mark))
            case .removed(let player, let generation): return self.post(.entryRemoved(player, generation))
            }
        }, report: { [weak self] event in
            switch event {
            case .overflowed:
                noticeLogger?.warning("The full adapter mailbox refused a keeper entry notice", metadata: [
                    "landID": .string(landID),
                ])
            case .recovered:
                self?.keeper.requestEntryRelist()
                noticeLogger?.warning("Entry notices recovered after an overflow", metadata: [
                    "landID": .string(landID),
                ])
            }
        })
        if !keeper.installEntryNoticeSink(entryNoticeSink) {
            self.logger.info("Another adapter holds the entry notice sink", metadata: [
                "landID": .string(landID),
            ])
        }
        installFreezeLandEnd()
    }

    // MARK: - Encoding Configuration

    /// Get the current message encoding format.
    public func getMessageEncoding() -> String {
        messageEncoder.encoding.rawValue
    }

    // MARK: - Dirty Tracking Configuration

    /// Check whether dirty tracking optimization is currently enabled.
    public func isDirtyTrackingEnabled() -> Bool {
        enableDirtyTracking
    }

    /// Enable or disable dirty tracking at runtime.
    ///
    /// - Parameter enabled: `true` to enable dirty tracking (default behavior),
    ///   `false` to disable and always generate full diffs.
    public func setDirtyTrackingEnabled(_ enabled: Bool) {
        enableDirtyTracking = enabled
    }
    
    // MARK: - PlayerSlot Allocation
    
    /// Allocate a deterministic playerSlot for a player based on accountKey.
    ///
    /// Uses FNV-1a hash for deterministic slot assignment, with linear probing for collision handling.
    /// If the player already has a slot (reconnection), returns the existing slot.
    ///
    /// - Parameters:
    ///   - accountKey: The account identifier (typically playerID)
    ///   - playerID: The PlayerID to associate with the slot
    /// - Returns: The allocated Int32 slot
    public func allocatePlayerSlot(accountKey: String, for playerID: PlayerID) -> Int32 {
        guard case .slot(let slot)? = sessionsQuery("allocatePlayerSlot", .allocatePlayerSlot(accountKey: accountKey, playerID)) else { return 0 }
        return slot
    }
    
    /// Get the playerSlot for an existing player.
    ///
    /// - Parameter playerID: The PlayerID to look up
    /// - Returns: The player's slot, or nil if not found
    public func getPlayerSlot(for playerID: PlayerID) -> Int32? {
        return members.playerSlot(for: playerID)
    }
    
    /// Get the PlayerID for a given slot.
    ///
    /// - Parameter slot: The slot to look up
    /// - Returns: The PlayerID, or nil if slot is not occupied
    public func getPlayerID(for slot: Int32) -> PlayerID? {
        return members.playerID(forSlot: slot)
    }

    func _onConnectImpl(sessionID: SessionID, clientID: ClientID, authInfo: AuthenticatedInfo? = nil) async {
        // A failed land's adapter refuses at the door (#1563): its close set is read once, and
        // on the host branch the host's stop owns the sessions it knew, so a session taken now
        // would stay open until the transport's own teardown. The gate closes before any close
        // set is read, and the check sits in the segment of the insert below, so no connect
        // slips between them. Nothing is recorded for the session.
        if let failure = outputGate.failure {
            lateConnectsRefused += 1
            logger.warning("Connection refused: the land failed; closing it with 4016", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "failure": .string(failure.description),
            ])
            await transport.closeSession(sessionID, with: .landFailed, generation: nil)
            return
        }
        // A connect replaces the authentication cached for the session ID, nil included (#1159).
        // The connect's one write (#546 B3-1c PR 1 commit 4c); the authentication stays here.
        sessionsQuery("onConnect", .connectClient(sessionID, clientID))
        authInfoBySession[sessionID] = authInfo

        // Store JWT payload information if provided (e.g., from JWT validation)
        // This will be used during join request to populate PlayerSession
        if let authInfo = authInfo {
            logger.info("Client connected (authenticated, not joined yet): session=\(sessionID.rawValue), clientID=\(clientID.rawValue), playerID=\(authInfo.playerID), metadata=\(authInfo.metadata.count) fields")
        } else {
            logger.info("Client connected (not joined yet): session=\(sessionID.rawValue), clientID=\(clientID.rawValue)")
        }
    }

    /// A disconnect: its leave chain on the adapter's core (B3-1b, `AdapterFlows.disconnect`),
    /// begun in this segment, so its place on the session's lane and `.membership` is taken
    /// here. Returns when the chain ended: the keeper's leave returned and the player's state
    /// was cleared, or the chain ended first (the core's end). In mail mode (#546 cut 1, A6) it
    /// takes the session's lane only, and returns when the ends it waits for are answered.
    /// Returns false when the land's end answered the caller `.ended` (plan D6; in mail mode an
    /// abandoned land's too, and a leave the keeper answered with its own end): its
    /// leave was cut, not run to its result. A shutdown's progress counts only the others.
    @discardableResult
    func _onDisconnectImpl(sessionID: SessionID, clientID: ClientID, generation: UInt64? = nil, endedAdmission: EndedAdmission? = nil) async -> Bool {
        // The intent only (#1266): the machine stamps the item's ID; a disconnect is unfenced.
        var item = MembershipItem(session: sessionID, joinStart: false)
        item.disconnect = true
        item.byMail = membershipChannel == .mail
        // In the begin's segment (O3): an admission that arrives from here on finds the mark, and one
        // that arrived has its start ahead of this item on the lane.
        if item.byMail, let endedAdmission, endedAdmission.end.membershipItemKey == nil {
            sessionsQuery("onDisconnect", .endBeforeAdmission(sessionID, attempt: endedAdmission.attempt))
        }
        item.clientID = clientID
        item.generation = generation
        // The caller's key, before the item gets its lane ID (plan D5): the owed work answers
        // this slot, and only this one.
        nextDisconnectKey += 1
        let key = nextDisconnectKey
        item.key = key
        let slot = AnswerSlot<Void>()
        disconnectSlots[key] = slot
        defer { disconnectSlots.removeValue(forKey: key) }
        do {
            _ = try await sendAndWait(.disconnect(item), cancellation: .ignoresCancel)
        } catch is DisconnectIgnored {
            // An older connection's disconnect, or one without a client: nothing ended.
            return true
        } catch where slot.result != nil {
            // The land's permanent end answered it `.ended` (plan D6): that answer wins over the
            // refused exit's.
            return false
        } catch {
            logger.error("❌ The disconnect's chain failed", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "error": .string(String(describing: error))
            ])
            return true
        }
        // Committed: the commit's owed work took the slot in its handoff, before this resumed,
        // and answers it once its last entry ran and its logs are out (plan D5, D14).
        if slot.result == nil {
            _ = try? await withCheckedThrowingContinuation { slot.waiter = $0 }
        }
        if case .failure? = slot.result { return false }
        return true
    }

    /// What a session's end removes that is the session's own, before any keeper call: its
    /// connection generation, its tombstone, its in-turn join, its inbound drain, its tickets,
    /// its lag state and its pending action responses. Shared by the disconnect's item and by
    /// a join's end that finds its connection closed (#1097, I1).
    ///
    /// `unbind` runs after the parts that need the membership and before the first core query
    /// (#1069 r1): a query takes the core's mailbox first, and a removal notice stepped there
    /// must find the session unbound, or it retires the session in the middle of its end.

    /// What a player's last session takes with it, after the keeper's leave: the sync cache,
    /// the per-player tables, the recorded clear, the initial-sync marker and the slot. In
    /// the segment that reads the player's sessions. Returns false when another session of
    /// the player keeps them.
    private func clearPlayerStateIfLastSession(_ playerID: PlayerID, endingAttemptOf ending: SessionID? = nil) -> Bool {
        guard members.sessionIDs(for: playerID).isEmpty else { return false }
        // Clear syncEngine cache for disconnected player
        // This ensures reconnection behaves like first connection
        syncEngine.clearCacheForDisconnectedPlayer(playerID)
        perPlayerTables?.clear(playerID)
        recordSyncStreamClear(playerID, outsideTurn: true)
        initialSyncingPlayers.remove(playerID)
        releasePlayerSlotIfUnused(playerID, endingAttemptOf: ending)
        return true
    }

    /// The keeper's leave of a disconnect's plan, which triggers the leave's sync. Awaited by the
    /// leave chain's `keeperLeave` worker, through the keeper port the flows' behavior holds.
    /// A failure of OnLeave is logged and the disconnect goes on. The adapter names the keeper's
    /// entry by generation whenever the plan knows it (`memberEntry`): a direct join's client ID
    /// need not be the transport's, and the keeper's identity leave drops a mismatched one
    /// (#1586). If a host's keeper-only rejoin moved the entry on, the same keeper step falls
    /// back to the plan's IDs, as the identity leave did.
    static func keeperLeave(_ plan: LeavePlan, keeper: any AdapterKeeperPort) async -> (any Error)? {
        guard let playerID = plan.playerID else { return nil }
        do {
            if let memberEntry = plan.memberEntry, plan.attemptInFlight {
                // The in-flight join's own entry, by generation alone: the plan's IDs could
                // name the entry that join inserts.
                try await keeper.leaveEntry(playerID: playerID, generation: memberEntry)
            } else if let memberEntry = plan.memberEntry {
                // By generation, then by the plan's IDs if a host's keeper-only rejoin moved
                // the entry on: one keeper step, no read across an await.
                try await keeper.leaveEntryOrIdentity(playerID: playerID, generation: memberEntry, clientID: plan.clientID, sessionID: plan.sessionID)
            } else if plan.attemptInFlight {
                // Without a generation a leave by identity might remove the in-flight entry.
            } else {
                try await keeper.leave(playerID: playerID, clientID: plan.clientID, sessionID: plan.sessionID)
            }
            return nil
        } catch {
            return error
        }
    }

    /// The callers' answer slots of disconnects, by key (plan D5).
    private(set) var disconnectSlots: [UInt64: AnswerSlot<Void>] = [:]
    /// Disconnect callers answered `.ended` by the land's permanent end (plan D6), counted when
    /// the handoff resumes each slot: a row reads it before awaiting the callers.
    private(set) var disconnectsEndedDelivered = 0
    private var nextDisconnectKey: UInt64 = 0

    /// A disconnect's owed work in flight (plan D4): what its task carries by value.
    struct DisconnectRun {
        let end: DisconnectEnd
        let work: HostWork
        let plan: LeavePlan
        /// The join waiter's prepared failure (plan D3.4, Q2): notified once, by `disconnectEnds`
        /// (its only caller, once per run), after the first entry, whatever the transfer's fate:
        /// it resumes the waiter's continuation, so a second call would resume it twice. nil
        /// when no waiter was left to fail.
        let failed: (() -> Void)?
        /// The joining session's targeted events the handoff dropped and counted, with the total
        /// after them: logged by `disconnectEnds`, outside the handoff (#1740 MF3, C5).
        let droppedEvents: (count: Int, total: Int)
        /// The caller's answer slot, owned by this run from the handoff (plan D5).
        let slot: AnswerSlot<Void>?
    }

    /// The player's queued targeted events stamped at `version`, the player's version the end's
    /// apply read before it invalidated the membership (K2, plan D15). Counted at that captured
    /// version, not the live one: the invalidate moved the player's version on, so a live read
    /// counts none.
    static func droppedPlayerEvents(_ events: PendingEventManager, of playerID: PlayerID, at version: UInt64?) -> Int {
        events.currentPlayerEventCount(for: playerID) { player, stamped in player == playerID && stamped == version }
    }

    /// A disconnect's owed work (#546 B3-1c PR 4, plan D3, D4), in the commit's handoff: its host
    /// work is acquired before its task's launch and closed once, when the task exits; the host
    /// parts of the session's end run here. No core entry and no log here: the task makes them,
    /// after the handoff (C5).
    private func startDisconnect(_ end: DisconnectEnd) -> DisconnectRun {
        let work = beginHostWork(category: .leave)
        let facts = end.facts
        disconnectProfilerCounters?.incrementDisconnects()
        // The player's queued events its invalidate dropped, counted at the version the apply
        // read before it (K2).
        let droppedPlayerEvents = facts.player.map { playerID in
            Self.droppedPlayerEvents(pendingEventManager, of: playerID, at: facts.playerVersion)
        } ?? 0
        let host = finishSessionEndHost(end.session, facts, failingJoinWith: .disconnected, deferringDropLog: true)
        let plan = LeavePlan(sessionID: end.session, clientID: end.clientID, playerID: facts.player,
                             memberEntry: facts.memberEntry, attemptInFlight: facts.attemptInFlight,
                             droppedPlayerEvents: droppedPlayerEvents)
        return DisconnectRun(end: end, work: work, plan: plan, failed: host.failed?.notify,
                             droppedEvents: (host.droppedEvents, eventsDroppedForJoiningSessions),
                             slot: end.key.flatMap { disconnectSlots[$0] })
    }

    /// The task's first answered entry (`.disconnectEnds`), then the waiter's notify and its log,
    /// outside the core. A playerless end finishes here: its log, then its caller's answer.
    @discardableResult
    private func disconnectEnds(_ run: DisconnectRun) async -> Bool {
        await JoinWorkContext.$current.withValue(run.work) {
            await holds.at(.disconnectEndsEntry)
            let end = run.end
            let acked = modelQuery("disconnectEnds", .disconnectEnds(ticket: end.ticket))
            // The join waiter the host part prepared is the session's own: it is answered
            // whatever became of the transfer, or a routed join's flip waits for good.
            if run.droppedEvents.count > 0 { logJoiningEventDrop(run.droppedEvents.count, total: run.droppedEvents.total) }
            if let failed = run.failed {
                failed()
                logFailedJoin(end.session, reason: .disconnected)
            }
            // A transfer the land's permanent end took (plan D6): its caller has `.ended`; no
            // keeper call, no log, no second answer.
            guard case .applied(true)? = acked else { return false }
            #if DEBUG
            traceActionsEnded(end.session, cause: "ownState", .count(end.facts.actionsEnded))
            #endif
            guard end.facts.player == nil else { return true }
            logger.info("Client disconnected (was not joined): session=\(end.session.rawValue)")
            if let slot = run.slot, slot.result == nil { slot.resume(with: .success(())) }
            return true
        }
    }

    /// The keeper's leave of a joined disconnect, every outcome caught (plan D4).
    private func leaveKeeper(_ run: DisconnectRun) async -> (any Error)? {
        let keeper = self.keeper
        return await JoinWorkContext.$current.withValue(run.work) { await Self.keeperLeave(run.plan, keeper: keeper) }
    }

    /// The task's last answered entry (`.leaveCompleted`), reached once whatever the leave's
    /// outcome, then the logs, then the caller's answer (plan D5, D14).
    private func finishDisconnectLeave(_ run: DisconnectRun, failure: (any Error)?) async {
        await JoinWorkContext.$current.withValue(run.work) {
            guard let playerID = run.plan.playerID else { return }
            // A stale or ended ticket (plan D5, D6): nothing written, no log, no answer.
            guard case .applied(true)? = modelQuery("leaveCompleted", .leaveCompleted(ticket: run.end.ticket, player: playerID)) else { return }
            logDisconnectLeave(run.plan, playerID, failure: failure)
            if let slot = run.slot, slot.result == nil { slot.resume(with: .success(())) }
        }
    }

    /// The flush of `.clearPlayerAfterDisconnect`: the player's last-session clear (G6: re-read
    /// in the segment that clears).
    func clearPlayerAfterDisconnect(_ session: SessionID, _ player: PlayerID) {
        _ = clearPlayerStateIfLastSession(player)
    }

    /// The disconnect's logs, after its last entry, on the actor (no core borrow): the leave's
    /// outcome, then whether the player's state went with it.
    private func logDisconnectLeave(_ plan: LeavePlan, _ playerID: PlayerID, failure: (any Error)?) {
        let sessionID = plan.sessionID
        switch failure {
        case nil:
            if logger.logLevel <= .debug {
                logger.debug("Successfully called keeper.leave() for player \(playerID.rawValue)")
            }
        case LandInputRejection.landClosed?:
            // The land started closing during the leave's resolvers, and its drain dropped
            // the OnLeave (#1167): expected during a shutdown, not a handler failure.
            logger.info("OnLeave dropped: the land closed during the leave", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "playerID": .string(playerID.rawValue),
            ])
        case let error?:
            // Log error but don't block disconnection flow
            logger.error("❌ OnLeave handler failed", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "playerID": .string(playerID.rawValue),
                "error": .string(String(describing: error))
            ])
        }
        let otherSessions = members.sessionIDs(for: playerID)
        if otherSessions.isEmpty {
            logger.info("Client disconnected: session=\(sessionID.rawValue), player=\(playerID.rawValue)")
        } else {
            logger.info("Client disconnected; player still has another session, its state is kept", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "playerID": .string(playerID.rawValue),
                "otherSessions": .stringConvertible(otherSessions.count),
                "droppedPlayerEvents": .stringConvertible(plan.droppedPlayerEvents),
                // Logged after the leave's completion entry only, so always true.
                "leaveCompleted": .stringConvertible(true)
            ])
        }
    }

    /// A duration in whole nanoseconds (truncated toward zero), clamped at `Int64`'s range. Taken
    /// in `Int128` from the attoseconds, as `TurnInstant.+` does: `Duration.components` traps
    /// when the seconds don't fit `Int64` (#1176's class).
    static func nanoseconds(_ duration: Duration) -> Int64 {
        let wide = duration.attoseconds / 1_000_000_000
        return wide > Int128(Int64.max) ? .max : wide < Int128(Int64.min) ? .min : Int64(wide)
    }

    /// Join ends refused at their bind because the transport's ledger said
    /// their connection had ended (#1272, #546 B3-4 D1). Diagnostics.
    package private(set) var endedConnectionBindsRefused = 0

    /// Connections refused at `onConnect` because the land had failed (#1563). Diagnostics.
    package private(set) var lateConnectsRefused = 0

    /// Whether the transport's ledger says the connection of `generation` ended (#1272, #546
    /// B3-4 D1): the generation the transport mapped, else the one the caller accepted (B6).
    /// With neither, or a transport that keeps no ledger (`nil`), nothing is known and the bind
    /// goes on as before.
    func connectionEnded(_ generation: UInt64?, of sessionID: SessionID) -> Bool {
        guard let generation else { return false }
        return transport.isLiveConnection(sessionID, generation: generation) == false
    }

    /// Admissions refused in the keeper's step because the transport's ledger said the
    /// connection the start mapped had ended (#546 B3-3d D2d step 2). Diagnostics.
    package private(set) var endedConnectionAdmissionsRefused = 0

    /// Unmapped starts refused before the keeper join because the connection ledger
    /// or the direct session's disconnect marked it ended (#546, #1178).
    package private(set) var joinStartsUnmapped = 0

    /// The ledger read an admission makes (#546 B3-3d D2d step 2): the connection of the
    /// generation captured at the start. A ledgerless transport supplies no generation
    /// and the bind falls back to the connection recorded at admission.
    func mappedConnectionEnded(_ record: JoinAttemptRecord, of sessionID: SessionID) -> Bool {
        connectionEnded(record.startConnectionGeneration, of: sessionID)
    }

    /// Closes `sessionID` from a detached task, only while its connection is the one with
    /// `generation`; with nil, whatever connection has the ID. A transport that doesn't
    /// implement the generation-aware close (the `Transport` default) closes by ID (#531).
    /// `close` is what the connection is closed with: a plain 1000 unless the caller says
    /// otherwise (a supersede whose writer has finished passes `.superseded`, #861). It doesn't
    /// wait for frames queued for the session; `closeSessionBehindQueuedFrames` does (#909).
    func closeSessionDetached(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose = .normal) {
        let transport = self.transport
        detachedClosesInFlight += 1
        guard tracksDetachedClosesForTesting else {
            // Weak: a close that never returns doesn't keep the adapter; an adapter gone by
            // then has no count left to read.
            Task { [weak self] in
                await transport.closeSession(sessionID, with: close, generation: generation)
                await self?.detachedCloseReturned()
            }
            return
        }
        let id = nextDetachedCloseID
        nextDetachedCloseID += 1
        // The Task ends on this actor, after this segment, so the handle is stored before then.
        // Weak: a close that never returns doesn't keep the adapter.
        detachedCloses[id] = Task { [weak self] in
            await transport.closeSession(sessionID, with: close, generation: generation)
            await self?.detachedCloseEnded(id)
        }
    }

    /// Closes `sessionID` behind every frame already queued for it in the outbound writer, with
    /// `close`, only while its connection is the one with `generation` (nil: any), so a frame
    /// queued before the decision reaches the client before the close (#909). The session must
    /// already be ended, so nothing is queued for it after the close. When an ordered close is
    /// already pending for the connection, the transport ignores this one: the first close
    /// decided is the one the client gets (#911).
    ///
    /// Synchronous, and must stay so: the enqueue, the check of its result and the fallback run
    /// in one segment, so no frame is queued for the session and no generation changes between
    /// them. A finished writer refuses the close; it then goes out at once, from a task.
    func closeSessionBehindQueuedFrames(_ sessionID: SessionID, generation: UInt64?, with close: SessionClose) {
        let result = outboundWriter.enqueueClose([ClosingSession(sessionID: sessionID, generation: generation, close: close)])
        guard result == .accepted else {
            closeSessionDetached(sessionID, generation: generation, with: close)
            return
        }
        if tracksDetachedClosesForTesting { queuedCloses.append((sessionID, generation)) }
    }

    private func detachedCloseEnded(_ id: UInt64) {
        detachedCloses[id] = nil
        detachedCloseReturned()
    }

    /// Closes started outside both cores and not yet returned from the transport: the detached
    /// ones (`closeSessionDetached`), tracked or not, and the lag close's (`endAndCloseSession`).
    /// An executor a harness's settle waits for (#1640 F3).
    private(set) var detachedClosesInFlight = 0
    private var detachedClosesIdleWaiters: [CheckedContinuation<Void, Never>] = []

    private func detachedCloseReturned() {
        detachedClosesInFlight -= 1
        guard detachedClosesInFlight == 0 else { return }
        let waiters = detachedClosesIdleWaiters
        detachedClosesIdleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once every detached close has returned from the transport (`AdapterTestPort`).
    func waitForDetachedClosesIdle() async {
        if detachedClosesInFlight == 0 { return }
        await withCheckedContinuation { detachedClosesIdleWaiters.append($0) }
    }

    /// Tests only (#555): whether `closeSessionDetached` keeps each close's handle, so
    /// `waitForDetachedClosesForTesting` can await it. Off in production: no tracking cost.
    private var tracksDetachedClosesForTesting = false
    /// The closes `closeSessionDetached` started while tracking, by id, until each returns.
    private var detachedCloses: [UInt64: Task<Void, Never>] = [:]
    private var nextDetachedCloseID: UInt64 = 0

    /// Tests only (#555): from now on, keep each detached close's handle until it returns.
    package func trackDetachedClosesForTesting() {
        tracksDetachedClosesForTesting = true
    }

    /// The closes `closeSessionBehindQueuedFrames` put in the writer while tracking, with the
    /// connection each is for (#909).
    private var queuedCloses: [(sessionID: SessionID, generation: UInt64?)] = []

    /// Tests only (#909): the closes put behind queued frames (a supersede's) since
    /// `trackDetachedClosesForTesting`, in order. Each one's connection closes once the
    /// transport's drain reaches its marker, after the writer handed it over.
    package func queuedClosesForTesting() -> [(sessionID: SessionID, generation: UInt64?)] {
        queuedCloses
    }

    /// Wait until detached closes started since tracking began have returned from the transport.
    package func waitForDetachedClosesForTesting() async {
        while let task = detachedCloses.values.first { // unordered: concurrent-order-not-observable
            await task.value
        }
    }

    /// The realtime adapter's rule for a player's sessions (#531): newest wins.
    package let sessionPerPlayerPolicy: SessionPerPlayerPolicy = .replaceOld

    /// Applies `sessionPerPlayerPolicy` for `sessionID`, the player's newest session. Both join
    /// paths call it, in the segment that makes the session a member.
    private func applySessionPerPlayerPolicy(to playerID: PlayerID, keeping sessionID: SessionID, clears: SyncStreamClearSink? = nil) -> Bool {
        switch sessionPerPlayerPolicy {
        case .replaceOld:
            supersedeSessions(of: playerID, keeping: sessionID, clears: clears)
        }
    }

    /// `endSessionTicketsForTeardown` calls so far (tests: which instance a shutdown reached).
    package private(set) var teardownTicketEnds = 0

    /// Ends every session ticket, at the land's teardown: work still holding one (an initial
    /// sync) commits nothing for the destroyed land. `permanent` (only `onLandDestroyed`, #546
    /// B3-1c PR 4 plan D6): the same step first ends the membership for good
    /// (`AdapterMachine.endMembershipForLand`), before the ticket sweep; the epoch-only caller
    /// (a host's abandonment) never passes it.
    package func endSessionTicketsForTeardown(permanent: Bool = false) {
        teardownTicketEnds += 1
        // Z (§R6.3): latched before the core send, which steps pending mail first, so a join
        // answer decided in that step reads the land as closing (C-M4).
        landClosingLatch = true
        // By session ID (#1580): the failures resolve and log in this order. A host table (the
        // waiters), read before the one query.
        let failing = joinWaiters.keys.sorted(by: { $0.rawValue < $1.rawValue })
        // One query (#546 B3-1c PR 1 commit 4d, plan §2.4): every ticket, the membership epoch
        // (G1: a join start that hasn't run never runs), every lag record and inbound queue
        // (a frame a drain has popped is dropped when its dispatch's entry check finds its
        // queue gone), and the joins' failed marks, in its step; no take between them.
        if case .count(let dropped)? = modelQuery("endSessionTicketsForTeardown", .teardownEnds(failing: failing, permanent: permanent, landFailed: outputGate.isClosed)) {
            inboundDroppedForJoiningSessions += dropped
        }
        for sessionID in failing {
            failInTurnJoin(sessionID: sessionID, reason: .landClosed, writesModel: false)
        }
    }

    // MARK: - Outbound target expansion

    /// Joined sessions of this land, for `.broadcast` frames.
    func joinedSessionIDs() -> [SessionID] {
        members.allJoinedEntries().map(\.sessionID)
    }

    /// Whether `sessionID` is admitted and waiting for its initial sync (`joiningSessions`).
    func isJoining(_ sessionID: SessionID) -> Bool {
        isJoiningRecorded(sessionID)
    }

    /// Whether `sessionID` is admitted by a join that completes in a turn and hasn't flipped.
    func isJoiningInTurn(_ sessionID: SessionID) -> Bool {
        isJoining(sessionID)
    }

    /// This land's sessions of `playerID`, for `.player` frames.
    func membershipSessionIDs(for playerID: PlayerID) -> [SessionID] {
        members.sessionIDs(for: playerID)
    }

    // MARK: - Admission (#69)

    /// Admits `sessionID` as joining `playerID`: membership, player slot and the `.joining`
    /// mark, in one synchronous segment. Returns `.admittedCompletesInTurn` on success.
    /// If the builder throws, closes the gate, notes the failure and
    /// returns `.notAdmitted`. The supersession, membership and slot writes already made stay
    /// in place until the land's failure ends them.
    ///
    /// One session per player, newest wins (#92): the player's other sessions are superseded in
    /// the same segment (`supersedeSessions`), so there is never a moment with two members.
    private func admitJoining(
        sessionID: SessionID,
        playerID: PlayerID,
        authInfo: AuthenticatedInfo?,
        ticket: SenderTicket,
        inTurn: (joinSequence: Int64?, joinResponse: @Sendable (PlayerID, Int32) throws -> Data, joinDeadline: ContinuousClock.Instant?, attemptEnd: JoinAttemptEnd?),
        clears: SyncStreamClearSink? = nil
    ) -> JoinAdmission {
        guard applySessionPerPlayerPolicy(to: playerID, keeping: sessionID, clears: clears) else { return .notAdmitted }
        // In the keeper's step: a nested query, no take.
        sessionsQuery("admitJoining", .registerPlayer(sessionID, playerID, ticket: ticket))
        if let authInfo { authInfoBySession[sessionID] = authInfo }
        // Allocate playerSlot (uses playerID as accountKey by default)
        let slot = allocatePlayerSlot(accountKey: playerID.rawValue, for: playerID)
        // The new ticket replaces the session's current one: a drain of an earlier join's
        // frames ends with it, counted (#1609, Codex S; the old drain's ticket check did this).
        endInboundQueue(sessionID)
        guard case .ticket(let ticket)? = sessionsQuery("issueSessionTicket", .issueTicket(sessionID)) else { return .notAdmitted }
        let response: Data
        do {
            response = try inTurn.joinResponse(playerID, slot)
        } catch {
            // R3, #1714, #1775. The close is the join's answer, noted before the failure's mail:
            // the router makes it when the join's caller returns.
            inTurn.attemptEnd?.noteClose(.owed(.landFailed))
            // The keeper takes failure mail immediately after admission, before OnJoin.
            closeAndNoteOutsideTurn(LandFailure(
                kind: .responseEncode, detail: "JoinResponse did not encode",
                position: LandFailurePosition(stage: .input)
            ))
            return .notAdmitted
        }
        nextInTurnJoinOrder += 1
        let flip = InTurnJoin(
            joinSequence: inTurn.joinSequence,
            order: nextInTurnJoinOrder,
            joinResponse: response,
            consumed: inTurn.joinSequence == nil
        )
        startJoinWaiter(sessionID: sessionID, ticket: ticket, joinDeadline: inTurn.joinDeadline, attemptEnd: inTurn.attemptEnd)
        // In the keeper's step: a nested query, no take.
        joiningHosts[sessionID] = JoiningHost(ticket: ticket, attemptEnd: inTurn.attemptEnd)
        sessionsQuery("admitJoining", .recordJoining(sessionID, JoiningDecision(playerID: playerID, playerSlot: slot, ticket: ticket, inTurn: flip)))
        return .admittedCompletesInTurn
    }

    /// The waiter of an in-turn join and its timeout. The timeout runs through the membership
    /// queue and acts only while the admission's ticket is current and the session still joins.
    /// So it is a lower bound: another join's resolvers ahead in the queue can delay it, and a
    /// sync that commits meanwhile still flips the join (the late timeout then does nothing).
    ///
    /// The flip waits for what is left of the join's budget (`JOIN_TIMEOUT_MS`, #104), from the
    /// router's deadline, or, for a join admitted without one, from now; the deprecated
    /// `JOIN_FLIP_TIMEOUT_MS` still caps it. No budget and no cap: no timeout.
    /// A flip waiter's timeout: the test override, else what is left of the join budget; nil for
    /// none. An explicit `.zero` override is "no timeout" (#555), as the router's join budget
    /// override is; a `.zero` left of an expired deadline still times out at once.
    static func joinFlipTimeout(override: Duration?, deadline: ContinuousClock.Instant?) -> Duration? {
        if override == .zero { return nil }
        return override ?? JoinTimeoutConfig.flipWait(deadline: deadline)
    }

    /// The router's answer still owed for a routed attempt whose flip waiter exists (#546 B3-3d
    /// §R6.2, #1451), keyed by session and naming the attempt by identity. Set with the waiter;
    /// taken once, by whichever owner ends the attempt first: the flip commit (a success), the
    /// supersede (its JOIN_DENIED), a close (4016, the writer's drop, `endAndCloseSession`), the
    /// disconnect, or the router's final frame. Every frame-sending owner takes before it sends,
    /// so the attempt gets exactly one answer, whatever `endedSessions` (bounded) still holds.
    ///
    /// Model state since #546 B3-1c PR 1 (`AdapterSessions.routerAnswerOwed`, by start key); the
    /// `JoinAttemptEnd` objects stay here, by the same key.
    private var routerAnswerEnds: [UInt64: JoinAttemptEnd] = [:]

    /// The attempt whose router answer `sessionID` owes (tests, and the owners that prebuild an
    /// answer from it).
    func owedRouterAnswer(of sessionID: SessionID) -> JoinAttemptEnd? {
        sessionsRead({ $0.routerAnswerOwed[sessionID] }).flatMap { routerAnswerEnds[$0] }
    }

    func dropRouterAnswerHost(_ key: UInt64?) {
        if let key { routerAnswerEnds.removeValue(forKey: key) }
    }

    /// Takes `sessionID`'s owed router answer when it names `attemptEnd`. False: another owner
    /// took it first (or a newer attempt owns the entry), so the caller sends nothing.
    func takeRouterAnswer(_ sessionID: SessionID, attemptEnd: JoinAttemptEnd) -> Bool {
        guard let key = attemptEnd.membershipItemKey,
              case .took(let took)? = sessionsQuery("takeRouterAnswer", .takeRouterAnswer(sessionID, startKey: key)) else { return false }
        if took { routerAnswerEnds.removeValue(forKey: key) }
        return took
    }

    /// A flip waiter's deadline: the router's, or, for a join admitted without one, the join
    /// budget in effect from now (`JoinTimeoutConfig.currentBudget`, #1536). Nil: none.
    static func flipDeadline(joinDeadline: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
        joinDeadline ?? JoinTimeoutConfig.currentBudget.map { now + $0 }
    }

    /// The last flip timeout arm's ID (`.flipTimer`, #1625 C3).
    private var nextFlipTimerArm: UInt64 = 0

    private func startJoinWaiter(sessionID: SessionID, ticket: SessionTicket, joinDeadline: ContinuousClock.Instant?, attemptEnd: JoinAttemptEnd?) {
        joinWaiters[sessionID]?.resolve(.failure(.superseded), on: self)
        let waiter = JoinWaiter(ticket: ticket, attemptEnd: attemptEnd)
        joinWaiters[sessionID] = waiter
        if let attemptEnd {
            // Every end that reaches a start has its start key (plan §1.2, P3; row S1).
            guard let key = attemptEnd.membershipItemKey else {
                preconditionFailure("an owed router answer for an attempt with no start key (#546 B3-1c PR 1, S1)")
            }
            routerAnswerEnds[key] = attemptEnd
            // A replaced obligation's end goes with it (Review SHOULD-3).
            if case .owedKey(let replaced?)? = sessionsQuery("startJoinWaiter", .oweRouterAnswer(sessionID, startKey: key)) {
                dropRouterAnswerHost(replaced)
            }
        }
        let deadline = Self.flipDeadline(joinDeadline: joinDeadline)
        guard let timeout = Self.joinFlipTimeout(override: joinFlipTimeoutForTesting, deadline: deadline) else { return }
        // A timer of the adapter's core, on its clock (#1625 C3), due at what is left of the budget
        // from now, read here once: a nested arm the core takes later doesn't move it. A send, not
        // `turn.timer`: this runs in the keeper's in-step admission, outside any step of the
        // adapter's core.
        let due = coreClock.now + timeout
        nextFlipTimerArm += 1
        let arm = nextFlipTimerArm
        #if DEBUG
        commitSeamsForTesting.removeValue(forKey: .beforeFlipTimerArm)?(self)
        #endif
        coreSend("armFlipTimeout", .armFlipTimeout(arm: arm, sessionID, ticket: ticket, due: due))
        waiter.timeoutArm = arm
        #if DEBUG
        _ = adapterTraceForTesting?(.flipTimer(arm: arm, due: due))
        #endif
    }

    /// The flip timeout's chain, from the core timer's fire (`.flipTimeoutDue`): the same chain
    /// the timeout ran before it moved onto the core's clock, through the membership queue.
    func startFlipTimeout(sessionID: SessionID, ticket: SessionTicket) {
        Task { await self.runFlipTimeout(sessionID: sessionID, ticket: ticket) }
    }

    /// The timer's admission waits its turn on its session's lane.
    private func runFlipTimeout(sessionID: SessionID, ticket: SessionTicket) async {
        var item = MembershipItem(session: sessionID, joinStart: false)
        item.flipTimeout = true
        item.flipTicket = ticket
        _ = try? await sendAndWait(.membership(item), cancellation: .ignoresCancel)
    }

    /// Tests only: `sessionID`'s flip timeout as its timer would run it, under the ticket its
    /// current waiter was armed with (#546 B3-2c); it returns once its chain ended, and may run
    /// after a newer admission of the session. Nil: no waiter.
    package func flipTimeoutForTesting(_ sessionID: SessionID) -> (@Sendable () async -> Void)? {
        guard let ticket = joinWaiters[sessionID]?.ticket else { return nil }
        return { [weak self] in await self?.runFlipTimeout(sessionID: sessionID, ticket: ticket) }
    }

    /// The router's join budget ran out before it saw the session's admission (#104). Decided
    /// here, in one segment, by where the admission is. One not started (not yet enqueued, or
    /// queued in the membership queue) is ended: `attemptEnd` is marked, so it is refused when it
    /// runs, before the keeper's join, and `finalFrame` goes out as the session's last
    /// frame, with the close behind it; returns true. One already in the keeper's join, or
    /// done, is left alone (false): the keeper's state already changed or is changing, its
    /// resolvers are bounded by their own deadline, and an in-turn join's flip waits for what is
    /// left of the budget. So is one whose keeper join returned (or threw) before the router saw
    /// it (the attempt's stage past `ledgerRead`): the router's handler answers with its outcome.
    ///
    /// - Parameter connectionGeneration: The connection the router accepted for the session. The
    ///   session was never admitted, so the adapter has none recorded: the final frame and every
    ///   close carry this one, and act only on that connection (#531). Nil: by ID.
    func endJoinBeforeAdmission(
        _ sessionID: SessionID,
        finalFrame: EncodedFrame?,
        attemptEnd: JoinAttemptEnd,
        connectionGeneration: UInt64? = nil
    ) -> Bool {
        answerJoinBudget(sessionID, finalFrame: finalFrame, attemptEnd: attemptEnd, connectionGeneration: connectionGeneration) == .ended
    }

    /// What the adapter did with a join whose budget ran out (`answerJoinBudget`).
    enum JoinBudgetAnswer {
        /// The admission hadn't started: it is ended here, and the final frame went out.
        case ended
        /// In the keeper's join and not admitted: the join was cancelled, and its handler
        /// answers when the keeper does (#1097, I1). Before its insert the keeper voids it.
        case cancelled
        /// Admitted, or done: left to the join's handler.
        case leftToHandler
    }

    /// `endJoinBeforeAdmission`, with its third answer.
    func answerJoinBudget(
        _ sessionID: SessionID,
        finalFrame: EncodedFrame?,
        attemptEnd: JoinAttemptEnd,
        connectionGeneration: UInt64? = nil,
        admissionInFlight: UInt64? = nil
    ) -> JoinBudgetAnswer {
        // The decision is the adapter's step (#1746 §5.9, 1c-0 B1): the records' checks, the
        // attempt's locked `expire()` and the queued start's end, in one step. What it decided is
        // carried out here, in the same segment, as before.
        // In mail mode the step reads the adapter's records; of the shared end only its start key.
        let byMail = membershipChannel == .mail
        let expiry: AdapterMachine.Query = byMail
            ? .mailedJoinBudgetExpired(sessionID, startKey: attemptEnd.membershipItemKey, admissionInFlight: admissionInFlight)
            : .joinBudgetExpired(sessionID, attemptEnd)
        guard case .joinBudget(let decision)? = modelQuery("answerJoinBudget", expiry) else {
            return .leftToHandler
        }
        switch decision {
        case .voided:
            // Ended under the lock in the step, not through a cancel of the join's task: the
            // keeper reads the flag at each step before its insert, and the wake makes a parked
            // join read it. After the decision, as before. The handler still answers with the
            // outcome; a pre-insert void reads as the timeout. By mail the step posted the end.
            if !byMail { keeper.wakeVoidedJoins() }
            return .cancelled
        case .leftToHandler(let ensureWake):
            // `admitted` or later, or not this expiry's: left to the handler. Already ended by
            // another ender at `keeperStarted`: its wake is ensured (the coalescing setter posts
            // only when no void is pending).
            if ensureWake { keeper.wakeVoidedJoins() }
            return .leftToHandler
        case .timedOut:
            break
        }
        if let finalFrame {
            // The router's join error, with the kind of the encoder that wrote it.
            sendFinalFrameAndClose(finalFrame.data, kind: finalFrame.kind, to: sessionID, generation: connectionGeneration)
        } else {
            sessionsQuery("answerJoinBudget", .markEnded(sessionID))
            closeSessionDetached(sessionID, generation: connectionGeneration)
        }
        return .ended
    }

    /// `emit`, now, or when the sync commit in progress ends (#1105): a log handler runs no
    /// earlier than the end of the commit it reports from.
    func logAfterCommit(_ emit: @escaping () -> Void) {
        if commitLogs != nil {
            commitLogs?.append(emit)
        } else {
            emit()
        }
    }

    /// Fails an in-turn join with `reason`: its waiter resumes with it, and the session never
    /// flips. The record stays (the session remains excluded from recipients) until the
    /// session's disconnect removes it; `removeRecord` removes it now.
    ///
    /// `writesModel` false: the caller writes the record's plain part in its own query (a site
    /// that must not take the mailbox here, #1069 r1, or a batch).
    private func failInTurnJoin(sessionID: SessionID, reason: JoinFlipError, removeRecord: Bool = false, writesModel: Bool = true) {
        guard let waiter = failingWaiter(sessionID, reason: reason, removeRecord: removeRecord, writesModel: writesModel) else { return }
        // Resolved first, then logged (#1711 r1), as `finishSessionEnd`.
        waiter.resolve(.failure(reason), on: self)
        logFailedJoin(sessionID, reason: reason)
    }

    private func failingWaiter(_ sessionID: SessionID, reason: JoinFlipError, removeRecord: Bool, writesModel: Bool = true) -> JoinWaiter? {
        // The failed mark first, before the discards (Review N2 on #546 B3-1c PR 1): its take
        // then precedes every write of the site.
        if writesModel, !removeRecord { sessionsQuery("failInTurnJoin", .markJoinFailed(sessionID, AttemptAdmissionFailure(reason))) }
        discardHeldEvents(of: sessionID, includingQueued: removeRecord)
        discardDeferredInbound(of: sessionID)
        if writesModel, removeRecord {
            sessionsQuery("failInTurnJoin", .dropJoining(sessionID))
            joiningHosts.removeValue(forKey: sessionID)
        }
        guard let waiter = joinWaiters[sessionID], waiter.result == nil else { return nil }
        noteLandFailureClose(of: waiter, sessionID)
        inTurnJoinFailures[reason, default: 0] += 1
        return waiter
    }

    /// A flip's waiter is about to fail, for any reason but a supersede, a host's removal or a
    /// disconnect, which end the session themselves. Once the land has failed, its close is the answer
    /// whatever ended the waiter (#1775). Before the waiter resolves: its router reads the close at once.
    private func noteLandFailureClose(of waiter: JoinWaiter, _ sessionID: SessionID) {
        noteLandFailureClose(waiter.attemptEnd, closed: isEnded(sessionID) || joinAttempt(of: sessionID)?.closed == true)
    }

    /// An admitted join, not flipped, ends with its land: if the land failed, its answer is the
    /// failure's close (#1775). A land that ended without failing leaves the gate open, and its joins
    /// are told to retry. `closed`: the connection had its close already, for whatever reason. That
    /// close may still wait in the writer behind its frame, and the failure's must not overtake it.
    private func noteLandFailureClose(_ attemptEnd: JoinAttemptEnd?, closed: Bool) {
        if outputGate.isClosed { attemptEnd?.noteClose(closed ? .made : .owed(.landFailed)) }
    }

    private func logFailedJoin(_ sessionID: SessionID, reason: JoinFlipError) {
        let logger = self.logger
        logAfterCommit {
            logger.info("Join failed before it completed", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "reason": .string("\(reason)"),
            ])
        }
    }

    /// The router answered the flip of `attemptEnd`'s join (#546 B3-3c): its resolved waiter is
    /// no longer kept, as `awaitJoined` drops the waiter it returned from. A newer attempt's
    /// waiter, or one not yet resolved, stays.
    func forgetFlipWaiter(_ sessionID: SessionID, attemptEnd: JoinAttemptEnd) {
        guard let waiter = joinWaiters[sessionID], waiter.attemptEnd === attemptEnd, waiter.result != nil else { return }
        joinWaiters.removeValue(forKey: sessionID)
    }

    /// Waits until the in-turn join of `sessionID` flips (returns) or fails (throws
    /// `JoinFlipError`). Returns at once when the session has no such join.
    public func awaitJoined(sessionID: SessionID) async throws {
        guard let waiter = joinWaiters[sessionID] else { return }
        defer {
            if joinWaiters[sessionID] === waiter { joinWaiters.removeValue(forKey: sessionID) }
        }
        if let result = waiter.result {
            try result.get()
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if let result = waiter.result {
                continuation.resume(with: result.mapError { $0 as any Error })
            } else {
                waiter.continuation = continuation
            }
        }
    }

    /// Ready in-turn joins (consumed, registered, current), first in first out, at most `limit`.
    private func readyInTurnJoins(limit: Int) -> [(sessionID: SessionID, joining: JoiningSession)] {
        guard !joinFlipHeldForTesting else { return [] }
        return allJoining()
            .filter { entry in
                guard entry.joining.inTurn.isReadyToFlip else { return false }
                return isTicketCurrent(entry.joining.ticket)
            }
            .sorted { $0.joining.inTurn.order < $1.joining.inTurn.order }
            .prefix(limit)
            .map { $0 }
    }

    /// `LandKeeperTransport.noteJoinInputsConsumed`, on the keeper's executor.
    func noteJoinInputsConsumedIsolated(_ results: [JoinInputResult]) {
        for result in results {
            sessionsQuery("noteJoinInputsConsumed", .markJoinConsumed(sequence: result.sequence))
        }
    }

    /// Whether `sessionID`'s in-turn join has registered with the transport (tests only).
    func isInTurnJoinRegisteredForTesting(_ sessionID: SessionID) -> Bool {
        joiningSession(of: sessionID)?.inTurn.transportRegistered == true
    }

    /// Whether a join is ready to flip (tests only).
    func hasJoinsAwaitingSyncForTesting() -> Bool {
        hasJoinsAwaitingSyncIsolated()
    }

    /// `LandKeeperTransport.hasJoinsAwaitingSync`, on the keeper's executor.
    func hasJoinsAwaitingSyncIsolated() -> Bool {
        // The same joins `readyInTurnJoins` hands the phase: with the flip held there are none,
        // and a join the phase can't flip must not read as awaiting, or every committed phase
        // re-arms a join sync turn at once (a busy loop that, on the core, outlives the land).
        guard !joinFlipHeldForTesting else { return false }
        return allJoining().contains { entry in
            entry.joining.inTurn.isAwaitingJoinSync && isTicketCurrent(entry.joining.ticket)
        }
    }

    /// Sessions superseded by a newer join of their player so far.
    private(set) var supersededSessionCount = 0
    /// Router joins refused as stale before the keeper's join (`staleJoinAttempt`, #97), and
    /// joins not admitted because an earlier connection still holds their session ID (#1159).
    package private(set) var staleJoinAttemptsRefused = 0
    /// #1295: direct join starts refused because their `joinDeadline` passed while they waited
    /// for the membership order.
    package private(set) var joinStartDeadlineRefusals = 0
    /// #1295: queued join starts a router budget's expiry ended before their commit.
    package var joinStartsEndedByExpiry: Int { core.read { $0.joinStartsEndedByExpiry } }
    /// #1295: starts the expiry found past their commit and kept (refused at `isEnded`).
    package var joinStartEndsKeptAfterCommit: Int { core.read { $0.joinStartEndsKeptAfterCommit } }

    /// Ends every session of `playerID` other than `sessionID` (newest wins, #92). For the game
    /// this is OnLeave then OnJoin: the keeper's join already left the old entry. Here, in the
    /// admission segment:
    /// - each old session leaves the membership (it stops being a recipient and its inbound
    ///   finds no player), is ended (its frames are dropped) and its connection is closed; its
    ///   later disconnect callback finds no membership, so it clears nothing and doesn't leave
    ///   the keeper again; the close is 4017 `superseded` (#861), so the client can tell it from
    ///   a plain close;
    /// - an old session still joining loses its mark;
    /// - the player's per-player sync state (cache, firstSync mark, initial-sync mark) is
    ///   cleared, and the clear recorded, so the new session's firstSync starts from empty like
    ///   a first join. The player slot is kept.
    private func supersedeSessions(of playerID: PlayerID, keeping sessionID: SessionID, clears: SyncStreamClearSink? = nil) -> Bool {
        let superseded = members.sessionIDs(for: playerID).filter { $0 != sessionID }
        guard !superseded.isEmpty else { return true }
        for old in superseded {
            guard endSupersededSession(old, of: playerID, newSessionID: sessionID) else { return false }
        }
        syncEngine.clearCacheForDisconnectedPlayer(playerID)
        perPlayerTables?.clear(playerID)
        recordSyncStreamClear(playerID, into: clears)
        initialSyncingPlayers.remove(playerID)
        return true
    }

    private(set) var supersedeEntryRefusedAfterTake = 0
    /// Test hooks (rows #1705, item 3): nil unless a test sets them, in both configurations, so
    /// their rows also run in release (#1711).
    enum SupersedeRefusal { case preflight, afterTake }
    var supersedeRefusalForHarness: SupersedeRefusal?
    var afterSupersedePreflightForHarness: (@Sendable () -> Void)?

    private func refuseSupersede(afterTake: Bool) -> Bool {
        if afterTake { supersedeEntryRefusedAfterTake += 1 }
        closeAndNoteOutsideTurn(LandFailure(
            kind: .keeperReentry, detail: "Supersede cleanup entry refused (after take: \(afterTake))",
            position: LandFailurePosition(stage: .input)
        ))
        return false
    }

    /// Ends one superseded session: see `supersedeSessions`.
    private func endSupersededSession(_ old: SessionID, of playerID: PlayerID, newSessionID: SessionID?) -> Bool {
        guard !refusesNestedCoreEntry("endSupersededSession", .query) else { return false }
        guard !core.isInSegment, acceptsEntry(in: domain) else { return refuseSupersede(afterTake: false) }
        if supersedeRefusalForHarness == .preflight { return refuseSupersede(afterTake: false) }
        afterSupersedePreflightForHarness?()
        #if DEBUG
        noteTakeProbeForTesting("supersede", "start")
        #endif

        // One query (#546 B3-1c PR 1 commit 4c, plan §2.4): `.endSuperseded`'s step unbinds the
        // session and ends its own state, timer, queue, lag and actions, and owes the close. The
        // owed answer's denial is prebuilt from a read here and goes only if the step finds the
        // same attempt still owing it (a mail stepped at the take that changed it drops it).
        let owedKey = sessionsRead({ $0.routerAnswerOwed[old] })
        let denial = owedKey.flatMap { routerAnswerEnds[$0] }?.supersededAnswer
        let arm = joinWaiters[old]?.timeoutArm
        #if DEBUG
        noteTakeProbeForTesting("supersede", "step")
        #endif
        let request = AdapterMachine.Query.endSuperseded(old, denial: denial, owedKey: owedKey, arm: arm)
        let result = supersedeRefusalForHarness == .afterTake ? nil : checkedQuery(request, in: domain)
        // Refused after its take, its model records stay (Review N5): the land closes here. The
        // join waiter's arm, read above, fires into a failed land; its round finds no record.
        guard case .sessionEnded(let ended)? = result else { return refuseSupersede(afterTake: true) }
        // Ended by another owner at this query's take (row D-mail): nothing more here.
        guard let facts = ended else { return true }
        #if DEBUG
        traceActionsEnded(old, cause: "serverClosed", .count(facts.actionsEnded))
        #endif
        #if DEBUG
        noteTakeProbeForTesting("supersede", "after")
        #endif
        finishSessionEnd(old, facts, failingJoinWith: .superseded)
        #if DEBUG
        noteTakeProbeForTesting("supersede", "end")
        #endif
        supersededSessionCount += 1
        // Written at once, unless a sync commit is in progress (then when it ends). In a kick's
        // retirement no commit is in progress, so the line is written inside the keeper's step.
        let total = supersededSessionCount
        logAfterCommit { [logger] in
            logger.info("Session superseded by a newer join of its player", metadata: [
                "playerID": .string(playerID.rawValue),
                "supersededSessionID": .string(old.rawValue),
                "newSessionID": .string(newSessionID?.rawValue ?? "(the takeover in flight)"),
                "supersededTotal": .stringConvertible(total),
            ])
        }
        return true
    }

    /// A keeper entry, by its player and generation.
    struct EntryOfPlayer: Hashable {
        let player: PlayerID
        let generation: Epoch
    }

    /// The entries a join answer's owed leave is removing (#1069), from the keeper call until
    /// its return: the retire leaves those to the answer, whose own path ends the session (the
    /// router's final frame and close, the land's teardown, or whatever ended its ticket). The
    /// return drops the mark after a core entry has taken the mailbox (`leaveForJoinAnswer`),
    /// so both a removal and a snapshot can see the mark before the return.
    private var ownEntryLeaves: Set<EntryOfPlayer> = []
    #if DEBUG
    /// One-shot placement of a pending removal after the leave hop, before its explicit receive.
    var beforeOwnLeaveReceiveForTesting: (@Sendable (isolated TransportAdapter) -> Void)?
    #endif

    /// Sessions closed with 4018 because the host removed their player's keeper entry (#1069).
    package private(set) var sessionsRemovedByHost = 0

    /// Expand a snapshot in membership order. A join can bind after the keeper issued
    /// the snapshot, so only generations covered by its watermark are candidates.
    func reconcileEntries(_ entries: [PlayerID: Epoch], mark: Epoch) {
        var seen: Set<EntryOfPlayer> = []
        for (session, player) in members.allJoinedEntries() {
            guard case .entry(let generation) = members.admittedTicket(for: session),
                generation <= mark, entries[player] != generation,
                seen.insert(EntryOfPlayer(player: player, generation: generation)).inserted else { continue }
            retireSessions(of: player, entry: generation)
        }
    }

    /// The keeper removed `playerID`'s entry of `generation` (#1069; the flush of the machine's
    /// `.retireSessionsOfEntry`). Every session the coordinator holds bound to exactly that
    /// entry is ended as a supersede ends its old session, with `removedByHost` and the 4018
    /// close; when it was the player's last, the player's own state goes too.
    ///
    /// The compare is on the stored ticket, `.entry(generation)`: a binding of another
    /// generation and other players' sessions are kept. The adapter's own leave,
    /// disconnect or supersede unbinds its session before the notice is stepped, so then this
    /// finds nothing. A join answer's owed leave is skipped by its mark (`ownEntryLeaves`).
    /// From the closing latch on, the teardown owns every session's end, so a retire does
    /// nothing. A nested entry into the adapter's core (a keeper step's port call) takes no mail
    /// and delivers its products after the keeper's borrow (#1625), so a retire never runs
    /// inside a keeper step. It makes no keeper membership call (the binding names exactly one entry,
    /// so there is no identity fallback); its only keeper call is the sync stream's clear in
    /// `clearPlayerStateIfLastSession`, as the `.clearPlayerAfterJoinLeave` flush makes it.
    func retireSessions(of playerID: PlayerID, entry generation: Epoch) {
        // A join answer's own leave of the entry: its decision answered the join already.
        if ownEntryLeaves.contains(EntryOfPlayer(player: playerID, generation: generation)) {
            #if DEBUG
            _ = adapterTraceForTesting?(.ownLeaveMark(playerID, generation, byRetire: true, removed: false))
            #endif
            return
        }
        // The land's end owns every session's end from its latch on (the teardown's close).
        if landClosingLatch { return }
        // A retire matches only .entry(g). The kick's in-step retirement ends the old
        // session with 4017 through endSupersededSession, which unbinds before its first
        // mailbox-taking query. The kick's .removed(p, g) then finds no matching binding.
        let retired = members.sessionIDs(for: playerID).filter {
            members.admittedTicket(for: $0) == .entry(generation)
                && joiningSession(of: $0)?.inTurn.ownLeaveReturned != true
        }
        guard !retired.isEmpty else { return }
        #if DEBUG
        if adapterTraceForTesting?(.retireMatch(playerID, generation, retired)) == true { return }
        #endif
        // The pick is the host's read; each end re-checks it in its step (#1711 r1 MF2), so a
        // session a flush stepped at an earlier end's take already retired isn't ended twice.
        // The counts and logs run after the loop, on what the steps ended (#1705).
        var ended: [SessionID] = []
        for session in retired {
            if endServerClosedSession(session, of: playerID, entry: generation, reason: .removedByHost, close: .removedByHost, answer: { $0.removedAnswer }) {
                ended.append(session)
            }
        }
        for session in ended {
            sessionsRemovedByHost += 1
            let total = sessionsRemovedByHost
            logAfterCommit { [logger] in
                logger.info("Session closed: the host removed its player from the land", metadata: [
                    "playerID": .string(playerID.rawValue),
                    "sessionID": .string(session.rawValue),
                    "entryGeneration": .stringConvertible(generation.rawValue),
                    "removedByHostTotal": .stringConvertible(total),
                ])
            }
        }
        _ = clearPlayerStateIfLastSession(playerID)
    }

    /// Ends a bound session the host removes (4018): its join, inbound queue,
    /// membership, ticket and lag state, with `reason` for a join still in progress and `close`
    /// for its connection. The player's own state is the caller's.
    ///
    /// No mailbox-taking query before the binding is gone (#1069 r1): every core query takes the
    /// mailbox first, and a removal notice stepped there would retire this session a second time.
    /// Whether its step ended the session: refused when it is no longer bound to `playerID`
    /// under `entry` (another end retired it first).
    @discardableResult
    private func endServerClosedSession(
        _ old: SessionID, of playerID: PlayerID, entry: Epoch, reason: JoinFlipError, close: SessionClose,
        answer prebuilt: (JoinAttemptEnd) -> Data?
    ) -> Bool {
        // One query, the site's first statement (#546 B3-1c PR 1 commit 4c, plan §2.4): the
        // unbind and the session's own state are its step, its join waiter's flip timer too;
        // everything after it is host work on what the step returned. Its caller is the flush
        // of a keeper notice (`retireSessions`), in the segment.
        #if DEBUG
        noteTakeProbeForTesting("serverClosed", "start")
        #endif
        let arm = joinWaiters[old]?.timeoutArm
        #if DEBUG
        noteTakeProbeForTesting("serverClosed", "step")
        #endif
        // Refused, the land has failed: the arm fires into a failed land; its round finds no record.
        guard case .sessionEnded(let facts?)? = modelQuery("endServerClosedSession", .endSession(old, generation: nil, marksAttemptLeft: false, flipArm: arm,
                                                 entry: EntryGuard(player: playerID, generation: entry), clearsInboundClosed: false,
                                                 failing: AttemptAdmissionFailure(reason))) else { return false }
        let generation = facts.closeGeneration
        #if DEBUG
        traceActionsEnded(old, cause: "serverClosed", .count(facts.actionsEnded))
        #endif
        #if DEBUG
        noteTakeProbeForTesting("serverClosed", "after")
        #endif
        // A routed in-turn join whose router answer was still owed carries that answer,
        // prebuilt, with the close (#1443); the step took it, so the router's later answer finds
        // it taken and sends nothing (#1451).
        let answer = facts.owedKey.flatMap { routerAnswerEnds[$0] }.flatMap(prebuilt)
        finishSessionEnd(old, facts, failingJoinWith: reason)
        // The join's JOIN_DENIED and the close as one writer element, so the close can't
        // overtake it (#1443). Delivery is the writer's: refused, the close goes out detached.
        let answered = answer.map { data in
            #if DEBUG
            noteOutboundInputForTesting([SessionFrame(data: data, sessionID: old, connectionGeneration: generation, kind: .text)])
            #endif
            let result = outboundWriter.enqueue(
                [SessionFrame(data: data, sessionID: old, connectionGeneration: generation, kind: .text)],
                closingSessions: [ClosingSession(sessionID: old, generation: generation, close: close)]
            )
            if result != .accepted {
                closeSessionDetached(old, generation: generation, with: close)
            } else if tracksDetachedClosesForTesting {
                queuedCloses.append((old, generation))
            }
            return true
        } ?? false
        if !answered { closeSessionBehindQueuedFrames(old, generation: generation, with: close) }
        #if DEBUG
        noteTakeProbeForTesting("serverClosed", "end")
        #endif
        return true
    }

    /// The host parts of a session's end, after its one query (#546 B3-1c PR 1 commit 4c): the
    /// started attempt's cancel, the held and deferred frames' discards, counted against the
    /// membership as it was before the unbind (K2), the owed answer's end object, the cached
    /// authentication, the inbound count, and the join waiter's failure (`reason`), whose log
    /// runs here, after the query (#1705).
    private func finishSessionEnd(_ sessionID: SessionID, _ facts: SessionEndFacts, failingJoinWith reason: JoinFlipError?) {
        guard let failed = finishSessionEndHost(sessionID, facts, failingJoinWith: reason).failed, let reason else { return }
        failed.notify()
        logFailedJoin(sessionID, reason: reason)
    }

    /// `finishSessionEnd`'s host parts without the waiter's notify and its log: the join waiter's
    /// failure is prepared and counted, and returned with its flip arm, for a caller that notifies
    /// and logs after its handoff (the disconnect's task, plan D3.4).
    /// `deferringDropLog` (the disconnect's owed handoff, #1740 MF3): the dropped targeted events
    /// are counted here and returned for the caller's task to log: a user log handler can enter
    /// a core, so no line is emitted in a handoff (C5). Otherwise they're logged here.
    private func finishSessionEndHost(
        _ sessionID: SessionID, _ facts: SessionEndFacts, failingJoinWith reason: JoinFlipError?,
        deferringDropLog: Bool = false
    ) -> (failed: (arm: UInt64?, notify: () -> Void)?, droppedEvents: Int) {
        var droppedEvents = 0
        if let key = facts.startedAttemptKey { joinAttemptHosts[key]?.handle?.cancel() }
        if let host = joiningHosts.removeValue(forKey: sessionID), let decision = facts.joining, decision.ticket == host.ticket {
            var count = host.heldEvents.count
            if useStateUpdateWithEvents {
                count += pendingTargetedEventBodies(
                    events: pendingEventManager, for: sessionID, playerID: decision.playerID,
                    endingBefore: pendingEventManager.targetedEventCount, before: facts
                ).count
            }
            if deferringDropLog {
                eventsDroppedForJoiningSessions += count
                droppedEvents = count
            } else if count > 0 {
                noteEventsDroppedForJoiningSessions(count)
            }
            inboundDroppedForJoiningSessions += host.deferredInbound.count
        }
        dropRouterAnswerHost(facts.owedKey)
        authInfoBySession.removeValue(forKey: sessionID)
        inboundDroppedForJoiningSessions += facts.inboundDropped
        guard let reason, let waiter = joinWaiters[sessionID], waiter.result == nil,
              let delivery = waiter.prepare(.failure(reason)) else { return (nil, droppedEvents) }
        inTurnJoinFailures[reason, default: 0] += 1
        return (delivery, droppedEvents)
    }

    /// A close decided outside the membership queue (a land failure, a lag close, the outbound
    /// ceiling, a final frame) for a session whose join is between its start and its end
    /// (#1097, I1): marked on the attempt's record, in the closing segment. The join's end
    /// reads it where it would register the session, and undoes the admission instead. The
    /// tombstone (`endedSessions`) can't carry this: it says "ended at some time", the
    /// registration is its only removal, and it evicts.
    ///
    /// Only this connection's close: one that carries the generation the attempt's start was
    /// given, or none (a close by ID acts on whatever holds the ID). A close with another
    /// generation is an earlier connection's. `connectionGenerations` can't be the comparand:
    /// it has nothing for a session before its registration.
    ///
    /// An attempt the keeper hasn't admitted is also cancelled, as its disconnect would: where
    /// the transport can't close, no disconnect follows, and a join parked on a leave would
    /// stay parked until the tick.
    ///
    /// The mark is the plain part (`AttemptMark`, written by the closing site's `sessions` query,
    /// in the step that marks the session ended); this is the host part, the cancel, decided from
    /// the same check (#546 B3-1c PR 1 commit 4b-2).
    /// The host parts of a close's end, after its step: the started attempt's cancel, the owed
    /// answer's end object, and the inbound count. The session and its close's generation.
    private func finishCloseEnd(_ end: CloseEndFacts) -> (SessionID, UInt64?) {
        if let key = end.cancelKey { joinAttemptHosts[key]?.handle?.cancel() }
        dropRouterAnswerHost(end.owedKey)
        inboundDroppedForJoiningSessions += end.inboundDropped
        return (end.session, end.generation)
    }

    func cancelJoinAttemptForClose(_ sessionID: SessionID, generation: UInt64?) {
        joinHandleToCancelOnClose(sessionID, generation: generation)?.cancel()
    }

    /// The handle a close of the session cancels: a still-started attempt the close names.
    func joinHandleToCancelOnClose(_ sessionID: SessionID, generation: UInt64?) -> KeeperJoinHandle? {
        guard let record = joinAttempt(of: sessionID), !record.closed else { return nil }
        if let generation, let own = record.connectionGeneration, own != generation { return nil }
        return record.state == .started ? record.handle : nil
    }

    /// The connection generation a close of the session carries: the registered one, or, for
    /// a session before its registration, its join attempt's while that attempt is live
    /// (#1097, I1). Without it such a close goes out by ID and could reach a later connection
    /// that reuses the ID (#531). A record that isn't live is a connection that has gone: a
    /// connection under the ID now is a later one, and a close with the old generation would
    /// be dropped by the transport, so the close goes by ID.
    func closeGeneration(of sessionID: SessionID) -> UInt64? {
        knownConnectionGeneration(of: sessionID) ?? sessionsRead { $0.joinAttempts[sessionID].flatMap { $0.isLive ? $0.connectionGeneration : nil } }
    }

    /// What ended an admission before its join's end registered it, as the join's answer: the
    /// failure its flip waiter holds (a supersede, the land's closing, a flip timeout or an
    /// overflow). `nil` for a disconnect (no one to answer) and for an admission with no
    /// waiter or one that holds no failure. A resolved waiter is removed: nobody awaits it,
    /// and nothing else would. One that holds no result yet stays, so whoever ends the session
    /// resolves it (counted, logged, and the caller of `awaitJoined` resumed) and removes it:
    /// the closed admission's undo does. One reader for every place that finds such an
    /// admission, so the answer depends on what ended it and not on the line that found it.
    private func takeEndedAdmissionFailure(_ sessionID: SessionID) -> JoinFlipError? {
        guard let waiter = joinWaiters[sessionID], let result = waiter.result else { return nil }
        joinWaiters.removeValue(forKey: sessionID)
        guard case .failure(let failure) = result, failure != .disconnected else { return nil }
        return failure
    }

    /// The one place the adapter releases a player's slot. Kept while the player has a member
    /// session, and while a live join attempt names the player (#1097, I1): a takeover that
    /// succeeds never sees its slot released and allocated again, which could move it. Called
    /// by whatever ended the player's last session or last attempt: a member's disconnect, a
    /// failed admission, and a join's end (for the players its record named).
    private func releasePlayerSlotIfUnused(_ playerID: PlayerID, endingAttemptOf ending: SessionID? = nil) {
        sessionsQuery("releasePlayerSlotIfUnused", .releaseSlotIfUnused(playerID, endingAttemptOf: ending))
    }

    /// The keeper's retirement of a kicked entry's session (`retireSessionInStep`, #1097 step
    /// 6), in the keeper's removal step: the same ending as `supersedeSessions`, for the one
    /// session, at the kick instead of at the new session's admission. So a sync between the
    /// two (a tick that applies the kick's OnLeave) doesn't address the old session, and a
    /// takeover that fails later still leaves it ended.
    ///
    /// Acts only while the session is still the member the kicked entry was admitted as: bound
    /// to `playerID`, with that entry's generation as its input ticket (stored at its
    /// admission, compared here with the generation the kick captured). The keeper doesn't call
    /// this for a takeover by the kicked entry's own session ID (a session's own rejoin, or a
    /// connection that reuses the old one's ID, which a transport must not do): the socket
    /// under that ID is the joiner's. The admission's `supersedeSessions` then finds the old
    /// session gone.
    func retireSessionIsolated(playerID: PlayerID, sessionID: SessionID, entryGeneration: Epoch, joiningSessionID: SessionID, clears: SyncStreamClearSink) {
        guard members.playerID(for: sessionID) == playerID,
              members.admittedTicket(for: sessionID) == .entry(entryGeneration) else { return }
        guard endSupersededSession(sessionID, of: playerID, newSessionID: nil) else { return }
        // The player's slot is kept here, as a supersede keeps it: a takeover that succeeds
        // never sees it released and allocated again (which could move it). One that fails
        // leaves the player with no session, and then nothing else would release the slot (the
        // old session's disconnect finds no membership). The join whose admission is in flight
        // (`joinAttempts`) of the session the keeper names as taking over: its end item
        // releases the slot if it ended with no session for the player
        // (`releasePlayerSlotIfUnused`). A takeover made on the keeper directly has no such
        // exit here; its slot stays until the player's next session ends.
        syncEngine.clearCacheForDisconnectedPlayer(playerID)
        perPlayerTables?.clear(playerID)
        recordSyncStreamClear(playerID, into: clears)
        initialSyncingPlayers.remove(playerID)
    }

    /// The stale-join check `LandKeeperTransport.refusesStaleJoin` asks for (#234), on the
    /// keeper's executor. Since #954 F2 the keeper no longer calls it: the join flow's intake
    /// supersedes an older attempt of the player, and the adapter checks `staleJoinAttempt`
    /// before the keeper's join. Kept until #740 removes the requirement.
    func refusesStaleJoinIsolated(playerID: PlayerID, sessionID: SessionID) -> Bool {
        guard let record = joinAttempt(of: sessionID), record.state == .started else { return false }
        // Only the stale check needs the router's attempt number; a join without one (a direct
        // `admitJoin`) isn't stale by it.
        if let attempt = record.attempt, staleJoinAttempt(attempt, sessionID: sessionID, playerID: playerID) { return true }
        // The player is the one the join requested (#1309), whose reserved-ID check ran when
        // the join started (`admitJoin`, #1062).
        return false
    }

    /// The keeper's in-turn admission (`LandKeeperTransport.admitJoiningSessionInStep`), on the
    /// keeper's executor. Admits only a join between its start and its end (a live `started` record
    /// in `joinAttempts`).
    /// The session's input is bound to `entryGeneration`, the inserted entry's, in this segment
    /// (#1055): frames it sends while the join still runs carry it.
    func admitJoiningSessionIsolated(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, joinSequence: Int64?, entryGeneration: Epoch, clears: SyncStreamClearSink) -> JoinAdmission {
        // Only a live attempt that hasn't been admitted: one whose connection left or was closed
        // is answered `.notAdmitted`, and its join's end leaves the entry.
        guard let expected = joinAttempt(of: sessionID), expected.state == .started, expected.isLive else { return .notAdmitted }
        // B3-4's ledger read for the mapped generation (#546 B3-3d D2d step 2, 1c-2a): the
        // connection the start mapped ended, or the ID connected again since.
        let connectionEnded = mappedConnectionEnded(expected, of: sessionID)
        if connectionEnded { endedConnectionAdmissionsRefused += 1 }
        if membershipChannel == .calls {
            if connectionEnded { return .notAdmitted }
            // `keeperStarted → admitted` under the attempt end's lock (#546 B3-3d 1c, rev 13): false
            // once any ender ended the attempt, so the ended check and the move are one step.
            admissionAdvanceTestHook?(sessionID)
            if let attemptEnd = expected.attemptEnd, !attemptEnd.advance(to: .admitted) { return .notAdmitted }
        }
        // In the keeper's step: a nested query, no take (#546 B3-1c PR 1 commit 4b-2). In mail mode
        // the ended check and the move are this step's, on the attempt's own record.
        if case .took(false)? = sessionsQuery("admitJoiningSessionIsolated", .admitJoinAttempt(sessionID, entryGeneration, connectionEnded: connectionEnded)) {
            return .notAdmitted
        }
        let admission = admitJoining(
            sessionID: sessionID,
            playerID: playerID,
            authInfo: expected.authInfo,
            ticket: .entry(entryGeneration),
            inTurn: (joinSequence, expected.joinResponse, expected.joinDeadline, expected.attemptEnd),
            clears: clears
        )
        if case .notAdmitted = admission { return .notAdmitted }
        // D2d step 4 (#546 B3-3d 1c-2b, #1328): the join end's registration writes, in the
        // admission's segment. A join admitted at its commit tick is then ready to flip in that
        // tick's own sync phase; the end's bind commits the start's hold and answers.
        bindAdmissionInStep(expected, sessionID: sessionID, clientID: clientID)
        inTurnAdmissionCountForTesting += 1
        return admission
    }

    /// The registration writes the join end's bind made before #546 B3-3d 1c-2b, made by the
    /// keeper's in-step admission (D2d step 4): the client, the connection generation (the one
    /// the start mapped, or the accepted one for a transport that doesn't map), and the in-turn
    /// join's registration, which makes it ready to flip once its OnJoin is consumed.
    private func bindAdmissionInStep(_ record: JoinAttemptRecord, sessionID: SessionID, clientID: ClientID) {
        let generation = record.startGeneration ?? record.connectionGeneration
        guard case let .bound(replaced, clearedEndedMark)? = sessionsQuery("bindAdmissionInStep", .bindInStep(sessionID, generation: generation, client: clientID)) else { return }
        // The attempt's marks (replaced generation, bound, cleared tombstone) in the same step.
        _ = (replaced, clearedEndedMark)
    }

    /// The end of a join that flipped and then ended before its end ran (1c-2b): it answers
    /// the flip's own success, completed in turn, as every flipped join's end does. The flip
    /// already sent the JoinResponse; the router's in-turn path then reads the flip's recorded
    /// outcome and forgets its waiter, and the session's ender (its disconnect, the teardown,
    /// the supersede's close) answers the connection. Not `nil`, which the router reads as a
    /// denial and counts (Codex M1 on #1564), and which would leave the flip's waiter (M2).
    private func flippedJoinAnswer(sessionID: SessionID, playerID: PlayerID, slot: Int32) -> Result<JoinResult?, any Error> {
        let result = JoinResult(playerID: playerID, sessionID: sessionID, playerSlot: slot)
        return .success(result)
    }

    /// Undoes what `bindAdmissionInStep` wrote, on every exit after the in-step admission that
    /// doesn't bind (Review should 1, Codex M3 on #1564): an admission its end found ended (a
    /// teardown, a retirement whose writer leaves the session's own state, a ticket gone) and
    /// a keeper join that failed after the admission. The connection generation it wrote, if
    /// still that one, goes back to what it replaced; the ended mark it cleared comes back. A
    /// disconnect clears both on its own.
    private func undoBindInStep(_ record: JoinAttemptRecord, sessionID: SessionID) {
        guard record.boundInStep else { return }
        let written = record.startGeneration ?? record.connectionGeneration
        sessionsQuery("undoBindInStep", .undoBind(sessionID, written: written, replaced: record.replacedConnectionGeneration, clearedEndedMark: record.clearedEndedMark))
    }

    /// Undoes an admission whose join then failed (the keeper's join threw after admitting):
    /// the session's player membership is removed, and the slot is released when the player
    /// has no other session. The connection stays registered (client and auth), so the client
    /// can send another join on it.
    private func abandonJoining(sessionID: SessionID) {
        #if DEBUG
        noteTakeProbeForTesting("abandon", "start")
        #endif
        guard let joining = joiningSession(of: sessionID) else { return }
        // The held and deferred frames are counted here (reads only) and discarded after the
        // query, with their log (#1711 r1: no user log line before the site's step).
        var heldDropped = joining.heldEvents.count
        if useStateUpdateWithEvents {
            heldDropped += pendingTargetedEventBodies(
                events: pendingEventManager, for: sessionID, playerID: joining.playerID,
                endingBefore: pendingEventManager.targetedEventCount
            ).count
        }
        let deferredDropped = joining.deferredInbound.count
        // The router answers this refusal through its ordinary error path; the abandon settles
        // the owed answer first, frameless, so it doesn't outlive the attempt (#546 B3-3d
        // §R6.2). One query after the unbind (Review SHOULD-2, #1069 r1): the record, the owed
        // answer (by its start key) and the ticket go in its step, and the waiter's flip timer
        // ends there. The join's caller gets the join's error; nobody awaits this waiter, which
        // resumes after the query.
        let owedKey = joining.attemptEnd?.membershipItemKey
        let failed = joinWaiters.removeValue(forKey: sessionID)?.prepare(.failure(.disconnected))
        #if DEBUG
        noteTakeProbeForTesting("abandon", "step")
        #endif
        let took: Bool
        if case .took(let taken)? = sessionsQuery("abandonJoining", .abandonJoin(sessionID, ticket: joining.ticket, owedKey: owedKey), endingFlipTimer: failed?.arm) {
            took = taken
        } else {
            took = false
        }
        joiningHosts.removeValue(forKey: sessionID)
        inboundDroppedForJoiningSessions += deferredDropped
        if heldDropped > 0 { noteEventsDroppedForJoiningSessions(heldDropped) }
        if took { dropRouterAnswerHost(owedKey) }
        #if DEBUG
        if joining.attemptEnd != nil { abandonTakesForTesting[sessionID] = took }
        #endif
        failed?.notify()
        releasePlayerSlotIfUnused(joining.playerID, endingAttemptOf: sessionID)
    }
    
    func beginInitialSync(for playerID: PlayerID) {
        initialSyncingPlayers.insert(playerID)
    }

    /// Why a join request's `playerID` is rejected (#209), or nil when it isn't.
    /// - With authenticated info (a JWT), the join may name no `playerID` or the token's own;
    ///   any other one is a `.tokenMismatch`.
    /// - On a land that authenticates players (a JWT validator or configuration is set), a
    ///   session without authenticated info is a guest: a join that names a `playerID` is
    ///   `.unauthenticated` (fail closed; it could otherwise take over an authenticated player
    ///   through newest-wins, #92). One that names none joins as a guest.
    /// - Otherwise the join's `playerID` is used.
    /// `LandRouter`'s join checks it before its first await and answers either reason with
    /// `JOIN_PLAYER_MISMATCH`.
    public static func joinIdentityRejection(
        requestedPlayerID: String?,
        authInfo: AuthenticatedInfo?,
        authenticatesPlayers: Bool
    ) -> JoinIdentityRejection? {
        guard let requestedPlayerID else { return nil }
        if let authInfo {
            return requestedPlayerID == authInfo.playerID ? nil : .tokenMismatch(tokenPlayerID: authInfo.playerID)
        }
        return authenticatesPlayers ? .unauthenticated : nil
    }

    /// Why a join or registration under the framework's own IDs is refused (#1062), or nil.
    /// `LandContext.systemPlayerID`, `systemClientID` and `systemSessionID` (all `_system`) are
    /// the IDs server inputs and the keeper's own context carry, and the keeper's input intake
    /// exempts a sender under them from its membership check, so no member may take one, with
    /// or without authentication. Both checks answer with `JOIN_DENIED`
    /// (`JoinError.custom` past the wire):
    /// - the router's join, before any land is looked up: the player the request names
    ///   (the token's when there is one, else the requested one), the session and the client;
    /// - `admitJoin`, before the keeper's join: the session a host built (its own
    ///   `createGuestSession`, a prebuilt `PlayerSession`).
    static func reservedSystemIDRejection(playerID: String?, sessionID: SessionID, clientID: ClientID?) -> String? {
        if playerID == LandContext.systemPlayerID.rawValue {
            return "playerID \"\(LandContext.systemPlayerID.rawValue)\" is reserved for the server"
        }
        if sessionID == LandContext.systemSessionID {
            return "sessionID \"\(LandContext.systemSessionID.rawValue)\" is reserved for the server"
        }
        if clientID == LandContext.systemClientID {
            return "clientID \"\(LandContext.systemClientID.rawValue)\" is reserved for the server"
        }
        return nil
    }

    /// Prepare PlayerSession from join request parameters.
    /// The playerID comes from the authenticated info (JWT) when there is one, else from the join
    /// message, else from the guest session (#209: a token's identity is never overridden; a join
    /// naming another player is rejected before this, see `playerIDMismatch`). The deviceID and
    /// metadata keep the order join message > JWT payload > guest session.
    ///
    /// `LandRouter`'s join prepares its session here. The fallback to this adapter's cached
    /// authentication is the caller's choice. A caller that heard the session's connect itself (the router) passes false: its
    /// `authInfo` is the session's, nil included, and the adapter's cache for the ID can still
    /// be an earlier connection's until that connection's disconnect runs here (#1159).
    func preparePlayerSession(
        sessionID: SessionID,
        clientID: ClientID,
        requestedPlayerID: String?,
        deviceID: String?,
        metadata: [String: AnyCodable]?,
        authInfo: AuthenticatedInfo?,
        fallsBackToCachedAuthInfo: Bool
    ) -> PlayerSession {
        let jwtAuthInfo = authInfo ?? (fallsBackToCachedAuthInfo ? authInfoBySession[sessionID] : nil)
        let guestSession: PlayerSession? = (requestedPlayerID == nil && jwtAuthInfo == nil)
            ? createGuestSession(sessionID, clientID)
            : nil

        // Determine playerID: JWT payload > join message > guest session (#209)
        let finalPlayerID: String = jwtAuthInfo?.playerID
            ?? requestedPlayerID
            ?? guestSession?.playerID
            ?? sessionID.rawValue

        // Determine deviceID: join message > JWT payload > guest session
        let finalDeviceID: String? = deviceID
            ?? jwtAuthInfo?.deviceID
            ?? guestSession?.deviceID
            ?? clientID.rawValue

        // Merge metadata: join message metadata > JWT payload metadata > guest session metadata
        var finalMetadata: [String: String] = [:]

        // Start with JWT payload metadata (if available)
        if let jwtMetadata = jwtAuthInfo?.metadata {
            finalMetadata.merge(jwtMetadata) { (_, new) in new }
        }

        // Override with join message metadata (if provided)
        if let joinMetadata = metadata {
            let joinMetadataDict: [String: String] = joinMetadata.reduce(into: [:]) { result, pair in
                // Extract underlying value from AnyCodable and convert to String
                let value = pair.value.base
                if let stringValue = value as? String {
                    result[pair.key] = stringValue
                } else {
                    // Convert to string representation
                    result[pair.key] = "\(value)"
                }
            }
            finalMetadata.merge(joinMetadataDict) { (_, new) in new }
        }

        // If no metadata from JWT or join message, use guest session metadata when available
        if finalMetadata.isEmpty, metadata == nil, let guestMetadata = guestSession?.metadata {
            finalMetadata = guestMetadata
        }

        // Determine isGuest: true if this is a guest session (no JWT auth and no requested playerID).
        // With a token the join is never a guest, also when it names no playerID.
        let finalIsGuest = (requestedPlayerID == nil && jwtAuthInfo == nil)

        // PlayerSession.init will automatically add isGuest to metadata when isGuest is true
        return PlayerSession(
            playerID: finalPlayerID,
            deviceID: finalDeviceID,
            isGuest: finalIsGuest,
            metadata: finalMetadata,
            // Verified when the host authenticated the join (#1097 step 6): a token its
            // `AuthInfoResolver` validated. A name alone isn't.
            isVerified: jwtAuthInfo != nil
        )
    }

    /// Join the keeper and bind the session through the adapter.
    ///
    /// - Parameters:
    ///   - playerSession: The PlayerSession to join with
    ///   - clientID: The client ID
    ///   - sessionID: The session ID
    ///   - authInfo: Optional authentication info
    /// - Returns: The final PlayerID if join succeeded, nil if denied
    /// Join result containing the playerID and playerSlot if successful
    public struct JoinResult: Sendable {
        public let playerID: PlayerID
        public let sessionID: SessionID
        /// Deterministic slot (Int32) for efficient transport encoding
        public let playerSlot: Int32
    }

    /// - Parameter connectionGeneration: The transport connection generation read when the
    ///   session's connection was accepted (see `connectionGenerations`); `nil` reads it now.
    ///
    /// `sessionID` is never reused across connections: a host or transport passes a fresh ID for every connection, also after the old one is fully gone (the contract, #652).
    ///
    /// **The session is the caller's assertion.** A caller of this entry is server code. The
    /// keeper uses `playerSession` as passed, its `playerID` and its `isVerified` included, to
    /// decide who joins and whether the join may take over a joined player (#1097 step 6).
    /// `authInfo` is kept with the session's membership and isn't read for identity or
    /// eligibility; nothing checks it against the session. A host that builds a session from a client's
    /// unauthenticated claim leaves `isVerified` false. The wire paths don't use this form:
    /// they build the session with `preparePlayerSession`, from one source.
    ///
    /// - Parameter joinResponse: Builds the JSON JoinResponse frame from the final playerID and
    ///   slot. This method returns after the join commits its JoinResponse and firstSync
    ///   after OnJoin, or throws
    ///   `JoinFlipError`. The membership queue is not held while it waits.
    ///   If the builder throws, the land ends with `.responseEncode` at stage `.input` before
    ///   OnJoin runs. The join does not complete. This call throws `LandInputRejection.landClosed`
    ///   on a tickless land or `JoinError.landShuttingDown` on a ticking land.
    ///
    /// Two joins of one player without a `joinAttempt` (the router passes one) are ordered by
    /// their arrival at the land's join intake, not by their call order: the one that arrives
    /// last takes the player over (#546 B3-3d D1). Join through `LandRouter` for call order:
    /// with a `joinAttempt`, the keeper's intake refuses an attempt older than the player's
    /// entry's or an in-flight attempt's (#548). An older attempt whose newer one has already
    /// left joins: there is nothing newer to protect.
    public func performJoin(
        playerSession: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        authInfo: AuthenticatedInfo?,
        connectionGeneration: UInt64? = nil,
        joinResponse: @escaping @Sendable (PlayerID, Int32) throws -> Data,
        joinAttempt: UInt64? = nil
    ) async throws -> JoinResult? {
        guard let result = try await admitJoin(
            playerSession: playerSession,
            clientID: clientID,
            sessionID: sessionID,
            authInfo: authInfo,
            connectionGeneration: connectionGeneration,
            joinResponse: joinResponse,
            joinAttempt: joinAttempt
        ) else { return nil }
        try await awaitJoined(sessionID: sessionID)
        return result
    }

    /// The session is the caller's assertion, as with `performJoin`: `playerSession.playerID`
    /// and `playerSession.isVerified` are what the keeper uses, and `authInfo` isn't read for
    /// identity or eligibility.
    ///
    /// The admission half of `performJoin` returns once the join is admitted or denied.
    /// After admission, use `awaitJoined(sessionID:)` to wait for the flip.
    /// Until the flip, the session's inbound frames are
    /// deferred, and applied in order after it (#69).
    ///
    /// If the `joinResponse` builder throws, the land ends with `.responseEncode` at stage
    /// `.input` before OnJoin runs. The join does not complete. This call throws
    /// `LandInputRejection.landClosed` on a tickless land or `JoinError.landShuttingDown`
    /// on a ticking land.
    ///
    /// `joinDeadline` also bounds the wait for the membership order (#1295): the admission is
    /// refused (nil), having done nothing, if its deadline's wake is delivered before the order
    /// is handed to it. A hand-off that comes first wins even past the deadline.
    ///
    /// Two joins of one player without a `joinAttempt` (the router passes one) are ordered by
    /// their arrival at the land's join intake, not by their call order: the one that arrives
    /// last takes the player over (#546 B3-3d D1). Join through `LandRouter` for call order:
    /// with a `joinAttempt`, the keeper's intake refuses an attempt older than the player's
    /// entry's or an in-flight attempt's (#548). An older attempt whose newer one has already
    /// left joins: there is nothing newer to protect.
    ///
    /// `sessionID` is never reused across connections: a host or transport passes a fresh ID for every connection, also after the old one is fully gone (the contract, #652).
    public func admitJoin(
        playerSession: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        authInfo: AuthenticatedInfo?,
        connectionGeneration: UInt64? = nil,
        joinResponse: @escaping @Sendable (PlayerID, Int32) throws -> Data,
        joinAttempt: UInt64? = nil,
        joinDeadline: ContinuousClock.Instant? = nil
    ) async throws -> JoinResult? {
        try await admitJoin(
            playerSession: playerSession,
            clientID: clientID,
            sessionID: sessionID,
            authInfo: authInfo,
            connectionGeneration: connectionGeneration,
            joinResponse: joinResponse,
            joinAttempt: joinAttempt,
            joinDeadline: joinDeadline,
            attemptEnd: nil
        )
    }


    /// `admitJoin`, with the router attempt's `JoinAttemptEnd`: an admission whose attempt the
    /// budget's timeout ended is refused when it runs (#242).
    func admitJoin(
        playerSession: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        authInfo: AuthenticatedInfo?,
        connectionGeneration: UInt64?,
        joinResponse: @escaping @Sendable (PlayerID, Int32) throws -> Data,
        joinAttempt: UInt64?,
        joinDeadline: ContinuousClock.Instant?,
        attemptEnd: JoinAttemptEnd?
    ) async throws -> JoinResult? {
        var arrivedKey: UInt64?
        if membershipChannel == .mail {
            // Before every check that can refuse (O3). The key first: an end that comes later finds
            // it, also one that comes after this admission took its mark and was refused, or that
            // end would write a mark nobody reads. Then an end that came first.
            await holds.at(.admitJoinEntry)
            nextJoinStartKey += 1
            arrivedKey = nextJoinStartKey
            attemptEnd?.recordMembershipItemKey(nextJoinStartKey)
            if let joinAttempt, case .took(false)? = sessionsQuery("admitJoin", .admissionArrived(sessionID, attempt: joinAttempt)) {
                staleJoinAttemptsRefused += 1
                return nil
            }
        }
        // No member under the framework's own IDs (#1062), whatever built the session: the wire
        // paths checked the request already; a host's guest factory or a prebuilt session is
        // checked here, before the keeper's join.
        if let message = Self.reservedSystemIDRejection(playerID: playerSession.playerID, sessionID: sessionID, clientID: clientID) {
            logger.warning("Join refused: it would use an ID reserved for the server", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "clientID": .string(clientID.rawValue),
                "playerID": .string(playerSession.playerID),
                "reason": .string(message),
            ])
            throw JoinError.custom(message)
        }
        // #1295 R2: a direct caller's `joinDeadline` bounds its wait for the membership order. It
        // is converted once, here, to a budget on the adapter core's clock (clamped at zero and at
        // `Int64`'s range); the begin stamps `now + budget`, saturating. A router join's start
        // gets none: its budget's expiry ends it (`answerJoinBudget`), one decider.
        let waitBudget: Int64? = attemptEnd == nil ? joinDeadline.map { Self.nanoseconds(max(.zero, $0 - .now)) } : nil
        if membershipChannel == .calls { await holds.at(.admitJoinEntry) }
        // Acquire the session lane for the ledger read and commit only. A join waiting
        // for a tick must let a disconnect through. The host retains the non-plain inputs.
        if arrivedKey == nil { nextJoinStartKey += 1 }
        let key = arrivedKey ?? nextJoinStartKey
        let host = JoinStartHost(
            playerSession: playerSession, authInfo: authInfo, joinResponse: joinResponse,
            joinDeadline: joinDeadline, attemptEnd: attemptEnd
        )
        flowBehavior.joinStartHosts.withLock { $0[key] = host }
        defer {
            _ = flowBehavior.joinStartHosts.withLock { $0.removeValue(forKey: key) }
            sessionsQuery("admitJoin", .dropJoinStart(key))
        }
        var item = MembershipItem(session: sessionID, joinStart: true)
        item.key = key
        item.playerID = PlayerID(playerSession.playerID)
        item.generation = connectionGeneration
        item.waitBudgetNanoseconds = waitBudget
        if let attemptEnd {
            // #1295: from this check to the begin's submit in `sendAndWait` is one segment (no
            // await between them), and the budget's expiry runs on this actor, so it lands wholly
            // before (the attempt is ended: no start is queued) or wholly after (the begin is in
            // the core, and the expiry's end input, sent after it, finds it by this key).
            if attemptEnd.isEnded {
                staleJoinAttemptsRefused += 1
                return nil
            }
            attemptEnd.recordMembershipItemKey(key)
        }
        // The start's plain part, beside the begin's own take below (#546 B3-1c PR 1 commit 4b):
        // between the key's mint and here only the attempt end's host checks run.
        sessionsQuery("admitJoin", .recordJoinStart(key, JoinStartProjection(
            sessionID: sessionID, clientID: clientID, connectionGeneration: connectionGeneration, joinAttempt: joinAttempt
        )))
        do {
            _ = try await sendAndWait(.membership(item), cancellation: .ignoresCancel)
        } catch let refusal as JoinStartRefusal {
            switch refusal {
            case .stale:
                staleJoinAttemptsRefused += 1
                return nil
            case .unmapped:
                joinStartsUnmapped += 1
                return nil
            case .alreadyJoined(let bound):
                logger.warning("Join refused: the session is already joined as another player", metadata: [
                    "sessionID": .string(sessionID.rawValue),
                    "joinedAs": .string(bound.rawValue),
                    "requested": .string(playerSession.playerID),
                ])
                throw JoinError.alreadyJoined
            case .queueFull:
                throw TurnError.queueFull
            }
        } catch FlowError.deadline(let link) where link == AdapterFlowBehavior.joinStartLaneWaitLink {
            // #1295 R2: the lane gate's instant passed before the commit; its exit left the lanes.
            joinStartDeadlineRefusals += 1
            return nil
        } catch JoinError.landShuttingDown {
            // Refused before any lane after the land's permanent end (#1740 F1): the keeper's
            // answer on a destroyed land, so the caller maps it as one.
            throw JoinError.landShuttingDown
        } catch {}
        if membershipChannel == .mail {
            // The start's hand-off made the slot and posted the join; the answer's hand-off fills it,
            // perhaps before this resumes. As in calls mode, the caller's cancel doesn't end the wait.
            guard let slot = answerSlots[key] else {
                staleJoinAttemptsRefused += 1
                return nil
            }
            defer { answerSlots.removeValue(forKey: key) }
            let bound: JoinResult?
            if let result = slot.result { bound = try result.get() } else { bound = try await withCheckedThrowingContinuation { slot.waiter = $0 } }
            // The calls path's bind log (`bindJoin`), which operators read (C4 of the 1c-3
            // grouping). Here, on the caller's resume, outside the step that answered it. By mail a
            // success also covers a join that flipped and then wasn't bound (its connection closed,
            // or its land failed): `AttemptSuccess` doesn't tell them apart, so that one logs the
            // line too, where calls logs only a bind (Review on 347cccb5d).
            if let bound { logger.info("Session registered via Router: session=\(bound.sessionID.rawValue), player=\(bound.playerID.rawValue)") }
            return bound
        }
        let started = flowBehavior.joinStartHosts.withLock { $0[key] }
        guard let completion = started?.completion else {
            staleJoinAttemptsRefused += 1
            return nil
        }
        // The completion outlives caller cancellation and waits for the decision's leave when needed.
        return try await completion.value
    }

    /// A join start's host part (plan §1.2), by the start's key: what no decision reads. Its
    /// plain part is `AdapterSessions.joinStarts` under the same key.
    struct JoinStartHost {
        let playerSession: PlayerSession
        let authInfo: AuthenticatedInfo?
        let joinResponse: @Sendable (PlayerID, Int32) throws -> Data
        let joinDeadline: ContinuousClock.Instant?
        let attemptEnd: JoinAttemptEnd?
        /// The attempt's completion, published by the command at handoff.
        var completion: Task<JoinResult?, any Error>?
    }

    /// The last join start key minted (`joinStartHosts`, `AdapterSessions.joinStarts`); actor-local, a rendezvous only, and
    /// unique among starts, which the budget's expiry finds by it.
    private var nextJoinStartKey: UInt64 = 0

    /// Actor-local, installed before launching either task arm. The decision may complete
    /// synchronously in the query's flush or later, after its leave.
    /// A caller's answer, kept until the caller consumes it (#546 B3-1c PR 3; generalized over its
    /// result for the disconnect in PR 4, plan D5): a result that arrives before the caller looks
    /// is kept, one that arrives after resumes it. One result only.
    final class AnswerSlot<Value: Sendable> {
        var result: Result<Value, any Error>?
        var waiter: CheckedContinuation<Value, any Error>?

        func resume(with result: Result<Value, any Error>) {
            precondition(self.result == nil)
            self.result = result
            waiter?.resume(with: result)
            waiter = nil
        }
    }

    private typealias JoinAnswerSlot = AnswerSlot<JoinResult?>

    private var answerSlots: [UInt64: JoinAnswerSlot] = [:]
    /// A user-thrown error's object for its caller (#546 B3-3d 1c-2c, P16.4-b), by the attempt's
    /// identity: stored before the answered query, taken by the answer's
    /// decision, which answers the caller with it. The transport's own object for its caller;
    /// the model never reads it, so no keeper or model state is changed outside a turn.
    private var joinAnswerThrown: [JoinAttemptIdentity: any Error] = [:]

    private func joinAnswered(
        _ answer: JoinAnswer, thrown: (any Error)?, end: JoinAttemptEnd?, work: HostWork, slot: JoinAnswerSlot
    ) async throws -> JoinResult? {
        if answer.ended != .staleRefused {
            await JoinWorkContext.$current.withValue(work) {
                await holds.at(.keeperJoinOutcomeBeforeReturn)
                end?.advance(to: .outcomeReceived)
                await holds.at(.keeperJoinOutcome)
            }
        }
        await JoinWorkContext.$current.withValue(work) { await holds.at(.joinAnswerStep) }
        if let thrown { joinAnswerThrown[answer.identity] = thrown }
        guard case .done? = lagQuery("joinAnswered", .joinAnswered(answer)) else {
            answerSlots.removeValue(forKey: answer.identity.key)
            joinAnswerThrown.removeValue(forKey: answer.identity)
            throw MembershipItemRefused.ended
        }
        if let result = slot.result { return try result.get() }
        return try await withCheckedThrowingContinuation { slot.waiter = $0 }
    }

    /// The keeper's outcome the plain answer carries, as the decision reads it.
    private static func keeperResult(_ ended: JoinAnswerEnd, thrown: (any Error)?) -> Result<KeeperJoinOutcome, any Error> {
        switch ended {
        case .staleRefused: return .success(.notInserted(.allow, refusedStale: true))
        case let .answered(allowed, admitted, refusedStale, entryGeneration):
            if let entryGeneration { return .success(.inserted(entryGeneration: entryGeneration, admitted: admitted)) }
            // Nothing inserted: a deny (its reason has no reader past the keeper, P16.4-b) or
            // the stale refusal.
            return .success(.notInserted(allowed ? .allow : .deny(reason: nil), refusedStale: refusedStale))
        case .failed(.thrown):
            return .failure(thrown ?? JoinEndFailure.thrown.error)
        case .failed(let failure):
            return .failure(failure.error)
        }
    }

    /// `.joinAnswered`'s decision (#546 B3-3d 1c-2c, §R5.4, §R6.11): synchronous, in the flush
    /// of the answered entry. The query takes the answer in its own step; the end's checks and its
    /// bind then read the actor's state as it is now, in this one segment, and answer the caller.
    /// What needs an await is owed after the segment (`runJoinAnswerOwed`) and decides nothing.
    func decideJoinAnswer(_ identity: JoinAttemptIdentity) {
        // The caller first (N1): every exit resumes it.
        guard let caller = answerSlots.removeValue(forKey: identity.key) else {
            assertionFailure("a join answer has no caller (#546 B3-3d 1c-2c)")
            _ = lagQuery("decideJoinAnswer", .takeJoinAnswer(identity))
            joinAnswerThrown.removeValue(forKey: identity)
            return
        }
        guard case .joinAnswer(let taken)? = lagQuery("decideJoinAnswer", .takeJoinAnswer(identity)), let answer = taken else {
            assertionFailure("a join answer's decision found no answer (#546 B3-3d 1c-2c)")
            joinAnswerThrown.removeValue(forKey: identity)
            caller.resume(with: .failure(MembershipItemRefused.ended))
            return
        }
        let sessionID = identity.sessionID
        let thrown = joinAnswerThrown.removeValue(forKey: identity)
        guard let record = joinAttempt(of: sessionID), record.startKey == identity.key else {
            joinAttemptHosts.removeValue(forKey: identity.key)
            caller.resume(with: staleJoinAnswer())
            return
        }
        if answer.ended == .staleRefused {
            sessionsQuery("decideJoinAnswer", .dropJoinAttempt(sessionID))
            joinAttemptHosts.removeValue(forKey: identity.key)
            staleJoinAttemptsRefused += 1
            caller.resume(with: .success(nil))
            return
        }
        // One observation of the transport's ledger for the whole decision (C-F6): it is read
        // off this actor, so the flags and the branches below share this one read.
        let ledgerEnded = connectionEnded(record.startConnectionGeneration ?? record.connectionGeneration, of: sessionID)
        joinAnswerLedgerEnded = ledgerEnded
        defer { joinAnswerLedgerEnded = nil }
        // §R6.3's cell, from the state before any write: it decides the obligations (the leave,
        // the last-session clear) and, with §3's one answer function,
        // the caller's answer (#546 B3-3d 1c-2e).
        let cell = JoinAnswerCell.of(joinAnswerFlags(sessionID, answer.ended))
        // Read before the decision, which drops the waiter.
        let waiterFailure = joinWaiters[sessionID]?.result
        var plan = JoinEndPlan(sessionID: sessionID, playerID: record.requestedPlayer)
        var followUp: JoinEndFollowUp?
        let answerResult: Result<JoinResult?, any Error>
        switch Self.keeperResult(answer.ended, thrown: thrown) {
        case .failure(let error):
            answerResult = decideFailedJoin(record, sessionID: sessionID, error)
        case .success(let outcome):
            guard cell != .notInserted else {
                answerResult = decideUninsertedJoin(record, sessionID: sessionID, outcome)
                break
            }
            guard let entryGeneration = outcome.entryGeneration else {
                preconditionFailure("an inserted join's outcome carries its entry's generation (#1055)")
            }
            plan.entryGeneration = entryGeneration
            (answerResult, followUp) = decideInsertedJoin(cell, record, &plan, ledgerEnded: ledgerEnded)
        }
        let closed = plan.didBind && outboundWriter.isFinished
        if closed || answerResult.isRefusal { noteCloseOfRefusedAdmission(record, waiterFailure: waiterFailure) }
        // 7 (C-M5): an inserted, unadmitted entry of a closed connection owes the player's
        // last-session clear after its leave, as a closed admission does (its undo clears).
        let clearAfterLeave = cell.owesLastSessionClear && followUp?.undoClosed != true
        // The record goes, and the slot its player may hold is released.
        if case .attempt(let finished?)? = sessionsQuery("decideJoinAnswer", .dropJoinAttempt(sessionID)) {
            joinAttemptHosts.removeValue(forKey: finished.startKey)
            releasePlayerSlotIfUnused(finished.requestedPlayer)
        }
        // H1: an answer whose entry is left by its generation waits for that leave, so a caller
        // that retries on the same session finds the entry gone (as the end chain answered).
        // Only the decision's own leave counts here: every follow-up leave (the bind's, the
        // closed admission's) belongs to a session that ended, where no retry on the same
        // session can come (Codex C-F4).
        if cell != .bound, plan.leaveGeneration != nil, answerResult.isRefusal {
            runJoinAnswerOwed(plan, followUp, clearAfterLeave: clearAfterLeave, answerAfterLeave: (caller, answerResult))
        } else {
            runJoinAnswerOwed(plan, followUp, clearAfterLeave: clearAfterLeave, answerAfterLeave: nil)
            caller.resume(with: closed ? .failure(JoinFlipError.landClosed) : answerResult)
        }
    }

    /// The one place that says which close answers a refused join the adapter had admitted (#1775), for
    /// every cell and every way a keeper's join fails; before the caller is resumed.
    private func noteCloseOfRefusedAdmission(_ record: JoinAttemptRecord, waiterFailure: Result<Void, JoinFlipError>?) {
        guard case .admitted = record.state, record.flippedSlot == nil else { return }
        // A supersede and a host's removal close the session with their frame.
        let closed = switch waiterFailure {
        case .failure(.superseded)?, .failure(.removedByHost)?: true
        default: record.closed
        }
        noteLandFailureClose(record.attemptEnd, closed: closed)
    }

    /// A keeper join that failed or threw: nothing was inserted. An admission is undone only
    /// when it is this attempt's (#1188): a join that failed before its insert admitted nothing,
    /// and what the session has under its ID is an earlier admission's.
    private func decideFailedJoin(_ record: JoinAttemptRecord, sessionID: SessionID, _ error: any Error) -> Result<JoinResult?, any Error> {
        if case .admitted = record.state {
            sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
            abandonJoining(sessionID: sessionID)
            // The in-step bind's writes too (Review should 1 on #1564): a write moved into a
            // step that can still fail after it is undone on every later failure exit.
            undoBindInStep(record, sessionID: sessionID)
            // When the admission already ended (the session's disconnect), `abandonJoining`
            // finds no `.joining` mark and returns; the waiter that end resolved is still kept,
            // and nothing else would remove it.
            joinWaiters.removeValue(forKey: sessionID)
        } else if !isJoiningRecorded(sessionID), members.playerID(for: sessionID) == nil {
            sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
        }
        // The connection is gone and the join was voided by the cancel that followed it: the
        // stale refusal. Any other failure is the join's own (the land failed or is shutting
        // down, a resolver threw) and is thrown as before.
        if !record.isLive, error is CancellationError { return staleJoinAnswer() }
        return .failure(error)
    }

    /// Cell 1: the keeper answered without inserting an entry (a deny, the stale refusal at
    /// CanJoin's decision, a join its connection left before the keeper's answer).
    private func decideUninsertedJoin(_ record: JoinAttemptRecord, sessionID: SessionID, _ outcome: KeeperJoinOutcome) -> Result<JoinResult?, any Error> {
        // The connection left, or was closed, before the keeper admitted the session.
        if record.state == .started, !record.isLive {
            if !isJoiningRecorded(sessionID), members.playerID(for: sessionID) == nil {
                sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
            }
            return staleJoinAnswer()
        }
        sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
        // Stale at CanJoin's decision (#234): the keeper changed nothing.
        if outcome.refusedStale { return staleJoinAnswer() }
        switch outcome.decision {
        case .deny:
            return .success(nil)
        case .allow:
            preconditionFailure("an allowed join that wasn't refused carries its entry's generation (#1055)")
        }
    }

    /// Cells 2–8: the keeper inserted the attempt's entry. The cell decides the writes and the
    /// obligations; the answer is §3's one function (`insertedJoinAnswer`), read from the state
    /// before the writes. Every cell but `bound` leaves the entry by its generation.
    private func decideInsertedJoin(
        _ cell: JoinAnswerCell, _ record: JoinAttemptRecord, _ plan: inout JoinEndPlan, ledgerEnded: Bool
    ) -> (Result<JoinResult?, any Error>, JoinEndFollowUp?) {
        let sessionID = plan.sessionID
        guard let entryGeneration = plan.entryGeneration else { preconditionFailure("an inserted join names its entry") }
        let flippedAnswer = record.flippedSlot.map { flippedJoinAnswer(sessionID: sessionID, playerID: plan.playerID, slot: $0) }
        switch cell {
        case .notInserted:
            preconditionFailure("cell 1 is decided by decideUninsertedJoin")
        case .detached, .terminalUnadmitted, .retryable:
            // 6, 7, 8: inserted, not admitted in the keeper's step. Nothing is admitted (1c-2c
            // deleted `joinEndAdmit`), and the entry is left by its generation.
            plan.leaveGeneration = entryGeneration
            if record.state == .started, !record.isLive {
                if !isJoiningRecorded(sessionID), members.playerID(for: sessionID) == nil {
                    sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
                }
                return (staleJoinAnswer(), nil)
            }
            sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
            // The router ended the attempt: the stale refusal.
            if record.mayBeAdmitted == false { return (staleJoinAnswer(), nil) }
            // The admission's ledger read refused it in the keeper's step (D2d step 2): no answer
            // reaches a connection the transport removed. The ledger names the mapped connection.
            if record.startConnectionGeneration != nil, ledgerEnded { return (.success(nil), nil) }
            // The keeper had no transport to admit through: the adapter isn't attached (§R16.4.8).
            return (.failure(JoinFlipError.notAttached), nil)
        case .waiterFailed:
            // 4a (C-M3): the waiter already failed (a flip timeout or an overflow beside the
            // held answer): nothing is bound, no registration is queued, the entry is left, and
            // the caller is answered the waiter's failure: the join never completed, and nothing
            // waits on its flip after this.
            sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
            undoBindInStep(record, sessionID: sessionID)
            plan.leaveGeneration = entryGeneration
            return (takeEndedAdmissionFailure(sessionID).map { .failure($0) } ?? staleJoinAnswer(), JoinEndFollowUp())
        case .retired, .failedAfterAdmission:
            // 2: its ender ended the binding (a disconnect, a takeover's kick, a teardown, a
            // supersede). 4b is a cell production doesn't reach (C-F1): it ends as 2 does.
            assert(cell == .retired, "cell 4b: a keeper join failed after its insert (C-F1)")
            // Still a member under the entry, flipped or joining: the admission's ticket ended
            // under it (a teardown), and the entry is left as the bind
            // found it. Otherwise the binding went first, and the entry is left first.
            var ticketEndedUnderTheMember = false
            if case .admitted(let generation) = record.state, members.admittedTicket(for: sessionID) == SenderTicket.entry(generation) {
                ticketEndedUnderTheMember = record.flippedSlot != nil || isJoiningRecorded(sessionID)
            }
            sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
            undoBindInStep(record, sessionID: sessionID)
            let answer = flippedAnswer ?? takeEndedAdmissionFailure(sessionID).map { .failure($0) } ?? staleJoinAnswer()
            if ticketEndedUnderTheMember {
                return (answer, JoinEndFollowUp(leaveGeneration: entryGeneration))
            }
            plan.leaveGeneration = entryGeneration
            return (answer, nil)
        case .terminalAdmitted:
            // 3: the connection closed outside the lanes after the admission (the closed mark),
            // or the transport's ledger says the accepted connection ended. Read before the undo,
            // which ends the session's own state. The whole admission is undone, in the
            // disconnect's order (`joinEndUndoClosed`, then the entry, then the player's state).
            let answer: Result<JoinResult?, any Error>
            if record.closed {
                if let flippedAnswer {
                    answer = flippedAnswer
                } else if let failure = takeEndedAdmissionFailure(sessionID) {
                    answer = .failure(failure)
                } else {
                    // A close with nothing on the waiter: the session already has its last frame
                    // and its close, and that was the answer. The join's caller sends nothing more
                    // and doesn't count the frame against the connection.
                    joinAttempt(of: sessionID)?.attemptEnd?.noteClose(.made)
                    answer = staleJoinAnswer()
                }
            } else {
                // The ledger: no answer reaches a connection the transport removed, and it isn't
                // counted as stale. A join that flipped first answers the flip's success (Codex
                // M1, round 2 on #1564): its waiter stays for the router's in-turn path.
                endedConnectionBindsRefused += 1
                answer = flippedAnswer ?? takeEndedAdmissionFailure(sessionID).map { .failure($0) } ?? .success(nil)
            }
            joinEndUndoClosed(plan)
            return (answer, JoinEndFollowUp(undoClosed: true))
        case .bound:
            return bindJoin(record, plan: &plan)
        }
    }

    /// Cell 5: the bind's writes, in the decision's segment. The admission's ticket is current
    /// (T), so the resolve below can't fail.
    private func bindJoin(_ record: JoinAttemptRecord, plan: inout JoinEndPlan) -> (Result<JoinResult?, any Error>, JoinEndFollowUp?) {
        let sessionID = plan.sessionID, playerID = plan.playerID
        guard let entryGeneration = plan.entryGeneration else { preconditionFailure("a bound join names its entry") }
        let flipped = record.flippedSlot != nil
        let joining = joiningSession(of: sessionID)
        // The flip moved the session's ticket from its joining record to the session.
        let carried = flipped ? sessionTicket(of: sessionID) : joining?.ticket
        plan.slot = record.flippedSlot ?? joining?.playerSlot ?? 0
        guard let carried, let ticket = resolveTicket(carried) else {
            assertionFailure("cell 5 read a current ticket in this segment")
            sessionsQuery("joinEnd", .forgetMemberAttempt(sessionID))
            undoBindInStep(record, sessionID: sessionID)
            return (staleJoinAnswer(), JoinEndFollowUp(leaveGeneration: entryGeneration))
        }
        logger.info("Session registered via Router: session=\(sessionID.rawValue), player=\(playerID.rawValue)")
        // Ready once registered (and its OnJoin consumed): a land without periodic sync runs
        // the sync phase that flips it; one with it flips at its next sync. Same segment as
        // the check: the record must still be this admission's.
        let stillJoining: Bool
        if case .took(let registered)? = sessionsQuery("bindJoin", .markJoinRegistered(sessionID, ticket: ticket)) { stillJoining = registered } else { stillJoining = false }
        let result = JoinResult(playerID: playerID, sessionID: sessionID, playerSlot: plan.slot)
        // #1328 (§R16.2.4): a join its commit step's sync pass flipped (a tick land's commit
        // tick, a tickless land's OnJoin turn) asks for no sync turn. One still joining (a
        // held flip) asks for the turn that flips it.
        plan.didBind = true
        return (.success(result), JoinEndFollowUp(requestSync: stillJoining))
    }

    /// §3's stale fallback: the land's closing under the teardown's latch Z (Codex C-M4: the
    /// teardown ended the tickets the staleness was read from), else the stale refusal, counted
    /// and answered nil.
    private func staleJoinAnswer() -> Result<JoinResult?, any Error> {
        if landClosingLatch { return .failure(JoinFlipError.landClosed) }
        staleJoinAttemptsRefused += 1
        return .success(nil)
    }

    /// §R6.3's flags for the answer of `sessionID`, read before the decision's checks.
    private func joinAnswerFlags(_ sessionID: SessionID, _ ended: JoinAnswerEnd) -> JoinAnswerFlags {
        let record = joinAttempt(of: sessionID)
        var inserted = false, failed = false
        switch ended {
        case let .answered(allowed, _, _, entryGeneration): inserted = allowed && entryGeneration != nil
        case .staleRefused, .failed: failed = true
        }
        var admitted = false, ticketCurrent = false
        if case .admitted(let generation)? = record?.state {
            admitted = true
            let memberUnderEntry = members.admittedTicket(for: sessionID) == SenderTicket.entry(generation)
            if record?.flippedSlot != nil {
                ticketCurrent = memberUnderEntry && sessionTicket(of: sessionID) != nil
            } else if let joining = joiningSession(of: sessionID) {
                ticketCurrent = memberUnderEntry && resolveTicket(joining.ticket) != nil
            }
        }
        var closed = record?.closed == true
        if record != nil, !closed, joinAnswerLedgerEnded == true { closed = true }
        var waiterFailed = false
        if let result = joinWaiters[sessionID]?.result, case .failure(let reason) = result, reason != .disconnected { waiterFailed = true }
        return JoinAnswerFlags(
            inserted: inserted, admitted: admitted, ticketCurrent: ticketCurrent, closed: closed,
            left: record?.left == true, failed: failed, waiterFailed: waiterFailed, landClosing: landClosingLatch)
    }

    // MARK: - The join answer's decision ends here

    /// The calls a join answer's decision owes, in the chain's order, after its segment: the
    /// leave by generation, the bind's leave, the closed admission's
    /// leave and its last-session clear, the join's sync. None decides anything.
    private func runJoinAnswerOwed(
        _ plan: JoinEndPlan, _ followUp: JoinEndFollowUp?, clearAfterLeave: Bool,
        answerAfterLeave: (JoinAnswerSlot, Result<JoinResult?, any Error>)?
    ) {
        let keeper = keeper, holds = holds
        joinAnswerOwedInFlight += 1
        let followUpWork = beginHostWork(category: .joinFollowUp)
        Task {
            defer { self.endHostWork(followUpWork) }
            await JoinWorkContext.$current.withValue(followUpWork) {
                if plan.didBind { await holds.at(.joinFollowUpStarted) }
                if let generation = plan.leaveGeneration { await self.leaveForJoinAnswer(keeper, plan, generation) }
                if clearAfterLeave { await self.sendJoinAnswerLeaveCompleted(plan) }
                if let (continuation, result) = answerAfterLeave { continuation.resume(with: result) }
                if let followUp {
                    if let generation = followUp.leaveGeneration { await self.leaveForJoinAnswer(keeper, plan, generation) }
                    if followUp.undoClosed {
                        if let generation = plan.entryGeneration { await self.leaveForJoinAnswer(keeper, plan, generation) }
                        // The leave's completion is an input (§R5.5): its flush clears the player's
                        // state in a segment that reads the player's sessions then.
                        await self.sendJoinAnswerLeaveCompleted(plan)
                    }
                    if followUp.requestSync {
                        await holds.at(.joinSyncRequested)
                        await keeper.requestJoinSyncTurn()
                    }
                }
            }
            self.joinAnswerOwedEnded()
        }
    }

    /// The flush of `.clearPlayerAfterJoinLeave`: the closed admission's last-session clear.
    func clearPlayerAfterJoinLeave(_ session: SessionID, _ player: PlayerID) {
        _ = clearPlayerStateIfLastSession(player, endingAttemptOf: session)
    }

    private func sendJoinAnswerLeaveCompleted(_ plan: JoinEndPlan) async {
        await holds.at(.joinAnswerLeaveCompleted)
        _ = coreSend("joinAnswerLeaveCompleted", .joinAnswerLeaveCompleted(plan.sessionID, plan.playerID))
    }

    private func leaveForJoinAnswer(_ keeper: any AdapterKeeperPort, _ plan: JoinEndPlan, _ generation: Epoch) async {
        await holds.at(.joinAnswerOwedLeave)
        // The adapter's own leave (#1069): its removal notice retires nothing, since the join's
        // answer was decided already. Marked in the segment that makes the keeper call, so
        // before the keeper's step posts the notice.
        let own = EntryOfPlayer(player: plan.playerID, generation: generation)
        ownEntryLeaves.insert(own)
        let failure = await Self.leaveEntryForJoinEnd(keeper: keeper, playerID: plan.playerID, generation: generation)
        // The keeper's step posted the notice before this return (or posted none: a failed
        // leave, or a notice lost to a full mailbox). Keep the mark through
        // the retirement flush even if the receive delivered into a backlog.
        #if DEBUG
        let beforeReceive = beforeOwnLeaveReceiveForTesting
        beforeOwnLeaveReceiveForTesting = nil
        beforeReceive?(self)
        #endif
        _ = receiveAndQuery(.takeMailbox, in: domain)
        // Hand protection from the mark to the failed session (#1732): set `ownLeaveReturned`
        // first, then drop the mark, so one of them protects the session at every mailbox take.
        // The query's own entry takes the mailbox first; a removal stepped there still finds the
        // mark.
        afterDelivery { [sessionID = plan.sessionID] adapter in
            // Review N4 on #546 B3-1c PR 1: the entry check moves into the step with the
            // membership (commit 4c); the failed check already is the step's.
            adapter.sessionsQuery("ownEntryLeaveReturned", .markOwnLeaveReturned(sessionID, entry: generation))
            let removed = adapter.ownEntryLeaves.remove(own) != nil
            #if DEBUG
            _ = adapter.adapterTraceForTesting?(.ownLeaveMark(own.player, own.generation, byRetire: false, removed: removed))
            #else
            _ = removed
            #endif
        }
        guard let failure else { return }
        logJoinEndLeaveFailure(plan, failure)
    }

    /// The decision's one read of the transport's ledger (C-F6), set for its segment only.
    private var joinAnswerLedgerEnded: Bool?
    /// What a keeper-join error outside census P16.4-b does (`JoinEndFailure`): a debug assertion;
    /// a test replaces it to record one instead of trapping.
    private var joinEndCensusMiss: @Sendable (String) -> Void = { assertionFailure($0) }
    func setJoinEndCensusMissForTesting(_ handler: @escaping @Sendable (String) -> Void) { joinEndCensusMiss = handler }
    /// Z (§R6.3): the teardown's latch, set before its core send (C-M4). Set once, at the land's
    /// end, and never cleared: its production callers are `onLandDestroyed` (after the keeper's
    /// destroy; `LandManager.removeLand` then drops this instance's adapter, and a newer instance
    /// gets its own) and the host shutdown's `endSessions(ofAbandoned:)`. The adapter isn't
    /// reused after either, so a join it answers later meets a destroyed keeper. A test that
    /// calls `endSessionTicketsForTeardown` and then joins again is outside production.
    private var landClosingLatch = false

    /// Owed join-answer calls in flight (tests wait for zero).
    private(set) var joinAnswerOwedInFlight = 0
    private var joinAnswerOwedIdleWaiters: [CheckedContinuation<Void, Never>] = []
    private func joinAnswerOwedEnded() {
        joinAnswerOwedInFlight -= 1
        guard joinAnswerOwedInFlight == 0 else { return }
        let waiters = joinAnswerOwedIdleWaiters
        joinAnswerOwedIdleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Tests: returns once no join answer's owed calls are in flight (r18: the hold settled).
    func waitForJoinAnswerOwedIdleForTesting() async {
        if joinAnswerOwedInFlight == 0 { return }
        await withCheckedContinuation { joinAnswerOwedIdleWaiters.append($0) }
    }

    /// Tests: the adapter core's outputs dropped for a key that wasn't live (r31, r31b: a join
    /// answer's decision is never one of them).
    var coreDroppedOutputsForTesting: Int { core.stats.droppedOutputs }

    /// Tests: runs in the admission's segment just before `advance(to: .admitted)`, where the
    /// router's `removeSession` can end the attempt from another thread (M8, cell 8): a test
    /// marks the attempt ended here, which no hold can do inside the keeper's step.
    private var admissionAdvanceTestHook: (@Sendable (SessionID) -> Void)?
    func setBeforeAdmissionAdvanceForTesting(_ hook: (@Sendable (SessionID) -> Void)?) { admissionAdvanceTestHook = hook }

    /// Tests: what the join answers leave behind: answers recorded and not decided (the
    /// machine's table), callers waiting, and user errors kept (r18's extension: all zero).
    func joinAnswerResidueForTesting() -> (answers: Int, callers: Int, thrown: Int) {
        (core.read { $0.joinAnswers.count }, answerSlots.count, joinAnswerThrown.count)
    }

    /// A join's end found its connection closed outside the lanes after the keeper admitted the
    /// session (#1097, I1). No disconnect may follow such a close, and one that does finds no
    /// member, so the end undoes the whole admission, in the disconnect's order: what is the
    /// session's own before the keeper's leave (this act, in the bind's worker), the entry by
    /// its generation, then the player's (`clearPlayerAfterJoinLeave`). What it doesn't take from the
    /// disconnect: the public leave and the profiler's disconnect count.
    func joinEndUndoClosed(_ plan: JoinEndPlan) {
        #if DEBUG
        noteTakeProbeForTesting("undo", "start")
        #endif
        let sessionID = plan.sessionID
        // One query, the site's first model access (#546 B3-1c PR 1 commit 4c, plan §2.4). Its
        // caller is the join answer's decision in the core's flush (`decideJoinAnswer`), in the
        // segment, so the query takes nothing there; the probe pins it (#1711 r1 F2).
        let arm = joinWaiters[sessionID]?.timeoutArm
        #if DEBUG
        noteTakeProbeForTesting("undo", "step")
        #endif
        if case .sessionEnded(let facts?)? = modelQuery("joinEndUndoClosed", .endSession(sessionID, generation: nil, marksAttemptLeft: false, flipArm: arm, entry: nil, clearsInboundClosed: true)) {
            #if DEBUG
            traceActionsEnded(sessionID, cause: "ownState", .count(facts.actionsEnded))
            #endif
            #if DEBUG
            noteTakeProbeForTesting("undo", "after")
            #endif
            finishSessionEnd(sessionID, facts, failingJoinWith: .disconnected)
            #if DEBUG
            noteTakeProbeForTesting("undo", "end")
            #endif
        }
        // The waiter was resolved just above. The join's caller gets the refusal and nobody
        // awaits the flip, so nothing else would remove it.
        joinWaiters.removeValue(forKey: sessionID)
    }

    /// A keeper leave of an entry a join's end leaves, by its generation; a failure of OnLeave is
    /// logged by the adapter (`logJoinEndLeaveFailure`) and the end goes on.
    static func leaveEntryForJoinEnd(keeper: any AdapterKeeperPort, playerID: PlayerID, generation: Epoch) async -> (any Error)? {
        do {
            try await keeper.leaveEntry(playerID: playerID, generation: generation)
            return nil
        } catch {
            return error
        }
    }

    func logJoinEndLeaveFailure(_ plan: JoinEndPlan, _ error: any Error) {
        logger.error("OnLeave failed for an entry a join's end left", metadata: [
            "sessionID": .string(plan.sessionID.rawValue),
            "playerID": .string(plan.playerID.rawValue),
            "error": .string(String(describing: error)),
        ])
    }

    /// Whether router join `attempt` of `sessionID` is stale (#97): its session's disconnect
    /// already ran here, or `playerID`'s member session joined with a newer attempt. Admitting it
    /// would supersede that newer session.
    ///
    /// Checked in the start's act, before the keeper's join. (Until #954 F2 the
    /// keeper asked again at CanJoin's decision, through `refusesStaleJoin`, #234.)
    private func staleJoinAttempt(_ attempt: UInt64, sessionID: SessionID, playerID: PlayerID) -> Bool {
        sessionsRead { $0.staleJoinAttempt(attempt, session: sessionID, player: playerID) }
    }

    /// Inbound ingress: decides where a frame goes, and dispatches it only when its session has
    /// no queue (#69). A joining session's frames are deferred to its flip; a flipped session
    /// whose deferred frames are still draining queues behind them.
    func _onMessageImpl(_ message: Data, from sessionID: SessionID, ackChecked: Bool = false) async {
        profilerCounters?.incrementMessagesReceived()
        profilerCounters?.addBytesReceived(Int64(message.count))
        // A sync ack (#332) is handled at once, also while the session's inbound is deferred or
        // queued: it touches only lag state. The router hands it over before this point.
        if tracksSyncLag, !ackChecked, let seq = SyncAckFrame.parse(message) {
            onSyncAck(seq, from: sessionID)
            return
        }
        if isInboundClosed(sessionID) {
            inboundDroppedForJoiningSessions += 1
            return
        }
        if deferJoiningFrame(message, from: sessionID) { return }
        // Step 4 (#1312 M1, §2.4): the core's queue, read in this segment. An entry exists while
        // its drain runs, also with its last frame popped and not yet dispatched (row m1-end).
        if let queued = lagRead("inboundQueueView", { $0.inboundQueueView(sessionID) }) ?? nil {
            queueBehindDrain(message, from: sessionID, queued: queued)
            return
        }
        await dispatchInbound(message, from: sessionID)
    }

    /// Decide the joining path synchronously, including while a committed timeout awaits delivery.
    func deferJoiningFrame(_ message: Data, from sessionID: SessionID) -> Bool {
        guard let inTurn = joiningSession(of: sessionID)?.inTurn else { return false }
        deferInbound(message, from: sessionID, joinFailed: inTurn.failed)
        return true
    }

    /// A joining session's frame: deferred to its flip, within the bound. Over it, the join
    /// fails with `inboundOverflow`. A failed join's record is terminal: its frames are dropped.
    private func deferInbound(_ message: Data, from sessionID: SessionID, joinFailed: Bool) {
        guard !joinFailed, let joining = joiningSession(of: sessionID) else {
            inboundDroppedForJoiningSessions += 1
            return
        }
        let limit = deferredInboundLimit
        if joining.deferredInbound.count + 1 > limit.count || joining.deferredInboundBytes + message.count > limit.bytes {
            inboundDroppedForJoiningSessions += 1
            // The write branch's one query (#546 B3-1c PR 1 commit 4d, plan §2.4, row I-mail):
            // its step re-checks the ticket read here, after its take; a join that a mail
            // stepped there ended or replaced is not failed again.
            guard case .took(true)? = sessionsQuery("deferInbound", .failJoin(sessionID, ticket: joining.ticket, reason: .inboundOverflow)) else { return }
            failInTurnJoin(sessionID: sessionID, reason: .inboundOverflow, writesModel: false)
            return
        }
        joiningHosts[sessionID]?.deferredInbound.append(message)
        joiningHosts[sessionID]?.deferredInboundBytes += message.count
        inboundDeferredForJoiningSessions += 1
    }

    /// A flipped session's frame while its deferred frames drain: queued behind them. Over the
    /// bound the session is closed: it lost an action it sent, so it must reconnect.
    /// The bound is checked here, against the queue read in this segment; the append is a core
    /// input, which steps before this segment ends (the core is idle at the ingress), so the
    /// next frame's read sees it.
    private func queueBehindDrain(_ message: Data, from sessionID: SessionID, queued: InboundQueueView) {
        let limit = deferredInboundLimit
        if queued.count + 1 > limit.count || queued.bytes + message.count > limit.bytes {
            // The queue ends and counts what it held; this frame is dropped too.
            // Terminal in this segment: no later frame of the session is dispatched.
            // One query (Review N10 on #546 B3-1c PR 1 commit 5): the error is encoded first
            // (host work, no state), then the inbound close, the queue's end and the final
            // frame are one step; the warning runs after it (#1705).
            let error = ErrorPayload(
                code: .inboundOverflow,
                message: "Too many frames were sent while the join completed"
            )
            let encoded = errorReplyEncodingFaultForTesting ? nil : try? messageEncoder.encode(TransportMessage.error(error))
            if let data = encoded {
                inboundDroppedForJoiningSessions += sendFinalFrameAndClose(data, kind: messageEncoder.encoding.frameKind, to: sessionID, endsInbound: true)
            } else {
                if case .count(let dropped)? = modelQuery("queueBehindDrain", .closeInboundQueue(sessionID)) {
                    inboundDroppedForJoiningSessions += dropped
                }
                closeSessionDetached(sessionID, generation: nil)
            }
            inboundDroppedForJoiningSessions += 1
            inboundOverflowClosures += 1
            logger.warning("Closing a session whose inbound frames went over the bound after its join", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "queued": .stringConvertible(queued.count),
            ])
            return
        }
        coreSend("inboundQueued", .inboundQueued(sessionID, message))
    }

    /// A drain's dispatch of a frame its step popped (#1312 M1, §2.2). The entry check runs
    /// first, in the segment that starts the routing, before any await: the effect hopped off
    /// the adapter after the pop, so the session may have ended since (its queue's entry went),
    /// or a later join under the same session ID may own the queue now (#1033). Either way the
    /// frame isn't routed, and it is counted as dropped. A frame past the check finishes its
    /// routing, as before M1.
    func dispatchDrainedInbound(_ message: Data, from sessionID: SessionID, drain: UInt64) async {
        guard lagRead("inboundDrainEntry", { $0.inboundQueues[sessionID]?.drain == drain }) == true else {
            inboundDroppedForJoiningSessions += 1
            return
        }
        await dispatchInbound(message, from: sessionID)
    }

    /// Decodes and routes one inbound frame. Never goes through the ingress, so a drained frame
    /// isn't queued again. A drained frame comes through `dispatchDrainedInbound`'s entry check.
    private func dispatchInbound(_ message: Data, from sessionID: SessionID) async {
        let messageSize = message.count

        // Only compute logging metadata if debug logging is enabled
        if logger.logLevel <= .debug {
        logger.debug("📥 Received message", metadata: [
            "session": .string(sessionID.rawValue),
            "bytes": .string("\(messageSize)")
        ])
        }

        // Log message payload - only compute if trace logging is enabled
        if let messagePreview = logger.safePreview(from: message) {
            logger.trace("📥 Message payload", metadata: [
                "session": .string(sessionID.rawValue),
                "payload": .string(messagePreview)
            ])
        }

        // Compute messagePreview for error logging (only if needed)
        // We compute it lazily in the catch block to avoid unnecessary work
        do {
            // Use decoding pipeline for all message decoding (centralizes format detection)
            let transportMsg: TransportMessage
            let decodeStart = ContinuousClock.now
            
            transportMsg = try decodingPipeline.decode(message)

            if let profiler {
                let decodeElapsed = ContinuousClock.now - decodeStart
                let decodeMs = Double(decodeElapsed.components.seconds) * 1000 + Double(decodeElapsed.components.attoseconds) / 1e15
                latencySampleCounter += 1
                if latencySampleCounter % 100 == 0 {
                    Task { await profiler.recordDecode(durationMs: decodeMs, bytes: messageSize) }
                }
            }

            // The sender's membership when the frame was taken, read in this segment: the
            // routing table's call leaves the adapter's executor, so a leave and a join under
            // the same session ID can run before the handler reads the session again (#1039).
            // One read in place (#1711 r1: no copy of the model per frame).
            let admitted = sessionsRead { members -> InboundSender?? in
                members.currentMembershipStamp(for: sessionID).flatMap { stamp in
                    members.clientID(for: sessionID).map { clientID -> InboundSender? in
                        // Every bind writes a sender ticket and every removal of the stamp removes
                        // it (#1055): a stamp without one is a bug, and its frame is dropped as an
                        // unbound session's.
                        members.admittedTicket(for: sessionID).map { InboundSender(stamp: stamp, clientID: clientID, ticket: $0) }
                    }
                }
            }.flatMap { sender in
                if sender == nil { assertionFailure("a bound session has a sender ticket (#1055)") }
                return sender
            }
            await holds.at(.inboundRouteCall)
            await routingTable.route(transportMsg, from: sessionID, admittedAs: admitted, to: self)
        } catch {
            profilerCounters?.incrementErrors()
            // Compute messagePreview for error logging (only when error occurs)
            let messagePreview = String(data: message, encoding: .utf8) ?? "<non-UTF8 payload>"

            logger.error("❌ Failed to decode message", metadata: [
                "sessionID": .string(sessionID.rawValue),
                "error": .string("\(error)"),
                "payload": .string(messagePreview)
            ])

            // Send error message to client using unified error format
            do {
                let errorPayload = ErrorPayload(
                    code: .invalidJSON,
                    message: "Failed to decode message: \(error)",
                    details: [
                        "sessionID": AnyCodable(sessionID.rawValue),
                        "payloadPreview": AnyCodable(messagePreview)
                    ]
                )
                let errorResponse = TransportMessage.error(errorPayload)
                let errorData = try messageEncoder.encode(errorResponse)
                enqueueOutbound(errorData, to: sessionID, kind: messageEncoder.encoding.frameKind)
            } catch {
                logger.error("❌ Failed to send decode error to client", metadata: [
                    "sessionID": .string(sessionID.rawValue),
                    "error": .string("\(error)")
                ])
            }
        }
    }

    // MARK: - Message Routing Handlers
    
    /// A join frame that reaches the adapter: the router takes every join (#1333 PR C, D1).
    func handleJoinMessage(_ message: TransportMessage, from sessionID: SessionID) async {
        logger.warning("Received Join message in TransportAdapter (should be handled by Router)", metadata: ["sessionID": .string(sessionID.rawValue)])
    }
    
    /// Handle join response from client (unexpected).
    func handleJoinResponse(from sessionID: SessionID) async {
        // Server should not receive joinResponse from client
        logger.warning("Received joinResponse from client (unexpected)", metadata: [
            "sessionID": .string(sessionID.rawValue)
        ])
    }
    
    /// Handle error message from client (unexpected).
    func handleErrorFromClient(from sessionID: SessionID) async {
        // Server should not receive error from client (errors are server->client)
        logger.warning("Received error message from client (unexpected)", metadata: [
            "sessionID": .string(sessionID.rawValue)
        ])
    }
    
    /// Handle messages that require player to be joined (action, actionResponse, event).
    /// Handles an action or a client event from a joined session. `admitted` is the sender's
    /// membership when `dispatchInbound` took the frame, before the routing table's call.
    func handlePlayerMessage(_ message: TransportMessage, from sessionID: SessionID, admittedAs admitted: InboundSender?) async {
        await holds.at(.playerMessageRouted)
        // The sender must still be the membership the frame came in under (#1039). The whole
        // stamp is compared: a version counts per player, so a later join under the same
        // session ID as another player can have the same version. A frame from a session that
        // wasn't joined (under load, a client may send before its join is acknowledged), or
        // whose session left or joined again since, is dropped and logged at debug. The player
        // and client are the ones the frame was taken under, not read again.
        guard let admitted,
              sessionsRead({ $0.currentMembershipStamp(for: sessionID) }) == admitted.stamp else {
            if logger.logLevel <= .debug {
                logger.debug("Message received from a session that isn't joined, or isn't the membership it came in under: \(sessionID.rawValue)")
            }
            return
        }
        let playerID = admitted.stamp.playerID
        let clientID = admitted.clientID
        
        switch message.kind {
        case .action:
            if case .action(let payload) = message.payload {
                logger.info("📥 Received action", metadata: [
                    "requestID": .string(payload.requestID),
                    "landID": .string(self.landID),
                    "actionType": .string(payload.action.typeIdentifier),
                    "playerID": .string(playerID.rawValue),
                    "sessionID": .string(sessionID.rawValue)
                ])

                // Decode action payload if possible - only compute if trace logging is enabled
                if logger.logLevel <= .trace {
                    // Encode AnyCodable to Data for logging preview
                    if let payloadData = try? JSONEncoder().encode(payload.action.payload),
                       let payloadString = logger.safePreview(from: payloadData) {
                        logger.trace("📥 Action payload", metadata: [
                            "requestID": .string(payload.requestID),
                            "payload": .string(payloadString)
                        ])
                    }
                }

                // Handle action request
                // Use self.landID instead of payload.landID (server identifies land from session mapping)
                await handleActionRequest(
                    requestID: payload.requestID,
                    envelope: payload.action,
                    playerID: playerID,
                    clientID: clientID,
                    sessionID: sessionID,
                    senderTicket: admitted.ticket
                )
            }

        case .actionResponse:
            if case .actionResponse(let payload) = message.payload {
                logger.info("📥 Received action response", metadata: [
                    "requestID": .string(payload.requestID),
                    "playerID": .string(playerID.rawValue),
                    "sessionID": .string(sessionID.rawValue)
                ])

                // Log response payload - only compute if trace logging is enabled
                if logger.logLevel <= .trace {
                    if let responseData = try? codec.encode(payload.response),
                       let responseString = logger.safePreview(from: responseData) {
                        logger.trace("📥 Response payload", metadata: [
                            "requestID": .string(payload.requestID),
                            "response": .string(responseString)
                        ])
                    }
                }
            }

        case .event:
            if case .event(let event) = message.payload {
                if case .fromClient(let anyClientEvent) = event {
                    logger.info("📥 Received client event", metadata: [
                        "landID": .string(self.landID),
                        "eventType": .string(anyClientEvent.type),
                        "playerID": .string(playerID.rawValue),
                        "sessionID": .string(sessionID.rawValue)
                    ])

                    // Log event payload - only compute if trace logging is enabled
                    if logger.logLevel <= .trace {
                        if let payloadData = try? codec.encode(anyClientEvent.payload),
                           let payloadString = logger.safePreview(from: payloadData) {
                            logger.trace("📥 Event payload", metadata: [
                                "eventType": .string(anyClientEvent.type),
                                "payload": .string(payloadString)
                            ])
                        }
                    }

                    do {
                        try await keeper.handleClientEvent(
                            anyClientEvent,
                            playerID: playerID,
                            clientID: clientID,
                            sessionID: sessionID,
                            ticket: admitted.ticket
                        )
                    } catch let rejection as LandInputRejection {
                        // Expected, not a handler error: the land is closing (an event still
                        // queued at teardown, or one sent while it drains), a newer join
                        // replaced this session, or the membership the session was admitted
                        // under ended before the keeper's intake (#1055). After a keeper-only
                        // leave (a host's direct keeper call) the session stays bound here, and
                        // each later event is refused the same way until the host unbinds it,
                        // or re-registers it after a keeper join inserted a new entry (a
                        // re-registration with no entry keeps the ended ticket, #1069). An event
                        // has no reply to fail, so no error frame is sent.
                        logger.debug("Client event rejected", metadata: [
                            "eventType": .string(anyClientEvent.type),
                            "playerID": .string(playerID.rawValue),
                            "sessionID": .string(sessionID.rawValue),
                            "rejection": .string("\(rejection)")
                        ])
                    } catch {
                        // Handle event processing errors
                        logger.error("❌ Event handler error", metadata: [
                            "eventType": .string(anyClientEvent.type),
                            "playerID": .string(playerID.rawValue),
                            "sessionID": .string(sessionID.rawValue),
                            "error": .string("\(error)")
                        ])

                        // Determine error code
                        let errorCode: ErrorCode
                        let errorMessage: String

                        if let payloadError = error as? ClientEventPayloadError {
                            // Refused at intake, before a handler ran (#537).
                            errorCode = .eventInvalidPayload
                            errorMessage = "\(payloadError)"
                        } else if let resolverError = error as? ResolverExecutionError {
                            errorCode = .eventHandlerError
                            errorMessage = "Event handler failed: \(resolverError)"
                        } else if let resolverError = error as? ResolverError {
                            errorCode = .eventHandlerError
                            errorMessage = "Event handler failed: \(resolverError)"
                        } else {
                            errorCode = .eventHandlerError
                            errorMessage = "Event handler error: \(error)"
                        }

                        // The reply goes by session ID, after `handleClientEvent`'s await: the
                        // session may have left and joined again meanwhile, as another player,
                        // and a reply enqueued now would reach the new connection (#1039). So it
                        // is sent only while the session is still the membership the event came
                        // in under, checked in the segment that enqueues it.
                        await holds.at(.clientEventErrorReply)
                        guard sessionsRead({ $0.currentMembershipStamp(for: sessionID) }) == admitted.stamp else {
                            logger.debug("Client event error reply dropped: its session isn't the membership the event came in under", metadata: [
                                "eventType": .string(anyClientEvent.type),
                                "sessionID": .string(sessionID.rawValue)
                            ])
                            return
                        }

                        // Send error to client
                        let errorPayload = ErrorPayload(
                            code: errorCode,
                            message: errorMessage,
                            details: [
                                "eventType": AnyCodable(anyClientEvent.type),
                                "landID": AnyCodable(landID)
                            ]
                        )
                        let errorResponse = TransportMessage.error(errorPayload)
                        if let errorData = try? messageEncoder.encode(errorResponse) {
                            enqueueOutbound(errorData, to: sessionID, kind: messageEncoder.encoding.frameKind)
                        }
                    }
                } else if case .fromServer = event {
                    logger.warning("Received server event from client (unexpected)", metadata: [
                        "sessionID": .string(sessionID.rawValue)
                    ])
                }
            }

        case .join, .joinResponse, .error:
            // Already handled in main routing
            break
        }
    }

    // MARK: - Helper Methods

    /// Send server event to specified target. When opcode 107 is enabled (opcodeMessagePack) and
    /// messages are MessagePack, events are queued and sent merged with the next state update
    /// instead of separate frames.
    ///
    /// **Hybrid configurations** (`message: .json` or `.opcodeJsonArray` with `stateUpdate:
    /// .opcodeMessagePack`, e.g. debugging or migration): opcode 107 merges events as MessagePack
    /// values, which only a MessagePack message encoder produces. So every event goes as its own
    /// frame. That is decided once at init (`eventsMerge`, #521 D10), with no body attempt.
    ///
    /// **With MessagePack messages,** an event whose body doesn't encode is lost (its own frame
    /// would fail the same way: one encoder, one conversion), which ends the land (#535 row 17).
    public func sendEvent(_ event: AnyServerEvent, to target: SwiftStateTree.EventTarget) async {
        guard enqueueEventSynchronously(event, to: target) == .lost else { return }
        // An event that reached no frame ends the land (#535 row 17).
        let failure = LandFailure(
            kind: .eventEncode,
            detail: "event \(event.type) did not encode",
            position: LandFailurePosition(stage: .eventFlush)
        )
        await failOutsideTurn(failure)
    }

    /// The synchronous core of `sendEvent`: opcode 107 queues the event body for the next merged
    /// frame; otherwise the event is encoded and enqueued to the outbound writer now, so events
    /// reach the writer in the order they are passed here.
    ///
    /// Returns where the event went.
    @discardableResult
    func enqueueEventSynchronously(
        _ event: AnyServerEvent,
        to target: SwiftStateTree.EventTarget,
        digest: CanonicalSyncEvent? = nil
    ) -> EventEnqueueOutcome {
        // A held event that took a joiner over the bound fails its join once the emit is done,
        // never inside the target resolution (#69).
        defer {
            if !heldEventOverflows.isEmpty { failHeldEventOverflows() }
        }
        let fault = eventEncodingFaultForTesting?(event.type)
        // Queue mode (opcode 107, MessagePack messages)
        if eventsMerge {
            // A body that doesn't encode means a frame that wouldn't either (one encoder, one
            // conversion): the event is lost after one encode, with no second attempt (#521 D10).
            let body: MessagePackValue
            do {
                if fault == .all {
                    throw EncodingError.invalidValue(event.type, .init(codingPath: [], debugDescription: "encoding fault (tests)"))
                }
                body = try encodingPipeline.encodeServerEventBodyOrThrow(event)
            } catch {
                logger.error("❌ Event did not encode; it is lost", metadata: [
                    "eventType": .string(event.type),
                    "error": .string("\(error)")
                ])
                return .lost
            }
            let queued = sessionsRead { members in
                eventSendingPipeline.queueForMergedSend(
                    eventBody: body,
                    target: target,
                    pendingEventManager: &pendingEventManager,
                    membershipCoordinator: members,
                    digest: digest
                )
            }
            return queued ? .queued : .noRecipient
        }
        // Hybrid (opcode 107, messages not MessagePack): no body can merge, so the event goes as
        // its own frame, decided at init (#521 D10).
        if useStateUpdateWithEvents {
            return sendEventImmediately(event, to: target, failsEncoding: fault == .all) ? .sentAlone : .lost
        }

        // Immediate mode: encoded and enqueued now. An event that doesn't encode is lost, which
        // ends the land (#535 row 17); a stale or invalid target isn't a loss.
        return sendEventImmediately(event, to: target, failsEncoding: fault == .all) ? .immediate : .lost
    }

    /// Where `enqueueEventSynchronously` put an event.
    enum EventEnqueueOutcome: Equatable {
        /// Queued for the next merged frame (opcode 107).
        case queued
        /// Opcode 107, and nothing to queue: no recipient (`.players([])`, a client without a
        /// session).
        case noRecipient
        /// Opcode 107 in a hybrid configuration (messages not MessagePack): sent as its own frame,
        /// or nothing to send (a stale target).
        case sentAlone
        /// The event did not encode: with opcode 107 and MessagePack messages its body, otherwise
        /// its own frame. Lost, so the land ends (#535 row 17).
        case lost
        /// Not opcode 107: sent as its own frame.
        case immediate
    }

    // MARK: - In-turn sync phase

    /// The isolated body of `runSyncPhaseInTurn`, run inside the keeper's turn on the shared
    /// executor. Never suspends.
    ///
    /// Enqueues `events` in order, then (if `includeSync`) plans and commits a full sync phase on
    /// `state`, whose frames go to the writer after those events.
    ///
    /// Back-pressure (`writerHoldsEarlierElementForInTurnSync`) is checked before anything is
    /// planned: `.deferredBackPressure`, and opcode 107 events stay queued for the next phase.
    ///
    /// Opcode 107 order limit (inherited from the sync phase plan): per session the merged
    /// broadcast frame comes first, then the targeted event frames, then the per-player frame. The
    /// emit order holds within each frame kind; a targeted event emitted before a broadcast event
    /// of the same turn reaches its client after it.
    ///
    /// A plan that throws ends the land (#535 row 15): `.landFailed`, and the keeper ends it in
    /// the same turn.
    ///
    /// `recording` is the keeper's (#553): with it, the phase's sync-stream entries (the
    /// resync clears, the output, the seeds) are returned as drafts, in order, whatever the
    /// result; the keeper numbers and submits them.
    func runSyncPhaseInTurnIsolated<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording? = nil
    ) -> InTurnSyncOutput {
        assert(S.self == stateType, "the keeper handed the adapter a state of another land type")
        assert(inTurnSyncStreamDrafts.isEmpty, "sync-stream drafts left from an earlier phase")
        syncPhasesEnteredForTesting += 1
        if let probe = beforeSyncPhaseForHarness {
            beforeSyncPhaseForHarness = nil
            probe(self)
        }
        let result = runSyncPhaseInTurnResult(state: state, events: events, includeSync: includeSync, recording: recording)
        let drafts = inTurnSyncStreamDrafts
        inTurnSyncStreamDrafts = []
        // Events still queued after a commit (kept by it, or queued after it): the keeper asks
        // for one more sync-only turn on a land without periodic sync.
        var keepsEvents = false
        if case .committed = result { keepsEvents = pendingEventManager.hasAnyEvents }
        return InTurnSyncOutput(result, syncStream: drafts, keepsEvents: keepsEvents)
    }

    private func runSyncPhaseInTurnResult<S: StateNodeProtocol>(
        state: S,
        events: [InTurnServerEvent],
        includeSync: Bool,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncResult {
        let digestsEvents = useStateUpdateWithEvents && !events.isEmpty && recording != nil
        for item in events {
            let digest = digestsEvents ? SyncStreamCanonical.canonicalEvent(item) : nil
            let outcome = enqueueEventSynchronously(item.event, to: item.target, digest: digest)
            if outcome == .lost {
                // An event that reached no frame ends the land (#535 row 17). One sent alone
                // (a hybrid configuration) isn't a loss.
                let failure = LandFailure(
                    kind: .eventEncode,
                    detail: "event \(item.event.type) did not encode",
                    position: LandFailurePosition(stage: .syncPhase)
                )
                outputGate.close(failure)
                return .landFailed(failure)
            }
            if digestsEvents, let sequence = item.sequence {
                switch outcome {
                case .noRecipient: syncStreamUnqueuedEvents.append(sequence)
                case .sentAlone: syncStreamUnmergedEvents.sentAlone.append(sequence)
                case .lost: syncStreamUnmergedEvents.lost.append(sequence)
                case .queued, .immediate: break
                }
            }
        }
        guard includeSync else { return .notRequested }
        // After teardown nothing is sent any more.
        guard !outboundWriter.isFinished else { return .skipped }
        // The freeze first (#546 L2a): a frozen phase always leaves its sync to the resume, also
        // while the writer still holds the settle's frames.
        if debugDeferSyncIfFrozen() { return .skipped }
        if writerHoldsEarlierElementForInTurnSync() {
            syncSkips.outboundBacklog += 1
            profilerCounters?.incrementSyncSkipsBacklog()
            profilerCounters?.incrementSyncDeferredTurns()
            return .deferredBackPressure
        }
        let (connected, joined, empty) = sessionsRead { ($0.connectedSessions.count, $0.joinedCount, $0.isEmpty) }
        profilerCounters?.setSessionCounts(connected: connected, joined: joined)
        guard !empty else { return .skipped }
        // Read once: `setDirtyTrackingEnabled` may change `enableDirtyTracking` while the phase runs.
        let clearDirtyFlags = enableDirtyTracking
        let joiners = readyInTurnJoins(limit: joinFlipBudgetForTesting ?? JoinFlipConfig.budget).map { entry in
            SyncPhaseJoiner(
                recipient: SyncPhaseRecipient(sessionID: entry.sessionID, playerID: entry.joining.playerID),
                ticket: entry.joining.ticket,
                joinResponse: entry.joining.inTurn.joinResponse
            )
        }
        do {
            let read = recording.map { SyncOutputRead(turnKind: $0.turnKind, position: $0.position) }
            try runFullSyncPhase(state: state, read: read, joiners: joiners)
            return .committed(clearDirtyFlags: clearDirtyFlags)
        } catch {
            logger.error("Sync operation failed", metadata: [
                "message": .string("❌ In-turn sync phase failed"),
                "error": .string("\(error)")
            ])
            // The first throw ends the land (#535 row 15): the plan committed and sent nothing.
            // A frame that didn't encode (rows 9, 10, 12) arrives as its own `LandFailure`.
            return .landFailed(error as? LandFailure ?? LandFailure(
                kind: .syncPlan,
                detail: String(describing: error),
                position: LandFailurePosition(stage: .syncPhase)
            ))
        }
    }
    
    /// `sessionIDs` without the sessions sync-lag tracking holds pending (#332): an event sent at
    /// emit (the encodings without merged frames) is dropped and counted for them, as the plan
    /// drops the ones it consumes.
    private func withoutPendingSyncLag(_ sessionIDs: [SessionID]) -> [SessionID] {
        guard tracksSyncLag, let pending = lagRead("withoutPendingSyncLag", {
            $0.lag.isEmpty ? [] : Set($0.lag.filter { $0.value.dropsEvents }.keys) // unordered: into-set-or-dict
        }), !pending.isEmpty else { return sessionIDs }
        var dropped = 0
        let kept = sessionIDs.filter { sessionID in
            guard pending.contains(sessionID) else { return true }
            dropped += 1
            return false
        }
        if dropped > 0 {
            syncLagDroppedEvents += dropped
            syncLagProfilerCounters?.addSyncLag(.init(droppedEvents: dropped))
        }
        return kept
    }

    /// Send event immediately (encode and transport.send).
    ///
    /// The path for every event when opcode 107 is disabled, and in a hybrid configuration (opcode
    /// 107 with `json` or `opcodeJsonArray` messages, decided at init, #521 D10).
    /// Handles encoding, validation, logging, and actual transport.send call.
    /// Returns false when the event did not encode (it is lost); true otherwise, also when its
    /// target has no current recipient.
    @discardableResult
    private func sendEventImmediately(
        _ event: AnyServerEvent,
        to target: SwiftStateTree.EventTarget,
        failsEncoding: Bool = false
    ) -> Bool {
        do {
            if failsEncoding {
                throw EncodingError.invalidValue(event.type, .init(codingPath: [], debugDescription: "encoding fault (tests)"))
            }
            guard let decision = try sessionsRead({ members in
                Result { try eventSendingPipeline.prepareImmediateSend(event: event, target: target, membershipCoordinator: members) }
            }).get() else {
                return true  // Target is invalid or stale
            }
            
            guard case .immediate(let data, let transportTarget, let targetDescription) = decision else {
                logger.warning("⚠️ Unexpected queued decision in immediate mode")
                return true
            }
            
            let dataSize = data.count
            
            // Special case: multiple players (send to each session individually)
            if case .players(let playerIDs) = target {
                let playerIDsString = playerIDs.map { $0.rawValue }.joined(separator: ", ")
                logger.info("📤 Sending event to multiple players", metadata: [
                    "eventType": .string(event.type),
                    "playerIDs": .string(playerIDsString),
                    "bytes": .string("\(dataSize)")
                ])

                for playerID in playerIDs {
                    guard sessionsRead({ members in
                        members.currentMembershipStamp(for: playerID).map { members.isPlayerCurrent(playerID, expected: $0.version) } ?? false
                    }) else {
                        continue
                    }
                    // The filtered expansion: a joining session gets no `.players` event either.
                    guard !outputGate.isClosed else { continue }
                    let frame = EncodedFrame(data: data, kind: messageEncoder.encoding.frameKind)
                    enqueueOutbound(data, kind: frame.kind, toSessions: withoutPendingSyncLag(sessionIDs(for: .player(playerID), holding: frame)))
                }
                return true
            }
            
            // Standard case: single target
            logger.info("📤 Sending server event", metadata: [
                "eventType": .string(event.type),
                "target": .string(targetDescription),
                "landID": .string(landID),
                "bytes": .string("\(dataSize)"),
                "encoding": .string("\(messageEncoder.encoding.rawValue)")
            ])
            
            // Debug: Log actual data size breakdown for trace level
            if logger.logLevel <= .trace {
                let hexPreview = HexEncoding.lowercaseHexString(data, separator: " ")
                logger.trace("📤 Event data breakdown", metadata: [
                    "eventType": .string(event.type),
                    "totalBytes": .string("\(dataSize)"),
                    "hexPreview": .string(hexPreview),
                    "encoding": .string("\(messageEncoder.encoding.rawValue)")
                ])
            }

            // Log event payload - only compute if trace logging is enabled
            if logger.logLevel <= .trace {
                if let payloadData = try? codec.encode(event.payload),
                   let payloadString = logger.safePreview(from: payloadData) {
                    logger.trace("📤 Event payload", metadata: [
                        "eventType": .string(event.type),
                        "target": .string(targetDescription),
                        "payload": .string(payloadString)
                    ])
                }
            }

            guard !outputGate.isClosed else { return true }
            let frame = EncodedFrame(data: data, kind: messageEncoder.encoding.frameKind)
            enqueueOutbound(data, kind: frame.kind, toSessions: withoutPendingSyncLag(sessionIDs(for: transportTarget, holding: frame)))
            return true
        } catch {
            logger.error("❌ Failed to send event", metadata: [
                "eventType": .string(event.type),
                "error": .string("\(error)")
            ])
            return false
        }
    }

    /// Encoded targeted event bodies in `events` for a given client (sessionID + playerID).
    ///
    /// - Parameter endIndex: Stop before this index (the count the plan read).
    private func pendingTargetedEventBodies(
        events: PendingEventManager,
        for sessionID: SessionID,
        playerID: PlayerID,
        endingBefore endIndex: Int,
        before endFacts: SessionEndFacts? = nil
    ) -> [MessagePackValue] {
        // `endFacts`: the session's end already unbound it; its membership is read as it was before
        // (K2), what its step returned; every other session and player as it is now.
        let members = self.members
        let clientID = endFacts.map { $0.clientID } ?? members.clientID(for: sessionID)
        return events.pendingTargetedBodies(
            for: sessionID,
            playerID: playerID,
            clientID: clientID,
            isSessionCurrent: { session, version in
                if let endFacts, session == sessionID { return endFacts.sessionVersion == version }
                return members.isSessionCurrent(session, expected: version)
            },
            isPlayerCurrent: { player, version in
                if let endFacts, player == endFacts.player { return endFacts.playerVersion == version }
                return members.isPlayerCurrent(player, expected: version)
            },
            endingBefore: endIndex
        )
    }


    /// Appends one event frame (opcode 103) per body for `sessionID`. A frame that doesn't
    /// pack ends the land (#535 row 17): the event would be lost.
    private func appendEventFrames(
        _ eventBodies: [MessagePackValue],
        to sessionID: SessionID,
        into frames: inout [SyncPhaseFrame]
    ) throws {
        for body in eventBodies {
            // A body that isn't an array is skipped before the fault hook, as it always was.
            guard case .array = body else { continue }
            do {
                if let fault = eventFramePackFaultForTesting, fault(sessionID) {
                    throw SyncPhaseInjectedEncodeFault()
                }
                guard let data = try encodingPipeline.packEventFrame(body) else { continue }
                // MessagePack (`packEventFrame`): binary.
                frames.append(SyncPhaseFrame(data: data, sessionID: sessionID, kind: .binary))
            } catch {
                throw LandFailure(
                    kind: .eventEncode,
                    detail: "event frame: \(error)",
                    position: LandFailurePosition(stage: .syncPhase)
                )
            }
        }
    }

    /// Trigger immediate state synchronization
    ///
    /// NOTE: Parallel sync optimization was tested but did not show performance improvements.
    /// Benchmark results showed that TaskGroup overhead and actor isolation costs exceeded
    /// the benefits of parallel diff computation, even with 50+ players. The serial version
    /// remains simpler and performs equally well or better in practice.
    ///
    /// Future optimization opportunities:
    /// - Batch per-player snapshot extraction for multiple players
    /// - Cache per-player snapshots if state hasn't changed
    /// - Consider incremental sync for large state trees
    func _syncNowImpl() async {
        // One sync-only turn on the keeper, now (#546 L2a).
        _ = await keeper.syncTurnNow(attachment: keeperAttachment, reason: .syncNow, ticket: nil)
    }

    /// Tests: returns once no background sync task is left (the lag
    /// timer's request) and the keeper has no requested sync work pending (a writer-drain
    /// retry, a join-sync turn, a requested turn after a turn). The
    /// differential harness runs with its loops off and awaits this after each sync it asks for,
    /// so a skipped or deferred phase's retry is part of that step. Also returns when its task is
    /// cancelled (a test bounds it with `withinHangBound`).
    package func waitForBackgroundSyncsForTesting() async {
        while !Task.isCancelled {
            // A background sync is a flow on the adapter's core (B2-1): its end is its retirement.
            if hasLiveBackgroundSyncs {
                await waitForBackgroundIdleForTesting()
                continue
            }
            if await keeper.hasRequestedSyncWorkForTesting {
                await keeper.waitForRequestedSyncTurnsForTesting()
                continue
            }
            return
        }
    }

    /// The kind of a call into the adapter's core, which decides where the core would stop on it.
    package enum CoreEntryKind: Sendable, CaseIterable {
        case query
        case send
        case read
    }

    /// Whether a call of `kind` into the adapter's core from `entry` would stop the process in
    /// the core (#546 B2-1, narrowed in B2-2 from probe P-B22-1, plan rev 0.4 §3.3): a query
    /// from inside a step or a read (`TurnCore.stepAnswer`), a read from inside a step
    /// (`TurnCore.read`), a send from inside a read made outside a segment (its step would enter
    /// while the read is open). This guard refuses those first, through the keeper
    /// (`refuseNestedQuery`), which ends the land as for any re-entry. Every other cell is the
    /// core's to take: a send from a step or a segment queues, a query from `flush` steps in the
    /// segment, reads nest.
    func refusesNestedCoreEntry(_ entry: String, _ kind: CoreEntryKind) -> Bool {
        let stops: Bool
        switch kind {
        case .query: stops = core.isStepping || core.isReading
        case .send: stops = core.isReading && !core.isInSegment
        case .read: stops = core.isStepping
        }
        guard stops else { return false }
        // The adapter's attachment says which gate the refusal closes (#1522 I6).
        let attachment = keeperAttachment
        keeper.assumeIsolated { $0.refuseNestedQuery(through: "TransportAdapter.\(entry)", closing: self, attachment: attachment) }
        return true
    }

    /// Sends `input` to the adapter's core, unless `refusesNestedCoreEntry` refused it: false
    /// when refused.
    @discardableResult
    func coreSend(_ entry: String, _ input: AdapterMachine.Input) -> Bool {
        guard !refusesNestedCoreEntry(entry, .send) else { return false }
        return checkedSend(input, in: domain)
    }

    /// One site's write to the adapter's sessions (#546 B3-1c PR 1, plan §2.1, §2.4): the
    /// site's first statement on moved state, so its entry's mailbox take precedes every write
    /// of the site, and its guards run in the step. From host code or an act it is an entry;
    /// from `flush`, an in-segment query (no take); from the keeper's step, a nested
    /// `checkedQuery` (no take). nil: refused (a re-entry, which ends the land in
    /// `refusesNestedCoreEntry`, or a nested entry into a recorded core, which no production
    /// adapter makes): the site's decision is lost, and the land fails here too.
    @discardableResult
    func sessionsQuery(_ entry: String, _ write: SessionsWrite, endingFlipTimer arm: UInt64? = nil) -> SessionsAnswer? {
        guard case .sessions(let answer)? = lagQuery(entry, .sessions(write, endingFlipTimer: arm)) else {
            assertionFailure("TransportAdapter.\(entry): the sessions query was refused (#546 B3-1c PR 1)")
            closeAndNoteOutsideTurn(LandFailure(kind: .keeperReentry, detail: "Lost adapter decision: sessions query refused at \(entry)", position: LandFailurePosition(stage: .input)))
            return nil
        }
        return answer
    }

    /// A query that writes the model, refused only by a nested entry into a recorded or
    /// replayed core: refused, the decision is lost, so the land fails closed, as
    /// `sessionsQuery` (#546 B3-1c PR 1 commit 5: the 4c and 4d machine queries had taken
    /// `lagQuery`'s silent nil).
    func modelQuery(_ entry: String, _ query: AdapterMachine.Query) -> AdapterMachine.Answer? {
        guard let answer = lagQuery(entry, query) else {
            assertionFailure("TransportAdapter.\(entry): the model query was refused (#546 B3-1c PR 1)")
            closeAndNoteOutsideTurn(LandFailure(kind: .keeperReentry, detail: "Lost adapter decision: model query refused at \(entry)", position: LandFailurePosition(stage: .input)))
            return nil
        }
        return answer
    }

    func knownConnectionGeneration(of sessionID: SessionID) -> UInt64? { sessionsRead { $0.connectionGenerations[sessionID] } }
    func memberJoinAttempt(of sessionID: SessionID) -> UInt64? { sessionsRead { $0.memberJoinAttempts[sessionID] } }
    func isEnded(_ sessionID: SessionID) -> Bool { sessionsRead { $0.ended.contains(sessionID) } }
    var noSessionEnded: Bool { sessionsRead { $0.ended.isEmpty } }
    func isInboundClosed(_ sessionID: SessionID) -> Bool { sessionsRead { $0.inboundClosed.contains(sessionID) } }
    func sessionTicket(of sessionID: SessionID) -> SessionTicket? { sessionsRead { $0.tickets.ticket(for: SessionLifeKey(sessionID)) } }
    func isTicketCurrent(_ ticket: SessionTicket) -> Bool { sessionsRead { $0.tickets.isCurrent(ticket) } }
    func resolveTicket(_ ticket: SessionTicket) -> SessionTicket? { sessionsRead { $0.tickets.resolve(ticket) } }

    #if DEBUG
    /// Tests only (#546 B3-1c PR 1, a test seam): `site point takes` lines, the core's entry
    /// takes so far at a site's start and at its unbind, so a row counts the takes before it.
    package var takeProbeForTesting: [String] = []
    func noteTakeProbeForTesting(_ site: String, _ point: String) {
        takeProbeForTesting.append("\(site) \(point) \(core.entryTakesForTesting)")
    }
    #endif

    /// A read of the adapter's sessions, between steps (#546 B3-1c PR 1, plan §2.2).
    func sessionsRead<R>(_ body: (borrowing AdapterSessions) -> R) -> R {
        core.read { body($0.sessions) }
    }

    /// A lag query on the adapter's core, or nil when `refusesNestedCoreEntry` refused it.
    func lagQuery(_ entry: String, _ query: AdapterMachine.Query) -> AdapterMachine.Answer? {
        guard !refusesNestedCoreEntry(entry, .query) else { return nil }
        return checkedQuery(query, in: domain)
    }

    /// A read of the adapter's machine, or nil when `refusesNestedCoreEntry` refused it.
    func lagRead<R>(_ entry: String, _ body: (borrowing AdapterMachine) -> R) -> R? {
        guard !refusesNestedCoreEntry(entry, .read) else { return nil }
        return core.read(body)
    }

    #if DEBUG
    /// Tests: the nested-entry probe's last outcome (`nestedEntryProbeForTesting`).
    var nestedEntryProbeRefused: Bool?
    /// Tests: the kind of entry the nested-entry probe makes.
    var nestedEntryProbeKind: CoreEntryKind = .query
    /// Tests: whether `flush` makes the nested-entry probe's entry inside a read it opens.
    var nestedEntryProbeInRead = false
    /// Tests: what `flush` runs instead of the nested-entry probe, once
    /// (`runInCoreSegmentForTesting`).
    var coreSegmentBodyForTesting: (@Sendable (isolated TransportAdapter) -> Void)?
    /// Tests: what the next sync commit does in its part 3 (`SyncCommitPart3Probe`).
    private var syncCommitPart3Probe: SyncCommitPart3Probe?
    /// Tests: the keeper's sync ticket the `.keeperSyncTurn` probe enters with.
    private var syncCommitPart3Ticket: SyncTurnTicket?
    /// Tests: a detail the next sync phase sets between its plan and its commit (B2-D8).
    private var syncStreamDetailBeforeCommit: SyncStreamRecordingDetail?
    /// Tests: runs between a lag timer pass and its after-pass (a test moves the clock there).
    private var lagPassEndedHook: (@Sendable () -> Void)?
    #endif

    /// The attachment the keeper handed this adapter at its attach (#1522 §3.4,
    /// `keeperAttached`), presented with each sync request. Nil until the keeper attached it; a
    /// detach leaves it here, retired, so the keeper refuses it. Written by the keeper's attach
    /// step on the executor the two share.
    var keeperAttachment: KeeperAttachment?

    /// The keeper's sync ticket for this adapter, in the adapter's segment (they share an
    /// executor): a flow worker's act (`AdapterAccess`).
    func keeperSyncTurnTicket() -> SyncTurnTicket? {
        let attachment = keeperAttachment
        return keeper.assumeIsolated { $0.syncTurnTicket(attachment: attachment) }
    }

    /// One sync-only keeper turn under `ticket`, in the adapter's segment: a flow worker's act.
    func keeperSyncTurnNow(reason: SyncTurnReason, ticket: SyncTurnTicket) -> InTurnSyncResult {
        let attachment = keeperAttachment
        return keeper.assumeIsolated { $0.syncTurnNow(attachment: attachment, reason: reason, ticket: ticket) }
    }

    /// One requested sync-only turn on the keeper, through this adapter (in-turn only).
    func requestSyncTurn(reason: SyncTurnReason) async -> InTurnSyncResult {
        await keeper.syncTurnNow(attachment: keeperAttachment, reason: reason, ticket: nil)
    }

    /// Tests: the keeper's requested sync work (`LandKeeper.waitForRequestedSyncTurnsForTesting`).
    func keeperHasRequestedSyncWorkForTesting() async -> Bool {
        await keeper.hasRequestedSyncWorkForTesting
    }

    func waitForKeeperRequestedSyncWorkForTesting() async {
        await keeper.waitForRequestedSyncTurnsForTesting()
    }

    /// Sync cycles skipped so far (tests and diagnostics, such as a benchmark checking that every
    /// cycle it requested ran). Not a supported API.
    @_spi(Diagnostics) public func syncSkipCounts() -> SyncSkipCounts {
        syncSkips
    }

    /// The frame prefix cache's counts so far, for this adapter's opcode encoder (zero for
    /// another encoder): diagnostics, such as a benchmark reporting cache hits with the cache on
    /// (#392). The counts include every frame, warm-up and joins too; a caller that wants a
    /// window takes the difference of two reads. Not a supported API.
    @_spi(Diagnostics) public func framePrefixCacheCounts() -> FramePrefixCacheCounts {
        let cache: FramePrefixCache?
        if let encoder = stateUpdateEncoder as? OpcodeJSONStateUpdateEncoder {
            cache = encoder.framePrefixCache
        } else if let encoder = stateUpdateEncoder as? OpcodeMessagePackStateUpdateEncoder {
            cache = encoder.framePrefixCache
        } else {
            cache = nil
        }
        guard let cache else { return FramePrefixCacheCounts() }
        return FramePrefixCacheCounts(resumes: cache.resumes, reusedSplits: cache.reusedSplits)
    }

    // MARK: - Sync lag (#332)

    /// Sync-lag profile counters of the test's own, apart from the shared profiler's window.
    package func setSyncLagProfilerCountersForTesting(_ counters: TransportProfilerCounters) {
        syncLagProfilerCounters = counters
    }

    /// Shortens the lag timer's period (tests); applies to a timer started after it.
    package func setSyncLagTimerIntervalForTesting(_ interval: Duration) {
        syncLagTimerInterval = interval
    }

    /// The plan's first step (D1): classifies each recipient with its lag state and returns the
    /// recipients the plan sends to. A pending session, newly or still, and one with a close due
    /// are left out (no frames, no events). A resync due is planned in the full plan (the player
    /// as an unsynced recipient, its view typed a resync, every session of the player with it).
    /// Only the commit writes what it decided.
    private func classifySyncLag(
        _ recipients: [SyncPhaseRecipient],
        events: PendingEventManager,
        into plan: inout SyncPhasePlan
    ) -> [SyncPhaseRecipient] {
        guard tracksSyncLag, let lagged = lagRead("classifySyncLag", { machine in
            machine.lag.isEmpty ? nil : (machine.lag, machine.lagPolicy)
        }) ?? nil else { return recipients }
        let (syncLag, syncLagPolicy) = lagged
        let now = coreClock.now
        plan.syncLag.at = now
        var kept: [SyncPhaseRecipient] = []
        kept.reserveCapacity(recipients.count)
        var resyncPlayers = Set<PlayerID>()
        for recipient in recipients {
            guard let session = syncLag[recipient.sessionID], !isEnded(recipient.sessionID) else {
                kept.append(recipient)
                continue
            }
            switch session.decide(now: now, policy: syncLagPolicy) {
            case .none:
                if session.plansFrames { kept.append(recipient) }
            case .markPending:
                plan.syncLag.markPending.append(recipient.sessionID)
            case .resync:
                plan.syncLag.resyncs[recipient.sessionID] = true
                resyncPlayers.insert(recipient.playerID)
                kept.append(recipient)
            case .close(let code):
                plan.syncLag.closes.append((recipient.sessionID, code))
            }
        }
        if !resyncPlayers.isEmpty {
            for recipient in kept where resyncPlayers.contains(recipient.playerID) && plan.syncLag.resyncs[recipient.sessionID] == nil {
                plan.syncLag.resyncs[recipient.sessionID] = false
            }
        }
        plan.syncLag.resyncPlayers = resyncPlayers
        plan.digest?.resyncPlayers = resyncPlayers
        if plan.digest != nil, kept.count != recipients.count {
            // A player none of whose sessions is kept gets nothing from this plan (#572).
            let keptPlayers = Set(kept.map(\.playerID))
            plan.digest?.withheldPlayers = Set(recipients.map(\.playerID)).subtracting(keptPlayers)
        }
        planResyncPlayers = resyncPlayers
        // The events this plan consumes for a session it leaves out are lost to that session:
        // counted (its targeted ones and its share of the broadcast ones).
        if useStateUpdateWithEvents && kept.count != recipients.count {
            let keptSessions = Set(kept.map(\.sessionID))
            for recipient in recipients where !keptSessions.contains(recipient.sessionID) {
                plan.syncLag.droppedEvents += events.broadcastEventCount + pendingTargetedEventBodies(
                    events: events, for: recipient.sessionID, playerID: recipient.playerID,
                    endingBefore: events.targetedEventCount
                ).count
            }
        }
        return kept
    }

    /// A sync ack from the session (#332): synchronous, and it touches only the session's lag
    /// state. A session with none (joining, its firstSync not committed, ended or closing) drops
    /// it, and nothing is created by key. Each ack costs a lookup plus the entries it pops, no
    /// more than any other inbound message; nothing bounds a client's ack rate separately.
    func onSyncAck(_ seq: UInt64, from sessionID: SessionID) {
        let taken: Bool
        if tracksSyncLag, !isEnded(sessionID) {
            // A refused query (the land is ending) isn't a dropped ack.
            guard let answer = lagQuery("onSyncAck", .lagAck(sessionID, seq: seq)) else { return }
            if case .applied(true) = answer { taken = true } else { taken = false }
        } else {
            taken = false
        }
        guard taken else {
            syncLagDroppedAcks += 1
            syncLagProfilerCounters?.addSyncLag(.init(droppedAcks: 1))
            return
        }
    }

    /// A session's firstSync committed with `plan`: its lag tracking starts.
    private func startSyncLagTracking(_ sessionID: SessionID, plan: SyncPhasePlan) {
        guard let seq = plan.syncSeq, !outboundWriter.isFinished else { return }
        guard lagQuery("startSyncLagTracking", .lagStart(sessionID, seq: seq, at: plan.syncLag.at)) != nil else { return }
        startSyncLagTimerIfNeeded()
    }

    /// Starts the timer when none runs: a core timer (`.lagTimerStart`), whose wake `flush`
    /// answers with one synchronous pass (`runSyncLagTimerPass`). The start is a new epoch,
    /// which ends an older epoch's lag sync, so its worker acts on nothing.
    private func startSyncLagTimerIfNeeded() {
        guard let policy = syncLagPolicy, !policy.decisionsOff else { return }
        if syncCommitInPart3 {
            lagTimerStartAfterCommit = true
            return
        }
        coreSend("startSyncLagTimer", .lagTimerStart(interval: syncLagTimerInterval))
    }

    // MARK: - Named test observations (#555)

    /// Tests: one join attempt, by its session and the router's attempt number (nil for a join
    /// that didn't come through the router).
    package struct JoinAttemptKey: Hashable, Sendable {
        package let sessionID: SessionID
        package let attempt: UInt64?

        package init(sessionID: SessionID, attempt: UInt64?) {
            self.sessionID = sessionID
            self.attempt = attempt
        }
    }

    #if DEBUG
    /// Join attempts whose in-turn flip a sync phase committed.
    private var joinFlipsCommitted: Set<JoinAttemptKey> = []
    /// Join attempts whose flip or full view committed (#564).
    private var initialSyncsCommitted: Set<JoinAttemptKey> = []
    /// Off until a test opts in, so a debug server keeps no key per join.
    private var capturesJoinCommits = false

    /// Tests only: how many joiners each sync commit that flipped any flipped, in order. Kept
    /// only after `captureJoinCommitsForTesting()`, as the join commits above.
    private(set) var flipsPerCommitForTesting: [Int] = []

    /// Recorded in the commit's segment, so a test reads it at any later checkpoint.
    private func noteJoinCommitForTesting(_ sessionID: SessionID, flipped: Bool) {
        guard capturesJoinCommits else { return }
        let key = JoinAttemptKey(sessionID: sessionID, attempt: memberJoinAttempt(of: sessionID))
        if flipped { joinFlipsCommitted.insert(key) }
        initialSyncsCommitted.insert(key)
    }
    #endif

    /// Tests: starts recording the join commits `joinFlippedForTesting` and
    /// `initialSyncCommittedForTesting` read. Before it, both read false. DEBUG builds only.
    package func captureJoinCommitsForTesting() {
        #if DEBUG
        capturesJoinCommits = true
        #endif
    }

    /// Tests: the attempt's in-turn flip committed. Unlike the join's waiter, this can't read as
    /// success for a join that never flipped: it is recorded only by the commit.
    package func joinFlippedForTesting(_ key: JoinAttemptKey) -> Bool {
        #if DEBUG
        return joinFlipsCommitted.contains(key)
        #else
        return false
        #endif
    }

    /// Tests: the attempt's initial sync committed.
    package func initialSyncCommittedForTesting(_ key: JoinAttemptKey) -> Bool {
        #if DEBUG
        return initialSyncsCommitted.contains(key)
        #else
        return false
        #endif
    }

    /// The keeper admitted this session and its bind is still pending.
    package func admittedNotRegisteredForTesting(_ sessionID: SessionID) async -> Bool {
        joiningSession(of: sessionID)?.inTurn.transportRegistered == false
    }

    /// Tests insert a start record before calling the in-step admission directly.
    package func expectAdmissionForTesting(
        _ sessionID: SessionID,
        joinResponse: @escaping @Sendable (PlayerID, Int32) throws -> Data
    ) {
        nextJoinStartKey += 1
        let key = nextJoinStartKey
        joinAttemptHosts[key] = JoinAttemptHost(handle: nil, authInfo: nil, joinResponse: joinResponse, joinDeadline: nil, attemptEnd: nil)
        sessionsQuery("expectAdmissionForTesting", .recordJoinAttempt(sessionID, JoinAttemptProjection(
            attempt: nil, connectionGeneration: nil, requestedPlayer: PlayerID(""), startKey: key
        ), memberAttempt: nil))
    }


    /// Tests: how a session's join ended here: whether the session has a tombstone
    /// (`endedSessions`), and whether a flip waiter is still kept for it. Neither has another
    /// reader a test can use: the tombstone is what tells a close that ended the session from
    /// one that changed nothing, and a waiter left behind is a leak no caller would see.
    package func joinEndStateForTesting(_ sessionID: SessionID) -> (ended: Bool, waiter: Bool) {
        (isEnded(sessionID), joinWaiters[sessionID] != nil)
    }

    /// Tests: whether the adapter still holds a join attempt's bookkeeping for the session: its
    /// expected admission, and its member join attempt.
    package func joinBookkeepingForTesting(_ sessionID: SessionID) -> (expectedAdmission: Bool, memberJoinAttempt: Bool) {
        (hasJoinAttempt(sessionID), memberJoinAttempt(of: sessionID) != nil)
    }

    /// Tests: what the host's own tables still hold for joins, by table, with the empty ones left
    /// out (#546 1c-2): a settled join leaves nothing in any.
    package func joinHostTablesForTesting() -> String {
        [("waiters", joinWaiters.count), ("joining", joiningHosts.count), ("attempts", joinAttemptHosts.count), ("slots", answerSlots.count),
         ("answers", routerAnswerEnds.count), ("starts", flowBehavior.joinStartHosts.withLock { $0.count })]
            .filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }

    /// Join starts awaiting an answer and live timeout chains, including those parked on lanes.
    package func pendingChainRendezvousCountForTesting() -> Int {
        flowBehavior.joinStartHosts.withLock { $0.count } + core.read { model in
            model.flows.records.values.count { $0.definition == AdapterFlowBehavior.flipTimeoutIndex }
        }
    }

    /// Tests: an opaque token for the session's current membership ticket, nil when it has none.
    package func sessionTicketForTesting(_ sessionID: SessionID) -> SessionTicket? {
        sessionTicket(of: sessionID)
    }

    /// Tests: whether that same ticket is still current.
    package func ticketIsCurrentForTesting(_ ticket: SessionTicket) -> Bool {
        isTicketCurrent(ticket)
    }

    /// Tests: the session's pending action jobs whose answers the adapter still tracks.
    package func pendingActionCountForTesting(_ sessionID: SessionID) -> Int {
        lagRead("pendingActionCount") { model in
            model.actionsBySession[sessionID]?.count(where: { model.actions[$0]?.awaiting == true }) ?? 0
        } ?? 0
    }

    /// Tests: whether the lag timer is running.
    var syncLagTimerRunningForTesting: Bool { lagRead("syncLagTimerRunning") { $0.lagTimerRuns } ?? false }

    /// The lag timer's epoch; 0 when the read is refused (the land is ending).
    private var syncLagTimerEpoch: UInt64 { lagRead("syncLagTimerEpoch") { $0.lagTimerEpoch } ?? 0 }

    /// Stops the timer (teardown): a new epoch, every lag sync ended, the core's wake dropped.
    func stopSyncLagTimer() {
        coreSend("stopSyncLagTimer", .lagTimerStop)
    }

    /// The lag timer's wake (`.lagViewNeeded`, from `flush`): one pass of `epoch`, then the
    /// timer re-arms or lapses on what the pass decided. A refused pass (the land is ending)
    /// makes no second entry. Returns whether the timer goes on.
    @discardableResult
    func runSyncLagTimerPass(epoch: UInt64) -> Bool {
        guard let goesOn = syncLagTimerPass(epoch: epoch) else { return false }
        #if DEBUG
        lagPassEndedHook?()
        #endif
        // The pass's end, sampled now: the next wake is one interval after it (fixed delay, as
        // the actor's loop slept after each pass), not after the wake (Review on #1236).
        _ = lagQuery("syncLagTimerPass", .lagTimerAfterPass(epoch: epoch, goesOn: goesOn, at: coreClock.now))
        return goesOn
    }

    /// One timer pass, synchronous. Returns whether the timer goes on, or nil when a core
    /// entry was refused (the land is ending). It decides with the same function as the plan
    /// and applies only closes; a pending mark or a resync due on a land without periodic sync
    /// requests one sync, whose plan classifies again. Nothing due, nothing happens: an idle
    /// land with empty FIFOs gets no turn from it.
    private func syncLagTimerPass(epoch: UInt64) -> Bool? {
        // The machine decides (a session already ended waits for its disconnect); nothing
        // awaits between its answer and the closes below.
        // A wake of an older epoch (stopped or restarted since) answers `.stopped`: no pass. The
        // step reads the ended sessions itself (#1711 r1).
        switch lagQuery("syncLagTimerPass", .lagTick(epoch: epoch, ended: [])) {
        case .tick(let tick)?: return applySyncLagTick(tick, epoch: epoch)
        case .stopped?: return false
        default: return nil
        }
    }

    /// A pass's decisions applied: the closes, and the sync request. Returns whether the timer
    /// goes on.
    private func applySyncLagTick(_ tick: SyncLagTick, epoch: UInt64) -> Bool {
        guard !tick.isEmpty, !outboundWriter.isFinished else { return false }
        for close in tick.closes {
            closeLaggingSession(close.sessionID, code: close.code)
        }
        let wantsSync = tick.wantsSync
        // One request in flight per epoch: a live lag sync of this epoch (`AdapterFlows.lagSync`).
        // A pass of a newer epoch requests while an older one's worker is still held.
        if wantsSync, !keeper.hasPeriodicSync, !lagSyncLive(epoch: epoch) {
            syncLagTimerSyncRequests += 1
            coreSend("syncLagTimerPass", .lagSync(epoch: epoch))
        }
        return true
    }

    /// One timer pass now, as the timer would run it (tests drive the passes by hand). A sync it
    /// requests runs in a background task: `waitForSyncQuiescenceForTesting()` waits for it, and
    /// `waitForOutboundDrain()` then for its frames.
    package func syncLagTimerPassForTesting() -> Bool {
        runSyncLagTimerPass(epoch: syncLagTimerEpoch)
    }

    #if DEBUG
    /// Tests: the next sync commit runs `probe` in its part 3, once.
    package func setSyncCommitPart3ProbeForTesting(_ probe: SyncCommitPart3Probe) {
        syncCommitPart3Probe = probe
        // The keeper's sync turn needs a binding ticket, which the keeper doesn't hand out from
        // inside its own turn (where part 3 runs): it is taken here, outside one.
        if case .keeperSyncTurn = probe {
            guard let ticket = keeperSyncTurnTicket() else {
                preconditionFailure("setSyncCommitPart3ProbeForTesting: the keeper bound no sync ticket")
            }
            syncCommitPart3Ticket = ticket
        }
    }

    private func runSyncCommitPart3Probe() {
        guard let probe = syncCommitPart3Probe else { return }
        syncCommitPart3Probe = nil
        switch probe {
        case .observe(let see):
            see(FlowTripwire.isCommitting)
        case .log:
            logger.info("a log line from a sync commit's part 3 (test)")
        case .deferredLog(let see):
            let logger = self.logger
            logAfterCommit {
                logger.info("a deferred log line from a sync commit's part 3 (test)")
                see(FlowTripwire.isCommitting)
            }
        case .keeperSyncTurn:
            // The flow worker's path into the keeper (`keeperSyncTurnNow`), with the ticket taken
            // when the probe was set; the entry traps before it reads it.
            if let ticket = syncCommitPart3Ticket { _ = keeperSyncTurnNow(reason: .syncNow, ticket: ticket) }
            print("syncCommitPart3Probe: keeperSyncTurn returned without a trap")
        }
    }

    /// Tests: the next sync phase sets `detail` on the machine between its plan and its commit,
    /// so the plan's copy and the machine's differ in that commit (B2-D8).
    package func setSyncStreamDetailBeforeNextCommitForTesting(_ detail: SyncStreamRecordingDetail) {
        syncStreamDetailBeforeCommit = detail
    }

    /// Tests: `hook` runs after each lag timer pass, before its after-pass samples the pass's end.
    package func onLagPassEndedForTesting(_ hook: (@Sendable () -> Void)?) {
        lagPassEndedHook = hook
    }

    /// Tests: the running timer's wake, answered after a stop (and with `restart`, a new start)
    /// stepped first, as a `.lagViewNeeded` flushed later in the stop's segment would be
    /// (Review on #1231). Returns whether that stale pass said the timer goes on.
    package func lagWakeAfterStopForTesting(restart: Bool) -> Bool {
        let epoch = syncLagTimerEpoch
        stopSyncLagTimer()
        if restart { startSyncLagTimerIfNeeded() }
        return runSyncLagTimerPass(epoch: epoch)
    }
    #endif

    package var syncLagTimerEpochForTesting: UInt64 { syncLagTimerEpoch }

    /// Tests: returns once no lag timer callback of `epoch` is running (at once if none is), or
    /// when its task is cancelled (a test bounds it with `withinHangBound`).
    package func waitForSyncLagTimerSyncsForTesting(epoch: UInt64) async {
        _ = try? await sendAndWait(.awaitLagSyncRetired(epoch: epoch), cancellation: .cancelsCall)
    }

    package var syncLagTrackedSessionCount: Int { lagRead("syncLagTrackedSessionCount") { $0.lag.count } ?? 0 }

    /// The newest sequence in a session's FIFO, nil when it is empty or untracked (tests).
    package func syncLagLastCommittedSeqForTesting(_ sessionID: SessionID) -> UInt64? {
        lagRead("syncLagLastCommittedSeqForTesting") { $0.lag[sessionID]?.unacked.last?.seq } ?? nil
    }

    /// The entries in a session's FIFO, nil when it is untracked (tests).
    package func syncLagUnackedCountForTesting(_ sessionID: SessionID) -> Int? {
        lagRead("syncLagUnackedCountForTesting") { $0.lag[sessionID]?.unackedCount } ?? nil
    }

    /// The commit's lag step: the frames it commits enter their sessions' FIFOs, its resyncs
    /// restart them, its pending marks and closes are applied. In the commit's segment.
    private func applySyncLag(_ plan: SyncPhasePlan) {
        guard let seq = plan.syncSeq else { return }
        let planned = plan.syncLag
        var received = Set<SessionID>()
        for frame in plan.frames where frame.isStateUpdate {
            received.insert(frame.sessionID)
        }
        // The membership facts the machine can't read, decided here, in the commit's segment.
        var trackable = Set<SessionID>()
        for sessionID in received { // unordered: into-set-or-dict
            guard !isEnded(sessionID), !isJoiningRecorded(sessionID),
                  let playerID = members.playerID(for: sessionID),
                  plan.staged.firstSyncReceived.contains(playerID) else { continue }
            trackable.insert(sessionID)
        }
        var resyncEligible = Set<SessionID>()
        for sessionID in planned.resyncs.keys where received.contains(sessionID) { // unordered: into-set-or-dict
            guard let playerID = members.playerID(for: sessionID),
                  plan.staged.firstSyncReceived.contains(playerID) else { continue }
            resyncEligible.insert(sessionID)
        }
        guard let at = planned.at else {
            preconditionFailure("the sync commit stamps the lag's instant before its final check")
        }
        let commit = SyncLagCommit(
            seq: seq, at: at, received: received, resyncs: planned.resyncs,
            resyncEligible: resyncEligible, trackable: trackable,
            canTrack: !outboundWriter.isFinished, causedKeyScopeReset: planned.causedKeyScopeReset,
            keyScopeResetBytes: planned.keyScopeResetBytes, markPending: planned.markPending
        )
        // A refused query (the land is ending) stops here: the closes would refuse again.
        guard case .committed(let done)? = lagQuery("applySyncLag", .lagCommit(commit)) else { return }
        syncLagDroppedEvents += planned.droppedEvents
        if done.startedTracking { startSyncLagTimerIfNeeded() }
        let profiled = TransportProfilerCounters.SyncLagWindow(
            resyncs: done.counted.resyncs, resyncsAlongside: done.counted.resyncsAlongside,
            pendingMarks: done.counted.pendingMarks, keyScopeResets: done.counted.keyScopeResets,
            keyScopeResetBytes: done.counted.keyScopeResetBytes, droppedEvents: planned.droppedEvents
        )
        if profiled != TransportProfilerCounters.SyncLagWindow() {
            syncLagProfilerCounters?.addSyncLag(profiled)
        }
        // Stamped with the commit's instant: part 3 reads no clock.
        for close in planned.closes {
            closeLaggingSession(close.sessionID, code: close.code, at: at)
        }
    }

    /// A terminal lag close (4010, 4011), decided in a synchronous segment: the session stops
    /// getting frames and acks at once, and the close carries the connection generation captured
    /// here, so a later connection under the same session is never closed by it. The leave
    /// happens in the transport's close, before the close frame.
    private func closeLaggingSession(_ sessionID: SessionID, code: UInt16, at: TurnInstant? = nil) {
        // One query (#1711 r1): the lag record's close and the session's end are its step; the
        // counters and the logs run after it.
        guard case .closeEnds(let ends)? = modelQuery("closeLaggingSession", .lagCloseEnd(sessionID, code: code, at: at)),
              let end = ends.first else { return }
        let reason: String
        switch code {
        case SessionClose.Code.slowConsumer:
            syncLagProfilerCounters?.addSyncLag(.init(slowConsumerCloses: 1))
            reason = "slow consumer"
        default:
            syncLagProfilerCounters?.addSyncLag(.init(unresponsiveCloses: 1))
            reason = "unresponsive"
        }
        let logger = self.logger, landID = self.landID
        logAfterCommit {
            logger.warning("Closing a lagging session", metadata: [
                "landID": .string(landID),
                "sessionID": .string(sessionID.rawValue),
                "code": .stringConvertible(code),
                "reason": .string(reason),
            ])
        }
        closeEndedSession(end, code: code, reason: reason)
    }

    /// The common end of a terminal close decided in a synchronous segment: the session stops
    /// getting frames and acks at once, and the close carries the connection generation captured
    /// here, so a later connection under the same session is never closed by it.
    ///
    /// Every terminal close ends here (a lag close), so the
    /// decision line is written here, once per decision: each caller counts the close, and the
    /// counters and the lines agree.
    /// A failed land (#535): every session this adapter holds, joined or not, is ended in this
    /// segment (no frame to it, nothing from it reaches the keeper) and closed with 4016
    /// (`SessionClose.landFailed`). Returns once every close returned.
    ///
    /// This is the close without a host's stop path: the router's bindings end through each
    /// session's disconnect, and the manager drops the land by its epoch when the keeper's
    /// destroy calls `onLandDestroyed`.
    func closeSessionsForLandFailure(_ failure: LandFailure) async {
        await holds.at(.landFailureClose)
        // One query, first after the hold (#1312 M3 step 2): the close set is read in its step,
        // after the take, every session's end is written there, and the closes are owed there;
        // the hand-off launched them before this returns. The close owns the router's answer it
        // ends, with no frame (#546 B3-3d §R6.2).
        guard case let .landFailed(ends, ticket)? = modelQuery("closeSessionsForLandFailure", .landFailed) else { return }
        for end in ends { _ = finishCloseEnd(end) }
        logger.error("Land failed; closing its sessions with 4016", metadata: [
            "landID": .string(landID),
            "sessions": .stringConvertible(ends.count),
            "failure": .string(failure.description),
        ])
        guard let ticket else { return }
        // The keeper's destroy must follow the closes, so this waits for them; it writes no
        // adapter state when it resumes.
        await landFailureCloseTasks.removeValue(forKey: ticket)?.value
    }

    #if DEBUG
    /// Tests only (#546 B3-3d row r23h, the lag close): the lag close's end and close of
    /// `sessionID` (`endAndCloseSession`) with no lag decision behind it, in the caller's segment.
    package func endAndCloseSessionForTesting(_ sessionID: SessionID, code: UInt16) {
        endAndCloseSession(sessionID, code: code, reason: "test")
    }
    #endif

    /// The common end of a terminal close decided in a synchronous segment: the session stops
    /// getting frames and acks at once, and the close carries the connection generation captured
    /// here, so a later connection under the same session is never closed by it.
    private func endAndCloseSession(_ sessionID: SessionID, code: UInt16, reason: String) {
        // Both directions end with the decision, in one step (#546 B3-1c PR 1 commit 4d): no
        // more frames to it, nothing it sends after reaches the keeper (its acks are ignored
        // once closing), and a drain of its deferred inbound stops. The close owns the router's
        // answer it ends, with no frame (#546 B3-3d §R6.2).
        guard case .closeEnds(let ends)? = modelQuery("endAndCloseSession", .closeEnds([sessionID])), let end = ends.first else { return }
        closeEndedSession(end, code: code, reason: reason)
    }

    /// The host part of a terminal close, after its step: the attempt's cancel and the answer's
    /// end object, the decision's lifecycle line, then the detached close.
    private func closeEndedSession(_ end: CloseEndFacts, code: UInt16, reason: String) {
        let sessionID = end.session
        let generation = finishCloseEnd(end).1
        // The decision, per session: the caller's counters count it; the session's
        // `sessionClosed` line says whether this close or another cause ended the connection.
        // After the sync commit in progress, as `noteSessionJoined` (#1105).
        if let log = lifecycleLog {
            logAfterCommit { log.logSyncLagCloseDecided(sessionID: sessionID, code: code) }
        }
        let transport = self.transport
        // A refused read (the land is ending) closes with the default grace.
        let close = SessionClose(code: code, reason: reason, closeGrace: (syncLagPolicy ?? .default).closeGrace)
        let holds = self.holds
        // A close outside both cores, counted with the detached ones for a harness's settle.
        detachedClosesInFlight += 1
        // Weak, as the detached closes: a close that never returns doesn't keep the adapter.
        Task { [weak self] in
            await holds.at(.syncLagClose, isolation: nil)
            await transport.closeSession(sessionID, with: close, generation: generation)
            await holds.at(.syncLagClosed, isolation: nil)
            await self?.detachedCloseReturned()
        }
    }

    // MARK: - Sync phase: plan + commit

    /// Plans and commits one sync phase in the same actor turn. A plan that throws commits
    /// nothing and requests a key scope reset (`keyScopeResetPending`).
    ///
    /// With profiling on, the plan's duration (extraction, diffs and encoding) is sampled as the
    /// encode latency; the clock is read here, never inside a plan.
    private func runSyncPhase(
        read: SyncOutputRead? = nil,
        _ plan: () throws -> SyncPhasePlan
    ) throws {
        syncOutputRead = read
        // The plan's sequence and resync players are mirrored for the encodes only while the
        // plan is built: plan functions are synchronous, and the plan value holds the decision.
        defer {
            syncOutputRead = nil
            planSyncSeq = nil
            planResyncPlayers = []
        }
        let planStart: ContinuousClock.Instant? = profiler != nil ? ContinuousClock.now : nil
        let planned: SyncPhasePlan
        do {
            planned = try plan()
        } catch {
            keyScopeResetPending = true
            syncFailedPlans += 1
            profilerCounters?.incrementSyncFailedPlans()
            logSyncFailureIfDue(error)
            throw error
        }
        // User code the plan ran (a sync policy's closure) may have called the keeper's facade,
        // whose refusal closed the gate. The gate is checked again here, before the commit,
        // which flips ready joins and advances the caches and the lag (#1095): the phase
        // commits nothing, requests a key-scope reset and reports the gate's failure. The
        // commit checks it once more after the user code it runs itself (#1101).
        if let failure = outputGate.failure {
            keyScopeResetPending = true
            throw failure
        }
        #if DEBUG
        if let detail = syncStreamDetailBeforeCommit {
            syncStreamDetailBeforeCommit = nil
            setSyncStreamDetail(detail)
        }
        #endif
        try commitSyncPhase(planned)
        if let times = planned.phaseTimes {
            profilerCounters?.addSyncPhaseTimes(extract: times.extract, broadcast: times.broadcast, perPlayer: times.perPlayer, combined: times.combined)
            lastSyncPhaseTimesForTesting = times
        }
        if let planStart {
            recordEncodeSample(ContinuousClock.now - planStart)
        }
    }

    /// Logs a failed sync plan, at most every 10 seconds. The failure ends the land (#535), so
    /// normally only one plan fails; the bound covers the plans already in flight.
    private func logSyncFailureIfDue(_ error: any Error) {
        let now = ContinuousClock.now
        if let last = lastSyncFailureLog, now - last < .seconds(10) {
            return
        }
        lastSyncFailureLog = now
        logger.error("❌ Sync plan failed; nothing was committed, and the land ends", metadata: [
            "landID": .string(landID),
            "failedPlans": .string("\(syncFailedPlans)"),
            "error": .string("\(error)")
        ])
    }

    /// One full sync cycle on `state`: plan, then commit. If the plan throws, the dirty fields
    /// cleared when this phase's copy was taken are carried into the next plan.
    private func runFullSyncPhase(state: any StateNodeProtocol, read: SyncOutputRead? = nil, joiners: [SyncPhaseJoiner] = []) throws {
        do {
            try runSyncPhase(read: read) {
                try planSyncPhase(
                    state: state,
                    recipients: syncPhaseRecipients(),
                    joiners: joiners,
                    events: pendingEventManager,
                    fullSnapshot: syncStrategy == .fullSnapshot,
                    resetsKeyScopes: keyScopeResetPending
                )
            }
        } catch {
            // The copy was taken before the flags were cleared, so it still has them.
            carriedDirtyFields.formUnion(state.getDirtyFields())
            throw error
        }
    }

    // MARK: - Sync stream (record format 2.1)

    /// The sync-stream drafts the running in-turn phase made, returned with its output (#553).
    private var inTurnSyncStreamDrafts: [SyncStreamDraft] = []

    /// Whether the keeper records its sync stream. This adapter runs on the keeper's executor.
    private func keeperRecordsSyncStream() -> Bool {
        keeper.assumeIsolated { $0.recordsSyncStream }
    }

    /// A plan with a digest when its sync output is recorded.
    private func makePlan() -> SyncPhasePlan {
        var plan = SyncPhasePlan()
        if syncOutputRead != nil {
            plan.digest = SyncOutputDigestInput()
            plan.streamDetail = lagRead("syncStreamDetail") { $0.syncStreamDetail } ?? []
            syncOutputDigestCountForTesting += 1
        }
        if tracksSyncLag {
            lastSyncSeq += 1
            plan.syncSeq = lastSyncSeq
        }
        planSyncSeq = plan.syncSeq
        planResyncPlayers = []
        return plan
    }

    /// The keeper receives the committed phase's drafts in stream order, including a freeze settle.
    private func recordSyncStream(
        _ digest: SyncOutputDigestInput, broadcastCommitted: Bool, read: SyncOutputRead,
        detail syncStreamDetail: SyncStreamRecordingDetail
    ) {
        var drafts: [SyncStreamDraft] = []
        defer { inTurnSyncStreamDrafts.append(contentsOf: drafts) }
        let observedTickId = read.position?.observedTickId
        let sequence = read.position?.sequence ?? -1
        let afterPass = read.position?.afterPass
        // A resynced player's view restarts: a clear before this plan's output, for the players
        // whose snapshot committed (a seed follows). One whose snapshot didn't encode keeps its
        // view, live and in the stream.
        for playerID in digest.resyncPlayers.filter({ digest.seeds[$0] != nil }).sorted(by: { SnapshotValue.utf8Less($0.rawValue, $1.rawValue) }) {
            syncStreamUnverifiedPlayers.remove(playerID)
            syncStreamViewPlayers.remove(playerID)
            drafts.append(SyncStreamCanonical.clearDraft(playerID))
        }
        let broadcastHash = broadcastCommitted
            ? digest.broadcastPatches.map { SyncStreamCanonical.scopeHash($0, scope: SyncOutputDigestInput.broadcastScope) }
            : nil
        var perPlayerHash: UInt64?
        var perPlayerUnverified: [String]?
        var perPlayerUncommitted: [String]?
        var perPlayerHashes: [String: UInt64]?
        var patches: [String: [StatePatch]]?
        if syncStreamDetail.contains(.patches), broadcastCommitted, let broadcast = digest.broadcastPatches {
            patches = [SyncOutputDigestInput.broadcastScope: CanonicalPatchList(broadcast).patches.map(\.jsonSafe)]
        }
        if digest.commitsPerPlayer {
            // Players with patches only: an empty update (a key scope reset sends one) is
            // the same as no update for the verifier.
            let hashed = digest.perPlayerPatches
                .filter { digest.seeds[$0.key] == nil && !$0.value.isEmpty && !syncStreamUnverifiedPlayers.contains($0.key) } // unordered: into-set-or-dict
            let pairs = hashed.map { ($0.key.rawValue, SyncStreamCanonical.scopeHash($0.value, scope: $0.key.rawValue)) } // unordered: into-set-or-dict (order-independent hash, census-proved)
            perPlayerHash = CanonicalPatchList.combinedHash(pairs)
            if syncStreamDetail.contains(.perPlayerHashes) {
                perPlayerHashes = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
            }
            if syncStreamDetail.contains(.patches) {
                var scopes = patches ?? [:]
                for (playerID, playerPatches) in hashed { // unordered: into-set-or-dict
                    scopes[playerID.rawValue] = CanonicalPatchList(playerPatches).patches.map(\.jsonSafe)
                }
                patches = scopes
            }
            // Replay checks what this output produced: a player with a view it doesn't address
            // is listed as unverified, as one whose view isn't verifiable is. It isn't
            // addressed when its sessions ended before its clear (the leave's own turn), or
            // when sync lag left out every one of them (#572; the pause ends in a resync's
            // clear and seed, or in the leave's clear).
            let recipientSet = Set(digest.recipients)
            let departed = syncStreamViewPlayers.filter { // unordered: into-set-or-dict
                !recipientSet.contains($0) && digest.seeds[$0] == nil && members.sessionIDs(for: $0).isEmpty
            }
            let withheld = digest.withheldPlayers.filter { syncStreamViewPlayers.contains($0) && digest.seeds[$0] == nil } // unordered: into-set-or-dict
            let unverified = digest.recipients.filter { syncStreamUnverifiedPlayers.contains($0) }
                + Array(departed.union(withheld)) // unordered: sorted-after
            perPlayerUnverified = unverified.isEmpty ? nil : SyncStreamCanonical.sortedIDs(unverified)
            perPlayerUncommitted = digest.uncommitted.isEmpty ? nil : SyncStreamCanonical.sortedIDs(Array(digest.uncommitted))
        }
        let eventsHash = digest.events.map(CanonicalSyncEvent.hash)
        let eventsThroughSequence = digest.eventsThroughSequence
        let eventsNotQueued = syncStreamUnqueuedEvents.isEmpty ? nil : syncStreamUnqueuedEvents.sorted()
        syncStreamUnqueuedEvents.removeAll()
        let eventsNotMerged = syncStreamUnmergedEvents.isEmpty ? nil : syncStreamUnmergedEvents.sorted()
        syncStreamUnmergedEvents = ReevaluationUnmergedEvents()
        let extractionDrops = digest.extractionDrops
        let encodeDropScopes = digest.encodeDropScopes.sorted { SnapshotValue.utf8Less($0, $1) }
        let turnKind = read.turnKind
        let resetsKeyScopes = digest.resetsKeyScopes
        drafts.append(SyncStreamDraft(.output(observedTickId: observedTickId) { [perPlayerHash, perPlayerUnverified, perPlayerUncommitted, perPlayerHashes, patches] streamIndex, index in
            ReevaluationRecordedSyncOutput(
                index: index,
                turnKind: turnKind,
                observedTickId: observedTickId,
                streamIndex: streamIndex,
                sequence: sequence,
                afterPass: afterPass,
                broadcastHash: broadcastHash,
                perPlayerHash: perPlayerHash,
                perPlayerUnverified: perPlayerUnverified,
                perPlayerUncommitted: perPlayerUncommitted,
                perPlayerHashes: perPlayerHashes,
                eventsHash: eventsHash,
                eventsThroughSequence: eventsThroughSequence,
                eventsNotQueued: eventsNotQueued,
                eventsNotMerged: eventsNotMerged,
                resetsKeyScopes: resetsKeyScopes ? true : nil,
                extractionDrops: extractionDrops,
                encodeDropScopes: encodeDropScopes,
                patches: patches
            )
        }))
        for (playerID, seed) in digest.seeds.sorted(by: { SnapshotValue.utf8Less($0.key.rawValue, $1.key.rawValue) }) {
            let rejoin = !syncStreamSeededPlayers.insert(playerID).inserted
            syncStreamViewPlayers.insert(playerID)
            let viewDrops = seed.drops.sorted { $0.rawValue < $1.rawValue }
            if viewDrops.isEmpty {
                syncStreamUnverifiedPlayers.remove(playerID)
            } else {
                syncStreamUnverifiedPlayers.insert(playerID)
            }
            let viewHash = viewDrops.isEmpty ? SyncStreamCanonical.scopeHash(seed.patches, scope: playerID.rawValue) : nil
            let dropFields = Array(Set(seed.dropFields)).sorted { SnapshotValue.utf8Less($0, $1) }
            drafts.append(SyncStreamDraft(.marker { streamIndex, _ in
                ReevaluationRecordedSyncMarker(
                    kind: .seed,
                    playerID: playerID.rawValue,
                    observedTickId: observedTickId,
                    streamIndex: streamIndex,
                    sequence: sequence,
                    afterPass: afterPass,
                    rejoin: rejoin,
                    viewHash: viewHash,
                    viewDrops: viewDrops,
                    viewDropFields: dropFields.isEmpty ? nil : dropFields
                )
            }))
        }
    }

    /// Records a clear marker: the player's per-player cache and firstSync mark were dropped.
    /// `outsideTurn`: recorded after the leave's turn, outside any keeper turn (a disconnect);
    /// a tickless land then closes it as its own turn record (#327). A superseded session's
    /// clear is recorded in the join's admission, and the join's input turn closes it. With
    /// `sink` (a turn core's admission, inside its step) the draft goes into the sink, and the
    /// keeper is neither asked nor called: the sink carries whether the keeper records
    /// (`admitJoiningSessionInStep`).
    private func recordSyncStreamClear(_ playerID: PlayerID, outsideTurn: Bool = false, into sink: SyncStreamClearSink? = nil) {
        guard sink?.recordsSyncStream ?? keeperRecordsSyncStream() else { return }
        syncStreamUnverifiedPlayers.remove(playerID)
        syncStreamViewPlayers.remove(playerID)
        let draft = SyncStreamCanonical.clearDraft(playerID)
        if let sink {
            sink.drafts.append(draft)
            return
        }
        // Never from inside the keeper's step (#1069 r1): the keeper refuses the call there and
        // ends the land (`refusesDuringStep`). A retire can't reach this in a step: a nested
        // entry takes no mail and delivers after the borrow (#1625).
        keeper.assumeIsolated { $0.submitSyncStream([draft], outsideTurn: outsideTurn) }
    }

    /// The admission's clear drafts, collected in a turn core's step (`admitJoiningSessionInStep`).
    final class SyncStreamClearSink {
        let recordsSyncStream: Bool
        var drafts: [SyncStreamDraft] = []
        init(recordsSyncStream: Bool) { self.recordsSyncStream = recordsSyncStream }
    }

    /// The dirty fields a plan diffs: the state's, plus those carried from failed plans.
    private func planDirtyFields(of state: any StateNodeProtocol) -> Set<String> {
        carriedDirtyFields.isEmpty ? state.getDirtyFields() : state.getDirtyFields().union(carriedDirtyFields)
    }

    /// Whether a plan has dirty fields to diff (`planDirtyFields(of:)` is not empty).
    private func planIsDirty(_ state: any StateNodeProtocol) -> Bool {
        state.isDirty() || !carriedDirtyFields.isEmpty
    }

    /// Logs dropped updates (data loss), at most every 10 seconds.
    /// Counts targeted events a joining session doesn't get (`eventsDroppedForJoiningSessions`).
    func noteEventsDroppedForJoiningSessions(_ count: Int) {
        guard count > 0 else { return }
        eventsDroppedForJoiningSessions += count
        logJoiningEventDrop(count, total: eventsDroppedForJoiningSessions)
    }

    private func logJoiningEventDrop(_ count: Int, total: Int) {
        let logger = self.logger
        // The rate limit's clock is read when the line is emitted, after the commit: part 3
        // reads no clock (#954 §4.8).
        logAfterCommit { [self] in
            let now = ContinuousClock.now
            if let last = lastJoiningEventDropLog, now - last < .seconds(10) { return }
            lastJoiningEventDropLog = now
            if logger.logLevel <= .debug {
                logger.debug("Targeted events to a joining session were not delivered", metadata: [
                    "dropped": .stringConvertible(count),
                    "droppedTotal": .stringConvertible(total),
                ])
            }
        }
    }

    /// Of the first `end` queued targeted events, those addressed to a session that is still
    /// joining and doesn't hold events (sessions × events): a plan consumes them without
    /// delivering them to it. A session that holds events gets them at its flip instead.
    private func targetedEventsForJoiningSessions(endingBefore end: Int) -> Int {
        guard end > 0 else { return 0 }
        return allJoining().reduce(0) { sum, entry in
            guard !holdsEvents(entry.sessionID) else { return sum }
            return sum + pendingTargetedEventBodies(
                events: pendingEventManager,
                for: entry.sessionID,
                playerID: entry.joining.playerID,
                endingBefore: end
            ).count
        }
    }

    // MARK: - Held events (#69)

    /// The bound on the targeted events held for one joining session.
    private var heldEventsLimit: (count: Int, bytes: Int) {
        heldEventsLimitForTesting ?? (JoinFlipConfig.heldEventsMax, JoinFlipConfig.heldEventsMaxBytes)
    }

    /// Tests only: replaces the held-event bound (`JoinFlipConfig.heldEventsMax` /
    /// `heldEventsMaxBytes`); nil restores it.
    func setHeldEventsLimitForTesting(count: Int, bytes: Int) {
        heldEventsLimitForTesting = (count, bytes)
    }

    /// Whether targeted events to `sessionID` are held for it: an in-turn join that hasn't failed.
    func holdsEvents(_ sessionID: SessionID) -> Bool {
        guard let inTurn = joiningSession(of: sessionID)?.inTurn else { return false }
        return !inTurn.failed
    }

    /// Whether holding `frames` too would take `sessionID`'s held events over the bound.
    private func heldEventsWouldOverflow(_ sessionID: SessionID, adding frames: [EncodedFrame]) -> Bool {
        guard let joining = joiningSession(of: sessionID), !frames.isEmpty else { return false }
        let limit = heldEventsLimit
        let bytes = frames.reduce(0) { $0 + $1.data.count }
        return joining.heldEvents.count + frames.count > limit.count || joining.heldBytes + bytes > limit.bytes
    }

    /// Holds `frames` (encoded event frames) for the joining `sessionID`, after the ones it
    /// holds. Returns false when that goes over the bound: then the session's held events and
    /// `frames` are discarded and counted, and the caller fails the join with `eventOverflow`.
    private func holdEvents(_ frames: [EncodedFrame], for sessionID: SessionID) -> Bool {
        guard !frames.isEmpty, let joining = joiningSession(of: sessionID) else { return true }
        if heldEventsWouldOverflow(sessionID, adding: frames) {
            noteEventsDroppedForJoiningSessions(joining.heldEvents.count + frames.count)
            joiningHosts[sessionID]?.heldEvents = []
            joiningHosts[sessionID]?.heldBytes = 0
            return false
        }
        joiningHosts[sessionID]?.heldEvents.append(contentsOf: frames)
        joiningHosts[sessionID]?.heldBytes += frames.reduce(0) { $0 + $1.data.count }
        return true
    }

    /// A target resolution's event for a joining session: held when the session holds events
    /// (an overflow is recorded, and fails the join after the emit returns), counted as
    /// dropped otherwise.
    func holdOrDropEvent(_ frame: EncodedFrame?, for sessionID: SessionID) {
        guard let frame, holdsEvents(sessionID) else {
            noteEventsDroppedForJoiningSessions(1)
            return
        }
        if !holdEvents([frame], for: sessionID) {
            heldEventOverflows.append(sessionID)
        }
    }

    /// Drops the inbound frames deferred for `sessionID`'s join (it ends without a flip),
    /// counted. The record keeps refusing frames while it stays (`deferInbound`).
    private func discardDeferredInbound(of sessionID: SessionID) {
        guard let joining = joiningSession(of: sessionID), !joining.deferredInbound.isEmpty else { return }
        inboundDroppedForJoiningSessions += joining.deferredInbound.count
        joiningHosts[sessionID]?.deferredInbound = []
        joiningHosts[sessionID]?.deferredInboundBytes = 0
    }

    /// Fails the in-turn joins whose held events went over the bound in a target resolution.
    private func failHeldEventOverflows() {
        let sessions = heldEventOverflows
        heldEventOverflows.removeAll()
        for sessionID in sessions {
            failInTurnJoin(sessionID: sessionID, reason: .eventOverflow)
        }
    }

    /// Discards the events held for `sessionID` (its join ends without a flip), counted as
    /// dropped. With `includingQueued` (the record goes now) the opcode 107 targeted events
    /// still queued for it are counted too: no later plan finds the session to count them.
    /// Call it before the session's membership changes, while their stamps still match.
    private func discardHeldEvents(of sessionID: SessionID, includingQueued: Bool = false) {
        noteEventsDroppedForJoiningSessions(takeHeldEventCount(of: sessionID, includingQueued: includingQueued))
    }

    /// Clear the held frames without invoking the logger. The caller counts the loss immediately.
    private func takeHeldEventCount(of sessionID: SessionID, includingQueued: Bool) -> Int {
        guard let joining = joiningSession(of: sessionID) else { return 0 }
        var count = joining.heldEvents.count
        if includingQueued && useStateUpdateWithEvents {
            count += pendingTargetedEventBodies(
                events: pendingEventManager,
                for: sessionID,
                playerID: joining.playerID,
                endingBefore: pendingEventManager.targetedEventCount
            ).count
        }
        guard count > 0 else { return 0 }
        joiningHosts[sessionID]?.heldEvents = []
        joiningHosts[sessionID]?.heldBytes = 0
        return count
    }

    /// Opcode 107: the event frames of the first `end` queued targeted events for each session
    /// that holds events, with the stamp checks a joined recipient's events get. In-turn
    /// joiners past the flip budget are included: they keep their events to their own flip.
    private func heldEventFrames(events: PendingEventManager, endingBefore end: Int) throws -> [SessionID: [EncodedFrame]] {
        guard end > 0 else { return [:] }
        var held: [SessionID: [EncodedFrame]] = [:]
        for (sessionID, joining) in allJoining() where holdsEvents(sessionID) {
            let bodies = pendingTargetedEventBodies(
                events: events,
                for: sessionID,
                playerID: joining.playerID,
                endingBefore: end
            )
            var frames: [SyncPhaseFrame] = []
            try appendEventFrames(bodies, to: sessionID, into: &frames)
            if !frames.isEmpty {
                held[sessionID] = frames.map { EncodedFrame(data: $0.data, kind: $0.kind) }
            }
        }
        return held
    }

    /// This cycle's recipients, in membership order (sorted by player, then session: #1105).
    private func syncPhaseRecipients() -> [SyncPhaseRecipient] {
        var recipients: [SyncPhaseRecipient] = []
        let joined = sessionsRead { $0.allJoinedEntries() }
        recipients.reserveCapacity(joined.count)
        for (sessionID, playerID) in joined {
            if initialSyncingPlayers.contains(playerID) || isJoiningRecorded(sessionID) {
                continue
            }
            recipients.append(SyncPhaseRecipient(sessionID: sessionID, playerID: playerID))
        }
        // One session per player (#531): both join paths supersede, so no player is a recipient
        // twice. The per-player sync state (baseline, caches) is the player's, not the session's
        // (#539). The multi-session branches elsewhere stay as defensive code.
        assert(
            Set(recipients.map(\.playerID)).count == recipients.count,
            "a player has two sync recipients: \(recipients.map { "\($0.playerID.rawValue)/\($0.sessionID.rawValue)" })"
        )
        return recipients
    }

    /// The commit of a sync phase: synchronous, in the same actor turn as its plan.
    ///
    /// Writes the staged caches and firstSync marks, removes the events the plan consumed, and
    /// enqueues the frames as one writer element. Dirty
    /// flags were cleared by the keeper when it took the phase's copy (#68); a committed full plan
    /// ends the carry of failed plans' dirty fields, and one that reset the key scopes ends a
    /// pending reset.
    ///
    /// Throws the gate's failure when the typed tables' writes closed it: those writes re-insert
    /// each dictionary key and set element (`syncTableOwnedCopy`), so a user `Hashable` key's
    /// `hash(into:)` and `==` run here, and a facade call from them is refused (#1101). The
    /// caches already written are the failing land's; nothing visible from outside follows.
    /// The commit's own log lines, its lifecycle-log records and the writer's ceiling lines
    /// included, are emitted after it (`logAfterCommit`).
    ///
    /// After it, but still inside the keeper's call out for the phase (the in-turn phase, a
    /// sync-only turn, a freeze's settle). A deferred handler that calls the facade there is a
    /// re-entry in that call, so the keeper takes the call as refused and records nothing of
    /// the phase, while this commit has already flipped its joins and enqueued its frames: the
    /// wire has a phase the sync stream doesn't (#1105). The land fails right after either
    /// way. The aligned shape, log lines staged in the plan and emitted by the keeper after it
    /// records and applies the phase, is #1105's follow-up.
    private func commitSyncPhase(_ plan: SyncPhasePlan) throws {
        // A log handler is user code, which may call the keeper's facade and close the gate. The
        // log lines this commit produces wait until it ends, so none runs between the gate check
        // below and the flips and frames after it (#1105). Commits don't nest: a nested one would
        // reset this buffer, and its `defer` would emit the outer commit's lines early.
        assert(commitLogs == nil, "TransportAdapter: a sync commit inside a sync commit")
        commitLogs = []
        defer {
            let logs = commitLogs ?? []
            commitLogs = nil
            for emit in logs { emit() }
        }
        // First, the writes that run user code; the gate is checked after them, so on a land they
        // failed no sync-stream draft is kept, no join flips, no waiter resolves, no event is
        // consumed and no frame or lag moves (#1101). The stream's drafts read the plan's digest,
        // not the caches.
        syncEngine.applyStaged(plan.staged)
        broadcastTables?.apply(plan.stagedTables)
        perPlayerTables?.apply(plan.stagedPerPlayerTables)
        // The stream's digest is completed here, before the check: its consumed events' read
        // and the test's digest fault (`syncOutputDigestFaultForTesting`, a closure) don't run
        // in part 3 (Review on #1246).
        var plan = plan
        if var digest = plan.digest, syncOutputRead != nil {
            if useStateUpdateWithEvents {
                let consumed = pendingEventManager.consumedEventDigests(
                    targeted: plan.consumedEvents.targeted,
                    broadcast: plan.consumedEvents.broadcast
                )
                digest.eventsThroughSequence = consumed.events.map(\.sequence).max()
                if consumed.complete {
                    digest.events = consumed.events
                } else {
                    // Unverifiable, never a hash over a partial set.
                    digest.encodeDropScopes.insert(SyncOutputDigestInput.eventsScope)
                }
            }
            syncOutputDigestFaultForTesting?(&digest)
            plan.digest = digest
        }
        // The lag commit's instant when no classification took one: sampled here, at the final
        // check, not in part 3 (a clock read) nor when the plan began (it would shorten the ack
        // window by the planning's time).
        if plan.syncLag.at == nil { plan.syncLag.at = coreClock.now }
        if let failure = outputGate.failure {
            keyScopeResetPending = true
            throw failure
        }
        // Part 3 (#954 §4.8, D27): framework code only, under the engine's commit flag. A log
        // line emitted or a keeper behavior entry made from here traps in debug builds. A lag
        // timer start part 3 asks for (a lapsed timer, a first tracked session) runs after it:
        // the start ends the older epoch's lag syncs, whose `onDrain` is an exit body (Review on
        // #1246).
        do {
            syncCommitInPart3 = true
            defer { syncCommitInPart3 = false }
            FlowTripwire.committing { commitSyncPhaseAfterCheck(plan) }
        }
        if lagTimerStartAfterCommit {
            lagTimerStartAfterCommit = false
            startSyncLagTimerIfNeeded()
        }
    }

    /// The sync commit's part 3, after its final check (`commitSyncPhase`): the flips, the
    /// stream's record, the lag, the frames. Runs no user code (#954 §4.8, D27).
    private func commitSyncPhaseAfterCheck(_ plan: SyncPhasePlan) {
        #if DEBUG
        runSyncCommitPart3Probe()
        #endif
        // Counted from here: a commit the gate stopped above isn't one.
        syncPhaseCommits &+= 1
        #if DEBUG
        // The full views of unsynced recipients (#564) whose state frame this plan commits.
        for sessionID in plan.initialViewSessions
        where plan.frames.contains(where: { $0.sessionID == sessionID && $0.isStateUpdate }) {
            noteJoinCommitForTesting(sessionID, flipped: false)
        }
        #endif
        if let digest = plan.digest, let read = syncOutputRead {
            recordSyncStream(
                digest,
                broadcastCommitted: plan.staged.broadcast != nil || plan.stagedTables.holdsBroadcastDiff,
                read: read,
                detail: plan.streamDetail
            )
        }
        // Before the flips end their joining: what this plan consumes for joining sessions is
        // held for those that hold events (#69), and not delivered to the others.
        let held = plan.heldEvents.flatMap { plan.heldEventsEnd == plan.consumedEvents.targeted ? $0 : nil }
            ?? plan.heldEventFramesPacked()
        var overflowed: [SessionID] = []
        // By session ID (#1580): the overflowed joins fail in this order below.
        for (sessionID, frames) in held.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where !holdEvents(frames, for: sessionID) {
            overflowed.append(sessionID)
        }
        noteEventsDroppedForJoiningSessions(targetedEventsForJoiningSessions(endingBefore: plan.consumedEvents.targeted))
        // The flips (#69), in the commit's segment: the joins end, their waiters resume. Each
        // flip's held events follow its firstSync in this element.
        #if DEBUG
        commitSeamsForTesting.removeValue(forKey: .afterPlan)?(self)
        #endif
        var frames = plan.frames.map { sessionFrame($0.data, kind: $0.kind, to: $0.sessionID) }
        var drainsToStart: [(sessionID: SessionID, frames: [Data], bytes: Int)] = []
        let flipsBefore = inTurnJoinFlips
        var flippedSessions = Set<SessionID>()
        for flip in plan.flips where joiningSession(of: flip.sessionID)?.ticket == flip.ticket {
            // The commit owns a routed join's success: it takes the router's answer first, in
            // this segment (#546 B3-3d §R6.2). A failed take (a close or a disconnect took it)
            // flips nothing: the join fails, and its frames are filtered below.
            if let end = joiningSession(of: flip.sessionID)?.attemptEnd, !takeRouterAnswer(flip.sessionID, attemptEnd: end) {
                sessionsQuery("flipCommit", .failFlip(flip.sessionID))
                #if DEBUG
                failedCommitTakesForTesting.append(flip.sessionID)
                #endif
                continue
            }
            guard let joining = joiningSession(of: flip.sessionID) else { continue }
            sessionsQuery("flipCommit", .flip(flip.sessionID))
            joiningHosts.removeValue(forKey: flip.sessionID)
            flippedSessions.insert(flip.sessionID)
            sessionsQuery("flipCommit", .noteFlippedSlot(flip.sessionID, joining.playerSlot))
            noteSessionJoined(flip.sessionID, playerID: joining.playerID)
            startSyncLagTracking(flip.sessionID, plan: plan)
            for held in joining.heldEvents {
                frames.append(sessionFrame(held, to: flip.sessionID))
            }
            // The frames the session sent while joining are applied after its flip, in order,
            // by a drain started once this element is enqueued (#69).
            if !joining.deferredInbound.isEmpty {
                drainsToStart.append((flip.sessionID, joining.deferredInbound, joining.deferredInboundBytes))
            }
            eventsHeldForJoiningSessions += joining.heldEvents.count
            inTurnJoinFlips += 1
            #if DEBUG
            noteJoinCommitForTesting(flip.sessionID, flipped: true)
            #endif
            // Before the JoinResponse is enqueued below: once the client holds it, the router
            // must already answer a second join as joined (#867).
            joining.attemptEnd?.markFlipped()
            joinWaiters[flip.sessionID]?.resolve(.success(()), on: self)
        }
        #if DEBUG
        if capturesJoinCommits, inTurnJoinFlips > flipsBefore { flipsPerCommitForTesting.append(inTurnJoinFlips - flipsBefore) }
        #endif
        pendingEventManager.removeConsumed(
            targeted: plan.consumedEvents.targeted,
            broadcast: plan.consumedEvents.broadcast
        )
        if plan.isFullCycle {
            carriedDirtyFields.removeAll()
        }
        if plan.resetsKeyScopes {
            keyScopeResetPending = false
        }
        if plan.resetsKeyScopes {
            broadcastKeysMayBeDefined = false
        }
        if plan.encodesBroadcastPatches {
            broadcastKeysMayBeDefined = true
        }
        if plan.needsBroadcastKeyReset && broadcastKeysMayBeDefined {
            keyScopeResetPending = true
        }
        if plan.stateUpdateCount > 0 {
            profilerCounters?.incrementStateUpdates(by: plan.stateUpdateCount)
        }
        profilerCounters?.incrementSyncCycles()
        applySyncLag(plan)
        // Every planned flip that didn't flip (skipped by the loop's guard, or by a failed take)
        // has its JoinResponse and firstSync filtered here, not left to `endedSessions` (bounded).
        let notFlipped = Set(plan.flips.map(\.sessionID)).subtracting(flippedSessions)
        if !notFlipped.isEmpty { frames.removeAll { notFlipped.contains($0.sessionID) } }
        #if DEBUG
        commitSeamsForTesting.removeValue(forKey: .beforeEnqueue)?(self)
        #endif
        // A failed land sends no new state or event frame (#535 output gate), and starts no
        // inbound drain; the join failures below still run.
        let gateOpen = !outputGate.isClosed
        if gateOpen {
            enqueueFrames(frames, isSyncCycle: true)
        }
        // After the whole flip element (JoinResponse, firstSync, held events) is enqueued: the
        // flipped sessions' deferred frames become the core's queues (#1312 M1, §2.2, row m4).
        // A send, never a call into the routing here: the core steps it now when it is idle
        // (the first pop and its dispatch's request), or at the end of its running segment, so
        // the drain begins before any later input of the core. Its dispatches run as effects,
        // after this segment. With the gate closed the frames are only held, as before M1.
        for drain in drainsToStart {
            // A queue the session still has (none is expected: every ticket change ends it) is
            // ended and counted before the new one replaces it (#1609, Review's backstop).
            endInboundQueue(drain.sessionID)
            coreSend("inboundDrainStart", .inboundDrainStart(drain.sessionID, frames: drain.frames, bytes: drain.bytes, runs: gateOpen))
        }
        // After the commit: the joins this plan's events took over the held-event bound. A full
        // plan left them out of its flips.
        for sessionID in overflowed {
            failInTurnJoin(sessionID: sessionID, reason: .eventOverflow)
        }
    }

    /// Plan of one full sync cycle (`syncNow`).
    ///
    /// Synchronous: nothing else runs on this adapter between reading its inputs and the commit.
    /// Reads `state` (the phase's copy), `recipients` and `events`; stages the cache
    /// updates in the plan; encodes every frame. `fullSnapshot` (the full-snapshot strategy)
    /// extracts `.all` and diffs against the `.empty` baseline. `resetsKeyScopes` types every
    /// recipient's updates `.firstSync`, sent even when empty (see `keyScopeResetPending`).
    /// An update that fails to encode, or a field whose snapshot conversion throws
    /// (`SyncEngine.ExtractionDrops`), makes the plan throw a `LandFailure`: the land ends (#535).
    ///
    /// Frames per session, in order (the outbound writer keeps it, #60):
    /// - opcode 107: the merged broadcast frame (broadcast state update + broadcast events), then
    ///   the session's targeted event frames, then its per-player state frame;
    /// - json / opcodeJsonArray: one combined state frame. Events are not queued in these
    ///   encodings; each was sent when emitted, so it precedes every state frame sent after it.
    /// Events queued after this plan read the queue are delivered by the next cycle.
    private func planSyncPhase(
        state: any StateNodeProtocol,
        recipients: [SyncPhaseRecipient],
        joiners: [SyncPhaseJoiner] = [],
        events: PendingEventManager,
        fullSnapshot: Bool,
        resetsKeyScopes: Bool
    ) throws -> SyncPhasePlan {
        var plan = makePlan()
        plan.isFullCycle = true
        let requestedKeyScopeReset = resetsKeyScopes
        let recipients = classifySyncLag(recipients, events: events, into: &plan)
        // Opcode 107: what this plan's targeted events hold for each joining session (#69). A
        // joiner they would take over the held-event bound is not flipped by this plan: the
        // commit fails it with `eventOverflow` instead, so it never flips a join it also fails.
        var joiners = joiners
        if useStateUpdateWithEvents {
            let held = try heldEventFrames(events: events, endingBefore: events.targetedEventCount)
            plan.heldEvents = held
            plan.heldEventsEnd = events.targetedEventCount
            joiners.removeAll { joiner in
                held[joiner.recipient.sessionID].map { heldEventsWouldOverflow(joiner.recipient.sessionID, adding: $0) } ?? false
            }
        }
        // A plan without a recipient resets no client's key tables: the reset stays pending.
        plan.resetsKeyScopes = resetsKeyScopes && !recipients.isEmpty
        let baseline: SyncEngine.DiffBaseline = fullSnapshot ? .empty : .cached
        let extractAll = fullSnapshot
        var drops = ExtractionDrops()
        let (cadenceBroadcastMode, requestedPerPlayerMode) = computeSyncModes(for: state, extractAll: extractAll)
        // An unseeded broadcast baseline is seeded whole, whatever the plan's dirty fields: the
        // first diff seeds it from this plan's extraction, and a dirty-only extraction would
        // leave the fields never marked dirty out of a baseline that then looks seeded, so a
        // later plan would send them as new. Replay's verifier extracts every field
        // (`SyncOutputVerifier.output`), so this keeps live and replay on one baseline (#954 5c:
        // a first member admitted in a tick turn makes the tick's dirty plan the land's first).
        // Keyed on the baseline's own state, never on members or recipients: a plan with
        // members can have no recipient (joining sessions, sync lag). The snapshot-only
        // extraction takes the same rule (`extractSyncSnapshots`' `seedsBroadcast`).
        let broadcastSeeded = broadcastTables?.isSeeded ?? (syncEngine.cachedBroadcastSnapshot != nil)
        let requestedBroadcastMode: SnapshotMode = broadcastSeeded ? cadenceBroadcastMode : .all
        // `extractSyncSnapshots` may extract with a different mode than requested
        // when `useSnapshotForSync` is enabled: it derives a single combined dirty-field mode from
        // `state.getDirtyFields()` rather than reusing `requestedBroadcastMode`/`requestedPerPlayerMode`
        // verbatim. Diffing must use the mode that was actually applied during extraction, or fields
        // excluded from extraction (because they weren't in that combined dirty set) get misread as
        // newly-added when compared against the broadcast cache.
        // Phase timing only with profiling on: no clock is read otherwise.
        let timed = profilerCounters != nil
        let extractStart: ContinuousClock.Instant? = timed ? ContinuousClock.now : nil
        // On the tables the broadcast diff reads the state itself, and runs first: the
        // per-player extraction below needs to know whether a broadcast field threw.
        var tablesBroadcastDiff: [StatePatch]?
        if let broadcastTables {
            let fields = modesBesideTables(
                for: state, extractAll: extractAll, seedsBroadcast: !broadcastSeeded, broadcastMode: requestedBroadcastMode, perPlayerMode: requestedPerPlayerMode
            ).broadcast.fields
            // The same fields today's extraction would take, so the seed and the diff match it.
            tablesBroadcastDiff = broadcastTables.planDiff(erased: state, fields: fields, drops: &drops, into: &plan.stagedTables)
        }
        let (broadcastSnapshot, perPlayerByPlayer, broadcastMode, perPlayerMode) = extractSyncSnapshots(
            from: state,
            recipients: recipients,
            broadcastMode: requestedBroadcastMode,
            perPlayerMode: requestedPerPlayerMode,
            extractAll: extractAll,
            seedsBroadcast: !broadcastSeeded,
            drops: &drops
        )
        // The per-player tables (#514) keep today's branch: the one-pass extraction when it is
        // on and no broadcast field dropped (it seeds every per-player field and has no entry for
        // a state without per-player fields), else the separate one (an entry per player).
        let perPlayerOnePass = useSnapshotForSync && drops.broadcastFields.isEmpty
        let extractEnd: ContinuousClock.Instant? = timed ? ContinuousClock.now : nil

        var broadcastDiff: [StatePatch]
        if let tablesBroadcastDiff {
            broadcastDiff = tablesBroadcastDiff
        } else {
            broadcastDiff = SyncPlanning.withoutDroppedFields(
                syncEngine.computeBroadcastDiffFromSnapshot(
                    currentBroadcast: broadcastSnapshot,
                    onlyPaths: nil,
                    mode: broadcastMode,
                    baseline: baseline,
                    staged: &plan.staged
                ),
                dropped: drops.broadcastFields,
                baseline: baseline
            )
        }
        let broadcastEnd: ContinuousClock.Instant? = timed ? ContinuousClock.now : nil
        var perPlayerTime: Duration = .zero

        // Recipients whose player has no committed firstSync (e.g. its firstSync plan failed):
        // their client view is empty. Read before any update below stages a mark.
        // A resynced player (#332) is planned like one: its whole view, typed a resync.
        let unsyncedRecipients = recipients.filter {
            plan.syncLag.resyncPlayers.contains($0.playerID) || !syncEngine.hasReceivedFirstSync($0.playerID, staged: plan.staged)
        }
        let skippedPlayers = Set(unsyncedRecipients.map(\.playerID))
        // An unsynced recipient's broadcast key map is empty (#90): with merged broadcast frames
        // this plan resets the key scopes, so its broadcast frame defines every key it uses.
        let resetsKeyScopes = resetsKeyScopes
            || (usesBroadcastKeyTable && broadcastKeysMayBeDefined && !unsyncedRecipients.isEmpty)
        plan.resetsKeyScopes = resetsKeyScopes && !recipients.isEmpty

        var pendingUpdates: [PendingSyncUpdate]
        if useStateUpdateWithEvents {
            let framesBefore = plan.frames.count
            try planMergedBroadcastFrame(
                broadcastDiff: broadcastDiff,
                recipients: recipients,
                events: events,
                resetsKeyScope: resetsKeyScopes,
                into: &plan
            )
            // The broadcast key-scope reset this plan's resyncs caused, and its bytes (#332).
            if resetsKeyScopes && !requestedKeyScopeReset && !plan.syncLag.resyncPlayers.isEmpty {
                plan.syncLag.causedKeyScopeReset = true
                plan.syncLag.keyScopeResetBytes = plan.frames[framesBefore...].filter(\.isStateUpdate).reduce(0) { $0 + $1.data.count }
            }
            let perPlayerStart: ContinuousClock.Instant? = timed ? ContinuousClock.now : nil
            if let perPlayerTables {
                pendingUpdates = collectPerPlayerTablePendingUpdates(
                    perPlayerTables, state: state, recipients: recipients, broadcastDiff: nil,
                    perPlayerMode: perPlayerMode, onePass: perPlayerOnePass, baseline: baseline,
                    typesFirstSync: resetsKeyScopes, skipping: skippedPlayers, drops: &drops, plan: &plan
                )
            } else {
                pendingUpdates = collectPerPlayerOnlyPendingUpdates(
                    recipients: recipients,
                    perPlayerByPlayer: perPlayerByPlayer,
                    perPlayerMode: perPlayerMode,
                    baseline: baseline,
                    typesFirstSync: resetsKeyScopes,
                    skipping: skippedPlayers,
                    staged: &plan.staged
                )
            }
            if let perPlayerStart { perPlayerTime = ContinuousClock.now - perPlayerStart }
        } else {
            let perPlayerStart: ContinuousClock.Instant? = timed ? ContinuousClock.now : nil
            if let perPlayerTables {
                pendingUpdates = collectPerPlayerTablePendingUpdates(
                    perPlayerTables, state: state, recipients: recipients, broadcastDiff: broadcastDiff,
                    perPlayerMode: perPlayerMode, onePass: perPlayerOnePass, baseline: baseline,
                    typesFirstSync: resetsKeyScopes, skipping: skippedPlayers, drops: &drops, plan: &plan
                )
            } else {
                pendingUpdates = collectCombinedPendingUpdates(
                    recipients: recipients,
                    broadcastDiff: broadcastDiff,
                    perPlayerByPlayer: perPlayerByPlayer,
                    perPlayerMode: perPlayerMode,
                    baseline: baseline,
                    typesFirstSync: resetsKeyScopes,
                    skipping: skippedPlayers,
                    staged: &plan.staged
                )
            }
            if let perPlayerStart { perPlayerTime = ContinuousClock.now - perPlayerStart }
        }
        pendingUpdates = withoutDroppedFields(pendingUpdates, drops: drops, baseline: baseline)
        if plan.digest != nil {
            plan.digest?.commitsPerPlayer = true
            plan.digest?.resetsKeyScopes = resetsKeyScopes
            plan.digest?.recipients = recipients.map(\.playerID).filter { !skippedPlayers.contains($0) }
            plan.digest?.broadcastPatches = broadcastTables?.liveDigestForm(of: broadcastDiff, staged: plan.stagedTables) ?? broadcastDiff
            for update in pendingUpdates where plan.digest?.perPlayerPatches[update.playerID] == nil {
                // A combined update carries the broadcast patches too: digested in the live form.
                let patches = update.update.patchList
                plan.digest?.perPlayerPatches[update.playerID] = broadcastTables?.liveDigestForm(of: patches, staged: plan.stagedTables) ?? patches
            }
        }
        // Row addressing (section 4 of the row addressing plan): with merged frames an unsynced
        // recipient also gets the shared frame, so its view holds the committed tables and goes
        // ahead of that frame; a combined frame's view holds this plan's tables.
        let viewsFromStagedTables = !useStateUpdateWithEvents
        for recipient in unsyncedRecipients {
            #if DEBUG
            if !plan.syncLag.resyncPlayers.contains(recipient.playerID) {
                plan.initialViewSessions.append(recipient.sessionID)
            }
            #endif
            let dropsBefore = drops.count
            let viewFieldsBefore = drops.viewFields.count
            let (update, viewPatches) = planFullViewUpdate(
                state: state, recipient: recipient, staged: &plan.staged, stagedTables: &plan.stagedTables,
                stagedPerPlayerTables: &plan.stagedPerPlayerTables, drops: &drops,
                rowsFromStagedTables: viewsFromStagedTables
            )
            pendingUpdates.append(update)
            if plan.digest != nil {
                var seed = SyncOutputDigestInput.SeedDigest(patches: viewPatches)
                if drops.count != dropsBefore { seed.drops.insert(.extraction) }
                seed.dropFields = Array(drops.viewFields[viewFieldsBefore...])
                plan.digest?.seeds[recipient.playerID] = seed
            }
        }
        // Flipping joiners (#69): their whole view from the turn's end state, a seed each, like
        // the unsynced recipients above. They are not recipients of the merged broadcast frame
        // or of targeted events: that state is in their firstSync.
        var joinerUpdates: [PendingSyncUpdate] = []
        for joiner in joiners {
            let dropsBefore = drops.count
            let viewFieldsBefore = drops.viewFields.count
            let (update, viewPatches) = planFullViewUpdate(
                state: state, recipient: joiner.recipient, staged: &plan.staged, stagedTables: &plan.stagedTables,
                stagedPerPlayerTables: &plan.stagedPerPlayerTables, drops: &drops,
                rowsFromStagedTables: true
            )
            joinerUpdates.append(update)
            if plan.digest != nil {
                var seed = SyncOutputDigestInput.SeedDigest(patches: viewPatches)
                if drops.count != dropsBefore { seed.drops.insert(.extraction) }
                seed.dropFields = Array(drops.viewFields[viewFieldsBefore...])
                plan.digest?.seeds[joiner.recipient.playerID] = seed
            }
        }
        // After the full views: their drops are this plan's extraction drops too.
        plan.digest?.noteDrops(drops)
        try plan.noteExtractionDrops(drops)
        try planPerPlayerFrames(
            pendingUpdates,
            recipients: recipients,
            events: events,
            into: &plan
        )
        if !joiners.isEmpty {
            try planJoinerFrames(joinerUpdates, joiners: joiners, events: events, into: &plan)
        }
        if rowAddressing && useStateUpdateWithEvents {
            // An unsynced recipient's view (not a resync's, which is tagged already): its frame
            // is the session's last state frame, after the shared one.
            for recipient in unsyncedRecipients where plan.syncLag.resyncs[recipient.sessionID] == nil {
                if let view = plan.frames.lastIndex(where: { $0.sessionID == recipient.sessionID && $0.isStateUpdate }) {
                    plan.frames[view].isFullViewBeforeSharedFrame = true
                }
            }
        }
        if useStateUpdateWithEvents && (!plan.syncLag.resyncs.isEmpty || rowAddressing) {
            plan.putResyncSnapshotsFirst()
        }

        if let extractStart, let extractEnd, let broadcastEnd {
            plan.phaseTimes = SyncPhaseTimes(
                extract: extractEnd - extractStart,
                broadcast: broadcastEnd - extractEnd,
                perPlayer: perPlayerTime,
                combined: !useStateUpdateWithEvents
            )
        }
        try syncPlanFaultForTesting?()
        return plan
    }

    /// `SyncEngine.lateJoinSnapshot`: a player's whole view, with the caches it seeds staged. On
    /// the typed tables a dropped broadcast field takes the tables' last-sent value, and unseeded
    /// tables are seeded from `state` (every field), as the empty broadcast cache is today.
    private func lateJoinSnapshot(
        for playerID: PlayerID,
        from state: any StateNodeProtocol,
        staged: inout SyncEngine.StagedCaches,
        stagedTables: inout SyncTableStaged,
        stagedPerPlayerTables: inout SyncTablePerPlayerStaged,
        drops: inout ExtractionDrops
    ) -> StateSnapshot {
        guard let broadcastTables else {
            return syncEngine.lateJoinSnapshot(for: playerID, from: state, staged: &staged, drops: &drops)
        }
        let perPlayerTables = self.perPlayerTables
        let snapshot = syncEngine.lateJoinSnapshot(
            for: playerID,
            from: state,
            staged: &staged,
            drops: &drops,
            broadcastLastSent: { broadcastTables.lastSentSnapshot(of: $0) },
            perPlayerLastSent: perPlayerTables.map { tables in { tables.lastSentSnapshot(of: $0, for: playerID) } }
        )
        if !broadcastTables.isSeeded {
            broadcastTables.stageSeed(erased: state, fields: nil, drops: &drops, into: &stagedTables)
        }
        // As today's seed of a player with neither a staged nor a committed per-player cache.
        perPlayerTables?.stageSeedIfAbsent(erased: state, for: playerID, drops: &drops, into: &stagedPerPlayerTables)
        return snapshot
    }

    /// The whole view of a recipient whose client has none (its firstSync plan failed), as a
    /// diff from empty typed `.firstSync`. Stages the player's caches from
    /// `.all` snapshots and its firstSync mark.
    ///
    /// With row addressing each slot-addressed table is sent as its map's object and a create per
    /// row (`SyncTableBroadcastDiff.viewPatches`), from this plan's tables
    /// (`rowsFromStagedTables`) or the committed ones. Also returns the view's patches without
    /// that (the live view, as with the feature off), which the sync stream digests.
    private func planFullViewUpdate(
        state: any StateNodeProtocol,
        recipient: SyncPhaseRecipient,
        staged: inout SyncEngine.StagedCaches,
        stagedTables: inout SyncTableStaged,
        stagedPerPlayerTables: inout SyncTablePerPlayerStaged,
        drops: inout ExtractionDrops,
        rowsFromStagedTables: Bool
    ) -> (update: PendingSyncUpdate, viewPatches: [StatePatch]) {
        let snapshot = lateJoinSnapshot(
            for: recipient.playerID, from: state, staged: &staged, stagedTables: &stagedTables,
            stagedPerPlayerTables: &stagedPerPlayerTables, drops: &drops
        )
        if let perPlayerTables {
            // Today's re-stage from an `.all` extraction, on the player's boxes.
            perPlayerTables.stageReseed(erased: state, for: recipient.playerID, drops: &drops, into: &stagedPerPlayerTables)
        } else {
            staged.perPlayer[recipient.playerID] = syncEngine.extractPerPlayerSnapshot(
                for: recipient.playerID,
                from: state,
                mode: .all,
                drops: &drops
            )
        }
        staged.firstSyncReceived.insert(recipient.playerID)
        let patches = syncEngine.computeDiff(from: StateSnapshot(values: [:]), to: snapshot, onlyPaths: nil)
        var sent = patches
        if rowAddressing, let broadcastTables {
            sent = SyncPlanning.replacingRows(
                of: patches, with: broadcastTables.viewPatches(staged: stagedTables, useStaged: rowsFromStagedTables)
            )
        }
        let update = makePendingSyncUpdate(
            sessionID: recipient.sessionID,
            playerID: recipient.playerID,
            update: .firstSync(sent)
        )
        return (update, patches)
    }

    /// opcode 107: the merged broadcast frame for every recipient, carrying the queued broadcast
    /// events, when there is anything to send.
    /// With `resetsKeyScope` it is always planned, typed `.firstSync` (broadcast key scope reset).
    /// If its state doesn't encode, or its events don't pack into it, the plan throws and the
    /// land ends (#535 rows 10, 17).
    private func planMergedBroadcastFrame(
        broadcastDiff: [StatePatch],
        recipients: [SyncPhaseRecipient],
        events: PendingEventManager,
        resetsKeyScope: Bool,
        into plan: inout SyncPhasePlan
    ) throws {
        guard resetsKeyScope || !broadcastDiff.isEmpty || events.hasAnyEvents else {
            return
        }
        guard let first = recipients.first else {
            // No recipient (every member is in initial sync): drop the queued events, as before.
            // Initial-syncing players miss events of their join window even when another session
            // is a recipient; the boundary belongs at the firstSync snapshot (#69).
            plan.consumedEvents = SyncPhaseConsumedEvents(
                targeted: events.targetedEventCount,
                broadcast: events.broadcastEventCount
            )
            return
        }

        let broadcastUpdate: StateUpdate = resetsKeyScope
            ? .firstSync(broadcastDiff)
            : (broadcastDiff.isEmpty ? .noChange : .diff(broadcastDiff))
        let eventBodies = events.pendingBroadcastBodies()
        plan.consumedEvents.broadcast = events.broadcastEventCount
        let data = try encodeMergedBroadcastFrameOrFail(
            broadcastUpdate,
            playerID: first.playerID,
            eventBodies: eventBodies,
            into: &plan
        )
        for recipient in recipients {
            // The merged frame (opcode 107) is MessagePack: binary.
            plan.frames.append(SyncPhaseFrame(data: data, sessionID: recipient.sessionID, kind: .binary, isStateUpdate: true))
        }
        plan.stateUpdateCount += recipients.count
    }

    /// The land's failure for a state frame that didn't encode (#535 rows 8, 10, 11, 13 and 14):
    /// nothing is re-encoded with patches dropped. A path outside the schema is counted in
    /// `unmappedPathPatches` (D6).
    private func stateFrameEncodeFailure(_ error: any Error, what: String) -> LandFailure {
        if case StateUpdateEncodingError.pathNotInSchema = error {
            unmappedPathCounter.recordDroppedPatch()
        }
        return LandFailure(
            kind: .syncEncode,
            detail: "\(what): \(error)",
            position: LandFailurePosition(stage: .syncPhase)
        )
    }

    /// The merged broadcast frame, or the land's failure (#535 rows 9 and 12): a broadcast frame
    /// that doesn't encode is never re-encoded with patches dropped, and nothing is staged for it.
    private func encodeMergedBroadcastFrameOrFail(
        _ update: StateUpdate,
        playerID: PlayerID,
        eventBodies: [MessagePackValue],
        into plan: inout SyncPhasePlan
    ) throws -> Data {
        if !update.patchList.isEmpty {
            plan.encodesBroadcastPatches = true
        }
        do {
            return try encodeMergedBroadcastFrame(update: update, playerID: playerID, eventBodies: eventBodies)
        } catch let failure as LandFailure {
            throw failure
        } catch {
            throw stateFrameEncodeFailure(error, what: "broadcast frame")
        }
    }

    /// The broadcast state update merged with `eventBodies` (opcode 107), encoded once for every
    /// recipient. The fault hooks are the adapter's, evaluated in their order: the frame's before
    /// the encode, the pack's only after it.
    private func encodeMergedBroadcastFrame(
        update: StateUpdate,
        playerID: PlayerID,
        eventBodies: [MessagePackValue]
    ) throws -> Data {
        if let fault = mergedBroadcastFrameFaultForTesting, fault() {
            throw SyncPhaseInjectedEncodeFault()
        }
        let encoded = try encodingPipeline.encodeMergedBroadcastUpdate(update: update, playerID: playerID, syncSeq: planSyncSeq)
        return try encodingPipeline.mergeEvents(
            into: encoded,
            eventBodies: eventBodies,
            failsPack: mergedEventsPackFaultForTesting?() == true
        )
    }

    /// Per-player state frames in recipient order. With opcode 107 each recipient's targeted event
    /// frames come right before its per-player frame (alone when it has none), and the plan
    /// consumes the targeted events it read.
    ///
    /// An update that fails to encode ends the land (#535 rows 10, 11 and 13): the plan throws.
    /// The flipping joiners' frames, after everyone else's: per joiner its JoinResponse, then
    /// its firstSync (#69); the commit appends its held events. A firstSync that doesn't encode
    /// ends the land (#535 row 13): the plan throws.
    private func planJoinerFrames(
        _ updates: [PendingSyncUpdate],
        joiners: [SyncPhaseJoiner],
        events: PendingEventManager,
        into plan: inout SyncPhasePlan
    ) throws {
        // A flipping joiner is left out of this plan's merged broadcast frame and gets a
        // per-player firstSync only, so its broadcast key map ends empty.
        // The commit requests a key scope reset (#90).
        plan.needsBroadcastKeyReset = usesBroadcastKeyTable
        let start = plan.frames.count
        // A joiner's first view that doesn't encode ends the land (#535 row 13).
        try planPerPlayerFrames(updates, recipients: joiners.map(\.recipient), events: events, includesEvents: false, into: &plan)
        let firstSyncFrames = Array(plan.frames[start...])
        plan.frames.removeSubrange(start...)
        for joiner in joiners {
            let sessionID = joiner.recipient.sessionID
            let own = firstSyncFrames.filter { $0.sessionID == sessionID }
            // JSON, as in the handshake (`LandRouter` builds it with the JSON encoder).
            plan.frames.append(SyncPhaseFrame(data: joiner.joinResponse, sessionID: sessionID, kind: .text))
            plan.frames.append(contentsOf: own)
            plan.flips.append((sessionID: sessionID, ticket: joiner.ticket))
        }
    }

    private func planPerPlayerFrames(
        _ pendingUpdates: [PendingSyncUpdate],
        recipients: [SyncPhaseRecipient],
        events: PendingEventManager,
        includesEvents: Bool = true,
        into plan: inout SyncPhasePlan
    ) throws {
        var payloadBySession: [SessionID: Data] = [:]
        let (encoded, failures) = encodeUpdatesSerially(pendingUpdates)
        for update in encoded {
            payloadBySession[update.sessionID] = update.payload
        }
        if let firstFailure = failures.first {
            // Rows 10, 11 and 13 (#535): a player's frame that doesn't encode ends the land,
            // whatever it is (a diff, a resync snapshot, a first view). Nothing is re-encoded
            // with patches dropped.
            throw stateFrameEncodeFailure(
                firstFailure.error, what: "state frame for player \(firstFailure.playerID.rawValue)"
            )
        }

        let targetedEnd = useStateUpdateWithEvents ? events.targetedEventCount : 0
        if useStateUpdateWithEvents && includesEvents {
            plan.consumedEvents.targeted = targetedEnd
        }
        let hasTargetedEvents = includesEvents && useStateUpdateWithEvents && events.hasTargetedEvents
        for recipient in recipients {
            if hasTargetedEvents {
                let eventBodies = pendingTargetedEventBodies(
                    events: events,
                    for: recipient.sessionID,
                    playerID: recipient.playerID,
                    endingBefore: targetedEnd
                )
                try appendEventFrames(eventBodies, to: recipient.sessionID, into: &plan.frames)
            }
            if let payload = payloadBySession[recipient.sessionID] {
                plan.frames.append(SyncPhaseFrame(
                    data: payload, sessionID: recipient.sessionID, kind: stateUpdateEncoder.encoding.frameKind, isStateUpdate: true,
                    isResyncSnapshot: plan.syncLag.resyncs[recipient.sessionID] != nil
                ))
                plan.stateUpdateCount += 1
            }
        }
    }

    /// The plan's dirty fields when dirty tracking applies (`extractAll` off, tracking on, the
    /// state dirty), else nil: the argument `SyncPlanning`'s mode functions take.
    private func dirtyFieldsToDiff(_ state: any StateNodeProtocol, extractAll: Bool) -> Set<String>? {
        guard !extractAll, enableDirtyTracking, planIsDirty(state) else { return nil }
        return planDirtyFields(of: state)
    }

    private func computeSyncModes(
        for state: any StateNodeProtocol,
        extractAll: Bool
    ) -> (broadcastMode: SnapshotMode, perPlayerMode: SnapshotMode) {
        SyncPlanning.computeSyncModes(for: state, dirtyFields: dirtyFieldsToDiff(state, extractAll: extractAll))
    }

    private func modesBesideTables(
        for state: any StateNodeProtocol,
        extractAll: Bool,
        seedsBroadcast: Bool,
        broadcastMode: SnapshotMode,
        perPlayerMode: SnapshotMode
    ) -> (broadcast: SnapshotMode, perPlayer: SnapshotMode) {
        // The dirty fields are read only when the one-pass extraction uses them, as before. A
        // plan that seeds the broadcast baseline takes every field (`planSyncPhase`), per-player
        // ones included, since the one-pass modes are one set: once per adapter.
        guard useSnapshotForSync else { return (broadcastMode, perPlayerMode) }
        return SyncPlanning.onePassModes(dirtyFields: dirtyFieldsToDiff(state, extractAll: extractAll || seedsBroadcast))
    }

    private func extractSyncSnapshots(
        from state: any StateNodeProtocol,
        recipients: [SyncPhaseRecipient],
        broadcastMode: SnapshotMode,
        perPlayerMode: SnapshotMode,
        extractAll: Bool,
        seedsBroadcast: Bool = false,
        drops: inout ExtractionDrops
    ) -> (
        broadcastSnapshot: StateSnapshot,
        perPlayerByPlayer: [PlayerID: StateSnapshot],
        broadcastMode: SnapshotMode,
        perPlayerMode: SnapshotMode
    ) {
        // One entry per player, in recipient order (a player may have several sessions).
        var seenPlayers = Set<PlayerID>()
        let playerIDs = recipients.compactMap { seenPlayers.insert($0.playerID).inserted ? $0.playerID : nil }

        if broadcastTables != nil {
            // The broadcast diff already ran on the tables (its drops are in `drops`). The
            // per-player fields stay on today's path and must come out as it extracts them.
            let (broadcast, perPlayer) = modesBesideTables(
                for: state, extractAll: extractAll, seedsBroadcast: seedsBroadcast, broadcastMode: broadcastMode, perPlayerMode: perPlayerMode
            )
            if perPlayerTables != nil {
                // The per-player fields are diffed on the per-player tables (#514), with this mode.
                return (
                    broadcastSnapshot: StateSnapshot(values: [:]),
                    perPlayerByPlayer: [:],
                    broadcastMode: broadcast,
                    perPlayerMode: perPlayer
                )
            }
            perPlayerExtractionsForTesting += 1
            var perPlayerByPlayer: [PlayerID: StateSnapshot] = [:]
            // The one-pass extraction, per-player part: every per-player field of every player,
            // and no entry at all for a state without per-player fields. It fails as a whole
            // when any field it converts throws, a dirty broadcast field included, and then the
            // separate extraction below takes over, as in `extractWithSnapshotForSync`.
            if useSnapshotForSync, drops.broadcastFields.isEmpty {
                let perPlayerFields = Set(
                    state.getSyncFields().filter { $0.policyType != .broadcast && $0.policyType != .serverOnly }.map(\.name)
                )
                var onePass: [PlayerID: StateSnapshot]? = [:]
                if !perPlayerFields.isEmpty {
                    for playerID in playerIDs {
                        // Only the per-player fields are converted: the broadcast ones were diffed above.
                        guard let snapshot = try? syncEngine.extractPerPlayerSnapshot(for: playerID, from: state, mode: .include(perPlayerFields)) else {
                            onePass = nil
                            break
                        }
                        onePass?[playerID] = snapshot
                    }
                }
                if let onePass {
                    return (
                        broadcastSnapshot: StateSnapshot(values: [:]),
                        perPlayerByPlayer: onePass,
                        broadcastMode: broadcast,
                        perPlayerMode: perPlayer
                    )
                }
            }
            perPlayerByPlayer.reserveCapacity(playerIDs.count)
            for playerID in playerIDs {
                perPlayerByPlayer[playerID] = syncEngine.extractPerPlayerSnapshot(
                    for: playerID,
                    from: state,
                    mode: perPlayer,
                    drops: &drops
                )
            }
            return (
                broadcastSnapshot: StateSnapshot(values: [:]),
                perPlayerByPlayer: perPlayerByPlayer,
                broadcastMode: broadcast,
                perPlayerMode: perPlayer
            )
        }

        perPlayerExtractionsForTesting += 1
        if useSnapshotForSync {
            // One mode for both scopes here: a plan that seeds the broadcast baseline extracts
            // every field (see `planSyncPhase`'s `broadcastSeeded`), per-player ones included.
            // That is once per adapter and on purpose: splitting the mode would add a branch to
            // every plan to save one extraction.
            let fullMode: SnapshotMode = (!extractAll && !seedsBroadcast && enableDirtyTracking && planIsDirty(state))
                ? .dirtyTracking(planDirtyFields(of: state))
                : .all
            let extracted = syncEngine.extractWithSnapshotForSync(
                from: state,
                playerIDs: playerIDs,
                mode: fullMode,
                drops: &drops
            )
            // One-pass extraction filters both broadcast and per-player fields against the same
            // `fullMode` dirty-field set, so the mode used for later diffing must be `fullMode` too
            // (not the independently-computed `broadcastMode`/`perPlayerMode`), or fields left out of
            // this extraction get compared as if they were still fully present in the previous snapshot.
            return (
                broadcastSnapshot: extracted.broadcast,
                perPlayerByPlayer: extracted.perPlayer,
                broadcastMode: fullMode,
                perPlayerMode: fullMode
            )
        }

        let broadcastSnapshot = syncEngine.extractBroadcastSnapshot(from: state, mode: broadcastMode, drops: &drops)
        var perPlayerByPlayer: [PlayerID: StateSnapshot] = [:]
        perPlayerByPlayer.reserveCapacity(playerIDs.count)
        for playerID in playerIDs {
            perPlayerByPlayer[playerID] = syncEngine.extractPerPlayerSnapshot(
                for: playerID,
                from: state,
                mode: perPlayerMode,
                drops: &drops
            )
        }
        return (
            broadcastSnapshot: broadcastSnapshot,
            perPlayerByPlayer: perPlayerByPlayer,
            broadcastMode: broadcastMode,
            perPlayerMode: perPlayerMode
        )
    }

    private func collectPerPlayerOnlyPendingUpdates(
        recipients: [SyncPhaseRecipient],
        perPlayerByPlayer: [PlayerID: StateSnapshot],
        perPlayerMode: SnapshotMode,
        baseline: SyncEngine.DiffBaseline,
        typesFirstSync: Bool,
        skipping skippedPlayers: Set<PlayerID>,
        staged: inout SyncEngine.StagedCaches
    ) -> [PendingSyncUpdate] {
        var pendingUpdates: [PendingSyncUpdate] = []
        pendingUpdates.reserveCapacity(recipients.count)

        for recipient in recipients where !skippedPlayers.contains(recipient.playerID) {
            guard let perPlayerSnapshot = perPlayerByPlayer[recipient.playerID] else {
                continue
            }

            var update = syncEngine.generatePerPlayerUpdateFromSnapshot(
                for: recipient.playerID,
                perPlayerSnapshot: perPlayerSnapshot,
                perPlayerMode: perPlayerMode,
                onlyPaths: nil,
                baseline: baseline,
                staged: &staged
            )
            if typesFirstSync {
                update = SyncPlanning.keyScopeResetUpdate(update)
            } else if case .noChange = update {
                continue
            }

            pendingUpdates.append(makePendingSyncUpdate(
                sessionID: recipient.sessionID,
                playerID: recipient.playerID,
                update: update
            ))
        }

        return pendingUpdates
    }

    /// The per-recipient updates with the per-player fields diffed on the per-player tables
    /// (#514), as `collectPerPlayerOnlyPendingUpdates` (no `broadcastDiff`) and
    /// `collectCombinedPendingUpdates` build them from today's snapshots:
    /// - each player is diffed once, by its first recipient in recipient order; its later
    ///   sessions get the update built from no per-player patches, as today's diff against the
    ///   first one's staged cache yields (#531);
    /// - with the one-pass branch a state without per-player fields has no per-player entry, so a
    ///   per-player-only update isn't made at all; the separate branch has one per player;
    /// - the fields diffed are those `perPlayerMode` compares, and a player without boxes is
    ///   seeded (every field with the one-pass branch, as its extraction).
    private func collectPerPlayerTablePendingUpdates(
        _ perPlayerTables: any SyncTablePerPlayerDiffing,
        state: any StateNodeProtocol,
        recipients: [SyncPhaseRecipient],
        broadcastDiff: [StatePatch]?,
        perPlayerMode: SnapshotMode,
        onePass: Bool,
        baseline: SyncEngine.DiffBaseline,
        typesFirstSync: Bool,
        skipping skippedPlayers: Set<PlayerID>,
        drops: inout ExtractionDrops,
        plan: inout SyncPhasePlan
    ) -> [PendingSyncUpdate] {
        var pendingUpdates: [PendingSyncUpdate] = []
        pendingUpdates.reserveCapacity(recipients.count)
        let hasEntries = !onePass || !perPlayerTables.fieldNames.isEmpty
        // The tables need the delta strategy, whose baseline is `.cached` (a key reset only
        // retypes the update); `.empty` is the full-snapshot strategy's.
        if case .empty = baseline { assertionFailure("the per-player tables diffed against the .empty baseline") }
        var diffed = Set<PlayerID>()
        // Once per sync, not per recipient (#392).
        let broadcastIndex = broadcastDiff.map(SyncEngine.BroadcastMergeIndex.init)

        for recipient in recipients where !skippedPlayers.contains(recipient.playerID) {
            var perPlayerDiff: [StatePatch] = []
            if hasEntries, diffed.insert(recipient.playerID).inserted {
                perPlayerDiff = perPlayerTables.planDiff(
                    erased: state, for: recipient.playerID, fields: perPlayerMode.fields, seedsAll: onePass,
                    drops: &drops, into: &plan.stagedPerPlayerTables
                )
            }
            var update: StateUpdate
            if let broadcastIndex {
                update = syncEngine.updateFromBroadcastDiff(
                    for: recipient.playerID, broadcastDiff: broadcastIndex, perPlayerDiff: perPlayerDiff, staged: &plan.staged
                )
            } else {
                guard hasEntries else { continue }
                update = perPlayerDiff.isEmpty ? .noChange : .diff(perPlayerDiff)
            }
            if typesFirstSync {
                update = SyncPlanning.keyScopeResetUpdate(update)
            } else if case .noChange = update {
                continue
            }
            pendingUpdates.append(makePendingSyncUpdate(
                sessionID: recipient.sessionID,
                playerID: recipient.playerID,
                update: update
            ))
        }
        return pendingUpdates
    }

    private func collectCombinedPendingUpdates(
        recipients: [SyncPhaseRecipient],
        broadcastDiff: [StatePatch],
        perPlayerByPlayer: [PlayerID: StateSnapshot],
        perPlayerMode: SnapshotMode,
        baseline: SyncEngine.DiffBaseline,
        typesFirstSync: Bool,
        skipping skippedPlayers: Set<PlayerID>,
        staged: inout SyncEngine.StagedCaches
    ) -> [PendingSyncUpdate] {
        var pendingUpdates: [PendingSyncUpdate] = []
        pendingUpdates.reserveCapacity(recipients.count)

        for recipient in recipients where !skippedPlayers.contains(recipient.playerID) {
            let perPlayerSnapshot = perPlayerByPlayer[recipient.playerID] ?? StateSnapshot(values: [:])
            var update = syncEngine.generateUpdateFromBroadcastDiff(
                for: recipient.playerID,
                broadcastDiff: broadcastDiff,
                perPlayerSnapshot: perPlayerSnapshot,
                perPlayerMode: perPlayerMode,
                onlyPaths: nil,
                baseline: baseline,
                staged: &staged
            )
            if typesFirstSync {
                update = SyncPlanning.keyScopeResetUpdate(update)
            } else if case .noChange = update {
                continue
            }

            pendingUpdates.append(makePendingSyncUpdate(
                sessionID: recipient.sessionID,
                playerID: recipient.playerID,
                update: update
            ))
        }

        return pendingUpdates
    }

    private func makePendingSyncUpdate(
        sessionID: SessionID,
        playerID: PlayerID,
        update: StateUpdate
    ) -> PendingSyncUpdate {
        let (updateType, patchCount) = update.typeAndPatchCount()
        let playerSlot = getPlayerSlot(for: playerID)
        return PendingSyncUpdate(
            sessionID: sessionID,
            playerID: playerID,
            playerSlot: playerSlot,
            update: update,
            updateType: updateType,
            patchCount: patchCount
        )
    }

    /// Number of queued targeted and broadcast events (for tests).
    func pendingEventCounts() -> (targeted: Int, broadcast: Int) {
        (pendingEventManager.targetedEventCount, pendingEventManager.broadcastEventCount)
    }

    /// `withoutDroppedFields` for every pending update, each filtered by the per-player fields
    /// dropped for its own player (its broadcast patches were filtered with the broadcast diff).
    /// An update left with no change is not sent (one typed `.firstSync` is kept: it may reset a
    /// key scope).
    private func withoutDroppedFields(
        _ updates: [PendingSyncUpdate],
        drops: ExtractionDrops,
        baseline: SyncEngine.DiffBaseline
    ) -> [PendingSyncUpdate] {
        guard case .empty = baseline, !drops.perPlayerFields.isEmpty else { return updates }
        return updates.compactMap { pending in
            guard let dropped = drops.perPlayerFields[pending.playerID], !dropped.isEmpty else {
                return pending
            }
            let update: StateUpdate
            switch pending.update {
            case .noChange:
                return pending
            case .firstSync(let patches):
                update = .firstSync(SyncPlanning.withoutDroppedFields(patches, dropped: dropped, baseline: baseline))
            case .diff(let patches):
                let kept = SyncPlanning.withoutDroppedFields(patches, dropped: dropped, baseline: baseline)
                guard !kept.isEmpty else { return nil }
                update = .diff(kept)
            }
            return makePendingSyncUpdate(sessionID: pending.sessionID, playerID: pending.playerID, update: update)
        }
    }

    // MARK: - Encoding Support

    
    
    /// Encode updates serially. Every update is attempted, so a failure is attributed to exactly
    /// the recipients whose update failed.
    private func encodeUpdatesSerially(
        _ pendingUpdates: [PendingSyncUpdate]
    ) -> (encoded: [EncodedSyncUpdate], failures: [SyncPhaseEncodeFailure]) {
        var encoded: [EncodedSyncUpdate] = []
        encoded.reserveCapacity(pendingUpdates.count)
        var failures: [SyncPhaseEncodeFailure] = []
        for pending in pendingUpdates {
            do {
                let data = try encodePerPlayerUpdate(pending.update, playerID: pending.playerID, playerSlot: pending.playerSlot)
                encoded.append(EncodedSyncUpdate(
                    sessionID: pending.sessionID,
                    playerID: pending.playerID,
                    updateType: pending.updateType,
                    patchCount: pending.patchCount,
                    payload: data
                ))
            } catch {
                failures.append(SyncPhaseEncodeFailure(
                    sessionID: pending.sessionID,
                    playerID: pending.playerID,
                    error: error
                ))
            }
        }
        return (encoded, failures)
    }

    /// Encodes a per-player state update (per-player key scope).
    private func encodePerPlayerUpdate(_ update: StateUpdate, playerID: PlayerID, playerSlot: Int32?) throws -> Data {
        if let fault = syncEncodeFaultForTesting, fault(playerID) {
            throw SyncPhaseInjectedEncodeFault()
        }
        return try encodingPipeline.encodePerPlayerUpdate(
            update,
            playerID: playerID,
            playerSlot: playerSlot,
            syncSeq: planSyncSeq,
            resync: planSyncSeq != nil && planResyncPlayers.contains(playerID)
        )
    }

    /// Records a sampled sync plan duration (1 in 100) as the profiler's encode latency.
    private func recordEncodeSample(_ duration: Duration) {
        guard let profiler else { return }
        let encodeMs = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        latencySampleCounter += 1
        if latencySampleCounter % 100 == 0 {
            Task { await profiler.recordEncode(durationMs: encodeMs) }
        }
    }

    /// Handle action request from client
    private func handleActionRequest(
        requestID: String,
        envelope: ActionEnvelope,
        playerID: PlayerID,
        clientID: ClientID,
        sessionID: SessionID,
        senderTicket: SenderTicket
    ) async {
        let context = AdapterMachine.ActionContext(
            sessionID: sessionID, requestID: requestID, envelope: envelope,
            playerID: playerID, clientID: clientID, ticket: senderTicket, start: .now
        )
        _ = try? await sendAndWait(.actionReceived(context), cancellation: .ignoresCancel)
    }

    @concurrent nonisolated func submitActionWork(
        _ id: UInt64, _ context: AdapterMachine.ActionContext
    ) async -> AdapterMachine.Input {
        do {
            let result = try await keeper.submitAction(
                context.envelope, playerID: context.playerID, clientID: context.clientID,
                sessionID: context.sessionID, ticket: context.ticket
            )
            return .actionSubmitted(id, context, .success(result))
        } catch {
            return .actionSubmitted(id, context, .failure(error))
        }
    }

    @concurrent nonisolated func awaitActionWork(
        _ id: UInt64, _ context: AdapterMachine.ActionContext, _ sequence: Int64
    ) async -> AdapterMachine.Input {
        // A cancelled worker still consumes the keeper's slot and files its completion.
        let result: Result<InputOutcome, any Error>
        do {
            result = .success(try await keeper.awaitActionResult(sequence: sequence))
        } catch {
            result = .failure(error)
        }
        await flowBehavior.holds.at(.actionResponse)
        return .actionResult(id, context, result)
    }

    /// On land failure, the session fence counts a late answer here before it reaches
    /// enqueue. The gate's framesDroppedLandFailed alone therefore undercounts drops.
    private(set) var staleActionAnswersDropped = 0

    /// A terminal close can keep the binding until disconnect. In particular, a failed
    /// overflow reply closes inbound without installing an outbound end marker.
    private func actionOutboundEnded(_ sessionID: SessionID) -> Bool {
        isEnded(sessionID) || isInboundClosed(sessionID)
    }

    func flushActionAnswer(_ context: AdapterMachine.ActionContext, _ outcome: Result<InputOutcome, any Error>) {
        // The session can close between the step that decided this answer and this flush. For a
        // close without an end marker, this read is what stops the frame today (#1312).
        guard !actionOutboundEnded(context.sessionID) else {
            staleActionAnswersDropped += 1
            return
        }
        let failure: LandFailure?
        switch outcome {
        case .success(let response):
            profilerCounters?.incrementActions()
            // Measure handling through the decision, before encoding and queueing the reply.
            if profiler != nil { recordProfiling(startTime: context.start, operation: .handle) }
            failure = sendActionResponse(
                requestID: context.requestID, actionType: context.envelope.typeIdentifier,
                response: response, playerID: context.playerID, sessionID: context.sessionID
            )
        case .failure(let error):
            failure = handleActionError(
                error: error, requestID: context.requestID, envelope: context.envelope,
                playerID: context.playerID, sessionID: context.sessionID
            )
        }
        if let failure { coreSend("actionEncodingFailed", .actionEncodingFailed(failure)) }
    }

    func actionResponsesFinishedForTesting() -> Int { actionResponsesFinished }

    func noteActionResponseFinished() {
        actionResponsesFinished += 1
        let ready = actionResponsesFinishedWaiters.filter { $0.value.count <= actionResponsesFinished } // unordered: concurrent-order-not-observable
        for (id, waiter) in ready { // unordered: concurrent-order-not-observable
            actionResponsesFinishedWaiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    /// Tests only: returns once `count` pending answers have finished (sent or dropped), or when
    /// the waiting task is cancelled, so a count that is never reached doesn't leave the waiter
    /// suspended past its test (#555). Each waiter is removed under the adapter's isolation and
    /// resumed exactly once.
    ///
    /// - Parameter registered: called once the waiter is stored (not when it returns at once or
    ///   is cancelled first), so a test acts after registration rather than after a delay. It has
    ///   finished by the time the waiter returns.
    func waitForActionResponsesFinishedForTesting(_ count: Int, registered: @escaping @Sendable () async -> Void = {}) async {
        guard actionResponsesFinished < count else { return }
        let id = nextActionResponsesFinishedWaiter
        nextActionResponsesFinishedWaiter += 1
        // Joined before returning, so the acknowledgement has run when the waiter returns.
        var acknowledgement: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                actionResponsesFinishedWaiters[id] = (count, continuation)
                acknowledgement = Task { await registered() }
            }
        } onCancel: {
            Task { await self.cancelActionResponsesFinishedWaiter(id) }
        }
        await acknowledgement?.value
    }

    private func cancelActionResponsesFinishedWaiter(_ id: Int) {
        actionResponsesFinishedWaiters.removeValue(forKey: id)?.continuation.resume()
    }

    /// Retired workers still reporting late completions no longer count.
    func actionResponseTaskCountForTesting() -> Int {
        lagRead("actionResponseTaskCount") { $0.actions.values.count(where: { $0.awaiting }) } ?? 0 // unordered: count-contains
    }

    /// Called synchronously from flush after the connection check. Encoding failure closes
    /// the gate here and the keeper wake runs independently.
    private func sendActionResponse(
        requestID: String,
        actionType: String,
        response: InputOutcome,
        playerID: PlayerID,
        sessionID: SessionID
    ) -> LandFailure? {
        do {
            // From the outcome, so the response isn't boxed on its way to the frame (#700 K1a);
            // an encoder without that entry gets the boxed message, with the same bytes.
            let responseData: Data
            if let actionResponseEncoder {
                responseData = try actionResponseEncoder.encodeActionResponse(requestID: requestID, outcome: response)
            } else {
                boxedActionResponsesForTesting += 1
                responseData = try messageEncoder.encode(
                    TransportMessage.actionResponse(requestID: requestID, response: response.boundaryValue)
                )
            }

            // Only compute logging metadata if info logging is enabled
            if logger.logLevel <= .info {
                logger.info("📤 Sending action response", metadata: [
                    "requestID": .string(requestID),
                    "actionType": .string(actionType),
                    "playerID": .string(playerID.rawValue),
                    "sessionID": .string(sessionID.rawValue),
                    "bytes": .string("\(responseData.count)")
                ])
            }

            // Log response payload - only compute if trace logging is enabled
            if let preview = logger.safePreview(from: responseData, maxLength: 500) {
                logger.trace("📤 Action response payload", metadata: [
                    "requestID": .string(requestID),
                    "actionType": .string(actionType),
                    "response": .string(preview)
                ])
            }

            enqueueOutbound(responseData, to: sessionID, kind: messageEncoder.encoding.frameKind)
            return nil
        } catch {
            logger.error("❌ Action response did not encode; the land ends", metadata: [
                "requestID": .string(requestID),
                "actionType": .string(actionType),
                "error": .string("\(error)")
            ])
            let failure = LandFailure(
                kind: .responseEncode,
                detail: "the response to action \(actionType) did not encode: \(error)",
                position: LandFailurePosition(stage: .actionResponse)
            )
            closeAndNoteOutsideTurn(failure)
            return failure
        }
    }
    
    /// Ends the land with a failure found outside a keeper turn (#704): closes the output gate
    /// and notes the failure on the keeper in this segment, then submits it. Every adapter-side
    /// close outside a turn goes through here or `closeAndNoteOutsideTurn` (the census in
    /// `scripts/gate-close-census.sh` pins that).
    func failOutsideTurn(_ failure: LandFailure) async {
        closeAndNoteOutsideTurn(failure)
        await submitNotedFailure(failure)
    }

    /// The synchronous half of `failOutsideTurn`, for a caller that closes in one segment and
    /// submits later. From here no frame of this land is enqueued (`enqueueFrames`), and the
    /// keeper's next step ends the land with `failure` before anything of that step goes out
    /// (`LandKeeper.notePendingFailure`), whichever adapter it runs through.
    func closeAndNoteOutsideTurn(_ failure: LandFailure) {
        outputGate.close(failure)
        keeper.notePendingFailure(failure)
    }

    /// Submits a failure already noted on the keeper (`closeAndNoteOutsideTurn`). It wakes a
    /// keeper with no turn due; a keeper that ran a step since the note has already failed, and
    /// keeps the first cause.
    func submitNotedFailure(_ failure: LandFailure) async {
        await holds.at(.failureSubmit)
        await keeper.submitLandFailure(failure)
    }

    /// Encode a current action's rejection in the same segment as its connection check.
    private func handleActionError(
        error: Error,
        requestID: String,
        envelope: ActionEnvelope,
        playerID: PlayerID,
        sessionID: SessionID
    ) -> LandFailure? {
        if let rejection = error as? LandInputRejection {
            // Expected, not a handler error, as in the client-event branch: the land is
            // closing, a newer join replaced this session, or the membership the session was
            // admitted under ended before the keeper's intake (#1055). A session still bound
            // after a keeper-only leave (#1069) is refused on every frame, so this neither logs
            // an error nor counts one. A caller whose connection is still current gets its error
            // reply below. The rule is by type, not origin: a `LandInputRejection` thrown by a
            // land's `validate` gets the same handling here (debug, no error count; the keeper
            // has already logged its `validate` refusal), so a land's validation failures that
            // should count as transport errors throw their own error type.
            logger.debug("Action rejected", metadata: [
                "requestID": .string(requestID),
                "actionType": .string(envelope.typeIdentifier),
                "playerID": .string(playerID.rawValue),
                "sessionID": .string(sessionID.rawValue),
                "rejection": .string("\(rejection)")
            ])
        } else {
            profilerCounters?.incrementErrors()
            logger.error("❌ Failed to handle action", metadata: [
                "requestID": .string(requestID),
                "actionType": .string(envelope.typeIdentifier),
                "playerID": .string(playerID.rawValue),
                "error": .string("\(error)")
            ])
        }

        do {
            let (errorCode, errorMessage) = AdapterErrorMapping.mapActionError(error, actionType: envelope.typeIdentifier)
            let errorPayload = ErrorPayload(
                code: errorCode,
                message: errorMessage,
                details: [
                    "requestID": AnyCodable(requestID),
                    "actionType": AnyCodable(envelope.typeIdentifier)
                ]
            )
            let errorResponse = TransportMessage.error(errorPayload)
            if errorReplyEncodingFaultForTesting {
                throw EncodingError.invalidValue(
                    errorResponse, .init(codingPath: [], debugDescription: "encoding fault (tests)")
                )
            }
            let errorData = try messageEncoder.encode(errorResponse)
            enqueueOutbound(errorData, to: sessionID, kind: messageEncoder.encoding.frameKind)
            return nil
        } catch {
            logger.error("❌ Action error reply did not encode; the land ends", metadata: [
                "requestID": .string(requestID),
                "actionType": .string(envelope.typeIdentifier),
                "error": .string("\(error)")
            ])
            let failure = LandFailure(
                kind: .responseEncode,
                detail: "the error reply to action \(envelope.typeIdentifier) did not encode: \(error)",
                position: LandFailurePosition(stage: .actionResponse)
            )
            closeAndNoteOutsideTurn(failure)
            return failure
        }
    }
    

    // MARK: - State Query Methods

    /// Check if a session is connected (but may not have joined)
    func _isConnectedImpl(sessionID: SessionID) -> Bool {
        members.hasClient(sessionID)
    }

    /// Check if a session has joined
    func _isJoinedImpl(sessionID: SessionID) -> Bool {
        members.hasPlayer(sessionID)
    }

    /// Get the playerID for a session (if joined)
    func _getPlayerIDImpl(for sessionID: SessionID) -> PlayerID? {
        members.playerID(for: sessionID)
    }

    /// Get all sessions for a playerID
    func _getSessionsImpl(for playerID: PlayerID) -> [SessionID] {
        members.sessionIDs(for: playerID)
    }

}

// MARK: - Debug Freeze

/// Debug freeze and projection, used by E2E state convergence checks.
///
/// A freeze pauses the land (no tick or sync body starts, tickless inputs are held), waits for
/// in-flight work to finish, then settles in one sync-only keeper turn (#546 L2d-1). The projection is
/// computed from the state copy the settle synced, so every client that applied the settle
/// frames can be compared with it. While frozen, requested syncs are deferred to resume.
///
/// Each freeze has a generation and a token. Further freezes while frozen add references to it;
/// `debugResume(freezeToken:)` drops one, and a token of an older generation is a no-op. The
/// freeze is released when the last reference is dropped, when the drain and settle miss their
/// deadline, or by the auto-resume timer; release never waits for an unfinished settle.
extension TransportAdapter {
    /// Freeze the land and run the settle cycle; while already frozen, add a reference and return
    /// the existing token without a new settle. Each call re-arms the auto-resume timer.
    ///
    /// Two entries into the adapter's core (#1312 M4, plan §2.2): the admission, then, for a span
    /// not yet settled, a wait whose step re-checks the span before it parks.
    ///
    /// - Throws: `DebugFreezeError.settleTimedOut` when drain and settle miss their deadline (the
    ///   freeze is released), `DebugFreezeError.released` when the freeze was released (e.g. by
    ///   auto-resume) before its settle finished. A land that failed throws its `LandFailure`
    ///   (also when the settle's own plan fails, which ends the land in the settle's turn), and
    ///   one that is closing throws `LandInputRejection.landClosed`. A failed span's callers are
    ///   answered once its resume chain ended (plan §2.4). A reference added after the settle
    ///   succeeded, while that freeze is still current, returns its token without asking the
    ///   keeper again, even if the land has closed since.
    public func debugFreeze() async throws -> DebugFreezeResponse {
        let token = UUID().uuidString
        guard case .freezeAdmitted(let admission)? = lagQuery("debugFreeze", .freezeAdmit(token: token)) else {
            throw DebugFreezeError.released
        }
        if !admission.settled {
            await holds.at(.freezeBetweenEntries)
            do {
                _ = try await sendAndWait(.freezeAwaitSettled(generation: admission.generation), cancellation: .ignoresCancel)
            } catch let outcome as FreezeOutcome {
                throw outcome.error
            }
        }
        // Released (and maybe frozen again) since: this result describes nothing.
        let held = core.read { machine -> (count: Int, tickId: Int64)? in
            guard let record = machine.freeze, record.generation == admission.generation, let settled = record.settled else { return nil }
            return (record.count, settled.tickId)
        }
        guard let held else { throw DebugFreezeError.released }
        return DebugFreezeResponse(freezeToken: admission.token, tickId: held.tickId, freezeCount: held.count, reused: admission.reused)
    }

    /// Projection of the settle copy for `playerID` (broadcast plus that player's view), or the
    /// broadcast-only projection when `playerID` is nil. Side-effect free: uses a fresh
    /// `SyncEngine`, so the adapter's diff caches are untouched.
    public func debugProjection(playerID: PlayerID?) throws -> DebugProjectionResponse {
        let record = core.read { $0.freeze }
        guard let record, record.settled != nil, let settled = flowBehavior.freezeSlots.settledCopy(generation: record.generation) else {
            throw DebugFreezeError.notFrozen
        }
        let engine = SyncEngine(for: stateType)
        let snapshot: StateSnapshot
        if let playerID {
            snapshot = try engine.snapshot(for: playerID, from: settled.state, mode: .all)
        } else {
            snapshot = try engine.extractBroadcastSnapshot(from: settled.state, mode: .all)
        }
        return DebugProjectionResponse(
            freezeToken: record.token,
            tickId: settled.facts.tickId,
            playerID: playerID?.rawValue,
            membershipChanged: members.membershipChangeCount != settled.facts.membershipEpoch,
            state: snapshot.values
        )
    }

    /// Drop one reference of the freeze identified by `freezeToken`. A token of a freeze that was
    /// already released (e.g. by auto-resume) is a no-op, so it cannot release a newer freeze.
    /// Releasing the last reference resumes the land and runs the syncs deferred while frozen;
    /// it returns once that resume chain ended (plan §2.2, Codex M2 on #1565).
    public func debugResume(freezeToken: String) async -> DebugResumeResponse {
        guard case .freezeResumed(let answer)? = lagQuery("debugResume", .freezeResume(token: freezeToken)) else {
            return DebugResumeResponse(freezeCount: 0, resumed: false)
        }
        switch answer {
        case .notMatched(let count), .dropped(let count):
            return DebugResumeResponse(freezeCount: count, resumed: false)
        case .released(let generation):
            await holds.at(.resumeBetweenEntries)
            _ = try? await sendAndWait(.freezeAwaitResumed(generation: generation), cancellation: .ignoresCancel)
            return DebugResumeResponse(freezeCount: 0, resumed: true)
        }
    }

    /// Whether at least one freeze reference is held.
    public func isDebugFrozen() -> Bool {
        core.read { $0.freeze != nil }
    }

    /// Override the auto-resume timeout (default from `DEBUG_FREEZE_TIMEOUT_SECONDS`).
    /// Takes effect at the next freeze call; a held span's timer isn't re-armed.
    public func setDebugFreezeAutoResumeTimeout(_ timeout: Duration) {
        coreSend("setDebugFreezeAutoResumeTimeout", .setFreezeDurations(autoResume: timeout, settleDeadline: nil))
    }

    /// Override the drain + settle deadline (default 10 s). Takes effect at the next freeze.
    public func setDebugFreezeSettleDeadline(_ deadline: Duration) {
        coreSend("setDebugFreezeSettleDeadline", .setFreezeDurations(autoResume: nil, settleDeadline: deadline))
    }

    /// While frozen, record the request and return true so the caller skips this sync. A core
    /// query from inside the keeper's sync turn: the adapter's core is neither stepping nor
    /// reading there (plan §2.6, P3).
    func debugDeferSyncIfFrozen() -> Bool {
        guard case .applied(let deferred)? = lagQuery("debugDeferSyncIfFrozen", .freezeDeferSync) else { return false }
        return deferred
    }

    private func debugIsCurrent(_ generation: UInt64) -> Bool {
        guard case .applied(let current)? = lagQuery("debugIsCurrent", .freezeIsCurrent(generation: generation)) else { return false }
        return current
    }

    /// The auto-resume's warning (`flush`, `.freezeAutoResumed`).
    func logFreezeAutoResumed(count: Int) {
        logger.warning("Debug freeze auto-resumed after timeout", metadata: [
            "landID": .string(landID),
            "freezeCount": .stringConvertible(count),
        ])
    }

    /// Tests: the held span's record.
    func freezeForTesting() -> AdapterFreeze? {
        core.read { $0.freeze }
    }

    /// Tests: whether `count` freeze callers parked on `key` (at once when they have).
    func waitForFreezeParkedForTesting(on key: AdapterMachine.BarrierKey, count: Int = 1) async -> Bool {
        (try? await sendAndWait(.freezeAwaitParkedForTesting(key, count: count), cancellation: .cancelsCall)) ?? false
    }

    /// Tests: whether the core dropped `count` late settle results within the wait.
    func waitForLateFreezeSettlesForTesting(_ count: Int) async -> Bool {
        (try? await sendAndWait(.freezeAwaitLateSettlesForTesting(count: count), cancellation: .cancelsCall)) ?? false
    }

    /// Tests: returns once span `generation`'s resume chain ended (at once when none runs).
    func waitForFreezeResumeForTesting(generation: UInt64) async {
        _ = try? await sendAndWait(.freezeAwaitResumedForTesting(generation: generation), cancellation: .ignoresCancel)
    }

    /// The settle's work (plan §2.3), the request under `.freeze`: pause and drain the keeper,
    /// then the keeper's settle turn (`LandKeeper.settleTurn`), which checks the fence and runs
    /// the settle phase (`runSettlePhaseInTurn`). One deadline covers the drain, the writer wait
    /// and the wait for the turn. It changes no adapter state: its result is the core's input,
    /// and a release ends the key, which cancels this work and makes any result late.
    func freezeSettleWork(generation: UInt64, settleDeadline: Duration) async -> Result<FreezeSettled, FreezeOutcome> {
        let deadline = ContinuousClock.now + settleDeadline
        let drain = await keeper.debugDrain(generation: generation, timeout: settleDeadline)
        if Task.isCancelled { return .failure(.released) }
        switch drain {
        case .drained: break
        case .timedOut: return .failure(.settleTimedOut)
        case .released: return .failure(.released)
        // A land that ended while the drain waited names that, not a timeout (#730).
        case .closed(let failure): return .failure(failure.map { .landFailed($0) } ?? .landClosed)
        }
        let fence = KeeperSettleFence(generation: generation, deadline: deadline)
        while true {
            // Wait until earlier phases' frames left the writer, so the settle frames are not
            // queued behind them. Not skipped for back-pressure, and bounded by the deadline.
            if hasPendingStateElement {
                let writerDrained = await waitForSyncCycleDrain(before: deadline)
                if Task.isCancelled { return .failure(.released) }
                guard writerDrained else { return .failure(.settleTimedOut) }
            }
            await holds.at(.settleBeforeCommit)
            // The attachment read at the call, as #1556's settle reads it (plan §2.3, Codex S7).
            let outcome = await keeper.settleTurnErased(attachment: keeperAttachment, fence: fence)
            switch outcome {
            case let .settled(state, tickId, membershipEpoch, _):
                await holds.at(.settleBeforePublish)
                return .success(FreezeSettled(state: state, facts: FreezeSettledFacts(tickId: tickId, membershipEpoch: membershipEpoch)))
            case let .failed(failure):
                // The land ended in the settle's turn.
                return .failure(.landFailed(failure))
            case .timedOut:
                return .failure(.settleTimedOut)
            case .released, .refused(.notCurrent):
                return .failure(.released)
            case let .closed(failure):
                // A failed land names its failure; a draining one is closed.
                return .failure(failure.map { .landFailed($0) } ?? .landClosed)
            case .refused(.outputClosed):
                return .failure(.outputClosed(outputGate.failure))
            case .refused(.writerBusy):
                // A sync cycle's element entered the writer since the wait: wait again.
                if Task.isCancelled { return .failure(.released) }
            }
        }
    }

    /// The resume chain's first request (plan §2.4): the keeper's resume of `generation`.
    func freezeKeeperResumeWork(generation: UInt64) async -> AdapterMachine.Input {
        await holds.at(.freezeKeeperResume)
        await keeper.debugResume(generation: generation)
        return .freezeKeeperResumed(generation: generation)
    }

    /// The resume chain's second request: the deferred sync as one outside request (a full phase
    /// also covers broadcast-only changes). Whether the chain goes on to the joins' turn.
    func freezeResumeSyncWork(runSyncNow: Bool) async -> Bool {
        var deferredSync: InTurnSyncResult?
        if runSyncNow {
            deferredSync = await keeper.syncTurnNow(attachment: keeperAttachment, reason: .resume, ticket: nil)
        }
        await holds.at(.resumeAfterSync)
        switch deferredSync {
        case .deferredBackPressure:
            // The writer still holds an earlier phase: the writer-drain retry (no periodic
            // sync) or the next periodic phase delivers the deferred work and flips the ready
            // joins. A second phase now would only defer again.
            return false
        case .failed, .landFailed:
            // The land ends; nothing more to flip.
            return false
        case nil, .committed, .skipped, .notRequested, .unsupported:
            return true
        }
    }

    /// The resume chain's third request: a tickless land's join that became ready during the
    /// freeze (its sync-only turn was skipped) needs its own turn (#69).
    func freezeJoinSyncWork(generation: UInt64) async -> AdapterMachine.Input {
        if hasJoinsAwaitingSyncIsolated() {
            await keeper.requestJoinSyncTurn()
        }
        return .freezeJoinSynced(generation: generation)
    }

    /// Installs the settle's land-end read on the flow behavior (plan §2.3): the publish's three
    /// nonisolated reads, read in the settle's success step.
    nonisolated func installFreezeLandEnd() {
        let keeper = keeper, outputGate = outputGate
        flowBehavior.freezeSlots.installLandEnd {
            if let failure = keeper.failure ?? outputGate.failure { return .landFailed(failure) }
            if keeper.isDraining { return .landClosed }
            return nil
        }
    }

    /// Waits until the writer holds no sync cycle element; `false` when `deadline` passed first.
    /// The deadline's timer cancels the wait, so no wait is left behind.
    private func waitForSyncCycleDrain(before deadline: ContinuousClock.Instant) async -> Bool {
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return false }
        let writer = outboundWriter
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await writer.waitForSyncCycleDrain()
                return !Task.isCancelled
            }
            group.addTask {
                try? await safeTaskSleep(for: remaining)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// The settle phase, in the keeper's settle turn (`LandKeeper.settleTurn`), on the shared
    /// executor: no frozen defer, no back-pressure deferral and no joiners, so no other phase
    /// changes how it runs. Refuses when `settle` isn't the current freeze, the output is
    /// closed, or a sync cycle's element entered the writer since the settle's wait. The
    /// membership epoch is read in the plan's segment (a join or leave from here on is not in
    /// the copy and shows up as `membershipChanged`). An empty land plans nothing and keeps its
    /// dirty flags. A plan's first throw ends the land (#535): the keeper ends it in the turn.
    func runSettlePhaseInTurnIsolated<S: StateNodeProtocol>(
        state: S,
        settle: InTurnSettle,
        recording: InTurnSyncRecording?
    ) -> InTurnSyncOutput {
        assert(S.self == stateType, "the keeper handed the adapter a state of another land type")
        // Checked in release builds too: a draft left here would be sent as the settle's.
        precondition(inTurnSyncStreamDrafts.isEmpty, "sync-stream drafts left from an earlier phase")
        let commit = runSettlePhase(state: state, settle: settle, recording: recording)
        let drafts = inTurnSyncStreamDrafts
        inTurnSyncStreamDrafts = []
        let result: InTurnSyncResult
        switch commit {
        case let .committed(_, clearDirtyFlags): result = .committed(clearDirtyFlags: clearDirtyFlags)
        case .empty, .refused: result = .skipped
        case let .failed(failure): result = .landFailed(failure)
        }
        return InTurnSyncOutput(result, syncStream: drafts, settle: commit)
    }

    private func runSettlePhase<S: StateNodeProtocol>(
        state: S,
        settle: InTurnSettle,
        recording: InTurnSyncRecording?
    ) -> InTurnSettleCommit {
        guard debugIsCurrent(settle.generation) else { return .refused(.notCurrent) }
        guard !outputGate.isClosed, !outboundWriter.isFinished else { return .refused(.outputClosed) }
        guard !hasPendingStateElement else { return .refused(.writerBusy) }
        let membershipEpoch = members.membershipChangeCount
        guard !members.isEmpty else { return .empty(membershipEpoch: membershipEpoch) }
        // Read once, as the ordinary phase does.
        let clearDirtyFlags = enableDirtyTracking
        do {
            let read = recording.map { SyncOutputRead(turnKind: $0.turnKind, position: $0.position) }
            try runFullSyncPhase(state: state, read: read)
        } catch {
            logger.error("Debug freeze settle sync failed: the land ends", metadata: [
                "error": .string("\(error)")
            ])
            return .failed(error as? LandFailure ?? LandFailure(
                kind: .syncPlan,
                detail: String(describing: error),
                position: LandFailurePosition(stage: .syncPhase)
            ))
        }
        return .committed(membershipEpoch: membershipEpoch, clearDirtyFlags: clearDirtyFlags)
    }

    /// Events still queued (kept by the settle's phase, or queued since) that only the resume
    /// delivers: on a land without periodic sync nothing else sends them, and syncs are frozen.
    /// Read in the publish's segment and in the release's, so whichever runs sees them.
    var debugFreezeKeepsEventsUnsent: Bool {
        pendingEventManager.hasAnyEvents && !keeper.hasPeriodicSync
    }

}

extension Result where Success == TransportAdapter.JoinResult?, Failure == any Error {
    /// A join's answer that joined nothing: nil, or a failure (H1: such an answer waits for the
    /// owed leave of the entry it inserted).
    fileprivate var isRefusal: Bool {
        switch self {
        case .success(let result): result == nil
        case .failure: true
        }
    }
}

private extension Transport {
    func closeWithoutThrowing(_ session: SessionID, generation: UInt64?) async {
        await closeSession(session, with: .superseded, generation: generation)
    }
}

// MARK: - #546 cut 1, 1c-2: the mail channel

extension TransportAdapter {
    /// The machine a land starts with: its membership channel set before the first step.
    fileprivate static func machine(mail: Bool) -> AdapterMachine {
        var machine = AdapterMachine()
        machine.sessions.mailMembership = mail
        return machine
    }

    /// A mail-mode start's hand-off (A2): J posted with a guaranteed reply credit reserved for the
    /// token its commit made (#1767); no task, nothing awaited. The reply is the adapter's mail.
    fileprivate func postAttemptJoin(_ start: StartJoin) {
        guard let token = start.joinToken,
              let host = flowBehavior.joinStartHosts.withLock({ $0[start.key] }) else {
            preconditionFailure("a committed mail-mode start has no token or no caller (#546 1c-2)")
        }
        answerSlots[start.key] = JoinAnswerSlot()
        joinAttemptHosts[start.key] = JoinAttemptHost(
            handle: nil, authInfo: host.authInfo, joinResponse: host.joinResponse,
            joinDeadline: host.joinDeadline, attemptEnd: host.attemptEnd
        )
        let credit = reserveGuaranteedReply(for: token)
        keeper.postAttemptJoin(
            KeeperAttemptJoin(
                attempt: KeeperAttemptID(sessionID: start.session, startKey: start.key), session: host.playerSession,
                clientID: start.client, services: LandServices(), admitThroughTransport: true,
                routerAttempt: start.attempt),
            reply: credit)
    }

    /// The host's part of an undone admission, after its step: what the join held for the session
    /// goes, counted, and its flip waiter, which nobody awaits: the caller gets the answer. No core
    /// entry and no log here; a user's log handler may enter a core, so the lines have a task.
    fileprivate func finishUndoneAdmission(_ undone: UndoneAdmission) {
        let session = undone.session
        if case .wholeSession(answeredByClose: true) = undone.undo { joinAttemptHosts[undone.startKey]?.attemptEnd?.noteClose(.made) }
        inboundDroppedForJoiningSessions += undone.inboundDropped
        var dropped = 0
        var failed: (() -> Void)?
        if case .wholeSession = undone.undo {
            guard let facts = undone.facts else { return }
            let host = finishSessionEndHost(session, facts, failingJoinWith: .disconnected, deferringDropLog: true)
            dropped = host.droppedEvents
            failed = host.failed?.notify
        } else if let host = joiningHosts.removeValue(forKey: session) {
            dropped = host.heldEvents.count
            // The events still pending for it go with its membership, as `abandonJoining` counts them.
            if useStateUpdateWithEvents, let facts = undone.facts, let player = facts.player {
                dropped += pendingTargetedEventBodies(events: pendingEventManager, for: session, playerID: player,
                                                      endingBefore: pendingEventManager.targetedEventCount, before: facts).count
            }
            eventsDroppedForJoiningSessions += dropped
            inboundDroppedForJoiningSessions += host.deferredInbound.count
        }
        if let waiter = joinWaiters.removeValue(forKey: session), waiter.result == nil {
            failed = waiter.prepare(.failure(.disconnected))?.notify
        }
        let total = eventsDroppedForJoiningSessions
        guard dropped > 0 || failed != nil else { return }
        Task {
            if dropped > 0 { self.logJoiningEventDrop(dropped, total: total) }
            failed?()
        }
    }

    /// A mail-mode disconnect's lines and its join waiter's failure, after its hand-off (C5). With
    /// no reply to wait for, its caller is answered here, last; else by `answerMailedDisconnect`.
    fileprivate func finishMailedDetach(_ run: DisconnectRun, waits: Bool) {
        let session = run.end.session
        if run.droppedEvents.count > 0 { logJoiningEventDrop(run.droppedEvents.count, total: run.droppedEvents.total) }
        if let failed = run.failed {
            failed()
            logFailedJoin(session, reason: .disconnected)
        }
        #if DEBUG
        traceActionsEnded(session, cause: "ownState", .count(run.end.facts.actionsEnded))
        #endif
        if run.plan.droppedPlayerEvents > 0 {
            logger.info("Player events queued for a disconnected session were dropped", metadata: [
                "sessionID": .string(session.rawValue), "droppedPlayerEvents": .stringConvertible(run.plan.droppedPlayerEvents),
            ])
        }
        guard !waits else { return }
        logger.info("Client disconnected (was not joined): session=\(session.rawValue)")
        if let slot = run.slot, slot.result == nil { slot.resume(with: .success(())) }
    }

    /// Every end of a mail-mode disconnect is answered: the line, then the caller. No adapter state
    /// is written: the reply's step did that.
    fileprivate func answerMailedDisconnect(_ done: DisconnectDone, _ slot: AnswerSlot<Void>?) {
        logger.info(done.cut ? "Client disconnected; the land ended before its leave had a result" : "Client disconnected", metadata: [
            "sessionID": .string(done.session.rawValue),
            "playerID": .string(done.player?.rawValue ?? "(was not joined)"),
        ])
        guard let slot, slot.result == nil else { return }
        slot.resume(with: done.cut ? .failure(MembershipItemRefused.ended) : .success(()))
    }

    /// The flip waiters of joins the land's end answered. Nobody awaits one: the caller gets the
    /// answer. The notify and the log have a task, as `finishUndoneAdmission`'s.
    fileprivate func failFlips(_ flips: [FailedFlip]) {
        var failed: [(session: SessionID, notify: () -> Void)] = []
        for flip in flips {
            guard let waiter = joinWaiters[flip.session], waiter.ticket == flip.ticket,
                  let delivery = waiter.prepare(.failure(.landClosed)) else { continue }
            joinWaiters.removeValue(forKey: flip.session)
            inTurnJoinFailures[.landClosed, default: 0] += 1
            failed.append((flip.session, delivery.notify))
        }
        guard !failed.isEmpty else { return }
        Task {
            for join in failed {
                join.notify()
                self.logFailedJoin(join.session, reason: .landClosed)
            }
        }
    }

    /// One effect of the attempts' step, carried out. It decides nothing: the step did.
    fileprivate func runAttemptEffect(_ effect: AttemptEffect) {
        switch effect {
        case .postJoin:
            assertionFailure("#546 1c-2: a join is posted by its start's command")
        case let .postEnd(end, token):
            keeper.postAttemptEnd(end, reply: reserveGuaranteedReply(for: token))
        case .bound:
            // The model's own record; the caller's answer follows.
            break
        case let .answer(session, startKey, answer):
            let host = joinAttemptHosts.removeValue(forKey: startKey)
            // Before the caller is resumed: its router reads it then.
            if case let .landFailed(closed) = answer { host?.attemptEnd?.noteClose(closed ? .made : .owed(.landFailed)) }
            var success: AttemptSuccess?
            let result: Result<JoinResult?, any Error>
            switch MailedJoinAnswer.of(answer) {
            case let .bind(told):
                success = told
                result = .success(JoinResult(playerID: told.player, sessionID: session, playerSlot: told.slot))
            case .none:
                // As calls mode counts them: a stale attempt, not a denial.
                if answer == .stale { staleJoinAttemptsRefused += 1 }
                result = .success(nil)
            case .failure(.join(let error)): result = .failure(error)
            case .failure(.flip(let error)): result = .failure(error)
            case .failure(.refused(let error)): result = .failure(error)
            case .failure(.timedOut): result = .failure(JoinEndedByBudget())
            }
            // A refused attempt's failed flip waiter goes with its answer, whoever failed it: the
            // caller has the answer, and nobody else awaits it. A flipped one stays for the router.
            if success == nil, let waiter = joinWaiters[session], waiter.result != nil, waiter.attemptEnd === host?.attemptEnd {
                joinWaiters.removeValue(forKey: session)
            }
            guard let slot = answerSlots[startKey] else {
                assertionFailure("#546 1c-2: an answered attempt has its caller")
                return
            }
            slot.resume(with: result)
            if let success { runMailedJoinFollowUp(requestingSync: success.requestSync) }
        }
    }

    /// A bound mailed join's follow-up, as the calls path runs one for every bound join
    /// (#546 cut 1, 1c-3, S4): it passes `.joinFollowUpStarted`, and, for a join its commit didn't
    /// flip (#1328), `.joinSyncRequested` and then the sync turn that flips it, which nothing waits
    /// for. So a test's hold at either point serves both paths under one name, at the same
    /// moments, and the owed-idle wait (`waitForJoinAnswerOwedIdleForTesting`) counts this task
    /// as it counts the calls follow-up. A join that flipped in its commit step passes the first
    /// point only (rows that hold it there: JoinFlipBeforeCommitTests, JoinAnswerWindowLeakTests).
    private func runMailedJoinFollowUp(requestingSync: Bool) {
        let holds = holds
        joinAnswerOwedInFlight += 1
        let work = beginHostWork(category: .joinFollowUp)
        Task {
            defer { self.endHostWork(work) }
            await JoinWorkContext.$current.withValue(work) {
                await holds.at(.joinFollowUpStarted)
                if requestingSync {
                    await holds.at(.joinSyncRequested)
                    await self.keeper.requestJoinSyncTurn()
                }
            }
            self.joinAnswerOwedEnded()
        }
    }
}
