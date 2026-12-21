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
    /// it in the same segment.
    mutating func detachApply(_ item: MembershipItem) -> DisconnectEnd {
        guard let clientID = item.clientID,
              var facts = sessions.endSession(item.session, generation: item.generation, marksAttemptLeft: true,
                                              entry: nil, clearsInboundClosed: true) else {
            preconditionFailure("AdapterMachine: detach's apply after a validate that refused")
        }
        facts.inboundDropped = endInboundQueue(item.session)
        lag.removeValue(forKey: item.session)
        let awaiting = markActionsConnectionEnded(item.session)
        facts.actionsEnded = actionsBySession[item.session]?.count ?? 0
        let leaves = facts.player != nil
        if leaves { transferLanesToLeaving(item) }
        disconnectTransfers[item.id] = DisconnectTransfer(session: item.session, leaves: leaves, actionIDs: awaiting)
        return DisconnectEnd(ticket: item.id, key: item.key, session: item.session, clientID: clientID,
                             facts: facts, actionIDs: awaiting)
    }

    /// `.disconnectEnds`' step.
    mutating func disconnectEnds(ticket: UInt64, flipArm: UInt64?, _ turn: inout Turn<AdapterMachine>) -> Answer {
        guard var transfer = disconnectTransfers[ticket], !transfer.acked else { return .applied(false) }
        if let flipArm, turn.isLive(.flipTimer(flipArm)) { turn.end(.flipTimer(flipArm)) }
        let retired = retireDisconnectedActions(transfer.actionIDs, &turn)
        transfer.acked = true
        if transfer.leaves {
            disconnectTransfers[ticket] = transfer
        } else {
            disconnectTransfers.removeValue(forKey: ticket)
        }
        return .count(retired)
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
}
