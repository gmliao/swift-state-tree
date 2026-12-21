import Foundation
import SwiftStateTree
import SwiftStateTurns

// #546 B3-1c PR 4 (`Notes/plans/2026-12-18-b3-1c-pr4-disconnect.md`): a disconnect decides in
// its chain's `detach` link, one segment with both lanes held, and commits there. What the
// apply can't do without a turn (the flip timer's end, the actions' retirement) is the first
// answered entry of the owed work (`.disconnectEnds`); a joined session's lanes stay owned by its
// leave (`.leaving`) until `.leaveCompleted`.

/// Why a disconnect's `detach` changed nothing (plan D2's ignore row): no client on the item, or
/// an older connection's disconnect. Its ordinary exit frees both lanes.
package enum DisconnectIgnored: Error, Equatable {
    case noClient
    case olderConnection
}

extension AdapterMachine {
    /// `detach`'s apply (plan D3.1): the session's end in the model, after `validate` accepted
    /// it in the same segment. Returns the owed end and the keys the commit ends in its own
    /// step (#1679): the join waiter's flip timer and the awaiting actions'.
    mutating func detachApply(_ item: MembershipItem) -> (end: DisconnectEnd, endingKeys: [Key]) {
        guard let clientID = item.clientID,
              var facts = sessions.endSession(item.session, generation: item.generation, marksAttemptLeft: true,
                                              entry: nil, clearsInboundClosed: true) else {
            preconditionFailure("AdapterMachine: detach's apply after a validate that refused")
        }
        facts.inboundDropped = endInboundQueue(item.session)
        lag.removeValue(forKey: item.session)
        var endingKeys: [Key] = []
        if let arm = flipArms.removeValue(forKey: item.session) { endingKeys.append(.flipTimer(arm)) }
        let actions = retireActionsForDisconnect(item.session)
        facts.actionsEnded = actions.ended
        endingKeys += actions.keys
        let leaves = facts.player != nil
        if leaves { transferLanesToLeaving(item) }
        disconnectsDecided += 1
        disconnectTransfers[item.id] = DisconnectTransfer(session: item.session, leaves: leaves, key: item.key)
        let end = DisconnectEnd(ticket: item.id, key: item.key, session: item.session, clientID: clientID, facts: facts)
        return (end, endingKeys)
    }

    /// `.disconnectEnds`' step: the owed work's first answered entry acknowledges the transfer
    /// (plan D9); a playerless end finishes here.
    mutating func disconnectEnds(ticket: UInt64) -> Answer {
        guard var transfer = disconnectTransfers[ticket], !transfer.acked else { return .applied(false) }
        transfer.acked = true
        if transfer.leaves {
            disconnectTransfers[ticket] = transfer
        } else {
            disconnectTransfers.removeValue(forKey: ticket)
        }
        return .applied(true)
    }

    /// `.leaveCompleted`'s step: the ticket and both owners first, then the clear's emit, then
    /// the freed lanes' handoff, so the clear reaches `flush` before the next items' outputs.
    mutating func leaveCompleted(ticket: UInt64, player: PlayerID, _ turn: inout Turn<AdapterMachine>) -> Answer {
        guard let transfer = disconnectTransfers[ticket], transfer.acked, transfer.leaves,
              freeLeavingLanes(ticket, session: transfer.session) else { return .applied(false) }
        disconnectTransfers.removeValue(forKey: ticket)
        if sessions.sessionIDs(for: player).isEmpty {
            if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
            turn.emit(.clearPlayerAfterDisconnect(transfer.session, player), for: .joinAnswers)
        }
        drainLanes(&turn)
        releaseSettledWaits(&turn)
        return .applied(true)
    }

    /// `.landEnded`'s step (plan D6, rev 0.4.1): the latch first, then every outstanding
    /// disconnect decided `.ended` (its key owed to the host, in admission order), every parked
    /// membership flow but a join's start ended through its refused exit, and the lanes, the
    /// outboxes and the transfers cleared. A join start keeps its place: the teardown's epoch
    /// ends it. Nothing is released or started here.
    mutating func endMembershipForLand(_ turn: inout Turn<AdapterMachine>) {
        guard !membershipEnded else { return }
        membershipEnded = true
        var keys: [UInt64] = []
        for id in membershipInstances.keys.sorted() {
            guard let item = membershipInstances[id], item.disconnect, flowIsLive(id), let key = item.key else { continue }
            keys.append(key)
        }
        keys += disconnectTransfers.values.compactMap(\.key)
        _ = flowEnd(where: { id, _ in membershipInstances[id].map { !$0.joinStart } ?? false }, skippingCommitted: true, &turn)
        // What's left on the lanes: only live join starts keep their place.
        let starts = Set(membershipInstances.filter { $0.value.joinStart && flowIsLive($0.key) }.map(\.value.id)) // unordered: into-set-or-dict
        for session in sessionLanes.keys {
            guard var lane = sessionLanes[session] else { continue }
            if case .item(let id)? = lane.owner, starts.contains(id) {} else { lane.owner = nil }
            lane.queue.removeAll { !starts.contains($0) }
            sessionLanes[session] = lane.isFree ? nil : lane
        }
        landLane = MembershipLane()
        freedSessionLanes.removeAll()
        landLaneFreed = false
        disconnectTransfers = SortedMap()
        if !keys.isEmpty { turn.owe(.disconnectsEnded(keys.sorted())) }
    }

    /// Whether `id` is a live membership item other than a join's start.
    func isLiveNonStart(_ id: UInt64) -> Bool {
        membershipInstances.contains { $0.value.id == id && !$0.value.joinStart && flowIsLive($0.key) } // unordered: count-contains
    }

    /// Forgets `arm` (its `.flipTimer` key ended elsewhere): a later disconnect doesn't name it.
    mutating func forgetFlipArm(_ arm: UInt64) {
        guard let session = flipArms.keys.first(where: { flipArms[$0] == arm }) else { return }
        flipArms.removeValue(forKey: session)
    }
}
