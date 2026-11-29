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

/// The owner of a land's state behind the `LandKeeper` facade (K2 plan §3). `.live` holds the
/// turn core. The replay owner (`.replay`, which keeps today's bodies until #612) is added with
/// the cutover, where the facade first switches on it.
enum KeeperOwner<State: StateNodeProtocol>: Sendable {
    case live(LiveLandTurns<State>)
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
    /// read from the side's two boxes, `attachedGate.port ?? boundRequester.port`, so nothing
    /// borrows the side, which the step holds. The step's `callOut` sees the count move, answers
    /// its call `.refused` and fails the land in that step. Every port call a core step makes
    /// goes through `callOut`, the two sync queries' witnesses included (Review r1 on #997,
    /// MF1). A callback from user code outside any frame (the sync handler, a payload's
    /// `encode(to:)` for the fallback record) is applied right after that call, and the step's
    /// own backstop applies any other one in the same step: `endOfStep`, from the count when
    /// `handle` or `answer` began. `handleAbandoned` and `handleWaitEnded` take no baseline; their
    /// port calls are all inside frames.
    func refusesDuringStep(_ entry: String) -> Bool {
        guard core.isStepping else { return false }
        let reported = sentinel.noteRefusal(through: entry)
        sentinel.closeGate(store.attachedGate.port ?? store.boundRequester.port, for: reported)
        return true
    }

    /// `LandKeeper.setTransport(_:)`: the `.setTransport` input, which steps now when no step
    /// or batch runs.
    func setTransport(_ transport: (any LandKeeperTransport)?) {
        guard !refusesDuringStep("setTransport") else { return }
        sendNoted(.setTransport(transport, owner: owner))
    }

    /// `LandKeeper.syncTurnNow(via:reason:ticket:)`: the `.syncTurnNow` query. Refused during a
    /// step, it answers `.skipped`, as the keeper's nested call does.
    func syncTurnNow(via port: any LandKeeperTransport, reason: SyncTurnReason, ticket: SyncTurnTicket? = nil) -> InTurnSyncResult {
        guard !refusesDuringStep("syncTurnNow") else { return .skipped }
        guard case let .syncTurn(result) = query(.syncTurnNow(port: port, owner: owner, reason: reason, ticket: ticket)) else {
            preconditionFailure("LiveLandTurns: .syncTurnNow answers .syncTurn")
        }
        return result
    }

    /// `LandKeeper.syncTurnTicket(via:)`: the `.syncTurnTicket` query. Refused during a step, it
    /// answers nil and binds nothing: a binding made then would change the requester under the
    /// step.
    func syncTurnTicket(via port: any LandKeeperTransport) -> SyncTurnTicket? {
        guard !refusesDuringStep("syncTurnTicket") else { return nil }
        guard case let .syncTurnTicket(ticket) = query(.syncTurnTicket(port: port, owner: owner)) else {
            preconditionFailure("LiveLandTurns: .syncTurnTicket answers .syncTurnTicket")
        }
        return ticket
    }

    /// `LandKeeper.settleTurn(via:fence:)`: the `.settle` query. Refused during a step, it
    /// answers `.closed` with the land's failure now, as the keeper's refused settle does (the
    /// step applies the refusal's failure after the call returns).
    func settleTurn(via port: any LandKeeperTransport, fence: LandKeeper<State>.SettleFence) -> LandKeeper<State>.SettleTurnOutcome {
        guard !refusesDuringStep("settleTurn") else { return .closed(store.drainFlag.failure) }
        guard case let .settle(outcome) = query(.settle(port: port, owner: owner, generation: fence.generation, deadline: fence.deadline)) else {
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
