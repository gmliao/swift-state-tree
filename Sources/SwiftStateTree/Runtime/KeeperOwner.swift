// Sources/SwiftStateTree/Runtime/KeeperOwner.swift
//
// #700 K2-2 commit 4d-1 (plan `Notes/plans/2026-11-27-k2-2-cut-over-the-keeper-onto-the-core.md`
// §14.2, §15): who owns a land's state behind the `LandKeeper` facade, and the facade's first
// entry group on the live owner: the attach and the sync queries, with the refusal of a call
// made while a core step runs. Unwired until the cutover (4d-5): a live `LandKeeper` keeps its
// own path for every entry, and only tests call these. The facade's forwarding entries on
// `LandKeeper` go in this file at the cutover, where `scripts/lint-turns.sh`'s `facade` rule
// checks them.

import Foundation
import SwiftStateTurns

/// The owner of a land's state behind the `LandKeeper` facade (K2 plan §3). `.live` holds the
/// turn core. The replay owner (`.replay`, which keeps today's bodies until #612) is added with
/// the cutover, where the facade first switches on it.
enum KeeperOwner: Sendable {
    case live(LiveLandTurns)
}

/// The facade's attach and sync queries on the live owner (plan §15, 4d-1). Each is the
/// keeper's entry of the same name, as a core input or query, with the owner keeper as the
/// identity the port's witness is asked about.
///
/// **Refused during a step** (plan §14.2): a call made while a core step runs (a port's
/// callback from inside that step) changes nothing and sends nothing, and the land fails
/// `.keeperReentry` in that same step. The keeper refuses `setTransport`, `syncTurnNow` and
/// `settleTurn` the same way (`bodyDepth`, `noteReentry`). `syncTurnTicket` and
/// `requestJoinSyncTurn` have no guard on the keeper; here they get one, since a call from inside
/// a step would reach the core during the step. No production caller makes one: every caller
/// awaits these entries from a task or an async function (plan §15's table, rev 12).
extension LiveLandTurns {
    /// Whether this call is made while a core step runs, and if so its refusal, as the keeper's
    /// `noteReentry` without the mailbox: it counts the refusal and sets the sentinel's failure
    /// value, then closes the current gate unless the sentinel closed it already. The gate is
    /// read from the side's box, `attachedGate.port`, so nothing borrows the side, which the step holds. The step's `callOut` sees the count move, answers
    /// its call `.refused` and fails the land in that step. Every port call a core step makes
    /// goes through `callOut`, the two sync queries' witnesses included (Review r1 on #997,
    /// MF1). A callback from user code outside any frame (the sync handler, a payload's
    /// `encode(to:)` for the fallback record) is applied right after that call. A callback from
    /// a handler (a tick or an input's body) is applied at the start of the turn's output step
    /// (`runTurnOutputs`), before anything of that step goes out (#1089 r1, MF-1); a turn with no
    /// output step (no transport, the shutdown turn, the CanJoin frame) gets it from the frame's
    /// `lateReentry` backstop instead. The step's own backstop
    /// applies any other one in the same step: `endOfStep`, from the count when `handle` or
    /// `answer` began. `handleAbandoned` and `handleWaitEnded` take no baseline; their port calls
    /// are all inside frames.
    func refusesDuringStep(_ entry: String) -> Bool {
        // A body running on this sentinel is this core's in production. In tests the
        // differential's twin shares its source's sentinel, so a call back into the source
        // during a twin's body is refused here as well, and closes the twin's gate.
        guard core.isStepping || sentinel.bodyDepth > 0 else { return false }
        let reported = sentinel.noteRefusal(through: entry)
        // The attached gate by construction (#1522 I6), or in tests the twin's own box.
        sentinel.closeAttachedGate(store.attachedGate.port != nil ? store.attachedGate : sentinel.twinGateForTesting, for: reported)
        return true
    }

    /// `LandKeeper.refuseNestedQuery(through:closing:)`: refused whether or not a step runs (the
    /// adapter decided it), as `refusesDuringStep` refuses: counted, the sentinel's failure set,
    /// `gate` (the refusing adapter) closed. Returns the failure, and whether the refusal landed
    /// in a running step, read in this same synchronous call: that step fails on the sentinel's
    /// cause, so the caller posts no mail for it (#1335 F5-0, plan §3.1 (c)).
    func refuseNestedQuery(through entry: String, closing gate: any LandKeeperTransport, attachment: KeeperAttachment?) -> (failure: LandFailure, inStep: Bool) {
        let inStep = core.isStepping || sentinel.bodyDepth > 0
        let reported = sentinel.noteRefusal(through: entry)
        sentinel.closeCallerGate(gate, attachment: attachment, box: store.attachedGate, for: reported)
        return (reported, inStep)
    }

    /// The deprecated `LandKeeper.setTransport(_:)`: a port sends `.attachTransport`, nil sends
    /// `.detachTransport`, each without a reply, stepping now when no step or batch runs. It stays
    /// synchronous, so a call from a port callback inside a step is refused here (#1522 §3.2).
    func setTransport(_ transport: (any LandKeeperTransport)?) {
        guard !refusesDuringStep("setTransport") else { return }
        guard let owner = ownerKeeper else { return }
        if let transport {
            sendNoted(.attachTransport(transport, owner: owner))
        } else {
            sendNoted(.detachTransport)
        }
    }

    /// `LandKeeper.attachTransport(_:)`: the `.attachTransport` input, awaited for its step's
    /// answer (#1522 §3.1). A released keeper answers `.landEnded`.
    func attachTransport(_ transport: any LandKeeperTransport) async -> Result<Void, TransportAttachRefusal> {
        guard let owner = ownerKeeper else { return .failure(.landEnded) }
        guard case let .transportAttach(refused)? = try? await callNoted(.attachTransport(transport, owner: owner), cancellation: .ignoresCancel) else {
            return .failure(.landEnded)
        }
        if let refused { return .failure(refused) }
        return .success(())
    }

    /// `LandKeeper.detachTransport()`: the `.detachTransport` input, awaited for its step.
    func detachTransport() async {
        guard ownerKeeper != nil else { return }
        _ = try? await callNoted(.detachTransport, cancellation: .ignoresCancel)
    }

    /// `LandKeeper.syncTurnNow(attachment:reason:ticket:)`: the `.syncTurnNow` query. Refused during a
    /// step, it answers `.skipped`, as the keeper's nested call does.
    func syncTurnNow(attachment: KeeperAttachment?, reason: SyncTurnReason, ticket: SyncTurnTicket? = nil) -> InTurnSyncResult {
        guard !refusesDuringStep("syncTurnNow") else { return .skipped }
        // A released keeper (plan rev 4): the closed answer, as after the drain.
        guard let owner = ownerKeeper else { return .skipped }
        guard let answer = receiveAndQuery(
            .syncTurnNow(attachment: attachment, owner: owner, reason: reason, ticket: ticket), in: domain
        ) else { return .skipped }
        guard case let .syncTurn(result) = answer else {
            preconditionFailure("LiveLandTurns: .syncTurnNow answers .syncTurn")
        }
        return result
    }

    /// `LandKeeper.syncTurnTicket(attachment:)`: the `.syncTurnTicket` query. Refused during a step, it
    /// answers nil.
    func syncTurnTicket(attachment: KeeperAttachment?) -> SyncTurnTicket? {
        guard !refusesDuringStep("syncTurnTicket") else { return nil }
        guard let owner = ownerKeeper else { return nil }
        // Match the optional directly so extracting the ticket needs no second KeeperAnswer.
        switch receiveAndQuery(.syncTurnTicket(attachment: attachment, owner: owner), in: domain) {
        case .syncTurnTicket(let ticket)?: return ticket
        case nil: return nil
        default: preconditionFailure("LiveLandTurns: .syncTurnTicket answers .syncTurnTicket")
        }
    }

    /// `LandKeeper.settleTurn(attachment:fence:)`: the `.settle` query. Refused during a step, it
    /// answers `.closed` with the land's failure now, as the keeper's refused settle does (the
    /// step applies the refusal's failure after the call returns).
    func settleTurn(attachment: KeeperAttachment?, fence: KeeperSettleFence) -> KeeperSettleTurnOutcome {
        guard !refusesDuringStep("settleTurn") else { return .closed(store.drainFlag.failure) }
        guard let owner = ownerKeeper else { return .closed(store.drainFlag.failure) }
        guard let answer = receiveAndQuery(
            .settle(attachment: attachment, owner: owner, generation: fence.generation, deadline: fence.deadline), in: domain
        ) else { return .closed(store.drainFlag.failure) }
        guard case let .settle(outcome) = answer else {
            preconditionFailure("LiveLandTurns: .settle answers .settle")
        }
        return outcome
    }

    /// `LandKeeper.requestJoinSyncTurn()`: the `.requestJoinSyncTurn` input, which steps now
    /// when no step or batch runs. Refused during a step, nothing is sent: a send would be
    /// queued behind the step, after the state the callback saw.
    func requestJoinSyncTurn() {
        guard !refusesDuringStep("requestJoinSyncTurn") else { return }
        sendNoted(.requestJoinSyncTurn)
    }
}

/// The facade's joins and leaves on the live owner (plan §15, 4d-2). Each is the keeper's entry
/// of the same name, as a `.join` or `.leave` call. They are `async`, so no call reaches them
/// while a core step runs (the step holds the executor): they need no step refusal (4d-1's first
/// deviation). The kick's leave (`leave(…, entryGeneration:)` on the keeper) has no entry here:
/// the join flow's intake link begins the kick's leave (`joinIntakeApply`).
extension LiveLandTurns {
    /// The keeper's `ensureInitialized`: the core's `.awaitInitialized` wait (4d-4). Answered
    /// at once once the land initialized, else by the step that ends the initialization; a
    /// failed one throws its failure, to this caller and every later one. Not withdrawn by the
    /// caller's cancel (`.ignoresCancel`): the keeper's wait is a task's value, which a cancel
    /// doesn't end either.
    func ensureInitialized() async throws {
        guard case .done = try await callNoted(.awaitInitialized, cancellation: .ignoresCancel) else {
            preconditionFailure("LiveLandTurns: .awaitInitialized answers .done")
        }
    }

    /// `LandKeeper.awaitInitialization()`: the wait, with a failure dropped, as the keeper's.
    func awaitInitialization() async {
        try? await ensureInitialized()
    }

    /// `LandKeeper.joinReportingAdmission(…)`: the `.join` call (MF2 on #1004, plan §15). The cut
    /// point is the insert: a caller cancelled before it voids the join (`CancellationError`, no
    /// insert, no record entry); after it the join runs to completion and the caller gets the
    /// real result. So `.join` ignores the core's cancel, and the caller's cancel is a set-once
    /// flag the call carries, set synchronously in `onCancel`; every pre-insert step reads it.
    /// `.joinCallerCancelled` then wakes a join parked on its player's leave.
    ///
    /// The cut is the pre-insert step's read of the flag, cooperative cancellation's
    /// linearization point, not the wall-clock moment of the insert: a cancel that lands on
    /// another thread after that read lets the same step insert, and the caller gets the real
    /// result. No lock spans the player write. Before the insert a cancel wins over a CanJoin
    /// or kick resolver's error. When a parked rejoin is released, a drain that started wins
    /// over the cancel (`landShuttingDown`, the keeper's order; plan §15).
    func joinReportingAdmission(
        session: PlayerSession,
        clientID: ClientID,
        sessionID: SessionID,
        services: LandServices,
        admitThroughTransport: Bool,
        intake: KeeperJoinIntake? = nil,
        attemptEnded: (@Sendable () -> Bool)? = nil,
        inserted: (@Sendable () -> Void)? = nil,
        routerAttempt: UInt64? = nil
    ) async throws -> KeeperJoinOutcome {
        do {
            try await ensureInitialized()
        } catch {
            markJoinRefusedBeforeIntake(sessionID)
            throw JoinError.landShuttingDown
        }
        // The keeper's `.join`. The core's steps are synchronous, so no hold can sit between a
        // join's checks and its insert: the facade holds before the call goes in, as `.leave`
        // does. The join hasn't inserted, and anything behind it in the adapter's queue waits
        // (#555's harness on the core, K2-3).
        await keeperHolds.holds.at(.join)
        let cancellation = KeeperCallerCancellation()
        var call = KeeperJoinCall(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: admitThroughTransport, callerCancellation: cancellation, intake: intake, attemptEnded: attemptEnded, inserted: inserted, harnessMarks: KeeperHarnessJoinMarks(keeperHolds.harness, session: sessionID))
        call.routerAttempt = routerAttempt
        #if DEBUG
        if KeeperJoinEntrance.testDefault, attemptEnded == nil, inserted == nil, intake?.answerWork == nil {
            return try await joinByMail(call)
        }
        #endif
        let reply: KeeperReply
        do {
            reply = try await withTaskCancellationHandler {
                try await callNoted(.join(call), cancellation: .ignoresCancel)
            } onCancel: {
                cancellation.set()
                // Only a wake: the flag, set first, decides. Through the keeper's standing void
                // credit once the land started (#546 B3-3d PR 1a, §R5.3); before that, the input.
                if self.keeperBehavior.flowReads?.credits.postVoid() != true {
                    Task { await self.sendNoted(.joinCallerCancelled) }
                }
            }
        } catch let error as TurnError where error == .closed {
            // A closed intake: the land is draining, the keeper's `landShuttingDown`.
            markJoinRefusedBeforeIntake(sessionID)
            throw JoinError.landShuttingDown
        } catch let error as TurnError where error == .queueFull || error == .withdrawn {
            // Refused before it stepped, as `.closed` above. `.timedOut` isn't: a call that
            // stepped can get it, and its step counted it already.
            markJoinRefusedBeforeIntake(sessionID)
            throw error
        } catch let error as FlowError {
            // The join flow's framework answer at the land's end (#1278 F-b): main's answer at
            // the link the instance was at.
            throw keeperBehavior.joinLandEndAnswers?.answer(error) ?? error
        }
        guard case let .join(result) = reply else {
            preconditionFailure("LiveLandTurns: .join answers .join")
        }
        // Observe the keeper's handoff before makeJoin's task can publish its fallback.
        if intake?.answerWork != nil { await keeperHolds.holds.at(.joinReplyPublished) }
        return try result.get()
    }

    /// `LandKeeper.join(session:clientID:sessionID:services:)`: the decision of a join that
    /// doesn't admit through the transport.
    func join(session: PlayerSession, clientID: ClientID, sessionID: SessionID, services: LandServices) async throws -> JoinDecision {
        try await joinReportingAdmission(session: session, clientID: clientID, sessionID: sessionID, services: services, admitThroughTransport: false).decision
    }

    /// `LandKeeper.join(playerID:clientID:sessionID:services:)`: a denied join throws, as the
    /// keeper's does.
    func join(playerID: PlayerID, clientID: ClientID, sessionID: SessionID, services: LandServices = LandServices()) async throws {
        let decision = try await join(session: PlayerSession(playerID: playerID.rawValue, isVerified: true), clientID: clientID, sessionID: sessionID, services: services)
        if case .deny(let reason) = decision { throw JoinError.custom(reason ?? "join denied") }
    }

    /// `LandKeeper.leave(playerID:clientID:sessionID:)`: the `.leave` call. The caller's cancel
    /// doesn't withdraw it (`.ignoresCancel`): the keeper's leave runs to its end once begun.
    func leave(playerID: PlayerID, clientID: ClientID, sessionID: SessionID? = nil) async throws {
        try await leave(KeeperCaller(playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: .unfenced))
    }

    /// `LandKeeper.leaveEntry(playerID:generation:)`: the same `.leave` call, with the entry's
    /// generation as the caller's ticket. The client ID isn't compared for it.
    func leaveEntry(playerID: PlayerID, generation: Epoch) async throws {
        try await leave(KeeperCaller(playerID: playerID, clientID: ClientID(""), sessionID: nil, ticket: .entry(generation)))
    }

    /// `LandKeeper.leaveEntryOrIdentity`: the `.leave` call with the entry's generation as the
    /// ticket and the caller's IDs as the fallback, decided in the leave's own step.
    func leaveEntryOrIdentity(playerID: PlayerID, generation: Epoch, clientID: ClientID, sessionID: SessionID?) async throws {
        try await leave(KeeperCaller(playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: .entry(generation), entryOrIdentity: true))
    }

    private func leave(_ who: KeeperCaller) async throws {
        try await ensureInitialized()
        // The keeper's `.leave`, at the seam the actor path takes it: after the initialization
        // wait, before any check (Review r1 on #1074).
        await keeperHolds.holds.at(.leave)
        let reply: KeeperReply
        do {
            reply = try await callNoted(.leave(who), cancellation: .ignoresCancel)
        } catch let error as TurnError where error == .closed {
            // A closed intake: the land is draining, and its drain has the departures; the
            // keeper's leave doesn't throw for a draining land either (plan §15's closed-intake
            // row).
            return
        } catch let error as FlowError {
            // A `leave` flow's framework answer at the land's end (F4a): wherever the instance
            // was, the drive's leave ends `landClosed` there (its append's drain check, or the
            // pending inputs' drop).
            switch error {
            case .landFailed, .landClosed: throw LandInputRejection.landClosed
            default: throw error
            }
        }
        guard case .done = reply else {
            preconditionFailure("LiveLandTurns: .leave answers .done")
        }
    }
}

/// The facade's actions, client events and server inputs on the live owner (plan §15, 4d-3).
/// Each is the keeper's entry of the same name. A tick land takes them in a query, answered in
/// place (`.admitAction`, `.admitClientEvent`, `.admitServerInput`); a tickless land in a call
/// that its input turn answers (`.action`, `.clientEvent`, `.serverInput`). They are `async`,
/// so no call reaches them while a core step runs: they need no step refusal (4d-1's first
/// deviation). Each first waits for the initialization (4d-4), as the keeper's entries do.
extension LiveLandTurns {
    /// `LandKeeper.submitAction(…ticket:)`: the intake, with the job caps enforced, checked
    /// against the membership the transport admitted the sender under (#1055).
    func submitAction(_ envelope: ActionEnvelope, playerID: PlayerID, clientID: ClientID, sessionID: SessionID, ticket: SenderTicket) async throws -> ActionSubmission {
        // The keeper's `.actionSubmitted`, after the intake (and a job's registration) and before
        // the caller sees the answer or the error, as `.forceShutdownReturn` (K2-3: the adapter's
        // disconnect-during-return tests on the core).
        let submission: ActionSubmission
        do {
            submission = try await submit(envelope, KeeperCaller(playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: ticket), enforcingLimits: true)
        } catch {
            await keeperHolds.holds.at(.actionSubmitted)
            throw error
        }
        await keeperHolds.holds.at(.actionSubmitted)
        return submission
    }

    /// `LandKeeper.handleActionEnvelope(…)`: the intake without the job caps (an awaiting caller
    /// holds its own wait), then the job's result for a `.pending` one. Unfenced, as the facade's
    /// (#92, #1055): a player with no keeper entry is applied.
    func handleActionEnvelope(_ envelope: ActionEnvelope, playerID: PlayerID, clientID: ClientID, sessionID: SessionID) async throws -> AnyCodable {
        // A direct caller: unfenced (#1055), today's sender rule.
        switch try await submit(envelope, KeeperCaller(playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: .unfenced), enforcingLimits: false) {
        case .completed(let outcome):
            return outcome.boundaryValue
        case .pending(let sequence):
            return try await awaitActionResult(sequence: sequence).boundaryValue
        }
    }

    /// The keeper's `submit`: a tick land's query, or a tickless land's call. The caller's
    /// cancel rides the call as a set-once flag, set inside `cancel()` (§10's held-caller row),
    /// and the cancel already seen at intake as `cancelled`, where the keeper reads
    /// `Task.isCancelled`.
    private func submit(_ envelope: ActionEnvelope, _ caller: KeeperCaller, enforcingLimits: Bool) async throws -> ActionSubmission {
        try await ensureInitialized()
        let cancelled = Task.isCancelled
        guard isTickless else {
            guard let answer = receiveAndQuery(
                .admitAction(envelope, caller, enforcingLimits: enforcingLimits, cancelled: cancelled), in: domain
            ) else { throw LandInputRejection.landClosed }
            guard case let .actionSubmission(result) = answer else {
                preconditionFailure("LiveLandTurns: .admitAction answers .actionSubmission")
            }
            return try result.get()
        }
        let flag = ActionJobCallerCancellation()
        let reply: KeeperReply
        do {
            reply = try await withTaskCancellationHandler {
                try await callNoted(.action(envelope, caller, cancelled: cancelled, cancellation: flag, enforcingLimits: enforcingLimits), cancellation: .ignoresCancel)
            } onCancel: {
                flag.set()
            }
        } catch let error as TurnError where error == .closed {
            // A closed intake: the keeper's tickless intake rejects a draining land first.
            throw LandInputRejection.landClosed
        }
        guard case let .action(result) = reply else { preconditionFailure("LiveLandTurns: .action answers .action") }
        return try result.get()
    }

    /// `LandKeeper.awaitActionResult(sequence:)`: the job's slot, with `.ignoresCancel` (§10's
    /// last row: a cancelled caller must not skip a filled slot). The caller's cancel reaches the
    /// job through its box, as the keeper's does: `onCancel` marks the job and cancels its task,
    /// synchronously, so a completion that hasn't run yet fails with `CancellationError` instead
    /// of applying the action (#1004 r1, MF1: an adapter that cancels a disconnected session's
    /// waiters must not see its action applied). A caller cancelled before the wait gets the same
    /// at once: `withTaskCancellationHandler` runs `onCancel` before the operation then. The box
    /// is read in the segment that sends the call, with no await between.
    func awaitActionResult(sequence: Int64) async throws -> InputOutcome {
        let box = store.withSide { $0.actions.jobTask(sequence) }
        let reply = try await withTaskCancellationHandler {
            try await callNoted(.awaitActionResult(sequence: sequence), cancellation: .ignoresCancel)
        } onCancel: {
            box?.callerCancelled.set()
            box?.cancel()
        }
        guard case let .input(result) = reply else {
            preconditionFailure("LiveLandTurns: .awaitActionResult answers .input")
        }
        return try result.get()
    }

    /// `LandKeeper.handleClientEvent(…ticket:)`: a tick land queues it for its next tick; a
    /// tickless land returns once its input turn applied it, or throws the handler's error.
    func handleClientEvent(_ event: AnyClientEvent, playerID: PlayerID, clientID: ClientID, sessionID: SessionID, ticket: SenderTicket) async throws {
        try await ensureInitialized()
        let caller = KeeperCaller(playerID: playerID, clientID: clientID, sessionID: sessionID, ticket: ticket)
        guard isTickless else {
            guard let answer = receiveAndQuery(
                .admitClientEvent(event, caller), in: domain
            ) else { throw LandInputRejection.landClosed }
            guard case let .clientEventQueued(result) = answer else {
                preconditionFailure("LiveLandTurns: .admitClientEvent answers .clientEventQueued")
            }
            return try result.get()
        }
        let reply: KeeperReply
        do {
            reply = try await callNoted(.clientEvent(event, caller), cancellation: .ignoresCancel)
        } catch let error as TurnError where error == .closed {
            // A closed intake: as the action's.
            throw LandInputRejection.landClosed
        }
        guard case .done = reply else {
            preconditionFailure("LiveLandTurns: .clientEvent answers .done")
        }
    }

    /// `LandKeeper.submitServerInput(_:)`: the `.serverInput` sender contract (KeeperInput's
    /// `.serverInput`). It waits for the initialization first and answers `.refused(.draining)`
    /// when that failed; a closed intake (`TurnError.closed`) is `.refused(.draining)` too, not a
    /// throw. A tick land takes it in the `.admitServerInput` query, a tickless land in the call.
    func submitServerInput(_ input: any ServerInputPayload) async -> ServerInputOutcome {
        do {
            try await ensureInitialized()
        } catch {
            return .refused(.draining)
        }
        guard isTickless else {
            guard let answer = receiveAndQuery(
                .admitServerInput(input), in: domain
            ) else { return .refused(.draining) }
            guard case let .serverInput(outcome) = answer else {
                preconditionFailure("LiveLandTurns: .admitServerInput answers .serverInput")
            }
            return outcome
        }
        do {
            guard case let .serverInput(outcome) = try await callNoted(.serverInput(input), cancellation: .ignoresCancel) else {
                preconditionFailure("LiveLandTurns: .serverInput answers .serverInput")
            }
            return outcome
        } catch let error as TurnError where error == .closed {
            // A closed intake (the core ended): the keeper's answer on a destroyed land, after
            // the type check its intake runs first (`serverInputIntake`): an undeclared type is
            // `.unknownType` on a draining land too.
            let type = type(of: input)
            guard keeperBehavior.ops.serverInput(declaring: type) != nil else { return .refused(.unknownType) }
            return .refused(.draining)
        } catch {
            // `.serverInput` replies with its outcome and never fails, and `.ignoresCancel` isn't
            // withdrawn: no other refusal reaches here. The keeper's entry never throws.
            return .refused(.draining)
        }
    }

    private nonisolated var isTickless: Bool { keeperBehavior.ops.tick == nil }
}

/// The facade's drain wait on the live owner (plan §15, 4d-4).
extension LiveLandTurns {
    /// `LandKeeper.waitUntilDrained()`: returns at once when no drain started or it finished,
    /// else once the drain ended, the port's `onLandDestroyed` included (`.awaitDrained`).
    /// Non-throwing, as the keeper's: a core that already ended has no drain left to wait for.
    func waitUntilDrained() async {
        _ = try? await callNoted(.awaitDrained, cancellation: .ignoresCancel)
    }

    /// `LandKeeper.stepTickOnce()`: one tick, after the initialization, as the keeper's manual
    /// step (a failed initialization steps nothing, a cancelled caller steps none, as `runTick`'s
    /// first check). The `.tickDue` carries no epoch, so no loop restart drops it. A call: it
    /// returns once the tick ended, as `runTick` does: on a tick land after its record was taken,
    /// on a tickless land after the input drain it started (the core barrier `ticks`, Review r1
    /// on #1063, MF1).
    func stepTickOnce() async {
        guard (try? await ensureInitialized()) != nil else { return }
        guard !Task.isCancelled else { return }
        // The pending fold goes with the tick, taken in its step (`KeeperModel.loopFold`, F6d).
        _ = try? await callNoted(.tickDue(), cancellation: .ignoresCancel)
    }

    /// `LandKeeper.waitForActionJobs()`: returns once every action job registered when it
    /// arrived has left the core's job table (`.awaitActionJobs`). Non-throwing, as the keeper's:
    /// an ended core has no job left to wait for. The keeper's hold
    /// (`LandKeeperHoldPoint.waitForActionJobs`) is taken in the keeper's entry, before it
    /// forwards, so a test's hold reaches the same point on both paths.
    func waitForActionJobs() async {
        _ = try? await callNoted(.awaitActionJobs, cancellation: .ignoresCancel)
    }

    /// `LandKeeper.waitForInFlightWorkForTesting()`: the `.awaitTest(.inFlightWorkIdle)` call,
    /// answered once the core's work in flight is 0 (Review r1 on #1074, MF2). A cancelled
    /// caller is withdrawn and returns (#953 W4).
    func waitForInFlightWorkForTesting() async {
        _ = try? await callNoted(.awaitTest(.inFlightWorkIdle), cancellation: .cancelsCall)
    }

    /// `LandKeeper.waitForInputDrainIdleForTesting()`: the `.awaitTest(.inputDrainIdle)` call,
    /// answered once the core has no input drain scheduled (Review r2 on #1074). A cancelled
    /// caller is withdrawn and returns (#953 W4).
    func waitForInputDrainIdleForTesting() async {
        // Bound first: a deferred-initialization keeper's first entry has an unbound store, which
        // the step's side borrow traps on (Review r3 on #1074), as `waitForWaitCountForTesting`.
        bindOwned()
        _ = try? await callNoted(.awaitTest(.inputDrainIdle), cancellation: .cancelsCall)
    }

    // MARK: The test harness (#1136)

    /// A join that returns without its input being taken (a failed initialization, a refused
    /// send): an attached harness's marks are set here, where the keeper refuses it (#1154 D3).
    func markJoinRefusedBeforeIntake(_ sessionID: SessionID) {
        guard let marks = KeeperHarnessJoinMarks(keeperHolds.harness, session: sessionID) else { return }
        marks.taken()
        marks.replied()
    }

    /// Tests: called at the end of every core step with the sub-models' report (#1382).
    func setSubModelReportHook(_ hook: (@Sendable (KeeperSubModelReport) -> Void)?) {
        store.testHooks.subModelReport = hook
    }

    /// Where the land stands for a harness, read in one segment.
    func standingForHarness() -> KeeperHarnessStanding {
        KeeperHarnessStanding(
            effectsInFlight: pendingWork(.effects), flowRequestsInFlight: core.read { $0.flows.inFlight.count },
            flowRequestsRetiring: core.read { $0.flows.retiring.count }, parkedWorkers: parkedWorkersForTesting, settleWaiters: settleWaitersForTesting)
    }

    /// `LandKeeper.leaveEndWaiterCountForTesting(_:)`: the joins parked on `player`'s leave in
    /// the core's barrier; 0 on an ended core (Review r2 on #1074).
    func leaveEndWaiterCountForTesting(_ player: PlayerID) async -> Int {
        // Bound first: a deferred-initialization keeper's first entry has an unbound store, which
        // the step's side borrow traps on (Review r3 on #1074), as `waitForWaitCountForTesting`.
        bindOwned()
        guard case let .count(n)? = try? await callNoted(.countLeaveEndWaiters(player), cancellation: .ignoresCancel) else { return 0 }
        return n
    }

    /// The keeper's waiter-count test waits (`.awaitTest(.waitCount)`, Review r1 on #1074): returns
    /// once `kind`'s count is at least `count`, or when the core ended, `bound` ran out or the
    /// caller was cancelled. A cancelled or timed-out call is withdrawn from the core's barrier.
    func waitForWaitCountForTesting(_ kind: KeeperWaitCount, atLeast count: Int, within bound: Duration? = nil) async {
        bindOwned()
        await waitForWaitCount(kind, atLeast: count, within: bound)
    }

    /// The wait without the owned binding, for a caller that bound the core already: the keeper's
    /// `stepTicks` (after `startOwned`) and a test core that its harness bound (`stepTicks` on
    /// the core).
    func waitForWaitCount(_ kind: KeeperWaitCount, atLeast count: Int, within bound: Duration?) async {
        let call = Task { _ = try? await self.callNoted(.awaitTest(.waitCount(kind, atLeast: count)), cancellation: .cancelsCall) }
        let timer = bound.map { bound in Task { try? await safeTaskSleep(for: bound); call.cancel() } }
        defer { timer?.cancel() }
        await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() }
    }

    /// The `.awaitTest(.waitCount)` counters (`KeeperWaitCount`): arrivals since the start.
    func waitArrivalsForTesting() -> (initialization: Int, freezes: Int) {
        (store.testHooks.initializationArrivals, store.testHooks.freezeArrivals)
    }

    /// `LandKeeper.transportForTesting`: the core side's attached transport (after the
    /// destruction, its released stand-in).
    func attachedTransportForTesting() -> (any LandKeeperTransport)? { store.withSide { $0.attachedTransport } }

    /// Tests (#1522 §3.4 point 4): the keeper's current attachment, as `keeperAttached` handed it
    /// to the attached port; nil with nothing attached (or the released stand-in). A test port
    /// that doesn't adopt `KeeperAttachedPort` is handed nothing, so its rows present this one.
    func attachmentForTesting() -> KeeperAttachment? {
        guard let port = store.withSide({ $0.attachedTransport }), !(port is ReleasedLandTransport) else { return nil }
        return core.read { KeeperAttachment(ticket: $0.syncBinding.current, provenance: $0.attachmentProvenance) }
    }

    /// `LandKeeper.destroyDeadlineForTesting` (#1446): the `.destroyTimer` key's instant.
    func destroyDeadlineForTesting() -> TurnInstant? {
        core.read { $0.destroyTimerDeadline }
    }

    /// `LandKeeper.destroyTimerFiresForTesting` (#1446): the fires that stepped.
    func destroyTimerFiresForTesting() -> Int {
        core.read { $0.destroyTimerFires }
    }

    /// `LandKeeper.hasTickLoopForTesting` / `hasSyncLoopForTesting`: the loops' schedule.
    func hasLoopsForTesting() -> (tick: Bool, sync: Bool) {
        let loops = loopScheduleForTesting()
        return (loops?.tickInterval != nil, loops?.syncInterval != nil)
    }

    /// `LandKeeper.watchActionSlotForTesting`: a watcher on the core side's slot table, which the
    /// shared model bodies fire when the slot fills or a caller waits on it.
    func watchActionSlotForTesting(_ sequence: Int64, waiter: Bool) -> AsyncStream<Void> {
        bindOwned()
        let key = KeeperSlotWatchKey(waiter: waiter, sequence: sequence)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let already = store.withSide { side in
            waiter
                ? side.actions.slotWaiters[sequence] != nil || side.coreInputReplies.slots.waits[sequence] != nil
                : core.read { $0.actionSlots[sequence]?.result != nil }
        }
        if already {
            continuation.yield()
            continuation.finish()
            return stream
        }
        let id = UUID()
        store.withSide { $0.actions.slotWatchers[key, default: []].append((id: id, continuation: continuation)) }
        continuation.onTermination = { _ in Task { await self.removeSlotWatcherForTesting(key, id: id) } }
        return stream
    }

    private func removeSlotWatcherForTesting(_ key: KeeperSlotWatchKey, id: UUID) {
        store.withSide { side in
            guard var watchers = side.actions.slotWatchers[key], let index = watchers.firstIndex(where: { $0.id == id }) else { return }
            watchers.remove(at: index)
            side.actions.slotWatchers[key] = watchers.isEmpty ? nil : watchers
        }
    }

    /// `LandKeeper.setActionTableAuditForTesting`: the core side's audit flag.
    func setActionTableAuditForTesting(_ enabled: Bool) {
        bindOwned()
        store.withSide { $0.actions.auditOn = enabled }
    }

    /// `LandKeeper.setLateStepOutputAssertsForTesting`: the core side's flag.
    func setLateStepOutputAssertsForTesting(_ asserts: Bool) {
        bindOwned()
        store.withSide { $0.lateStepOutputAssertsForTesting = asserts }
    }

    /// `LandKeeper.setInTurnProbeForTesting`: the core side's probe, which the core's steps fire
    /// ("turn-begin", "turn-end", …). Binds the store first: a probe can be set before start.
    func setInTurnProbeForTesting(_ probe: (@Sendable (String) -> Void)?) {
        bindOwned()
        store.withSide { $0.probe = probe }
    }
}

/// The facade's freeze, debug and stop entries on the live owner (plan §15, 4d-4).
extension LiveLandTurns {
    /// `LandKeeper.debugDrain(generation:timeout:)`: the `.freeze` call, answered with how the
    /// drain ended. A closed intake refuses the call: the land is closing, and the keeper's
    /// closed-first rule answers `.closed` with the land's failure then (`debugDrainClosed`). Not withdrawn by the
    /// caller's cancel: the keeper's drain waiter isn't either.
    func debugDrain(generation: UInt64, timeout: Duration) async -> DebugDrainOutcome {
        do {
            guard case let .frozen(outcome) = try await callNoted(.freeze(generation: generation, timeout: timeout), cancellation: .ignoresCancel) else {
                preconditionFailure("LiveLandTurns: .freeze answers .frozen")
            }
            return outcome
        } catch {
            return .closed(store.drainFlag.failure)
        }
    }

    /// `LandKeeper.debugFreeze(generation:timeout:)`: true when the drain ended `.drained`.
    func debugFreeze(generation: UInt64, timeout: Duration) async -> Bool {
        await debugDrain(generation: generation, timeout: timeout) == .drained
    }

    /// `LandKeeper.debugResume(generation:)`: the `.resume` input (`.control`), which steps now
    /// when no step or batch runs. Synchronous, as the keeper's, so a callback inside a step can
    /// reach it: refused then, nothing sent, as `requestJoinSyncTurn` (4d-1). The keeper doesn't
    /// guard it; no production caller makes it from a step (the adapter awaits it from
    /// `debugResume(freezeToken:)`), so the refusal can't fire for today's adapter.
    func debugResume(generation: UInt64) {
        guard !refusesDuringStep("debugResume") else { return }
        sendNoted(.resume(generation: generation))
    }

    /// `LandKeeper.isDebugFrozen()`. Public and synchronous on the keeper, so a callback inside
    /// a step can reach it, where the core can't be read: it answers then from the copy taken at
    /// the last step's end (`debugMirror`), not the value the running step may have written
    /// (the keeper reads its model live). Not a refusal: a read changes nothing.
    func isDebugFrozen() -> Bool {
        core.isStepping ? store.debugMirror.debugFrozen : core.read { $0.debugFrozen }
    }

    /// `LandKeeper.debugLastCommittedTickId()`; inside a step, as `isDebugFrozen`.
    func debugLastCommittedTickId() -> Int64 {
        core.isStepping ? store.debugMirror.lastCommittedTickId : core.read { $0.lastCommittedTickId }
    }

    /// `LandKeeper.forceShutdown()`: the `.shutdown` call (`.control`). A stop that arrives
    /// during the initialization begins at its end (the barrier's `.stopAfterInitialization`), as the
    /// keeper's `forceShutdown` awaits `ensureInitialized` first; concurrent stops join one
    /// drain. Non-throwing, as the keeper's.
    func forceShutdown() async {
        // The keeper waits through `SingleFlight.value`: a cancelled caller stops waiting while
        // the shared stop goes on (Review r3 on #1063). The call runs in a task of its own,
        // `.ignoresCancel`, so the stop is sent and runs whatever its caller does; a cancelled
        // caller leaves only its wait, before or after the end.
        let call = Task { () async throws -> Void in _ = try await self.callNoted(.shutdown, cancellation: .ignoresCancel) }
        // "force-shutdown-joined" here means the caller is about to wait on its stop: the
        // `.shutdown` task exists but may not have submitted yet (Review r2 on #1074). On the
        // actor it fires later, after `ensureInitialized` and the caller's join of the stop's
        // flight. A case that needs the stop submitted waits for a later signal.
        store.withSide { $0.probe?("force-shutdown-joined") }
        _ = try? await SingleFlight<Int, Void>.value(of: call)
        if let hooks { await hooks.hold(.forceShutdownReturn) }
        // The keeper's hold too, so a test's `installHolds` reaches the same point on both paths
        // (Review r1 on #1074).
        await keeperHolds.holds.at(.forceShutdownReturn)
    }
}

/// The facade's reads of the state and the players (#700 K2-2 4d-5 step 3b, B1).
extension LiveLandTurns {
    /// An entry session's fields (`entrySession(for:)`), Sendable: its client, its last session and its generation.
    struct EntrySession: Sendable {
        let clientID: ClientID?
        let sessionID: SessionID?
        /// Identifies this entry even if the player rejoins with the same client and session IDs.
        let generation: Epoch
    }

    /// `LandKeeper.currentState()`. Refused during a step (4d-5 plan, P-state): the core can't be
    /// read while a step holds it, where the keeper's own read traps. The refusal fails the land
    /// (`keeperReentry`) and answers nil, which the facade turns into an empty `State()` that no
    /// caller can mistake for the land's. When the call returns, the land's gate is closed, so no later input is admitted;
    /// the failure itself is applied once the step that made the call returns (Review r1 on
    /// #1074).
    func currentState() -> (any StateNodeProtocol)? {
        guard !refusesDuringStep("currentState") else { return nil }
        return core.read { $0.state }
    }

    /// `LandKeeper.currentStateLocated()`: the state, its read position and whether the sync
    /// stream is recorded, from one read. Refused during a step, as `currentState()`: no state
    /// (the facade's empty one) at the position of the last step's end, unrecorded.
    func currentStateLocated() -> (state: (any StateNodeProtocol)?, position: SyncReadPosition, recordsSyncStream: Bool) {
        guard !refusesDuringStep("currentStateLocated") else {
            return (nil, SyncReadPosition(observedTickId: store.debugMirror.lastCommittedTickId, sequence: 0, afterPass: nil), false)
        }
        let records = recordsSyncStream()
        let position = store.withSide { side in core.read { $0.syncReadPosition(keeperBehavior, side) } }
        return (core.read { $0.state }, position, records)
    }

    /// `LandKeeper.recordsSyncStream`: a live land with a recorder whose attached transport syncs
    /// in turn (the core's stored binding).
    func recordsSyncStream() -> Bool {
        keeperBehavior.config.mode == .live && keeperBehavior.reevaluationRecorder != nil && isUsingInTurnSync()
    }

    /// `LandKeeper.isUsingInTurnSync()`: the core's stored binding for its attached transport.
    /// A read: during a step (the adapter asks while recording a clear) it answers the binding as
    /// of the last step's end, as the debug reads do, since the step holds the side.
    func isUsingInTurnSync() -> Bool {
        core.isStepping ? store.debugMirror.syncsInTurn : store.withSide { $0.syncsInTurn(keeperBehavior) }
    }

    /// `LandKeeper.submitSyncStream(_:outsideTurn:)`: the `.syncStreamDraft` input, which steps
    /// now when no step or batch runs. The adapter submits only outside a turn (a standalone
    /// initial sync's entries, a disconnect's clear); an in-turn phase returns its drafts with
    /// its output. Refused during a step, as the keeper's (`bodyDepth`, `noteReentry`).
    func submitSyncStream(_ drafts: [SyncStreamDraft], outsideTurn: Bool) {
        guard !refusesDuringStep("submitSyncStream") else { return }
        sendNoted(.syncStreamDraft(drafts, outsideTurn: outsideTurn))
    }

    /// `LandKeeper.playerCount()`. During a step, the count at the last step's end is not kept,
    /// so the read is refused as `currentState()` and answers 0.
    func playerCount() -> Int {
        guard !refusesDuringStep("playerCount") else { return 0 }
        return core.read { $0.players.count }
    }

    /// `LandKeeper.entrySession(for:)`. Refused during a step, as `playerCount()`: nil.
    func entrySession(for playerID: PlayerID) -> EntrySession? {
        guard !refusesDuringStep("entrySession") else { return nil }
        return core.read { $0.players[playerID].map { EntrySession(clientID: $0.clientID, sessionID: $0.lastSessionID, generation: $0.generation) } }
    }

    /// `LandKeeper.waitForRequestedSyncTurnsForTesting(atMost:)`: the `.awaitTest(.requestedSyncWork)`
    /// call. A cancelled caller returns, as the keeper's waiter does: the core's barrier
    /// withdraws it, whether it was cancelled before its wait (the wait is refused) or while
    /// parked, and leaves no entry (Review r2 and r3 on #1063: a pre-check here was equivalent).
    func waitForRequestedSyncWorkForTesting(atMost count: Int) async {
        _ = try? await callNoted(.awaitTest(.requestedSyncWork(atMost: count)), cancellation: .cancelsCall)
    }

    /// `LandKeeper.hasRequestedSyncWorkForTesting`: the core's count, read between steps.
    func hasRequestedSyncWorkForTesting() -> Bool {
        core.read { $0.requestedSyncWork > 0 }
    }

    /// `LandKeeper.serverInputCapRejections` and `stateHashUnavailableCount`: the model's
    /// counters. Refused during a step, they answer 0.
    func serverInputCapRejections() -> Int {
        guard !refusesDuringStep("serverInputCapRejections") else { return 0 }
        return core.read { $0.serverInputCapRejections }
    }

    /// Tests (the differential's twin, K2-3): a copy of this core's model and the side fields a
    /// twin takes from its source, between steps only.
    func twinSourceForTesting() -> KeeperTwinSource {
        precondition(!refusesDuringStep("twinSourceForTesting"), "twinSourceForTesting: read from inside a step")
        bindOwned()
        return store.withSide { side in
            core.read { model in
                KeeperTwinSource(
                    model: copy model, hasTransport: side.attachedTransport != nil, playerServices: side.playerServices,
                    holdPoints: side.holdPoints, auditOn: side.actions.auditOn
                )
            }
        }
    }

    /// A test read of the model and the side together (`actionTableViolationsForTesting`,
    /// `playerServiceGenerationsForTesting`), between steps only.
    func modelAndSideForTesting<R>(_ name: String, _ body: (borrowing KeeperModel, borrowing KeeperTurnSide) -> R) -> R {
        precondition(!refusesDuringStep(name), "\(name): read from inside a step")
        bindOwned()
        return store.withSide { side in core.read { body($0, side) } }
    }

    /// `LandKeeper.foldedSyncs`, `supersededSenderRejections` and the model's other plain
    /// counters (4d-5 PR C): one read of the core's model. Refused during a step, it answers
    /// `refused`, as the other counters answer 0.
    func modelCounter<R>(_ name: String, refused: R, _ body: (borrowing KeeperModel) -> R) -> R {
        guard !refusesDuringStep(name) else { return refused }
        return core.read(body)
    }

    /// `LandKeeper.transportCallsAfterDestruction`: the calls the core's released stand-in
    /// dropped (#346). Read from the store's box, with no borrow, so a read during a step (a
    /// port's callback) answers and fails nothing, as the keeper's read (Review r1 on #1063).
    func transportCallsAfterDestruction() -> Int {
        store.releasedStandIn.transport?.dropped ?? 0
    }

    func stateHashUnavailableCount() -> Int {
        guard !refusesDuringStep("stateHashUnavailableCount") else { return 0 }
        return core.read { $0.stateHashUnavailableTotal }
    }
}

/// The core path's synchronous forward (#700 K2-2 4d-5 step 3a): a keeper entry with a facade
/// twin runs it on its core, started, on the executor the keeper and the core share (the
/// keeper's `TurnDomain`), so no hop is needed. The async entries forward with `await`.
extension LandKeeper {
    nonisolated func forwardSync<R: Sendable>(to live: LiveLandTurns, _ body: @Sendable (isolated LiveLandTurns) -> R) -> R {
        live.assumeIsolated { live in
            // The synchronous forwards (setTransport, the reads, the sync queries) don't
            // initialize on the actor path, so they bind only (Review MF1 on #1037).
            live.bindOwned()
            return body(live)
        }
    }
}
