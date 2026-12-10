import Foundation
import Synchronization
import SwiftStateTree
import SwiftStateTurns

// B3-1 (#546, Notes/plans/2026-12-10-b3-membership-on-the-core.md §3.1.1): the adapter's
// membership items run on lanes of its turn core, in place of the land-wide membership queue. A
// lane is a lock its flow instance owns: a link takes it or queues for it, a gate parks the
// waiter on its own key, the engine's forward (`flowReleaseAcquired`) frees it at every exit,
// and the epilogue of every machine hook hands a freed lane to its oldest waiter.
//
// The interim (until B3-2's join chain): an item's body is still the adapter's actor code. Its
// flow's last link files a request whose worker grants the body its turn and waits for it to
// end (`MembershipItems`), so the lanes order the bodies as the queue did. Every item takes
// both its place on its session's lane and its place on the land-wide `.membership` lane at its
// begin, in one step (fixed order: session, then `.membership`; a ticket lock's places are
// taken at enqueue), and holds both across its body. `.membership`'s queue is main's membership
// queue exactly: first in first out, except that a join's end goes ahead of other sessions'
// starts queued after the last item it may not pass (#1190's rule). So the order is main's,
// #234's start order included. Later slices drop items from `.membership` (registrations with
// row c's register chain, joins at B3-2).

/// One membership item: what its lane flow carries.
@PlainData
package struct MembershipItem: FlowValue, Equatable {
    /// The item's ID, its ticket on the lanes it queues on.
    package var id: UInt64
    /// The session whose lane orders it.
    package var session: SessionID
    /// A join's start: the teardown ends it until it runs, and an older epoch's is refused.
    package var joinStart: Bool
    /// A join's end: its `.membership` place follows #1190's rule (ahead of other sessions'
    /// queued starts).
    package var joinEnd: Bool
    /// The membership epoch it was begun under.
    package var epoch: UInt64
    /// A disconnect (B3-1b): the leave chain, for the client and connection generation below.
    package var disconnect: Bool = false
    /// A disconnect's client.
    package var clientID: ClientID? = nil
    /// A disconnect's connection generation; nil acts by ID. A registration's accepted one.
    package var generation: UInt64? = nil
    /// A registration (#546 B3-1): the register chain, for `playerID`, `clientID` and
    /// `generation`. Its auth info and ticket stay on the actor, by the item's ID.
    package var register: Bool = false
    /// A registration's player.
    package var playerID: PlayerID? = nil

    package init(id: UInt64, session: SessionID, joinStart: Bool, joinEnd: Bool, epoch: UInt64) {
        self.id = id
        self.session = session
        self.joinStart = joinStart
        self.joinEnd = joinEnd
        self.epoch = epoch
    }
}

/// A registration's way through its chain (#546 B3-1, plan §3.0 rows c and e), decided by its
/// `read` link (`TransportAdapter.registerCheck`) and carried to its bind.
@PlainData
package struct RegisterPlan: FlowValue, Equatable {
    /// The membership item's ID: the actor's pending registration.
    package var itemID: UInt64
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
    /// The generation this registration's own mapping was inserted under: set only when the
    /// transport inserted it (it wasn't mapped already), so an undo never removes an earlier,
    /// committed mapping (Review on #1269).
    package var mappedGeneration: UInt64?
    /// Whether the transport was asked (a `WebSocketTransport`).
    package var transportAsked: Bool
    /// The entry notice sink's ticket, taken before the keeper read (`KeeperEntryNoticeSink`);
    /// the bind needs it still current.
    package var noticeTicket: UInt64?

    package init(itemID: UInt64, sessionID: SessionID, playerID: PlayerID, proceeds: Bool, entryGeneration: Epoch?,
                 lastIssued: Epoch, acceptedGeneration: UInt64?) {
        self.itemID = itemID
        self.sessionID = sessionID
        self.playerID = playerID
        self.proceeds = proceeds
        self.entryGeneration = entryGeneration
        self.lastIssued = lastIssued
        self.acceptedGeneration = acceptedGeneration
        self.acceptedByTransport = nil
        self.mappedGeneration = nil
        self.transportAsked = false
        self.noticeTicket = nil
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
    /// The teardown ended the item's epoch before its first link.
    case epochEnded
    /// The item's flow ended before its body started (the teardown's walk, the adapter's end).
    case ended
}

extension AdapterMachine {
    /// Begins `item`'s lane flow for the input's caller. The instance is bound to the item before
    /// the begin, by the ID `flowBegin` assigns next (P-B3-3), so the forward finds it.
    mutating func beginMembership(_ item: MembershipItem, _ turn: inout Turn<AdapterMachine>) {
        guard let caller = turn.input else { return }
        let instance = FlowInstanceID(raw: flows.nextInstance + 1)
        membershipInstances[instance] = item
        if item.disconnect {
            flowBegin(turn.behavior.disconnectStart, caller: caller, value: item, &turn)
        } else if item.register {
            flowBegin(turn.behavior.registerStart, caller: caller, value: item, &turn)
        } else {
            flowBegin(turn.behavior.membershipItemStart, caller: caller, value: item, &turn)
        }
        assert(flows.nextInstance == instance.raw, "AdapterMachine: flowBegin assigned another instance ID than the predicted one")
    }

    /// The teardown (G1): the epoch moves, so a join start begun under the old one is refused at
    /// its first link, and every join start whose body hasn't started ends: its exit frees what
    /// it holds or leaves the queues it waits in (`.membership` included), and its caller is
    /// refused. Items already running, and the other kinds (the cleanup a teardown still needs:
    /// disconnects, join ends), go on.
    mutating func endMembershipEpoch(_ turn: inout Turn<AdapterMachine>) {
        membershipEpoch += 1
        let instances = membershipInstances
        let running = membershipRunning
        flowEnd(where: { id, _ in
            guard let item = instances[id] else { return false }
            return item.joinStart && !running.contains(item.id)
        }, &turn)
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
    mutating func releaseMembershipLane(_ hold: String, of instance: FlowInstanceID) {
        guard let item = membershipInstances[instance] else { return }
        switch hold {
        case MembershipHolds.session:
            membershipRunning.remove(item.id)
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

/// A membership item's turn, between the actor's body and its lane flow's worker.
package final class MembershipItemBox: Sendable {
    private enum Turn { case waiting, granted, refused }
    private struct State {
        var turn: Turn = .waiting
        var turnWaiter: CheckedContinuation<Bool, Never>?
        var finished = false
        var finishWaiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())

    /// The worker: the item has its lanes, its body may run.
    func grant() { resolve(granted: true) }

    /// The item's flow ended without granting it: its body doesn't run. No effect once granted.
    func refuse() { resolve(granted: false) }

    private func resolve(granted: Bool) {
        let waiter: CheckedContinuation<Bool, Never>? = state.withLock {
            guard $0.turn == .waiting else { return nil }
            $0.turn = granted ? .granted : .refused
            defer { $0.turnWaiter = nil }
            return $0.turnWaiter
        }
        waiter?.resume(returning: granted)
    }

    /// The body: whether it may run.
    func waitForTurn() async -> Bool {
        await withCheckedContinuation { continuation in
            let now: Bool? = state.withLock {
                switch $0.turn {
                case .waiting:
                    $0.turnWaiter = continuation
                    return nil
                case .granted: return true
                case .refused: return false
                }
            }
            if let now { continuation.resume(returning: now) }
        }
    }

    /// The body ended.
    func finish() {
        let waiter: CheckedContinuation<Void, Never>? = state.withLock {
            $0.finished = true
            defer { $0.finishWaiter = nil }
            return $0.finishWaiter
        }
        waiter?.resume()
    }

    /// The worker: returns once the body ended.
    func waitForFinish() async {
        await withCheckedContinuation { continuation in
            let done: Bool = state.withLock {
                if $0.finished { return true }
                $0.finishWaiter = continuation
                return false
            }
            if done { continuation.resume() }
        }
    }
}

/// The live items' boxes, by item ID: the actor registers one before the begin; the worker of
/// the item's last link finds it.
package final class MembershipItems: Sendable {
    private let boxes = Mutex<[UInt64: MembershipItemBox]>([:])

    func register(_ id: UInt64) -> MembershipItemBox {
        let box = MembershipItemBox()
        boxes.withLock { $0[id] = box }
        return box
    }

    func remove(_ id: UInt64) {
        _ = boxes.withLock { $0.removeValue(forKey: id) }
    }

    /// The worker of item `id`'s last link: grants the body its turn and returns once it ended.
    /// False when the item has no box (its caller is gone).
    func run(_ id: UInt64) async -> Bool {
        guard let box = boxes.withLock({ $0[id] }) else { return false }
        box.grant()
        await box.waitForFinish()
        return true
    }
}
