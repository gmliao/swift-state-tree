import Foundation
import SwiftStateTree
import SwiftStateTurns

// #546 B3-1c PR 4 (`Notes/plans/2026-12-18-b3-1c-pr4-disconnect.md`): a disconnect decides in
// its chain's `detach` link, one segment with both lanes held, and commits there. The keys the
// apply ends without a turn (the join waiter's flip timer, the awaiting actions') end in the
// commit's own step (#1679 `endingKeys`); the owed work's first answered entry
// (`.disconnectEnds`) acknowledges the transfer. A joined session's lanes stay owned by its
// leave (`.leaving`) until `.leaveCompleted`.

/// Why a disconnect's `detach` changed nothing (plan D2's ignore row): no client on the item, or
/// an older connection's disconnect. Its ordinary exit frees both lanes.
package enum DisconnectIgnored: Error, Equatable {
    case noClient
    case olderConnection
}

/// A mail-mode disconnect's commit (#546 cut 1, A2): the session's end, the ends it posts, and
/// whether a reply is still to come before its caller is answered.
@PlainData
package struct MailedDetach: Sendable {
    package let end: DisconnectEnd
    package let posts: AttemptCommands
    package let waits: Bool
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
        disconnectsDecided += 1
        let end = DisconnectEnd(ticket: item.id, key: item.key, session: item.session, clientID: clientID, facts: facts)
        // After the land's permanent end (plan D6): no lane, no transfer; the caller has `.ended`.
        // By mail: `mailedDetachApply`'s.
        guard !membershipEnded, !item.byMail else { return (end, endingKeys) }
        let leaves = facts.player != nil
        if leaves { transferLanesToLeaving(item) }
        disconnectTransfers[item.id] = DisconnectTransfer(session: item.session, leaves: leaves, key: item.key, player: facts.player)
        return (end, endingKeys)
    }

    /// `detach`'s decision (plan D2), in both modes: a client, and not an older connection.
    func validateDetach(_ item: MembershipItem) -> FlowVerdict<Void> {
        guard item.clientID != nil else { return .refuse(DisconnectIgnored.noClient) }
        guard !sessions.isOlderConnection(item.session, generation: item.generation) else {
            return .refuse(DisconnectIgnored.olderConnection)
        }
        return .accept(())
    }

    /// `detach`'s apply on a mail-mode land (#546 cut 1, A2, A6): the session's end, and in the same
    /// step the end of each of its attempts, posted by the commit's hand-off. No lane outlives the
    /// commit and no task awaits the keeper: the disconnect's record waits for the replies
    /// (`settleDisconnects`), for an end another decider posted first too. None out: nothing to
    /// wait for, and the hand-off answers the caller.
    mutating func mailedDetachApply(_ item: MembershipItem) -> (detach: MailedDetach, endingKeys: [Key]) {
        let (end, endingKeys) = detachApply(item)
        let posts = sessions.attempts.sessionEnded(item.session)
        let waits = sessions.attempts.endTokens(of: item.session)
        let memberEnd = end.facts.memberEntry.flatMap { sessions.attempts.endToken(of: item.session, entry: $0, admitted: sessions.admittedAttempt(item.session, under: $0)) }
        if !waits.isEmpty {
            disconnectTransfers[item.id] = DisconnectTransfer(session: item.session, leaves: end.facts.player != nil, key: item.key,
                                                              player: end.facts.player, acked: true, ends: waits, memberEnd: memberEnd)
        }
        return (MailedDetach(end: end, posts: AttemptCommands(effects: posts), waits: !waits.isEmpty), endingKeys)
    }

    /// In mail mode, the end of an attempt whose connection the server closes while the join isn't
    /// admitted (`key`; nil for any other): calls mode cancels the join's handle there. Where no
    /// disconnect follows the close, nothing else ends a join parked in the keeper. An admitted
    /// one is undone by its reply's step, and a member ends with its disconnect.
    mutating func endClosedAttempt(_ session: SessionID, _ key: UInt64?, _ turn: inout Turn<AdapterMachine>) {
        guard sessions.mailMembership, let key else { return }
        let posts = sessions.attempts.endAttempt(session, startKey: key, .sessionEnded)
        if !posts.isEmpty { turn.owe(.attempts(AttemptCommands(effects: posts), undone: nil)) }
    }

    /// In mail mode, the end of the attempt whose entry the keeper removed itself (A2), in the step
    /// that unbound the session from it. The keeper finds nothing left, and its reply settles the
    /// record.
    mutating func endRemovedEntry(_ session: SessionID, _ facts: SessionEndFacts, _ reason: KeeperAttemptEndReason, _ turn: inout Turn<AdapterMachine>) {
        guard sessions.mailMembership, let entry = facts.memberEntry else { return }
        let posts = sessions.attempts.entryRemoved(session, entry, admitted: sessions.admittedAttempt(session, under: entry), reason)
        if !posts.isEmpty { turn.owe(.attempts(AttemptCommands(effects: posts), undone: nil)) }
    }

    /// The reply to the end `token` stepped: the disconnects that waited for it, and are done when
    /// it was their last. The player's clear is the reply's own (`attemptReplied`), except when the
    /// keeper ended before the member's leave had a result: then it is made here.
    mutating func settleDisconnects(_ token: UInt64, _ reply: KeeperAttemptReply, _ turn: inout MailTurn<AdapterMachine>) {
        var done: [DisconnectDone] = []
        for (ticket, waiting) in disconnectTransfers where waiting.ends.contains(token) {
            var transfer = waiting
            transfer.ends.removeAll { $0 == token }
            switch reply {
            case .end(.voided), .end(.leftEntry), .end(.nothing): break
            case .end(.landClosed), .replierEnded, .join:
                transfer.cut = true
                if token == transfer.memberEnd { transfer.memberCut = true }
            }
            guard transfer.ends.isEmpty else {
                disconnectTransfers[ticket] = transfer
                continue
            }
            disconnectTransfers.removeValue(forKey: ticket)
            done.append(DisconnectDone(key: transfer.key, session: transfer.session, player: transfer.player, cut: transfer.cut))
            if transfer.memberCut, let player = transfer.player, sessions.sessionIDs(for: player).isEmpty {
                if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
                turn.emit(.clearPlayerAfterDisconnect(transfer.session, player), for: .joinAnswers)
            }
        }
        if !done.isEmpty { turn.owe(.disconnectsDone(done)) }
    }

    /// A disconnect admitted after the land's permanent end (plan D6): refused before any lane,
    /// its caller decided `.ended` in this step, and still the session's own end, in the model
    /// now and on the host in the owed `.endSessionKeys` (no keeper call: the land is gone), so
    /// nothing of the session is left behind (`destroyBeforeTheForward`). An older connection's
    /// or a clientless one ends nothing, as `detach`'s validate.
    mutating func disconnectAfterLandEnded(_ intent: MembershipItem, _ turn: inout Turn<AdapterMachine>) {
        if let key = intent.key { turn.owe(.disconnectsEnded([key])) }
        guard intent.clientID != nil, !sessions.isOlderConnection(intent.session, generation: intent.generation) else { return }
        nextMembershipItemID += 1
        var item = intent
        item.id = nextMembershipItemID
        let (end, endingKeys) = detachApply(item)
        for key in endingKeys where turn.isLive(key) { turn.end(key) }
        turn.owe(.endSessionKeys(end))
        // No keeper leave and no completion to emit it later: the player's clear is emitted now
        // when no other session of the player is left (#1740 s1), as for a leave in flight.
        if let player = end.facts.player, sessions.sessionIDs(for: player).isEmpty {
            if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
            turn.emit(.clearPlayerAfterDisconnect(item.session, player), for: .joinAnswers)
        }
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

    /// The permanent end, first in the teardown's step (`.teardownEnds(permanent: true)`, plan D6,
    /// rev 0.4.1), the land's failure, or in mail mode an abandoned land's teardown. A disconnect
    /// still queued for its lane is answered `.ended` and doesn't end its session, in each form:
    /// the adapter isn't used again. The latch first, then every outstanding
    /// disconnect decided `.ended` (its key owed to the host, in admission order), every parked
    /// membership flow but a join's start ended through its refused exit, the player clear of
    /// each leave in flight emitted (its completion will find its transfer gone), and the lanes,
    /// the outboxes and the transfers cleared. A join start keeps its place: the teardown's epoch
    /// ends it. No lane is released and no membership flow is started here; the `.joinAnswers`
    /// key may start, to carry the player clears of leaves in flight.
    mutating func endMembershipForLand(_ turn: inout Turn<AdapterMachine>) {
        guard !membershipEnded else { return }
        membershipEnded = true
        membershipEndSteps += 1
        var keys: [UInt64] = []
        for id in membershipInstances.keys.sorted() {
            guard let item = membershipInstances[id], item.disconnect, flowIsLive(id), let key = item.key else { continue }
            keys.append(key)
        }
        keys += disconnectTransfers.values.compactMap(\.key)
        // A leave in flight keeps no lane past here, and its completion finds its transfer gone:
        // its player's clear is emitted now, in this step, when no other session of the player
        // is left, so nothing of the player outlives the land (as a disconnect's own end, D6).
        var cleared = Set<PlayerID>()
        for (_, transfer) in disconnectTransfers {
            guard transfer.leaves, let player = transfer.player, !cleared.contains(player),
                  sessions.sessionIDs(for: player).isEmpty else { continue }
            cleared.insert(player)
            if !turn.isLive(.joinAnswers) { _ = turn.start(.joinAnswers) }
            turn.emit(.clearPlayerAfterDisconnect(transfer.session, player), for: .joinAnswers)
        }
        let instances = membershipInstances
        _ = flowEnd(where: { id, _ in instances[id].map { !$0.joinStart } ?? false }, skippingCommitted: true, &turn)
        // What's left on the lanes: only live join starts keep their place.
        let starts = Set(membershipInstances.filter { $0.value.joinStart && flowIsLive($0.key) }.map(\.value.id)) // unordered: into-set-or-dict
        for session in sessionLanes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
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
        membershipInstances.contains(where: { $0.value.id == id && !$0.value.joinStart && flowIsLive($0.key) }) // unordered: count-contains
    }

    /// Forgets `arm` (its `.flipTimer` key ended elsewhere): a later disconnect doesn't name it.
    mutating func forgetFlipArm(_ arm: UInt64) {
        guard let session = flipArms.keys.first(where: { flipArms[$0] == arm }) else { return }
        flipArms.removeValue(forKey: session)
    }
}
