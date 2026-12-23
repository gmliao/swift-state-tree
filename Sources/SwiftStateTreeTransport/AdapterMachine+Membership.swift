import Foundation
import SwiftStateTree
import SwiftStateTurns

// B3-1 (#546, Notes/plans/2026-12-10-b3-membership-on-the-core.md §3.1.1): the adapter's
// membership items run on lanes of its turn core, in place of the land-wide membership queue. A
// lane is a lock its flow instance owns: a link takes it or queues for it, a gate parks the
// waiter on its own key, the engine's forward (`flowReleaseAcquired`) frees it at every exit,
// and the epilogue of every machine hook hands a freed lane to its oldest waiter.
//
// Every kind of item is a chain of its own since #546 B3-2c (a disconnect, a registration, a
// join's start, a flip timeout): its links act on the adapter through fenced acts, and no actor
// body waits for a grant. Every item takes its place on its session's lane at its begin, and
// a disconnect also its place on the land-wide `.membership` lane, in the same
// step (fixed order: session, then `.membership`; a ticket lock's places are taken at
// enqueue), and holds them across its body. `.membership`'s queue is first in first out. Since
// #546 B3-3d D1 (1c-2d) a join's start takes no `.membership` place: a join held in the keeper
// holds no other session's item, and the order of two attempts of one player rests on the
// attempt fence (`staleJoinAttempt`, the router's attempt number), not on a land-wide lane.

enum FlipTimeoutRefusal: Error { case stale }

/// One membership item: what its lane flow carries.
@PlainData
package struct MembershipItem: FlowValue, Equatable {
    /// The item's ID, its ticket on the lanes it queues on: the machine assigns it at the begin
    /// (#1266 intake), so a sender leaves it 0.
    package var id: UInt64 = 0
    /// The session whose lane orders it.
    package var session: SessionID
    /// A join's start: the teardown ends it until it runs, and an older epoch's is refused.
    package var joinStart: Bool
    /// Key for the caller's pending data on the actor.
    package var key: UInt64? = nil
    /// A disconnect (B3-1b): the leave chain, for the client and connection generation below.
    package var disconnect: Bool = false
    /// A disconnect of a mail-mode land (#546 cut 1, A6): it takes its session's lane only, and its
    /// `detach` posts the attempts' ends in place of a keeper leave.
    package var byMail: Bool = false
    /// A flip timeout still routes to its flow if its ticket is missing. Validation refuses it.
    package var flipTimeout: Bool = false
    package var flipTicket: SessionTicket? = nil
    /// A disconnect's client.
    package var clientID: ClientID? = nil
    /// The disconnect or join start's connection generation.
    package var generation: UInt64? = nil
    /// The player requested at the join start.
    package var playerID: PlayerID? = nil
    /// A direct join's lane wait budget in nanoseconds. Nil waits without a deadline.
    package var waitBudgetNanoseconds: Int64? = nil
    /// The instant on the core's clock the join's lane wait ends at: stamped by the
    /// begin from the budget (`beginMembership`), so every park of its gate keeps it.
    package var waitUntilNanoseconds: Int64? = nil

    /// The sender's intent only (#1266): the machine stamps the ID, and the core's admission
    /// stamps a join start's epoch (the membership flow's `.generation`).
    package init(session: SessionID, joinStart: Bool) {
        self.session = session
        self.joinStart = joinStart
    }
}

/// A validated join handed to the host. Mapping waits for a bound decision.
@PlainData
package struct StartJoin: Sendable {
    let key: UInt64
    let session: SessionID
    let player: PlayerID
    let client: ClientID
    let attempt: UInt64?
    /// J's token, made by the start's commit (#546 cut 1, 1c-2): nil on a calls-mode land.
    var joinToken: UInt64? = nil
}

/// What a join answer's decision owes after its segment (#546 B3-3d 1c-2e): the entry to leave,
/// the start's mapping to commit or undo, and what the bind read. Written by
/// `TransportAdapter.decideJoinAnswer`, read by its owed calls (`runJoinAnswerOwed`).
@PlainData
package struct JoinEndPlan: FlowValue, Equatable {
    package var sessionID: SessionID
    package var playerID: PlayerID
    /// The entry generation the keeper's outcome carries (the session's sender ticket).
    package var entryGeneration: Epoch? = nil
    /// An entry the end leaves after its act (`leaveEntryLogged`): a stale or ended admission.
    package var leaveGeneration: Epoch? = nil
    /// The session's slot, from its admission.
    package var slot: Int32 = 0
    package var didBind: Bool = false

    package init(sessionID: SessionID, playerID: PlayerID) {
        self.sessionID = sessionID
        self.playerID = playerID
    }
}

/// A disconnect's keeper leave, decided by its `detach` link (`AdapterMachine.detachApply`).
@PlainData
package struct LeavePlan: FlowValue, Equatable {
    package var sessionID: SessionID
    package var clientID: ClientID
    /// The player to leave; nil: nothing to leave (not joined, or an older connection's).
    package var playerID: PlayerID?
    /// The entry the session was a member under, for a join in flight's `leaveEntry`.
    package var memberEntry: Epoch?
    /// A join of the session was in flight: the leave names the entry by its generation.
    package var attemptInFlight: Bool
    /// The player's queued `.player` events the membership's invalidation dropped (logged).
    package var droppedPlayerEvents: Int

    package init(sessionID: SessionID, clientID: ClientID, playerID: PlayerID?, memberEntry: Epoch?,
                 attemptInFlight: Bool, droppedPlayerEvents: Int) {
        self.sessionID = sessionID
        self.clientID = clientID
        self.playerID = playerID
        self.memberEntry = memberEntry
        self.attemptInFlight = attemptInFlight
        self.droppedPlayerEvents = droppedPlayerEvents
    }
}

/// Who owns a lane (#546 B3-1c PR 4, plan D6): a live item, by its ID, or a disconnect's leave
/// after its commit, by the item's ID as its ticket. An item's exit frees only its own `.item`;
/// only the matching leave's completion (`leaveCompleted`) frees a `.leaving` owner.
@PlainData
package enum MembershipLaneOwner: Equatable, Sendable {
    case item(UInt64)
    case leaving(UInt64)
}

/// A disconnect's commit (#546 B3-1c PR 4, plan D1, D3): what its `detach` apply decided, owed to
/// the host as `.keeperLeave` or `.endSessionKeys`. Plain data only: no handle, logger, closure, task or error.
@PlainData
package struct DisconnectEnd: Sendable {
    /// The item's ID: the ticket of its transfer and, when it leaves, of its `.leaving` owners.
    package let ticket: UInt64
    /// The caller's key (its answer slot on the host), allocated before the begin.
    package let key: UInt64?
    package let session: SessionID
    /// The disconnect's client, for the keeper leave by identity.
    package let clientID: ClientID
    /// The session's end, read and written in the apply (`AdapterSessions.endSession`).
    package let facts: SessionEndFacts
}

/// A committed disconnect not yet finished (plan D9): from its commit until its last answered
/// entry. `acked` once its first entry (`.disconnectEnds`) ran: before that the host task may
/// not exist yet, so the settle counts it (`pendingDisconnectTransfers`).
@PlainData
package struct DisconnectTransfer: Sendable, Equatable {
    package let session: SessionID
    /// A joined session's end: both lanes moved to `.leaving(ticket)` and a keeper leave is owed.
    package let leaves: Bool
    /// The caller's key (its answer slot), for the land's permanent end to answer.
    package let key: UInt64?
    /// The leaving player, for the land's permanent end to clear (`endMembershipForLand`).
    package var player: PlayerID? = nil
    package var acked: Bool = false
    /// Mail mode (#546 cut 1, A2): the ends whose replies it waits for, by token. It has no owed
    /// entry to acknowledge and holds no lane.
    package var ends: [UInt64] = []
    /// One of them came back as the keeper's end, not as the leave's result.
    package var cut: Bool = false
    /// The bound entry's own end among them, and whether it was the one cut.
    package var memberEnd: UInt64? = nil
    package var memberCut: Bool = false
}

/// A mail-mode disconnect whose ends' replies all came: its caller's answer (#546 cut 1, A2).
@PlainData
package struct DisconnectDone: Sendable, Equatable {
    package let key: UInt64?
    package let session: SessionID
    /// The player the session was bound to; nil when it wasn't joined.
    package let player: PlayerID?
    /// The keeper ended first: the leave has no result, and the caller is answered `.ended`.
    package let cut: Bool
}

/// A lane's owner and its waiters, oldest first, by item ID.
@PlainData
package struct MembershipLane: Equatable {
    package var owner: MembershipLaneOwner? = nil
    package var queue: [UInt64] = []

    package init() {}

    /// Free to take now: no owner and nobody queued ahead.
    var isFree: Bool { owner == nil && queue.isEmpty }
}

/// Tests: the membership lanes' places (`TransportAdapter.membershipLanesForTesting`).
package struct MembershipLanesSnapshot: Sendable, Equatable {
    package let sessions: [SessionID: MembershipLane]
    package let land: MembershipLane

    /// No lane is owned and none has a queue.
    package var allFree: Bool { land.isFree && sessions.values.allSatisfy(\.isFree) } // unordered: count-contains
}

/// The names a membership flow acquires (`acquires:`).
package enum MembershipHolds {
    /// The item's session lane.
    package static let session = "session"
    /// The land-wide `.membership` lane.
    package static let land = "membership"
}

/// Why a membership item didn't run.
package enum MembershipItemRefused: Error, Equatable {
    /// The item's chain ended before its last act (the teardown's walk, the adapter's end, a
    /// router join's expiry, #1295).
    case ended
}

extension AdapterMachine {
    /// Begins `item`'s lane flow for the input's caller, and binds the instance the begin returns
    /// to the item while it lives (#1266: the forward reads the item from the begin's value, so it
    /// needs no binding).
    mutating func beginMembership(_ intent: MembershipItem, _ turn: inout Turn<AdapterMachine>) {
        guard let caller = turn.input else { return }
        // After the land's permanent end (plan D6): every item is refused before any lane, so
        // none queues behind a grant that never comes (#1740 F1: a join start too; one admitted
        // before the permanent end is the epoch sweep's). A disconnect's caller is answered `.ended`
        // through its slot, and its session's own state still ends.
        if membershipEnded {
            if intent.disconnect { disconnectAfterLandEnded(intent, &turn) }
            // A join start gets the answer its keeper join would have given on a destroyed land,
            // so the router still tells the client to retry (`AdapterErrorMapping`).
            turn.reply(to: caller, .failure(intent.joinStart ? JoinError.landShuttingDown : MembershipItemRefused.ended))
            return
        }
        // The machine stamps the item's lane ticket (#1266 intake): no sender mints it.
        var item = intent
        nextMembershipItemID += 1
        item.id = nextMembershipItemID
        // #1291, #1295: a registration's deadline, or a direct join start's `joinDeadline`,
        // becomes an absolute instant once, here; its gate waits until it at every park. One
        // clock read, only for an item with a budget (a router join's start has none).
        if item.joinStart, let budget = item.waitBudgetNanoseconds {
            // Saturating (`TurnInstant + Duration`): a far-future deadline stays in the future.
            item.waitUntilNanoseconds = (turn.now + .nanoseconds(max(0, budget))).nanoseconds
        }
        let start = turn.behavior.membershipStart(for: item)
        let begun = flowBegin(start, caller: caller, value: item, &turn).begun
        if let begun, flowIsLive(begun) { membershipInstances[begun] = item }
    }

    /// The teardown (G1): the epoch moves, so a join start admitted under the old one ends at
    /// its begin (the admission's stamp, #1266), and the sweep ends every join start before its
    /// commit (`run`): it releases its session's lane or leaves that lane's queue (a start has
    /// no `.membership` place since #546 B3-3d D1), and its caller is refused. Only join starts
    /// are fenced (the flow's `.generation` reads nil for every other kind: the cleanup a
    /// teardown still needs, disconnects, goes on), and a start past its commit is its body's
    /// to refuse.
    /// #1295: ends the join start whose item has `key`, if it is still before its commit. A
    /// start past its commit (granted and resumed) is kept and counted: its body's `isEnded`
    /// check refuses it before any keeper call.
    mutating func endQueuedJoinStart(itemKey key: UInt64, _ turn: inout Turn<AdapterMachine>) {
        // Live instances only: a start the teardown already ended can still be retiring (its
        // worker out), and is neither this end's nor kept.
        let picked = Set(membershipInstances.filter { $0.value.joinStart && $0.value.key == key && flowIsLive($0.key) }.keys) // unordered: into-set-or-dict
        guard !picked.isEmpty else { return }
        let kept = flowEnd(where: { id, _ in picked.contains(id) }, skippingCommitted: true, &turn)
        joinStartEndsKeptAfterCommit += kept.count
        // The ends that happened: `flowEnd` ends nothing on a failed or ended core.
        joinStartsEndedByExpiry += picked.filter { !flowIsLive($0) }.count // unordered: count-contains
    }

    mutating func endMembershipEpoch(_ turn: inout Turn<AdapterMachine>) {
        membershipEpoch += 1
        flowEndStale(&turn)
    }

    /// A joined disconnect's apply (plan D6): both lanes the item owns go to `.leaving(id)`
    /// together, so its exit frees neither; only its leave's completion does.
    mutating func transferLanesToLeaving(_ item: MembershipItem) {
        precondition(item.disconnect && ownsLanes(item), "AdapterMachine: a leave transfer of lanes the item doesn't own")
        sessionLanes[item.session]?.owner = .leaving(item.id)
        landLane.owner = .leaving(item.id)
    }

    /// The leave's completion (plan D5): frees both `.leaving(ticket)` owners into the outbox,
    /// together, only when both still name this ticket. False, and nothing written, otherwise.
    mutating func freeLeavingLanes(_ ticket: UInt64, session: SessionID) -> Bool {
        guard sessionLanes[session]?.owner == .leaving(ticket), landLane.owner == .leaving(ticket) else { return false }
        sessionLanes[session]?.owner = nil
        freedSessionLanes.append(session)
        landLane.owner = nil
        landLaneFreed = true
        return true
    }

    /// Committed disconnects whose first answered entry hasn't run (plan D9, D13).
    package var pendingDisconnectTransfers: Int { disconnectTransfers.values.count { !$0.acked } }

    /// Whether the session lane is free for an item to take at its first link.
    func sessionLaneIsFree(_ session: SessionID) -> Bool {
        sessionLanes[session]?.isFree ?? true
    }

    /// The session lane's link: take it when `free`, or queue for it.
    mutating func takeOrQueueSessionLane(_ item: MembershipItem, free: Bool) {
        assert(landLane.owner != .item(item.id) && !landLane.queue.contains(item.id),
               "AdapterMachine: a session lane taken while holding .membership (the order is session, then .membership)")
        var lane = sessionLanes[item.session] ?? MembershipLane()
        if free { lane.owner = .item(item.id) } else { lane.queue.append(item.id) }
        sessionLanes[item.session] = lane
    }

    /// `.membership`'s link, in the begin's step right after the session lane's: take it when
    /// `free`, or take a place at the end of its queue (main's order). Since #546 B3-3d 1c-2c a
    /// join's end is no lane item (its answer is the credited `.joinAnswered`), so #1190's rule
    /// for it went with it. Only an item with its place on its session lane gets here.
    mutating func takeOrQueueLandLane(_ item: MembershipItem, free: Bool) {
        assert(sessionLanes[item.session].map { $0.owner == .item(item.id) || $0.queue.contains(item.id) } == true,
               "AdapterMachine: .membership taken by an instance without its place on its session lane")
        if free {
            landLane.owner = .item(item.id)
            return
        }
        landLane.queue.append(item.id)
    }

    /// Whether `item` owns its lanes: its body may run. A calls-mode disconnect has both lanes; a
    /// mail-mode one, a join's start (#546 B3-3d D1) and a flip timeout have only their session's.
    func ownsLanes(_ item: MembershipItem) -> Bool {
        guard sessionLanes[item.session]?.owner == .item(item.id) else { return false }
        return !item.disconnect || item.byMail || landLane.owner == .item(item.id)
    }

    /// The engine's forward at an exit (no turn): an owner frees its lane into the outbox, a
    /// waiter leaves the queue. The handoff is the epilogue's (`drainLanes`). Only the item's own
    /// `.item` owner is freed: a disconnect whose commit moved both lanes to `.leaving` keeps
    /// them past its exit, until its leave completes (plan D6).
    mutating func releaseMembershipLane(_ hold: String, of item: MembershipItem) {
        switch hold {
        case MembershipHolds.session:
            guard var lane = sessionLanes[item.session] else { return }
            if lane.owner == .item(item.id) {
                lane.owner = nil
                freedSessionLanes.append(item.session)
            } else {
                lane.queue.removeAll { $0 == item.id }
            }
            sessionLanes[item.session] = lane
        case MembershipHolds.land:
            if landLane.owner == .item(item.id) {
                landLane.owner = nil
                landLaneFreed = true
            } else {
                landLane.queue.removeAll { $0 == item.id }
            }
        default:
            assertionFailure("AdapterMachine: a release of an unknown hold \(hold)")
        }
    }

    /// The epilogue of every hook that has a turn (plan §3.0 row a): each freed lane goes to its
    /// oldest waiter, whose key alone is released. Loops until the outbox is empty, because a
    /// release is an engine call in which a woken instance can exit and free another lane.
    mutating func drainLanes(_ turn: inout Turn<AdapterMachine>) {
        // After the land's permanent end no lane is granted (plan D6, rev 0.4.1 (b)): its step
        // emptied every queue, so nothing is left to hand off.
        if membershipEnded {
            assert(landLane.queue.isEmpty && sessionLanes.values.allSatisfy { $0.queue.allSatisfy { id in !isLiveNonStart(id) } }, // unordered: count-contains
                   "AdapterMachine: a lane queue outlived the land's permanent end")
            // A lane an exit emptied (a join start the epoch sweep ended: it freed the lane or
            // left its queue) is dropped, not left as an empty entry (#1740 F3).
            for session in sessionLanes.keys.sorted(by: { $0.rawValue < $1.rawValue }) where sessionLanes[session]?.isFree == true {
                sessionLanes[session] = nil
            }
            freedSessionLanes.removeAll()
            landLaneFreed = false
            pruneMembershipInstances()
            return
        }
        while !freedSessionLanes.isEmpty || landLaneFreed {
            if !freedSessionLanes.isEmpty {
                let session = freedSessionLanes.removeFirst()
                guard var lane = sessionLanes[session], lane.owner == nil else { continue }
                guard !lane.queue.isEmpty else {
                    sessionLanes[session] = nil
                    continue
                }
                let next = lane.queue.removeFirst()
                lane.owner = .item(next)
                sessionLanes[session] = lane
                flowRelease(where: { $0 == .lane(next) }, &turn)
            } else {
                landLaneFreed = false
                guard landLane.owner == nil, !landLane.queue.isEmpty else { continue }
                let next = landLane.queue.removeFirst()
                landLane.owner = .item(next)
                // The waiter parks on one key for both lanes; its gate re-checks both.
                flowRelease(where: { $0 == .lane(next) }, &turn)
            }
        }
        pruneMembershipInstances()
    }

    /// A hook that skipped the epilogue left a freed lane behind: a lost handoff.
    func checkLanesDrained() {
        assert(freedSessionLanes.isEmpty && !landLaneFreed,
               "AdapterMachine: a hook started with a freed lane not handed off (a hook skipped drainLanes)")
    }

    /// Drops the items of instances that are neither live nor retiring.
    private mutating func pruneMembershipInstances() {
        guard !membershipInstances.isEmpty else { return }
        let retiring = Set(flows.retiring.values.map(\.instance)) // unordered: into-set-or-dict
        membershipInstances = membershipInstances.filter { flows.records[$0.key] != nil || retiring.contains($0.key) } // unordered: into-set-or-dict
    }
}


/// The start key distinguishes even consecutive direct joins with no attempt number.
@PlainData
package struct JoinAttemptIdentity: Hashable, Sendable {
    package let sessionID: SessionID
    package let attempt: UInt64?
    package let key: UInt64

    package init(sessionID: SessionID, attempt: UInt64?, key: UInt64) {
        self.key = key
        self.sessionID = sessionID
        self.attempt = attempt
    }
}

/// How the keeper's join ended, as plain data the machine can hold (#546 B3-3d 1c-2c). The
/// error a failure carries stays on the actor, by the attempt's identity, for the caller's
/// answer (`TransportAdapter.joinAnswerErrors`); the decision reads only these facts.
@PlainData
package enum JoinAnswerEnd: Equatable, Sendable {
    case staleRefused
    /// The keeper answered: allowed (with the inserted entry's generation) or not.
    case answered(allowed: Bool, admitted: Bool, refusedStale: Bool, entryGeneration: Epoch?)
    /// The keeper's join threw.
    case failed(JoinEndFailure)
}

/// A keeper join's failure as plain data (#546 B3-3d 1c-2c, P16.4-b): every error the keeper's
/// join throws is a framework value (KeeperOwner's arms, `LandKeeper.joinReportingAdmission`),
/// so the model holds it as one of these, and `error` rebuilds a value equal to the one thrown.
@PlainData
package enum JoinEndFailure: Equatable, Sendable {
    /// A `JoinError` the keeper's join flow refused with (KeeperJoinFlow:394–575), any case.
    case join(JoinError)
    case landClosed
    case turn(TurnError)
    case flow(FlowError)
    case landFailed(LandFailure)
    case reevaluationKeeper
    case cancelled
    /// An error a user's handler threw (CanJoin's `decide`, KeeperJoinFlow:543; a flow failure's
    /// `.refused(error)`, :401): not plain data, so its object stays with the adapter, by the
    /// attempt's identity, for the caller (`TransportAdapter.joinAnswerThrown`). The model only
    /// knows one was thrown.
    case thrown
    /// A framework error outside the census (P16.4-b): a debug build traps on it, so a new
    /// producer is found; release keeps its description.
    case unexpected(String)

    /// `onCensusMiss`: what a framework error outside the census does; a debug assertion by
    /// default, replaceable so a test records it instead of trapping.
    package init(_ error: any Error, onCensusMiss: @Sendable (String) -> Void = { assertionFailure($0) }) {
        switch error {
        case let error as JoinError: self = .join(error)
        case LandInputRejection.landClosed: self = .landClosed
        case let error as TurnError: self = .turn(error)
        case let error as FlowError: self = .flow(error)
        case let error as LandFailure: self = .landFailed(error)
        case KeeperJoinRefusal.reevaluationKeeper: self = .reevaluationKeeper
        case is CancellationError: self = .cancelled
        // A resolver's failure: the framework's wrapper around the user's error (KeeperJoinFlow's
        // `.refused(error)`, :401), kept as an object as the user's own error is.
        case is ResolverExecutionError: self = .thrown
        default:
            // The framework's own modules are censused; any other module's error is a user's.
            let type = String(reflecting: Swift.type(of: error))
            if Self.frameworkModules.contains(where: { type.hasPrefix($0 + ".") }) {
                onCensusMiss("a keeper join threw a framework error outside census P16.4-b: \(type): \(error)")
                self = .unexpected(String(describing: error))
            } else {
                self = .thrown
            }
        }
    }

    /// The modules whose errors census P16.4-b lists: an error type from any of them that isn't
    /// a case above is a new framework producer (the tripwire). Any other module's error is a user's.
    /// Only modules user code can't define types in: a user throws standard-library and Foundation
    /// errors too (a `DecodingError` from CanJoin), so "Swift" isn't one (Review M-1 on #1588).
    static let frameworkModules = ["SwiftStateTree", "SwiftStateTurns", "SwiftStateTreeTransport"]

    /// The error the join's caller is thrown, equal to the one the keeper's join threw. `.thrown`
    /// has none here: the adapter answers with the object it kept.
    package var error: any Error {
        switch self {
        case .join(let error): error
        case .landClosed: LandInputRejection.landClosed
        case .turn(let error): error
        case .flow(let error): error
        case .landFailed(let failure): failure
        case .reevaluationKeeper: KeeperJoinRefusal.reevaluationKeeper
        case .cancelled: CancellationError()
        case .thrown: JoinEndUnexpectedError(description: "a user error the adapter didn't keep")
        case .unexpected(let description): JoinEndUnexpectedError(description: description)
        }
    }
}

/// The error a join's caller gets for `JoinEndFailure.unexpected`.
package struct JoinEndUnexpectedError: Error, Sendable, CustomStringConvertible {
    package let description: String
}

/// A join attempt's answer (#546 B3-3d 1c-2c, plan §R5.1, D2e): what its owed command learned,
/// delivered by the command's answered query.
@PlainData
package struct JoinAnswer: Equatable, Sendable {
    package let identity: JoinAttemptIdentity
    package let playerID: PlayerID
    package var ended: JoinAnswerEnd
    package init(identity: JoinAttemptIdentity, playerID: PlayerID, ended: JoinAnswerEnd) {
        self.identity = identity
        self.playerID = playerID
        self.ended = ended
    }
}

extension AdapterMachine {
    /// The budget's expiry on a mail-mode land (#546 cut 1, A5, O3), by where the attempt is:
    /// - its admission hasn't arrived (`startKey` nil): the timeout; one on its way is marked, and
    ///   refused when it comes;
    /// - its start is still queued: that start ends, the timeout;
    /// - the keeper has the join, not admitted: its end is posted, and the join's own answer is the
    ///   timeout;
    /// - admitted, answered, refused at once, or ended already: left to its handler.
    mutating func mailedJoinBudgetExpired(_ session: SessionID, startKey: UInt64?, admissionInFlight: UInt64?, _ turn: inout Turn<AdapterMachine>) -> JoinExpiryDecision {
        guard let key = startKey else {
            guard let attempt = admissionInFlight else { return .timedOut }
            sessions.endBeforeAdmission(session, attempt)
            return .timedOut
        }
        if let record = sessions.joinAttempts[session], record.startKey == key {
            guard record.state == .started, record.isLive else { return .leftToHandler(ensureWake: false) }
            let posts = sessions.attempts.endAttempt(session, startKey: key, .timedOut)
            guard !posts.isEmpty else { return .leftToHandler(ensureWake: false) }
            turn.owe(.attempts(AttemptCommands(effects: posts), undone: nil))
            return .voided
        }
        guard let start = sessions.joinStarts[key], !start.started else { return .leftToHandler(ensureWake: false) }
        endQueuedJoinStart(itemKey: key, &turn)
        drainLanes(&turn)
        return .timedOut
    }

    /// The budget's expiry, one step (#1746 §5.9, 1c-0 B1; before it, actor code in
    /// `TransportAdapter.answerJoinBudget`): the records' checks, the attempt's locked decision
    /// (`JoinAttemptEnd.expire()`), and the end of its queued start, with no await between them.
    /// The entry takes the mailbox first, so a retire notice or a relist posted before the
    /// expiry is decided before it. A retire notice taken first could remove a binding that
    /// would have left the join alone; for a router's join it can't, because the router refuses
    /// a join on a session that is already bound, so an attempt at `ledgerRead` has no binding
    /// to lose.
    mutating func joinBudgetExpired(_ session: SessionID, _ end: JoinAttemptEnd, _ turn: inout Turn<AdapterMachine>) -> JoinExpiryDecision {
        if end.stage != .ledgerRead {
            // In the keeper's join: only a live record of this attempt (its start key) still
            // `.started`. A later attempt under a reused session ID isn't this expiry's to end.
            guard let record = sessions.joinAttempts[session], record.state == .started, record.isLive,
                  record.startKey == end.membershipItemKey else { return .leftToHandler(ensureWake: false) }
            let decision = end.expire()
            precondition(decision != .timedOut, "AdapterMachine.joinBudgetExpired: timedOut past ledgerRead")
            return decision
        }
        guard sessions.joinAttempts[session] == nil, sessions.joining[session] == nil,
              sessions.playerID(for: session) == nil else { return .leftToHandler(ensureWake: false) }
        // `ledgerRead → timedOut`, ended, under the lock: winning it is the timeout's ownership.
        guard end.expire() == .timedOut else { return .leftToHandler(ensureWake: false) }
        // #1295: the attempt's start, if it was queued, ends in this step (its places freed)
        // unless it is past its commit, where the command's advance checks the mark.
        if let key = end.membershipItemKey {
            endQueuedJoinStart(itemKey: key, &turn)
            // A start that owned its session's lane (granted, in its ledger read) frees it here,
            // and this step hands it off (row R1-b). That's all `handle`'s epilogue would do for
            // it: no other wait depends on a start (background idle leaves membership items out;
            // lag epochs and inbound drains are untouched), so `releaseSettledWaits` isn't needed.
            drainLanes(&turn)
        }
        return .timedOut
    }
}
