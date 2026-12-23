import Foundation
import SwiftStateTree
import SwiftStateTurns

/// The adapter's sessions as model state (#546 B3-1c PR 1, plan
/// `Notes/plans/2026-12-18-b3-1c-pr1-model-move.md` §1.1): membership as the one copy, which
/// `MembershipCoordinator` held on the actor before. Its mutating functions are the model
/// functions the plan names; a step calls them, and actor code reaches them only through a
/// `sessions` query (§2.1). Reads between steps go through `core.read`.
///
/// The authentication a connect carried stays on the host (§1.1): no decision reads it.
@PlainData
package struct AdapterSessions: Sendable {
    /// Each bound session's player. Iterated (the joined set, the reconcile), so sorted.
    package var players: SortedMap<SessionID, PlayerID> = SortedMap()
    /// Each player's bound sessions: `players` inverted, kept with it, for `sessionIDs(for:)`.
    package var sessionsByPlayer: SortedMap<PlayerID, SortedSet<SessionID>> = SortedMap()
    /// Each connected session's client. Iterated (the connected set), so sorted.
    package var clients: SortedMap<SessionID, ClientID> = SortedMap()
    /// The keeper membership each bound session was admitted under (#1055): written by every
    /// `registerPlayer`, removed with the binding. A bound session always has one. Key-only.
    package var admittedTickets: [SessionID: SenderTicket] = [:]
    /// Membership versions (stale-operation prevention). Key-only.
    package var versionByPlayer: [PlayerID: UInt64] = [:]
    package var versionBySession: [SessionID: UInt64] = [:]
    /// Incremented on every join, leave or session removal (any membership change). Not
    /// `AdapterMachine.membershipEpoch`, the teardown epoch (plan #1698 §1).
    package var membershipChangeCount: UInt64 = 0
    /// Player slots. Key-only: allocation probes by key.
    package var slotToPlayer: [Int32: PlayerID] = [:]
    package var playerToSlot: [PlayerID: Int32] = [:]

    // MARK: Session ends (plan §1.2; moved in commit 4a)

    /// Transport connection generation per session, stamped on every frame so the transport
    /// drops frames for an ended connection. Key-only.
    var connectionGenerations: [SessionID: UInt64] = [:]
    /// Sessions that ended: frames for them are dropped before the writer, unstamped ones too.
    var ended: EndedSessionSet = EndedSessionSet()
    /// Each session's life: an in-turn join's and a session's tickets.
    var tickets: GenerationTable<SessionLifeKey> = GenerationTable()
    /// Sessions whose inbound drain was closed (an overflow or a server close).
    var inboundClosed: Set<SessionID> = []

    // MARK: Join records (plan §1.2; moved in commit 4b)

    /// The router join attempt each member session joined with (#97, #548): an older attempt
    /// of the player is refused at the keeper's intake. Key-only.
    var memberJoinAttempts: [SessionID: UInt64] = [:]
    /// Each join start's plain part, by the start's key; the rest is the adapter's
    /// `joinStartHosts` under the same key. Iterated only to count started records.
    var joinStarts: [UInt64: JoinStartProjection] = [:]
    /// The router's answer still owed for a routed attempt whose flip waiter exists (#546 B3-3d
    /// §R6.2, #1451), by session: the owing attempt's start key, which stands for its
    /// `JoinAttemptEnd` (plan §1.2, P3). Taken once, by whichever owner ends the attempt first.
    var routerAnswerOwed: [SessionID: UInt64] = [:]
    /// Each session's join attempt in flight, its plain part (plan §1.2); the rest is the
    /// adapter's `joinAttemptHosts` under the attempt's start key. Iterated only by `contains`.
    var joinAttempts: [SessionID: JoinAttemptProjection] = [:]
    /// The in-turn joins between their admission and their flip, their plain part; the held
    /// frames and the attempt end are the adapter's `joiningHosts`, checked against the ticket.
    /// Iterated with order-sensitive results (a sync plan's held frames can throw, the consume's
    /// `first(where:)`), so sorted.
    var joining: SortedMap<SessionID, JoiningDecision> = SortedMap()
    /// The attempts' records in mail mode (#546 cut 1, A1): empty on a calls-mode land.
    package var attempts: AdapterAttempts = AdapterAttempts()
    /// Mail mode: the attempts an end named before their admission arrived (O3), by session. The one
    /// reader of each is its own admission, which is on its way and takes it. At most one per session
    /// while a session ID belongs to one connection (#652). Key-only.
    package var endedBeforeAdmission: [SessionID: Set<UInt64>] = [:]
    /// The land's membership channel is mail (O1): set once, before the core's first step.
    package var mailMembership: Bool = false

    package init() {}
}

/// A join start's plain part (plan §1.2): what the start's checks read.
@PlainData
package struct JoinStartProjection: Sendable {
    let sessionID: SessionID
    let clientID: ClientID
    let connectionGeneration: UInt64?
    let joinAttempt: UInt64?
    var priorMemberAttempt: UInt64?
    var started: Bool = false
}

/// A join attempt's plain part (plan §1.2): every field a decision reads.
@PlainData
package struct JoinAttemptProjection: Sendable {
    @PlainData
    package enum State: Equatable, Sendable {
        case started
        case admitted(Epoch)
    }
    let attempt: UInt64?
    let connectionGeneration: UInt64?
    let requestedPlayer: PlayerID
    /// The attempt's start key: its host part's key, and its `JoinAttemptEnd`'s stand-in.
    let startKey: UInt64
    var state: State = .started
    /// The attempt's connection left (its disconnect ran).
    var left: Bool = false
    /// The attempt's connection was closed by the server.
    var closed: Bool = false
    /// The keeper's admission found that the mapped connection had ended, and refused (mail mode:
    /// J's reply reads it here; in calls mode the answer reads the transport itself).
    var admissionFoundConnectionEnded: Bool = false
    /// The inner nil denotes a ledgerless direct join.
    var startGeneration: UInt64?? = nil
    var startConnectionGeneration: UInt64? { startGeneration ?? nil }
    /// The keeper's in-step admission bound the session (`bindAdmissionInStep`).
    var boundInStep: Bool = false
    var clearedEndedMark: Bool = false
    var replacedConnectionGeneration: UInt64? = nil
    var flippedSlot: Int32? = nil

    var isLive: Bool { !left && !closed }
    func names(_ playerID: PlayerID) -> Bool { requestedPlayer == playerID }

    /// A close or leave of the attempt's connection: by ID (`generation` nil), or only when the
    /// attempt is that connection's.
    func matches(_ generation: UInt64?) -> Bool {
        generation == nil || connectionGeneration == nil || connectionGeneration == generation
    }
}

/// A retirement's guard on a session's end: the player and the keeper entry it retires.
@PlainData
package struct EntryGuard: Sendable, Equatable {
    let player: PlayerID
    let generation: Epoch
}

/// What a final frame's step decided (Review SHOULD-4 on #546 B3-1c PR 1).
@PlainData
package struct FinalFrameFacts: Sendable {
    /// The generation the frame and the close carry.
    let generation: UInt64?
    /// The session had ended before: no frame, only a close behind the queued frames.
    let wasEnded: Bool
    /// A started attempt the close cancels (its host handle).
    let cancelKey: UInt64?
    /// Frames the session's inbound queue held, when the step ended it too.
    var inboundDropped: Int = 0
}

/// What a close's end of one session decided (#546 B3-1c PR 1 commit 4d): the land failure's
/// closes and a lag close, each one step.
@PlainData
package struct CloseEndFacts: Sendable {
    let session: SessionID
    /// The generation the close carries.
    let generation: UInt64?
    /// A started attempt the close cancels (its host handle).
    let cancelKey: UInt64?
    /// The router answer the close ended, owed under this start key; no frame goes.
    let owedKey: UInt64?
    /// Frames its inbound queue still held.
    var inboundDropped: Int = 0
}

/// A failed land's closes, decided in one step and owed as one command (#1312 M3 step 2).
@PlainData
package struct LandFailureClosePlan: Sendable, Equatable {
    @PlainData
    package struct Close: Sendable, Equatable {
        let session: SessionID
        /// The generation the close carries, read in the deciding step.
        let generation: UInt64?
    }

    /// Unique per plan (`AdapterMachine.landFailureCloses`): the caller finds its task by it.
    let ticket: UInt64
    /// In session order.
    let closes: [Close]
}

/// A final frame's kind and close, as plain data for the model's query and owed command
/// (`WebSocketFrameKind` and `SessionClose` are public types, kept out of the PlainData
/// conformance).
@PlainData
package struct FinalCloseSpec: Sendable, Equatable {
    let binary: Bool
    let code: UInt16
    let reason: String
    let closeGrace: Duration?

    init(kind: WebSocketFrameKind, close: SessionClose) {
        binary = kind == .binary
        code = close.code
        reason = close.reason
        closeGrace = close.closeGrace
    }

    var kind: WebSocketFrameKind { binary ? .binary : .text }
    var close: SessionClose { SessionClose(code: code, reason: reason, closeGrace: closeGrace) }
}

/// An in-turn join's plain part between its admission and its flip.
@PlainData
package struct InTurnJoinDecision: Sendable {
    let joinSequence: Int64?
    let order: UInt64
    let joinResponse: Data
    var consumed: Bool
    var transportRegistered: Bool = false
    var failed: Bool = false
    var ownLeaveReturned: Bool = false

    var isReadyToFlip: Bool { consumed && transportRegistered && !failed }
    var isAwaitingJoinSync: Bool { isReadyToFlip }
}

@PlainData
package struct JoiningDecision: Sendable {
    let playerID: PlayerID
    let playerSlot: Int32
    let ticket: SessionTicket
    var inTurn: InTurnJoinDecision
}

/// Which connection a disconnect or a close names, for the join attempt it ends (nil: by ID).
@PlainData
package struct AttemptMark: Sendable {
    let generation: UInt64?
}

/// One site's write to `AdapterSessions` (#546 B3-1c PR 1). Commit 4a: the session-end group.
package enum SessionsWrite: Sendable {
    case markEnded(SessionID)
    case forgetMemberAttempt(SessionID)
    case recordJoinStart(UInt64, JoinStartProjection)
    case dropJoinStart(UInt64)
    /// Answers `.owedKey` with the start key it replaced (nil when none or the same).
    case oweRouterAnswer(SessionID, startKey: UInt64)
    /// A failed join's abandon, after its unbind: the record goes, the owed answer is taken by
    /// `owedKey` (`.took`), and the ticket ends.
    case abandonJoin(SessionID, ticket: SessionTicket, owedKey: UInt64?)
    /// Takes the session's owed answer when the attempt `startKey` owes it: `.took`.
    case takeRouterAnswer(SessionID, startKey: UInt64)
    /// A close's end of the session, with no frame: the owed answer goes (`.owedKey`), the
    /// tombstone is written, and the inbound side too when `closesInbound`.
    case endWithoutAnswer(SessionID, closesInbound: Bool, closingAttempt: AttemptMark?)
    /// A final frame's close: takes the owed answer when `startKey` is given (none taken: nothing
    /// else happens, `.took(false)`), then marks the attempt closed.
    /// A final frame and close, the site's one query and first statement (Review SHOULD-4):
    /// the older-connection checks, the close generation, the owed answer's take (when
    /// `owedBy` names an attempt; a key of nil there is a failed take), the attempt's close mark,
    /// and the ended mark. `.finalFrame(nil)`: nothing to send or close.
    case finalFrame(SessionID, generation: UInt64?, owedBy: UInt64??)
    /// The start act's record, with its member attempt (one query at the act's end).
    case recordJoinAttempt(SessionID, JoinAttemptProjection, memberAttempt: UInt64?)
    /// The attempt's decision removed it: `.attempt` with what it held.
    case dropJoinAttempt(SessionID)
    /// The keeper's admission, `.took(false)` when it is refused. In this order: in mail mode, the
    /// attempt's end is out already, and the end answers; the connection has ended, noted for the
    /// answer; else admitted. Calls mode asks both before the step, which then only admits.
    case admitJoinAttempt(SessionID, Epoch, connectionEnded: Bool = false)
    /// Mail mode: a routed admission's first step, `.took(false)` when an end came before it.
    case admissionArrived(SessionID, attempt: UInt64)
    /// Mail mode: the router removed a session whose admission hasn't arrived.
    case endBeforeAdmission(SessionID, attempt: UInt64)
    case noteFlippedSlot(SessionID, Int32)
    case recordJoining(SessionID, JoiningDecision)
    case dropJoining(SessionID)
    /// The waiter failed with `reason` (nil: nobody to answer); mail mode records it on the attempt.
    case markJoinFailed(SessionID, AttemptAdmissionFailure?)
    /// A host fail of a join (#546 B3-1c PR 1 commit 4d: a flip timeout, an inbound
    /// overflow): the failed mark only while the session's join still holds `ticket`, checked
    /// in the step. `.took`: marked.
    case failJoin(SessionID, ticket: SessionTicket, reason: AttemptAdmissionFailure? = nil)
    case markJoinsFailed([SessionID], AttemptAdmissionFailure)
    /// The join whose input `sequence` the keeper consumed.
    case markJoinConsumed(sequence: Int64)
    /// The join end registered the session: only while `ticket`'s join is still joining (`.took`).
    case markJoinRegistered(SessionID, ticket: SessionTicket)
    /// The keeper's leave of a failed join's own entry returned.
    case markOwnLeaveReturned(SessionID, entry: Epoch)
    /// The flip commit found the owed answer taken by another owner: the join fails.
    case failFlip(SessionID)
    /// The flip commit's flip: the join leaves `joining` (`.joining` with what it held).
    case flip(SessionID)
    case closeInbound(SessionID)
    case endAllTickets
    case issueTicket(SessionID)
    /// An admission bound in the keeper's step: the tombstone goes, `generation` (when known)
    /// replaces the session's; answers what it replaced, for `undoBind`.
    case bindInStep(SessionID, generation: UInt64?, client: ClientID?)
    case undoBind(SessionID, written: UInt64?, replaced: UInt64?, clearedEndedMark: Bool)
    case resetEnded(capacity: Int)
    // Membership (commit 4c).
    case connectClient(SessionID, ClientID)
    /// `.stamp`.
    case registerPlayer(SessionID, PlayerID, ticket: SenderTicket)
    /// `.slot`.
    case allocatePlayerSlot(accountKey: String, PlayerID)
    /// Releases the player's slot when no session of the player is bound and no live attempt
    /// other than `ending`'s names the player.
    case releaseSlotIfUnused(PlayerID, endingAttemptOf: SessionID?)
}

package enum SessionsAnswer: Sendable {
    case done
    case ticket(SessionTicket)
    case bound(replaced: UInt64?, clearedEndedMark: Bool)
    case took(Bool)
    /// The start key of the owed answer a write removed, nil when none was owed.
    case owedKey(UInt64?)
    case attempt(JoinAttemptProjection?)
    case joining(JoiningDecision?)
    case finalFrame(FinalFrameFacts?)
    case stamp(MembershipStamp)
    case slot(Int32)
}

extension AdapterSessions {
    mutating func finalFrame(_ s: SessionID, generation given: UInt64?, owedBy: UInt64??) -> FinalFrameFacts? {
        if let given, let current = connectionGenerations[s], current != given { return nil }
        if let given, connectionGenerations[s] == nil, let record = joinAttempts[s], let own = record.connectionGeneration,
           record.isLive ? given != own : given < own { return nil }
        if let owedBy {
            guard let key = owedBy, takeOwed(s, key) else { return nil }
        }
        let generation = given ?? connectionGenerations[s] ?? joinAttempts[s].flatMap { $0.isLive ? $0.connectionGeneration : nil }
        var cancelKey: UInt64?
        if let record = joinAttempts[s], !record.closed, record.state == .started {
            if generation == nil || record.connectionGeneration == nil || record.connectionGeneration == generation {
                cancelKey = record.startKey
            }
        }
        closeAttempt(s, AttemptMark(generation: generation))
        let wasEnded = ended.contains(s)
        if !wasEnded { ended.insert(s) }
        return FinalFrameFacts(generation: generation, wasEnded: wasEnded, cancelKey: cancelKey)
    }

    /// A close's end of `s` with no answer (#546 B3-3d §R6.2): its close generation and the
    /// started attempt it cancels, read before the attempt's close mark, then the ended and
    /// inbound-closed marks and the owed answer's end.
    mutating func closeEnd(_ s: SessionID) -> CloseEndFacts {
        let generation = connectionGenerations[s] ?? joinAttempts[s].flatMap { $0.isLive ? $0.connectionGeneration : nil }
        var cancelKey: UInt64?
        if let record = joinAttempts[s], !record.closed, record.state == .started {
            if generation == nil || record.connectionGeneration == nil || record.connectionGeneration == generation {
                cancelKey = record.startKey
            }
        }
        guard case .owedKey(let owed) = apply(.endWithoutAnswer(s, closesInbound: true, closingAttempt: AttemptMark(generation: generation))) else {
            preconditionFailure("endWithoutAnswer answers .owedKey")
        }
        return CloseEndFacts(session: s, generation: generation, cancelKey: cancelKey, owedKey: owed)
    }

    /// In mail mode, the land's end for the attempts, in the step that ends the land for the
    /// adapter: an abandoned land's keeper hangs, so no reply will come to answer them. Nothing on
    /// a calls-mode land, and nothing the second time. The session's own record of each attempt goes
    /// with the ledger's: from here a late insert finds no attempt to admit. A join admitted and not
    /// flipped is marked failed here, so nothing flips it after its answer.
    ///
    /// `failed`: the land failed, rather than ended (#1775): such a join is answered with the
    /// failure's close, whether or not its waiter had failed before.
    mutating func endAttemptsForLand(failed: Bool) -> AttemptCommands {
        guard mailMembership, !attempts.hasLandEnded else { return AttemptCommands() }
        endedBeforeAdmission.removeAll()
        var flipped: [UInt64: AttemptSuccess] = [:]
        var failedFlips: [FailedFlip] = []
        var failedAdmissions: [UInt64: Bool] = [:]
        for session in joinAttempts.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let attempt = joinAttempts.removeValue(forKey: session) else { continue }
            _ = apply(.releaseSlotIfUnused(attempt.requestedPlayer, endingAttemptOf: nil))
            guard case .admitted(let generation) = attempt.state else { continue }
            guard let slot = attempt.flippedSlot else {
                if failed { failedAdmissions[attempt.startKey] = attempt.closed }
                guard let join = joining[session], !join.inTurn.failed else { continue }
                joining[session]?.inTurn.failed = true
                failedFlips.append(FailedFlip(session: session, ticket: join.ticket))
                continue
            }
            flipped[attempt.startKey] = AttemptSuccess(entry: generation, player: attempt.requestedPlayer, slot: slot, requestSync: false)
        }
        return AttemptCommands(effects: attempts.landEnded(flipped: flipped, failedAdmissions: failed ? failedAdmissions : nil), failedFlips: failedFlips)
    }

    /// The keeper's reply to one of a mail-mode attempt's messages (A3, A4): the ledger decides
    /// the answer, from flags read here, and J's reply also makes the session's writes that
    /// `decideJoinAnswer` makes in calls mode.
    ///
    /// It doesn't ask whether the connection has ended meanwhile (the maintainer, 2026-12-23): a join
    /// answered then is bound like any other, and its disconnect, which always arrives, ends the member.
    ///
    /// An admission that isn't bound is undone in this step (`AttemptUndo`, carried out by the
    /// machine), and an end posted here goes with it: whoever posts an end unbinds the session from
    /// that entry in the same step. So the keeper's notice that the entry went, or a later listing,
    /// finds no session of it to close, in whatever order they come.
    mutating func attemptReplied(_ token: UInt64, _ reply: KeeperAttemptReply)
        -> (commands: AttemptCommands, attempt: (session: SessionID, plain: JoinAttemptProjection)?, undo: AttemptUndo) {
        // Another attempt's record, or none: its writes were made when it ended.
        guard let use = attempts.use(of: token), use.conversation == .join,
              let attempt = joinAttempts[use.sessionID], attempt.startKey == use.startKey else {
            return (AttemptCommands(effects: attempts.replied(token, reply)), nil, .none)
        }
        let session = use.sessionID
        let closed = attempt.closed || attempt.admissionFoundConnectionEnded
        var flags = AttemptAnswerFlags(ticketCurrent: admissionIsCurrent(session, attempt), closed: closed,
                                       left: attempt.left, flipped: attempt.flippedSlot != nil)
        flags.slot = attempt.flippedSlot ?? joining[session]?.playerSlot ?? 0
        flags.stillJoining = attempt.flippedSlot == nil && joining[session] != nil
        if case .admitted = attempt.state { flags.admittedHere = true }
        let commands = AttemptCommands(effects: attempts.replied(token, reply, flags: flags))
        if commands.effects.contains(where: { if case .bound = $0 { true } else { false } }) {
            // Registered: ready to flip once its OnJoin is consumed. One still joining asks for the
            // sync turn that flips it.
            if flags.stillJoining { joining[session]?.inTurn.transportRegistered = true }
            return (commands, (session, attempt), .none)
        }
        guard case .admitted(let generation) = attempt.state else {
            // The router's attempt number stays while the session, whose connection left, still has
            // an older admission.
            if attempt.isLive || (joining[session] == nil && players[session] == nil) { memberJoinAttempts.removeValue(forKey: session) }
            return (commands, (session, attempt), .none)
        }
        // Flipped, and then the land failed: the client is told its success, and the session stays for
        // the failure's close to find.
        if flags.flipped, case .join(.failedAfterAdmission) = reply { return (commands, (session, attempt), .none) }
        memberJoinAttempts.removeValue(forKey: session)
        // By the attempt's own record, not by the reply's name: a keeper that lost the admission's
        // answer (a re-entry) replies as if it hadn't admitted the session.
        guard admittedTickets[session] == .entry(generation) else { return (commands, (session, attempt), .none) }
        if flags.ticketCurrent, closed {
            let hasReason = attempt.flippedSlot != nil || attempts.failureWas(told: commands.effects, startKey: attempt.startKey)
            return (commands, (session, attempt), .wholeSession(answeredByClose: attempt.closed && !hasReason))
        }
        return (commands, (session, attempt), .unbind)
    }

    /// The session's membership as it is now, for the counts of what its unbind drops (K2).
    func membershipFacts(_ s: SessionID) -> SessionEndFacts {
        let player = players[s]
        return SessionEndFacts(player: player, closeGeneration: nil, clientID: clients[s], sessionVersion: versionBySession[s],
                               playerVersion: player.flatMap { versionByPlayer[$0] }, memberEntry: nil, attemptInFlight: false,
                               startedAttemptKey: nil, joining: joining[s], owedKey: nil)
    }

    /// The undo of an admission whose connection stays: the session is joined to nothing, and can
    /// join again. The connection generation and the ended mark go back to what the admission
    /// found (`undoBindInStep`'s writes). The router's owed answer stays: it has its own final frame
    /// to send.
    mutating func unbindAdmission(_ s: SessionID, _ attempt: JoinAttemptProjection) {
        let ticket = joining[s]?.ticket ?? tickets.ticket(for: SessionLifeKey(s))
        removeJoinedPlayer(s)
        joining.removeValue(forKey: s)
        if let ticket { _ = tickets.end(ticket) }
        guard attempt.boundInStep else { return }
        _ = apply(.undoBind(s, written: attempt.startGeneration ?? attempt.connectionGeneration,
                            replaced: attempt.replacedConnectionGeneration, clearedEndedMark: attempt.clearedEndedMark))
    }

    /// The start key of the session's attempt that has no reply yet and was admitted under `entry`.
    func admittedAttempt(_ s: SessionID, under entry: Epoch) -> UInt64? {
        joinAttempts[s].flatMap { $0.state == .admitted(entry) ? $0.startKey : nil }
    }

    /// A routed admission arrived, `admitJoin`'s first step in mail mode (O3): false when an end
    /// already named `attempt`, whose mark this takes.
    mutating func admissionArrived(_ s: SessionID, _ attempt: UInt64) -> Bool {
        guard endedBeforeAdmission[s]?.remove(attempt) != nil else { return true }
        if endedBeforeAdmission[s]?.isEmpty == true { endedBeforeAdmission.removeValue(forKey: s) }
        return false
    }

    /// An end of `attempt`, whose admission is on its way and hasn't arrived (O3): it is refused when
    /// it does. An ended land refuses it anyway.
    mutating func endBeforeAdmission(_ s: SessionID, _ attempt: UInt64) {
        guard !attempts.hasLandEnded else { return }
        endedBeforeAdmission[s, default: []].insert(attempt)
    }

    /// T (§R6.3): the session's binding is still this admission's ticket, flipped or joining.
    private func admissionIsCurrent(_ s: SessionID, _ attempt: JoinAttemptProjection) -> Bool {
        guard case .admitted(let generation) = attempt.state, admittedTickets[s] == .entry(generation) else { return false }
        if attempt.flippedSlot != nil { return tickets.ticket(for: SessionLifeKey(s)) != nil }
        return joining[s].map { tickets.resolve($0.ticket) != nil } ?? false
    }

    /// In mail mode, why the flip waiter of `s`'s admitted join failed, on its attempt's record, in
    /// the step that fails it: J's reply finds it there. Nil `reason`: nobody is left to answer (a
    /// disconnect). Nothing once the join flipped (it left `joining`), and nothing for an attempt
    /// not admitted yet: a rejoin's record isn't told the failure of the admission it replaces.
    ///
    /// Every write that fails a waiter calls this. A newer admission of the same session, which
    /// resolves the older waiter (`startJoinWaiter`), needs none: a start is refused while the
    /// session's earlier attempt has no answer to J (`validateStart`), so none is waiting.
    private mutating func noteAdmissionFailed(_ s: SessionID, _ reason: AttemptAdmissionFailure?) {
        guard mailMembership, let reason, joining[s] != nil, let attempt = joinAttempts[s], case .admitted = attempt.state else { return }
        attempts.admissionFailed(s, startKey: attempt.startKey, reason)
    }

    /// The ledger worker has finished. From this point through apply only plain inputs
    /// and session state participate in the decision.
    func validateStart(_ reads: StartReads) -> FlowVerdict<JoinStartProjection> {
        let item = reads.item
        let session = item.session
        guard !reads.attemptEnded, let key = item.key, let start = joinStarts[key],
              let player = item.playerID else { return .refuse(JoinStartRefusal.stale) }
        // The attempts ended with the land while this start waited (a failed land's end keeps a
        // start's place on its lane): no record can begin, and the caller is told what a start
        // refused before its lanes is told (`JoinError.landShuttingDown`).
        if attempts.hasLandEnded { return .refuse(JoinError.landShuttingDown) }
        let direct = start.joinAttempt == nil && item.generation == nil
        if reads.connectionLive == false || (direct && ended.contains(session)) {
            return .refuse(JoinStartRefusal.unmapped)
        }
        if let generation = item.generation, let known = connectionGenerations[session],
           known != generation, players[session] != nil { return .refuse(JoinStartRefusal.stale) }
        if let attempt = start.joinAttempt, staleJoinAttempt(attempt, session: session, player: player) {
            return .refuse(JoinStartRefusal.stale)
        }
        // Both records of an attempt in flight: the ledger makes one only for a session with none
        // unanswered, so a start it would refuse is refused here.
        guard joinAttempts[session] == nil, !attempts.hasUnansweredJoin(session) else { return .refuse(JoinStartRefusal.stale) }
        if let bound = players[session], bound != player {
            return .refuse(JoinStartRefusal.alreadyJoined(bound: bound))
        }
        let started = joinStarts.values.count { $0.started } // unordered: count-contains
        guard started < LandTurnCoreLimits.queueLimit else { return .refuse(JoinStartRefusal.queueFull) }
        return .accept(start)
    }

    mutating func startJoin(_ reads: StartReads, start: JoinStartProjection) -> StartJoin {
        let item = reads.item
        guard let key = item.key, let player = item.playerID else {
            preconditionFailure("validated start lost its key or player")
        }
        let session = item.session
        var started = start
        started.started = true
        started.priorMemberAttempt = memberJoinAttempts[session]
        joinStarts[key] = started
        var attempt = JoinAttemptProjection(
            attempt: start.joinAttempt, connectionGeneration: item.generation, requestedPlayer: player, startKey: key
        )
        attempt.startGeneration = .some(reads.startGeneration)
        joinAttempts[session] = attempt
        if let number = start.joinAttempt { memberJoinAttempts[session] = number }
        var command = StartJoin(key: key, session: session, player: player, client: start.clientID, attempt: start.joinAttempt)
        if mailMembership {
            // A2: the start's commit posts J. Its record and its token are made here, in the step.
            guard case let .postJoin(_, token)? = attempts.started(session, startKey: key, player: player, clientID: start.clientID)?.first else {
                preconditionFailure("a validated mail-mode start found an attempt of its session with no reply (#546 1c-2)")
            }
            command.joinToken = token
        }
        return command
    }

    /// An older router attempt (#97, #1097 I1): the session ended, a member of the player
    /// joined with a newer attempt, or a newer live attempt of the player is in flight.
    func staleJoinAttempt(_ attempt: UInt64, session s: SessionID, player: PlayerID) -> Bool {
        if ended.contains(s) { return true }
        if let members = sessionsByPlayer[player], members.contains(where: { $0 != s && (memberJoinAttempts[$0] ?? 0) > attempt }) { return true }
        return joinAttempts.contains { other, record in
            other != s && record.isLive && (record.attempt ?? 0) > attempt && record.names(player)
        }
    }

    /// A writer drop's end of `s`, by ID (the dropped frames' generations aren't the close's):
    /// the started attempt it cancels, then `endWithoutAnswer` with no inbound close.
    mutating func writerDropEnd(_ s: SessionID) -> CloseEndFacts {
        var cancelKey: UInt64?
        if let record = joinAttempts[s], !record.closed, record.state == .started { cancelKey = record.startKey }
        guard case .owedKey(let owed) = apply(.endWithoutAnswer(s, closesInbound: false, closingAttempt: AttemptMark(generation: nil))) else {
            preconditionFailure("endWithoutAnswer answers .owedKey")
        }
        return CloseEndFacts(session: s, generation: nil, cancelKey: cancelKey, owedKey: owed)
    }

    /// Marks the attempt's connection closed (`markJoinAttemptClosed`'s plain part).
    mutating func closeAttempt(_ s: SessionID, _ mark: AttemptMark) {
        guard var record = joinAttempts[s], !record.closed else { return }
        if let generation = mark.generation, let own = record.connectionGeneration, own != generation { return }
        record.closed = true
        joinAttempts[s] = record
    }

    mutating func takeOwed(_ s: SessionID, _ key: UInt64) -> Bool {
        guard routerAnswerOwed[s] == key else { return false }
        routerAnswerOwed.removeValue(forKey: s)
        return true
    }

    mutating func apply(_ write: SessionsWrite) -> SessionsAnswer {
        switch write {
        case .markEnded(let s):
            ended.insert(s)
        case .forgetMemberAttempt(let s):
            memberJoinAttempts.removeValue(forKey: s)
        case let .recordJoinStart(key, start):
            joinStarts[key] = start
        case .dropJoinStart(let key):
            joinStarts.removeValue(forKey: key)
        case let .finalFrame(s, given, owedBy):
            return .finalFrame(finalFrame(s, generation: given, owedBy: owedBy))
        case let .recordJoinAttempt(s, record, memberAttempt):
            joinAttempts[s] = record
            if let memberAttempt { memberJoinAttempts[s] = memberAttempt }
        case .dropJoinAttempt(let s):
            return .attempt(joinAttempts.removeValue(forKey: s))
        case let .admitJoinAttempt(s, generation, connectionEnded):
            if mailMembership, let attempt = joinAttempts[s], attempts.isEnded(s, startKey: attempt.startKey) { return .took(false) }
            if connectionEnded {
                joinAttempts[s]?.admissionFoundConnectionEnded = true
                return .took(false)
            }
            joinAttempts[s]?.state = .admitted(generation)
            return .took(true)
        case let .admissionArrived(s, attempt):
            return .took(admissionArrived(s, attempt))
        case let .endBeforeAdmission(s, attempt):
            endBeforeAdmission(s, attempt)
        case let .recordJoining(s, decision):
            joining[s] = decision
        case .dropJoining(let s):
            joining.removeValue(forKey: s)
        case let .markJoinFailed(s, reason):
            noteAdmissionFailed(s, reason)
            joining[s]?.inTurn.failed = true
        case .failFlip(let s):
            joining[s]?.inTurn.failed = true
        case let .failJoin(s, ticket, reason):
            guard joining[s]?.ticket == ticket else { return .took(false) }
            noteAdmissionFailed(s, reason)
            joining[s]?.inTurn.failed = true
            return .took(true)
        case let .markJoinsFailed(ids, reason):
            for s in ids {
                noteAdmissionFailed(s, reason)
                joining[s]?.inTurn.failed = true
            }
        case .markJoinConsumed(let sequence):
            if let s = joining.first(where: { $0.value.inTurn.joinSequence == sequence })?.key {
                joining[s]?.inTurn.consumed = true
            }
        case let .markJoinRegistered(s, ticket):
            guard joining[s]?.ticket == ticket else { return .took(false) }
            joining[s]?.inTurn.transportRegistered = true
            return .took(true)
        case let .markOwnLeaveReturned(s, entry):
            // Review N4: the entry check is the step's, with the failed one.
            if admittedTickets[s] == .entry(entry), joining[s]?.inTurn.failed == true { joining[s]?.inTurn.ownLeaveReturned = true }
        case .flip(let s):
            return .joining(joining.removeValue(forKey: s))
        case let .noteFlippedSlot(s, slot):
            if case .admitted? = joinAttempts[s]?.state { joinAttempts[s]?.flippedSlot = slot }
        case let .oweRouterAnswer(s, key):
            let replaced = routerAnswerOwed.updateValue(key, forKey: s)
            return .owedKey(replaced == key ? nil : replaced)
        case let .abandonJoin(s, ticket, owedKey):
            removeJoinedPlayer(s)
            joining.removeValue(forKey: s)
            let took = owedKey.map { takeOwed(s, $0) } ?? false
            _ = tickets.end(ticket)
            return .took(took)
        case let .takeRouterAnswer(s, key):
            return .took(takeOwed(s, key))
        case let .endWithoutAnswer(s, closesInbound, closingAttempt):
            if let closingAttempt { closeAttempt(s, closingAttempt) }
            let owed = routerAnswerOwed.removeValue(forKey: s)
            ended.insert(s)
            if closesInbound { inboundClosed.insert(s) }
            return .owedKey(owed)
        case .closeInbound(let s):
            inboundClosed.insert(s)
        case .endAllTickets:
            tickets.endAll()
        case .issueTicket(let s):
            return .ticket(tickets.issue(SessionLifeKey(s)))
        case let .bindInStep(s, generation, client):
            if let client { registerClient(s, client) }
            let cleared = ended.contains(s)
            ended.remove(s)
            let replaced = connectionGenerations[s]
            if let generation { connectionGenerations[s] = generation }
            joinAttempts[s]?.replacedConnectionGeneration = replaced
            joinAttempts[s]?.boundInStep = true
            joinAttempts[s]?.clearedEndedMark = cleared
            joining[s]?.inTurn.transportRegistered = true
            return .bound(replaced: replaced, clearedEndedMark: cleared)
        case let .undoBind(s, written, replaced, cleared):
            if let written, connectionGenerations[s] == written { connectionGenerations[s] = replaced }
            if cleared { ended.insert(s) }
        case let .connectClient(s, c):
            connectClient(s, c)
        case let .registerPlayer(s, p, ticket):
            return .stamp(registerPlayer(s, p, ticket: ticket))
        case let .allocatePlayerSlot(key, p):
            return .slot(allocatePlayerSlot(accountKey: key, for: p))
        case let .releaseSlotIfUnused(p, ending):
            guard sessionsByPlayer[p] == nil else { break }
            if joinAttempts.contains(where: { $0.key != ending && $0.value.isLive && $0.value.names(p) }) { break } // unordered: count-contains
            releasePlayerSlot(p)
        case .resetEnded(let capacity):
            ended = EndedSessionSet(capacity: capacity)
        }
        return .done
    }
}

// MARK: - Writes (model functions)

extension AdapterSessions {
    /// A connect: the session's client. A connect on an ID that is still joined is not
    /// supported (the transport must not report one); its membership is left as it is.
    package mutating func connectClient(_ sessionID: SessionID, _ clientID: ClientID) {
        clients[sessionID] = clientID
    }

    /// A session's client, registered outside a connect (a registration, before or after a join).
    package mutating func registerClient(_ sessionID: SessionID, _ clientID: ClientID) {
        clients[sessionID] = clientID
    }

    /// Binds a session to a player (after a join's admission). `ticket` is the keeper
    /// membership its input is admitted under (#1055), written before the early return, so a
    /// re-registration of the same membership after a same-ID rejoin carries the new entry's
    /// generation. Reusing a live binding keeps its stamp, so queued events for that
    /// membership stay current (#69).
    mutating func registerPlayer(_ sessionID: SessionID, _ playerID: PlayerID, ticket: SenderTicket) -> MembershipStamp {
        admittedTickets[sessionID] = ticket
        if players[sessionID] == playerID, let version = versionBySession[sessionID] {
            return MembershipStamp(playerID: playerID, version: version)
        }
        bind(sessionID, playerID)
        return bindMembership(sessionID, playerID)
    }

    /// The session's end (a disconnect): its binding and its client go.
    package mutating func unregisterSession(_ sessionID: SessionID) {
        membershipChangeCount &+= 1
        unbind(sessionID)
        clients.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// The session's binding goes and its client stays (a failed join's rollback).
    package mutating func removeJoinedPlayer(_ sessionID: SessionID) {
        if let playerID = players[sessionID] {
            invalidateMembership(sessionID, playerID)
        }
        unbind(sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// A player's slot, released when the player left for good.
    package mutating func releasePlayerSlot(_ playerID: PlayerID) {
        if let slot = playerToSlot.removeValue(forKey: playerID) {
            slotToPlayer.removeValue(forKey: slot)
        }
    }

    /// Moves the player's version on and ends the session's, so a stamp taken before fails.
    package mutating func invalidateMembership(_ sessionID: SessionID, _ playerID: PlayerID) {
        _ = nextVersion(for: playerID)
        versionBySession.removeValue(forKey: sessionID)
        admittedTickets.removeValue(forKey: sessionID)
    }

    /// A deterministic slot for the player, from its account key (FNV-1a via
    /// `DeterministicHash`): the same player always gets the same slot while it is free.
    package mutating func allocatePlayerSlot(accountKey: String, for playerID: PlayerID) -> Int32 {
        if let existing = playerToSlot[playerID] { return existing }
        let hash = DeterministicHash.stableInt32(accountKey)
        let candidate = Int32(truncatingIfNeeded: UInt32(bitPattern: hash) % 1000)
        var slot = candidate
        while slotToPlayer[slot] != nil {
            slot = (slot + 1) % 1000
            if slot == candidate {
                // Wrapped around: any free slot.
                slot = 0
                while slotToPlayer[slot] != nil { slot += 1 }
                break
            }
        }
        slotToPlayer[slot] = playerID
        playerToSlot[playerID] = slot
        return slot
    }

    private mutating func nextVersion(for playerID: PlayerID) -> UInt64 {
        membershipChangeCount &+= 1
        let next = (versionByPlayer[playerID] ?? 0) + 1
        versionByPlayer[playerID] = next
        return next
    }

    private mutating func bindMembership(_ sessionID: SessionID, _ playerID: PlayerID) -> MembershipStamp {
        let version = nextVersion(for: playerID)
        versionBySession[sessionID] = version
        return MembershipStamp(playerID: playerID, version: version)
    }

    /// `players` and its inverse, written together.
    private mutating func bind(_ sessionID: SessionID, _ playerID: PlayerID) {
        if let old = players.updateValue(playerID, forKey: sessionID), old != playerID {
            dropFromIndex(sessionID, old)
        }
        var sessions = sessionsByPlayer[playerID] ?? SortedSet()
        sessions.insert(sessionID)
        sessionsByPlayer[playerID] = sessions
    }

    private mutating func unbind(_ sessionID: SessionID) {
        if let old = players.removeValue(forKey: sessionID) { dropFromIndex(sessionID, old) }
    }

    private mutating func dropFromIndex(_ sessionID: SessionID, _ playerID: PlayerID) {
        guard var sessions = sessionsByPlayer[playerID] else { return }
        sessions.remove(sessionID)
        sessionsByPlayer[playerID] = sessions.isEmpty ? nil : sessions
    }
}

// MARK: - A session's end (#546 B3-1c PR 1 commit 4c, plan §2.4)

/// What a session's end found and did, for the host parts after its query: the membership as
/// it was before the unbind (the held events' and the player's queued events' counts read it,
/// K2), the attempt it marked, and the records it removed.
@PlainData
package struct SessionEndFacts: Sendable {
    let player: PlayerID?
    /// The generation a close of the session carries, read before the end removed it.
    let closeGeneration: UInt64?
    let clientID: ClientID?
    let sessionVersion: UInt64?
    let playerVersion: UInt64?
    let memberEntry: Epoch?
    let attemptInFlight: Bool
    /// A started attempt the end marked left: its keeper join is cancelled (its host handle).
    let startedAttemptKey: UInt64?
    let joining: JoiningDecision?
    let owedKey: UInt64?
    var inboundDropped: Int = 0
    /// The session's actions the step ended (`endActions`), for #1625 PR C's trace after it.
    var actionsEnded: Int = 0
}

extension AdapterSessions {
    /// Whether a disconnect of `generation` is an older connection's (plan D2's predicate, shared
    /// by `endSession` and the disconnect's `validate`): a later connection under the ID took over
    /// (#911); or, with none registered, a later connection's join is in flight (its record holds
    /// that generation). A nil generation is unfenced.
    package func isOlderConnection(_ s: SessionID, generation: UInt64?) -> Bool {
        guard let generation else { return false }
        if let current = connectionGenerations[s], current != generation { return true }
        if connectionGenerations[s] == nil, let record = joinAttempts[s], let own = record.connectionGeneration,
           record.isLive ? generation != own : generation < own { return true }
        return false
    }

    /// A session's end, one step: the disconnect's checks (an older connection's disconnect
    /// changes nothing: nil), the attempt's left mark, the unbind, and the session's own state.
    /// `marksAttemptLeft` false: a join end's undo, which neither checks nor marks.
    /// `entry`: the end is a retirement of the player's entry (a host removal, #1711 r1 MF2):
    /// refused unless the session is still bound to that player under that entry, so a session
    /// another end already retired (a flush stepped at this query's take) isn't ended twice.
    /// `clearsInboundClosed`: the session's own end (its disconnect, a join end's undo) clears
    /// the inbound-closed mark; a supersede or a host removal keeps it until the disconnect, as
    /// before (#1711 r1).
    package mutating func endSession(_ s: SessionID, generation: UInt64?, marksAttemptLeft: Bool,
                                     entry: EntryGuard? = nil, clearsInboundClosed: Bool = true,
                                     failing reason: AttemptAdmissionFailure? = nil) -> SessionEndFacts? {
        if let entry {
            // The retirement's own pick, re-checked after the take: bound to the player under
            // the entry, and not a join whose own leave of the entry returned (its answer owns it).
            guard players[s] == entry.player, admittedTickets[s] == .entry(entry.generation),
                  joining[s]?.inTurn.ownLeaveReturned != true else { return nil }
        }
        if marksAttemptLeft, isOlderConnection(s, generation: generation) { return nil }
        // Before the join leaves `joining`, which says that it hasn't flipped.
        noteAdmissionFailed(s, reason)
        let attempt = joinAttempts[s]
        var startedKey: UInt64?
        if marksAttemptLeft, var record = attempt, !record.left, record.matches(generation) {
            if record.state == .started { startedKey = record.startKey }
            record.left = true
            joinStarts.removeValue(forKey: record.startKey)
            joinAttempts[s] = record
        }
        let memberEntry: Epoch?
        if case .entry(let entry)? = admittedTickets[s] { memberEntry = entry } else { memberEntry = nil }
        let player = players[s]
        let facts = SessionEndFacts(
            player: player,
            closeGeneration: connectionGenerations[s] ?? attempt.flatMap { $0.isLive ? $0.connectionGeneration : nil },
            clientID: clients[s], sessionVersion: versionBySession[s],
            playerVersion: player.flatMap { versionByPlayer[$0] }, memberEntry: memberEntry,
            attemptInFlight: attempt != nil, startedAttemptKey: startedKey,
            joining: joining.removeValue(forKey: s), owedKey: routerAnswerOwed.removeValue(forKey: s)
        )
        if let player { invalidateMembership(s, player) }
        unregisterSession(s)
        connectionGenerations.removeValue(forKey: s)
        ended.insert(s)
        memberJoinAttempts.removeValue(forKey: s)
        if clearsInboundClosed { inboundClosed.remove(s) }
        tickets.end(SessionLifeKey(s))
        return facts
    }
}

// MARK: - Reads

extension AdapterSessions {
    package func admittedTicket(for sessionID: SessionID) -> SenderTicket? { admittedTickets[sessionID] }

    func currentMembershipStamp(for playerID: PlayerID) -> MembershipStamp? {
        versionByPlayer[playerID].map { MembershipStamp(playerID: playerID, version: $0) }
    }

    func currentMembershipStamp(for sessionID: SessionID) -> MembershipStamp? {
        guard let playerID = players[sessionID], let version = versionBySession[sessionID] else { return nil }
        return MembershipStamp(playerID: playerID, version: version)
    }

    func currentMembershipStamp(for target: SwiftStateTree.EventTarget) -> MembershipStamp? {
        switch target {
        case .player(let playerID): return currentMembershipStamp(for: playerID)
        case .session(let sessionID): return currentMembershipStamp(for: sessionID)
        case .client(let clientID):
            guard let sessionID = sessionID(for: clientID) else { return nil }
            return currentMembershipStamp(for: sessionID)
        default: return nil
        }
    }

    package func isSessionCurrent(_ sessionID: SessionID, expected: UInt64) -> Bool { versionBySession[sessionID] == expected }
    package func isPlayerCurrent(_ playerID: PlayerID, expected: UInt64) -> Bool { versionByPlayer[playerID] == expected }
    package func playerSlot(for playerID: PlayerID) -> Int32? { playerToSlot[playerID] }
    package func playerID(forSlot slot: Int32) -> PlayerID? { slotToPlayer[slot] }
    package func playerID(for sessionID: SessionID) -> PlayerID? { players[sessionID] }
    package func clientID(for sessionID: SessionID) -> ClientID? { clients[sessionID] }

    /// The client's session; should a client ever hold several, the lowest session ID (#1580).
    package func sessionID(for clientID: ClientID) -> SessionID? {
        clients.first { $0.value == clientID }?.key
    }

    /// The player's sessions, ascending by session ID (#1580), from the inverse index.
    package func sessionIDs(for playerID: PlayerID) -> [SessionID] {
        sessionsByPlayer[playerID]?.elements ?? []
    }

    package func hasClient(_ sessionID: SessionID) -> Bool { clients[sessionID] != nil }
    package func hasPlayer(_ sessionID: SessionID) -> Bool { players[sessionID] != nil }

    /// The joined sessions, sorted by player ID, then session ID (#1105): the inverse index's
    /// own order, so no sort per call.
    package func allJoinedEntries() -> [(sessionID: SessionID, playerID: PlayerID)] {
        var entries: [(sessionID: SessionID, playerID: PlayerID)] = []
        entries.reserveCapacity(players.count)
        let byPlayer: SortedMap<PlayerID, SortedSet<SessionID>> = sessionsByPlayer
        for (playerID, bound) in byPlayer {
            let ascending: [SessionID] = bound.elements
            for sessionID in ascending { entries.append((sessionID, playerID)) }
        }
        return entries
    }

    package var joinedCount: Int { players.count }
    package var isEmpty: Bool { players.isEmpty }

    /// Connected and not joined, ascending.
    package var connectedSessions: [SessionID] { clients.keys.filter { players[$0] == nil } }
    /// Joined, ascending.
    package var joinedSessions: [SessionID] { players.keys }
}
