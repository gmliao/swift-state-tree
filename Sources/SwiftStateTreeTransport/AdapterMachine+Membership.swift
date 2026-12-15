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
// join's start and end, a flip timeout): its links act on the adapter through fenced acts, and
// no actor body waits for a grant. Every item takes both its place on its session's lane and its
// place on the land-wide `.membership` lane at its begin, in one step (fixed order: session, then `.membership`; a ticket lock's places are
// taken at enqueue), and holds both across its body. `.membership`'s queue is main's membership
// queue exactly: first in first out, except that a join's end goes ahead of other sessions'
// starts queued after the last item it may not pass (#1190's rule). So the order is main's,
// #234's start order included.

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
    /// A join's end: its `.membership` place follows #1190's rule (ahead of other sessions'
    /// queued starts).
    package var joinEnd: Bool
    /// The sender's rendezvous: its pending data on the actor (a registration's
    /// `pendingRegistrations`, a join start's, a join end's, a flip timeout's); nil for a
    /// disconnect. A rendezvous only: nothing compares it as a fence.
    package var key: UInt64? = nil
    /// A disconnect (B3-1b): the leave chain, for the client and connection generation below.
    package var disconnect: Bool = false
    /// A join's flip timeout (B3-2c): the flip timeout's chain; its waiter's ticket stays on the
    /// actor by the item's `key`.
    package var flipTimeout: Bool = false
    /// A disconnect's client.
    package var clientID: ClientID? = nil
    /// A disconnect's connection generation; nil acts by ID. A registration's and a join
    /// start's accepted one (a start maps it, #546 B3-3d 1c-2a).
    package var generation: UInt64? = nil
    /// A registration (#546 B3-1): the register chain, for `playerID`, `clientID` and
    /// `generation`. Its auth info and ticket stay on the actor, by the item's `key`.
    package var register: Bool = false
    /// A registration's player, a join start's requested one (it maps it), and a join end's.
    package var playerID: PlayerID? = nil
    /// A registration's wait budget, from its caller's deadline (#1291): taken by the actor at
    /// the send, in nanoseconds; nil waits for its lanes with no bound.
    package var waitBudgetNanoseconds: Int64? = nil
    /// The instant on the core's clock the registration's lane wait ends at: stamped by the
    /// begin from the budget (`beginMembership`), so every park of its gate keeps it.
    package var waitUntilNanoseconds: Int64? = nil

    /// The sender's intent only (#1266): the machine stamps the ID, and the core's admission
    /// stamps a join start's epoch (the membership flow's `.generation`).
    package init(session: SessionID, joinStart: Bool, joinEnd: Bool) {
        self.session = session
        self.joinStart = joinStart
        self.joinEnd = joinEnd
    }
}

/// A registration's way through its chain (#546 B3-1, plan §3.0 rows c and e), decided by its
/// `read` link (`TransportAdapter.registerCheck`) and carried to its bind.
@PlainData
package struct RegisterPlan: FlowValue, Equatable {
    /// The registration's key on the actor (`pendingRegistrations`), from its item's `key`; 0
    /// when the item carried none, which names no pending registration.
    package var key: UInt64
    package var sessionID: SessionID
    package var playerID: PlayerID
    /// Whether the registration goes on to the transport and the bind; false: it ended at the
    /// check (refused, dropped, or nothing to do).
    package var proceeds: Bool
    /// The keeper's entry generation the read found (row c's `m`); nil: no entry.
    package var entryGeneration: Epoch?
    /// The last entry generation issued when the read ran (row c's `h`, for an absent entry).
    package var lastIssued: Epoch
    /// The connection generation the registration was accepted for; nil: the live one.
    package var acceptedGeneration: UInt64?
    /// The transport's answer (row e): the live connection's generation when it accepted the
    /// registration's connection; nil when it refused or wasn't asked.
    package var acceptedByTransport: UInt64?
    /// The owner token of the transport's hold on this registration's mapping (#1274, #546
    /// B3-4 D2): the chain commits it after a bind that bound and undoes it otherwise, so it
    /// never touches another call's hold or a committed mapping.
    package var mappingOwner: UInt64?
    /// Whether the transport was asked (a `WebSocketTransport`).
    package var transportAsked: Bool
    /// The entry notice sink's ticket, taken before the keeper read (`KeeperEntryNoticeSink`);
    /// the bind needs it still current.
    package var noticeTicket: UInt64?

    package init(key: UInt64, sessionID: SessionID, playerID: PlayerID, proceeds: Bool, entryGeneration: Epoch?,
                 lastIssued: Epoch, acceptedGeneration: UInt64?) {
        self.key = key
        self.sessionID = sessionID
        self.playerID = playerID
        self.proceeds = proceeds
        self.entryGeneration = entryGeneration
        self.lastIssued = lastIssued
        self.acceptedGeneration = acceptedGeneration
        self.acceptedByTransport = nil
        self.mappingOwner = nil
        self.transportAsked = false
        self.noticeTicket = nil
    }
}

/// The transport's answer to a join start's map, carried to the act that starts the keeper's
/// join (#546 B3-3d D2d, 1c-2a).
package enum JoinStartMapping: Sendable, Equatable {
    /// The transport doesn't map sessions: the bind reads the registration, as before.
    case notAsked
    /// Nothing mapped: no keeper join runs when the ledger says the accepted connection ended;
    /// with nothing known, the join goes on unmapped.
    case unmapped
    /// Mapped at `generation`, under the hold `owner`, which the join's end settles.
    case held(generation: UInt64, owner: UInt64)
}

/// A join end's way through its chain (#546 B3-2a, plan §2.2), decided by its `decide` link
/// (`TransportAdapter.joinEndDecide`) and carried to its bind. What isn't a flow value (the
/// keeper's outcome, the admission's ticket, the answer) stays on the actor, by `key`.
@PlainData
package struct JoinEndPlan: FlowValue, Equatable {
    /// The end's key on the actor (`pendingJoinEnds`); 0 names none.
    package var key: UInt64
    package var sessionID: SessionID
    package var playerID: PlayerID
    /// Whether the end goes on to the transport and the bind; false: it was answered at its
    /// decision (refused, denied, stale, or failed).
    package var proceeds: Bool = false
    /// A join the keeper didn't admit in its step: the worker reads the keeper's entry before
    /// the admission's act (`joinEndAdmit`).
    package var needsEntryRead: Bool = false
    /// The entry generation the keeper's outcome carries (the session's sender ticket).
    package var entryGeneration: Epoch? = nil
    /// An entry the end leaves after its act (`leaveEntryLogged`): a stale or ended admission.
    package var leaveGeneration: Epoch? = nil
    /// Admitted in the keeper's turn: flipped by a sync after the bind (`requestJoinSyncTurn`).
    package var completesInTurn: Bool = false
    /// The session's slot, from its admission.
    package var slot: Int32 = 0
    /// The connection generation the attempt was accepted for; nil: the live one.
    package var acceptedGeneration: UInt64? = nil
    /// Whether the transport was asked (a `WebSocketTransport`).
    package var transportAsked: Bool = false
    /// The transport's answer: the mapped connection's generation; nil when it refused or
    /// wasn't asked.
    package var acceptedByTransport: UInt64? = nil
    /// The owner token of the transport's hold on this end's mapping (#1274, #546 B3-4 D2):
    /// committed after a bind that bound, undone otherwise.
    package var mappingOwner: UInt64? = nil

    package init(key: UInt64, sessionID: SessionID, playerID: PlayerID) {
        self.key = key
        self.sessionID = sessionID
        self.playerID = playerID
    }
}

/// A disconnect's keeper leave, decided by its `detach` link (`TransportAdapter.disconnectDetach`).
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

/// Row c's two marks for a player (#546, plan §3.0 row c): `currentAt`, the highest entry the
/// keeper inserted, and `retiredThrough`, the highest it removed.
@PlainData
package struct EntryMarks: Equatable {
    package var currentAt: Epoch = Epoch(rawValue: 0)
    package var retiredThrough: Epoch = Epoch(rawValue: 0)

    package init() {}

    /// A read of entry `m` binds only if `m > retiredThrough && m >= currentAt`; a read that
    /// found none, when the last issue was `h`, only if no entry of the player above `h` was
    /// inserted or removed since (`currentAt <= h && retiredThrough <= h`). The land's clear is
    /// terminal and refuses every read (`AdapterMachine.entriesClearedForGood`).
    package func binds(entry: Epoch?, lastIssued: Epoch) -> Bool {
        if let m = entry { return m > retiredThrough && m >= currentAt }
        return currentAt <= lastIssued && retiredThrough <= lastIssued
    }
}

/// A lane's owner and its waiters, oldest first, by item ID.
@PlainData
package struct MembershipLane: Equatable {
    package var owner: UInt64? = nil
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
    package var allFree: Bool { land.isFree && sessions.values.allSatisfy(\.isFree) }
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
        // The machine stamps the item's lane ticket (#1266 intake): no sender mints it.
        var item = intent
        nextMembershipItemID += 1
        item.id = nextMembershipItemID
        // #1291, #1295: a registration's deadline, or a direct join start's `joinDeadline`,
        // becomes an absolute instant once, here; its gate waits until it at every park. One
        // clock read, only for an item with a budget (a router join's start has none).
        if item.register || item.joinStart, let budget = item.waitBudgetNanoseconds {
            // Saturating (`TurnInstant + Duration`): a far-future deadline stays in the future.
            item.waitUntilNanoseconds = (turn.now + .nanoseconds(max(0, budget))).nanoseconds
        }
        let start = turn.behavior.membershipStart(for: item)
        let begun = flowBegin(start, caller: caller, value: item, &turn).begun
        if let begun, flowIsLive(begun) { membershipInstances[begun] = item }
    }

    /// The teardown (G1): the epoch moves, so a join start admitted under the old one ends at
    /// its begin (the admission's stamp, #1266), and the sweep ends every join start before its
    /// commit (`run`): it releases what it holds or leaves the queues it waits in (`.membership`
    /// included), and its caller is refused. Only join starts are fenced (the flow's
    /// `.generation` reads nil for every other kind: the cleanup a teardown still needs,
    /// disconnects and join ends, goes on), and a start past its commit is its body's to refuse.
    /// #1295: ends the join start whose item has `key`, if it is still before its commit. A
    /// start past its commit (granted and resumed) is kept and counted: its body's `isEnded`
    /// check refuses it before any keeper call.
    mutating func endQueuedJoinStart(itemKey key: UInt64, _ turn: inout Turn<AdapterMachine>) {
        // Live instances only: a start the teardown already ended can still be retiring (its
        // worker out), and is neither this end's nor kept.
        let picked = Set(membershipInstances.filter { $0.value.joinStart && $0.value.key == key && flowIsLive($0.key) }.keys)
        guard !picked.isEmpty else { return }
        let kept = flowEnd(where: { id, _ in picked.contains(id) }, skippingCommitted: true, &turn)
        joinStartEndsKeptAfterCommit += kept.count
        // The ends that happened: `flowEnd` ends nothing on a failed or ended core.
        joinStartsEndedByExpiry += picked.filter { !flowIsLive($0) }.count
    }

    mutating func endMembershipEpoch(_ turn: inout Turn<AdapterMachine>) {
        membershipEpoch += 1
        flowEndStale(&turn)
    }

    /// Whether the session lane is free for an item to take at its first link.
    func sessionLaneIsFree(_ session: SessionID) -> Bool {
        sessionLanes[session]?.isFree ?? true
    }

    /// The session lane's link: take it when `free`, or queue for it.
    mutating func takeOrQueueSessionLane(_ item: MembershipItem, free: Bool) {
        assert(landLane.owner != item.id && !landLane.queue.contains(item.id),
               "AdapterMachine: a session lane taken while holding .membership (the order is session, then .membership)")
        var lane = sessionLanes[item.session] ?? MembershipLane()
        if free { lane.owner = item.id } else { lane.queue.append(item.id) }
        sessionLanes[item.session] = lane
    }

    /// `.membership`'s link, in the begin's step right after the session lane's: take it when
    /// `free`, or take a place in its queue. Main's queue order: at the end, except that a join's
    /// end goes ahead of the other sessions' starts queued after the last item it may not pass
    /// (#1190; an end never passes a disconnect, a registration, another end, or a start of its
    /// own session). Only an item with its place on its session lane gets here.
    mutating func takeOrQueueLandLane(_ item: MembershipItem, free: Bool) {
        assert(sessionLanes[item.session].map { $0.owner == item.id || $0.queue.contains(item.id) } == true,
               "AdapterMachine: .membership taken by an instance without its place on its session lane")
        if free {
            landLane.owner = item.id
            return
        }
        guard item.joinEnd else {
            landLane.queue.append(item.id)
            return
        }
        let queued = Dictionary(membershipInstances.values.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let place = landLane.queue.lastIndex { id in
            guard let other = queued[id] else { return true }
            return !(other.joinStart && other.session != item.session)
        }.map { $0 + 1 } ?? 0
        landLane.queue.insert(item.id, at: place)
    }

    /// Whether `item` owns both its lanes: its body may run.
    func ownsLanes(_ item: MembershipItem) -> Bool {
        sessionLanes[item.session]?.owner == item.id && landLane.owner == item.id
    }

    /// The engine's forward at an exit (no turn): an owner frees its lane into the outbox, a
    /// waiter leaves the queue. The handoff is the epilogue's (`drainLanes`).
    mutating func releaseMembershipLane(_ hold: String, of item: MembershipItem) {
        switch hold {
        case MembershipHolds.session:
            guard var lane = sessionLanes[item.session] else { return }
            if lane.owner == item.id {
                lane.owner = nil
                freedSessionLanes.append(item.session)
            } else {
                lane.queue.removeAll { $0 == item.id }
            }
            sessionLanes[item.session] = lane
        case MembershipHolds.land:
            if landLane.owner == item.id {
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
        while !freedSessionLanes.isEmpty || landLaneFreed {
            if !freedSessionLanes.isEmpty {
                let session = freedSessionLanes.removeFirst()
                guard var lane = sessionLanes[session], lane.owner == nil else { continue }
                guard !lane.queue.isEmpty else {
                    sessionLanes[session] = nil
                    continue
                }
                let next = lane.queue.removeFirst()
                lane.owner = next
                sessionLanes[session] = lane
                flowRelease(where: { $0 == .lane(next) }, &turn)
            } else {
                landLaneFreed = false
                guard landLane.owner == nil, !landLane.queue.isEmpty else { continue }
                let next = landLane.queue.removeFirst()
                landLane.owner = next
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
        let retiring = Set(flows.retiring.values.map(\.instance))
        membershipInstances = membershipInstances.filter { flows.records[$0.key] != nil || retiring.contains($0.key) }
    }
}


/// A join attempt's identity: its session and attempt number (plan §R5.4, §R16.4.1). Nil
/// attempt: a direct join, which has no attempt number.
@PlainData
package struct JoinAttemptIdentity: Hashable, Sendable {
    package let sessionID: SessionID
    package let attempt: UInt64?

    package init(sessionID: SessionID, attempt: UInt64?) {
        self.sessionID = sessionID
        self.attempt = attempt
    }
}

/// How the keeper's join ended, as plain data the machine can hold (#546 B3-3d 1c-2c). The
/// error a failure carries stays on the actor, by the attempt's identity, for the caller's
/// answer (`TransportAdapter.joinAnswerErrors`); the decision reads only these facts.
@PlainData
package enum JoinAnswerEnd: Equatable, Sendable {
    /// The keeper answered: allowed (with the inserted entry's generation) or not.
    case answered(allowed: Bool, admitted: Bool, refusedStale: Bool, entryGeneration: Epoch?)
    /// The keeper's join threw.
    case failed(JoinEndFailure)
    /// The owed command ended before the keeper answered (X2, X3).
    case notAnswered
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

    package init(_ error: any Error) {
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
                assertionFailure("a keeper join threw a framework error outside census P16.4-b: \(type): \(error)")
                self = .unexpected(String(describing: error))
            } else {
                self = .thrown
            }
        }
    }

    /// The modules whose errors census P16.4-b lists: an error type from any of them that isn't
    /// a case above is a new framework producer (the tripwire). Any other module's error is a user's.
    static let frameworkModules = ["SwiftStateTree", "SwiftStateTurns", "SwiftStateTreeTransport", "Swift"]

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
/// posted on the credit its intake reserved, by the command's one exit.
@PlainData
package struct JoinAnswer: Equatable, Sendable {
    package let identity: JoinAttemptIdentity
    package let playerID: PlayerID
    package var ended: JoinAnswerEnd
    /// The entry the keeper inserted, reported by its insert callback (§R6.11): kept when the
    /// keeper's join throws after the insert.
    package var inserted: Epoch?

    package init(identity: JoinAttemptIdentity, playerID: PlayerID, ended: JoinAnswerEnd, inserted: Epoch?) {
        self.identity = identity
        self.playerID = playerID
        self.ended = ended
        self.inserted = inserted
    }
}
